import Foundation
import Testing
@testable import TCUProtocol

/// testdata/ipc/*.json is the cross-language contract. Both the Swift types here and the TS
/// client must round-trip every fixture unchanged.
private let ipcDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("testdata/ipc")

private func roundTrip<T: Codable>(_ type: T.Type, _ value: Any) throws -> Bool {
    let data = try JSONSerialization.data(withJSONObject: value)
    let decoded = try JSONDecoder().decode(T.self, from: data)
    let reencoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
    return NSDictionary(dictionary: ["v": reencoded]).isEqual(to: ["v": value])
}

private func check<R: TCURequest>(_ type: R.Type, file: String) throws {
    let url = ipcDir.appendingPathComponent(file)
    let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    #expect(try roundTrip(R.self, fixture["request"]!), "request \(file)")
    #expect(try roundTrip(R.Response.self, fixture["response"]!), "response \(file)")
}

@Test func coreFixturesRoundTrip() throws {
    try check(ComputerUseIPCListAppsRequest.self, file: "ComputerUseIPCListAppsRequest.json")
    try check(ComputerUseIPCAppPolicyRequest.self, file: "ComputerUseIPCAppPolicyRequest.json")
    try check(ComputerUseIPCAppGetSnapshotRequest.self, file: "ComputerUseIPCAppGetSnapshotRequest.json")
    try check(ComputerUseIPCAppStartRequest.self, file: "ComputerUseIPCAppStartRequest.json")
    try check(ComputerUseIPCAppStopRequest.self, file: "ComputerUseIPCAppStopRequest.json")
    try check(ComputerUseIPCAppModifyRequest.self, file: "ComputerUseIPCAppModifyRequest.json")
    try check(ComputerUseIPCTurnEndedRequest.self, file: "ComputerUseIPCTurnEndedRequest.json")
    try check(ComputerUseIPCFrontmostWindowRequest.self, file: "ComputerUseIPCFrontmostWindowRequest.json")
    try check(ComputerUseIPCStartAudioRecordingRequest.self, file: "ComputerUseIPCStartAudioRecordingRequest.json")
    try check(ComputerUseIPCStopAudioRecordingRequest.self, file: "ComputerUseIPCStopAudioRecordingRequest.json")
    try check(TCUPermissionsStatusRequest.self, file: "TCUPermissionsStatusRequest.json")
    try check(TCUViewerRequest.self, file: "TCUViewerRequest.json")
    try check(TCUShowSettingsRequest.self, file: "TCUShowSettingsRequest.json")
}

@Test func actionFixturesRoundTrip() throws {
    let files = try FileManager.default.contentsOfDirectory(atPath: ipcDir.path)
        .filter { $0.hasPrefix("ComputerUseIPCAppPerformActionRequest.") }
    #expect(files.count == 10)
    for file in files { try check(ComputerUseIPCAppPerformActionRequest.self, file: file) }
}
