#if !defined(__aarch64__)
#error "devitrify-reload requires Apple Silicon (arm64/arm64e)"
#endif

#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_act.h>
#include <mach/thread_status.h>
#include <mach-o/dyld_images.h>
#include <notify.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

extern char **environ;

#ifdef DEVITRIFY_TESTING
static const char *dv_rl_install_dir(void);
static const char *dv_rl_reload_dir(void);
static const char *dv_rl_current_file(void);
static const char *dv_rl_current_tmp_file(void);
static const char *dv_rl_disabled_file(void);
static const char *dv_rl_bypass_dir(void);
static const char *dv_rl_lock_file(void);
static void dv_rl_track_lock_fd(int fd);
static NSArray *dv_rl_running_apps(void);
static int dv_rl_spawn_cmd(const char *const argv[], bool quiet);
#define INSTALL_DIR dv_rl_install_dir()
#define RELOAD_DIR dv_rl_reload_dir()
#define CURRENT_FILE dv_rl_current_file()
#define DISABLED_FILE dv_rl_disabled_file()
#define BYPASS_DIR dv_rl_bypass_dir()
#define notify_post dv_rl_notify_post
#define usleep dv_rl_usleep
#define confstr dv_rl_confstr
#define sysctlbyname dv_rl_sysctlbyname
#define sysctl dv_rl_sysctl
#define dlopen dv_rl_dlopen
#define dlsym dv_rl_dlsym
#define objc_getClass dv_rl_objc_getClass
#define task_for_pid dv_rl_task_for_pid
#define task_info dv_rl_task_info
#define mach_port_deallocate dv_rl_mach_port_deallocate
#define mach_vm_read_overwrite dv_rl_mach_vm_read_overwrite
#define mach_vm_allocate dv_rl_mach_vm_allocate
#define mach_vm_deallocate dv_rl_mach_vm_deallocate
#define mach_vm_write dv_rl_mach_vm_write
#define mach_vm_protect dv_rl_mach_vm_protect
#define thread_create dv_rl_thread_create
#define thread_convert_thread_state dv_rl_thread_convert_thread_state
#define thread_set_state dv_rl_thread_set_state
#define thread_resume dv_rl_thread_resume
#define thread_terminate dv_rl_thread_terminate
#define CFPreferencesCopyAppValue dv_rl_CFPreferencesCopyAppValue
#define CFPreferencesSetAppValue dv_rl_CFPreferencesSetAppValue
#define CFPreferencesAppSynchronize dv_rl_CFPreferencesAppSynchronize
#define CFPreferencesGetAppBooleanValue dv_rl_CFPreferencesGetAppBooleanValue
#define CFNotificationCenterGetDistributedCenter dv_rl_CFNotificationCenterGetDistributedCenter
#define CFNotificationCenterPostNotification dv_rl_CFNotificationCenterPostNotification
#define main reload_main
#else
#define INSTALL_DIR "/Users/Shared/.devitrify"
#define RELOAD_DIR INSTALL_DIR "/reload"
#define CURRENT_FILE RELOAD_DIR "/current"
#define DISABLED_FILE INSTALL_DIR "/disabled"
#define BYPASS_DIR INSTALL_DIR "/crash-bypass"
#endif
#define NOTIFY_NAME "com.aotianneo.devitrify.reload"
#define NOTIFY_REFRESH_ICONS_NAME "com.aotianneo.devitrify.refreshIcons"

static int spawn_cmd_no_dyld(const char *const argv[], bool quiet) {
#ifdef DEVITRIFY_TESTING
    return dv_rl_spawn_cmd(argv, quiet);
#else
    if (!argv || !argv[0]) return -1;

    size_t env_cnt = 0;
    if (environ) {
        while (environ[env_cnt]) env_cnt++;
    }
    char **clean_env = calloc(env_cnt + 1, sizeof(char *));
    if (!clean_env) return -1;
    size_t out_i = 0;
    for (size_t i = 0; i < env_cnt; i++) {
        if (strncmp(environ[i], "DYLD_INSERT_LIBRARIES=", 22) == 0) continue;
        clean_env[out_i++] = environ[i];
    }
    clean_env[out_i] = NULL;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_t *act_ptr = NULL;
    if (quiet && posix_spawn_file_actions_init(&actions) == 0) {
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
        act_ptr = &actions;
    }

    pid_t pid = -1;
    int rc = posix_spawn(&pid, argv[0], act_ptr, NULL, (char *const *)argv, clean_env);
    if (act_ptr) posix_spawn_file_actions_destroy(&actions);
    free(clean_env);
    if (rc != 0) return -1;

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
#endif
}

static bool has_suffix(const char *str, const char *suffix) {
    if (!str || !suffix) return false;
    size_t slen = strlen(str);
    size_t suflen = strlen(suffix);
    if (slen < suflen) return false;
    return strcmp(str + slen - suflen, suffix) == 0;
}

// Unified executable-name sanitization contract shared with loader.c and DevitrifyCore.m:
// retain only [A-Za-z0-9._-], replace others with '_', map empty/"."/".." to "unknown".
static void sanitize_exe_name(const char *raw, char *out, size_t out_sz) {
    if (!out || out_sz == 0) return;
    if (!raw || !raw[0]) {
        strlcpy(out, "unknown", out_sz);
        return;
    }
    size_t j = 0;
    for (size_t i = 0; raw[i] && j + 1 < out_sz; i++) {
        char c = raw[i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
            out[j++] = c;
        } else {
            out[j++] = '_';
        }
    }
    out[j] = '\0';
    if (!out[0] || strcmp(out, ".") == 0 || strcmp(out, "..") == 0) {
        strlcpy(out, "unknown", out_sz);
    }
}

static int is_safe_boot(void) {
    int val = 0;
    size_t sz = sizeof(val);
    if (sysctlbyname("kern.safeboot", &val, &sz, NULL, 0) == 0) {
        return val != 0;
    }
    return 0;
}

static void ensure_directories(void) {
    mkdir(INSTALL_DIR, 0755);
    mkdir(RELOAD_DIR, 0755);
    mkdir(BYPASS_DIR, 0755);
}

static bool remove_path_recursively(const char *path) {
    if (!path || path[0] != '/' || path[1] == '\0' || path[1] == '/' ||
        strchr(path + 1, '/') == NULL || strstr(path, "/../") != NULL ||
        has_suffix(path, "/..")) {
        return false;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return errno == ENOENT;
    }
    if (!S_ISDIR(st.st_mode)) {
        return unlink(path) == 0 || errno == ENOENT;
    }
    DIR *d = opendir(path);
    if (!d) return false;
    struct dirent *ent;
    bool ok = true;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        char child[PATH_MAX];
        int n = snprintf(child, sizeof(child), "%s/%s", path, ent->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) {
            ok = false;
            continue;
        }
        if (!remove_path_recursively(child)) ok = false;
    }
    closedir(d);
    if (rmdir(path) != 0 && errno != ENOENT) ok = false;
    return ok;
}

static unsigned int s_trash_seq = 0;

static bool move_to_trash_or_unlink(const char *src, const char *filename) {
    if (!src || !src[0]) return false;
    const char *home = getenv("HOME");
    if (home && home[0] && filename && filename[0]) {
        char safe_name[256];
        sanitize_exe_name(filename, safe_name, sizeof(safe_name));
        char dst[PATH_MAX];
        int n = snprintf(dst, sizeof(dst), "%s/.Trash/%s.%lld.%d.%u",
                         home, safe_name, (long long)time(NULL), (int)getpid(), ++s_trash_seq);
        if (n > 0 && (size_t)n < sizeof(dst)) {
            if (rename(src, dst) == 0) return true;
            const char *mv_argv[] = { "/bin/mv", "-f", src, dst, NULL };
            struct stat st_after;
            if (spawn_cmd_no_dyld(mv_argv, true) == 0 && lstat(src, &st_after) != 0) {
                return true;
            }
        }
    }
    return remove_path_recursively(src);
}

