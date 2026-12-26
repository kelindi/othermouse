// swift-tools-version: 6.0
// Other Mouse native macOS driver (internal name tcu). Sparkle is the one external dependency (app updates).
import PackageDescription

let package = Package(
    name: "TCUNative",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TCUService", targets: ["TCUService"]),
        .executable(name: "TCUClient", targets: ["TCUClient"]),
        .library(name: "TCULockScreenPlugin", type: .dynamic, targets: ["TCULockScreenPlugin"]),
    ],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.8.1")],
    targets: [
        // Shared contract: Codable wire messages, router, errors, activity hooks. No AppKit.
        .target(name: "TCUProtocol"),
        // Unix-socket JSON-RPC 2.0 server/client, framing, peer authentication.
        .target(name: "TCUIPC", dependencies: ["TCUProtocol"]),
        // AX extraction, tree transform, text render/diff, element refetch, window screenshots.
        .target(name: "TCUPerception", dependencies: ["TCUProtocol"]),
        // AX-first actions, CGEvent-to-pid fallback, background focus handling, keysyms, paste.
        .target(name: "TCUActions", dependencies: ["TCUProtocol", "TCUPerception"]),
        // App resolution, policy gate, consent cards, permissions UI, sessions, Esc tap, turn end, lock state.
        .target(name: "TCUPolicy", dependencies: ["TCUProtocol", "TCUOverlay", "TCUDesk", .product(name: "Sparkle", package: "Sparkle")]),
        // Desks: headless virtual displays that hold the windows of apps an agent launched (off by default).
        .target(name: "TCUDesk", dependencies: ["TCUProtocol", "TCUDeskSPI"]),
        // The private CGVirtualDisplay classes, looked up at run time (ObjC, ARC).
        .target(name: "TCUDeskSPI", cSettings: [.unsafeFlags(["-fobjc-arc"])]),
        // Agent cursor, lens, banner (reacts to AgentActivityHub events).
        .target(name: "TCUOverlay", dependencies: ["TCUProtocol"]),
        // Floating PiP viewer of the controlled window; for a desk app, its desk (bring here / send back, click to control).
        .target(name: "TCUViewer", dependencies: ["TCUProtocol", "TCUOverlay", "TCUActions", "TCUDesk"]),
        // Messages, Calendar, Contacts, Record & Replay, Appshot, lock-screen broker.
        .target(name: "TCUExtras", dependencies: ["TCUProtocol", "TCUPerception", "TCUPolicy"]),

        .executableTarget(
            name: "TCUService",
            dependencies: ["TCUProtocol", "TCUIPC", "TCUPerception", "TCUActions", "TCUPolicy",
                           "TCUOverlay", "TCUViewer", "TCUExtras", "TCUDesk"],
            // Sparkle.framework ships in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(name: "TCUClient", dependencies: ["TCUProtocol", "TCUIPC"]),
        // Standalone fake-environment regression runner; does not launch the driver or real apps.
        .executableTarget(name: "SpatialPolicySmoke", dependencies: ["TCUPolicy", "TCUProtocol"]),
        // SecurityAgent mechanism; wrapped into TCULockScreen.bundle by the Makefile.
        .target(name: "TCULockScreenPlugin"),

        .testTarget(name: "TCUProtocolTests", dependencies: ["TCUProtocol"]),
        .testTarget(name: "TCUIPCTests", dependencies: ["TCUIPC"]),
        .testTarget(name: "TCUPerceptionTests", dependencies: ["TCUPerception"]),
        .testTarget(name: "TCUActionsTests", dependencies: ["TCUActions"]),
        .testTarget(name: "TCUPolicyTests", dependencies: ["TCUPolicy"]),
        .testTarget(name: "TCUDeskTests", dependencies: ["TCUDesk"]),
        .testTarget(name: "TCUOverlayTests", dependencies: ["TCUOverlay"]),
        .testTarget(name: "TCUViewerTests", dependencies: ["TCUViewer"]),
        .testTarget(name: "TCUExtrasTests", dependencies: ["TCUExtras"]),
    ]
)
