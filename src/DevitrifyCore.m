#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <errno.h>
#import <execinfo.h>
#import <fcntl.h>
#import <limits.h>
#import <math.h>
#import <notify.h>
#import <os/lock.h>
#import <pthread.h>
#import <signal.h>
#import <setjmp.h>
#import <stdatomic.h>
#import <time.h>
#import <unistd.h>
#import <libkern/OSCacheControl.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <ImageIO/ImageIO.h>
#if __has_feature(ptrauth_calls)
#import <ptrauth.h>
#endif

#ifdef DEVITRIFY_TESTING
static NSString *s_dv_test_install_dir = nil;
static Class s_dv_test_host_class = Nil;
static void *s_dv_test_loader_handle = NULL;
static NSString *s_dv_test_exe_path = nil;
static NSString *s_dv_test_bundle_id = nil;
static Class s_dv_test_trackpad_defaults_class = Nil;
static NSString *s_dv_test_launchpad_app_path = nil;
static int s_dv_test_launchpad_pinch_override = -1; // -1=read prefs, 0=NO, 1=YES
static Class s_dv_test_modern_floor_class = Nil;
static int s_dv_test_dock_dark_override = -1;
static int s_dv_test_dock_reduce_transparency_override = -1;
static int s_dv_test_dock_increase_contrast_override = -1;
static int s_dv_test_dock_reduce_desktop_tinting_override = -1;
static Class s_dv_test_status_bar_window_class = Nil;
static NSArray *s_dv_test_screens = nil;
static CGDirectDisplayID (*s_dv_test_display_id_from_uuid)(NSString *) = NULL;
static Class s_dv_test_icon_manager_class = Nil;
static Class s_dv_test_ifimage_class = Nil;
static BOOL s_dv_test_use_nsapp_override = NO;
static id s_dv_test_nsapp_override = nil;
static int (*s_dv_test_notify_register_dispatch)(const char *, int *, dispatch_queue_t, notify_handler_t) = NULL;
static void *(*s_dv_test_reload_dlopen)(const char *, int) = NULL;
static BOOL s_dv_test_pretend_not_main_thread = NO;
static NSString *dv_test_installDir(void) {
    return s_dv_test_install_dir ?: @"/tmp/devitrify-testing-unset";
}
#define DEVITRIFY_INSTALL_DIR   dv_test_installDir()
#define DEVITRIFY_DISABLED_PATH [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"disabled"]
#define DEVITRIFY_BYPASS_DIR    [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"crash-bypass"]
#define DEVITRIFY_BLUR_PATH     [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"blur-radius"]
#define DEVITRIFY_CURRENT_PATH  [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"reload/current"]
#define DEVITRIFY_CORE_PATH     [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"DevitrifyCore.dylib"]
#define DEVITRIFY_LOADER_PATH   [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"libDevitrify.dylib"]
#define DEVITRIFY_CLASSIC_DOCK_PATH [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"Dock.app/Contents/MacOS/Dock"]
#define DEVITRIFY_LAUNCHPAD_APP_PATH (s_dv_test_launchpad_app_path ?: [DEVITRIFY_INSTALL_DIR stringByAppendingPathComponent:@"_test_applications/Launchpad.app"])
#else
#define DEVITRIFY_INSTALL_DIR   @"/Users/Shared/.devitrify"
#define DEVITRIFY_DISABLED_PATH DEVITRIFY_INSTALL_DIR @"/disabled"
#define DEVITRIFY_BYPASS_DIR    DEVITRIFY_INSTALL_DIR @"/crash-bypass"
#define DEVITRIFY_BLUR_PATH     DEVITRIFY_INSTALL_DIR @"/blur-radius"
#define DEVITRIFY_CURRENT_PATH  DEVITRIFY_INSTALL_DIR @"/reload/current"
#define DEVITRIFY_CORE_PATH     DEVITRIFY_INSTALL_DIR @"/DevitrifyCore.dylib"
#define DEVITRIFY_LOADER_PATH   DEVITRIFY_INSTALL_DIR @"/libDevitrify.dylib"
#define DEVITRIFY_CLASSIC_DOCK_PATH DEVITRIFY_INSTALL_DIR @"/Dock.app/Contents/MacOS/Dock"
#define DEVITRIFY_LAUNCHPAD_APP_PATH @"/Applications/Launchpad.app"
#endif

#define DEVITRIFY_REFRESH_ICONS_NOTIFY "com.aotianneo.devitrify.refreshIcons"

static _Atomic int s_core_hooks_disabled = 0;

static inline BOOL dv_hooksDisabled(void) {
    return atomic_load_explicit(&s_core_hooks_disabled, memory_order_acquire) != 0;
}

static inline void dv_setHooksDisabled(BOOL disabled) {
    atomic_store_explicit(&s_core_hooks_disabled, disabled ? 1 : 0, memory_order_release);
}

// In dispatch_main()-driven daemons (e.g. iconservicesagent), the main queue drains on
// pthread workqueue threads where [NSThread isMainThread] (pthread_main_np()) is NO.
// Checking the current dispatch queue label recognizes main-queue execution accurately
// and avoids misclassifying it as a background thread.
static BOOL dv_isOnMainQueue(void) {
#ifdef DEVITRIFY_TESTING
    if (!s_dv_test_pretend_not_main_thread && [NSThread isMainThread]) return YES;
#else
    if ([NSThread isMainThread]) return YES;
#endif
    const char *cur = dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL);
    const char *mainLbl = dispatch_queue_get_label(dispatch_get_main_queue());
    return (cur && mainLbl && strcmp(cur, mainLbl) == 0);
}

static BOOL dv_isSafeBoot(void) {
    int val = 0;
    size_t sz = sizeof(val);
    if (sysctlbyname("kern.safeboot", &val, &sz, NULL, 0) == 0) {
        return val != 0;
    }
    return NO;
}

// Always anchor process-wide associated registries on NSObject so AppKit
// lazy-loading never causes the host class to drift between hot-reloads.
static inline Class dv_hostClass(void) {
#ifdef DEVITRIFY_TESTING
    if (s_dv_test_host_class) return s_dv_test_host_class;
#endif
    return objc_getClass("NSObject");
}

// Pre-resolved handles populated outside dv_runFaultTolerant() so neither hook
// installation nor signal-recovery paths ever invoke dlopen() under sigsetjmp.
static _Atomic(void *) s_cached_appkit_handle = NULL;
static _Atomic(void *) s_cached_swiftuicore_handle = NULL;
static _Atomic(void *) s_cached_spotlight_ui_handle = NULL;
#ifndef DEVITRIFY_TESTING
static void *s_cached_loader_handle = NULL;
static void (*s_cached_loader_set_disabled)(int) = NULL;
static const char *(*s_cached_loader_bypass_path)(void) = NULL;
#endif

static void dv_preResolveFrameworkHandles(void) {
#ifndef DEVITRIFY_TESTING
    static dispatch_once_t s_loaderOnce;
    dispatch_once(&s_loaderOnce, ^{
        s_cached_loader_handle = dlopen(DEVITRIFY_LOADER_PATH.UTF8String, RTLD_LAZY | RTLD_NOLOAD);
        if (s_cached_loader_handle) {
            s_cached_loader_set_disabled = dlsym(s_cached_loader_handle, "devitrify_set_system_disabled");
            s_cached_loader_bypass_path = dlsym(s_cached_loader_handle, "devitrify_process_bypass_marker_path");
        }
    });
#endif
    if (!atomic_load_explicit(&s_cached_appkit_handle, memory_order_acquire)) {
        void *h = dlopen("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", RTLD_LAZY | RTLD_NOLOAD);
        if (h) atomic_store_explicit(&s_cached_appkit_handle, h, memory_order_release);
    }
    if (!atomic_load_explicit(&s_cached_swiftuicore_handle, memory_order_acquire)) {
        void *h = dlopen("/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore", RTLD_LAZY | RTLD_NOLOAD);
        if (h) atomic_store_explicit(&s_cached_swiftuicore_handle, h, memory_order_release);
    }
    if (!atomic_load_explicit(&s_cached_spotlight_ui_handle, memory_order_acquire)) {
        void *h = dlopen("/System/Library/PrivateFrameworks/SpotlightUIInternal.framework/Versions/A/SpotlightUIInternal", RTLD_LAZY | RTLD_NOLOAD);
        if (h) atomic_store_explicit(&s_cached_spotlight_ui_handle, h, memory_order_release);
    }
}

static void *dv_loaderHandle(void) {
#ifdef DEVITRIFY_TESTING
    return s_dv_test_loader_handle;
#else
    return s_cached_loader_handle;
#endif
}

static void dv_setLoaderSystemDisabled(BOOL disabled) {
    dv_setHooksDisabled(disabled);
#ifdef DEVITRIFY_TESTING
    void *ldr = dv_loaderHandle();
    void (*fn)(int) = ldr ? dlsym(ldr, "devitrify_set_system_disabled") : NULL;
    if (fn) fn(disabled ? 1 : 0);
#else
    if (s_cached_loader_set_disabled) {
        s_cached_loader_set_disabled(disabled ? 1 : 0);
    }
#endif
}

static BOOL dv_isSystemDisabledOnDisk(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:DEVITRIFY_DISABLED_PATH];
}

// Unified executable-name sanitization shared with loader.c and reload.c:
// keep only [A-Za-z0-9._-], replace all other bytes with '_', and map
// empty / "." / ".." to "unknown".
static NSString *dv_sanitizeExeName(NSString *rawName) {
    if (!rawName.length) return @"unknown";
    const char *src = rawName.UTF8String;
    if (!src || !src[0]) return @"unknown";
    char buf[256];
    size_t j = 0;
    for (size_t i = 0; src[i] != '\0' && j + 1 < sizeof(buf); i++) {
        unsigned char c = (unsigned char)src[i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
            buf[j++] = (char)c;
        } else {
            buf[j++] = '_';
        }
    }
    buf[j] = '\0';
    if (j == 0 || strcmp(buf, ".") == 0 || strcmp(buf, "..") == 0) {
        return @"unknown";
    }
    return [NSString stringWithUTF8String:buf];
}

static NSString *dv_processBypassMarkerPath(void) {
#ifdef DEVITRIFY_TESTING
    void *ldr = dv_loaderHandle();
    const char *(*fn)(void) = ldr ? dlsym(ldr, "devitrify_process_bypass_marker_path") : NULL;
    const char *cpath = fn ? fn() : NULL;
#else
    const char *cpath = s_cached_loader_bypass_path ? s_cached_loader_bypass_path() : NULL;
#endif
    if (cpath && cpath[0]) return [NSString stringWithUTF8String:cpath];
#ifdef DEVITRIFY_TESTING
    NSString *rawExe = s_dv_test_exe_path ? [s_dv_test_exe_path lastPathComponent]
        : ([NSBundle.mainBundle.executablePath lastPathComponent] ?: NSProcessInfo.processInfo.processName);
#else
    NSString *rawExe = [NSBundle.mainBundle.executablePath lastPathComponent] ?: NSProcessInfo.processInfo.processName;
#endif
    NSString *safeExe = dv_sanitizeExeName(rawExe);
    return [NSString stringWithFormat:@"%@/%@.bypass", DEVITRIFY_BYPASS_DIR, safeExe];
}

static BOOL dv_isProcessBypassedOnDisk(void) {
    NSString *path = dv_processBypassMarkerPath();
    return path && [NSFileManager.defaultManager fileExistsAtPath:path];
}

// Async-signal-safe helper used after siglongjmp from a signal handler so
// recovery never invokes Objective-C / Foundation / malloc / dlopen.
static size_t dv_appendSignedInt(char *dst, size_t cap, size_t pos, int val) {
    char tmp[24];
    size_t n = 0;
    unsigned int u = 0;
    if (val < 0) {
        if (pos + 1 < cap) dst[pos++] = '-';
        u = (unsigned int)(-(val + 1)) + 1U;
    } else {
        u = (unsigned int)val;
    }
    do {
        tmp[n++] = (char)('0' + (u % 10U));
        u /= 10U;
    } while (u > 0 && n < sizeof(tmp));
    while (n > 0 && pos + 1 < cap) {
        dst[pos++] = tmp[--n];
    }
    return pos;
}

static size_t dv_appendLiteral(char *dst, size_t cap, size_t pos, const char *lit) {
    while (*lit && pos + 1 < cap) {
        dst[pos++] = *lit++;
    }
    return pos;
}

static void dv_writeBypassMarkerAsyncSafe(const char *dirPath, const char *filePath, int sig) {
    if (!filePath || !filePath[0]) return;
    if (dirPath && dirPath[0]) {
        (void)mkdir(dirPath, 0755);
    }
    int fd = open(filePath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return;
    char buf[96];
    size_t pos = 0;
    pos = dv_appendLiteral(buf, sizeof(buf), pos, "signal=");
    pos = dv_appendSignedInt(buf, sizeof(buf), pos, sig);
    pos = dv_appendLiteral(buf, sizeof(buf), pos, " pid=");
    pos = dv_appendSignedInt(buf, sizeof(buf), pos, (int)getpid());
    pos = dv_appendLiteral(buf, sizeof(buf), pos, "\n");
    (void)write(fd, buf, pos);
    (void)close(fd);
}

static void dv_markProcessBypassedOnDisk(int sig) {
    NSString *path = dv_processBypassMarkerPath();
    if (!path.length) return;
    [NSFileManager.defaultManager createDirectoryAtPath:DEVITRIFY_BYPASS_DIR
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    dv_writeBypassMarkerAsyncSafe(DEVITRIFY_BYPASS_DIR.UTF8String, path.UTF8String, sig);
}

#pragma mark - Idempotent Swizzle & Inline Patch Registry

static os_unfair_lock s_registry_lock = OS_UNFAIR_LOCK_INIT;

static NSMutableDictionary *dv_registryMapLocked(const char *selName) {
    Class host = dv_hostClass();
    const void *key = (const void *)sel_registerName(selName);
    NSMutableDictionary *map = objc_getAssociatedObject(host, key);
    if (!map) {
        map = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(host, key, map, OBJC_ASSOCIATION_RETAIN);
    }
    return map;
}

// Process-wide maps stored on dv_hostClass() so hot-reloads never chain swizzles
// or lose original implementations/bytes, and can restore all hooks on demand.
#if defined(__arm64__) || defined(DEVITRIFY_TESTING)
static NSMutableDictionary<NSNumber *, NSData *> *dv_inlinePatchMap(void) {
    os_unfair_lock_lock(&s_registry_lock);
    NSMutableDictionary<NSNumber *, NSData *> *map = dv_registryMapLocked("dv_inlinePatchMap");
    os_unfair_lock_unlock(&s_registry_lock);
    return map;
}
#endif

static NSMutableSet<NSNumber *> *dv_dynamicInterposeReadOnlySlotSetLocked(void) {
    Class host = dv_hostClass();
    const void *key = (const void *)sel_registerName("dv_dynamicInterposeReadOnlySlotSet");
    NSMutableSet<NSNumber *> *set = objc_getAssociatedObject(host, key);
    if (!set) {
        set = [NSMutableSet set];
        objc_setAssociatedObject(host, key, set, OBJC_ASSOCIATION_RETAIN);
    }
    return set;
}

#pragma mark - Page Helpers, Hardware TPRO Unlock & Dynamic Interpose

struct dv_dyld_interpose_tuple {
    const void *replacement;
    const void *replacee;
};

static inline vm_size_t dv_pageSize(void) {
    return (vm_size_t)(vm_page_size ? vm_page_size : 0x4000);
}

static inline void dv_pageRange(uintptr_t addr, size_t len, vm_address_t *outStart, vm_size_t *outLen) {
    vm_size_t psz = dv_pageSize();
    uintptr_t mask = (uintptr_t)(psz - 1);
    vm_address_t start = (vm_address_t)(addr & ~mask);
    uintptr_t endAddr = (len > 0 && addr <= UINTPTR_MAX - len) ? (addr + len) : addr;
    uintptr_t endAligned = (endAddr <= UINTPTR_MAX - mask) ? ((endAddr + mask) & ~mask) : (uintptr_t)start + (uintptr_t)psz;
    if (endAligned <= (uintptr_t)start) endAligned = (uintptr_t)start + (uintptr_t)psz;
    *outStart = start;
    *outLen = (vm_size_t)(endAligned - (uintptr_t)start);
}

#if defined(__arm64__)
static inline int64_t dv_signExtend(uint32_t val, unsigned bits) {
    uint64_t signBit = 1ULL << (bits - 1U);
    uint64_t mask = (1ULL << bits) - 1ULL;
    uint64_t masked = (uint64_t)val & mask;
    return (int64_t)((masked ^ signBit) - signBit);
}
#endif

static inline uintptr_t dv_untagAddress(uintptr_t addr) {
#if defined(__arm64__)
    // ARM64 Top-Byte Ignore (TBI) / MTE heap pointers carry a tag in bits [63:56].
    // Mach VM queries (vm_region_64) require the untagged canonical address while
    // actual memory dereferences keep the original tagged pointer.
    return addr & (uintptr_t)0x00ffffffffffffffULL;
#else
    return addr;
#endif
}

static BOOL dv_queryRegionProtection(uintptr_t addr, size_t len, vm_prot_t *outProt) {
    uintptr_t queryAddr = dv_untagAddress(addr);
    if (!queryAddr || len == 0 || queryAddr > UINTPTR_MAX - len) return NO;
    vm_address_t region = (vm_address_t)queryAddr;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objName = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &region, &regionSize,
                                    VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                    &count, &objName);
    if (objName != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), objName);
    }
    if (kr != KERN_SUCCESS) return NO;
    if ((uintptr_t)region > queryAddr ||
        (uintptr_t)regionSize < len ||
        (queryAddr - (uintptr_t)region) > ((uintptr_t)regionSize - len)) {
        return NO;
    }
    if (outProt) *outProt = info.protection;
    return YES;
}

#if defined(__arm64__)
static inline BOOL dv_isReadableAddress(uintptr_t addr, size_t len) {
    vm_prot_t prot = 0;
    return dv_queryRegionProtection(addr, len, &prot) && ((prot & VM_PROT_READ) != 0);
}

static inline BOOL dv_isReadWriteAddress(uintptr_t addr, size_t len) {
    vm_prot_t prot = 0;
    return dv_queryRegionProtection(addr, len, &prot) &&
           ((prot & (VM_PROT_READ | VM_PROT_WRITE)) == (VM_PROT_READ | VM_PROT_WRITE));
}
#endif

static inline void dv_tproMakeWritable(void) {
#if defined(__arm64__)
    uint8_t mode = *(volatile uint8_t *)0xfffffc10cULL;
    if (mode == 2 || mode == 3) {
        uint64_t val = *(volatile uint64_t *)0xfffffc0d0ULL;
        __asm__ volatile("dmb ishst\n\tmsr S3_6_C15_C1_5, %0\n\tisb" :: "r"(val) : "memory");
    }
#endif
}

static inline void dv_tproMakeReadonly(void) {
#if defined(__arm64__)
    uint8_t mode = *(volatile uint8_t *)0xfffffc10cULL;
    if (mode == 2 || mode == 3) {
        uint64_t val = *(volatile uint64_t *)0xfffffc0d8ULL;
        __asm__ volatile("dmb ishst\n\tmsr S3_6_C15_C1_5, %0\n\tisb" :: "r"(val) : "memory");
    }
#endif
}

static inline uintptr_t dv_stripFnPtr(const void *ptr) {
    if (!ptr) return 0;
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip((void *)ptr, ptrauth_key_function_pointer) & 0x00007fffffffffffULL;
#else
    return (uintptr_t)ptr & 0x00007fffffffffffULL;
#endif
}

static inline void *dv_signAuthGotSlot(const void *replacement, void **slot) {
#if __has_feature(ptrauth_calls)
    void *raw = ptrauth_strip((void *)replacement, ptrauth_key_function_pointer);
    return ptrauth_sign_unauthenticated(raw, ptrauth_key_asia, slot);
#else
    (void)slot;
    return (void *)replacement;
#endif
}

#if defined(__arm64__)
static uint64_t dv_decodeAdrpAdd(const uint32_t *insns, uint32_t reg);
#endif

static void dv_writeGotSlot(void **slot, void *newSignedVal, BOOL isConstSegment) {
    if (!slot) return;

    vm_prot_t origProt = 0;
    BOOL wasReadOnly = isConstSegment;
    if (dv_queryRegionProtection((uintptr_t)slot, sizeof(void *), &origProt)) {
        if ((origProt & VM_PROT_WRITE) == 0) {
            wasReadOnly = YES;
        }
    }

    vm_address_t page = 0;
    vm_size_t pageLen = 0;
    dv_pageRange((uintptr_t)slot, sizeof(void *), &page, &pageLen);
    if (vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
        return;
    }

    os_unfair_lock_lock(&s_registry_lock);
    NSMutableDictionary<NSNumber *, NSValue *> *slotMap = dv_registryMapLocked("dv_dynamicInterposeSlotMap");
    NSNumber *slotKey = @((uintptr_t)slot);
    if (!slotMap[slotKey]) {
        slotMap[slotKey] = [NSValue valueWithPointer:*slot];
    }
    if (wasReadOnly) {
        [dv_dynamicInterposeReadOnlySlotSetLocked() addObject:slotKey];
    }
    os_unfair_lock_unlock(&s_registry_lock);

    // Always bracket writes with TPRO unlock because both __AUTH_CONST and
    // __DATA_CONST can be TPRO-protected on M3/M4 Apple Silicon.
    dv_tproMakeWritable();
    *slot = newSignedVal;
    dv_tproMakeReadonly();

    if (wasReadOnly) {
        (void)vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ);
    }
}

static void dv_dyld_dynamic_interpose(const struct mach_header *mh_raw, const struct dv_dyld_interpose_tuple array[], size_t count) {
    if (!mh_raw || !array || count == 0) return;
    if (mh_raw->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)mh_raw;

#if defined(__arm64__)
    unsigned long text_sz = 0;
    const uint32_t *code = (const uint32_t *)getsectiondata(mh, "__TEXT", "__text", &text_sz);
    if (code && text_sz >= 4) {
        size_t n = text_sz / 4;
        for (size_t i = 0; i < n; i++) {
            uint32_t insn = code[i];
            if ((insn & 0x7c000000U) != 0x14000000U) continue;
            int64_t delta = dv_signExtend(insn & 0x03ffffffU, 26) * 4;
            uintptr_t stub_addr = (uintptr_t)((intptr_t)(uintptr_t)&code[i] + (intptr_t)delta);
            if (stub_addr < 0x180000000ULL || stub_addr >= 0x300000000ULL) continue;
            if ((stub_addr & 3U) != 0 || !dv_isReadableAddress(stub_addr, 16)) continue;
            Dl_info stubInfo;
            if (!dladdr((const void *)stub_addr, &stubInfo) || !stubInfo.dli_fbase) continue;

            const uint32_t *stub = (const uint32_t *)stub_addr;
            if (stub[2] != 0xf9400230U || stub[3] != 0xd71f0a11U) continue;
            uint64_t slot_addr = dv_decodeAdrpAdd(stub, 17);
            if (!slot_addr || (slot_addr & (sizeof(void *) - 1)) != 0) continue;
            if (!dv_isReadableAddress((uintptr_t)slot_addr, sizeof(void *))) continue;

            void **slot = (void **)(uintptr_t)slot_addr;
            os_unfair_lock_lock(&s_registry_lock);
            NSValue *savedOrig = dv_registryMapLocked("dv_dynamicInterposeSlotMap")[@(slot_addr)];
            os_unfair_lock_unlock(&s_registry_lock);
            uintptr_t cur_raw = dv_stripFnPtr(savedOrig ? savedOrig.pointerValue : *slot);

            for (size_t k = 0; k < count; k++) {
                uintptr_t target_raw = dv_stripFnPtr(array[k].replacee);
                if (target_raw && cur_raw == target_raw) {
                    dv_writeGotSlot(slot, dv_signAuthGotSlot(array[k].replacement, slot), YES);
                    break;
                }
            }
        }
    }
#endif

    const char *segs[]  = { "__AUTH_CONST", "__DATA_CONST", "__DATA", "__AUTH" };
    const char *sects[] = { "__auth_got",   "__got",        "__la_symbol_ptr", "__nl_symbol_ptr" };
    for (size_t s = 0; s < 4; s++) {
        BOOL isConstSeg = (strcmp(segs[s], "__AUTH_CONST") == 0 || strcmp(segs[s], "__DATA_CONST") == 0);
        for (size_t t = 0; t < 4; t++) {
            unsigned long sz = 0;
            void **got = (void **)getsectiondata(mh, segs[s], sects[t], &sz);
            if (!got || sz < sizeof(void *)) continue;
            BOOL isAuth = (strcmp(sects[t], "__auth_got") == 0);
            size_t cnt = sz / sizeof(void *);
            for (size_t j = 0; j < cnt; j++) {
                void **slot = &got[j];
                os_unfair_lock_lock(&s_registry_lock);
                NSValue *savedOrig = dv_registryMapLocked("dv_dynamicInterposeSlotMap")[@((uintptr_t)slot)];
                os_unfair_lock_unlock(&s_registry_lock);
                uintptr_t cur_raw = dv_stripFnPtr(savedOrig ? savedOrig.pointerValue : *slot);
                for (size_t k = 0; k < count; k++) {
                    uintptr_t target_raw = dv_stripFnPtr(array[k].replacee);
                    if (target_raw && cur_raw == target_raw) {
                        void *newVal = isAuth ? dv_signAuthGotSlot(array[k].replacement, slot) : (void *)array[k].replacement;
                        dv_writeGotSlot(slot, newVal, isConstSeg);
                        break;
                    }
                }
            }
        }
    }
}

static void dv_swizzleMethod(Class cls, SEL sel, IMP newImp, IMP *outOrig, BOOL isClassMethod) {
    if (!cls || !sel || !newImp) return;
    Class targetCls = isClassMethod ? object_getClass((id)cls) : cls;
    if (!targetCls) return;
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) return;

    NSString *key = [NSString stringWithFormat:@"%c[%s %s]", isClassMethod ? '+' : '-', class_getName(cls), sel_getName(sel)];
    os_unfair_lock_lock(&s_registry_lock);
    NSMutableDictionary<NSString *, NSValue *> *map = dv_registryMapLocked("dv_originalIMPMap");
    NSValue *val = map[key];
    IMP orig = val ? (IMP)val.pointerValue : method_getImplementation(m);
    if (!orig) {
        os_unfair_lock_unlock(&s_registry_lock);
        return;
    }
    if (!val) {
        map[key] = [NSValue valueWithPointer:(const void *)orig];
    }
    // Store *outOrig with release semantics BEFORE making newImp live to concurrent callers.
    if (outOrig) {
        __atomic_store_n(outOrig, orig, __ATOMIC_RELEASE);
    }
    // Add directly onto targetCls first so inherited selectors never mutate superclasses.
    if (!class_addMethod(targetCls, sel, newImp, method_getTypeEncoding(m))) {
        Method ownMethod = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
        if (ownMethod) {
            method_setImplementation(ownMethod, newImp);
        }
    }
    os_unfair_lock_unlock(&s_registry_lock);
}

static inline void dv_swizzle(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    dv_swizzleMethod(cls, sel, newImp, outOrig, NO);
}

static inline void dv_swizzleClassMethod(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    dv_swizzleMethod(cls, sel, newImp, outOrig, YES);
}

