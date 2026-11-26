import CoreGraphics
import Foundation

// The desk viewer's pure parts (unit-tested): what it shows, where a point in the video lands on the desk, the control
// mode, and how the hover strip fits the card. The AppKit side is ViewerPanel / ViewerController (Viewer.swift).

/// What the viewer streams for an app on a desk. One window: that window, cropped tight (what the viewer shows for any
/// app). More than one window on the desk: all of them together, cropped to their union. Either way only the desk
/// apps' windows are captured (never the desk's wallpaper or menu bar), so empty space shows the card's own background.
public enum DeskViewContent: Equatable, Sendable {
    case window(CGWindowID, CGRect)
    /// Global top-left points: the union of the windows plus `margin` (`topMargin` above), kept inside the desk below
    /// its menu bar.
    case desk(CGRect)

    public struct Window: Equatable, Sendable {
        public var id: CGWindowID, bounds: CGRect
        public init(id: CGWindowID, bounds: CGRect) { self.id = id; self.bounds = bounds }
    }

    public static let margin: CGFloat = 16
    /// Above the windows: space for the hover strip, so the name and buttons sit on the card, not on a title bar.
    public static let topMargin: CGFloat = 48
    /// The desk's menu bar band (a virtual display at 1x), never part of the crop.
    public static let menuBar: CGFloat = 25

    /// `windows`: the agent's normal windows on the desk (front to back); `focus`: the one the agent last used.
    public static func choose(focus: CGWindowID?, windows: [Window], desk: CGRect) -> DeskViewContent? {
        guard !windows.isEmpty else { return nil }
        if windows.count == 1 { return .window(windows[0].id, windows[0].bounds) }
        let union = windows.dropFirst().reduce(windows[0].bounds) { $0.union($1.bounds) }
        var area = desk
        area.origin.y += menuBar
        area.size.height -= menuBar
        let padded = CGRect(x: union.minX - margin, y: union.minY - topMargin, width: union.width + 2 * margin,
                            height: union.height + margin + topMargin)
        let crop = padded.intersection(area)
        return .desk(crop.isNull ? union : crop.integral)
    }

    /// The global rect the video shows.
    public var source: CGRect {
        switch self {
        case .window(_, let r), .desk(let r): r
        }
    }
}

/// Video ↔ desk coordinates. The video is the source rect aspect-fitted into `box` (layer space, y up), the same fit
/// the agent cursor uses.
public enum DeskViewMapping {
    public static func fit(_ source: CGRect, in box: CGRect) -> (rect: CGRect, scale: CGFloat) {
        guard source.width > 0, source.height > 0 else { return (.zero, 0) }
        let k = min(box.width / source.width, box.height / source.height)
        let w = source.width * k, h = source.height * k
        return (CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h), k)
    }

    /// A point in the video (y up) → the global point it shows (top-left). nil outside the picture.
    public static func global(_ p: CGPoint, box: CGRect, source: CGRect) -> CGPoint? {
        let (f, k) = fit(source, in: box)
        guard k > 0, f.contains(p) else { return nil }
        return CGPoint(x: source.minX + (p.x - f.minX) / k, y: source.minY + (f.maxY - p.y) / k)
    }

    /// The inverse: a global point → where it shows in the video (y up).
    public static func video(_ g: CGPoint, box: CGRect, source: CGRect) -> CGPoint {
        let (f, k) = fit(source, in: box)
        return CGPoint(x: f.minX + (g.x - source.minX) * k, y: f.maxY - (g.y - source.minY) * k)
    }

    /// A window on the desk, front to back, with its layer (menus and popovers sit above layer 0).
    public struct Hit: Equatable, Sendable {
        public var id: CGWindowID, pid: Int32, layer: Int, bounds: CGRect
        public init(id: CGWindowID, pid: Int32, layer: Int, bounds: CGRect) {
            self.id = id; self.pid = pid; self.layer = layer; self.bounds = bounds
        }
    }

    /// The window a click at global `p` lands in: the frontmost one of `pids` that contains it (layers below the
    /// system's own, so a desk app's open menu wins over its window).
    public static func target(at p: CGPoint, windows: [Hit], pids: Set<Int32>) -> Hit? {
        windows.first { pids.contains($0.pid) && $0.layer >= 0 && $0.layer < 1000 && $0.bounds.contains(p) }
    }
}

