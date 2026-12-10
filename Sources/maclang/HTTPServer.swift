// Adapted from mac-local-vision (MIT, same author).
import Foundation
import Darwin
import Network
import os
import LangCore
import LangEngine

enum HTTPServer {}

// MARK: - serving

/// Runs engine work one call at a time (FIFO). Waiters that were cancelled while queued do not
/// start their work.
actor SerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

struct ServerSettings: Sendable {
    let host: String
    let port: Int
    let maxBodyBytes: Int
    /// Body cap of `POST /v1/audio/transcriptions` only (audio is far larger than text).
    let maxAudioBytes: Int
    let engineTimeout: Double
    /// A connection that sends nothing for this long is dropped (milliseconds; 30000 unless a test sets it).
    let idleTimeoutMs: Int
    /// Bound of one chat completion (queue wait plus the call). Separate from `engineTimeout` because the
    /// first call after a cold start loads the model, which takes around 45 seconds.
    let generateTimeout: Double
    /// Bound of one transcription (queue wait plus decoding and recognition). Long recordings take minutes.
    let transcribeTimeout: Double
    let engineName: String
    let session: String
    let label: String
    /// Started by launchd for this label (`XPC_SERVICE_NAME == label`): KeepAlive keeps retrying.
    let supervised: Bool
}

/// Everything a request handler needs. Translation goes through `gate` and `withTimeout`, speech,
/// transcription and generation through their own gates, so a long synthesis never holds a translation back.
/// The language catalog does not: it only queries `LanguageAvailability` (no sessions), and
/// its ~16 s start-up warm-up must not hold the first translation behind it.
final class ServerContext: Sendable {
    let engine: any TranslationEngine
    let gate = SerialGate()
    let speech: SpeechService
    let speechGate = SerialGate()
    let transcription: TranscriptionService
    let transcriptionGate = SerialGate()
    let generation: any GenerationEngine
    let generationGate = SerialGate()
    let catalog: LanguageCatalog
    let settings: ServerSettings
    let healthBody: String

    init(engine: any TranslationEngine, speech: SpeechService, transcription: TranscriptionService,
         generation: any GenerationEngine, settings: ServerSettings) {
        self.engine = engine
        self.speech = speech
        self.transcription = transcription
        self.generation = generation
        self.settings = settings
        self.catalog = LanguageCatalog(validate: { (s: StrategyOption?) throws(EngineError) in try engine.validateStrategy(s) }) { strategy, from in
            try await engine.languages(strategy: strategy, from: from)
        }
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path
            ?? CommandLine.arguments.first ?? "maclang"
        self.healthBody = Wire.jsonBody(Wire.health(
            version: Version.current, pid: Int(getpid()), session: settings.session,
            engine: settings.engineName, label: settings.label, executable: executable))
    }

    /// Serialized, time-bounded engine call. The timeout covers queue wait plus the call.
    func engineCall<T: Sendable>(_ operation: @escaping @Sendable (any TranslationEngine) async throws -> T) async throws(EngineError) -> T {
        let engine = self.engine
        let gate = self.gate
        return try await withTimeout(seconds: settings.engineTimeout) {
            try await gate.run { try await operation(engine) }
        }
    }

    /// Serialized, time-bounded speech call on the speech queue. Same timeout semantics as `engineCall`.
    func speechCall<T: Sendable>(_ operation: @escaping @Sendable (SpeechService) async throws -> T) async throws(EngineError) -> T {
        let speech = self.speech
        let gate = self.speechGate
        return try await withTimeout(seconds: settings.engineTimeout) {
            try await gate.run { try await operation(speech) }
        }
    }

    /// Serialized, time-bounded generation call on its own queue, bounded by `generateTimeout`.
    func generationCall<T: Sendable>(_ operation: @escaping @Sendable (any GenerationEngine) async throws -> T) async throws(EngineError) -> T {
        let generation = self.generation
        let gate = self.generationGate
        return try await withTimeout(seconds: settings.generateTimeout) {
            try await gate.run { try await operation(generation) }
        }
    }

