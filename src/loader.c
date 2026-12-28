// libDevitrify.dylib is what DYLD_INSERT_LIBRARIES points at, so it is loaded into
// every process launched in the user session, including command-line tools. It links
// nothing beyond libSystem and only loads DevitrifyCore.dylib (which links AppKit)
// into processes that already have AppKit (or IconServices for iconservicesagent/Dock).

#include <dlfcn.h>
#include <execinfo.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#ifdef DEVITRIFY_TESTING
#define sysctlbyname dv_ldr_sysctlbyname
#define _NSGetExecutablePath dv_ldr_NSGetExecutablePath
#define _dyld_image_count dv_ldr_dyld_image_count
#define _dyld_get_image_name dv_ldr_dyld_get_image_name
#define _dyld_get_image_header dv_ldr_dyld_get_image_header
#define _dyld_get_image_vmaddr_slide dv_ldr_dyld_get_image_vmaddr_slide
#define _dyld_register_func_for_add_image dv_ldr_dyld_register_func_for_add_image
#define backtrace dv_ldr_backtrace
#define dladdr dv_ldr_dladdr
#define dlopen dv_ldr_dlopen
#define dlsym dv_ldr_dlsym
#define realpath dv_ldr_realpath
#define _os_feature_enabled_impl dv_ldr_os_feature_enabled_impl
#define dyld_program_sdk_at_least dv_ldr_dyld_program_sdk_at_least
#define __builtin_return_address(n) dv_ldr_return_address(n)
static const char *dv_ldr_disabled_file(void);
static const char *dv_ldr_bypass_dir(void);
#endif

#ifndef DEVITRIFY_INSTALL_DIR
#define DEVITRIFY_INSTALL_DIR "/Users/Shared/.devitrify"
#endif
#ifdef DEVITRIFY_TESTING
#define DEVITRIFY_DISABLED_FILE dv_ldr_disabled_file()
#define DEVITRIFY_BYPASS_DIR dv_ldr_bypass_dir()
#else
#define DEVITRIFY_DISABLED_FILE DEVITRIFY_INSTALL_DIR "/disabled"
#define DEVITRIFY_BYPASS_DIR DEVITRIFY_INSTALL_DIR "/crash-bypass"
#endif

static _Atomic int s_appkit_loaded = 0;
#if !defined(__x86_64__) || defined(DEVITRIFY_TESTING)
static _Atomic int s_iconservices_loaded = 0;
#endif
static _Atomic int s_system_disabled = 0;
static _Atomic int s_process_bypassed = 0;
static _Atomic int s_initialized = 0;

// Cached __TEXT [start, end) range of SwiftUICore.framework so interposed
// functions never acquire dyld's runtime lock via dladdr() on hot paths.
static _Atomic uintptr_t s_swiftuicore_text_start = 0;
static _Atomic uintptr_t s_swiftuicore_text_end = 0;

static pthread_once_t s_marker_once = PTHREAD_ONCE_INIT;
static char s_marker[PATH_MAX];
static int s_marker_valid = 0;

#if !defined(__x86_64__) || defined(DEVITRIFY_TESTING)
static int is_safe_boot(void) {
    int val = 0;
    size_t sz = sizeof(val);
    if (sysctlbyname("kern.safeboot", &val, &sz, NULL, 0) == 0) {
        return val != 0;
    }
    return 0;
}
#endif

// Unified executable-name sanitization contract shared with reload.c and DevitrifyCore.m:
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

static void init_process_bypass_marker_path(void) {
    char executable[PATH_MAX];
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size) != 0) {
        s_marker_valid = 0;
        return;
    }

    const char *base = strrchr(executable, '/');
    base = base ? base + 1 : executable;

    char safe_name[256];
    sanitize_exe_name(base, safe_name, sizeof(safe_name));

    int n = snprintf(s_marker, sizeof(s_marker), "%s/%s.bypass", DEVITRIFY_BYPASS_DIR, safe_name);
    if (n <= 0 || (size_t)n >= sizeof(s_marker)) {
        s_marker[0] = '\0';
        s_marker_valid = 0;
        return;
    }
    s_marker_valid = 1;
}

