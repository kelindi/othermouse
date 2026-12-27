#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
native="$root/native/macos/Sources"
out="$(mktemp -d "${TMPDIR:-/tmp}/spatial-policy-smoke.XXXXXX")"
trap 'rm -rf "$out"' EXIT
# Compile the checked-in gate body unchanged, except remove the unused TCUDesk
# import; exclude the live environment extension that can launch/touch apps.
# SwiftUI Settings views and Sparkle are not part of this runner.
awk '/^\/\/ MARK: - Live environment$/{stop=1; exit} $0 != "import TCUDesk" {print} END{if (!stop) exit 1}' "$native/TCUPolicy/PolicyEngine.swift" > "$out/PolicyEngine.swift"
test -s "$out/PolicyEngine.swift"
xcrun swiftc -swift-version 6 -target arm64-apple-macos14.0 -emit-library -emit-module -module-name TCUProtocol \
  "$native/TCUProtocol/"*.swift -emit-module-path "$out/TCUProtocol.swiftmodule" \
  -Xlinker -install_name -Xlinker @rpath/libTCUProtocol.dylib -o "$out/libTCUProtocol.dylib"
xcrun swiftc -swift-version 6 -target arm64-apple-macos14.0 -emit-library -emit-module -module-name TCUPolicy \
  "$out/PolicyEngine.swift" "$native/TCUPolicy/AppResolver.swift" "$native/TCUPolicy/AgentHosts.swift" \
  "$native/TCUPolicy/PolicyLists.swift" "$root/prototypes/spatial/PolicySmokeStubs.swift" \
  -I "$out" -L "$out" -lTCUProtocol -emit-module-path "$out/TCUPolicy.swiftmodule" \
  -Xlinker -install_name -Xlinker @rpath/libTCUPolicy.dylib -o "$out/libTCUPolicy.dylib"
xcrun swiftc -swift-version 6 -target arm64-apple-macos14.0 "$native/SpatialPolicySmoke/main.swift" \
  -I "$out" -L "$out" -lTCUPolicy -lTCUProtocol -Xlinker -rpath -Xlinker "$out" -o "$out/SpatialPolicySmoke"
"$out/SpatialPolicySmoke"

# Exercise the real queue implementation without the live AppKit coordinator.
awk '/^@MainActor final class SpatialInboxCoordinator/{stop=1; exit} {print} END{if (!stop) exit 1}' "$native/TCUPolicy/SpatialInbox.swift" > "$out/SpatialInbox.swift"
xcrun swiftc -swift-version 6 -target arm64-apple-macos14.0 "$out/SpatialInbox.swift" "$native/TCUPolicy/SpatialModel.swift" "$native/TCUPolicy/Agents.swift" "$native/TCUPolicy/AgentHosts.swift" "$root/prototypes/spatial/SpatialInboxTests.swift" \
  -I "$out" -L "$out" -lTCUProtocol -Xlinker -rpath -Xlinker "$out" -o "$out/SpatialInboxTests"
"$out/SpatialInboxTests"
