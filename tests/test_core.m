#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <pthread.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <unistd.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

#ifndef DEVITRIFY_TESTING
#define DEVITRIFY_TESTING 1
#endif

#include "../src/DevitrifyCore.m"

// ============================================================================
// Self-contained test harness (zero external header dependencies)
// ============================================================================

static int g_tests_run = 0;
static int g_tests_failed = 0;
static int g_assertions = 0;
static int g_cur_failed = 0;

#define T_CHECK(cond) do { \
    g_assertions++; \
    if (!(cond)) { \
        fprintf(stderr, "  FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        g_cur_failed++; \
    } \
} while (0)

#define T_EQ_INT(a, b) do { \
    long long _a = (long long)(a), _b = (long long)(b); \
    g_assertions++; \
    if (_a != _b) { \
        fprintf(stderr, "  FAIL %s:%d: %s (%lld) != %s (%lld)\n", __FILE__, __LINE__, #a, _a, #b, _b); \
        g_cur_failed++; \
    } \
} while (0)

#define T_EQ_UINT(a, b) do { \
    unsigned long long _a = (unsigned long long)(a), _b = (unsigned long long)(b); \
    g_assertions++; \
    if (_a != _b) { \
        fprintf(stderr, "  FAIL %s:%d: %s (0x%llx) != %s (0x%llx)\n", __FILE__, __LINE__, #a, _a, #b, _b); \
        g_cur_failed++; \
    } \
} while (0)

#define T_EQ_DBL(a, b, eps) do { \
    double _a = (double)(a), _b = (double)(b); \
    g_assertions++; \
    if (fabs(_a - _b) > (eps)) { \
        fprintf(stderr, "  FAIL %s:%d: %s (%.6f) != %s (%.6f) +/- %.6f\n", __FILE__, __LINE__, #a, _a, #b, _b, (double)(eps)); \
        g_cur_failed++; \
    } \
} while (0)

#define RUN_TEST(fn) do { \
    g_tests_run++; \
    g_cur_failed = 0; \
    @autoreleasepool { \
        dv_test_reset_state(); \
        fn(); \
        dv_test_reset_state(); \
    } \
    if (g_cur_failed == 0) { \
        printf("[PASS] %s\n", #fn); \
    } else { \
        printf("[FAIL] %s (%d failures)\n", #fn, g_cur_failed); \
        g_tests_failed++; \
    } \
} while (0)

// ============================================================================
// Exported fake loader symbols resolved via dlopen(NULL, RTLD_LAZY)
// ============================================================================

static int g_loader_disabled_calls = 0;
static int g_loader_disabled_last = -1;
static const char *g_loader_bypass_cpath = NULL;

__attribute__((visibility("default")))
void devitrify_set_system_disabled(int disabled) {
    g_loader_disabled_calls++;
    g_loader_disabled_last = disabled;
}

__attribute__((visibility("default")))
const char *devitrify_process_bypass_marker_path(void) {
    return g_loader_bypass_cpath;
}

// ============================================================================
// Test dummy host class & state reset
// ============================================================================

@interface DVTestHost : NSObject
@end
@implementation DVTestHost
@end

static NSString *g_temp_root = nil;

static NSString *dv_make_temp_dir(void) {
    char tmpl[] = "/tmp/dv-core-test-XXXXXX";
    char *dir = mkdtemp(tmpl);
    if (!dir) return nil;
    return [NSString stringWithUTF8String:dir];
}

static void dv_remove_temp_dir(NSString *dir) {
    if (!dir.length || ![dir hasPrefix:@"/tmp/dv-core-test-"]) return;
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
}

static int g_notify_register_calls = 0;
static int g_notify_register_status = NOTIFY_STATUS_OK;
static NSString *g_notify_last_name = nil;
static notify_handler_t g_notify_last_block = nil;
static NSMutableArray<NSString *> *g_notify_names = nil;
static NSMutableDictionary<NSString *, notify_handler_t> *g_notify_blocks = nil;

static int dv_stub_notify_register_dispatch(const char *name, int *out_token, dispatch_queue_t queue, notify_handler_t handler) {
    (void)queue;
    g_notify_register_calls++;
    g_notify_last_name = name ? [NSString stringWithUTF8String:name] : nil;
    g_notify_last_block = [handler copy];
    if (!g_notify_names) g_notify_names = [NSMutableArray array];
    if (!g_notify_blocks) g_notify_blocks = [NSMutableDictionary dictionary];
    if (g_notify_last_name) {
        [g_notify_names addObject:g_notify_last_name];
        if (g_notify_last_block) {
            g_notify_blocks[g_notify_last_name] = g_notify_last_block;
        }
    }
    if (out_token) *out_token = 42 + g_notify_register_calls;
    return g_notify_register_status;
}

static int g_reload_dlopen_calls = 0;
static NSString *g_reload_dlopen_last_path = nil;
static int g_reload_dlopen_last_mode = 0;

static void *dv_stub_reload_dlopen(const char *path, int mode) {
    g_reload_dlopen_calls++;
    g_reload_dlopen_last_path = path ? [NSString stringWithUTF8String:path] : nil;
    g_reload_dlopen_last_mode = mode;
    return NULL;
}

static void dv_test_reset_state(void) {
    dv_restoreAllSwizzlesAndPatches();
    objc_removeAssociatedObjects([DVTestHost class]);

    s_dv_test_host_class = [DVTestHost class];
    s_dv_test_install_dir = g_temp_root;
    s_dv_test_loader_handle = NULL;
    s_dv_test_exe_path = nil;
    s_dv_test_bundle_id = nil;
    s_dv_test_trackpad_defaults_class = Nil;
    s_dv_test_launchpad_app_path = nil;
    s_dv_test_launchpad_pinch_override = -1;
    s_dv_test_icon_manager_class = Nil;
    s_dv_test_ifimage_class = Nil;
    s_dv_test_modern_floor_class = Nil;
    s_dv_test_dock_dark_override = -1;
    s_dv_test_dock_reduce_transparency_override = -1;
    s_dv_test_dock_increase_contrast_override = -1;
    s_dv_test_dock_reduce_desktop_tinting_override = -1;
    s_dv_test_status_bar_window_class = Nil;
    s_dv_test_screens = nil;
    s_dv_test_display_id_from_uuid = NULL;
    s_dv_test_use_nsapp_override = NO;
    s_dv_test_nsapp_override = nil;
    s_dv_test_notify_register_dispatch = NULL;
    s_dv_test_reload_dlopen = NULL;
    s_dv_test_pretend_not_main_thread = NO;

    dv_setHooksDisabled(NO);
    s_core_in_solarium_compute_values = 0;
    atomic_store_explicit(&s_blur_radius_cached, 0, memory_order_release);
    atomic_store_explicit(&s_cached_blur_radius, 25.0, memory_order_release);
    atomic_store_explicit(&s_dv_reload_generation, 1, memory_order_release);
    atomic_store_explicit(&s_dv_last_healed_generation, 0, memory_order_release);
    s_icrGlobalConfigClass = Nil;
    s_icrGlobalConfigOffset = -1;
    s_clsMutableLayerStack = Nil;
    s_clsCAFilter = Nil;
    s_in_heal_icon_mgr = 0;
    s_in_isicon_gen_retry = 0;
    s_in_isicon_retry = 0;
    s_in_composite_image_wrap = 0;
    s_in_tile_set_image = 0;
    s_in_modern_floor_update = 0;
    s_in_refresh_statusbar_windows = 0;

    s_orig_boolForKey = NULL;
    s_orig_shadowOptions = NULL;
    s_orig_cgsDisplay_revealedMenuBarHeight = NULL;
    s_orig_screen_layoutMenuBarHeight = NULL;
    s_orig_screen_revealedMenuBarHeight = NULL;
    s_orig_screen_restingMenuBarHeight = NULL;
    s_orig_screen_layoutForcingRevealedMenuBarHeight = NULL;
    s_orig_statusBarWindow_setMenuBarHeight = NULL;
    s_orig_sdf_effect_setKeyColor = NULL;
    s_orig_sdf_effect_setFillColor = NULL;
    s_orig_filterWithType = NULL;
    s_orig_cafilter_setValueForKey = NULL;
    s_orig_setFilters = NULL;
    s_orig_setValueForKeyPath = NULL;
    s_orig_partitionAdapter_dividerWidth = NULL;
    s_orig_scrollView_keyPathsAffectingSeparatorOffset = NULL;
    s_orig_wscc_updateSectionStateIfNeeded = NULL;
    s_orig_splitvc_implClass = NULL;
    s_orig_nsuserdefaults_trackpadAppBrowseEnabled = NULL;
    s_orig_tfCell_resolvedStyleInView = NULL;
    s_orig_tfCell_bezelConfigurationInView = NULL;
    s_orig_cgimage_with_data = NULL;
    s_orig_composite_imageForSize_scale = NULL;
    s_orig_multisized_imageForSize_scale = NULL;
    s_orig_finalizedIconWithDescriptor = NULL;
    s_orig_renderedSystemGlassIcon = NULL;
    s_orig_renderedIcon = NULL;
    s_orig_isCenterPixelTransparent = NULL;
    s_orig_isicon_prepareImages = NULL;
    s_orig_isicon_underscorePrepareImages = NULL;
    s_orig_isicon_generateImageWithDescriptor = NULL;
    s_orig_isicon_imageForDescriptor = NULL;
    s_orig_isicon_imageForDescriptor_short = NULL;
    s_orig_iconAppearance_style = NULL;
    s_orig_iconAppearance_iconDesc = NULL;
    s_orig_iconAppearance_mitigatedDesc = NULL;
    s_orig_tileLayer_setGlassBgStyle = NULL;
    s_orig_tileLayer_setImage2 = NULL;
    s_orig_tileLayer_setImageFilter = NULL;
    s_orig_tileLayer_setImageSDF = NULL;
    s_orig_tileLayer_setImageFilterSDF = NULL;
    s_orig_tileLayer_setReplacementAppImage = NULL;
    s_orig_tileLayer_setReplacementAppImageFilter = NULL;
    s_orig_tileLayer_setReplacementExtraImageFilter = NULL;
    s_orig_modernFloor_setFrame = NULL;
    s_orig_modernFloor_layoutSublayers = NULL;

    g_loader_disabled_calls = 0;
    g_loader_disabled_last = -1;
    g_loader_bypass_cpath = NULL;
    g_notify_register_calls = 0;
    g_notify_register_status = NOTIFY_STATUS_OK;
    g_notify_last_name = nil;
    g_notify_last_block = nil;
    g_notify_names = [NSMutableArray array];
    g_notify_blocks = [NSMutableDictionary dictionary];
    g_reload_dlopen_calls = 0;
    g_reload_dlopen_last_path = nil;
    g_reload_dlopen_last_mode = 0;

    unsetenv("DEVITRIFY_BLUR_RADIUS");
}

static SEL _cmd_dummy(void) {
    return sel_registerName("dv_dummy");
}

// ============================================================================
// CoreGraphics bitmap helpers
// ============================================================================

static CGImageRef dv_create_cgimage_with_block(size_t w, size_t h, void (^drawBlock)(uint8_t *rgba, size_t width, size_t height)) {
    uint8_t *buf = (uint8_t *)calloc(w * h * 4, 1);
    if (!buf) return NULL;
    if (drawBlock) drawBlock(buf, w, h);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    CGImageRef img = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    if (ctx) CGContextRelease(ctx);
    free(buf);
    return img;
}

static void dv_fill_rect_rgba(uint8_t *buf, size_t w, size_t h,
                              size_t x0, size_t y0, size_t rw, size_t rh,
                              uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    for (size_t y = y0; y < y0 + rh && y < h; y++) {
        for (size_t x = x0; x < x0 + rw && x < w; x++) {
            uint8_t *p = buf + (y * w + x) * 4;
            p[0] = (uint8_t)((r * a) / 255);
            p[1] = (uint8_t)((g * a) / 255);
            p[2] = (uint8_t)((b * a) / 255);
            p[3] = a;
        }
    }
}

static NSData *dv_encode_cgimage(CGImageRef cg, CFStringRef uti) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, uti, 1, NULL);
    if (!dst) return nil;
    CGImageDestinationAddImage(dst, cg, NULL);
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst);
    return ok ? data : nil;
}

static void dv_read_pixel(CGImageRef cg, size_t x, size_t y, uint8_t outRGBA[4]) {
    memset(outRGBA, 0, 4);
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (x >= w || y >= h) return;
    uint8_t *buf = (uint8_t *)calloc(w * h * 4, 1);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
        CGContextRelease(ctx);
        memcpy(outRGBA, buf + (y * w + x) * 4, 4);
    }
    free(buf);
}

// ============================================================================
// Fake ObjC classes for hermetic swizzle & AppKit/CoreUI/IconServices tests
// ============================================================================

@interface DVSwizzleBase : NSObject
- (NSInteger)computeValue:(NSInteger)x;
- (NSString *)inheritedTag;
- (NSString *)unswizzledBaseMethod;
+ (NSString *)classTag;
@end

@implementation DVSwizzleBase
- (NSInteger)computeValue:(NSInteger)x { return x + 10; }
- (NSString *)inheritedTag { return @"base-inherited"; }
- (NSString *)unswizzledBaseMethod { return @"base-only"; }
+ (NSString *)classTag { return @"base-class"; }
@end

@interface DVSwizzleChild : DVSwizzleBase
- (NSString *)childOnlyMethod;
@end

@implementation DVSwizzleChild
- (NSString *)childOnlyMethod { return @"child-only"; }
@end

static IMP g_swizzle_orig_compute = NULL;
static NSInteger dv_test_swizzled_compute_v1(id self, SEL _cmd, NSInteger x) {
    NSInteger base = g_swizzle_orig_compute ? ((NSInteger (*)(id, SEL, NSInteger))g_swizzle_orig_compute)(self, _cmd, x) : 0;
    return base + 100;
}
static NSInteger dv_test_swizzled_compute_v2(id self, SEL _cmd, NSInteger x) {
    NSInteger base = g_swizzle_orig_compute ? ((NSInteger (*)(id, SEL, NSInteger))g_swizzle_orig_compute)(self, _cmd, x) : 0;
    return base + 200;
}

static IMP g_swizzle_orig_classTag = NULL;
static NSString *dv_test_swizzled_classTag_v1(id self, SEL _cmd) {
    NSString *orig = g_swizzle_orig_classTag ? ((NSString *(*)(id, SEL))g_swizzle_orig_classTag)(self, _cmd) : @"";
    return [orig stringByAppendingString:@"-v1"];
}
static NSString *dv_test_swizzled_classTag_v2(id self, SEL _cmd) {
    NSString *orig = g_swizzle_orig_classTag ? ((NSString *(*)(id, SEL))g_swizzle_orig_classTag)(self, _cmd) : @"";
    return [orig stringByAppendingString:@"-v2"];
}

static IMP g_swizzle_orig_inherited = NULL;
static NSString *dv_test_swizzled_inherited(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @"swizzled-inherited";
}

// Menu bar fake display/screen
@interface DVFakeDisplay : NSObject
@property (nonatomic) NSRect notchFrame;
@end
@implementation DVFakeDisplay
@end

@interface DVFakeScreen : NSObject
@property (nonatomic) NSRect _notchFrame;
@end
@implementation DVFakeScreen
@end

@interface DVFakePlainScreen : NSObject
@end
@implementation DVFakePlainScreen
@end

static CGFloat g_fake_menubar_h = 0.0;
static CGFloat dv_fake_orig_menubar_h(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return g_fake_menubar_h;
}

static NSUInteger dv_fake_orig_shadowOptions(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 7;
}

// Filter / SDF effect / Layer fakes
@interface DVFakeFilter : NSObject
@property (nonatomic, copy) NSString *type;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *props;
@end
@implementation DVFakeFilter
- (instancetype)initWithType:(NSString *)t {
    self = [super init];
    if (self) {
        _type = [t copy];
        _props = [NSMutableDictionary dictionary];
    }
    return self;
}
- (id)valueForKey:(NSString *)key {
    if ([key isEqualToString:@"type"]) return self.type;
    return self.props[key];
}
- (void)setValue:(id)value forKey:(NSString *)key {
    if ([key isEqualToString:@"type"]) {
        self.type = value;
        return;
    }
    if (value) self.props[key] = value;
    else [self.props removeObjectForKey:key];
}
@end

@interface DVThrowingFilter : NSObject
@end
@implementation DVThrowingFilter
- (id)valueForKey:(NSString *)key {
    (void)key;
    @throw [NSException exceptionWithName:@"DVTestEx" reason:@"boom" userInfo:nil];
}
@end

static id dv_fake_orig_filterWithType(id self, SEL _cmd, NSString *type) {
    (void)self; (void)_cmd;
    return [[DVFakeFilter alloc] initWithType:type];
}

static NSString *g_fake_cafilter_last_key = nil;
static id g_fake_cafilter_last_val = nil;
static void dv_fake_orig_cafilter_setValue(id self, SEL _cmd, id val, NSString *key) {
    (void)_cmd;
    g_fake_cafilter_last_key = key;
    g_fake_cafilter_last_val = val;
    [(DVFakeFilter *)self setValue:val forKey:key];
}

static NSArray *g_fake_setFilters_last = nil;
static void dv_fake_orig_setFilters(id self, SEL _cmd, NSArray *filters) {
    (void)self; (void)_cmd;
    g_fake_setFilters_last = filters;
}

static NSString *g_fake_kvp_last_path = nil;
static id g_fake_kvp_last_val = nil;
static void dv_fake_orig_setValueForKeyPath(id self, SEL _cmd, id val, NSString *kp) {
    (void)self; (void)_cmd;
    g_fake_kvp_last_path = kp;
    g_fake_kvp_last_val = val;
}

static CGColorRef g_sdf_last_key_color = NULL;
static CGColorRef g_sdf_last_fill_color = NULL;
static void dv_fake_orig_setKeyColor(id self, SEL _cmd, CGColorRef c) {
    (void)self; (void)_cmd;
    g_sdf_last_key_color = c;
}
static void dv_fake_orig_setFillColor(id self, SEL _cmd, CGColorRef c) {
    (void)self; (void)_cmd;
    g_sdf_last_fill_color = c;
}

// SplitView / WSCC / TextFieldCell fakes
@interface DVFakeSplitView : NSObject
@property (nonatomic) CGFloat thickness;
@property (nonatomic) NSInteger lastIndex;
@property (nonatomic) int calls;
- (CGFloat)_dividerThicknessForDividerAtIndex:(NSInteger)idx;
@end
@implementation DVFakeSplitView
- (CGFloat)_dividerThicknessForDividerAtIndex:(NSInteger)idx {
    self.calls++;
    self.lastIndex = idx;
    return self.thickness;
}
@end

@interface DVFakePartitionAdapter : NSObject
@property (nonatomic, strong) DVFakeSplitView *splitView;
@property (nonatomic) NSInteger splitViewDividerIndex;
@end
@implementation DVFakePartitionAdapter
@end

static CGFloat dv_fake_orig_dividerWidth(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 9.0;
}

static NSSet<NSString *> *dv_fake_orig_keyPaths(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return [NSSet setWithObjects:@"safeAreaRect", @"customOrigKey", nil];
}

@interface DVFakeTrackingAdapter : NSObject
@property (nonatomic) CGFloat separatorOffset;
@end
@implementation DVFakeTrackingAdapter
@end

@interface DVFakeWSCC : NSObject
@property (nonatomic, strong) DVFakeTrackingAdapter *scrollViewTrackingAdapter;
@property (nonatomic) CGFloat separatorOffset;
@property (nonatomic) int origUpdateCalls;
@end
@implementation DVFakeWSCC
@end

static void dv_fake_orig_wscc_update(id self, SEL _cmd) {
    (void)_cmd;
    ((DVFakeWSCC *)self).origUpdateCalls++;
}

static Class g_fake_splitvc_ret_class = Nil;
static Class dv_fake_orig_splitvc_implClass(id self, SEL _cmd, id vc) {
    (void)self; (void)_cmd; (void)vc;
    return g_fake_splitvc_ret_class;
}

@interface DVTrackingTextField : NSTextField
@property (nonatomic) int invalidateCalls;
@property (nonatomic) int setNeedsLayoutCalls;
@property (nonatomic) int setNeedsDisplayCalls;
@end
@implementation DVTrackingTextField
- (void)invalidateIntrinsicContentSize {
    self.invalidateCalls++;
    [super invalidateIntrinsicContentSize];
}
- (void)setNeedsLayout:(BOOL)needsLayout {
    if (needsLayout) self.setNeedsLayoutCalls++;
    [super setNeedsLayout:needsLayout];
}
- (void)setNeedsDisplay:(BOOL)needsDisplay {
    if (needsDisplay) self.setNeedsDisplayCalls++;
    [super setNeedsDisplay:needsDisplay];
}
@end

@interface DVMutatingSubview : NSView
@property (nonatomic) BOOL mutated;
@end
@implementation DVMutatingSubview
- (void)setNeedsLayout:(BOOL)needsLayout {
    [super setNeedsLayout:needsLayout];
    if (needsLayout && !self.mutated && self.superview) {
        self.mutated = YES;
        // Mutate parent's subviews during dv_refreshSubviewsRecursively enumeration
        NSView *extra = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
        [self.superview addSubview:extra];
    }
}
@end

@interface DVFakeTextFieldCell : NSTextFieldCell
@property (nonatomic) NSInteger borderShape;
@end
@implementation DVFakeTextFieldCell
@end

@interface DVFakeBezelConfig : NSObject
@property (nonatomic) NSInteger borderShape;
@property (nonatomic) NSInteger style;
@end
@implementation DVFakeBezelConfig
@end

static NSInteger g_fake_tf_style = 0;
static NSInteger dv_fake_orig_tf_resolvedStyle(id self, SEL _cmd, NSView *v) {
    (void)self; (void)_cmd; (void)v;
    return g_fake_tf_style;
}

static DVFakeBezelConfig *g_fake_tf_bezel_cfg = nil;
static id dv_fake_orig_tf_bezelConfig(id self, SEL _cmd, NSView *v) {
    (void)self; (void)_cmd; (void)v;
    return g_fake_tf_bezel_cfg;
}

// IconServices / CoreUI / IconRendering / Dock TileLayer fakes
@interface DVFakeIFImage : NSObject
@property (nonatomic) size_t width;
@property (nonatomic) size_t height;
@property (nonatomic) double scale;
- (instancetype)initWithCGImage:(CGImageRef)cg scale:(double)scale;
@end
@implementation DVFakeIFImage
- (instancetype)initWithCGImage:(CGImageRef)cg scale:(double)scale {
    self = [super init];
    if (self) {
        _width = cg ? CGImageGetWidth(cg) : 0;
        _height = cg ? CGImageGetHeight(cg) : 0;
        _scale = scale;
    }
    return self;
}
@end

@interface DVFakeNamedImage : NSObject {
    CGImageRef _cg;
}
- (instancetype)initWithCGImage:(CGImageRef)cg;
- (CGImageRef)image;
@end
@implementation DVFakeNamedImage
- (instancetype)initWithCGImage:(CGImageRef)cg {
    self = [super init];
    if (self) _cg = cg ? CGImageRetain(cg) : NULL;
    return self;
}
- (void)dealloc {
    if (_cg) CGImageRelease(_cg);
}
- (CGImageRef)image { return _cg; }
@end

@interface DVFakeMultisizedResource : NSObject
@property (nonatomic, strong) DVFakeNamedImage *namedImg;
- (id)_lookupForSize:(CGSize)size scale:(double)scale;
@end
@implementation DVFakeMultisizedResource
- (id)_lookupForSize:(CGSize)size scale:(double)scale {
    (void)size; (void)scale;
    return self.namedImg;
}
@end

static int g_fake_multisized_orig_calls = 0;
static id dv_fake_orig_multisized(id self, SEL _cmd, CGSize size, double scale) {
    (void)self; (void)_cmd; (void)size; (void)scale;
    g_fake_multisized_orig_calls++;
    return @"orig-multisized";
}

@interface DVFakeWrappedResource : NSObject
@property (nonatomic) int calls;
- (id)imageForSize:(CGSize)size scale:(CGFloat)scale;
@end
@implementation DVFakeWrappedResource
- (id)imageForSize:(CGSize)size scale:(CGFloat)scale {
    (void)size; (void)scale;
    self.calls++;
    return @"wrapped-img";
}
@end

@interface DVFakeCompositeResource : NSObject
@property (nonatomic, strong) id wrappedResource;
- (id)imageForSize:(CGSize)size scale:(CGFloat)scale;
@end
@implementation DVFakeCompositeResource
- (id)imageForSize:(CGSize)size scale:(CGFloat)scale {
    return swizzled_composite_imageForSize_scale(self, _cmd, size, scale);
}
@end

static int g_fake_composite_orig_calls = 0;
static id dv_fake_orig_composite(id self, SEL _cmd, CGSize size, CGFloat scale) {
    (void)self; (void)_cmd; (void)size; (void)scale;
    g_fake_composite_orig_calls++;
    return @"orig-composite";
}

static int g_fake_cgimage_orig_calls = 0;
static CGImageRef g_fake_cgimage_orig_ret = NULL;
static CGImageRef dv_fake_orig_cgimage(id self, SEL _cmd, NSData *data, void *info) {
    (void)self; (void)_cmd; (void)data; (void)info;
    g_fake_cgimage_orig_calls++;
    return g_fake_cgimage_orig_ret;
}

typedef struct {
    uint8_t header[0x28];
    uint64_t steps;
} DVFakeGlobalConfigStruct;

@interface DVFakeICRGlobalConfig : NSObject {
@public
    DVFakeGlobalConfigStruct globalConfiguration;
}
@end
@implementation DVFakeICRGlobalConfig
- (instancetype)init {
    self = [super init];
    if (self) {
        memset(&globalConfiguration, 0, sizeof(globalConfiguration));
        globalConfiguration.steps = 0xfffULL;
    }
    return self;
}
@end

@interface DVFakeICRDescriptor : NSObject <NSCopying>
@property (nonatomic) CGSize size;
@property (nonatomic) NSInteger scale;
@property (nonatomic) BOOL forceClearBackground;
@end
@implementation DVFakeICRDescriptor
- (id)copyWithZone:(NSZone *)zone {
    DVFakeICRDescriptor *c = [[[self class] allocWithZone:zone] init];
    c.size = self.size;
    c.scale = self.scale;
    c.forceClearBackground = self.forceClearBackground;
    return c;
}
@end

@interface DVFakeNonCopyingDescriptor : NSObject
@property (nonatomic) CGSize size;
@property (nonatomic) NSInteger scale;
@property (nonatomic) BOOL forceClearBackground;
@end
@implementation DVFakeNonCopyingDescriptor
@end

