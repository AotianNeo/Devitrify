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
MACOS_MAJOR := $(shell env -u DYLD_INSERT_LIBRARIES sw_vers -productVersion 2>/dev/null | cut -d. -f1)
MACOS_GE_27 := $(shell printf '%s\n' "$(MACOS_MAJOR)" | awk '/^[0-9]+$$/ && $$1 >= 27 { print 1; exit } { print 0 }')
WM_CANONICAL = /System/Library/PrivateFrameworks/WindowManager.framework/Versions/A/WindowManager
DD_CANONICAL = /System/Library/PrivateFrameworks/DynamicDesktop.framework/Versions/A/DynamicDesktop

# codesign and swiftc must not run with a previous Devitrify build injected into them.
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
              $(BUILD_DIR)/devitrify-reload \
              $(BUILD_DIR)/DynamicDesktop.framework/Versions/A/DynamicDesktop
ifeq ($(MACOS_GE_27),1)
ALL_TARGETS += $(BUILD_DIR)/WindowManagerShim.dylib
endif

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

$(BUILD_DIR)/DynamicDesktop.framework/Versions/A/DynamicDesktop: src/DynamicDesktop-shim.c Makefile
	mkdir -p "$(BUILD_DIR)/DynamicDesktop.framework/Versions/A/Resources"
	$(CC) -O2 -Wall -Wextra -arch x86_64 -arch arm64 -arch arm64e -dynamiclib \
		-install_name "$(DD_CANONICAL)" \
		-compatibility_version 1.0.0 -current_version 2419.0.0 \
		-o $@ $<
	printf '%s\n' \
		'<?xml version="1.0" encoding="UTF-8"?>' \
		'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
		'<plist version="1.0"><dict>' \
		'<key>CFBundleIdentifier</key><string>com.apple.DynamicDesktop</string>' \
		'<key>CFBundleName</key><string>DynamicDesktop</string>' \
		'<key>CFBundleExecutable</key><string>DynamicDesktop</string>' \
		'<key>CFBundlePackageType</key><string>FMWK</string>' \
		'<key>CFBundleVersion</key><string>2419.0.0</string>' \
		'<key>CFBundleShortVersionString</key><string>1.0</string>' \
		'</dict></plist>' > "$(BUILD_DIR)/DynamicDesktop.framework/Versions/A/Resources/Info.plist"
	ln -sfh A "$(BUILD_DIR)/DynamicDesktop.framework/Versions/Current"
	ln -sfh Versions/Current/DynamicDesktop "$(BUILD_DIR)/DynamicDesktop.framework/DynamicDesktop"
	ln -sfh Versions/Current/Resources "$(BUILD_DIR)/DynamicDesktop.framework/Resources"
	$(SIGN) "$(BUILD_DIR)/DynamicDesktop.framework/Versions/A"

