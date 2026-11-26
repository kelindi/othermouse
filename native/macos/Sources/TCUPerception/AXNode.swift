import Foundation

/// AX value as the renderer sees it. Integral numbers render as `integer`.
public enum AXNodeValue: Sendable, Equatable, Codable {
    case string(String), int(Int), double(Double), bool(Bool)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else { self = .string(try c.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .bool(let b): try c.encode(b)
        }
    }

    /// A double with no fraction prints and types as an integer (64.0 → `integer`, `64`).
    public static func number(_ d: Double) -> AXNodeValue {
        if d.rounded() == d, abs(d) < 9.0e15 { return .int(Int(d)) }
        return .double(d)
    }

    var text: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return "\(d)"
        case .bool(let b): return b ? "1" : "0"
        }
    }

    /// The state token printed after `settable` for non-string values.
    var typeToken: String? {
        switch self {
        case .string: return nil
        case .int: return "integer"
        case .double: return "float"
        case .bool: return "boolean"
        }
    }
}

public struct AXNodeAction: Sendable, Equatable, Codable {
    public var name: String
    public var description: String
    public init(name: String, description: String) { self.name = name; self.description = description }
}

/// The generic node: the renderer's input, produced from live AX (AXCapture) or test JSON.
public struct AXNode: Sendable, Equatable, Codable {
    public var key: String
    public var role: String
    public var subrole: String?
    public var roleDescription: String?
    public var title: String?
    public var description: String?
    public var value: AXNodeValue?
    public var valueDescription: String?
    public var identifier: String?
    public var help: String?
    public var placeholderValue: String?
    public var url: String?
    public var isSelected: Bool?
    public var isFocused: Bool?
    public var isEnabled: Bool?
    public var isValueSettable: Bool?
    public var isDisclosable: Bool?
    public var isDisclosing: Bool?
    public var actions: [AXNodeAction]?
    public var selectedText: String?
    public var frame: [Double]?
    public var children: [AXNode]?
    /// Live captures fetch at most 500 children; this carries the real count for `(showing 0-500 of N items)`.
    public var totalChildren: Int?

    public init(key: String, role: String) { self.key = key; self.role = role }
}

/// One case file under `testdata/ax/generic/`: `{"steps":[{"full":bool,"root":AXNode}], "thresholds"?}`.
public struct AXGenericCase: Codable, Sendable {
    public struct Step: Codable, Sendable { public var full: Bool?; public var root: AXNode }
    public struct Thresholds: Codable, Sendable { public var bytes: Int?; public var ratio: Double? }
    public var steps: [Step]
    public var thresholds: Thresholds?
    /// Set when the case uses mac-only features; its expected text is reviewed by hand.
    public var handReviewed: String?
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
