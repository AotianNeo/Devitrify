// Hermetic unit + regression + isolated child-process tests for src/loader.c.
// Compiles cleanly as a single translation unit:
//   env -u DYLD_INSERT_LIBRARIES clang -arch arm64 -O0 -g -Wall -Wextra \
//       -DDEVITRIFY_TESTING tests/test_loader.c -o build-test/test_loader

#include "test_c_common.h"

#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

// ---- Stubs & spy state injected into src/loader.c via #ifdef DEVITRIFY_TESTING ----

static char g_tmp_root[PATH_MAX];
static char g_disabled_path[PATH_MAX];
static char g_bypass_dir[PATH_MAX];

static const char *dv_ldr_disabled_file(void) { return g_disabled_path; }
static const char *dv_ldr_bypass_dir(void) { return g_bypass_dir; }

static int g_safeboot_ret = 0;
static int g_safeboot_val = 0;
static int g_safeboot_calls = 0;

static int dv_ldr_sysctlbyname(const char *name, void *oldp, size_t *oldlenp,
                               void *newp, size_t newlen) {
    (void)newp;
    (void)newlen;
    if (name && strcmp(name, "kern.safeboot") == 0) {
        g_safeboot_calls++;
        if (g_safeboot_ret != 0) return g_safeboot_ret;
        if (oldp && oldlenp && *oldlenp >= sizeof(int)) {
            *(int *)oldp = g_safeboot_val;
            *oldlenp = sizeof(int);
        }
        return 0;
    }
    return -1;
}

static const char *g_exe_path = "/Applications/TestApp.app/Contents/MacOS/TestApp";
static int g_exe_ret = 0;

static int dv_ldr_NSGetExecutablePath(char *buf, uint32_t *bufsize) {
    if (g_exe_ret != 0) return g_exe_ret;
    size_t need = strlen(g_exe_path) + 1;
    if (!buf || !bufsize || *bufsize < need) {
        if (bufsize) *bufsize = (uint32_t)need;
        return -1;
    }
    memcpy(buf, g_exe_path, need);
    return 0;
}

static const char *g_dyld_images[16];
static const struct mach_header *g_dyld_headers[16];
static intptr_t g_dyld_slides[16];
static uint32_t g_dyld_image_count = 0;
static int g_add_image_register_calls = 0;
static void (*g_registered_add_image_cb)(const struct mach_header *, intptr_t) = NULL;

static uint32_t dv_ldr_dyld_image_count(void) { return g_dyld_image_count; }
static const char *dv_ldr_dyld_get_image_name(uint32_t index) {
    return (index < g_dyld_image_count) ? g_dyld_images[index] : NULL;
}
static const struct mach_header *dv_ldr_dyld_get_image_header(uint32_t index) {
    return (index < g_dyld_image_count) ? g_dyld_headers[index] : NULL;
}
static intptr_t dv_ldr_dyld_get_image_vmaddr_slide(uint32_t index) {
    return (index < g_dyld_image_count) ? g_dyld_slides[index] : 0;
}
static void dv_ldr_dyld_register_func_for_add_image(void (*fn)(const struct mach_header *, intptr_t)) {
    g_add_image_register_calls++;
    g_registered_add_image_cb = fn;
}

static void *g_bt_frames[8];
static int g_bt_count = 0;

static int dv_ldr_backtrace(void **array, int size) {
    int n = g_bt_count < size ? g_bt_count : size;
    for (int i = 0; i < n; i++) array[i] = g_bt_frames[i];
    return n;
}

static int g_dladdr_default_ret = 0;
static const char *g_dladdr_default_fname = NULL;

static int dv_ldr_dladdr(const void *addr, Dl_info *info) {
    (void)addr;
    memset(info, 0, sizeof(*info));
    info->dli_fname = g_dladdr_default_fname;
    return g_dladdr_default_ret;
}

static char g_last_dlopen_path[PATH_MAX];
static int g_last_dlopen_mode = 0;
static int g_dlopen_calls = 0;
static void *g_dlopen_ret = (void *)0x1234;
static int g_dlopen_fail_first = 0;

static void *dv_ldr_dlopen(const char *path, int mode) {
    g_dlopen_calls++;
    g_last_dlopen_mode = mode;
    if (path) {
        strlcpy(g_last_dlopen_path, path, sizeof(g_last_dlopen_path));
    } else {
        g_last_dlopen_path[0] = '\0';
    }
    if (g_dlopen_fail_first && g_dlopen_calls == 1) {
        return NULL;
    }
    return g_dlopen_ret;
}

static char g_consumed_token[256];
static int g_consume_calls = 0;
static int g_dlsym_has_consume = 1;

static int64_t spy_sandbox_extension_consume(const char *tok) {
    g_consume_calls++;
    if (tok) strlcpy(g_consumed_token, tok, sizeof(g_consumed_token));
    return 1;
}

static void *dv_ldr_dlsym(void *handle, const char *symbol) {
    (void)handle;
    if (symbol && strcmp(symbol, "sandbox_extension_consume") == 0) {
        return g_dlsym_has_consume ? (void *)spy_sandbox_extension_consume : NULL;
    }
    return NULL;
}

static int g_realpath_fail = 0;
static const char *g_realpath_override = NULL;

