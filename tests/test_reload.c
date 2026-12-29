// Hermetic unit and regression tests for src/reload.c.
// Compiles cleanly as a single Objective-C ARC translation unit:
//   env -u DYLD_INSERT_LIBRARIES clang -x objective-c -fobjc-arc -framework Cocoa \
//       -arch arm64 -O0 -g -Wall -Wextra -DDEVITRIFY_TESTING \
//       tests/test_reload.c -o build-test/test_reload

#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include "test_c_common.h"

#include <dlfcn.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_act.h>
#include <mach/thread_status.h>
#include <mach-o/dyld_images.h>
#include <notify.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

// ---- Sandbox path state ----

static char g_rl_root[PATH_MAX];
static char g_rl_home[PATH_MAX];
static char g_rl_install[PATH_MAX];
static char g_rl_reload[PATH_MAX];
static char g_rl_current[PATH_MAX];
static char g_rl_current_tmp[PATH_MAX];
static char g_rl_disabled[PATH_MAX];
static char g_rl_bypass[PATH_MAX];
static char g_rl_lock[PATH_MAX];
static char g_rl_cache_dir[PATH_MAX];
static char g_rl_user_dir[PATH_MAX];

static const char *dv_rl_install_dir(void) { return g_rl_install; }
static const char *dv_rl_reload_dir(void) { return g_rl_reload; }
static const char *dv_rl_current_file(void) { return g_rl_current; }
static const char *dv_rl_current_tmp_file(void) { return g_rl_current_tmp; }
static const char *dv_rl_disabled_file(void) { return g_rl_disabled; }
static const char *dv_rl_bypass_dir(void) { return g_rl_bypass; }
static const char *dv_rl_lock_file(void) { return g_rl_lock; }

static int g_tracked_lock_fd = -1;
static void dv_rl_track_lock_fd(int fd) {
    if (g_tracked_lock_fd >= 0 && g_tracked_lock_fd != fd) {
        close(g_tracked_lock_fd);
    }
    g_tracked_lock_fd = fd;
}
static void close_tracked_lock_fd(void) {
    if (g_tracked_lock_fd >= 0) {
        close(g_tracked_lock_fd);
        g_tracked_lock_fd = -1;
    }
}

// ---- Spy / mock state ----

static int g_safeboot_val = 0;
static int g_safeboot_err = 0;
static time_t g_boottime_sec = 1700000000;
static int g_boottime_err = 0;

static int dv_rl_sysctlbyname(const char *name, void *oldp, size_t *oldlenp,
                              void *newp, size_t newlen) {
    (void)newp;
    (void)newlen;
    if (name && strcmp(name, "kern.safeboot") == 0) {
        if (g_safeboot_err) return -1;
        if (oldp && oldlenp && *oldlenp >= sizeof(int)) {
            *(int *)oldp = g_safeboot_val;
            *oldlenp = sizeof(int);
        }
        return 0;
    }
    if (name && strcmp(name, "kern.boottime") == 0) {
        if (g_boottime_err) return -1;
        if (oldp && oldlenp && *oldlenp >= sizeof(struct timeval)) {
            struct timeval tv = { g_boottime_sec, 0 };
            memcpy(oldp, &tv, sizeof(tv));
            *oldlenp = sizeof(tv);
        }
        return 0;
    }
    return -1;
}

static pid_t g_translated_pid = -1;
static pid_t g_sysctl_err_pid = -1;

static int dv_rl_sysctl(int *mib, u_int namelen, void *oldp, size_t *oldlenp,
                        void *newp, size_t newlen) {
    (void)newp;
    (void)newlen;
    if (namelen == 4 && mib[0] == CTL_KERN && mib[1] == KERN_PROC && mib[2] == KERN_PROC_PID) {
        pid_t pid = mib[3];
        if (pid == g_sysctl_err_pid) return -1;
        if (oldp && oldlenp && *oldlenp >= sizeof(struct kinfo_proc)) {
            struct kinfo_proc kp;
            memset(&kp, 0, sizeof(kp));
            if (pid == g_translated_pid) {
                kp.kp_proc.p_flag = P_TRANSLATED;
            }
            memcpy(oldp, &kp, sizeof(kp));
            *oldlenp = sizeof(kp);
            return 0;
        }
    }
    return -1;
}

// ---- posix_spawn spy (verifies direct argv execution without shell) ----

#define MAX_SPAWN_RECORDS 64
#define MAX_SPAWN_ARGS 8

static int g_spawn_calls = 0;
static int g_spawn_argc[MAX_SPAWN_RECORDS];
static char g_spawn_argv[MAX_SPAWN_RECORDS][MAX_SPAWN_ARGS][512];
static char g_spawn_joined[MAX_SPAWN_RECORDS][2048];
static bool g_spawn_quiet[MAX_SPAWN_RECORDS];
static int g_spawn_mv_ret = 0;
static int g_spawn_mv_actually_unlink = 0;
static int g_spawn_cp_ret = 0;
static int g_spawn_id_ret = 0;
static int g_spawn_sign_ret = 0;
static int g_spawn_killall_siri_ret = 0;
static int g_spawn_killall_mba_ret = 0;
static int g_spawn_create_stage = 1;
static char g_last_stage_path[PATH_MAX];

static void (*g_spawn_hook)(const char *const argv[]) = NULL;

static int dv_rl_spawn_cmd(const char *const argv[], bool quiet) {
    if (!argv || !argv[0]) return -1;
    int idx = g_spawn_calls;
    g_spawn_calls++;
    if (idx < MAX_SPAWN_RECORDS) {
        g_spawn_joined[idx][0] = '\0';
        g_spawn_quiet[idx] = quiet;
        int c = 0;
        for (; argv[c] != NULL && c < MAX_SPAWN_ARGS; c++) {
            strlcpy(g_spawn_argv[idx][c], argv[c], sizeof(g_spawn_argv[idx][c]));
            if (c > 0) strlcat(g_spawn_joined[idx], " ", sizeof(g_spawn_joined[idx]));
            strlcat(g_spawn_joined[idx], argv[c], sizeof(g_spawn_joined[idx]));
        }
        g_spawn_argc[idx] = c;
    }
    if (g_spawn_hook) {
        g_spawn_hook(argv);
    }

    if (strcmp(argv[0], "/bin/mv") == 0) {
        if (g_spawn_mv_ret == 0 && g_spawn_mv_actually_unlink && argv[2]) {
            unlink(argv[2]);
        }
        return g_spawn_mv_ret;
    }
    if (strcmp(argv[0], "/bin/cp") == 0) {
        if (argv[3]) {
            strlcpy(g_last_stage_path, argv[3], sizeof(g_last_stage_path));
        }
        if (g_spawn_cp_ret != 0) return g_spawn_cp_ret;
        if (g_spawn_create_stage && argv[3]) {
            FILE *f = fopen(argv[3], "w");
            if (f) {
                fputs("STAGED_CORE", f);
                fclose(f);
            }
        }
        return 0;
    }
    if (strcmp(argv[0], "/usr/bin/install_name_tool") == 0) {
        return g_spawn_id_ret;
    }
    if (strcmp(argv[0], "/usr/bin/codesign") == 0) {
        return g_spawn_sign_ret;
    }
    if (strcmp(argv[0], "/usr/bin/killall") == 0 && argv[1] && strcmp(argv[1], "Siri AI") == 0) {
        return g_spawn_killall_siri_ret;
    }
    if (strcmp(argv[0], "/usr/bin/killall") == 0 && argv[1] && strcmp(argv[1], "MenuBarAgent") == 0) {
        return g_spawn_killall_mba_ret;
    }
    return 0;
}

#define MAX_NOTIFY_RECORDS 16
static int g_notify_calls = 0;
static char g_last_notify[128];
static char g_notify_names[MAX_NOTIFY_RECORDS][128];

static uint32_t dv_rl_notify_post(const char *name) {
    int idx = g_notify_calls;
    g_notify_calls++;
    if (name) {
        strlcpy(g_last_notify, name, sizeof(g_last_notify));
        if (idx < MAX_NOTIFY_RECORDS) {
            strlcpy(g_notify_names[idx], name, sizeof(g_notify_names[idx]));
        }
    }
    return NOTIFY_STATUS_OK;
}

static int g_usleep_calls = 0;
static void (*g_usleep_hook)(int call_num, useconds_t usec) = NULL;
static int dv_rl_usleep(useconds_t usec) {
    g_usleep_calls++;
    if (g_usleep_hook) {
        g_usleep_hook(g_usleep_calls, usec);
    }
    return 0;
}

static int g_confstr_cache_empty = 0;
static int g_confstr_user_empty = 0;

static size_t dv_rl_confstr(int name, char *buf, size_t len) {
    const char *src = NULL;
    if (name == _CS_DARWIN_USER_CACHE_DIR) {
        if (g_confstr_cache_empty) return 0;
        src = g_rl_cache_dir;
    } else if (name == _CS_DARWIN_USER_DIR) {
        if (g_confstr_user_empty) return 0;
        src = g_rl_user_dir;
    }
    if (!src) return 0;
    size_t need = strlen(src) + 1;
    if (buf && len > 0) strlcpy(buf, src, len);
    return need;
}

// ---- Fake IconServices ObjC classes for safe warmup_iconservicesagent_synchronously ----

static int g_icon_mgr_shared_calls = 0;
static int g_icon_mgr_init_calls = 0;
static int g_icon_mgr_shared_throw = 0;
static int g_icon_prepare_calls = 0;
static int g_icon_image_calls = 0;
static int g_desc_return_nil = 0;
static int g_objc_missing_icon_classes = 0;

@interface DVFakeISIconManager : NSObject
+ (id)sharedInstance;
- (id)_init;
@end
@implementation DVFakeISIconManager
+ (id)sharedInstance {
    g_icon_mgr_shared_calls++;
    if (g_icon_mgr_shared_throw) {
        @throw [NSException exceptionWithName:@"DVTestEx" reason:@"test" userInfo:nil];
    }
    static DVFakeISIconManager *s = nil;
    if (!s) s = [DVFakeISIconManager new];
    return s;
}
- (id)_init {
    g_icon_mgr_init_calls++;
    return self;
}
@end

@interface DVFakeISImageDescriptor : NSObject
- (id)initWithSize:(CGSize)size scale:(double)scale;
@end
@implementation DVFakeISImageDescriptor
- (id)initWithSize:(CGSize)size scale:(double)scale {
    (void)size;
    (void)scale;
    if (g_desc_return_nil) return nil;
    return [super init];
}
@end

// Model real macOS IconServices ISIcon class cluster:
// ISIcon itself does NOT implement -initWithURL:; +[ISIcon alloc] returns an
// ISIconFactory placeholder whose -initWithURL: returns a concrete ISBundleIcon.
@interface DVFakeISBundleIcon : NSObject
- (void)prepareImagesForImageDescriptors:(NSArray *)descs;
- (id)imageForImageDescriptor:(id)desc;
@end
@implementation DVFakeISBundleIcon
- (void)prepareImagesForImageDescriptors:(NSArray *)descs {
    (void)descs;
    g_icon_prepare_calls++;
}
- (id)imageForImageDescriptor:(id)desc {
    (void)desc;
    g_icon_image_calls++;
    return self;
}
@end

@interface DVFakeISIconFactory : NSObject
- (id)initWithURL:(NSURL *)url;
@end
@implementation DVFakeISIconFactory
- (id)initWithURL:(NSURL *)url {
    (void)url;
    id bundleIcon = [DVFakeISBundleIcon new];
    return bundleIcon;
}
@end

@interface DVFakeISIcon : NSObject
@end
@implementation DVFakeISIcon
+ (instancetype)alloc {
    return (id)[DVFakeISIconFactory alloc];
}
@end

static int g_dlopen_calls = 0;
static int g_dlopen_fail = 0;
static void *dv_rl_dlopen(const char *path, int mode) {
    (void)path;
    (void)mode;
    g_dlopen_calls++;
    return g_dlopen_fail ? NULL : (void *)0x1111;
}

static Class dv_rl_objc_getClass(const char *name) {
    if (!name) return Nil;
    if (strcmp(name, "ISIconManager") == 0) return [DVFakeISIconManager class];
    if (g_objc_missing_icon_classes) return Nil;
    if (strcmp(name, "ISIcon") == 0) return [DVFakeISIcon class];
    if (strcmp(name, "ISImageDescriptor") == 0) return [DVFakeISImageDescriptor class];
    return Nil;
}

static int g_issue_sandbox_token = 1; // 1=normal, 2=oversized, 0=NULL, -1=dlsym NULL
static int g_sandbox_issue_calls = 0;
static const char *g_dlsym_null_sym = NULL;

static char *fake_sandbox_extension_issue_file(const char *ext_class, const char *path, uint32_t flags) {
    (void)ext_class;
    (void)path;
    (void)flags;
    g_sandbox_issue_calls++;
    if (g_issue_sandbox_token == 0) return NULL;
    if (g_issue_sandbox_token == 2) {
        char *big = malloc(5000);
        if (big) {
            memset(big, 'T', 4999);
            big[4999] = '\0';
        }
        return big;
    }
    return strdup("FAKE_SANDBOX_TOKEN_VALUE");
}

static void *dv_rl_dlsym(void *handle, const char *symbol) {
    (void)handle;
    if (!symbol) return NULL;
    if (g_dlsym_null_sym && strcmp(symbol, g_dlsym_null_sym) == 0) return NULL;
    if (strcmp(symbol, "sandbox_extension_issue_file") == 0) {
        return g_issue_sandbox_token >= 0 ? (void *)fake_sandbox_extension_issue_file : NULL;
    }
    if (strcmp(symbol, "_pthread_set_self") == 0) return (void *)0x100001000ULL;
    if (strcmp(symbol, "pthread_create_from_mach_thread") == 0) return (void *)0x100001008ULL;
    if (strcmp(symbol, "thread_switch") == 0) return (void *)0x100001010ULL;
    if (strcmp(symbol, "pthread_self") == 0) return (void *)0x100001018ULL;
    if (strcmp(symbol, "dlopen") == 0) return (void *)0x100001020ULL;
    if (strcmp(symbol, "pthread_detach") == 0) return (void *)0x100001028ULL;
    if (strcmp(symbol, "sandbox_extension_consume") == 0) return (void *)0x100001030ULL;
    return NULL;
}

// ---- Mock Mach VM + thread layer with port & VM accounting ----