static void dv_restoreAllSwizzlesAndPatchesWithInline(BOOL includeInlinePatches) {
    os_unfair_lock_lock(&s_registry_lock);
    NSDictionary<NSString *, NSValue *> *mapSnap = [dv_registryMapLocked("dv_originalIMPMap") copy];
    NSDictionary<NSNumber *, NSData *> *patchSnap = includeInlinePatches ? [dv_registryMapLocked("dv_inlinePatchMap") copy] : nil;
    NSDictionary<NSNumber *, NSValue *> *slotSnap = [dv_registryMapLocked("dv_dynamicInterposeSlotMap") copy];
    NSSet<NSNumber *> *roSlotSnap = [dv_dynamicInterposeReadOnlySlotSetLocked() copy];
    os_unfair_lock_unlock(&s_registry_lock);

    for (NSString *key in mapSnap) {
        IMP orig = (IMP)mapSnap[key].pointerValue;
        if (!orig || key.length < 4) continue;
        BOOL isClassMethod = [key hasPrefix:@"+["];
        NSString *inner = [key substringWithRange:NSMakeRange(2, key.length - 3)];
        NSArray<NSString *> *parts = [inner componentsSeparatedByString:@" "];
        if (parts.count != 2) continue;
        Class cls = NSClassFromString(parts[0]);
        SEL sel = NSSelectorFromString(parts[1]);
        if (!cls || !sel) continue;
        Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
        if (m) {
            method_setImplementation(m, orig);
        }
    }

    if (includeInlinePatches) {
        NSMutableArray<NSNumber *> *restoredPatches = [NSMutableArray array];
        for (NSNumber *addrNum in patchSnap) {
            uintptr_t addr = (uintptr_t)addrNum.unsignedLongLongValue;
            NSData *origBytes = patchSnap[addrNum];
            if (!addr || origBytes.length == 0) {
                [restoredPatches addObject:addrNum];
                continue;
            }
            vm_prot_t curProt = 0;
            if (!dv_queryRegionProtection(addr, origBytes.length, &curProt) || (curProt & VM_PROT_READ) == 0) {
                [restoredPatches addObject:addrNum];
                continue;
            }
            if (memcmp((const void *)addr, origBytes.bytes, origBytes.length) == 0) {
                [restoredPatches addObject:addrNum];
                continue;
            }
            vm_address_t page = 0;
            vm_size_t pageLen = 0;
            dv_pageRange(addr, origBytes.length, &page, &pageLen);
            if (vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS) {
                memcpy((void *)addr, origBytes.bytes, origBytes.length);
                (void)vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
                sys_icache_invalidate((void *)addr, origBytes.length);
                [restoredPatches addObject:addrNum];
            }
        }
        if (restoredPatches.count > 0) {
            os_unfair_lock_lock(&s_registry_lock);
            [dv_registryMapLocked("dv_inlinePatchMap") removeObjectsForKeys:restoredPatches];
            os_unfair_lock_unlock(&s_registry_lock);
        }
    }

    NSMutableArray<NSNumber *> *restoredSlots = [NSMutableArray array];
    for (NSNumber *slotNum in slotSnap) {
        void **slot = (void **)(uintptr_t)slotNum.unsignedLongLongValue;
        void *origSignedPtr = slotSnap[slotNum].pointerValue;
        if (!slot || !origSignedPtr) {
            [restoredSlots addObject:slotNum];
            continue;
        }
        vm_prot_t curProt = 0;
        if (!dv_queryRegionProtection((uintptr_t)slot, sizeof(void *), &curProt) || (curProt & VM_PROT_READ) == 0) {
            [restoredSlots addObject:slotNum];
            continue;
        }
        if (*slot == origSignedPtr) {
            [restoredSlots addObject:slotNum];
            continue;
        }
        BOOL restoreRO = [roSlotSnap containsObject:slotNum];
        vm_address_t page = 0;
        vm_size_t pageLen = 0;
        dv_pageRange((uintptr_t)slot, sizeof(void *), &page, &pageLen);
        if (vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS) {
            dv_tproMakeWritable();
            *slot = origSignedPtr;
            dv_tproMakeReadonly();
            if (restoreRO) {
                (void)vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ);
            }
            [restoredSlots addObject:slotNum];
        }
    }
    if (restoredSlots.count > 0) {
        os_unfair_lock_lock(&s_registry_lock);
        [dv_registryMapLocked("dv_dynamicInterposeSlotMap") removeObjectsForKeys:restoredSlots];
        NSMutableSet<NSNumber *> *roSet = dv_dynamicInterposeReadOnlySlotSetLocked();
        for (NSNumber *slotNum in restoredSlots) {
            [roSet removeObject:slotNum];
        }
        os_unfair_lock_unlock(&s_registry_lock);
    }
}

static void dv_restoreAllSwizzlesAndPatches(void) {
    dv_restoreAllSwizzlesAndPatchesWithInline(YES);
}

#pragma mark - Classic menu enforcement

#if defined(__arm64__)
static uint64_t dv_decodeAdrpAdd(const uint32_t *insns, uint32_t reg) {
    if (!insns || reg >= 32) return 0;
    uint32_t i0 = insns[0], i1 = insns[1];
    if ((i0 & 0x9f00001fU) != (0x90000000U | reg)) return 0;
    // Mask bit 22 (sh) as well (0xffc003ff) so ADD ..., LSL #12 is never mis-decoded as unshifted.
    if ((i1 & 0xffc003ffU) != (0x91000000U | (reg << 5) | reg)) return 0;
    uint64_t immlo = (uint64_t)((i0 >> 29) & 0x3U);
    int64_t immhi = dv_signExtend((i0 >> 5) & 0x7ffffU, 19);
    uint64_t imm21 = (((uint64_t)immhi) << 2) | immlo;
    uint64_t page_off = imm21 << 12;
    uint64_t pc_page = ((uint64_t)(uintptr_t)insns) & ~0xfffULL;
    return (pc_page + page_off) + (uint64_t)((i1 >> 10) & 0xfffU);
}
#endif

static NSArray<NSValue *> *dv_appKitMenuGlassCachePointers(void) {
    Class host = dv_hostClass();
    const void *assocKey = (const void *)sel_registerName("dv_appKitMenuGlassCachePointers");
    os_unfair_lock_lock(&s_registry_lock);
    NSArray<NSValue *> *cached = objc_getAssociatedObject(host, assocKey);
    os_unfair_lock_unlock(&s_registry_lock);
    if (cached) return cached;

    NSMutableSet<NSValue *> *ptrs = [NSMutableSet set];
    NSMutableSet<NSValue *> *flexPtrs = [NSMutableSet set];
#if defined(__arm64__)
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "/AppKit.framework/Versions/C/AppKit")) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) break;
        unsigned long text_sz = 0, cf_sz = 0, data_sz = 0;
        const uint32_t *code = (const uint32_t *)getsectiondata(mh, "__TEXT", "__text", &text_sz);
        const uint8_t *cf = (const uint8_t *)getsectiondata(mh, "__AUTH_CONST", "__cfstring", &cf_sz);
        if (!cf) cf = (const uint8_t *)getsectiondata(mh, "__DATA_CONST", "__cfstring", &cf_sz);
        const uint8_t *dataSeg = (const uint8_t *)getsegmentdata(mh, "__DATA", &data_sz);
        if (!code || !cf || !dataSeg || data_sz == 0) break;
        uint64_t cfBase = (uint64_t)(uintptr_t)cf;
        uint64_t cfEnd  = cfBase + (uint64_t)cf_sz;
        uint64_t dataBase = (uint64_t)(uintptr_t)dataSeg;
        uint64_t dataEnd  = dataBase + (uint64_t)data_sz;
        size_t n = text_sz / 4;
        for (size_t k = 0; k + 4 < n; k++) {
            uint64_t cf_addr = dv_decodeAdrpAdd(&code[k], 0);
            if (cf_addr < cfBase || cf_addr + 32 > cfEnd) continue;
            if (((cf_addr - cfBase) % 32ULL) != 0) continue;
            uint64_t cache_addr = dv_decodeAdrpAdd(&code[k + 2], 2);
            if (cache_addr < dataBase || cache_addr >= dataEnd) continue;
            NSString *s = (__bridge NSString *)(const void *)(uintptr_t)cf_addr;
            if ([s hasPrefix:@"NSGlassMenu"] || [s isEqualToString:@"NSMenuUseGlassWindowStyle"]) {
                [ptrs addObject:[NSValue valueWithPointer:(const void *)(uintptr_t)cache_addr]];
            } else if ([s isEqualToString:@"NSEnableFlexiglass"]) {
                [flexPtrs addObject:[NSValue valueWithPointer:(const void *)(uintptr_t)cache_addr]];
            }
        }
        break;
    }
#endif
    cached = [ptrs allObjects];
    NSArray<NSValue *> *flexArr = [flexPtrs allObjects];
    const void *flexKey = (const void *)sel_registerName("dv_appKitFlexiglassCachePointers");
    os_unfair_lock_lock(&s_registry_lock);
    objc_setAssociatedObject(host, assocKey, cached, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(host, flexKey, flexArr, OBJC_ASSOCIATION_RETAIN);
    os_unfair_lock_unlock(&s_registry_lock);
    return cached;
}

static void dv_setAppKitMenuGlassCache(uint8_t val) {
    for (NSValue *v in dv_appKitMenuGlassCachePointers()) {
        uint8_t *p = (uint8_t *)v.pointerValue;
        if (p) __atomic_store_n(p, val, __ATOMIC_RELEASE);
    }
    const void *flexKey = (const void *)sel_registerName("dv_appKitFlexiglassCachePointers");
    os_unfair_lock_lock(&s_registry_lock);
    NSArray<NSValue *> *flexPtrs = objc_getAssociatedObject(dv_hostClass(), flexKey);
    os_unfair_lock_unlock(&s_registry_lock);
    uint8_t flexVal = (val == 2) ? 3 : 0; // 3 = true for NSEnableFlexiglass when Devitrify is active
    for (NSValue *v in flexPtrs) {
        uint8_t *p = (uint8_t *)v.pointerValue;
        if (p) __atomic_store_n(p, flexVal, __ATOMIC_RELEASE);
    }
}

@interface NSObject (DVMenuBarPrivate)
- (NSRect)notchFrame;
- (NSRect)_notchFrame;
@end

static IMP s_orig_boolForKey = NULL;
static BOOL swizzled_boolForKey(NSUserDefaults *self, SEL _cmd, NSString *key) {
    if (!dv_hooksDisabled() && [key isKindOfClass:[NSString class]]) {
        if ([key hasPrefix:@"NSGlassMenu"] || [key isEqualToString:@"NSMenuUseGlassWindowStyle"]) {
            return NO;
        }
    }
    IMP orig = __atomic_load_n(&s_orig_boolForKey, __ATOMIC_ACQUIRE);
    return orig ? ((BOOL (*)(id, SEL, NSString *))orig)(self, _cmd, key) : NO;
}

static IMP s_orig_shadowOptions = NULL;
static NSUInteger swizzled_shadowOptions(id self, SEL _cmd) {
    if (!dv_hooksDisabled()) {
        return 2;
    }
    IMP orig = __atomic_load_n(&s_orig_shadowOptions, __ATOMIC_ACQUIRE);
    return orig ? ((NSUInteger (*)(id, SEL))orig)(self, _cmd) : 0;
}

static IMP s_orig_cgsDisplay_revealedMenuBarHeight = NULL;
static CGFloat swizzled_cgsDisplay_revealedMenuBarHeight(id self, SEL _cmd) {
    IMP orig = __atomic_load_n(&s_orig_cgsDisplay_revealedMenuBarHeight, __ATOMIC_ACQUIRE);
    CGFloat h = orig ? ((CGFloat (*)(id, SEL))orig)(self, _cmd) : 0.0;
    if (!dv_hooksDisabled() && [self respondsToSelector:@selector(notchFrame)]) {
        NSRect notch = [self notchFrame];
        if (notch.size.height > 0.0 && h > notch.size.height + 1.0) {
            return notch.size.height + 1.0;
        }
    }
    return h;
}

#define DV_DEFINE_SCREEN_MENUBAR_SWIZZLE(fn_name, orig_var) \
    static IMP orig_var = NULL; \
    static CGFloat fn_name(id self, SEL _cmd) { \
        IMP orig = __atomic_load_n(&orig_var, __ATOMIC_ACQUIRE); \
        CGFloat h = orig ? ((CGFloat (*)(id, SEL))orig)(self, _cmd) : 0.0; \
        if (!dv_hooksDisabled() && h > 0.0 && [self respondsToSelector:@selector(_notchFrame)]) { \
            NSRect notch = [self _notchFrame]; \
            if (notch.size.height > 0.0 && h > notch.size.height + 1.0) { \
                return notch.size.height + 1.0; \
            } \
        } \
        return h; \
    }

DV_DEFINE_SCREEN_MENUBAR_SWIZZLE(swizzled_screen_layoutMenuBarHeight, s_orig_screen_layoutMenuBarHeight)
DV_DEFINE_SCREEN_MENUBAR_SWIZZLE(swizzled_screen_revealedMenuBarHeight, s_orig_screen_revealedMenuBarHeight)
DV_DEFINE_SCREEN_MENUBAR_SWIZZLE(swizzled_screen_restingMenuBarHeight, s_orig_screen_restingMenuBarHeight)
DV_DEFINE_SCREEN_MENUBAR_SWIZZLE(swizzled_screen_layoutForcingRevealedMenuBarHeight, s_orig_screen_layoutForcingRevealedMenuBarHeight)

// On macOS 27+, MenuBarAgent maintains a monotonic high-water-mark global double for
// NSStatusItemHost.Variant.menuBarHeight (`maxGlobal = max(maxGlobal, displayHeight)`).
// Once a notched built-in display (33pt) has been active in the session, MenuBarAgent
// permanently sends 33pt to status bar items on non-notched external monitors (24pt),
// inflating NSStatusBarWindow by 9pt and pushing status item dropdown menus ~10pt below
// the 24pt menu bar. Fix both at the source in MenuBarAgent (pass each display's actual
// height instead of the latched global max) and client-side in NSStatusBarWindow so
// live apps snap flush immediately on reload and across display hot-plugs.
static const void *kDVOrigStatusBarMenuBarHeightKey = &kDVOrigStatusBarMenuBarHeightKey;
static IMP s_orig_statusBarWindow_setMenuBarHeight = NULL;
static __thread int s_in_refresh_statusbar_windows = 0;

static CGFloat dv_actualMenuBarHeightForScreen(id scr) {
    if (!scr) return 0.0;
    SEL revSel = NSSelectorFromString(@"_revealedMenuBarHeight");
    if ([scr respondsToSelector:revSel]) {
        CGFloat revH = ((CGFloat (*)(id, SEL))objc_msgSend)(scr, revSel);
        if (isfinite(revH) && revH >= 20.0) {
            return revH;
        }
    }
    if ([scr respondsToSelector:@selector(frame)] && [scr respondsToSelector:@selector(visibleFrame)]) {
        NSRect f = ((NSRect (*)(id, SEL))objc_msgSend)(scr, @selector(frame));
        NSRect vf = ((NSRect (*)(id, SEL))objc_msgSend)(scr, @selector(visibleFrame));
        CGFloat topGap = NSMaxY(f) - NSMaxY(vf);
        if (isfinite(topGap) && topGap >= 20.0) {
            return topGap;
        }
    }
    return 0.0;
}

static id dv_screenForDisplayIdentifier(NSString *dispUUID, NSArray *screens) {
    if (![dispUUID isKindOfClass:[NSString class]] || dispUUID.length == 0 || screens.count == 0) {
        return nil;
    }
    CGDirectDisplayID targetID = kCGNullDirectDisplay;
#ifdef DEVITRIFY_TESTING
    if (s_dv_test_display_id_from_uuid) {
        targetID = s_dv_test_display_id_from_uuid(dispUUID);
    } else
#endif
    {
        CFUUIDRef uuid = CFUUIDCreateFromString(kCFAllocatorDefault, (__bridge CFStringRef)dispUUID);
        if (uuid) {
            targetID = CGDisplayGetDisplayIDFromUUID(uuid);
            CFRelease(uuid);
        }
    }
    if (targetID == kCGNullDirectDisplay) {
        return nil;
    }
    for (id scr in screens) {
        if (![scr respondsToSelector:@selector(deviceDescription)]) continue;
        NSDictionary *desc = ((NSDictionary *(*)(id, SEL))objc_msgSend)(scr, @selector(deviceDescription));
        id num = [desc isKindOfClass:[NSDictionary class]] ? desc[@"NSScreenNumber"] : nil;
        if ([num respondsToSelector:@selector(unsignedIntValue)] &&
            (CGDirectDisplayID)[num unsignedIntValue] == targetID) {
            return scr;
        }
    }
    return nil;
}

static CGFloat dv_resolvedMenuBarHeightForStatusBarWindow(id win) {
    if (!win) return 0.0;
#ifdef DEVITRIFY_TESTING
    NSArray *screens = s_dv_test_screens ?: [NSScreen screens];
#else
    NSArray *screens = [NSScreen screens];
#endif
    if (screens.count == 0) return 0.0;

    id statusItem = nil;
    SEL statusItemSel = sel_registerName("statusItem");
    if ([win respondsToSelector:statusItemSel]) {
        statusItem = ((id (*)(id, SEL))objc_msgSend)(win, statusItemSel);
    }

    // 1. Exact display match via NSStatusItem._displayIdentifier (works even for 0x0 snapshot windows)
    if (statusItem) {
        SEL dispIdSel = sel_registerName("_displayIdentifier");
        if ([statusItem respondsToSelector:dispIdSel]) {
            id dispId = ((id (*)(id, SEL))objc_msgSend)(statusItem, dispIdSel);
            if ([dispId isKindOfClass:[NSString class]] && [(NSString *)dispId length] > 0) {
                id matched = dv_screenForDisplayIdentifier((NSString *)dispId, screens);
                CGFloat h = dv_actualMenuBarHeightForScreen(matched);
                if (h >= 20.0) return h;
            }
        }
    }

    // 2. Placed window geometry match (handles presentation window before or after height is applied)
    if ([win respondsToSelector:@selector(frame)]) {
        NSRect wf = ((NSRect (*)(id, SEL))objc_msgSend)(win, @selector(frame));
        BOOL hasPlacedOrigin = (wf.size.width > 0.0 && (wf.size.height > 0.0 || wf.origin.x != 0.0 || wf.origin.y != 0.0));
        if (hasPlacedOrigin) {
            for (id scr in screens) {
                if (![scr respondsToSelector:@selector(frame)]) continue;
                NSRect sf = ((NSRect (*)(id, SEL))objc_msgSend)(scr, @selector(frame));
                BOOL onScreen = (wf.size.height > 0.0)
                    ? NSIntersectsRect(wf, sf)
                    : NSPointInRect(NSMakePoint(NSMidX(wf), wf.origin.y), sf);
                if (onScreen) {
                    CGFloat h = dv_actualMenuBarHeightForScreen(scr);
                    if (h >= 20.0) return h;
                }
            }
            if ([win respondsToSelector:@selector(screen)]) {
                CGFloat h = dv_actualMenuBarHeightForScreen(((id (*)(id, SEL))objc_msgSend)(win, @selector(screen)));
                if (h >= 20.0) return h;
            }
        }
    }

    // 3. StatusItem's screen if available
    if (statusItem && [statusItem respondsToSelector:@selector(screen)]) {
        CGFloat h = dv_actualMenuBarHeightForScreen(((id (*)(id, SEL))objc_msgSend)(statusItem, @selector(screen)));
        if (h >= 20.0) return h;
    }

    // 4. Common height if every active display has the same menu bar height (e.g. external-only)
    CGFloat commonH = 0.0;
    for (id scr in screens) {
        CGFloat h = dv_actualMenuBarHeightForScreen(scr);
        if (h < 20.0) return 0.0;
        if (commonH == 0.0) {
            commonH = h;
        } else if (fabs(h - commonH) > 0.5) {
            return 0.0;
        }
    }
    return commonH;
}

static void swizzled_statusBarWindow_setMenuBarHeight(id self, SEL _cmd, CGFloat height) {
    if (!dv_hooksDisabled() && isfinite(height) && height > 0.0) {
        CGFloat actualH = dv_resolvedMenuBarHeightForStatusBarWindow(self);
        if (actualH >= 20.0 && height > actualH + 0.5) {
            objc_setAssociatedObject(self, kDVOrigStatusBarMenuBarHeightKey, @(height), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            height = actualH;
        } else if (actualH >= 20.0) {
            objc_setAssociatedObject(self, kDVOrigStatusBarMenuBarHeightKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    IMP orig = __atomic_load_n(&s_orig_statusBarWindow_setMenuBarHeight, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGFloat))orig)(self, _cmd, height);
    }
}

static void dv_refreshLiveStatusBarWindows(BOOL hooksActive) {
    if (s_in_refresh_statusbar_windows) return;
#ifdef DEVITRIFY_TESTING
    id app = s_dv_test_use_nsapp_override ? s_dv_test_nsapp_override : NSApp;
    Class sbWinCls = s_dv_test_status_bar_window_class ?: NSClassFromString(@"NSStatusBarWindow");
#else
    id app = NSApp;
    Class sbWinCls = NSClassFromString(@"NSStatusBarWindow");
#endif
    if (!app || !sbWinCls || ![app respondsToSelector:@selector(windows)]) {
        return;
    }

    SEL getSel = sel_registerName("menuBarHeight");
    SEL setSel = sel_registerName("setMenuBarHeight:");
    IMP origSet = __atomic_load_n(&s_orig_statusBarWindow_setMenuBarHeight, __ATOMIC_ACQUIRE);

    s_in_refresh_statusbar_windows = 1;
    @try {
        NSArray *windows = [((NSArray *(*)(id, SEL))objc_msgSend)(app, @selector(windows)) copy];
        for (id win in windows) {
            if (![win isKindOfClass:sbWinCls]) continue;
            if (![win respondsToSelector:getSel] || ![win respondsToSelector:setSel]) continue;
            CGFloat curH = ((CGFloat (*)(id, SEL))objc_msgSend)(win, getSel);
            NSNumber *savedOrig = objc_getAssociatedObject(win, kDVOrigStatusBarMenuBarHeightKey);

            if (hooksActive) {
                CGFloat actualH = dv_resolvedMenuBarHeightForStatusBarWindow(win);
                if (actualH < 20.0) continue;
                CGFloat rawH = savedOrig ? MAX(curH, (CGFloat)savedOrig.doubleValue) : curH;
                if (rawH > actualH + 0.5) {
                    objc_setAssociatedObject(win, kDVOrigStatusBarMenuBarHeightKey, @(rawH), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    if (fabs(curH - actualH) > 0.5) {
                        if (origSet) {
                            ((void (*)(id, SEL, CGFloat))origSet)(win, setSel, actualH);
                        } else {
                            ((void (*)(id, SEL, CGFloat))objc_msgSend)(win, setSel, actualH);
                        }
                    }
                } else if (savedOrig && rawH > curH + 0.5 && rawH <= actualH + 0.5) {
                    objc_setAssociatedObject(win, kDVOrigStatusBarMenuBarHeightKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    if (origSet) {
                        ((void (*)(id, SEL, CGFloat))origSet)(win, setSel, rawH);
                    } else {
                        ((void (*)(id, SEL, CGFloat))objc_msgSend)(win, setSel, rawH);
                    }
                }
            } else if (savedOrig) {
                CGFloat restoreH = (CGFloat)savedOrig.doubleValue;
                objc_setAssociatedObject(win, kDVOrigStatusBarMenuBarHeightKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (isfinite(restoreH) && restoreH > 0.0 && fabs(curH - restoreH) > 0.5) {
                    if (origSet) {
                        ((void (*)(id, SEL, CGFloat))origSet)(win, setSel, restoreH);
                    } else {
                        ((void (*)(id, SEL, CGFloat))objc_msgSend)(win, setSel, restoreH);
                    }
                }
            }
        }
    } @catch (id ex) {}
    s_in_refresh_statusbar_windows = 0;
}

static void dv_installStatusBarScreenObserverIfNeeded(void) {
#ifdef DEVITRIFY_TESTING
    return;
#else
    Class host = dv_hostClass();
    if (!host) return;
    const void *obsKey = (const void *)sel_registerName("dv_statusBarScreenObserverInstalled");
    os_unfair_lock_lock(&s_registry_lock);
    BOOL installed = (objc_getAssociatedObject(host, obsKey) != nil);
    if (!installed) {
        objc_setAssociatedObject(host, obsKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    os_unfair_lock_unlock(&s_registry_lock);
    if (installed) return;

    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        dv_refreshLiveStatusBarWindows(!dv_hooksDisabled());
    }];
#endif
}

#if defined(__arm64__)
// Patch MenuBarAgent's monotonic high-water-mark height read right before
// NSStatusItemHost.Variant.menuBarHeight.setter:
//   k+0: adrp xR, #page
//   k+1: ldr  d0, [xR, #imm]
//   k+2: fcmp d0, dS
//   k+3: b.pl +8
//   k+4: str  dS, [xR, #imm]
//   ...
//   k+m:   ldr d0, [xR, #imm]   --> patch to `fmov d0, dS`
//   k+m+1: bl  <Variant.menuBarHeight.setter>
static BOOL dv_patchMenuBarAgentMaxHeightInImage(const struct mach_header_64 *hdr, NSMutableDictionary<NSNumber *, NSData *> *patches) {
    if (!hdr || hdr->magic != MH_MAGIC_64) return NO;
    unsigned long text_size = 0;
    const uint32_t *text = (const uint32_t *)getsectiondata(hdr, "__TEXT", "__text", &text_size);
    if (!text || text_size < 40) return NO;

    size_t n_insns = text_size / 4;
    BOOL foundAny = NO;
    for (size_t k = 0; k + 7 < n_insns; k++) {
        uint32_t w0 = text[k];
        uint32_t w1 = text[k + 1];
        uint32_t w2 = text[k + 2];
        uint32_t w3 = text[k + 3];
        uint32_t w4 = text[k + 4];

        if ((w0 & 0x9f000000U) != 0x90000000U) continue; // adrp xR, #page
        uint32_t regR = w0 & 0x1fU;
        if ((w1 & 0xffc003ffU) != (0xfd400000U | (regR << 5))) continue; // ldr d0, [xR, #imm]
        if ((w2 & 0xffe0ffffU) != 0x1e602000U) continue; // fcmp d0, dS
        uint32_t regS = (w2 >> 16) & 0x1fU;
        if (w3 != 0x54000045U) continue; // b.pl +8
        if (w4 != (0xfd000000U | (w1 & 0x003fffe0U) | regS)) continue; // str dS, [xR, #imm]

        uint32_t fmovInsn = 0x1e604000U | (regS << 5); // fmov d0, dS
        for (size_t m = 5; m <= 24 && (k + m + 1) < n_insns; m++) {
            if ((text[k + m + 1] & 0xfc000000U) != 0x94000000U) continue; // bl <setter>
            if (text[k + m] == fmovInsn) {
                foundAny = YES;
                break;
            }
            if (text[k + m] != w1) continue;

            uintptr_t patch_addr = (uintptr_t)&text[k + m];
            vm_address_t page = 0;
            vm_size_t pageLen = 0;
            dv_pageRange(patch_addr, 4, &page, &pageLen);
            kern_return_t kr = vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            if (kr == KERN_SUCCESS) {
                os_unfair_lock_lock(&s_registry_lock);
                NSNumber *addrKey = @(patch_addr);
                if (patches && !patches[addrKey]) {
                    patches[addrKey] = [NSData dataWithBytes:(const void *)patch_addr length:4];
                }
                *(uint32_t *)patch_addr = fmovInsn;
                os_unfair_lock_unlock(&s_registry_lock);

                (void)vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
                sys_icache_invalidate((void *)patch_addr, 4);
                foundAny = YES;
            }
            break;
        }
    }
    return foundAny;
}
#endif

static void dv_installMenuBarAgentHeightFix(void) {
#if defined(__arm64__)
#ifdef DEVITRIFY_TESTING
    NSString *exe = s_dv_test_exe_path ?: (NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject);
#else
    NSString *exe = NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject;
#endif
    if (!exe || ![exe hasSuffix:@"/MenuBarAgent"]) {
        return;
    }
    const struct mach_header_64 *mainHdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    dv_patchMenuBarAgentMaxHeightInImage(mainHdr, dv_inlinePatchMap());
#endif
}

static void dv_installClassicMenuEnforcement(void) {
    dv_swizzle([NSUserDefaults class], @selector(boolForKey:), (IMP)swizzled_boolForKey, &s_orig_boolForKey);

    Class popupCls = NSClassFromString(@"NSPopupMenuWindow");
    if (popupCls) {
        dv_swizzle(popupCls, @selector(shadowOptions), (IMP)swizzled_shadowOptions, &s_orig_shadowOptions);
    }

    Class cgsDisplayCls = NSClassFromString(@"NSCGSDisplay");
    if (cgsDisplayCls) {
        dv_swizzle(cgsDisplayCls, NSSelectorFromString(@"revealedMenuBarHeight"),
                   (IMP)swizzled_cgsDisplay_revealedMenuBarHeight, &s_orig_cgsDisplay_revealedMenuBarHeight);
    }

    Class screenCls = [NSScreen class];
    if (screenCls) {
        dv_swizzle(screenCls, NSSelectorFromString(@"_layoutMenuBarHeight"),
                   (IMP)swizzled_screen_layoutMenuBarHeight, &s_orig_screen_layoutMenuBarHeight);
        dv_swizzle(screenCls, NSSelectorFromString(@"_revealedMenuBarHeight"),
                   (IMP)swizzled_screen_revealedMenuBarHeight, &s_orig_screen_revealedMenuBarHeight);
        dv_swizzle(screenCls, NSSelectorFromString(@"_restingMenuBarHeight"),
                   (IMP)swizzled_screen_restingMenuBarHeight, &s_orig_screen_restingMenuBarHeight);
        dv_swizzle(screenCls, NSSelectorFromString(@"_layoutForcingRevealedMenuBarHeight"),
                   (IMP)swizzled_screen_layoutForcingRevealedMenuBarHeight, &s_orig_screen_layoutForcingRevealedMenuBarHeight);
    }

#ifdef DEVITRIFY_TESTING
    Class sbWinCls = s_dv_test_status_bar_window_class ?: NSClassFromString(@"NSStatusBarWindow");
#else
    Class sbWinCls = NSClassFromString(@"NSStatusBarWindow");
#endif
    if (sbWinCls) {
        dv_swizzle(sbWinCls, NSSelectorFromString(@"setMenuBarHeight:"),
                   (IMP)swizzled_statusBarWindow_setMenuBarHeight, &s_orig_statusBarWindow_setMenuBarHeight);
        dv_installStatusBarScreenObserverIfNeeded();
    }
    dv_installMenuBarAgentHeightFix();

    // Do not pollute NSRegistrationDomain via registerDefaults:; swizzled_boolForKey
    // and dv_setAppKitMenuGlassCache(2) override cleanly and restore cleanly on disable.
    dv_setAppKitMenuGlassCache(2);
}

#pragma mark - Solarium ON: glass filters -> plain Gaussian blur

static _Atomic double s_cached_blur_radius = 25.0;
static _Atomic int s_blur_radius_cached = 0;

static BOOL dv_parseBlurRadiusString(const char *str, double *outVal) {
    if (!str) return NO;
    while (*str == ' ' || *str == '\t' || *str == '\r' || *str == '\n') str++;
    if (*str == '\0') return NO;
    char *end = NULL;
    errno = 0;
    double v = strtod(str, &end);
    if (end == str || errno == ERANGE) return NO;
    while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
    if (*end != '\0') return NO;
    if (!isfinite(v) || v < 0.0 || v > 500.0) return NO;
    if (outVal) *outVal = v;
    return YES;
}

static double dv_refreshGlassBlurRadiusCache(void) {
    double resolved = 25.0;
    NSString *conf = [NSString stringWithContentsOfFile:DEVITRIFY_BLUR_PATH
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    double parsed = 0.0;
    if (conf.length > 0 && dv_parseBlurRadiusString(conf.UTF8String, &parsed)) {
        resolved = parsed;
    } else {
        const char *env = getenv("DEVITRIFY_BLUR_RADIUS");
        if (env && dv_parseBlurRadiusString(env, &parsed)) {
            resolved = parsed;
        }
    }
    atomic_store_explicit(&s_cached_blur_radius, resolved, memory_order_release);
    atomic_store_explicit(&s_blur_radius_cached, 1, memory_order_release);
    return resolved;
}

static double dv_getGlassBlurRadius(void) {
    if (atomic_load_explicit(&s_blur_radius_cached, memory_order_acquire)) {
        return atomic_load_explicit(&s_cached_blur_radius, memory_order_acquire);
    }
    return dv_refreshGlassBlurRadiusCache();
}

static inline BOOL dv_isGlassFilterType(NSString *type) {
    return [type isKindOfClass:[NSString class]] &&
           ([type isEqualToString:@"glassBackground"] || [type isEqualToString:@"glassForeground"]);
}

static NSSet<NSString *> *dv_refractionKeys(void) {
    static NSSet<NSString *> *s_keys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_keys = [NSSet setWithArray:@[
            @"inputInnerRefractionAmount",
            @"inputInnerRefractionHeight",
            @"inputOuterRefractionAmount",
            @"inputOuterRefractionHeight",
            @"inputRefractionOpacity",
            @"inputBleedAmount",
            @"inputBleedHeight",
            @"inputBleedOpacity",
            @"inputAberrationAmount",
            @"inputAberrationHeight",
            @"inputKeyFillHighlightAmount",
            @"inputKeyFillHighlightHeight",
        ]];
    });
    return s_keys;
}

static inline BOOL dv_isRefractionKey(NSString *key) {
    return [key isKindOfClass:[NSString class]] && [dv_refractionKeys() containsObject:key];
}

static IMP s_orig_sdf_effect_setKeyColor = NULL;
static IMP s_orig_sdf_effect_setFillColor = NULL;

static void swizzled_sdf_effect_setKeyColor(id self, SEL _cmd, CGColorRef color) {
    if (!dv_hooksDisabled()) {
        color = CGColorGetConstantColor(kCGColorClear);
    }
    IMP orig = __atomic_load_n(&s_orig_sdf_effect_setKeyColor, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGColorRef))orig)(self, _cmd, color);
    }
}

