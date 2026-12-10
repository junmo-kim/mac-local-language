// Error mapping adapted from mac-local-vision AFMEngine.swift (MIT, same author).
import Foundation
import FoundationModels
import LangCore

/// On-device text generation with the system language model (macOS 26+). Every request gets a fresh
/// `LanguageModelSession`: conversation state lives with the client, never in the server. The first
/// call after a cold start loads the model and can take around 45 seconds. Needs a GUI login session
/// like the other real engines (the caller routes accordingly).
public struct AppleGenerationEngine: GenerationEngine {
    public init() {}

    public func generate(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?,
                         onDelta: GenerationDeltaSink?) async throws(EngineError) -> String {
        if let unavailable = Self.availabilityError() { throw unavailable }
        do {
            let session = LanguageModelSession(model: .default, tools: [], instructions: instructions)
            let options = GenerationOptions(temperature: temperature, maximumResponseTokens: maxTokens)
            guard let onDelta else {
                return try await session.respond(to: prompt, options: options).content
            }
            // Snapshots are cumulative: send only what each one adds.
            var sent = ""
            for try await snapshot in session.streamResponse(to: prompt, options: options) {
                let text = snapshot.content
                guard let delta = StreamDelta.next(sent: sent, snapshot: text) else { continue }
                try await deliver(delta, to: onDelta)
                sent = text
            }
            return sent
        } catch {
            throw Self.mapError(error)
        }
    }

    static func availabilityError() -> EngineError? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(let reason):
            return GenerationErrorClassifier.unavailable(reason: "\(reason)")
        @unknown default:
            return GenerationErrorClassifier.unavailable(reason: "unknown")
        }
    }

    /// Typed framework errors first (macOS 27 enums, then the macOS 26 `GenerationError`), then the
    /// message-based fallback.
    static func mapError(_ error: Error) -> EngineError {
        if error is CancellationError { return EngineError(.timeout, "generation cancelled") }
        if let e = error as? EngineError { return e }
        if #available(macOS 27, *) {
            if let e = error as? SystemLanguageModel.Error {
                switch e {
                case .assetsUnavailable: return GenerationErrorClassifier.classify(.unavailable("assetsUnavailable"))
                @unknown default: break
                }
            }
            if let e = error as? LanguageModelSession.Error {
                switch e {
                case .concurrentRequests: return GenerationErrorClassifier.classify(.unavailable("concurrentRequests"))
                case .transcriptMutationWhileResponding: break
                @unknown default: break
                }
            }
            if let e = error as? LanguageModelError {
                switch e {
                case .rateLimited: return GenerationErrorClassifier.classify(.unavailable("rateLimited"))
                case .timeout: return GenerationErrorClassifier.classify(.unavailable("modelTimeout"))
                case .contextSizeExceeded: return GenerationErrorClassifier.classify(.contextExceeded)
                case .guardrailViolation: return GenerationErrorClassifier.classify(.guardrail)
                case .refusal: return GenerationErrorClassifier.classify(.refusal)
                case .unsupportedLanguageOrLocale: return GenerationErrorClassifier.classify(.unsupportedLanguage)
                case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide: break
                @unknown default: break
                }
            }
        }
        if let e = error as? LanguageModelSession.GenerationError {
            switch e {
            case .exceededContextWindowSize: return GenerationErrorClassifier.classify(.contextExceeded)
            case .assetsUnavailable: return GenerationErrorClassifier.classify(.unavailable("assetsUnavailable"))
            case .guardrailViolation: return GenerationErrorClassifier.classify(.guardrail)
            case .unsupportedLanguageOrLocale: return GenerationErrorClassifier.classify(.unsupportedLanguage)
            case .rateLimited: return GenerationErrorClassifier.classify(.unavailable("rateLimited"))
            case .concurrentRequests: return GenerationErrorClassifier.classify(.unavailable("concurrentRequests"))
            case .refusal: return GenerationErrorClassifier.classify(.refusal)
            case .unsupportedGuide, .decodingFailure: break
            @unknown default: break
            }
        }
        let ns = error as NSError
        return GenerationErrorClassifier.classify(description: String(describing: error), domain: ns.domain, code: ns.code)
    }
}
