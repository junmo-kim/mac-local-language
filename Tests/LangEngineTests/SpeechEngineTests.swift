import Testing
import Foundation
import os
import LangCore
@testable import LangEngine

private func sine(seconds: Double, rate: Double, amplitude: Float = 0.5) -> [Float] {
    (0..<Int((seconds * rate).rounded())).map { amplitude * Float(sin(2 * Double.pi * 440 * Double($0) / rate)) }
}

private func wavSamples(_ data: Data) -> Int { (data.count - 44) / 2 }

@Suite("E-SPK speech engine, converter and service")
struct SpeechEngineTests {
    @Test("E-SPK-1 mock lists three voices; the wire sorts them by language, quality, id")
    func mockVoices() {
        let voices = MockSpeechEngine().voices()
        #expect(voices.count == 3)
        #expect(Set(voices.map(\.id)) == ["mock.ko.premium", "mock.ko.compact", "mock.en"])
        let premium = voices.first { $0.id == "mock.ko.premium" }
        #expect(premium == VoiceInfo(id: "mock.ko.premium", name: "Mocka (Premium)", language: "ko-KR", quality: .premium))
        #expect(voices.first { $0.id == "mock.ko.compact" } == VoiceInfo(id: "mock.ko.compact", name: "Mocka", language: "ko-KR", quality: .default))
        #expect(voices.first { $0.id == "mock.en" } == VoiceInfo(id: "mock.en", name: "Mockb", language: "en-US", quality: .default))
        #expect(Wire.jsonBody(Wire.voices(voices)).contains(#"[{"id":"mock.en","#))
        #expect(MockSpeechEngine().defaultLanguage() == "en-US")
    }

    @Test("E-SPK-2 mock synthesis lasts 0.05 s per character at 22050 Hz")
    func mockLength() async throws {
        let pcm = try await MockSpeechEngine().synthesize("가나다라마", voiceID: "mock.ko.premium", rate: 0.5)
        #expect(pcm.sampleRate == 22050)
        #expect(pcm.samples.count == Int((5 * 0.05 * 22050).rounded()))
        #expect(pcm.samples.contains { $0 != 0 })
        #expect(pcm.samples.allSatisfy { abs($0) <= 1 })
        let silent = try await MockSpeechEngine().synthesize("abc [[silent]]", voiceID: "mock.en", rate: 0.5)
        #expect(silent.samples.isEmpty)
    }

    @Test("E-SPK-3 PCMConverter resamples to 24000 Hz Int16 mono")
    func converterLength() throws {
        for rate in [22050.0, 16000, 48000, 24000] {
            let out = try PCMConverter.toInt16Mono(SpeechPCM(samples: sine(seconds: 1, rate: rate), sampleRate: rate), targetRate: 24000)
            #expect(abs(out.count - 24000) <= 1, "rate \(rate): \(out.count)")
            #expect(out.contains { abs(Int($0)) > 10_000 })
        }
        let half = try PCMConverter.toInt16Mono(SpeechPCM(samples: sine(seconds: 0.5, rate: 22050), sampleRate: 22050), targetRate: 24000)
        #expect(abs(half.count - 12000) <= 1)
    }

    @Test("E-SPK-3 PCMConverter handles empty input and clips to full scale")
    func converterEdges() throws {
        #expect(try PCMConverter.toInt16Mono(SpeechPCM(samples: [], sampleRate: 22050), targetRate: 24000).isEmpty)
        for rate in [22050.0, 24000, 16000, 48000] {
            let loud = try PCMConverter.toInt16Mono(SpeechPCM(samples: [Float](repeating: 1.5, count: Int(rate)), sampleRate: rate), targetRate: 24000)
            #expect(loud.max() == 32767, "rate \(rate)")
            let quiet = try PCMConverter.toInt16Mono(SpeechPCM(samples: [Float](repeating: -1.5, count: Int(rate)), sampleRate: rate), targetRate: 24000)
            #expect(quiet.min() == -32767, "rate \(rate)")
        }
        let same = try PCMConverter.toInt16Mono(SpeechPCM(samples: [0, 0.5, -0.5, 1, -1], sampleRate: 24000), targetRate: 24000)
        #expect(same == [0, 16384, -16384, 32767, -32767])
    }

