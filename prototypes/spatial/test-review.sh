#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
native="$root/native/macos/Sources/TCUPolicy"
xcrun swiftc -target arm64-apple-macos14.0 "$native/SpatialModel.swift" "$native/SpatialReviewModel.swift" "$root/prototypes/spatial/SpatialReviewTests.swift" -o "$out/test"
"$out/test"