@interface DVFakeICRFinalizedIcon : NSObject
@property (nonatomic) size_t pxW;
@property (nonatomic) size_t pxH;
@property (nonatomic) BOOL forceClear;
@property (nonatomic) BOOL isTypeB;
@end
@implementation DVFakeICRFinalizedIcon
@end

@interface DVFakeLayerStack : NSObject
@property (nonatomic) BOOL isTypeB;
@property (nonatomic) int finalizeCalls;
@end
@implementation DVFakeLayerStack
@end

static id dv_fake_orig_finalizedIcon(id self, SEL _cmd, id desc, NSError **err) {
    (void)_cmd; (void)err;
    DVFakeLayerStack *stack = (DVFakeLayerStack *)self;
    CGSize sz = ((CGSize (*)(id, SEL))objc_msgSend)(desc, @selector(size));
    NSInteger sc = ((NSInteger (*)(id, SEL))objc_msgSend)(desc, @selector(scale));
    BOOL fc = [desc forceClearBackground];
    stack.finalizeCalls++;
    DVFakeICRFinalizedIcon *fin = [DVFakeICRFinalizedIcon new];
    fin.pxW = (size_t)lrint(sz.width * (double)MAX(sc, 1));
    fin.pxH = (size_t)lrint(sz.height * (double)MAX(sc, 1));
    fin.forceClear = fc;
    fin.isTypeB = stack.isTypeB;
    return fin;
}

static uint64_t g_fake_render_last_steps = 0;
static int g_fake_render_calls = 0;
static CGImageRef dv_fake_orig_renderedSysGlass(id self, SEL _cmd, id cfg) {
    (void)_cmd;
    g_fake_render_calls++;
    DVFakeICRFinalizedIcon *fin = (DVFakeICRFinalizedIcon *)self;
    if (cfg && [cfg isKindOfClass:[DVFakeICRGlobalConfig class]]) {
        g_fake_render_last_steps = ((DVFakeICRGlobalConfig *)cfg)->globalConfiguration.steps;
    }
    size_t w = MAX(fin.pxW, (size_t)16);
    size_t h = MAX(fin.pxH, (size_t)16);
    CGImageRef img = dv_create_cgimage_with_block(w, h, ^(uint8_t *rgba, size_t bw, size_t bh) {
        if (fin.isTypeB) {
            // Mostly white centered glyph -> Type B (shouldStrip == NO)
            size_t m = bw / 5;
            dv_fill_rect_rgba(rgba, bw, bh, m, m, bw - 2 * m, bh - 2 * m, 245, 245, 245, 255);
        } else {
            // Centered colored glyph occupying ~60% of canvas -> Type A (shouldStrip == YES, scale ~1.38)
            size_t side = (size_t)lrint((double)bw * 0.60);
            size_t off = (bw - side) / 2;
            dv_fill_rect_rgba(rgba, bw, bh, off, off, side, side, 20, 140, 240, 255);
        }
    });
    return img ? (CGImageRef)CFAutorelease(img) : NULL;
}

@interface DVFakeISImageDescriptor : NSObject
@property (nonatomic) NSInteger appearance;
@property (nonatomic) NSInteger appearanceVariant;
@property (nonatomic) NSUInteger background;
@property (nonatomic) BOOL templateVariant;
@end
@implementation DVFakeISImageDescriptor
@end

@interface DVFakeISImage : NSObject
@property (nonatomic) BOOL placeholder;
@end
@implementation DVFakeISImage
@end

@interface DVFakeStoreIndex : NSObject
@property (nonatomic, strong) NSURL *indexFileURL;
@property (nonatomic) int invalidateCalls;
- (void)invalidate;
@end
@implementation DVFakeStoreIndex
- (void)invalidate {
    self.invalidateCalls++;
}
@end

@interface DVFakeIconCache : NSObject
@property (nonatomic, strong) NSURL *cacheURL;
@property (nonatomic, strong) DVFakeStoreIndex *storeIndex;
@property (nonatomic) int clearCalls;
- (void)clear;
@end
@implementation DVFakeIconCache
- (void)clear {
    self.clearCalls++;
}
@end

static id g_fake_icon_mgr_singleton = nil;
static int g_fake_icon_mgr_shared_calls = 0;
@interface DVFakeISIconManager : NSObject
@property (nonatomic, strong) DVFakeIconCache *iconCache;
@property (nonatomic) int initCalls;
+ (id)sharedInstance;
- (id)_init;
@end
@implementation DVFakeISIconManager
+ (id)sharedInstance {
    g_fake_icon_mgr_shared_calls++;
    return g_fake_icon_mgr_singleton;
}
- (id)_init {
    self.initCalls++;
    return self;
}
@end

@interface DVFakeISIcon : NSObject
@property (nonatomic) int prepareCalls;
@property (nonatomic) int underscorePrepareCalls;
@property (nonatomic) int failCountRemaining;
- (void)prepareImagesForImageDescriptors:(NSArray *)descs;
- (void)_prepareImagesForImageDescriptors:(NSArray *)descs;
@end
@implementation DVFakeISIcon
- (void)prepareImagesForImageDescriptors:(NSArray *)descs {
    (void)descs;
    self.prepareCalls++;
}
- (void)_prepareImagesForImageDescriptors:(NSArray *)descs {
    (void)descs;
    self.underscorePrepareCalls++;
}
@end

@interface DVFakeISIconPublicOnly : NSObject
@property (nonatomic) int prepareCalls;
@property (nonatomic) int failCountRemaining;
- (void)prepareImagesForImageDescriptors:(NSArray *)descs;
@end
@implementation DVFakeISIconPublicOnly
- (void)prepareImagesForImageDescriptors:(NSArray *)descs {
    (void)descs;
    self.prepareCalls++;
}
@end

static int g_fake_isicon_prep_orig = 0;
static void dv_fake_orig_isicon_prep(id self, SEL _cmd, NSArray *descs) {
    (void)self; (void)_cmd; (void)descs;
    g_fake_isicon_prep_orig++;
}

static id dv_fake_orig_isicon_fetch(id self, SEL _cmd, id desc) {
    (void)_cmd; (void)desc;
    DVFakeISIcon *ic = (DVFakeISIcon *)self;
    DVFakeISImage *img = [DVFakeISImage new];
    if (ic.failCountRemaining > 0) {
        ic.failCountRemaining--;
        img.placeholder = YES;
    } else {
        img.placeholder = NO;
    }
    return img;
}

static id dv_fake_orig_isicon_public_fetch(id self, SEL _cmd, id desc) {
    (void)_cmd; (void)desc;
    DVFakeISIconPublicOnly *ic = (DVFakeISIconPublicOnly *)self;
    DVFakeISImage *img = [DVFakeISImage new];
    if (ic.failCountRemaining > 0) {
        ic.failCountRemaining--;
        img.placeholder = YES;
    } else {
        img.placeholder = NO;
    }
    return img;
}

@interface DVFakeIconAppearance : NSObject
@property (nonatomic, strong) DVFakeISImageDescriptor *desc;
@end
@implementation DVFakeIconAppearance
@end

static NSUInteger g_fake_appearance_style_ret = 3;
static NSUInteger dv_fake_orig_appearance_style(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return g_fake_appearance_style_ret;
}
static id dv_fake_orig_appearance_desc(id self, SEL _cmd) {
    (void)_cmd;
    return ((DVFakeIconAppearance *)self).desc;
}

@interface DVFakeTileLayer : NSObject {
@public
    CGImageRef reenterImg;
}
@property (nonatomic, strong) CALayer *imageLayer;
@property (nonatomic) int removeReplacementCalls;
@property (nonatomic) BOOL triggerReentry;
- (void)_removeReplacementAppImage;
@end
@implementation DVFakeTileLayer
- (instancetype)init {
    self = [super init];
    if (self) _imageLayer = [CALayer layer];
    return self;
}
- (void)_removeReplacementAppImage {
    self.removeReplacementCalls++;
    if (self.triggerReentry && reenterImg) {
        swizzled_tileLayer_setImageSDF(self, _cmd_dummy(), reenterImg, 4, nil);
    }
}
@end

static NSUInteger g_tile_last_style = 999;
static int g_tile_orig_calls = 0;
static void dv_fake_orig_tile_setGlass(id self, SEL _cmd, NSUInteger style) {
    (void)self; (void)_cmd;
    g_tile_last_style = style;
    g_tile_orig_calls++;
}
static void dv_fake_orig_tile_setImage2(id self, SEL _cmd, CGImageRef img, NSUInteger style) {
    (void)self; (void)_cmd; (void)img;
    g_tile_last_style = style;
    g_tile_orig_calls++;
}
static void dv_fake_orig_tile_setImageFilter(id self, SEL _cmd, CGImageRef img, NSUInteger style, id filter) {
    (void)self; (void)_cmd; (void)img; (void)filter;
    g_tile_last_style = style;
    g_tile_orig_calls++;
}
static void dv_fake_orig_tile_setImageSDF(id self, SEL _cmd, CGImageRef img, NSUInteger style, id sdf) {
    (void)self; (void)_cmd; (void)img; (void)sdf;
    g_tile_last_style = style;
    g_tile_orig_calls++;
}
static void dv_fake_orig_tile_setImageFilterSDF(id self, SEL _cmd, CGImageRef img, NSUInteger style, id filter, id sdf) {
    (void)self; (void)_cmd; (void)img; (void)filter; (void)sdf;
    g_tile_last_style = style;
    g_tile_orig_calls++;
}
static void dv_fake_orig_tile_setReplacement(id self, SEL _cmd, CGImageRef img, NSUInteger style) {
    (void)self; (void)_cmd; (void)img;
    g_tile_last_style = style;
    g_tile_orig_calls++;
}
static void dv_fake_orig_tile_setReplacementFilter(id self, SEL _cmd, CGImageRef img, NSUInteger style, id filter) {
    (void)self; (void)_cmd; (void)img; (void)filter;
    g_tile_last_style = style;
    g_tile_orig_calls++;
}

static BOOL g_fake_orig_boolForKey_val = YES;
static BOOL dv_fake_orig_boolForKey(id self, SEL _cmd, NSString *key) {
    (void)self; (void)_cmd; (void)key;
    return g_fake_orig_boolForKey_val;
}