const char *devitrify_process_bypass_marker_path(void) {
    pthread_once(&s_marker_once, init_process_bypass_marker_path);
    return s_marker_valid ? s_marker : NULL;
}

#if !defined(__x86_64__) || defined(DEVITRIFY_TESTING)
// Returns 1 if booted in Safe Mode, 0 otherwise.
static int check_disable_and_bypass_state(void) {
    if (is_safe_boot()) {
        atomic_store_explicit(&s_system_disabled, 1, memory_order_release);
        return 1;
    }
    int disabled = (access(DEVITRIFY_DISABLED_FILE, F_OK) == 0) ? 1 : 0;
    atomic_store_explicit(&s_system_disabled, disabled, memory_order_release);
    const char *marker = devitrify_process_bypass_marker_path();
    if (marker && access(marker, F_OK) == 0) {
        atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
    }
    return 0;
}
#endif

void devitrify_set_system_disabled(int disabled) {
    atomic_store_explicit(&s_system_disabled, disabled ? 1 : 0, memory_order_release);
}

#if !defined(__x86_64__) || defined(DEVITRIFY_TESTING)
static int is_headless_daemon_or_helper_path(const char *exe) {
    if (!exe || !exe[0]) return 0;
    if (strstr(exe, "/usr/libexec/") != NULL) return 1;
    if (strstr(exe, "/Helpers/chrome_crashpad_handler") != NULL) return 1;
    if (strstr(exe, "/Helpers/Google Chrome Helper") != NULL) return 1;
    if (strstr(exe, "/Support/photolibraryd") != NULL) return 1;
    if (strstr(exe, "/PassKitCore.framework/passd") != NULL) return 1;
    if (strstr(exe, "/People.framework/peopled") != NULL) return 1;
    if (strstr(exe, "/CoreServices/diagnostics_agent") != NULL) return 1;
    if (strstr(exe, "/AXAssetLoader.framework/Support/axassetsd") != NULL) return 1;
    return 0;
}

static void cache_swiftuicore_from_header(const struct mach_header *mh, intptr_t slide,
                                          bool name_known_swiftuicore) {
    if (!mh || mh->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh64 = (const struct mach_header_64 *)mh;
    const uint8_t *lc = (const uint8_t *)(mh64 + 1);
    const uint8_t *lc_end = lc + mh64->sizeofcmds;

    bool is_swiftuicore = name_known_swiftuicore;
    uintptr_t text_start = 0, text_end = 0;

    for (uint32_t i = 0; i < mh64->ncmds; i++) {
        if (lc + sizeof(struct load_command) > lc_end) break;
        const struct load_command *cmd = (const struct load_command *)lc;
        if (cmd->cmdsize < sizeof(struct load_command) || lc + cmd->cmdsize > lc_end) break;

        if (!is_swiftuicore && cmd->cmd == LC_ID_DYLIB &&
            cmd->cmdsize >= sizeof(struct dylib_command)) {
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            uint32_t off = dc->dylib.name.offset;
            if (off < cmd->cmdsize) {
                size_t max_len = cmd->cmdsize - off;
                const char *id_name = (const char *)(lc + off);
                if (strnlen(id_name, max_len) < max_len &&
                    strstr(id_name, "/SwiftUICore.framework/") != NULL) {
                    is_swiftuicore = true;
                }
            }
        } else if (cmd->cmd == LC_SEGMENT_64 &&
                   cmd->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__TEXT", sizeof(seg->segname)) == 0 && seg->vmsize > 0) {
                text_start = (uintptr_t)(seg->vmaddr + (uint64_t)slide);
                text_end = text_start + (uintptr_t)seg->vmsize;
            }
        }
        lc += cmd->cmdsize;
    }

    if (is_swiftuicore && text_start < text_end) {
        atomic_store_explicit(&s_swiftuicore_text_end, text_end, memory_order_release);
        atomic_store_explicit(&s_swiftuicore_text_start, text_start, memory_order_release);
    }
}