@interface NSObject (DVReloadIconWarmup)
- (id)initWithURL:(NSURL *)url;
- (id)initWithSize:(CGSize)size scale:(double)scale;
- (void)setIgnoreCache:(BOOL)ignore;
- (void)prepareImagesForImageDescriptors:(NSArray *)descs;
- (id)imageForImageDescriptor:(id)desc;
@end

static void warmup_iconservicesagent_synchronously(void) {
    @autoreleasepool {
        if (!dlopen("/System/Library/PrivateFrameworks/IconServices.framework/Versions/A/IconServices",
                    RTLD_LAZY | RTLD_GLOBAL)) {
            return;
        }
        // Only touch sharedInstance so IconServices establishes its connection; never re-invoke
        // private `_init` on an already-initialized singleton.
        Class clsMgr = objc_getClass("ISIconManager");
        SEL sharedSel = sel_registerName("sharedInstance");
        if (clsMgr && [clsMgr respondsToSelector:sharedSel]) {
            @try {
                (void)((id (*)(id, SEL))objc_msgSend)(clsMgr, sharedSel);
            } @catch (id ex) {}
        }

        Class clsISIcon = objc_getClass("ISIcon");
        Class clsISDesc = objc_getClass("ISImageDescriptor");
        if (!clsISIcon || !clsISDesc) return;

        id desc = nil;
        @try {
            id allocDesc = [clsISDesc alloc];
            if (allocDesc && [allocDesc respondsToSelector:@selector(initWithSize:scale:)]) {
                desc = [allocDesc initWithSize:CGSizeMake(128, 128) scale:2.0];
            }
        } @catch (id ex) {
            desc = nil;
        }
        if (!desc) return;

        NSArray<NSString *> *paths = @[
            @"/System/Library/CoreServices/Finder.app",
            @"/Applications/Launchpad.app",
            @"/System/Applications/Preview.app",
            @"/Applications/Safari.app"
        ];
        for (NSString *p in paths) {
            if (access(p.UTF8String, F_OK) != 0) continue;
            @try {
                // ISIcon is an ObjC class cluster: +[ISIcon alloc] returns an ISIconFactory
                // instance implementing -initWithURL:, while ISIcon itself does not.
                id allocIcon = [clsISIcon alloc];
                if (!allocIcon || ![allocIcon respondsToSelector:@selector(initWithURL:)]) continue;
                id icon = [allocIcon initWithURL:[NSURL fileURLWithPath:p]];
                if (icon && [icon respondsToSelector:@selector(prepareImagesForImageDescriptors:)]) {
                    [icon prepareImagesForImageDescriptors:@[desc]];
                    if ([icon respondsToSelector:@selector(imageForImageDescriptor:)]) {
                        (void)[icon imageForImageDescriptor:desc];
                    }
                }
            } @catch (id ex) {}
        }
    }
}

static void clear_iconservices_cache_dirs(const char *cache_dir) {
    if (!cache_dir || !cache_dir[0]) return;
    size_t clen = strlen(cache_dir);
    const char *sep = (cache_dir[clen - 1] == '/') ? "" : "/";
    const char *targets[] = { "com.apple.iconservices", "com.apple.iconservicesagent", NULL };
    for (int i = 0; targets[i]; i++) {
        char p[PATH_MAX];
        int n = snprintf(p, sizeof(p), "%s%s%s", cache_dir, sep, targets[i]);
        if (n > 0 && (size_t)n < sizeof(p) && access(p, F_OK) == 0) {
            move_to_trash_or_unlink(p, targets[i]);
        }
    }
}