/// Stepping in: the viewer forwards the user's input to the desk app only after one click into the video.
/// `off` → hover shows the hint (`hint`) → a click takes control (that click is not forwarded) → `controlling`: clicks,
/// scrolls and keys go to the app. Esc releases it (the Esc is swallowed: it neither reaches the app nor stops agents);
/// so does the pointer leaving the video (after any drag ends), the app leaving its desk, or the viewer hiding.
public struct DeskControl: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case off, hint, controlling }
    public enum Event: Equatable, Sendable {
        case hover(Bool)
        case click
        case escape
    }
    /// What the caller does with the input that caused the event.
    public enum Effect: Equatable, Sendable { case pass, swallow, forward }

    public private(set) var phase = Phase.off
    /// The app can be controlled from the viewer (on a desk, viewer expanded).
    public var available = false {
        didSet { if !available { phase = .off } }
    }

    public init(available: Bool = false) { self.available = available }

    public var isControlling: Bool { phase == .controlling }

    @discardableResult
    public mutating func handle(_ event: Event) -> Effect {
        switch (event, phase) {
        case (_, _) where !available:
            return .pass
        case (.hover(true), .off):
            phase = .hint
            return .pass
        case (.hover(false), _):
            phase = .off
            return .pass
        case (.click, .hint), (.click, .off):
            phase = .controlling
            return .swallow
        case (.click, .controlling):
            return .forward
        case (.escape, .controlling):
            phase = .hint
            return .swallow
        default:
            return .pass
        }
    }
}

/// The hover strip across the top of the card: the app name on the left, then (desk apps) the move button and the
/// close button on the right. Buttons keep 24 pt hit targets; on a narrow card the name goes first, then the move
/// button's label, so nothing is ever squeezed into a truncation.
public struct StripLayout: Equatable, Sendable {
    public static let height: CGFloat = 30, button: CGFloat = 24, inset: CGFloat = 4, gap: CGFloat = 2

    public var title: CGRect?
    public var move: CGRect?
    public var moveShowsLabel = false
    public var close: CGRect

    /// `width`, `height`: the card's; `titleWidth`: the name's full width; `labelWidth`: the move pill with its label
    /// (nil: not a desk app). Frames are card-local, y up. The name shows whole or not at all, and the move button
    /// keeps its label whenever it fits (the label says more than the name, which the video shows anyway).
    public static func compute(width: CGFloat, height: CGFloat, titleWidth: CGFloat, labelWidth: CGFloat?) -> StripLayout {
        let mid = height - Self.height / 2
        let close = CGRect(x: width - inset - button, y: mid - button / 2, width: button, height: button)
        var right = close.minX - gap
        var out = StripLayout(close: close)
        if let labelWidth {
            let withLabel = right - labelWidth >= inset
            let w = withLabel ? labelWidth : button
            out.move = CGRect(x: right - w, y: mid - button / 2, width: w, height: button)
            out.moveShowsLabel = withLabel
            right = out.move!.minX - 8
        }
        let t = ceil(titleWidth)
        if t > 0, 10 + t <= right { out.title = CGRect(x: 10, y: mid - 8, width: t, height: 16) }
        return out
    }
}

/// Which wording the desk footer shows: the longest of `widths` (longest first) that fits `width`. nil: none fits (the
/// caller shows the last, shortest one).
public enum FooterLayout {
    public static func choose(width: CGFloat, widths: [CGFloat]) -> Int? {
        widths.firstIndex { $0 <= width - 4 }
    }
}
