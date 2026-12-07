#!/usr/bin/env bash
# Hermetic build, ABI, symbol-completeness, and child-process dlopen smoke tests
# for src/DynamicDesktop-shim.c, src/WindowManager.swift, and src/WindowManager-thunk.s.
# Compatible with GNU bash 3.2 and passes shellcheck -S warning.

set -euo pipefail
unset DYLD_INSERT_LIBRARIES

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

pass() {
    PASS=$((PASS + 1))
    printf '  [PASS] %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    printf '  [FAIL] %s\n' "$1" >&2
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local label="$3"
    case "$haystack" in
        *"$needle"*) pass "$label" ;;
        *) fail "$label (missing '$needle')" ;;
    esac
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/devitrify-test-shims-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
WM_CANONICAL="/System/Library/PrivateFrameworks/WindowManager.framework/Versions/A/WindowManager"
DD_CANONICAL="/System/Library/PrivateFrameworks/DynamicDesktop.framework/Versions/A/DynamicDesktop"
DOCK_BIN="$REPO_ROOT/assets/Dock.app/Contents/MacOS/Dock"

# ---------------------------------------------------------------------------
# 1. DynamicDesktop-shim.c build & binary verification
# ---------------------------------------------------------------------------
DD_OUT="$WORK/DynamicDesktop"
env -u DYLD_INSERT_LIBRARIES clang -O2 -Wall -Wextra \
    -arch x86_64 -arch arm64 -arch arm64e -dynamiclib \
    -install_name "$DD_CANONICAL" \
    -compatibility_version 1.0.0 -current_version 2419.0.0 \
    -o "$DD_OUT" "$REPO_ROOT/src/DynamicDesktop-shim.c"
env -u DYLD_INSERT_LIBRARIES codesign -s - -f "$DD_OUT" >/dev/null 2>&1

DD_LIPO="$(env -u DYLD_INSERT_LIBRARIES lipo -info "$DD_OUT")"
assert_contains "$DD_LIPO" "x86_64" "DynamicDesktop has x86_64 slice"
assert_contains "$DD_LIPO" "arm64 " "DynamicDesktop has arm64 slice"
assert_contains "$DD_LIPO" "arm64e" "DynamicDesktop has arm64e slice"

DD_OTOOL="$(env -u DYLD_INSERT_LIBRARIES otool -L "$DD_OUT")"
assert_contains "$DD_OTOOL" "$DD_CANONICAL (compatibility version 1.0.0, current version 2419.0.0)" \
    "DynamicDesktop install_name and versions match Dock expectation"

DD_NM_X64="$(env -u DYLD_INSERT_LIBRARIES nm -arch x86_64 -gU "$DD_OUT")"
DD_NM_ARM64="$(env -u DYLD_INSERT_LIBRARIES nm -arch arm64 -gU "$DD_OUT")"
DD_NM_ARM64E="$(env -u DYLD_INSERT_LIBRARIES nm -arch arm64e -gU "$DD_OUT")"
assert_contains "$DD_NM_X64" "_DynamicDesktopShim" "DynamicDesktop exports _DynamicDesktopShim (x86_64)"
assert_contains "$DD_NM_ARM64" "_DynamicDesktopShim" "DynamicDesktop exports _DynamicDesktopShim (arm64)"
assert_contains "$DD_NM_ARM64E" "_DynamicDesktopShim" "DynamicDesktop exports _DynamicDesktopShim (arm64e)"

DOCK_DD_IMPORTS="$(env -u DYLD_INSERT_LIBRARIES dyld_info -arch arm64e -imports "$DOCK_BIN" 2>/dev/null \
    | grep '(from DynamicDesktop)' || true)"
if [ -z "$DOCK_DD_IMPORTS" ]; then
    pass "Dock has 0 symbol imports from DynamicDesktop (empty shim contract holds)"
else
    fail "Dock unexpectedly imports symbols from DynamicDesktop"
fi