typedef struct {
    pid_t pid;
    int task_for_pid_fail;
    int task_info_fail;
    int read_infos_fail;
    int info_array_null;
    uint32_t info_count;
    uintptr_t shared_cache_slide;
    uint8_t shared_cache_uuid[16];
    const char *images[8];
    int image_page_4k_fallback[8];
    int image_read_fail_all[8];
    int image_straddle_tail[8];
} mock_proc_t;

static mock_proc_t g_mock_procs[16];
static int g_mock_proc_count = 0;

static int g_self_task_info_fail = 0;
static int g_self_read_infos_fail = 0;
static uintptr_t g_self_slide = 0x10000000ULL;
static uint8_t g_self_uuid[16] = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

static int g_task_for_pid_calls = 0;
static int g_ports_live = 0;
static int g_port_dealloc_calls = 0;
static int g_port_invalid_name_violations = 0;

typedef struct {
    mach_port_name_t name;
    int urefs;
} mock_port_entry_t;

#define MAX_MOCK_PORTS 64
static mock_port_entry_t g_port_table[MAX_MOCK_PORTS];
static uint32_t g_thread_port_seq = 0;

static void mock_port_acquire(mach_port_name_t name) {
    for (int i = 0; i < MAX_MOCK_PORTS; i++) {
        if (g_port_table[i].name == name && g_port_table[i].urefs > 0) {
            g_port_table[i].urefs++;
            g_ports_live++;
            return;
        }
    }
    for (int i = 0; i < MAX_MOCK_PORTS; i++) {
        if (g_port_table[i].urefs == 0) {
            g_port_table[i].name = name;
            g_port_table[i].urefs = 1;
            g_ports_live++;
            return;
        }
    }
    DV_FAILF("mock port table overflow for port 0x%x", name);
}

static bool mock_port_consume(mach_port_name_t name, const char *op) {
    if (name == MACH_PORT_NULL) {
        g_port_invalid_name_violations++;
        DV_FAILF("EXC_GUARD INVALID_NAME: %s(MACH_PORT_NULL)", op);
        return false;
    }
    for (int i = 0; i < MAX_MOCK_PORTS; i++) {
        if (g_port_table[i].name == name && g_port_table[i].urefs > 0) {
            g_port_table[i].urefs--;
            if (g_port_table[i].urefs == 0) {
                g_port_table[i].name = MACH_PORT_NULL;
            }
            g_ports_live--;
            return true;
        }
    }
    g_port_invalid_name_violations++;
    DV_FAILF("EXC_GUARD INVALID_NAME: %s on unallocated/already-released mach port 0x%x", op, name);
    return false;
}

static bool mock_port_is_live(mach_port_name_t name) {
    if (name == MACH_PORT_NULL) return false;
    for (int i = 0; i < MAX_MOCK_PORTS; i++) {
        if (g_port_table[i].name == name && g_port_table[i].urefs > 0) {
            return true;
        }
    }
    return false;
}

static int g_vm_regions_live = 0;
static int g_vm_alloc_fail_on_call = 0;
static int g_vm_alloc_calls = 0;
static int g_vm_write_fail = 0;
static int g_vm_protect_fail = 0;
static int g_thread_create_fail = 0;
static int g_thread_convert_fail = 0;
static int g_thread_set_state_calls = 0;
static int g_thread_set_state_fail = 0;
static int g_thread_resume_calls = 0;
static int g_thread_resume_fail = 0;
static int g_thread_terminate_calls = 0;
static kern_return_t g_thread_terminate_ret = KERN_SUCCESS;
static uint64_t g_inject_res[3] = { 1, 0xdeadbeefULL, 1 };
static int g_inject_res_after_polls = 1;
static int g_inject_mach_done_after_polls = 1;
static int g_inject_poll_count = 0;
static uint8_t g_captured_remote_page[0x4000] __attribute__((aligned(8)));
static int g_captured_remote_page_valid = 0;

#define MOCK_REMOTE_PAGE_ADDR  0x0000000200000000ULL
#define MOCK_REMOTE_STACK_ADDR 0x0000000300000000ULL
#define MOCK_INFOS_ADDR        0x0000000400000000ULL
#define MOCK_SELF_INFOS_ADDR   0x0000000410000000ULL
#define MOCK_ARRAY_ADDR        0x0000000500000000ULL
#define MOCK_STR_BASE_ADDR     0x0000000600000000ULL
#define MOCK_STR_SLOT_SIZE     0x8000ULL
#define MOCK_TASK_BASE         0x5000U
#define MOCK_THREAD_BASE       0x9900U

static mock_proc_t *find_mock_proc_by_pid(pid_t pid) {
    for (int i = 0; i < g_mock_proc_count; i++) {
        if (g_mock_procs[i].pid == pid) return &g_mock_procs[i];
    }
    return NULL;
}

static mock_proc_t *find_mock_proc_by_task(mach_port_t task) {
    if (task < MOCK_TASK_BASE) return NULL;
    int idx = (int)(task - MOCK_TASK_BASE);
    if (idx < 0 || idx >= g_mock_proc_count) return NULL;
    return &g_mock_procs[idx];
}

