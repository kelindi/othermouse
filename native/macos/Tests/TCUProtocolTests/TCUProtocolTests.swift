import Foundation
import Testing
@testable import TCUProtocol

@Test func actionEncodesExternallyTagged() throws {
    let action = ComputerUseIPCAction.click(at: .elementID("12"), mouseButton: 0, clickCount: 1, duration: nil, key: nil)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let json = String(decoding: try encoder.encode(action), as: UTF8.self)
    #expect(json == #"{"click":{"at":{"elementID":{"_0":"12"}},"clickCount":1,"mouseButton":0}}"#)
}

@Test func clickObservationIsOptIn() throws {
    let click = ComputerUseIPCAction.click(at: .elementID("12"), mouseButton: 0, clickCount: 1, duration: nil, key: nil)
    let plain = ComputerUseIPCAppPerformActionRequest(app: "Example", action: click)
    let data = try JSONEncoder().encode(plain)
    #expect(!String(decoding: data, as: UTF8.self).contains("observe"))
    #expect(try JSONDecoder().decode(ComputerUseIPCAppPerformActionRequest.self, from: data).observe == nil)
    for mode in [ComputerUseIPCAppPerformActionRequest.Observation.ax, .both] {
        let request = ComputerUseIPCAppPerformActionRequest(app: "Example", action: click, observe: mode)
        let json = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(ComputerUseIPCAppPerformActionRequest.self, from: json).observe == mode)
    }
}