    /// Serialized, time-bounded transcription call on its own queue (decoding plus recognition).
    func transcriptionCall<T: Sendable>(_ operation: @escaping @Sendable (TranscriptionService) async throws -> T) async throws(EngineError) -> T {
        let transcription = self.transcription
        let gate = self.transcriptionGate
        let seconds = settings.transcribeTimeout
        do {
            return try await withTimeout(seconds: seconds) {
                try await gate.run { try await operation(transcription) }
            }
        } catch {
            throw TranscriptionTimeout.rewrite(error, seconds: seconds, local: false)
        }
    }
}

struct HTTPResult {
    static let jsonContentType = "application/json; charset=utf-8"

    let status: Int
    let data: Data
    let contentType: String
    var code: ErrorCode? = nil

    /// A JSON or text response (the default content type).
    init(status: Int, body: String, code: ErrorCode? = nil) {
        self.status = status
        self.data = Data(body.utf8)
        self.contentType = Self.jsonContentType
        self.code = code
    }

    /// A response with an explicit content type and binary body.
    init(status: Int, contentType: String, data: Data, code: ErrorCode? = nil) {
        self.status = status
        self.data = data
        self.contentType = contentType
        self.code = code
    }
}

extension HTTPServer {
    /// Request logging never includes bodies, query strings or translations.
    private static func log(_ message: String) {
        IO.warn("maclang serve: \(message)")
    }

    static func run(settings: ServerSettings, engine: any TranslationEngine, speech: SpeechService,
                    transcription: TranscriptionService, generation: any GenerationEngine) async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let context = ServerContext(engine: engine, speech: speech, transcription: transcription,
                                    generation: generation, settings: settings)

        func alreadyRunningOrFail(_ reason: String) -> Int32 {
            let clientHost = Config(host: settings.host, port: settings.port).clientHost
            if let info = ServerClient(host: clientHost, port: settings.port).health(timeout: 1) {
                if settings.supervised {
                    // Exit non-zero so KeepAlive(SuccessfulExit=false) retries until the unsupervised
                    // instance is gone and launchd owns the server.
                    log("another maclang (version \(info.version)) holds \(settings.host):\(settings.port); exiting so launchd retries")
                    return ExitCode.runtimeError.rawValue
                }
                log("already running on \(settings.host):\(settings.port) (version \(info.version))")
                return ExitCode.success.rawValue
            }
            IO.warn("error: could not bind to \(settings.host):\(settings.port) (\(reason))")
            return ExitCode.runtimeError.rawValue
        }

        guard let listener = makeListener(host: settings.host, port: UInt16(settings.port)) else {
            return alreadyRunningOrFail("port may be in use")
        }

        enum Event { case ready, failed(String), cancelled, signalled }
        let (events, continuation) = AsyncStream<Event>.makeStream()