static char *dv_ldr_realpath(const char *file_name, char *resolved_name) {
    if (g_realpath_fail) return NULL;
    if (g_realpath_override) {
        strlcpy(resolved_name, g_realpath_override, PATH_MAX);
        return resolved_name;
    }
    return realpath(file_name, resolved_name);
}

static bool g_orig_feature_ret = false;
static int g_orig_feature_calls = 0;

bool dv_ldr_os_feature_enabled_impl(const char *domain, const char *feature) {
    (void)domain;
    (void)feature;
    g_orig_feature_calls++;
    return g_orig_feature_ret;
}

static bool g_orig_sdk_ret = true;
static int g_orig_sdk_calls = 0;

static void *g_fake_ret_addr = NULL;
static void *dv_ldr_return_address(int level) {
    (void)level;
    return g_fake_ret_addr;
}

#include "../src/loader.c"

bool dv_ldr_dyld_program_sdk_at_least(devitrify_build_version version) {
    (void)version;
    g_orig_sdk_calls++;
    return g_orig_sdk_ret;
}

// ---- Synthetic Mach-O builder for SwiftUICore __TEXT range caching tests ----

static uint8_t g_fake_macho[1024] __attribute__((aligned(8)));

static const struct mach_header *build_fake_macho(const char *dylib_id, uint64_t text_vmaddr, uint64_t text_vmsize) {
    memset(g_fake_macho, 0, sizeof(g_fake_macho));
    struct mach_header_64 *mh = (struct mach_header_64 *)g_fake_macho;
    mh->magic = MH_MAGIC_64;
    mh->ncmds = 2;

    uint8_t *p = (uint8_t *)(mh + 1);
    struct dylib_command *dc = (struct dylib_command *)p;
    dc->cmd = LC_ID_DYLIB;
    uint32_t name_off = sizeof(struct dylib_command);
    size_t name_len = strlen(dylib_id) + 1;
    uint32_t dc_size = (uint32_t)((name_off + name_len + 7) & ~7U);
    dc->cmdsize = dc_size;
    dc->dylib.name.offset = name_off;
    memcpy(p + name_off, dylib_id, name_len);
    p += dc_size;

    struct segment_command_64 *seg = (struct segment_command_64 *)p;
    seg->cmd = LC_SEGMENT_64;
    seg->cmdsize = sizeof(*seg);
    strlcpy(seg->segname, "__TEXT", sizeof(seg->segname));
    seg->vmaddr = text_vmaddr;
    seg->vmsize = text_vmsize;
    p += seg->cmdsize;

    mh->sizeofcmds = (uint32_t)(p - (uint8_t *)(mh + 1));
    return (const struct mach_header *)mh;
}

// ---- Helpers ----

static void remove_file_if_exists(const char *p) {
    if (p && p[0]) unlink(p);
}

static void write_text_file(const char *path, const char *content) {
    FILE *f = fopen(path, "w");
    if (f) {
        fputs(content, f);
        fclose(f);
    }
    chmod(path, 0644);
}

static void reset_all(void) {
    dv_loader_reset_state();
    g_safeboot_ret = 0;
    g_safeboot_val = 0;
    g_safeboot_calls = 0;
    g_exe_path = "/Applications/TestApp.app/Contents/MacOS/TestApp";
    g_exe_ret = 0;
    g_dyld_image_count = 0;
    memset(g_dyld_images, 0, sizeof(g_dyld_images));
    memset(g_dyld_headers, 0, sizeof(g_dyld_headers));
    memset(g_dyld_slides, 0, sizeof(g_dyld_slides));
    g_add_image_register_calls = 0;
    g_registered_add_image_cb = NULL;
    g_bt_count = 0;
    memset(g_bt_frames, 0, sizeof(g_bt_frames));
    g_dladdr_default_ret = 0;
    g_dladdr_default_fname = NULL;
    g_last_dlopen_path[0] = '\0';
    g_last_dlopen_mode = 0;
    g_dlopen_calls = 0;
    g_dlopen_ret = (void *)0x1234;
    g_dlopen_fail_first = 0;
    g_consumed_token[0] = '\0';
    g_consume_calls = 0;
    g_dlsym_has_consume = 1;
    g_realpath_fail = 0;
    g_realpath_override = NULL;
    g_orig_feature_ret = false;
    g_orig_feature_calls = 0;
    g_orig_sdk_ret = true;
    g_orig_sdk_calls = 0;
    g_fake_ret_addr = NULL;
    unsetenv("DEVITRIFY_SANDBOX_TOKEN");

    remove_file_if_exists(g_disabled_path);
    char cur[PATH_MAX];
    snprintf(cur, sizeof(cur), "%s/reload/current", g_tmp_root);
    remove_file_if_exists(cur);
    char core[PATH_MAX];
    snprintf(core, sizeof(core), "%s/DevitrifyCore.dylib", g_tmp_root);
    remove_file_if_exists(core);
}

// ---- Unit & Regression Tests ----

static void test_is_safe_boot(void) {
    reset_all();
    g_safeboot_val = 0;
    DV_ASSERT_EQ(0, is_safe_boot());

    g_safeboot_val = 1;
    DV_ASSERT_EQ(1, is_safe_boot());

    g_safeboot_ret = -1;
    DV_ASSERT_EQ(0, is_safe_boot());
}