static BOOL dv_fake_orig_center_transparent(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

// Background-thread signal chaining helper
static _Atomic int g_chained_trap_count = 0;
static void dv_test_chained_trap_handler(int sig, siginfo_t *info, void *uap) {
    (void)sig; (void)info; (void)uap;
    atomic_fetch_add_explicit(&g_chained_trap_count, 1, memory_order_acq_rel);
}

typedef struct {
    dispatch_semaphore_t readySem;
    dispatch_semaphore_t doneSem;
} DVTrapThreadCtx;

static void *dv_bg_trap_thread(void *arg) {
    DVTrapThreadCtx *ctx = (DVTrapThreadCtx *)arg;
    dispatch_semaphore_wait(ctx->readySem, DISPATCH_TIME_FOREVER);
    raise(SIGTRAP);
    dispatch_semaphore_signal(ctx->doneSem);
    return NULL;
}

// ============================================================================
// Test cases
// ============================================================================

static void test_env_loader_disk_sanitize_and_headless(void) {
    T_CHECK(dv_isSafeBoot() == NO);
    T_CHECK(dv_hostClass() == [DVTestHost class]);

    // P1-2 regression: production host class is anchored stably on NSObject
    s_dv_test_host_class = Nil;
    T_CHECK(dv_hostClass() == objc_getClass("NSObject"));
    s_dv_test_host_class = [DVTestHost class];

    // Loader absent path
    s_dv_test_loader_handle = NULL;
    dv_setLoaderSystemDisabled(YES);
    T_CHECK(dv_hooksDisabled() == YES);
    T_EQ_INT(g_loader_disabled_calls, 0);
    dv_setLoaderSystemDisabled(NO);
    T_CHECK(dv_hooksDisabled() == NO);

    // Loader present via dlopen(NULL) -> calls exported test symbols
    void *selfHandle = dlopen(NULL, RTLD_LAZY);
    T_CHECK(selfHandle != NULL);
    s_dv_test_loader_handle = selfHandle;
    dv_setLoaderSystemDisabled(YES);
    T_EQ_INT(g_loader_disabled_calls, 1);
    T_EQ_INT(g_loader_disabled_last, 1);
    dv_setLoaderSystemDisabled(NO);
    T_EQ_INT(g_loader_disabled_calls, 2);
    T_EQ_INT(g_loader_disabled_last, 0);

    NSString *customBypass = [g_temp_root stringByAppendingPathComponent:@"custom-loader.bypass"];
    g_loader_bypass_cpath = customBypass.UTF8String;
    T_CHECK([dv_processBypassMarkerPath() isEqualToString:customBypass]);

    // P1-9 regression: unified sanitization contract matching loader.c & reload.c
    T_CHECK([dv_sanitizeExeName(@"Google Chrome") isEqualToString:@"Google_Chrome"]);
    T_CHECK([dv_sanitizeExeName(@"System Settings") isEqualToString:@"System_Settings"]);
    T_CHECK([dv_sanitizeExeName(@"foo/bar:baz@1.2-3_4") isEqualToString:@"foo_bar_baz_1.2-3_4"]);
    T_CHECK([dv_sanitizeExeName(@"") isEqualToString:@"unknown"]);
    T_CHECK([dv_sanitizeExeName(nil) isEqualToString:@"unknown"]);
    T_CHECK([dv_sanitizeExeName(@".") isEqualToString:@"unknown"]);
    T_CHECK([dv_sanitizeExeName(@"..") isEqualToString:@"unknown"]);

    // Fallback path without loader sanitizes spaces to '_'
    s_dv_test_loader_handle = NULL;
    s_dv_test_exe_path = @"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
    NSString *sanitizedBypass = [g_temp_root stringByAppendingPathComponent:@"crash-bypass/Google_Chrome.bypass"];
    T_CHECK([dv_processBypassMarkerPath() isEqualToString:sanitizedBypass]);

    // Disk disabled & bypass marker roundtrip (including async-signal-safe writer)
    s_dv_test_exe_path = @"/tmp/dv_unit_app";
    T_CHECK(dv_isSystemDisabledOnDisk() == NO);
    T_CHECK([@"1" writeToFile:DEVITRIFY_DISABLED_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    T_CHECK(dv_isSystemDisabledOnDisk() == YES);
    [NSFileManager.defaultManager removeItemAtPath:DEVITRIFY_DISABLED_PATH error:nil];
    T_CHECK(dv_isSystemDisabledOnDisk() == NO);

    T_CHECK(dv_isProcessBypassedOnDisk() == NO);
    dv_markProcessBypassedOnDisk(SIGSEGV);
    T_CHECK(dv_isProcessBypassedOnDisk() == YES);
    NSString *markerContent = [NSString stringWithContentsOfFile:dv_processBypassMarkerPath()
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
    NSString *expectedContent = [NSString stringWithFormat:@"signal=%d pid=%d\n", SIGSEGV, getpid()];
    T_CHECK([markerContent isEqualToString:expectedContent]);
    [NSFileManager.defaultManager removeItemAtPath:dv_processBypassMarkerPath() error:nil];

    // Headless daemon/helper denylist coverage
    NSArray<NSString *> *headless = @[
        @"/usr/libexec/sharingd",
        @"/Applications/Chrome.app/Contents/Helpers/chrome_crashpad_handler",
        @"/Applications/Chrome.app/Contents/Helpers/Google Chrome Helper",
        @"/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/Support/photolibraryd",
        @"/System/Library/PrivateFrameworks/PassKitCore.framework/passd",
        @"/System/Library/PrivateFrameworks/People.framework/peopled",
        @"/System/Library/CoreServices/diagnostics_agent",
        @"/System/Library/PrivateFrameworks/AXAssetLoader.framework/Support/axassetsd",
    ];
    for (NSString *p in headless) {
        s_dv_test_exe_path = p;
        T_CHECK(dv_isHeadlessDaemonOrHelper() == YES);
    }
    s_dv_test_exe_path = @"/Applications/Finder.app/Contents/MacOS/Finder";
    T_CHECK(dv_isHeadlessDaemonOrHelper() == NO);
    s_dv_test_exe_path = @"";
    T_CHECK(dv_isHeadlessDaemonOrHelper() == NO);

    // P2-6 regression: non-AppKit non-icon processes do not preload heavy icon frameworks
    s_dv_test_exe_path = @"/usr/bin/ls";
    T_CHECK(dv_shouldPreloadIconFrameworks(NO) == NO);
    T_CHECK(dv_shouldPreloadIconFrameworks(YES) == YES);
    s_dv_test_exe_path = @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock";
    T_CHECK(dv_shouldPreloadIconFrameworks(NO) == YES);
    s_dv_test_exe_path = @"/System/Library/CoreServices/iconservicesagent";
    T_CHECK(dv_shouldPreloadIconFrameworks(NO) == YES);
}

static uint32_t dv_encode_adrp(uint32_t reg, int32_t pageDelta) {
    uint32_t u = (uint32_t)pageDelta;
    uint32_t immlo = u & 0x3U;
    uint32_t immhi = (u >> 2) & 0x7ffffU;
    return 0x90000000U | (immlo << 29) | (immhi << 5) | (reg & 0x1fU);
}

static uint32_t dv_encode_add_imm(uint32_t reg, uint32_t imm12, uint32_t shift12) {
    return 0x91000000U | ((shift12 & 1U) << 22) | ((imm12 & 0xfffU) << 10) | ((reg & 0x1fU) << 5) | (reg & 0x1fU);
}

static void test_arm64_decode_page_range_got_and_spotlight_patch(void) {
    // P0-3 regression: multi-page range calculation for cross-page 8-byte patch
    vm_size_t psz = dv_pageSize();
    vm_address_t pStart = 0;
    vm_size_t pLen = 0;
    dv_pageRange((uintptr_t)(psz * 10 + psz - 4), 8, &pStart, &pLen);
    T_EQ_UINT(pStart, psz * 10);
    T_EQ_UINT(pLen, psz * 2);
    dv_pageRange((uintptr_t)(psz * 10 + 0x10), 8, &pStart, &pLen);
    T_EQ_UINT(pStart, psz * 10);
    T_EQ_UINT(pLen, psz);

    uint32_t insns[2];
    uint64_t pcPage = ((uint64_t)(uintptr_t)insns) & ~0xfffULL;

    // Positive page delta
    insns[0] = dv_encode_adrp(0, 3);
    insns[1] = dv_encode_add_imm(0, 0x123, 0);
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 0), pcPage + 3ULL * 0x1000ULL + 0x123ULL);

    // Negative page delta (UBSan-clean unsigned shift)
    insns[0] = dv_encode_adrp(17, -2);
    insns[1] = dv_encode_add_imm(17, 0x456, 0);
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 17), pcPage - 2ULL * 0x1000ULL + 0x456ULL);

    // Zero page delta on x22
    insns[0] = dv_encode_adrp(22, 0);
    insns[1] = dv_encode_add_imm(22, 0x0, 0);
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 22), pcPage);

    // Reject mismatched register / wrong opcode / invalid reg
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 2), 0);
    T_EQ_UINT(dv_decodeAdrpAdd(NULL, 0), 0);
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 32), 0);
    insns[0] = 0xd503201fU;
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 22), 0);
    insns[0] = dv_encode_adrp(2, 1);
    insns[1] = 0xd503201fU;
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 2), 0);

    // P2-5 regression: ADD with sh=1 (LSL #12) is now strictly rejected (returns 0)
    insns[0] = dv_encode_adrp(0, 1);
    insns[1] = dv_encode_add_imm(0, 0x10, 1);
    T_EQ_UINT(dv_decodeAdrpAdd(insns, 0), 0);

    // Pointer strip & sign
    T_EQ_UINT(dv_stripFnPtr(NULL), 0);
    void *fakeFn = (void *)0x0000000100004120ULL;
    void *pacLike = (void *)0xA512000100004120ULL;
    T_EQ_UINT(dv_stripFnPtr(pacLike), (uintptr_t)fakeFn);
    void *signedPtr = dv_signAuthGotSlot(fakeFn, &fakeFn);
    T_EQ_UINT(dv_stripFnPtr(signedPtr), (uintptr_t)fakeFn);

    // dv_writeGotSlot on a read-only (__DATA_CONST-like) mmap page restores VM_PROT_READ!
    dv_writeGotSlot(NULL, fakeFn, NO);
    dv_dyld_dynamic_interpose(NULL, NULL, 0);

    size_t pageSz = (size_t)psz;
    uint8_t *roPage = (uint8_t *)mmap(NULL, pageSz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    T_CHECK(roPage != MAP_FAILED);
    if (roPage != MAP_FAILED) {
        void **roSlot = (void **)(roPage + 0x40);
        void *origPtr = (void *)0x0000000100022220ULL;
        void *newPtr  = (void *)0x0000000100033330ULL;
        *roSlot = origPtr;
        T_EQ_INT(mprotect(roPage, pageSz, PROT_READ), 0);

        dv_writeGotSlot(roSlot, newPtr, YES);
        T_CHECK(*roSlot == newPtr);
        vm_prot_t curProt = 0;
        T_CHECK(dv_queryRegionProtection((uintptr_t)roSlot, sizeof(void *), &curProt));
        T_CHECK((curProt & VM_PROT_WRITE) == 0); // P0-3 regression: restored VM_PROT_READ!

        dv_restoreAllSwizzlesAndPatches();
        T_CHECK(*roSlot == origPtr);
        T_CHECK(dv_queryRegionProtection((uintptr_t)roSlot, sizeof(void *), &curProt));
        T_CHECK((curProt & VM_PROT_WRITE) == 0); // P0-3 regression: still VM_PROT_READ after restore!
        munmap(roPage, pageSz);
    }

    // Synthetic Mach-O 64 image with __TEXT + __DATA,__got
    uint8_t *mem = (uint8_t *)mmap(NULL, pageSz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    T_CHECK(mem != MAP_FAILED);
    if (mem != MAP_FAILED) {
        struct {
            struct mach_header_64 hdr;
            struct segment_command_64 textSeg;
            struct segment_command_64 dataSeg;
            struct section_64 gotSect;
        } *img = (void *)mem;
        memset(mem, 0, pageSz);
        size_t gotOff = 0x200;
        void **gotSlots = (void **)(mem + gotOff);
        void *origTarget = (void *)0x0000000100012340ULL;
        void *origOther  = (void *)0x0000000100056780ULL;
        void *replacement = (void *)0x0000000100099990ULL;
        gotSlots[0] = origTarget;
        gotSlots[1] = origOther;

        img->hdr.magic = MH_MAGIC_64;
        img->hdr.cputype = CPU_TYPE_ARM64;
        img->hdr.filetype = MH_DYLIB;
        img->hdr.ncmds = 2;
        img->hdr.sizeofcmds = sizeof(struct segment_command_64) * 2 + sizeof(struct section_64);

        img->textSeg.cmd = LC_SEGMENT_64;
        img->textSeg.cmdsize = sizeof(struct segment_command_64);
        strncpy(img->textSeg.segname, "__TEXT", sizeof(img->textSeg.segname));
        img->textSeg.vmaddr = (uint64_t)(uintptr_t)mem;
        img->textSeg.vmsize = pageSz;
        img->textSeg.fileoff = 0;
        img->textSeg.filesize = pageSz;
        img->textSeg.nsects = 0;

        img->dataSeg.cmd = LC_SEGMENT_64;
        img->dataSeg.cmdsize = sizeof(struct segment_command_64) + sizeof(struct section_64);
        strncpy(img->dataSeg.segname, "__DATA", sizeof(img->dataSeg.segname));
        img->dataSeg.vmaddr = (uint64_t)(uintptr_t)mem;
        img->dataSeg.vmsize = pageSz;
        img->dataSeg.fileoff = 0;
        img->dataSeg.filesize = pageSz;
        img->dataSeg.nsects = 1;

        strncpy(img->gotSect.sectname, "__got", sizeof(img->gotSect.sectname));
        strncpy(img->gotSect.segname, "__DATA", sizeof(img->gotSect.segname));
        img->gotSect.addr = (uint64_t)(uintptr_t)gotSlots;
        img->gotSect.size = 2 * sizeof(void *);
        img->gotSect.offset = (uint32_t)gotOff;

        struct dv_dyld_interpose_tuple tuples[1] = { { replacement, origTarget } };
        dv_dyld_dynamic_interpose((const struct mach_header *)mem, tuples, 1);
        T_CHECK(gotSlots[0] == replacement);
        T_CHECK(gotSlots[1] == origOther);

        void *replacement2 = (void *)0x00000001000AAAA0ULL;
        struct dv_dyld_interpose_tuple tuples2[1] = { { replacement2, origTarget } };
        dv_dyld_dynamic_interpose((const struct mach_header *)mem, tuples2, 1);
        T_CHECK(gotSlots[0] == replacement2);

        dv_restoreAllSwizzlesAndPatches();
        T_CHECK(gotSlots[0] == origTarget);
        T_CHECK(gotSlots[1] == origOther);
        munmap(mem, pageSz);
    }

    // dv_patchSpotlightInlineCardInImage: tightened register masks + batching + selective inline restore
    dv_patchSpotlightInlineCardInImage(NULL, dv_inlinePatchMap());
    uint8_t *codePage = (uint8_t *)mmap(NULL, pageSz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    T_CHECK(codePage != MAP_FAILED);
    if (codePage != MAP_FAILED) {
        memset(codePage, 0, pageSz);
        struct {
            struct mach_header_64 hdr;
            struct segment_command_64 textSeg;
            struct section_64 textSect;
        } *cimg = (void *)codePage;
        size_t textOff = 0x200;
        uint32_t *ins = (uint32_t *)(codePage + textOff);

        // Site 1 (ins[0..11]): exact match -> should be NOPed
        ins[0]  = 0x94000010U; // bl
        ins[1]  = 0xaa1d03fdU; // mov x29, x29
        ins[2]  = 0x94000010U; // bl
        uint32_t origCbz1 = 0xb4000000U | ((13U & 0x7ffffU) << 5) | 0U; // targets idx 16
        ins[3]  = origCbz1;
        ins[4]  = 0xaa0003f3U; // mov x19, x0
        ins[5]  = 0x94000010U; // bl
        ins[6]  = 0xaa1d03fdU; // mov x29, x29
        ins[7]  = 0x94000010U; // bl
        ins[8]  = 0xaa0003f4U; // mov x20, x0
        ins[9]  = 0xaa1303e0U; // mov x0, x19
        ins[10] = 0x94000010U; // bl
        ins[11] = 0xb4000040U | 20U; // cbz x20, +2
        ins[16] = 0xd4200020U; // brk #0x1

        // Site 2 (ins[20..31]): P2-5 regression — wrong source register at k+4 (`mov x19, x1` instead of `x0`) -> MUST NOT patch!
        memcpy(&ins[20], &ins[0], 12 * sizeof(uint32_t));
        uint32_t badSrcCbz = 0xb4000000U | ((13U & 0x7ffffU) << 5) | 0U; // targets idx 36
        ins[23] = badSrcCbz;
        ins[24] = 0xaa0103f3U; // mov x19, x1 (Rm == 1 != 0!)
        ins[36] = 0xd4200020U; // brk #0x1

        // Site 3 (ins[40..51]): P2-5 regression — k+9 moves wrong reg (`mov x0, x21` != x19) -> MUST NOT patch!
        memcpy(&ins[40], &ins[0], 12 * sizeof(uint32_t));
        uint32_t badRegACbz = 0xb4000000U | ((13U & 0x7ffffU) << 5) | 0U; // targets idx 56
        ins[43] = badRegACbz;
        ins[49] = 0xaa1503e0U; // mov x0, x21 (!= x19)
        ins[56] = 0xd4200020U; // brk #0x1

        // Site 4 (ins[60..71]): P2-5 regression — k+11 tests wrong reg (`cbz x21` != x20) -> MUST NOT patch!
        memcpy(&ins[60], &ins[0], 12 * sizeof(uint32_t));
        uint32_t badRegBCbz = 0xb4000000U | ((13U & 0x7ffffU) << 5) | 0U; // targets idx 76
        ins[63] = badRegBCbz;
        ins[71] = 0xb4000040U | 21U; // cbz x21 (!= x20)
        ins[76] = 0xd4200020U; // brk #0x1

        // Site 5 (ins[80..91]): second exact match on same page (verifies per-page batching!)
        memcpy(&ins[80], &ins[0], 12 * sizeof(uint32_t));
        uint32_t origCbz2 = 0xb4000000U | ((13U & 0x7ffffU) << 5) | 0U; // targets idx 96
        ins[83] = origCbz2;
        ins[96] = 0xd4200020U; // brk #0x1

        cimg->hdr.magic = MH_MAGIC_64;
        cimg->hdr.cputype = CPU_TYPE_ARM64;
        cimg->hdr.filetype = MH_DYLIB;
        cimg->hdr.ncmds = 1;
        cimg->hdr.sizeofcmds = sizeof(struct segment_command_64) + sizeof(struct section_64);

        cimg->textSeg.cmd = LC_SEGMENT_64;
        cimg->textSeg.cmdsize = sizeof(struct segment_command_64) + sizeof(struct section_64);
        strncpy(cimg->textSeg.segname, "__TEXT", sizeof(cimg->textSeg.segname));
        cimg->textSeg.vmaddr = (uint64_t)(uintptr_t)codePage;
        cimg->textSeg.vmsize = pageSz;
        cimg->textSeg.fileoff = 0;
        cimg->textSeg.filesize = pageSz;
        cimg->textSeg.nsects = 1;

        strncpy(cimg->textSect.sectname, "__text", sizeof(cimg->textSect.sectname));
        strncpy(cimg->textSect.segname, "__TEXT", sizeof(cimg->textSect.segname));
        cimg->textSect.addr = (uint64_t)(uintptr_t)ins;
        cimg->textSect.size = 104 * sizeof(uint32_t);
        cimg->textSect.offset = (uint32_t)textOff;

        dv_patchSpotlightInlineCardInImage((const struct mach_header_64 *)codePage, dv_inlinePatchMap());
        T_EQ_UINT(ins[3],  0xd503201fU);  // Site 1 patched
        T_EQ_UINT(ins[23], badSrcCbz);    // Site 2 rejected
        T_EQ_UINT(ins[43], badRegACbz);   // Site 3 rejected
        T_EQ_UINT(ins[63], badRegBCbz);   // Site 4 rejected
        T_EQ_UINT(ins[83], 0xd503201fU);  // Site 5 batched & patched
        T_EQ_INT(dv_inlinePatchMap().count, 2);

        // P0-3 regression: hot-reload restore (includeInlinePatches == NO) keeps inline patches intact
        dv_restoreAllSwizzlesAndPatchesWithInline(NO);
        T_EQ_UINT(ins[3],  0xd503201fU);
        T_EQ_UINT(ins[83], 0xd503201fU);

        // Full restore restores both original cbz instructions
        dv_restoreAllSwizzlesAndPatchesWithInline(YES);
        T_EQ_UINT(ins[3],  origCbz1);
        T_EQ_UINT(ins[83], origCbz2);

        munmap(codePage, pageSz);
    }

    // Safe early-return paths
    dv_installSpotlightSearchResultsCrashFix();
    dv_installSwiftUISolariumCompatibilityAllowedFix();
    s_dv_test_loader_handle = dlopen(NULL, RTLD_LAZY);
    dv_installDynamicFeatureInterposeIfNeeded();
    s_dv_test_loader_handle = NULL;
}

static void test_swizzle_idempotent_restore_and_inheritance(void) {
    // Null/missing guards
    dv_swizzle(Nil, @selector(computeValue:), (IMP)dv_test_swizzled_compute_v1, &g_swizzle_orig_compute);
    dv_swizzle([DVSwizzleBase class], NULL, (IMP)dv_test_swizzled_compute_v1, &g_swizzle_orig_compute);
    dv_swizzle([DVSwizzleBase class], @selector(computeValue:), NULL, &g_swizzle_orig_compute);
    dv_swizzle([DVSwizzleBase class], sel_registerName("dv_nonexistent_sel_xyz"), (IMP)dv_test_swizzled_compute_v1, &g_swizzle_orig_compute);
    T_CHECK(g_swizzle_orig_compute == NULL);

    DVSwizzleBase *obj = [DVSwizzleBase new];
    T_EQ_INT([obj computeValue:5], 15);

    // First instance swizzle
    dv_swizzle([DVSwizzleBase class], @selector(computeValue:), (IMP)dv_test_swizzled_compute_v1, &g_swizzle_orig_compute);
    T_CHECK(g_swizzle_orig_compute != NULL);
    T_EQ_INT([obj computeValue:5], 115);

    // Hot-reload idempotent re-swizzle: must NOT chain v2 -> v1 -> orig
    IMP firstOrig = g_swizzle_orig_compute;
    dv_swizzle([DVSwizzleBase class], @selector(computeValue:), (IMP)dv_test_swizzled_compute_v2, &g_swizzle_orig_compute);
    T_CHECK(g_swizzle_orig_compute == firstOrig);
    T_EQ_INT([obj computeValue:5], 215);

    // Class method swizzle + idempotent re-swizzle
    T_CHECK([[DVSwizzleBase classTag] isEqualToString:@"base-class"]);
    dv_swizzleClassMethod([DVSwizzleBase class], @selector(classTag), (IMP)dv_test_swizzled_classTag_v1, &g_swizzle_orig_classTag);
    T_CHECK([[DVSwizzleBase classTag] isEqualToString:@"base-class-v1"]);
    dv_swizzleClassMethod([DVSwizzleBase class], @selector(classTag), (IMP)dv_test_swizzled_classTag_v2, &g_swizzle_orig_classTag);
    T_CHECK([[DVSwizzleBase classTag] isEqualToString:@"base-class-v2"]);

    // Restore all swizzles
    dv_restoreAllSwizzlesAndPatches();
    T_EQ_INT([obj computeValue:5], 15);
    T_CHECK([[DVSwizzleBase classTag] isEqualToString:@"base-class"]);

    // P1-1 regression: swizzling an inherited selector on DVSwizzleChild adds a method
    // directly to DVSwizzleChild and MUST NOT mutate DVSwizzleBase!
    DVSwizzleBase *base = [DVSwizzleBase new];
    DVSwizzleChild *child = [DVSwizzleChild new];
    T_CHECK([[base inheritedTag] isEqualToString:@"base-inherited"]);
    dv_swizzle([DVSwizzleChild class], @selector(inheritedTag), (IMP)dv_test_swizzled_inherited, &g_swizzle_orig_inherited);
    T_CHECK(g_swizzle_orig_inherited != NULL);
    T_CHECK([[child inheritedTag] isEqualToString:@"swizzled-inherited"]);
    T_CHECK([[base inheritedTag] isEqualToString:@"base-inherited"]); // Superclass untouched!
    dv_restoreAllSwizzlesAndPatches();
    T_CHECK([[base inheritedTag] isEqualToString:@"base-inherited"]);
    T_CHECK([[child inheritedTag] isEqualToString:@"base-inherited"]);
}

static void test_classic_menu_and_menubar_height(void) {
    uint8_t menuByte1 = 9, menuByte2 = 9, flexByte = 9;
    const void *menuKey = (const void *)sel_registerName("dv_appKitMenuGlassCachePointers");
    const void *flexKey = (const void *)sel_registerName("dv_appKitFlexiglassCachePointers");
    objc_setAssociatedObject([DVTestHost class], menuKey,
                             @[[NSValue valueWithPointer:&menuByte1], [NSValue valueWithPointer:&menuByte2]],
                             OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject([DVTestHost class], flexKey,
                             @[[NSValue valueWithPointer:&flexByte]],
                             OBJC_ASSOCIATION_RETAIN);

    dv_setAppKitMenuGlassCache(2);
    T_EQ_INT(menuByte1, 2);
    T_EQ_INT(menuByte2, 2);
    T_EQ_INT(flexByte, 3);

    dv_setAppKitMenuGlassCache(0);
    T_EQ_INT(menuByte1, 0);
    T_EQ_INT(menuByte2, 0);
    T_EQ_INT(flexByte, 0);

    // swizzled_boolForKey (including disabled bypass)
    s_orig_boolForKey = (IMP)dv_fake_orig_boolForKey;
    g_fake_orig_boolForKey_val = YES;
    T_CHECK(swizzled_boolForKey((NSUserDefaults *)[NSObject new], @selector(boolForKey:), @"NSGlassMenusEnabled") == NO);
    T_CHECK(swizzled_boolForKey((NSUserDefaults *)[NSObject new], @selector(boolForKey:), @"NSGlassMenuLayoutEnabled") == NO);
    T_CHECK(swizzled_boolForKey((NSUserDefaults *)[NSObject new], @selector(boolForKey:), @"NSMenuUseGlassWindowStyle") == NO);
    T_CHECK(swizzled_boolForKey((NSUserDefaults *)[NSObject new], @selector(boolForKey:), @"UnrelatedKey") == YES);
    dv_setHooksDisabled(YES);
    T_CHECK(swizzled_boolForKey((NSUserDefaults *)[NSObject new], @selector(boolForKey:), @"NSGlassMenusEnabled") == YES);
    dv_setHooksDisabled(NO);
    s_orig_boolForKey = NULL;
    T_CHECK(swizzled_boolForKey((NSUserDefaults *)[NSObject new], @selector(boolForKey:), @"UnrelatedKey") == NO);

    // swizzled_shadowOptions (NSUInteger + disabled bypass)
    s_orig_shadowOptions = (IMP)dv_fake_orig_shadowOptions;
    T_EQ_UINT(swizzled_shadowOptions([NSObject new], @selector(shadowOptions)), 2);
    dv_setHooksDisabled(YES);
    T_EQ_UINT(swizzled_shadowOptions([NSObject new], @selector(shadowOptions)), 7);
    dv_setHooksDisabled(NO);

    // NSCGSDisplay revealedMenuBarHeight (uses ObjC category [self notchFrame])
    s_orig_cgsDisplay_revealedMenuBarHeight = (IMP)dv_fake_orig_menubar_h;
    DVFakeDisplay *disp = [DVFakeDisplay new];
    disp.notchFrame = NSMakeRect(0, 0, 200, 32.0);
    g_fake_menubar_h = 38.0;
    T_EQ_DBL(swizzled_cgsDisplay_revealedMenuBarHeight(disp, sel_registerName("revealedMenuBarHeight")), 33.0, 1e-6);
    dv_setHooksDisabled(YES);
    T_EQ_DBL(swizzled_cgsDisplay_revealedMenuBarHeight(disp, sel_registerName("revealedMenuBarHeight")), 38.0, 1e-6);
    dv_setHooksDisabled(NO);
    g_fake_menubar_h = 30.0;
    T_EQ_DBL(swizzled_cgsDisplay_revealedMenuBarHeight(disp, sel_registerName("revealedMenuBarHeight")), 30.0, 1e-6);
    disp.notchFrame = NSZeroRect;
    g_fake_menubar_h = 38.0;
    T_EQ_DBL(swizzled_cgsDisplay_revealedMenuBarHeight(disp, sel_registerName("revealedMenuBarHeight")), 38.0, 1e-6);

    // NSScreen 4 swizzles
    s_orig_screen_layoutMenuBarHeight = (IMP)dv_fake_orig_menubar_h;
    s_orig_screen_revealedMenuBarHeight = (IMP)dv_fake_orig_menubar_h;
    s_orig_screen_restingMenuBarHeight = (IMP)dv_fake_orig_menubar_h;
    s_orig_screen_layoutForcingRevealedMenuBarHeight = (IMP)dv_fake_orig_menubar_h;
    DVFakeScreen *scr = [DVFakeScreen new];
    scr._notchFrame = NSMakeRect(0, 0, 200, 32.0);
    g_fake_menubar_h = 44.0;
    T_EQ_DBL(swizzled_screen_layoutMenuBarHeight(scr, _cmd_dummy()), 33.0, 1e-6);
    T_EQ_DBL(swizzled_screen_revealedMenuBarHeight(scr, _cmd_dummy()), 33.0, 1e-6);
    T_EQ_DBL(swizzled_screen_restingMenuBarHeight(scr, _cmd_dummy()), 33.0, 1e-6);
    T_EQ_DBL(swizzled_screen_layoutForcingRevealedMenuBarHeight(scr, _cmd_dummy()), 33.0, 1e-6);
    dv_setHooksDisabled(YES);
    T_EQ_DBL(swizzled_screen_layoutMenuBarHeight(scr, _cmd_dummy()), 44.0, 1e-6);
    dv_setHooksDisabled(NO);

    g_fake_menubar_h = 0.0;
    T_EQ_DBL(swizzled_screen_layoutMenuBarHeight(scr, _cmd_dummy()), 0.0, 1e-6);

    DVFakePlainScreen *plainScr = [DVFakePlainScreen new];
    g_fake_menubar_h = 44.0;
    T_EQ_DBL(swizzled_screen_layoutMenuBarHeight(plainScr, _cmd_dummy()), 44.0, 1e-6);
}

static void test_blur_radius_and_glass_filters(void) {
    // Default blur radius
    [NSFileManager.defaultManager removeItemAtPath:DEVITRIFY_BLUR_PATH error:nil];
    unsetenv("DEVITRIFY_BLUR_RADIUS");
    T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 25.0, 1e-6);
    T_EQ_DBL(dv_getGlassBlurRadius(), 25.0, 1e-6);

    // Env override
    setenv("DEVITRIFY_BLUR_RADIUS", "42.5", 1);
    T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 42.5, 1e-6);
    // Caching: deleting env does not trigger disk/env re-read until refresh!
    unsetenv("DEVITRIFY_BLUR_RADIUS");
    T_EQ_DBL(dv_getGlassBlurRadius(), 42.5, 1e-6);

    setenv("DEVITRIFY_BLUR_RADIUS", "-5", 1);
    T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 25.0, 1e-6);

    // File override takes precedence over env
    setenv("DEVITRIFY_BLUR_RADIUS", "42.5", 1);
    [@"14.25\n" writeToFile:DEVITRIFY_BLUR_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 14.25, 1e-6);
    [@"0\n" writeToFile:DEVITRIFY_BLUR_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 0.0, 1e-6);
    [@"-10\n" writeToFile:DEVITRIFY_BLUR_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 42.5, 1e-6);

    // P2-2 regression: non-numeric, whitespace, trailing-garbage, inf, nan, >500 all rejected and fall back!
    NSArray<NSString *> *badBlurValues = @[@"not-a-number\n", @"   \n", @"12.5abc\n", @"inf\n", @"nan\n", @"501.0\n"];
    for (NSString *bad in badBlurValues) {
        [bad writeToFile:DEVITRIFY_BLUR_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
        T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 42.5, 1e-6);
    }

    [NSFileManager.defaultManager removeItemAtPath:DEVITRIFY_BLUR_PATH error:nil];
    unsetenv("DEVITRIFY_BLUR_RADIUS");
    T_EQ_DBL(dv_refreshGlassBlurRadiusCache(), 25.0, 1e-6);

    // Glass filter type & refraction keys
    T_CHECK(dv_isGlassFilterType(@"glassBackground") == YES);
    T_CHECK(dv_isGlassFilterType(@"glassForeground") == YES);
    T_CHECK(dv_isGlassFilterType(@"gaussianBlur") == NO);
    T_CHECK(dv_isGlassFilterType(nil) == NO);
    T_EQ_INT(dv_refractionKeys().count, 12);
    for (NSString *k in dv_refractionKeys()) {
        T_CHECK(dv_isRefractionKey(k) == YES);
    }
    T_CHECK(dv_isRefractionKey(@"inputBlurRadius") == NO);
    T_CHECK(dv_isRefractionKey(nil) == NO);

    // SDF effect color swizzles (active + disabled)
    s_orig_sdf_effect_setKeyColor = (IMP)dv_fake_orig_setKeyColor;
    s_orig_sdf_effect_setFillColor = (IMP)dv_fake_orig_setFillColor;
    CGColorRef white = CGColorGetConstantColor(kCGColorWhite);
    CGColorRef clear = CGColorGetConstantColor(kCGColorClear);
    swizzled_sdf_effect_setKeyColor([NSObject new], _cmd_dummy(), white);
    swizzled_sdf_effect_setFillColor([NSObject new], _cmd_dummy(), white);
    T_CHECK(g_sdf_last_key_color == clear);
    T_CHECK(g_sdf_last_fill_color == clear);
    dv_setHooksDisabled(YES);
    swizzled_sdf_effect_setKeyColor([NSObject new], _cmd_dummy(), white);
    T_CHECK(g_sdf_last_key_color == white);
    dv_setHooksDisabled(NO);

    // dv_neutralizeGlassFilter
    DVFakeFilter *bg = [[DVFakeFilter alloc] initWithType:@"glassBackground"];
    bg.props[@"inputBleedAmount"] = @5;
    bg.props[@"inputBlurRadius"] = @8;
    dv_neutralizeGlassFilter(bg);
    T_CHECK([bg.props[@"inputBleedAmount"] isEqual:@0]);
    T_EQ_DBL([bg.props[@"inputBlurRadius"] doubleValue], 25.0, 1e-6);

    DVFakeFilter *fg = [[DVFakeFilter alloc] initWithType:@"glassForeground"];
    fg.props[@"inputBlurRadius"] = @8;
    dv_neutralizeGlassFilter(fg);
    T_CHECK([fg.props[@"inputOuterRefractionAmount"] isEqual:@0]);
    T_EQ_DBL([fg.props[@"inputBlurRadius"] doubleValue], 8.0, 1e-6);

    DVFakeFilter *other = [[DVFakeFilter alloc] initWithType:@"gaussianBlur"];
    other.props[@"inputBleedAmount"] = @9;
    dv_neutralizeGlassFilter(other);
    T_CHECK([other.props[@"inputBleedAmount"] isEqual:@9]);

    dv_neutralizeGlassFilter(nil);
    dv_neutralizeGlassFilter([DVThrowingFilter new]);

    // swizzled_filterWithType
    s_orig_filterWithType = (IMP)dv_fake_orig_filterWithType;
    DVFakeFilter *created = swizzled_filterWithType([DVFakeFilter class], @selector(filterWithType:), @"glassBackground");
    T_CHECK(created != nil);
    T_EQ_DBL([created.props[@"inputBlurRadius"] doubleValue], 25.0, 1e-6);

    // swizzled_cafilter_setValueForKey
    s_orig_cafilter_setValueForKey = (IMP)dv_fake_orig_cafilter_setValue;
    swizzled_cafilter_setValueForKey(bg, @selector(setValue:forKey:), @99, @"inputAberrationAmount");
    T_CHECK([g_fake_cafilter_last_val isEqual:@0]);
    swizzled_cafilter_setValueForKey(bg, @selector(setValue:forKey:), @3, @"inputBlurRadius");
    T_EQ_DBL([g_fake_cafilter_last_val doubleValue], 25.0, 1e-6);
    swizzled_cafilter_setValueForKey(fg, @selector(setValue:forKey:), @3, @"inputBlurRadius");
    T_EQ_DBL([g_fake_cafilter_last_val doubleValue], 3.0, 1e-6);
    swizzled_cafilter_setValueForKey(other, @selector(setValue:forKey:), @99, @"inputAberrationAmount");
    T_CHECK([g_fake_cafilter_last_val isEqual:@99]);

    // swizzled_setFilters (including P2-8 regression: NSNull does not throw!)
    s_orig_setFilters = (IMP)dv_fake_orig_setFilters;
    DVFakeFilter *f2 = [[DVFakeFilter alloc] initWithType:@"glassBackground"];
    f2.props[@"inputBleedOpacity"] = @1.0;
    swizzled_setFilters([NSObject new], @selector(setFilters:), @[f2]);
    T_CHECK(g_fake_setFilters_last.count == 1);
    T_CHECK([f2.props[@"inputBleedOpacity"] isEqual:@0]);
    swizzled_setFilters([NSObject new], @selector(setFilters:), (NSArray *)[NSNull null]);
    T_CHECK(g_fake_setFilters_last == (id)[NSNull null]);

    // swizzled_setValueForKeyPath
    s_orig_setValueForKeyPath = (IMP)dv_fake_orig_setValueForKeyPath;
    swizzled_setValueForKeyPath([NSObject new], @selector(setValue:forKeyPath:), @7, @"filters.glassBackground.inputBleedHeight");
    T_CHECK([g_fake_kvp_last_val isEqual:@0]);
    swizzled_setValueForKeyPath([NSObject new], @selector(setValue:forKeyPath:), @12.0, @"filters.glassBackground.inputBlurRadius");
    T_EQ_DBL([g_fake_kvp_last_val doubleValue], 25.0, 1e-6);
    swizzled_setValueForKeyPath([NSObject new], @selector(setValue:forKeyPath:), @0.0, @"filters.glassBackground.inputBlurRadius");
    T_EQ_DBL([g_fake_kvp_last_val doubleValue], 0.0, 1e-6);
    swizzled_setValueForKeyPath([NSObject new], @selector(setValue:forKeyPath:), @7, @"filters.gaussianBlur.inputBleedHeight");
    T_CHECK([g_fake_kvp_last_val isEqual:@7]);
    swizzled_setValueForKeyPath([NSObject new], @selector(setValue:forKeyPath:), @7, nil);
}