# ---------------------------------------------------------------------------
# 2. WindowManager.swift + WindowManager-thunk.s build & reexport verification
# ---------------------------------------------------------------------------
WM_NEEDS="$WORK/wm-needs.txt"
WM_HAVE="$WORK/wm-have.txt"
WM_REEXPORT="$WORK/wm-reexport.txt"
WM_MISSING="$WORK/wm-missing.txt"
WM_REALSTUB_S="$WORK/wm-realstub.s"
WM_REALSTUB_DYLIB="$WORK/wm-realstub.dylib"
WM_THUNK_O="$WORK/wm-thunk.o"
WM_THUNK_ARM64_O="$WORK/wm-thunk-arm64.o"
WM_THUNK_X64_O="$WORK/wm-thunk-x86_64.o"
WM_SHIM="$WORK/WindowManagerShim.dylib"

env -u DYLD_INSERT_LIBRARIES dyld_info -arch arm64e -imports "$DOCK_BIN" 2>/dev/null \
    | grep '(from WindowManager)' | awk '{print $2}' | sed 's/^_//' | LC_ALL=C sort -u > "$WM_NEEDS"
env -u DYLD_INSERT_LIBRARIES dyld_info -exports "$WM_CANONICAL" 2>/dev/null \
    | awk '{print $NF}' | grep -E '^_?\$s' | sed 's/^_//' | LC_ALL=C sort -u > "$WM_HAVE"

LC_ALL=C comm -12 "$WM_NEEDS" "$WM_HAVE" > "$WM_REEXPORT"
LC_ALL=C comm -23 "$WM_NEEDS" "$WM_HAVE" > "$WM_MISSING"

NEEDS_COUNT="$(wc -l < "$WM_NEEDS" | tr -d ' ')"
if [ "$NEEDS_COUNT" -ge 100 ]; then
    pass "Extracted $NEEDS_COUNT WindowManager imports from Dock"
else
    fail "Expected >=100 WindowManager imports from Dock, got $NEEDS_COUNT"
fi

{
    printf '.data\n.p2align 3\n'
    while IFS= read -r sym; do
        printf '.globl "_%s"\n"_%s":\n    .quad 0\n' "$sym" "$sym"
    done < "$WM_REEXPORT"
} > "$WM_REALSTUB_S"

# Verify WindowManager-thunk.s assembles cleanly for arm64, arm64e, and x86_64
env -u DYLD_INSERT_LIBRARIES clang -x assembler-with-cpp -arch arm64 \
    -mmacosx-version-min="${MACOS_MAJOR}.0" \
    -c "$REPO_ROOT/src/WindowManager-thunk.s" -o "$WM_THUNK_ARM64_O"
env -u DYLD_INSERT_LIBRARIES clang -x assembler-with-cpp -arch arm64e \
    -mmacosx-version-min="${MACOS_MAJOR}.0" \
    -c "$REPO_ROOT/src/WindowManager-thunk.s" -o "$WM_THUNK_O"
env -u DYLD_INSERT_LIBRARIES clang -x assembler-with-cpp -arch x86_64 \
    -mmacosx-version-min="${MACOS_MAJOR}.0" \
    -c "$REPO_ROOT/src/WindowManager-thunk.s" -o "$WM_THUNK_X64_O"
pass "WindowManager-thunk.s assembles cleanly for arm64, arm64e, and x86_64"

env -u DYLD_INSERT_LIBRARIES clang -arch arm64e -mmacosx-version-min="${MACOS_MAJOR}.0" \
    -dynamiclib -install_name "$WM_CANONICAL" -Wl,-not_for_dyld_shared_cache \
    -o "$WM_REALSTUB_DYLIB" "$WM_REALSTUB_S"