static void devitrify_on_add_image(const struct mach_header *mh, intptr_t slide) {
    if (atomic_load_explicit(&s_swiftuicore_text_start, memory_order_acquire) != 0) return;
    cache_swiftuicore_from_header(mh, slide, false);
}

static void detect_loaded_frameworks(void) {
    char executable[PATH_MAX] = {0};
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size) != 0) {
        atomic_store_explicit(&s_appkit_loaded, 0, memory_order_release);
        atomic_store_explicit(&s_iconservices_loaded, 0, memory_order_release);
        return;
    }

    if (is_headless_daemon_or_helper_path(executable)) {
        atomic_store_explicit(&s_appkit_loaded, 0, memory_order_release);
        atomic_store_explicit(&s_iconservices_loaded, 0, memory_order_release);
        atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
        return;
    }

    const char *base = strrchr(executable, '/');
    base = base ? base + 1 : executable;
    int is_iconservices_target = (strcmp(base, "iconservicesagent") == 0 ||
                                  strstr(executable, "/Dock.app/Contents/MacOS/Dock") != NULL);

    int appkit = 0;
    int iconservices = 0;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (!appkit && strstr(name, "/AppKit.framework/")) {
            appkit = 1;
        }
        if (is_iconservices_target && !iconservices && strstr(name, "/IconServices.framework/")) {
            iconservices = 1;
        }
        if (strstr(name, "/SwiftUICore.framework/")) {
            cache_swiftuicore_from_header(_dyld_get_image_header(i),
                                          _dyld_get_image_vmaddr_slide(i), true);
        }
        if (appkit && (!is_iconservices_target || iconservices) &&
            atomic_load_explicit(&s_swiftuicore_text_start, memory_order_acquire) != 0) {
            break;
        }
    }
    atomic_store_explicit(&s_appkit_loaded, appkit, memory_order_release);
    atomic_store_explicit(&s_iconservices_loaded, iconservices, memory_order_release);
}
#endif

extern bool _os_feature_enabled_impl(const char *domain, const char *feature);

// When Solarium is disabled system-wide, AppKit and SwiftUI controls must stay classic
// (Solarium.isEnabled == false, Solarium.useMetrics == false), while explicit .glassEffect(...)
// views (such as Calculator's keypad buttons) still need DesignLibrary.GlassMaterialProvider
// to resolve their background layers instead of returning an empty layer array [].
// SwiftUICore's Solarium.computeValues computes EnablementEntry = { level: .compatibility (1),
// criteria: 0x5 } when the SwiftUI/Solarium feature flag is true (via libswiftFeatureFlags)
// and the subsequent Semantics.v7 dyld_program_sdk_at_least check returns false.
static _Thread_local int s_in_solarium_compute_values = 0;
static _Thread_local int s_in_interpose_guard = 0;

static uintptr_t strip_code_ptr(const void *addr) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip((void *)addr, ptrauth_key_return_address);
#else
    return (uintptr_t)addr;
#endif
}

static bool devitrify_addr_in_swiftuicore(const void *address) {
    if (!address) return false;
    uintptr_t start = atomic_load_explicit(&s_swiftuicore_text_start, memory_order_acquire);
    uintptr_t end = atomic_load_explicit(&s_swiftuicore_text_end, memory_order_acquire);
    if (start == 0 || start >= end) return false;
    uintptr_t p = strip_code_ptr(address);
    return (p >= start && p < end);
}

static bool devitrify_caller_is_swiftuicore(void) {
    uintptr_t start = atomic_load_explicit(&s_swiftuicore_text_start, memory_order_acquire);
    uintptr_t end = atomic_load_explicit(&s_swiftuicore_text_end, memory_order_acquire);
    if (start == 0 || start >= end) return false;

    void *bt[8];
    int n = backtrace(bt, 8);
    for (int i = 1; i < n; i++) {
        if (devitrify_addr_in_swiftuicore(bt[i])) {
            return true;
        }
    }
    return false;
}

