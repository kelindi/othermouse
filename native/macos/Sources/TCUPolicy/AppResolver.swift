import AppKit
import CoreServices
import TCUProtocol

/// An installed app the agent may target (resolution result, before any session exists).
public struct AppTarget: Sendable, Equatable {
    public var bundleIdentifier: String
    public var appPath: String
    public var displayName: String

    public init(bundleIdentifier: String, appPath: String, displayName: String) {
        self.bundleIdentifier = bundleIdentifier
        self.appPath = appPath
        self.displayName = displayName
    }
}

/// App resolution and the ListApps inventory.
public enum AppResolver {
    public static func resolve(_ input: String) throws -> AppTarget {
        let fm = FileManager.default
        // 1. Absolute .app path.
        if input.hasPrefix("/") && input.hasSuffix(".app") && fm.fileExists(atPath: input) {
            guard let target = target(atPath: input) else { throw invalid(input) }
            return target
        }
        // 2. Bundle identifier.
        if input.contains(".") && !input.contains("/") {
            let paths = unique(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: input).map { $0.standardizedFileURL.path })
            if paths.count == 1, let t = target(atPath: paths[0]) { return t }
            if paths.count > 1 {
                let running = Set(NSRunningApplication.runningApplications(withBundleIdentifier: input)
                    .compactMap { $0.bundleURL?.standardizedFileURL.path })
                if let path = paths.first(where: running.contains), let t = target(atPath: path) { return t }
                throw ServiceError(.ambiguousApp,
                    "Multiple apps share this bundle identifier: \(paths.joined(separator: ", ")). Pass a full app path.")
            }
        }
        // 3. Display name: running apps, then Spotlight, then the standard folders.
        let lowered = input.lowercased()
        var paths = NSWorkspace.shared.runningApplications
            .filter { $0.localizedName?.lowercased() == lowered }
            .compactMap { $0.bundleURL?.standardizedFileURL.path }
        if paths.isEmpty {
            let name = input.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            paths = spotlight("kMDItemContentType == \"com.apple.application-bundle\" && "
                + "(kMDItemDisplayName == \"\(name)\"c || kMDItemDisplayName == \"\(name).app\"c)").map(\.path)
        }
        if paths.isEmpty {
            let base = input.hasSuffix(".app") ? input : input + ".app"
            let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                        fm.homeDirectoryForCurrentUser.path + "/Applications"]
            paths = dirs.map { $0 + "/" + base }.filter { fm.fileExists(atPath: $0) }
        }
        let targets = unique(paths).compactMap(target(atPath:))
        guard let first = targets.first else { throw invalid(input) }
        let ids = Set(targets.map(\.bundleIdentifier))
        if ids.count > 1 {
            throw ServiceError(.ambiguousApp,
                "Multiple apps share this bundle identifier: \(targets.map(\.appPath).joined(separator: ", ")). Pass a full app path.")
        }
        return first
    }

    static func invalid(_ input: String) -> ServiceError {
        ServiceError(.invalidApp, "Could not find an app named '\(input)'. Use cua.listApps() and pass a bundle identifier.")
    }

    public static func target(atPath path: String) -> AppTarget? {
        guard let id = Bundle(path: path)?.bundleIdentifier else { return nil }
        return AppTarget(bundleIdentifier: id, appPath: path, displayName: displayName(path: path, bundleID: id))
    }

    static func displayName(path: String, bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.bundleURL?.standardizedFileURL.path == path }), let name = running.localizedName {
            return name
        }
        let name = FileManager.default.displayName(atPath: path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    // MARK: ListApps

    public static func listApps(now: Date = Date()) -> [ComputerUseIPCDiscoveredApp] {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var apps: [String: ComputerUseIPCDiscoveredApp] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, apps[id] == nil else { continue }
            let path = app.bundleURL?.standardizedFileURL.path
            let usage = path.flatMap { MDItemCreate(kCFAllocatorDefault, $0 as CFString) }.map(SpotlightItem.init)
            apps[id] = ComputerUseIPCDiscoveredApp(
                displayName: app.localizedName ?? usage?.displayName ?? id, bundleIdentifier: id, appPath: path,
                lastUsedDate: usage?.lastUsedRanking, useCount: usage?.useCount,
                isRunning: true, isFrontmost: app.processIdentifier == frontPID)
        }
        let recent = spotlight("kMDItemContentType == \"com.apple.application-bundle\" && "
            + "kMDItemLastUsedDate >= \(now.timeIntervalSinceReferenceDate - 14 * 86400)")
        for item in recent {
            guard let id = item.bundleIdentifier, apps[id] == nil else { continue }
            apps[id] = ComputerUseIPCDiscoveredApp(
                displayName: item.displayName ?? id, bundleIdentifier: id, appPath: item.path,
                lastUsedDate: item.lastUsedRanking, useCount: item.useCount, isRunning: false, isFrontmost: false)
        }
        return sorted(Array(apps.values))
    }

    /// Running first; then lastUsedDate desc (missing last), useCount desc, displayName asc.
    static func sorted(_ apps: [ComputerUseIPCDiscoveredApp]) -> [ComputerUseIPCDiscoveredApp] {
        apps.sorted { a, b in
            if a.isRunning != b.isRunning { return a.isRunning }
            if a.lastUsedDate != b.lastUsedDate {
                guard let da = a.lastUsedDate else { return false }
                guard let db = b.lastUsedDate else { return true }
                return da > db
            }
            if a.useCount != b.useCount { return (a.useCount ?? -1) > (b.useCount ?? -1) }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }

    // MARK: Spotlight

    struct SpotlightItem {
        var path: String
        var displayName: String?
        var bundleIdentifier: String?
        var lastUsedRanking: Date?
        var useCount: Int?

        init(_ item: MDItem) {
            func attr<T>(_ key: String) -> T? { MDItemCopyAttribute(item, key as CFString) as? T }
            path = attr("kMDItemPath") ?? ""
            let name: String? = attr("kMDItemDisplayName")
            displayName = name.map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
            bundleIdentifier = attr("kMDItemCFBundleIdentifier")
            lastUsedRanking = attr("kMDItemLastUsedDate_Ranking")
            useCount = (attr("kMDItemUseCount") as NSNumber?)?.intValue
        }
    }

    /// Synchronous MDQuery (no run loop needed). `$time` isn't used so the cutoff is an absolute
    /// CFAbsoluteTime, which MDQuery accepts for date attributes.
    static func spotlight(_ query: String) -> [SpotlightItem] {
        guard let q = MDQueryCreate(kCFAllocatorDefault, query as CFString, nil, nil),
              MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        return (0..<MDQueryGetResultCount(q)).compactMap { i in
            guard let raw = MDQueryGetResultAtIndex(q, i) else { return nil }
            let item = SpotlightItem(Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue())
            return item.path.isEmpty ? nil : item
        }
    }
}
