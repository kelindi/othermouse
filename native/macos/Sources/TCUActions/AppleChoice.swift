import Foundation
import TCUProtocol
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Text-only and read-only. A response never carries an element, position or permission to press.
enum AppleChoice {
    static func parse(_ answer: String, options: [String], multiple: Bool) throws -> [String] {
        let labels = answer.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !labels.isEmpty, multiple || labels.count == 1,
              Set(labels).count == labels.count, labels.allSatisfy(options.contains) else {
            throw ServiceError(.invalidRequest, "On-device response did not match the allowed labels.")
        }
        return labels
    }

    static func decide(goal: String, options: [String], multiple: Bool) async throws -> [String] {
        guard !goal.isEmpty, goal.count <= 500, (2...64).contains(options.count),
              Set(options).count == options.count, options.allSatisfy({
                  !$0.isEmpty && $0.count <= 160 && $0.rangeOfCharacter(from: .controlCharacters) == nil
                  && $0.rangeOfCharacter(from: .newlines) == nil
              }) else { throw ServiceError(.invalidRequest, "Invalid on-device choices.") }
        #if canImport(FoundationModels)
        if #available(macOS 26, *), case .available = SystemLanguageModel.default.availability {
            let session = LanguageModelSession(model: .default, instructions:
                "Copy only the requested option names exactly as written. Return one name per line without bullets or explanation.")
            let task = multiple ? "Copy all options positively requested by the user. Skip alternatives and excluded options."
                                : "Copy the one requested option."
            let prompt = task + "\nUser: " + goal + "\nOptions:\n" + options.joined(separator: "\n")
            let generation = GenerationOptions(sampling: .greedy, maximumResponseTokens: 96)
            try Task.checkCancellation()
            let response = try await session.respond(to: prompt, options: generation)
            try Task.checkCancellation()
            return try parse(response.content, options: options, multiple: multiple)
        }
        #endif
        throw ServiceError(.invalidRequest, "Apple on-device language model unavailable.")
    }
}