static void test_bypass_marker_path_and_sanitization(void) {
    reset_all();
    g_exe_ret = -1;
    DV_ASSERT_PTR_NULL(devitrify_process_bypass_marker_path());

    // Unified sanitization: spaces & special chars -> '_'
    reset_all();
    g_exe_path = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome (Beta)!";
    const char *p = devitrify_process_bypass_marker_path();
    DV_ASSERT_PTR_NOT_NULL(p);
    char expected[PATH_MAX];
    snprintf(expected, sizeof(expected), "%s/Google_Chrome__Beta__.bypass", g_bypass_dir);
    DV_ASSERT_STR_EQ(expected, p);

    // pthread_once caching: second call returns cached path even if exe path changes
    g_exe_path = "/Applications/OtherApp";
    DV_ASSERT_STR_EQ(expected, devitrify_process_bypass_marker_path());

    // Empty basename ("/Applications/Broken/"), ".", and ".." all map to "unknown"
    reset_all();
    g_exe_path = "/Applications/Broken/";
    p = devitrify_process_bypass_marker_path();
    DV_ASSERT_PTR_NOT_NULL(p);
    snprintf(expected, sizeof(expected), "%s/unknown.bypass", g_bypass_dir);
    DV_ASSERT_STR_EQ(expected, p);

    reset_all();
    g_exe_path = "/tmp/..";
    p = devitrify_process_bypass_marker_path();
    DV_ASSERT_PTR_NOT_NULL(p);
    DV_ASSERT_STR_EQ(expected, p);

    reset_all();
    g_exe_path = ".";
    p = devitrify_process_bypass_marker_path();
    DV_ASSERT_PTR_NOT_NULL(p);
    DV_ASSERT_STR_EQ(expected, p);

    // Bare name without slash
    reset_all();
    g_exe_path = "SimpleTool-1.0_aZ";
    p = devitrify_process_bypass_marker_path();
    DV_ASSERT_PTR_NOT_NULL(p);
    snprintf(expected, sizeof(expected), "%s/SimpleTool-1.0_aZ.bypass", g_bypass_dir);
    DV_ASSERT_STR_EQ(expected, p);

    // Very long executable name (>255 chars) -> safely truncated to 255 chars
    reset_all();
    char long_exe[400];
    strcpy(long_exe, "/bin/");
    memset(long_exe + 5, 'A', 300);
    long_exe[305] = '\0';
    g_exe_path = long_exe;
    p = devitrify_process_bypass_marker_path();
    DV_ASSERT_PTR_NOT_NULL(p);
    DV_ASSERT_EQ(strlen(g_bypass_dir) + 1 + 255 + 7, strlen(p));
}

static void test_check_disable_and_bypass_state(void) {
    reset_all();
    DV_ASSERT_EQ(0, check_disable_and_bypass_state());
    DV_ASSERT_EQ(0, atomic_load(&s_system_disabled));
    DV_ASSERT_EQ(0, atomic_load(&s_process_bypassed));

    // Disabled file present
    reset_all();
    write_text_file(g_disabled_path, "disabled\n");
    DV_ASSERT_EQ(0, check_disable_and_bypass_state());
    DV_ASSERT_EQ(1, atomic_load(&s_system_disabled));
    DV_ASSERT_EQ(0, atomic_load(&s_process_bypassed));

    // Bypass marker present
    reset_all();
    g_exe_path = "/Applications/Calc.app/Contents/MacOS/Calc";
    char marker[PATH_MAX];
    snprintf(marker, sizeof(marker), "%s/Calc.bypass", g_bypass_dir);
    write_text_file(marker, "bypass\n");
    DV_ASSERT_EQ(0, check_disable_and_bypass_state());
    DV_ASSERT_EQ(0, atomic_load(&s_system_disabled));
    DV_ASSERT_EQ(1, atomic_load(&s_process_bypassed));

    // Safe boot returns 1 and sets s_system_disabled = 1
    reset_all();
    g_exe_path = "/Applications/Calc.app/Contents/MacOS/Calc";
    g_safeboot_val = 1;
    DV_ASSERT_EQ(1, check_disable_and_bypass_state());
    DV_ASSERT_EQ(1, atomic_load(&s_system_disabled));
    DV_ASSERT_EQ(0, atomic_load(&s_process_bypassed));
    remove_file_if_exists(marker);

    // devitrify_set_system_disabled
    devitrify_set_system_disabled(7);
    DV_ASSERT_EQ(1, atomic_load(&s_system_disabled));
    devitrify_set_system_disabled(0);
    DV_ASSERT_EQ(0, atomic_load(&s_system_disabled));
}

