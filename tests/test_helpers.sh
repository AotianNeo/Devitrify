#!/bin/bash
# Shared hermetic test harness for Devitrify shell/CLI suites (GNU bash 3.2 compatible).
# Never modifies live system directories or build/.

unset DYLD_INSERT_LIBRARIES

ORIGINAL_HOME="${HOME:-}"
TEST_HELPERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034
REPO_ROOT="$(cd "$TEST_HELPERS_DIR/.." && pwd)"

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
CURRENT_TEST=""
CURRENT_TEST_FAILED=0

SANDBOX=""
# shellcheck disable=SC2034
SANDBOX_HOME=""
# shellcheck disable=SC2034
SANDBOX_INSTALL_DIR=""
# shellcheck disable=SC2034
SANDBOX_APPS_DIR=""
# shellcheck disable=SC2034
SANDBOX_SYS_LA_DIR=""
# shellcheck disable=SC2034
SANDBOX_LEGACY_DIR=""
# shellcheck disable=SC2034
SANDBOX_FEATURE_FLAGS=""
# shellcheck disable=SC2034
SANDBOX_AMMONIA_TWEAK=""
# shellcheck disable=SC2034
SANDBOX_USER_CACHE_DIR=""
# shellcheck disable=SC2034
SANDBOX_USER_DOCK_PLIST=""
# shellcheck disable=SC2034
SANDBOX_AGENT_LOCK_DIR=""
# shellcheck disable=SC2034
SANDBOX_AGENT_DONE_MARKER=""
# shellcheck disable=SC2034
SANDBOX_STUB_BIN=""
# shellcheck disable=SC2034
SANDBOX_CALLS_LOG=""
# shellcheck disable=SC2034
SANDBOX_STATE_DIR=""
# shellcheck disable=SC2034
LAST_EXIT=0
# shellcheck disable=SC2034
LAST_STDOUT=""
# shellcheck disable=SC2034
LAST_STDERR=""
# shellcheck disable=SC2034
LAST_OUTPUT=""
LIVE_SNAPSHOT_BEFORE=""

_devitrify_cleanup_on_exit() {
    if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then
        rm -rf "$SANDBOX"
    fi
}
trap _devitrify_cleanup_on_exit EXIT

_stat_one_path() {
    local p="$1"
    if [ -L "$p" ] || [ -e "$p" ]; then
        # Read-only metadata snapshot (type, mtime, inode)
        /usr/bin/stat -f '%HT|%i|%m|%z' "$p" 2>/dev/null || printf 'EXISTS'
    else
        printf 'MISSING'
    fi
}

snapshot_live_paths() {
    local p1="/Users/Shared/.devitrify"
    local p2="/Applications/Launchpad.app"
    local p3="${ORIGINAL_HOME}/Library/LaunchAgents/com.devitrify.agent.plist"
    local p4="${ORIGINAL_HOME}/.Trash"
    local p5="${REPO_ROOT}/build"
    printf '%s;%s;%s;%s;%s' \
        "$(_stat_one_path "$p1")" \
        "$(_stat_one_path "$p2")" \
        "$(_stat_one_path "$p3")" \
        "$(_stat_one_path "$p4")" \
        "$(_stat_one_path "$p5")"
}

setup_sandbox() {
    if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then
        rm -rf "$SANDBOX"
    fi
    SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/devitrify-test.XXXXXX")"
    SANDBOX_HOME="$SANDBOX/home"
    SANDBOX_INSTALL_DIR="$SANDBOX/install"
    SANDBOX_APPS_DIR="$SANDBOX/Applications"
    SANDBOX_SYS_LA_DIR="$SANDBOX/SystemLaunchAgents"
    SANDBOX_LEGACY_DIR="$SANDBOX/legacy-launchpad"
    SANDBOX_FEATURE_FLAGS="$SANDBOX/SwiftUI.plist"
    SANDBOX_AMMONIA_TWEAK="$SANDBOX/libBackToCatalinaDock.dylib"
    SANDBOX_USER_CACHE_DIR="$SANDBOX_HOME/Library/Caches/com.devitrify"
    SANDBOX_USER_DOCK_PLIST="$SANDBOX_USER_CACHE_DIR/com.apple.Dock.plist"
    SANDBOX_AGENT_LOCK_DIR="$SANDBOX_USER_CACHE_DIR/agent.lock"
    SANDBOX_AGENT_DONE_MARKER="$SANDBOX_USER_CACHE_DIR/agent.done"
    SANDBOX_STUB_BIN="$SANDBOX/bin"
    SANDBOX_CALLS_LOG="$SANDBOX/calls.log"
    SANDBOX_STATE_DIR="$SANDBOX/state"
    LAST_STDOUT="$SANDBOX/last.out"
    LAST_STDERR="$SANDBOX/last.err"
    LAST_OUTPUT="$SANDBOX/last.combined"

    mkdir -p \
        "$SANDBOX_HOME/Library/LaunchAgents" \
        "$SANDBOX_HOME/.Trash" \
        "$SANDBOX_APPS_DIR" \
        "$SANDBOX_SYS_LA_DIR" \
        "$SANDBOX_STUB_BIN" \
        "$SANDBOX_STATE_DIR"
    : > "$SANDBOX_CALLS_LOG"
    : > "$LAST_STDOUT"
    : > "$LAST_STDERR"
    : > "$LAST_OUTPUT"

    LIVE_SNAPSHOT_BEFORE="$(snapshot_live_paths)"
}

