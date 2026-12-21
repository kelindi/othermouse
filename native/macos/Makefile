# Builds "build/Other Mouse.app" (service, client, and the bundled `othermouse` CLI) and build/TCULockScreen.bundle.
# SIGN_IDENTITY="-" is ad-hoc. TCC grants are tied to the signature, so use a stable identity to keep grants across
# rebuilds. `make dmg` signs with DIST_IDENTITY (Developer ID) instead and notarizes with NOTARY_PROFILE.
CONFIG        ?= release
# Auto-pick the first Apple Development identity so TCC grants survive rebuilds; falls back to ad-hoc.
SIGN_IDENTITY ?= $(or $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $$2; exit}'),-)
DIST_IDENTITY ?= $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/{print $$2; exit}')
BIN           := $(shell swift build -c $(CONFIG) --show-bin-path)
# The bundle name has spaces: always quote "$(APP)" in recipes.
APP           := build/Other Mouse.app
PLUGIN        := build/TCULockScreen.bundle
REPO          := $(abspath ../..)
# The single source of the version: ../../VERSION, line 1 the version ("0.1.0-beta.1"), line 2 the build number. The app's
# Info.plist (CFBundleShortVersionString is the numeric part, SMVersion the whole), the CLI tree (the MCP server's
# version) and the bundled extension's manifest are stamped from it here; the sources are never edited.
VERSION       := $(shell sed -n 1p "$(REPO)/VERSION")
BUILD_NUMBER  := $(shell sed -n 2p "$(REPO)/VERSION")
SHORT_VERSION := $(firstword $(subst -, ,$(VERSION)))
VERSION_NAME  := $(SHORT_VERSION)$(if $(findstring -,$(VERSION)), $(firstword $(subst ., ,$(word 2,$(subst -, ,$(VERSION))))))
DMG           := build/Other-Mouse-$(VERSION).dmg
NOTARY_PROFILE ?= amore
AMORE ?= $(or $(shell command -v amore),/Applications/Amore.app/Contents/MacOS/AmoreCLI)

# Hardened runtime everywhere (notarization requires it); a secure timestamp only for Developer ID (it needs network).
CODESIGN       = codesign --force --options runtime --sign "$(SIGN_IDENTITY)" $(if $(findstring Developer ID,$(SIGN_IDENTITY)),--timestamp,--timestamp=none)

# The runtime of the bundled CLI: an official (statically linked, Developer ID signed) Node release, checksum-pinned.
# Homebrew's node links its dylibs and cannot be shipped. Bun cannot run the kernel.
NODE_VERSION  ?= v26.13.0
NODE_ARCH     := $(subst x86_64,x64,$(shell uname -m))
NODE_SHA256_arm64 := 6f5b3187d9df9fc007e881167905bc7d69ad26450ddc377c83d63256a2495b6e
NODE_SHA256_x64   := 8bd636bc981a92e1ab930c02340eece2076eb1aaf94d14e421cdeeddc1292298
NODE_DIR      := build/node-$(NODE_VERSION)-darwin-$(NODE_ARCH)
NODE          := $(NODE_DIR)/bin/node
CLI_TREE      := build/cli

.PHONY: all build app plugin cli test install dmg release check-build-number clean

all: app plugin

build:
	swift build -c $(CONFIG)

$(NODE):
	mkdir -p build
	curl -fsSL -o build/node.tar.xz https://nodejs.org/dist/$(NODE_VERSION)/node-$(NODE_VERSION)-darwin-$(NODE_ARCH).tar.xz
	echo "$(NODE_SHA256_$(NODE_ARCH))  build/node.tar.xz" | shasum -a 256 -c -
	tar -xf build/node.tar.xz -C build node-$(NODE_VERSION)-darwin-$(NODE_ARCH)/bin/node
	rm build/node.tar.xz

# build/othermouse (Node SEA: the runtime + Resources/othermouse/main.cjs) and build/cli (packages/repl with its
# production node_modules, flat; the .app ships it as Contents/Resources/cli).
cli: $(NODE)
	cd "$(REPO)" && pnpm build
	rm -rf $(CLI_TREE)
	cd "$(REPO)" && pnpm --filter @tcu/repl deploy --prod --legacy --config.node-linker=hoisted "$(CURDIR)/$(CLI_TREE)"
	rm -rf $(CLI_TREE)/node_modules/.bin $(CLI_TREE)/node_modules/.pnpm $(CLI_TREE)/node_modules/.modules.yaml
	cp "$(REPO)/VERSION" $(CLI_TREE)/VERSION
	$(NODE) --build-sea Resources/othermouse/sea-config.json