static bool is_store_index_ready(const char *store_path) {
    struct stat st;
    return stat(store_path, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0;
}

// Poll for <cache_dir>/com.apple.iconservices/store.index to be created and non-empty
// before restarting Finder/Dock, preventing cold-start ENOENT races against iconservicesagent.
static bool wait_for_iconservices_store_index(const char *cache_dir, int max_wait_ms) {
    if (!cache_dir || !cache_dir[0]) return false;
    size_t clen = strlen(cache_dir);
    const char *sep = (cache_dir[clen - 1] == '/') ? "" : "/";
    char store_path[PATH_MAX];
    int n = snprintf(store_path, sizeof(store_path), "%s%scom.apple.iconservices/store.index", cache_dir, sep);
    if (n <= 0 || (size_t)n >= sizeof(store_path)) return false;

    if (is_store_index_ready(store_path)) return true;

    const int step_ms = 20;
    int elapsed_ms = 0;
    bool retried_warmup = false;
    while (elapsed_ms < max_wait_ms) {
        int sleep_ms = max_wait_ms - elapsed_ms;
        if (sleep_ms > step_ms) sleep_ms = step_ms;
        usleep((useconds_t)sleep_ms * 1000U);
        elapsed_ms += sleep_ms;
        if (is_store_index_ready(store_path)) return true;
        if (!retried_warmup && elapsed_ms >= 100) {
            retried_warmup = true;
            warmup_iconservicesagent_synchronously();
            if (is_store_index_ready(store_path)) return true;
        }
    }
    return false;
}

static void restart_siri_ai(void) {
    // Restart macOS 27+ Siri AI (SpotlightUIInternal) so trackpadAppBrowseEnabled
    // immediately reflects enabled or disabled Devitrify hooks. Ignore non-zero exit
    // when Siri AI is not running (e.g. older macOS releases).
    const char *kill_siri_ai[] = { "/usr/bin/killall", "Siri AI", NULL };
    (void)spawn_cmd_no_dyld(kill_siri_ai, true);
}

static void restart_menubar_agent(void) {
    // Restart macOS 27+ MenuBarAgent (launchd KeepAlive=true) after launchd's
    // DYLD_INSERT_LIBRARIES and reload/current are ready so it boots with the
    // monotonic max-height patch active from frame 0 and forces every running
    // status bar app — including uninjected / Hardened Runtime / nested LoginItem
    // helpers — to reconnect and receive the true per-display menu bar height
    // (e.g. 24pt on external monitors). Ignore non-zero exit on older macOS.
    const char *kill_mba[] = { "/usr/bin/killall", "MenuBarAgent", NULL };
    (void)spawn_cmd_no_dyld(kill_mba, true);
}

static void restart_iconservicesagent_only(void) {
    // Never run `launchctl bootout` on com.apple.iconservices.iconservicesagent.plist:
    // booting out the LaunchAgent tears down the "com.apple.iconservices" Mach port in launchd,
    // which sends XPC_ERROR_CONNECTION_INVALID (Code=4099) to every running client (Dock, Finder)
    // and permanently invalidates their NSXPCConnection. Killing the process via killall -9
    // preserves the launchd Mach service endpoint so launchd respawns iconservicesagent on-demand
    // with the updated DYLD_INSERT_LIBRARIES environment.
    const char *kill_isa[] = { "/usr/bin/killall", "-9", "iconservicesagent", NULL };
    (void)spawn_cmd_no_dyld(kill_isa, true);
    warmup_iconservicesagent_synchronously();

    char cache_dir[PATH_MAX];
    size_t cache_len = confstr(_CS_DARWIN_USER_CACHE_DIR, cache_dir, sizeof(cache_dir));
    if (cache_len > 0 && cache_len <= sizeof(cache_dir)) {
        (void)wait_for_iconservices_store_index(cache_dir, 500);
    }
}

static bool is_launchpad_revived_running(void) {
    @autoreleasepool {
#ifdef DEVITRIFY_TESTING
        NSArray *apps = dv_rl_running_apps();
        for (NSRunningApplication *app in apps) {
            if ([app.bundleIdentifier isEqualToString:@"com.mac.launchpad"]) {
                return true;
            }
        }
        return false;
#else
        NSArray<NSRunningApplication *> *apps =
            [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.mac.launchpad"];
        return apps.count > 0;
#endif
    }
}

static void clear_launchpad_db_image_cache(const char *db_path) {
    if (!db_path || !db_path[0] || access(db_path, F_OK) != 0) return;
    const char *sql_stmt =
        "PRAGMA wal_checkpoint(TRUNCATE); "
        "UPDATE image_cache SET size_big=0, size_mini=0, image_data=NULL, image_data_mini=NULL; "
        "PRAGMA wal_checkpoint(TRUNCATE);";
    const char *sql_argv[] = { "/usr/bin/sqlite3", "-init", "/dev/null", db_path, sql_stmt, NULL };
    (void)spawn_cmd_no_dyld(sql_argv, true);
}

static void purge_and_refresh_icons(void) {
    // Never SIGKILL standalone Launchpad Revived (com.mac.launchpad): doing so drops its
    // resident menu bar/gesture process and skips SIGTERM cleanup of suppressed F4 hotkeys.
    // Instead, refresh running Launchpad Revived in-process via NOTIFY_REFRESH_ICONS_NAME.
    const char *kill_initial[] = { "/usr/bin/killall", "-9", "iconservicesagent", "DockHelper", NULL };
    (void)spawn_cmd_no_dyld(kill_initial, true);

    char cache_dir[PATH_MAX];
    size_t cache_len = confstr(_CS_DARWIN_USER_CACHE_DIR, cache_dir, sizeof(cache_dir));
    bool has_cache_dir = (cache_len > 0 && cache_len <= sizeof(cache_dir));
    if (has_cache_dir) {
        clear_iconservices_cache_dirs(cache_dir);
    }

    bool lp_running = is_launchpad_revived_running();
    if (!lp_running) {
        const char *home = getenv("HOME");
        if (home && home[0]) {
            char lp_revived_db[PATH_MAX];
            int rn = snprintf(lp_revived_db, sizeof(lp_revived_db),
                              "%s/Library/Application Support/LaunchpadRevived/db", home);
            if (rn > 0 && (size_t)rn < sizeof(lp_revived_db)) {
                clear_launchpad_db_image_cache(lp_revived_db);
            }
        }
    }

    char user_dir[PATH_MAX];
    size_t user_len = confstr(_CS_DARWIN_USER_DIR, user_dir, sizeof(user_dir));
    if (user_len > 0 && user_len <= sizeof(user_dir)) {
        char lp_db[PATH_MAX];
        int n = snprintf(lp_db, sizeof(lp_db), "%scom.apple.dock.launchpad/db/db", user_dir);
        if (n <= 0 || (size_t)n >= sizeof(lp_db) || access(lp_db, F_OK) != 0) {
            n = snprintf(lp_db, sizeof(lp_db), "%s0/com.apple.dock.launchpad/db/db", user_dir);
        }
        if (n > 0 && (size_t)n < sizeof(lp_db)) {
            clear_launchpad_db_image_cache(lp_db);
        }
    }

    // Kill iconservicesagent again in case an on-demand IPC spawned it while caches were being
    // cleared or Launchpad DB was updated, clear any recreated cache dir so the fresh agent
    // builds a clean store.index, warm it up, and wait until store.index is on disk before
    // restarting Finder/Dock.
    const char *kill_isa[] = { "/usr/bin/killall", "-9", "iconservicesagent", NULL };
    (void)spawn_cmd_no_dyld(kill_isa, true);
    if (has_cache_dir) {
        clear_iconservices_cache_dirs(cache_dir);
    }
    warmup_iconservicesagent_synchronously();
    if (has_cache_dir) {
        (void)wait_for_iconservices_store_index(cache_dir, 500);
        size_t clen = strlen(cache_dir);
        const char *sep = (cache_dir[clen - 1] == '/') ? "" : "/";
        char p[PATH_MAX];
        int n = snprintf(p, sizeof(p), "%s%scom.apple.dock.iconcache", cache_dir, sep);
        if (n > 0 && (size_t)n < sizeof(p) && access(p, F_OK) == 0) {
            move_to_trash_or_unlink(p, "com.apple.dock.iconcache");
        }
    }

    const char *kill_finder[] = { "/usr/bin/killall", "Finder", NULL };
    const char *kill_dock[] = { "/usr/bin/killall", "Dock", NULL };
    (void)spawn_cmd_no_dyld(kill_finder, true);
    (void)spawn_cmd_no_dyld(kill_dock, true);
    if (lp_running) {
        notify_post(NOTIFY_REFRESH_ICONS_NAME);
    }
    restart_siri_ai();
}

// Only remove reload dylibs (and leftover .stage.* files) from previous boot sessions
// (st_mtime < kern.boottime). Moving or unlinking a DevitrifyCore.<epoch>.dylib while
// long-running processes in the current boot session still have it mmap'd causes SIGBUS.
static void clean_old_reloads(const char *keep_name) {
    struct timeval boottime = {0, 0};
    size_t sz = sizeof(boottime);
    if (sysctlbyname("kern.boottime", &boottime, &sz, NULL, 0) != 0 || boottime.tv_sec <= 0) {
        return;
    }

    DIR *d = opendir(RELOAD_DIR);
    if (!d) return;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        bool is_old_candidate = (strncmp(ent->d_name, "DevitrifyCore.", 14) == 0) &&
                                (has_suffix(ent->d_name, ".dylib") || strstr(ent->d_name, ".dylib.stage.") != NULL);
        if (is_old_candidate) {
            if (keep_name && strcmp(ent->d_name, keep_name) == 0) continue;
            char src[PATH_MAX];
            int n = snprintf(src, sizeof(src), "%s/%s", RELOAD_DIR, ent->d_name);
            if (n <= 0 || (size_t)n >= sizeof(src)) continue;
            struct stat st;
            if (stat(src, &st) == 0 && st.st_mtime < boottime.tv_sec) {
                move_to_trash_or_unlink(src, ent->d_name);
            }
        }
    }
    closedir(d);
}

static void clear_crash_bypasses(void) {
    DIR *d = opendir(BYPASS_DIR);
    if (!d) return;
    struct dirent *ent;
    int cleared = 0;
    while ((ent = readdir(d)) != NULL) {
        if (has_suffix(ent->d_name, ".bypass")) {
            char src[PATH_MAX];
            int n = snprintf(src, sizeof(src), "%s/%s", BYPASS_DIR, ent->d_name);
            if (n <= 0 || (size_t)n >= sizeof(src)) continue;
            if (move_to_trash_or_unlink(src, ent->d_name)) {
                cleared++;
            }
        }
    }
    closedir(d);
    if (cleared > 0) {
        printf("[Devitrify Hot-Reload] Cleared %d crash-bypass marker(s).\n", cleared);
    }
}

static uintptr_t strip_ptr(const void *p) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip((void *)p, ptrauth_key_function_pointer);
#else
    return (uintptr_t)p & 0x00007fffffffffffULL;
#endif
}

