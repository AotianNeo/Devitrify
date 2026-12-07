#!/bin/bash
# Unified hermetic test runner for Devitrify (GNU bash 3.2 compatible).
# Usage: ./tests/run_tests.sh [--allow-missing] [suite...]
# Suites: static cli scripts shims loader reload menubar core

set -u

unset DYLD_INSERT_LIBRARIES

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CC="${CC:-clang}"
TEST_ARCH="${TEST_ARCH:-arm64}"
TEST_BUILD_DIR="${TEST_BUILD_DIR:-build-test}"
case "$TEST_BUILD_DIR" in
    /*) BUILD_OUT="$TEST_BUILD_DIR" ;;
    *)  BUILD_OUT="$REPO_ROOT/$TEST_BUILD_DIR" ;;
esac

ALLOW_MISSING=0
REQUESTED_SUITES=()

usage() {
    printf 'Usage: %s [--allow-missing] [suite...]\n' "$0" >&2
    printf 'Suites: static cli scripts shims loader reload menubar core\n' >&2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --allow-missing)
            ALLOW_MISSING=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        static|cli|scripts|shims|loader|reload|menubar|core)
            REQUESTED_SUITES[${#REQUESTED_SUITES[@]}]="$1"
            shift
            ;;
        *)
            printf 'Unknown option or suite: %s\n' "$1" >&2
            usage
            exit 2
            ;;
    esac
done

if [ "${#REQUESTED_SUITES[@]}" -eq 0 ]; then
    REQUESTED_SUITES=(static cli scripts shims loader reload menubar core)
fi

SUITE_NAMES=()
SUITE_STATUSES=()
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

record_result() {
    local name="$1"
    local status="$2"
    SUITE_NAMES[${#SUITE_NAMES[@]}]="$name"
    SUITE_STATUSES[${#SUITE_STATUSES[@]}]="$status"
    case "$status" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
        SKIP) SKIP_COUNT=$((SKIP_COUNT + 1)) ;;
    esac
}

run_static_suite() {
    local ok=1 f
    printf '\n=== [static] Syntax, shellcheck, and plist lint ===\n'

    for f in "$REPO_ROOT/devitrify" "$REPO_ROOT/assets/devitrify-agent" "$REPO_ROOT/assets/devitrify-refresh"; do
        if ! env -u DYLD_INSERT_LIBRARIES /bin/sh -n "$f"; then
            printf '  [FAIL] sh -n %s\n' "$f" >&2
            ok=0
        fi
        if ! env -u DYLD_INSERT_LIBRARIES /bin/bash -n "$f"; then
            printf '  [FAIL] bash -n %s\n' "$f" >&2
            ok=0
        fi
    done

    for f in "$REPO_ROOT"/tests/*.sh; do
        [ -f "$f" ] || continue
        if ! env -u DYLD_INSERT_LIBRARIES /bin/bash -n "$f"; then
            printf '  [FAIL] bash -n %s\n' "$f" >&2
            ok=0
        fi
    done

    if command -v shellcheck >/dev/null 2>&1; then
        for f in "$REPO_ROOT/devitrify" "$REPO_ROOT/assets/devitrify-agent" "$REPO_ROOT/assets/devitrify-refresh" "$REPO_ROOT"/tests/*.sh; do
            [ -f "$f" ] || continue
            if ! env -u DYLD_INSERT_LIBRARIES shellcheck -x -S warning "$f"; then
                printf '  [FAIL] shellcheck -S warning %s\n' "$f" >&2
                ok=0
            fi
        done
    else
        printf '  [INFO] shellcheck not found; skipping shellcheck\n'
    fi

    for f in "$REPO_ROOT/assets/com.devitrify.agent.plist" "$REPO_ROOT/assets/debugger.entitlements"; do
        if ! env -u DYLD_INSERT_LIBRARIES /usr/bin/plutil -lint "$f" >/dev/null; then
            printf '  [FAIL] plutil -lint %s\n' "$f" >&2
            ok=0
        fi
    done

    if [ "$ok" -eq 1 ]; then
        printf '  [PASS] static checks\n'
        record_result "static" "PASS"
    else
        record_result "static" "FAIL"
    fi
}

run_shell_suite() {
    local name="$1"
    local script="$2"
    if [ ! -f "$script" ]; then
        if [ "$ALLOW_MISSING" -eq 1 ]; then
            printf '\n=== [%s] SKIP (missing %s) ===\n' "$name" "$script"
            record_result "$name" "SKIP"
        else
            printf '\n=== [%s] FAIL (missing %s) ===\n' "$name" "$script" >&2
            record_result "$name" "FAIL"
        fi
        return 0
    fi
    printf '\n'
    if env -u DYLD_INSERT_LIBRARIES /bin/bash "$script"; then
        record_result "$name" "PASS"
    else
        record_result "$name" "FAIL"
    fi
}

run_compiled_suite() {
    local name="$1"
    local src="$2"
    shift 2
    if [ ! -f "$src" ]; then
        if [ "$ALLOW_MISSING" -eq 1 ]; then
            printf '\n=== [%s] SKIP (missing %s) ===\n' "$name" "$src"
            record_result "$name" "SKIP"
        else
            printf '\n=== [%s] FAIL (missing %s) ===\n' "$name" "$src" >&2
            record_result "$name" "FAIL"
        fi
        return 0
    fi
    mkdir -p "$BUILD_OUT"
    local bin="$BUILD_OUT/test_${name}"
    printf '\n=== [%s] Compiling & running %s ===\n' "$name" "$src"
    if ! env -u DYLD_INSERT_LIBRARIES "$CC" "$@" -I"$REPO_ROOT/src" -I"$REPO_ROOT/tests" "$src" -o "$bin"; then
        printf '  [FAIL] compile failed for %s\n' "$src" >&2
        record_result "$name" "FAIL"
        return 0
    fi
    if (cd "$REPO_ROOT" && env -u DYLD_INSERT_LIBRARIES "$bin"); then
        record_result "$name" "PASS"
    else
        record_result "$name" "FAIL"
    fi
}

for suite in "${REQUESTED_SUITES[@]}"; do
    case "$suite" in
        static)
            run_static_suite
            ;;
        cli)
            run_shell_suite "cli" "$REPO_ROOT/tests/test_cli.sh"
            ;;
        scripts)
            run_shell_suite "scripts" "$REPO_ROOT/tests/test_scripts.sh"
            ;;
        shims)
            run_shell_suite "shims" "$REPO_ROOT/tests/test_shims.sh"
            ;;
        loader)
            run_compiled_suite "loader" "$REPO_ROOT/tests/test_loader.c" \
                -arch "$TEST_ARCH" -O0 -g -DDEVITRIFY_TESTING
            ;;
        reload)
            run_compiled_suite "reload" "$REPO_ROOT/tests/test_reload.c" \
                -x objective-c -fobjc-arc -framework Cocoa \
                -arch "$TEST_ARCH" -O0 -g -DDEVITRIFY_TESTING
            ;;
        menubar)
            run_compiled_suite "menubar" "$REPO_ROOT/tests/test_menubar.c" \
                -F/System/Library/PrivateFrameworks -framework SkyLight -framework CoreGraphics \
                -arch "$TEST_ARCH" -O0 -g -DDEVITRIFY_TESTING
            ;;
        core)
            run_compiled_suite "core" "$REPO_ROOT/tests/test_core.m" \
                -arch "$TEST_ARCH" -DDEVITRIFY_TESTING -fobjc-arc -O0 -g \
                -framework Cocoa -framework QuartzCore -framework ImageIO
            ;;
    esac
done

printf '\n========================================\n'
printf 'Devitrify Test Suite Summary\n'
printf '========================================\n'
i=0
while [ "$i" -lt "${#SUITE_NAMES[@]}" ]; do
    printf '  %-10s : %s\n' "${SUITE_NAMES[$i]}" "${SUITE_STATUSES[$i]}"
    i=$((i + 1))
done
printf -- '----------------------------------------\n'
printf 'Total: %d passed, %d failed, %d skipped\n' "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"

[ "$FAIL_COUNT" -eq 0 ]
