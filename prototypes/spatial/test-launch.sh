#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
native="$root/native/macos/Sources/TCUPolicy"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
awk '/^@MainActor enum SpatialLaunch/{exit} {print}' "$native/SpatialLaunch.swift" > "$out/Plan.swift"
xcrun swiftc -target arm64-apple-macos14.0 -sdk "${SPATIAL_PREVIEW_SDK:-$(xcrun --sdk macosx --show-sdk-path)}" "$native/Agents.swift" "$native/AgentHosts.swift" "$out/Plan.swift" "$root/prototypes/spatial/SpatialLaunchSmoke.swift" -o "$out/test"
"$out/test"