static void swizzled_sdf_effect_setFillColor(id self, SEL _cmd, CGColorRef color) {
    if (!dv_hooksDisabled()) {
        color = CGColorGetConstantColor(kCGColorClear);
    }
    IMP orig = __atomic_load_n(&s_orig_sdf_effect_setFillColor, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGColorRef))orig)(self, _cmd, color);
    }
}

static IMP s_orig_cafilter_setValueForKey = NULL;
static Class s_clsCAFilter = Nil;

static void dv_setFilterValueDirect(id filter, id value, NSString *key) {
    IMP orig = __atomic_load_n(&s_orig_cafilter_setValueForKey, __ATOMIC_ACQUIRE);
    Class caFilterCls = s_clsCAFilter ?: NSClassFromString(@"CAFilter");
    if (orig && caFilterCls && [filter isKindOfClass:caFilterCls]) {
        ((void (*)(id, SEL, id, NSString *))orig)(filter, @selector(setValue:forKey:), value, key);
    } else {
        [filter setValue:value forKey:key];
    }
}

static void dv_neutralizeGlassFilter(id filter) {
    if (!filter) return;
    @try {
        id rawType = [filter valueForKey:@"type"];
        if (![rawType isKindOfClass:[NSString class]]) return;
        NSString *type = (NSString *)rawType;
        if (!dv_isGlassFilterType(type)) return;
        for (NSString *k in dv_refractionKeys()) {
            dv_setFilterValueDirect(filter, @0, k);
        }
        if ([type isEqualToString:@"glassBackground"]) {
            dv_setFilterValueDirect(filter, @(dv_getGlassBlurRadius()), @"inputBlurRadius");
        }
    } @catch (id ex) {}
}

static IMP s_orig_filterWithType = NULL;
static id swizzled_filterWithType(id self, SEL _cmd, NSString *type) {
    IMP orig = __atomic_load_n(&s_orig_filterWithType, __ATOMIC_ACQUIRE);
    id f = orig ? ((id (*)(id, SEL, NSString *))orig)(self, _cmd, type) : nil;
    if (!dv_hooksDisabled() && f && dv_isGlassFilterType(type)) {
        dv_neutralizeGlassFilter(f);
    }
    return f;
}

static void swizzled_cafilter_setValueForKey(id self, SEL _cmd, id value, NSString *key) {
    if (!dv_hooksDisabled()) {
        NSString *type = nil;
        @try {
            id rawType = [self valueForKey:@"type"];
            if ([rawType isKindOfClass:[NSString class]]) {
                type = (NSString *)rawType;
            }
        } @catch (id ex) {}
        if (dv_isGlassFilterType(type)) {
            if (dv_isRefractionKey(key)) {
                value = @0;
            } else if ([type isEqualToString:@"glassBackground"] &&
                       [key isKindOfClass:[NSString class]] &&
                       [key isEqualToString:@"inputBlurRadius"]) {
                value = @(dv_getGlassBlurRadius());
            }
        }
    }
    IMP orig = __atomic_load_n(&s_orig_cafilter_setValueForKey, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, id, NSString *))orig)(self, _cmd, value, key);
    }
}

static IMP s_orig_setFilters = NULL;
static void swizzled_setFilters(id self, SEL _cmd, NSArray *filters) {
    if (!dv_hooksDisabled() && [filters isKindOfClass:[NSArray class]]) {
        for (id f in filters) dv_neutralizeGlassFilter(f);
    }
    IMP orig = __atomic_load_n(&s_orig_setFilters, __ATOMIC_ACQUIRE);
    if (orig) ((void (*)(id, SEL, NSArray *))orig)(self, _cmd, filters);
}

static IMP s_orig_setValueForKeyPath = NULL;
static void swizzled_setValueForKeyPath(id self, SEL _cmd, id value, NSString *keyPath) {
    if (!dv_hooksDisabled() && [keyPath isKindOfClass:[NSString class]] && [keyPath hasPrefix:@"filters.glass"]) {
        NSString *key = [[keyPath componentsSeparatedByString:@"."] lastObject];
        if (dv_isRefractionKey(key)) {
            value = @0;
        } else if ([key isEqualToString:@"inputBlurRadius"]) {
            if ([value respondsToSelector:@selector(doubleValue)] && [value doubleValue] > 0.0) {
                value = @(dv_getGlassBlurRadius());
            }
        }
    }
    IMP orig = __atomic_load_n(&s_orig_setValueForKeyPath, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, id, NSString *))orig)(self, _cmd, value, keyPath);
    }
}

static void dv_installGlassFilterNeutralization(void) {
    Class filterCls = NSClassFromString(@"CAFilter");
    if (filterCls) {
        s_clsCAFilter = filterCls;
        dv_swizzleClassMethod(filterCls, @selector(filterWithType:), (IMP)swizzled_filterWithType, &s_orig_filterWithType);
        dv_swizzle(filterCls, @selector(setValue:forKey:), (IMP)swizzled_cafilter_setValueForKey, &s_orig_cafilter_setValueForKey);
    }
    Class sdfEffCls = NSClassFromString(@"CASDFKeyFillHighlightEffect");
    if (sdfEffCls) {
        dv_swizzle(sdfEffCls, NSSelectorFromString(@"setKeyColor:"), (IMP)swizzled_sdf_effect_setKeyColor, &s_orig_sdf_effect_setKeyColor);
        dv_swizzle(sdfEffCls, NSSelectorFromString(@"setFillColor:"), (IMP)swizzled_sdf_effect_setFillColor, &s_orig_sdf_effect_setFillColor);
    }
    dv_swizzle([CALayer class], @selector(setFilters:), (IMP)swizzled_setFilters, &s_orig_setFilters);
    dv_swizzle([CALayer class], @selector(setValue:forKeyPath:), (IMP)swizzled_setValueForKeyPath, &s_orig_setValueForKeyPath);
}

#pragma mark - Liquid Glass apps: classic AppKit controls

extern bool _os_feature_enabled_impl(const char *domain, const char *feature);
typedef struct { uint32_t platform; uint32_t version; } dv_build_version;
extern bool dyld_program_sdk_at_least(dv_build_version version);

static __thread int s_core_in_solarium_compute_values = 0;

static bool dv_core_caller_is_swiftuicore(void) {
    void *bt[6];
    int n = backtrace(bt, 6);
    for (int i = 1; i < n; i++) {
        Dl_info info;
        if (dladdr(bt[i], &info) && info.dli_fname) {
            if (strstr(info.dli_fname, "/SwiftUICore.framework/") != NULL) {
                return true;
            }
        }
    }
    return false;
}

static bool dv_core_feature_enabled(const char *domain, const char *feature) {
    if (dv_hooksDisabled()) {
        return _os_feature_enabled_impl(domain, feature);
    }
    if (domain && feature) {
        if (!strcmp(domain, "SwiftUI") && !strcmp(feature, "flexiGlassMacOS")) return true;
        if (!strcmp(domain, "IconServices") && !strcmp(feature, "SolariumCornerRadius")) return false;
        if (!strcmp(domain, "SwiftUI") && !strcmp(feature, "Solarium")) {
            if (dv_core_caller_is_swiftuicore()) {
                s_core_in_solarium_compute_values = 1;
                return true;
            }
            return false;
        }
    }
    return _os_feature_enabled_impl(domain, feature);
}

static bool dv_core_version_after_compat(dv_build_version version) {
    uint32_t limit = (version.platform == 0xFFFFFFFFU) ? 0x07E8FFFFU : 0x000F0000U;
    return version.version > limit;
}

static bool dv_core_caller_draws_interface(const void *address) {
    Dl_info info;
    if (!dladdr(address, &info) || !info.dli_fname) return false;
    return strstr(info.dli_fname, "/AppKit.framework/") || strstr(info.dli_fname, "/SwiftUI.framework/") ||
           strstr(info.dli_fname, "/SwiftUICore.framework/");
}

static bool dv_core_program_sdk_at_least(dv_build_version version) {
    if (dv_hooksDisabled()) {
        return dyld_program_sdk_at_least(version);
    }
    if (s_core_in_solarium_compute_values && dv_core_version_after_compat(version) &&
        dv_core_caller_draws_interface(__builtin_return_address(0))) {
        s_core_in_solarium_compute_values = 0;
        return false;
    }
    return dyld_program_sdk_at_least(version);
}

static void dv_installDynamicFeatureInterposeIfNeeded(void) {
    if (dv_loaderHandle() != NULL) {
        return; // Already interposed at launch by libDevitrify.dylib
    }
    Dl_info selfInfo;
    uintptr_t selfBase = (dladdr((const void *)dv_core_feature_enabled, &selfInfo) && selfInfo.dli_fbase)
        ? (uintptr_t)selfInfo.dli_fbase : 0;

    struct dv_dyld_interpose_tuple tuples[] = {
        { (const void *)dv_core_feature_enabled, (const void *)_os_feature_enabled_impl },
        { (const void *)dv_core_program_sdk_at_least, (const void *)dyld_program_sdk_at_least },
    };
    // Interpose main binary
    const struct mach_header *mainHdr = _dyld_get_image_header(0);
    if (mainHdr && (uintptr_t)mainHdr != selfBase) {
        dv_dyld_dynamic_interpose(mainHdr, tuples, 2);
    }

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 1; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        uintptr_t hdr = (uintptr_t)_dyld_get_image_header(i);
        if (!hdr || hdr == selfBase) continue;
        if (hdr >= 0x180000000ULL && hdr < 0x300000000ULL) {
            continue; // Skip dyld shared cache images: they are immutable
        }
        if (strstr(name, "FeatureFlags") || strstr(name, ".appex") || strstr(name, ".xpc")) {
            dv_dyld_dynamic_interpose((const struct mach_header *)hdr, tuples, 2);
        }
    }
}

#if defined(__arm64__)
static void dv_syncAppKitSolariumFuncCache(const char *symName, BOOL hooksActive) {
    void *appkit = atomic_load_explicit(&s_cached_appkit_handle, memory_order_acquire);
    void *sym = appkit ? dlsym(appkit, symName) : NULL;
    uintptr_t addr = dv_stripFnPtr(sym);
    if (!addr || !dv_isReadableAddress(addr, 24)) return;
    const uint32_t *insns = (const uint32_t *)addr;
    // Expect at +16: adrp x8, page; ldrb w0, [x8, #imm12]
    uint32_t i0 = insns[4], i1 = insns[5];
    if ((i0 & 0x9f00001fU) != (0x90000000U | 8U)) return;
    if ((i1 & 0xffc003e0U) != (0x39400000U | (8U << 5))) return;
    uint64_t immlo = (uint64_t)((i0 >> 29) & 0x3U);
    int64_t immhi = dv_signExtend((i0 >> 5) & 0x7ffffU, 19);
    uint64_t imm21 = (((uint64_t)immhi) << 2) | immlo;
    uint64_t page_off = imm21 << 12;
    uint64_t pc_page = ((uint64_t)(uintptr_t)&insns[4]) & ~0xfffULL;
    uint8_t *cache_byte = (uint8_t *)(uintptr_t)((pc_page + page_off) + (uint64_t)((i1 >> 10) & 0xfffU));
    if (!cache_byte || !dv_isReadableAddress((uintptr_t)cache_byte, 1)) return;

    NSNumber *key = @((uintptr_t)cache_byte);
    os_unfair_lock_lock(&s_registry_lock);
    NSMutableDictionary<NSNumber *, NSNumber *> *origMap = dv_registryMapLocked("dv_appKitSolariumOrigBytes");
    if (hooksActive) {
        if (!origMap[key]) {
            origMap[key] = @(__atomic_load_n(cache_byte, __ATOMIC_ACQUIRE));
        }
        os_unfair_lock_unlock(&s_registry_lock);
        __atomic_store_n(cache_byte, (uint8_t)0, __ATOMIC_RELEASE);
    } else {
        NSNumber *saved = origMap[key];
        os_unfair_lock_unlock(&s_registry_lock);
        if (saved) {
            __atomic_store_n(cache_byte, (uint8_t)saved.unsignedCharValue, __ATOMIC_RELEASE);
        }
    }
}
#endif

#if defined(__arm64__)
// On macOS 27.2+, dispatch_once_f / swift_once writes Darwin's epoch completion token
// `(epoch << 2) | 2` (low two bits == 2) before eventually promoting the predicate to -1.
static inline BOOL dv_isSwiftOnceDone(intptr_t onceVal) {
    return onceVal == -1 || (onceVal != 0 && (((uintptr_t)onceVal & 3U) == 2U));
}

typedef bool (*dv_solarium_is_enabled_fn)(const uint8_t *);

static void dv_syncSwiftUISolariumCacheAt(uintptr_t cachedValuesAddr,
                                          uintptr_t onceTokenAddr,
                                          dv_solarium_is_enabled_fn isEnabledFn,
                                          BOOL includeIOS,
                                          BOOL hooksActive) {
    if (!dv_untagAddress(cachedValuesAddr) || !dv_untagAddress(onceTokenAddr)) return;
    if ((cachedValuesAddr & 3U) != 0 || (onceTokenAddr & (sizeof(intptr_t) - 1U)) != 0) return;
    if (!dv_isReadableAddress(onceTokenAddr, sizeof(intptr_t)) ||
        !dv_isReadWriteAddress(cachedValuesAddr, sizeof(uintptr_t) * 2U)) {
        return;
    }

    os_unfair_lock_t mutexLock = (os_unfair_lock_t)cachedValuesAddr;

    if (hooksActive && isEnabledFn) {
        BOOL hasMacOS = NO;
        BOOL hasIOS = !includeIOS;
        intptr_t onceVal = __atomic_load_n((const intptr_t *)onceTokenAddr, __ATOMIC_ACQUIRE);
        if (dv_isSwiftOnceDone(onceVal)) {
            uint8_t presentIdioms[16];
            uint64_t presentCount = 0;

            os_unfair_lock_lock(mutexLock);
            uintptr_t storage = *(const uintptr_t *)(cachedValuesAddr + 8U);
            if (dv_untagAddress(storage) >= 0x100000000ULL && (storage & 7U) == 0 && dv_isReadableAddress(storage, 0x20U)) {
                uint64_t count = *(const uint64_t *)(storage + 0x10U);
                if (count > 16U) count = 16U;
                if (count > 0U && dv_isReadableAddress(storage + 0x20U, (size_t)(count * 16U))) {
                    for (uint64_t i = 0; i < count; i++) {
                        const uint8_t *entry = (const uint8_t *)(storage + 0x20U + i * 16U);
                        presentIdioms[presentCount++] = entry[0];
                    }
                }
            }
            os_unfair_lock_unlock(mutexLock);

            for (uint64_t i = 0; i < presentCount; i++) {
                if (presentIdioms[i] == 1U) hasMacOS = YES;
                if (presentIdioms[i] == 0U) hasIOS = YES;
            }
        }

        // Pre-warm missing idiom entries OUTSIDE both SwiftUICore's mutexLock and s_registry_lock
        // so live-injected (ldr=0) processes populate Solarium.cachedValues before we patch it to
        // .compatibility (lvl=1, crit=5) and subsequent Solarium.computeValues hits the fast path.
        if (!hasMacOS) {
            uint8_t idiomMac = 1U;
            (void)isEnabledFn(&idiomMac);
        }
        if (!hasIOS) {
            uint8_t idiomIOS = 0U;
            (void)isEnabledFn(&idiomIOS);
        }
    }

    intptr_t onceVal = __atomic_load_n((const intptr_t *)onceTokenAddr, __ATOMIC_ACQUIRE);
    if (!dv_isSwiftOnceDone(onceVal)) {
        return;
    }

    if (hooksActive) {
        uint8_t savedRaw[16][16];
        uint64_t touchedCount = 0;

        os_unfair_lock_lock(mutexLock);
        uintptr_t storage = *(const uintptr_t *)(cachedValuesAddr + 8U);
        if (dv_untagAddress(storage) >= 0x100000000ULL && (storage & 7U) == 0 && dv_isReadableAddress(storage, 0x20U)) {
            uint64_t count = *(const uint64_t *)(storage + 0x10U);
            if (count > 16U) count = 16U;
            if (count > 0U && dv_isReadWriteAddress(storage + 0x20U, (size_t)(count * 16U))) {
                const uint64_t compatCriteria = 5ULL; // featureFlag | hardwareSupport
                for (uint64_t i = 0; i < count; i++) {
                    uint8_t *entry = (uint8_t *)(storage + 0x20U + i * 16U);
                    memcpy(savedRaw[touchedCount], entry, 16U);
                    touchedCount++;
                    entry[1] = 1U; // .compatibility
                    memcpy(entry + 8U, &compatCriteria, sizeof(compatCriteria));
                }
            }
        }
        os_unfair_lock_unlock(mutexLock);

        if (touchedCount > 0U) {
            os_unfair_lock_lock(&s_registry_lock);
            NSMutableDictionary<NSNumber *, NSData *> *origEntries = dv_registryMapLocked("dv_swiftUISolariumOrigEntries");
            for (uint64_t i = 0; i < touchedCount; i++) {
                NSNumber *idiomKey = @(savedRaw[i][0]);
                if (!origEntries[idiomKey]) {
                    origEntries[idiomKey] = [NSData dataWithBytes:savedRaw[i] length:16U];
                }
            }
            os_unfair_lock_unlock(&s_registry_lock);
        }
    } else {
        struct {
            uint8_t idiom;
            uint8_t bytes[16];
        } restoreTable[16];
        size_t restoreCount = 0;

        os_unfair_lock_lock(&s_registry_lock);
        NSMutableDictionary<NSNumber *, NSData *> *origEntries = dv_registryMapLocked("dv_swiftUISolariumOrigEntries");
        for (NSNumber *idiomKey in origEntries) {
            if (restoreCount >= 16U) break;
            NSData *saved = origEntries[idiomKey];
            if (saved.length == 16U) {
                restoreTable[restoreCount].idiom = idiomKey.unsignedCharValue;
                memcpy(restoreTable[restoreCount].bytes, saved.bytes, 16U);
                restoreCount++;
            }
        }
        os_unfair_lock_unlock(&s_registry_lock);

        if (restoreCount == 0U) return;

        os_unfair_lock_lock(mutexLock);
        uintptr_t storage = *(const uintptr_t *)(cachedValuesAddr + 8U);
        if (dv_untagAddress(storage) >= 0x100000000ULL && (storage & 7U) == 0 && dv_isReadableAddress(storage, 0x20U)) {
            uint64_t count = *(const uint64_t *)(storage + 0x10U);
            if (count > 16U) count = 16U;
            if (count > 0U && dv_isReadWriteAddress(storage + 0x20U, (size_t)(count * 16U))) {
                for (uint64_t i = 0; i < count; i++) {
                    uint8_t *entry = (uint8_t *)(storage + 0x20U + i * 16U);
                    uint8_t idiom = entry[0];
                    for (size_t r = 0; r < restoreCount; r++) {
                        if (restoreTable[r].idiom == idiom) {
                            entry[1] = restoreTable[r].bytes[1];
                            memcpy(entry + 8U, restoreTable[r].bytes + 8U, 8U);
                            break;
                        }
                    }
                }
            }
        }
        os_unfair_lock_unlock(mutexLock);
    }
}
#endif

static void dv_syncSolariumInMemoryCaches(BOOL hooksActive) {
#if defined(__arm64__)
    dv_syncAppKitSolariumFuncCache("NSSolariumEnabled", hooksActive);
    dv_syncAppKitSolariumFuncCache("NSSolariumEnabledIgnoringCompatibility", hooksActive);

    void *h = atomic_load_explicit(&s_cached_swiftuicore_handle, memory_order_acquire);
    if (!h) return;
    void *eval_sym = dlsym(h, "$s7SwiftUI8SolariumV8evaluate6inputsSbAA12_GraphInputsV_tFZ");
    uintptr_t eval_addr = dv_stripFnPtr(eval_sym);
    if (!eval_addr || !dv_isReadableAddress(eval_addr, 4)) return;

    uint32_t b_insn = *(const uint32_t *)eval_addr;
    if ((b_insn & 0xfc000000U) != 0x14000000U) return;
    int64_t delta = dv_signExtend(b_insn & 0x03ffffffU, 26) * 4;
    uintptr_t target = (uintptr_t)((intptr_t)eval_addr + (intptr_t)delta);
    if (!dv_isReadableAddress(target + 0x68, 8) || !dv_isReadableAddress(target + 0xec, 8)) return;

    uint64_t cached_values_addr = dv_decodeAdrpAdd((const uint32_t *)(target + 0x68), 22);
    uint64_t once_token_addr = dv_decodeAdrpAdd((const uint32_t *)(target + 0xec), 0);
    if (!cached_values_addr || !once_token_addr) return;

    dv_solarium_is_enabled_fn isEnabledFn = NULL;
    if (hooksActive) {
        isEnabledFn = (dv_solarium_is_enabled_fn)dlsym(h, "$s7SwiftUI8SolariumV9isEnabledySbAC15EnablementIdiomOFZ");
    }
    BOOL includeIOS = (objc_getClass("_UIKitFeatures") != Nil || objc_getClass("UIApplication") != Nil);
    dv_syncSwiftUISolariumCacheAt((uintptr_t)cached_values_addr,
                                  (uintptr_t)once_token_addr,
                                  isEnabledFn,
                                  includeIOS,
                                  hooksActive);
#else
    (void)hooksActive;
#endif
}