        listener.newConnectionHandler = { conn in
            Task { await handle(conn, context: context) }
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: continuation.yield(.ready)
            case .failed(let err): continuation.yield(.failed("\(err)"))
            case .waiting(let err): continuation.yield(.failed("\(err)"))
            case .cancelled: continuation.yield(.cancelled)
            default: break
            }
        }

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let sources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { continuation.yield(.signalled) }
            source.resume()
            return source
        }
        defer { sources.forEach { $0.cancel() } }

        listener.start(queue: .global(qos: .userInitiated))

        var isReady = false
        for await event in events {
            switch event {
            case .ready:
                isReady = true
                log("listening on \(settings.host):\(settings.port) (engine \(settings.engineName), session \(settings.session)\(settings.supervised ? ", launchd-managed" : ""))")
                Task { await context.catalog.warmUp() }
            case .failed(let reason):
                listener.cancel()
                if isReady {
                    IO.warn("error: listener failed: \(reason)")
                    return ExitCode.runtimeError.rawValue
                }
                return alreadyRunningOrFail(reason)
            case .signalled:
                log("shutting down")
                listener.cancel()
                // Wait for the cancelled state so the port is released before exit.
            case .cancelled:
                return ExitCode.success.rawValue
            }
        }
        return ExitCode.success.rawValue
    }

    // MARK: listener / connection

    private static func makeListener(host: String, port: UInt16) -> NWListener? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            IO.warn("error: invalid port value \(port)"); return nil
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener: NWListener?
        if host == "0.0.0.0" || host == "::" {
            listener = try? NWListener(using: params, on: nwPort)
        } else {
            // requiredLocalEndpoint already contains the port. Passing `on: nwPort` as
            // well makes Network.framework reject explicit hosts on macOS 27.
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            listener = try? NWListener(using: params)
        }
        return listener
    }

    private static func receiveChunk(_ conn: NWConnection) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                if let data, !data.isEmpty { c.resume(returning: data) } else { c.resume(returning: nil) }
            }
        }
    }

    private static let noLengthError = LangError(
        .invalidRequest, "chunked bodies are not supported; send Content-Length",
        fix: "send the body with a Content-Length header (e.g. curl --data-binary) instead of Transfer-Encoding: chunked",
        field: "Content-Length")

    /// Drops a connection that stops sending: every received chunk pushes the deadline back.
    private final class IdleWatchdog: Sendable {
        private struct State { var generation = 0; var fired = false; var stopped = false }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let conn: NWConnection
        private let interval: DispatchTimeInterval

        init(conn: NWConnection, milliseconds: Int) {
            self.conn = conn
            self.interval = .milliseconds(milliseconds)
        }

        /// Push the deadline back by one interval; an earlier timer then finds a newer generation and does nothing.
        func reset() {
            let generation: Int? = state.withLock { s in
                guard !s.stopped else { return nil }
                s.generation += 1
                return s.generation
            }
            guard let generation else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + interval) { [self] in fire(generation) }
        }

        private func fire(_ generation: Int) {
            let drop = state.withLock { s -> Bool in
                guard !s.stopped, s.generation == generation else { return false }
                s.fired = true
                return true
            }
            if drop { conn.cancel() }
        }

        /// The request is complete (or the connection is done): no more dropping.
        func stop() {
            state.withLock { $0.stopped = true }
        }

        var didFire: Bool { state.withLock { $0.fired } }
    }

    private enum Received {
        case request(HTTPRequest)
        case reject(LangError)
        case none
    }

    private static func handle(_ conn: NWConnection, context: ServerContext) async {
        conn.start(queue: .global(qos: .userInitiated))
        // Drop connections that stop sending before the request is complete.
        let watchdog = IdleWatchdog(conn: conn, milliseconds: context.settings.idleTimeoutMs)
        watchdog.reset()
        defer { watchdog.stop(); conn.cancel() }

        let result: HTTPResult
        var logLine = "?"
        switch await receiveHTTPRequest(conn, settings: context.settings, onChunk: { watchdog.reset() }) {
        case .none:
            // Only the fact is logged, never what the client had sent so far.
            if watchdog.didFire { log("? -> dropped (idle)") }
            return
        case .reject(let error):
            result = errorResult(error)
        case .request(let req):
            watchdog.stop()
            let path = req.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? req.path
            logLine = "\(req.method) \(path)"
            switch await route(req, path: path, conn: conn, context: context) {
            case .result(let r):
                result = r
            case .streamed(let outcome):
                // The response already went out as server-sent events.
                log("\(logLine) -> 200 \(outcome)")
                return
            }
        }
        log("\(logLine) -> \(result.status)" + (result.code.map { " \($0.rawValue)" } ?? ""))
        await sendHTTPResponse(conn, result: result)
        if result.code == .payloadTooLarge {
            // The client is probably still sending the oversized body. Closing now would reset the
            // connection and could discard the 413 it has not read yet, so read and discard until it
            // finishes or 2 s pass.
            let cutoff = DispatchWorkItem { conn.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: cutoff)
            while await receiveChunk(conn) != nil {}
            cutoff.cancel()
        }
    }

    // MARK: routing

    private static func errorResult(_ e: LangError) -> HTTPResult {
        HTTPResult(status: e.code.httpStatus ?? 500, body: Wire.jsonBody(Wire.errorBody(e)), code: e.code)
    }

    /// Method each known path accepts (for the 405 fix).
    private static let allowedMethod: [String: String] = [
        "/health": "GET", "/translate": "POST", "/detect": "POST", "/languages": "GET",
        "/v1/audio/speech": "POST", "/voices": "GET", "/v1/audio/transcriptions": "POST",
        "/v1/chat/completions": "POST", "/v1/models": "GET",
    ]
    static let transcriptionPath = "/v1/audio/transcriptions"

    /// A routed request: a response to send, or a stream that was already written to the connection
    /// (`outcome` completes the log line: `stream`, `stream <code>`, `stream dropped`).
    private enum Routed {
        case result(HTTPResult)
        case streamed(String)
    }

    private static func route(_ req: HTTPRequest, path: String, conn: NWConnection, context: ServerContext) async -> Routed {
        if path == "/v1/chat/completions", req.method == "POST" {
            do {
                let request = try Wire.decodeChat(body: req.body, contentType: req.headers["content-type"])
                if request.stream { return await streamChat(request, conn: conn, context: context) }
            } catch {
                return .result(errorResult(error))
            }
        }
        return .result(await route(req, path: path, context: context))
    }

    /// Answer a `"stream": true` chat completion with server-sent events. The headers wait for the first
    /// delta, so anything that fails before it (availability, queue timeout, a blocked prompt) is the
    /// ordinary JSON error response; a failure after it becomes an error event and the stream ends
    /// without `[DONE]`.
    private static func streamChat(_ request: ChatRequest, conn: NWConnection, context: ServerContext) async -> Routed {
        let writer = ChatStreamWriter(conn: conn, id: Wire.newChatCompletionID(), created: Int(Date().timeIntervalSince1970))
        do {
            _ = try await context.generationCall { engine in
                try await engine.generate(request, onDelta: { piece in try await writer.send(delta: piece) })
            }
            return .streamed(await writer.finish(includeUsage: request.includeUsage) ? "stream" : "stream dropped")
        } catch {
            switch await writer.fail(error) {
            case .notStarted: return .result(errorResult(error))
            case .reported: return .streamed("stream \(error.code.rawValue)")
            case .dropped: return .streamed("stream dropped")
            }
        }
    }

    private static func route(_ req: HTTPRequest, path: String, context: ServerContext) async -> HTTPResult {
        let contentType = req.headers["content-type"]
        do {
            switch (path, req.method) {
            case ("/health", "GET"):
                return HTTPResult(status: 200, body: context.healthBody)
            case ("/translate", "POST"):
                let tr = try Wire.decodeTranslate(body: req.body, contentType: contentType)
                return try await translate(tr, context: context)
            case ("/detect", "POST"):
                let text = try Wire.decodeDetect(body: req.body, contentType: contentType)
                let found = NLDetector.detect(text, max: 3)
                guard !found.isEmpty else { throw LangError(.unableToDetect, "could not detect the language", field: "q") }
                return HTTPResult(status: 200, body: Wire.jsonBody(Wire.detect(found)))
            case ("/languages", "GET"):
                return try await languages(query: req.path, context: context)
            case ("/v1/audio/speech", "POST"):
                let request = try Wire.decodeSpeech(body: req.body, contentType: contentType)
                let audio = try await context.speechCall { speech in try await speech.speak(request) }
                return HTTPResult(status: 200, contentType: request.format.contentType, data: audio)
            case ("/voices", "GET"):
                return try voices(query: req.path, context: context)
            case (transcriptionPath, "POST"):
                let query = req.path.firstIndex(of: "?").map { String(req.path[req.path.index(after: $0)...]) }
                let request = try Wire.decodeTranscription(body: req.body, contentType: contentType, query: query)
                let transcript = try await context.transcriptionCall { service in
                    try await service.transcribe(audio: request.audio, language: request.language)
                }
                switch request.format {
                case .json: return HTTPResult(status: 200, body: Wire.jsonBody(Wire.transcription(text: transcript.text)))
                case .text: return HTTPResult(status: 200, contentType: request.format.contentType, data: Data(transcript.text.utf8))
                case .verboseJSON, .srt, .vtt:
                    let body = request.format.render(TranscriptionOutput(transcript)) ?? ""
                    return HTTPResult(status: 200, contentType: request.format.contentType, data: Data(body.utf8))
                }
            case ("/v1/chat/completions", "POST"):
                let request = try Wire.decodeChat(body: req.body, contentType: contentType)
                let content = try await context.generationCall { engine in try await engine.generate(request) }
                let value = Wire.chatCompletion(content: content, id: Wire.newChatCompletionID(), created: Int(Date().timeIntervalSince1970))
                return HTTPResult(status: 200, body: Wire.jsonBody(value))
            case ("/v1/models", "GET"):
                return HTTPResult(status: 200, body: Wire.jsonBody(Wire.models))
            case ("/health", _), ("/translate", _), ("/detect", _), ("/languages", _), ("/v1/audio/speech", _), ("/voices", _), (transcriptionPath, _),
                 ("/v1/chat/completions", _), ("/v1/models", _):
                let allowed = allowedMethod[path] ?? "GET"
                return errorResult(LangError(.methodNotAllowed, "method \(req.method) not allowed for \(path)",
                                             fix: "use \(allowed) \(path)", field: "method", received: req.method))
            default:
                return errorResult(LangError(.notFound, "unknown path \(path)",
                                             fix: ErrorCode.notFound.defaultFix, field: "path", received: path))
            }
        } catch let e as LangError {
            return errorResult(e)
        } catch {
            return errorResult(LangError(.internalError, "internal error"))
        }
    }

    private static func translate(_ tr: TranslateRequest, context: ServerContext) async throws(LangError) -> HTTPResult {
        let from: String? = tr.source == "auto" ? nil : tr.source
        let texts = tr.texts
        let target = tr.target
        let strategy = tr.strategy
        let results: [TranslateResult] = try await context.engineCall { engine in
            var out: [TranslateResult] = []
            for text in texts {
                let o = try await engine.translate(text, from: from, to: target, strategy: strategy)
                out.append(TranslateResult(text: o.text, detected: o.detected))
            }
            return out
        }
        let value = Wire.translateResponse(results, batch: tr.isBatch, alternatives: tr.alternatives)
        return HTTPResult(status: 200, body: Wire.jsonBody(value))
    }

    private static func voices(query path: String, context: ServerContext) throws(LangError) -> HTTPResult {
        var language: String?
        if let q = path.firstIndex(of: "?"), let raw = Wire.parseForm(String(path[path.index(after: q)...]))["language"] as? String {
            language = try VoiceLanguage.normalize(raw, field: "language")
        }
        let voices = VoiceInfo.filter(context.speech.voices(), language: language)
        return HTTPResult(status: 200, body: Wire.jsonBody(Wire.voices(voices)))
    }

    private static func languages(query path: String, context: ServerContext) async throws(LangError) -> HTTPResult {
        var requested: StrategyOption?
        if let q = path.firstIndex(of: "?") {
            let params = Wire.parseForm(String(path[path.index(after: q)...]))
            if let raw = params["strategy"] as? String {
                guard let s = StrategyOption(rawValue: raw) else {
                    throw LangError(.invalidRequest, "strategy must be high-fidelity or low-latency", fix: "use ?strategy=high-fidelity or ?strategy=low-latency, or omit it", field: "strategy", received: raw)
                }
                requested = s
            }
        }
        let strategy = requested
        let catalog = context.catalog
        let entries = try await withTimeout(seconds: context.settings.engineTimeout) {
            try await catalog.languages(strategy: strategy, from: nil)
        }
        return HTTPResult(status: 200, body: Wire.jsonBody(Wire.languages(entries)))
    }

    // MARK: wire I/O

    /// Accumulate raw bytes until the headers plus `Content-Length` body bytes have arrived.
    /// A declared body above the cap is rejected from the headers alone.
    private static func receiveHTTPRequest(_ conn: NWConnection, settings: ServerSettings, onChunk: @Sendable () -> Void) async -> Received {
        let sep = Data("\r\n\r\n".utf8)
        let headerCap = 65_536
        var buf = Data()
        var bodyStart: Int?
        var expected = 0

        while true {
            guard let chunk = await receiveChunk(conn) else { return .none }
            onChunk()
            buf.append(chunk)

            if bodyStart == nil {
                if let range = buf.range(of: sep) {
                    bodyStart = buf.distance(from: buf.startIndex, to: range.upperBound)
                    guard let head = String(data: buf[buf.startIndex..<range.lowerBound], encoding: .utf8) else {
                        return .reject(LangError(.invalidRequest, "headers are not valid UTF-8", fix: "send ASCII/UTF-8 request headers"))
                    }
                    let headLines = head.components(separatedBy: "\r\n")
                    let requestLine = headLines.first?.split(separator: " ") ?? []
                    let method = requestLine.first.map(String.init) ?? ""
                    // The cap depends on the route: only a transcription upload (POST) gets the larger audio cap.
                    let target = requestLine.count > 1 ? String(requestLine[1]) : ""
                    let targetPath = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target
                    let forAudio = method == "POST" && targetPath == transcriptionPath
                    let maxBody = forAudio ? settings.maxAudioBytes : settings.maxBodyBytes
                    var sawLength = false
                    var wantsContinue = false
                    for line in headLines.dropFirst() {
                        let lower = line.lowercased()
                        if lower.hasPrefix("expect:"), lower.contains("100-continue") { wantsContinue = true }
                        if lower.hasPrefix("transfer-encoding:"), lower.contains("chunked") {
                            return .reject(Self.noLengthError)
                        }
                        if lower.hasPrefix("content-length:") {
                            sawLength = true
                            let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            guard let cl = Int(value), cl >= 0 else {
                                return .reject(LangError(.invalidRequest, "invalid Content-Length", fix: "send Content-Length as the body size in bytes", field: "Content-Length", received: value))
                            }
                            expected = cl
                        }
                    }
                    // No Content-Length is an empty body, unless bytes follow the headers anyway.
                    if !sawLength, ["POST", "PUT", "PATCH"].contains(method), buf.count > (bodyStart ?? 0) {
                        return .reject(Self.noLengthError)
                    }
                    if expected > maxBody {
                        if forAudio {
                            let mib = maxBody / (1024 * 1024)
                            return .reject(LangError(.payloadTooLarge, "request body exceeds \(mib) MiB",
                                                     fix: "split the recording into parts under \(mib) MiB, or start the server with a larger `serve --max-audio-mib`",
                                                     field: "Content-Length", received: "\(expected)"))
                        }
                        return .reject(LangError(.payloadTooLarge, "request body exceeds \(maxBody / 1024) KiB",
                                                 fix: "split the text into requests under \(maxBody / 1024) KiB, or start the server with a larger `serve --max-body-kib`",
                                                 field: "Content-Length", received: "\(expected)"))
                    }
                    // `Expect: 100-continue` clients (curl, for bodies over 1 MiB) wait for this before they
                    // send the body. Only an acceptable declared length gets it; an oversized one was rejected above.
                    if wantsContinue, buf.count - (bodyStart ?? 0) < expected {
                        await sendInterim(conn)
                    }
                } else if buf.count > headerCap {
                    return .reject(LangError(.invalidRequest, "request headers too large", fix: "send fewer or shorter request headers (limit 64 KiB)"))
                }
            }
            if let start = bodyStart, buf.count - start >= expected { break }
        }

        do { return .request(try HTTPParser.parse(buf)) }
        catch { return .reject(LangError(.invalidRequest, "malformed HTTP request", fix: "send a well-formed HTTP/1.1 request, e.g. `curl -s -d 'q=Hello&source=auto&target=ko' http://127.0.0.1:9091/translate`")) }
    }

    /// Writes one streamed chat completion. Every write is queued on the connection under a lock, so the
    /// events keep their order even when a timeout reports an error while a delta is being sent, and
    /// nothing is written after the stream was closed.
    private final class ChatStreamWriter: Sendable {
        private struct State { var started = false; var closed = false; var broken = false }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let conn: NWConnection
        private let id: String
        private let created: Int

        enum Failure { case notStarted, reported, dropped }

        init(conn: NWConnection, id: String, created: Int) {
            self.conn = conn
            self.id = id
            self.created = created
        }

        private var head: Data {
            Data(("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: \(SSE.contentType)\r\n"
                  + "Cache-Control: no-cache\r\n\r\n").utf8)
        }

        private func event(_ delta: Wire.ChunkDelta) -> Data {
            SSE.event(Wire.compactJSON(Wire.chatChunk(id: id, created: created, delta: delta)))
        }

        /// Queue the bytes `build` returns (nil: write nothing) and wait until they were handed to the
        /// network. False when nothing was written or the connection failed.
        private func write(_ build: (inout State) -> Data?) async -> Bool {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                // Unchecked: `build` runs synchronously inside the lock and is not stored.
                let queued = state.withLockUnchecked { s -> Bool in
                    guard let data = build(&s) else { return false }
                    conn.send(content: data, completion: .contentProcessed { [self] error in
                        if error != nil { state.withLock { $0.broken = true } }
                        c.resume(returning: error == nil)
                    })
                    return true
                }
                if !queued { c.resume(returning: false) }
            }
        }

        /// One content delta (the headers and the role chunk go first). Throws when the client is gone.
        func send(delta: String) async throws {
            let ok = await write { s in
                guard !s.closed, !s.broken else { return nil }
                var out = Data()
                if !s.started {
                    s.started = true
                    out.append(head)
                    out.append(event(.role))
                }
                out.append(event(.content(delta)))
                return out
            }
            if !ok { throw CancellationError() }
        }

        /// The stop chunk, the usage chunk when asked for, and `[DONE]`. False when the client was gone.
        func finish(includeUsage: Bool) async -> Bool {
            await write { s in
                guard !s.closed, !s.broken else { return nil }
                s.closed = true
                var out = Data()
                if !s.started {
                    s.started = true
                    out.append(head)
                    out.append(event(.role))
                }
                out.append(event(.stop))
                if includeUsage { out.append(SSE.event(Wire.compactJSON(Wire.chatUsageChunk(id: id, created: created)))) }
                out.append(SSE.done)
                return out
            }
        }

        /// Close the stream after a failure: nothing was sent yet (the caller answers with JSON), the
        /// error went out as an event, or the client was already gone.
        func fail(_ error: LangError) async -> Failure {
            let snapshot = state.withLock { s -> State in
                let before = s
                s.closed = true
                return before
            }
            guard snapshot.started else { return .notStarted }
            guard !snapshot.broken, !snapshot.closed else { return .dropped }
            let body = SSE.event(Wire.compactJSON(Wire.errorBody(error)))
            let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                conn.send(content: body, completion: .contentProcessed { error in c.resume(returning: error == nil) })
            }
            return ok ? .reported : .dropped
        }
    }

    private static func sendInterim(_ conn: NWConnection) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            conn.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in c.resume() })
        }
    }

    private static func sendHTTPResponse(_ conn: NWConnection, result: HTTPResult) async {
        let status = result.status
        let header = "HTTP/1.1 \(status) \(httpPhrase(status))\r\nConnection: close\r\n"
            + "Content-Type: \(result.contentType)\r\nContent-Length: \(result.data.count)\r\n\r\n"
        var resp = Data(header.utf8)
        resp.append(result.data)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            conn.send(content: resp, completion: .contentProcessed { error in
                if error != nil { log("send error (\(status))") }
                c.resume()
            })
        }
    }

    private static func httpPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Content Too Large"
        case 422: return "Unprocessable Content"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "Status \(status)"
        }
    }
}