env -u DYLD_INSERT_LIBRARIES swiftc -target "arm64e-apple-macos${MACOS_MAJOR}.0" \
    -enable-library-evolution -emit-library -O -module-name WindowManager \
    "$REPO_ROOT/src/WindowManager.swift" "$WM_THUNK_O" -o "$WM_SHIM" \
    -Xlinker -install_name -Xlinker "/Users/Shared/.devitrify/Frameworks/WindowManagerShim.dylib" \
    -Xlinker -compatibility_version -Xlinker 1.0.0 \
    -Xlinker -current_version -Xlinker 337.0.0 \
    -Xlinker -reexport_library -Xlinker "$WM_REALSTUB_DYLIB"
env -u DYLD_INSERT_LIBRARIES codesign -s - -f "$WM_SHIM" >/dev/null 2>&1

WM_LIPO="$(env -u DYLD_INSERT_LIBRARIES lipo -info "$WM_SHIM")"
assert_contains "$WM_LIPO" "arm64e" "WindowManagerShim.dylib is arm64e"

WM_LOADS="$(env -u DYLD_INSERT_LIBRARIES otool -l "$WM_SHIM")"
assert_contains "$WM_LOADS" "LC_REEXPORT_DYLIB" "WindowManagerShim.dylib contains LC_REEXPORT_DYLIB"
assert_contains "$WM_LOADS" "$WM_CANONICAL" "WindowManagerShim.dylib reexports system WindowManager.framework"

WM_OTOOL_L="$(env -u DYLD_INSERT_LIBRARIES otool -L "$WM_SHIM")"
assert_contains "$WM_OTOOL_L" "/Users/Shared/.devitrify/Frameworks/WindowManagerShim.dylib (compatibility version 1.0.0, current version 337.0.0)" \
    "WindowManagerShim.dylib has expected install_name and versions (1.0.0 / 337.0.0)"

WM_SHIM_EXPORTS="$WORK/wm-shim-exports.txt"
env -u DYLD_INSERT_LIBRARIES dyld_info -exports "$WM_SHIM" 2>/dev/null \
    | awk '{print $NF}' | grep -E '^_?\$s' | sed 's/^_//' | LC_ALL=C sort -u > "$WM_SHIM_EXPORTS"

# Verify 100% of Dock's missing WindowManager symbols are provided by WindowManagerShim.dylib
UNSATISFIED="$(LC_ALL=C comm -23 "$WM_MISSING" "$WM_SHIM_EXPORTS")"
if [ -z "$UNSATISFIED" ]; then
    pass "All Dock WindowManager imports ($NEEDS_COUNT total) satisfied by WindowManagerShim + reexported WindowManager"
else
    fail "Unsatisfied Dock WindowManager imports: $UNSATISFIED"
fi

# Regression check: Direction.radial FWC symbol is natively emitted in read-only section (S), NOT writable __DATA (D)
WM_NM="$(env -u DYLD_INSERT_LIBRARIES nm -gU "$WM_SHIM")"
assert_contains "$WM_NM" 'S _$s13WindowManager22ExposeGestureAssertionC9DirectionO6radialyA2EmFWC' \
    "Direction.radial FWC symbol is in read-only section (S)"
case "$WM_NM" in
    *"dv_wm_make_expose_gesture_assertion"*|*"dv_wm_acquire_expose_disable_assertion"*|*"dv_wm_release_object"*)
        fail "Internal WindowManager shim helper leaked into dynamic exports" ;;
    *) pass "All internal WindowManager shim helpers are hidden (not exported)" ;;
esac

# ---------------------------------------------------------------------------
# 3. Child-process runtime dlopen + Swift ABI + reexport smoke test
# ---------------------------------------------------------------------------
SMOKE_SRC="$WORK/shim_smoke.c"
SMOKE_BIN="$WORK/shim_smoke"
cat > "$SMOKE_SRC" <<'EOF'
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>

