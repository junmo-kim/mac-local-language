// Error mapping adapted from mac-local-vision AFMEngine.swift (MIT, same author).
import Foundation
import LangCore

/// Receives each piece of a streamed completion as it is generated. Throwing (the client went away)
/// stops the generation.
public typealias GenerationDeltaSink = @Sendable (String) async throws -> Void

public protocol GenerationEngine: Sendable {
    /// One on-device completion. `instructions` are the system-level directions, `prompt` the user turn.
    /// `format` .jsonSchema constrains the answer to JSON that follows the schema. With `onDelta` the
    /// completion streams: every new piece goes to the sink as soon as the model produces it (a schema
    /// answer is one piece: its snapshots are not cumulative), and the whole text is still returned.
    func generate(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?,
                  format: ChatResponseFormat, onDelta: GenerationDeltaSink?) async throws(EngineError) -> String
}

extension GenerationEngine {
    /// One plain-text completion without streaming.
    public func generate(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?) async throws(EngineError) -> String {
        try await generate(instructions: instructions, prompt: prompt, temperature: temperature, maxTokens: maxTokens, format: .text, onDelta: nil)
    }

    /// One plain-text completion, streamed when `onDelta` is given.
    public func generate(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?,
                         onDelta: GenerationDeltaSink?) async throws(EngineError) -> String {
        try await generate(instructions: instructions, prompt: prompt, temperature: temperature, maxTokens: maxTokens, format: .text, onDelta: onDelta)
    }

    /// Build the prompt from a decoded chat request and generate. Shared by the CLI's local route and the server.
    public func generate(_ request: ChatRequest, onDelta: GenerationDeltaSink? = nil) async throws(EngineError) -> String {
        let built = ChatPrompt.build(request.messages)
        return try await generate(instructions: built.instructions, prompt: built.prompt,
                                  temperature: request.temperature, maxTokens: request.maxTokens,
                                  format: request.format, onDelta: onDelta)
    }
}

/// The schema could not be turned into a generation schema or the model cannot follow it.
func unusableSchema() -> EngineError {
    EngineError(.invalidRequest, "the on-device model cannot use this schema",
                fix: "simplify the schema (fewer nesting levels and properties) and retry", field: JSONSchemaSubset.field)
}

/// A sink failure means the receiver is gone; generation stops like a cancelled call.
func deliver(_ piece: String, to sink: GenerationDeltaSink) async throws(EngineError) {
    do { try await sink(piece) }
    catch { throw EngineError(.timeout, "generation cancelled: the receiver stopped reading") }
}

extension EngineFactory {
    /// `MACLANG_ENGINE=mock` -> `MockGenerationEngine`; otherwise the Apple engine.
    public static func makeGeneration(env: [String: String]) -> any GenerationEngine {
        let runtime = RuntimeEnv(env: env)
        switch runtime.engine {
        case .mock: return MockGenerationEngine(delayMs: runtime.mockDelayMs)
        case .apple: return AppleGenerationEngine()
        }
    }
}

/// What went wrong in a framework call, reduced to what the error table distinguishes.
public enum GenerationFailure: Sendable, Equatable {
    case guardrail
    case refusal
    case contextExceeded
    case unsupportedLanguage
    /// The model cannot serve the call right now; the label names the cause (`assetsUnavailable`, `rateLimited`, ...).
    case unavailable(String)
}

/// Pure mapping from framework failures to table errors, kept free of FoundationModels so CI can test it.
/// Messages carry the original error domain and code (never the framework's description, which may
/// echo prompt text), so an opaque failure such as ModelManagerError 1013 stays visible to the caller.
public enum GenerationErrorClassifier {
    public static func classify(_ failure: GenerationFailure) -> EngineError {
        switch failure {
        case .guardrail:
            return EngineError(.contentBlocked, "the on-device safety guardrails blocked this request or its response")
        case .refusal:
            return EngineError(.contentBlocked, "the model declined to answer")
        case .contextExceeded:
            return EngineError(.invalidRequest, "the conversation exceeds the model's context window",
                               fix: "shorten the conversation; the on-device model's context is 8192 tokens (prompt plus response)", field: "messages")
        case .unsupportedLanguage:
            return EngineError(.unsupportedLanguage, "the model does not support the language of this prompt",
                               fix: "write the prompt in a language Apple Intelligence supports")
        case .unavailable(let label):
            return EngineError(.modelUnavailable, "model unavailable (\(label))")
        }
    }

    /// `SystemLanguageModel.availability` was not `.available`; `reason` is the case name.
    public static func unavailable(reason: String) -> EngineError {
        classify(.unavailable(reason))
    }

    /// Fallback for errors outside the typed cases: the secondary safety models (ModelManager,
    /// SensitiveContentAnalysis) failing to load is a transient unavailability, the rest is internal.
    /// `domain` and `code` are the outermost NSError values.
    public static func classify(description: String, domain: String, code: Int) -> EngineError {
        let lower = description.lowercased()
        guard lower.contains("modelmanagererror") || lower.contains("sensitivecontentanalysis") else {
            return EngineError(.internalError, "generation failed (\(domain) \(code))")
        }
        let origin = innermostPair(in: description, keywords: ["modelmanager", "sensitivecontentanalysis"]) ?? (domain, code)
        return EngineError(.modelUnavailable, "model unavailable (\(origin.0) \(origin.1))")
    }

    /// The last `Domain=<d> Code=<n>` pair whose domain contains one of `keywords` (nested errors print
    /// the underlying error after the outer one).
    private static func innermostPair(in text: String, keywords: [String]) -> (String, Int)? {
        guard let regex = try? NSRegularExpression(pattern: #"Domain=([A-Za-z0-9_.]+) Code=(-?[0-9]+)"#) else { return nil }
        let whole = NSRange(text.startIndex..., in: text)
        var found: (String, Int)?
        for m in regex.matches(in: text, range: whole) {
            guard let d = Range(m.range(at: 1), in: text), let c = Range(m.range(at: 2), in: text), let n = Int(text[c]) else { continue }
            let domain = String(text[d])
            if keywords.contains(where: { domain.lowercased().contains($0) }) { found = (domain, n) }
        }
        return found
    }
}