static kern_return_t dv_rl_task_for_pid(mach_port_name_t target_tport, int pid, mach_port_name_t *t) {
    (void)target_tport;
    g_task_for_pid_calls++;
    mock_proc_t *mp = find_mock_proc_by_pid((pid_t)pid);
    if (!mp || mp->task_for_pid_fail) return KERN_FAILURE;
    int idx = (int)(mp - g_mock_procs);
    *t = MOCK_TASK_BASE + (mach_port_name_t)idx;
    mock_port_acquire(*t);
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_mach_port_deallocate(ipc_space_t task, mach_port_name_t name) {
    (void)task;
    g_port_dealloc_calls++;
    if (!mock_port_consume(name, "mach_port_deallocate")) {
        return KERN_INVALID_NAME;
    }
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_task_info(task_name_t target_task, task_flavor_t flavor,
                                     task_info_t task_info_out, mach_msg_type_number_t *cnt) {
    if (flavor != TASK_DYLD_INFO) return KERN_FAILURE;
    if (target_task == mach_task_self()) {
        if (g_self_task_info_fail) return KERN_FAILURE;
        struct task_dyld_info *di = (struct task_dyld_info *)task_info_out;
        memset(di, 0, sizeof(*di));
        di->all_image_info_addr = MOCK_SELF_INFOS_ADDR;
        *cnt = TASK_DYLD_INFO_COUNT;
        return KERN_SUCCESS;
    }
    mock_proc_t *mp = find_mock_proc_by_task(target_task);
    if (!mp || mp->task_info_fail) return KERN_FAILURE;
    struct task_dyld_info *di = (struct task_dyld_info *)task_info_out;
    memset(di, 0, sizeof(*di));
    di->all_image_info_addr = MOCK_INFOS_ADDR;
    *cnt = TASK_DYLD_INFO_COUNT;
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_mach_vm_read_overwrite(vm_map_read_t target_task, mach_vm_address_t address,
                                                  mach_vm_size_t size, mach_vm_address_t data,
                                                  mach_vm_size_t *outsize) {
    if (target_task == mach_task_self() && address == MOCK_SELF_INFOS_ADDR) {
        if (g_self_read_infos_fail) return KERN_FAILURE;
        struct dyld_all_image_infos infos;
        memset(&infos, 0, sizeof(infos));
        infos.sharedCacheSlide = g_self_slide;
        memcpy(infos.sharedCacheUUID, g_self_uuid, sizeof(g_self_uuid));
        size_t cp = size < sizeof(infos) ? (size_t)size : sizeof(infos);
        memcpy((void *)data, &infos, cp);
        if (outsize) *outsize = cp;
        return KERN_SUCCESS;
    }

    mock_proc_t *mp = find_mock_proc_by_task(target_task);
    if (!mp) return KERN_FAILURE;

    if (address == MOCK_INFOS_ADDR) {
        if (mp->read_infos_fail) return KERN_FAILURE;
        struct dyld_all_image_infos infos;
        memset(&infos, 0, sizeof(infos));
        infos.infoArrayCount = mp->info_count;
        infos.infoArray = mp->info_array_null ? NULL : (const struct dyld_image_info *)MOCK_ARRAY_ADDR;
        infos.sharedCacheSlide = mp->shared_cache_slide;
        memcpy(infos.sharedCacheUUID, mp->shared_cache_uuid, sizeof(mp->shared_cache_uuid));
        size_t cp = size < sizeof(infos) ? (size_t)size : sizeof(infos);
        memcpy((void *)data, &infos, cp);
        if (outsize) *outsize = cp;
        return KERN_SUCCESS;
    }
    if (address == MOCK_ARRAY_ADDR) {
        if (mp->info_array_null) return KERN_INVALID_ADDRESS;
        uint32_t count = (uint32_t)(size / sizeof(struct dyld_image_info));
        struct dyld_image_info *dst = (struct dyld_image_info *)data;
        memset(dst, 0, (size_t)size);
        for (uint32_t i = 0; i < count; i++) {
            if (i < 8 && mp->images[i] != NULL) {
                uint64_t off = mp->image_straddle_tail[i] ? 0x3ff4ULL : 0x100ULL;
                dst[i].imageFilePath = (const char *)(MOCK_STR_BASE_ADDR + ((uint64_t)i * MOCK_STR_SLOT_SIZE) + off);
            } else {
                dst[i].imageFilePath = NULL;
            }
        }
        if (outsize) *outsize = size;
        return KERN_SUCCESS;
    }
    if (address >= MOCK_STR_BASE_ADDR && address < MOCK_STR_BASE_ADDR + 8 * MOCK_STR_SLOT_SIZE) {
        uint64_t idx = (address - MOCK_STR_BASE_ADDR) / MOCK_STR_SLOT_SIZE;
        if (idx >= 8 || !mp->images[idx]) return KERN_INVALID_ADDRESS;
        if (mp->image_read_fail_all[idx]) return KERN_INVALID_ADDRESS;
        if (mp->image_page_4k_fallback[idx] && size > 0x1000) {
            // Simulate first 16KB-aligned read failing so read_remote_cstring retries at 4KB granularity.
            return KERN_INVALID_ADDRESS;
        }
        uint64_t start_addr = MOCK_STR_BASE_ADDR + (idx * MOCK_STR_SLOT_SIZE) +
                              (mp->image_straddle_tail[idx] ? 0x3ff4ULL : 0x100ULL);
        if (address < start_addr) return KERN_INVALID_ADDRESS;
        size_t str_off = (size_t)(address - start_addr);
        size_t slen = strlen(mp->images[idx]) + 1;
        if (str_off >= slen) return KERN_INVALID_ADDRESS;
        size_t avail = slen - str_off;
        size_t cp = avail < (size_t)size ? avail : (size_t)size;
        memcpy((void *)data, mp->images[idx] + str_off, cp);
        if (outsize) *outsize = cp;
        return KERN_SUCCESS;
    }
    if (address == MOCK_REMOTE_STACK_ADDR) {
        g_inject_poll_count++;
        uint64_t out[3] = { 0, 0, 0 };
        if (g_inject_mach_done_after_polls > 0 && g_inject_poll_count >= g_inject_mach_done_after_polls) {
            out[2] = g_inject_res[2];
        }
        if (g_inject_res_after_polls > 0 && g_inject_poll_count >= g_inject_res_after_polls) {
            out[0] = g_inject_res[0];
            out[1] = g_inject_res[1];
        }
        size_t cp = size < sizeof(out) ? (size_t)size : sizeof(out);
        memcpy((void *)data, out, cp);
        if (outsize) *outsize = cp;
        return KERN_SUCCESS;
    }
    return KERN_INVALID_ADDRESS;
}

static kern_return_t dv_rl_mach_vm_allocate(vm_map_t target, mach_vm_address_t *address,
                                            mach_vm_size_t size, int flags) {
    (void)target;
    (void)flags;
    g_vm_alloc_calls++;
    if (g_vm_alloc_fail_on_call == g_vm_alloc_calls) return KERN_NO_SPACE;
    *address = (size == 0x4000) ? MOCK_REMOTE_PAGE_ADDR : MOCK_REMOTE_STACK_ADDR;
    g_vm_regions_live++;
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_mach_vm_deallocate(vm_map_t target, mach_vm_address_t address,
                                              mach_vm_size_t size) {
    (void)target;
    (void)address;
    (void)size;
    g_vm_regions_live--;
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_mach_vm_write(vm_map_t target_task, mach_vm_address_t address,
                                         vm_offset_t data, mach_msg_type_number_t dataCnt) {
    (void)target_task;
    if (g_vm_write_fail) return KERN_PROTECTION_FAILURE;
    if (address == MOCK_REMOTE_PAGE_ADDR && dataCnt == sizeof(g_captured_remote_page)) {
        memcpy(g_captured_remote_page, (const void *)data, dataCnt);
        g_captured_remote_page_valid = 1;
    }
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_mach_vm_protect(vm_map_t target_task, mach_vm_address_t address,
                                           mach_vm_size_t size, boolean_t set_maximum,
                                           vm_prot_t new_protection) {
    (void)target_task;
    (void)address;
    (void)size;
    (void)set_maximum;
    (void)new_protection;
    return g_vm_protect_fail ? KERN_PROTECTION_FAILURE : KERN_SUCCESS;
}

static kern_return_t dv_rl_thread_create(task_t parent_task, thread_act_t *child_act) {
    (void)parent_task;
    if (g_thread_create_fail) return KERN_FAILURE;
    *child_act = MOCK_THREAD_BASE + (++g_thread_port_seq);
    mock_port_acquire(*child_act);
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_thread_convert_thread_state(
    thread_act_t thread, int direction, thread_state_flavor_t flavor,
    thread_state_t in_state, mach_msg_type_number_t in_stateCnt,
    thread_state_t out_state, mach_msg_type_number_t *out_stateCnt) {
    (void)thread;
    (void)direction;
    (void)flavor;
    if (g_thread_convert_fail) return KERN_FAILURE;
    memcpy(out_state, in_state, in_stateCnt * sizeof(natural_t));
    if (out_stateCnt) *out_stateCnt = in_stateCnt;
    return KERN_SUCCESS;
}

static kern_return_t dv_rl_thread_set_state(thread_act_t target_act, thread_state_flavor_t flavor,
                                            thread_state_t new_state, mach_msg_type_number_t cnt) {
    (void)target_act;
    (void)flavor;
    (void)new_state;
    (void)cnt;
    g_thread_set_state_calls++;
    return g_thread_set_state_fail ? KERN_FAILURE : KERN_SUCCESS;
}

static kern_return_t dv_rl_thread_resume(thread_act_t target_act) {
    (void)target_act;
    g_thread_resume_calls++;
    return g_thread_resume_fail ? KERN_FAILURE : KERN_SUCCESS;
}

// Models exact XNU thread_terminate() MIG semantics (thread_act_consume_ref_t /
// MACH_MSG_TYPE_MOVE_SEND): when the message is sent (KERN_SUCCESS, KERN_TERMINATED),
// the kernel consumes the caller's send right. When the send fails before transfer
// (e.g. MACH_SEND_INVALID_DEST), the port name remains live in the caller's IPC space.
static kern_return_t dv_rl_thread_terminate(thread_act_t target_act) {
    g_thread_terminate_calls++;
    if (g_thread_terminate_ret == MACH_SEND_INVALID_DEST ||
        g_thread_terminate_ret == MACH_SEND_INTERRUPTED ||
        g_thread_terminate_ret == MACH_SEND_TIMED_OUT ||
        g_thread_terminate_ret == MACH_SEND_NO_BUFFER) {
        if (!mock_port_is_live(target_act)) {
            g_port_invalid_name_violations++;
            DV_FAILF("EXC_GUARD INVALID_NAME: thread_terminate on invalid port 0x%x", target_act);
            return KERN_INVALID_NAME;
        }
        return g_thread_terminate_ret;
    }
    if (!mock_port_consume(target_act, "thread_terminate")) {
        return KERN_INVALID_NAME;
    }
    return g_thread_terminate_ret;
}

// ---- Mock CFPreferences & Distributed Notification Center ----

static int g_cfpref_copy_calls = 0;
static int g_cfpref_set_calls = 0;
static int g_cfpref_sync_calls = 0;
static CFPropertyListRef g_pref_24h_value = NULL;
static CFPropertyListRef g_pref_flash_value = NULL;
static int g_cfdist_post_calls = 0;

static CFPropertyListRef dv_rl_CFPreferencesCopyAppValue(CFStringRef key, CFStringRef appID) {
    (void)appID;
    g_cfpref_copy_calls++;
    if (key && CFEqual(key, CFSTR("AppleICUForce24HourTime"))) {
        return g_pref_24h_value ? CFRetain(g_pref_24h_value) : NULL;
    }
    if (key && CFEqual(key, CFSTR("FlashDateSeparators"))) {
        return g_pref_flash_value ? CFRetain(g_pref_flash_value) : NULL;
    }
    return NULL;
}

static void dv_rl_CFPreferencesSetAppValue(CFStringRef key, CFPropertyListRef value, CFStringRef appID) {
    (void)appID;
    g_cfpref_set_calls++;
    if (key && CFEqual(key, CFSTR("AppleICUForce24HourTime"))) {
        g_pref_24h_value = value;
    } else if (key && CFEqual(key, CFSTR("FlashDateSeparators"))) {
        g_pref_flash_value = value;
    }
}

static Boolean dv_rl_CFPreferencesAppSynchronize(CFStringRef appID) {
    (void)appID;
    g_cfpref_sync_calls++;
    return true;
}

static Boolean dv_rl_CFPreferencesGetAppBooleanValue(CFStringRef key, CFStringRef appID, Boolean *exists) {
    (void)appID;
    if (key && CFEqual(key, CFSTR("FlashDateSeparators"))) {
        if (g_pref_flash_value != NULL) {
            if (exists) *exists = true;
            return CFEqual(g_pref_flash_value, kCFBooleanTrue);
        }
    }
    if (exists) *exists = false;
    return false;
}

static CFNotificationCenterRef dv_rl_CFNotificationCenterGetDistributedCenter(void) {
    return (CFNotificationCenterRef)(uintptr_t)0xCAFE;
}

static void dv_rl_CFNotificationCenterPostNotification(
    CFNotificationCenterRef center, CFNotificationName name, const void *object,
    CFDictionaryRef userInfo, Boolean deliverImmediately) {
    (void)center;
    (void)name;
    (void)object;
    (void)userInfo;
    (void)deliverImmediately;
    g_cfdist_post_calls++;
}

// ---- Fake NSRunningApplication ----

@interface DVFakeRunningApp : NSObject
@property (nonatomic, assign) pid_t processIdentifier;
@property (nonatomic, strong) NSURL *bundleURL;
@property (nonatomic, assign) NSApplicationActivationPolicy activationPolicy;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, strong) NSURL *executableURL;
@property (nonatomic, copy) NSString *localizedName;
@end
@implementation DVFakeRunningApp
@end

static NSArray *g_fake_apps = nil;
static NSArray *dv_rl_running_apps(void) {
    return g_fake_apps ?: @[];
}

// ---- Include production source under DEVITRIFY_TESTING ----
#include "../src/reload.c"
#undef main

// ---- Helpers ----

static void rm_rf_temp(const char *path) {
    DIR *d = opendir(path);
    if (!d) {
        unlink(path);
        return;
    }
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        char child[PATH_MAX];
        snprintf(child, sizeof(child), "%s/%s", path, ent->d_name);
        struct stat st;
        if (lstat(child, &st) == 0 && S_ISDIR(st.st_mode)) {
            rm_rf_temp(child);
        } else {
            unlink(child);
        }
    }
    closedir(d);
    rmdir(path);
}

static void write_file(const char *path, const char *content) {
    FILE *f = fopen(path, "w");
    if (f) {
        fputs(content, f);
        fclose(f);
    }
}

static void reset_rl_state(void) {
    close_tracked_lock_fd();
    g_safeboot_val = 0;
    g_safeboot_err = 0;
    g_boottime_sec = 1700000000;
    g_boottime_err = 0;
    g_translated_pid = -1;
    g_sysctl_err_pid = -1;
    g_spawn_calls = 0;
    memset(g_spawn_argc, 0, sizeof(g_spawn_argc));
    memset(g_spawn_argv, 0, sizeof(g_spawn_argv));
    memset(g_spawn_joined, 0, sizeof(g_spawn_joined));
    memset(g_spawn_quiet, 0, sizeof(g_spawn_quiet));
    g_spawn_mv_ret = 0;
    g_spawn_mv_actually_unlink = 0;
    g_spawn_cp_ret = 0;
    g_spawn_id_ret = 0;
    g_spawn_sign_ret = 0;
    g_spawn_killall_siri_ret = 0;
    g_spawn_killall_mba_ret = 0;
    g_spawn_create_stage = 1;
    g_last_stage_path[0] = '\0';
    g_spawn_hook = NULL;
    g_notify_calls = 0;
    g_last_notify[0] = '\0';
    memset(g_notify_names, 0, sizeof(g_notify_names));
    g_usleep_calls = 0;
    g_usleep_hook = NULL;
    g_confstr_cache_empty = 0;
    g_confstr_user_empty = 0;
    g_icon_mgr_shared_calls = 0;
    g_icon_mgr_init_calls = 0;
    g_icon_mgr_shared_throw = 0;
    g_icon_prepare_calls = 0;
    g_icon_image_calls = 0;
    g_desc_return_nil = 0;
    g_objc_missing_icon_classes = 0;
    g_dlopen_calls = 0;
    g_dlopen_fail = 0;
    g_issue_sandbox_token = 1;
    g_sandbox_issue_calls = 0;
    g_dlsym_null_sym = NULL;
    g_mock_proc_count = 0;
    memset(g_mock_procs, 0, sizeof(g_mock_procs));
    g_self_task_info_fail = 0;
    g_self_read_infos_fail = 0;
    g_self_slide = 0x10000000ULL;
    for (int i = 0; i < 16; i++) g_self_uuid[i] = (uint8_t)(i + 1);
    g_task_for_pid_calls = 0;
    g_ports_live = 0;
    g_port_dealloc_calls = 0;
    g_port_invalid_name_violations = 0;
    memset(g_port_table, 0, sizeof(g_port_table));
    g_thread_port_seq = 0;
    g_vm_regions_live = 0;
    g_vm_alloc_fail_on_call = 0;
    g_vm_alloc_calls = 0;
    g_vm_write_fail = 0;
    g_vm_protect_fail = 0;
    g_thread_create_fail = 0;
    g_thread_convert_fail = 0;
    g_thread_set_state_calls = 0;
    g_thread_set_state_fail = 0;
    g_thread_resume_calls = 0;
    g_thread_resume_fail = 0;
    g_thread_terminate_calls = 0;
    g_thread_terminate_ret = KERN_SUCCESS;
    g_inject_res[0] = 1;
    g_inject_res[1] = 0xdeadbeefULL;
    g_inject_res[2] = 1;
    g_inject_res_after_polls = 1;
    g_inject_mach_done_after_polls = 1;
    g_inject_poll_count = 0;
    g_captured_remote_page_valid = 0;
    g_cfpref_copy_calls = 0;
    g_cfpref_set_calls = 0;
    g_cfpref_sync_calls = 0;
    g_pref_24h_value = NULL;
    g_pref_flash_value = NULL;
    g_cfdist_post_calls = 0;
    g_fake_apps = @[];

    // Re-create clean sandbox dirs under g_rl_root
    rm_rf_temp(g_rl_install);
    rm_rf_temp(g_rl_home);
    rm_rf_temp(g_rl_cache_dir);
    rm_rf_temp(g_rl_user_dir);
    mkdir(g_rl_home, 0755);
    char trash_dir[PATH_MAX];
    snprintf(trash_dir, sizeof(trash_dir), "%s/.Trash", g_rl_home);
    mkdir(trash_dir, 0755);
    mkdir(g_rl_cache_dir, 0755);
    mkdir(g_rl_user_dir, 0755);
    setenv("HOME", g_rl_home, 1);
    ensure_directories();
}

static DVFakeRunningApp *make_app(pid_t pid, NSString *bundlePath,
                                  NSApplicationActivationPolicy policy,
                                  NSString *bid, NSString *exePath, NSString *locName) {
    DVFakeRunningApp *a = [DVFakeRunningApp new];
    a.processIdentifier = pid;
    a.bundleURL = bundlePath ? [NSURL fileURLWithPath:bundlePath] : nil;
    a.activationPolicy = policy;
    a.bundleIdentifier = bid;
    a.executableURL = exePath ? [NSURL fileURLWithPath:exePath] : nil;
    a.localizedName = locName;
    return a;
}

static void assert_no_shell_spawned(void) {
    int limit = g_spawn_calls < MAX_SPAWN_RECORDS ? g_spawn_calls : MAX_SPAWN_RECORDS;
    for (int i = 0; i < limit; i++) {
        DV_ASSERT(strcmp(g_spawn_argv[i][0], "/bin/sh") != 0);
        DV_ASSERT(strcmp(g_spawn_argv[i][0], "sh") != 0);
        DV_ASSERT(strcmp(g_spawn_argv[i][0], "/bin/bash") != 0);
    }
}

static void assert_never_killed_launchpad(void) {
    int limit = g_spawn_calls < MAX_SPAWN_RECORDS ? g_spawn_calls : MAX_SPAWN_RECORDS;
    for (int i = 0; i < limit; i++) {
        if (strcmp(g_spawn_argv[i][0], "/usr/bin/killall") == 0) {
            for (int a = 1; a < g_spawn_argc[i]; a++) {
                DV_ASSERT(strcmp(g_spawn_argv[i][a], "Launchpad") != 0);
            }
        }
    }
}

static int count_notify_name(const char *name) {
    int count = 0;
    int limit = g_notify_calls < MAX_NOTIFY_RECORDS ? g_notify_calls : MAX_NOTIFY_RECORDS;
    for (int i = 0; i < limit; i++) {
        if (strcmp(g_notify_names[i], name) == 0) count++;
    }
    return count;
}

// ---- Unit & Regression Tests ----

static void test_safe_boot_strip_ptr_and_helpers(void) {
    reset_rl_state();
    DV_ASSERT_EQ(0, is_safe_boot());
    g_safeboot_val = 1;
    DV_ASSERT_EQ(1, is_safe_boot());
    g_safeboot_err = 1;
    DV_ASSERT_EQ(0, is_safe_boot());

    uintptr_t stripped = strip_ptr((const void *)0xffff000012345678ULL);
    DV_ASSERT_UEQ(0x0000000012345678ULL, stripped);

    // has_suffix strict checks
    DV_ASSERT_EQ(false, has_suffix(NULL, ".bypass"));
    DV_ASSERT_EQ(false, has_suffix("a.bypass", NULL));
    DV_ASSERT_EQ(false, has_suffix(".by", ".bypass"));
    DV_ASSERT_EQ(true,  has_suffix("Safari.bypass", ".bypass"));
    DV_ASSERT_EQ(false, has_suffix("Safari.bypass.bak", ".bypass"));

    // Unified executable-name sanitization contract (matches loader.c & DevitrifyCore.m)
    char buf[64];
    sanitize_exe_name("System Settings", buf, sizeof(buf));
    DV_ASSERT_STR_EQ("System_Settings", buf);
    sanitize_exe_name("Google Chrome (Beta)!", buf, sizeof(buf));
    DV_ASSERT_STR_EQ("Google_Chrome__Beta__", buf);
    sanitize_exe_name("", buf, sizeof(buf));
    DV_ASSERT_STR_EQ("unknown", buf);
    sanitize_exe_name(".", buf, sizeof(buf));
    DV_ASSERT_STR_EQ("unknown", buf);
    sanitize_exe_name("..", buf, sizeof(buf));
    DV_ASSERT_STR_EQ("unknown", buf);
    sanitize_exe_name("App-1.0_x", buf, sizeof(buf));
    DV_ASSERT_STR_EQ("App-1.0_x", buf);

    // remove_path_recursively rejects unsafe root / single-level / traversal paths
    DV_ASSERT_EQ(false, remove_path_recursively(NULL));
    DV_ASSERT_EQ(false, remove_path_recursively(""));
    DV_ASSERT_EQ(false, remove_path_recursively("/"));
    DV_ASSERT_EQ(false, remove_path_recursively("//tmp/x"));
    DV_ASSERT_EQ(false, remove_path_recursively("/tmp"));
    DV_ASSERT_EQ(false, remove_path_recursively("/tmp/a/../b"));
    DV_ASSERT_EQ(false, remove_path_recursively("/tmp/a/.."));
}

static void test_move_to_trash_or_unlink_regressions(void) {
    reset_rl_state();
    // 1. Direct rename into $HOME/.Trash succeeds with zero spawns
    char f1[PATH_MAX];
    snprintf(f1, sizeof(f1), "%s/sample.txt", g_rl_install);
    write_file(f1, "hello");
    DV_ASSERT_EQ(true, move_to_trash_or_unlink(f1, "sample.txt"));
    DV_ASSERT_NEQ(0, access(f1, F_OK));
    DV_ASSERT_EQ(0, g_spawn_calls);

    // 2. Regression: rename fails (missing .Trash) -> spawns /bin/mv directly (no shell),
    //    sanitizes destination filename, and falls back to remove_path_recursively if src still exists.
    char trash_dir[PATH_MAX];
    snprintf(trash_dir, sizeof(trash_dir), "%s/.Trash", g_rl_home);
    rm_rf_temp(trash_dir);
    write_file(f1, "hello2");
    g_spawn_mv_ret = 0;
    g_spawn_mv_actually_unlink = 0; // spy leaves src in place -> must fall back to recursive delete
    DV_ASSERT_EQ(true, move_to_trash_or_unlink(f1, "evil$(id)\"a b.bypass"));
    DV_ASSERT_EQ(1, g_spawn_calls);
    assert_no_shell_spawned();
    DV_ASSERT_STR_EQ("/bin/mv", g_spawn_argv[0][0]);
    DV_ASSERT_STR_EQ("-f", g_spawn_argv[0][1]);
    DV_ASSERT_STR_EQ(f1, g_spawn_argv[0][2]);
    DV_ASSERT_STR_CONTAINS(g_spawn_argv[0][3], "evil__id__a_b.bypass.");
    DV_ASSERT(strstr(g_spawn_argv[0][3], "$(") == NULL);
    DV_ASSERT_NEQ(0, access(f1, F_OK));

    // 3. When /bin/mv succeeds and removes source, move_to_trash_or_unlink returns true directly
    g_spawn_calls = 0;
    write_file(f1, "hello2b");
    g_spawn_mv_ret = 0;
    g_spawn_mv_actually_unlink = 1;
    DV_ASSERT_EQ(true, move_to_trash_or_unlink(f1, "moved.txt"));
    DV_ASSERT_EQ(1, g_spawn_calls);
    DV_ASSERT_NEQ(0, access(f1, F_OK));

    // 4. Regression: /bin/mv fails on a nested directory -> remove_path_recursively deletes directory tree
    char nested_dir[PATH_MAX], nested_sub[PATH_MAX], nested_file[PATH_MAX];
    snprintf(nested_dir, sizeof(nested_dir), "%s/cache_dir", g_rl_install);
    snprintf(nested_sub, sizeof(nested_sub), "%s/sub", nested_dir);
    snprintf(nested_file, sizeof(nested_file), "%s/index.dat", nested_sub);
    mkdir(nested_dir, 0755);
    mkdir(nested_sub, 0755);
    write_file(nested_file, "data");
    g_spawn_mv_ret = 1;
    g_spawn_mv_actually_unlink = 0;
    DV_ASSERT_EQ(true, move_to_trash_or_unlink(nested_dir, "com.apple.iconservices"));
    DV_ASSERT_NEQ(0, access(nested_dir, F_OK));

    // 5. HOME unset or empty -> directly removes via remove_path_recursively
    write_file(f1, "hello3");
    unsetenv("HOME");
    DV_ASSERT_EQ(true, move_to_trash_or_unlink(f1, "sample3.txt"));
    DV_ASSERT_NEQ(0, access(f1, F_OK));
    write_file(f1, "hello4");
    setenv("HOME", "", 1);
    DV_ASSERT_EQ(true, move_to_trash_or_unlink(f1, "sample4.txt"));
    DV_ASSERT_NEQ(0, access(f1, F_OK));
    setenv("HOME", g_rl_home, 1);
}

static void test_clean_old_reloads_and_clear_bypasses(void) {
    reset_rl_state();
    char old_f[PATH_MAX], old_stage[PATH_MAX], old_bak[PATH_MAX];
    char keep_f[PATH_MAX], new_f[PATH_MAX], other_f[PATH_MAX];
    snprintf(old_f, sizeof(old_f), "%s/DevitrifyCore.100.dylib", g_rl_reload);
    snprintf(old_stage, sizeof(old_stage), "%s/DevitrifyCore.101.dylib.stage.999", g_rl_reload);
    snprintf(old_bak, sizeof(old_bak), "%s/DevitrifyCore.102.dylib.bak", g_rl_reload);
    snprintf(keep_f, sizeof(keep_f), "%s/DevitrifyCore.200.dylib", g_rl_reload);
    snprintf(new_f, sizeof(new_f), "%s/DevitrifyCore.300.dylib", g_rl_reload);
    snprintf(other_f, sizeof(other_f), "%s/notes.txt", g_rl_reload);
    write_file(old_f, "old");
    write_file(old_stage, "stage");
    write_file(old_bak, "bak");
    write_file(keep_f, "keep");
    write_file(new_f, "new");
    write_file(other_f, "other");

    struct timeval old_tv[2] = { { 1600000000, 0 }, { 1600000000, 0 } };
    struct timeval new_tv[2] = { { 1800000000, 0 }, { 1800000000, 0 } };
    utimes(old_f, old_tv);
    utimes(old_stage, old_tv);
    utimes(old_bak, old_tv);
    utimes(keep_f, old_tv);
    utimes(new_f, new_tv);

    // boottime failure -> no-op
    g_boottime_err = 1;
    clean_old_reloads("DevitrifyCore.200.dylib");
    DV_ASSERT_EQ(0, access(old_f, F_OK));

    // boottime valid -> removes old .dylib and old .dylib.stage.*, preserves .dylib.bak / keep / new / other
    g_boottime_err = 0;
    g_boottime_sec = 1700000000;
    clean_old_reloads("DevitrifyCore.200.dylib");
    DV_ASSERT_NEQ(0, access(old_f, F_OK));
    DV_ASSERT_NEQ(0, access(old_stage, F_OK));
    DV_ASSERT_EQ(0, access(old_bak, F_OK));
    DV_ASSERT_EQ(0, access(keep_f, F_OK));
    DV_ASSERT_EQ(0, access(new_f, F_OK));
    DV_ASSERT_EQ(0, access(other_f, F_OK));

    // Missing RELOAD_DIR -> safe return
    rm_rf_temp(g_rl_reload);
    clean_old_reloads(NULL);
    mkdir(g_rl_reload, 0755);

    // Regression: clear_crash_bypasses uses strict ".bypass" suffix match (preserves ".bypass.bak")
    clear_crash_bypasses();
    char b1[PATH_MAX], b2[PATH_MAX], b3[PATH_MAX];
    snprintf(b1, sizeof(b1), "%s/Safari.bypass", g_rl_bypass);
    snprintf(b2, sizeof(b2), "%s/foo.bypass.bak", g_rl_bypass);
    snprintf(b3, sizeof(b3), "%s/keep.txt", g_rl_bypass);
    write_file(b1, "1");
    write_file(b2, "1");
    write_file(b3, "1");
    clear_crash_bypasses();
    DV_ASSERT_NEQ(0, access(b1, F_OK));
    DV_ASSERT_EQ(0, access(b2, F_OK));
    DV_ASSERT_EQ(0, access(b3, F_OK));

    rm_rf_temp(g_rl_bypass);
    clear_crash_bypasses(); // missing dir -> safe return
    mkdir(g_rl_bypass, 0755);
}

static void test_warmup_and_purge_icons(void) {
    reset_rl_state();
    // 1. Regression: ISIcon is a class cluster (ISIcon itself does NOT respond to -initWithURL:,
    //    only +[ISIcon alloc] factory does); warmup still prepares icons and NEVER calls _init.
    DV_ASSERT_EQ(NO, [DVFakeISIcon instancesRespondToSelector:@selector(initWithURL:)]);
    warmup_iconservicesagent_synchronously();
    DV_ASSERT_EQ(1, g_dlopen_calls);
    DV_ASSERT_EQ(1, g_icon_mgr_shared_calls);
    DV_ASSERT_EQ(0, g_icon_mgr_init_calls);
    DV_ASSERT(g_icon_prepare_calls > 0);
    DV_ASSERT_EQ(g_icon_prepare_calls, g_icon_image_calls);

    // 2. sharedInstance exception caught cleanly; dlopen failure returns early
    reset_rl_state();
    g_icon_mgr_shared_throw = 1;
    warmup_iconservicesagent_synchronously();
    DV_ASSERT_EQ(1, g_icon_mgr_shared_calls);
    DV_ASSERT_EQ(0, g_icon_mgr_init_calls);

    reset_rl_state();
    g_dlopen_fail = 1;
    warmup_iconservicesagent_synchronously();
    DV_ASSERT_EQ(0, g_icon_mgr_shared_calls);

    // 3. ISImageDescriptor init returns nil -> early return
    reset_rl_state();
    g_desc_return_nil = 1;
    warmup_iconservicesagent_synchronously();
    DV_ASSERT_EQ(0, g_icon_prepare_calls);

    // 4. Missing ISIcon / ISImageDescriptor -> early return
    reset_rl_state();
    g_objc_missing_icon_classes = 1;
    warmup_iconservicesagent_synchronously();
    DV_ASSERT_EQ(0, g_icon_prepare_calls);

    // 5. purge_and_refresh_icons when Launchpad Revived is NOT running:
    //    - clears IconServices caches, runs sqlite3 on both standalone LaunchpadRevived/db and legacy db
    //    - NEVER passes "Launchpad" to killall -9
    //    - does NOT post NOTIFY_REFRESH_ICONS_NAME
    reset_rl_state();
    char c1[PATH_MAX], c2[PATH_MAX], c3[PATH_MAX];
    snprintf(c1, sizeof(c1), "%scom.apple.iconservices", g_rl_cache_dir);
    snprintf(c2, sizeof(c2), "%scom.apple.iconservicesagent", g_rl_cache_dir);
    snprintf(c3, sizeof(c3), "%scom.apple.dock.iconcache", g_rl_cache_dir);
    mkdir(c1, 0755);
    mkdir(c2, 0755);
    write_file(c3, "dockcache");

    char lp_rev_dir[PATH_MAX], lp_rev_db[PATH_MAX];
    snprintf(lp_rev_dir, sizeof(lp_rev_dir), "%s/Library", g_rl_home);
    mkdir(lp_rev_dir, 0755);
    strlcat(lp_rev_dir, "/Application Support", sizeof(lp_rev_dir));
    mkdir(lp_rev_dir, 0755);
    strlcat(lp_rev_dir, "/LaunchpadRevived", sizeof(lp_rev_dir));
    mkdir(lp_rev_dir, 0755);
    snprintf(lp_rev_db, sizeof(lp_rev_db), "%s/db", lp_rev_dir);
    write_file(lp_rev_db, "SQLITE_LP_REVIVED");

    char lp_dir[PATH_MAX], lp_db[PATH_MAX];
    snprintf(lp_dir, sizeof(lp_dir), "%s0", g_rl_user_dir);
    mkdir(lp_dir, 0755);
    strlcat(lp_dir, "/com.apple.dock.launchpad", sizeof(lp_dir));
    mkdir(lp_dir, 0755);
    strlcat(lp_dir, "/db", sizeof(lp_dir));
    mkdir(lp_dir, 0755);
    snprintf(lp_db, sizeof(lp_db), "%s/db", lp_dir);
    write_file(lp_db, "SQLITE_DUMMY");

    purge_and_refresh_icons();
    assert_no_shell_spawned();
    assert_never_killed_launchpad();
    DV_ASSERT_NEQ(0, access(c1, F_OK));
    DV_ASSERT_NEQ(0, access(c2, F_OK));
    DV_ASSERT_NEQ(0, access(c3, F_OK));
    int saw_sqlite_revived = 0, saw_sqlite_legacy = 0, saw_kill_finder = 0, saw_kill_dock = 0, saw_kill_siri_ai = 0;
    int dock_idx = -1, siri_idx = -1;
    for (int i = 0; i < g_spawn_calls; i++) {
        if (strcmp(g_spawn_argv[i][0], "/usr/bin/sqlite3") == 0) {
            DV_ASSERT(g_spawn_argc[i] >= 5);
            DV_ASSERT_STR_EQ("-init", g_spawn_argv[i][1]);
            DV_ASSERT_STR_EQ("/dev/null", g_spawn_argv[i][2]);
            if (strcmp(g_spawn_argv[i][3], lp_rev_db) == 0) saw_sqlite_revived++;
            if (strcmp(g_spawn_argv[i][3], lp_db) == 0) saw_sqlite_legacy++;
        }
        if (strcmp(g_spawn_joined[i], "/usr/bin/killall Finder") == 0) saw_kill_finder = 1;
        if (strcmp(g_spawn_joined[i], "/usr/bin/killall Dock") == 0) {
            saw_kill_dock = 1;
            dock_idx = i;
        }
        if (g_spawn_argc[i] == 2 &&
            strcmp(g_spawn_argv[i][0], "/usr/bin/killall") == 0 &&
            strcmp(g_spawn_argv[i][1], "Siri AI") == 0) {
            saw_kill_siri_ai++;
            siri_idx = i;
            DV_ASSERT_EQ(true, g_spawn_quiet[i]);
        }
    }
    DV_ASSERT_EQ(1, saw_sqlite_revived);
    DV_ASSERT_EQ(1, saw_sqlite_legacy);
    DV_ASSERT_EQ(1, saw_kill_finder);
    DV_ASSERT_EQ(1, saw_kill_dock);
    DV_ASSERT_EQ(1, saw_kill_siri_ai);
    DV_ASSERT(siri_idx > dock_idx);
    DV_ASSERT_EQ(0, count_notify_name(NOTIFY_REFRESH_ICONS_NAME));

    // 5b. purge_and_refresh_icons when Launchpad Revived IS running:
    //     - NEVER kills Launchpad
    //     - skips external sqlite3 on LaunchpadRevived/db (avoids locking contention)
    //     - posts NOTIFY_REFRESH_ICONS_NAME so running Launchpad Revived refreshes in-process
    reset_rl_state();
    snprintf(lp_rev_dir, sizeof(lp_rev_dir), "%s/Library", g_rl_home);
    mkdir(lp_rev_dir, 0755);
    strlcat(lp_rev_dir, "/Application Support", sizeof(lp_rev_dir));
    mkdir(lp_rev_dir, 0755);
    strlcat(lp_rev_dir, "/LaunchpadRevived", sizeof(lp_rev_dir));
    mkdir(lp_rev_dir, 0755);
    snprintf(lp_rev_db, sizeof(lp_rev_db), "%s/db", lp_rev_dir);
    write_file(lp_rev_db, "SQLITE_LP_REVIVED");

    g_fake_apps = @[
        make_app(777, @"/Applications/Launchpad.app", NSApplicationActivationPolicyAccessory,
                 @"com.mac.launchpad", @"/Applications/Launchpad.app/Contents/MacOS/Launchpad", @"Launchpad")
    ];
    purge_and_refresh_icons();
    assert_no_shell_spawned();
    assert_never_killed_launchpad();
    saw_sqlite_revived = 0;
    for (int i = 0; i < g_spawn_calls; i++) {
        if (strcmp(g_spawn_argv[i][0], "/usr/bin/sqlite3") == 0 &&
            g_spawn_argc[i] >= 4 &&
            strcmp(g_spawn_argv[i][3], lp_rev_db) == 0) {
            saw_sqlite_revived++;
        }
    }
    DV_ASSERT_EQ(0, saw_sqlite_revived);
    DV_ASSERT_EQ(1, count_notify_name(NOTIFY_REFRESH_ICONS_NAME));

    // 6. purge_and_refresh_icons when confstr returns 0
    reset_rl_state();
    g_confstr_cache_empty = 1;
    g_confstr_user_empty = 1;
    purge_and_refresh_icons();
    assert_no_shell_spawned();

    // 7. restart_iconservicesagent_only
    reset_rl_state();
    restart_iconservicesagent_only();
    DV_ASSERT_EQ(1, g_spawn_calls);
    assert_no_shell_spawned();
    DV_ASSERT_STR_EQ("/usr/bin/killall -9 iconservicesagent", g_spawn_joined[0]);
}

static void test_inspect_process_images_regressions(void) {
    reset_rl_state();
    int has_ak = -1, has_dv = -1;

    // 1. task_for_pid fails
    DV_ASSERT_EQ(0, inspect_process_images(9001, &has_ak, &has_dv));
    DV_ASSERT_EQ(0, has_ak);
    DV_ASSERT_EQ(0, has_dv);
    DV_ASSERT_EQ(0, g_ports_live);

    // 2. task_info fails -> task port deallocated
    g_mock_procs[0] = (mock_proc_t){ .pid = 100, .task_info_fail = 1 };
    g_mock_proc_count = 1;
    DV_ASSERT_EQ(0, inspect_process_images(100, &has_ak, &has_dv));
    DV_ASSERT_EQ(0, g_ports_live);

    // 3. read dyld_all_image_infos fails -> task port deallocated
    g_mock_procs[0] = (mock_proc_t){ .pid = 101, .read_infos_fail = 1 };
    DV_ASSERT_EQ(0, inspect_process_images(101, &has_ak, &has_dv));
    DV_ASSERT_EQ(0, g_ports_live);

    // 4. Both AppKit & DevitrifyCore found + NULL path + 4KB fallback + unreadable path
    g_mock_procs[0] = (mock_proc_t){
        .pid = 102,
        .info_count = 5,
        .images = {
            NULL,
            "/unreadable",
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
            "/Users/Shared/.devitrify/reload/DevitrifyCore.123.dylib",
            "/usr/lib/extra.dylib"
        },
        .image_read_fail_all = { 0, 1, 0, 0, 0 },
        .image_page_4k_fallback = { 0, 0, 1, 0, 0 },
    };
    DV_ASSERT_EQ(1, inspect_process_images(102, &has_ak, &has_dv));
    DV_ASSERT_EQ(1, has_ak);
    DV_ASSERT_EQ(1, has_dv);
    DV_ASSERT_EQ(0, g_ports_live);

    // 5. infoArrayCount > 2500 (3000) and > 16384 (20000) handled cleanly
    g_mock_procs[0] = (mock_proc_t){
        .pid = 103,
        .info_count = 20000,
        .images = { "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit" },
    };
    DV_ASSERT_EQ(1, inspect_process_images(103, &has_ak, &has_dv));
    DV_ASSERT_EQ(1, has_ak);
    DV_ASSERT_EQ(0, has_dv);
    DV_ASSERT_EQ(0, g_ports_live);

    // 6. Regression: path straddling 16KB page boundary is read across both pages cleanly!
    g_mock_procs[0] = (mock_proc_t){
        .pid = 104,
        .info_count = 2,
        .images = {
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
            "/Users/Shared/.devitrify/DevitrifyCore.dylib"
        },
        .image_straddle_tail = { 0, 1 },
    };
    DV_ASSERT_EQ(1, inspect_process_images(104, &has_ak, &has_dv));
    DV_ASSERT_EQ(1, has_ak);
    DV_ASSERT_EQ(1, has_dv);
    DV_ASSERT_EQ(0, g_ports_live);

    // 7. Regression: infoArray == NULL returns 0 (uncertain), not 1
    g_mock_procs[0] = (mock_proc_t){ .pid = 105, .info_count = 4, .info_array_null = 1 };
    DV_ASSERT_EQ(0, inspect_process_images(105, &has_ak, &has_dv));
    DV_ASSERT_EQ(0, has_ak);
    DV_ASSERT_EQ(0, has_dv);
    DV_ASSERT_EQ(0, g_ports_live);

    // 8. infoArrayCount == 0 returns 0
    g_mock_procs[0] = (mock_proc_t){ .pid = 106, .info_count = 0 };
    DV_ASSERT_EQ(0, inspect_process_images(106, &has_ak, &has_dv));
    DV_ASSERT_EQ(0, g_ports_live);
}

static void test_inject_dylib_into_task_regressions(void) {
    // 1. Regression: verify ARM64 release barriers (stlr) and pthread_detach sequence in s_inject_code
    DV_ASSERT_UEQ(0xc89ffe88U, s_inject_code[14]); // 0x38: stlr x8, [x20] (done_flag = 2)
    DV_ASSERT_UEQ(0xc89ffd28U, s_inject_code[17]); // 0x44: stlr x8, [x9]  (mach_done = 1)
    DV_ASSERT_UEQ(0xf9408a68U, s_inject_code[21]); // 0x54: ldr x8, [x19, #0x110] (thread_switch)
    DV_ASSERT_UEQ(0xf9408e68U, s_inject_code[29]); // 0x74: ldr x8, [x19, #0x118] (pthread_self)
    DV_ASSERT_UEQ(0xf9409a68U, s_inject_code[31]); // 0x7c: ldr x8, [x19, #0x130] (pthread_detach)
    DV_ASSERT_UEQ(0xc89ffe88U, s_inject_code[44]); // 0xb0: stlr x8, [x20] (done_flag = 1)

    dv_shared_cache_info_t same_sc;
    memset(&same_sc, 0, sizeof(same_sc));
    same_sc.slide = 0x10000000ULL;
    for (int i = 0; i < 16; i++) same_sc.uuid[i] = (uint8_t)(i + 1);
    same_sc.has_uuid = true;

    // 2. Invalid arguments
    reset_rl_state();
    DV_ASSERT_EQ(0, inject_dylib_into_task(MACH_PORT_NULL, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, NULL, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, NULL));
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, ""));
    DV_ASSERT_EQ(0, g_vm_alloc_calls);

    // 3. Self sharedCacheSlide lookup failure -> aborts before allocating remote VM
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_self_task_info_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_vm_alloc_calls);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_self_read_infos_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_vm_alloc_calls);

    // 4. Regression: mismatched sharedCacheUUID aborts safely before touching target VM
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    dv_shared_cache_info_t diff_uuid_sc = same_sc;
    diff_uuid_sc.uuid[0] ^= 0xff;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &diff_uuid_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_vm_alloc_calls);

    // 5. Regression: ALL 7 required dlsym symbols checked for NULL before allocating VM
    const char *req_syms[] = {
        "_pthread_set_self",
        "pthread_create_from_mach_thread",
        "thread_switch",
        "pthread_self",
        "pthread_detach",
        "dlopen",
        "sandbox_extension_consume"
    };
    for (size_t s = 0; s < sizeof(req_syms) / sizeof(req_syms[0]); s++) {
        reset_rl_state();
        g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
        g_mock_proc_count = 1;
        g_dlsym_null_sym = req_syms[s];
        DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
        DV_ASSERT_EQ(0, g_vm_alloc_calls);
        DV_ASSERT_EQ(0, g_ports_live);
        DV_ASSERT_EQ(0, g_vm_regions_live);
    }

    // 6. Regression: oversized dylib_path or sandbox token rejected before allocating VM
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    char huge_path[1200];
    memset(huge_path, 'a', sizeof(huge_path) - 1);
    huge_path[0] = '/';
    huge_path[sizeof(huge_path) - 1] = '\0';
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, huge_path));
    DV_ASSERT_EQ(0, g_vm_alloc_calls);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_issue_sandbox_token = 2; // >4096 bytes -> strlcpy truncation rejected
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_vm_alloc_calls);

    // 7. mach_vm_allocate #1 & #2 failure -> 0 VM leaks, 0 port leaks
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_vm_alloc_fail_on_call = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_vm_alloc_fail_on_call = 2;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    // 8. mach_vm_write / mach_vm_protect / thread_create failure -> 0 VM leaks, 0 port leaks
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_vm_write_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_vm_protect_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_thread_create_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    // 9. Regression: thread_convert_thread_state failure MUST abort cleanly (no fallback, 0 port & 0 VM leaks)
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_thread_convert_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(0, g_thread_set_state_calls);
    DV_ASSERT_EQ(0, g_thread_resume_calls);
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    // 10. Regression: thread_set_state & thread_resume failures free both VM regions & thread port
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_thread_set_state_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_thread_resume_fail = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    // 11. Regression: timeout terminates remote Mach thread and releases port (leaves VM mapped for slow dlopen)
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_inject_res_after_polls = 0;
    g_inject_mach_done_after_polls = 0;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(150, g_usleep_calls);
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_ports_live);

    // 12. Remote pthread_create failure (done_flag == 2) & dlopen NULL (done_flag == 1, res[1] == 0) -> 0 port & 0 VM leaks
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_inject_res[0] = 2;
    g_inject_res[1] = 0;
    g_inject_res[2] = 1;
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_inject_res[0] = 1;
    g_inject_res[1] = 0;
    g_inject_res[2] = 0; // mach_done not set before done_flag -> post-loop terminate still runs once
    DV_ASSERT_EQ(0, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    // 13. Regression: full success with DIFFERENT sharedCacheSlide relocates all 7 function pointers by slide delta
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    dv_shared_cache_info_t shifted_sc = same_sc;
    shifted_sc.slide = 0x25000000ULL; // delta = +0x15000000 relative to g_self_slide = 0x10000000
    uint64_t expected_delta = 0x15000000ULL;
    DV_ASSERT_EQ(1, inject_dylib_into_task(MOCK_TASK_BASE, &shifted_sc, "/tmp/reload/DevitrifyCore.777.dylib"));
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);
    DV_ASSERT_EQ(1, g_captured_remote_page_valid);
    DV_ASSERT_UEQ(0x100001000ULL + expected_delta, *(uint64_t *)(g_captured_remote_page + 0x100));
    DV_ASSERT_UEQ(0x100001008ULL + expected_delta, *(uint64_t *)(g_captured_remote_page + 0x108));
    DV_ASSERT_UEQ(0x100001010ULL + expected_delta, *(uint64_t *)(g_captured_remote_page + 0x110));
    DV_ASSERT_UEQ(0x100001018ULL + expected_delta, *(uint64_t *)(g_captured_remote_page + 0x118));
    DV_ASSERT_UEQ(0x100001020ULL + expected_delta, *(uint64_t *)(g_captured_remote_page + 0x120));
    DV_ASSERT_UEQ(MOCK_REMOTE_STACK_ADDR,          *(uint64_t *)(g_captured_remote_page + 0x128));
    DV_ASSERT_UEQ(0x100001028ULL + expected_delta, *(uint64_t *)(g_captured_remote_page + 0x130));
    DV_ASSERT_UEQ(0x100001030ULL + expected_delta, *(uint64_t *)(g_captured_remote_page + 0x138));
    DV_ASSERT_STR_EQ("/tmp/reload/DevitrifyCore.777.dylib", (const char *)(g_captured_remote_page + 0x200));
    DV_ASSERT_STR_EQ("FAKE_SANDBOX_TOKEN_VALUE", (const char *)(g_captured_remote_page + 0x600));
    // Regression: thread_terminate(KERN_SUCCESS) consumed th via MOVE_SEND -> mach_port_deallocate NOT called
    DV_ASSERT_EQ(0, g_port_dealloc_calls);
    DV_ASSERT_EQ(0, g_port_invalid_name_violations);

    // 14. Regression (EXC_GUARD INVALID_NAME): thread_terminate returning KERN_TERMINATED
    //     ALSO consumed th via MOVE_SEND -> must NOT call mach_port_deallocate
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_thread_terminate_ret = KERN_TERMINATED;
    DV_ASSERT_EQ(1, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_port_dealloc_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_port_invalid_name_violations);

    // 15. Regression: thread_terminate failing before transfer (MACH_SEND_INVALID_DEST on dead name)
    //     leaves the dead name in our IPC space -> MUST call mach_port_deallocate once to avoid leak
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 200 };
    g_mock_proc_count = 1;
    g_thread_terminate_ret = MACH_SEND_INVALID_DEST;
    DV_ASSERT_EQ(1, inject_dylib_into_task(MOCK_TASK_BASE, &same_sc, "/tmp/core.dylib"));
    DV_ASSERT_EQ(1, g_thread_terminate_calls);
    DV_ASSERT_EQ(1, g_port_dealloc_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_port_invalid_name_violations);

    // 16. Helper idempotency: repeated release_mach_port / terminate_and_release_thread are safe no-ops
    reset_rl_state();
    thread_act_t fake_th = MACH_PORT_NULL;
    terminate_and_release_thread(NULL);
    terminate_and_release_thread(&fake_th);
    DV_ASSERT_EQ(0, g_thread_terminate_calls);
    DV_ASSERT_EQ(0, g_port_dealloc_calls);
    mach_port_t fake_task = MACH_PORT_NULL;
    release_mach_port(NULL);
    release_mach_port(&fake_task);
    DV_ASSERT_EQ(0, g_port_dealloc_calls);
    DV_ASSERT_EQ(0, g_port_invalid_name_violations);
}