int main(int argc, char **argv) {
    if (argc < 3) return 10;

    // 1. DynamicDesktop shim dlopen + exported symbol check
    void *h_dd = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!h_dd) {
        fprintf(stderr, "dlopen(DynamicDesktop) failed: %s\n", dlerror());
        return 11;
    }
    const char *dd_sym = (const char *)dlsym(h_dd, "DynamicDesktopShim");
    if (!dd_sym || *dd_sym != 0) {
        fprintf(stderr, "DynamicDesktopShim symbol invalid\n");
        return 12;
    }

    // 2. WindowManagerShim dlopen + all 4 missing symbols + reexported system symbol
    void *h_wm = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
    if (!h_wm) {
        fprintf(stderr, "dlopen(WindowManagerShim) failed: %s\n", dlerror());
        return 21;
    }

    void *fn_create = dlsym(h_wm, "$s13WindowManager17ExposeCoordinatorC06createC16GestureAssertion9directionAA0cfG0CAG9DirectionO_tKFTj");
    const uint32_t *sym_radial = (const uint32_t *)dlsym(h_wm, "$s13WindowManager22ExposeGestureAssertionC9DirectionO6radialyA2EmFWC");
    void *(*fn_dir_ma)(uintptr_t) = (void *(*)(uintptr_t))dlsym(h_wm, "$s13WindowManager22ExposeGestureAssertionC9DirectionOMa");
    void *sym_mn = dlsym(h_wm, "$s13WindowManager22ExposeGestureAssertionCMn");
    void *sym_reexported = dlsym(h_wm, "$s13WindowManagerAACMa");
    void (*fn_swift_release)(void *) = (void (*)(void *))dlsym(RTLD_DEFAULT, "swift_release");

    if (!fn_create || !sym_radial || !fn_dir_ma || !sym_mn || !fn_swift_release) {
        fprintf(stderr, "Missing required WindowManagerShim or swift_release symbol\n");
        return 22;
    }
    if (!sym_reexported) {
        fprintf(stderr, "Re-exported system WindowManager symbol not resolved through shim\n");
        return 23;
    }
    if (*sym_radial != 0) {
        fprintf(stderr, "Unexpected Direction.radial tag: %u\n", *sym_radial);
        return 24;
    }
    void *dir_meta = fn_dir_ma(0);
    if (!dir_meta) {
        fprintf(stderr, "Direction metadata accessor returned NULL\n");
        return 25;
    }

    // 3. Call createExposeGestureAssertion thunk directly and verify Swift ABI contract:
    //    swifterror (x21) == 0 AND return value (x0) is a valid non-NULL +1 retained
    //    ExposeGestureAssertion instance that cleanly releases via swift_release().
    register uint64_t r_x0 __asm__("x0") = 0x1234ULL;
    register uint64_t r_x21 __asm__("x21") = 0xdeadbeefULL;
    register void *r_fn __asm__("x16") = fn_create;
    __asm__ volatile(
        "blraaz %2\n"
        : "+r"(r_x0), "+r"(r_x21)
        : "r"(r_fn)
        : "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11",
          "x12", "x13", "x14", "x15", "x17", "x30", "memory"
    );
    if (r_x21 != 0 || r_x0 == 0) {
        fprintf(stderr, "ABI violation: expected x21==0 and non-NULL x0, got x0=0x%llx x21=0x%llx\n",
                (unsigned long long)r_x0, (unsigned long long)r_x21);
        return 26;
    }
    fn_swift_release((void *)(uintptr_t)r_x0);

    dlclose(h_wm);
    dlclose(h_dd);
    return 0;
}
EOF

env -u DYLD_INSERT_LIBRARIES clang -O0 -Wall -Wextra -arch arm64e "$SMOKE_SRC" -o "$SMOKE_BIN"
env -u DYLD_INSERT_LIBRARIES codesign -s - -f "$SMOKE_BIN" >/dev/null 2>&1

if env -u DYLD_INSERT_LIBRARIES "$SMOKE_BIN" "$DD_OUT" "$WM_SHIM"; then
    pass "Child-process dlopen, reexport lookup, Direction metadata, and non-NULL ExposeGestureAssertion ABI + swift_release succeeded"