static void test_feature_flags_splitview_textfield_and_refresh(void) {
    dv_build_version v;
    v.platform = 0xFFFFFFFFU;
    v.version = 0x07E8FFFFU;
    T_CHECK(dv_core_version_after_compat(v) == false);
    v.version = 0x07E90000U;
    T_CHECK(dv_core_version_after_compat(v) == true);

    v.platform = 1;
    v.version = 0x000F0000U;
    T_CHECK(dv_core_version_after_compat(v) == false);
    v.version = 0x00100000U;
    T_CHECK(dv_core_version_after_compat(v) == true);

    T_CHECK(dv_core_caller_is_swiftuicore() == false);
    T_CHECK(dv_core_caller_draws_interface(NULL) == false);
    T_CHECK(dv_core_caller_draws_interface((const void *)test_feature_flags_splitview_textfield_and_refresh) == false);
    void *appkitSym = dlsym(RTLD_DEFAULT, "NSApplicationMain");
    if (appkitSym) {
        T_CHECK(dv_core_caller_draws_interface(appkitSym) == true);
    }

    T_CHECK(dv_core_feature_enabled("SwiftUI", "flexiGlassMacOS") == true);
    T_CHECK(dv_core_feature_enabled("IconServices", "SolariumCornerRadius") == false);
    T_CHECK(dv_core_feature_enabled("SwiftUI", "Solarium") == false);
    (void)dv_core_feature_enabled("DevitrifyNonexistentDomain", "NoFeature");
    dv_setHooksDisabled(YES);
    (void)dv_core_feature_enabled("SwiftUI", "flexiGlassMacOS");
    (void)dv_core_program_sdk_at_least(v);
    dv_setHooksDisabled(NO);
    (void)dv_core_program_sdk_at_least(v);
    T_CHECK(dv_returnNo([NSObject new], _cmd_dummy()) == NO);

    // SplitView partition adapter (including P2-8 regression: idx < 0 falls back safely!)
    s_orig_partitionAdapter_dividerWidth = (IMP)dv_fake_orig_dividerWidth;
    DVFakeSplitView *sv = [DVFakeSplitView new];
    sv.thickness = 2.5;
    DVFakePartitionAdapter *pa = [DVFakePartitionAdapter new];
    pa.splitView = sv;
    pa.splitViewDividerIndex = 1;
    T_EQ_DBL(swizzled_partitionAdapter_dividerWidth(pa, _cmd_dummy()), 2.5, 1e-6);
    T_EQ_INT(sv.lastIndex, 1);
    T_EQ_INT(sv.calls, 1);

    pa.splitViewDividerIndex = -1;
    T_EQ_DBL(swizzled_partitionAdapter_dividerWidth(pa, _cmd_dummy()), 9.0, 1e-6);
    T_EQ_INT(sv.calls, 1); // negative idx was NOT forwarded!

    pa.splitViewDividerIndex = 1;
    dv_setHooksDisabled(YES);
    T_EQ_DBL(swizzled_partitionAdapter_dividerWidth(pa, _cmd_dummy()), 9.0, 1e-6);
    dv_setHooksDisabled(NO);
    T_EQ_DBL(swizzled_partitionAdapter_dividerWidth([NSObject new], _cmd_dummy()), 9.0, 1e-6);

    // P2-8 regression: NSScrollView separatorOffset unions with original keyPaths!
    s_orig_scrollView_keyPathsAffectingSeparatorOffset = (IMP)dv_fake_orig_keyPaths;
    NSSet<NSString *> *kps = swizzled_scrollView_keyPathsAffectingSeparatorOffset([NSScrollView class], _cmd_dummy());
    T_CHECK([kps containsObject:@"safeAreaRect"]);
    T_CHECK([kps containsObject:@"safeAreaInsets"]);
    T_CHECK([kps containsObject:@"bounds"]);
    T_CHECK([kps containsObject:@"customOrigKey"]);
    dv_setHooksDisabled(YES);
    NSSet<NSString *> *origKps = swizzled_scrollView_keyPathsAffectingSeparatorOffset([NSScrollView class], _cmd_dummy());
    T_EQ_INT(origKps.count, 2);
    T_CHECK([origKps containsObject:@"customOrigKey"]);
    dv_setHooksDisabled(NO);

    // NSWindowSectionContentController updateSectionStateIfNeeded
    s_orig_wscc_updateSectionStateIfNeeded = (IMP)dv_fake_orig_wscc_update;
    DVFakeWSCC *wscc = [DVFakeWSCC new];
    wscc.scrollViewTrackingAdapter = [DVFakeTrackingAdapter new];
    wscc.scrollViewTrackingAdapter.separatorOffset = 28.0;
    swizzled_wscc_updateSectionStateIfNeeded(wscc, _cmd_dummy());
    T_EQ_DBL(wscc.separatorOffset, 28.0, 1e-6);
    T_EQ_INT(wscc.origUpdateCalls, 1);
    wscc.separatorOffset = 0.0;
    dv_setHooksDisabled(YES);
    swizzled_wscc_updateSectionStateIfNeeded(wscc, _cmd_dummy());
    T_EQ_DBL(wscc.separatorOffset, 0.0, 1e-6);
    T_EQ_INT(wscc.origUpdateCalls, 2);
    dv_setHooksDisabled(NO);

    // SplitVC implClass
    s_orig_splitvc_implClass = (IMP)dv_fake_orig_splitvc_implClass;
    g_fake_splitvc_ret_class = [NSString class];
    T_CHECK(swizzled_splitvc_implClass([NSObject new], _cmd_dummy(), nil) == [NSString class]);
    g_fake_splitvc_ret_class = Nil;
    T_CHECK(swizzled_splitvc_implClass([NSObject new], _cmd_dummy(), nil) == Nil);

    // NSTextFieldCell rounded bezel style & configuration fixes
    s_orig_tfCell_resolvedStyleInView = (IMP)dv_fake_orig_tf_resolvedStyle;
    s_orig_tfCell_bezelConfigurationInView = (IMP)dv_fake_orig_tf_bezelConfig;

    DVFakeTextFieldCell *cell = [[DVFakeTextFieldCell alloc] initTextCell:@"hello"];
    cell.bezeled = YES;
    cell.bezelStyle = NSTextFieldRoundedBezel;
    cell.borderShape = 0;

    g_fake_tf_style = 3;
    T_EQ_INT(swizzled_tfCell_resolvedStyleInView(cell, _cmd_dummy(), nil), 4);
    g_fake_tf_style = 7;
    T_EQ_INT(swizzled_tfCell_resolvedStyleInView(cell, _cmd_dummy(), nil), 4);
    g_fake_tf_style = 5;
    T_EQ_INT(swizzled_tfCell_resolvedStyleInView(cell, _cmd_dummy(), nil), 6);
    g_fake_tf_style = 2;
    T_EQ_INT(swizzled_tfCell_resolvedStyleInView(cell, _cmd_dummy(), nil), 2);

    cell.borderShape = 2;
    g_fake_tf_style = 3;
    T_EQ_INT(swizzled_tfCell_resolvedStyleInView(cell, _cmd_dummy(), nil), 3);

    cell.borderShape = 0;
    cell.bezelStyle = NSTextFieldSquareBezel;
    T_EQ_INT(swizzled_tfCell_resolvedStyleInView(cell, _cmd_dummy(), nil), 3);

    cell.bezelStyle = NSTextFieldRoundedBezel;
    DVFakeBezelConfig *bcfg = [DVFakeBezelConfig new];
    bcfg.borderShape = 2;
    bcfg.style = 3;
    g_fake_tf_bezel_cfg = bcfg;
    swizzled_tfCell_bezelConfigurationInView(cell, _cmd_dummy(), nil);
    T_EQ_INT(bcfg.borderShape, 1);
    T_EQ_INT(bcfg.style, 4);

    bcfg.style = 5;
    swizzled_tfCell_bezelConfigurationInView(cell, _cmd_dummy(), nil);
    T_EQ_INT(bcfg.style, 6);

    bcfg.style = 3;
    bcfg.borderShape = 2;
    dv_setHooksDisabled(YES);
    swizzled_tfCell_bezelConfigurationInView(cell, _cmd_dummy(), nil);
    T_EQ_INT(bcfg.borderShape, 2);
    T_EQ_INT(bcfg.style, 3);
    dv_setHooksDisabled(NO);

    // P1-7 regression: Layer & subview recursive refresh safe when subviews mutate during enumeration!
    dv_refreshLayersRecursively(nil, YES);
    dv_refreshSubviewsRecursively(nil, YES);
    CALayer *rootLayer = [CALayer layer];
    CALayer *childLayer = [CALayer layer];
    DVFakeFilter *lf = [[DVFakeFilter alloc] initWithType:@"glassBackground"];
    lf.props[@"inputBleedAmount"] = @4;
    childLayer.filters = @[lf];
    [rootLayer addSublayer:childLayer];
    dv_refreshLayersRecursively(rootLayer, YES);
    T_CHECK([lf.props[@"inputBleedAmount"] isEqual:@0]);

    NSView *rootView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
    rootView.wantsLayer = YES;
    DVTrackingTextField *tf = [[DVTrackingTextField alloc] initWithFrame:NSMakeRect(10, 10, 100, 22)];
    DVMutatingSubview *mutSub = [[DVMutatingSubview alloc] initWithFrame:NSMakeRect(0, 0, 20, 20)];
    [rootView addSubview:mutSub];
    [rootView addSubview:tf];
    dv_refreshSubviewsRecursively(rootView, YES);
    T_CHECK(rootView.needsLayout == YES);
    T_CHECK(mutSub.mutated == YES);
    T_CHECK(rootView.subviews.count == 3); // mutated cleanly without NSGenericException!
    T_CHECK(tf.invalidateCalls >= 1);
    T_CHECK(tf.setNeedsLayoutCalls >= 1);
    T_CHECK(tf.setNeedsDisplayCalls >= 1);
}

static void test_fault_tolerant_signal_chaining_hot_reload_and_init(void) {
    s_dv_test_exe_path = @"/tmp/dv_fault_test";
    NSString *bypassPath = dv_processBypassMarkerPath();
    [NSFileManager.defaultManager removeItemAtPath:bypassPath error:nil];

    // Normal execution
    __block int ran = 0;
    BOOL ok = dv_runFaultTolerant(^{ ran = 1; });
    T_CHECK(ok == YES);
    T_EQ_INT(ran, 1);
    T_CHECK(dv_hooksDisabled() == NO);
    T_CHECK(dv_isProcessBypassedOnDisk() == NO);

    // P0-2 regression: background thread signal during dv_runFaultTolerant MUST chain to old
    // handler rather than siglongjmping onto the main thread's stack!
    atomic_store_explicit(&g_chained_trap_count, 0, memory_order_release);
    struct sigaction customTrap, prevTrap;
    memset(&customTrap, 0, sizeof(customTrap));
    customTrap.sa_sigaction = dv_test_chained_trap_handler;
    customTrap.sa_flags = SA_SIGINFO;
    sigemptyset(&customTrap.sa_mask);
    sigaction(SIGTRAP, &customTrap, &prevTrap);

    DVTrapThreadCtx tctx = {
        .readySem = dispatch_semaphore_create(0),
        .doneSem  = dispatch_semaphore_create(0),
    };
    pthread_t bgThread;
    T_EQ_INT(pthread_create(&bgThread, NULL, dv_bg_trap_thread, &tctx), 0);
    BOOL okChain = dv_runFaultTolerant(^{
        dispatch_semaphore_signal(tctx.readySem);
        dispatch_semaphore_wait(tctx.doneSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
    });
    pthread_join(bgThread, NULL);
    sigaction(SIGTRAP, &prevTrap, NULL);
    T_CHECK(okChain == YES);
    T_EQ_INT(atomic_load_explicit(&g_chained_trap_count, memory_order_acquire), 1);
    T_CHECK(dv_isProcessBypassedOnDisk() == NO);

    // Exception inside dv_runFaultTolerant -> marks bypass, disables hooks, restores swizzles
    dv_swizzle([DVSwizzleBase class], @selector(computeValue:), (IMP)dv_test_swizzled_compute_v1, &g_swizzle_orig_compute);
    DVSwizzleBase *obj = [DVSwizzleBase new];
    T_EQ_INT([obj computeValue:1], 111);

    BOOL ok2 = dv_runFaultTolerant(^{
        @throw [NSException exceptionWithName:@"DVFaultTest" reason:@"simulated" userInfo:nil];
    });
    T_CHECK(ok2 == NO);
    T_CHECK(dv_hooksDisabled() == YES);
    T_CHECK(dv_isProcessBypassedOnDisk() == YES);
    T_EQ_INT([obj computeValue:1], 11);

    NSString *info = [NSString stringWithContentsOfFile:bypassPath encoding:NSUTF8StringEncoding error:nil];
    T_CHECK([info hasPrefix:@"signal=0 "]);
    [NSFileManager.defaultManager removeItemAtPath:bypassPath error:nil];
    dv_setHooksDisabled(NO);

    // Synchronous signal on guarded thread -> caught by dv_coreSignalHandler -> async-safe bypass
    dv_swizzle([DVSwizzleBase class], @selector(computeValue:), (IMP)dv_test_swizzled_compute_v1, &g_swizzle_orig_compute);
    T_EQ_INT([obj computeValue:2], 112);
    BOOL okSig = dv_runFaultTolerant(^{
        raise(SIGTRAP);
    });
    T_CHECK(okSig == NO);
    T_CHECK(dv_hooksDisabled() == YES);
    T_CHECK(dv_isProcessBypassedOnDisk() == YES);
    T_EQ_INT([obj computeValue:2], 12);
    NSString *sigInfo = [NSString stringWithContentsOfFile:bypassPath encoding:NSUTF8StringEncoding error:nil];
    NSString *expectedSigPrefix = [NSString stringWithFormat:@"signal=%d ", SIGTRAP];
    T_CHECK([sigInfo hasPrefix:expectedSigPrefix]);
    [NSFileManager.defaultManager removeItemAtPath:bypassPath error:nil];
    dv_setHooksDisabled(NO);

    // dv_refreshLiveWindows on main thread, via background dispatch, and under dispatch_main() simulation
    dv_refreshLiveWindows(YES);
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        dv_refreshLiveWindows(NO);
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);

    // Regression: in dispatch_main() daemons where [NSThread isMainThread] is NO on main queue,
    // dv_isOnMainQueue() still recognizes main queue and never enters a self-dispatch spin loop.
    s_dv_test_pretend_not_main_thread = YES;
    T_CHECK(dv_isOnMainQueue() == YES);
    dv_refreshLiveWindows(YES);
    dispatch_semaphore_t dmWinSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        T_CHECK(dv_isOnMainQueue() == NO);
        dv_refreshLiveWindows(NO);
        dispatch_semaphore_signal(dmWinSem);
    });
    dispatch_semaphore_wait(dmWinSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    s_dv_test_pretend_not_main_thread = NO;

    // P2-3 regression: dv_performHotReload rejects symlinks, world-writable files, and paths outside install dir
    s_dv_test_reload_dlopen = dv_stub_reload_dlopen;
    NSString *reloadDir = [g_temp_root stringByAppendingPathComponent:@"reload"];
    [NSFileManager.defaultManager createDirectoryAtPath:reloadDir withIntermediateDirectories:YES attributes:nil error:nil];

    [NSFileManager.defaultManager removeItemAtPath:DEVITRIFY_CURRENT_PATH error:nil];
    [NSFileManager.defaultManager removeItemAtPath:DEVITRIFY_CORE_PATH error:nil];
    dv_performHotReload();
    T_EQ_INT(g_reload_dlopen_calls, 0);

    // Directory rejected
    [reloadDir writeToFile:DEVITRIFY_CURRENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_performHotReload();
    T_EQ_INT(g_reload_dlopen_calls, 0);

    // Empty file rejected
    NSString *emptyFile = [reloadDir stringByAppendingPathComponent:@"empty.dylib"];
    [@"" writeToFile:emptyFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [emptyFile writeToFile:DEVITRIFY_CURRENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_performHotReload();
    T_EQ_INT(g_reload_dlopen_calls, 0);

    // Valid file inside install dir
    NSString *validFile = [reloadDir stringByAppendingPathComponent:@"v2.dylib"];
    [@"dummy-bytes" writeToFile:validFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(validFile.UTF8String, 0644);

    // Symlink inside install dir -> REJECTED!
    NSString *symFile = [reloadDir stringByAppendingPathComponent:@"link.dylib"];
    [NSFileManager.defaultManager removeItemAtPath:symFile error:nil];
    T_EQ_INT(symlink(validFile.UTF8String, symFile.UTF8String), 0);
    [symFile writeToFile:DEVITRIFY_CURRENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_performHotReload();
    T_EQ_INT(g_reload_dlopen_calls, 0);

    // World-writable file -> REJECTED!
    NSString *wwFile = [reloadDir stringByAppendingPathComponent:@"ww.dylib"];
    [@"dummy-bytes" writeToFile:wwFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(wwFile.UTF8String, 0666);
    [wwFile writeToFile:DEVITRIFY_CURRENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_performHotReload();
    T_EQ_INT(g_reload_dlopen_calls, 0);

    // File outside install dir -> REJECTED!
    NSString *outsideDir = dv_make_temp_dir();
    NSString *outsideFile = [outsideDir stringByAppendingPathComponent:@"evil.dylib"];
    [@"dummy-bytes" writeToFile:outsideFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(outsideFile.UTF8String, 0644);
    [outsideFile writeToFile:DEVITRIFY_CURRENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_performHotReload();
    T_EQ_INT(g_reload_dlopen_calls, 0);
    dv_remove_temp_dir(outsideDir);

    // Valid non-symlink 0644 file inside install dir -> ACCEPTED with canonical path!
    NSString *padded = [NSString stringWithFormat:@"  %@ \n", validFile];
    [padded writeToFile:DEVITRIFY_CURRENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_performHotReload();
    T_EQ_INT(g_reload_dlopen_calls, 1);
    T_CHECK([g_reload_dlopen_last_path hasSuffix:@"/reload/v2.dylib"]);
    T_EQ_INT(g_reload_dlopen_last_mode, RTLD_NOW | RTLD_LOCAL);

    // P2-3 regression: notify_register_dispatch failure does NOT lock out retry; success is idempotent
    s_dv_test_notify_register_dispatch = dv_stub_notify_register_dispatch;
    g_notify_register_status = NOTIFY_STATUS_FAILED;
    dv_installHotReloadListenerIfNeeded();
    T_EQ_INT(g_notify_register_calls, 1);
    g_notify_register_status = NOTIFY_STATUS_OK;
    dv_installHotReloadListenerIfNeeded();
    T_EQ_INT(g_notify_register_calls, 2);
    T_CHECK([g_notify_last_name isEqualToString:@"com.aotianneo.devitrify.reload"]);
    dv_installHotReloadListenerIfNeeded();
    T_EQ_INT(g_notify_register_calls, 2); // now idempotent!
    g_notify_last_block(1);
    T_EQ_INT(g_reload_dlopen_calls, 2);

    // dv_runInitOnMainThread: headless daemon early exit
    dv_test_reset_state();
    s_dv_test_notify_register_dispatch = dv_stub_notify_register_dispatch;
    s_dv_test_exe_path = @"/usr/libexec/sharingd";
    dv_swizzle([DVSwizzleBase class], @selector(computeValue:), (IMP)dv_test_swizzled_compute_v1, &g_swizzle_orig_compute);
    dv_runInitOnMainThread();
    T_CHECK(dv_hooksDisabled() == YES);
    T_EQ_INT(g_notify_register_calls, 0);
    T_EQ_INT([[DVSwizzleBase new] computeValue:2], 12);

    // dv_runInitOnMainThread: sysDisabled early exit + DevitrifyCoreReapply
    dv_test_reset_state();
    s_dv_test_notify_register_dispatch = dv_stub_notify_register_dispatch;
    s_dv_test_exe_path = @"/Applications/TestApp.app/Contents/MacOS/TestApp";
    uint8_t cacheByte = 2, flexByte = 3;
    objc_setAssociatedObject([DVTestHost class], (const void *)sel_registerName("dv_appKitMenuGlassCachePointers"),
                             @[[NSValue valueWithPointer:&cacheByte]], OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject([DVTestHost class], (const void *)sel_registerName("dv_appKitFlexiglassCachePointers"),
                             @[[NSValue valueWithPointer:&flexByte]], OBJC_ASSOCIATION_RETAIN);
    [@"1" writeToFile:DEVITRIFY_DISABLED_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    DevitrifyCoreReapply();
    T_CHECK(dv_hooksDisabled() == YES);
    T_EQ_INT(g_notify_register_calls, 1);
    T_EQ_INT(cacheByte, 0);
    T_EQ_INT(flexByte, 0);
    [NSFileManager.defaultManager removeItemAtPath:DEVITRIFY_DISABLED_PATH error:nil];

    // dv_runInitOnMainThread: procBypassed early exit + background DevitrifyInit
    dv_test_reset_state();
    s_dv_test_notify_register_dispatch = dv_stub_notify_register_dispatch;
    s_dv_test_exe_path = @"/Applications/TestApp.app/Contents/MacOS/TestApp";
    cacheByte = 2; flexByte = 3;
    objc_setAssociatedObject([DVTestHost class], (const void *)sel_registerName("dv_appKitMenuGlassCachePointers"),
                             @[[NSValue valueWithPointer:&cacheByte]], OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject([DVTestHost class], (const void *)sel_registerName("dv_appKitFlexiglassCachePointers"),
                             @[[NSValue valueWithPointer:&flexByte]], OBJC_ASSOCIATION_RETAIN);
    dv_markProcessBypassedOnDisk(SIGBUS);
    DevitrifyInit();
    T_CHECK(dv_hooksDisabled() == YES);
    T_EQ_INT(cacheByte, 0);
    T_EQ_INT(flexByte, 0);

    dv_setHooksDisabled(NO);
    dispatch_semaphore_t bgSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        DevitrifyInit();
        dispatch_semaphore_signal(bgSem);
    });
    dispatch_semaphore_wait(bgSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    T_CHECK(dv_hooksDisabled() == YES);
    [NSFileManager.defaultManager removeItemAtPath:dv_processBypassMarkerPath() error:nil];
}

static void test_icon_heuristics_and_crop(void) {
    double scale = 0, cx = 0, cy = 0;

    T_CHECK(dv_shouldStripLayeredIconCGImage(NULL, &scale, &cx, &cy) == NO);
    T_EQ_DBL(scale, 1.0, 1e-6);
    T_EQ_DBL(cx, 0.5, 1e-6);
    T_EQ_DBL(cy, 0.5, 1e-6);

    CGImageRef empty = dv_create_cgimage_with_block(128, 128, nil);
    T_CHECK(dv_shouldStripLayeredIconCGImage(empty, &scale, &cx, &cy) == NO);
    CGImageRelease(empty);

    CGImageRef tiny = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 56, 56, 16, 16, 20, 180, 240, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(tiny, &scale, &cx, &cy) == NO);
    CGImageRelease(tiny);

    CGImageRef mostlyWhite = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 26, 26, 76, 76, 245, 245, 245, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(mostlyWhite, &scale, &cx, &cy) == NO);
    CGImageRelease(mostlyWhite);

    CGImageRef mostlyDark = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 26, 26, 76, 76, 30, 30, 30, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(mostlyDark, &scale, &cx, &cy) == NO);
    CGImageRelease(mostlyDark);

    CGImageRef midGray = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 26, 26, 76, 76, 130, 130, 130, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(midGray, &scale, &cx, &cy) == NO);
    CGImageRelease(midGray);

    CGImageRef offCenter = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 4, 26, 76, 76, 30, 120, 240, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(offCenter, &scale, &cx, &cy) == NO);
    CGImageRelease(offCenter);

    CGImageRef hollow = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 10, 10, 108, 108, 30, 150, 240, 255);
        dv_fill_rect_rgba(b, w, h, 26, 26, 76, 76, 0, 0, 0, 0);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(hollow, &scale, &cx, &cy) == NO);
    CGImageRelease(hollow);

    CGImageRef typeA = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 26, 26, 76, 76, 30, 150, 240, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(typeA, &scale, &cx, &cy) == YES);
    T_EQ_DBL(scale, 0.828 / (76.0 / 128.0), 0.02);
    T_EQ_DBL(cx, 0.5, 0.02);
    T_EQ_DBL(cy, 0.5, 0.02);
    CGImageRelease(typeA);

    CGImageRef typeASmall = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 36, 36, 56, 56, 240, 80, 40, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(typeASmall, &scale, &cx, &cy) == YES);
    T_EQ_DBL(scale, 1.42, 1e-6);
    CGImageRelease(typeASmall);

    CGImageRef typeALarge = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 10, 10, 108, 108, 40, 200, 90, 255);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(typeALarge, &scale, &cx, &cy) == YES);
    T_EQ_DBL(scale, 1.0, 1e-6);
    CGImageRelease(typeALarge);

    CGImageRef typeASemi = dv_create_cgimage_with_block(128, 128, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 26, 26, 76, 76, 30, 150, 240, 80);
    });
    T_CHECK(dv_shouldStripLayeredIconCGImage(typeASemi, &scale, &cx, &cy) == YES);
    T_EQ_DBL(cx, 0.5, 1e-6);
    T_EQ_DBL(cy, 0.5, 1e-6);
    CGImageRelease(typeASemi);

    // dv_cropScaledTypeACGImage (including P3 regression: non-square single-axis crop + NaN center safety)
    T_CHECK(dv_cropScaledTypeACGImage(NULL, 64, 64, 0.5, 0.5) == NULL);
    CGImageRef scaled = dv_create_cgimage_with_block(180, 180, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 90, 90, 0, 220, 0, 255);
        dv_fill_rect_rgba(b, w, h, 90, 90, 90, 90, 0, 0, 220, 255);
        dv_fill_rect_rgba(b, w, h, 70, 70, 40, 40, 220, 0, 0, 255);
    });
    T_CHECK(dv_cropScaledTypeACGImage(scaled, 4, 4, 0.5, 0.5) == scaled);
    T_CHECK(dv_cropScaledTypeACGImage(scaled, 180, 180, 0.5, 0.5) == scaled);
    CGImageRef croppedMid = dv_cropScaledTypeACGImage(scaled, 128, 128, 0.5, 0.5);
    T_CHECK(croppedMid != NULL && croppedMid != scaled);
    T_EQ_UINT(CGImageGetWidth(croppedMid), 128);
    T_EQ_UINT(CGImageGetHeight(croppedMid), 128);
    uint8_t px[4];
    dv_read_pixel(croppedMid, 64, 64, px);
    T_CHECK(px[0] > 200 && px[1] < 20 && px[2] < 20 && px[3] == 255);

    CGImageRef croppedTL = dv_cropScaledTypeACGImage(scaled, 64, 64, 0.0, 0.0);
    dv_read_pixel(croppedTL, 10, 10, px);
    T_CHECK(px[1] > 200 && px[0] < 20);
    CGImageRef croppedBR = dv_cropScaledTypeACGImage(scaled, 64, 64, 1.0, 1.0);
    dv_read_pixel(croppedBR, 54, 54, px);
    T_CHECK(px[2] > 200 && px[0] < 20);

    // Non-square single-dimension crop (180x180 -> 128x180)
    CGImageRef croppedRect = dv_cropScaledTypeACGImage(scaled, 128, 180, NAN, NAN);
    T_CHECK(croppedRect != NULL && croppedRect != scaled);
    T_EQ_UINT(CGImageGetWidth(croppedRect), 128);
    T_EQ_UINT(CGImageGetHeight(croppedRect), 180);
    CGImageRelease(scaled);

    // P1-6 regression: dv_cgImageHasTransparentCorners checks ALL 4 corners accurately!
    T_CHECK(dv_cgImageHasTransparentCorners(NULL) == NO);
    CGImageRef tooSmall = dv_create_cgimage_with_block(4, 4, nil);
    T_CHECK(dv_cgImageHasTransparentCorners(tooSmall) == NO);
    CGImageRelease(tooSmall);

    CGImageRef transCorners = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 8, 8, 48, 48, 50, 150, 250, 255);
    });
    T_CHECK(dv_cgImageHasTransparentCorners(transCorners) == YES);
    CGImageRelease(transCorners);

    CGImageRef opaqueAll = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 64, 64, 250, 250, 250, 255);
    });
    T_CHECK(dv_cgImageHasTransparentCorners(opaqueAll) == NO);
    CGImageRelease(opaqueAll);

    // Only bottom-left transparent (top-left/top-right/bottom-right opaque) -> MUST return NO!
    CGImageRef onlyBottomLeftTrans = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 64, 64, 250, 250, 250, 255);
        dv_fill_rect_rgba(b, w, h, 0, 60, 4, 4, 0, 0, 0, 0);
    });
    T_CHECK(dv_cgImageHasTransparentCorners(onlyBottomLeftTrans) == NO);
    CGImageRelease(onlyBottomLeftTrans);

    // Each individual corner opaque while other 3 transparent -> MUST return NO!
    const size_t cornerCoords[4][2] = { {0, 0}, {63, 0}, {0, 63}, {63, 63} };
    for (int i = 0; i < 4; i++) {
        size_t cxp = cornerCoords[i][0], cyp = cornerCoords[i][1];
        CGImageRef oneOpaque = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
            dv_fill_rect_rgba(b, w, h, 8, 8, 48, 48, 50, 150, 250, 255);
            dv_fill_rect_rgba(b, w, h, cxp, cyp, 1, 1, 255, 255, 255, 255);
        });
        T_CHECK(dv_cgImageHasTransparentCorners(oneOpaque) == NO);
        CGImageRelease(oneOpaque);
    }

    // dv_sampleSquircleCornerPoints (including NULL out-params safety)
    dv_sampleSquircleCornerPoints(NULL, NULL, NULL);
    int tr = -1, wh = -1;
    dv_sampleSquircleCornerPoints(NULL, &tr, &wh);
    T_EQ_INT(tr, 0); T_EQ_INT(wh, 0);
    dv_sampleSquircleCornerPoints((CGImageRef)CFSTR("not-cgimage"), &tr, &wh);
    T_EQ_INT(tr, 0); T_EQ_INT(wh, 0);

    CGImageRef transSq = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 20, 20, 24, 24, 20, 120, 240, 255);
    });
    dv_sampleSquircleCornerPoints(transSq, &tr, &wh);
    T_EQ_INT(tr, 4); T_EQ_INT(wh, 0);
    dv_sampleSquircleCornerPoints(transSq, NULL, NULL);
    CGImageRelease(transSq);

    CGImageRef whiteSq = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 64, 64, 240, 240, 240, 255);
    });
    dv_sampleSquircleCornerPoints(whiteSq, &tr, &wh);
    T_EQ_INT(tr, 0); T_EQ_INT(wh, 4);
    CGImageRelease(whiteSq);

    CGImageRef colorSq = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 64, 64, 30, 120, 220, 255);
    });
    dv_sampleSquircleCornerPoints(colorSq, &tr, &wh);
    T_EQ_INT(tr, 0); T_EQ_INT(wh, 0);
    CGImageRelease(colorSq);
}