static void test_headless_denylist_and_framework_detection(void) {
    reset_all();
    DV_ASSERT_EQ(0, is_headless_daemon_or_helper_path(NULL));
    DV_ASSERT_EQ(0, is_headless_daemon_or_helper_path(""));
    DV_ASSERT_EQ(0, is_headless_daemon_or_helper_path("/Applications/Safari.app/Contents/MacOS/Safari"));

    const char *denied[] = {
        "/usr/libexec/trustd",
        "/Applications/Chrome.app/Contents/Frameworks/Helpers/chrome_crashpad_handler",
        "/Applications/Chrome.app/Contents/Frameworks/Helpers/Google Chrome Helper (Renderer)",
        "/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/Support/photolibraryd",
        "/System/Library/PrivateFrameworks/PassKitCore.framework/passd",
        "/System/Library/PrivateFrameworks/People.framework/peopled",
        "/System/Library/CoreServices/diagnostics_agent",
        "/System/Library/PrivateFrameworks/AXAssetLoader.framework/Support/axassetsd"
    };
    for (size_t i = 0; i < sizeof(denied) / sizeof(denied[0]); i++) {
        DV_ASSERT_EQ(1, is_headless_daemon_or_helper_path(denied[i]));
    }

    // _NSGetExecutablePath failure -> both 0
    reset_all();
    g_exe_ret = -1;
    detect_loaded_frameworks();
    DV_ASSERT_EQ(0, atomic_load(&s_appkit_loaded));
    DV_ASSERT_EQ(0, atomic_load(&s_iconservices_loaded));

    // Headless daemon with AppKit loaded -> excluded AND s_process_bypassed set!
    reset_all();
    g_exe_path = "/usr/libexec/some_daemon";
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    detect_loaded_frameworks();
    DV_ASSERT_EQ(0, atomic_load(&s_appkit_loaded));
    DV_ASSERT_EQ(0, atomic_load(&s_iconservices_loaded));
    DV_ASSERT_EQ(1, atomic_load(&s_process_bypassed));

    // Exact basename match for iconservicesagent (substring "/tmp/iconservicesagent_fake" must NOT match)
    reset_all();
    g_exe_path = "/tmp/iconservicesagent_fake";
    g_dyld_images[0] = "/System/Library/PrivateFrameworks/IconServices.framework/Versions/A/IconServices";
    g_dyld_image_count = 1;
    detect_loaded_frameworks();
    DV_ASSERT_EQ(0, atomic_load(&s_iconservices_loaded));

    reset_all();
    g_exe_path = "/System/Library/CoreServices/iconservicesagent";
    g_dyld_images[0] = "/System/Library/PrivateFrameworks/IconServices.framework/Versions/A/IconServices";
    g_dyld_image_count = 1;
    detect_loaded_frameworks();
    DV_ASSERT_EQ(0, atomic_load(&s_appkit_loaded));
    DV_ASSERT_EQ(1, atomic_load(&s_iconservices_loaded));

    // Normal AppKit + SwiftUICore caches SwiftUICore __TEXT [start, end)
    reset_all();
    const struct mach_header *swui_mh = build_fake_macho(
        "/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore",
        0x200000000ULL, 0x100000ULL);
    g_exe_path = "/Applications/TextEdit.app/Contents/MacOS/TextEdit";
    g_dyld_images[0] = NULL;
    g_dyld_images[1] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_images[2] = "/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore";
    g_dyld_headers[2] = swui_mh;
    g_dyld_slides[2] = 0x10000;
    g_dyld_image_count = 3;
    detect_loaded_frameworks();
    DV_ASSERT_EQ(1, atomic_load(&s_appkit_loaded));
    DV_ASSERT_UEQ(0x200010000ULL, atomic_load(&s_swiftuicore_text_start));
    DV_ASSERT_UEQ(0x200110000ULL, atomic_load(&s_swiftuicore_text_end));

    // Lazy add-image callback caches SwiftUICore via LC_ID_DYLIB (and ignores non-SwiftUICore)
    reset_all();
    const struct mach_header *other_mh = build_fake_macho(
        "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation",
        0x300000000ULL, 0x10000ULL);
    devitrify_on_add_image(other_mh, 0);
    DV_ASSERT_UEQ(0, atomic_load(&s_swiftuicore_text_start));

    swui_mh = build_fake_macho(
        "/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore",
        0x400000000ULL, 0x20000ULL);
    devitrify_on_add_image(swui_mh, 0x2000);
    DV_ASSERT_UEQ(0x400002000ULL, atomic_load(&s_swiftuicore_text_start));
    DV_ASSERT_UEQ(0x400022000ULL, atomic_load(&s_swiftuicore_text_end));
    // Already cached -> second call is a fast no-op
    devitrify_on_add_image(other_mh, 0);
    DV_ASSERT_UEQ(0x400002000ULL, atomic_load(&s_swiftuicore_text_start));
}

typedef struct {
    void *swiftuicore_addr;
    bool sdk_result;
} thread_test_ctx_t;

static void *worker_sdk_check(void *arg) {
    thread_test_ctx_t *ctx = (thread_test_ctx_t *)arg;
    // Another thread must NOT see the main thread's _Thread_local s_in_solarium_compute_values!
    g_fake_ret_addr = ctx->swiftuicore_addr;
    devitrify_build_version v_macos26 = { 1, 0x001A0000U };
    ctx->sdk_result = devitrify_program_sdk_at_least(v_macos26);
    return NULL;
}

