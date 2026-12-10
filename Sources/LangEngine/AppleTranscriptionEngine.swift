import Foundation
import AVFoundation
import Speech
import LangCore

/// SpeechAnalyzer / SpeechTranscriber (macOS 26) on-device file transcription. Only installed locales
/// work: the framework answers an uninstalled one with a misleading "Audio format is not supported"
/// (SFSpeechErrorDomain 3), so callers resolve the locale against `installedLocales()` first.
/// Needs a GUI login session like the other real engines (the caller routes accordingly).
public struct AppleTranscriptionEngine: TranscriptionEngine {
    public init() {}

    public func installedLocales() async -> [String] {
        await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) }.sorted()
    }

    public func supportedLocales() async -> [String] {
        await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted()
    }

    public func transcribe(file: AVAudioFile, locale: String) async throws(EngineError) -> String {
        do {
            return try await Self.run(file, locale: Locale(identifier: locale))
        } catch let e as EngineError {
            throw e
        } catch is CancellationError {
            throw EngineError(.timeout, "transcription cancelled")
        } catch {
            let ns = error as NSError
            throw EngineError(.internalError, "transcription failed (\(ns.domain) \(ns.code))")
        }
    }

    private static func run(_ file: AVAudioFile, locale: Locale) async throws -> String {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () throws -> String in
            var text = ""
            for try await result in transcriber.results { text += String(result.text.characters) }
            return text
        }
        return try await withTaskCancellationHandler {
            do {
                if let last = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                return try await collector.value.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                collector.cancel()
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            collector.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
