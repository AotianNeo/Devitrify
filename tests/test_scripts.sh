#!/bin/bash
# Hermetic regression tests for assets/devitrify-agent, assets/devitrify-refresh,
# static checks, and Makefile targets (GNU bash 3.2 compatible, zero live-host mutation).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/test_helpers.sh
. "$SCRIPT_DIR/test_helpers.sh"

AGENT="$REPO_ROOT/assets/devitrify-agent"
REFRESH="$REPO_ROOT/assets/devitrify-refresh"
AGENT_PLIST_ASSET="$REPO_ROOT/assets/com.devitrify.agent.plist"
ENTS_ASSET="$REPO_ROOT/assets/debugger.entitlements"

# Helper: configure standard stubs for agent/refresh tests while keeping real cp/mv/plutil/grep/cut/env.
setup_agent_stubs() {
    local macos_ver="${1:-27.2}"
    local safeboot="${2:-0}"

    make_recording_stub sysctl 0 "$safeboot"
    make_recording_stub launchctl 0 ""
    make_recording_stub pgrep 0 "100"
    make_recording_stub sleep 0 ""
    make_recording_stub xattr 0 ""
    make_recording_stub defaults 1 ""
    make_recording_stub sw_vers 0 "$macos_ver"
    make_recording_stub logger 0 ""

    mkdir -p "$SANDBOX_INSTALL_DIR"
    : > "$SANDBOX_INSTALL_DIR/libDevitrify.dylib"
}

setup_fake_reload_bin() {
    local code="${1:-0}"
    mkdir -p "$SANDBOX_INSTALL_DIR"
    cat > "$SANDBOX_INSTALL_DIR/devitrify-reload" <<EOF
#!/bin/sh
printf "devitrify-reload" >> "\$SANDBOX_CALLS_LOG"
for a in "\$@"; do printf " %s" "\$a" >> "\$SANDBOX_CALLS_LOG"; done
if [ -n "\${DYLD_INSERT_LIBRARIES:-}" ]; then
    printf " [DYLD=%s]" "\$DYLD_INSERT_LIBRARIES" >> "\$SANDBOX_CALLS_LOG"
fi
printf "\\n" >> "\$SANDBOX_CALLS_LOG"
exit $code
EOF
    chmod +x "$SANDBOX_INSTALL_DIR/devitrify-reload"
}

setup_fake_menubar_bin() {
    local code="${1:-0}"
    mkdir -p "$SANDBOX_INSTALL_DIR"
    cat > "$SANDBOX_INSTALL_DIR/devitrify-menubar" <<EOF
#!/bin/sh
printf "devitrify-menubar" >> "\$SANDBOX_CALLS_LOG"
if [ -n "\${DYLD_INSERT_LIBRARIES:-}" ]; then
    printf " [DYLD=%s]" "\$DYLD_INSERT_LIBRARIES" >> "\$SANDBOX_CALLS_LOG"
fi
printf "\\n" >> "\$SANDBOX_CALLS_LOG"
exit $code
EOF
    chmod +x "$SANDBOX_INSTALL_DIR/devitrify-menubar"
}

write_fake_launchpad_bundle() {
    local dst="$1"
    local bid="$2"
    local marker="$3"
    mkdir -p "$dst/Contents"
    cat > "$dst/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>${bid}</string>
</dict>
</plist>
EOF
    printf '%s\n' "$marker" > "$dst/Contents/marker"
}

plist_extract_raw() {
    local plist="$1"
    local keypath="$2"
    /usr/bin/plutil -extract "$keypath" raw -o - "$plist" 2>/dev/null
}

# --- 1. Static checks (syntax, shellcheck including devitrify, plutil, schema) ---