static BOOL dv_returnNo(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static IMP s_orig_partitionAdapter_dividerWidth = NULL;
static CGFloat swizzled_partitionAdapter_dividerWidth(id self, SEL _cmd) {
    if (!dv_hooksDisabled()) {
        SEL svSel = NSSelectorFromString(@"splitView");
        SEL idxSel = NSSelectorFromString(@"splitViewDividerIndex");
        SEL thickSel = NSSelectorFromString(@"_dividerThicknessForDividerAtIndex:");
        if ([self respondsToSelector:svSel] && [self respondsToSelector:idxSel]) {
            id sv = ((id (*)(id, SEL))objc_msgSend)(self, svSel);
            NSInteger idx = ((NSInteger (*)(id, SEL))objc_msgSend)(self, idxSel);
            if (sv && idx >= 0 && [sv respondsToSelector:thickSel]) {
                return ((CGFloat (*)(id, SEL, NSInteger))objc_msgSend)(sv, thickSel, idx);
            }
        }
    }
    IMP orig = __atomic_load_n(&s_orig_partitionAdapter_dividerWidth, __ATOMIC_ACQUIRE);
    return orig ? ((CGFloat (*)(id, SEL))orig)(self, _cmd) : 1.0;
}

static IMP s_orig_scrollView_keyPathsAffectingSeparatorOffset = NULL;
static NSSet<NSString *> *swizzled_scrollView_keyPathsAffectingSeparatorOffset(id self, SEL _cmd) {
    IMP orig = __atomic_load_n(&s_orig_scrollView_keyPathsAffectingSeparatorOffset, __ATOMIC_ACQUIRE);
    NSSet<NSString *> *base = orig
        ? ((NSSet<NSString *> *(*)(id, SEL))orig)(self, _cmd)
        : [NSSet setWithObject:@"safeAreaRect"];
    if (!dv_hooksDisabled()) {
        NSSet<NSString *> *extra = [NSSet setWithObjects:@"safeAreaRect", @"safeAreaInsets", @"bounds", nil];
        return base ? [base setByAddingObjectsFromSet:extra] : extra;
    }
    return base;
}

static IMP s_orig_wscc_updateSectionStateIfNeeded = NULL;
static void swizzled_wscc_updateSectionStateIfNeeded(id self, SEL _cmd) {
    if (!dv_hooksDisabled()) {
        SEL svAdapterSel = NSSelectorFromString(@"scrollViewTrackingAdapter");
        SEL sepOffsetSel = NSSelectorFromString(@"separatorOffset");
        SEL setSepOffsetSel = NSSelectorFromString(@"setSeparatorOffset:");
        if ([self respondsToSelector:svAdapterSel] && [self respondsToSelector:setSepOffsetSel]) {
            id adapter = ((id (*)(id, SEL))objc_msgSend)(self, svAdapterSel);
            if (adapter && [adapter respondsToSelector:sepOffsetSel]) {
                CGFloat offset = ((CGFloat (*)(id, SEL))objc_msgSend)(adapter, sepOffsetSel);
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(self, setSepOffsetSel, offset);
            }
        }
    }
    IMP orig = __atomic_load_n(&s_orig_wscc_updateSectionStateIfNeeded, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL))orig)(self, _cmd);
    }
}

static void dv_installSplitViewTitlebarAlignmentFix(void) {
    Class adapterCls = NSClassFromString(@"_NSSplitViewPartitionAdapter");
    if (adapterCls) {
        dv_swizzle(adapterCls, NSSelectorFromString(@"dividerWidth"), (IMP)swizzled_partitionAdapter_dividerWidth, &s_orig_partitionAdapter_dividerWidth);
    }
    Class svCls = [NSScrollView class];
    if (svCls) {
        dv_swizzleClassMethod(svCls, NSSelectorFromString(@"keyPathsForValuesAffectingSeparatorOffset"),
                              (IMP)swizzled_scrollView_keyPathsAffectingSeparatorOffset, &s_orig_scrollView_keyPathsAffectingSeparatorOffset);
    }
    Class wsccCls = NSClassFromString(@"NSWindowSectionContentController");
    if (wsccCls) {
        dv_swizzle(wsccCls, NSSelectorFromString(@"updateSectionStateIfNeeded"),
                   (IMP)swizzled_wscc_updateSectionStateIfNeeded, &s_orig_wscc_updateSectionStateIfNeeded);
    }
}

static IMP s_orig_splitvc_implClass = NULL;
static Class swizzled_splitvc_implClass(id self, SEL _cmd, id splitVC) {
    IMP orig = __atomic_load_n(&s_orig_splitvc_implClass, __ATOMIC_ACQUIRE);
    Class cls = orig ? ((Class (*)(id, SEL, id))orig)(self, _cmd, splitVC) : nil;
    if (!dv_hooksDisabled() && cls && [NSStringFromClass(cls) isEqualToString:@"UISplitViewControllerPanelImpl"]) {
        Class adaptiveCls = NSClassFromString(@"_UISplitViewControllerAdaptiveImpl");
        if (adaptiveCls) return adaptiveCls;
    }
    return cls;
}

static void dv_installSwiftUISolariumCompatibilityAllowedFix(void) {
#if defined(__arm64__)
    // Only Spotlight (SpotlightUIInternal.framework) uses StaticIf<Solarium, GlassEffect, EmptyView>
    // with no classic fallback. In all other apps (such as Apple Music), AllowedInCompatibilityKey
    // must remain false in .compatibility mode so SwiftUI controls and toolbars stay classic.
    if (!atomic_load_explicit(&s_cached_spotlight_ui_handle, memory_order_acquire)) {
        return;
    }
    void *h = atomic_load_explicit(&s_cached_swiftuicore_handle, memory_order_acquire);
    if (!h) return;
    void *eval_sym = dlsym(h, "$s7SwiftUI8SolariumV8evaluate6inputsSbAA12_GraphInputsV_tFZ");
    uintptr_t eval_addr = dv_stripFnPtr(eval_sym);
    if (!eval_addr || !dv_isReadableAddress(eval_addr, 4)) return;

    uint32_t b_insn = *(const uint32_t *)eval_addr;
    if ((b_insn & 0xfc000000U) != 0x14000000U) return; // must be unconditional branch `b`
    uintptr_t target = (uintptr_t)((intptr_t)eval_addr + (intptr_t)(dv_signExtend(b_insn & 0x03ffffffU, 26) * 4));
    if (!dv_isReadableAddress(target + 0x0c8, 4)) return;

    // In specialized evaluate, instruction at target + 0x0c8 is `b <AllowedInCompatibilityKey getter>`
    uint32_t b_to_getter = *(const uint32_t *)(target + 0x0c8);
    if ((b_to_getter & 0xfc000000U) != 0x14000000U) return;
    uintptr_t getter_addr = (uintptr_t)((intptr_t)(target + 0x0c8) + (intptr_t)(dv_signExtend(b_to_getter & 0x03ffffffU, 26) * 4));
    if (!dv_isReadableAddress(getter_addr, 8)) return;

    // Skip vm_protect completely if already patched (prevents unnecessary W^X window on hot-reload).
    if (*(const uint32_t *)getter_addr == 0x52800020U &&
        *(const uint32_t *)(getter_addr + 4) == 0xd65f03c0U) {
        return;
    }

    NSData *origBytes = [NSData dataWithBytes:(const void *)getter_addr length:8];
    vm_address_t page = 0;
    vm_size_t pageLen = 0;
    dv_pageRange(getter_addr, 8, &page, &pageLen);
    kern_return_t kr = vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr == KERN_SUCCESS) {
        os_unfair_lock_lock(&s_registry_lock);
        NSMutableDictionary<NSNumber *, NSData *> *patches = dv_registryMapLocked("dv_inlinePatchMap");
        NSNumber *key = @(getter_addr);
        if (!patches[key]) {
            patches[key] = origBytes;
        }
        os_unfair_lock_unlock(&s_registry_lock);

        *(uint32_t *)getter_addr = 0x52800020U;         // mov w0, #1
        *(uint32_t *)(getter_addr + 4) = 0xd65f03c0U;   // ret
        (void)vm_protect(mach_task_self(), page, pageLen, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
        sys_icache_invalidate((void *)getter_addr, 8);
    }
#endif
}

// Spotlight (`Siri AI.app` / `com.apple.campo` and `Spotlight.app` / `com.apple.Spotlight`)
// links SpotlightUIShared.framework and SpotlightUIInternal.framework, where both
// `SearchResults.sectionsDescription.getter` (when typing queries) and `SessionAnalytics.Payload`
// (when pressing Return / clicking a search result inside `sendFeedbackWithTriggerEvent:destination:punchout:`)
// call `[result inlineCard]` followed by `[inlineCard cardSections]`, force-unwrapping `result.inlineCard!`
// (`cbz x0, <brk #0x1>`) even though `cardSections` is checked via optional chaining (`cbz/cbnz xB, ...`)
// 8 instructions later. When classic non-Solarium results return `inlineCard == nil`,
// Spotlight immediately traps with EXC_BREAKPOINT (SIGTRAP) either while typing or right before
// `SearchUICommandHandler` can launch the selected app. Replace `cbz x0, <brk #0x1>` with `nop`
// so `inlineCard == nil` flows through Objective-C `[nil cardSections]` -> `nil` into the
// compiler's own `cardSections == nil` branch.
#if defined(__arm64__)
static void dv_patchSpotlightInlineCardInImage(const struct mach_header_64 *hdr, NSMutableDictionary<NSNumber *, NSData *> *patches) {
    if (!hdr || hdr->magic != MH_MAGIC_64) return;
    unsigned long text_size = 0;
    const uint32_t *text = (const uint32_t *)getsectiondata(hdr, "__TEXT", "__text", &text_size);
    if (!text || text_size < 64) return;

    // Collect matches grouped by page so each code page only toggles vm_protect once.
    NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *byPage = [NSMutableDictionary dictionary];
    size_t n_insns = text_size / 4;
    for (size_t k = 0; k + 12 < n_insns; k++) {
        // Match 12-instruction Swift `result.inlineCard!.cardSections` sequence:
        //   k+0:  bl <objc_msgSend$inlineCard>
        //   k+1:  mov x29, x29 (0xaa1d03fd, ARC autoreleaseRV marker)
        //   k+2:  bl _objc_retainAutoreleasedReturnValue
        //   k+3:  cbz x0, <brk #0x1>
        //   k+4:  mov xA, x0
        //   k+5:  bl <objc_msgSend$cardSections>
        //   k+6:  mov x29, x29 (0xaa1d03fd)
        //   k+7:  bl _objc_retainAutoreleasedReturnValue
        //   k+8:  mov xB, x0
        //   k+9:  mov x0, xA
        //   k+10: bl _objc_release
        //   k+11: cbz/cbnz xB, <target>
        if (text[k + 1] != 0xaa1d03fdU || text[k + 6] != 0xaa1d03fdU) continue;
        if ((text[k] >> 26) != 0x25U || (text[k + 2] >> 26) != 0x25U ||
            (text[k + 5] >> 26) != 0x25U || (text[k + 7] >> 26) != 0x25U ||
            (text[k + 10] >> 26) != 0x25U) continue;

        // Require exact `mov xA, x0`, `mov xB, x0`, `mov x0, xA`, and `cbz/cbnz xB, ...`
        if ((text[k + 4] & 0xffffffe0U) != 0xaa0003e0U) continue;
        if ((text[k + 8] & 0xffffffe0U) != 0xaa0003e0U) continue;
        uint32_t regA = text[k + 4] & 0x1fU;
        uint32_t regB = text[k + 8] & 0x1fU;
        if (text[k + 9] != (0xaa0003e0U | (regA << 16))) continue;

        uint32_t cbz_inline = text[k + 3];
        uint32_t cbz_card = text[k + 11];
        if (cbz_inline == 0xd503201fU) continue; // already NOPed
        if ((cbz_inline & 0xff00001fU) != 0xb4000000U) continue; // cbz x0, ...
        if ((cbz_card & 0xfe00001fU) != (0xb4000000U | regB)) continue; // cbz or cbnz xB, ...

        int64_t imm_inline = dv_signExtend((cbz_inline >> 5) & 0x7ffffU, 19);
        int64_t brk_idx = (int64_t)(k + 3) + imm_inline;
        if (brk_idx < 0 || (size_t)brk_idx >= n_insns) continue;
        if (text[brk_idx] != 0xd4200020U) continue; // brk #0x1

        uintptr_t patch_addr = (uintptr_t)&text[k + 3];
        vm_address_t page = 0;
        vm_size_t pageLen = 0;
        dv_pageRange(patch_addr, 4, &page, &pageLen);
        NSNumber *pageKey = @((uintptr_t)page);
        NSMutableArray<NSNumber *> *addrs = byPage[pageKey];
        if (!addrs) {
            addrs = [NSMutableArray array];
            byPage[pageKey] = addrs;
        }
        [addrs addObject:@(patch_addr)];
    }

    vm_size_t psz = dv_pageSize();
    for (NSNumber *pageKey in byPage) {
        vm_address_t page = (vm_address_t)pageKey.unsignedLongLongValue;
        NSArray<NSNumber *> *addrs = byPage[pageKey];
        if (addrs.count == 0) continue;
        kern_return_t kr = vm_protect(mach_task_self(), page, psz, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
        if (kr != KERN_SUCCESS) continue;

        os_unfair_lock_lock(&s_registry_lock);
        for (NSNumber *addrNum in addrs) {
            uintptr_t patch_addr = (uintptr_t)addrNum.unsignedLongLongValue;
            if (patches && !patches[addrNum]) {
                patches[addrNum] = [NSData dataWithBytes:(const void *)patch_addr length:4];
            }
            *(uint32_t *)patch_addr = 0xd503201fU; // nop
        }
        os_unfair_lock_unlock(&s_registry_lock);

        (void)vm_protect(mach_task_self(), page, psz, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
        for (NSNumber *addrNum in addrs) {
            sys_icache_invalidate((void *)(uintptr_t)addrNum.unsignedLongLongValue, 4);
        }
    }
}
#endif

static void dv_installSpotlightSearchResultsCrashFix(void) {
#if defined(__arm64__)
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (![bid isEqualToString:@"com.apple.campo"] && ![bid isEqualToString:@"com.apple.Spotlight"]) {
        return;
    }

    NSMutableDictionary<NSNumber *, NSData *> *patches = dv_inlinePatchMap();
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (strstr(name, "/SpotlightUIShared.framework/Versions/A/SpotlightUIShared") ||
            strstr(name, "/SpotlightUIInternal.framework/Versions/A/SpotlightUIInternal") ||
            strstr(name, "/SearchUI.framework/Versions/A/SearchUI")) {
            dv_patchSpotlightInlineCardInImage((const struct mach_header_64 *)_dyld_get_image_header(i), patches);
        }
    }
#endif
}

// On macOS 27.2, Siri AI.app (com.apple.campo) and Spotlight.app link SpotlightUIInternal.framework,
// which registers SpotlightAppsSystemGesture for 5-finger trackpad pinch-in whenever
// -[NSUserDefaults(SpotlightUIInternal) trackpadAppBrowseEnabled] returns nil or @YES.
// Suppress Spotlight's trackpad app-browse gesture in-memory (returning @NO) when either:
//   1. Standalone Launchpad Revived (com.mac.launchpad) is installed and its 5-finger pinch
//      preference (LPRevivedFiveFingerPinchEnabled) is enabled, or
//   2. A legacy classic Dock.app override is still present on disk.
// This avoids double-triggering Spotlight Apps alongside Launchpad without mutating
// com.apple.spotlight defaults, Cmd+Space, or System Settings.
static BOOL dv_isSpotlightGestureHostProcess(void) {
#ifdef DEVITRIFY_TESTING
    NSString *bid = s_dv_test_bundle_id ?: [[NSBundle mainBundle] bundleIdentifier];
#else
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
#endif
    return [bid isEqualToString:@"com.apple.campo"] || [bid isEqualToString:@"com.apple.Spotlight"];
}

static BOOL dv_isLaunchpadRevivedProcess(void) {
#ifdef DEVITRIFY_TESTING
    NSString *bid = s_dv_test_bundle_id ?: [[NSBundle mainBundle] bundleIdentifier];
#else
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
#endif
    return [bid isEqualToString:@"com.mac.launchpad"];
}

static BOOL dv_isClassicDockInstalledOnDisk(void) {
    NSString *dockPath = DEVITRIFY_CLASSIC_DOCK_PATH;
    if (!dockPath.length) return NO;
    const char *cpath = dockPath.fileSystemRepresentation;
    if (!cpath || !cpath[0]) return NO;
    struct stat st;
    return (stat(cpath, &st) == 0 && S_ISREG(st.st_mode));
}

static BOOL dv_isStandaloneLaunchpadBundleAtPath(NSString *appPath) {
    if (!appPath.length) return NO;
    NSString *infoPath = [appPath stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:[NSDictionary class]]) return NO;
    id bid = info[@"CFBundleIdentifier"];
    return [bid isKindOfClass:[NSString class]] && [(NSString *)bid isEqualToString:@"com.mac.launchpad"];
}

static BOOL dv_isStandaloneLaunchpadInstalledOnDisk(void) {
    return dv_isStandaloneLaunchpadBundleAtPath(DEVITRIFY_LAUNCHPAD_APP_PATH);
}

static BOOL dv_isStandaloneLaunchpadPinchEnabled(void) {
    if (!dv_isStandaloneLaunchpadInstalledOnDisk()) {
        return NO;
    }
#ifdef DEVITRIFY_TESTING
    if (s_dv_test_launchpad_pinch_override >= 0) {
        return s_dv_test_launchpad_pinch_override != 0;
    }
#endif
    CFStringRef domain = CFSTR("com.mac.launchpad");
    CFPreferencesAppSynchronize(domain);
    CFPropertyListRef val = CFPreferencesCopyAppValue(CFSTR("LPRevivedFiveFingerPinchEnabled"), domain);
    BOOL enabled = NO;
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            enabled = CFBooleanGetValue((CFBooleanRef)val) ? YES : NO;
        } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
            enabled = ([(__bridge NSNumber *)val intValue] != 0);
        }
        CFRelease(val);
    }
    return enabled;
}

static BOOL dv_shouldSuppressSpotlightTrackpadAppBrowse(void) {
    return dv_isClassicDockInstalledOnDisk() || dv_isStandaloneLaunchpadPinchEnabled();
}

static IMP s_orig_nsuserdefaults_trackpadAppBrowseEnabled = NULL;
static id swizzled_nsuserdefaults_trackpadAppBrowseEnabled(id self, SEL _cmd) {
    if (!dv_hooksDisabled() && dv_shouldSuppressSpotlightTrackpadAppBrowse()) {
        return @NO;
    }
    IMP orig = __atomic_load_n(&s_orig_nsuserdefaults_trackpadAppBrowseEnabled, __ATOMIC_ACQUIRE);
    return orig ? ((id (*)(id, SEL))orig)(self, _cmd) : nil;
}

static void dv_installSpotlightTrackpadLaunchpadFix(void) {
    if (!dv_isSpotlightGestureHostProcess()) {
        return;
    }
    if (!dv_isClassicDockInstalledOnDisk() && !dv_isStandaloneLaunchpadInstalledOnDisk()) {
        return;
    }
#ifdef DEVITRIFY_TESTING
    Class targetCls = s_dv_test_trackpad_defaults_class ?: [NSUserDefaults class];
#else
    Class targetCls = [NSUserDefaults class];
#endif
    SEL sel = sel_registerName("trackpadAppBrowseEnabled");
    if (!class_getInstanceMethod(targetCls, sel)) {
        return;
    }
    dv_swizzleMethod(targetCls, sel,
                     (IMP)swizzled_nsuserdefaults_trackpadAppBrowseEnabled,
                     &s_orig_nsuserdefaults_trackpadAppBrowseEnabled,
                     NO);
}

// In macOS 26, -[NSTextFieldCell _resolvedStyleInView:] and -[NSTextFieldCell _bezelConfigurationInView:]
// branch on dyld_program_sdk_at_least(macOS 26.0) instead of NSSolariumEnabled(). When a macOS 26 SDK binary
// configures NSTextFieldRoundedBezel (1) with default borderShape == NSControlBorderShapeAutomatic (0)
// (e.g. LACUIPasswordField in LocalAuthenticationRemoteService or SwiftUI .textFieldStyle(.roundedBorder)),
// NSTextFieldCell ignores bezelStyle == 1 and resolves to style 3 (widget = "textfield", borderShape = 2).
// Under NSTextFieldAppearanceBasedVisualProvider (Aqua.car), style 3 is the legacy square bezel with a hardcoded
// 21pt height regardless of controlSize, whereas style 4 (widget = "textfieldround", borderShape = 1) is the
// Sequoia rounded-rect bezel that respects controlSize (Large = 30pt frame / 28pt visual, Regular = 22pt, etc.).
static IMP s_orig_tfCell_resolvedStyleInView = NULL;
static NSInteger swizzled_tfCell_resolvedStyleInView(NSTextFieldCell *self, SEL _cmd, NSView *view) {
    IMP orig = __atomic_load_n(&s_orig_tfCell_resolvedStyleInView, __ATOMIC_ACQUIRE);
    NSInteger style = orig ? ((NSInteger (*)(id, SEL, NSView *))orig)(self, _cmd, view) : 0;
    if (!dv_hooksDisabled() && [self isBezeled] && [self bezelStyle] == NSTextFieldRoundedBezel) {
        SEL bsSel = sel_registerName("borderShape");
        NSInteger bs = [self respondsToSelector:bsSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(self, bsSel) : 0;
        if (bs == 0) {
            if (style == 3 || style == 7) return 4;
            if (style == 5) return 6;
        }
    }
    return style;
}

static IMP s_orig_tfCell_bezelConfigurationInView = NULL;
static id swizzled_tfCell_bezelConfigurationInView(NSTextFieldCell *self, SEL _cmd, NSView *view) {
    IMP orig = __atomic_load_n(&s_orig_tfCell_bezelConfigurationInView, __ATOMIC_ACQUIRE);
    id cfg = orig ? ((id (*)(id, SEL, NSView *))orig)(self, _cmd, view) : nil;
    if (!dv_hooksDisabled() && cfg && [self isBezeled] && [self bezelStyle] == NSTextFieldRoundedBezel) {
        SEL bsSel = sel_registerName("borderShape");
        NSInteger bs = [self respondsToSelector:bsSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(self, bsSel) : 0;
        if (bs == 0) {
            SEL setBsSel = sel_registerName("setBorderShape:");
            if ([cfg respondsToSelector:setBsSel]) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(cfg, setBsSel, 1);
            }
            SEL setStyleSel = sel_registerName("setStyle:");
            if ([cfg respondsToSelector:setStyleSel]) {
                SEL styleSel = sel_registerName("style");
                NSInteger curStyle = [cfg respondsToSelector:styleSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(cfg, styleSel) : 0;
                if (curStyle == 3 || curStyle == 7) {
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(cfg, setStyleSel, 4);
                } else if (curStyle == 5) {
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(cfg, setStyleSel, 6);
                }
            }
        }
    }
    return cfg;
}

static void dv_installClassicAppKit(void) {
    dv_installDynamicFeatureInterposeIfNeeded();
    dv_syncSolariumInMemoryCaches(YES);
    dv_installSwiftUISolariumCompatibilityAllowedFix();
    dv_installSpotlightSearchResultsCrashFix();
    dv_installSpotlightTrackpadLaunchpadFix();
    Class cls = NSClassFromString(@"_NSSwiftUICoreFeatureFlags");
    if (cls) {
        dv_swizzleClassMethod(cls, @selector(isSolariumEnabled), (IMP)dv_returnNo, NULL);
        dv_swizzleClassMethod(cls, NSSelectorFromString(@"isSolariumEnabledIgnoringCompatibility"), (IMP)dv_returnNo, NULL);
    }
    Class uikitFeaturesCls = NSClassFromString(@"_UIKitFeatures");
    if (uikitFeaturesCls) {
        dv_swizzleClassMethod(uikitFeaturesCls, NSSelectorFromString(@"uncachedSolariumEnabledForCurrentDeviceIdiom"), (IMP)dv_returnNo, NULL);
    }
    Class splitImplProviderCls = NSClassFromString(@"UISplitViewControllerDefaultImplProvider");
    if (splitImplProviderCls) {
        dv_swizzle(splitImplProviderCls, NSSelectorFromString(@"implClassForSplitViewController:"), (IMP)swizzled_splitvc_implClass, &s_orig_splitvc_implClass);
    }
    Class tfCellCls = [NSTextFieldCell class];
    if (tfCellCls) {
        dv_swizzle(tfCellCls, sel_registerName("_resolvedStyleInView:"),
                   (IMP)swizzled_tfCell_resolvedStyleInView, &s_orig_tfCell_resolvedStyleInView);
        dv_swizzle(tfCellCls, sel_registerName("_bezelConfigurationInView:"),
                   (IMP)swizzled_tfCell_bezelConfigurationInView, &s_orig_tfCell_bezelConfigurationInView);
    }
}

#pragma mark - Live State Refresh on Hot-Reload

static void dv_refreshLayersRecursively(CALayer *layer, BOOL hooksActive) {
    if (!layer) return;
    if (hooksActive && [NSStringFromClass([layer class]) isEqualToString:@"CASDFLayer"]) {
        @try {
            id eff = [layer valueForKey:@"effect"];
            if (eff && [NSStringFromClass([eff class]) isEqualToString:@"CASDFKeyFillHighlightEffect"]) {
                [eff setValue:(__bridge id)CGColorGetConstantColor(kCGColorClear) forKey:@"keyColor"];
                [eff setValue:(__bridge id)CGColorGetConstantColor(kCGColorClear) forKey:@"fillColor"];
            }
        } @catch (id ex) {}
    }
    NSArray *filters = [layer.filters copy];
    if (filters.count > 0) {
        if (hooksActive) {
            for (id f in filters) dv_neutralizeGlassFilter(f);
        }
        IMP origSetFilters = __atomic_load_n(&s_orig_setFilters, __ATOMIC_ACQUIRE);
        if (origSetFilters && [layer isKindOfClass:[CALayer class]] &&
            method_getImplementation(class_getInstanceMethod([layer class], @selector(setFilters:))) == (IMP)swizzled_setFilters) {
            ((void (*)(id, SEL, NSArray *))origSetFilters)(layer, @selector(setFilters:), filters);
        } else {
            layer.filters = filters;
        }
    }
    NSArray<CALayer *> *sublayers = [layer.sublayers copy];
    for (CALayer *sub in sublayers) {
        dv_refreshLayersRecursively(sub, hooksActive);
    }
}

static void dv_refreshSubviewsRecursively(NSView *v, BOOL hooksActive) {
    if (!v) return;
    if (v.layer) {
        dv_refreshLayersRecursively(v.layer, hooksActive);
    }
    if ([NSStringFromClass([v class]) isEqualToString:@"NSTitlebarContainerView"]) {
        SEL wscSel = NSSelectorFromString(@"windowSectionController");
        SEL ccsSel = NSSelectorFromString(@"contentControllers");
        SEL noteSel = NSSelectorFromString(@"_noteSectionStateNeedsUpdate");
        SEL updSel = NSSelectorFromString(@"updateSectionStateIfNeeded");
        SEL scUpdSel = NSSelectorFromString(@"sectionControllerNeedsUpdate:");
        if ([v respondsToSelector:wscSel]) {
            id sc = ((id (*)(id, SEL))objc_msgSend)(v, wscSel);
            if (sc && [sc respondsToSelector:ccsSel]) {
                NSArray *ccs = [((NSArray *(*)(id, SEL))objc_msgSend)(sc, ccsSel) copy];
                for (id cc in ccs) {
                    if ([cc respondsToSelector:noteSel]) ((void (*)(id, SEL))objc_msgSend)(cc, noteSel);
                    if ([cc respondsToSelector:updSel]) ((void (*)(id, SEL))objc_msgSend)(cc, updSel);
                }
                if ([v respondsToSelector:scUpdSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(v, scUpdSel, sc);
                }
            }
        }
    }
    if ([v isKindOfClass:[NSTextField class]]) {
        NSTextField *tf = (NSTextField *)v;
        NSCell *cell = tf.cell;
        SEL refreshSel = sel_registerName("_refreshVisualProvider");
        if (cell && [cell respondsToSelector:refreshSel]) {
            ((void (*)(id, SEL))objc_msgSend)(cell, refreshSel);
        }
        [tf invalidateIntrinsicContentSize];
        if (tf.superview) {
            [tf.superview setNeedsLayout:YES];
        }
    }
    [v setNeedsLayout:YES];
    [v setNeedsDisplay:YES];
    NSArray<NSView *> *subviews = [v.subviews copy];
    for (NSView *sub in subviews) {
        dv_refreshSubviewsRecursively(sub, hooksActive);
    }
}

static void dv_refreshLiveWindowsOnMainQueue(BOOL hooksActive) {
    NSMenu *help = NSApp.helpMenu;
    if (help) {
        NSInteger idx = [help indexOfItemWithTitle:@"Keep Liquid Glass"];
        if (idx >= 0) {
            [help removeItemAtIndex:idx];
            if (idx > 0 && idx == help.numberOfItems && [help itemAtIndex:idx - 1].isSeparatorItem) {
                [help removeItemAtIndex:idx - 1];
            }
        }
    }
    NSArray<NSWindow *> *windows = [[NSApp windows] copy];
    for (NSWindow *win in windows) {
        NSView *root = win.contentView.superview ?: win.contentView;
        dv_refreshSubviewsRecursively(root, hooksActive);
        SEL childSel = NSSelectorFromString(@"_glassEffectChildWindow");
        if ([win respondsToSelector:childSel]) {
            NSWindow *child = ((id (*)(id, SEL))objc_msgSend)(win, childSel);
            if (child) {
                NSView *childBorder = nil;
                @try {
                    id bv = [child valueForKey:@"_borderView"];
                    if ([bv isKindOfClass:[NSView class]]) {
                        childBorder = (NSView *)bv;
                    }
                } @catch (id ex) {}
                dv_refreshSubviewsRecursively(childBorder, hooksActive);
            }
        }
    }
    dv_refreshLiveStatusBarWindows(hooksActive);
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidChangeScreenParametersNotification
                                                      object:NSApp];
}

static void dv_refreshLiveWindows(BOOL hooksActive) {
    if (!dv_isOnMainQueue()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            dv_refreshLiveWindowsOnMainQueue(hooksActive);
        });
        return;
    }
    dv_refreshLiveWindowsOnMainQueue(hooksActive);
}