static void test_bypass_and_scan_or_inject_apps(void) {
    reset_rl_state();
    DV_ASSERT_EQ(0, is_exe_bypassed(nil));
    DV_ASSERT_EQ(0, is_exe_bypassed(@""));

    char bp_calc[PATH_MAX], bp_sys[PATH_MAX];
    snprintf(bp_calc, sizeof(bp_calc), "%s/Calculator.bypass", g_rl_bypass);
    snprintf(bp_sys, sizeof(bp_sys), "%s/System_Settings.bypass", g_rl_bypass);
    write_file(bp_calc, "1");
    write_file(bp_sys, "1");
    DV_ASSERT_EQ(1, is_exe_bypassed(@"Calculator"));
    // Regression: spaces sanitized to '_' matching loader.c ("System_Settings.bypass")
    DV_ASSERT_EQ(1, is_exe_bypassed(@"System Settings"));
    DV_ASSERT_EQ(0, is_exe_bypassed(@"Safari"));

    // Regression: is_pid_translated fails closed (-1) on sysctl error
    g_translated_pid = 301;
    g_sysctl_err_pid = 302;
    DV_ASSERT_EQ(1, is_pid_translated(301));
    DV_ASSERT_EQ(-1, is_pid_translated(302));
    DV_ASSERT_EQ(0, is_pid_translated(303));

    // Build comprehensive fake app list covering all filter and injection branches
    g_mock_procs[0] = (mock_proc_t){
        .pid = 401, .info_count = 2, .shared_cache_slide = 0x10000000ULL,
        .images = { "/System/Library/Frameworks/AppKit.framework/AppKit", "/Users/Shared/.devitrify/DevitrifyCore.dylib" }
    };
    g_mock_procs[1] = (mock_proc_t){
        .pid = 402, .info_count = 1, .shared_cache_slide = 0x10000000ULL,
        .images = { "/System/Library/Frameworks/AppKit.framework/AppKit" }
    };
    g_mock_procs[2] = (mock_proc_t){
        .pid = 403, .info_count = 1, .shared_cache_slide = 0x10000000ULL,
        .images = { "/usr/lib/libSystem.B.dylib" } // no AppKit
    };
    g_mock_procs[3] = (mock_proc_t){
        .pid = 404, .task_for_pid_fail = 1 // inspect fails
    };
    g_mock_proc_count = 4;

    g_fake_apps = @[
        make_app(1, @"/Applications/A.app", NSApplicationActivationPolicyRegular, @"com.a", @"/Applications/A.app/Contents/MacOS/A", @"A"),
        make_app(getpid(), @"/Applications/Self.app", NSApplicationActivationPolicyRegular, @"com.self", @"/Applications/Self.app/Contents/MacOS/Self", @"Self"),
        make_app(301, @"/Applications/Rosetta.app", NSApplicationActivationPolicyRegular, @"com.ros", @"/Applications/Rosetta.app/Contents/MacOS/Rosetta", @"Rosetta"),
        make_app(302, @"/Applications/SysctlErr.app", NSApplicationActivationPolicyRegular, @"com.err", @"/Applications/SysctlErr.app/Contents/MacOS/SysctlErr", @"SysctlErr"),
        make_app(310, @"/usr/bin/cli", NSApplicationActivationPolicyRegular, @"com.cli", @"/usr/bin/cli", @"cli"),
        make_app(311, @"/Applications/Parent.app/Contents/Helpers/Sub.app", NSApplicationActivationPolicyRegular, @"com.sub", @"/Applications/Parent.app/Contents/Helpers/Sub.app/Contents/MacOS/Sub", @"Sub"),
        make_app(312, @"/Applications/BG.app", NSApplicationActivationPolicyProhibited, @"com.bg", @"/Applications/BG.app/Contents/MacOS/BG", @"BG"),
        make_app(313, @"/System/Library/CoreServices/loginwindow.app", NSApplicationActivationPolicyRegular, @"com.apple.loginwindow", @"/loginwindow", @"loginwindow"),
        make_app(314, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyRegular, @"com.apple.dock", @"/Dock", @"Dock"),
        make_app(315, @"/Applications/PR.app", NSApplicationActivationPolicyRegular, @"com.apple.ProblemReporter", @"/PR", @"PR"),
        make_app(316, @"/Applications/GPU.app", NSApplicationActivationPolicyRegular, @"com.apple.WebKit.GPU", @"/GPU", @"GPU"),
        make_app(317, @"/Applications/Net.app", NSApplicationActivationPolicyRegular, @"com.apple.WebKit.Networking", @"/Net", @"Net"),
        make_app(318, @"/Applications/Calculator.app", NSApplicationActivationPolicyRegular, @"com.apple.calculator", @"/Applications/Calculator.app/Contents/MacOS/Calculator", @"Calculator"),
        make_app(319, @"/System/Applications/System Settings.app", NSApplicationActivationPolicyRegular, @"com.apple.systempreferences", @"/System/Applications/System Settings.app/Contents/MacOS/System Settings", @"System Settings"),
        make_app(404, @"/Applications/FailInspect.app", NSApplicationActivationPolicyRegular, @"com.fi", @"/Applications/FailInspect.app/Contents/MacOS/FailInspect", @"FailInspect"),
        make_app(403, @"/Applications/NoAppKit.app", NSApplicationActivationPolicyRegular, @"com.nak", @"/Applications/NoAppKit.app/Contents/MacOS/NoAppKit", @"NoAppKit"),
        make_app(401, @"/Applications/Injected.app", NSApplicationActivationPolicyRegular, @"com.inj", @"/Applications/Injected.app/Contents/MacOS/Injected", @"Injected"),
        make_app(402, @"/Applications/Target.app", NSApplicationActivationPolicyRegular, @"com.tgt", nil, nil),
    ];

    // Scan-only (do_inject = 0): 4 eligible pids (404, 403, 401, 402) -> 4 task_for_pid calls
    int inj = -1, uninj = -1;
    g_task_for_pid_calls = 0;
    scan_or_inject_running_apps(NULL, 0, &inj, &uninj);
    DV_ASSERT_EQ(1, inj);
    DV_ASSERT_EQ(1, uninj);
    DV_ASSERT_EQ(4, g_task_for_pid_calls);
    DV_ASSERT_EQ(0, g_ports_live);

    // Regression: live inject reuses the SAME task port (still exactly 4 task_for_pid calls, NOT 5!)
    g_task_for_pid_calls = 0;
    scan_or_inject_running_apps("/tmp/core.dylib", 1, &inj, &uninj);
    DV_ASSERT_EQ(2, inj);
    DV_ASSERT_EQ(0, uninj);
    DV_ASSERT_EQ(4, g_task_for_pid_calls);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);

    // Live inject fails -> counted in uninjected, 0 leaks
    g_thread_create_fail = 1;
    scan_or_inject_running_apps("/tmp/core.dylib", 1, &inj, &uninj);
    DV_ASSERT_EQ(1, inj);
    DV_ASSERT_EQ(1, uninj);
    DV_ASSERT_EQ(0, g_ports_live);
    DV_ASSERT_EQ(0, g_vm_regions_live);
}

