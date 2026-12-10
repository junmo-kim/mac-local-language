import Foundation
import AVFoundation
import LangCore

public protocol TranscriptionEngine: Sendable {
    /// Locales whose speech model is on this Mac, as BCP-47 identifiers (`ko-KR`).
    func installedLocales() async -> [String]
    /// Locales the framework supports once a model is installed.
    func supportedLocales() async -> [String]
    /// Transcribe the already opened, non-empty audio `file` in `locale` (one of `installedLocales`),
    /// keeping each result's audio range and the time range of its runs. The service opens the file
    /// (decoding problems are `invalid_request` on `file`, an empty recording is `no_audio`) so it can
    /// unlink an upload while the open handle keeps it readable.
    func transcribe(file: AVAudioFile, locale: String) async throws(EngineError) -> [TranscriptResult]
}

extension EngineFactory {
    /// `MACLANG_ENGINE=mock` -> `MockTranscriptionEngine`; otherwise the Apple engine.
    public static func makeTranscription(env: [String: String]) -> any TranscriptionEngine {
        let runtime = RuntimeEnv(env: env)
        switch runtime.engine {
        case .mock: return MockTranscriptionEngine(delayMs: runtime.mockDelayMs)
        case .apple: return AppleTranscriptionEngine()
        }
    }
}

enum TranscriptionAudio {
    static let fileFix = "send a WAV, AIFF, CAF, M4A/AAC, MP3 or FLAC file"

    /// Open `url` for reading. Unreadable or undecodable input is `invalid_request` on `file`;
    /// a file without audio frames is `no_audio`.
    static func open(_ url: URL) throws(EngineError) -> AVAudioFile {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) }
        catch {
            throw EngineError(.invalidRequest, "the audio could not be decoded", fix: fileFix, field: "file")
        }
        guard file.length > 0 else {
            throw EngineError(.noAudio, "no audio frames",
                              fix: "the recording is empty; record some audio and send it again, or check the microphone and the file",
                              field: "file")
        }
        return file
    }
}

/// The whole audio-to-text path shared by the CLI's local route and the server: choose the locale
/// (installed ones only), keep uploaded bytes in a private temp directory only until the decoder has
/// opened them, then unlink them (the open handle keeps the data readable), so a timeout, a signal or an
/// exit cannot leave the audio behind.
public struct TranscriptionService: Sendable {
    let engine: any TranscriptionEngine
    let tempRoot: URL
    let systemLanguage: String
    /// Test hook: called with the upload's path after it is written and before it is opened.
    let onWritten: (@Sendable (URL) -> Void)?

    static let uploadPrefix = "maclang-"

    /// `$TMPDIR` when it names a directory, else the system temp directory. (`FileManager.temporaryDirectory`
    /// ignores `$TMPDIR` on macOS, which would make a redirected temp dir, as the contract tests use, a no-op.)
    public static func defaultTempRoot(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        var isDirectory: ObjCBool = false
        if let dir = env["TMPDIR"], !dir.isEmpty, FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory), isDirectory.boolValue {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
    }

    public init(engine: any TranscriptionEngine,
                tempRoot: URL = TranscriptionService.defaultTempRoot(),
                systemLanguage: String = Locale.preferredLanguages.first ?? "en-US") {
        self.init(engine: engine, tempRoot: tempRoot, systemLanguage: systemLanguage, onWritten: nil)
    }

    init(engine: any TranscriptionEngine, tempRoot: URL, systemLanguage: String, onWritten: (@Sendable (URL) -> Void)?) {
        self.engine = engine
        self.tempRoot = tempRoot
        self.systemLanguage = systemLanguage
        self.onWritten = onWritten
    }

    public func installedLocales() async -> [String] { await engine.installedLocales() }
    public func supportedLocales() async -> [String] { await engine.supportedLocales() }

    private func resolve(_ language: String?) async throws(EngineError) -> String {
        try TranscriptionLocale.resolve(requested: language, installed: await engine.installedLocales(),
                                        supported: await engine.supportedLocales(), systemLanguage: systemLanguage)
    }

    /// Transcribe a file in place (the caller's file is only read).
    public func transcribe(fileURL: URL, language: String?) async throws(EngineError) -> Transcript {
        let locale = try await resolve(language)
        let file = try TranscriptionAudio.open(fileURL)
        return try await Self.run(engine, file: file, locale: locale)
    }

    private static func run(_ engine: any TranscriptionEngine, file: AVAudioFile, locale: String) async throws(EngineError) -> Transcript {
        let duration = Double(file.length) / file.processingFormat.sampleRate
        return Transcript(locale: locale, duration: duration, results: try await engine.transcribe(file: file, locale: locale))
    }

    /// Transcribe uploaded bytes through a private temp file that is unlinked as soon as it is open.
    public func transcribe(audio: Data, language: String?) async throws(EngineError) -> Transcript {
        let locale = try await resolve(language)
        let dir = tempRoot.appendingPathComponent("\(Self.uploadPrefix)\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw EngineError(.internalError, "could not create a private temp directory")
        }
        // Covers every failure before the explicit removal below.
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("audio")
        guard FileManager.default.createFile(atPath: url.path, contents: audio, attributes: [.posixPermissions: 0o600]) else {
            throw EngineError(.internalError, "could not write the audio to a private temp file")
        }
        onWritten?(url)
        let file = try TranscriptionAudio.open(url)
        try? FileManager.default.removeItem(at: dir)
        return try await Self.run(engine, file: file, locale: locale)
    }

    /// Remove `maclang-*` directories in `root` last modified more than `age` seconds ago: leftovers of
    /// an upload that a crash or a kill interrupted between writing and unlinking. Returns the count.
    @discardableResult
    public static func removeStaleUploads(in root: URL = defaultTempRoot(), olderThan age: TimeInterval = 600) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return 0 }
        var removed = 0
        for name in names where name.hasPrefix(uploadPrefix) {
            let url = root.appendingPathComponent(name, isDirectory: true)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeDirectory,
                  let modified = attrs[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) > age else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }
}
