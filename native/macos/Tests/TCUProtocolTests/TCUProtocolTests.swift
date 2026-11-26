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