static void test_reload_main_cli_modes(void) {
    // 1. Regression: --help / -h exit 0 with ZERO disk/spawn/notify side effects
    reset_rl_state();
    rm_rf_temp(g_rl_install);
    char *argv_help[] = { "devitrify-reload", "--help" };
    char *argv_h[] = { "devitrify-reload", "-h" };
    DV_ASSERT_EQ(0, reload_main(2, argv_help));
    DV_ASSERT_EQ(0, reload_main(2, argv_h));
    DV_ASSERT_EQ(0, g_spawn_calls);
    DV_ASSERT_EQ(0, g_notify_calls);
    DV_ASSERT_NEQ(0, access(g_rl_install, F_OK));

    // 2. Regression: unknown flag and conflicting flags exit 2 with ZERO side effects
    reset_rl_state();
    rm_rf_temp(g_rl_install);
    char *argv_unknown[] = { "devitrify-reload", "--unknown-flag" };
    char *argv_conflict1[] = { "devitrify-reload", "--disable", "--enable" };
    char *argv_conflict2[] = { "devitrify-reload", "--status", "--disable" };
    char *argv_conflict3[] = { "devitrify-reload", "--status", "--clear-bypass" };
    DV_ASSERT_EQ(2, reload_main(2, argv_unknown));
    DV_ASSERT_EQ(2, reload_main(3, argv_conflict1));
    DV_ASSERT_EQ(2, reload_main(3, argv_conflict2));
    DV_ASSERT_EQ(2, reload_main(3, argv_conflict3));
    DV_ASSERT_EQ(0, g_spawn_calls);
    DV_ASSERT_EQ(0, g_notify_calls);
    DV_ASSERT_NEQ(0, access(g_rl_install, F_OK));

    // 3. Regression: --status is strictly read-only (does not create dirs or unsetenv even in Safe Mode)
    reset_rl_state();
    rm_rf_temp(g_rl_install);
    g_safeboot_val = 1;
    char *argv_status[] = { "devitrify-reload", "--status" };
    DV_ASSERT_EQ(0, reload_main(2, argv_status));
    DV_ASSERT_EQ(0, g_spawn_calls);
    DV_ASSERT_EQ(0, g_notify_calls);
    DV_ASSERT_NEQ(0, access(g_rl_install, F_OK));

    // --status with disabled marker + strict .bypass suffix listing
    reset_rl_state();
    write_file(g_rl_disabled, "disabled\n");
    char bp[PATH_MAX];
    snprintf(bp, sizeof(bp), "%s/Crashy.bypass", g_rl_bypass);
    write_file(bp, "1");
    char *argv_status2[] = { "devitrify-reload", "status" };
    DV_ASSERT_EQ(0, reload_main(2, argv_status2));
    DV_ASSERT_EQ(0, g_spawn_calls);
    DV_ASSERT_EQ(0, g_notify_calls);

    // 4. Safe boot mode (non-status): unsets DYLD_INSERT_LIBRARIES via posix_spawn & notifies
    reset_rl_state();
    g_safeboot_val = 1;
    char *argv_empty[] = { "devitrify-reload" };
    DV_ASSERT_EQ(0, reload_main(1, argv_empty));
    DV_ASSERT_EQ(1, g_notify_calls);
    DV_ASSERT_EQ(1, g_spawn_calls);
    assert_no_shell_spawned();
    DV_ASSERT_STR_EQ("/bin/launchctl unsetenv DYLD_INSERT_LIBRARIES", g_spawn_joined[0]);

    // 5. Regression: standalone --clear-bypass clears bypasses under lock and exits 0 without reload
    reset_rl_state();
    snprintf(bp, sizeof(bp), "%s/Crashy.bypass", g_rl_bypass);
    write_file(bp, "1");
    char *argv_clear[] = { "devitrify-reload", "--clear-bypass" };
    DV_ASSERT_EQ(0, reload_main(2, argv_clear));
    DV_ASSERT_NEQ(0, access(bp, F_OK));
    DV_ASSERT_EQ(0, g_notify_calls);
    DV_ASSERT_EQ(0, g_spawn_calls);
    DV_ASSERT_NEQ(0, access(g_rl_current, F_OK));

    // 6. Regression: --disable skips CFPreferences and distributed notifications completely!
    reset_rl_state();
    g_pref_24h_value = kCFBooleanTrue;
    g_pref_flash_value = kCFBooleanTrue;
    char *argv_disable[] = { "devitrify-reload", "--disable" };
    DV_ASSERT_EQ(0, reload_main(2, argv_disable));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(0, access(g_rl_disabled, F_OK));
    DV_ASSERT_EQ(0, access(g_rl_current, F_OK));
    DV_ASSERT_EQ(1, g_notify_calls);
    DV_ASSERT_EQ(0, g_cfpref_set_calls);
    DV_ASSERT_EQ(0, g_cfdist_post_calls);
    DV_ASSERT_EQ(kCFBooleanTrue, g_pref_24h_value);
    DV_ASSERT_EQ(kCFBooleanTrue, g_pref_flash_value);

    // 7. Regression: --enable preserves user's original AppleICUForce24HourTime=true & FlashDateSeparators=true
    reset_rl_state();
    write_file(g_rl_disabled, "disabled\n");
    snprintf(bp, sizeof(bp), "%s/OldCrash.bypass", g_rl_bypass);
    write_file(bp, "1");
    g_pref_24h_value = kCFBooleanTrue;
    g_pref_flash_value = kCFBooleanTrue;
    char *argv_enable[] = { "devitrify-reload", "--enable" };
    DV_ASSERT_EQ(0, reload_main(2, argv_enable));
    assert_no_shell_spawned();
    DV_ASSERT_NEQ(0, access(g_rl_disabled, F_OK));
    DV_ASSERT_NEQ(0, access(bp, F_OK));
    DV_ASSERT_EQ(2, g_notify_calls);
    DV_ASSERT_EQ(1, g_sandbox_issue_calls);
    DV_ASSERT_EQ(2, g_cfdist_post_calls);
    DV_ASSERT_EQ(kCFBooleanTrue, g_pref_24h_value);
    DV_ASSERT_EQ(kCFBooleanTrue, g_pref_flash_value);

    // 8. Regression: --enable preserves NULL / false original preference values too
    reset_rl_state();
    g_pref_24h_value = kCFBooleanFalse;
    g_pref_flash_value = NULL;
    DV_ASSERT_EQ(0, reload_main(2, argv_enable));
    DV_ASSERT_EQ(kCFBooleanFalse, g_pref_24h_value);
    DV_ASSERT_PTR_NULL(g_pref_flash_value);

    // 9. --login + --clear-bypass uses restart_iconservicesagent_only (never kills Finder/Dock)
    reset_rl_state();
    char *argv_login[] = { "devitrify-reload", "--clear-bypass", "--login" };
    DV_ASSERT_EQ(0, reload_main(3, argv_login));
    assert_no_shell_spawned();
    int saw_kill_finder = 0;
    for (int i = 0; i < g_spawn_calls; i++) {
        if (strstr(g_spawn_joined[i], "killall Finder")) saw_kill_finder = 1;
    }
    DV_ASSERT_EQ(0, saw_kill_finder);

    // 10. Packaging failure in codesign cleans up leftover stage_path and returns 1
    reset_rl_state();
    g_spawn_sign_ret = 1;
    char *argv_fail[] = { "devitrify-reload" };
    DV_ASSERT_EQ(1, reload_main(1, argv_fail));
    DV_ASSERT(g_last_stage_path[0] != '\0');
    DV_ASSERT_NEQ(0, access(g_last_stage_path, F_OK));

    // Packaging failure in cp / install_name_tool returns 1
    reset_rl_state();
    g_spawn_cp_ret = 1;
    DV_ASSERT_EQ(1, reload_main(1, argv_fail));

    reset_rl_state();
    g_spawn_id_ret = 1;
    DV_ASSERT_EQ(1, reload_main(1, argv_fail));
    DV_ASSERT_NEQ(0, access(g_last_stage_path, F_OK));

    // 11. DISABLED_FILE I/O error (directory blocking open) aborts and returns 1
    reset_rl_state();
    mkdir(g_rl_disabled, 0755);
    DV_ASSERT_EQ(1, reload_main(2, argv_disable));
    DV_ASSERT_EQ(0, g_notify_calls);

    // 12. CLI aliases: off, on, login, clear-bypass + sandbox token NULL/missing
    reset_rl_state();
    g_issue_sandbox_token = 0;
    char *argv_off[] = { "devitrify-reload", "off" };
    DV_ASSERT_EQ(0, reload_main(2, argv_off));
    DV_ASSERT_EQ(0, access(g_rl_disabled, F_OK));

    reset_rl_state();
    g_issue_sandbox_token = -1;
    char *argv_on[] = { "devitrify-reload", "on", "login", "clear-bypass" };
    DV_ASSERT_EQ(0, reload_main(4, argv_on));

    close_tracked_lock_fd();
}