static void test_cgimage_data_composite_and_multisized(void) {
    T_CHECK(swizzled_iconStack_returnNo([NSObject new], _cmd_dummy()) == NO);

    CGImageRef src = dv_create_cgimage_with_block(32, 32, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 4, 4, 24, 24, 200, 60, 40, 255);
    });
    NSData *pngData = dv_encode_cgimage(src, CFSTR("public.png"));
    NSData *jpgData = dv_encode_cgimage(src, CFSTR("public.jpeg"));
    T_CHECK(pngData.length >= 8);
    T_CHECK(jpgData.length >= 8);

    s_orig_cgimage_with_data = (IMP)dv_fake_orig_cgimage;
    g_fake_cgimage_orig_ret = src;
    g_fake_cgimage_orig_calls = 0;

    CGImageRef decPng = swizzled_CGImageWithData_iconIndexInfo([NSObject new], _cmd_dummy(), pngData, NULL);
    T_CHECK(decPng != NULL && decPng != src);
    T_EQ_UINT(CGImageGetWidth(decPng), 32);
    T_EQ_UINT(CGImageGetHeight(decPng), 32);
    T_EQ_INT(g_fake_cgimage_orig_calls, 0);

    CGImageRef decJpg = swizzled_CGImageWithData_iconIndexInfo([NSObject new], _cmd_dummy(), jpgData, NULL);
    T_CHECK(decJpg != NULL && decJpg != src);
    T_EQ_UINT(CGImageGetWidth(decJpg), 32);
    T_EQ_INT(g_fake_cgimage_orig_calls, 0);

    // P2-8 regression: raw bytes starting with 00 00 00 0c WITHOUT 'jP  ' skip ImageIO & fall back directly!
    uint8_t fakeJp2[16] = {0x00, 0x00, 0x00, 0x0c, 0x01, 0x02, 0x03, 0x04};
    NSData *fakeJp2Data = [NSData dataWithBytes:fakeJp2 length:sizeof(fakeJp2)];
    T_CHECK(swizzled_CGImageWithData_iconIndexInfo([NSObject new], _cmd_dummy(), fakeJp2Data, NULL) == src);
    T_EQ_INT(g_fake_cgimage_orig_calls, 1);

    NSData *shortData = [NSData dataWithBytes:fakeJp2 length:4];
    T_CHECK(swizzled_CGImageWithData_iconIndexInfo([NSObject new], _cmd_dummy(), shortData, NULL) == src);
    T_EQ_INT(g_fake_cgimage_orig_calls, 2);

    dv_setHooksDisabled(YES);
    T_CHECK(swizzled_CGImageWithData_iconIndexInfo([NSObject new], _cmd_dummy(), pngData, NULL) == src);
    T_EQ_INT(g_fake_cgimage_orig_calls, 3);
    dv_setHooksDisabled(NO);
    CGImageRelease(src);

    // swizzled_composite_imageForSize_scale (including P2-8 self-cycle & mutual-cycle guards!)
    s_orig_composite_imageForSize_scale = (IMP)dv_fake_orig_composite;
    g_fake_composite_orig_calls = 0;
    DVFakeWrappedResource *wr = [DVFakeWrappedResource new];
    DVFakeCompositeResource *cr = [DVFakeCompositeResource new];
    cr.wrappedResource = wr;
    id res = swizzled_composite_imageForSize_scale(cr, sel_registerName("imageForSize:scale:"), CGSizeMake(64, 64), 2.0);
    T_CHECK([res isEqual:@"wrapped-img"]);
    T_EQ_INT(wr.calls, 1);
    T_EQ_INT(g_fake_composite_orig_calls, 0);

    // Self-cycle (cr.wrappedResource == cr) -> falls back to orig without recursion!
    cr.wrappedResource = cr;
    res = swizzled_composite_imageForSize_scale(cr, sel_registerName("imageForSize:scale:"), CGSizeMake(64, 64), 2.0);
    T_CHECK([res isEqual:@"orig-composite"]);
    T_EQ_INT(g_fake_composite_orig_calls, 1);

    // Mutual cycle (cr -> cr2 -> cr) -> guarded by s_in_composite_image_wrap!
    DVFakeCompositeResource *cr2 = [DVFakeCompositeResource new];
    cr.wrappedResource = cr2;
    cr2.wrappedResource = cr;
    res = swizzled_composite_imageForSize_scale(cr, sel_registerName("imageForSize:scale:"), CGSizeMake(64, 64), 2.0);
    T_CHECK([res isEqual:@"orig-composite"]);
    cr.wrappedResource = nil;
    cr2.wrappedResource = nil;

    // swizzled_multisized_imageForSize_scale
    s_dv_test_ifimage_class = [DVFakeIFImage class];
    s_orig_multisized_imageForSize_scale = (IMP)dv_fake_orig_multisized;
    g_fake_multisized_orig_calls = 0;

    CGImageRef shaped = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 8, 8, 48, 48, 40, 160, 240, 255);
    });
    DVFakeMultisizedResource *mr = [DVFakeMultisizedResource new];
    mr.namedImg = [[DVFakeNamedImage alloc] initWithCGImage:shaped];

    DVFakeIFImage *imgExact = swizzled_multisized_imageForSize_scale(mr, _cmd_dummy(), CGSizeMake(32, 32), 2.0);
    T_CHECK([imgExact isKindOfClass:[DVFakeIFImage class]]);
    T_EQ_UINT(imgExact.width, 64);
    T_EQ_UINT(imgExact.height, 64);
    T_EQ_DBL(imgExact.scale, 2.0, 1e-6);

    DVFakeIFImage *imgResized = swizzled_multisized_imageForSize_scale(mr, _cmd_dummy(), CGSizeMake(64, 64), 2.0);
    T_CHECK([imgResized isKindOfClass:[DVFakeIFImage class]]);
    T_EQ_UINT(imgResized.width, 128);
    T_EQ_UINT(imgResized.height, 128);

    // P1-6 regression: negative / NaN / zero / huge sizes do NOT underflow size_t!
    DVFakeIFImage *imgNeg = swizzled_multisized_imageForSize_scale(mr, _cmd_dummy(), CGSizeMake(-10.0, -10.0), 2.0);
    T_CHECK([imgNeg isKindOfClass:[DVFakeIFImage class]]);
    T_EQ_UINT(imgNeg.width, 64);
    DVFakeIFImage *imgNan = swizzled_multisized_imageForSize_scale(mr, _cmd_dummy(), CGSizeMake(NAN, 64.0), 2.0);
    T_CHECK([imgNan isKindOfClass:[DVFakeIFImage class]]);
    T_EQ_UINT(imgNan.width, 64);
    CGImageRelease(shaped);

    // Grayscale fallback to DisplayP3
    {
        uint8_t *gbuf = (uint8_t *)calloc(32 * 32 * 2, 1);
        for (size_t y = 8; y < 24; y++) {
            for (size_t x = 8; x < 24; x++) {
                gbuf[(y * 32 + x) * 2 + 0] = 200;
                gbuf[(y * 32 + x) * 2 + 1] = 255;
            }
        }
        CGColorSpaceRef gcs = CGColorSpaceCreateDeviceGray();
        CGContextRef gctx = CGBitmapContextCreate(gbuf, 32, 32, 8, 32 * 2, gcs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(gcs);
        CGImageRef grayImg = gctx ? CGBitmapContextCreateImage(gctx) : NULL;
        if (gctx) CGContextRelease(gctx);
        free(gbuf);
        if (grayImg) {
            mr.namedImg = [[DVFakeNamedImage alloc] initWithCGImage:grayImg];
            DVFakeIFImage *imgGrayScaled = swizzled_multisized_imageForSize_scale(mr, _cmd_dummy(), CGSizeMake(32, 32), 2.0);
            T_CHECK([imgGrayScaled isKindOfClass:[DVFakeIFImage class]]);
            T_EQ_UINT(imgGrayScaled.width, 64);
            CGImageRelease(grayImg);
        }
    }

    dv_setHooksDisabled(YES);
    id disRes = swizzled_multisized_imageForSize_scale(mr, _cmd_dummy(), CGSizeMake(64, 64), 2.0);
    T_CHECK([disRes isEqual:@"orig-multisized"]);
    T_EQ_INT(g_fake_multisized_orig_calls, 1);
    dv_setHooksDisabled(NO);

    CGImageRef square = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 64, 64, 240, 120, 30, 255);
    });
    mr.namedImg = [[DVFakeNamedImage alloc] initWithCGImage:square];
    id fallback = swizzled_multisized_imageForSize_scale(mr, _cmd_dummy(), CGSizeMake(64, 64), 2.0);
    T_CHECK([fallback isEqual:@"orig-multisized"]);
    T_EQ_INT(g_fake_multisized_orig_calls, 2);
    CGImageRelease(square);
}

static void test_icon_rendering_pipeline(void) {
    s_orig_finalizedIconWithDescriptor = (IMP)dv_fake_orig_finalizedIcon;
    s_orig_renderedSystemGlassIcon = (IMP)dv_fake_orig_renderedSysGlass;
    s_orig_renderedIcon = (IMP)dv_fake_orig_renderedSysGlass;
    s_icrGlobalConfigClass = Nil;
    s_icrGlobalConfigOffset = -1;

    DVFakeICRGlobalConfig *cfg = [DVFakeICRGlobalConfig new];

    // --- Type A pipeline with NSCopying descriptor (P1-4 regression: caller's desc untouched!) ---
    DVFakeLayerStack *stackA = [DVFakeLayerStack new];
    stackA.isTypeB = NO;
    DVFakeICRDescriptor *descA = [DVFakeICRDescriptor new];
    descA.size = CGSizeMake(32, 32);
    descA.scale = 1;
    descA.forceClearBackground = NO;

    g_fake_render_calls = 0;
    id finA1 = swizzled_finalizedIconWithDescriptor(stackA, sel_registerName("finalizedIconWithDescriptor:error:"), descA, NULL);
    T_CHECK(finA1 != nil);
    T_CHECK(descA.forceClearBackground == NO); // caller's NSCopying desc was NOT mutated!
    T_CHECK(((DVFakeICRFinalizedIcon *)finA1).forceClear == YES);

    CGImageRef outA1 = swizzled_renderedSystemGlassIcon(finA1, sel_registerName("renderedSystemGlassCompatibleIconWithConfiguration:"), cfg);
    T_CHECK(outA1 != NULL);
    T_EQ_UINT(CGImageGetWidth(outA1), 32);
    T_EQ_UINT(CGImageGetHeight(outA1), 32);
    T_EQ_UINT(g_fake_render_last_steps, 0x888ULL);
    T_EQ_UINT(cfg->globalConfiguration.steps, 0xfffULL);
    // P3 regression: temporary strong refs cleared from fin after render
    T_CHECK(objc_getAssociatedObject(finA1, kDVStackRefKey) == nil);
    T_CHECK(objc_getAssociatedObject(finA1, kDVDescRefKey) == nil);
    // P1-4 regression: atomic immutable decision bundle on stack
    NSDictionary *bundleA = objc_getAssociatedObject(stackA, kDVStackDecisionKey);
    T_CHECK([bundleA isKindOfClass:[NSDictionary class]]);
    T_CHECK([bundleA[@"strip"] boolValue] == YES);
    T_CHECK([bundleA[@"scale"] doubleValue] > 1.3);

    // Type A cached second finalize at 64x64@2x -> fast path stores cropInfo without retaining stack
    descA.size = CGSizeMake(64, 64);
    descA.scale = 2;
    g_fake_render_calls = 0;
    id finA2 = swizzled_finalizedIconWithDescriptor(stackA, sel_registerName("finalizedIconWithDescriptor:error:"), descA, NULL);
    T_CHECK(objc_getAssociatedObject(finA2, kDVTargetCropInfoKey) != nil);
    T_CHECK(objc_getAssociatedObject(finA2, kDVStackRefKey) == nil);
    T_EQ_DBL(descA.size.width, 64.0, 1e-6);
    CGImageRef outA2 = swizzled_renderedIcon(finA2, sel_registerName("renderedIconWithConfiguration:"), cfg);
    T_CHECK(outA2 != NULL);
    T_EQ_UINT(CGImageGetWidth(outA2), 128);
    T_EQ_UINT(CGImageGetHeight(outA2), 128);
    T_EQ_INT(g_fake_render_calls, 1);
    T_EQ_UINT(g_fake_render_last_steps, 0x888ULL);

    // Non-copying descriptor also has size/scale/forceClear restored via @try/@finally
    DVFakeNonCopyingDescriptor *ncDesc = [DVFakeNonCopyingDescriptor new];
    ncDesc.size = CGSizeMake(48, 48);
    ncDesc.scale = 2;
    ncDesc.forceClearBackground = NO;
    id finNC = swizzled_finalizedIconWithDescriptor(stackA, sel_registerName("finalizedIconWithDescriptor:error:"), ncDesc, NULL);
    T_CHECK(finNC != nil);
    T_EQ_DBL(ncDesc.size.width, 48.0, 1e-6);
    T_CHECK(ncDesc.forceClearBackground == NO);

    // --- Type B pipeline ---
    DVFakeLayerStack *stackB = [DVFakeLayerStack new];
    stackB.isTypeB = YES;
    DVFakeICRDescriptor *descB = [DVFakeICRDescriptor new];
    descB.size = CGSizeMake(64, 64);
    descB.scale = 2;
    descB.forceClearBackground = YES;

    id finB1 = swizzled_finalizedIconWithDescriptor(stackB, sel_registerName("finalizedIconWithDescriptor:error:"), descB, NULL);
    CGImageRef outB1 = swizzled_renderedIcon(finB1, sel_registerName("renderedIconWithConfiguration:"), cfg);
    T_CHECK(outB1 != NULL);
    T_EQ_UINT(g_fake_render_last_steps, 0x889ULL);
    T_CHECK(descB.forceClearBackground == YES); // caller's copyable desc untouched!
    NSDictionary *bundleB = objc_getAssociatedObject(stackB, kDVStackDecisionKey);
    T_CHECK([bundleB isKindOfClass:[NSDictionary class]] && [bundleB[@"strip"] boolValue] == NO);

    // Type B cached second finalize -> kDVForceKeepKey set -> renders directly with 0x889ULL
    g_fake_render_calls = 0;
    id finB2 = swizzled_finalizedIconWithDescriptor(stackB, sel_registerName("finalizedIconWithDescriptor:error:"), descB, NULL);
    T_CHECK([objc_getAssociatedObject(finB2, kDVForceKeepKey) boolValue] == YES);
    CGImageRef outB2 = swizzled_renderedSystemGlassIcon(finB2, sel_registerName("renderedSystemGlassCompatibleIconWithConfiguration:"), cfg);
    T_CHECK(outB2 != NULL);
    T_EQ_INT(g_fake_render_calls, 1);
    T_EQ_UINT(g_fake_render_last_steps, 0x889ULL);

    // P1-4c regression: concurrent Type B fin created before cachedDecision=@NO MUST now
    // re-finalize with forceClearBackground=NO and render with 0x889ULL (NOT 0x888ULL)!
    DVFakeICRFinalizedIcon *finBRace = [DVFakeICRFinalizedIcon new];
    finBRace.pxW = 128; finBRace.pxH = 128; finBRace.isTypeB = YES; finBRace.forceClear = YES;
    objc_setAssociatedObject(finBRace, kDVStackRefKey, stackB, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(finBRace, kDVDescRefKey, descB, OBJC_ASSOCIATION_RETAIN);
    g_fake_render_last_steps = 0;
    CGImageRef outBRace = swizzled_renderedIcon(finBRace, sel_registerName("renderedIconWithConfiguration:"), cfg);
    T_CHECK(outBRace != NULL);
    T_EQ_UINT(g_fake_render_last_steps, 0x889ULL);
    T_CHECK([objc_getAssociatedObject(finBRace, kDVForceKeepKey) boolValue] == YES);
    T_CHECK(objc_getAssociatedObject(finBRace, kDVStackRefKey) == nil);

    // Disabled hooks pass-through
    dv_setHooksDisabled(YES);
    g_fake_render_last_steps = 0;
    CGImageRef outDis = swizzled_renderedIcon(finB2, sel_registerName("renderedIconWithConfiguration:"), cfg);
    T_CHECK(outDis != NULL);
    T_EQ_UINT(g_fake_render_last_steps, 0xfffULL);
    CGImageRef outDisSys = swizzled_renderedSystemGlassIcon(finB2, sel_registerName("renderedSystemGlassCompatibleIconWithConfiguration:"), cfg);
    T_CHECK(outDisSys != NULL);
    id finDis = swizzled_finalizedIconWithDescriptor(stackA, sel_registerName("finalizedIconWithDescriptor:error:"), descA, NULL);
    T_CHECK(finDis != nil);
    dv_setHooksDisabled(NO);

    // Edge cases: nil cfg, fin without stack, fin without desc
    DVFakeICRFinalizedIcon *bareFin = [DVFakeICRFinalizedIcon new];
    bareFin.pxW = 64; bareFin.pxH = 64;
    T_CHECK(swizzled_renderedIcon(bareFin, sel_registerName("renderedIconWithConfiguration:"), nil) != NULL);
    objc_setAssociatedObject(bareFin, kDVStackRefKey, stackA, OBJC_ASSOCIATION_RETAIN);
    T_CHECK(swizzled_renderedIcon(bareFin, sel_registerName("renderedIconWithConfiguration:"), cfg) != NULL);
}

static void test_isicon_manager_appearance_and_tilelayer(void) {
    // IFImageInspector isCenterPixelTransparent
    s_orig_isCenterPixelTransparent = (IMP)dv_fake_orig_center_transparent;
    T_CHECK(swizzled_isCenterPixelTransparent([NSObject new], _cmd_dummy()) == NO);
    dv_setHooksDisabled(YES);
    T_CHECK(swizzled_isCenterPixelTransparent([NSObject new], _cmd_dummy()) == YES);
    dv_setHooksDisabled(NO);

    // dv_normalizeISImageDescriptor (non-template normalized; templateVariant == YES preserved)
    DVFakeISImageDescriptor *d = [DVFakeISImageDescriptor new];
    d.templateVariant = NO;
    d.appearance = 2; d.appearanceVariant = 3; d.background = 1;
    dv_normalizeISImageDescriptor(d);
    T_EQ_INT(d.appearance, 0);
    T_EQ_INT(d.appearanceVariant, 0);
    T_EQ_UINT(d.background, 0);

    d.templateVariant = YES;
    d.appearance = 2; d.appearanceVariant = 3; d.background = 1;
    dv_normalizeISImageDescriptor(d);
    T_EQ_INT(d.appearance, 2);
    T_EQ_INT(d.appearanceVariant, 3);
    T_EQ_UINT(d.background, 1);

    d.templateVariant = NO;
    d.appearance = 2; d.appearanceVariant = 3; d.background = 1;
    dv_setHooksDisabled(YES);
    dv_normalizeISImageDescriptor(d);
    T_EQ_INT(d.appearance, 2);
    dv_setHooksDisabled(NO);

    // Real IconServices ISImageDescriptor templateVariant digest preservation check (hermetic)
    void *isHandle = dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_LAZY | RTLD_LOCAL);
    if (isHandle) {
        Class realDescCls = objc_getClass("ISImageDescriptor");
        SEL setTmplSel = sel_registerName("setTemplateVariant:");
        SEL appSel = sel_registerName("appearance");
        SEL setAppSel = sel_registerName("setAppearance:");
        SEL digestSel = sel_registerName("digest");
        if (realDescCls &&
            [realDescCls instancesRespondToSelector:setTmplSel] &&
            [realDescCls instancesRespondToSelector:appSel] &&
            [realDescCls instancesRespondToSelector:setAppSel] &&
            [realDescCls instancesRespondToSelector:digestSel]) {
            id realDesc = [realDescCls new];
            ((void (*)(id, SEL, BOOL))objc_msgSend)(realDesc, setTmplSel, YES);
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(realDesc, setAppSel, 1);
            if ([realDesc respondsToSelector:@selector(setBackground:)]) {
                [realDesc setBackground:1];
            }
            id digestBefore = ((id (*)(id, SEL))objc_msgSend)(realDesc, digestSel);
            dv_normalizeISImageDescriptor(realDesc);
            id digestAfter = ((id (*)(id, SEL))objc_msgSend)(realDesc, digestSel);
            T_EQ_INT(((NSInteger (*)(id, SEL))objc_msgSend)(realDesc, appSel), 1);
            if ([realDesc respondsToSelector:@selector(background)]) {
                T_EQ_UINT([realDesc background], 1);
            }
            if (digestBefore && digestAfter) {
                T_CHECK([digestBefore isEqual:digestAfter]);
            }
        }
    }

    // dv_isISImagePlaceholderOrNil
    T_CHECK(dv_isISImagePlaceholderOrNil(nil) == YES);
    DVFakeISImage *phImg = [DVFakeISImage new]; phImg.placeholder = YES;
    DVFakeISImage *okImg = [DVFakeISImage new]; okImg.placeholder = NO;
    T_CHECK(dv_isISImagePlaceholderOrNil(phImg) == YES);
    T_CHECK(dv_isISImagePlaceholderOrNil(okImg) == NO);
    T_CHECK(dv_isISImagePlaceholderOrNil([NSObject new]) == NO);

    // IconServices store.index invalidation & non-locking ENOENT retry regression:
    // NEVER calls _init or no-op [cache clear], always invalidates [storeIndex invalidate],
    // never locks generation while store.index is ENOENT/0-byte (100ms throttle), and heals+locks
    // immediately once store.index lands on disk.
    atomic_store_explicit(&s_dv_last_healed_generation, 0, memory_order_release);
    atomic_store_explicit(&s_dv_saw_enoent_generation, 0, memory_order_release);
    atomic_store_explicit(&s_dv_last_enoent_heal_ns, 0, memory_order_release);

    DVFakeISIconManager *mgr = [DVFakeISIconManager new];
    DVFakeIconCache *cache = [DVFakeIconCache new];
    DVFakeStoreIndex *storeIndex = [DVFakeStoreIndex new];
    cache.storeIndex = storeIndex;
    mgr.iconCache = cache;
    g_fake_icon_mgr_singleton = mgr;
    g_fake_icon_mgr_shared_calls = 0;
    s_dv_test_icon_manager_class = [DVFakeISIconManager class];
    s_dv_test_use_nsapp_override = NO;
    s_dv_test_nsapp_override = nil;
    s_dv_test_exe_path = @"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder";

    // 1. Missing store.index (ENOENT) -> calls [storeIndex invalidate], NEVER _init or clear, does NOT lock generation
    NSString *storeIdxPath = [g_temp_root stringByAppendingPathComponent:@"store.index"];
    [NSFileManager.defaultManager removeItemAtPath:storeIdxPath error:nil];
    storeIndex.indexFileURL = [NSURL fileURLWithPath:storeIdxPath];
    cache.cacheURL = [NSURL fileURLWithPath:g_temp_root];
    uint64_t curGen = atomic_load_explicit(&s_dv_reload_generation, memory_order_acquire);

    dv_healISIconManagerIfNeeded(NO);
    T_EQ_INT(mgr.initCalls, 0);
    T_EQ_INT(cache.clearCalls, 0);
    T_EQ_INT(storeIndex.invalidateCalls, 1);
    T_CHECK(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire) != curGen);
    T_EQ_UINT(atomic_load_explicit(&s_dv_saw_enoent_generation, memory_order_acquire), curGen);

    // 2. Throttled within 100ms while ENOENT persists (both force=NO and force=YES), still does not lock generation
    dv_healISIconManagerIfNeeded(NO);
    dv_healISIconManagerIfNeeded(YES);
    T_EQ_INT(storeIndex.invalidateCalls, 1);
    T_CHECK(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire) != curGen);

    // 3. After >100ms elapsed while still ENOENT -> invalidates again, still does NOT lock generation
    atomic_store_explicit(&s_dv_last_enoent_heal_ns, 1ULL, memory_order_release);
    dv_healISIconManagerIfNeeded(NO);
    T_EQ_INT(storeIndex.invalidateCalls, 2);
    T_CHECK(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire) != curGen);

    // 4. 0-byte incomplete store.index is still treated as missing -> invalidates after throttle, does NOT lock generation
    [[NSData data] writeToFile:storeIdxPath atomically:YES];
    atomic_store_explicit(&s_dv_last_enoent_heal_ns, 1ULL, memory_order_release);
    dv_healISIconManagerIfNeeded(NO);
    T_EQ_INT(storeIndex.invalidateCalls, 3);
    T_CHECK(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire) != curGen);

    // 5. Once non-empty store.index lands on disk -> immediate final invalidate (no 100ms wait) + lock generation!
    [@"store-index-payload" writeToFile:storeIdxPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_healISIconManagerIfNeeded(NO);
    T_EQ_INT(storeIndex.invalidateCalls, 4);
    T_EQ_UINT(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire), curGen);
    T_EQ_UINT(atomic_load_explicit(&s_dv_saw_enoent_generation, memory_order_acquire), 0ULL);

    // Locked generation: subsequent calls in same generation do not invalidate again
    dv_healISIconManagerIfNeeded(NO);
    dv_healISIconManagerIfNeeded(YES);
    T_EQ_INT(storeIndex.invalidateCalls, 4);

    // 6. cacheURL fallback when storeIndex.indexFileURL == nil resolves <cacheURL>/store.index
    NSString *fallbackDir = [g_temp_root stringByAppendingPathComponent:@"is-fallback-cache"];
    [NSFileManager.defaultManager createDirectoryAtPath:fallbackDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *fallbackIdx = [fallbackDir stringByAppendingPathComponent:@"store.index"];
    [NSFileManager.defaultManager removeItemAtPath:fallbackIdx error:nil];
    storeIndex.indexFileURL = nil;
    cache.cacheURL = [NSURL fileURLWithPath:fallbackDir];
    curGen = atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel) + 1ULL;

    dv_healISIconManagerIfNeeded(NO);
    T_EQ_INT(storeIndex.invalidateCalls, 5);
    T_CHECK(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire) != curGen);

    [@"fallback-index" writeToFile:fallbackIdx atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dv_healISIconManagerIfNeeded(NO);
    T_EQ_INT(storeIndex.invalidateCalls, 6);
    T_EQ_UINT(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire), curGen);

    // Next reload generation with existing store.index -> force=NO skips, force=YES invalidates once and locks
    curGen = atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel) + 1ULL;
    dv_healISIconManagerIfNeeded(NO);
    T_EQ_INT(storeIndex.invalidateCalls, 6);
    dv_healISIconManagerIfNeeded(YES);
    T_EQ_INT(storeIndex.invalidateCalls, 7);
    T_EQ_UINT(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire), curGen);
    dv_healISIconManagerIfNeeded(YES);
    T_EQ_INT(storeIndex.invalidateCalls, 7);

    // 7. Sandbox EACCES path (chmod 0000 parent dir) -> stat() fails with EACCES:
    //    force=NO MUST NOT invalidate; force=YES invalidates once and locks generation.
    if (geteuid() != 0) {
        curGen = atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel) + 1ULL;
        NSString *lockedDir = [g_temp_root stringByAppendingPathComponent:@"noaccess"];
        [NSFileManager.defaultManager createDirectoryAtPath:lockedDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *innerIdx = [lockedDir stringByAppendingPathComponent:@"store.index"];
        [@"x" writeToFile:innerIdx atomically:YES encoding:NSUTF8StringEncoding error:nil];
        chmod(lockedDir.UTF8String, 0000);
        storeIndex.indexFileURL = [NSURL fileURLWithPath:innerIdx];
        cache.cacheURL = [NSURL fileURLWithPath:lockedDir];

        dv_healISIconManagerIfNeeded(NO);
        T_EQ_INT(storeIndex.invalidateCalls, 7); // EACCES ignored!
        dv_healISIconManagerIfNeeded(YES);
        T_EQ_INT(storeIndex.invalidateCalls, 8); // forced live heal under sandbox succeeds & locks
        T_EQ_UINT(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire), curGen);

        chmod(lockedDir.UTF8String, 0755);
        [NSFileManager.defaultManager removeItemAtPath:lockedDir error:nil];
    }

    // 8. Cold-launch NSApp == nil guard in dv_proactivelyHealIconManagerIfLive:
    //    NEVER instantiates [ISIconManager sharedInstance] during constructor before store.index lands!
    storeIndex.indexFileURL = [NSURL fileURLWithPath:storeIdxPath];
    curGen = atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel) + 1ULL;
    g_fake_icon_mgr_shared_calls = 0;
    s_dv_test_use_nsapp_override = YES;
    s_dv_test_nsapp_override = nil;
    s_dv_test_exe_path = @"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder";
    dv_proactivelyHealIconManagerIfLive();
    T_EQ_INT(g_fake_icon_mgr_shared_calls, 0);
    T_EQ_INT(storeIndex.invalidateCalls, 8);

    s_dv_test_exe_path = @"/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock";
    dv_proactivelyHealIconManagerIfLive();
    T_EQ_INT(g_fake_icon_mgr_shared_calls, 0);
    T_EQ_INT(storeIndex.invalidateCalls, 8);

    // Live hot-reload (NSApp != nil) proactively heals Finder/Dock, but not non-Finder/Dock apps
    s_dv_test_nsapp_override = [NSObject new];
    s_dv_test_exe_path = @"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder";
    dv_proactivelyHealIconManagerIfLive();
    T_CHECK(g_fake_icon_mgr_shared_calls >= 1);
    T_EQ_INT(storeIndex.invalidateCalls, 9);
    T_EQ_UINT(atomic_load_explicit(&s_dv_last_healed_generation, memory_order_acquire), curGen);

    atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel);
    s_dv_test_exe_path = @"/Applications/Launchpad.app/Contents/MacOS/Launchpad";
    s_dv_test_bundle_id = @"com.mac.launchpad";
    dv_proactivelyHealIconManagerIfLive();
    T_EQ_INT(storeIndex.invalidateCalls, 10);
    s_dv_test_bundle_id = nil;

    atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel);
    s_dv_test_exe_path = @"/Applications/Safari.app/Contents/MacOS/Safari";
    dv_proactivelyHealIconManagerIfLive();
    T_EQ_INT(storeIndex.invalidateCalls, 10);
    s_dv_test_use_nsapp_override = NO;
    s_dv_test_nsapp_override = nil;

    // 9. Skipped for iconservicesagent / iconservicesd
    atomic_fetch_add_explicit(&s_dv_reload_generation, 1, memory_order_acq_rel);
    s_dv_test_exe_path = @"/System/Library/CoreServices/iconservicesagent";
    dv_healISIconManagerIfNeeded(YES);
    T_EQ_INT(storeIndex.invalidateCalls, 10);
    T_EQ_INT(cache.clearCalls, 0);
    T_EQ_INT(mgr.initCalls, 0);
    s_dv_test_exe_path = @"/Applications/Finder.app/Contents/MacOS/Finder";
    [NSFileManager.defaultManager removeItemAtPath:fallbackDir error:nil];
    [NSFileManager.defaultManager removeItemAtPath:storeIdxPath error:nil];

    // ISIcon prepare/generate/fetch swizzles (no usleep, no per-icon _init!)
    s_orig_isicon_prepareImages = (IMP)dv_fake_orig_isicon_prep;
    s_orig_isicon_underscorePrepareImages = (IMP)dv_fake_orig_isicon_prep;
    s_orig_isicon_generateImageWithDescriptor = (IMP)dv_fake_orig_isicon_fetch;
    s_orig_isicon_imageForDescriptor = (IMP)dv_fake_orig_isicon_fetch;
    s_orig_isicon_imageForDescriptor_short = (IMP)dv_fake_orig_isicon_fetch;

    DVFakeISIcon *icon = [DVFakeISIcon new];
    DVFakeISImageDescriptor *d2 = [DVFakeISImageDescriptor new];
    d2.appearance = 1; d2.appearanceVariant = 2; d2.background = 1;
    g_fake_isicon_prep_orig = 0;
    swizzled_isicon_prepareImages(icon, _cmd_dummy(), @[d2]);
    T_EQ_INT(g_fake_isicon_prep_orig, 1);
    T_EQ_INT(d2.appearance, 0);
    T_EQ_INT(d2.appearanceVariant, 0);
    T_EQ_UINT(d2.background, 0);

    d2.appearance = 2;
    swizzled_isicon_underscorePrepareImages(icon, _cmd_dummy(), @[d2]);
    T_EQ_INT(g_fake_isicon_prep_orig, 2);
    T_EQ_INT(d2.appearance, 0);

    // generateImageWithDescriptor performs single non-blocking retry without calling _init
    icon.failCountRemaining = 1;
    DVFakeISImage *genImg = swizzled_isicon_generateImageWithDescriptor(icon, _cmd_dummy(), d2);
    T_CHECK(genImg != nil && genImg.placeholder == NO);
    T_EQ_INT(mgr.initCalls, 0);

    // imageForImageDescriptor retries once via _prepareImagesForImageDescriptors: without calling _init
    icon.failCountRemaining = 1;
    icon.underscorePrepareCalls = 0;
    DVFakeISImage *fetched = swizzled_isicon_imageForDescriptor(icon, _cmd_dummy(), d2);
    T_CHECK(fetched != nil && fetched.placeholder == NO);
    T_EQ_INT(icon.underscorePrepareCalls, 1);
    T_EQ_INT(mgr.initCalls, 0);

    icon.failCountRemaining = 0;
    DVFakeISImage *fetchedShort = swizzled_isicon_imageForDescriptor_short(icon, _cmd_dummy(), d2);
    T_CHECK(fetchedShort != nil && fetchedShort.placeholder == NO);

    // Public prepareImagesForImageDescriptors: fallback
    s_orig_isicon_imageForDescriptor = (IMP)dv_fake_orig_isicon_public_fetch;
    DVFakeISIconPublicOnly *pubIcon = [DVFakeISIconPublicOnly new];
    pubIcon.failCountRemaining = 1;
    DVFakeISImage *pubImg = swizzled_isicon_imageForDescriptor(pubIcon, _cmd_dummy(), d2);
    T_CHECK(pubImg != nil && pubImg.placeholder == NO);
    T_EQ_INT(pubIcon.prepareCalls, 1);

    g_fake_icon_mgr_singleton = nil;

    // dv_classImplementingSelector
    T_CHECK(dv_classImplementingSelector([DVSwizzleChild class], @selector(unswizzledBaseMethod)) == [DVSwizzleBase class]);
    T_CHECK(dv_classImplementingSelector([DVSwizzleChild class], @selector(childOnlyMethod)) == [DVSwizzleChild class]);
    T_CHECK(dv_classImplementingSelector([DVSwizzleChild class], sel_registerName("dv_missing_sel")) == Nil);
    T_CHECK(dv_classImplementingSelector(Nil, @selector(unswizzledBaseMethod)) == Nil);

    // IconAppearance swizzles (including P2-8 regression: NSUInteger does not truncate >= 256!)
    s_orig_iconAppearance_style = (IMP)dv_fake_orig_appearance_style;
    s_orig_iconAppearance_iconDesc = (IMP)dv_fake_orig_appearance_desc;
    s_orig_iconAppearance_mitigatedDesc = (IMP)dv_fake_orig_appearance_desc;
    DVFakeIconAppearance *app = [DVFakeIconAppearance new];
    app.desc = [DVFakeISImageDescriptor new];
    app.desc.appearance = 2; app.desc.appearanceVariant = 1; app.desc.background = 1;

    T_EQ_UINT(swizzled_iconAppearance_style(app, _cmd_dummy()), 0);
    id nd = swizzled_iconAppearance_iconDesc(app, _cmd_dummy());
    T_CHECK(nd == app.desc);
    T_EQ_INT(app.desc.appearance, 0);
    T_EQ_INT(app.desc.appearanceVariant, 0);
    T_EQ_UINT(app.desc.background, 0);

    app.desc.appearance = 1; app.desc.background = 2;
    swizzled_iconAppearance_mitigatedDesc(app, _cmd_dummy());
    T_EQ_INT(app.desc.appearance, 0);
    T_EQ_UINT(app.desc.background, 0);

    g_fake_appearance_style_ret = 512;
    dv_setHooksDisabled(YES);
    T_EQ_UINT(swizzled_iconAppearance_style(app, _cmd_dummy()), 512);
    dv_setHooksDisabled(NO);

    // Dock DOCKTileLayer swizzles (macOS 26 & stock macOS 27.2 selectors + P2-8 re-entrancy guard!)
    s_orig_tileLayer_setGlassBgStyle = (IMP)dv_fake_orig_tile_setGlass;
    s_orig_tileLayer_setImage2 = (IMP)dv_fake_orig_tile_setImage2;
    s_orig_tileLayer_setImageFilter = (IMP)dv_fake_orig_tile_setImageFilter;
    s_orig_tileLayer_setImageSDF = (IMP)dv_fake_orig_tile_setImageSDF;
    s_orig_tileLayer_setImageFilterSDF = (IMP)dv_fake_orig_tile_setImageFilterSDF;
    s_orig_tileLayer_setReplacementAppImage = (IMP)dv_fake_orig_tile_setReplacement;
    s_orig_tileLayer_setReplacementAppImageFilter = (IMP)dv_fake_orig_tile_setReplacementFilter;
    s_orig_tileLayer_setReplacementExtraImageFilter = (IMP)dv_fake_orig_tile_setReplacementFilter;

    DVFakeTileLayer *tile = [DVFakeTileLayer new];
    g_tile_orig_calls = 0; g_tile_last_style = 99;
    swizzled_tileLayer_setGlassBgStyle(tile, _cmd_dummy(), 5);
    T_EQ_UINT(g_tile_last_style, 0);
    T_EQ_INT(g_tile_orig_calls, 1);

    CGImageRef whiteSq = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 64, 64, 240, 240, 240, 255);
    });
    CGImageRef transTypeA = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 20, 20, 24, 24, 30, 140, 240, 255);
    });
    CGImageRef colorRep = dv_create_cgimage_with_block(64, 64, ^(uint8_t *b, size_t w, size_t h) {
        dv_fill_rect_rgba(b, w, h, 0, 0, 64, 64, 30, 140, 240, 255);
    });

    // Re-entrant _removeReplacementAppImage call terminates cleanly (only called once!)
    tile.imageLayer.contents = (__bridge id)whiteSq;
    tile.removeReplacementCalls = 0;
    tile.triggerReentry = YES;
    tile->reenterImg = transTypeA;
    swizzled_tileLayer_setImageSDF(tile, _cmd_dummy(), transTypeA, 4, nil);
    T_EQ_INT(tile.removeReplacementCalls, 1);
    T_EQ_UINT(g_tile_last_style, 0);
    tile.triggerReentry = NO;

    // Stock macOS 27.2 DOCKTileLayer image setters also force style=0 and strip early white squircles
    tile.imageLayer.contents = (__bridge id)whiteSq;
    tile.removeReplacementCalls = 0;
    swizzled_tileLayer_setImage2(tile, _cmd_dummy(), transTypeA, 3);
    T_EQ_INT(tile.removeReplacementCalls, 1);
    T_EQ_UINT(g_tile_last_style, 0);

    swizzled_tileLayer_setImageFilter(tile, _cmd_dummy(), transTypeA, 5, @"filter");
    T_EQ_INT(tile.removeReplacementCalls, 2);
    T_EQ_UINT(g_tile_last_style, 0);

    swizzled_tileLayer_setImageFilterSDF(tile, _cmd_dummy(), transTypeA, 6, @"filter", @"sdf");
    T_EQ_INT(tile.removeReplacementCalls, 3);
    T_EQ_UINT(g_tile_last_style, 0);

    // Existing unjailed Type A + incoming white squircle replacement -> rejected across 26 & 27.2 selectors!
    tile.imageLayer.contents = (__bridge id)transTypeA;
    int prevOrig = g_tile_orig_calls;
    swizzled_tileLayer_setReplacementAppImage(tile, _cmd_dummy(), whiteSq, 4);
    swizzled_tileLayer_setReplacementAppImageFilter(tile, _cmd_dummy(), whiteSq, 4, @"filter");
    swizzled_tileLayer_setReplacementExtraImageFilter(tile, _cmd_dummy(), whiteSq, 4, @"filter");
    T_EQ_INT(g_tile_orig_calls, prevOrig);

    // Existing unjailed Type A + incoming colored replacement -> allowed with style=0
    swizzled_tileLayer_setReplacementAppImage(tile, _cmd_dummy(), colorRep, 4);
    T_EQ_INT(g_tile_orig_calls, prevOrig + 1);
    T_EQ_UINT(g_tile_last_style, 0);
    swizzled_tileLayer_setReplacementAppImageFilter(tile, _cmd_dummy(), colorRep, 4, @"filter");
    T_EQ_INT(g_tile_orig_calls, prevOrig + 2);
    T_EQ_UINT(g_tile_last_style, 0);
    swizzled_tileLayer_setReplacementExtraImageFilter(tile, _cmd_dummy(), colorRep, 4, @"filter");
    T_EQ_INT(g_tile_orig_calls, prevOrig + 3);
    T_EQ_UINT(g_tile_last_style, 0);

    // Disabled -> preserves original style on all variants
    dv_setHooksDisabled(YES);
    swizzled_tileLayer_setImageFilterSDF(tile, _cmd_dummy(), whiteSq, 8, @"filter", @"sdf");
    T_EQ_UINT(g_tile_last_style, 8);
    swizzled_tileLayer_setReplacementAppImage(tile, _cmd_dummy(), whiteSq, 7);
    T_EQ_UINT(g_tile_last_style, 7);
    swizzled_tileLayer_setReplacementAppImageFilter(tile, _cmd_dummy(), whiteSq, 9, @"filter");
    T_EQ_UINT(g_tile_last_style, 9);
    swizzled_tileLayer_setReplacementExtraImageFilter(tile, _cmd_dummy(), whiteSq, 11, @"filter");
    T_EQ_UINT(g_tile_last_style, 11);
    dv_setHooksDisabled(NO);

    CGImageRelease(whiteSq);
    CGImageRelease(transTypeA);
    CGImageRelease(colorRep);
}