test_static_shell_syntax_all_scripts() {
    local f
    for f in \
        "$REPO_ROOT/devitrify" \
        "$AGENT" \
        "$REFRESH" \
        "$REPO_ROOT/tests/test_helpers.sh" \
        "$REPO_ROOT/tests/test_cli.sh" \
        "$REPO_ROOT/tests/test_scripts.sh" \
        "$REPO_ROOT/tests/run_tests.sh"; do
        if ! /bin/bash -n "$f" >/dev/null 2>&1; then
            fail_msg "bash -n failed for $f"
        fi
    done
    for f in "$REPO_ROOT/devitrify" "$AGENT" "$REFRESH"; do
        if ! /bin/sh -n "$f" >/dev/null 2>&1; then
            fail_msg "sh -n failed for $f"
        fi
    done
}

test_static_shellcheck_zero_warnings_all_scripts() {
    if ! command -v shellcheck >/dev/null 2>&1; then
        printf '    [INFO] shellcheck not installed; skipping\n'
        return 0
    fi
    local f out
    for f in \
        "$REPO_ROOT/devitrify" \
        "$AGENT" \
        "$REFRESH" \
        "$REPO_ROOT/tests/test_helpers.sh" \
        "$REPO_ROOT/tests/test_cli.sh" \
        "$REPO_ROOT/tests/test_scripts.sh" \
        "$REPO_ROOT/tests/run_tests.sh"; do
        if ! out="$(env -u DYLD_INSERT_LIBRARIES shellcheck -x -S warning "$f" 2>&1)"; then
            fail_msg "shellcheck -S warning failed on $f: $out"
        fi
    done
}

test_static_plists_and_entitlements() {
    if ! /usr/bin/plutil -lint "$AGENT_PLIST_ASSET" >/dev/null 2>&1; then
        fail_msg "com.devitrify.agent.plist failed plutil -lint"
    fi
    if ! /usr/bin/plutil -lint "$ENTS_ASSET" >/dev/null 2>&1; then
        fail_msg "debugger.entitlements failed plutil -lint"
    fi

    assert_eq "com.devitrify.agent" "$(plist_extract_raw "$AGENT_PLIST_ASSET" "Label")"
    assert_eq "/Users/Shared/.devitrify/devitrify-agent" \
        "$(plist_extract_raw "$AGENT_PLIST_ASSET" "ProgramArguments.0")"
    assert_eq "Aqua" "$(plist_extract_raw "$AGENT_PLIST_ASSET" "LimitLoadToSessionType")"
    assert_eq "true" "$(plist_extract_raw "$AGENT_PLIST_ASSET" "RunAtLoad")"
    if /usr/bin/plutil -extract KeepAlive raw -o - "$AGENT_PLIST_ASSET" >/dev/null 2>&1; then
        fail_msg "com.devitrify.agent.plist must not define KeepAlive"
    fi

    assert_eq "true" "$(plist_extract_raw "$ENTS_ASSET" "task_for_pid-allow")"
    assert_eq "true" "$(plist_extract_raw "$ENTS_ASSET" 'com\.apple\.security\.cs\.debugger')"
    if /usr/bin/plutil -extract 'com\.apple\.security\.get-task-allow' raw -o - "$ENTS_ASSET" >/dev/null 2>&1; then
        fail_msg "debugger.entitlements must NOT include com.apple.security.get-task-allow"
    fi
}

# --- 2. assets/devitrify-agent regression tests ---

test_agent_safe_mode_disables_and_exits() {
    setup_agent_stubs "27.2" "1"
    setup_fake_reload_bin
    setup_fake_menubar_bin
    setup_default_dock_plist

    run_in_sandbox "$AGENT"
    assert_exit 0 "agent in Safe Mode must exit 0"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unsetenv DYLD_INSERT_LIBRARIES"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl setenv"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "devitrify-menubar"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "devitrify-reload"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl load"
}

test_agent_missing_libdevitrify_refuses_setenv() {
    setup_agent_stubs "27.2" "0"
    rm -f "$SANDBOX_INSTALL_DIR/libDevitrify.dylib"

    run_in_sandbox "$AGENT"
    assert_exit 1 "missing libDevitrify.dylib must abort with exit 1"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl setenv"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unsetenv DYLD_INSERT_LIBRARIES"
    assert_file_contains "$SANDBOX_CALLS_LOG" "logger -t devitrify-agent"
    assert_not_exists "$SANDBOX_AGENT_LOCK_DIR" "trap must clean lock on exit"
}