static int find_setenv_dyld_insert_spawn(const char *expected_loader_path) {
    int limit = g_spawn_calls < MAX_SPAWN_RECORDS ? g_spawn_calls : MAX_SPAWN_RECORDS;
    for (int i = 0; i < limit; i++) {
        if (g_spawn_argc[i] == 4 &&
            strcmp(g_spawn_argv[i][0], "/bin/launchctl") == 0 &&
            strcmp(g_spawn_argv[i][1], "setenv") == 0 &&
            strcmp(g_spawn_argv[i][2], "DYLD_INSERT_LIBRARIES") == 0 &&
            (!expected_loader_path || strcmp(g_spawn_argv[i][3], expected_loader_path) == 0)) {
            return i;
        }
    }
    return -1;
}

static void test_launchd_dyld_insert_restoration(void) {
    char loader_path[PATH_MAX];
    char real_target[PATH_MAX];
    snprintf(loader_path, sizeof(loader_path), "%s/libDevitrify.dylib", g_rl_install);
    snprintf(real_target, sizeof(real_target), "%s/real_loader.dylib", g_rl_install);

    char *argv_default[] = { "devitrify-reload" };
    char *argv_enable[]  = { "devitrify-reload", "--enable" };
    char *argv_login[]   = { "devitrify-reload", "--login" };
    char *argv_disable[] = { "devitrify-reload", "--disable" };
    char *argv_status[]  = { "devitrify-reload", "--status" };

    // 1. Normal reload with regular non-empty libDevitrify.dylib calls launchctl setenv BEFORE killall
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    assert_no_shell_spawned();
    int setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    DV_ASSERT(setenv_idx >= 0);
    int first_kill_idx = -1;
    for (int i = 0; i < g_spawn_calls; i++) {
        if (strcmp(g_spawn_argv[i][0], "/usr/bin/killall") == 0) {
            first_kill_idx = i;
            break;
        }
    }
    DV_ASSERT(first_kill_idx > setenv_idx);

    // 2. --enable and --login also restore DYLD_INSERT_LIBRARIES when regular libDevitrify.dylib exists
    reset_rl_state();
    write_file(g_rl_disabled, "disabled\n");
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0644);
    DV_ASSERT_EQ(0, reload_main(2, argv_enable));
    DV_ASSERT(find_setenv_dyld_insert_spawn(loader_path) >= 0);

    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0644);
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    DV_ASSERT(find_setenv_dyld_insert_spawn(loader_path) >= 0);

    // 3. Missing libDevitrify.dylib -> MUST NOT call launchctl setenv DYLD_INSERT_LIBRARIES
    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(-1, find_setenv_dyld_insert_spawn(NULL));

    // 4. Symlink libDevitrify.dylib -> rejected by lstat, MUST NOT call launchctl setenv
    reset_rl_state();
    write_file(real_target, "FAKE_LOADER");
    chmod(real_target, 0644);
    DV_ASSERT_EQ(0, symlink(real_target, loader_path));
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(-1, find_setenv_dyld_insert_spawn(NULL));

    // 5. Empty (0-byte) and world-writable (0666) libDevitrify.dylib -> rejected
    reset_rl_state();
    write_file(loader_path, "");
    chmod(loader_path, 0644);
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(-1, find_setenv_dyld_insert_spawn(NULL));

    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0666);
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(-1, find_setenv_dyld_insert_spawn(NULL));

    // 6. --disable and --status NEVER call launchctl setenv DYLD_INSERT_LIBRARIES even with valid loader
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    DV_ASSERT_EQ(0, reload_main(2, argv_disable));
    DV_ASSERT_EQ(-1, find_setenv_dyld_insert_spawn(NULL));

    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    DV_ASSERT_EQ(0, reload_main(2, argv_status));
    DV_ASSERT_EQ(-1, find_setenv_dyld_insert_spawn(NULL));

    close_tracked_lock_fd();
}

