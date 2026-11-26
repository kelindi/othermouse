import CoreGraphics
import Foundation
import TCUProtocol

/// Which desks exist, whose they are and which apps are in them. No AppKit (unit-tested).
public struct DeskBook: Sendable, Equatable {
    public struct App: Sendable, Equatable {
        public var pid: Int32
        public var bundleID: String
        public var name: String
        /// Brought to the user's display ("Bring Here", the only thing that sets it); still the desk's, so "Send Back"
        /// knows where. A new process of the same app starts on its desk, whatever an earlier one was.
        public var here = false
        /// When it was adopted (the keeper watches closely for `launchWatch` seconds).
        public var adoptedAt: Date?
    }

    public struct Desk: Sendable, Equatable {
        /// 1…`maxDesks`; also the display's serial number, so macOS restores the slot's parked arrangement.
        public var slot: Int
        /// nil once empty and up for reuse.
        public var conversation: String?
        public var apps: [App] = []
        /// Since when it has had no app (claimed for a launch that has not landed yet, or its last app quit).
        public var emptySince: Date?
    }

    /// Displays are a scarce, leaky resource (ids are never reused, each create/release leaks Mach ports).
    public static let maxDesks = 4
    /// An empty desk waits this long for its conversation (or another) to launch something before it is released.
    public static let idleGrace: TimeInterval = 30

    public private(set) var desks: [Int: Desk] = [:]

    public init() {}

    /// The desk `conversation` launches into: its own; else an empty one (reusing a display beats creating one);
    /// else the lowest free slot (`isNew`: a display must be created). nil when every slot is in use.
    public mutating func claim(_ conversation: String, now: Date = Date()) -> (slot: Int, isNew: Bool)? {
        if let own = desks.values.first(where: { $0.conversation == conversation }) { return (own.slot, false) }
        if let idle = desks.values.filter({ $0.apps.isEmpty && $0.conversation == nil }).min(by: { $0.slot < $1.slot }) {
            desks[idle.slot]?.conversation = conversation
            desks[idle.slot]?.emptySince = now
            return (idle.slot, false)
        }
        guard let free = (1...Self.maxDesks).first(where: { desks[$0] == nil }) else { return nil }
        desks[free] = Desk(slot: free, conversation: conversation, emptySince: now)
        return (free, true)
    }

    /// How long after a launch the keeper checks every 0.1 s (apps restore and move windows in their first seconds).
    public static let launchWatch: TimeInterval = 10

    public mutating func add(_ app: App, slot: Int, now: Date = Date()) {
        guard desks[slot] != nil else { return }
        for s in desks.keys { desks[s]?.apps.removeAll { $0.pid == app.pid } }
        var app = app
        app.here = false
        app.adoptedAt = now
        desks[slot]?.apps.append(app)
        desks[slot]?.emptySince = nil
    }

    public func slot(of pid: Int32) -> Int? { desks.values.first { $0.apps.contains { $0.pid == pid } }?.slot }

    public func app(_ pid: Int32) -> App? { desks.values.lazy.flatMap(\.apps).first { $0.pid == pid } }

    public mutating func setHere(_ pid: Int32, _ here: Bool) {
        guard let slot = slot(of: pid), let i = desks[slot]?.apps.firstIndex(where: { $0.pid == pid }) else { return }
        desks[slot]?.apps[i].here = here
    }

    /// The app quit. Returns its slot when that left the desk empty (it is released after `idleGrace`).
    @discardableResult
    public mutating func remove(_ pid: Int32, now: Date = Date()) -> Int? {
        guard let slot = slot(of: pid) else { return nil }
        desks[slot]?.apps.removeAll { $0.pid == pid }
        guard desks[slot]?.apps.isEmpty == true else { return nil }
        desks[slot]?.emptySince = now
        desks[slot]?.conversation = nil
        return slot
    }

    /// Apps that are not "here" with a window whose centre is off their desk (`windows`: on-screen frames per pid,
    /// `areas`: each desk's bounds by slot). The keeper puts them back.
    public func strays(windows: [Int32: [CGRect]], areas: [Int: CGRect]) -> [Int32] {
        desks.keys.sorted().flatMap { slot -> [Int32] in
            guard let area = areas[slot] else { return [] }
            return (desks[slot]?.apps ?? []).filter { app in
                !app.here && (windows[app.pid] ?? []).contains { !area.contains(CGPoint(x: $0.midX, y: $0.midY)) }
            }.map(\.pid)
        }
    }

    /// Some app was adopted less than `launchWatch` seconds ago.
    public func recentlyAdopted(now: Date = Date()) -> Bool {
        desks.values.flatMap(\.apps).contains { $0.adoptedAt.map { now.timeIntervalSince($0) < Self.launchWatch } ?? false }
    }

    /// Empty desks whose grace ran out.
    public func expired(now: Date = Date()) -> [Int] {
        desks.values.filter { r in r.apps.isEmpty && r.emptySince.map { now.timeIntervalSince($0) >= Self.idleGrace } == true }
            .map(\.slot).sorted()
    }

    public mutating func drop(_ slot: Int) { desks[slot] = nil }

    /// Apps whose windows are on a desk now (not brought here): never frontmost (FocusGuard).
    public var deskPIDs: Set<Int32> { Set(desks.values.flatMap { $0.apps.filter { !$0.here }.map(\.pid) }) }

    public var slots: [Int] { desks.keys.sorted() }

