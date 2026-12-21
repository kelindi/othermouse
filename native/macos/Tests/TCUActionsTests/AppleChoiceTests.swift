import Testing
import TCUProtocol
@testable import TCUActions

@Test func appleResponsesMustCopyAllowedNames() throws {
    let labels = ["Blue line", "Day pass"]
    #expect(try AppleChoice.parse(" Day pass\nBlue line ", options: labels, multiple: true) == ["Day pass", "Blue line"])
    #expect(try AppleChoice.parse("Blue line\n", options: labels, multiple: false) == ["Blue line"])
    for invalid in ["", "1", "Blue", "choose Blue line", "Day pass\nDay pass", "Day pass\nDelete"] {
        #expect(throws: ServiceError.self) {
            try AppleChoice.parse(invalid, options: labels, multiple: true)
        }
    }
    #expect(throws: ServiceError.self) {
        try AppleChoice.parse("Blue line\nDay pass", options: labels, multiple: false)
    }
}

@Test func appleRejectsMalformedOptionsBeforeInference() async {
    for options in [["A"], ["A", "A"], ["A", "B\nC"], ["A", ""]] {
        await #expect(throws: ServiceError.self) {
            try await AppleChoice.decide(goal: "Pick one", options: options, multiple: true)
        }
    }
}