static char g_hook_store_dir[PATH_MAX];
static char g_hook_store_file[PATH_MAX];
static char g_hook_stale_file[PATH_MAX];
static int g_hook_create_on_sleep = 0;
static int g_hook_finder_saw_store_ready = 0;
static int g_hook_finder_saw_stale_gone = 0;
static int g_hook_finder_usleep_count = 0;

static void hook_populate_store_on_sleep(int call_num, useconds_t usec) {
    (void)usec;
    if (g_hook_create_on_sleep > 0 && call_num == g_hook_create_on_sleep) {
        mkdir(g_hook_store_dir, 0755);
        write_file(g_hook_store_file, "STORE_INDEX_DATA");
    }
}

static void hook_purge_race_spawn(const char *const argv[]) {
    if (!argv || !argv[0]) return;
    if (strcmp(argv[0], "/usr/bin/sqlite3") == 0) {
        // Simulate an external on-demand IPC recreating com.apple.iconservices mid-purge.
        mkdir(g_hook_store_dir, 0755);
        write_file(g_hook_stale_file, "STALE_MID_PURGE");
    } else if (strcmp(argv[0], "/usr/bin/killall") == 0 && argv[1] && strcmp(argv[1], "Finder") == 0) {
        struct stat st;
        g_hook_finder_saw_store_ready = (stat(g_hook_store_file, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0) ? 1 : 0;
        g_hook_finder_saw_stale_gone = (access(g_hook_stale_file, F_OK) != 0) ? 1 : 0;
        g_hook_finder_usleep_count = g_usleep_calls;
    }
}

static void test_wait_for_store_index_and_purge_ordering(void) {
    char store_dir[PATH_MAX], store_file[PATH_MAX], cache_no_slash[PATH_MAX];
    snprintf(store_dir, sizeof(store_dir), "%scom.apple.iconservices", g_rl_cache_dir);
    snprintf(store_file, sizeof(store_file), "%s/store.index", store_dir);
    strlcpy(cache_no_slash, g_rl_cache_dir, sizeof(cache_no_slash));
    size_t clen = strlen(cache_no_slash);
    if (clen > 1 && cache_no_slash[clen - 1] == '/') cache_no_slash[clen - 1] = '\0';

    // 1. NULL / empty cache_dir -> false, 0 sleeps
    reset_rl_state();
    DV_ASSERT_EQ(false, wait_for_iconservices_store_index(NULL, 500));
    DV_ASSERT_EQ(false, wait_for_iconservices_store_index("", 500));
    DV_ASSERT_EQ(0, g_usleep_calls);

    // 2. Immediately ready non-empty store.index -> true with 0 sleeps (with & without trailing slash)
    reset_rl_state();
    mkdir(store_dir, 0755);
    write_file(store_file, "READY_STORE_INDEX");
    DV_ASSERT_EQ(true, wait_for_iconservices_store_index(g_rl_cache_dir, 500));
    DV_ASSERT_EQ(0, g_usleep_calls);
    DV_ASSERT_EQ(true, wait_for_iconservices_store_index(cache_no_slash, 500));
    DV_ASSERT_EQ(0, g_usleep_calls);

    // 3. 0-byte store.index MUST NOT be treated as ready; waits until non-empty on sleep #3
    reset_rl_state();
    mkdir(store_dir, 0755);
    write_file(store_file, ""); // 0 bytes
    strlcpy(g_hook_store_dir, store_dir, sizeof(g_hook_store_dir));
    strlcpy(g_hook_store_file, store_file, sizeof(g_hook_store_file));
    g_hook_create_on_sleep = 3;
    g_usleep_hook = hook_populate_store_on_sleep;
    DV_ASSERT_EQ(true, wait_for_iconservices_store_index(g_rl_cache_dir, 500));
    DV_ASSERT_EQ(3, g_usleep_calls);

    // 4. Delayed creation after midpoint warmup retry (100ms = sleep #5) -> triggers retry warmup once & succeeds
    reset_rl_state();
    strlcpy(g_hook_store_dir, store_dir, sizeof(g_hook_store_dir));
    strlcpy(g_hook_store_file, store_file, sizeof(g_hook_store_file));
    g_hook_create_on_sleep = 6;
    g_usleep_hook = hook_populate_store_on_sleep;
    DV_ASSERT_EQ(true, wait_for_iconservices_store_index(g_rl_cache_dir, 500));
    DV_ASSERT_EQ(6, g_usleep_calls);
    DV_ASSERT_EQ(1, g_icon_mgr_shared_calls);

    // 5. Timeout bound: never created -> finishes cleanly at 500ms (25 * 20ms sleeps), returns false
    reset_rl_state();
    DV_ASSERT_EQ(false, wait_for_iconservices_store_index(g_rl_cache_dir, 500));
    DV_ASSERT_EQ(25, g_usleep_calls);
    DV_ASSERT_EQ(1, g_icon_mgr_shared_calls);

    // 6. purge_and_refresh_icons end-to-end ordering:
    //    - stale cache recreated during sqlite3 is cleared after 2nd killall iconservicesagent
    //    - wait_for_iconservices_store_index waits until store.index lands BEFORE killall Finder
    reset_rl_state();
    char lp_dir[PATH_MAX], lp_db[PATH_MAX];
    snprintf(lp_dir, sizeof(lp_dir), "%scom.apple.dock.launchpad", g_rl_user_dir);
    mkdir(lp_dir, 0755);
    strlcat(lp_dir, "/db", sizeof(lp_dir));
    mkdir(lp_dir, 0755);
    snprintf(lp_db, sizeof(lp_db), "%s/db", lp_dir);
    write_file(lp_db, "SQLITE_DUMMY");

    strlcpy(g_hook_store_dir, store_dir, sizeof(g_hook_store_dir));
    strlcpy(g_hook_store_file, store_file, sizeof(g_hook_store_file));
    snprintf(g_hook_stale_file, sizeof(g_hook_stale_file), "%s/stale.tmp", store_dir);
    g_hook_create_on_sleep = 2;
    g_hook_finder_saw_store_ready = 0;
    g_hook_finder_saw_stale_gone = 0;
    g_hook_finder_usleep_count = 0;
    g_usleep_hook = hook_populate_store_on_sleep;
    g_spawn_hook = hook_purge_race_spawn;

    purge_and_refresh_icons();
    DV_ASSERT_EQ(1, g_hook_finder_saw_stale_gone);
    DV_ASSERT_EQ(1, g_hook_finder_saw_store_ready);
    DV_ASSERT_EQ(2, g_hook_finder_usleep_count);
}

static int find_killall_target_spawn(const char *target) {
    int limit = g_spawn_calls < MAX_SPAWN_RECORDS ? g_spawn_calls : MAX_SPAWN_RECORDS;
    for (int i = 0; i < limit; i++) {
        if (g_spawn_argc[i] == 2 &&
            strcmp(g_spawn_argv[i][0], "/usr/bin/killall") == 0 &&
            strcmp(g_spawn_argv[i][1], target) == 0) {
            return i;
        }
    }
    return -1;
}

static int count_killall_target_spawns(const char *target) {
    int count = 0;
    int limit = g_spawn_calls < MAX_SPAWN_RECORDS ? g_spawn_calls : MAX_SPAWN_RECORDS;
    for (int i = 0; i < limit; i++) {
        if (g_spawn_argc[i] == 2 &&
            strcmp(g_spawn_argv[i][0], "/usr/bin/killall") == 0 &&
            strcmp(g_spawn_argv[i][1], target) == 0) {
            count++;
        }
    }
    return count;
}

static int g_hook_disabled_exists_at_siri_kill = 0;
static void hook_check_disabled_on_siri_kill(const char *const argv[]) {
    if (argv && argv[0] && argv[1] &&
        strcmp(argv[0], "/usr/bin/killall") == 0 &&
        strcmp(argv[1], "Siri AI") == 0) {
        g_hook_disabled_exists_at_siri_kill = (access(g_rl_disabled, F_OK) == 0) ? 1 : 0;
    }
}

static void test_siri_ai_restart_regressions(void) {
    char loader_path[PATH_MAX];
    snprintf(loader_path, sizeof(loader_path), "%s/libDevitrify.dylib", g_rl_install);

    char *argv_default[] = { "devitrify-reload" };
    char *argv_enable[]  = { "devitrify-reload", "--enable" };
    char *argv_disable[] = { "devitrify-reload", "--disable" };
    char *argv_login[]   = { "devitrify-reload", "--login" };
    char *argv_status[]  = { "devitrify-reload", "--status" };
    char *argv_help[]    = { "devitrify-reload", "--help" };
    char *argv_clear[]   = { "devitrify-reload", "--clear-bypass" };

    // 1. Normal reload restarts "Siri AI" once as a single argv element (no shell),
    //    quiet=true, after launchctl setenv DYLD_INSERT_LIBRARIES and Dock restart;
    //    non-zero exit (not running on older macOS) is ignored.
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_spawn_killall_siri_ret = 1;
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(1, count_killall_target_spawns("Siri AI"));
    int setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    int dock_idx = find_killall_target_spawn("Dock");
    int siri_idx = find_killall_target_spawn("Siri AI");
    DV_ASSERT(setenv_idx >= 0);
    DV_ASSERT(dock_idx > setenv_idx);
    DV_ASSERT(siri_idx > dock_idx);
    DV_ASSERT_EQ(true, g_spawn_quiet[siri_idx]);

    // 2. --enable removes disabled marker, restores DYLD_INSERT_LIBRARIES, and restarts "Siri AI" once
    reset_rl_state();
    write_file(g_rl_disabled, "disabled\n");
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_spawn_killall_siri_ret = 1;
    DV_ASSERT_EQ(0, reload_main(2, argv_enable));
    assert_no_shell_spawned();
    DV_ASSERT_NEQ(0, access(g_rl_disabled, F_OK));
    DV_ASSERT_EQ(1, count_killall_target_spawns("Siri AI"));
    setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    siri_idx = find_killall_target_spawn("Siri AI");
    DV_ASSERT(setenv_idx >= 0 && siri_idx > setenv_idx);
    DV_ASSERT_EQ(true, g_spawn_quiet[siri_idx]);

    // 3. --disable writes disabled marker BEFORE restarting "Siri AI" once (ignoring non-zero exit)
    reset_rl_state();
    g_hook_disabled_exists_at_siri_kill = 0;
    g_spawn_hook = hook_check_disabled_on_siri_kill;
    g_spawn_killall_siri_ret = 1;
    DV_ASSERT_EQ(0, reload_main(2, argv_disable));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(1, count_killall_target_spawns("Siri AI"));
    DV_ASSERT_EQ(1, g_hook_disabled_exists_at_siri_kill);
    siri_idx = find_killall_target_spawn("Siri AI");
    DV_ASSERT(siri_idx >= 0);
    DV_ASSERT_EQ(true, g_spawn_quiet[siri_idx]);

    // 4. --login restores DYLD_INSERT_LIBRARIES and restarts "Siri AI" once without killing Finder/Dock
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_spawn_killall_siri_ret = 1;
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(0, count_killall_target_spawns("Finder"));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Dock"));
    DV_ASSERT_EQ(1, count_killall_target_spawns("Siri AI"));
    setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    siri_idx = find_killall_target_spawn("Siri AI");
    DV_ASSERT(setenv_idx >= 0 && siri_idx > setenv_idx);
    DV_ASSERT_EQ(true, g_spawn_quiet[siri_idx]);

    // 5. Read-only / safe-mode / standalone --clear-bypass / already-disabled reload never kill "Siri AI"
    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(2, argv_status));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Siri AI"));

    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(2, argv_help));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Siri AI"));

    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(2, argv_clear));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Siri AI"));

    reset_rl_state();
    g_safeboot_val = 1;
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Siri AI"));

    reset_rl_state();
    write_file(g_rl_disabled, "disabled\n");
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Siri AI"));

    close_tracked_lock_fd();
}