teardown_sandbox() {
    local after
    after="$(snapshot_live_paths)"
    if [ -n "$LIVE_SNAPSHOT_BEFORE" ] && [ "$LIVE_SNAPSHOT_BEFORE" != "$after" ]; then
        fail_msg "Live host path modified during test! before=[$LIVE_SNAPSHOT_BEFORE] after=[$after]"
    fi
    if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then
        rm -rf "$SANDBOX"
    fi
    SANDBOX=""
}

# Write a custom executable stub into $SANDBOX_STUB_BIN/<name> reading body from stdin.
write_stub() {
    local name="$1"
    local dst="$SANDBOX_STUB_BIN/$name"
    {
        printf '#!/bin/sh\n'
        cat
    } > "$dst"
    chmod +x "$dst"
}

# Write a simple stub that records its invocation into $SANDBOX_CALLS_LOG.
make_recording_stub() {
    local name="$1"
    local code="${2:-0}"
    local out="${3:-}"
    local dst="$SANDBOX_STUB_BIN/$name"
    {
        printf '#!/bin/sh\n'
        printf 'printf "%s" "%s" >> "$SANDBOX_CALLS_LOG"\n' '%s' "$name"
        printf 'for a in "$@"; do printf " %%s" "$a" >> "$SANDBOX_CALLS_LOG"; done\n'
        printf 'printf "\\n" >> "$SANDBOX_CALLS_LOG"\n'
        if [ -n "$out" ]; then
            printf 'printf "%%s\\n" %s\n' "$(_sh_quote "$out")"
        fi
        printf 'exit %s\n' "$code"
    } > "$dst"
    chmod +x "$dst"
}

_sh_quote() {
    local s="$1"
    printf "'%s'" "$(printf '%s' "$s" | sed "s/'/'\\\\''/g")"
}

# Create a realistic mock /System/Library/LaunchAgents/com.apple.Dock.plist in sandbox.
setup_default_dock_plist() {
    local extra_env_xml="${1:-}"
    cat > "$SANDBOX_SYS_LA_DIR/com.apple.Dock.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.apple.Dock.agent</string>
	<key>Program</key>
	<string>/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock</string>
	<key>RunAtLoad</key>
	<false/>
	<key>ThrottleInterval</key>
	<integer>1</integer>
	<key>KeepAlive</key>
	<dict>
		<key>AfterInitialDemand</key>
		<true/>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
${extra_env_xml}
</dict>
</plist>
EOF
}

# Run a command inside the fully isolated sandbox environment.
# Optional stdin can be piped or redirected into run_in_sandbox.
# Optional extra env vars can be passed via SANDBOX_EXTRA_ENV (array) or prefixed before command.
run_in_sandbox() {
    local tty_dev="${SANDBOX_TTY:-/dev/stdin}"
    local rc=0
    : > "$LAST_STDOUT"
    : > "$LAST_STDERR"
    : > "$LAST_OUTPUT"

    env -u DYLD_INSERT_LIBRARIES \
        HOME="$SANDBOX_HOME" \
        PATH="$SANDBOX_STUB_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
        DEVITRIFY_INSTALL_DIR="$SANDBOX_INSTALL_DIR" \
        DEVITRIFY_AGENT_PLIST="$SANDBOX_HOME/Library/LaunchAgents/com.devitrify.agent.plist" \
        DEVITRIFY_LEGACY_LAUNCHPAD_PLIST="$SANDBOX_HOME/Library/LaunchAgents/com.launchpad.agent.plist" \
        DEVITRIFY_APPLICATIONS_DIR="$SANDBOX_APPS_DIR" \
        DEVITRIFY_SYSTEM_LAUNCHAGENTS_DIR="$SANDBOX_SYS_LA_DIR" \
        DEVITRIFY_LEGACY_DIR="$SANDBOX_LEGACY_DIR" \
        DEVITRIFY_FEATURE_FLAGS="$SANDBOX_FEATURE_FLAGS" \
        DEVITRIFY_AMMONIA_DOCK_TWEAK="$SANDBOX_AMMONIA_TWEAK" \
        DEVITRIFY_USER_CACHE_DIR="$SANDBOX_USER_CACHE_DIR" \
        DEVITRIFY_USER_DOCK_PLIST="$SANDBOX_USER_DOCK_PLIST" \
        DEVITRIFY_AGENT_LOCK_DIR="$SANDBOX_AGENT_LOCK_DIR" \
        DEVITRIFY_AGENT_DONE_MARKER="$SANDBOX_AGENT_DONE_MARKER" \
        DEVITRIFY_TOOL_DIR="$SANDBOX_STUB_BIN" \
        DEVITRIFY_TTY="$tty_dev" \
        SANDBOX_CALLS_LOG="$SANDBOX_CALLS_LOG" \
        SANDBOX_STATE_DIR="$SANDBOX_STATE_DIR" \
        "$@" >"$LAST_STDOUT" 2>"$LAST_STDERR" || rc=$?

    cat "$LAST_STDOUT" "$LAST_STDERR" > "$LAST_OUTPUT"
    LAST_EXIT=$rc
    return 0
}

