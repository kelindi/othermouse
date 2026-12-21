import Foundation
import Testing
@testable import TCUPolicy

@Test func onlyAppBundlesStartSparkle() {
    #expect(!Support.supportsUpdates(URL(fileURLWithPath: "/project/.build/debug", isDirectory: true)))
    #expect(!Support.supportsUpdates(URL(fileURLWithPath: "/project/.build/release", isDirectory: true)))
    #expect(Support.supportsUpdates(URL(fileURLWithPath: "/Applications/Other Mouse.app", isDirectory: true)))
}