test_agent_symlink_libdevitrify_refuses_setenv() {
    setup_agent_stubs "27.2" "0"
    rm -f "$SANDBOX_INSTALL_DIR/libDevitrify.dylib"
    : > "$SANDBOX/other.dylib"
    ln -s "$SANDBOX/other.dylib" "$SANDBOX_INSTALL_DIR/libDevitrify.dylib"

    run_in_sandbox "$AGENT"
    assert_exit 1 "symlink libDevitrify.dylib must be rejected"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl setenv"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unsetenv DYLD_INSERT_LIBRARIES"
}

test_agent_lock_prevents_concurrent_run_and_recovers_stale() {
    setup_agent_stubs "27.2" "0"
    mkdir -p "$SANDBOX_AGENT_LOCK_DIR"
    printf '%s\n' "$$" > "$SANDBOX_AGENT_LOCK_DIR/pid"

    run_in_sandbox "$AGENT"
    assert_exit 0 "active lock must make concurrent agent exit cleanly"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl setenv"
    assert_dir_exists "$SANDBOX_AGENT_LOCK_DIR" "active lock must not be removed by second instance"

    # Now simulate stale lock from a dead PID
    printf '999999\n' > "$SANDBOX_AGENT_LOCK_DIR/pid"
    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox "$AGENT"
    assert_exit 0 "stale lock must be recovered"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl setenv DYLD_INSERT_LIBRARIES"
    assert_file_exists "$SANDBOX_AGENT_DONE_MARKER"
    assert_not_exists "$SANDBOX_AGENT_LOCK_DIR"
}

