#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun swiftc -swift-version 6 -target arm64-apple-macos14.0 "$root/native/macos/Sources/TCUPolicy/SpatialDotRoute.swift" "$root/prototypes/spatial/SpatialDotSmoke.swift" -o "$out/test"
"$out/test"