    @Test("E-SPK-4 service wav: 44-byte header plus 24000 samples per second of speech")
    func serviceWav() async throws {
        let service = SpeechService(engine: MockSpeechEngine())
        let data = try await service.speak(SpeechRequest(input: "안녕하세요", voice: "Mocka"))
        #expect(data.prefix(4) == Data("RIFF".utf8))
        #expect(data.dropFirst(8).prefix(4) == Data("WAVE".utf8))
        let expected = 44 + Int((24000 * 0.25 * 2).rounded())
        #expect(abs(data.count - expected) <= 2, "\(data.count) vs \(expected)")
    }

    @Test("E-SPK-4 service pcm has no header, and the auto voice follows the text language")
    func servicePcm() async throws {
        let service = SpeechService(engine: MockSpeechEngine())
        let pcm = try await service.speak(SpeechRequest(input: "안녕하세요", format: .pcm))
        #expect(abs(pcm.count - 12000) <= 2)
        #expect(pcm.count % 2 == 0)
        let english = try await service.speak(SpeechRequest(input: "Hello there, how are you today", voice: "Mockb", format: .pcm))
        #expect(abs(english.count - Int(30 * 0.05 * 24000 * 2)) <= 4)
    }

    @Test("E-SPK-4 service passes voice errors through")
    func serviceVoiceErrors() async {
        let service = SpeechService(engine: MockSpeechEngine())
        do { _ = try await service.speak(SpeechRequest(input: "안녕하세요", voice: "nope")); Issue.record("expected failure") }
        catch { #expect(error.code == .unsupportedVoice) }
        do { _ = try await service.speak(SpeechRequest(input: "안녕하세요", language: "ja")); Issue.record("expected failure") }
        catch { #expect(error.code == .unsupportedLanguage) }
    }

    @Test("E-SPK-5 a timeout wins and the late result is dropped")
    func timeoutThenLateResult() async throws {
        let service = SpeechService(engine: MockSpeechEngine(delayMs: 500))
        let start = ContinuousClock.now
        do {
            _ = try await withTimeout(seconds: 0.1) { try await service.speak(SpeechRequest(input: "안녕하세요")) }
            Issue.record("expected timeout")
        } catch {
            #expect(error.code == .timeout)
        }
        #expect(ContinuousClock.now - start < .milliseconds(450))
        try await Task.sleep(for: .milliseconds(700))
    }

    @Test("E-SPK-5 collector resumes exactly once whichever of finish and cancel comes first")
    func collectorResumesOnce() async {
        // finish, then cancel and finish again
        let a = SpeechCollector()
        a.append([0.1, 0.2], sampleRate: 22050)
        #expect(a.complete())
        #expect(!a.cancel())
        #expect(!a.complete())
        let ra = await a.wait()
        #expect((try? ra.get())?.samples == [0.1, 0.2])

        // cancel, then late buffers and finish are ignored
        let b = SpeechCollector()
        b.append([0.5], sampleRate: 22050)
        #expect(b.cancel())
        b.append([0.9], sampleRate: 22050)
        #expect(!b.complete())
        let rb = await b.wait()
        if case .failure(let e) = rb { #expect(e.code == .timeout) } else { Issue.record("expected timeout") }

        // waiter installed first, then settled concurrently by many callers: one winner
        let c = SpeechCollector()
        let wins = OSAllocatedUnfairLock(initialState: 0)
        async let result = c.wait()
        try? await Task.sleep(for: .milliseconds(50))
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask { if i % 2 == 0 ? c.complete() : c.cancel() { wins.withLock { $0 += 1 } } }
            }
        }
        _ = await result
        #expect(wins.withLock { $0 } == 1)
    }

    @Test("E-SPK-5 synthesis is not started for an already cancelled caller or settled collector")
    func collectorSkipsStartWhenCancelled() async {
        // a task that was cancelled before it got here
        let started = OSAllocatedUnfairLock(initialState: 0)
        let stopped = OSAllocatedUnfairLock(initialState: 0)
        let task = Task { () -> Result<SpeechPCM, EngineError> in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return await SpeechCollector().run(start: { started.withLock { $0 += 1 } }, stop: { stopped.withLock { $0 += 1 } })
        }
        task.cancel()
        let result = await task.value
        if case .failure(let e) = result { #expect(e.code == .timeout) } else { Issue.record("expected timeout") }
        #expect(started.withLock { $0 } == 0, "write must not be called for a cancelled caller")

        // a collector that the timeout path settled first
        let settled = SpeechCollector()
        #expect(settled.cancel())
        let r2 = await settled.run(start: { started.withLock { $0 += 1 } }, stop: { stopped.withLock { $0 += 1 } })
        if case .failure(let e) = r2 { #expect(e.code == .timeout) } else { Issue.record("expected timeout") }
        #expect(started.withLock { $0 } == 0)

        // a live collector starts once and finishes through the callback
        let live = SpeechCollector()
        let r3 = await live.run(start: {
            started.withLock { $0 += 1 }
            live.append([0.25], sampleRate: 22050)
            live.complete()
        }, stop: { stopped.withLock { $0 += 1 } })
        #expect((try? r3.get())?.samples == [0.25])
        #expect(started.withLock { $0 } == 1)
        #expect(stopped.withLock { $0 } == 0)

        // cancelled while start was running: the synthesis is stopped
        let racing = SpeechCollector()
        let r4 = await racing.run(start: { racing.cancel() }, stop: { stopped.withLock { $0 += 1 } })
        if case .failure(let e) = r4 { #expect(e.code == .timeout) } else { Issue.record("expected timeout") }
        #expect(stopped.withLock { $0 } == 1)
    }

    @Test("E-SPK-5 an empty collector completes with the default rate and no samples")
    func collectorEmpty() async {
        let c = SpeechCollector()
        #expect(c.complete())
        let r = await c.wait()
        #expect((try? r.get())?.samples.isEmpty == true)
    }

    @Test("E-SPK-6 a silent synthesis is no_audio")
    func silent() async {
        let service = SpeechService(engine: MockSpeechEngine())
        do { _ = try await service.speak(SpeechRequest(input: "[[silent]]")); Issue.record("expected failure") }
        catch {
            #expect(error.code == .noAudio)
            #expect(error.fix == ErrorCode.noAudio.defaultFix)
        }
    }

    @Test("E-SPK-6 speech shorter than 0.05 s is no_audio")
    func tooShort() async {
        struct Blip: SpeechEngine {
            func voices() -> [VoiceInfo] { [VoiceInfo(id: "b", name: "Blip", language: "en-US", quality: .default)] }
            func defaultLanguage() -> String { "en-US" }
            func synthesize(_ text: String, voiceID: String, rate: Float) async throws(EngineError) -> SpeechPCM {
                SpeechPCM(samples: [Float](repeating: 0.1, count: 1000), sampleRate: 22050) // 0.045 s
            }
        }
        do { _ = try await SpeechService(engine: Blip()).speak(SpeechRequest(input: "Hello there, how are you today")); Issue.record("expected failure") }
        catch { #expect(error.code == .noAudio) }
    }

    @Test("E-SPK-6 the rate handed to the engine follows the speed")
    func rateMapping() async throws {
        final class Spy: SpeechEngine, @unchecked Sendable {
            let rate = OSAllocatedUnfairLock<Float?>(initialState: nil)
            func voices() -> [VoiceInfo] { [VoiceInfo(id: "s", name: "Spy", language: "en-US", quality: .default)] }
            func defaultLanguage() -> String { "en-US" }
            func synthesize(_ text: String, voiceID: String, rate: Float) async throws(EngineError) -> SpeechPCM {
                self.rate.withLock { $0 = rate }
                return SpeechPCM(samples: [Float](repeating: 0.1, count: 22050), sampleRate: 22050)
            }
        }
        let spy = Spy()
        _ = try await SpeechService(engine: spy).speak(SpeechRequest(input: "Hello there, how are you today", speed: 2.0))
        #expect(spy.rate.withLock { $0 } == 1.0)
    }

    @Test("EngineFactory picks the mock speech engine for MACLANG_ENGINE=mock")
    func factory() {
        #expect(EngineFactory.makeSpeech(env: ["MACLANG_ENGINE": "mock"]) is MockSpeechEngine)
        #expect(!(EngineFactory.makeSpeech(env: [:]) is MockSpeechEngine))
    }
}