#if defined(__arm64__)
typedef struct {
    os_unfair_lock lock;
    uint32_t _pad;
    uintptr_t storage;
} DVSyntheticSolariumMutex;

typedef struct {
    uint64_t isa;
    uint64_t refcount;
    uint64_t count;
    uint64_t cap;
    uint8_t entries[16][16];
} DVSyntheticSolariumStorage;

static void dv_test_clear_solarium_orig_entries(void) {
    os_unfair_lock_lock(&s_registry_lock);
    [dv_registryMapLocked("dv_swiftUISolariumOrigEntries") removeAllObjects];
    os_unfair_lock_unlock(&s_registry_lock);
}

static DVSyntheticSolariumMutex *g_synth_solarium_mutex = NULL;
static intptr_t *g_synth_solarium_once = NULL;
static DVSyntheticSolariumStorage *g_synth_solarium_writable_storage = NULL;
static int g_synth_prewarm_calls = 0;
static uint8_t g_synth_prewarm_idioms[8];

static bool dv_synth_solarium_prewarm(const uint8_t *idiomPtr) {
    if (!idiomPtr || !g_synth_solarium_mutex || !g_synth_solarium_once || !g_synth_solarium_writable_storage) {
        return false;
    }
    uint8_t idiom = *idiomPtr;
    if (g_synth_prewarm_calls < 8) {
        g_synth_prewarm_idioms[g_synth_prewarm_calls] = idiom;
    }
    g_synth_prewarm_calls++;

    // Acquiring the same mutexLock proves dv_syncSwiftUISolariumCacheAt does NOT hold
    // SwiftUICore's Mutex while invoking Solarium.isEnabled (would self-deadlock otherwise).
    os_unfair_lock_lock(&g_synth_solarium_mutex->lock);
    __atomic_store_n(g_synth_solarium_once, (intptr_t)0xa9fdca6ULL, __ATOMIC_RELEASE);
    if (g_synth_solarium_mutex->storage != (uintptr_t)g_synth_solarium_writable_storage) {
        g_synth_solarium_mutex->storage = (uintptr_t)g_synth_solarium_writable_storage;
    }
    DVSyntheticSolariumStorage *st = g_synth_solarium_writable_storage;
    BOOL found = NO;
    for (uint64_t i = 0; i < st->count && i < 16U; i++) {
        if (st->entries[i][0] == idiom) {
            found = YES;
            break;
        }
    }
    if (!found && st->count < 16U) {
        uint64_t idx = st->count++;
        memset(st->entries[idx], 0, 16U);
        st->entries[idx][0] = idiom;
        st->entries[idx][1] = 0U; // .disabled (simulates global SwiftUI.plist Solarium=false)
        uint64_t origCrit = 6ULL; // linkerCheck | hardwareSupport
        memcpy(st->entries[idx] + 8U, &origCrit, sizeof(origCrit));
    }
    os_unfair_lock_unlock(&g_synth_solarium_mutex->lock);
    return false;
}

typedef struct {
    DVSyntheticSolariumMutex *mutex;
    _Atomic int locked;
    _Atomic int releasing;
} DVLockContentionCtx;

static void *dv_test_hold_solarium_lock_thread(void *arg) {
    DVLockContentionCtx *ctx = (DVLockContentionCtx *)arg;
    os_unfair_lock_lock(&ctx->mutex->lock);
    atomic_store_explicit(&ctx->locked, 1, memory_order_release);
    usleep(20000); // 20ms hold
    atomic_store_explicit(&ctx->releasing, 1, memory_order_release);
    os_unfair_lock_unlock(&ctx->mutex->lock);
    return NULL;
}

