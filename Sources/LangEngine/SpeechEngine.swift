import Foundation
import LangCore

/// Mono floating-point samples as the synthesizer produced them.
public struct SpeechPCM: Sendable, Equatable {
    public var samples: [Float]
    public var sampleRate: Double
    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

public protocol SpeechEngine: Sendable {
    /// Installed voices (any session).
    func voices() -> [VoiceInfo]
    /// The system's preferred speech language, for example `ko-KR`.
    func defaultLanguage() -> String
    /// Speak `text` with the voice `voiceID` (a `VoiceInfo.id`). `rate` is the AVSpeech rate (0...1).
    /// An empty result is returned as is; judging it silent is `SpeechService`'s job.
    func synthesize(_ text: String, voiceID: String, rate: Float) async throws(EngineError) -> SpeechPCM
}

extension EngineFactory {
    /// `MACLANG_ENGINE=mock` -> `MockSpeechEngine`; otherwise the Apple engine.
    public static func makeSpeech(env: [String: String]) -> any SpeechEngine {
        let runtime = RuntimeEnv(env: env)
        switch runtime.engine {
        case .mock: return MockSpeechEngine(delayMs: runtime.mockDelayMs)
        case .apple: return AppleSpeechEngine()
        }
    }
}

/// The whole text-to-audio-bytes path, shared by the CLI's local route and the server:
/// detect language, pick the voice, synthesize, reject silence, convert, wrap in a container.
public struct SpeechService: Sendable {
    /// Speech shorter than this is treated as no audio.
    public static let minimumSeconds = 0.05

    let engine: any SpeechEngine

    public init(engine: any SpeechEngine) { self.engine = engine }

    public func voices() -> [VoiceInfo] { engine.voices() }

    public func speak(_ request: SpeechRequest) async throws(EngineError) -> Data {
        let detected = NLDetector.detect(request.input, max: 1).first?.language
        let voice = try VoiceResolver.resolve(voice: request.voice, language: request.language, detected: detected,
                                              systemLanguage: engine.defaultLanguage(), voices: engine.voices())
        let pcm = try await engine.synthesize(request.input, voiceID: voice.id, rate: SpeechRate.fromSpeed(request.speed))
        guard Double(pcm.samples.count) >= pcm.sampleRate * Self.minimumSeconds else {
            throw EngineError(.noAudio, "the voice produced no audio")
        }
        let samples = try PCMConverter.toInt16Mono(pcm, targetRate: AudioContainer.sampleRate)
        switch request.format {
        case .wav: return AudioContainer.wav(samples: samples)
        case .pcm: return AudioContainer.pcm(samples: samples)
        }
    }
}