else
    fail "Child-process dlopen/ABI smoke test failed (exit $?)"
fi

# ---------------------------------------------------------------------------
# 4. arm64e assembly trampoline unit test (_dv_wm_acquire_expose_disable_assertion
#    and _dv_wm_release_object: refcount balance, swiftself/swifterror ABI, NULL guards)
# ---------------------------------------------------------------------------
THUNK_MOCK_S="$WORK/mock_swift_callees.s"
THUNK_TEST_C="$WORK/thunk_abi_test.c"
THUNK_TEST_BIN="$WORK/thunk_abi_test"

cat > "$THUNK_MOCK_S" <<'EOF'
.text
.p2align 2
.globl _mock_create_ok
_mock_create_ok:
    adrp x9, _g_seen_x20@PAGE
    str  x20, [x9, _g_seen_x20@PAGEOFF]
    adrp x9, _g_seen_x21@PAGE
    str  x21, [x9, _g_seen_x21@PAGEOFF]
    // Deliberately clobber x20 to verify trampoline releases saved shared ref
    movz x20, #0xc0de
    adrp x9, _g_mock_assertion_ptr@PAGE
    ldr  x0, [x9, _g_mock_assertion_ptr@PAGEOFF]
    mov  x21, #0
    ret

.p2align 2
.globl _mock_create_throw
_mock_create_throw:
    adrp x9, _g_seen_x20@PAGE
    str  x20, [x9, _g_seen_x20@PAGEOFF]
    adrp x9, _g_seen_x21@PAGE
    str  x21, [x9, _g_seen_x21@PAGEOFF]
    movz x0, #0xdead
    adrp x9, _g_mock_error_ptr@PAGE
    ldr  x21, [x9, _g_mock_error_ptr@PAGEOFF]
    ret
EOF

cat > "$THUNK_TEST_C" <<'EOF'
#include <stdint.h>
#include <stdio.h>

extern void *dv_wm_acquire_expose_disable_assertion(void *shared_fn, void *create_fn);
extern void dv_wm_release_object(void *object);
extern void mock_create_ok(void);
extern void mock_create_throw(void);

uint64_t g_seen_x20 = 0;
uint64_t g_seen_x21 = 0;
uint64_t g_mock_assertion_ptr = 0x5555666677778888ULL;
uint64_t g_mock_error_ptr = 0x9999aaaabbbbccccULL;

static uint64_t g_shared_ret = 0x1111222233334444ULL;
static int g_shared_calls = 0;
static int g_release_calls = 0;
static void *g_last_released = NULL;
static int g_error_release_calls = 0;
static void *g_last_error_released = NULL;

void *dv_wm_make_expose_gesture_assertion(void) {
    return (void *)(uintptr_t)0xabcdef01ULL;
}

void swift_release(void *obj) {
    g_release_calls++;
    g_last_released = obj;
}

void swift_errorRelease(void *err) {
    g_error_release_calls++;
    g_last_error_released = err;
}

static void *mock_shared_getter(void) {
    g_shared_calls++;
    return (void *)(uintptr_t)g_shared_ret;
}

static void reset_mocks(void) {
    g_seen_x20 = 0xbad0ULL;
    g_seen_x21 = 0xbad1ULL;
    g_shared_ret = 0x1111222233334444ULL;
    g_shared_calls = 0;
    g_release_calls = 0;
    g_last_released = NULL;
    g_error_release_calls = 0;
    g_last_error_released = NULL;
}

