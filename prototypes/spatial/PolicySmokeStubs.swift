import Foundation

// The isolated runner deliberately excludes live environment and consent UI.
// These symbols are not a replacement driver. Any accidental live use fails.
extension PolicyEngine.Environment {
    public static var live: PolicyEngine.Environment { fatalError("Live environment forbidden in smoke") }
}
enum ConsentPanel {
    static func confirm(title: String, question: String, detail: String, allow: String, deadline: Date) async -> Bool {
        fatalError("Native consent UI forbidden in smoke")
    }
}
enum PauseState {
    static let isPaused = false
    static let message = "Paused"
}
