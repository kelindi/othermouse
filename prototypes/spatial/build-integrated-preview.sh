#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
native="$root/native/macos"
out="${1:-/tmp/othermouse-integrated-preview}"
sdk="${SPATIAL_PREVIEW_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
mkdir -p "$out"
"$root/prototypes/spatial/build.sh" "$out"
# Do not replace a dependency lock with a cached version during this local build.
test -z "$(git -C "$root" status --porcelain -- native/macos/Package.resolved)"
lock="$(mktemp)"
cp "$native/Package.resolved" "$lock"
trap 'cp "$lock" "$native/Package.resolved"; rm -f "$lock"' EXIT
(cd "$native" && swift build --build-system native --skip-update --sdk "$sdk" --product TCUService -j 2)
app="$out/Other Mouse Preview.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp "$native/Resources/brand/AppIcon.icns" "$app/Contents/Resources/"
if [ -d "$native/Resources/fonts" ]; then ditto "$native/Resources/fonts" "$app/Contents/Resources/fonts"; fi
cp "$native/.build/debug/TCUService" "$app/Contents/MacOS/TCUService"
framework="$native/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
test -d "$framework"
ditto "$framework" "$app/Contents/Frameworks/Sparkle.framework"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.othermouse.spatial-preview</string>
<key>CFBundleName</key><string>Other Mouse</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleDisplayName</key><string>Other Mouse Local</string>
<key>CFBundleExecutable</key><string>TCUService</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.3</string>
<key>LSUIElement</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Send only requests you explicitly choose to send to your configured Dot conversation in Messages.</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
qa="$out/Spatial QA.app"
mkdir -p "$qa/Contents/MacOS"
xcrun swiftc -parse-as-library -target arm64-apple-macos14.0 -sdk "$sdk" "$root/prototypes/spatial/QATarget.swift" -o "$qa/Contents/MacOS/SpatialQA"
cat > "$qa/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.othermouse.spatialqa</string>
<key>CFBundleName</key><string>Spatial QA</string>
<key>CFBundleExecutable</key><string>SpatialQA</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
echo "$app"