fail_msg() {
    local msg="$1"
    CURRENT_TEST_FAILED=1
    printf '    [FAIL] %s: %s\n' "$CURRENT_TEST" "$msg" >&2
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="${3:-assert_eq failed}"
    if [ "$expected" != "$actual" ]; then
        fail_msg "$msg (expected=[$expected], actual=[$actual])"
    fi
}

assert_ne() {
    local unexpected="$1"
    local actual="$2"
    local msg="${3:-assert_ne failed}"
    if [ "$unexpected" = "$actual" ]; then
        fail_msg "$msg (unexpected=[$unexpected])"
    fi
}

assert_exit() {
    local expected="$1"
    local msg="${2:-unexpected exit code}"
    if [ "$LAST_EXIT" -ne "$expected" ]; then
        fail_msg "$msg (expected exit=$expected, actual=$LAST_EXIT; output=$(tr '\n' ' ' < "$LAST_OUTPUT" | cut -c1-240))"
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-substring not found}"
    case "$haystack" in
        *"$needle"*) ;;
        *) fail_msg "$msg (needle=[$needle] not in haystack)" ;;
    esac
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-unexpected substring found}"
    case "$haystack" in
        *"$needle"*) fail_msg "$msg (unexpected needle=[$needle] found)" ;;
        *) ;;
    esac
}

assert_file_contains() {
    local file="$1"
    local needle="$2"
    local msg="${3:-pattern not found in $file}"
    if [ ! -f "$file" ]; then
        fail_msg "$msg (file missing: $file)"
        return
    fi
    if ! /usr/bin/grep -Fq -- "$needle" "$file"; then
        fail_msg "$msg (missing [$needle] in $file)"
    fi
}

assert_file_not_contains() {
    local file="$1"
    local needle="$2"
    local msg="${3:-unexpected pattern found in $file}"
    if [ ! -f "$file" ]; then
        return
    fi
    if /usr/bin/grep -Fq -- "$needle" "$file"; then
        fail_msg "$msg (unexpected [$needle] found in $file)"
    fi
}

assert_exists() {
    local path="$1"
    local msg="${2:-expected path to exist: $path}"
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        fail_msg "$msg"
    fi
}

assert_not_exists() {
    local path="$1"
    local msg="${2:-expected path not to exist: $path}"
    if [ -e "$path" ] || [ -L "$path" ]; then
        fail_msg "$msg"
    fi
}

assert_dir_exists() {
    local path="$1"
    local msg="${2:-expected directory to exist: $path}"
    if [ ! -d "$path" ]; then
        fail_msg "$msg"
    fi
}

assert_file_exists() {
    local path="$1"
    local msg="${2:-expected file to exist: $path}"
    if [ ! -f "$path" ]; then
        fail_msg "$msg"
    fi
}

assert_call_order() {
    local file="$1"
    local first="$2"
    local second="$3"
    local msg="${4:-call order violated: [$first] before [$second]}"
    local l1 l2
    l1="$(/usr/bin/grep -Fn -- "$first" "$file" 2>/dev/null | /usr/bin/head -n 1 | /usr/bin/cut -d: -f1)"
    l2="$(/usr/bin/grep -Fn -- "$second" "$file" 2>/dev/null | /usr/bin/head -n 1 | /usr/bin/cut -d: -f1)"
    if [ -z "$l1" ] || [ -z "$l2" ]; then
        fail_msg "$msg (missing line: first=[$l1] second=[$l2])"
        return
    fi
    if [ "$l1" -ge "$l2" ]; then
        fail_msg "$msg (first at line $l1, second at line $l2)"
    fi
}

run_test() {
    local fn="$1"
    local name="${2:-$1}"
    TESTS_RUN=$((TESTS_RUN + 1))
    CURRENT_TEST="$name"
    CURRENT_TEST_FAILED=0

    setup_sandbox
    "$fn"
    teardown_sandbox

    if [ "$CURRENT_TEST_FAILED" -eq 0 ]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf '  [PASS] %s\n' "$name"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

print_summary() {
    local suite="$1"
    printf '\n[%s] %d passed, %d failed (total %d)\n' \
        "$suite" "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_RUN"
    [ "$TESTS_FAILED" -eq 0 ]
}
