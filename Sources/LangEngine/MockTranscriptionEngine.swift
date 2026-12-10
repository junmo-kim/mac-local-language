import Foundation
import AVFoundation
import LangCore

/// Deterministic recognition for tests (`MACLANG_ENGINE=mock`). Reads the opened file for real, so decoding
/// and empty-recording handling (done by the service) run in CI; the text is `[mock <locale>] <frames> frames`,
/// as two results that split the recording in half (`[mock <locale>]`, then ` <frames> frames`), so timed
/// formats get two segments.
public struct MockTranscriptionEngine: TranscriptionEngine {
    let delayMs: Int

    public init(delayMs: Int = 0) { self.delayMs = delayMs }

    public func installedLocales() async -> [String] { ["en-US", "ko-KR"] }
    public func supportedLocales() async -> [String] { ["en-US", "ja-JP", "ko-KR"] }

    public func transcribe(file: AVAudioFile, locale: String) async throws(EngineError) -> [TranscriptResult] {
        let frames = file.length
        let half = Double(frames) / file.processingFormat.sampleRate / 2
        if delayMs > 0 {
            do { try await Task.sleep(for: .milliseconds(delayMs)) }
            catch { throw EngineError(.timeout, "engine call cancelled") }
        }
        return [
            TranscriptResult(start: 0, end: half, runs: [TimedRun(text: "[mock \(locale)]", start: 0, end: half)]),
            TranscriptResult(start: half, end: half * 2, runs: [TimedRun(text: " \(frames) frames", start: half, end: half * 2)]),
        ]
    }
}
