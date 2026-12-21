import Foundation

/// Endpoints in screenshot pixels, top left origin. Empty marks clears the overlay.
public struct TCUAnnotationRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public struct Mark: Codable, Sendable {
        public enum Kind: String, Codable, Sendable { case box, ellipse, underline, label, arrow }
        public enum Color: String, Codable, Sendable { case blue, red, orange, green }
        public let kind: Kind
        public let x, y, x2, y2: Double
        public let color: Color?
        public let text: String?
    }
    public let app: String
    public let marks: [Mark]
    public let durationMs: Int?
}