#pragma mark - Fault-Tolerant Execution Guard & Hot-Reload Listener

static sigjmp_buf s_core_jmp_buf;
static _Atomic int s_core_guard_active = 0;
static _Atomic(uintptr_t) s_core_guard_thread = 0;
static struct sigaction s_old_segv, s_old_bus, s_old_ill, s_old_trap, s_old_abrt;
static os_unfair_lock s_fault_guard_lock = OS_UNFAIR_LOCK_INIT;

static struct sigaction *dv_savedSigActionForSignal(int sig) {
    switch (sig) {
        case SIGSEGV: return &s_old_segv;
        case SIGBUS:  return &s_old_bus;
        case SIGILL:  return &s_old_ill;
        case SIGTRAP: return &s_old_trap;
        case SIGABRT: return &s_old_abrt;
        default:      return NULL;
    }
}

static void dv_coreSignalHandler(int sig, siginfo_t *info, void *uap) {
    uintptr_t selfTid = (uintptr_t)pthread_self();
    if (atomic_load_explicit(&s_core_guard_active, memory_order_acquire) &&
        atomic_load_explicit(&s_core_guard_thread, memory_order_acquire) == selfTid) {
        atomic_store_explicit(&s_core_guard_active, 0, memory_order_release);
        siglongjmp(s_core_jmp_buf, sig);
    }

    // Never return silently on an unhandled synchronous fault (that livelocks at 100% CPU).
    // Chain to the previously installed handler or restore SIG_DFL and re-raise.
    struct sigaction *old = dv_savedSigActionForSignal(sig);
    if (old) {
        if ((old->sa_flags & SA_SIGINFO) && old->sa_sigaction) {
            old->sa_sigaction(sig, info, uap);
            return;
        }
        if (old->sa_handler != SIG_DFL && old->sa_handler != SIG_IGN && old->sa_handler != NULL) {
            old->sa_handler(sig);
            return;
        }
        if (old->sa_handler == SIG_IGN && sig != SIGSEGV && sig != SIGBUS && sig != SIGILL && sig != SIGTRAP) {
            return;
        }
        sigaction(sig, old, NULL);
    } else {
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        sigaction(sig, &dfl, NULL);
    }
    raise(sig);
}

static BOOL dv_runFaultTolerant(void (^block)(void)) {
    // Pre-compute C bypass paths BEFORE installing signal handlers so signal recovery
    // can write the bypass marker using strictly async-signal-safe syscalls.
    char bypassDirBuf[PATH_MAX];
    char bypassPathBuf[PATH_MAX];
    bypassDirBuf[0] = '\0';
    bypassPathBuf[0] = '\0';
    NSString *bypassDirStr = DEVITRIFY_BYPASS_DIR;
    NSString *bypassPathStr = dv_processBypassMarkerPath();
    if (bypassDirStr.length > 0 && bypassDirStr.UTF8String) {
        strlcpy(bypassDirBuf, bypassDirStr.UTF8String, sizeof(bypassDirBuf));
    }
    if (bypassPathStr.length > 0 && bypassPathStr.UTF8String) {
        strlcpy(bypassPathBuf, bypassPathStr.UTF8String, sizeof(bypassPathBuf));
    }

    os_unfair_lock_lock(&s_fault_guard_lock);

    struct sigaction sa_new;
    memset(&sa_new, 0, sizeof(sa_new));
    sa_new.sa_sigaction = dv_coreSignalHandler;
    sigemptyset(&sa_new.sa_mask);
    sa_new.sa_flags = SA_SIGINFO;

    sigaction(SIGSEGV, &sa_new, &s_old_segv);
    sigaction(SIGBUS,  &sa_new, &s_old_bus);
    sigaction(SIGILL,  &sa_new, &s_old_ill);
    sigaction(SIGTRAP, &sa_new, &s_old_trap);
    sigaction(SIGABRT, &sa_new, &s_old_abrt);

    BOOL ok = YES;
    int caught_sig = 0;
    BOOL caught_exception = NO;

    atomic_store_explicit(&s_core_guard_thread, (uintptr_t)pthread_self(), memory_order_release);
    atomic_store_explicit(&s_core_guard_active, 1, memory_order_release);

    caught_sig = sigsetjmp(s_core_jmp_buf, 1);
    if (caught_sig == 0) {
        @try {
            block();
        } @catch (id ex) {
            ok = NO;
            caught_exception = YES;
        }
    } else {
        ok = NO;
    }

    // Restore original handlers IMMEDIATELY before any recovery work.
    atomic_store_explicit(&s_core_guard_active, 0, memory_order_release);
    atomic_store_explicit(&s_core_guard_thread, 0, memory_order_release);

    sigaction(SIGSEGV, &s_old_segv, NULL);
    sigaction(SIGBUS,  &s_old_bus,  NULL);
    sigaction(SIGILL,  &s_old_ill,  NULL);
    sigaction(SIGTRAP, &s_old_trap, NULL);
    sigaction(SIGABRT, &s_old_abrt, NULL);

    os_unfair_lock_unlock(&s_fault_guard_lock);

    if (!ok) {
        if (caught_sig != 0) {
            dv_writeBypassMarkerAsyncSafe(bypassDirBuf, bypassPathBuf, caught_sig);
        } else if (caught_exception) {
            dv_markProcessBypassedOnDisk(0);
        }
        dv_setLoaderSystemDisabled(YES);
        dv_restoreAllSwizzlesAndPatches();
    }
    return ok;
}

static void dv_runInitOnMainThread(void);

__attribute__((visibility("default")))
void DevitrifyCoreReapply(void) {
    if (!dv_isOnMainQueue()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            dv_runInitOnMainThread();
        });
        return;
    }
    dv_runInitOnMainThread();
}

static BOOL dv_isValidatedReloadDylibPath(const char *cpath, char *outCanonical, size_t outCap) {
    if (!cpath || !cpath[0]) return NO;
    struct stat lst;
    // Reject symlinks, non-regular files, empty files, and world-writable binaries.
    if (lstat(cpath, &lst) != 0 || !S_ISREG(lst.st_mode) || lst.st_size <= 0 || (lst.st_mode & S_IWOTH) != 0) {
        return NO;
    }
    NSString *baseStr = DEVITRIFY_INSTALL_DIR;
    const char *baseCStr = baseStr.UTF8String;
    if (!baseCStr || !baseCStr[0]) return NO;

    char baseReal[PATH_MAX];
    char targetReal[PATH_MAX];
    if (!realpath(baseCStr, baseReal) || !realpath(cpath, targetReal)) {
        return NO;
    }
    size_t baseLen = strlen(baseReal);
    if (baseLen == 0 || strncmp(targetReal, baseReal, baseLen) != 0 || targetReal[baseLen] != '/') {
        return NO;
    }
    if (outCanonical && outCap > 0) {
        if (strlcpy(outCanonical, targetReal, outCap) >= outCap) {
            return NO;
        }
    }
    return YES;
}

static void dv_performHotReload(void) {
    NSString *currentPath = [NSString stringWithContentsOfFile:DEVITRIFY_CURRENT_PATH
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
    if (currentPath) {
        currentPath = [currentPath stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (!currentPath || currentPath.length == 0) {
        currentPath = DEVITRIFY_CORE_PATH;
    }
    const char *cpath = currentPath.UTF8String;
    char canonicalPath[PATH_MAX];
    if (!dv_isValidatedReloadDylibPath(cpath, canonicalPath, sizeof(canonicalPath))) {
        return;
    }
    // Never wrap dlopen() in sigsetjmp/siglongjmp: jumping out across dlopen()
    // skips dyld's RuntimeLocks release and deadlocks dyld's ulock permanently.
#ifdef DEVITRIFY_TESTING
    if (s_dv_test_reload_dlopen) {
        s_dv_test_reload_dlopen(canonicalPath, RTLD_NOW | RTLD_LOCAL);
        return;
    }
#endif
    void *existing = dlopen(canonicalPath, RTLD_LAZY | RTLD_NOLOAD);
    if (existing) {
        void (*reapply)(void) = dlsym(existing, "DevitrifyCoreReapply");
        if (reapply) {
            reapply();
        } else {
            dv_runInitOnMainThread();
        }
        return;
    }
    dlopen(canonicalPath, RTLD_NOW | RTLD_LOCAL);
}

#pragma mark - macOS 26 Icon Jail Neutralization

static BOOL swizzled_iconStack_returnNo(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static IMP s_orig_cgimage_with_data = NULL;
static CGImageRef swizzled_CGImageWithData_iconIndexInfo(id self, SEL _cmd, NSData *data, void *iconIndexInfo) {
    if (!dv_hooksDisabled() && [data isKindOfClass:[NSData class]] && data.length >= 8) {
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        // If data is modern compressed image format (PNG, JPEG 2000 JP2 box/codestream, JPEG),
        // decode via ImageIO rather than letting legacy QuickDraw table treat compressed bytes as raw pixels.
        BOOL isPNG = (bytes[0] == 0x89 && bytes[1] == 'P' && bytes[2] == 'N' && bytes[3] == 'G');
        BOOL isJP2 = (bytes[0] == 0x00 && bytes[1] == 0x00 && bytes[2] == 0x00 && bytes[3] == 0x0c &&
                      bytes[4] == 'j'  && bytes[5] == 'P'  && bytes[6] == ' '  && bytes[7] == ' ');
        BOOL isJ2K = (bytes[0] == 0xff && bytes[1] == 0x4f);
        BOOL isJPG = (bytes[0] == 0xff && bytes[1] == 0xd8);
        if (isPNG || isJP2 || isJ2K || isJPG) {
            CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
            if (src) {
                CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
                CFRelease(src);
                if (img) return (CGImageRef)CFAutorelease(img);
            }
        }
    }
    IMP orig = __atomic_load_n(&s_orig_cgimage_with_data, __ATOMIC_ACQUIRE);
    if (orig) {
        return ((CGImageRef(*)(id, SEL, NSData *, void *))orig)(self, _cmd, data, iconIndexInfo);
    }
    return NULL;
}

static __thread int s_in_composite_image_wrap = 0;
static IMP s_orig_composite_imageForSize_scale = NULL;
static id swizzled_composite_imageForSize_scale(id self, SEL _cmd, CGSize size, CGFloat scale) {
    if (!dv_hooksDisabled() && !s_in_composite_image_wrap) {
        SEL wrapSel = sel_registerName("wrappedResource");
        if ([self respondsToSelector:wrapSel]) {
            id wrapped = ((id(*)(id, SEL))objc_msgSend)(self, wrapSel);
            if (wrapped && wrapped != self && [wrapped respondsToSelector:_cmd]) {
                s_in_composite_image_wrap = 1;
                id result = nil;
                @try {
                    result = ((id(*)(id, SEL, CGSize, CGFloat))objc_msgSend)(wrapped, _cmd, size, scale);
                } @finally {
                    s_in_composite_image_wrap = 0;
                }
                return result;
            }
        }
    }
    IMP orig = __atomic_load_n(&s_orig_composite_imageForSize_scale, __ATOMIC_ACQUIRE);
    if (orig) {
        return ((id(*)(id, SEL, CGSize, CGFloat))orig)(self, _cmd, size, scale);
    }
    return nil;
}

@interface NSObject (DVIconPrivate)
- (BOOL)forceClearBackground;
- (void)setForceClearBackground:(BOOL)force;
- (id)_lookupForSize:(CGSize)size scale:(double)scale;
- (CGImageRef)image;
- (id)initWithCGImage:(CGImageRef)cg scale:(double)scale;
- (NSInteger)appearanceVariant;
- (void)setAppearanceVariant:(NSInteger)av;
- (NSUInteger)background;
- (void)setBackground:(NSUInteger)bg;
- (BOOL)placeholder;
- (void)prepareImagesForImageDescriptors:(NSArray *)descs;
- (id)imageLayer;
@end

static const void *kDVStackRefKey        = &kDVStackRefKey;
static const void *kDVDescRefKey         = &kDVDescRefKey;
static const void *kDVForceKeepKey       = &kDVForceKeepKey;
static const void *kDVTargetCropInfoKey  = &kDVTargetCropInfoKey;
static const void *kDVStackDecisionKey   = &kDVStackDecisionKey;

static inline BOOL dv_safePixelDimension(double value, size_t minVal, size_t maxVal, size_t *outVal) {
    if (!isfinite(value)) return NO;
    double rounded = rint(value);
    if (rounded < (double)minVal || rounded > (double)maxVal) return NO;
    if (outVal) *outVal = (size_t)rounded;
    return YES;
}

// Evaluates whether a layered icon rendered without its background plate (0x888ULL)
// is a complete, centered standalone object (Type A -> strip squircle background & scale up to standard icon size)
// vs. surface markings/cutouts/edge-anchored layers that require their flat background plate (Type B -> 0x889ULL).
static BOOL dv_shouldStripLayeredIconCGImage(CGImageRef cg, double *outScale, double *outCx, double *outCy) {
    if (outScale) *outScale = 1.0;
    if (outCx)    *outCx    = 0.5;
    if (outCy)    *outCy    = 0.5;
    if (!cg) return NO;
    const int w = 128, h = 128;
    uint8_t *buf = (uint8_t *)calloc((size_t)(w * h * 4), 1);
    if (!buf) return NO;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) {
        free(buf);
        return NO;
    }
    CGContextRef ctx = CGBitmapContextCreate(buf, (size_t)w, (size_t)h, 8, (size_t)(w * 4), cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(buf);
        return NO;
    }
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);

    long vis = 0, white = 0, dark = 0, colored = 0;
    double sumX = 0, sumY = 0;
    int minX = w, maxX = -1, minY = h, maxY = -1;
    int minX128 = w, maxX128 = -1, minY128 = h, maxY128 = -1;

    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            const uint8_t *p = buf + (y * w + x) * 4;
            uint8_t a = p[3];
            if (a < 25) continue;
            vis++;
            sumX += x;
            sumY += y;
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
            if (y < minY) minY = y;
            if (y > maxY) maxY = y;
            if (a >= 128) {
                if (x < minX128) minX128 = x;
                if (x > maxX128) maxX128 = x;
                if (y < minY128) minY128 = y;
                if (y > maxY128) maxY128 = y;
            }

            int r = (p[0] * 255) / a;
            int g = (p[1] * 255) / a;
            int b = (p[2] * 255) / a;
            int maxC = MAX(r, MAX(g, b));
            int minC = MIN(r, MIN(g, b));
            int sat = maxC - minC;
            if (sat > 35 && maxC > 50) {
                colored++;
            } else if (minC > 200) {
                white++;
            } else if (maxC < 75) {
                dark++;
            }
        }
    }
    free(buf);
    if (vis <= 0) return NO;

    double cov = (100.0 * vis) / (double)(w * h);
    double wht = (100.0 * white) / (double)vis;
    double drk = (100.0 * dark) / (double)vis;
    double col = (100.0 * colored) / (double)vis;
    double cx  = (sumX / vis) / (double)w;
    double cy  = (sumY / vis) / (double)h;
    double bw  = (maxX - minX + 1) / (double)w;
    double bh  = (maxY - minY + 1) / (double)h;

    if (cov < 15.0) return NO;
    if (wht > 80.0 && col < 15.0) return NO;
    if (col < 7.0 && (drk > 50.0 || wht < 3.0)) return NO;
    if (fabs(cx - 0.50) > 0.055 || fabs(cy - 0.50) > 0.055) return NO;
    if ((bw >= 0.76 || bh >= 0.76) && cov < 58.0) return NO;

    double bw128 = (maxX128 >= minX128) ? ((maxX128 - minX128 + 1) / (double)w) : bw;
    double bh128 = (maxY128 >= minY128) ? ((maxY128 - minY128 + 1) / (double)h) : bh;
    double maxDim = MAX(bw128, bh128);
    double cx128 = (maxX128 >= minX128) ? (((minX128 + maxX128 + 1) * 0.5) / (double)w) : 0.5;
    double cy128 = (maxY128 >= minY128) ? (((minY128 + maxY128 + 1) * 0.5) / (double)h) : 0.5;

    // Standard macOS squircle icons occupy ~0.8125 of the canvas, whereas foreground-only glyphs
    // inside layered icons were shrunk to ~0.55-0.65 to fit inside the Liquid Glass squircle jail.
    // Scale Type A icons up so their foreground visual bounding box reaches ~0.828 of the canvas.
    double scale = (maxDim > 0.25 && maxDim < 0.80) ? (0.828 / maxDim) : 1.0;
    if (scale > 1.42) scale = 1.42;
    if (scale < 1.0)  scale = 1.0;

    if (outScale) *outScale = scale;
    if (outCx)    *outCx    = cx128;
    if (outCy)    *outCy    = cy128;
    return YES;
}

static CGImageRef dv_cropScaledTypeACGImage(CGImageRef cgScaled, size_t targetW, size_t targetH, double cx, double cy) {
    if (!cgScaled || targetW < 8 || targetH < 8) return cgScaled;
    size_t scaledW = CGImageGetWidth(cgScaled);
    size_t scaledH = CGImageGetHeight(cgScaled);
    if (scaledW < targetW || scaledH < targetH || (scaledW == targetW && scaledH == targetH)) return cgScaled;

    double safeCx = isfinite(cx) ? cx : 0.5;
    double safeCy = isfinite(cy) ? cy : 0.5;
    long cropX = lrint(safeCx * (double)scaledW - (double)targetW * 0.5);
    long cropY = lrint(safeCy * (double)scaledH - (double)targetH * 0.5);
    if (cropX < 0) cropX = 0;
    if (cropY < 0) cropY = 0;
    if ((size_t)cropX + targetW > scaledW) cropX = (long)(scaledW - targetW);
    if ((size_t)cropY + targetH > scaledH) cropY = (long)(scaledH - targetH);

    CGImageRef out = CGImageCreateWithImageInRect(cgScaled, CGRectMake((CGFloat)cropX, (CGFloat)cropY, (CGFloat)targetW, (CGFloat)targetH));
    if (!out) return cgScaled;
    return (CGImageRef)CFAutorelease(out);
}

static BOOL dv_cgImageHasTransparentCorners(CGImageRef cg) {
    if (!cg) return NO;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w < 8 || h < 8) return NO;
    uint8_t px[16] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return NO;
    CGContextRef ctx = CGBitmapContextCreate(px, 2, 2, 8, 8, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NO;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    const CGRect srcCorners[4] = {
        CGRectMake(0, 0, 1, 1),
        CGRectMake((CGFloat)(w - 1), 0, 1, 1),
        CGRectMake(0, (CGFloat)(h - 1), 1, 1),
        CGRectMake((CGFloat)(w - 1), (CGFloat)(h - 1), 1, 1),
    };
    const CGRect dstCorners[4] = {
        CGRectMake(0, 1, 1, 1), // px[0..3]
        CGRectMake(1, 1, 1, 1), // px[4..7]
        CGRectMake(0, 0, 1, 1), // px[8..11]
        CGRectMake(1, 0, 1, 1), // px[12..15]
    };
    for (int i = 0; i < 4; i++) {
        CGImageRef corner = CGImageCreateWithImageInRect(cg, srcCorners[i]);
        if (!corner) {
            CGContextRelease(ctx);
            return NO;
        }
        CGContextDrawImage(ctx, dstCorners[i], corner);
        CGImageRelease(corner);
    }
    CGContextRelease(ctx);
    return px[3] < 10 && px[7] < 10 && px[11] < 10 && px[15] < 10;
}

