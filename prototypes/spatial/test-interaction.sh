#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
native="$root/native/macos/Sources/TCUPolicy"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
# Compile the actual interactive views with no service, global hotkey or app dispatch.
sed -n '/^@MainActor final class SelectorView:/,/^\/\/\/ Noninteractive focus veil/p' "$native/SpatialPanel.swift" | sed '$d' > "$out/Views-body.swift"
{ printf 'import AppKit\nimport CoreGraphics\n'; cat "$out/Views-body.swift"; } > "$out/Views.swift"
xcrun swiftc -target arm64-apple-macos14.0 -sdk "${SPATIAL_PREVIEW_SDK:-$(xcrun --sdk macosx --show-sdk-path)}" "$native/SpatialModel.swift" "$out/Views.swift" "$root/prototypes/spatial/SpatialInteractionSmoke.swift" -o "$out/test"
"$out/test"