    /// A desk app by pid, bundle id or name (case-insensitive).
    public func find(_ query: String) -> App? {
        let all = desks.keys.sorted().flatMap { desks[$0]!.apps }
        if let pid = Int32(query) { return all.first { $0.pid == pid } }
        return all.first { $0.bundleID == query } ?? all.first { $0.name.caseInsensitiveCompare(query) == .orderedSame }
    }
}

/// Where desks sit in the global display arrangement and what the pointer may do there. Pure.
public enum DeskGeometry {
    /// Desk size in points (1x). Agents' screenshots of desk apps are 1 px per point.
    public static let size = CGSize(width: 1440, height: 900)

    /// Desks are Retina displays: 2x backing, so apps render at 2x and the viewer stays sharp on a Retina screen.
    /// Geometry (parking, the fence, AX, cascade) stays in points.
    public static let scale = 2

    /// A display mode as `CGDisplayMode` reports it: points and backing pixels.
    public struct Mode: Equatable, Sendable {
        public var width: Int, height: Int, pixelWidth: Int, pixelHeight: Int
        public init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int) {
            self.width = width; self.height = height; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        }
        public var scale: Int { width > 0 ? pixelWidth / width : 0 }
    }

    /// The mode a desk of `size` points runs in: `size` points at `scale`x backing, else `size` points at 1x (the desk
    /// still works, at 1x). nil: neither is offered (the display is recreated without HiDPI).
    public static func pick(_ modes: [Mode], size: CGSize = size, scale: Int = scale) -> Int? {
        let w = Int(size.width), h = Int(size.height)
        return modes.firstIndex { $0.width == w && $0.height == h && $0.pixelWidth == w * scale && $0.pixelHeight == h * scale }
            ?? modes.firstIndex { $0.width == w && $0.height == h && $0.pixelWidth == w }
    }

    /// Origins for desks of `sizes` (slot order). Each touches the arrangement at one corner only: the first a corner
    /// of a user display (main's bottom-right by default, `physical[0]` is the main display), the next the previous
    /// desk's far corner, so the pointer has nowhere but a single point to cross and no edge to slide along. A chain
    /// that would overlap or share an edge with any user display is skipped for the next corner / display.
    public static func parkOrigins(physical: [CGRect], sizes: [CGSize]) -> [CGPoint] {
        guard let main = physical.first, !sizes.isEmpty else { return [] }
        let directions: [(CGFloat, CGFloat)] = [(1, 1), (-1, 1), (1, -1), (-1, -1)]
        func chain(from anchor: CGRect, _ d: (CGFloat, CGFloat)) -> [CGPoint] {
            var prev = anchor, out: [CGPoint] = []
            for s in sizes {
                let o = CGPoint(x: d.0 > 0 ? prev.maxX : prev.minX - s.width, y: d.1 > 0 ? prev.maxY : prev.minY - s.height)
                out.append(o)
                prev = CGRect(origin: o, size: s)
            }
            return out
        }
        for anchor in physical {
            for d in directions {
                let origins = chain(from: anchor, d)
                let rects = zip(origins, sizes).map { CGRect(origin: $0, size: $1) }
                if !rects.contains(where: { r in physical.contains { blocks(r, $0) } }) { return origins }
            }
        }
        return chain(from: main, (1, 1))
    }

    /// `a` and `b` overlap or share a stretch of edge (touching at a single corner is fine).
    public static func blocks(_ a: CGRect, _ b: CGRect) -> Bool {
        let ox = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let oy = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return (ox >= 0 && oy > 0) || (ox > 0 && oy >= 0)
    }

    /// The pointer containment: a pointer location inside a desk goes to the nearest point of a user display.
    /// nil = leave it.
    public static func clamp(_ p: CGPoint, desks: [CGRect], physical: [CGRect]) -> CGPoint? {
        guard desks.contains(where: { $0.contains(p) }), !physical.isEmpty else { return nil }
        func inside(_ d: CGRect) -> CGPoint {
            CGPoint(x: min(max(p.x, d.minX), d.maxX - 1), y: min(max(p.y, d.minY), d.maxY - 1))
        }
        return physical.map(inside).min { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) }
    }

    /// Top-left for window `index` of size `size` moved into `area`: centered, cascaded 30 pt per window, kept
    /// inside with a margin that clears the menu bar.
    public static func cascade(_ size: CGSize, index: Int, in area: CGRect) -> CGPoint {
        let top: CGFloat = 40, margin: CGFloat = 20, step = CGFloat(index % 8) * 30
        // The low bound wins when the window is larger than the area: its title bar stays reachable.
        func fit(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { max(lo, min(v, hi)) }
        return CGPoint(x: fit(area.midX - size.width / 2 + step, area.minX + margin, area.maxX - size.width - margin),
                       y: fit(area.midY - size.height / 2 + step, area.minY + top, area.maxY - size.height - margin))
    }
}

/// When a launch goes onto a desk, and whether desks are on.
public enum DeskPolicy {
    /// Only apps this launch starts: an app the user already had running is never moved.
    public static func shouldPlace(enabled: Bool, available: Bool, alreadyRunning: Bool) -> Bool {
        enabled && available && !alreadyRunning
    }

    /// `TCU_DESKS=1|0` (DeskText.environmentKey) wins over the config file; off by default.
    public static func enabled(config: Bool, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        switch environment[DeskText.environmentKey] {
        case "1": true
        case "0": false
        default: config
        }
    }
}
