import Foundation
import LangCore

/// Deterministic generation for tests (`MACLANG_ENGINE=mock`): `[mock] (<instructions>) <prompt>`.
/// A prompt containing `[[blocked]]` fails like a guardrail hit, `[[unavailable]]` like a model that
/// is not ready.
public struct MockGenerationEngine: GenerationEngine {
    let delayMs: Int

    public init(delayMs: Int = 0) { self.delayMs = delayMs }

    public func generate(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?) async throws(EngineError) -> String {
        if delayMs > 0 {
            do { try await Task.sleep(for: .milliseconds(delayMs)) }
            catch { throw EngineError(.timeout, "engine call cancelled") }
        }
        if prompt.contains("[[blocked]]") { throw GenerationErrorClassifier.classify(.guardrail) }
        if prompt.contains("[[unavailable]]") { throw EngineError(.modelUnavailable, "model unavailable (mock 1013)") }
        return "[mock] " + (instructions.map { "(\($0)) " } ?? "") + prompt
    }
}