# The plugin is built first so it can ride inside the app for `TCUClient lockscreen install`.
# Nested code is signed inside-out: plugin, helpers, then the app (which seals Resources/, the CLI tree included).
app: build plugin cli
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp Resources/Info.plist "$(APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(SHORT_VERSION)" -c "Set :CFBundleVersion $(BUILD_NUMBER)" \
	  -c "Add :SMVersion string $(VERSION)" "$(APP)/Contents/Info.plist"
	cp Resources/brand/AppIcon.icns "$(REPO)/LICENSE" "$(REPO)/THIRD_PARTY_NOTICES.txt" "$(APP)/Contents/Resources/"
	cp $(BIN)/TCUService $(BIN)/TCUClient "$(APP)/Contents/MacOS/"
	cp build/othermouse "$(APP)/Contents/MacOS/othermouse"
	cp -R $(CLI_TREE) "$(APP)/Contents/Resources/cli"
	mv "$(APP)/Contents/Resources/cli/node_modules/@tcu/browser/extension" "$(APP)/Contents/Resources/extension"
	$(NODE) -e 'const f=process.argv[1],m=JSON.parse(require("fs").readFileSync(f));m.version=process.argv[2];m.version_name=process.argv[3];require("fs").writeFileSync(f,JSON.stringify(m,null,2)+"\n")' \
	  "$(APP)/Contents/Resources/extension/manifest.json" "$(SHORT_VERSION)" "$(VERSION_NAME)"
	if [ -d Resources/fonts ]; then cp -R Resources/fonts "$(APP)/Contents/Resources/"; fi
	if [ -d Resources/AppInstructions ]; then cp -R Resources/AppInstructions "$(APP)/Contents/Resources/"; fi
	if [ -d Resources/lockscreen ]; then cp -R Resources/lockscreen "$(APP)/Contents/Resources/"; fi
	# The lock-screen plug-in (it can type the login password) is opt-in: `make app LOCKSCREEN=1`. Without it the
	# bundled script still reports status and uninstalls an earlier install.
	if [ "$(LOCKSCREEN)" = 1 ] && [ -d $(PLUGIN) ]; then cp -R $(PLUGIN) "$(APP)/Contents/Resources/"; fi
	# Sparkle (updates). Its XPC services are only for sandboxed apps, so they are dropped; the rest is signed inside-out.
	mkdir -p "$(APP)/Contents/Frameworks"
	ditto $(BIN)/Sparkle.framework "$(APP)/Contents/Frameworks/Sparkle.framework"
	rm -rf "$(APP)/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$(APP)/Contents/Frameworks/Sparkle.framework/XPCServices"
	$(CODESIGN) "$(APP)/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
	$(CODESIGN) "$(APP)/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"
	$(CODESIGN) "$(APP)/Contents/Frameworks/Sparkle.framework"
	$(CODESIGN) "$(APP)/Contents/MacOS/TCUClient"
	$(CODESIGN) --identifier com.othermouse.cli --entitlements Resources/othermouse.entitlements "$(APP)/Contents/MacOS/othermouse"
	$(CODESIGN) --entitlements Resources/TCUService.entitlements "$(APP)"
	codesign --verify --deep --strict "$(APP)"

plugin: build
	rm -rf $(PLUGIN)
	mkdir -p $(PLUGIN)/Contents/MacOS
	cp Resources/LockScreenInfo.plist $(PLUGIN)/Contents/Info.plist
	cp $(BIN)/libTCULockScreenPlugin.dylib $(PLUGIN)/Contents/MacOS/TCULockScreen
	$(CODESIGN) $(PLUGIN)

test:
	swift test

# Per-user install location used by `tcu service`.
install: app
	mkdir -p "$(HOME)/Applications"
	rm -rf "$(HOME)/Applications/Other Mouse.app"
	cp -R "$(APP)" "$(HOME)/Applications/"

# Developer ID build in a drag-to-Applications disk image.
# The DMG: Amore lays out the window (icons, background slot), then Resources/dmg/dress.sh puts in our background and
# the disk icon, and signs, notarizes and staples it. Regenerate the background with: swift Resources/dmg/make-art.swift
dmg:
	@test -n "$(DIST_IDENTITY)" || { echo "No 'Developer ID Application' identity in the keychain (set DIST_IDENTITY)."; exit 1; }
	$(MAKE) app plugin SIGN_IDENTITY="$(DIST_IDENTITY)"
	rm -f build/amore.dmg "$(DMG)"
	"$(AMORE)" create-dmg "$(APP)" --output build/amore.dmg --codesign-identity "$(DIST_IDENTITY)" --skip-notarization --no-watermark
	Resources/dmg/dress.sh build/amore.dmg "$(DMG)" "$(DIST_IDENTITY)" "$(NOTARY_PROFILE)"
	rm -f build/amore.dmg
	@echo "Built $(DMG)"

clean:
	rm -rf build .build

# Uploads the DMG (Amore takes it as built: already signed, notarized and stapled), signs it for Sparkle and adds it
# to the feed as a draft. Bump ../../VERSION (the build number must go up), then: make release NOTES="What changed."
# Publish after testing the draft: amore releases list -b com.othermouse.app; amore releases update <id> -b com.othermouse.app --published true
release: check-build-number
	$(MAKE) dmg
	"$(AMORE)" release "$(DMG)" --draft --release-notes "$(or $(NOTES),Other Mouse $(VERSION))"

# Stops a release whose build number isn't above every build already on Amore (drafts included): Sparkle only offers
# an update with a higher CFBundleVersion.
check-build-number:
	@rows=$$("$(AMORE)" releases list -b com.othermouse.app) || { echo "Cannot read Amore releases."; exit 1; }; \
	last=$$(printf '%s\n' "$$rows" | awk 'NR>1 && $$3 ~ /^[0-9]+$$/ { seen=1; if ($$3+0 > m) m=$$3+0 } END { if (!seen) exit 1; print m+0 }') || { echo "No valid build numbers returned by Amore."; exit 1; }; \
	case "$(BUILD_NUMBER)" in ''|*[!0-9]*) echo "Invalid build number."; exit 1;; esac; \
	if [ "$(BUILD_NUMBER)" -le "$$last" ]; then \
	  echo "Build $(BUILD_NUMBER) isn't above build $$last on Amore. Bump line 2 of VERSION."; exit 1; \
	fi; echo "Build $(BUILD_NUMBER) (last on Amore: $$last)"