static bool read_remote_cstring(mach_port_t task, mach_vm_address_t addr, char *buf, size_t buf_sz) {
    if (!addr || !buf || buf_sz < 2) return false;
    size_t max_bytes = buf_sz - 1;
    size_t offset = 0;
    mach_vm_size_t page_sz = (mach_vm_size_t)vm_page_size;
    if (page_sz == 0) page_sz = 0x4000;

    while (offset < max_bytes) {
        mach_vm_address_t cur = addr + offset;
        mach_vm_size_t rem_page = page_sz - (cur & (page_sz - 1));
        mach_vm_size_t want = max_bytes - offset;
        if (want > rem_page) want = rem_page;

        mach_vm_size_t out_sz = 0;
        if (mach_vm_read_overwrite(task, cur, want, (mach_vm_address_t)(buf + offset), &out_sz) != KERN_SUCCESS) {
            // Retry with 4KB granularity if the remote page size differs
            mach_vm_size_t rem_4k = 0x1000 - (cur & 0xfff);
            want = max_bytes - offset;
            if (want > rem_4k) want = rem_4k;
            if (mach_vm_read_overwrite(task, cur, want, (mach_vm_address_t)(buf + offset), &out_sz) != KERN_SUCCESS) {
                break;
            }
        }
        if (out_sz == 0) break;
        if (out_sz > want) out_sz = want;
        if (memchr(buf + offset, '\0', (size_t)out_sz) != NULL) {
            buf[max_bytes] = '\0';
            return true;
        }
        offset += (size_t)out_sz;
    }
    buf[offset] = '\0';
    return offset > 0;
}

typedef struct {
    uintptr_t slide;
    uint8_t uuid[16];
    bool has_uuid;
} dv_shared_cache_info_t;

static bool dv_uuid_is_nonzero(const uint8_t uuid[16]) {
    for (size_t i = 0; i < 16; i++) {
        if (uuid[i] != 0) return true;
    }
    return false;
}

static bool get_self_shared_cache_info(dv_shared_cache_info_t *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    struct task_dyld_info dyld_info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyld_info, &count) != KERN_SUCCESS ||
        dyld_info.all_image_info_addr == 0) {
        return false;
    }
    struct dyld_all_image_infos infos;
    mach_vm_size_t out_sz = 0;
    if (mach_vm_read_overwrite(mach_task_self(), dyld_info.all_image_info_addr, sizeof(infos),
                               (mach_vm_address_t)&infos, &out_sz) != KERN_SUCCESS ||
        out_sz < sizeof(infos)) {
        return false;
    }
    out->slide = infos.sharedCacheSlide;
    memcpy(out->uuid, infos.sharedCacheUUID, sizeof(out->uuid));
    out->has_uuid = dv_uuid_is_nonzero(out->uuid);
    return true;
}

static int inspect_process_images_task_ex(mach_port_t task, int *out_has_appkit, int *out_has_devitrify,
                                          int *out_has_loader, dv_shared_cache_info_t *out_sc) {
    if (out_has_appkit) *out_has_appkit = 0;
    if (out_has_devitrify) *out_has_devitrify = 0;
    if (out_has_loader) *out_has_loader = 0;
    if (out_sc) memset(out_sc, 0, sizeof(*out_sc));

    struct task_dyld_info dyld_info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&dyld_info, &count) != KERN_SUCCESS) {
        return 0;
    }

    struct dyld_all_image_infos infos;
    mach_vm_size_t out_sz = 0;
    if (mach_vm_read_overwrite(task, dyld_info.all_image_info_addr, sizeof(infos),
                               (mach_vm_address_t)&infos, &out_sz) != KERN_SUCCESS) {
        return 0;
    }

    if (out_sc) {
        out_sc->slide = infos.sharedCacheSlide;
        memcpy(out_sc->uuid, infos.sharedCacheUUID, sizeof(out_sc->uuid));
        out_sc->has_uuid = dv_uuid_is_nonzero(out_sc->uuid);
    }

    if (!infos.infoArray || infos.infoArrayCount == 0) {
        return 0;
    }

    uint32_t n = infos.infoArrayCount;
    if (n > 16384) n = 16384;
    size_t arr_bytes = (size_t)n * sizeof(struct dyld_image_info);
    struct dyld_image_info *arr = malloc(arr_bytes);
    if (!arr) return 0;

    int ok = 0;
    if (mach_vm_read_overwrite(task, (mach_vm_address_t)infos.infoArray, arr_bytes,
                               (mach_vm_address_t)arr, &out_sz) == KERN_SUCCESS) {
        ok = 1;
        for (uint32_t i = 0; i < n; i++) {
            mach_vm_address_t p = ((mach_vm_address_t)arr[i].imageFilePath) & 0x00007fffffffffffULL;
            if (!p) continue;
            char path[PATH_MAX];
            if (!read_remote_cstring(task, p, path, sizeof(path))) continue;
            if (out_has_appkit && strstr(path, "/AppKit.framework/")) {
                *out_has_appkit = 1;
            }
            if (out_has_devitrify && strstr(path, "DevitrifyCore")) {
                *out_has_devitrify = 1;
            }
            if (out_has_loader && strstr(path, "libDevitrify.dylib")) {
                *out_has_loader = 1;
            }
            if ((!out_has_appkit || *out_has_appkit) &&
                (!out_has_devitrify || *out_has_devitrify) &&
                (!out_has_loader || *out_has_loader)) {
                break;
            }
        }
    }
    free(arr);
    return ok;
}

static int inspect_process_images_task(mach_port_t task, int *out_has_appkit, int *out_has_devitrify,
                                       dv_shared_cache_info_t *out_sc) {
    return inspect_process_images_task_ex(task, out_has_appkit, out_has_devitrify, NULL, out_sc);
}

static void release_mach_port(mach_port_t *port_ptr) {
    if (!port_ptr || *port_ptr == MACH_PORT_NULL) return;
    mach_port_t p = *port_ptr;
    *port_ptr = MACH_PORT_NULL;
    mach_port_deallocate(mach_task_self(), p);
}

// XNU thread_terminate() takes thread_act_consume_ref_t (MACH_MSG_TYPE_MOVE_SEND):
// once the MIG request is sent (including KERN_SUCCESS and KERN_TERMINATED), the
// kernel has already consumed the caller's send right. Only when the send itself
// fails before transfer (e.g., MACH_SEND_INVALID_DEST on an already-dead port)
// does the port name remain in our IPC space and require mach_port_deallocate().
static void terminate_and_release_thread(thread_act_t *th_ptr) {
    if (!th_ptr || *th_ptr == MACH_PORT_NULL) return;
    thread_act_t th = *th_ptr;
    *th_ptr = MACH_PORT_NULL;
    kern_return_t kr = thread_terminate(th);
    if (kr == MACH_SEND_INVALID_DEST || kr == MACH_SEND_INTERRUPTED ||
        kr == MACH_SEND_TIMED_OUT || kr == MACH_SEND_NO_BUFFER) {
        mach_port_deallocate(mach_task_self(), th);
    }
}

#ifdef DEVITRIFY_TESTING
static int inspect_process_images(pid_t pid, int *out_has_appkit, int *out_has_devitrify) {
    if (out_has_appkit) *out_has_appkit = 0;
    if (out_has_devitrify) *out_has_devitrify = 0;
    mach_port_t task = MACH_PORT_NULL;
    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS) {
        return 0;
    }
    int ok = inspect_process_images_task(task, out_has_appkit, out_has_devitrify, NULL);
    release_mach_port(&task);
    return ok;
}
#endif