$(BUILD_DIR)/WindowManagerShim.dylib: src/WindowManager.swift src/WindowManager-thunk.s assets/Dock.app/Contents/MacOS/Dock Makefile
	mkdir -p "$(BUILD_DIR)"
	@set -e; \
	case "$(MACOS_MAJOR)" in ''|*[!0-9]*) echo "Error: invalid MACOS_MAJOR '$(MACOS_MAJOR)'" >&2; exit 1 ;; esac; \
	TMPDIR_WM=$$(mktemp -d "$${TMPDIR:-/tmp}/devitrify-wm.XXXXXX"); \
	trap 'rm -rf "$$TMPDIR_WM"' EXIT INT TERM HUP; \
	RAW_IMPORTS="$$TMPDIR_WM/wm-imports.txt"; RAW_EXPORTS="$$TMPDIR_WM/wm-exports.txt"; \
	NEEDS="$$TMPDIR_WM/wm-needs.txt"; HAVE="$$TMPDIR_WM/wm-have.txt"; REEXPORT="$$TMPDIR_WM/wm-reexport.txt"; \
	REALSTUB="$$TMPDIR_WM/wm-realstub.s"; REALSTUB_DYLIB="$$TMPDIR_WM/wm-realstub.dylib"; THUNK_O="$$TMPDIR_WM/wm-thunk.o"; \
	env -u DYLD_INSERT_LIBRARIES dyld_info -arch arm64e -imports assets/Dock.app/Contents/MacOS/Dock > "$$RAW_IMPORTS"; \
	env -u DYLD_INSERT_LIBRARIES dyld_info -arch arm64e -exports "$(WM_CANONICAL)" > "$$RAW_EXPORTS"; \
	LC_ALL=C awk '/\(from WindowManager\)/ { sym = $$2; sub(/^_/, "", sym); if (sym ~ /^\$$s/) print sym }' "$$RAW_IMPORTS" | LC_ALL=C sort -u > "$$NEEDS"; \
	LC_ALL=C awk '{ for (i = 2; i <= NF; i++) { s = $$i; sub(/^_/, "", s); if (s ~ /^\$$s/) { print s; break } } }' "$$RAW_EXPORTS" | LC_ALL=C sort -u > "$$HAVE"; \
	LC_ALL=C comm -12 "$$NEEDS" "$$HAVE" > "$$REEXPORT"; \
	if [ ! -s "$$NEEDS" ] || [ ! -s "$$HAVE" ] || [ ! -s "$$REEXPORT" ]; then \
		echo "Error: WindowManager symbol extraction produced empty set (needs=$$(wc -l < "$$NEEDS"), have=$$(wc -l < "$$HAVE"), reexport=$$(wc -l < "$$REEXPORT"))" >&2; \
		exit 1; \
	fi; \
	{ echo '.data'; echo '.p2align 3'; \
	  while IFS= read -r s; do printf '.globl "_%s"\n"_%s":\n    .quad 0\n' "$$s" "$$s"; done < "$$REEXPORT"; \
	} > "$$REALSTUB"; \
	$(CC) -x assembler-with-cpp -arch arm64e -mmacosx-version-min=$(MACOS_MAJOR).0 -c src/WindowManager-thunk.s -o "$$THUNK_O"; \
	$(CC) -arch arm64e -mmacosx-version-min=$(MACOS_MAJOR).0 -dynamiclib -install_name "$(WM_CANONICAL)" \
		-Wl,-not_for_dyld_shared_cache -o "$$REALSTUB_DYLIB" "$$REALSTUB"; \
	env -u DYLD_INSERT_LIBRARIES swiftc -target "arm64e-apple-macos$(MACOS_MAJOR).0" -emit-library -enable-library-evolution -O \
		-module-name WindowManager src/WindowManager.swift "$$THUNK_O" -o $@ \
		-Xlinker -install_name -Xlinker "$(INSTALL_DIR)/Frameworks/WindowManagerShim.dylib" \
		-Xlinker -compatibility_version -Xlinker 1.0.0 \
		-Xlinker -current_version -Xlinker 337.0.0 \
		-Xlinker -reexport_library -Xlinker "$$REALSTUB_DYLIB"; \
	$(SIGN) $@

install: all
	@set -e; \
	$(MOVE_TO_TRASH_SH); \
	mkdir -p "$(INSTALL_DIR)" "$(INSTALL_DIR)/reload" "$(INSTALL_DIR)/Frameworks"; \
	cp "$(BUILD_DIR)/libDevitrify.dylib" "$(INSTALL_DIR)/libDevitrify.dylib.new" && mv -f "$(INSTALL_DIR)/libDevitrify.dylib.new" "$(INSTALL_DIR)/libDevitrify.dylib"; \
	cp "$(BUILD_DIR)/DevitrifyCore.dylib" "$(INSTALL_DIR)/DevitrifyCore.dylib.new" && mv -f "$(INSTALL_DIR)/DevitrifyCore.dylib.new" "$(INSTALL_DIR)/DevitrifyCore.dylib"; \
	cp "$(BUILD_DIR)/devitrify-reload" "$(INSTALL_DIR)/devitrify-reload.new" && chmod +x "$(INSTALL_DIR)/devitrify-reload.new" && mv -f "$(INSTALL_DIR)/devitrify-reload.new" "$(INSTALL_DIR)/devitrify-reload"; \
	DD_STAGE="$(INSTALL_DIR)/Frameworks/DynamicDesktop.framework.new.$$$$"; \
	rm -rf "$$DD_STAGE"; \
	cp -R "$(BUILD_DIR)/DynamicDesktop.framework" "$$DD_STAGE"; \
	move_to_trash "$(INSTALL_DIR)/Frameworks/DynamicDesktop.framework"; \
	mv -f "$$DD_STAGE" "$(INSTALL_DIR)/Frameworks/DynamicDesktop.framework"; \
	if [ "$(MACOS_GE_27)" = "1" ]; then \
		cp "$(BUILD_DIR)/WindowManagerShim.dylib" "$(INSTALL_DIR)/Frameworks/WindowManagerShim.dylib.new" && mv -f "$(INSTALL_DIR)/Frameworks/WindowManagerShim.dylib.new" "$(INSTALL_DIR)/Frameworks/WindowManagerShim.dylib"; \
	fi; \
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

