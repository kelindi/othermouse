#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-/tmp/othermouse-spatial-preview}"
mkdir -p "$out"
xcrun swiftc -target arm64-apple-macos14.0 ../../native/macos/Sources/TCUPolicy/SpatialModel.swift SpatialTests.swift -o "$out/spatial-tests"
"$out/spatial-tests"
echo "Spatial model tests passed; use build-integrated-preview.sh for the native app."
