#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-/tmp/othermouse-spatial-preview}"
mkdir -p "$out/Spatial Collaboration.app/Contents/MacOS"
xcrun swiftc -target arm64-apple-macos14.0 SpatialModel.swift SpatialTests.swift -o "$out/spatial-tests"
"$out/spatial-tests"
xcrun swiftc -target arm64-apple-macos14.0 SpatialModel.swift SpatialApp.swift -o "$out/Spatial Collaboration.app/Contents/MacOS/SpatialCollaboration"
cat > "$out/Spatial Collaboration.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.othermouse.spatialcollaboration</string>
<key>CFBundleName</key><string>Spatial Collaboration</string>
<key>CFBundleDisplayName</key><string>Spatial Collaboration</string>
<key>CFBundleExecutable</key><string>SpatialCollaboration</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
echo "$out/Spatial Collaboration.app"