static const uint32_t s_inject_code[] = {
    // 0x00 (index 0): mach_thread_entry(x0 = page_base)
    0xaa0003f3, // 0x00: mov x19, x0                 (x19 = page_base)
    0xf9409674, // 0x04: ldr x20, [x19, #0x128]      (x20 = remote_stack_base, RW)
    0x91040280, // 0x08: add x0, x20, #0x100         (dummy pthread struct in RW stack)
    0xf9408268, // 0x0c: ldr x8, [x19, #0x100]       (_pthread_set_self)
    0xd63f0100, // 0x10: blr x8
    0x91008280, // 0x14: add x0, x20, #0x20          (&pthread_t in RW stack page)
    0xd2800001, // 0x18: mov x1, #0                  (attr = NULL)
    0x10000222, // 0x1c: adr x2, 0x60                (pc + 0x44 = 0x60 -> pthread_entry)
    0xdac123e2, // 0x20: paciza x2                   (sign x2 with target's IA key)
    0xaa1303e3, // 0x24: mov x3, x19                 (arg = page_base)
    0xf9408668, // 0x28: ldr x8, [x19, #0x108]       (pthread_create_from_mach_thread)
    0xd63f0100, // 0x2c: blr x8
    0x34000060, // 0x30: cbz w0, 0x3c                (if 0, skip error flag)
    0xd2800048, // 0x34: mov x8, #2
    0xc89ffe88, // 0x38: stlr x8, [x20]              (done_flag = 2 with release semantics)
    // 0x3c (index 15): signal mach_done and park without leaking mach_thread_self ports
    0x91004289, // 0x3c: add x9, x20, #0x10          (&mach_done)
    0xd2800028, // 0x40: mov x8, #1
    0xc89ffd28, // 0x44: stlr x8, [x9]               (mach_done = 1 with release semantics)
    0xd2800000, // 0x48: mov x0, #0                  (MACH_PORT_NULL)
    0xd2800041, // 0x4c: mov x1, #2                  (SWITCH_OPTION_WAIT)
    0xd2807d02, // 0x50: mov x2, #1000               (1000 ms)
    0xf9408a68, // 0x54: ldr x8, [x19, #0x110]       (thread_switch)
    0xd63f0100, // 0x58: blr x8
    0x17fffffb, // 0x5c: b 0x48

    // 0x60 (index 24): pthread_entry(x0 = page_base)
    0xa9be4ff4, // 0x60: stp x20, x19, [sp, #-32]!
    0xa9017bfd, // 0x64: stp x29, x30, [sp, #16]
    0x910043fd, // 0x68: add x29, sp, #16
    0xaa0003f3, // 0x6c: mov x19, x0                 (x19 = page_base)
    0xf9409674, // 0x70: ldr x20, [x19, #0x128]      (x20 = remote_stack_base, RW)
    0xf9408e68, // 0x74: ldr x8, [x19, #0x118]       (pthread_self)
    0xd63f0100, // 0x78: blr x8
    0xf9409a68, // 0x7c: ldr x8, [x19, #0x130]       (pthread_detach)
    0xd63f0100, // 0x80: blr x8
    0x91180260, // 0x84: add x0, x19, #0x600         (sandbox_token)
    0x39400008, // 0x88: ldrb w8, [x0]
    0x34000068, // 0x8c: cbz w8, 0x98
    0xf9409e68, // 0x90: ldr x8, [x19, #0x138]       (sandbox_extension_consume)
    0xd63f0100, // 0x94: blr x8
    0x91080260, // 0x98: add x0, x19, #0x200         (dylib_path)
    0xd2800041, // 0x9c: mov x1, #2                  (RTLD_NOW)
    0xf9409268, // 0xa0: ldr x8, [x19, #0x120]       (dlopen)
    0xd63f0100, // 0xa4: blr x8
    0xf9000680, // 0xa8: str x0, [x20, #8]           (dlopen_ret = x0)
    0xd2800028, // 0xac: mov x8, #1
    0xc89ffe88, // 0xb0: stlr x8, [x20]              (done_flag = 1 with release semantics)
    0xd2800000, // 0xb4: mov x0, #0
    0xa9417bfd, // 0xb8: ldp x29, x30, [sp, #16]
    0xa8c24ff4, // 0xbc: ldp x20, x19, [sp], #32
    0xd65f03c0, // 0xc0: ret
};
_Static_assert(sizeof(s_inject_code) <= 0x100, "s_inject_code exceeds pointer table offset");