static void test_solarium_cache_epoch_prewarm_lock_and_restore(void) {
    // 1. Darwin swift_once / dispatch_once_f completion predicate checks
    T_CHECK(dv_isSwiftOnceDone(0) == NO);
    T_CHECK(dv_isSwiftOnceDone(-1) == YES);
    T_CHECK(dv_isSwiftOnceDone(2) == YES);
    T_CHECK(dv_isSwiftOnceDone((intptr_t)0x2bb6ULL) == YES);
    T_CHECK(dv_isSwiftOnceDone((intptr_t)0x2d5aULL) == YES);
    T_CHECK(dv_isSwiftOnceDone((intptr_t)0x2861c76ULL) == YES);
    T_CHECK(dv_isSwiftOnceDone((intptr_t)0xa9fdca6ULL) == YES);
    // In-progress waiter tokens (aligned pointer &3==0, waiter flag &3==1, non--1 &3==3) must be rejected
    T_CHECK(dv_isSwiftOnceDone((intptr_t)0x16f004000ULL) == NO);
    T_CHECK(dv_isSwiftOnceDone((intptr_t)0x16f004001ULL) == NO);
    T_CHECK(dv_isSwiftOnceDone(3) == NO);
    T_CHECK(dv_isSwiftOnceDone((intptr_t)0xdeadbeefULL) == NO);

    // 2. Existing Darwin epoch token (0x2bb6) with idiom=1 already cached -> syncs without pre-warm
    dv_test_clear_solarium_orig_entries();
    DVSyntheticSolariumMutex *mtx = calloc(1, sizeof(DVSyntheticSolariumMutex));
    DVSyntheticSolariumStorage *st1 = calloc(1, sizeof(DVSyntheticSolariumStorage));
    T_CHECK(mtx != NULL && st1 != NULL);
    mtx->lock = OS_UNFAIR_LOCK_INIT;
    mtx->storage = (uintptr_t)st1;
    st1->count = 1U;
    st1->entries[0][0] = 1U; // .macOS
    st1->entries[0][1] = 0U; // .disabled
    uint64_t crit6 = 6ULL;
    memcpy(st1->entries[0] + 8U, &crit6, sizeof(crit6));
    intptr_t onceTok = (intptr_t)0x2bb6ULL;

    g_synth_solarium_mutex = mtx;
    g_synth_solarium_once = &onceTok;
    g_synth_solarium_writable_storage = st1;
    g_synth_prewarm_calls = 0;

    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, dv_synth_solarium_prewarm, NO, YES);
    T_EQ_INT(g_synth_prewarm_calls, 0);
    T_EQ_UINT(st1->entries[0][1], 1U);
    uint64_t gotCrit = 0;
    memcpy(&gotCrit, st1->entries[0] + 8U, sizeof(gotCrit));
    T_EQ_UINT(gotCrit, 5ULL);
    T_CHECK(os_unfair_lock_trylock(&mtx->lock) == true);
    os_unfair_lock_unlock(&mtx->lock);

    // 3. Lazy pre-warm from once==0, storage==0 (live-injected ldr=0 ControlCenter at boot), with includeIOS=YES
    dv_test_clear_solarium_orig_entries();
    memset(st1, 0, sizeof(*st1));
    mtx->storage = 0;
    onceTok = 0;
    g_synth_prewarm_calls = 0;
    memset(g_synth_prewarm_idioms, 0xff, sizeof(g_synth_prewarm_idioms));

    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, dv_synth_solarium_prewarm, YES, YES);
    T_EQ_INT(g_synth_prewarm_calls, 2);
    T_EQ_UINT(g_synth_prewarm_idioms[0], 1U); // .macOS
    T_EQ_UINT(g_synth_prewarm_idioms[1], 0U); // .iOS
    T_EQ_UINT(st1->count, 2U);
    T_EQ_UINT(st1->entries[0][0], 1U);
    T_EQ_UINT(st1->entries[0][1], 1U);
    memcpy(&gotCrit, st1->entries[0] + 8U, sizeof(gotCrit));
    T_EQ_UINT(gotCrit, 5ULL);
    T_EQ_UINT(st1->entries[1][0], 0U);
    T_EQ_UINT(st1->entries[1][1], 1U);
    memcpy(&gotCrit, st1->entries[1] + 8U, sizeof(gotCrit));
    T_EQ_UINT(gotCrit, 5ULL);

    // 4. Hot-reload idempotency + Swift Array reallocation (different storage address & shifted order) + --disable restore by idiom
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, dv_synth_solarium_prewarm, YES, YES);
    T_EQ_INT(g_synth_prewarm_calls, 2); // Already has idiom=1 and idiom=0; no extra pre-warm

    DVSyntheticSolariumStorage *st2 = calloc(1, sizeof(DVSyntheticSolariumStorage));
    T_CHECK(st2 != NULL && (uintptr_t)st2 != (uintptr_t)st1);
    st2->count = 3U;
    // Shift indices and add untouched tvOS (idiom=2) at index 0
    st2->entries[0][0] = 2U;
    st2->entries[0][1] = 2U;
    uint64_t crit7 = 7ULL;
    memcpy(st2->entries[0] + 8U, &crit7, sizeof(crit7));
    memcpy(st2->entries[1], st1->entries[0], 16U); // idiom=1 (.macOS) moved to index 1
    memcpy(st2->entries[2], st1->entries[1], 16U); // idiom=0 (.iOS) moved to index 2
    mtx->storage = (uintptr_t)st2;

    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, NULL, NO, NO);
    // Untouched idiom=2 preserved
    T_EQ_UINT(st2->entries[0][0], 2U);
    T_EQ_UINT(st2->entries[0][1], 2U);
    memcpy(&gotCrit, st2->entries[0] + 8U, sizeof(gotCrit));
    T_EQ_UINT(gotCrit, 7ULL);
    // Reallocated & shifted idiom=1 and idiom=0 restored to original {lvl=0, crit=6}
    T_EQ_UINT(st2->entries[1][0], 1U);
    T_EQ_UINT(st2->entries[1][1], 0U);
    memcpy(&gotCrit, st2->entries[1] + 8U, sizeof(gotCrit));
    T_EQ_UINT(gotCrit, 6ULL);
    T_EQ_UINT(st2->entries[2][0], 0U);
    T_EQ_UINT(st2->entries[2][1], 0U);
    memcpy(&gotCrit, st2->entries[2] + 8U, sizeof(gotCrit));
    T_EQ_UINT(gotCrit, 6ULL);

    // 5. Lazy pre-warm from once==-1, count==0 on read-only empty storage (Siri case) + RO count>0 write guard
    dv_test_clear_solarium_orig_entries();
    size_t psz = (size_t)dv_pageSize();
    void *roPage = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    T_CHECK(roPage != MAP_FAILED);
    DVSyntheticSolariumStorage *roEmpty = (DVSyntheticSolariumStorage *)roPage;
    memset(roEmpty, 0, sizeof(*roEmpty));
    roEmpty->count = 0U;
    T_EQ_INT(mprotect(roPage, psz, PROT_READ), 0);

    memset(st1, 0, sizeof(*st1));
    mtx->storage = (uintptr_t)roEmpty;
    onceTok = -1;
    g_synth_prewarm_calls = 0;
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, dv_synth_solarium_prewarm, NO, YES);
    T_EQ_INT(g_synth_prewarm_calls, 1);
    T_EQ_UINT(g_synth_prewarm_idioms[0], 1U);
    T_EQ_UINT(mtx->storage, (uintptr_t)st1);
    T_EQ_UINT(st1->entries[0][1], 1U);

    // RO storage with count=1 and no prewarm must not fault (dv_isReadWriteAddress guard)
    T_EQ_INT(mprotect(roPage, psz, PROT_READ | PROT_WRITE), 0);
    roEmpty->count = 1U;
    roEmpty->entries[0][0] = 1U;
    roEmpty->entries[0][1] = 0U;
    memcpy(roEmpty->entries[0] + 8U, &crit6, sizeof(crit6));
    T_EQ_INT(mprotect(roPage, psz, PROT_READ), 0);
    mtx->storage = (uintptr_t)roEmpty;
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, NULL, NO, YES);
    T_EQ_UINT(roEmpty->entries[0][1], 0U);
    munmap(roPage, psz);

    // 6. Real os_unfair_lock exclusion check: blocks until worker thread unlocks
    dv_test_clear_solarium_orig_entries();
    mtx->storage = (uintptr_t)st1;
    st1->count = 1U;
    st1->entries[0][0] = 1U;
    st1->entries[0][1] = 0U;
    memcpy(st1->entries[0] + 8U, &crit6, sizeof(crit6));
    onceTok = (intptr_t)0x2d5aULL;

    DVLockContentionCtx lctx = { .mutex = mtx, .locked = 0, .releasing = 0 };
    pthread_t th;
    T_EQ_INT(pthread_create(&th, NULL, dv_test_hold_solarium_lock_thread, &lctx), 0);
    while (!atomic_load_explicit(&lctx.locked, memory_order_acquire)) {
        usleep(500);
    }
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, NULL, NO, YES);
    T_EQ_INT(atomic_load_explicit(&lctx.releasing, memory_order_acquire), 1);
    T_EQ_UINT(st1->entries[0][1], 1U);
    pthread_join(th, NULL);
    T_CHECK(os_unfair_lock_trylock(&mtx->lock) == true);
    os_unfair_lock_unlock(&mtx->lock);

    // 7. Safety guards: in-progress waiter without prewarm, NULL/misaligned addresses, and ARM64 MTE/TBI tagged pointers
    st1->entries[0][1] = 0U;
    onceTok = (intptr_t)0x16f004000ULL;
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, NULL, NO, YES);
    T_EQ_UINT(st1->entries[0][1], 0U);
    dv_syncSwiftUISolariumCacheAt(0, (uintptr_t)&onceTok, NULL, NO, YES);
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx + 1U, (uintptr_t)&onceTok, NULL, NO, YES);
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok + 1U, NULL, NO, YES);

    // ARM64 MTE/TBI top-byte untagging in dv_queryRegionProtection / dv_isReadableAddress / dv_isReadWriteAddress
    T_EQ_UINT(dv_untagAddress((uintptr_t)0x0500007a630504b0ULL), (uintptr_t)0x0000007a630504b0ULL);
    T_EQ_UINT(dv_untagAddress((uintptr_t)(0x05ULL << 56)), (uintptr_t)0ULL);
    uintptr_t taggedSt1 = ((uintptr_t)st1) | ((uintptr_t)0x05ULL << 56);
    vm_prot_t taggedProt = 0;
    T_CHECK(dv_queryRegionProtection(taggedSt1, sizeof(*st1), &taggedProt) == YES);
    T_CHECK((taggedProt & (VM_PROT_READ | VM_PROT_WRITE)) == (VM_PROT_READ | VM_PROT_WRITE));
    T_CHECK(dv_isReadableAddress(taggedSt1, 0x20U) == YES);
    T_CHECK(dv_isReadWriteAddress(taggedSt1, 0x20U) == YES);
    T_CHECK(dv_queryRegionProtection((uintptr_t)(0x05ULL << 56), 8U, &taggedProt) == NO);
    T_CHECK(dv_isReadableAddress((uintptr_t)(0x05ULL << 56), 8U) == NO);

    // Tagged NULL / tagged low storage must be rejected via dv_untagAddress without dereferencing
    onceTok = (intptr_t)0x2d5aULL;
    mtx->storage = ((uintptr_t)0x05ULL << 56) | (uintptr_t)0x1000ULL;
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, NULL, NO, YES);
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)&onceTok, NULL, NO, NO);
    dv_syncSwiftUISolariumCacheAt((uintptr_t)(0x05ULL << 56), (uintptr_t)&onceTok, NULL, NO, YES);
    dv_syncSwiftUISolariumCacheAt((uintptr_t)mtx, (uintptr_t)(0x05ULL << 56), NULL, NO, YES);

    g_synth_solarium_mutex = NULL;
    g_synth_solarium_once = NULL;
    g_synth_solarium_writable_storage = NULL;
    free(st1);
    free(st2);
    free(mtx);
    dv_test_clear_solarium_orig_entries();

    // 8. End-to-end hermetic integration test against real host SwiftUICore (if present)
    void *prevSwiftUI = atomic_load_explicit(&s_cached_swiftuicore_handle, memory_order_acquire);
    void *realSwiftUI = dlopen("/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore", RTLD_LAZY | RTLD_LOCAL);
    if (realSwiftUI) {
        atomic_store_explicit(&s_cached_swiftuicore_handle, realSwiftUI, memory_order_release);
        dv_syncSolariumInMemoryCaches(YES);

        void *evalSym = dlsym(realSwiftUI, "$s7SwiftUI8SolariumV8evaluate6inputsSbAA12_GraphInputsV_tFZ");
        dv_solarium_is_enabled_fn realIsEnabled =
            (dv_solarium_is_enabled_fn)dlsym(realSwiftUI, "$s7SwiftUI8SolariumV9isEnabledySbAC15EnablementIdiomOFZ");
        if (evalSym && realIsEnabled) {
            uint8_t macIdiom = 1U;
            T_CHECK(realIsEnabled(&macIdiom) == false);

            uintptr_t evalAddr = dv_stripFnPtr(evalSym);
            uint32_t bInsn = *(const uint32_t *)evalAddr;
            if ((bInsn & 0xfc000000U) == 0x14000000U) {
                uintptr_t target = (uintptr_t)((intptr_t)evalAddr + (intptr_t)(dv_signExtend(bInsn & 0x03ffffffU, 26) * 4));
                uint64_t cvAddr = dv_decodeAdrpAdd((const uint32_t *)(target + 0x68), 22);
                uint64_t onceAddr = dv_decodeAdrpAdd((const uint32_t *)(target + 0xec), 0);
                T_CHECK(cvAddr != 0 && onceAddr != 0);
                intptr_t liveOnce = __atomic_load_n((const intptr_t *)(uintptr_t)onceAddr, __ATOMIC_ACQUIRE);
                T_CHECK(dv_isSwiftOnceDone(liveOnce) == YES);

                os_unfair_lock_lock((os_unfair_lock_t)(uintptr_t)cvAddr);
                uintptr_t liveStorage = *(const uintptr_t *)(uintptr_t)(cvAddr + 8U);
                uint64_t liveCount = liveStorage ? *(const uint64_t *)(liveStorage + 0x10U) : 0;
                BOOL foundCompatMac = NO;
                for (uint64_t i = 0; i < liveCount && i < 16U; i++) {
                    const uint8_t *e = (const uint8_t *)(liveStorage + 0x20U + i * 16U);
                    uint64_t c = 0;
                    memcpy(&c, e + 8U, sizeof(c));
                    if (e[0] == 1U && e[1] == 1U && c == 5ULL) {
                        foundCompatMac = YES;
                    }
                }
                os_unfair_lock_unlock((os_unfair_lock_t)(uintptr_t)cvAddr);
                T_CHECK(foundCompatMac == YES);
            }
        }
        dv_syncSolariumInMemoryCaches(NO);
        dv_test_clear_solarium_orig_entries();
        atomic_store_explicit(&s_cached_swiftuicore_handle, prevSwiftUI, memory_order_release);
    }
}
#endif

@interface DVFakeSpotlightDefaults : NSObject
@property (nonatomic, strong) id returnValue;
@property (nonatomic, assign) int origCalls;
- (id)trackpadAppBrowseEnabled;
@end

@implementation DVFakeSpotlightDefaults
- (id)trackpadAppBrowseEnabled {
    self.origCalls++;
    return self.returnValue;
}
@end

@interface DVFakeSpotlightDefaultsNoMethod : NSObject
@end

@implementation DVFakeSpotlightDefaultsNoMethod
@end

static void test_spotlight_trackpad_launchpad_fix(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dockAppDir = [g_temp_root stringByAppendingPathComponent:@"Dock.app"];
    NSString *dockMacOSDir = [dockAppDir stringByAppendingPathComponent:@"Contents/MacOS"];
    NSString *dockBinPath = [dockMacOSDir stringByAppendingPathComponent:@"Dock"];
    [fm removeItemAtPath:dockAppDir error:nil];

    SEL sel = sel_registerName("trackpadAppBrowseEnabled");
    Method m = class_getInstanceMethod([DVFakeSpotlightDefaults class], sel);
    T_CHECK(m != NULL);
    IMP origIMP = method_getImplementation(m);
    T_CHECK(origIMP != NULL);

    Method realBefore = class_getInstanceMethod([NSUserDefaults class], sel);
    IMP realIMPBefore = realBefore ? method_getImplementation(realBefore) : NULL;

    DVFakeSpotlightDefaults *defaults = [DVFakeSpotlightDefaults new];
    defaults.returnValue = @YES;
    defaults.origCalls = 0;

    // 1. Missing Dock.app/Contents/MacOS/Dock -> must NOT swizzle even for com.apple.campo
    s_dv_test_bundle_id = @"com.apple.campo";
    s_dv_test_trackpad_defaults_class = [DVFakeSpotlightDefaults class];
    T_CHECK(dv_isSpotlightGestureHostProcess() == YES);
    T_CHECK(dv_isClassicDockInstalledOnDisk() == NO);
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == origIMP);
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    T_EQ_INT(defaults.origCalls, 1);

    // 2. Non-regular file (directory at Dock.app/Contents/MacOS/Dock) -> S_ISREG must reject
    T_CHECK([fm createDirectoryAtPath:dockBinPath withIntermediateDirectories:YES attributes:nil error:nil]);
    T_CHECK(dv_isClassicDockInstalledOnDisk() == NO);
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == origIMP);
    [fm removeItemAtPath:dockBinPath error:nil];

    // 3. Create valid regular Dock binary; non-target bundle IDs must NOT swizzle
    T_CHECK([@"classic-dock" writeToFile:dockBinPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    T_CHECK(dv_isClassicDockInstalledOnDisk() == YES);

    s_dv_test_bundle_id = @"com.apple.Finder";
    T_CHECK(dv_isSpotlightGestureHostProcess() == NO);
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == origIMP);

    s_dv_test_bundle_id = nil;
    T_CHECK(dv_isSpotlightGestureHostProcess() == NO);
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == origIMP);

    // 4. Target class lacking trackpadAppBrowseEnabled selector -> safe no-op
    s_dv_test_bundle_id = @"com.apple.campo";
    s_dv_test_trackpad_defaults_class = [DVFakeSpotlightDefaultsNoMethod class];
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(class_getInstanceMethod([DVFakeSpotlightDefaultsNoMethod class], sel) == NULL);
    T_CHECK(s_orig_nsuserdefaults_trackpadAppBrowseEnabled == NULL);

    // 5. com.apple.campo + regular Dock -> swizzles cleanly, returns @NO when enabled,
    //    delegates to orig when disabled, handles nil underlying default & KVC, idempotent re-install,
    //    and restores exact original IMP via dv_restoreAllSwizzlesAndPatches().
    s_dv_test_trackpad_defaults_class = [DVFakeSpotlightDefaults class];
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == (IMP)swizzled_nsuserdefaults_trackpadAppBrowseEnabled);
    T_CHECK(s_orig_nsuserdefaults_trackpadAppBrowseEnabled == origIMP);

    defaults.origCalls = 0;
    defaults.returnValue = @YES;
    id enabledVal = [defaults trackpadAppBrowseEnabled];
    T_CHECK([enabledVal isKindOfClass:[NSNumber class]] && [enabledVal isEqual:@NO]);
    T_EQ_INT(defaults.origCalls, 0);

    // Underlying default nil (macOS 27.2 default when unset) must also return @NO
    defaults.returnValue = nil;
    id enabledNilVal = [defaults trackpadAppBrowseEnabled];
    T_CHECK([enabledNilVal isKindOfClass:[NSNumber class]] && [enabledNilVal isEqual:@NO]);
    T_EQ_INT(defaults.origCalls, 0);

    // KVC / KVO getter path must observe @NO as well
    T_CHECK([[defaults valueForKey:@"trackpadAppBrowseEnabled"] isEqual:@NO]);

    // When dv_hooksDisabled() == YES, falls back to original IMP (both @YES and nil)
    dv_setHooksDisabled(YES);
    defaults.returnValue = @YES;
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    T_EQ_INT(defaults.origCalls, 1);
    defaults.returnValue = nil;
    T_CHECK([defaults trackpadAppBrowseEnabled] == nil);
    T_EQ_INT(defaults.origCalls, 2);

    // Re-enabling returns @NO again without invoking orig
    dv_setHooksDisabled(NO);
    defaults.returnValue = @YES;
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@NO]);
    T_EQ_INT(defaults.origCalls, 2);

    // Idempotent second install preserves true original IMP (never double-wraps)
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(s_orig_nsuserdefaults_trackpadAppBrowseEnabled == origIMP);
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@NO]);
    dv_setHooksDisabled(YES);
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    T_EQ_INT(defaults.origCalls, 3);
    dv_setHooksDisabled(NO);

    // Restore removes swizzle and invokes original IMP directly even while hooks enabled
    dv_restoreAllSwizzlesAndPatches();
    T_CHECK(method_getImplementation(m) == origIMP);
    defaults.returnValue = @YES;
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    T_EQ_INT(defaults.origCalls, 4);

    // 6. com.apple.Spotlight + regular Dock -> also eligible; removing Dock + hot-reload restores cleanly
    s_dv_test_bundle_id = @"com.apple.Spotlight";
    T_CHECK(dv_isSpotlightGestureHostProcess() == YES);
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == (IMP)swizzled_nsuserdefaults_trackpadAppBrowseEnabled);
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@NO]);

    [fm removeItemAtPath:dockAppDir error:nil];
    T_CHECK(dv_isClassicDockInstalledOnDisk() == NO);
    dv_restoreAllSwizzlesAndPatchesWithInline(NO);
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == origIMP);
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    T_EQ_INT(defaults.origCalls, 5);

    // 7. Standalone Launchpad Revived (com.mac.launchpad):
    //    - Legacy com.apple.launchpad.launcher stub must NOT trigger standalone detection
    NSString *standaloneApp = [g_temp_root stringByAppendingPathComponent:@"StandaloneApps/Launchpad.app"];
    NSString *standaloneInfo = [standaloneApp stringByAppendingPathComponent:@"Contents/Info.plist"];
    [fm createDirectoryAtPath:[standaloneApp stringByAppendingPathComponent:@"Contents"]
        withIntermediateDirectories:YES attributes:nil error:nil];
    s_dv_test_launchpad_app_path = standaloneApp;
    [@{@"CFBundleIdentifier": @"com.apple.launchpad.launcher"} writeToFile:standaloneInfo atomically:YES];
    T_CHECK(dv_isStandaloneLaunchpadInstalledOnDisk() == NO);
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == origIMP);

    //    - Official com.mac.launchpad bundle swizzles Spotlight, but only returns @NO when
    //      LPRevivedFiveFingerPinchEnabled is ON (passes through when OFF or disabled).
    [@{@"CFBundleIdentifier": @"com.mac.launchpad"} writeToFile:standaloneInfo atomically:YES];
    T_CHECK(dv_isStandaloneLaunchpadInstalledOnDisk() == YES);
    s_dv_test_bundle_id = @"com.apple.campo";
    dv_installSpotlightTrackpadLaunchpadFix();
    T_CHECK(method_getImplementation(m) == (IMP)swizzled_nsuserdefaults_trackpadAppBrowseEnabled);

    s_dv_test_launchpad_pinch_override = 0; // pinch gesture OFF -> allow Spotlight App Browse
    defaults.returnValue = @YES;
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    T_EQ_INT(defaults.origCalls, 6);

    s_dv_test_launchpad_pinch_override = 1; // pinch gesture ON -> suppress Spotlight App Browse
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@NO]);
    T_EQ_INT(defaults.origCalls, 6);

    dv_setHooksDisabled(YES);
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    T_EQ_INT(defaults.origCalls, 7);
    dv_setHooksDisabled(NO);

    //    - Legacy backup copy in $INSTALL_DIR/Launchpad.app is ignored; only user-installed /Applications/Launchpad.app counts
    [fm removeItemAtPath:standaloneApp error:nil];
    T_CHECK(dv_isStandaloneLaunchpadInstalledOnDisk() == NO);
    NSString *legacyBackupApp = [g_temp_root stringByAppendingPathComponent:@"Launchpad.app"];
    NSString *legacyBackupInfo = [legacyBackupApp stringByAppendingPathComponent:@"Contents/Info.plist"];
    [fm createDirectoryAtPath:[legacyBackupApp stringByAppendingPathComponent:@"Contents"]
        withIntermediateDirectories:YES attributes:nil error:nil];
    [@{@"CFBundleIdentifier": @"com.mac.launchpad"} writeToFile:legacyBackupInfo atomically:YES];
    T_CHECK(dv_isStandaloneLaunchpadInstalledOnDisk() == NO);
    T_CHECK([[defaults trackpadAppBrowseEnabled] isEqual:@YES]);
    [fm removeItemAtPath:legacyBackupApp error:nil];
    [fm removeItemAtPath:[g_temp_root stringByAppendingPathComponent:@"StandaloneApps"] error:nil];
    dv_restoreAllSwizzlesAndPatches();

    // Global [NSUserDefaults class] must remain completely untouched by isolated test hooks
    Method realAfter = class_getInstanceMethod([NSUserDefaults class], sel);
    IMP realIMPAfter = realAfter ? method_getImplementation(realAfter) : NULL;
    T_CHECK(realIMPAfter == realIMPBefore);

    // 8. Read-only ABI check against host SpotlightUIInternal.framework (if present)
    void *suiHandle = dlopen("/System/Library/PrivateFrameworks/SpotlightUIInternal.framework/Versions/A/SpotlightUIInternal",
                             RTLD_LAZY | RTLD_LOCAL);
    if (suiHandle) {
        Method realMethod = class_getInstanceMethod([NSUserDefaults class], sel);
        T_CHECK(realMethod != NULL);
        const char *enc = realMethod ? method_getTypeEncoding(realMethod) : NULL;
        T_CHECK(enc != NULL && enc[0] == '@');
    }

    [fm removeItemAtPath:dockAppDir error:nil];
}

@interface DVFakeLaunchpadSpringboard : NSObject
@property (nonatomic) int clearIconCacheCalls;
- (void)clearIconCache;
@end
@implementation DVFakeLaunchpadSpringboard
- (void)clearIconCache {
    self.clearIconCacheCalls++;
}
@end

@interface DVFakeLaunchpadDelegate : NSObject
@property (nonatomic, strong) DVFakeLaunchpadSpringboard *springboard;
@end
@implementation DVFakeLaunchpadDelegate
@end

@interface DVFakeLaunchpadApp : NSObject
@property (nonatomic, strong) DVFakeLaunchpadDelegate *delegate;
@end
@implementation DVFakeLaunchpadApp
@end

