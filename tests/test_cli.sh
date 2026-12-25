#!/bin/bash
# Hermetic CLI regression tests for ./devitrify (GNU bash 3.2 compatible, zero live-host mutation).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/test_helpers.sh
. "$SCRIPT_DIR/test_helpers.sh"

CLI="$REPO_ROOT/devitrify"

# Helper: configure standard healthy stubs (Apple Silicon, macOS 27.2, normal boot,
# SIP disabled, all AMFI boot-args present, clang/make available, fast sleep).
setup_healthy_cli_stubs() {
    local macos_ver="${1-27.2}"
    local safeboot="${2-0}"

    make_recording_stub uname 0 "arm64"
    make_recording_stub sw_vers 0 "$macos_ver"
    make_recording_stub sysctl 0 "$safeboot"
    make_recording_stub csrutil 0 "System Integrity Protection status: disabled."
    make_recording_stub nvram 0 "boot-args	amfi_get_out_of_my_way=0x1 ipc_control_port_options=0 -arm64e_preview_abi"
    make_recording_stub xcrun 0 "/usr/bin/tool"
    make_recording_stub xattr 0 ""
    make_recording_stub defaults 1 ""
    make_recording_stub sleep 0 ""
    make_recording_stub pgrep 1 ""
    make_recording_stub killall 0 ""
    make_recording_stub open 0 ""

    write_stub launchctl <<'EOF'
printf "launchctl" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
if [ "${1:-}" = "getenv" ] && [ "${2:-}" = "DYLD_INSERT_LIBRARIES" ]; then
    if [ -f "$SANDBOX_STATE_DIR/dyld_env" ]; then
        cat "$SANDBOX_STATE_DIR/dyld_env"
    fi
    exit 0
fi
if [ "${1:-}" = "unsetenv" ] && [ "${2:-}" = "DYLD_INSERT_LIBRARIES" ]; then
    rm -f "$SANDBOX_STATE_DIR/dyld_env"
    exit 0
fi
if [ "${1:-}" = "load" ] && [ -n "${2:-}" ]; then
    case "$2" in
        *com.devitrify.agent.plist)
            printf '%s/libDevitrify.dylib\n' "$DEVITRIFY_INSTALL_DIR" > "$SANDBOX_STATE_DIR/dyld_env"
            mkdir -p "$(dirname "$DEVITRIFY_AGENT_DONE_MARKER")"
            printf 'done\n' > "$DEVITRIFY_AGENT_DONE_MARKER"
            ;;
    esac
fi
exit 0
EOF

    write_stub make <<'EOF'
printf "make" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
if [ "${1:-}" = "install-launchpad" ]; then
    mkdir -p "$DEVITRIFY_INSTALL_DIR" "$DEVITRIFY_APPLICATIONS_DIR/Launchpad.app/Contents"
    : > "$DEVITRIFY_INSTALL_DIR/libDevitrify.dylib"
    : > "$DEVITRIFY_INSTALL_DIR/DevitrifyCore.dylib"
    : > "$DEVITRIFY_APPLICATIONS_DIR/Launchpad.app/Contents/Info.plist"
    cat > "$DEVITRIFY_INSTALL_DIR/devitrify-refresh" <<'RSH'
#!/bin/sh
printf "devitrify-refresh" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
exit 0
RSH
    chmod +x "$DEVITRIFY_INSTALL_DIR/devitrify-refresh"
fi
exit 0
EOF

    write_stub sudo <<'EOF'