static int inject_dylib_into_task(mach_port_t task, const dv_shared_cache_info_t *target_sc, const char *dylib_path) {
    if (task == MACH_PORT_NULL || !target_sc || !dylib_path || !dylib_path[0]) {
        return 0;
    }

    dv_shared_cache_info_t self_sc;
    if (!get_self_shared_cache_info(&self_sc)) {
        return 0;
    }
    if (self_sc.has_uuid && target_sc->has_uuid &&
        memcmp(self_sc.uuid, target_sc->uuid, sizeof(self_sc.uuid)) != 0) {
        return 0;
    }
    uint64_t slide_delta = (uint64_t)target_sc->slide - (uint64_t)self_sc.slide;

    void *fn_set_self = dlsym(RTLD_DEFAULT, "_pthread_set_self");
    void *fn_create = dlsym(RTLD_DEFAULT, "pthread_create_from_mach_thread");
    void *fn_switch = dlsym(RTLD_DEFAULT, "thread_switch");
    void *fn_self = dlsym(RTLD_DEFAULT, "pthread_self");
    void *fn_detach = dlsym(RTLD_DEFAULT, "pthread_detach");
    void *fn_dlopen = dlsym(RTLD_DEFAULT, "dlopen");
    void *fn_sb_consume = dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
    if (!fn_set_self || !fn_create || !fn_switch || !fn_self ||
        !fn_detach || !fn_dlopen || !fn_sb_consume) {
        return 0;
    }

    uint8_t local_page[0x4000] __attribute__((aligned(8)));
    memset(local_page, 0, sizeof(local_page));
    memcpy(local_page, s_inject_code, sizeof(s_inject_code));
    if (strlcpy((char *)(local_page + 0x200), dylib_path, 0x400) >= 0x400) {
        return 0;
    }

    char * (*fn_issue)(const char *, const char *, uint32_t) =
        (char * (*)(const char *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file");
    if (fn_issue) {
        char *tok = fn_issue("com.apple.app-sandbox.read", INSTALL_DIR, 0);
        if (tok) {
            if (strlcpy((char *)(local_page + 0x600), tok, 0x1000) >= 0x1000) {
                free(tok);
                return 0;
            }
            free(tok);
        }
    }

    mach_vm_address_t remote_page = 0, remote_stack = 0;
    if (mach_vm_allocate(task, &remote_page, 0x4000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        return 0;
    }
    if (mach_vm_allocate(task, &remote_stack, 0x10000, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        mach_vm_deallocate(task, remote_page, 0x4000);
        return 0;
    }

    *(uint64_t *)(local_page + 0x100) = (uint64_t)strip_ptr(fn_set_self) + slide_delta;
    *(uint64_t *)(local_page + 0x108) = (uint64_t)strip_ptr(fn_create) + slide_delta;
    *(uint64_t *)(local_page + 0x110) = (uint64_t)strip_ptr(fn_switch) + slide_delta;
    *(uint64_t *)(local_page + 0x118) = (uint64_t)strip_ptr(fn_self) + slide_delta;
    *(uint64_t *)(local_page + 0x120) = (uint64_t)strip_ptr(fn_dlopen) + slide_delta;
    *(uint64_t *)(local_page + 0x128) = (uint64_t)remote_stack;
    *(uint64_t *)(local_page + 0x130) = (uint64_t)strip_ptr(fn_detach) + slide_delta;
    *(uint64_t *)(local_page + 0x138) = (uint64_t)strip_ptr(fn_sb_consume) + slide_delta;

    if (mach_vm_write(task, remote_page, (vm_offset_t)local_page, sizeof(local_page)) != KERN_SUCCESS ||
        mach_vm_protect(task, remote_page, 0x4000, FALSE, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
        mach_vm_deallocate(task, remote_page, 0x4000);
        mach_vm_deallocate(task, remote_stack, 0x10000);
        return 0;
    }

    thread_act_t th = MACH_PORT_NULL;
    if (thread_create(task, &th) != KERN_SUCCESS) {
        mach_vm_deallocate(task, remote_page, 0x4000);
        mach_vm_deallocate(task, remote_stack, 0x10000);
        return 0;
    }

    arm_thread_state64_t state, conv_state;
    memset(&state, 0, sizeof(state));
    memset(&conv_state, 0, sizeof(conv_state));
    state.__x[0] = (uint64_t)remote_page;
    void *entry_fptr = (void *)(uintptr_t)remote_page;
    void *sp_ptr = (void *)(uintptr_t)(remote_stack + 0xf000);
#if __has_feature(ptrauth_calls)
    entry_fptr = ptrauth_sign_unauthenticated(entry_fptr, ptrauth_key_function_pointer, 0);
#endif
    __darwin_arm_thread_state64_set_pc_fptr(state, entry_fptr);
    __darwin_arm_thread_state64_set_sp(state, sp_ptr);

    mach_msg_type_number_t conv_cnt = ARM_THREAD_STATE64_COUNT;
    if (thread_convert_thread_state(th, THREAD_CONVERT_THREAD_STATE_FROM_SELF, ARM_THREAD_STATE64,
                                    (thread_state_t)&state, ARM_THREAD_STATE64_COUNT,
                                    (thread_state_t)&conv_state, &conv_cnt) != KERN_SUCCESS ||
        thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&conv_state, ARM_THREAD_STATE64_COUNT) != KERN_SUCCESS ||
        thread_resume(th) != KERN_SUCCESS) {
        terminate_and_release_thread(&th);
        mach_vm_deallocate(task, remote_page, 0x4000);
        mach_vm_deallocate(task, remote_stack, 0x10000);
        return 0;
    }

    int ok = 0;
    uint64_t done_flag = 0;
    for (int i = 0; i < 150; i++) {
        usleep(10000);
        uint64_t res[3] = {0, 0, 0};
        mach_vm_size_t out_sz = 0;
        if (mach_vm_read_overwrite(task, remote_stack, sizeof(res), (mach_vm_address_t)res, &out_sz) == KERN_SUCCESS) {
            if (th != MACH_PORT_NULL && res[2] != 0) {
                terminate_and_release_thread(&th);
            }
            if (res[0] != 0) {
                done_flag = res[0];
                ok = (res[0] == 1 && res[1] != 0) ? 1 : 0;
                break;
            }
        }
    }

    terminate_and_release_thread(&th);
    if (done_flag == 2) {
        mach_vm_deallocate(task, remote_page, 0x4000);
        mach_vm_deallocate(task, remote_stack, 0x10000);
    } else if (done_flag == 1) {
        // Allow the 4-instruction epilogue after stlr to return into libsystem_pthread before unmapping.
        usleep(50000);
        mach_vm_deallocate(task, remote_page, 0x4000);
        mach_vm_deallocate(task, remote_stack, 0x10000);
    }
    return ok;
}

static int is_exe_bypassed(NSString *exeName) {
    if (!exeName || exeName.length == 0) return 0;
    const char *raw = exeName.UTF8String;
    if (!raw || !raw[0]) return 0;
    char safe_name[256];
    sanitize_exe_name(raw, safe_name, sizeof(safe_name));
    char bypass_path[PATH_MAX];
    int n = snprintf(bypass_path, sizeof(bypass_path), "%s/%s.bypass", BYPASS_DIR, safe_name);
    if (n <= 0 || (size_t)n >= sizeof(bypass_path)) return 0;
    return access(bypass_path, F_OK) == 0;
}

static int is_pid_translated(pid_t pid) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    struct kinfo_proc kp;
    size_t len = sizeof(kp);
    if (sysctl(mib, 4, &kp, &len, NULL, 0) == 0 && len > 0) {
        return (kp.kp_proc.p_flag & P_TRANSLATED) != 0 ? 1 : 0;
    }
    return -1;
}

static void scan_or_inject_running_apps(const char *dylib_path, int do_inject, int *out_injected, int *out_uninjected) {
    if (out_injected) *out_injected = 0;
    if (out_uninjected) *out_uninjected = 0;

    @autoreleasepool {
#ifdef DEVITRIFY_TESTING
        NSArray *apps = dv_rl_running_apps();
#else
        NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
#endif
        pid_t self_pid = getpid();
        for (NSRunningApplication *app in apps) {
            pid_t pid = app.processIdentifier;
            if (pid <= 1 || pid == self_pid) continue;
            if (is_pid_translated(pid) != 0) continue;

            NSString *bundlePath = app.bundleURL.path;
            BOOL isApp = bundlePath && [bundlePath hasSuffix:@".app"] &&
                         [bundlePath rangeOfString:@".app/Contents/"].location == NSNotFound;
            if (!isApp) continue;

            if (app.activationPolicy == NSApplicationActivationPolicyProhibited) continue;

            NSString *bid = app.bundleIdentifier ?: @"";
            if ([bid isEqualToString:@"com.apple.loginwindow"] ||
                [bid isEqualToString:@"com.apple.dock"] ||
                [bid isEqualToString:@"com.apple.ProblemReporter"] ||
                [bid isEqualToString:@"com.apple.WebKit.GPU"] ||
                [bid isEqualToString:@"com.apple.WebKit.Networking"]) continue;

            NSString *exeName = app.executableURL.lastPathComponent ?: app.localizedName;
            if (is_exe_bypassed(exeName)) continue;

            // Acquire task port once and reuse for both inspection and live reload to eliminate
            // PID-reuse TOCTOU windows between inspection and update.
            mach_port_t task = MACH_PORT_NULL;
            if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) continue;
            if (is_pid_translated(pid) != 0) {
                release_mach_port(&task);
                continue;
            }

            int has_appkit = 0, has_devitrify = 0;
            dv_shared_cache_info_t target_sc;
            if (!inspect_process_images_task(task, &has_appkit, &has_devitrify, &target_sc) || !has_appkit) {
                release_mach_port(&task);
                continue;
            }

            if (has_devitrify) {
                if (out_injected) (*out_injected)++;
            } else {
                if (do_inject && dylib_path) {
                    if (inject_dylib_into_task(task, &target_sc, dylib_path)) {
                        const char *displayName = (app.localizedName ?: exeName).UTF8String;
                        printf("[Devitrify Live-Inject] 💉 Injected into %s (pid %d) without restart.\n",
                               displayName ? displayName : "<unknown>", pid);
                        if (out_injected) (*out_injected)++;
                    } else {
                        if (out_uninjected) (*out_uninjected)++;
                    }
                } else {
                    if (out_uninjected) (*out_uninjected)++;
                }
            }
            release_mach_port(&task);
        }
    }
}

// On login, launchd often spawns stock Dock.app before devitrify-agent exports
// DYLD_INSERT_LIBRARIES. Because Dock does not link AppKit and needs startup-time
// DYLD_INTERPOSE + early DockCore swizzling, scan_or_inject_running_apps skips it.
// Inspect the running Dock process: if it lacks libDevitrify.dylib or DevitrifyCore
// (and is not crash-bypassed), restart it once AFTER ensure_launchd_dyld_insert() and
// restart_iconservicesagent_only() so launchd respawns Dock with the updated environment.
// If Dock is already fully injected, leave it untouched to avoid any flicker.
static void ensure_dock_injected(void) {
    if (is_exe_bypassed(@"Dock")) {
        return;
    }
    @autoreleasepool {
#ifdef DEVITRIFY_TESTING
        NSArray *apps = dv_rl_running_apps();
#else
        NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
#endif
        pid_t self_pid = getpid();
        bool needs_restart = false;
        for (NSRunningApplication *app in apps) {
            if (![app.bundleIdentifier isEqualToString:@"com.apple.dock"]) continue;
            pid_t pid = app.processIdentifier;
            if (pid <= 1 || pid == self_pid) continue;

            mach_port_t task = MACH_PORT_NULL;
            if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
                continue;
            }
            int has_loader = 0, has_devitrify = 0;
            int ok = inspect_process_images_task_ex(task, NULL, &has_devitrify, &has_loader, NULL);
            release_mach_port(&task);
            if (ok && (!has_loader || !has_devitrify)) {
                needs_restart = true;
                break;
            }
        }
        if (needs_restart) {
            const char *kill_dock[] = { "/usr/bin/killall", "Dock", NULL };
            (void)spawn_cmd_no_dyld(kill_dock, true);
        }
    }
}

static void print_dock_status(void) {
    @autoreleasepool {
#ifdef DEVITRIFY_TESTING
        NSArray *apps = dv_rl_running_apps();
#else
        NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
#endif
        pid_t self_pid = getpid();
        for (NSRunningApplication *app in apps) {
            if (![app.bundleIdentifier isEqualToString:@"com.apple.dock"]) continue;
            pid_t pid = app.processIdentifier;
            if (pid <= 1 || pid == self_pid) continue;
            mach_port_t task = MACH_PORT_NULL;
            if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
                printf("[Devitrify Status] Dock (pid %d): unable to inspect\n", (int)pid);
                return;
            }
            int has_loader = 0, has_devitrify = 0;
            int ok = inspect_process_images_task_ex(task, NULL, &has_devitrify, &has_loader, NULL);
            release_mach_port(&task);
            if (!ok) {
                printf("[Devitrify Status] Dock (pid %d): unable to inspect\n", (int)pid);
            } else if (has_loader && has_devitrify) {
                printf("[Devitrify Status] Dock (pid %d): injected\n", (int)pid);
            } else {
                printf("[Devitrify Status] Dock (pid %d): NOT injected (loader=%d core=%d)\n",
                       (int)pid, has_loader, has_devitrify);
            }
            return;
        }
    }
}