static void test_menubar_agent_restart_regressions(void) {
    char loader_path[PATH_MAX];
    snprintf(loader_path, sizeof(loader_path), "%s/libDevitrify.dylib", g_rl_install);

    char *argv_default[] = { "devitrify-reload" };
    char *argv_enable[]  = { "devitrify-reload", "--enable" };
    char *argv_disable[] = { "devitrify-reload", "--disable" };
    char *argv_login[]   = { "devitrify-reload", "--login" };
    char *argv_status[]  = { "devitrify-reload", "--status" };
    char *argv_help[]    = { "devitrify-reload", "--help" };
    char *argv_clear[]   = { "devitrify-reload", "--clear-bypass" };

    // 1. Normal reload restarts MenuBarAgent once (quiet=true) after launchctl setenv,
    //    ignoring non-zero exit when MenuBarAgent is absent on older macOS.
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_spawn_killall_mba_ret = 1;
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(1, count_killall_target_spawns("MenuBarAgent"));
    int setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    int mba_idx = find_killall_target_spawn("MenuBarAgent");
    DV_ASSERT(setenv_idx >= 0 && mba_idx > setenv_idx);
    DV_ASSERT_EQ(true, g_spawn_quiet[mba_idx]);

    // 2. --enable restarts MenuBarAgent once after restoring launchctl setenv
    reset_rl_state();
    write_file(g_rl_disabled, "disabled\n");
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_spawn_killall_mba_ret = 1;
    DV_ASSERT_EQ(0, reload_main(2, argv_enable));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(1, count_killall_target_spawns("MenuBarAgent"));
    setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    mba_idx = find_killall_target_spawn("MenuBarAgent");
    DV_ASSERT(setenv_idx >= 0 && mba_idx > setenv_idx);
    DV_ASSERT_EQ(true, g_spawn_quiet[mba_idx]);

    // 3. --login restarts MenuBarAgent once after launchctl setenv without killing Finder/Dock
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_spawn_killall_mba_ret = 1;
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(0, count_killall_target_spawns("Finder"));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Dock"));
    DV_ASSERT_EQ(1, count_killall_target_spawns("MenuBarAgent"));
    setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    mba_idx = find_killall_target_spawn("MenuBarAgent");
    DV_ASSERT(setenv_idx >= 0 && mba_idx > setenv_idx);
    DV_ASSERT_EQ(true, g_spawn_quiet[mba_idx]);

    // 4. --disable / read-only / safe-mode / --clear-bypass / already-disabled never kill MenuBarAgent
    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(2, argv_disable));
    DV_ASSERT_EQ(0, count_killall_target_spawns("MenuBarAgent"));

    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(2, argv_status));
    DV_ASSERT_EQ(0, count_killall_target_spawns("MenuBarAgent"));

    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(2, argv_help));
    DV_ASSERT_EQ(0, count_killall_target_spawns("MenuBarAgent"));

    reset_rl_state();
    DV_ASSERT_EQ(0, reload_main(2, argv_clear));
    DV_ASSERT_EQ(0, count_killall_target_spawns("MenuBarAgent"));

    reset_rl_state();
    g_safeboot_val = 1;
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(0, count_killall_target_spawns("MenuBarAgent"));

    reset_rl_state();
    write_file(g_rl_disabled, "disabled\n");
    DV_ASSERT_EQ(0, reload_main(1, argv_default));
    DV_ASSERT_EQ(0, count_killall_target_spawns("MenuBarAgent"));

    close_tracked_lock_fd();
}

static void test_login_dock_injection_regressions(void) {
    char loader_path[PATH_MAX];
    snprintf(loader_path, sizeof(loader_path), "%s/libDevitrify.dylib", g_rl_install);
    char *argv_login[] = { "devitrify-reload", "--login" };
    char *argv_status[] = { "devitrify-reload", "--status" };

    // 1. Login with uninjected Dock (spawned before launchctl setenv) restarts Dock once
    //    AFTER launchctl setenv DYLD_INSERT_LIBRARIES and iconservicesagent restart, without killing Finder.
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_mock_procs[0] = (mock_proc_t){
        .pid = 837, .info_count = 1, .shared_cache_slide = 0x10000000ULL,
        .images = { "/System/Library/PrivateFrameworks/IconServices.framework/Versions/A/IconServices" }
    };
    g_mock_proc_count = 1;
    g_fake_apps = @[
        make_app(837, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyAccessory, @"com.apple.dock", @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", @"Dock"),
    ];
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    assert_no_shell_spawned();
    DV_ASSERT_EQ(0, count_killall_target_spawns("Finder"));
    DV_ASSERT_EQ(1, count_killall_target_spawns("Dock"));
    int setenv_idx = find_setenv_dyld_insert_spawn(loader_path);
    int isa_idx = -1;
    for (int i = 0; i < g_spawn_calls && i < MAX_SPAWN_RECORDS; i++) {
        if (strcmp(g_spawn_joined[i], "/usr/bin/killall -9 iconservicesagent") == 0) {
            isa_idx = i;
            break;
        }
    }
    int dock_idx = find_killall_target_spawn("Dock");
    DV_ASSERT(setenv_idx >= 0);
    DV_ASSERT(isa_idx > setenv_idx);
    DV_ASSERT(dock_idx > isa_idx);
    DV_ASSERT_EQ(true, g_spawn_quiet[dock_idx]);
    DV_ASSERT_EQ(0, g_ports_live);

    // 2. Login with Dock missing only DevitrifyCore or missing only libDevitrify.dylib still restarts Dock once.
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_mock_procs[0] = (mock_proc_t){
        .pid = 838, .info_count = 1, .shared_cache_slide = 0x10000000ULL,
        .images = { "/Users/Shared/.devitrify/libDevitrify.dylib" }
    };
    g_mock_proc_count = 1;
    g_fake_apps = @[
        make_app(838, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyAccessory, @"com.apple.dock", @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", @"Dock"),
    ];
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    DV_ASSERT_EQ(1, count_killall_target_spawns("Dock"));
    DV_ASSERT_EQ(0, g_ports_live);

    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_mock_procs[0] = (mock_proc_t){
        .pid = 839, .info_count = 1, .shared_cache_slide = 0x10000000ULL,
        .images = { "/Users/Shared/.devitrify/reload/DevitrifyCore.123.dylib" }
    };
    g_mock_proc_count = 1;
    g_fake_apps = @[
        make_app(839, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyAccessory, @"com.apple.dock", @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", @"Dock"),
    ];
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    DV_ASSERT_EQ(1, count_killall_target_spawns("Dock"));
    DV_ASSERT_EQ(0, g_ports_live);

    // 3. Login with Dock ALREADY having both libDevitrify.dylib and DevitrifyCore never restarts Dock.
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    g_mock_procs[0] = (mock_proc_t){
        .pid = 840, .info_count = 2, .shared_cache_slide = 0x10000000ULL,
        .images = { "/Users/Shared/.devitrify/libDevitrify.dylib", "/Users/Shared/.devitrify/reload/DevitrifyCore.123.dylib" }
    };
    g_mock_proc_count = 1;
    g_fake_apps = @[
        make_app(840, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyAccessory, @"com.apple.dock", @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", @"Dock"),
    ];
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Dock"));
    DV_ASSERT_EQ(0, g_ports_live);

    // 4. Login with Dock crash-bypassed skips restarting Dock even when uninjected.
    reset_rl_state();
    write_file(loader_path, "FAKE_LOADER");
    chmod(loader_path, 0755);
    char dock_bp[PATH_MAX];
    snprintf(dock_bp, sizeof(dock_bp), "%s/Dock.bypass", g_rl_bypass);
    write_file(dock_bp, "signal=11\n");
    g_mock_procs[0] = (mock_proc_t){
        .pid = 841, .info_count = 1, .shared_cache_slide = 0x10000000ULL,
        .images = { "/System/Library/PrivateFrameworks/IconServices.framework/Versions/A/IconServices" }
    };
    g_mock_proc_count = 1;
    g_fake_apps = @[
        make_app(841, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyAccessory, @"com.apple.dock", @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", @"Dock"),
    ];
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Dock"));
    DV_ASSERT_EQ(0, g_ports_live);

    // 5. Login with Dock task_for_pid failure does not blindly restart Dock, and --status stays read-only.
    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){ .pid = 842, .task_for_pid_fail = 1 };
    g_mock_proc_count = 1;
    g_fake_apps = @[
        make_app(842, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyAccessory, @"com.apple.dock", @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", @"Dock"),
    ];
    DV_ASSERT_EQ(0, reload_main(2, argv_login));
    DV_ASSERT_EQ(0, count_killall_target_spawns("Dock"));
    DV_ASSERT_EQ(0, g_ports_live);

    reset_rl_state();
    g_mock_procs[0] = (mock_proc_t){
        .pid = 843, .info_count = 2, .shared_cache_slide = 0x10000000ULL,
        .images = { "/Users/Shared/.devitrify/libDevitrify.dylib", "/Users/Shared/.devitrify/reload/DevitrifyCore.123.dylib" }
    };
    g_mock_proc_count = 1;
    g_fake_apps = @[
        make_app(843, @"/System/Library/CoreServices/Dock.app", NSApplicationActivationPolicyAccessory, @"com.apple.dock", @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", @"Dock"),
    ];
    DV_ASSERT_EQ(0, reload_main(2, argv_status));
    DV_ASSERT_EQ(0, g_spawn_calls);
    DV_ASSERT_EQ(0, g_ports_live);

    close_tracked_lock_fd();
}

int main(void) {
    char tmpl[] = "/tmp/devitrify-test-reload-XXXXXX";
    if (!mkdtemp(tmpl)) {
        perror("mkdtemp");
        return 1;
    }
    strlcpy(g_rl_root, tmpl, sizeof(g_rl_root));
    snprintf(g_rl_home, sizeof(g_rl_home), "%s/home", g_rl_root);
    snprintf(g_rl_install, sizeof(g_rl_install), "%s/install", g_rl_root);
    snprintf(g_rl_reload, sizeof(g_rl_reload), "%s/reload", g_rl_install);
    snprintf(g_rl_current, sizeof(g_rl_current), "%s/current", g_rl_reload);
    snprintf(g_rl_current_tmp, sizeof(g_rl_current_tmp), "%s/current.tmp", g_rl_reload);
    snprintf(g_rl_disabled, sizeof(g_rl_disabled), "%s/disabled", g_rl_install);
    snprintf(g_rl_bypass, sizeof(g_rl_bypass), "%s/crash-bypass", g_rl_install);
    snprintf(g_rl_lock, sizeof(g_rl_lock), "%s/reload.lock", g_rl_reload);
    snprintf(g_rl_cache_dir, sizeof(g_rl_cache_dir), "%s/cache/", g_rl_root);
    snprintf(g_rl_user_dir, sizeof(g_rl_user_dir), "%s/user/", g_rl_root);

    const char *orig_home = getenv("HOME");
    char saved_home[PATH_MAX] = "";
    if (orig_home) strlcpy(saved_home, orig_home, sizeof(saved_home));

    DV_RUN_TEST(test_safe_boot_strip_ptr_and_helpers);
    DV_RUN_TEST(test_move_to_trash_or_unlink_regressions);
    DV_RUN_TEST(test_clean_old_reloads_and_clear_bypasses);
    DV_RUN_TEST(test_warmup_and_purge_icons);
    DV_RUN_TEST(test_inspect_process_images_regressions);
    DV_RUN_TEST(test_inject_dylib_into_task_regressions);
    DV_RUN_TEST(test_bypass_and_scan_or_inject_apps);
    DV_RUN_TEST(test_reload_main_cli_modes);
    DV_RUN_TEST(test_launchd_dyld_insert_restoration);
    DV_RUN_TEST(test_wait_for_store_index_and_purge_ordering);
    DV_RUN_TEST(test_siri_ai_restart_regressions);
    DV_RUN_TEST(test_menubar_agent_restart_regressions);
    DV_RUN_TEST(test_login_dock_injection_regressions);

    close_tracked_lock_fd();
    if (saved_home[0]) {
        setenv("HOME", saved_home, 1);
    } else {
        unsetenv("HOME");
    }
    rm_rf_temp(g_rl_root);

    DV_TEST_SUMMARY("test_reload");
}