install-launchpad: install
	@set -e; \
	$(MOVE_TO_TRASH_SH); \
	printf "[Devitrify Launchpad] Installing patched Dock.app and Launchpad.app into %s...\n" "$(INSTALL_DIR)"; \
	if [ ! -d assets/Dock.app ] || [ ! -d assets/Launchpad.app ]; then \
		echo "Error: assets/Dock.app or assets/Launchpad.app is missing." >&2; \
		exit 1; \
	fi; \
	TMPDIR_LP=$$(mktemp -d "$${TMPDIR:-/tmp}/devitrify-lp.XXXXXX"); \
	DOCK_STAGE="$(INSTALL_DIR)/Dock.app.new.$$$$"; \
	LP_APP_STAGE="$(APPLICATIONS_DIR)/.Launchpad.app.new.$$$$"; \
	LP_BAK_STAGE="$(INSTALL_DIR)/Launchpad.app.new.$$$$"; \
	trap 'rm -rf "$$TMPDIR_LP" "$$DOCK_STAGE" "$$LP_APP_STAGE" "$$LP_BAK_STAGE"' EXIT INT TERM HUP; \
	cp -R assets/Dock.app "$$DOCK_STAGE"; \
	xattr -cr "$$DOCK_STAGE"; \
	if [ "$(MACOS_GE_27)" = "1" ]; then \
		install_name_tool -change "$(WM_CANONICAL)" "$(INSTALL_DIR)/Frameworks/WindowManagerShim.dylib" "$$DOCK_STAGE/Contents/MacOS/Dock"; \
		for xpc in "$$DOCK_STAGE"/Contents/XPCServices/*.xpc; do \
			if [ -d "$$xpc" ]; then \
				XPC_ENTS="$$TMPDIR_LP/xpc-ents.plist"; \
				rm -f "$$XPC_ENTS"; \
				env -u DYLD_INSERT_LIBRARIES codesign -d --entitlements "$$XPC_ENTS" --xml "$$xpc" 2>/dev/null || true; \
				if [ -s "$$XPC_ENTS" ]; then \
					env -u DYLD_INSERT_LIBRARIES codesign --force --sign - --entitlements "$$XPC_ENTS" "$$xpc"; \
				else \
					env -u DYLD_INSERT_LIBRARIES codesign --force --sign - "$$xpc"; \
				fi; \
				rm -f "$$XPC_ENTS"; \
			fi; \
		done; \
		DOCK_ENTS="$$TMPDIR_LP/dock-ents.plist"; \
		rm -f "$$DOCK_ENTS"; \
		env -u DYLD_INSERT_LIBRARIES codesign -d --entitlements "$$DOCK_ENTS" --xml assets/Dock.app 2>/dev/null; \
		env -u DYLD_INSERT_LIBRARIES codesign --force --sign - --entitlements "$$DOCK_ENTS" "$$DOCK_STAGE"; \
		rm -f "$$DOCK_ENTS"; \
	fi; \
	move_to_trash "$(INSTALL_DIR)/Dock.app"; \
	mv -f "$$DOCK_STAGE" "$(INSTALL_DIR)/Dock.app"; \
	cp -R assets/Launchpad.app "$$LP_APP_STAGE"; \
	xattr -cr "$$LP_APP_STAGE"; \
	plutil -remove LSRequiredFeatureFlags "$$LP_APP_STAGE/Contents/Info.plist" 2>/dev/null || true; \
	LP_ENTS="$$TMPDIR_LP/lp-ents.plist"; \
	rm -f "$$LP_ENTS"; \
	env -u DYLD_INSERT_LIBRARIES codesign -d --entitlements "$$LP_ENTS" --xml assets/Launchpad.app 2>/dev/null || true; \
	if [ -s "$$LP_ENTS" ]; then \
		env -u DYLD_INSERT_LIBRARIES codesign --force --sign - --entitlements "$$LP_ENTS" "$$LP_APP_STAGE"; \
	else \
		env -u DYLD_INSERT_LIBRARIES codesign --force --sign - "$$LP_APP_STAGE"; \
	fi; \
	rm -f "$$LP_ENTS"; \
	move_to_trash "$(APPLICATIONS_DIR)/Launchpad.app"; \
	mv -f "$$LP_APP_STAGE" "$(APPLICATIONS_DIR)/Launchpad.app"; \
	cp -R "$(APPLICATIONS_DIR)/Launchpad.app" "$$LP_BAK_STAGE"; \
	move_to_trash "$(INSTALL_DIR)/Launchpad.app"; \
	mv -f "$$LP_BAK_STAGE" "$(INSTALL_DIR)/Launchpad.app"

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

.PHONY: all install install-menubar install-launchpad reload disable enable status clean test coverage