static void print_status(void) {
    if (is_safe_boot()) {
        printf("[Devitrify Status] Safe Mode active (kern.safeboot=1): all hooks automatically disabled.\n");
    }
    int sys_disabled = (access(DISABLED_FILE, F_OK) == 0);
    printf("[Devitrify Status] System-wide hooks: %s\n", sys_disabled ? "DISABLED (all hooks bypassed)" : "ENABLED");

    int injected = 0, uninjected = 0;
    scan_or_inject_running_apps(NULL, 0, &injected, &uninjected);
    printf("[Devitrify Status] Running GUI apps/services: %d injected, %d uninjected\n", injected, uninjected);
    print_dock_status();

    DIR *d = opendir(BYPASS_DIR);
    if (d) {
        struct dirent *ent;
        int count = 0;
        while ((ent = readdir(d)) != NULL) {
            if (has_suffix(ent->d_name, ".bypass")) {
                if (count == 0) printf("[Devitrify Status] Auto-bypassed processes (crash-guarded):\n");
                printf("  - %s\n", ent->d_name);
                count++;
            }
        }
        if (count == 0) {
            printf("[Devitrify Status] Auto-bypassed processes: none (0 crashes)\n");
        }
        closedir(d);
    }
}

static void print_usage(FILE *stream) {
    fprintf(stream, "Usage: devitrify-reload [--status | --enable | --disable | --login | --clear-bypass | --help]\n");
}

static bool write_all_fd(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        off += (size_t)w;
    }
    return true;
}

static void ensure_launchd_dyld_insert(void) {
    char loader_path[PATH_MAX];
    int n = snprintf(loader_path, sizeof(loader_path), "%s/libDevitrify.dylib", INSTALL_DIR);
    if (n <= 0 || (size_t)n >= sizeof(loader_path)) return;
    struct stat st;
    if (lstat(loader_path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 ||
        (st.st_mode & S_IWOTH) != 0) {
        return;
    }
    const char *setenv_argv[] = { "/bin/launchctl", "setenv", "DYLD_INSERT_LIBRARIES", loader_path, NULL };
    (void)spawn_cmd_no_dyld(setenv_argv, true);
}

int main(int argc, char **argv) {
    int mode_status = 0;
    int mode_clear_bypass = 0;
    int mode_disable = 0;
    int mode_enable = 0;
    int mode_login = 0;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) {
            print_usage(stdout);
            return 0;
        } else if (!strcmp(argv[i], "--status") || !strcmp(argv[i], "status")) {
            mode_status = 1;
        } else if (!strcmp(argv[i], "--clear-bypass") || !strcmp(argv[i], "clear-bypass")) {
            mode_clear_bypass = 1;
        } else if (!strcmp(argv[i], "--disable") || !strcmp(argv[i], "disable") || !strcmp(argv[i], "off")) {
            mode_disable = 1;
        } else if (!strcmp(argv[i], "--enable") || !strcmp(argv[i], "enable") || !strcmp(argv[i], "on")) {
            mode_enable = 1;
        } else if (!strcmp(argv[i], "--login") || !strcmp(argv[i], "login")) {
            mode_login = 1;
        } else {
            fprintf(stderr, "Error: unknown argument '%s'.\n", argv[i]);
            print_usage(stderr);
            return 2;
        }
    }

    if (mode_disable && mode_enable) {
        fprintf(stderr, "Error: --disable and --enable are mutually exclusive.\n");
        print_usage(stderr);
        return 2;
    }
    if (mode_status && (mode_disable || mode_enable || mode_login || mode_clear_bypass)) {
        fprintf(stderr, "Error: --status cannot be combined with state-modifying options.\n");
        print_usage(stderr);
        return 2;
    }

    // Pure read-only status check: never writes to disk or modifies launchd state.
    if (mode_status) {
        print_status();
        return 0;
    }

    if (is_safe_boot()) {
        printf("[Devitrify Hot-Reload] ⚠️ System booted in Safe Mode (kern.safeboot=1). Devitrify is automatically disabled.\n");
        const char *unset_argv[] = { "/bin/launchctl", "unsetenv", "DYLD_INSERT_LIBRARIES", NULL };
        (void)spawn_cmd_no_dyld(unset_argv, true);
        notify_post(NOTIFY_NAME);
        return 0;
    }

    ensure_directories();

    int rc = 1;
    // Serialize concurrent reload invocations (e.g. devitrify-agent vs devitrify-refresh)
#ifdef DEVITRIFY_TESTING
    int lock_fd = open(dv_rl_lock_file(), O_CREAT | O_RDWR | O_CLOEXEC, 0644);
    dv_rl_track_lock_fd(lock_fd);