printf "sudo" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
# Simulate `sudo rm -f <sandbox_path>` cleanly inside sandbox
if [ "${1:-}" = "rm" ] && [ "${2:-}" = "-f" ] && [ -n "${3:-}" ]; then
    case "$3" in
        "$DEVITRIFY_INSTALL_DIR"/*)
            rm -f "$3"
            ;;
    esac
fi
exit 0
EOF
}

# Helper: populate a fake existing installation in the sandbox for uninstall tests.
setup_installed_sandbox() {
    mkdir -p \
        "$SANDBOX_INSTALL_DIR/Dock.app/Contents/MacOS" \
        "$SANDBOX_INSTALL_DIR/Frameworks/DynamicDesktop.framework" \
        "$SANDBOX_INSTALL_DIR/Launchpad.app/Contents/MacOS" \
        "$SANDBOX_APPS_DIR/Launchpad.app/Contents/MacOS" \
        "$SANDBOX_USER_CACHE_DIR"
    : > "$SANDBOX_INSTALL_DIR/DevitrifyCore.dylib"
    : > "$SANDBOX_INSTALL_DIR/libDevitrify.dylib"
    : > "$SANDBOX_INSTALL_DIR/devitrify-agent"
    : > "$SANDBOX_INSTALL_DIR/devitrify-refresh"
    : > "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    : > "$SANDBOX_INSTALL_DIR/Dock.app/Contents/MacOS/Dock"
    : > "$SANDBOX_INSTALL_DIR/Launchpad.app/Contents/MacOS/Launchpad"
    : > "$SANDBOX_APPS_DIR/Launchpad.app/Contents/MacOS/Launchpad"
    : > "$SANDBOX_HOME/Library/LaunchAgents/com.launchpad.agent.plist"
    : > "$SANDBOX_USER_DOCK_PLIST"
    printf '%s/libDevitrify.dylib\n' "$SANDBOX_INSTALL_DIR" > "$SANDBOX_STATE_DIR/dyld_env"

    cat > "$SANDBOX_INSTALL_DIR/devitrify-reload" <<'EOF'
#!/bin/sh
printf "devitrify-reload" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
exit 0
EOF
    chmod +x "$SANDBOX_INSTALL_DIR/devitrify-reload"

    cat > "$SANDBOX_INSTALL_DIR/devitrify-menubar" <<'EOF'
#!/bin/sh
printf "devitrify-menubar" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
exit 0
EOF
    chmod +x "$SANDBOX_INSTALL_DIR/devitrify-menubar"
}

# --- 1. Architecture & macOS version gating ---

test_arch_intel_rejected() {
    setup_healthy_cli_stubs "27.2"
    make_recording_stub uname 0 "x86_64"
    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "Intel (x86_64) Mac must be rejected"
    assert_file_contains "$LAST_OUTPUT" "Apple Silicon"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sw_vers"
}

test_macos_version_too_old() {
    setup_healthy_cli_stubs "25.9"
    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "macOS 25 should be rejected"
    assert_file_contains "$LAST_OUTPUT" "only supports macOS 26 and macOS 27"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "csrutil"
}

test_macos_version_too_new() {
    setup_healthy_cli_stubs "28.0"
    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "macOS 28 should be rejected"
    assert_file_contains "$LAST_OUTPUT" "only supports macOS 26 and macOS 27"
}

test_macos_version_26_supported() {
    setup_healthy_cli_stubs "26.4" "1"
    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "macOS 26 should pass version check and hit Safe Mode check"
    assert_file_contains "$LAST_OUTPUT" "Safe Mode"
}

test_macos_version_empty_and_non_numeric_rejected() {
    setup_healthy_cli_stubs "" "1"
    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "empty macOS version must be rejected"
    assert_file_contains "$LAST_OUTPUT" "only supports macOS 26 and macOS 27"

    setup_healthy_cli_stubs "beta.1" "1"
    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "non-numeric macOS version must be rejected"
    assert_file_contains "$LAST_OUTPUT" "only supports macOS 26 and macOS 27"
}

# --- 2. Safe Mode check ---

test_safe_mode_exits_zero() {
    setup_healthy_cli_stubs "27.2" "1"
    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "Safe Mode should exit 0"
    assert_file_contains "$LAST_OUTPUT" "Safe Mode. Devitrify is disabled."
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "make"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl"
}

# --- 3. Uninstall & reinstall flows ---

test_uninstall_default_yes_strict_regressions() {
    setup_healthy_cli_stubs "27.2" "0"
    setup_installed_sandbox

    run_in_sandbox "$CLI" <<'EOF'

EOF
    assert_exit 0 "default Enter at uninstall prompt should uninstall and exit 0"
    assert_file_contains "$LAST_OUTPUT" "Devitrify + Launchpad have been uninstalled."
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-reload --disable"
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-menubar --restore"
    assert_file_contains "$SANDBOX_CALLS_LOG" "killall -TERM Launchpad"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_HOME/Library/LaunchAgents/com.devitrify.agent.plist"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_HOME/Library/LaunchAgents/com.launchpad.agent.plist"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_USER_DOCK_PLIST"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_LEGACY_DIR/com.apple.Dock.plist"

    # Regression: unsetenv DYLD_INSERT_LIBRARIES must happen BEFORE restarting system Dock and Siri AI
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl unsetenv DYLD_INSERT_LIBRARIES" \
        "launchctl load $SANDBOX_SYS_LA_DIR/com.apple.Dock.plist" \
        "unsetenv DYLD_INSERT_LIBRARIES must precede system Dock load"
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl unsetenv DYLD_INSERT_LIBRARIES" \
        "launchctl start com.apple.Dock.agent" \
        "unsetenv DYLD_INSERT_LIBRARIES must precede system Dock start"
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl start com.apple.Dock.agent" \
        "killall Siri AI" \
        "uninstall must restart Siri AI after restoring system Dock to re-enable native Spotlight pinch"

    # Regression: setuid-root devitrify-menubar must be deleted with `sudo rm -f`, NEVER moved to ~/.Trash
    assert_file_contains "$SANDBOX_CALLS_LOG" "sudo rm -f $SANDBOX_INSTALL_DIR/devitrify-menubar"
    assert_not_exists "$SANDBOX_INSTALL_DIR/devitrify-menubar"
    local trash_menubar_hits
    trash_menubar_hits="$(find "$SANDBOX_HOME/.Trash" -maxdepth 1 -name 'devitrify-menubar*' | wc -l | tr -d ' ')"
    assert_eq "0" "$trash_menubar_hits" "devitrify-menubar must never be placed in ~/.Trash"

    # Regression: BOTH $INSTALL_DIR/Launchpad.app AND $APPLICATIONS_DIR/Launchpad.app must be removed
    assert_not_exists "$SANDBOX_INSTALL_DIR/DevitrifyCore.dylib"
    assert_not_exists "$SANDBOX_INSTALL_DIR/devitrify-agent"
    assert_not_exists "$SANDBOX_INSTALL_DIR/devitrify-refresh"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Dock.app"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Frameworks"
    assert_not_exists "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Launchpad.app"
    assert_not_exists "$SANDBOX_APPS_DIR/Launchpad.app" \
        "Applications/Launchpad.app must be cleanly removed without Trash basename collision"
    assert_not_exists "$SANDBOX_HOME/Library/LaunchAgents/com.launchpad.agent.plist"
    assert_not_exists "$SANDBOX_USER_DOCK_PLIST"

    local trash_lp_count
    trash_lp_count="$(find "$SANDBOX_HOME/.Trash" -maxdepth 1 -name 'Launchpad.app.*' | wc -l | tr -d ' ')"
    assert_eq "2" "$trash_lp_count" "both Launchpad.app bundles should move to unique Trash entries"

    # Deferred cleanup LaunchAgent plist must be valid XML, scoped to Aqua, and work on execution
    local cleanup_plist="$SANDBOX_HOME/Library/LaunchAgents/com.devitrify.agent.plist"
    assert_file_exists "$cleanup_plist" "deferred cleanup plist must be written"
    if ! /usr/bin/plutil -lint "$cleanup_plist" >/dev/null 2>&1; then
        fail_msg "generated deferred cleanup plist failed plutil -lint"
    fi
    assert_eq "Aqua" "$(/usr/bin/plutil -extract LimitLoadToSessionType raw -o - "$cleanup_plist" 2>/dev/null)"
    local cleanup_sh
    cleanup_sh="$(/usr/bin/plutil -extract ProgramArguments.2 raw -o - "$cleanup_plist" 2>/dev/null)"
    # Pre-populate colliding ~/.Trash/.devitrify to verify unique suffix cleanup still succeeds
    mkdir -p "$SANDBOX_HOME/.Trash/.devitrify"
    : > "$SANDBOX_HOME/.Trash/.devitrify/old"
    HOME="$SANDBOX_HOME" /bin/sh -c "$cleanup_sh"
    assert_not_exists "$SANDBOX_INSTALL_DIR" "deferred cleanup command must remove INSTALL_DIR"
    assert_not_exists "$cleanup_plist" "deferred cleanup command must remove cleanup plist"
}

test_uninstall_keeps_foreign_dyld_env() {
    setup_healthy_cli_stubs "27.2" "0"
    setup_installed_sandbox
    printf '/opt/other/custom.dylib\n' > "$SANDBOX_STATE_DIR/dyld_env"

    run_in_sandbox "$CLI" <<'EOF'
y
EOF
    assert_exit 0 "uninstall should succeed"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl unsetenv DYLD_INSERT_LIBRARIES"
}

test_uninstall_without_optional_helpers() {
    setup_healthy_cli_stubs "27.2" "0"
    mkdir -p "$SANDBOX_INSTALL_DIR"
    : > "$SANDBOX_INSTALL_DIR/DevitrifyCore.dylib"

    run_in_sandbox "$CLI" <<'EOF'
yes
EOF
    assert_exit 0 "uninstall without reload/menubar helpers should succeed without sudo"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "devitrify-reload"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "devitrify-menubar"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo"
}

test_uninstall_partial_install_detected() {
    setup_healthy_cli_stubs "27.2" "0"
    mkdir -p "$SANDBOX_INSTALL_DIR"
    : > "$SANDBOX_INSTALL_DIR/libDevitrify.dylib"

    run_in_sandbox "$CLI" <<'EOF'
y
EOF
    assert_exit 0 "partial install (libDevitrify.dylib only) should trigger uninstall flow"
    assert_file_contains "$LAST_OUTPUT" "have been uninstalled"
}

test_uninstall_tty_eof_aborts() {
    setup_healthy_cli_stubs "27.2" "0"
    setup_installed_sandbox

    SANDBOX_TTY=/dev/null run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "EOF on uninstall prompt must exit 1"
    assert_file_exists "$SANDBOX_INSTALL_DIR/DevitrifyCore.dylib"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl unload"
}

test_uninstall_second_run_trash_no_collision() {
    setup_healthy_cli_stubs "27.2" "0"
    setup_installed_sandbox
    mkdir -p "$SANDBOX_HOME/.Trash/Dock.app/Contents" "$SANDBOX_HOME/.Trash/Launchpad.app/Contents"
    : > "$SANDBOX_HOME/.Trash/Dock.app/Contents/existing"
    : > "$SANDBOX_HOME/.Trash/Launchpad.app/Contents/existing"

    run_in_sandbox "$CLI" <<'EOF'
y
EOF
    assert_exit 0 "uninstall must succeed cleanly even when Trash already has Dock.app & Launchpad.app"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Dock.app"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Frameworks"
    assert_not_exists "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Launchpad.app"
    assert_not_exists "$SANDBOX_APPS_DIR/Launchpad.app"
}

test_uninstall_without_trash_falls_back_to_rm() {
    setup_healthy_cli_stubs "27.2" "0"
    setup_installed_sandbox
    rm -rf "$SANDBOX_HOME/.Trash"

    run_in_sandbox "$CLI" <<'EOF'
y
EOF
    assert_exit 0 "uninstall must succeed via rm fallback when ~/.Trash is missing"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Dock.app"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Frameworks"
    assert_not_exists "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Launchpad.app"
    assert_not_exists "$SANDBOX_APPS_DIR/Launchpad.app"
}

test_move_to_trash_rejects_unsafe_paths() {
    # Extract move_to_trash from devitrify and verify every unsafe path is rejected
    # before ever invoking mv or rm (stubbed to fail loudly if reached).
    make_recording_stub rm 99 ""
    make_recording_stub mv 99 ""
    local fn_src
    fn_src="$(/usr/bin/awk '/^move_to_trash\(\)/,/^}/' "$CLI")"
    local bad
    for bad in "" "/" "///" "/Users" "/Users/" "//Users/foo" "/tmp/.." "/tmp/a/../b" "/tmp/." "relative/path"; do
        : > "$SANDBOX_CALLS_LOG"
        run_in_sandbox /bin/sh -c "TRASH_SEQ=0; $fn_src; move_to_trash \"\$1\"" -- "$bad"
        assert_exit 1 "move_to_trash must reject unsafe path [$bad]"
        assert_file_contains "$LAST_OUTPUT" "refusing to remove unsafe path"
        assert_file_not_contains "$SANDBOX_CALLS_LOG" "rm"
        assert_file_not_contains "$SANDBOX_CALLS_LOG" "mv"
    done
}

test_reinstall_declining_uninstall_proceeds() {
    setup_healthy_cli_stubs "27.2" "0"
    setup_installed_sandbox

    run_in_sandbox "$CLI" <<'EOF'
n
EOF
    assert_exit 0 "declining uninstall should proceed to reinstall"
    assert_file_contains "$LAST_OUTPUT" "Reinstalling Devitrify + Launchpad..."
    assert_file_contains "$SANDBOX_CALLS_LOG" "make clean"
    assert_file_contains "$SANDBOX_CALLS_LOG" "make install-launchpad"
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-refresh"
}

# --- 4. SIP checks ---

test_sip_enabled_aborts() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub csrutil 0 "System Integrity Protection status: enabled."

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "enabled SIP must abort with exit 1"
    assert_file_contains "$LAST_OUTPUT" "csrutil disable"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "nvram"
}

test_sip_partial_custom_rejected() {
    setup_healthy_cli_stubs "27.2" "0"
    write_stub csrutil <<'EOF'
printf 'System Integrity Protection status: unknown (Custom Configuration).\n'
printf '\tApple Internal: disabled\n'
printf '\tDebugging Restrictions: enabled\n'
exit 0
EOF

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "partial custom SIP must be rejected (no false positive on Apple Internal: disabled)"
    assert_file_contains "$LAST_OUTPUT" "csrutil disable"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "nvram"
}

# --- 5. AMFI boot-args checks ---

test_amfi_decimal_1_and_tabs_accepted() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub nvram 0 "boot-args	amfi_get_out_of_my_way=1	ipc_control_port_options=0   -arm64e_preview_abi"
    make_recording_stub xcrun 1 ""

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "stops at missing toolchain after AMFI passes"
    assert_file_contains "$LAST_OUTPUT" "AMFI is permissive"
}

test_amfi_all_missing_user_declines_no_leading_space() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub nvram 1 ""

    run_in_sandbox "$CLI" <<'EOF'
n
EOF
    assert_exit 1 "declining boot-args update must exit 1"
    assert_file_contains "$LAST_OUTPUT" \
        'sudo nvram boot-args="amfi_get_out_of_my_way=0x1 ipc_control_port_options=0 -arm64e_preview_abi"'
    assert_file_not_contains "$LAST_OUTPUT" 'sudo nvram boot-args=" '
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo"
}

test_amfi_partial_missing_accept_no_reboot() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub nvram 0 "boot-args	-v amfi_get_out_of_my_way=1"

    run_in_sandbox "$CLI" <<'EOF'
y
n
EOF
    assert_exit 1 "boot-args update always exits 1 pending reboot"
    assert_file_contains "$SANDBOX_CALLS_LOG" \
        "sudo nvram boot-args=-v amfi_get_out_of_my_way=1 ipc_control_port_options=0 -arm64e_preview_abi"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo shutdown"
    assert_file_contains "$LAST_OUTPUT" "Reboot manually"
}

test_amfi_missing_accept_and_reboot() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub nvram 1 ""

    run_in_sandbox "$CLI" <<'EOF'
y
y
EOF
    assert_exit 1 "reboot branch exits 1 after triggering shutdown"
    assert_file_contains "$SANDBOX_CALLS_LOG" \
        "sudo nvram boot-args=amfi_get_out_of_my_way=0x1 ipc_control_port_options=0 -arm64e_preview_abi"
    assert_file_contains "$SANDBOX_CALLS_LOG" "sudo shutdown -r now"
}

test_amfi_sudo_nvram_failure_aborts() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub nvram 1 ""
    make_recording_stub sudo 1 ""

    run_in_sandbox "$CLI" <<'EOF'
y
y
EOF
    assert_exit 1 "failed sudo nvram must exit 1 immediately"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo shutdown"
}

# --- 6. Xcode CLT checks ---

test_missing_clang_aborts() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub xcrun 1 ""

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "missing clang must exit 1"
    assert_file_contains "$LAST_OUTPUT" "xcode-select --install"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "make"
}

test_install_does_not_require_swiftc() {
    setup_healthy_cli_stubs "27.2" "0"
    write_stub xcrun <<'EOF'
if [ "${1:-}" = "--find" ] && [ "${2:-}" = "clang" ]; then
    printf '/usr/bin/clang\n'
    exit 0
fi
exit 1
EOF

    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "install must succeed with clang+make even without swiftc"
    assert_file_contains "$SANDBOX_CALLS_LOG" "make install-launchpad"
}

# --- 7. Security & installation flows ---

test_install_rejects_symlink_install_dir() {
    setup_healthy_cli_stubs "27.2" "0"
    mkdir -p "$SANDBOX/real_target"
    ln -s "$SANDBOX/real_target" "$SANDBOX_INSTALL_DIR"

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "symlink INSTALL_DIR must be rejected"
    assert_file_contains "$LAST_OUTPUT" "must not be a symbolic link"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "make"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo"
}

test_install_rejects_foreign_owner_install_dir() {
    setup_healthy_cli_stubs "27.2" "0"
    mkdir -p "$SANDBOX_INSTALL_DIR"
    make_recording_stub id 0 "501"
    make_recording_stub stat 0 "9999"

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "INSTALL_DIR owned by another uid must be rejected"
    assert_file_contains "$LAST_OUTPUT" "owned by uid 9999"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "make"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo"
}

test_install_rejects_symlink_menubar_target() {
    setup_healthy_cli_stubs "27.2" "0"
    write_stub make <<'EOF'
printf "make" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
if [ "${1:-}" = "install-launchpad" ]; then
    mkdir -p "$DEVITRIFY_INSTALL_DIR"
    ln -sf /etc/hosts "$DEVITRIFY_INSTALL_DIR/devitrify-menubar"
fi
exit 0
EOF

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "symlink devitrify-menubar target must be rejected before sudo install"
    assert_file_contains "$LAST_OUTPUT" "devitrify-menubar must not be a symbolic link"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo install"
}

test_full_install_solarium_disabled_and_legacy_cleanup() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub defaults 0 "{ Enabled = 0; }"
    : > "$SANDBOX_HOME/Library/LaunchAgents/com.launchpad.agent.plist"
    mkdir -p "$SANDBOX_LEGACY_DIR" "$SANDBOX_USER_CACHE_DIR" \
             "$SANDBOX_INSTALL_DIR/Dock.app/Contents/MacOS" \
             "$SANDBOX_INSTALL_DIR/Frameworks/DynamicDesktop.framework"
    : > "$SANDBOX_LEGACY_DIR/com.apple.Dock.plist"
    : > "$SANDBOX_USER_DOCK_PLIST"
    : > "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"

    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "fresh install with legacy Dock artifacts should exit 0"

    assert_file_contains "$LAST_OUTPUT" "Installing Devitrify + Launchpad..."
    assert_file_contains "$LAST_OUTPUT" "Liquid Glass is disabled:"
    assert_file_contains "$LAST_OUTPUT" "Done!"

    # Regression: `make clean` and `make install-launchpad` must be separate invocations
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "make clean install-launchpad"
    assert_call_order "$SANDBOX_CALLS_LOG" "make clean" "make install-launchpad"

    # Regression: atomic `sudo rm -f` + `sudo install -o root -g wheel -m 4755` (no cp/chown/chmod TOCTOU)
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "sudo rm -f $SANDBOX_INSTALL_DIR/devitrify-menubar" \
        "sudo install -o root -g wheel -m 4755 ./build/devitrify-menubar $SANDBOX_INSTALL_DIR/devitrify-menubar"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo chmod 4755"

    # Legacy Dock-replacement artifacts cleaned up into sandbox Trash and stock Dock restored
    assert_not_exists "$SANDBOX_HOME/Library/LaunchAgents/com.launchpad.agent.plist"
    assert_not_exists "$SANDBOX_LEGACY_DIR"
    assert_not_exists "$SANDBOX_USER_DOCK_PLIST"
    assert_not_exists "$SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Dock.app"
    assert_not_exists "$SANDBOX_INSTALL_DIR/Frameworks"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_LEGACY_DIR/com.apple.Dock.plist"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_USER_DOCK_PLIST"
    assert_file_contains "$SANDBOX_CALLS_LOG" "launchctl unload $SANDBOX_INSTALL_DIR/com.apple.Dock.plist"
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl load $SANDBOX_SYS_LA_DIR/com.apple.Dock.plist" \
        "launchctl start com.apple.Dock.agent"

    # LaunchAgent installed & xattr run on installed copy (NEVER repo ./assets/)
    local installed_plist="$SANDBOX_HOME/Library/LaunchAgents/com.devitrify.agent.plist"
    assert_file_exists "$installed_plist"
    if ! /usr/bin/plutil -lint "$installed_plist" >/dev/null 2>&1; then
        fail_msg "installed agent plist failed plutil -lint"
    fi
    assert_file_contains "$SANDBOX_CALLS_LOG" "xattr -c $installed_plist"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "xattr -c ./assets/com.devitrify.agent.plist"
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl unload $installed_plist" \
        "launchctl load $installed_plist"
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "launchctl load $installed_plist" \
        "devitrify-refresh"
    # Standalone Launchpad Revived launched quietly in background after refresh
    assert_call_order "$SANDBOX_CALLS_LOG" \
        "devitrify-refresh" \
        "open -g -a $SANDBOX_APPS_DIR/Launchpad.app --args --background"
    # Install delegates Siri AI restart to devitrify-refresh/devitrify-reload (no redundant double killall)
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "killall Siri AI"
}

test_install_fallback_restarts_siri_ai_when_refresh_missing() {
    setup_healthy_cli_stubs "27.2" "0"
    write_stub make <<'EOF'
printf "make" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
if [ "${1:-}" = "install-launchpad" ]; then
    mkdir -p "$DEVITRIFY_INSTALL_DIR"
    : > "$DEVITRIFY_INSTALL_DIR/libDevitrify.dylib"
    : > "$DEVITRIFY_INSTALL_DIR/DevitrifyCore.dylib"
fi
exit 0
EOF

    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "install without devitrify-refresh should still succeed"
    assert_file_contains "$SANDBOX_CALLS_LOG" "killall Siri AI" \
        "install should fall back to restarting Siri AI if devitrify-refresh is unavailable"
}

test_full_install_solarium_enabled_message() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub defaults 1 ""

    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "install with Solarium enabled should exit 0"
    assert_file_contains "$LAST_OUTPUT" "Liquid Glass is enabled: refraction is removed from glass"
    # Clean fresh install without legacy Dock artifacts must NOT needlessly reload system Dock
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl load $SANDBOX_SYS_LA_DIR/com.apple.Dock.plist"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl start com.apple.Dock.agent"
    assert_file_contains "$SANDBOX_CALLS_LOG" "open -g -a $SANDBOX_APPS_DIR/Launchpad.app --args --background"
}

test_install_make_failure_aborts() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub make 2 ""

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "make failure must exit 1"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "sudo"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl load"
}

test_install_sudo_failure_aborts() {
    setup_healthy_cli_stubs "27.2" "0"
    make_recording_stub sudo 1 ""

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "failed sudo install on devitrify-menubar must abort with exit 1"
    assert_file_not_contains "$LAST_OUTPUT" "Done!"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "launchctl load"
}

test_install_launchctl_load_failure_aborts() {
    setup_healthy_cli_stubs "27.2" "0"
    write_stub launchctl <<'EOF'
printf "launchctl" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
if [ "${1:-}" = "load" ]; then
    exit 1
fi
exit 0
EOF

    run_in_sandbox "$CLI" </dev/null
    assert_exit 1 "launchctl load failure must abort with exit 1"
    assert_file_not_contains "$LAST_OUTPUT" "Done!"
}

test_install_polling_waits_until_agent_exits() {
    setup_healthy_cli_stubs "27.2" "0"
    write_stub pgrep <<'EOF'
printf "pgrep" >> "$SANDBOX_CALLS_LOG"
for a in "$@"; do printf " %s" "$a" >> "$SANDBOX_CALLS_LOG"; done
printf "\n" >> "$SANDBOX_CALLS_LOG"
c=0
if [ -f "$SANDBOX_STATE_DIR/pgrep_count" ]; then
    c="$(cat "$SANDBOX_STATE_DIR/pgrep_count")"
fi
c=$((c + 1))
printf '%s\n' "$c" > "$SANDBOX_STATE_DIR/pgrep_count"
if [ "$c" -le 2 ]; then
    printf '4242\n'
    exit 0
fi
exit 1
EOF

    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "install should finish after agent exits"
    assert_file_contains "$SANDBOX_CALLS_LOG" "sleep 0.3"
    assert_file_contains "$SANDBOX_CALLS_LOG" "devitrify-refresh"
    local polls
    polls="$(cat "$SANDBOX_STATE_DIR/pgrep_count")"
    assert_eq "3" "$polls" "polling loop should have queried pgrep 3 times"
}

test_install_skips_concurrent_refresh_when_lock_held() {
    setup_healthy_cli_stubs "27.2" "0"
    mkdir -p "$SANDBOX_AGENT_LOCK_DIR"

    run_in_sandbox "$CLI" </dev/null
    assert_exit 0 "install exits 0 while warning instead of launching concurrent refresh"
    assert_file_contains "$LAST_OUTPUT" "skipping concurrent devitrify-refresh"
    assert_file_not_contains "$SANDBOX_CALLS_LOG" "devitrify-refresh"
}

printf '=== Running CLI tests (tests/test_cli.sh) ===\n'
run_test test_arch_intel_rejected
run_test test_macos_version_too_old
run_test test_macos_version_too_new
run_test test_macos_version_26_supported
run_test test_macos_version_empty_and_non_numeric_rejected
run_test test_safe_mode_exits_zero
run_test test_uninstall_default_yes_strict_regressions
run_test test_uninstall_keeps_foreign_dyld_env
run_test test_uninstall_without_optional_helpers
run_test test_uninstall_partial_install_detected
run_test test_uninstall_tty_eof_aborts
run_test test_uninstall_second_run_trash_no_collision
run_test test_uninstall_without_trash_falls_back_to_rm
run_test test_move_to_trash_rejects_unsafe_paths
run_test test_reinstall_declining_uninstall_proceeds
run_test test_sip_enabled_aborts
run_test test_sip_partial_custom_rejected
run_test test_amfi_decimal_1_and_tabs_accepted
run_test test_amfi_all_missing_user_declines_no_leading_space
run_test test_amfi_partial_missing_accept_no_reboot
run_test test_amfi_missing_accept_and_reboot
run_test test_amfi_sudo_nvram_failure_aborts
run_test test_missing_clang_aborts
run_test test_install_does_not_require_swiftc
run_test test_install_rejects_symlink_install_dir
run_test test_install_rejects_foreign_owner_install_dir
run_test test_install_rejects_symlink_menubar_target
run_test test_full_install_solarium_disabled_and_legacy_cleanup
run_test test_install_fallback_restarts_siri_ai_when_refresh_missing
run_test test_full_install_solarium_enabled_message
run_test test_install_make_failure_aborts
run_test test_install_sudo_failure_aborts
run_test test_install_launchctl_load_failure_aborts
run_test test_install_polling_waits_until_agent_exits
run_test test_install_skips_concurrent_refresh_when_lock_held

print_summary "test_cli.sh"