static IMP s_orig_multisized_imageForSize_scale = NULL;
static id swizzled_multisized_imageForSize_scale(id self, SEL _cmd, CGSize size, double scale) {
    if (!dv_hooksDisabled()) {
        SEL lookupSel = sel_registerName("_lookupForSize:scale:");
        if ([self respondsToSelector:lookupSel]) {
            id namedImg = ((id (*)(id, SEL, CGSize, double))objc_msgSend)(self, lookupSel, size, scale);
            if (namedImg && [namedImg respondsToSelector:@selector(image)]) {
                CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(namedImg, @selector(image));
                // Pre-shaped macOS icons in Assets.car (transparent corners, e.g. GarageBand, iMovie, Keynote)
                // should be returned directly without synthetic CUIMutableNamedIconLayerStack wrapping.
                // Unmasked square iOS icons in Assets.car (opaque corners, e.g. GlobalTrader, Bybit, 东方财富)
                // fall through to CUIMutableNamedIconLayerStack with 0x889ULL for native squircle masking.
                if (cg && dv_cgImageHasTransparentCorners(cg)) {
#ifdef DEVITRIFY_TESTING
                    Class clsIFImage = s_dv_test_ifimage_class ?: objc_getClass("IFImage");
#else
                    Class clsIFImage = objc_getClass("IFImage");
#endif
                    if (clsIFImage) {
                        size_t targetW = 0, targetH = 0;
                        BOOL validDims = dv_safePixelDimension(size.width * scale, 1, 4096, &targetW) &&
                                         dv_safePixelDimension(size.height * scale, 1, 4096, &targetH);
                        if (validDims && (CGImageGetWidth(cg) != targetW || CGImageGetHeight(cg) != targetH)) {
                            CGColorSpaceRef cs = CGImageGetColorSpace(cg);
                            CGColorSpaceRef fallbackCS = NULL;
                            if (!cs || CGColorSpaceGetModel(cs) != kCGColorSpaceModelRGB || !CGColorSpaceSupportsOutput(cs)) {
                                fallbackCS = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
                                cs = fallbackCS;
                            }
                            CGContextRef ctx = cs ? CGBitmapContextCreate(NULL, targetW, targetH, 8, targetW * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast) : NULL;
                            if (!ctx && !fallbackCS) {
                                fallbackCS = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
                                if (fallbackCS) {
                                    ctx = CGBitmapContextCreate(NULL, targetW, targetH, 8, targetW * 4, fallbackCS, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
                                }
                            }
                            if (fallbackCS) CGColorSpaceRelease(fallbackCS);
                            if (ctx) {
                                CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                                CGContextDrawImage(ctx, CGRectMake(0, 0, targetW, targetH), cg);
                                CGImageRef scaled = CGBitmapContextCreateImage(ctx);
                                CGContextRelease(ctx);
                                if (scaled) {
                                    id img = [[clsIFImage alloc] initWithCGImage:scaled scale:scale];
                                    CGImageRelease(scaled);
                                    return img;
                                }
                            }
                        }
                        return [[clsIFImage alloc] initWithCGImage:cg scale:scale];
                    }
                }
            }
        }
    }
    IMP orig = __atomic_load_n(&s_orig_multisized_imageForSize_scale, __ATOMIC_ACQUIRE);
    if (orig) {
        return ((id (*)(id, SEL, CGSize, double))orig)(self, _cmd, size, scale);
    }
    return nil;
}

static id dv_copyDescriptorIfPossible(id desc, BOOL *outCopied) {
    if (outCopied) *outCopied = NO;
    if (!desc) return nil;
    if ([desc conformsToProtocol:@protocol(NSCopying)] || [desc respondsToSelector:@selector(copyWithZone:)]) {
        @try {
            id copyObj = [desc copy];
            if (copyObj) {
                if (outCopied) *outCopied = YES;
                return copyObj;
            }
        } @catch (id ex) {}
    }
    return desc;
}

static Class s_clsMutableLayerStack = Nil;
static IMP s_orig_finalizedIconWithDescriptor = NULL;
static id swizzled_finalizedIconWithDescriptor(id self, SEL _cmd, id desc, NSError **error) {
    IMP orig = __atomic_load_n(&s_orig_finalizedIconWithDescriptor, __ATOMIC_ACQUIRE);
    if (dv_hooksDisabled() || !orig) {
        return orig ? ((id(*)(id, SEL, id, NSError **))orig)(self, _cmd, desc, error) : nil;
    }
    if (!s_clsMutableLayerStack) {
        s_clsMutableLayerStack = objc_getClass("CUIMutableNamedIconLayerStack");
    }
    BOOL isSyntheticMutable = (s_clsMutableLayerStack && [self isKindOfClass:s_clsMutableLayerStack]);
    NSDictionary *decision = objc_getAssociatedObject(self, kDVStackDecisionKey);
    BOOL hasDecision = [decision isKindOfClass:[NSDictionary class]];
    BOOL shouldClear = YES;
    if (isSyntheticMutable) {
        shouldClear = NO;
    } else if (hasDecision) {
        shouldClear = [decision[@"strip"] boolValue];
    }

    BOOL copiedDesc = NO;
    id workDesc = dv_copyDescriptorIfPossible(desc, &copiedDesc);
    BOOL hasForceClearGetter = (!copiedDesc && workDesc && [workDesc respondsToSelector:@selector(forceClearBackground)]);
    BOOL hasForceClearSetter = (workDesc && [workDesc respondsToSelector:@selector(setForceClearBackground:)]);
    BOOL origForceClear = hasForceClearGetter ? [workDesc forceClearBackground] : NO;

    // When this layer stack is a known Type A icon with scale > 1.01, finalize directly at the
    // scaled native resolution so CoreUI/IconRendering rasterizes the 1024px/SVG layers once
    // at full target detail, avoiding any post-rasterization bitmap upscaling.
    if (shouldClear && hasDecision && workDesc &&
        [workDesc respondsToSelector:@selector(size)] &&
        [workDesc respondsToSelector:@selector(setSize:)] &&
        [workDesc respondsToSelector:@selector(scale)]) {
        double scale = [decision[@"scale"] doubleValue];
        if (isfinite(scale) && scale > 1.01) {
            CGSize origSize = ((CGSize (*)(id, SEL))objc_msgSend)(workDesc, @selector(size));
            NSInteger descScale = ((NSInteger (*)(id, SEL))objc_msgSend)(workDesc, @selector(scale));
            if (descScale < 1) descScale = 1;
            size_t targetW = 0, targetH = 0, scaledW = 0, scaledH = 0;
            if (dv_safePixelDimension(origSize.width * (double)descScale, 8, 4096, &targetW) &&
                dv_safePixelDimension(origSize.height * (double)descScale, 8, 4096, &targetH) &&
                dv_safePixelDimension((double)targetW * scale, 8, 8192, &scaledW) &&
                dv_safePixelDimension((double)targetH * scale, 8, 8192, &scaledH)) {
                CGSize scaledPtSize = CGSizeMake((double)scaledW / (double)descScale,
                                                 (double)scaledH / (double)descScale);
                id fin = nil;
                @try {
                    if (hasForceClearSetter) [workDesc setForceClearBackground:YES];
                    ((void (*)(id, SEL, CGSize))objc_msgSend)(workDesc, @selector(setSize:), scaledPtSize);
                    fin = ((id(*)(id, SEL, id, NSError **))orig)(self, _cmd, workDesc, error);
                } @finally {
                    if (!copiedDesc) {
                        ((void (*)(id, SEL, CGSize))objc_msgSend)(workDesc, @selector(setSize:), origSize);
                        if (hasForceClearGetter && hasForceClearSetter) {
                            [workDesc setForceClearBackground:origForceClear];
                        }
                    }
                }
                if (fin) {
                    NSDictionary *cropInfo = @{
                        @"w": @(targetW),
                        @"h": @(targetH),
                        @"cx": decision[@"cx"] ?: @(0.5),
                        @"cy": decision[@"cy"] ?: @(0.5),
                    };
                    objc_setAssociatedObject(fin, kDVTargetCropInfoKey, cropInfo, OBJC_ASSOCIATION_RETAIN);
                }
                return fin;
            }
        }
    }

    id fin = nil;
    @try {
        if (hasForceClearSetter) [workDesc setForceClearBackground:shouldClear];
        fin = ((id(*)(id, SEL, id, NSError **))orig)(self, _cmd, workDesc, error);
    } @finally {
        if (!copiedDesc && hasForceClearGetter && hasForceClearSetter) {
            [workDesc setForceClearBackground:origForceClear];
        }
    }
    if (fin) {
        if (!shouldClear) {
            objc_setAssociatedObject(fin, kDVForceKeepKey, @YES, OBJC_ASSOCIATION_RETAIN);
        } else {
            objc_setAssociatedObject(fin, kDVStackRefKey, self, OBJC_ASSOCIATION_RETAIN);
            objc_setAssociatedObject(fin, kDVDescRefKey, workDesc, OBJC_ASSOCIATION_RETAIN);
        }
    }
    return fin;
}

static os_unfair_lock s_icr_cfg_lock = OS_UNFAIR_LOCK_INIT;
static Class s_icrGlobalConfigClass = Nil;
static ptrdiff_t s_icrGlobalConfigOffset = -1;
static IMP s_orig_renderedSystemGlassIcon = NULL;
static IMP s_orig_renderedIcon = NULL;

static ptrdiff_t dv_icrGlobalConfigOffsetForClass(Class cfgCls) {
    if (!cfgCls) return 0;
    os_unfair_lock_lock(&s_icr_cfg_lock);
    if (s_icrGlobalConfigClass == cfgCls && s_icrGlobalConfigOffset >= 0) {
        ptrdiff_t off = s_icrGlobalConfigOffset;
        os_unfair_lock_unlock(&s_icr_cfg_lock);
        return off;
    }
    Ivar ivar = class_getInstanceVariable(cfgCls, "globalConfiguration");
    ptrdiff_t off = ivar ? ivar_getOffset(ivar) : 0;
    if (!s_icrGlobalConfigClass) {
        s_icrGlobalConfigClass = cfgCls;
        s_icrGlobalConfigOffset = off;
    }
    os_unfair_lock_unlock(&s_icr_cfg_lock);
    return off;
}

static inline CGImageRef dv_invokeSysGlassWithSteps(id fin, SEL sysGlassSel, IMP sysGlassImp, id cfg, uint64_t steps) {
    if (!cfg) {
        return ((CGImageRef(*)(id, SEL, id))sysGlassImp)(fin, sysGlassSel, cfg);
    }
    ptrdiff_t offset = dv_icrGlobalConfigOffsetForClass(object_getClass(cfg));
    CGImageRef cg = NULL;
    // Serialize in-place pass-bitmask swaps per cfg instance and always restore in @finally.
    @synchronized(cfg) {
        uint64_t *stepsPtr = NULL;
        uint64_t oldSteps = 0;
        if (offset > 0) {
            uint8_t *base = (uint8_t *)(__bridge void *)cfg + offset;
            // Offset +0x28 in IconRendering.GlobalConfiguration is the 64-bit pass bitmask (default 0xfff):
            //   0x888ULL = glyphContents (0x008) | glyphShadow (0x080) | maskToIconShape (0x800) [Type A: no background]
            //   0x889ULL = chicletFill (0x001) | glyphContents (0x008) | glyphShadow (0x080) | maskToIconShape (0x800) [Type B: flat background, no glass rim/bevel]
            stepsPtr = (uint64_t *)(base + 0x28);
            oldSteps = *stepsPtr;
            *stepsPtr = steps;
        }
        @try {
            cg = ((CGImageRef(*)(id, SEL, id))sysGlassImp)(fin, sysGlassSel, cfg);
        } @finally {
            if (stepsPtr) {
                *stepsPtr = oldSteps;
            }
        }
    }
    return cg;
}

static CGImageRef dv_renderFinalizedIconAtNativeScale(id stack, id desc, SEL sysGlassSel, IMP sysGlassImp, id cfg,
                                                      CGImageRef fallbackCG, double scale, double cx, double cy) {
    IMP origFin = __atomic_load_n(&s_orig_finalizedIconWithDescriptor, __ATOMIC_ACQUIRE);
    if (!stack || !desc || !origFin || !fallbackCG || !isfinite(scale) || scale <= 1.01) {
        return fallbackCG;
    }
    if (![desc respondsToSelector:@selector(size)] ||
        ![desc respondsToSelector:@selector(setSize:)] ||
        ![desc respondsToSelector:@selector(scale)]) {
        return fallbackCG;
    }
    size_t targetW = CGImageGetWidth(fallbackCG);
    size_t targetH = CGImageGetHeight(fallbackCG);
    if (targetW < 8 || targetH < 8) return fallbackCG;

    BOOL copiedDesc = NO;
    id workDesc = dv_copyDescriptorIfPossible(desc, &copiedDesc);
    CGSize origSize = ((CGSize (*)(id, SEL))objc_msgSend)(workDesc, @selector(size));
    NSInteger descScale = ((NSInteger (*)(id, SEL))objc_msgSend)(workDesc, @selector(scale));
    if (descScale < 1) descScale = 1;

    size_t scaledW = 0, scaledH = 0;
    if (!dv_safePixelDimension((double)targetW * scale, 8, 8192, &scaledW) ||
        !dv_safePixelDimension((double)targetH * scale, 8, 8192, &scaledH)) {
        return fallbackCG;
    }
    CGSize scaledPtSize = CGSizeMake((double)scaledW / (double)descScale,
                                     (double)scaledH / (double)descScale);

    BOOL hasForceClearGetter = (!copiedDesc && [workDesc respondsToSelector:@selector(forceClearBackground)]);
    BOOL hasForceClearSetter = [workDesc respondsToSelector:@selector(setForceClearBackground:)];
    BOOL origForceClear = hasForceClearGetter ? [workDesc forceClearBackground] : NO;

    id finScaled = nil;
    @try {
        if (hasForceClearSetter) [workDesc setForceClearBackground:YES];
        ((void (*)(id, SEL, CGSize))objc_msgSend)(workDesc, @selector(setSize:), scaledPtSize);
        finScaled = ((id(*)(id, SEL, id, NSError **))origFin)(
            stack, sel_registerName("finalizedIconWithDescriptor:error:"), workDesc, NULL);
    } @finally {
        if (!copiedDesc) {
            ((void (*)(id, SEL, CGSize))objc_msgSend)(workDesc, @selector(setSize:), origSize);
            if (hasForceClearGetter && hasForceClearSetter) {
                [workDesc setForceClearBackground:origForceClear];
            }
        }
    }
    if (!finScaled) {
        return fallbackCG;
    }
    CGImageRef cgScaled = dv_invokeSysGlassWithSteps(finScaled, sysGlassSel, sysGlassImp, cfg, 0x888ULL);
    if (!cgScaled) {
        return fallbackCG;
    }
    return dv_cropScaledTypeACGImage(cgScaled, targetW, targetH, cx, cy);
}

static CGImageRef dv_renderFinalizedIconKeepBackground(id stack, id desc, SEL sysGlassSel, IMP sysGlassImp, id cfg, CGImageRef fallbackCG) {
    IMP origFin = __atomic_load_n(&s_orig_finalizedIconWithDescriptor, __ATOMIC_ACQUIRE);
    if (!stack || !desc || !origFin) return fallbackCG;

    BOOL copiedDesc = NO;
    id workDesc = dv_copyDescriptorIfPossible(desc, &copiedDesc);
    BOOL hasForceClearGetter = (!copiedDesc && [workDesc respondsToSelector:@selector(forceClearBackground)]);
    BOOL hasForceClearSetter = [workDesc respondsToSelector:@selector(setForceClearBackground:)];
    BOOL origForceClear = hasForceClearGetter ? [workDesc forceClearBackground] : NO;

    id finKeep = nil;
    @try {
        if (hasForceClearSetter) [workDesc setForceClearBackground:NO];
        finKeep = ((id(*)(id, SEL, id, NSError **))origFin)(
            stack, sel_registerName("finalizedIconWithDescriptor:error:"), workDesc, NULL);
    } @finally {
        if (!copiedDesc && hasForceClearGetter && hasForceClearSetter) {
            [workDesc setForceClearBackground:origForceClear];
        }
    }
    if (!finKeep) {
        return fallbackCG;
    }
    CGImageRef kept = dv_invokeSysGlassWithSteps(finKeep, sysGlassSel, sysGlassImp, cfg, 0x889ULL);
    return kept ?: fallbackCG;
}

static CGImageRef dv_renderFinalizedIcon(id fin, SEL fallbackSel, IMP fallbackImp, id cfg) {
    IMP origSysGlass = __atomic_load_n(&s_orig_renderedSystemGlassIcon, __ATOMIC_ACQUIRE);
    IMP sysGlassImp = origSysGlass ?: fallbackImp;
    SEL sysGlassSel = origSysGlass
        ? sel_registerName("renderedSystemGlassCompatibleIconWithConfiguration:")
        : fallbackSel;
    if (!sysGlassImp) return NULL;

    CGImageRef retainedResult = NULL;
    @autoreleasepool {
        BOOL forceKeep = [objc_getAssociatedObject(fin, kDVForceKeepKey) boolValue];
        if (forceKeep) {
            CGImageRef cg = dv_invokeSysGlassWithSteps(fin, sysGlassSel, sysGlassImp, cfg, 0x889ULL);
            retainedResult = cg ? CGImageRetain(cg) : NULL;
        } else {
            NSDictionary *cropInfo = objc_getAssociatedObject(fin, kDVTargetCropInfoKey);
            if ([cropInfo isKindOfClass:[NSDictionary class]]) {
                CGImageRef cgScaled = dv_invokeSysGlassWithSteps(fin, sysGlassSel, sysGlassImp, cfg, 0x888ULL);
                size_t targetW = 0, targetH = 0;
                double cx = [cropInfo[@"cx"] doubleValue];
                double cy = [cropInfo[@"cy"] doubleValue];
                CGImageRef out = cgScaled;
                if (dv_safePixelDimension([cropInfo[@"w"] doubleValue], 8, 4096, &targetW) &&
                    dv_safePixelDimension([cropInfo[@"h"] doubleValue], 8, 4096, &targetH)) {
                    out = dv_cropScaledTypeACGImage(cgScaled, targetW, targetH, cx, cy);
                }
                retainedResult = out ? CGImageRetain(out) : NULL;
            } else {
                CGImageRef cgClear = dv_invokeSysGlassWithSteps(fin, sysGlassSel, sysGlassImp, cfg, 0x888ULL);
                id stack = objc_getAssociatedObject(fin, kDVStackRefKey);
                id desc = objc_getAssociatedObject(fin, kDVDescRefKey);
                // Release temporary strong references once captured locally so fin doesn't retain heavy layer stacks.
                if (stack) objc_setAssociatedObject(fin, kDVStackRefKey, nil, OBJC_ASSOCIATION_RETAIN);
                if (desc)  objc_setAssociatedObject(fin, kDVDescRefKey, nil, OBJC_ASSOCIATION_RETAIN);

                CGImageRef finalCG = cgClear;
                if (stack) {
                    NSDictionary *cachedDecision = objc_getAssociatedObject(stack, kDVStackDecisionKey);
                    if ([cachedDecision isKindOfClass:[NSDictionary class]]) {
                        if ([cachedDecision[@"strip"] boolValue]) {
                            double scale = [cachedDecision[@"scale"] doubleValue];
                            double cx = [cachedDecision[@"cx"] doubleValue];
                            double cy = [cachedDecision[@"cy"] doubleValue];
                            finalCG = dv_renderFinalizedIconAtNativeScale(stack, desc, sysGlassSel, sysGlassImp, cfg, cgClear, scale, cx, cy);
                        } else {
                            // Type B icon finalized before decision was cached: re-finalize with 0x889ULL background plate.
                            objc_setAssociatedObject(fin, kDVForceKeepKey, @YES, OBJC_ASSOCIATION_RETAIN);
                            finalCG = dv_renderFinalizedIconKeepBackground(stack, desc, sysGlassSel, sysGlassImp, cfg, cgClear);
                        }
                    } else if (desc && __atomic_load_n(&s_orig_finalizedIconWithDescriptor, __ATOMIC_ACQUIRE)) {
                        // Always probe Type A classification on at least a 128x128 rasterization so small initial
                        // requests (e.g. 16x16@2x in Finder list view) do not introduce bounding-box quantization error.
                        CGImageRef cgProbe = cgClear;
                        if (cgClear && (CGImageGetWidth(cgClear) < 128 || CGImageGetHeight(cgClear) < 128) &&
                            [desc respondsToSelector:@selector(size)] &&
                            [desc respondsToSelector:@selector(setSize:)] &&
                            [desc respondsToSelector:@selector(scale)] &&
                            [desc respondsToSelector:@selector(setScale:)]) {
                            BOOL copiedProbeDesc = NO;
                            id probeDesc = dv_copyDescriptorIfPossible(desc, &copiedProbeDesc);
                            CGSize origSize = ((CGSize (*)(id, SEL))objc_msgSend)(probeDesc, @selector(size));
                            NSInteger origScale = ((NSInteger (*)(id, SEL))objc_msgSend)(probeDesc, @selector(scale));
                            BOOL hasFCGet = (!copiedProbeDesc && [probeDesc respondsToSelector:@selector(forceClearBackground)]);
                            BOOL hasFCSet = [probeDesc respondsToSelector:@selector(setForceClearBackground:)];
                            BOOL origFC = hasFCGet ? [probeDesc forceClearBackground] : NO;
                            id finProbe = nil;
                            @try {
                                if (hasFCSet) [probeDesc setForceClearBackground:YES];
                                ((void (*)(id, SEL, CGSize))objc_msgSend)(probeDesc, @selector(setSize:), CGSizeMake(64.0, 64.0));
                                ((void (*)(id, SEL, NSInteger))objc_msgSend)(probeDesc, @selector(setScale:), 2);
                                IMP origFin = __atomic_load_n(&s_orig_finalizedIconWithDescriptor, __ATOMIC_ACQUIRE);
                                finProbe = ((id(*)(id, SEL, id, NSError **))origFin)(
                                    stack, sel_registerName("finalizedIconWithDescriptor:error:"), probeDesc, NULL);
                            } @finally {
                                if (!copiedProbeDesc) {
                                    ((void (*)(id, SEL, CGSize))objc_msgSend)(probeDesc, @selector(setSize:), origSize);
                                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(probeDesc, @selector(setScale:), origScale);
                                    if (hasFCGet && hasFCSet) [probeDesc setForceClearBackground:origFC];
                                }
                            }
                            if (finProbe) {
                                CGImageRef renderedProbe = dv_invokeSysGlassWithSteps(finProbe, sysGlassSel, sysGlassImp, cfg, 0x888ULL);
                                if (renderedProbe) cgProbe = renderedProbe;
                            }
                        }

                        double scale = 1.0, cx = 0.5, cy = 0.5;
                        BOOL shouldStrip = dv_shouldStripLayeredIconCGImage(cgProbe, &scale, &cx, &cy);
                        // Atomically publish complete immutable decision bundle (no partial scale/cx/cy window).
                        NSDictionary *bundle = @{
                            @"strip": @(shouldStrip),
                            @"scale": @(scale),
                            @"cx": @(cx),
                            @"cy": @(cy),
                        };
                        objc_setAssociatedObject(stack, kDVStackDecisionKey, bundle, OBJC_ASSOCIATION_RETAIN);
                        if (shouldStrip) {
                            finalCG = dv_renderFinalizedIconAtNativeScale(stack, desc, sysGlassSel, sysGlassImp, cfg, cgClear, scale, cx, cy);
                        } else {
                            objc_setAssociatedObject(fin, kDVForceKeepKey, @YES, OBJC_ASSOCIATION_RETAIN);
                            finalCG = dv_renderFinalizedIconKeepBackground(stack, desc, sysGlassSel, sysGlassImp, cfg, cgClear);
                        }
                    }
                }
                retainedResult = finalCG ? CGImageRetain(finalCG) : NULL;
            }
        }
    }
    return retainedResult ? (CGImageRef)CFAutorelease(retainedResult) : NULL;
}

static CGImageRef swizzled_renderedSystemGlassIcon(id self, SEL _cmd, id cfg) {
    IMP orig = __atomic_load_n(&s_orig_renderedSystemGlassIcon, __ATOMIC_ACQUIRE);
    if (!dv_hooksDisabled()) {
        return dv_renderFinalizedIcon(self, _cmd, orig, cfg);
    }
    return orig ? ((CGImageRef(*)(id, SEL, id))orig)(self, _cmd, cfg) : NULL;
}

static CGImageRef swizzled_renderedIcon(id self, SEL _cmd, id cfg) {
    IMP orig = __atomic_load_n(&s_orig_renderedIcon, __ATOMIC_ACQUIRE);
    if (!dv_hooksDisabled()) {
        return dv_renderFinalizedIcon(self, _cmd, orig, cfg);
    }
    return orig ? ((CGImageRef(*)(id, SEL, id))orig)(self, _cmd, cfg) : NULL;
}

static IMP s_orig_isCenterPixelTransparent = NULL;
static BOOL swizzled_isCenterPixelTransparent(id self, SEL _cmd) {
    if (!dv_hooksDisabled()) {
        // When background fill is skipped, hollow icons (e.g. ChatGPT, Music, Calendar)
        // legitimately have alpha == 0 at their exact center pixel (w/2, h/2).
        return NO;
    }
    IMP orig = __atomic_load_n(&s_orig_isCenterPixelTransparent, __ATOMIC_ACQUIRE);
    return orig ? ((BOOL(*)(id, SEL))orig)(self, _cmd) : NO;
}

static void dv_normalizeISImageDescriptor(id desc) {
    if (!desc || dv_hooksDisabled()) return;
    // Preserve template descriptors (e.g., Finder sidebar icons): mutating appearance/variant/
    // background changes their IconServices digest and can disrupt template tinting/caching.
    SEL tmplSel = sel_registerName("templateVariant");
    if ([desc respondsToSelector:tmplSel] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(desc, tmplSel)) {
        return;
    }
    SEL appSel = sel_registerName("appearance");
    SEL setAppSel = sel_registerName("setAppearance:");
    if ([desc respondsToSelector:appSel] && [desc respondsToSelector:setAppSel]) {
        if (((NSInteger (*)(id, SEL))objc_msgSend)(desc, appSel) != 0) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(desc, setAppSel, 0);
        }
    }
    if ([desc respondsToSelector:@selector(appearanceVariant)] &&
        [desc respondsToSelector:@selector(setAppearanceVariant:)]) {
        if ([desc appearanceVariant] != 0) {
            [desc setAppearanceVariant:0];
        }
    }
    if ([desc respondsToSelector:@selector(background)] &&
        [desc respondsToSelector:@selector(setBackground:)]) {
        if ([desc background] != 0) {
            [desc setBackground:0];
        }
    }
}

static _Atomic uint64_t s_dv_reload_generation = 1;
static _Atomic uint64_t s_dv_last_healed_generation = 0;
static _Atomic uint64_t s_dv_saw_enoent_generation = 0;
static _Atomic uint64_t s_dv_last_enoent_heal_ns = 0;
static __thread int s_in_heal_icon_mgr = 0;

// Rate-limited, sandbox-safe IconServices cache refresh: NEVER re-invokes
// -[ISIconManager _init] on a live singleton (which corrupts _lock, leaks
// NSXPCConnection, and wipes observers) and NEVER relies on the no-op
// -[ISIconCache clear] (1-instruction ret on macOS 27.2). Instead calls
// lock-protected -[ISStoreIndex invalidate]. Never locks
// s_dv_last_healed_generation while store.index is missing/0-byte: throttles
// ENOENT retries to 100ms (zero usleep) and performs one final invalidation
// + generation lock once store.index lands on disk.
static void dv_healISIconManagerIfNeeded(BOOL force) {
    if (dv_hooksDisabled() || s_in_heal_icon_mgr) return;
    uint64_t gen = atomic_load_explicit(&s_dv_reload_generation, memory_order_acquire);
    if (atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire) == gen) {
        return;
    }
#ifdef DEVITRIFY_TESTING
    NSString *exe = s_dv_test_exe_path ?: (NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject);
#else
    NSString *exe = NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject;
#endif
    if (exe && ([exe hasSuffix:@"/iconservicesagent"] || [exe hasSuffix:@"/iconservicesd"])) {
        return;
    }
#ifdef DEVITRIFY_TESTING
    Class clsMgr = s_dv_test_icon_manager_class;
#else
    Class clsMgr = objc_getClass("ISIconManager");
#endif
    if (!clsMgr) return;
    SEL sharedSel = sel_registerName("sharedInstance");
    if (![clsMgr respondsToSelector:sharedSel]) return;

    s_in_heal_icon_mgr = 1;
    @try {
        id mgr = ((id (*)(id, SEL))objc_msgSend)(clsMgr, sharedSel);
        SEL cacheSel = sel_registerName("iconCache");
        id cache = (mgr && [mgr respondsToSelector:cacheSel])
            ? ((id (*)(id, SEL))objc_msgSend)(mgr, cacheSel)
            : nil;
        SEL storeIndexSel = sel_registerName("storeIndex");
        id storeIndex = (cache && [cache respondsToSelector:storeIndexSel])
            ? ((id (*)(id, SEL))objc_msgSend)(cache, storeIndexSel)
            : nil;
        SEL invalidateSel = sel_registerName("invalidate");
        if (storeIndex && [storeIndex respondsToSelector:invalidateSel]) {
            NSString *indexPath = nil;
            SEL indexURLSel = sel_registerName("indexFileURL");
            if ([storeIndex respondsToSelector:indexURLSel]) {
                NSURL *u = ((NSURL * (*)(id, SEL))objc_msgSend)(storeIndex, indexURLSel);
                if ([u isKindOfClass:[NSURL class]] && u.path.length > 0) {
                    indexPath = u.path;
                }
            }
            if (!indexPath.length) {
                SEL urlSel = sel_registerName("cacheURL");
                if ([cache respondsToSelector:urlSel]) {
                    NSURL *u = ((NSURL * (*)(id, SEL))objc_msgSend)(cache, urlSel);
                    if ([u isKindOfClass:[NSURL class]] && u.path.length > 0) {
                        indexPath = [u.path hasSuffix:@"/store.index"]
                            ? u.path
                            : [u.path stringByAppendingPathComponent:@"store.index"];
                    }
                }
            }

            BOOL indexMissing = NO;
            if (!indexPath.length) {
                indexMissing = YES;
            } else {
                struct stat st;
                if (stat(indexPath.UTF8String, &st) == 0) {
                    if (!S_ISREG(st.st_mode) || st.st_size <= 0) {
                        indexMissing = YES;
                    }
                } else {
                    int err = errno;
                    // Only treat ENOENT/ENOTDIR as missing; sandbox EACCES/EPERM is expected when XPC serves the cache.
                    if (err == ENOENT || err == ENOTDIR) {
                        indexMissing = YES;
                    }
                }
            }

            if (indexMissing) {
                uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                if (nowNs == 0ULL) nowNs = 1ULL;
                uint64_t sawGen = atomic_load_explicit(&s_dv_saw_enoent_generation, memory_order_acquire);
                uint64_t lastNs = atomic_load_explicit(&s_dv_last_enoent_heal_ns, memory_order_acquire);
                if (sawGen == gen && lastNs != 0ULL && nowNs >= lastNs && (nowNs - lastNs) < 100000000ULL) {
                    // Throttled within 100ms while store.index is still missing; do not lock generation.
                } else if (atomic_compare_exchange_strong_explicit(&s_dv_last_enoent_heal_ns, &lastNs, nowNs,
                                                                   memory_order_acq_rel, memory_order_acquire)) {
                    atomic_store_explicit(&s_dv_saw_enoent_generation, gen, memory_order_release);
                    ((void (*)(id, SEL))objc_msgSend)(storeIndex, invalidateSel);
                    // Intentionally do NOT set s_dv_last_healed_generation until store.index lands on disk.
                }
            } else {
                BOOL needsInvalidate = force || (atomic_load_explicit(&s_dv_saw_enoent_generation, memory_order_acquire) == gen);
                if (needsInvalidate) {
                    ((void (*)(id, SEL))objc_msgSend)(storeIndex, invalidateSel);
                    atomic_store_explicit(&s_dv_saw_enoent_generation, 0, memory_order_release);
                    atomic_store_explicit(&s_dv_last_enoent_heal_ns, 0, memory_order_release);
                    atomic_store_explicit(&s_dv_last_healed_generation, gen, memory_order_release);
                }
            }
        }
    } @catch (id ex) {}
    s_in_heal_icon_mgr = 0;
}

