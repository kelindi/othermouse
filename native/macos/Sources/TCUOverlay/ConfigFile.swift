import CoreGraphics
import Foundation

/// Read-modify-write of `~/.tcu/config.json` for the Settings window. Only the keys a writer
/// knows are touched; every other key (other top-level sections, unknown keys inside `overlay`) is kept.
public enum ConfigFile {
    /// Posted (on the writer's thread) after every successful `write`, so in-process UIs refresh at once
    /// instead of waiting for their next activity event.
    public static let didChange = Notification.Name("com.othermouse.configDidChange")

    public struct Unreadable: Error, CustomStringConvertible {
        public var description: String
    }

    /// The file's top-level object; `[:]` when the file does not exist. Throws when it exists but is not a
    /// JSON object, so a hand-edit with a typo is never overwritten.
    public static func read(_ url: URL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Unreadable(description: "\(url.path) is not valid JSON. Fix or remove it to save settings.")
        }
        return root
    }

    /// Atomic write (temp file + rename), pretty-printed with sorted keys, `~/.tcu` created 0700.
    public static func write(_ root: [String: Any], to url: URL, mode: Int = 0o644) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0a)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// Sets (or with `nil` removes) the value at `path`, creating objects on the way and pruning objects
    /// that end up empty.
    public static func set(_ root: inout [String: Any], _ path: [String], _ value: Any?) {
        guard let key = path.first else { return }
        if path.count == 1 { root[key] = value; return }
        var child = root[key] as? [String: Any] ?? [:]
        set(&child, Array(path.dropFirst()), value)
        root[key] = child.isEmpty ? nil : child
    }
}

extension OverlayConfig {
    /// Every `overlay` key as (path inside `overlay`, JSON value). Numbers are rounded to 3 decimals
    /// so slider steps don't write `0.30000000000000004`.
    public var jsonFields: [(path: [String], value: Any)] {
        func n(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
        return [
            (["accentColor"], accentColor.hex), (["direction"], rightToLeft ? "rtl" : "ltr"), (["locale"], locale),
            (["presence"], presence.rawValue),
            (["strings", "usingComputer"], usingComputer), (["strings", "escToCancel"], escToCancel),
            (["cursor", "enabled"], cursor.enabled), (["cursor", "color"], cursor.color?.hex ?? NSNull()),
            (["cursor", "style"], cursor.style.rawValue),
            (["cursor", "scale"], n(cursor.scale)), (["cursor", "fill"], cursor.fill.json),
            (["cursor", "outline"], cursor.outline.hex), (["cursor", "outlineWidth"], n(cursor.outlineWidth)),
            (["cursor", "fog"], cursor.fog), (["cursor", "fogOpacity"], n(cursor.fogOpacity)),
            (["cursor", "fogRadius"], n(cursor.fogRadius)),
            (["cursor", "trail"], cursor.trail.rawValue), (["cursor", "gap"], n(cursor.gap)),
            (["cursor", "trailColor"], cursor.trailColor.hex), (["cursor", "trailStates"], cursor.trailStates),
        ] + OverlayConfig.TrailColors.keys.map { (["cursor", "trailColors", $0.0], cursor.trailColors[keyPath: $0.1].hex) } + [
            (["motion", "speed"], n(motion.speed)), (["motion", "damping"], n(motion.damping)), (["motion", "arc"], n(motion.arc)),
            (["motion", "rotate"], motion.rotate), (["motion", "stretch"], motion.stretch),
            (["motion", "maxWaitMs"], n(motion.maxWaitMs)),
            (["click", "press"], click.press), (["click", "pressScale"], n(click.pressScale)),
            (["click", "ripple"], click.ripple), (["click", "rippleColor"], click.rippleColor.json),
            (["banner", "enabled"], banner.enabled), (["banner", "position"], banner.position.rawValue),
            (["viewer", "mode"], viewer.mode.rawValue), (["viewer", "size"], n(viewer.size)),
            (["viewer", "corner"], viewer.corner.rawValue), (["viewer", "showCursor"], viewer.showCursor),
        ]
    }

    /// Writes this config into a parsed config file. Write policy: a key equal to its default is removed,
    /// any other key is written, so the file only holds what the user changed and future default changes
    /// reach everyone else. Unknown keys are left alone. The legacy top-level `viewer: "off"` is dropped
    /// (it is already reflected in `viewer.mode`).
    public func store(in root: inout [String: Any]) {
        if (root["viewer"] as? String) == "off" { root["viewer"] = nil }
        if !(root["overlay"] is [String: Any]) { root["overlay"] = nil }
        for (field, def) in zip(jsonFields, OverlayConfig().jsonFields) {
            let same = (field.value as AnyObject).isEqual(def.value)
            ConfigFile.set(&root, ["overlay"] + field.path, same ? nil : field.value)
        }
        // Lives under `ui` (the policy UIs draw the title cards); "small" is the default.
        if !(root["ui"] is [String: Any]) { root["ui"] = nil }
        ConfigFile.set(&root, ["ui", "titleCards"], titleCardsLarge ? "large" : nil)
    }
}

extension OverlayConfig.Paint {
    var json: String {
        switch self { case .auto: "auto"; case .accent: "accent"; case .color(let c): c.hex }
    }
}

extension RGBA {
    /// `#rrggbb`, or `#rrggbbaa` when not opaque (lowercase).
    public var hex: String {
        func byte(_ x: Double) -> String { String(format: "%02x", Int((min(max(x, 0), 1) * 255).rounded())) }
        return "#" + byte(r) + byte(g) + byte(b) + (a < 0.999 ? byte(a) : "")
    }

    /// Any CGColor, converted to sRGB (color pickers hand out P3 or generic colors).
    public init?(_ color: CGColor) {
        guard let c = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
              let v = c.components, v.count >= 4 else { return nil }
        self.init(r: Double(v[0]), g: Double(v[1]), b: Double(v[2]), a: Double(v[3]))
    }
}