static void test_launchpad_revived_icon_refresh_listener(void) {
    s_dv_test_notify_register_dispatch = dv_stub_notify_register_dispatch;

    // 1. Non-Launchpad process registers only reload listener (never refreshIcons)
    s_dv_test_bundle_id = @"com.apple.TextEdit";
    dv_installHotReloadListenerIfNeeded();
    T_EQ_INT(g_notify_register_calls, 1);
    T_CHECK([g_notify_names containsObject:@"com.aotianneo.devitrify.reload"]);
    T_CHECK(![g_notify_names containsObject:@DEVITRIFY_REFRESH_ICONS_NOTIFY]);

    // Direct call to dv_refreshLaunchpadRevivedIconsOnMainThread is a safe no-op outside com.mac.launchpad
    DVFakeLaunchpadSpringboard *sb = [DVFakeLaunchpadSpringboard new];
    DVFakeLaunchpadDelegate *del = [DVFakeLaunchpadDelegate new];
    del.springboard = sb;
    DVFakeLaunchpadApp *fakeApp = [DVFakeLaunchpadApp new];
    fakeApp.delegate = del;
    s_dv_test_use_nsapp_override = YES;
    s_dv_test_nsapp_override = fakeApp;
    dv_refreshLaunchpadRevivedIconsOnMainThread();
    T_EQ_INT(sb.clearIconCacheCalls, 0);

    // 2. com.mac.launchpad registers both reload and refreshIcons listeners idempotently
    dv_test_reset_state();
    s_dv_test_notify_register_dispatch = dv_stub_notify_register_dispatch;
    s_dv_test_bundle_id = @"com.mac.launchpad";
    s_dv_test_exe_path = @"/Applications/Launchpad.app/Contents/MacOS/Launchpad";
    s_dv_test_use_nsapp_override = YES;
    s_dv_test_nsapp_override = fakeApp;

    DVFakeISIconManager *mgr = [DVFakeISIconManager new];
    DVFakeIconCache *cache = [DVFakeIconCache new];
    DVFakeStoreIndex *storeIndex = [DVFakeStoreIndex new];
    NSString *storeIdxPath = [g_temp_root stringByAppendingPathComponent:@"lp-store.index"];
    [@"ready" writeToFile:storeIdxPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    storeIndex.indexFileURL = [NSURL fileURLWithPath:storeIdxPath];
    cache.storeIndex = storeIndex;
    mgr.iconCache = cache;
    g_fake_icon_mgr_singleton = mgr;
    s_dv_test_icon_manager_class = [DVFakeISIconManager class];

    dv_installHotReloadListenerIfNeeded();
    T_EQ_INT(g_notify_register_calls, 2);
    T_CHECK([g_notify_names containsObject:@"com.aotianneo.devitrify.reload"]);
    T_CHECK([g_notify_names containsObject:@DEVITRIFY_REFRESH_ICONS_NOTIFY]);
    // Second call is idempotent
    dv_installHotReloadListenerIfNeeded();
    T_EQ_INT(g_notify_register_calls, 2);

    // 3. Firing refreshIcons notification heals ISIconManager and calls [springboard clearIconCache]
    notify_handler_t refreshBlock = g_notify_blocks[@DEVITRIFY_REFRESH_ICONS_NOTIFY];
    T_CHECK(refreshBlock != nil);
    dv_setHooksDisabled(YES);
    refreshBlock(99);
    T_CHECK(dv_hooksDisabled() == NO);
    T_EQ_INT(storeIndex.invalidateCalls, 1);
    T_EQ_INT(sb.clearIconCacheCalls, 1);

    // 4. With system disabled marker on disk, refreshIcons syncs hooksDisabled=YES and still clears cache
    [@"disabled" writeToFile:DEVITRIFY_DISABLED_PATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
    refreshBlock(100);
    T_CHECK(dv_hooksDisabled() == YES);
    T_EQ_INT(sb.clearIconCacheCalls, 2);
    [NSFileManager.defaultManager removeItemAtPath:DEVITRIFY_DISABLED_PATH error:nil];
    [NSFileManager.defaultManager removeItemAtPath:storeIdxPath error:nil];
    g_fake_icon_mgr_singleton = nil;
}

@interface DVFakeModernFloorLayer : CALayer {
@public
    NSInteger orientation;
    CALayer *hitTestLayer;
    CALayer *separatorLayer;
    CALayer *recentSeparatorLayer;
    double tileSize;
}
@end
@implementation DVFakeModernFloorLayer
@end

static CALayer *dv_find_sublayer_named(CALayer *parent, NSString *name) {
    for (CALayer *sub in parent.sublayers) {
        if ([sub.name isEqualToString:name]) return sub;
    }
    return nil;
}

static void test_dock_classic_sequoia_floor(void) {
    Method baseSetFrame = class_getInstanceMethod([CALayer class], @selector(setFrame:));
    Method baseLayout = class_getInstanceMethod([CALayer class], @selector(layoutSublayers));
    IMP baseSetFrameIMP = method_getImplementation(baseSetFrame);
    IMP baseLayoutIMP = method_getImplementation(baseLayout);

    s_dv_test_modern_floor_class = [DVFakeModernFloorLayer class];
    s_dv_test_dock_dark_override = 0;
    s_dv_test_dock_reduce_transparency_override = 0;
    s_dv_test_dock_increase_contrast_override = 0;
    s_dv_test_dock_reduce_desktop_tinting_override = 0;

    dv_installDockClassicFloorFix();

    // Swizzles MUST target DVFakeModernFloorLayer only, never [CALayer class]
    T_CHECK(method_getImplementation(class_getInstanceMethod([CALayer class], @selector(setFrame:))) == baseSetFrameIMP);
    T_CHECK(method_getImplementation(class_getInstanceMethod([CALayer class], @selector(layoutSublayers))) == baseLayoutIMP);
    T_CHECK(method_getImplementation(class_getInstanceMethod([DVFakeModernFloorLayer class], @selector(setFrame:))) == (IMP)swizzled_modernFloor_setFrame);
    T_CHECK(method_getImplementation(class_getInstanceMethod([DVFakeModernFloorLayer class], @selector(layoutSublayers))) == (IMP)swizzled_modernFloor_layoutSublayers);

    // Geometry helper sanity checks across all 3 orientations & radius clamps
    CGRect bRect = CGRectMake(0, 0, 600, 64);
    CGRect pBottom = dv_dockClassicPillRect(bRect, 0);
    CGRect pLeft   = dv_dockClassicPillRect(CGRectMake(0, 0, 56, 400), 1);
    CGRect pRight  = dv_dockClassicPillRect(CGRectMake(0, 0, 56, 400), 2);
    T_CHECK(fabs(pBottom.origin.y - (-5.0)) < 1e-6 && fabs(pBottom.origin.x) < 1e-6);
    T_CHECK(fabs(pLeft.origin.x - (-5.0)) < 1e-6 && fabs(pLeft.origin.y) < 1e-6);
    T_CHECK(fabs(pRight.origin.x - 5.0) < 1e-6 && fabs(pRight.origin.y) < 1e-6);
    T_CHECK(fabs(dv_dockClassicCornerRadius(pBottom) - 20.0) < 1e-6); // rint(64 * 0.3125) == 20
    T_CHECK(fabs(dv_dockClassicCornerRadius(CGRectMake(0, 0, 24, 100)) - 10.0) < 1e-6); // min clamp 10
    T_CHECK(fabs(dv_dockClassicCornerRadius(CGRectMake(0, 0, 12, 100)) - 5.4) < 1e-6);  // maxR clamp 0.45*12

    // Build mock ModernFloorLayer mirroring stock Dock's sublayer hierarchy
    DVFakeModernFloorLayer *floor = [DVFakeModernFloorLayer layer];
    floor->orientation = 1; // left Dock
    floor->tileSize = 33.0;
    CALayer *hit = [CALayer layer];
    hit.name = @"mockHit";
    CALayer *glassRoot = [CALayer layer];
    glassRoot.name = @"mockLiquidGlassRoot";
    CALayer *sep = [CALayer layer];
    sep.name = @"mockSep";
    CALayer *rSep = [CALayer layer];
    rSep.name = @"mockRecentSep";
    floor->hitTestLayer = hit;
    floor->separatorLayer = sep;
    floor->recentSeparatorLayer = rSep;
    [floor addSublayer:hit];
    [floor addSublayer:glassRoot];
    [floor addSublayer:sep];
    [floor addSublayer:rSep];

    // 1. Light Mode frosted with wallpaper tinting ON
    floor.frame = CGRectMake(4, 100, 56, 420);
    T_CHECK(glassRoot.hidden == YES);
    T_CHECK(hit.hidden == NO);
    T_CHECK(sep.hidden == NO);
    T_CHECK(rSep.hidden == NO);

    CALayer *container = dv_find_sublayer_named(floor, @"dv_classicDockFloor");
    T_CHECK(container != nil);
    NSUInteger hitIdx = [floor.sublayers indexOfObjectIdenticalTo:hit];
    NSUInteger cIdx   = [floor.sublayers indexOfObjectIdenticalTo:container];
    NSUInteger sepIdx = [floor.sublayers indexOfObjectIdenticalTo:sep];
    NSUInteger rIdx   = [floor.sublayers indexOfObjectIdenticalTo:rSep];
    T_CHECK(hitIdx < cIdx && cIdx < sepIdx && cIdx < rIdx);

    CALayer *cap = dv_find_sublayer_named(container, @"dv_dockCaptureBackdrop");
    CALayer *shd = dv_find_sublayer_named(container, @"dv_dockShadow");
    CALayer *outRim = dv_find_sublayer_named(container, @"dv_dockOuterRim");
    CALayer *mat = dv_find_sublayer_named(container, @"dv_dockMaterial");
    CALayer *inRim = dv_find_sublayer_named(container, @"dv_dockInnerRim");
    T_CHECK(cap != nil && shd != nil && outRim != nil && mat != nil && inRim != nil);
    T_CHECK(fabs(mat.frame.origin.x - (-5.0)) < 1e-6); // left orientation shift
    T_CHECK(fabs(shd.shadowOpacity - 0.25f) < 1e-4 && fabs(shd.shadowRadius - 20.0) < 1e-4);
    T_CHECK(fabs(outRim.shadowOpacity - 0.35f) < 1e-4 && outRim.backgroundColor == NULL); // Light outer rim uses hairline shadow
    T_CHECK(mat.opaque == NO && mat.allowsGroupOpacity == NO);
    SEL agbSel = sel_registerName("allowsGroupBlending");
    if ([mat respondsToSelector:agbSel]) {
        T_CHECK(((BOOL (*)(id, SEL))objc_msgSend)(mat, agbSel) == NO);
    }
    CALayer *bd = dv_find_sublayer_named(mat, @"dv_dockBackdrop");
    CALayer *fill = dv_find_sublayer_named(mat, @"dv_dockFill");
    CALayer *cham = dv_find_sublayer_named(mat, @"dv_dockChameleon");
    T_CHECK(bd != nil && bd.masksToBounds == YES && bd.filters.count == 3);
    T_CHECK(fill != nil && fabs(fill.opacity - 0.36f) < 1e-4);
    T_CHECK(cham != nil && fabs(cham.opacity - 0.05f) < 1e-4);
    T_CHECK(fabs(inRim.borderWidth - 1.0) < 1e-4 && fabs(inRim.opacity - 0.15f) < 1e-4);

    // 2. Dark Mode frosted with desktop tinting OFF + right orientation
    s_dv_test_dock_dark_override = 1;
    s_dv_test_dock_reduce_desktop_tinting_override = 1;
    floor->orientation = 2;
    [floor layoutSublayers];
    outRim = dv_find_sublayer_named(container, @"dv_dockOuterRim");
    mat = dv_find_sublayer_named(container, @"dv_dockMaterial");
    fill = dv_find_sublayer_named(mat, @"dv_dockFill");
    cham = dv_find_sublayer_named(mat, @"dv_dockChameleon");
    T_CHECK(fabs(mat.frame.origin.x - 5.0) < 1e-6); // right orientation shift
    T_CHECK(outRim.backgroundColor != NULL && fabs(outRim.opacity - 0.50f) < 1e-4);
    T_CHECK(fabs(outRim.frame.origin.x - 4.5) < 1e-6); // CGRectInset(pill, -0.5, -0.5)
    T_CHECK(fill != nil && fabs(fill.opacity - 0.40f) < 1e-4);
    T_CHECK(cham == nil);

    // 3. Reduce Transparency -> solid opaque material, no capture/backdrop layers
    s_dv_test_dock_reduce_transparency_override = 1;
    dv_refreshLiveDockFloors(YES);
    T_CHECK(dv_find_sublayer_named(container, @"dv_dockCaptureBackdrop") == nil);
    mat = dv_find_sublayer_named(container, @"dv_dockMaterial");
    T_CHECK(mat.opaque == YES && mat.backgroundColor != NULL && mat.sublayers.count == 0);
    inRim = dv_find_sublayer_named(container, @"dv_dockInnerRim");
    T_CHECK(fabs(inRim.opacity - 0.15f) < 1e-4);

    // 4. Increase Contrast -> thicker outer rim (-1pt, 0.70 opacity) & stronger inner rim (0.70)
    s_dv_test_dock_increase_contrast_override = 1;
    dv_refreshLiveDockFloors(YES);
    outRim = dv_find_sublayer_named(container, @"dv_dockOuterRim");
    inRim = dv_find_sublayer_named(container, @"dv_dockInnerRim");
    T_CHECK(fabs(outRim.opacity - 0.70f) < 1e-4);
    T_CHECK(fabs(outRim.frame.origin.x - 4.0) < 1e-6); // CGRectInset(pill, -1.0, -1.0)
    T_CHECK(fabs(inRim.opacity - 0.70f) < 1e-4);

    // 5. Disable / restore cleans up container, unhides stock glass root, and restores IMPs
    dv_refreshLiveDockFloors(NO);
    T_CHECK(dv_find_sublayer_named(floor, @"dv_classicDockFloor") == nil);
    T_CHECK(glassRoot.hidden == NO);

    dv_restoreAllSwizzlesAndPatches();
    T_CHECK(method_getImplementation(class_getInstanceMethod([DVFakeModernFloorLayer class], @selector(setFrame:))) == baseSetFrameIMP);
    T_CHECK(method_getImplementation(class_getInstanceMethod([DVFakeModernFloorLayer class], @selector(layoutSublayers))) == baseLayoutIMP);
    T_CHECK(method_getImplementation(class_getInstanceMethod([CALayer class], @selector(setFrame:))) == baseSetFrameIMP);
    T_CHECK(method_getImplementation(class_getInstanceMethod([CALayer class], @selector(layoutSublayers))) == baseLayoutIMP);

    // Re-install + re-enable works cleanly
    s_dv_test_dock_increase_contrast_override = 0;
    s_dv_test_dock_reduce_transparency_override = 0;
    s_dv_test_dock_dark_override = 0;
    dv_installDockClassicFloorFix();
    dv_refreshLiveDockFloors(YES);
    T_CHECK(dv_find_sublayer_named(floor, @"dv_classicDockFloor") != nil);
    T_CHECK(glassRoot.hidden == YES);

    // 6. Regression: dispatch_main() simulation where [NSThread isMainThread] == NO on main queue
    //    must update tracked Dock floors without re-enqueueing infinitely.
    s_dv_test_pretend_not_main_thread = YES;
    T_CHECK(dv_isOnMainQueue() == YES);
    dv_refreshLiveDockFloors(NO);
    T_CHECK(dv_find_sublayer_named(floor, @"dv_classicDockFloor") == nil);
    T_CHECK(glassRoot.hidden == NO);

    dispatch_semaphore_t dmDockSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        T_CHECK(dv_isOnMainQueue() == NO);
        dv_refreshLiveDockFloors(YES);
        dispatch_semaphore_signal(dmDockSem);
    });
    dispatch_semaphore_wait(dmDockSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    T_CHECK(dv_find_sublayer_named(floor, @"dv_classicDockFloor") != nil);
    T_CHECK(glassRoot.hidden == YES);
    s_dv_test_pretend_not_main_thread = NO;

    dv_refreshLiveDockFloors(NO);
    dv_restoreAllSwizzlesAndPatches();
}

@interface DVFakeMenuBarScreen : NSObject
@property (nonatomic) NSRect frame;
@property (nonatomic) NSRect visibleFrame;
@property (nonatomic) CGFloat revealedMenuBarHeightValue;
@property (nonatomic) CGDirectDisplayID displayID;
- (CGFloat)_revealedMenuBarHeight;
- (NSDictionary *)deviceDescription;
@end
@implementation DVFakeMenuBarScreen
- (CGFloat)_revealedMenuBarHeight {
    return self.revealedMenuBarHeightValue;
}
- (NSDictionary *)deviceDescription {
    return @{ @"NSScreenNumber": @(self.displayID) };
}
@end

@interface DVFakeStatusItem : NSObject
@property (nonatomic, copy) NSString *displayIdentifierValue;
@property (nonatomic, strong) id screen;
- (NSString *)_displayIdentifier;
@end
@implementation DVFakeStatusItem
- (NSString *)_displayIdentifier {
    return self.displayIdentifierValue;
}
@end

@interface DVFakeStatusBarWindow : NSObject
@property (nonatomic) NSRect frame;
@property (nonatomic, strong) id screen;
@property (nonatomic, strong) DVFakeStatusItem *statusItem;
@property (nonatomic) CGFloat menuBarHeight;
@property (nonatomic) int setCalls;
@end
@implementation DVFakeStatusBarWindow
- (void)setMenuBarHeight:(CGFloat)h {
    _menuBarHeight = h;
    _setCalls++;
}
@end

@interface DVFakeStatusBarApp : NSObject
@property (nonatomic, copy) NSArray *windows;
@end
@implementation DVFakeStatusBarApp
@end

static CGDirectDisplayID dv_test_stub_display_id_from_uuid(NSString *uuid) {
    if ([uuid isEqualToString:@"BUILTIN-NOTCH-UUID"]) return 1;
    if ([uuid isEqualToString:@"EXTERNAL-24PT-UUID"]) return 2;
    return kCGNullDirectDisplay;
}

static void test_statusbar_menubar_height_and_menubaragent_patch(void) {
    // Keep real NSStatusBarWindow untouched during isolated unit tests
    Class realSBWinCls = NSClassFromString(@"NSStatusBarWindow");
    SEL setSel = sel_registerName("setMenuBarHeight:");
    Method realMethodBefore = realSBWinCls ? class_getInstanceMethod(realSBWinCls, setSel) : NULL;
    IMP realIMPBefore = realMethodBefore ? method_getImplementation(realMethodBefore) : NULL;

    DVFakeMenuBarScreen *extScr = [DVFakeMenuBarScreen new];
    extScr.displayID = 2;
    extScr.frame = NSMakeRect(0, 0, 2048, 1152);
    extScr.visibleFrame = NSMakeRect(52, 0, 1996, 1128);
    extScr.revealedMenuBarHeightValue = 24.0;

    DVFakeMenuBarScreen *notchScr = [DVFakeMenuBarScreen new];
    notchScr.displayID = 1;
    notchScr.frame = NSMakeRect(-1728, 0, 1728, 1117);
    notchScr.visibleFrame = NSMakeRect(-1728, 0, 1728, 1084);
    notchScr.revealedMenuBarHeightValue = 33.0;

    s_dv_test_status_bar_window_class = [DVFakeStatusBarWindow class];
    s_dv_test_display_id_from_uuid = dv_test_stub_display_id_from_uuid;
    s_dv_test_screens = @[extScr];

    // Install swizzle onto DVFakeStatusBarWindow
    dv_swizzle([DVFakeStatusBarWindow class], setSel,
               (IMP)swizzled_statusBarWindow_setMenuBarHeight,
               &s_orig_statusBarWindow_setMenuBarHeight);
    T_CHECK(method_getImplementation(class_getInstanceMethod([DVFakeStatusBarWindow class], setSel)) ==
            (IMP)swizzled_statusBarWindow_setMenuBarHeight);

    // 1. Single external 24pt monitor: 33pt from MenuBarAgent is clamped to 24pt and original saved
    DVFakeStatusBarWindow *wExt = [DVFakeStatusBarWindow new];
    wExt.frame = NSMakeRect(1900, 1123, 30, 33);
    [wExt setMenuBarHeight:33.0];
    T_EQ_DBL(wExt.menuBarHeight, 24.0, 1e-6);
    T_EQ_DBL([objc_getAssociatedObject(wExt, kDVOrigStatusBarMenuBarHeightKey) doubleValue], 33.0, 1e-6);

    // Non-inflated height passes through and clears saved original
    [wExt setMenuBarHeight:24.0];
    T_EQ_DBL(wExt.menuBarHeight, 24.0, 1e-6);
    T_CHECK(objc_getAssociatedObject(wExt, kDVOrigStatusBarMenuBarHeightKey) == nil);

    // Auto-hide menu bar (visibleFrame == frame, but _revealedMenuBarHeight == 24) still clamps
    extScr.visibleFrame = extScr.frame;
    [wExt setMenuBarHeight:33.0];
    T_EQ_DBL(wExt.menuBarHeight, 24.0, 1e-6);
    extScr.visibleFrame = NSMakeRect(52, 0, 1996, 1128);

    // 2. Dual-display (notched built-in 33pt + external 24pt):
    s_dv_test_screens = @[notchScr, extScr];

    // 2a. _displayIdentifier routes 0x0 snapshot window on external display -> 24pt
    DVFakeStatusBarWindow *wSnapExt = [DVFakeStatusBarWindow new];
    wSnapExt.frame = NSZeroRect;
    DVFakeStatusItem *itemExt = [DVFakeStatusItem new];
    itemExt.displayIdentifierValue = @"EXTERNAL-24PT-UUID";
    wSnapExt.statusItem = itemExt;
    [wSnapExt setMenuBarHeight:33.0];
    T_EQ_DBL(wSnapExt.menuBarHeight, 24.0, 1e-6);

    // 2b. _displayIdentifier on notched built-in display keeps 33pt
    DVFakeStatusBarWindow *wSnapNotch = [DVFakeStatusBarWindow new];
    wSnapNotch.frame = NSZeroRect;
    DVFakeStatusItem *itemNotch = [DVFakeStatusItem new];
    itemNotch.displayIdentifierValue = @"BUILTIN-NOTCH-UUID";
    wSnapNotch.statusItem = itemNotch;
    [wSnapNotch setMenuBarHeight:33.0];
    T_EQ_DBL(wSnapNotch.menuBarHeight, 33.0, 1e-6);
    T_CHECK(objc_getAssociatedObject(wSnapNotch, kDVOrigStatusBarMenuBarHeightKey) == nil);

    // 2c. Placed window without _displayIdentifier resolves by frame intersection
    DVFakeStatusBarWindow *wPlacedExt = [DVFakeStatusBarWindow new];
    wPlacedExt.frame = NSMakeRect(1800, 1123, 28, 33);
    [wPlacedExt setMenuBarHeight:33.0];
    T_EQ_DBL(wPlacedExt.menuBarHeight, 24.0, 1e-6);

    DVFakeStatusBarWindow *wPlacedNotch = [DVFakeStatusBarWindow new];
    wPlacedNotch.frame = NSMakeRect(-200, 1084, 28, 33);
    [wPlacedNotch setMenuBarHeight:33.0];
    T_EQ_DBL(wPlacedNotch.menuBarHeight, 33.0, 1e-6);

    // 2d. Ambiguous 0x0 window without displayIdentifier/screen on mixed-height dual-display -> NOT mis-clamped
    DVFakeStatusBarWindow *wAmbiguous = [DVFakeStatusBarWindow new];
    wAmbiguous.frame = NSZeroRect;
    [wAmbiguous setMenuBarHeight:33.0];
    T_EQ_DBL(wAmbiguous.menuBarHeight, 33.0, 1e-6);

    // 3. Live refresh on already-settled 33pt windows + display hot-plug + --disable restoration
    DVFakeStatusBarWindow *wLive = [DVFakeStatusBarWindow new];
    wLive.frame = NSMakeRect(1950, 1123, 30, 33);
    // Simulate pre-existing 33pt height set before Devitrify loaded
    ((void (*)(id, SEL, CGFloat))s_orig_statusBarWindow_setMenuBarHeight)(wLive, setSel, 33.0);
    T_EQ_DBL(wLive.menuBarHeight, 33.0, 1e-6);

    DVFakeStatusBarApp *fakeApp = [DVFakeStatusBarApp new];
    fakeApp.windows = @[wLive, [NSObject new]];
    s_dv_test_use_nsapp_override = YES;
    s_dv_test_nsapp_override = fakeApp;

    // Enable / reload live-clamps 33pt -> 24pt
    dv_refreshLiveStatusBarWindows(YES);
    T_EQ_DBL(wLive.menuBarHeight, 24.0, 1e-6);
    T_EQ_DBL([objc_getAssociatedObject(wLive, kDVOrigStatusBarMenuBarHeightKey) doubleValue], 33.0, 1e-6);

    // Moving window onto notched built-in display restores 33pt live
    wLive.frame = NSMakeRect(-120, 1084, 30, 24);
    dv_refreshLiveStatusBarWindows(YES);
    T_EQ_DBL(wLive.menuBarHeight, 33.0, 1e-6);
    T_CHECK(objc_getAssociatedObject(wLive, kDVOrigStatusBarMenuBarHeightKey) == nil);

    // Moving back to external display re-clamps to 24pt, then --disable restores 33pt
    wLive.frame = NSMakeRect(1950, 1123, 30, 33);
    dv_refreshLiveStatusBarWindows(YES);
    T_EQ_DBL(wLive.menuBarHeight, 24.0, 1e-6);
    dv_refreshLiveStatusBarWindows(NO);
    T_EQ_DBL(wLive.menuBarHeight, 33.0, 1e-6);
    T_CHECK(objc_getAssociatedObject(wLive, kDVOrigStatusBarMenuBarHeightKey) == nil);

    // 4. Hooks disabled passes through untouched
    dv_setHooksDisabled(YES);
    [wLive setMenuBarHeight:33.0];
    T_EQ_DBL(wLive.menuBarHeight, 33.0, 1e-6);
    dv_setHooksDisabled(NO);

    // 5. Restore removes swizzle cleanly and real NSStatusBarWindow was never touched
    dv_restoreAllSwizzlesAndPatches();
    if (realSBWinCls) {
        Method realMethodAfter = class_getInstanceMethod(realSBWinCls, setSel);
        IMP realIMPAfter = realMethodAfter ? method_getImplementation(realMethodAfter) : NULL;
        T_CHECK(realIMPAfter == realIMPBefore);
    }

#if defined(__arm64__)
    // 6. MenuBarAgent ARM64 inline patch unit test on synthetic __TEXT,__text page
    T_CHECK(dv_patchMenuBarAgentMaxHeightInImage(NULL, dv_inlinePatchMap()) == NO);
    // Non-MenuBarAgent process path is a safe no-op
    s_dv_test_exe_path = @"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder";
    dv_installMenuBarAgentHeightFix();
    T_EQ_UINT(dv_inlinePatchMap().count, 0);

    long psz = sysconf(_SC_PAGESIZE);
    size_t pageSz = (psz > 0) ? (size_t)psz : 16384;
    uint8_t *mbPage = (uint8_t *)mmap(NULL, pageSz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    T_CHECK(mbPage != MAP_FAILED);
    if (mbPage != MAP_FAILED) {
        memset(mbPage, 0, pageSz);
        struct {
            struct mach_header_64 hdr;
            struct segment_command_64 textSeg;
            struct section_64 textSect;
        } *mimg = (void *)mbPage;
        size_t textOff = 0x200;
        uint32_t *ins = (uint32_t *)(mbPage + textOff);

        // Site 1 (ins[0..16]): exact MenuBarAgent macOS 27.2 pattern
        uint32_t origLdr = 0xfd476340U; // ldr d0, [x26, #0xec0]
        ins[0]  = 0xd00010daU;          // adrp x26, #...
        ins[1]  = origLdr;              // ldr d0, [x26, #0xec0]
        ins[2]  = 0x1e682000U;          // fcmp d0, d8
        ins[3]  = 0x54000045U;          // b.pl +8
        ins[4]  = 0xfd076348U;          // str d8, [x26, #0xec0]
        for (size_t i = 5; i < 15; i++) ins[i] = 0xd503201fU; // nop filler
        ins[15] = origLdr;              // ldr d0, [x26, #0xec0]  <-- target -> fmov d0, d8
        ins[16] = 0x9403eb12U;          // bl Variant.menuBarHeight.setter

        // Site 2 (ins[32..48]): mismatched str offset -> MUST NOT patch
        ins[32] = 0xd00010daU;          // adrp x26
        ins[33] = origLdr;              // ldr d0, [x26, #0xec0]
        ins[34] = 0x1e682000U;          // fcmp d0, d8
        ins[35] = 0x54000045U;          // b.pl +8
        ins[36] = 0xfd076748U;          // str d8, [x26, #0xec8] (wrong imm!)
        for (size_t i = 37; i < 47; i++) ins[i] = 0xd503201fU;
        ins[47] = origLdr;
        ins[48] = 0x9403eb12U;

        mimg->hdr.magic = MH_MAGIC_64;
        mimg->hdr.cputype = CPU_TYPE_ARM64;
        mimg->hdr.filetype = MH_EXECUTE;
        mimg->hdr.ncmds = 1;
        mimg->hdr.sizeofcmds = sizeof(struct segment_command_64) + sizeof(struct section_64);

        mimg->textSeg.cmd = LC_SEGMENT_64;
        mimg->textSeg.cmdsize = sizeof(struct segment_command_64) + sizeof(struct section_64);
        strncpy(mimg->textSeg.segname, "__TEXT", sizeof(mimg->textSeg.segname));
        mimg->textSeg.vmaddr = (uint64_t)(uintptr_t)mbPage;
        mimg->textSeg.vmsize = pageSz;
        mimg->textSeg.fileoff = 0;
        mimg->textSeg.filesize = pageSz;
        mimg->textSeg.nsects = 1;

        strncpy(mimg->textSect.sectname, "__text", sizeof(mimg->textSect.sectname));
        strncpy(mimg->textSect.segname, "__TEXT", sizeof(mimg->textSect.segname));
        mimg->textSect.addr = (uint64_t)(uintptr_t)ins;
        mimg->textSect.size = 64 * sizeof(uint32_t);
        mimg->textSect.offset = (uint32_t)textOff;

        T_CHECK(dv_patchMenuBarAgentMaxHeightInImage((const struct mach_header_64 *)mbPage, dv_inlinePatchMap()) == YES);
        T_EQ_UINT(ins[15], 0x1e604100U); // fmov d0, d8
        T_EQ_UINT(ins[47], origLdr);     // control untouched
        T_EQ_UINT(dv_inlinePatchMap().count, 1);

        // Idempotent second call
        T_CHECK(dv_patchMenuBarAgentMaxHeightInImage((const struct mach_header_64 *)mbPage, dv_inlinePatchMap()) == YES);
        T_EQ_UINT(ins[15], 0x1e604100U);
        T_EQ_UINT(dv_inlinePatchMap().count, 1);

        // Soft restore (reload) keeps inline patch; full restore (--disable) reverts to origLdr
        dv_restoreAllSwizzlesAndPatchesWithInline(NO);
        T_EQ_UINT(ins[15], 0x1e604100U);
        dv_restoreAllSwizzlesAndPatchesWithInline(YES);
        T_EQ_UINT(ins[15], origLdr);
        T_EQ_UINT(dv_inlinePatchMap().count, 0);

        munmap(mbPage, pageSz);
    }
#endif
}

int main(void) {
    @autoreleasepool {
        g_temp_root = dv_make_temp_dir();
        if (!g_temp_root) {
            fprintf(stderr, "Failed to create temporary directory\n");
            return 2;
        }
        s_dv_test_install_dir = g_temp_root;
        s_dv_test_host_class = [DVTestHost class];

        RUN_TEST(test_env_loader_disk_sanitize_and_headless);
        RUN_TEST(test_arm64_decode_page_range_got_and_spotlight_patch);
        RUN_TEST(test_swizzle_idempotent_restore_and_inheritance);
        RUN_TEST(test_classic_menu_and_menubar_height);
        RUN_TEST(test_blur_radius_and_glass_filters);
        RUN_TEST(test_feature_flags_splitview_textfield_and_refresh);
        RUN_TEST(test_fault_tolerant_signal_chaining_hot_reload_and_init);
        RUN_TEST(test_icon_heuristics_and_crop);
        RUN_TEST(test_cgimage_data_composite_and_multisized);
        RUN_TEST(test_icon_rendering_pipeline);
        RUN_TEST(test_isicon_manager_appearance_and_tilelayer);
        RUN_TEST(test_spotlight_trackpad_launchpad_fix);
        RUN_TEST(test_launchpad_revived_icon_refresh_listener);
        RUN_TEST(test_dock_classic_sequoia_floor);
        RUN_TEST(test_statusbar_menubar_height_and_menubaragent_patch);
#if defined(__arm64__)
        RUN_TEST(test_solarium_cache_epoch_prewarm_lock_and_restore);
#endif

        dv_remove_temp_dir(g_temp_root);
        printf("Summary: %d/%d tests passed (%d assertions)\n",
               g_tests_run - g_tests_failed, g_tests_run, g_assertions);
        return g_tests_failed == 0 ? 0 : 1;
    }
}