static void dv_proactivelyHealIconManagerIfLive(void) {
    // Only proactively heal during live hot-reload (NSApp != nil). During cold-launch
    // C++ constructor execution (NSApp == nil), avoid prematurely instantiating
    // [ISIconManager sharedInstance] before iconservicesagent finishes rebuilding store.index.
#ifdef DEVITRIFY_TESTING
    id app = s_dv_test_use_nsapp_override ? s_dv_test_nsapp_override : NSApp;
    NSString *exe = s_dv_test_exe_path ?: (NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject);
#else
    id app = NSApp;
    NSString *exe = NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject;
#endif
    if (app == nil) return;
    if ((exe && ([exe hasSuffix:@"/Dock"] || [exe hasSuffix:@"/Finder"])) ||
        dv_isLaunchpadRevivedProcess()) {
        dv_healISIconManagerIfNeeded(YES);
    }
}

static inline BOOL dv_isISImagePlaceholderOrNil(id img) {
    if (!img) return YES;
    SEL phSel = @selector(placeholder);
    return ([img respondsToSelector:phSel] && [img placeholder]);
}

static IMP s_orig_isicon_prepareImages = NULL;
static void swizzled_isicon_prepareImages(id self, SEL _cmd, NSArray *descs) {
    if (!dv_hooksDisabled() && [descs isKindOfClass:[NSArray class]]) {
        dv_healISIconManagerIfNeeded(NO);
        for (id d in descs) {
            dv_normalizeISImageDescriptor(d);
        }
    }
    IMP orig = __atomic_load_n(&s_orig_isicon_prepareImages, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, NSArray *))orig)(self, _cmd, descs);
    }
}

static IMP s_orig_isicon_underscorePrepareImages = NULL;
static void swizzled_isicon_underscorePrepareImages(id self, SEL _cmd, NSArray *descs) {
    if (!dv_hooksDisabled() && [descs isKindOfClass:[NSArray class]]) {
        dv_healISIconManagerIfNeeded(NO);
        for (id d in descs) {
            dv_normalizeISImageDescriptor(d);
        }
    }
    IMP orig = __atomic_load_n(&s_orig_isicon_underscorePrepareImages, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, NSArray *))orig)(self, _cmd, descs);
    }
}

static __thread int s_in_isicon_gen_retry = 0;
static IMP s_orig_isicon_generateImageWithDescriptor = NULL;
static id swizzled_isicon_generateImageWithDescriptor(id self, SEL _cmd, id desc) {
    if (!dv_hooksDisabled()) {
        dv_healISIconManagerIfNeeded(NO);
        dv_normalizeISImageDescriptor(desc);
    }
    IMP orig = __atomic_load_n(&s_orig_isicon_generateImageWithDescriptor, __ATOMIC_ACQUIRE);
    id img = orig ? ((id (*)(id, SEL, id))orig)(self, _cmd, desc) : nil;
    if (!dv_hooksDisabled() && !s_in_isicon_gen_retry && desc && dv_isISImagePlaceholderOrNil(img) && orig) {
        // Single non-blocking retry (never usleep on the calling thread or reset ISIconManager per icon).
        s_in_isicon_gen_retry = 1;
        @try {
            img = ((id (*)(id, SEL, id))orig)(self, _cmd, desc);
        } @catch (id ex) {}
        s_in_isicon_gen_retry = 0;
    }
    return img;
}

static __thread int s_in_isicon_retry = 0;
static IMP s_orig_isicon_imageForDescriptor = NULL;
static IMP s_orig_isicon_imageForDescriptor_short = NULL;

static id dv_isicon_fetchWithRetry(id self, SEL _cmd, id desc, IMP origImp) {
    if (!dv_hooksDisabled()) {
        dv_healISIconManagerIfNeeded(NO);
        dv_normalizeISImageDescriptor(desc);
    }
    id img = origImp ? ((id (*)(id, SEL, id))origImp)(self, _cmd, desc) : nil;
    if (!dv_hooksDisabled() && !s_in_isicon_retry && desc && dv_isISImagePlaceholderOrNil(img)) {
        s_in_isicon_retry = 1;
        @try {
            SEL uPrepSel = sel_registerName("_prepareImagesForImageDescriptors:");
            SEL prepSel = @selector(prepareImagesForImageDescriptors:);
            if ([self respondsToSelector:uPrepSel]) {
                ((void (*)(id, SEL, NSArray *))objc_msgSend)(self, uPrepSel, @[desc]);
            } else if ([self respondsToSelector:prepSel]) {
                [self prepareImagesForImageDescriptors:@[desc]];
            }
            if (origImp) {
                img = ((id (*)(id, SEL, id))origImp)(self, _cmd, desc);
            }
        } @catch (id ex) {}
        s_in_isicon_retry = 0;
    }
    return img;
}

static id swizzled_isicon_imageForDescriptor(id self, SEL _cmd, id desc) {
    return dv_isicon_fetchWithRetry(self, _cmd, desc, __atomic_load_n(&s_orig_isicon_imageForDescriptor, __ATOMIC_ACQUIRE));
}

static id swizzled_isicon_imageForDescriptor_short(id self, SEL _cmd, id desc) {
    return dv_isicon_fetchWithRetry(self, _cmd, desc, __atomic_load_n(&s_orig_isicon_imageForDescriptor_short, __ATOMIC_ACQUIRE));
}

static Class dv_classImplementingSelector(Class cls, SEL sel) {
    while (cls) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        BOOL found = NO;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) {
                found = YES;
                break;
            }
        }
        if (methods) free(methods);
        if (found) return cls;
        cls = class_getSuperclass(cls);
    }
    return Nil;
}

static IMP s_orig_iconAppearance_style = NULL;
static NSUInteger swizzled_iconAppearance_style(id self, SEL _cmd) {
    if (!dv_hooksDisabled()) {
        return 0;
    }
    IMP orig = __atomic_load_n(&s_orig_iconAppearance_style, __ATOMIC_ACQUIRE);
    return orig ? ((NSUInteger (*)(id, SEL))orig)(self, _cmd) : 0;
}

static IMP s_orig_iconAppearance_iconDesc = NULL;
static id swizzled_iconAppearance_iconDesc(id self, SEL _cmd) {
    IMP orig = __atomic_load_n(&s_orig_iconAppearance_iconDesc, __ATOMIC_ACQUIRE);
    id desc = orig ? ((id (*)(id, SEL))orig)(self, _cmd) : nil;
    if (!dv_hooksDisabled() && desc) {
        dv_normalizeISImageDescriptor(desc);
    }
    return desc;
}

static IMP s_orig_iconAppearance_mitigatedDesc = NULL;
static id swizzled_iconAppearance_mitigatedDesc(id self, SEL _cmd) {
    IMP orig = __atomic_load_n(&s_orig_iconAppearance_mitigatedDesc, __ATOMIC_ACQUIRE);
    id desc = orig ? ((id (*)(id, SEL))orig)(self, _cmd) : nil;
    if (!dv_hooksDisabled() && desc) {
        dv_normalizeISImageDescriptor(desc);
    }
    return desc;
}

static IMP s_orig_tileLayer_setGlassBgStyle = NULL;
static void swizzled_tileLayer_setGlassBgStyle(id self, SEL _cmd, NSUInteger style) {
    if (!dv_hooksDisabled()) {
        style = 0;
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setGlassBgStyle, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, NSUInteger))orig)(self, _cmd, style);
    }
}

static void dv_sampleSquircleCornerPoints(CGImageRef cg, int *outTransparentCount, int *outWhiteCount) {
    int transCount = 0;
    int whiteCount = 0;
    if (outTransparentCount) *outTransparentCount = 0;
    if (outWhiteCount) *outWhiteCount = 0;
    if (!cg || CFGetTypeID(cg) != CGImageGetTypeID()) return;
    const int w = 64, h = 64;
    uint8_t buf[64 * 64 * 4];
    memset(buf, 0, sizeof(buf));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return;
    CGContextRef ctx = CGBitmapContextCreate(buf, (size_t)w, (size_t)h, 8, (size_t)(w * 4), cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);

    const int pts[4][2] = { {10, 10}, {53, 10}, {10, 53}, {53, 53} };
    for (int i = 0; i < 4; i++) {
        const uint8_t *p = buf + (pts[i][1] * w + pts[i][0]) * 4;
        uint8_t a = p[3];
        if (a < 15) {
            transCount++;
        } else if (a > 200) {
            int r = (p[0] * 255) / a;
            int g = (p[1] * 255) / a;
            int b = (p[2] * 255) / a;
            if (r > 205 && g > 205 && b > 205) {
                whiteCount++;
            }
        }
    }
    if (outTransparentCount) *outTransparentCount = transCount;
    if (outWhiteCount) *outWhiteCount = whiteCount;
}

static __thread int s_in_tile_set_image = 0;

static void dv_stripEarlyWhiteSquircleIfNeeded(id tileLayer, CGImageRef img) {
    if (!img || s_in_tile_set_image || ![tileLayer respondsToSelector:@selector(imageLayer)]) {
        return;
    }
    CALayer *imgLayer = [tileLayer imageLayer];
    CGImageRef cur = (__bridge CGImageRef)[imgLayer contents];
    if (!cur) return;
    int newTrans = 0, newWhite = 0, curTrans = 0, curWhite = 0;
    dv_sampleSquircleCornerPoints(img, &newTrans, &newWhite);
    dv_sampleSquircleCornerPoints(cur, &curTrans, &curWhite);
    // If a running app (e.g. Chrome) pushed a white-squircle .icns replacement image
    // at Dock startup before IconServices finished rendering the unjailed Type A icon,
    // clear the replacement app image so the unjailed Type A icon takes effect.
    if (newTrans >= 3 && curWhite >= 3) {
        SEL remSel = sel_registerName("_removeReplacementAppImage");
        if ([tileLayer respondsToSelector:remSel]) {
            s_in_tile_set_image = 1;
            @try {
                ((void (*)(id, SEL))objc_msgSend)(tileLayer, remSel);
            } @finally {
                s_in_tile_set_image = 0;
            }
        }
    }
}

static BOOL dv_shouldRejectWhiteSquircleReplacement(id tileLayer, CGImageRef img) {
    if (!img || ![tileLayer respondsToSelector:@selector(imageLayer)]) {
        return NO;
    }
    CALayer *imgLayer = [tileLayer imageLayer];
    CGImageRef existing = (__bridge CGImageRef)[imgLayer contents];
    if (!existing) return NO;
    int exTrans = 0, exWhite = 0, repTrans = 0, repWhite = 0;
    dv_sampleSquircleCornerPoints(existing, &exTrans, &exWhite);
    dv_sampleSquircleCornerPoints(img, &repTrans, &repWhite);
    // Reject fallback .icns white-squircle replacement images (e.g. from running Chrome)
    // when the tile already has an unjailed Type A icon with transparent squircle corners.
    return (exTrans >= 3 && repWhite >= 3);
}

static IMP s_orig_tileLayer_setImage2 = NULL;
static void swizzled_tileLayer_setImage2(id self, SEL _cmd, CGImageRef img, NSUInteger style) {
    if (!dv_hooksDisabled()) {
        style = 0;
        dv_stripEarlyWhiteSquircleIfNeeded(self, img);
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setImage2, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGImageRef, NSUInteger))orig)(self, _cmd, img, style);
    }
}

static IMP s_orig_tileLayer_setImageFilter = NULL;
static void swizzled_tileLayer_setImageFilter(id self, SEL _cmd, CGImageRef img, NSUInteger style, id filter) {
    if (!dv_hooksDisabled()) {
        style = 0;
        dv_stripEarlyWhiteSquircleIfNeeded(self, img);
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setImageFilter, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGImageRef, NSUInteger, id))orig)(self, _cmd, img, style, filter);
    }
}

static IMP s_orig_tileLayer_setImageSDF = NULL;
static void swizzled_tileLayer_setImageSDF(id self, SEL _cmd, CGImageRef img, NSUInteger style, id sdf) {
    if (!dv_hooksDisabled()) {
        style = 0;
        dv_stripEarlyWhiteSquircleIfNeeded(self, img);
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setImageSDF, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGImageRef, NSUInteger, id))orig)(self, _cmd, img, style, sdf);
    }
}

static IMP s_orig_tileLayer_setImageFilterSDF = NULL;
static void swizzled_tileLayer_setImageFilterSDF(id self, SEL _cmd, CGImageRef img, NSUInteger style, id filter, id sdf) {
    if (!dv_hooksDisabled()) {
        style = 0;
        dv_stripEarlyWhiteSquircleIfNeeded(self, img);
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setImageFilterSDF, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGImageRef, NSUInteger, id, id))orig)(self, _cmd, img, style, filter, sdf);
    }
}

static IMP s_orig_tileLayer_setReplacementAppImage = NULL;
static void swizzled_tileLayer_setReplacementAppImage(id self, SEL _cmd, CGImageRef img, NSUInteger style) {
    if (!dv_hooksDisabled()) {
        style = 0;
        if (dv_shouldRejectWhiteSquircleReplacement(self, img)) {
            return;
        }
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setReplacementAppImage, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGImageRef, NSUInteger))orig)(self, _cmd, img, style);
    }
}

static IMP s_orig_tileLayer_setReplacementAppImageFilter = NULL;
static void swizzled_tileLayer_setReplacementAppImageFilter(id self, SEL _cmd, CGImageRef img, NSUInteger style, id filter) {
    if (!dv_hooksDisabled()) {
        style = 0;
        if (dv_shouldRejectWhiteSquircleReplacement(self, img)) {
            return;
        }
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setReplacementAppImageFilter, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGImageRef, NSUInteger, id))orig)(self, _cmd, img, style, filter);
    }
}

static IMP s_orig_tileLayer_setReplacementExtraImageFilter = NULL;
static void swizzled_tileLayer_setReplacementExtraImageFilter(id self, SEL _cmd, CGImageRef img, NSUInteger style, id filter) {
    if (!dv_hooksDisabled()) {
        style = 0;
        if (dv_shouldRejectWhiteSquircleReplacement(self, img)) {
            return;
        }
    }
    IMP orig = __atomic_load_n(&s_orig_tileLayer_setReplacementExtraImageFilter, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGImageRef, NSUInteger, id))orig)(self, _cmd, img, style, filter);
    }
}

static BOOL dv_shouldPreloadIconFrameworks(BOOL hasAppKit) {
    if (hasAppKit) return YES;
#ifdef DEVITRIFY_TESTING
    NSString *exe = s_dv_test_exe_path ?: (NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject);
#else
    NSString *exe = NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject;
#endif
    if (!exe.length) return NO;
    return [exe hasSuffix:@"/Dock"] || [exe hasSuffix:@"/Finder"] ||
           [exe hasSuffix:@"/iconservicesagent"] || [exe hasSuffix:@"/iconservicesd"] ||
           [exe containsString:@"QuickLook"];
}

static void dv_preloadIconFrameworksIfNeeded(BOOL hasAppKit) {
    if (!dv_shouldPreloadIconFrameworks(hasAppKit)) {
        return;
    }
    if (objc_getClass("ISRecordResourceProvider") == Nil) {
        dlopen("/System/Library/PrivateFrameworks/IconServices.framework/Versions/A/IconServices", RTLD_LAZY | RTLD_LOCAL);
    }
    if (objc_getClass("IFDefaults") == Nil) {
        dlopen("/System/Library/PrivateFrameworks/IconFoundation.framework/Versions/A/IconFoundation", RTLD_LAZY | RTLD_LOCAL);
    }
    if (objc_getClass("ICRFinalizationDescriptor") == Nil) {
        dlopen("/System/Library/PrivateFrameworks/IconRendering.framework/Versions/A/IconRendering", RTLD_LAZY | RTLD_LOCAL);
    }
    if (objc_getClass("CUICatalog") == Nil) {
        dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/Versions/A/CoreUI", RTLD_LAZY | RTLD_LOCAL);
    }
}

static void dv_installIconJailNeutralization(void) {
    Class clsLayerStack = objc_getClass("CUINamedIconLayerStack");
    if (clsLayerStack) {
        dv_swizzle(clsLayerStack, sel_registerName("finalizedIconWithDescriptor:error:"), (IMP)swizzled_finalizedIconWithDescriptor, &s_orig_finalizedIconWithDescriptor);
    }

    Class clsFinalizedIcon = objc_getClass("ICRFinalizedIcon");
    if (clsFinalizedIcon) {
        dv_swizzle(clsFinalizedIcon, sel_registerName("renderedSystemGlassCompatibleIconWithConfiguration:"), (IMP)swizzled_renderedSystemGlassIcon, &s_orig_renderedSystemGlassIcon);
        dv_swizzle(clsFinalizedIcon, sel_registerName("renderedIconWithConfiguration:"), (IMP)swizzled_renderedIcon, &s_orig_renderedIcon);
    }

    Class clsImageInspector = objc_getClass("IFImageInspector");
    if (clsImageInspector) {
        dv_swizzle(clsImageInspector, sel_registerName("isCenterPixelTransparent"), (IMP)swizzled_isCenterPixelTransparent, &s_orig_isCenterPixelTransparent);
    }

    Class clsComposite = objc_getClass("ISIconStackCompositeResource");
    if (clsComposite) {
        dv_swizzle(clsComposite, sel_registerName("imageForSize:scale:"), (IMP)swizzled_composite_imageForSize_scale, &s_orig_composite_imageForSize_scale);
    }

    Class clsMultisized = objc_getClass("ISMultisizedAppAssetCatalogResource");
    if (clsMultisized) {
        dv_swizzle(clsMultisized, sel_registerName("imageForSize:scale:"), (IMP)swizzled_multisized_imageForSize_scale, &s_orig_multisized_imageForSize_scale);
    }

    Class clsIOSRecipe = objc_getClass("ISiOSAppRecipe");
    if (clsIOSRecipe) {
        dv_swizzle(clsIOSRecipe, sel_registerName("shouldApplyMask"), (IMP)swizzled_iconStack_returnNo, NULL);
        dv_swizzle(clsIOSRecipe, sel_registerName("shouldDrawBorder"), (IMP)swizzled_iconStack_returnNo, NULL);
    }

    Class clsIcns = objc_getClass("ISIcns");
    if (clsIcns) {
        dv_swizzle(clsIcns, sel_registerName("CGImageWithData:iconIndexInfo:"), (IMP)swizzled_CGImageWithData_iconIndexInfo, &s_orig_cgimage_with_data);
    }

    Class clsISIconBase = objc_getClass("ISConcreteIcon") ?: objc_getClass("ISIcon");
    if (clsISIconBase) {
        SEL prepSel = sel_registerName("prepareImagesForImageDescriptors:");
        Class prepCls = dv_classImplementingSelector(clsISIconBase, prepSel);
        if (prepCls) {
            dv_swizzle(prepCls, prepSel, (IMP)swizzled_isicon_prepareImages, &s_orig_isicon_prepareImages);
        }
        SEL uPrepSel = sel_registerName("_prepareImagesForImageDescriptors:");
        Class uPrepCls = dv_classImplementingSelector(clsISIconBase, uPrepSel);
        if (uPrepCls) {
            dv_swizzle(uPrepCls, uPrepSel, (IMP)swizzled_isicon_underscorePrepareImages, &s_orig_isicon_underscorePrepareImages);
        }
        SEL genSel = sel_registerName("generateImageWithDescriptor:");
        Class genCls = dv_classImplementingSelector(clsISIconBase, genSel);
        if (genCls) {
            dv_swizzle(genCls, genSel, (IMP)swizzled_isicon_generateImageWithDescriptor, &s_orig_isicon_generateImageWithDescriptor);
        }
        SEL imgSel = sel_registerName("imageForImageDescriptor:");
        Class imgCls = dv_classImplementingSelector(clsISIconBase, imgSel);
        if (imgCls) {
            dv_swizzle(imgCls, imgSel, (IMP)swizzled_isicon_imageForDescriptor, &s_orig_isicon_imageForDescriptor);
        }
        SEL imgShortSel = sel_registerName("imageForDescriptor:");
        Class imgShortCls = dv_classImplementingSelector(clsISIconBase, imgShortSel);
        if (imgShortCls) {
            dv_swizzle(imgShortCls, imgShortSel, (IMP)swizzled_isicon_imageForDescriptor_short, &s_orig_isicon_imageForDescriptor_short);
        }
    }

    dv_proactivelyHealIconManagerIfLive();

    // Dock tile & appearance chiclet neutralization (supports both macOS 26 and stock macOS 27 Dock)
    Class clsTileLayer = objc_getClass("DOCKTileLayer");
    if (clsTileLayer) {
        dv_swizzle(clsTileLayer, sel_registerName("_requiresGlassBackground"), (IMP)swizzled_iconStack_returnNo, NULL);
        dv_swizzle(clsTileLayer, sel_registerName("setGlassBackgroundStyle:"), (IMP)swizzled_tileLayer_setGlassBgStyle, &s_orig_tileLayer_setGlassBgStyle);
        dv_swizzle(clsTileLayer, sel_registerName("_setImage:preferredGlassBackgroundStyle:"),
                   (IMP)swizzled_tileLayer_setImage2, &s_orig_tileLayer_setImage2);
        dv_swizzle(clsTileLayer, sel_registerName("_setImage:preferredGlassBackgroundStyle:glassCompositingFilter:"),
                   (IMP)swizzled_tileLayer_setImageFilter, &s_orig_tileLayer_setImageFilter);
        dv_swizzle(clsTileLayer, sel_registerName("_setImage:preferredGlassBackgroundStyle:SDFElementContents:"),
                   (IMP)swizzled_tileLayer_setImageSDF, &s_orig_tileLayer_setImageSDF);
        dv_swizzle(clsTileLayer, sel_registerName("_setImage:preferredGlassBackgroundStyle:glassCompositingFilter:SDFElementContents:"),
                   (IMP)swizzled_tileLayer_setImageFilterSDF, &s_orig_tileLayer_setImageFilterSDF);
        dv_swizzle(clsTileLayer, sel_registerName("_setReplacementAppImage:preferredGlassBackgroundStyle:"),
                   (IMP)swizzled_tileLayer_setReplacementAppImage, &s_orig_tileLayer_setReplacementAppImage);
        dv_swizzle(clsTileLayer, sel_registerName("_setReplacementAppImage:preferredGlassBackgroundStyle:glassCompositingFilter:"),
                   (IMP)swizzled_tileLayer_setReplacementAppImageFilter, &s_orig_tileLayer_setReplacementAppImageFilter);
        dv_swizzle(clsTileLayer, sel_registerName("_setReplacementExtraImage:preferredGlassBackgroundStyle:glassCompositingFilter:"),
                   (IMP)swizzled_tileLayer_setReplacementExtraImageFilter, &s_orig_tileLayer_setReplacementExtraImageFilter);
    }
    Class clsIconAppearance = objc_getClass("IconAppearance");
    if (clsIconAppearance) {
        dv_swizzle(clsIconAppearance, sel_registerName("style"), (IMP)swizzled_iconAppearance_style, &s_orig_iconAppearance_style);
        dv_swizzle(clsIconAppearance, sel_registerName("iconDescription"), (IMP)swizzled_iconAppearance_iconDesc, &s_orig_iconAppearance_iconDesc);
        dv_swizzle(clsIconAppearance, sel_registerName("mitigatedIconDescription"), (IMP)swizzled_iconAppearance_mitigatedDesc, &s_orig_iconAppearance_mitigatedDesc);
        dv_swizzle(clsIconAppearance, sel_registerName("requiresGlassBackground"), (IMP)swizzled_iconStack_returnNo, NULL);
        dv_swizzle(clsIconAppearance, sel_registerName("requiresDarkGlassBackground"), (IMP)swizzled_iconStack_returnNo, NULL);
    }
}

#pragma mark - Stock macOS 27+ Dock Classic Sequoia Floor

static const void *kDVDockClassicFloorContainerKey = &kDVDockClassicFloorContainerKey;
static const void *kDVDockClassicFloorStyleKey     = &kDVDockClassicFloorStyleKey;
static const void *kDVDockHiddenGlassLayerKey      = &kDVDockHiddenGlassLayerKey;

static BOOL dv_cfPrefBool(CFStringRef key, CFStringRef domain, BOOL defaultVal) {
    CFPreferencesAppSynchronize(domain);
    CFPropertyListRef val = CFPreferencesCopyAppValue(key, domain);
    BOOL result = defaultVal;
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            result = CFBooleanGetValue((CFBooleanRef)val) ? YES : NO;
        } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
            result = ([(__bridge NSNumber *)val intValue] != 0);
        }
        CFRelease(val);
    }
    return result;
}

static BOOL dv_dockIsDarkMode(void) {
#ifdef DEVITRIFY_TESTING
    if (s_dv_test_dock_dark_override >= 0) {
        return s_dv_test_dock_dark_override != 0;
    }
#endif
    CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
    CFPropertyListRef val = CFPreferencesCopyValue(CFSTR("AppleInterfaceStyle"),
                                                   kCFPreferencesAnyApplication,
                                                   kCFPreferencesCurrentUser,
                                                   kCFPreferencesAnyHost);
    BOOL isDark = NO;
    if (val) {
        if (CFGetTypeID(val) == CFStringGetTypeID()) {
            isDark = [(__bridge NSString *)val isEqualToString:@"Dark"];
        }
        CFRelease(val);
    }
    return isDark;
}

// Matches stock Dock's LegacyFloorLayer / ECMaterialLayer materialStyle enum:
//   0 = normal frosted Sequoia backdrop
//   1 = Increase Contrast solid opaque gray + thick border
//   2 = Reduce Transparency solid opaque gray + standard border
static uint8_t dv_dockMaterialStyle(void) {
    BOOL increaseContrast = NO;
    BOOL reduceTransparency = NO;
#ifdef DEVITRIFY_TESTING
    increaseContrast = (s_dv_test_dock_increase_contrast_override >= 0)
        ? (s_dv_test_dock_increase_contrast_override != 0)
        : dv_cfPrefBool(CFSTR("increaseContrast"), CFSTR("com.apple.universalaccess"), NO);
    reduceTransparency = (s_dv_test_dock_reduce_transparency_override >= 0)
        ? (s_dv_test_dock_reduce_transparency_override != 0)
        : dv_cfPrefBool(CFSTR("reduceTransparency"), CFSTR("com.apple.universalaccess"), NO);
#else
    increaseContrast = dv_cfPrefBool(CFSTR("increaseContrast"), CFSTR("com.apple.universalaccess"), NO);
    reduceTransparency = dv_cfPrefBool(CFSTR("reduceTransparency"), CFSTR("com.apple.universalaccess"), NO);
#endif
    if (increaseContrast) return 1U;
    if (reduceTransparency) return 2U;
    return 0U;
}

static BOOL dv_dockUseWallpaperTinting(void) {
#ifdef DEVITRIFY_TESTING
    if (s_dv_test_dock_reduce_desktop_tinting_override >= 0) {
        return s_dv_test_dock_reduce_desktop_tinting_override == 0;
    }
#endif
    return !dv_cfPrefBool(CFSTR("AppleReduceDesktopTinting"), kCFPreferencesAnyApplication, NO);
}

static NSInteger dv_modernFloorOrientation(CALayer *floor) {
    if (!floor) return 0;
    Ivar iv = class_getInstanceVariable([floor class], "orientation");
    if (!iv) return 0;
    NSInteger orient = 0;
    memcpy(&orient, (const uint8_t *)(__bridge void *)floor + ivar_getOffset(iv), sizeof(orient));
    if (orient < 0 || orient > 2) return 0;
    return orient;
}