static bool devitrify_feature_enabled(const char *domain, const char *feature) {
    // Check atomic flags BEFORE touching any _Thread_local variable: DYLD_INTERPOSE runs
    // during early libSystem initialization before TLV thunks are bootstrapped.
    if (!atomic_load_explicit(&s_initialized, memory_order_acquire) ||
        atomic_load_explicit(&s_system_disabled, memory_order_acquire) ||
        atomic_load_explicit(&s_process_bypassed, memory_order_acquire)) {
        return _os_feature_enabled_impl(domain, feature);
    }
    if (s_in_interpose_guard) {
        return _os_feature_enabled_impl(domain, feature);
    }

    s_in_interpose_guard = 1;
    // Clear any stale per-thread Solarium compute flag before a new feature check.
    s_in_solarium_compute_values = 0;

    if (domain && feature) {
        if (!strcmp(domain, "SwiftUI") && !strcmp(feature, "flexiGlassMacOS")) {
            s_in_interpose_guard = 0;
            return true;
        }
        if (!strcmp(domain, "IconServices") && !strcmp(feature, "SolariumCornerRadius")) {
            s_in_interpose_guard = 0;
            return false;
        }
        if (!strcmp(domain, "SwiftUI") && !strcmp(feature, "Solarium")) {
            bool result = false;
            int has_ui_host = atomic_load_explicit(&s_appkit_loaded, memory_order_acquire);
#if !defined(__x86_64__) || defined(DEVITRIFY_TESTING)
            if (!has_ui_host) {
                has_ui_host = atomic_load_explicit(&s_iconservices_loaded, memory_order_acquire);
            }
#endif
            if (has_ui_host && devitrify_caller_is_swiftuicore()) {
                s_in_solarium_compute_values = 1;
                result = true;
            }
            s_in_interpose_guard = 0;
            return result;
        }
    }

    s_in_interpose_guard = 0;
    return _os_feature_enabled_impl(domain, feature);
}

#ifdef DEVITRIFY_TESTING
#define DYLD_INTERPOSE(replacement, replacee)
#else
#define DYLD_INTERPOSE(replacement, replacee) \
    __attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_##replacee \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&replacement, (const void *)(unsigned long)&replacee }
#endif
DYLD_INTERPOSE(devitrify_feature_enabled, _os_feature_enabled_impl);

typedef struct { uint32_t platform; uint32_t version; } devitrify_build_version;
extern bool dyld_program_sdk_at_least(devitrify_build_version version);

#define DEVITRIFY_PLATFORM_MACOS 1U
#define DEVITRIFY_PLATFORM_IOS 2U
#define DEVITRIFY_PLATFORM_MACCATALYST 6U
#define DEVITRIFY_PLATFORM_VERSION_SET 0xFFFFFFFFU

#define DEVITRIFY_COMPATIBILITY_MACOS_SDK 0x000F0000U
#define DEVITRIFY_COMPATIBILITY_IOS_SDK 0x00120000U
#define DEVITRIFY_COMPATIBILITY_VERSION_SET 0x07E8FFFFU

static bool devitrify_version_after_compat(devitrify_build_version version) {
    if (version.platform == DEVITRIFY_PLATFORM_MACOS) {
        return version.version > DEVITRIFY_COMPATIBILITY_MACOS_SDK;
    }
    if (version.platform == DEVITRIFY_PLATFORM_IOS ||
        version.platform == DEVITRIFY_PLATFORM_MACCATALYST) {
        return version.version > DEVITRIFY_COMPATIBILITY_IOS_SDK;
    }
    if (version.platform == DEVITRIFY_PLATFORM_VERSION_SET) {
        return version.version > DEVITRIFY_COMPATIBILITY_VERSION_SET;
    }
    return false;
}