int main(void) {
    // 1. NULL function pointer guards
    reset_mocks();
    if (dv_wm_acquire_expose_disable_assertion(NULL, (void *)mock_create_ok) != NULL) return 1;
    if (dv_wm_acquire_expose_disable_assertion((void *)mock_shared_getter, NULL) != NULL) return 2;
    if (dv_wm_acquire_expose_disable_assertion(NULL, NULL) != NULL) return 3;
    if (g_shared_calls != 0 || g_release_calls != 0 || g_error_release_calls != 0) return 4;

    // 2. shared_fn returns NULL -> no create call, no release
    reset_mocks();
    g_shared_ret = 0;
    if (dv_wm_acquire_expose_disable_assertion((void *)mock_shared_getter, (void *)mock_create_ok) != NULL) return 5;
    if (g_shared_calls != 1 || g_release_calls != 0 || g_error_release_calls != 0) return 6;

    // 3. Success path: shared retained +1 then released once; create sees x20=shared, x21=0; returns +1 assertion
    reset_mocks();
    void *res = dv_wm_acquire_expose_disable_assertion((void *)mock_shared_getter, (void *)mock_create_ok);
    if ((uintptr_t)res != g_mock_assertion_ptr) return 7;
    if (g_shared_calls != 1) return 8;
    if (g_seen_x20 != 0x1111222233334444ULL || g_seen_x21 != 0) return 9;
    if (g_release_calls != 1 || (uintptr_t)g_last_released != 0x1111222233334444ULL) return 10;
    if (g_error_release_calls != 0) return 11;

    // 4. Swift throw path: shared released once, swifterror released once via swift_errorRelease, returns NULL
    reset_mocks();
    res = dv_wm_acquire_expose_disable_assertion((void *)mock_shared_getter, (void *)mock_create_throw);
    if (res != NULL) return 12;
    if (g_shared_calls != 1) return 13;
    if (g_seen_x20 != 0x1111222233334444ULL || g_seen_x21 != 0) return 14;
    if (g_release_calls != 1 || (uintptr_t)g_last_released != 0x1111222233334444ULL) return 15;
    if (g_error_release_calls != 1 || (uintptr_t)g_last_error_released != g_mock_error_ptr) return 16;

    // 5. dv_wm_release_object handles NULL safely and forwards non-NULL to swift_release
    reset_mocks();
    dv_wm_release_object(NULL);
    if (g_release_calls != 0) return 17;
    dv_wm_release_object((void *)(uintptr_t)g_mock_assertion_ptr);
    if (g_release_calls != 1 || (uintptr_t)g_last_released != g_mock_assertion_ptr) return 18;

    return 0;
}
EOF

env -u DYLD_INSERT_LIBRARIES clang -O2 -Wall -Wextra -arch arm64e \
    -mmacosx-version-min="${MACOS_MAJOR}.0" \
    "$THUNK_TEST_C" "$THUNK_MOCK_S" "$WM_THUNK_O" -o "$THUNK_TEST_BIN"
env -u DYLD_INSERT_LIBRARIES codesign -s - -f "$THUNK_TEST_BIN" >/dev/null 2>&1

if env -u DYLD_INSERT_LIBRARIES "$THUNK_TEST_BIN"; then
    pass "arm64e assembly trampoline (_dv_wm_acquire_expose_disable_assertion & _dv_wm_release_object) verified for NULL, success, and throw paths"
else
    fail "arm64e assembly trampoline unit test failed (exit $?)"
fi

# ---------------------------------------------------------------------------
# 5. ExposeGestureAssertion lifecycle & 250ms deferred release regression test
# ---------------------------------------------------------------------------
LIFECYCLE_BRIDGE_C="$WORK/lifecycle_bridge.c"
LIFECYCLE_BRIDGE_O="$WORK/lifecycle_bridge.o"
LIFECYCLE_BIN="$WORK/lifecycle_test"

cat > "$LIFECYCLE_BRIDGE_C" <<'EOF'
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>

extern void *dv_wm_make_expose_gesture_assertion(void);

static const uintptr_t kMockAssertionSentinel = 0x0000123456789abcULL;
static int g_return_nonnull = 0;
static int g_acquire_calls = 0;
static int g_saw_both_real_syms = 0;
static int g_release_calls = 0;
static void *g_released_ptr = NULL;
static CFAbsoluteTime g_release_time = 0.0;