static CALayer *dv_modernFloorLayerIvar(CALayer *floor, const char *ivarName) {
    if (!floor || !ivarName) return nil;
    Ivar iv = class_getInstanceVariable([floor class], ivarName);
    if (!iv) return nil;
    id val = object_getIvar(floor, iv);
    return [val isKindOfClass:[CALayer class]] ? (CALayer *)val : nil;
}

static CGRect dv_dockClassicPillRect(CGRect bounds, NSInteger orientation) {
    CGRect pill = CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height);
    if (orientation == 1) {
        pill.origin.x -= 5.0;
    } else if (orientation == 2) {
        pill.origin.x += 5.0;
    } else {
        pill.origin.y -= 5.0;
    }
    return pill;
}

static CGFloat dv_dockClassicCornerRadius(CGRect pill) {
    CGFloat minDim = MIN(pill.size.width, pill.size.height);
    if (!isfinite(minDim) || minDim <= 0.0) return 0.0;
    CGFloat r = rint(minDim * 0.3125);
    CGFloat maxR = minDim * 0.45;
    if (r < 10.0) r = MIN(10.0, maxR);
    if (r > maxR) r = maxR;
    return r;
}

static id dv_makeCAFilterWithType(NSString *type) {
    Class filterCls = s_clsCAFilter ?: NSClassFromString(@"CAFilter");
    if (!filterCls || !type.length) return nil;
    SEL sel = @selector(filterWithType:);
    if (![filterCls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, NSString *))objc_msgSend)(filterCls, sel, type);
}

// Recreates stock Dock's Sequoia ECMaterialLayer backdrop filter chain:
//   colorSaturate(1.8 Light / 1.6 Dark) -> gaussianBlur(30, normalizeEdges, hardEdges)
//   -> colorBrightness(-0.01 Light / +0.015 Dark)
static CALayer *dv_makeSequoiaBackdropLayer(BOOL isDark, BOOL captureOnly) {
    Class backdropCls = NSClassFromString(@"CABackdropLayer");
    if (!backdropCls) return nil;
    CALayer *backdrop = [backdropCls layer];
    if (!backdrop) return nil;

    SEL wsSel = sel_registerName("setWindowServerAware:");
    if ([backdrop respondsToSelector:wsSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(backdrop, wsSel, YES);
    }
    SEL scaleSel = sel_registerName("setScale:");
    if ([backdrop respondsToSelector:scaleSel]) {
        ((void (*)(id, SEL, double))objc_msgSend)(backdrop, scaleSel, 0.125);
    }
    SEL groupSel = sel_registerName("setGroupName:");
    if ([backdrop respondsToSelector:groupSel]) {
        ((void (*)(id, SEL, NSString *))objc_msgSend)(backdrop, groupSel, @"dock-background");
    }
    SEL capSel = sel_registerName("setCaptureOnly:");
    if ([backdrop respondsToSelector:capSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(backdrop, capSel, captureOnly);
    }

    NSMutableArray *filters = [NSMutableArray arrayWithCapacity:3];
    id sat = dv_makeCAFilterWithType(@"colorSaturate");
    if (sat) {
        [sat setValue:@(isDark ? 1.6 : 1.8) forKey:@"inputAmount"];
        [filters addObject:sat];
    }
    id blur = dv_makeCAFilterWithType(@"gaussianBlur");
    if (blur) {
        [blur setValue:@YES forKey:@"inputNormalizeEdges"];
        [blur setValue:@YES forKey:@"inputHardEdges"];
        [blur setValue:@(30.0) forKey:@"inputRadius"];
        [filters addObject:blur];
    }
    id bright = dv_makeCAFilterWithType(@"colorBrightness");
    if (bright) {
        [bright setValue:@(isDark ? 0.015 : -0.01) forKey:@"inputAmount"];
        [filters addObject:bright];
    }
    if (filters.count > 0) {
        backdrop.filters = filters;
    }
    if (!captureOnly) {
        backdrop.masksToBounds = YES;
    }
    backdrop.name = captureOnly ? @"dv_dockCaptureBackdrop" : @"dv_dockBackdrop";
    return backdrop;
}

static void dv_setLayerShadowPathIsBounds(CALayer *layer, BOOL flag) {
    if (!layer) return;
    SEL sel = sel_registerName("setShadowPathIsBounds:");
    if ([layer respondsToSelector:sel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, sel, flag);
    }
}

static void dv_setLayerAllowsGroupBlending(CALayer *layer, BOOL flag) {
    if (!layer) return;
    SEL sel = sel_registerName("setAllowsGroupBlending:");
    if ([layer respondsToSelector:sel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, sel, flag);
    }
}

static void dv_applyClassicDockFloorGeometry(CALayer *container, CGRect floorBounds, CGRect pill, CGFloat radius, BOOL isDark, uint8_t style) {
    container.frame = CGRectMake(0.0, 0.0, floorBounds.size.width, floorBounds.size.height);
    CGRect localPill = CGRectMake(0.0, 0.0, pill.size.width, pill.size.height);

    for (CALayer *sub in container.sublayers) {
        NSString *name = sub.name;
        if ([name isEqualToString:@"dv_dockCaptureBackdrop"]) {
            sub.frame = pill;
        } else if ([name isEqualToString:@"dv_dockShadow"]) {
            sub.frame = pill;
            sub.cornerRadius = radius;
            sub.cornerCurve = kCACornerCurveContinuous;
        } else if ([name isEqualToString:@"dv_dockOuterRim"]) {
            if (style == 1U) {
                sub.frame = CGRectInset(pill, -1.0, -1.0);
                sub.cornerRadius = radius + 1.0;
            } else if (isDark) {
                sub.frame = CGRectInset(pill, -0.5, -0.5);
                sub.cornerRadius = radius + 0.5;
            } else {
                sub.frame = pill;
                sub.cornerRadius = radius;
            }
            sub.cornerCurve = kCACornerCurveContinuous;
        } else if ([name isEqualToString:@"dv_dockMaterial"]) {
            sub.frame = pill;
            if (style == 0U) {
                sub.cornerRadius = 0.0;
                for (CALayer *matSub in sub.sublayers) {
                    matSub.frame = localPill;
                    matSub.cornerRadius = radius;
                    matSub.cornerCurve = kCACornerCurveContinuous;
                }
            } else {
                sub.cornerRadius = radius;
                sub.cornerCurve = kCACornerCurveContinuous;
            }
        } else if ([name isEqualToString:@"dv_dockInnerRim"]) {
            sub.frame = pill;
            sub.cornerRadius = radius;
            sub.cornerCurve = kCACornerCurveContinuous;
        }
    }
}

static void dv_rebuildClassicDockFloorSublayers(CALayer *container, BOOL isDark, uint8_t style, BOOL useWallpaperTinting) {
    NSMutableArray<CALayer *> *subs = [NSMutableArray arrayWithCapacity:5];

    if (style == 0U) {
        CALayer *captureOnly = dv_makeSequoiaBackdropLayer(isDark, YES);
        if (captureOnly) {
            [subs addObject:captureOnly];
        }
    }

    CALayer *shadowLayer = [CALayer layer];
    shadowLayer.name = @"dv_dockShadow";
    shadowLayer.cornerCurve = kCACornerCurveContinuous;
    dv_setLayerShadowPathIsBounds(shadowLayer, YES);
    shadowLayer.shadowOpacity = 0.25f;
    shadowLayer.shadowRadius = 20.0;
    shadowLayer.shadowOffset = CGSizeZero;
    [subs addObject:shadowLayer];

    CALayer *outerRim = [CALayer layer];
    outerRim.name = @"dv_dockOuterRim";
    outerRim.cornerCurve = kCACornerCurveContinuous;
    if (style == 1U) {
        CGColorRef black = CGColorCreateGenericGray(0.0, 1.0);
        outerRim.backgroundColor = black;
        if (black) CGColorRelease(black);
        outerRim.opacity = 0.70f;
    } else if (isDark) {
        CGColorRef black = CGColorCreateGenericGray(0.0, 1.0);
        outerRim.backgroundColor = black;
        if (black) CGColorRelease(black);
        outerRim.opacity = 0.50f;
    } else {
        dv_setLayerShadowPathIsBounds(outerRim, YES);
        outerRim.shadowOpacity = 0.35f;
        outerRim.shadowRadius = 0.625;
        outerRim.shadowOffset = CGSizeZero;
    }
    [subs addObject:outerRim];

    CALayer *materialLayer = [CALayer layer];
    materialLayer.name = @"dv_dockMaterial";
    if (style == 0U) {
        NSMutableArray<CALayer *> *matSubs = [NSMutableArray arrayWithCapacity:3];
        CALayer *backdrop = dv_makeSequoiaBackdropLayer(isDark, NO);
        if (backdrop) {
            [matSubs addObject:backdrop];
        }
        CALayer *fillLayer = [CALayer layer];
        fillLayer.name = @"dv_dockFill";
        CGColorRef fillColor = CGColorCreateGenericGray(isDark ? 0.1569 : 0.9646, 1.0);
        fillLayer.backgroundColor = fillColor;
        if (fillColor) CGColorRelease(fillColor);
        fillLayer.opacity = isDark ? 0.40f : 0.36f;
        [matSubs addObject:fillLayer];

        if (useWallpaperTinting) {
            Class chameleonCls = NSClassFromString(@"CAChameleonLayer");
            if (chameleonCls) {
                CALayer *chameleon = [chameleonCls layer];
                if (chameleon) {
                    chameleon.name = @"dv_dockChameleon";
                    chameleon.opacity = 0.05f;
                    [matSubs addObject:chameleon];
                }
            }
        }
        materialLayer.sublayers = matSubs;
        materialLayer.opaque = NO;
        materialLayer.allowsGroupOpacity = NO;
        dv_setLayerAllowsGroupBlending(materialLayer, NO);
    } else {
        CGFloat solidGray = (style == 1U) ? (isDark ? 0.0588 : 0.7843) : (isDark ? 0.1255 : 0.8548);
        CGColorRef solidColor = CGColorCreateGenericGray(solidGray, 1.0);
        materialLayer.backgroundColor = solidColor;
        if (solidColor) CGColorRelease(solidColor);
        materialLayer.opaque = YES;
        materialLayer.allowsGroupOpacity = YES;
        dv_setLayerAllowsGroupBlending(materialLayer, YES);
        materialLayer.cornerCurve = kCACornerCurveContinuous;
    }
    [subs addObject:materialLayer];

    CALayer *innerRim = [CALayer layer];
    innerRim.name = @"dv_dockInnerRim";
    innerRim.cornerCurve = kCACornerCurveContinuous;
    innerRim.borderWidth = 1.0;
    CGColorRef white = CGColorCreateGenericGray(1.0, 1.0);
    innerRim.borderColor = white;
    if (white) CGColorRelease(white);
    innerRim.opacity = (style == 1U) ? 0.70f : 0.15f;
    [subs addObject:innerRim];

    container.sublayers = subs;
}

static NSHashTable<CALayer *> *dv_liveDockFloorsLocked(void) {
    Class host = dv_hostClass();
    const void *key = (const void *)sel_registerName("dv_liveDockFloors");
    NSHashTable<CALayer *> *table = objc_getAssociatedObject(host, key);
    if (!table) {
        table = [NSHashTable weakObjectsHashTable];
        objc_setAssociatedObject(host, key, table, OBJC_ASSOCIATION_RETAIN);
    }
    return table;
}

static void dv_trackDockModernFloorLayer(CALayer *floor) {
    if (!floor) return;
    os_unfair_lock_lock(&s_registry_lock);
    [dv_liveDockFloorsLocked() addObject:floor];
    os_unfair_lock_unlock(&s_registry_lock);
}

static __thread int s_in_modern_floor_update = 0;

static void dv_updateDockModernFloorLayer(CALayer *floor, BOOL active) {
    if (!floor || s_in_modern_floor_update) return;
    s_in_modern_floor_update = 1;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    @try {
        CALayer *hitTestLayer = dv_modernFloorLayerIvar(floor, "hitTestLayer");
        CALayer *sepLayer = dv_modernFloorLayerIvar(floor, "separatorLayer");
        CALayer *recentSepLayer = dv_modernFloorLayerIvar(floor, "recentSeparatorLayer");
        CALayer *container = objc_getAssociatedObject(floor, kDVDockClassicFloorContainerKey);

        if (!active) {
            if (container) {
                [container removeFromSuperlayer];
                objc_setAssociatedObject(floor, kDVDockClassicFloorContainerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            for (CALayer *sub in [floor.sublayers copy]) {
                if (objc_getAssociatedObject(sub, kDVDockHiddenGlassLayerKey)) {
                    sub.hidden = NO;
                    objc_setAssociatedObject(sub, kDVDockHiddenGlassLayerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            return;
        }

        // Hide stock ModernFloorLayer's Liquid Glass root layer (every non-hitTest/separator/classic sublayer).
        for (CALayer *sub in [floor.sublayers copy]) {
            if (sub == container || sub == hitTestLayer || sub == sepLayer || sub == recentSepLayer) {
                continue;
            }
            if (!sub.hidden) {
                sub.hidden = YES;
            }
            objc_setAssociatedObject(sub, kDVDockHiddenGlassLayerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        CGRect bounds = floor.bounds;
        if (!isfinite(bounds.size.width) || !isfinite(bounds.size.height) ||
            bounds.size.width <= 1.0 || bounds.size.height <= 1.0) {
            return;
        }

        if (!container) {
            container = [CALayer layer];
            container.name = @"dv_classicDockFloor";
            container.masksToBounds = NO;
            objc_setAssociatedObject(floor, kDVDockClassicFloorContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        // Keep classic floor above hitTestLayer and below Dock separator layers.
        if (container.superlayer != floor) {
            if (hitTestLayer && hitTestLayer.superlayer == floor) {
                [floor insertSublayer:container above:hitTestLayer];
            } else {
                [floor insertSublayer:container atIndex:0];
            }
        }
        NSArray<CALayer *> *ordered = floor.sublayers;
        NSUInteger cIdx = [ordered indexOfObjectIdenticalTo:container];
        if (cIdx != NSNotFound) {
            CALayer *lowestSep = nil;
            NSUInteger lowestSepIdx = NSNotFound;
            if (sepLayer && sepLayer.superlayer == floor) {
                NSUInteger idx = [ordered indexOfObjectIdenticalTo:sepLayer];
                if (idx != NSNotFound && idx < lowestSepIdx) {
                    lowestSepIdx = idx;
                    lowestSep = sepLayer;
                }
            }
            if (recentSepLayer && recentSepLayer.superlayer == floor) {
                NSUInteger idx = [ordered indexOfObjectIdenticalTo:recentSepLayer];
                if (idx != NSNotFound && idx < lowestSepIdx) {
                    lowestSepIdx = idx;
                    lowestSep = recentSepLayer;
                }
            }
            if (lowestSep && cIdx > lowestSepIdx) {
                [container removeFromSuperlayer];
                [floor insertSublayer:container below:lowestSep];
            }
        }

        BOOL isDark = dv_dockIsDarkMode();
        uint8_t style = dv_dockMaterialStyle();
        BOOL useWallpaperTinting = dv_dockUseWallpaperTinting();
        NSNumber *sig = @((isDark ? 1 : 0) | ((int)style << 1) | ((useWallpaperTinting ? 1 : 0) << 4));
        NSNumber *prevSig = objc_getAssociatedObject(container, kDVDockClassicFloorStyleKey);
        if (!prevSig || ![prevSig isEqualToNumber:sig] || container.sublayers.count == 0) {
            dv_rebuildClassicDockFloorSublayers(container, isDark, style, useWallpaperTinting);
            objc_setAssociatedObject(container, kDVDockClassicFloorStyleKey, sig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        NSInteger orientation = dv_modernFloorOrientation(floor);
        CGRect pill = dv_dockClassicPillRect(bounds, orientation);
        CGFloat radius = dv_dockClassicCornerRadius(pill);
        dv_applyClassicDockFloorGeometry(container, bounds, pill, radius, isDark, style);
    } @catch (id ex) {
    } @finally {
        [CATransaction commit];
        s_in_modern_floor_update = 0;
    }
}

static BOOL dv_hasTrackedDockFloors(void) {
    Class host = dv_hostClass();
    const void *key = (const void *)sel_registerName("dv_liveDockFloors");
    os_unfair_lock_lock(&s_registry_lock);
    NSHashTable<CALayer *> *table = objc_getAssociatedObject(host, key);
    BOOL hasAny = (table != nil && table.count > 0);
    os_unfair_lock_unlock(&s_registry_lock);
    return hasAny;
}

static void dv_refreshLiveDockFloorsOnMainQueue(BOOL hooksActive) {
    NSArray<CALayer *> *floors = nil;
    os_unfair_lock_lock(&s_registry_lock);
    floors = [dv_liveDockFloorsLocked() allObjects];
    os_unfair_lock_unlock(&s_registry_lock);
    for (CALayer *floor in floors) {
        dv_updateDockModernFloorLayer(floor, hooksActive);
    }
}

static void dv_refreshLiveDockFloors(BOOL hooksActive) {
    if (!dv_hasTrackedDockFloors()) {
        return;
    }
    if (!dv_isOnMainQueue()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            dv_refreshLiveDockFloorsOnMainQueue(hooksActive);
        });
        return;
    }
    dv_refreshLiveDockFloorsOnMainQueue(hooksActive);
}

#ifndef DEVITRIFY_TESTING
static void dv_dockAppearanceChangedCallback(CFNotificationCenterRef center,
                                             void *observer,
                                             CFNotificationName name,
                                             const void *object,
                                             CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    dv_refreshLiveDockFloors(!dv_hooksDisabled());
}
#endif

static void dv_installDockAppearanceObserversIfNeeded(void) {
#ifdef DEVITRIFY_TESTING
    return;
#else
    Class host = dv_hostClass();
    if (!host) return;
    const void *obsKey = (const void *)sel_registerName("dv_dockAppearanceObserversInstalled");
    os_unfair_lock_lock(&s_registry_lock);
    BOOL installed = (objc_getAssociatedObject(host, obsKey) != nil);
    if (!installed) {
        objc_setAssociatedObject(host, obsKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    os_unfair_lock_unlock(&s_registry_lock);
    if (installed) return;

    CFNotificationCenterRef dist = CFNotificationCenterGetDistributedCenter();
    if (!dist) return;
    const CFStringRef names[] = {
        CFSTR("AppleInterfaceThemeChangedNotification"),
        CFSTR("AppleReduceDesktopTintingChangedNotification"),
        CFSTR("com.apple.universalaccess.screenGrayscaleDidChange"),
        CFSTR("com.apple.accessibility.api"),
    };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        CFNotificationCenterAddObserver(dist,
                                        (__bridge const void *)host,
                                        dv_dockAppearanceChangedCallback,
                                        names[i],
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }
#endif
}

static IMP s_orig_modernFloor_setFrame = NULL;
static void swizzled_modernFloor_setFrame(CALayer *self, SEL _cmd, CGRect frame) {
    IMP orig = __atomic_load_n(&s_orig_modernFloor_setFrame, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL, CGRect))orig)(self, _cmd, frame);
    }
    dv_trackDockModernFloorLayer(self);
    dv_updateDockModernFloorLayer(self, !dv_hooksDisabled());
    if (!dv_hooksDisabled()) {
        [self setNeedsLayout];
    }
}

static IMP s_orig_modernFloor_layoutSublayers = NULL;
static void swizzled_modernFloor_layoutSublayers(CALayer *self, SEL _cmd) {
    IMP orig = __atomic_load_n(&s_orig_modernFloor_layoutSublayers, __ATOMIC_ACQUIRE);
    if (orig) {
        ((void (*)(id, SEL))orig)(self, _cmd);
    }
    dv_trackDockModernFloorLayer(self);
    dv_updateDockModernFloorLayer(self, !dv_hooksDisabled());
}

static void dv_installDockClassicFloorFix(void) {
#ifdef DEVITRIFY_TESTING
    Class modernFloorCls = s_dv_test_modern_floor_class ?: objc_getClass("_TtC8DockCore16ModernFloorLayer");
#else
    Class modernFloorCls = objc_getClass("_TtC8DockCore16ModernFloorLayer");
#endif
    if (!modernFloorCls) {
        return;
    }
    dv_installDockAppearanceObserversIfNeeded();
    dv_swizzle(modernFloorCls, @selector(setFrame:), (IMP)swizzled_modernFloor_setFrame, &s_orig_modernFloor_setFrame);
    dv_swizzle(modernFloorCls, @selector(layoutSublayers), (IMP)swizzled_modernFloor_layoutSublayers, &s_orig_modernFloor_layoutSublayers);
}

static void dv_refreshLaunchpadRevivedIconsOnMainThread(void) {
    if (!dv_isLaunchpadRevivedProcess()) {
        return;
    }
    BOOL shouldDisable = dv_isSafeBoot() || dv_isSystemDisabledOnDisk() || dv_isProcessBypassedOnDisk();
    dv_setHooksDisabled(shouldDisable);
    dv_healISIconManagerIfNeeded(YES);

#ifdef DEVITRIFY_TESTING
    id app = s_dv_test_use_nsapp_override ? s_dv_test_nsapp_override : NSApp;
#else
    id app = NSApp;
#endif
    if (!app || ![app respondsToSelector:@selector(delegate)]) {
        return;
    }
    @try {
        id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
        SEL sbSel = sel_registerName("springboard");
        SEL clearSel = sel_registerName("clearIconCache");
        if (delegate && [delegate respondsToSelector:sbSel]) {
            id sb = ((id (*)(id, SEL))objc_msgSend)(delegate, sbSel);
            if (sb && [sb respondsToSelector:clearSel]) {
                ((void (*)(id, SEL))objc_msgSend)(sb, clearSel);
            }
        }
    } @catch (id ex) {}
}

static void dv_installHotReloadListenerIfNeeded(void) {
    Class host = dv_hostClass();
    if (!host) return;
    const void *key = (const void *)sel_registerName("dv_installHotReloadListenerIfNeeded");
    os_unfair_lock_lock(&s_registry_lock);
    if (!objc_getAssociatedObject(host, key)) {
        int token = 0;
        uint32_t status = NOTIFY_STATUS_FAILED;
#ifdef DEVITRIFY_TESTING
        if (s_dv_test_notify_register_dispatch) {
            status = (uint32_t)s_dv_test_notify_register_dispatch("com.aotianneo.devitrify.reload", &token, dispatch_get_main_queue(), ^(int t) {
                (void)t;
                dv_performHotReload();
            });
        }
#else
        status = notify_register_dispatch("com.aotianneo.devitrify.reload", &token, dispatch_get_main_queue(), ^(int t) {
            (void)t;
            dv_performHotReload();
        });
#endif
        if (status == NOTIFY_STATUS_OK) {
            objc_setAssociatedObject(host, key, @YES, OBJC_ASSOCIATION_RETAIN);
        }
    }

    if (dv_isLaunchpadRevivedProcess()) {
        const void *lpKey = (const void *)sel_registerName("dv_installLaunchpadIconRefreshListenerIfNeeded");
        if (!objc_getAssociatedObject(host, lpKey)) {
            int lpToken = 0;
            uint32_t lpStatus = NOTIFY_STATUS_FAILED;
#ifdef DEVITRIFY_TESTING
            if (s_dv_test_notify_register_dispatch) {
                lpStatus = (uint32_t)s_dv_test_notify_register_dispatch(DEVITRIFY_REFRESH_ICONS_NOTIFY, &lpToken, dispatch_get_main_queue(), ^(int t) {
                    (void)t;
                    dv_refreshLaunchpadRevivedIconsOnMainThread();
                });
            }
#else
            lpStatus = notify_register_dispatch(DEVITRIFY_REFRESH_ICONS_NOTIFY, &lpToken, dispatch_get_main_queue(), ^(int t) {
                (void)t;
                dv_refreshLaunchpadRevivedIconsOnMainThread();
            });
#endif
            if (lpStatus == NOTIFY_STATUS_OK) {
                objc_setAssociatedObject(host, lpKey, @YES, OBJC_ASSOCIATION_RETAIN);
            }
        }
    }
    os_unfair_lock_unlock(&s_registry_lock);
}

#pragma mark - Constructor

static BOOL dv_isHeadlessDaemonOrHelper(void) {
#ifdef DEVITRIFY_TESTING
    NSString *exe = s_dv_test_exe_path ?: (NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject);
#else
    NSString *exe = NSBundle.mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject;
#endif
    if (!exe.length) return NO;
    if ([exe containsString:@"/usr/libexec/"]) return YES;
    if ([exe containsString:@"/Helpers/chrome_crashpad_handler"]) return YES;
    if ([exe containsString:@"/Helpers/Google Chrome Helper"]) return YES;
    if ([exe containsString:@"/Support/photolibraryd"]) return YES;
    if ([exe containsString:@"/PassKitCore.framework/passd"]) return YES;
    if ([exe containsString:@"/People.framework/peopled"]) return YES;
    if ([exe containsString:@"/CoreServices/diagnostics_agent"]) return YES;
    if ([exe containsString:@"/AXAssetLoader.framework/Support/axassetsd"]) return YES;
    return NO;
}

static void dv_runInitOnMainThread(void) {
    @autoreleasepool {
        // Pre-resolve framework & loader handles BEFORE entering any fault-tolerant guard
        // so neither hook installation nor signal recovery invokes dlopen() under sigsetjmp.
        dv_preResolveFrameworkHandles();

        if (dv_isHeadlessDaemonOrHelper()) {
            dv_setLoaderSystemDisabled(YES);
            dv_restoreAllSwizzlesAndPatches();
            return;
        }

        dv_installHotReloadListenerIfNeeded();
        (void)dv_refreshGlassBlurRadiusCache();

        BOOL isSafeBoot = dv_isSafeBoot();
        BOOL sysDisabled = isSafeBoot || dv_isSystemDisabledOnDisk();
        BOOL procBypassed = dv_isProcessBypassedOnDisk();
        dv_setLoaderSystemDisabled(sysDisabled || procBypassed);

        BOOL hasAppKit = (objc_getClass("NSApplication") != Nil);

        if (sysDisabled || procBypassed) {
            dv_restoreAllSwizzlesAndPatchesWithInline(YES);
            dv_refreshLiveDockFloors(NO);
            if (hasAppKit) {
                dv_syncSolariumInMemoryCaches(NO);
                dv_setAppKitMenuGlassCache(0);
                if (NSApp) {
                    dv_refreshLiveWindows(NO);
                }
            }
            return;
        }

        atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel);
        dv_preloadIconFrameworksIfNeeded(hasAppKit);
        // Refresh cached handles in case frameworks were newly loaded above.
        dv_preResolveFrameworkHandles();

        BOOL ok = dv_runFaultTolerant(^{
            // Preserve already-applied inline patches during hot-reload to avoid unnecessary
            // W^X execute-permission removal on active shared-framework code pages.
            dv_restoreAllSwizzlesAndPatchesWithInline(NO);
            if (hasAppKit) {
                dv_installGlassFilterNeutralization();
                dv_installSplitViewTitlebarAlignmentFix();
                dv_installClassicAppKit();
                dv_installClassicMenuEnforcement();
            }

            dv_installIconJailNeutralization();
            dv_installDockClassicFloorFix();
        });

        // Perform live window refresh outside sigsetjmp/siglongjmp so app notification
        // observers or background thread faults cannot interact with our signal guard.
        if (ok) {
            dv_refreshLiveDockFloors(YES);
            if (hasAppKit && NSApp) {
                dv_refreshLiveWindows(YES);
            }
        }
    }
}

#ifndef DEVITRIFY_TESTING
__attribute__((constructor))
#endif
static void DevitrifyInit(void) {
    if (!dv_isOnMainQueue()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            dv_runInitOnMainThread();
        });
        return;
    }
    dv_runInitOnMainThread();
}