static bool devitrify_program_sdk_at_least(devitrify_build_version version) {
    // Check atomic flags BEFORE touching any _Thread_local variable.
    if (!atomic_load_explicit(&s_initialized, memory_order_acquire) ||
        atomic_load_explicit(&s_system_disabled, memory_order_acquire) ||
        atomic_load_explicit(&s_process_bypassed, memory_order_acquire)) {
        return dyld_program_sdk_at_least(version);
    }
    if (s_in_interpose_guard) {
        return dyld_program_sdk_at_least(version);
    }

    if (s_in_solarium_compute_values) {
        s_in_interpose_guard = 1;
        bool in_swiftuicore = devitrify_addr_in_swiftuicore(__builtin_return_address(0));
        s_in_interpose_guard = 0;
        if (in_swiftuicore && devitrify_version_after_compat(version)) {
            s_in_solarium_compute_values = 0;
            return false;
        }
        // If execution already left SwiftUICore, clear the flag so it never lingers.
        if (!in_swiftuicore) {
            s_in_solarium_compute_values = 0;
        }
    }
    return dyld_program_sdk_at_least(version);
}

DYLD_INTERPOSE(devitrify_program_sdk_at_least, dyld_program_sdk_at_least);

#if !defined(__x86_64__) || defined(DEVITRIFY_TESTING)
// Load DevitrifyCore after verifying the backing file is present, non-empty, and not world-writable.
// Do NOT wrap dlopen() itself in sigsetjmp/siglongjmp: jumping out across dlopen()
// skips dyld's C++ RuntimeLocks destructor and leaves dyld's global ulock permanently
// held by the current thread. DevitrifyCore's own constructor wraps hook installation
// in dv_runFaultTolerant inside the initializer frame so dyld always releases its lock.
static bool safe_dlopen_core(const char *dylib_path) {
    if (!dylib_path || !dylib_path[0]) return false;
    struct stat st;
    if (stat(dylib_path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
        return false;
    }
    if ((st.st_mode & S_IWOTH) != 0) {
        return false;
    }
    return dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL) != NULL;
}

static bool validate_reload_target_path(const char *install_dir, const char *candidate,
                                        char *out_resolved, size_t out_sz) {
    if (!install_dir || !install_dir[0] || !candidate || !candidate[0] || !out_resolved || out_sz < PATH_MAX) {
        return false;
    }
    char resolved_dir[PATH_MAX];
    const char *base_dir = realpath(install_dir, resolved_dir) ? resolved_dir : install_dir;

    char expected_prefix[PATH_MAX];
    int n = snprintf(expected_prefix, sizeof(expected_prefix), "%s/reload/DevitrifyCore.", base_dir);
    if (n <= 0 || (size_t)n >= sizeof(expected_prefix)) {
        return false;
    }

    if (!realpath(candidate, out_resolved)) {
        return false;
    }

    size_t prefix_len = (size_t)n;
    if (strncmp(out_resolved, expected_prefix, prefix_len) != 0) {
        return false;
    }
    // Reject subdirectories under reload/ and require exact ".dylib" suffix.
    const char *rest = out_resolved + prefix_len;
    if (strchr(rest, '/') != NULL) {
        return false;
    }
    size_t rest_len = strlen(rest);
    if (rest_len < 6 || strcmp(rest + rest_len - 6, ".dylib") != 0) {
        return false;
    }
    return true;
}
#endif

