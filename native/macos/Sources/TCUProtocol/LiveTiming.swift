import Foundation

/// Opt-in local timing only. Never log app names, labels, or frame data.
public struct LiveTiming {
    private static let enabled = ProcessInfo.processInfo.environment["TCU_LIVE_TIMING"] == "1"
    private var last = DispatchTime.now().uptimeNanoseconds
    public init() {}
    public mutating func record(_ stage: StaticString) {
        guard Self.enabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let us = (now - last) / 1000
        FileHandle.standardError.write(Data("live-us \(stage) \(us)\n".utf8))
        last = now
    }
}
