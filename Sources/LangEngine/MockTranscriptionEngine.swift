import Foundation
import AVFoundation
import LangCore

/// Deterministic recognition for tests (`MACLANG_ENGINE=mock`). Reads the opened file for real, so decoding
/// and empty-recording handling (done by the service) run in CI; the text is `[mock <locale>] <frames> frames`.
public struct MockTranscriptionEngine: TranscriptionEngine {
    let delayMs: Int

    public init(delayMs: Int = 0) { self.delayMs = delayMs }

    public func installedLocales() async -> [String] { ["en-US", "ko-KR"] }
    public func supportedLocales() async -> [String] { ["en-US", "ja-JP", "ko-KR"] }

    public func transcribe(file: AVAudioFile, locale: String) async throws(EngineError) -> String {
        let frames = file.length
        if delayMs > 0 {
            do { try await Task.sleep(for: .milliseconds(delayMs)) }
            catch { throw EngineError(.timeout, "engine call cancelled") }
        }
        return "[mock \(locale)] \(frames) frames"
    }
}