#ifndef DEVITRIFY_TESTING
__attribute__((constructor))
#endif
static void devitrify_load_core(void) {
#if defined(__x86_64__)
    // DevitrifyCore.dylib has no x86_64 slice; bypass Rosetta processes so interposers
    // stay consistent and never get stuck enabled when --disable is invoked.
    atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
    atomic_store_explicit(&s_initialized, 1, memory_order_release);
    return;
#else
    // Fast path first: skip CLI tools and denylisted daemons before touching sandbox tokens,
    // sysctl, filesystem markers, or dladdr/realpath.
    detect_loaded_frameworks();
    if (atomic_load_explicit(&s_process_bypassed, memory_order_acquire) ||
        (!atomic_load_explicit(&s_appkit_loaded, memory_order_acquire) &&
         !atomic_load_explicit(&s_iconservices_loaded, memory_order_acquire))) {
        atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
        atomic_store_explicit(&s_initialized, 1, memory_order_release);
        return;
    }

    const char *sb_tok = getenv("DEVITRIFY_SANDBOX_TOKEN");
    if (sb_tok && sb_tok[0]) {
        int64_t (*fn_consume)(const char *) =
            (int64_t (*)(const char *))dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
        if (fn_consume) {
            (void)fn_consume(sb_tok);
        }
    }

    int safe_boot = check_disable_and_bypass_state();
    if (safe_boot || atomic_load_explicit(&s_process_bypassed, memory_order_acquire)) {
        atomic_store_explicit(&s_initialized, 1, memory_order_release);
        return;
    }

    Dl_info info;
    memset(&info, 0, sizeof(info));
    char path[PATH_MAX];
    if (!dladdr((const void *)devitrify_load_core, &info) || !info.dli_fname || !info.dli_fname[0]) {
        atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
        atomic_store_explicit(&s_initialized, 1, memory_order_release);
        return;
    }
    if (!realpath(info.dli_fname, path)) {
        // Under strict App Sandbox, realpath() may fail on ancestor lstat; fall back to dli_fname.
        if (strlcpy(path, info.dli_fname, sizeof(path)) >= sizeof(path)) {
            atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
            atomic_store_explicit(&s_initialized, 1, memory_order_release);
            return;
        }
    }

    char *slash = strrchr(path, '/');
    if (!slash) {
        atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
        atomic_store_explicit(&s_initialized, 1, memory_order_release);
        return;
    }
    *slash = '\0';

    // Track lazily loaded SwiftUICore without dladdr() on interpose hot paths.
    _dyld_register_func_for_add_image(devitrify_on_add_image);
    atomic_store_explicit(&s_initialized, 1, memory_order_release);

    // Even if s_system_disabled is currently 1, we still load DevitrifyCore so the process
    // registers the hot-reload listener and can be re-enabled live via `devitrify-reload --enable`.
    bool loaded = false;
    char reload_path[PATH_MAX];
    int rn = snprintf(reload_path, sizeof(reload_path), "%s/reload/current", path);
    if (rn > 0 && (size_t)rn < sizeof(reload_path)) {
        FILE *f = fopen(reload_path, "r");
        if (f) {
            char line[PATH_MAX] = "";
            if (fgets(line, sizeof(line), f)) {
                size_t len = strlen(line);
                bool truncated = (len == sizeof(line) - 1 && line[len - 1] != '\n');
                if (!truncated) {
                    line[strcspn(line, "\r\n")] = '\0';
                    char resolved_target[PATH_MAX];
                    if (line[0] &&
                        validate_reload_target_path(path, line, resolved_target, sizeof(resolved_target)) &&
                        access(resolved_target, R_OK) == 0) {
                        fclose(f);
                        f = NULL;
                        loaded = safe_dlopen_core(resolved_target);
                    }
                }
            }
            if (f) fclose(f);
        }
    }

    if (!loaded) {
        char core_path[PATH_MAX];
        int cn = snprintf(core_path, sizeof(core_path), "%s/DevitrifyCore.dylib", path);
        if (cn > 0 && (size_t)cn < sizeof(core_path)) {
            loaded = safe_dlopen_core(core_path);
        }
    }

    if (!loaded) {
        // Core failed to load; bypass interposers so this process cannot get stuck half-hooked.
        atomic_store_explicit(&s_process_bypassed, 1, memory_order_release);
    }
#endif
}

#ifdef DEVITRIFY_TESTING
static void dv_loader_reset_state(void) {
    atomic_store_explicit(&s_appkit_loaded, 0, memory_order_release);
    atomic_store_explicit(&s_iconservices_loaded, 0, memory_order_release);
    atomic_store_explicit(&s_system_disabled, 0, memory_order_release);
    atomic_store_explicit(&s_process_bypassed, 0, memory_order_release);
    atomic_store_explicit(&s_initialized, 0, memory_order_release);
    atomic_store_explicit(&s_swiftuicore_text_start, 0, memory_order_release);
    atomic_store_explicit(&s_swiftuicore_text_end, 0, memory_order_release);
    s_in_solarium_compute_values = 0;
    s_in_interpose_guard = 0;
    s_marker_once = (pthread_once_t)PTHREAD_ONCE_INIT;
    memset(s_marker, 0, sizeof(s_marker));
    s_marker_valid = 0;
}
#endif