void *dv_wm_acquire_expose_disable_assertion(void *shared_fn, void *create_fn) {
    g_acquire_calls++;
    if (shared_fn != NULL && create_fn != NULL) {
        g_saw_both_real_syms = 1;
    }
    return g_return_nonnull ? (void *)kMockAssertionSentinel : NULL;
}

void dv_wm_release_object(void *object) {
    g_release_calls++;
    g_released_ptr = object;
    g_release_time = CFAbsoluteTimeGetCurrent();
}

int main(void) {
    void (*fn_swift_release)(void *) = (void (*)(void *))dlsym(RTLD_DEFAULT, "swift_release");
    if (!fn_swift_release) {
        fprintf(stderr, "missing swift_release\n");
        return 1;
    }

    // 1. Nil backing assertion degrades gracefully (no deferred release scheduled)
    g_return_nonnull = 0;
    void *a1 = dv_wm_make_expose_gesture_assertion();
    if (!a1) return 2;
    fn_swift_release(a1);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    if (g_acquire_calls != 1 || !g_saw_both_real_syms || g_release_calls != 0) {
        fprintf(stderr, "nil-path mismatch: acquire=%d syms=%d release=%d\n",
                g_acquire_calls, g_saw_both_real_syms, g_release_calls);
        return 3;
    }

    // 2. Non-nil backing assertion is NOT released immediately or at ~80ms,
    //    and IS released on main queue after the ~250ms inertia window.
    g_return_nonnull = 1;
    void *a2 = dv_wm_make_expose_gesture_assertion();
    if (!a2) return 4;
    CFAbsoluteTime t_deinit = CFAbsoluteTimeGetCurrent();
    fn_swift_release(a2);
    if (g_release_calls != 0) {
        fprintf(stderr, "backing assertion released synchronously during deinit\n");
        return 5;
    }

    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.08, false);
    if (g_release_calls != 0) {
        fprintf(stderr, "backing assertion released too early (before 250ms grace window)\n");
        return 6;
    }

    for (int i = 0; i < 60 && g_release_calls == 0; i++) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
    }
    if (g_release_calls != 1 || (uintptr_t)g_released_ptr != kMockAssertionSentinel) {
        fprintf(stderr, "deferred release did not fire with expected sentinel (calls=%d ptr=%p)\n",
                g_release_calls, g_released_ptr);
        return 7;
    }
    double elapsed = g_release_time - t_deinit;
    if (elapsed < 0.20) {
        fprintf(stderr, "deferred release fired too early: elapsed=%.3fs\n", elapsed);
        return 8;
    }

    return 0;
}
EOF

env -u DYLD_INSERT_LIBRARIES clang -O2 -Wall -Wextra -arch arm64e \
    -mmacosx-version-min="${MACOS_MAJOR}.0" \
    -c "$LIFECYCLE_BRIDGE_C" -o "$LIFECYCLE_BRIDGE_O"
env -u DYLD_INSERT_LIBRARIES swiftc -target "arm64e-apple-macos${MACOS_MAJOR}.0" \
    -parse-as-library -enable-library-evolution -O -module-name WindowManager \
    "$REPO_ROOT/src/WindowManager.swift" "$LIFECYCLE_BRIDGE_O" \
    -Xlinker -framework -Xlinker CoreFoundation \
    -o "$LIFECYCLE_BIN"
env -u DYLD_INSERT_LIBRARIES codesign -s - -f "$LIFECYCLE_BIN" >/dev/null 2>&1

if env -u DYLD_INSERT_LIBRARIES "$LIFECYCLE_BIN"; then
    pass "ExposeGestureAssertion resolves WindowManager.framework symbols and defers backing assertion release by ~250ms"
else
    fail "ExposeGestureAssertion deferred-release lifecycle test failed (exit $?)"
fi

TOTAL=$((PASS + FAIL))
printf '[test_shims] %d/%d checks passed.\n' "$PASS" "$TOTAL"
[ "$FAIL" -eq 0 ]
