import Foundation
import LangCore

/// Deterministic generation for tests (`MACLANG_ENGINE=mock`): `[mock] (<instructions>) <prompt>`.
/// A prompt containing `[[blocked]]` fails like a guardrail hit, `[[unavailable]]` like a model that
/// is not ready. Streaming sends the text in pieces cut after each space, waiting `delayMs / pieces`
/// before each one (the same total delay as without streaming); `[[midfail]]` then fails like a
/// guardrail hit after the first piece (without streaming it fails before any output). With a JSON
/// schema the answer is the schema's sample value (`JSONSchemaSample`).
public struct MockGenerationEngine: GenerationEngine {
    let delayMs: Int

    public init(delayMs: Int = 0) { self.delayMs = delayMs }

    public func generate(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?,
                         format: ChatResponseFormat, onDelta: GenerationDeltaSink?) async throws(EngineError) -> String {
        if case .jsonSchema(let node) = format {
            // A schema answer: the schema's sample value, in one piece when streamed.
            try await sleep(delayMs)
            if prompt.contains("[[blocked]]") || prompt.contains("[[midfail]]") { throw GenerationErrorClassifier.classify(.guardrail) }
            if prompt.contains("[[unavailable]]") { throw EngineError(.modelUnavailable, "model unavailable (mock 1013)") }
            let json = Wire.compactJSON(JSONSchemaSample.value(node))
            if let onDelta { try await deliver(json, to: onDelta) }
            return json
        }
        let text = "[mock] " + (instructions.map { "(\($0)) " } ?? "") + prompt
        guard let onDelta else {
            try await sleep(delayMs)
            if prompt.contains("[[blocked]]") || prompt.contains("[[midfail]]") { throw GenerationErrorClassifier.classify(.guardrail) }
            if prompt.contains("[[unavailable]]") { throw EngineError(.modelUnavailable, "model unavailable (mock 1013)") }
            return text
        }
        let pieces = Self.pieces(text)
        let pause = delayMs / max(1, pieces.count)
        for (i, piece) in pieces.enumerated() {
            try await sleep(pause)
            if i == 0 {
                if prompt.contains("[[blocked]]") { throw GenerationErrorClassifier.classify(.guardrail) }
                if prompt.contains("[[unavailable]]") { throw EngineError(.modelUnavailable, "model unavailable (mock 1013)") }
            }
            if i == 1, prompt.contains("[[midfail]]") { throw GenerationErrorClassifier.classify(.guardrail) }
            try await deliver(piece, to: onDelta)
        }
        if pieces.count == 1, prompt.contains("[[midfail]]") { throw GenerationErrorClassifier.classify(.guardrail) }
        return text
    }

    /// `text` cut after every space.
    static func pieces(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if ch == " " { out.append(current); current = "" }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    private func sleep(_ ms: Int) async throws(EngineError) {
        guard ms > 0 else { return }
        do { try await Task.sleep(for: .milliseconds(ms)) }
        catch { throw EngineError(.timeout, "engine call cancelled") }
    }
}
