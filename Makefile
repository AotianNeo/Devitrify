unexport DYLD_INSERT_LIBRARIES
.DELETE_ON_ERROR:

ifeq ($(origin CC),default)
CC = clang
endif
ARCHS ?= -arch arm64 -arch arm64e
LOADER_ARCHS ?= $(ARCHS) -arch x86_64
CFLAGS = -O2 -Wall -Wextra $(ARCHS)
INSTALL_DIR ?= /Users/Shared/.devitrify
APPLICATIONS_DIR ?= /Applications
BUILD_DIR ?= build
TEST_BUILD_DIR ?= build-test
COV_BUILD_DIR ?= build-cov
TEST_ARCH ?= arm64
LAUNCHPAD_ZIP_URL ?= https://github.com/nfzerox/LaunchpadRevived/releases/latest/download/Launchpad.zip

# codesign must not run with a previous Devitrify build injected into it.
SIGN = env -u DYLD_INSERT_LIBRARIES codesign -s - -f
SIGN_DEBUG = env -u DYLD_INSERT_LIBRARIES codesign -s - -f --entitlements assets/debugger.entitlements

define MOVE_TO_TRASH_SH
move_to_trash() { \
	src="$$1"; \
	norm="$$src"; \
	while [ "$${norm%/}" != "$$norm" ]; do norm="$${norm%/}"; done; \
	case "$$norm" in \
		''|/|//*|.|..|../*|*/.|*/..|*/./*|*/../*) echo "Error: refusing to remove unsafe path: $$src" >&2; return 1 ;; \
		/?*/?*) ;; \
		/*) echo "Error: refusing to remove top-level path: $$src" >&2; return 1 ;; \
		*) ;; \
	esac; \
	[ -e "$$src" ] || [ -L "$$src" ] || return 0; \
	if [ -n "$${HOME:-}" ] && [ -d "$$HOME/.Trash" ] && [ -w "$$HOME/.Trash" ]; then \
		base=$$(basename "$$src"); \
		ts=$$(date +%s); \
		TRASH_SEQ=$$(( $${TRASH_SEQ:-0} + 1 )); \
		if mv -f "$$src" "$$HOME/.Trash/$${base}.$${ts}.$$$$.$${TRASH_SEQ}" 2>/dev/null; then \
			return 0; \
		fi; \
	fi; \
	rm -rf "$$src"; \
}
endef

ALL_TARGETS = $(BUILD_DIR)/libDevitrify.dylib \
              $(BUILD_DIR)/DevitrifyCore.dylib \
              $(BUILD_DIR)/devitrify-menubar \
              $(BUILD_DIR)/devitrify-reload

all: $(ALL_TARGETS)

$(BUILD_DIR)/libDevitrify.dylib: src/loader.c Makefile
	mkdir -p "$(BUILD_DIR)"
	$(CC) -O2 -Wall -Wextra $(LOADER_ARCHS) -dynamiclib -install_name "$(INSTALL_DIR)/libDevitrify.dylib" $< -o $@
	$(SIGN) $@

$(BUILD_DIR)/DevitrifyCore.dylib: src/DevitrifyCore.m Makefile
	mkdir -p "$(BUILD_DIR)"
	$(CC) $(CFLAGS) -fobjc-arc -dynamiclib -framework Cocoa -framework QuartzCore \
		-install_name "$(INSTALL_DIR)/DevitrifyCore.dylib" $< -o $@
	$(SIGN) $@

$(BUILD_DIR)/devitrify-menubar: src/menubar.c Makefile
	mkdir -p "$(BUILD_DIR)"
	$(CC) -O2 -Wall -Wextra -arch arm64e -F/System/Library/PrivateFrameworks \
		-framework SkyLight -framework CoreGraphics $< -o $@
	$(SIGN) $@

$(BUILD_DIR)/devitrify-reload: src/reload.c assets/debugger.entitlements Makefile
	mkdir -p "$(BUILD_DIR)"
	$(CC) $(CFLAGS) -x objective-c -fobjc-arc -framework Cocoa $< -o $@
	$(SIGN_DEBUG) $@

install: all
	@set -e; \
	$(MOVE_TO_TRASH_SH); \
	mkdir -p "$(INSTALL_DIR)" "$(INSTALL_DIR)/reload"; \
	cp "$(BUILD_DIR)/libDevitrify.dylib" "$(INSTALL_DIR)/libDevitrify.dylib.new" && mv -f "$(INSTALL_DIR)/libDevitrify.dylib.new" "$(INSTALL_DIR)/libDevitrify.dylib"; \
	cp "$(BUILD_DIR)/DevitrifyCore.dylib" "$(INSTALL_DIR)/DevitrifyCore.dylib.new" && mv -f "$(INSTALL_DIR)/DevitrifyCore.dylib.new" "$(INSTALL_DIR)/DevitrifyCore.dylib"; \
	cp "$(BUILD_DIR)/devitrify-reload" "$(INSTALL_DIR)/devitrify-reload.new" && chmod +x "$(INSTALL_DIR)/devitrify-reload.new" && mv -f "$(INSTALL_DIR)/devitrify-reload.new" "$(INSTALL_DIR)/devitrify-reload"; \
	cp assets/devitrify-agent "$(INSTALL_DIR)/devitrify-agent.new" && chmod +x "$(INSTALL_DIR)/devitrify-agent.new" && mv -f "$(INSTALL_DIR)/devitrify-agent.new" "$(INSTALL_DIR)/devitrify-agent"; \
	cp assets/devitrify-refresh "$(INSTALL_DIR)/devitrify-refresh.new" && chmod +x "$(INSTALL_DIR)/devitrify-refresh.new" && mv -f "$(INSTALL_DIR)/devitrify-refresh.new" "$(INSTALL_DIR)/devitrify-refresh"; \
	move_to_trash "$(INSTALL_DIR)/reload/current"

install-menubar: $(BUILD_DIR)/devitrify-menubar
	@set -e; \
	if [ -L "$(INSTALL_DIR)" ]; then echo "Error: $(INSTALL_DIR) must not be a symlink" >&2; exit 1; fi; \
	if [ -e "$(INSTALL_DIR)" ]; then \
		if [ ! -d "$(INSTALL_DIR)" ]; then echo "Error: $(INSTALL_DIR) is not a directory" >&2; exit 1; fi; \
		if [ "$$(stat -f '%u' "$(INSTALL_DIR)")" != "$$(id -u)" ]; then echo "Error: $(INSTALL_DIR) not owned by current user" >&2; exit 1; fi; \
	else \
		mkdir -p "$(INSTALL_DIR)"; \
	fi; \
	if [ -L "$(INSTALL_DIR)/devitrify-menubar" ]; then echo "Error: $(INSTALL_DIR)/devitrify-menubar must not be a symlink" >&2; exit 1; fi; \
	sudo rm -f "$(INSTALL_DIR)/devitrify-menubar"; \
	sudo install -o root -g wheel -m 4755 "$(BUILD_DIR)/devitrify-menubar" "$(INSTALL_DIR)/devitrify-menubar"

# Preserve Launchpad Revived's original code signature and embedded SMJobBless uninstall helper,
# and retire any legacy Dock-replacement artifacts from previous Devitrify installations.
install-launchpad: install
	@set -e; \
	$(MOVE_TO_TRASH_SH); \
	printf "[Devitrify Launchpad] Installing standalone Launchpad Revived into %s and %s...\n" "$(APPLICATIONS_DIR)" "$(INSTALL_DIR)"; \
	if [ ! -f assets/Launchpad.app/Contents/Info.plist ]; then \
		echo "Error: assets/Launchpad.app is missing." >&2; \
		exit 1; \
	fi; \
	LP_APP_STAGE="$(APPLICATIONS_DIR)/.Launchpad.app.new.$$$$"; \
	LP_BAK_STAGE="$(INSTALL_DIR)/Launchpad.app.new.$$$$"; \
	trap 'rm -rf "$$LP_APP_STAGE" "$$LP_BAK_STAGE"' EXIT INT TERM HUP; \
	mkdir -p "$(APPLICATIONS_DIR)"; \
	/usr/bin/ditto --noextattr --noacl assets/Launchpad.app "$$LP_APP_STAGE"; \
	env -u DYLD_INSERT_LIBRARIES codesign --verify --deep --strict "$$LP_APP_STAGE"; \
	/usr/bin/ditto --noextattr --noacl "$$LP_APP_STAGE" "$$LP_BAK_STAGE"; \
	move_to_trash "$(APPLICATIONS_DIR)/Launchpad.app"; \
	mv -f "$$LP_APP_STAGE" "$(APPLICATIONS_DIR)/Launchpad.app"; \
	move_to_trash "$(INSTALL_DIR)/Launchpad.app"; \
	mv -f "$$LP_BAK_STAGE" "$(INSTALL_DIR)/Launchpad.app"; \
	move_to_trash "$(INSTALL_DIR)/Dock.app"; \
	move_to_trash "$(INSTALL_DIR)/Frameworks"; \
	move_to_trash "$(INSTALL_DIR)/com.apple.Dock.plist"

update-launchpad:
	@set -e; \
	$(MOVE_TO_TRASH_SH); \
	TMPDIR_ULP=$$(mktemp -d "$${TMPDIR:-/tmp}/devitrify-ulp.XXXXXX"); \
	STAGE_ASSET="assets/.Launchpad.app.new.$$$$"; \
	trap 'rm -rf "$$TMPDIR_ULP" "$$STAGE_ASSET"' EXIT INT TERM HUP; \
	printf "[Devitrify Launchpad] Downloading latest Launchpad Revived from %s...\n" "$(LAUNCHPAD_ZIP_URL)"; \
	/usr/bin/curl -fsSL "$(LAUNCHPAD_ZIP_URL)" -o "$$TMPDIR_ULP/Launchpad.zip"; \
	/usr/bin/ditto -x -k "$$TMPDIR_ULP/Launchpad.zip" "$$TMPDIR_ULP/unpacked"; \
	SRC_APP="$$TMPDIR_ULP/unpacked/Launchpad/Launchpad.app"; \
	if [ ! -d "$$SRC_APP" ]; then SRC_APP="$$TMPDIR_ULP/unpacked/Launchpad.app"; fi; \
	if [ ! -f "$$SRC_APP/Contents/Info.plist" ]; then \
		echo "Error: downloaded archive does not contain Launchpad.app." >&2; \
		exit 1; \
	fi; \
	BID=$$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$$SRC_APP/Contents/Info.plist" 2>/dev/null || true); \
	if [ "$$BID" != "com.mac.launchpad" ]; then \
		echo "Error: unexpected Launchpad bundle identifier '$$BID' (expected com.mac.launchpad)." >&2; \
		exit 1; \
	fi; \
	env -u DYLD_INSERT_LIBRARIES codesign --verify --deep --strict "$$SRC_APP"; \
	/usr/bin/ditto --noextattr --noacl "$$SRC_APP" "$$STAGE_ASSET"; \
	move_to_trash "assets/Launchpad.app"; \
	mv -f "$$STAGE_ASSET" "assets/Launchpad.app"; \
	VER=$$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "assets/Launchpad.app/Contents/Info.plist" 2>/dev/null || printf 'unknown'); \
	printf "[Devitrify Launchpad] Updated assets/Launchpad.app to version %s.\n" "$$VER"

reload: install
	env -u DYLD_INSERT_LIBRARIES "$(INSTALL_DIR)/devitrify-reload"

disable:
	@if [ ! -x "$(INSTALL_DIR)/devitrify-reload" ]; then \
		echo "Error: $(INSTALL_DIR)/devitrify-reload not found. Run 'make install' first." >&2; \
		exit 1; \
	fi
	env -u DYLD_INSERT_LIBRARIES "$(INSTALL_DIR)/devitrify-reload" --disable

enable:
	@if [ ! -x "$(INSTALL_DIR)/devitrify-reload" ]; then \
		echo "Error: $(INSTALL_DIR)/devitrify-reload not found. Run 'make install' first." >&2; \
		exit 1; \
	fi
	env -u DYLD_INSERT_LIBRARIES "$(INSTALL_DIR)/devitrify-reload" --enable

status:
	@if [ ! -x "$(INSTALL_DIR)/devitrify-reload" ]; then \
		echo "Error: $(INSTALL_DIR)/devitrify-reload not found. Is Devitrify installed?" >&2; \
		exit 1; \
	fi
	env -u DYLD_INSERT_LIBRARIES "$(INSTALL_DIR)/devitrify-reload" --status

clean:
	@set -e; \
	$(MOVE_TO_TRASH_SH); \
	move_to_trash "$(BUILD_DIR)"

test:
	env -u DYLD_INSERT_LIBRARIES TEST_BUILD_DIR="$(TEST_BUILD_DIR)" TEST_ARCH="$(TEST_ARCH)" ./tests/run_tests.sh $(TEST_ARGS)

coverage:
	@set -e; \
	case "$(COV_BUILD_DIR)" in /*) COV_DIR="$(COV_BUILD_DIR)" ;; *) COV_DIR="$(CURDIR)/$(COV_BUILD_DIR)" ;; esac; \
	rm -rf "$$COV_DIR" && mkdir -p "$$COV_DIR"; \
	COV_FLAGS="-arch $(TEST_ARCH) -O0 -g -fprofile-instr-generate -fcoverage-mapping -DDEVITRIFY_TESTING -Isrc -Itests"; \
	RAN=0; \
	set --; \
	if [ -f tests/test_loader.c ]; then \
		echo "[coverage] Building tests/test_loader.c..."; \
		env -u DYLD_INSERT_LIBRARIES $(CC) $$COV_FLAGS tests/test_loader.c -o "$$COV_DIR/test_loader"; \
		env -u DYLD_INSERT_LIBRARIES LLVM_PROFILE_FILE="$$COV_DIR/test_loader_%p.profraw" "$$COV_DIR/test_loader"; \
		if [ "$$RAN" -eq 0 ]; then set -- "$$COV_DIR/test_loader"; else set -- "$$@" -object "$$COV_DIR/test_loader"; fi; \
		RAN=$$((RAN + 1)); \
	else \
		echo "[coverage] SKIP: tests/test_loader.c not found"; \
	fi; \
	if [ -f tests/test_reload.c ]; then \
		echo "[coverage] Building tests/test_reload.c..."; \
		env -u DYLD_INSERT_LIBRARIES $(CC) -x objective-c -fobjc-arc -framework Cocoa $$COV_FLAGS tests/test_reload.c -o "$$COV_DIR/test_reload"; \
		env -u DYLD_INSERT_LIBRARIES LLVM_PROFILE_FILE="$$COV_DIR/test_reload_%p.profraw" "$$COV_DIR/test_reload"; \
		if [ "$$RAN" -eq 0 ]; then set -- "$$COV_DIR/test_reload"; else set -- "$$@" -object "$$COV_DIR/test_reload"; fi; \
		RAN=$$((RAN + 1)); \
	else \
		echo "[coverage] SKIP: tests/test_reload.c not found"; \
	fi; \
	if [ -f tests/test_menubar.c ]; then \
		echo "[coverage] Building tests/test_menubar.c..."; \
		env -u DYLD_INSERT_LIBRARIES $(CC) -F/System/Library/PrivateFrameworks -framework SkyLight -framework CoreGraphics $$COV_FLAGS tests/test_menubar.c -o "$$COV_DIR/test_menubar"; \
		env -u DYLD_INSERT_LIBRARIES LLVM_PROFILE_FILE="$$COV_DIR/test_menubar_%p.profraw" "$$COV_DIR/test_menubar"; \
		if [ "$$RAN" -eq 0 ]; then set -- "$$COV_DIR/test_menubar"; else set -- "$$@" -object "$$COV_DIR/test_menubar"; fi; \
		RAN=$$((RAN + 1)); \
	else \
		echo "[coverage] SKIP: tests/test_menubar.c not found"; \
	fi; \
	if [ -f tests/test_core.m ]; then \
		echo "[coverage] Building tests/test_core.m..."; \
		env -u DYLD_INSERT_LIBRARIES $(CC) -fobjc-arc -framework Cocoa -framework QuartzCore -framework ImageIO $$COV_FLAGS tests/test_core.m -o "$$COV_DIR/test_core"; \
		env -u DYLD_INSERT_LIBRARIES LLVM_PROFILE_FILE="$$COV_DIR/test_core_%p.profraw" "$$COV_DIR/test_core"; \
		if [ "$$RAN" -eq 0 ]; then set -- "$$COV_DIR/test_core"; else set -- "$$@" -object "$$COV_DIR/test_core"; fi; \
		RAN=$$((RAN + 1)); \
	else \
		echo "[coverage] SKIP: tests/test_core.m not found"; \
	fi; \
	if [ "$$RAN" -eq 0 ]; then \
		echo "[coverage] No C/ObjC test suites found under tests/"; \
		exit 1; \
	fi; \
	env -u DYLD_INSERT_LIBRARIES xcrun llvm-profdata merge -sparse "$$COV_DIR"/*.profraw -o "$$COV_DIR/merged.profdata"; \
	echo ""; \
	echo "=== Production Source Coverage (src/) ==="; \
	env -u DYLD_INSERT_LIBRARIES xcrun llvm-cov report \
		-instr-profile="$$COV_DIR/merged.profdata" \
		-ignore-filename-regex='(^|/)tests/' \
		"$$@" src/; \
	env -u DYLD_INSERT_LIBRARIES xcrun llvm-cov export -summary-only \
		-instr-profile="$$COV_DIR/merged.profdata" \
		-ignore-filename-regex='(^|/)tests/' \
		"$$@" src/ > "$$COV_DIR/coverage.json"

.PHONY: all install install-menubar install-launchpad update-launchpad reload disable enable status clean test coverage
