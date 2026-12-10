import Foundation
import AVFoundation
import os
import LangCore

/// Rendezvous between the synthesizer's callback thread, the timeout/cancellation path and the awaiting
/// caller. Whichever of `complete` and `cancel` runs first settles the result; later calls change nothing
/// and the continuation is resumed exactly once.
final class SpeechCollector: Sendable {
    private struct State {
        var samples: [Float] = []
        var sampleRate: Double?
        var settled = false
        var cancelled = false
        var parked: Result<SpeechPCM, EngineError>?
        var waiter: CheckedContinuation<Result<SpeechPCM, EngineError>, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Buffers that arrive after the result was settled are dropped.
    func append(_ chunk: [Float], sampleRate: Double) {
        state.withLock { s in
            guard !s.settled else { return }
            s.samples.append(contentsOf: chunk)
            if s.sampleRate == nil { s.sampleRate = sampleRate }
        }
    }

    /// End of utterance. Returns true when this call settled the result.
    @discardableResult
    func complete() -> Bool {
        settle(cancelled: false)
    }

    /// Timeout or caller cancellation. Returns true when this call settled the result.
    @discardableResult
    func cancel() -> Bool {
        settle(cancelled: true)
    }

    /// Begin synthesis through `start` and wait for the result. A caller that was cancelled before this
    /// point, or a collector the timeout path already settled, never calls `start` (nothing would listen);
    /// a cancellation that lands while `start` runs calls `stop`.
    func run(start: () -> Void, stop: () -> Void) async -> Result<SpeechPCM, EngineError> {
        if Task.isCancelled { cancel() }
        guard !state.withLock({ $0.settled }) else { return await wait() }
        start()
        if state.withLock({ $0.cancelled }) { stop() }
        return await wait()
    }

    func wait() async -> Result<SpeechPCM, EngineError> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<SpeechPCM, EngineError>, Never>) in
            let parked: Result<SpeechPCM, EngineError>? = state.withLock { s in
                if let r = s.parked { s.parked = nil; return r }
                s.waiter = c
                return nil
            }
            if let parked { c.resume(returning: parked) }
        }
    }

    private func settle(cancelled: Bool) -> Bool {
        let (won, waiter, result): (Bool, CheckedContinuation<Result<SpeechPCM, EngineError>, Never>?, Result<SpeechPCM, EngineError>?) = state.withLock { s in
            guard !s.settled else { return (false, nil, nil) }
            s.settled = true
            s.cancelled = cancelled
            let r: Result<SpeechPCM, EngineError> = cancelled
                ? .failure(EngineError(.timeout, "speech synthesis cancelled"))
                : .success(SpeechPCM(samples: s.samples, sampleRate: s.sampleRate ?? 22050))
            if let w = s.waiter { s.waiter = nil; return (true, w, r) }
            s.parked = r
            return (true, nil, nil)
        }
        if let waiter, let result { waiter.resume(returning: result) }
        return won
    }
}

/// AVSpeechSynthesizer-backed speech. Each request uses a fresh synthesizer; buffers are collected into
/// one mono Float32 array. Real synthesis needs a GUI login session (the caller routes accordingly).
public struct AppleSpeechEngine: SpeechEngine {
    public init() {}

    public func voices() -> [VoiceInfo] {
        AVSpeechSynthesisVoice.speechVoices().map {
            VoiceInfo(id: $0.identifier, name: $0.name, language: $0.language, quality: VoiceQuality(rawQuality: $0.quality.rawValue))
        }
    }

    public func defaultLanguage() -> String { AVSpeechSynthesisVoice.currentLanguageCode() }

    public func synthesize(_ text: String, voiceID: String, rate: Float) async throws(EngineError) -> SpeechPCM {
        guard let voice = AVSpeechSynthesisVoice(identifier: voiceID) else {
            throw EngineError(.unsupportedVoice, "voice not available: \(voiceID)", field: "voice", received: voiceID)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = rate

        let collector = SpeechCollector()
        let synthesizer = SynthesizerBox(AVSpeechSynthesizer())
        let result = await withTaskCancellationHandler {
            await collector.run(start: {
                synthesizer.value.write(utterance) { [collector] buffer in
                    guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                    if pcm.frameLength == 0 {
                        collector.complete()
                    } else if let chunk = Self.firstChannel(pcm) {
                        collector.append(chunk, sampleRate: pcm.format.sampleRate)
                    }
                }
            }, stop: { synthesizer.value.stopSpeaking(at: .immediate) })
        } onCancel: { [collector, synthesizer] in
            if collector.cancel() { synthesizer.value.stopSpeaking(at: .immediate) }
        }
        return try result.get()
    }

    /// First channel as Float32, whatever the buffer's sample format.
    private static func firstChannel(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let count = Int(buffer.frameLength)
        if let data = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: data[0], count: count))
        }
        if let data = buffer.int16ChannelData {
            return UnsafeBufferPointer(start: data[0], count: count).map { Float($0) / 32768 }
        }
        if let data = buffer.int32ChannelData {
            return UnsafeBufferPointer(start: data[0], count: count).map { Float(Double($0) / 2147483648) }
        }
        return nil
    }
}

/// AVSpeechSynthesizer is not Sendable; it is used from the callback and cancellation paths only through
/// its documented thread-safe entry points (`write`, `stopSpeaking`).
private final class SynthesizerBox: @unchecked Sendable {
    let value: AVSpeechSynthesizer
    init(_ value: AVSpeechSynthesizer) { self.value = value }
}
