import Testing
import Foundation
import AVFoundation
import LangCore
@testable import LangEngine

private func wavBytes(frames: Int) -> Data {
    AudioContainer.wav(samples: (0..<frames).map { Int16(truncatingIfNeeded: ($0 % 100) * 100) })
}

private func scratch() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("maclang-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func entries(_ dir: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
}

private func failure<T>(_ body: () async throws -> T) async -> LangError? {
    do { _ = try await body() } catch let e as LangError { return e } catch { return nil }
    Issue.record("expected a LangError")
    return nil
}

@Suite("E-STT transcription engine and service")
struct TranscriptionEngineTests {
    @Test("E-STT-5 the service returns the timed transcript: locale, duration and the mock's two halves")
    func timed() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TranscriptionService(engine: MockTranscriptionEngine(), tempRoot: root, systemLanguage: "en-US")
        let t = try await service.transcribe(audio: wavBytes(frames: 24000), language: "ko")
        #expect(t.locale == "ko-KR")
        #expect(t.duration == 1)
        #expect(t.text == "[mock ko-KR] 24000 frames")
        #expect(t.segments == [
            TranscriptSegment(id: 0, start: 0, end: 0.5, text: "[mock ko-KR]"),
            TranscriptSegment(id: 1, start: 0.5, end: 1, text: "24000 frames"),
        ])
        let file = root.appendingPathComponent("short.wav")
        try wavBytes(frames: 6000).write(to: file)
        let short = try await service.transcribe(fileURL: file, language: "en")
        #expect(short.duration == 0.25)
        #expect(short.segments.map(\.end) == [0.125, 0.25])
    }

    @Test("E-STT-1 the mock transcribes a real wav through the decoding path")
    func mockTranscribes() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TranscriptionService(engine: MockTranscriptionEngine(), tempRoot: root, systemLanguage: "en-US")
        let text = try await service.transcribe(audio: wavBytes(frames: 24000), language: "ko").text
        #expect(text == "[mock ko-KR] 24000 frames")
        #expect(try await service.transcribe(audio: wavBytes(frames: 100), language: "en").text == "[mock en-US] 100 frames")
        // a file path is read in place, and an omitted language is chosen from the system language
        let file = root.appendingPathComponent("in.wav")
        try wavBytes(frames: 480).write(to: file)
        #expect(try await service.transcribe(fileURL: file, language: nil).text == "[mock en-US] 480 frames")
        let korean = TranscriptionService(engine: MockTranscriptionEngine(), tempRoot: root, systemLanguage: "ko-KR")
        #expect(try await korean.transcribe(fileURL: file, language: nil).text == "[mock ko-KR] 480 frames")
        #expect(FileManager.default.fileExists(atPath: file.path), "a caller's file is never deleted")
        #expect(await service.installedLocales() == ["en-US", "ko-KR"])
        #expect(await service.supportedLocales() == ["en-US", "ja-JP", "ko-KR"])
    }

    @Test("E-STT-1 locale errors come before any file is written")
    func localeErrors() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TranscriptionService(engine: MockTranscriptionEngine(), tempRoot: root, systemLanguage: "ja-JP")
        let notInstalled = await failure { try await service.transcribe(audio: wavBytes(frames: 100), language: "ja") }
        #expect(notInstalled?.code == .notInstalled)
        let unsupported = await failure { try await service.transcribe(audio: wavBytes(frames: 100), language: "xx") }
        #expect(unsupported?.code == .unsupportedLanguage)
        let ambiguous = await failure { try await service.transcribe(audio: wavBytes(frames: 100), language: nil) }
        #expect(ambiguous?.code == .invalidRequest)
        #expect(entries(root).isEmpty)
    }

    @Test("E-STT-2 the private temp directory is gone after success and after failure")
    func tempCleanup() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TranscriptionService(engine: MockTranscriptionEngine(), tempRoot: root, systemLanguage: "en-US")
        _ = try await service.transcribe(audio: wavBytes(frames: 2400), language: "ko")
        #expect(entries(root).isEmpty, "after success: \(entries(root))")
        _ = await failure { try await service.transcribe(audio: Data("not audio".utf8), language: "ko") }
        #expect(entries(root).isEmpty, "after a decoding failure: \(entries(root))")
        _ = await failure { try await service.transcribe(audio: wavBytes(frames: 100), language: "ja") }
        #expect(entries(root).isEmpty, "after a locale failure: \(entries(root))")
    }

    @Test("E-STT-2 while the upload is on disk it is private: the directory is 0700 and the file 0600")
    func tempIsPrivate() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let seen = LockedBox<[(dir: Int, file: Int)]>([])
        let service = TranscriptionService(engine: MockTranscriptionEngine(), tempRoot: root, systemLanguage: "en-US") { url in
            let dirMode = (try? FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)[.posixPermissions] as? Int) ?? -1
            let fileMode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
            seen.update { $0.append((dirMode, fileMode)) }
        }
        _ = try await service.transcribe(audio: wavBytes(frames: 100), language: "ko")
        #expect(seen.value.count == 1)
        #expect(seen.value.first?.dir == 0o700)
        #expect(seen.value.first?.file == 0o600)
    }

    @Test("E-STT-2 the upload is unlinked before the engine runs and the open handle still reads it")
    func unlinkedBeforeEngine() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let seen = LockedBox<[(entries: Int, length: Int64)]>([])
        let engine = ProbingEngine { file in
            seen.update { $0.append((entries(root).count, file.length)) }
        }
        let service = TranscriptionService(engine: engine, tempRoot: root, systemLanguage: "en-US")
        _ = try await service.transcribe(audio: wavBytes(frames: 1234), language: "ko")
        #expect(seen.value.count == 1)
        #expect(seen.value.first?.entries == 0, "the temp directory must be gone while the engine works")
        #expect(seen.value.first?.length == 1234)
    }

    @Test("E-STT-2 the upload root follows $TMPDIR when it is a directory")
    func tempRootFollowsTmpdir() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(TranscriptionService.defaultTempRoot(env: ["TMPDIR": root.path]).path == root.path)
        let fallback = FileManager.default.temporaryDirectory.path
        #expect(TranscriptionService.defaultTempRoot(env: [:]).path == fallback)
        #expect(TranscriptionService.defaultTempRoot(env: ["TMPDIR": root.path + "/missing"]).path == fallback)
    }

    @Test("E-STT-2 stale upload directories are removed, fresh ones and strangers are kept")
    func staleSweep() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        func make(_ name: String, age: TimeInterval) throws {
            let dir = root.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("audio"))
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: dir.path)
        }
        try make("maclang-old", age: 11 * 60)
        try make("maclang-fresh", age: 60)
        try make("other-old", age: 3600)
        try Data("x".utf8).write(to: root.appendingPathComponent("maclang-file"))
        let removed = TranscriptionService.removeStaleUploads(in: root, olderThan: 600)
        #expect(removed == 1)
        #expect(entries(root).sorted() == ["maclang-file", "maclang-fresh", "other-old"])
    }

    @Test("E-STT-3 corrupt bytes are invalid_request on the file field; an empty recording is no_audio")
    func badAudio() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TranscriptionService(engine: MockTranscriptionEngine(), tempRoot: root, systemLanguage: "en-US")
        let corrupt = await failure { try await service.transcribe(audio: Data("this is not audio".utf8), language: "ko") }
        #expect(corrupt?.code == .invalidRequest)
        #expect(corrupt?.field == "file")
        #expect(corrupt?.fix == "send a WAV, AIFF, CAF, M4A/AAC, MP3 or FLAC file")
        let empty = await failure { try await service.transcribe(audio: Data(), language: "ko") }
        #expect(empty?.field == "file")
        let silent = await failure { try await service.transcribe(audio: wavBytes(frames: 0), language: "ko") }
        #expect(silent?.code == .noAudio)
        #expect(silent?.message.contains("no audio frames") == true)
        #expect(entries(root).isEmpty)
        let missing = await failure { try await service.transcribe(fileURL: root.appendingPathComponent("nope.wav"), language: "ko") }
        #expect(missing?.code == .invalidRequest)
        #expect(missing?.field == "file")
    }

    @Test("E-STT-4 a slow engine times out and the temp directory still disappears")
    func timeoutCleanup() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TranscriptionService(engine: MockTranscriptionEngine(delayMs: 600), tempRoot: root, systemLanguage: "en-US")
        let audio = wavBytes(frames: 2400)
        let error = await failure { try await withTimeout(seconds: 0.1) { try await service.transcribe(audio: audio, language: "ko") } }
        #expect(error?.code == .timeout)
        // no waiting: the upload was unlinked before the slow engine started, so the timeout path leaves nothing
        #expect(entries(root).isEmpty, "left behind: \(entries(root))")
    }

    @Test("E-STT-1 the factory picks the mock engine for MACLANG_ENGINE=mock")
    func factory() async {
        let engine = EngineFactory.makeTranscription(env: ["MACLANG_ENGINE": "mock"])
        #expect(engine is MockTranscriptionEngine)
        #expect(await engine.installedLocales() == ["en-US", "ko-KR"])
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func update(_ change: (inout T) -> Void) { lock.lock(); change(&stored); lock.unlock() }
}

/// Reports what the engine can see while it holds the opened upload.
private struct ProbingEngine: TranscriptionEngine {
    let probe: @Sendable (AVAudioFile) -> Void
    init(probe: @escaping @Sendable (AVAudioFile) -> Void) { self.probe = probe }
    func installedLocales() async -> [String] { ["ko-KR"] }
    func supportedLocales() async -> [String] { ["ko-KR"] }
    func transcribe(file: AVAudioFile, locale: String) async throws(EngineError) -> [TranscriptResult] {
        probe(file)
        return [TranscriptResult(start: 0, end: 0, runs: [TimedRun(text: "ok", start: nil, end: nil)])]
    }
}