test_agent_sets_dyld_and_runs_reload_login_without_dyld_leak() {
    setup_agent_stubs "27.2" "0"
    setup_fake_reload_bin
    setup_fake_menubar_bin

    # Invoke agent with an inherited DYLD_INSERT_LIBRARIES to verify helpers strip it
    local rc=0
    HOME="$SANDBOX_HOME" \
    PATH="$SANDBOX_STUB_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
    DYLD_INSERT_LIBRARIES="/usr/lib/libSystem.B.dylib" \
    DEVITRIFY_INSTALL_DIR="$SANDBOX_INSTALL_DIR" \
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
    SANDBOX_CALLS_LOG="$SANDBOX_CALLS_LOG" \
    SANDBOX_STATE_DIR="$SANDBOX_STATE_DIR" \
    /bin/sh "$AGENT" >/dev/null 2>&1 || rc=$?
    assert_eq "0" "$rc" "agent should succeed"
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-reload --login"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "[DYLD="
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl setenv DYLD_INSERT_LIBRARIES" \
        "devitrify-reload --login"
}

test_agent_menubar_stable_windowserver_runs_once() {
    setup_agent_stubs "27.2" "0"
    setup_fake_menubar_bin 0

    run_in_sandbox "$AGENT"
    assert_exit 0
    local count
    count="$(/usr/bin/grep -c '^devitrify-menubar$' "$SANDBOX_CALLS_LOG")"
    assert_eq "1" "$count" "stable WindowServer PID should invoke devitrify-menubar once"
    assert_file_contains "$SANDBOX_CALLS_LOG" "sleep 0.5"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sleep 1.5"
}

test_agent_menubar_restarted_windowserver_retries_once() {
    setup_agent_stubs "27.2" "0"
    setup_fake_menubar_bin 0
    write_stub pgrep <<'EOF'
printf "pgrep" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
c=0
if [ -f "$SANDBOX_STATE_DIR/ws_calls" ]; then
    c="$(cat "$SANDBOX_STATE_DIR/ws_calls")"
fi
c=$((c + 1))
printf '%s\n' "$c" > "$SANDBOX_STATE_DIR/ws_calls"
if [ "$c" -eq 1 ]; then
    printf '100\n'
else
    printf '205\n'
fi
exit 0
EOF

    run_in_sandbox "$AGENT"
    assert_exit 0
    local count
    count="$(/usr/bin/grep -c '^devitrify-menubar$' "$SANDBOX_CALLS_LOG")"
    assert_eq "2" "$count" "changed WindowServer PID should retry devitrify-menubar once"
    assert_file_contains "$SANDBOX_CALLS_LOG" "sleep 0.5"
    assert_file_contains "$SANDBOX_CALLS_LOG" "sleep 1.5"
    assert_not_exists "$SANDBOX_USER_CACHE_DIR/menubar-crash-count" "successful retry clears crash count"
}

test_agent_menubar_nonzero_exit_trips_circuit_breaker() {
    setup_agent_stubs "27.2" "0"
    setup_fake_menubar_bin 1

    # 1st failure: no blind retry, crash_count becomes 1
    run_in_sandbox "$AGENT"
    assert_exit 0
    assert_eq "1" "$(/usr/bin/grep -c '^devitrify-menubar$' "$SANDBOX_CALLS_LOG")"
    assert_eq "1" "$(cat "$SANDBOX_USER_CACHE_DIR/menubar-crash-count")"

    # 2nd failure: crash_count becomes 2
    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox "$AGENT"
    assert_exit 0
    assert_eq "1" "$(/usr/bin/grep -c '^devitrify-menubar$' "$SANDBOX_CALLS_LOG")"
    assert_eq "2" "$(cat "$SANDBOX_USER_CACHE_DIR/menubar-crash-count")"

    # 3rd run: circuit breaker is open -> devitrify-menubar skipped completely!
    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox "$AGENT"
    assert_exit 0
    local invoked
    invoked="$(/usr/bin/grep -c '^devitrify-menubar' "$SANDBOX_CALLS_LOG" || true)"
    assert_eq "0" "$invoked" "circuit breaker open must not invoke devitrify-menubar"
    assert_file_contains "$SANDBOX_CALLS_LOG" "circuit breaker open"
}

test_agent_launchpad_atomic_self_heal_and_failure_cleanup() {
    setup_agent_stubs "27.2" "0"
    mkdir -p "$SANDBOX_INSTALL_DIR/Launchpad.app/Contents"
    printf 'backup-payload\n' > "$SANDBOX_INSTALL_DIR/Launchpad.app/Contents/marker"

    run_in_sandbox "$AGENT"
    assert_exit 0
    assert_file_exists "$SANDBOX_APPS_DIR/Launchpad.app/Contents/marker"
    assert_file_contains "$SANDBOX_APPS_DIR/Launchpad.app/Contents/marker" "backup-payload"
    # xattr runs on staged temp bundle before atomic mv
    assert_file_contains "$SANDBOX_CALLS_LOG" "xattr -cr $SANDBOX_APPS_DIR/.Launchpad.app.tmp."

    # Verify failed cp leaves no leftover .Launchpad.app.tmp.*
    rm -rf "$SANDBOX_APPS_DIR/Launchpad.app"
    make_recording_stub cp 1 ""
    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox "$AGENT"
    assert_exit 0
    assert_not_exists "$SANDBOX_APPS_DIR/Launchpad.app"
    local leftovers
    leftovers="$(find "$SANDBOX_APPS_DIR" -maxdepth 1 -name '.Launchpad.app.tmp.*' | wc -l | tr -d ' ')"
    assert_eq "0" "$leftovers" "failed Launchpad self-heal must clean up temp dir"
    assert_file_contains "$SANDBOX_CALLS_LOG" "Failed to copy Launchpad.app"
}

test_agent_launchpad_not_overwritten_when_standalone_present() {
    setup_agent_stubs "27.2" "0"
    write_fake_launchpad_bundle "$SANDBOX_INSTALL_DIR/Launchpad.app" "com.mac.launchpad" "backup"
    write_fake_launchpad_bundle "$SANDBOX_APPS_DIR/Launchpad.app" "com.mac.launchpad" "user-updated"

    run_in_sandbox "$AGENT"
    assert_exit 0
    assert_file_contains "$SANDBOX_APPS_DIR/Launchpad.app/Contents/marker" "user-updated"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "xattr"
}

test_agent_launchpad_upgrades_legacy_stub() {
    setup_agent_stubs "27.2" "0"
    write_fake_launchpad_bundle "$SANDBOX_INSTALL_DIR/Launchpad.app" "com.mac.launchpad" "standalone-1.0"
    write_fake_launchpad_bundle "$SANDBOX_APPS_DIR/Launchpad.app" "com.apple.launchpad.launcher" "legacy-stub"

    run_in_sandbox "$AGENT"
    assert_exit 0
    assert_file_contains "$SANDBOX_APPS_DIR/Launchpad.app/Contents/marker" "standalone-1.0"
    assert_eq "com.mac.launchpad" \
        "$(plist_extract_raw "$SANDBOX_APPS_DIR/Launchpad.app/Contents/Info.plist" "CFBundleIdentifier")"
    assert_file_contains "$SANDBOX_CALLS_LOG" "xattr -cr $SANDBOX_APPS_DIR/.Launchpad.app.tmp."
}

test_agent_retires_legacy_dock_plists_and_restores_stock_dock() {
    setup_agent_stubs "27.2" "0"
    setup_default_dock_plist
    mkdir -p "$SANDBOX_USER_CACHE_DIR" "$SANDBOX_LEGACY_DIR"
    : > "$SANDBOX_USER_DOCK_PLIST"
    : > "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    : > "$SANDBOX_LEGACY_DIR/com.apple.Dock.plist"

    run_in_sandbox "$AGENT"
    assert_exit 0

    assert_not_exists "$SANDBOX_USER_DOCK_PLIST"
    assert_not_exists "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_not_exists "$SANDBOX_LEGACY_DIR/com.apple.Dock.plist"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_USER_DOCK_PLIST"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_LEGACY_DIR/com.apple.Dock.plist"
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl unload $SANDBOX_USER_DOCK_PLIST" \
        "launchctl load $SANDBOX_SYS_LA_DIR/com.apple.Dock.plist"
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl load $SANDBOX_SYS_LA_DIR/com.apple.Dock.plist" \
        "launchctl start com.apple.Dock.agent"
}

test_agent_skips_dock_restore_when_no_legacy_plist() {
    setup_agent_stubs "27.2" "0"
    setup_default_dock_plist

    run_in_sandbox "$AGENT"
    assert_exit 0
    assert_not_exists "$SANDBOX_USER_DOCK_PLIST"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl load"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl start com.apple.Dock.agent"
}

# --- 3. assets/devitrify-refresh regression tests ---

test_refresh_safe_mode() {
    make_recording_stub sysctl 0 "1"
    make_recording_stub launchctl 0 ""
    setup_fake_reload_bin 0

    run_in_sandbox "$REFRESH" --disable
    assert_exit 0 "refresh in Safe Mode must exit 0"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unsetenv DYLD_INSERT_LIBRARIES"
    assert_file_contains "$LAST_OUTPUT" "Safe Mode"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "devitrify-reload"
}

test_refresh_no_args_and_strips_dyld() {
    make_recording_stub sysctl 0 "0"
    make_recording_stub launchctl 0 ""
    setup_fake_reload_bin 0

    local rc=0
    HOME="$SANDBOX_HOME" \
    PATH="$SANDBOX_STUB_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
    DYLD_INSERT_LIBRARIES="/usr/lib/libSystem.B.dylib" \
    DEVITRIFY_INSTALL_DIR="$SANDBOX_INSTALL_DIR" \
    DEVITRIFY_TOOL_DIR="$SANDBOX_STUB_BIN" \
    SANDBOX_CALLS_LOG="$SANDBOX_CALLS_LOG" \
    /bin/sh "$REFRESH" >/dev/null 2>&1 || rc=$?
    assert_eq "0" "$rc" "refresh with 0 args under set -u must succeed"
    assert_eq "devitrify-reload" "$(/usr/bin/grep '^devitrify-reload' "$SANDBOX_CALLS_LOG")"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "[DYLD="
}

test_refresh_status_aliases_and_extra_args_forwarded() {
    local flag
    for flag in -n --status status; do
        : > "$SANDBOX_CALLS_LOG"
        make_recording_stub sysctl 0 "0"
        make_recording_stub launchctl 0 ""
        setup_fake_reload_bin 0

        run_in_sandbox "$REFRESH" "$flag"
        assert_exit 0 "refresh $flag should succeed"
        assert_eq "devitrify-reload --status" "$(/usr/bin/grep '^devitrify-reload' "$SANDBOX_CALLS_LOG")"
    done

    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox "$REFRESH" --status --extra-arg
    assert_exit 0
    assert_eq "devitrify-reload --status --extra-arg" \
        "$(/usr/bin/grep '^devitrify-reload' "$SANDBOX_CALLS_LOG")" \
        "status branch must forward remaining arguments"
}

test_refresh_passthrough_and_exit_code_propagation() {
    make_recording_stub sysctl 0 "0"
    make_recording_stub launchctl 0 ""
    setup_fake_reload_bin 0

    run_in_sandbox "$REFRESH" --disable --custom
    assert_exit 0
    assert_eq "devitrify-reload --disable --custom" "$(/usr/bin/grep '^devitrify-reload' "$SANDBOX_CALLS_LOG")"

    setup_fake_reload_bin 42
    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox "$REFRESH" --enable
    assert_exit 42 "refresh must propagate non-zero exit code from devitrify-reload"
    assert_eq "devitrify-reload --enable" "$(/usr/bin/grep '^devitrify-reload' "$SANDBOX_CALLS_LOG")"
}

test_refresh_missing_reload_binary_friendly_error() {
    make_recording_stub sysctl 0 "0"
    make_recording_stub launchctl 0 ""
    mkdir -p "$SANDBOX_INSTALL_DIR"

    run_in_sandbox "$REFRESH" --status
    assert_exit 1 "missing devitrify-reload must exit 1"
    assert_file_contains "$LAST_OUTPUT" "not found or not executable"
}

# --- 4. Makefile target hygiene regressions (hermetic, zero build/ mutation) ---

test_makefile_disable_enable_status_no_rebuild_and_clean_unique_trash() {
    setup_fake_reload_bin 0
    local fake_build="$SANDBOX/fake-build"
    mkdir -p "$fake_build"
    : > "$fake_build/dummy"

    # disable/enable/status must run without rebuilding or touching build/
    run_in_sandbox /usr/bin/make -C "$REPO_ROOT" INSTALL_DIR="$SANDBOX_INSTALL_DIR" BUILD_DIR="$fake_build" disable
    assert_exit 0 "make disable must succeed without rebuilding"
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-reload --disable"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "[DYLD="

    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox /usr/bin/make -C "$REPO_ROOT" INSTALL_DIR="$SANDBOX_INSTALL_DIR" BUILD_DIR="$fake_build" enable
    assert_exit 0 "make enable must succeed without rebuilding"
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-reload --enable"

    : > "$SANDBOX_CALLS_LOG"
    run_in_sandbox /usr/bin/make -C "$REPO_ROOT" INSTALL_DIR="$SANDBOX_INSTALL_DIR" BUILD_DIR="$fake_build" status
    assert_exit 0 "make status must succeed"
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-reload --status"

    # clean must move fake_build to unique Trash entry twice without collision
    run_in_sandbox /usr/bin/make -C "$REPO_ROOT" BUILD_DIR="$fake_build" clean
    assert_exit 0 "1st make clean must succeed"
    assert_not_exists "$fake_build"

    mkdir -p "$fake_build"
    : > "$fake_build/dummy2"
    run_in_sandbox /usr/bin/make -C "$REPO_ROOT" BUILD_DIR="$fake_build" clean
    assert_exit 0 "2nd make clean within same second must succeed without collision"
    assert_not_exists "$fake_build"
    local trash_builds
    trash_builds="$(find "$SANDBOX_HOME/.Trash" -maxdepth 1 -name 'fake-build.*' | wc -l | tr -d ' ')"
    assert_eq "2" "$trash_builds" "two cleans should create two distinct Trash entries"

    # disable with missing reload binary must fail cleanly
    rm -f "$SANDBOX_INSTALL_DIR/devitrify-reload"
    run_in_sandbox /usr/bin/make -C "$REPO_ROOT" INSTALL_DIR="$SANDBOX_INSTALL_DIR" disable
    assert_ne "0" "$LAST_EXIT" "make disable without installed reload binary must fail"
}

test_makefile_install_launchpad_preserves_signature_and_retires_legacy() {
    local fake_build="$SANDBOX/mk-build"
    mkdir -p "$SANDBOX_INSTALL_DIR/Dock.app/Contents/MacOS" \
             "$SANDBOX_INSTALL_DIR/Frameworks/DynamicDesktop.framework"
    : > "$SANDBOX_INSTALL_DIR/Dock.app/Contents/MacOS/Dock"
    : > "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"

    run_in_sandbox /usr/bin/make -C "$REPO_ROOT" \
        ARCHS="-arch arm64" LOADER_ARCHS="-arch arm64" \
        BUILD_DIR="$fake_build" \
        INSTALL_DIR="$SANDBOX_INSTALL_DIR" \
        APPLICATIONS_DIR="$SANDBOX_APPS_DIR" \
        install-launchpad
    assert_exit 0 "make install-launchpad in sandbox must succeed"

    assert_file_exists "$SANDBOX_APPS_DIR/Launchpad.app/Contents/Info.plist"
    assert_file_exists "$SANDBOX_INSTALL_DIR/Launchpad.app/Contents/Info.plist"
    assert_eq "com.mac.launchpad" \
        "$(plist_extract_raw "$SANDBOX_APPS_DIR/Launchpad.app/Contents/Info.plist" "CFBundleIdentifier")"
    if ! env -u DYLD_INSERT_LIBRARIES /usr/bin/codesign --verify --deep --strict "$SANDBOX_APPS_DIR/Launchpad.app" >/dev/null 2>&1; then
        fail_msg "installed Launchpad.app code signature was not preserved"
    fi
    if ! env -u DYLD_INSERT_LIBRARIES /usr/bin/codesign --verify --deep --strict "$SANDBOX_INSTALL_DIR/Launchpad.app" >/dev/null 2>&1; then
        fail_msg "backup Launchpad.app code signature was not preserved"
    fi
    assert_not_exists "$SANDBOX_INSTALL_DIR/Dock.app"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Frameworks"
    assert_not_exists "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
}

printf '=== Running Script, Static & Makefile Tests (tests/test_scripts.sh) ===\n'
run_test test_static_shell_syntax_all_scripts
run_test test_static_shellcheck_zero_warnings_all_scripts
run_test test_static_plists_and_entitlements
run_test test_agent_safe_mode_disables_and_exits
run_test test_agent_missing_libdevitrify_refuses_setenv
run_test test_agent_symlink_libdevitrify_refuses_setenv
run_test test_agent_lock_prevents_concurrent_run_and_recovers_stale
run_test test_agent_sets_dyld_and_runs_reload_login_without_dyld_leak
run_test test_agent_menubar_stable_windowserver_runs_once
run_test test_agent_menubar_restarted_windowserver_retries_once
run_test test_agent_menubar_nonzero_exit_trips_circuit_breaker
run_test test_agent_launchpad_atomic_self_heal_and_failure_cleanup
run_test test_agent_launchpad_not_overwritten_when_standalone_present
run_test test_agent_launchpad_upgrades_legacy_stub
run_test test_agent_retires_legacy_dock_plists_and_restores_stock_dock
run_test test_agent_skips_dock_restore_when_no_legacy_plist
run_test test_refresh_safe_mode
run_test test_refresh_no_args_and_strips_dyld
run_test test_refresh_status_aliases_and_extra_args_forwarded
run_test test_refresh_passthrough_and_exit_code_propagation
run_test test_refresh_missing_reload_binary_friendly_error
run_test test_makefile_disable_enable_status_no_rebuild_and_clean_unique_trash
run_test test_makefile_install_launchpad_preserves_signature_and_retires_legacy

print_summary "test_scripts.sh"
