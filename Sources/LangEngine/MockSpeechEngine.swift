import Foundation
import LangCore

/// Deterministic speech for tests (`MACLANG_ENGINE=mock`). Never touches system frameworks.
/// A 440 Hz tone at 22050 Hz lasting 0.05 s per character; text containing `[[silent]]` yields no samples.
public struct MockSpeechEngine: SpeechEngine {
    let delayMs: Int

    public init(delayMs: Int = 0) { self.delayMs = delayMs }

    public static let sampleRate = 22050.0

    public func voices() -> [VoiceInfo] {
        [VoiceInfo(id: "mock.ko.premium", name: "Mocka (Premium)", language: "ko-KR", quality: .premium),
         VoiceInfo(id: "mock.ko.compact", name: "Mocka", language: "ko-KR", quality: .default),
         VoiceInfo(id: "mock.en", name: "Mockb", language: "en-US", quality: .default)]
    }

    public func defaultLanguage() -> String { "en-US" }

    public func synthesize(_ text: String, voiceID: String, rate: Float) async throws(EngineError) -> SpeechPCM {
        if delayMs > 0 {
            do { try await Task.sleep(for: .milliseconds(delayMs)) }
            catch { throw EngineError(.timeout, "engine call cancelled") }
        }
        guard !text.contains("[[silent]]") else { return SpeechPCM(samples: [], sampleRate: Self.sampleRate) }
        let count = Int((Double(text.count) * 0.05 * Self.sampleRate).rounded())
        let samples = (0..<count).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / Self.sampleRate)) }
        return SpeechPCM(samples: samples, sampleRate: Self.sampleRate)
    }
}