#else
    int lock_fd = open(RELOAD_DIR "/reload.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0644);
#endif
    if (lock_fd < 0) {
        fprintf(stderr, "Error: failed to open reload lock file.\n");
        return 1;
    }
    while (flock(lock_fd, LOCK_EX) != 0) {
        if (errno != EINTR) {
            fprintf(stderr, "Error: failed to acquire reload lock.\n");
            goto cleanup;
        }
    }

    if (mode_clear_bypass) {
        clear_crash_bypasses();
        if (!mode_disable && !mode_enable && !mode_login) {
            rc = 0;
            goto cleanup;
        }
    }

    if (mode_disable) {
        int fd = open(DISABLED_FILE, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC, 0644);
        if (fd < 0) {
            fprintf(stderr, "Error: failed to create disable marker (%s).\n", DISABLED_FILE);
            goto cleanup;
        }
        const char *msg = "disabled\n";
        bool wrote = write_all_fd(fd, msg, strlen(msg));
        int close_rc = close(fd);
        if (!wrote || close_rc != 0) {
            fprintf(stderr, "Error: failed to write disable marker (%s).\n", DISABLED_FILE);
            goto cleanup;
        }
        printf("[Devitrify Hot-Reload] 🛑 System-wide disable marker set (%s).\n", DISABLED_FILE);
        purge_and_refresh_icons();
    } else if (mode_enable) {
        if (access(DISABLED_FILE, F_OK) == 0) {
            if (!move_to_trash_or_unlink(DISABLED_FILE, "devitrify-disabled") ||
                access(DISABLED_FILE, F_OK) == 0) {
                fprintf(stderr, "Error: failed to remove disable marker (%s).\n", DISABLED_FILE);
                goto cleanup;
            }
        }
        clear_crash_bypasses();
        printf("[Devitrify Hot-Reload] 🟢 System-wide hooks enabled.\n");
    }

    int is_currently_disabled = (access(DISABLED_FILE, F_OK) == 0);

    struct timeval tv;
    gettimeofday(&tv, NULL);
    char new_dylib_name[256];
    int nn = snprintf(new_dylib_name, sizeof(new_dylib_name), "DevitrifyCore.%lld_%06d.dylib",
                      (long long)tv.tv_sec, (int)tv.tv_usec);
    char new_dylib_path[PATH_MAX];
    int np = snprintf(new_dylib_path, sizeof(new_dylib_path), "%s/%s", RELOAD_DIR, new_dylib_name);
    char stage_path[PATH_MAX];
    int ns = snprintf(stage_path, sizeof(stage_path), "%s.stage.%d", new_dylib_path, (int)getpid());
    char src_core_path[PATH_MAX];
    int nc = snprintf(src_core_path, sizeof(src_core_path), "%s/DevitrifyCore.dylib", INSTALL_DIR);
    if (nn <= 0 || (size_t)nn >= sizeof(new_dylib_name) ||
        np <= 0 || (size_t)np >= sizeof(new_dylib_path) ||
        ns <= 0 || (size_t)ns >= sizeof(stage_path) ||
        nc <= 0 || (size_t)nc >= sizeof(src_core_path)) {
        fprintf(stderr, "Error: reload path exceeded PATH_MAX.\n");
        goto cleanup;
    }

    // Clone the installed DevitrifyCore.dylib into a new epoch generation via atomic staging
    // so dlopen triggers DevitrifyInit and no existing mapped dylib is ever modified in place.
    printf("[Devitrify Hot-Reload] Packaging %s...\n", new_dylib_name);
    const char *cp_argv[] = { "/bin/cp", "-f", src_core_path, stage_path, NULL };
    const char *id_argv[] = { "/usr/bin/install_name_tool", "-id", new_dylib_path, stage_path, NULL };
    const char *sign_argv[] = { "/usr/bin/codesign", "-s", "-", "-f", stage_path, NULL };
    if (spawn_cmd_no_dyld(cp_argv, false) != 0 ||
        spawn_cmd_no_dyld(id_argv, true) != 0 ||
        spawn_cmd_no_dyld(sign_argv, false) != 0 ||
        rename(stage_path, new_dylib_path) != 0) {
        unlink(stage_path);
        fprintf(stderr, "Error: failed to package %s.\n", new_dylib_name);
        goto cleanup;
    }

#ifdef DEVITRIFY_TESTING
    const char *cur_tmp = dv_rl_current_tmp_file();
#else
    const char *cur_tmp = CURRENT_FILE ".tmp";
#endif
    FILE *f = fopen(cur_tmp, "w");
    if (!f) {
        fprintf(stderr, "Error: failed to open %s.\n", cur_tmp);
        goto cleanup;
    }
    int pf = fprintf(f, "%s\n", new_dylib_path);
    int cf = fclose(f);
    if (pf <= 0 || cf != 0 || rename(cur_tmp, CURRENT_FILE) != 0) {
        unlink(cur_tmp);
        fprintf(stderr, "Error: failed to update %s.\n", CURRENT_FILE);
        goto cleanup;
    }

    clean_old_reloads(new_dylib_name);

    char * (*fn_issue)(const char *, const char *, uint32_t) =
        (char * (*)(const char *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file");
    if (fn_issue) {
        char *tok = fn_issue("com.apple.app-sandbox.read", INSTALL_DIR, 0);
        if (tok) {
            const char *setenv_argv[] = { "/bin/launchctl", "setenv", "DEVITRIFY_SANDBOX_TOKEN", tok, NULL };
            (void)spawn_cmd_no_dyld(setenv_argv, true);
            free(tok);
        }
    }

    if (!is_currently_disabled) {
        ensure_launchd_dyld_insert();
    }

    printf("[Devitrify Hot-Reload] Broadcasting notify '%s'...\n", NOTIFY_NAME);
    notify_post(NOTIFY_NAME);

    if (!is_currently_disabled) {
        int injected = 0, uninjected = 0;
        scan_or_inject_running_apps(new_dylib_path, 1, &injected, &uninjected);
        const char *kill_la[] = { "/usr/bin/killall", "LocalAuthenticationRemoteService", NULL };
        (void)spawn_cmd_no_dyld(kill_la, true);
        restart_menubar_agent();
        if (mode_login) {
            restart_iconservicesagent_only();
            ensure_dock_injected();
            restart_siri_ai();
        } else {
            purge_and_refresh_icons();
        }
        notify_post(NOTIFY_NAME);

        // Pulse AppleICUForce24HourTime across AppleTimePreferencesChangedNotification so
        // loginwindow's CFLocaleCopyCurrent() and LUIClockSettingsMonitor cache 24-hour
        // lock-screen clock formatting, while preserving and restoring the user's original
        // AppleICUForce24HourTime and FlashDateSeparators preference values verbatim.
        CFPropertyListRef prev24h = CFPreferencesCopyAppValue(CFSTR("AppleICUForce24HourTime"), kCFPreferencesAnyApplication);
        CFPreferencesSetAppValue(CFSTR("AppleICUForce24HourTime"), kCFBooleanTrue, kCFPreferencesAnyApplication);
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
        CFNotificationCenterRef dist = CFNotificationCenterGetDistributedCenter();
        if (dist) {
            CFNotificationCenterPostNotification(dist, CFSTR("AppleTimePreferencesChangedNotification"), NULL, NULL, true);
            CFNotificationCenterPostNotification(dist, CFSTR("AppleNumberPreferencesChangedNotification"), NULL, NULL, true);
        }
        usleep(120000);
        CFPreferencesSetAppValue(CFSTR("AppleICUForce24HourTime"), prev24h, kCFPreferencesAnyApplication);
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
        if (prev24h) CFRelease(prev24h);

        CFPropertyListRef prevFlash = CFPreferencesCopyAppValue(CFSTR("FlashDateSeparators"), CFSTR("com.apple.menuextra.clock"));
        Boolean flashSep = CFPreferencesGetAppBooleanValue(CFSTR("FlashDateSeparators"), CFSTR("com.apple.menuextra.clock"), NULL);
        CFPreferencesSetAppValue(CFSTR("FlashDateSeparators"), flashSep ? kCFBooleanFalse : kCFBooleanTrue, CFSTR("com.apple.menuextra.clock"));
        CFPreferencesAppSynchronize(CFSTR("com.apple.menuextra.clock"));
        usleep(50000);
        CFPreferencesSetAppValue(CFSTR("FlashDateSeparators"), prevFlash, CFSTR("com.apple.menuextra.clock"));
        CFPreferencesAppSynchronize(CFSTR("com.apple.menuextra.clock"));
        if (prevFlash) CFRelease(prevFlash);
    }

    if (is_currently_disabled) {
        printf("[Devitrify Hot-Reload] ✅ All Devitrify hooks unhooked and disabled system-wide across running apps!\n");
    } else {
        printf("[Devitrify Hot-Reload] ✅ Hot-reload & live injection complete across all running apps!\n");
    }
    rc = 0;

cleanup:
    if (lock_fd >= 0) {
        close(lock_fd);
#ifdef DEVITRIFY_TESTING
        dv_rl_track_lock_fd(-1);
#endif
    }
    return rc;
}