static void test_feature_flag_and_sdk_interposers_regressions(void) {
    reset_all();
    void *addr_swiftuicore = (void *)0x500001000ULL;
    void *addr_appkit      = (void *)0x600001000ULL;
    void *addr_self        = (void *)0x700001000ULL;

    // 1. Pre-init guard: BEFORE s_initialized == 1, interposers MUST pass through untouched!
    g_orig_feature_ret = false;
    DV_ASSERT_EQ(false, devitrify_feature_enabled("SwiftUI", "flexiGlassMacOS"));
    DV_ASSERT_EQ(1, g_orig_feature_calls);
    g_orig_sdk_ret = true;
    DV_ASSERT_EQ(true, devitrify_program_sdk_at_least((devitrify_build_version){ 1, 0x001A0000U }));
    DV_ASSERT_EQ(1, g_orig_sdk_calls);

    // Initialize + cache SwiftUICore [0x500000000, 0x500010000)
    atomic_store(&s_initialized, 1);
    atomic_store(&s_appkit_loaded, 1);
    atomic_store(&s_swiftuicore_text_start, 0x500000000ULL);
    atomic_store(&s_swiftuicore_text_end, 0x500010000ULL);

    // 2. Disabled / bypassed passthrough
    atomic_store(&s_system_disabled, 1);
    g_orig_feature_ret = true;
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(2, g_orig_feature_calls);
    atomic_store(&s_system_disabled, 0);
    atomic_store(&s_process_bypassed, 1);
    g_orig_feature_ret = false;
    DV_ASSERT_EQ(false, devitrify_feature_enabled("SwiftUI", "flexiGlassMacOS"));
    DV_ASSERT_EQ(3, g_orig_feature_calls);
    atomic_store(&s_process_bypassed, 0);

    // 3. Reentrancy guard prevents nested interception
    s_in_interpose_guard = 1;
    g_orig_feature_ret = false;
    DV_ASSERT_EQ(false, devitrify_feature_enabled("SwiftUI", "flexiGlassMacOS"));
    DV_ASSERT_EQ(4, g_orig_feature_calls);
    s_in_interpose_guard = 0;

    // 4. NULL args and unrelated flags passthrough
    g_orig_feature_ret = true;
    DV_ASSERT_EQ(true, devitrify_feature_enabled(NULL, "Solarium"));
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", NULL));
    DV_ASSERT_EQ(true, devitrify_feature_enabled("AppKit", "Something"));
    DV_ASSERT_EQ(7, g_orig_feature_calls);

    // 5. Active overrides
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", "flexiGlassMacOS"));
    DV_ASSERT_EQ(false, devitrify_feature_enabled("IconServices", "SolariumCornerRadius"));

    // 6. SwiftUI/Solarium from non-SwiftUICore -> false, flag stays 0
    g_bt_frames[0] = addr_self;
    g_bt_frames[1] = addr_appkit;
    g_bt_count = 2;
    DV_ASSERT_EQ(false, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(0, s_in_solarium_compute_values);

    // 7. SwiftUI/Solarium from SwiftUICore -> true & arms _Thread_local flag
    g_bt_frames[1] = addr_swiftuicore;
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(1, s_in_solarium_compute_values);

    // 7b. Regression: deeper stack (frame index 7, beyond old bt[6] limit) still detects SwiftUICore
    for (int fi = 0; fi < 7; fi++) g_bt_frames[fi] = addr_appkit;
    g_bt_frames[7] = addr_swiftuicore;
    g_bt_count = 8;
    s_in_solarium_compute_values = 0;
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(1, s_in_solarium_compute_values);
    g_bt_frames[0] = addr_self;
    g_bt_frames[1] = addr_swiftuicore;
    g_bt_count = 2;

    // 8. Regression: multi-thread isolation — worker thread MUST NOT steal main thread's flag!
    pthread_t th;
    thread_test_ctx_t tctx = { .swiftuicore_addr = addr_swiftuicore, .sdk_result = false };
    g_orig_sdk_ret = true;
    DV_ASSERT_EQ(0, pthread_create(&th, NULL, worker_sdk_check, &tctx));
    DV_ASSERT_EQ(0, pthread_join(th, NULL));
    DV_ASSERT_EQ(true, tctx.sdk_result);        // worker got real SDK result (true)
    DV_ASSERT_EQ(1, s_in_solarium_compute_values); // main thread's TLS flag is intact!

    // 9. Regression: platform-aware devitrify_version_after_compat
    DV_ASSERT_EQ(false, devitrify_version_after_compat((devitrify_build_version){ 1, 0x000F0000U }));
    DV_ASSERT_EQ(true,  devitrify_version_after_compat((devitrify_build_version){ 1, 0x001A0000U }));
    DV_ASSERT_EQ(false, devitrify_version_after_compat((devitrify_build_version){ 2, 0x00120000U })); // iOS 18 -> false!
    DV_ASSERT_EQ(true,  devitrify_version_after_compat((devitrify_build_version){ 2, 0x001A0000U })); // iOS 26 -> true
    DV_ASSERT_EQ(false, devitrify_version_after_compat((devitrify_build_version){ 6, 0x00120000U })); // Catalyst 18 -> false!
    DV_ASSERT_EQ(true,  devitrify_version_after_compat((devitrify_build_version){ 6, 0x001A0000U })); // Catalyst 26 -> true
    DV_ASSERT_EQ(false, devitrify_version_after_compat((devitrify_build_version){ 0xFFFFFFFFU, 0x07E8FFFFU }));
    DV_ASSERT_EQ(true,  devitrify_version_after_compat((devitrify_build_version){ 0xFFFFFFFFU, 0x07E90901U }));
    DV_ASSERT_EQ(false, devitrify_version_after_compat((devitrify_build_version){ 99, 0xFFFFFFFFU })); // unknown platform -> false

    // 10. Regression: AppKit caller must NOT consume SwiftUICore's flag (and clears stale flag)
    g_fake_ret_addr = addr_appkit;
    DV_ASSERT_EQ(true, devitrify_program_sdk_at_least((devitrify_build_version){ 1, 0x001A0000U }));
    DV_ASSERT_EQ(0, s_in_solarium_compute_values); // cleared because execution left SwiftUICore

    // 11. SwiftUICore caller with version > compat consumes flag and returns false!
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(1, s_in_solarium_compute_values);
    g_fake_ret_addr = addr_swiftuicore;
    DV_ASSERT_EQ(false, devitrify_program_sdk_at_least((devitrify_build_version){ 1, 0x001A0000U }));
    DV_ASSERT_EQ(0, s_in_solarium_compute_values);

    // 12. Calling another feature flag clears any unconsumed Solarium flag
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(1, s_in_solarium_compute_values);
    DV_ASSERT_EQ(true, devitrify_feature_enabled("AppKit", "Unrelated"));
    DV_ASSERT_EQ(0, s_in_solarium_compute_values);

    // 13. Regression: Non-AppKit UI hosts with IconServices loaded (e.g. stock macOS 27.2 Dock)
    //     must also enable SwiftUICore Solarium compatibility mode, while pure non-UI hosts stay false.
    atomic_store(&s_appkit_loaded, 0);
    atomic_store(&s_iconservices_loaded, 1);
    g_bt_frames[0] = addr_self;
    g_bt_frames[1] = addr_swiftuicore;
    g_bt_count = 2;
    s_in_solarium_compute_values = 0;
    DV_ASSERT_EQ(true, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(1, s_in_solarium_compute_values);

    g_bt_frames[1] = addr_appkit;
    s_in_solarium_compute_values = 0;
    DV_ASSERT_EQ(false, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(0, s_in_solarium_compute_values);

    atomic_store(&s_iconservices_loaded, 0);
    g_bt_frames[1] = addr_swiftuicore;
    s_in_solarium_compute_values = 0;
    DV_ASSERT_EQ(false, devitrify_feature_enabled("SwiftUI", "Solarium"));
    DV_ASSERT_EQ(0, s_in_solarium_compute_values);
}

static void test_safe_dlopen_core_and_security(void) {
    reset_all();
    DV_ASSERT_EQ(false, safe_dlopen_core(NULL));
    DV_ASSERT_EQ(false, safe_dlopen_core(""));
    DV_ASSERT_EQ(false, safe_dlopen_core(g_tmp_root)); // directory

    char empty_file[PATH_MAX];
    snprintf(empty_file, sizeof(empty_file), "%s/empty.dylib", g_tmp_root);
    write_text_file(empty_file, "");
    DV_ASSERT_EQ(false, safe_dlopen_core(empty_file));
    remove_file_if_exists(empty_file);

    // World-writable (S_IWOTH) file must be rejected!
    char ww_file[PATH_MAX];
    snprintf(ww_file, sizeof(ww_file), "%s/world_writable.dylib", g_tmp_root);
    write_text_file(ww_file, "EVIL");
    chmod(ww_file, 0666);
    DV_ASSERT_EQ(false, safe_dlopen_core(ww_file));
    DV_ASSERT_EQ(0, g_dlopen_calls);
    remove_file_if_exists(ww_file);

    // Valid non-empty 0644 file succeeds
    char good_file[PATH_MAX];
    snprintf(good_file, sizeof(good_file), "%s/good.dylib", g_tmp_root);
    write_text_file(good_file, "GOOD_DYLIB");
    DV_ASSERT_EQ(true, safe_dlopen_core(good_file));
    DV_ASSERT_EQ(1, g_dlopen_calls);
    DV_ASSERT_EQ(RTLD_NOW | RTLD_LOCAL, g_last_dlopen_mode);
    remove_file_if_exists(good_file);
}

static void test_devitrify_load_core_flows_and_regressions(void) {
    char dylib_self[PATH_MAX];
    char core_path[PATH_MAX];
    char cur_file[PATH_MAX];
    char reload_dylib[PATH_MAX];
    char evil_outside[PATH_MAX];
    snprintf(dylib_self, sizeof(dylib_self), "%s/libDevitrify.dylib", g_tmp_root);
    snprintf(core_path, sizeof(core_path), "%s/DevitrifyCore.dylib", g_tmp_root);
    snprintf(cur_file, sizeof(cur_file), "%s/reload/current", g_tmp_root);
    snprintf(reload_dylib, sizeof(reload_dylib), "%s/reload/DevitrifyCore.123.dylib", g_tmp_root);
    snprintf(evil_outside, sizeof(evil_outside), "%s/evil.dylib", g_tmp_root);
    write_text_file(dylib_self, "SELF");
    write_text_file(evil_outside, "EVIL");

    char resolved_root[PATH_MAX];
    DV_ASSERT_PTR_NOT_NULL(realpath(g_tmp_root, resolved_root));
    char expected_core[PATH_MAX], expected_reload[PATH_MAX];
    snprintf(expected_core, sizeof(expected_core), "%s/DevitrifyCore.dylib", resolved_root);
    snprintf(expected_reload, sizeof(expected_reload), "%s/reload/DevitrifyCore.123.dylib", resolved_root);

    // 1. CLI fast path: skips sandbox token, sysctl, dladdr, dlopen, and sets s_process_bypassed = 1!
    reset_all();
    setenv("DEVITRIFY_SANDBOX_TOKEN", "should-not-consume-in-cli", 1);
    g_dyld_images[0] = "/usr/lib/libSystem.B.dylib";
    g_dyld_image_count = 1;
    devitrify_load_core();
    DV_ASSERT_EQ(0, g_consume_calls);
    DV_ASSERT_EQ(0, g_safeboot_calls);
    DV_ASSERT_EQ(0, g_dlopen_calls);
    DV_ASSERT_EQ(1, atomic_load(&s_process_bypassed));
    DV_ASSERT_EQ(1, atomic_load(&s_initialized));

    // 2. Safe boot calls sysctlbyname("kern.safeboot") ONCE (no duplicate) and does not dlopen
    reset_all();
    g_safeboot_val = 1;
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    write_text_file(core_path, "CORE");
    devitrify_load_core();
    DV_ASSERT_EQ(1, g_safeboot_calls);
    DV_ASSERT_EQ(0, g_dlopen_calls);
    DV_ASSERT_EQ(1, atomic_load(&s_system_disabled));
    DV_ASSERT_EQ(1, atomic_load(&s_initialized));

    // 3. Sandbox token consumed for AppKit app; dli_fname == NULL handled safely without crash
    reset_all();
    setenv("DEVITRIFY_SANDBOX_TOKEN", "tok-abc", 1);
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    g_dladdr_default_ret = 1;
    g_dladdr_default_fname = NULL; // must not pass NULL to realpath!
    devitrify_load_core();
    DV_ASSERT_EQ(1, g_consume_calls);
    DV_ASSERT_STR_EQ("tok-abc", g_consumed_token);
    DV_ASSERT_EQ(0, g_dlopen_calls);
    DV_ASSERT_EQ(1, atomic_load(&s_process_bypassed));

    // 4. Sandbox realpath() failure falls back to info.dli_fname and STILL loads DevitrifyCore.dylib!
    reset_all();
    write_text_file(core_path, "CORE");
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    g_dladdr_default_ret = 1;
    g_dladdr_default_fname = dylib_self;
    g_realpath_fail = 1;
    devitrify_load_core();
    DV_ASSERT_EQ(1, g_dlopen_calls);
    DV_ASSERT_STR_EQ(core_path, g_last_dlopen_path);
    DV_ASSERT_EQ(0, atomic_load(&s_process_bypassed));

    // 5. Arbitrary out-of-tree path in reload/current is REJECTED and falls back to DevitrifyCore.dylib!
    reset_all();
    write_text_file(core_path, "CORE");
    write_text_file(cur_file, evil_outside);
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    g_dladdr_default_ret = 1;
    g_dladdr_default_fname = dylib_self;
    devitrify_load_core();
    DV_ASSERT_EQ(1, g_dlopen_calls);
    DV_ASSERT_STR_EQ(expected_core, g_last_dlopen_path);

    // 6. Valid reload/current target where dlopen fails -> falls back to DevitrifyCore.dylib!
    reset_all();
    write_text_file(core_path, "CORE");
    write_text_file(reload_dylib, "RELOAD_CORE");
    write_text_file(cur_file, reload_dylib);
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    g_dladdr_default_ret = 1;
    g_dladdr_default_fname = dylib_self;
    g_dlopen_fail_first = 1; // reload dylib fails -> must fall back to DevitrifyCore.dylib
    devitrify_load_core();
    DV_ASSERT_EQ(2, g_dlopen_calls);
    DV_ASSERT_STR_EQ(expected_core, g_last_dlopen_path);
    DV_ASSERT_EQ(0, atomic_load(&s_process_bypassed));

    // 7. Valid reload/current succeeds directly -> 1 dlopen call, add-image registered
    reset_all();
    write_text_file(core_path, "CORE");
    write_text_file(reload_dylib, "RELOAD_CORE");
    write_text_file(cur_file, reload_dylib);
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    g_dladdr_default_ret = 1;
    g_dladdr_default_fname = dylib_self;
    devitrify_load_core();
    DV_ASSERT_EQ(1, g_dlopen_calls);
    DV_ASSERT_STR_EQ(expected_reload, g_last_dlopen_path);
    DV_ASSERT_EQ(1, g_add_image_register_calls);
    DV_ASSERT_EQ(0, atomic_load(&s_process_bypassed));

    // 8. If both reload and DevitrifyCore fail to load -> sets s_process_bypassed = 1
    reset_all();
    write_text_file(core_path, "CORE");
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    g_dladdr_default_ret = 1;
    g_dladdr_default_fname = dylib_self;
    g_dlopen_ret = NULL;
    devitrify_load_core();
    DV_ASSERT_EQ(1, g_dlopen_calls);
    DV_ASSERT_EQ(1, atomic_load(&s_process_bypassed));

    // 9. System disabled (non-safe-boot) STILL loads DevitrifyCore so hot-reload listener registers
    reset_all();
    write_text_file(g_disabled_path, "disabled\n");
    write_text_file(core_path, "CORE");
    g_dyld_images[0] = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit";
    g_dyld_image_count = 1;
    g_dladdr_default_ret = 1;
    g_dladdr_default_fname = dylib_self;
    devitrify_load_core();
    DV_ASSERT_EQ(1, atomic_load(&s_system_disabled));
    DV_ASSERT_EQ(1, g_dlopen_calls);

    remove_file_if_exists(reload_dylib);
    remove_file_if_exists(evil_outside);
    remove_file_if_exists(dylib_self);
}

static int run_cmd_no_dyld(const char *const argv[], const char *extra_env) {
    char *envp[8];
    int n = 0;
    char path_buf[512];
    const char *path_env = getenv("PATH");
    snprintf(path_buf, sizeof(path_buf), "PATH=%s", path_env ? path_env : "/usr/bin:/bin");
    envp[n++] = path_buf;
    if (extra_env) envp[n++] = (char *)extra_env;
    envp[n] = NULL;

    pid_t pid = -1;
    int rc = posix_spawn(&pid, argv[0], NULL, NULL, (char *const *)argv, envp);
    if (rc != 0) return -1;
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return -1;
    return (WIFEXITED(status)) ? WEXITSTATUS(status) : -1;
}

static void test_isolated_child_dyld_insert_smoke(void) {
    char child_src[PATH_MAX], child_bin[PATH_MAX], test_dylib[PATH_MAX], install_def[PATH_MAX + 32];
    snprintf(child_src, sizeof(child_src), "%s/smoke_child.c", g_tmp_root);
    snprintf(child_bin, sizeof(child_bin), "%s/smoke_child", g_tmp_root);
    snprintf(test_dylib, sizeof(test_dylib), "%s/smoke_libDevitrify.dylib", g_tmp_root);
    snprintf(install_def, sizeof(install_def), "-DDEVITRIFY_INSTALL_DIR=\"%s\"", g_tmp_root);

    write_text_file(child_src,
        "#include <dlfcn.h>\n"
        "#include <stdio.h>\n"
        "int main(void) {\n"
        "    void *fn = dlsym(RTLD_DEFAULT, \"devitrify_set_system_disabled\");\n"
        "    const char *(*mp)(void) = (const char *(*)(void))dlsym(RTLD_DEFAULT, \"devitrify_process_bypass_marker_path\");\n"
        "    if (!fn || !mp) return 2;\n"
        "    const char *p = mp();\n"
        "    if (!p) return 3;\n"
        "    return 0;\n"
        "}\n");

    const char *loader_src = "src/loader.c";
    char alt_loader_src[PATH_MAX];
    if (access(loader_src, R_OK) != 0) {
        snprintf(alt_loader_src, sizeof(alt_loader_src), "%s", __FILE__);
        char *sl = strrchr(alt_loader_src, '/');
        if (sl) {
            *sl = '\0';
            sl = strrchr(alt_loader_src, '/');
            if (sl) {
                *sl = '\0';
                strlcat(alt_loader_src, "/src/loader.c", sizeof(alt_loader_src));
                loader_src = alt_loader_src;
            }
        }
    }
    DV_ASSERT_EQ(0, access(loader_src, R_OK));

    const char *cc_dylib[] = {
        "/usr/bin/clang", "-O2", "-Wall", "-Wextra", "-arch", "arm64", "-arch", "x86_64",
        "-dynamiclib", install_def, loader_src, "-o", test_dylib, NULL
    };
    DV_ASSERT_EQ(0, run_cmd_no_dyld(cc_dylib, NULL));

    const char *sign_dylib[] = { "/usr/bin/codesign", "-s", "-", "-f", test_dylib, NULL };
    DV_ASSERT_EQ(0, run_cmd_no_dyld(sign_dylib, NULL));

    const char *cc_child[] = {
        "/usr/bin/clang", "-O0", "-arch", "arm64", child_src, "-o", child_bin, NULL
    };
    DV_ASSERT_EQ(0, run_cmd_no_dyld(cc_child, NULL));

    const char *sign_child[] = { "/usr/bin/codesign", "-s", "-", "-f", child_bin, NULL };
    DV_ASSERT_EQ(0, run_cmd_no_dyld(sign_child, NULL));

    char dyld_env[PATH_MAX + 32];
    snprintf(dyld_env, sizeof(dyld_env), "DYLD_INSERT_LIBRARIES=%s", test_dylib);
    const char *run_child[] = { child_bin, NULL };
    DV_ASSERT_EQ(0, run_cmd_no_dyld(run_child, dyld_env));

    remove_file_if_exists(child_src);
    remove_file_if_exists(child_bin);
    remove_file_if_exists(test_dylib);
}

int main(void) {
    char tmpl[] = "/tmp/devitrify-test-loader-XXXXXX";
    if (!mkdtemp(tmpl)) {
        perror("mkdtemp");
        return 1;
    }
    strlcpy(g_tmp_root, tmpl, sizeof(g_tmp_root));
    snprintf(g_disabled_path, sizeof(g_disabled_path), "%s/disabled", g_tmp_root);
    snprintf(g_bypass_dir, sizeof(g_bypass_dir), "%s/crash-bypass", g_tmp_root);

    char reload_dir[PATH_MAX];
    snprintf(reload_dir, sizeof(reload_dir), "%s/reload", g_tmp_root);
    mkdir(g_bypass_dir, 0755);
    mkdir(reload_dir, 0755);

    DV_RUN_TEST(test_is_safe_boot);
    DV_RUN_TEST(test_bypass_marker_path_and_sanitization);
    DV_RUN_TEST(test_check_disable_and_bypass_state);
    DV_RUN_TEST(test_headless_denylist_and_framework_detection);
    DV_RUN_TEST(test_feature_flag_and_sdk_interposers_regressions);
    DV_RUN_TEST(test_safe_dlopen_core_and_security);
    DV_RUN_TEST(test_devitrify_load_core_flows_and_regressions);
    DV_RUN_TEST(test_isolated_child_dyld_insert_smoke);

    reset_all();
    rmdir(g_bypass_dir);
    rmdir(reload_dir);
    rmdir(g_tmp_root);

    DV_TEST_SUMMARY("test_loader");
}
