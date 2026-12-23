#if canImport(FoundationModels)
import Foundation
import FoundationModels

/// Writes facts with Apple's on-device model.
@available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
package struct AppleFactModel: FactModel {
    private let model: SystemLanguageModel

    package var name: String {
        #if compiler(>=6.4)
        if #available(macOS 27.0, iOS 27.0, visionOS 27.0, *) { return model.variant.displayName }
        #endif
        return "Apple on-device model"
    }

    /// `nil` while the model cannot be used: the device does not support it, Apple
    /// Intelligence is off, or the model is still downloading.
    package init?() {
        // Chats are full of health, identity and grief, which the default guardrails refuse.
        // These apply to string replies only.
        model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard case .available = model.availability else { return nil }
    }

    package func reply(instructions: String, prompt: String) async throws -> String {
        // A new session each time: a shared one would fill the context window with old chats.
        let session = LanguageModelSession(model: model, instructions: instructions)
        do {
            return try await session.respond(to: prompt, options: GenerationOptions(sampling: .greedy)).content
        } catch {
            if Self.isAboutTheText(error) { throw FactModelRefusal(reason: String(describing: error)) }
            throw error
        }
    }

    /// Whether asking again about the same text would fail the same way. Rate limits, timeouts
    /// and a missing model pass.
    private static func isAboutTheText(_ error: any Error) -> Bool {
        #if compiler(>=6.4)
        if #available(macOS 27.0, iOS 27.0, visionOS 27.0, *), let error = error as? LanguageModelError {
            return switch error {
            case .refusal, .guardrailViolation, .contextSizeExceeded, .unsupportedLanguageOrLocale,
                 .unsupportedTranscriptContent: true
            default: false
            }
        }
        #endif
        guard let error = error as? LanguageModelSession.GenerationError else { return false }
        return switch error {
        case .refusal, .guardrailViolation, .exceededContextWindowSize, .unsupportedLanguageOrLocale: true
        default: false
        }
    }
}
#endif
