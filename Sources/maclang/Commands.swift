import Foundation
import LangCore
import LangEngine
import Darwin
import Synchronization

// MARK: - shared helpers

let environment = ProcessInfo.processInfo.environment

/// Example invocations quoted in `readText`'s fixes.
private struct TextExamples {
    let quoted: String
    let piped: String
    static let translate = TextExamples(quoted: "maclang translate \"Hello world\" --to ko", piped: "echo Hello | maclang translate --to ko")
    static let speak = TextExamples(quoted: "maclang speak \"Hello world\" --out speech.wav", piped: "echo Hello | maclang speak --out speech.wav")
    static let generate = TextExamples(quoted: "maclang generate \"Hello world\"", piped: "echo Hello | maclang generate")
}

private func readText(_ args: ParsedArgs, examples: TextExamples = .translate) throws -> String {
    guard args.positionals.count <= 1 else {
        throw CLIError("expected a single TEXT argument (quote it), got \(args.positionals.count)",
                       fix: "quote the text: `\(examples.quoted)`, or pipe it on stdin", field: "TEXT", received: args.positionals.joined(separator: " "))
    }
    var text: String
    if let given = args.firstPositional {
        text = given
    } else {
        text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        if text.hasSuffix("\r\n") { text.removeLast(2) } else if text.hasSuffix("\n") { text.removeLast() }
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        let hello = examples.quoted.replacingOccurrences(of: "Hello world", with: "Hello")
        throw CLIError("input text is empty", fix: "pass non-blank text: `\(hello)` or `\(examples.piped)`", field: "TEXT", received: "")
    }
    return text
}

private func language(_ args: ParsedArgs, _ key: String) throws -> String? {
    guard let raw = try optString(args, key) else { return nil }
    do { return try LanguageCode.normalize(raw, field: "--\(key)") } catch { throw CLIError(error) }
}

private func strategy(_ args: ParsedArgs) throws -> StrategyOption? {
    guard let raw = try optString(args, "strategy") else { return nil }
    guard let s = StrategyOption(rawValue: raw) else {
        throw CLIError("invalid --strategy: \(raw) (expected high-fidelity|low-latency)", fix: "use `--strategy high-fidelity` or `--strategy low-latency`, or omit it (maclang then requests high fidelity)", field: "--strategy", received: raw)
    }
    return s
}

private func routeRequest(_ args: ParsedArgs) throws -> RouteRequest {
    guard let raw = try optString(args, "route") else { return .auto }
    guard let r = RouteRequest(rawValue: raw) else {
        throw CLIError("invalid --route: \(raw) (expected auto|local|server)", fix: "use `--route auto`, `--route local` or `--route server`", field: "--route", received: raw)
    }
    return r
}

/// Single routing decision. The session is probed only when the table needs it.
private func resolveRoute(_ args: ParsedArgs) throws -> Route {
    let requested = try routeRequest(args)
    let engine = EngineKind(env: environment)
    let session: SessionKind = (requested == .auto && engine == .apple) ? Launcher.sessionKind() : .gui
    return Route.resolve(requested: requested, session: session, engine: engine)
}

// MARK: - forwarding to the login-session server

func loadConfig(_ paths: Paths) throws -> Config {
    do { return try Config.parse(try? Data(contentsOf: paths.config)) } catch { throw CLIError(error) }
}

func waitForHealth(_ client: ServerClient, until deadline: Date, interval: TimeInterval = 0.2) -> HealthInfo? {
    while true {
        let left = deadline.timeIntervalSinceNow
        if left <= 0 { return nil }
        if let info = client.health(timeout: min(1, left)) { return info }
        Thread.sleep(forTimeInterval: min(interval, max(0, deadline.timeIntervalSinceNow)))
    }
}

/// The one start path (CLI auto-start and `service start`): materialize the bundle, then either
/// kickstart the loaded LaunchAgent or `open` the bundle, and wait for /health. Callers must have
/// established that no maclang server is running (the bundle may be replaced).
func startServer(paths: Paths, client: ServerClient, deadline: Date) throws -> HealthInfo {
    let failure = CLIError("could not start the maclang server in a GUI login session (is a user logged in?)",
                           code: .sessionUnavailable,
                           fix: "log in to this Mac's desktop (a locked screen is fine), then retry; if you are logged in, run `maclang doctor` and read \(paths.serverLog.path)",
                           field: "label", received: paths.label)
    try AppBundle.ensure(paths, deadline: deadline)
    let target = "gui/\(getuid())/\(paths.label)"
    // Kickstart only our own agent; a loaded service with the same label but another program is not ours.
    let printed = Launcher.launchctl(["print", target], timeout: min(2, max(0.1, deadline.timeIntervalSinceNow)))
    if printed?.status == 0,
       AgentSpec.isOwn(program: AgentSpec.parsePrint(printed?.text ?? "").program, expected: paths.bundleExecutable.path) {
        let out = Launcher.launchctl(["kickstart", target], timeout: min(10, max(0.1, deadline.timeIntervalSinceNow)))
        guard out?.status == 0 else {
            let output = (out?.text ?? "no output").trimmingCharacters(in: .whitespacesAndNewlines)
            throw CLIError("launchctl kickstart failed: \(output)", code: .sessionUnavailable,
                           fix: "retry `maclang service start`; if it keeps failing run `maclang service install` again, and check \(paths.serverLog.path)")
        }
    } else {
        let openTimeout = min(10, deadline.timeIntervalSinceNow)
        guard openTimeout > 0, Launcher.openApp(paths.appBundle, timeout: openTimeout) else { throw failure }
    }
    guard let info = waitForHealth(client, until: min(deadline, Date().addingTimeInterval(15))) else { throw failure }
    return info
}

func foreignPortError(_ config: Config) -> CLIError {
    CLIError("port \(config.clientHost):\(config.port) is in use by another program (not maclang)", code: .sessionUnavailable,
             fix: "stop the program on \(config.clientHost):\(config.port) (find it with `lsof -nP -iTCP:\(config.port) -sTCP:LISTEN`) or move maclang: `maclang service install --port <free port>`",
             field: "port", received: "\(config.clientHost):\(config.port)")
}

enum Forward {
    /// One round trip to the server, starting it if needed. `timeout` bounds the whole call: the
    /// health probe, bundle build, server start-up wait and the request itself.
    static func call(method: String, path: String, body: Data?, contentType: String = "application/json", timeout: Double) throws -> HTTPResponse {
        try call(method: method, path: path, body: body, contentType: contentType, timeout: timeout, onRead: nil)
    }

    /// A streamed chat completion: `onDelta` gets each piece of text while the server is still generating.
    /// An error event after the first piece is thrown like an error response.
    static func streamChat(body: Data, timeout: Double, onDelta: @escaping (String) -> Void) throws {
        var head = Data()
        var streaming: Bool?
        var decoder = SSEDecoder()
        var done = false
        var eventError: Error?
        let response = try call(method: "POST", path: "/v1/chat/completions", body: body, contentType: "application/json", timeout: timeout) { chunk in
            guard eventError == nil, !done else { return }
            var bytes = chunk
            if streaming == nil {
                head.append(chunk)
                guard let parsed = try? HTTPResponseParser.parse(head) else { return }
                streaming = parsed.status == 200 && (parsed.headers["content-type"] ?? "").hasPrefix("text/event-stream")
                bytes = parsed.body
            }
            guard streaming == true else { return }
            for data in decoder.feed(bytes) {
                do throws(LangError) {
                    switch try Wire.decodeStreamedEvent(data) {
                    case .chunk(let content): if let content { onDelta(content) }
                    case .done: done = true
                    case .error(let body):
                        let status = Wire.decodeError(body).code.flatMap { ErrorCode(rawValue: $0) }?.httpStatus ?? 500
                        eventError = CLIError(serverStatus: status, body: body)
                    }
                } catch {
                    eventError = CLIError(error)
                }
                if eventError != nil || done { return }
            }
        }
        if let eventError { throw eventError }
        guard (response.headers["content-type"] ?? "").hasPrefix("text/event-stream") else {
            throw CLIError(LangError(.internalError, "the server did not stream the completion", fix: Wire.malformedResponseFix))
        }
        guard done else {
            throw CLIError("the server closed the stream before it was complete", code: .sessionUnavailable,
                           fix: "retry; check `maclang service status` and the server log (\(currentPaths().serverLog.path))")
        }
    }

    private static func call(method: String, path: String, body: Data?, contentType: String, timeout: Double,
                             onRead: ((Data) -> Void)?) throws -> HTTPResponse {
        let deadline = Date().addingTimeInterval(timeout)
        let paths = currentPaths()
        let config = try loadConfig(paths)
        let client = ServerClient(host: config.clientHost, port: config.port)

        var info: HealthInfo
        switch client.probe(timeout: min(1, timeout)) {
        case .maclang(let i):
            info = i
        case .foreign:
            throw foreignPortError(config)
        case .unreachable:
            guard RuntimeEnv(env: environment).autostart else {
                throw CLIError("could not reach the maclang server at \(config.clientHost):\(config.port) and autostart is disabled",
                               code: .sessionUnavailable,
                               fix: "unset MACLANG_AUTOSTART (it is 0) or run `maclang service start`",
                               field: "MACLANG_AUTOSTART", received: environment["MACLANG_AUTOSTART"] ?? "")
            }
            info = try startServer(paths: paths, client: client, deadline: deadline)
        }
        if let warning = Version.mismatchWarning(server: info.version, cli: Version.current) {
            IO.warn(warning)
        }
        let result = client.request(method: method, path: path, body: body, contentType: contentType,
                                    timeout: deadline.timeIntervalSinceNow, onRead: onRead)
        switch result {
        case .success(let response):
            guard response.status == 200 else { throw CLIError(serverStatus: response.status, body: response.body) }
            return response
        case .failure(.timeout):
            throw CLIError("timed out waiting for the maclang server", code: .timeout,
                           fix: "retry; for long texts raise `--timeout` (now \(timeout) s); check `maclang service status`")
        case .failure:
            throw CLIError("lost the connection to the maclang server", code: .sessionUnavailable,
                           fix: "check `maclang service status` and the server log (\(paths.serverLog.path)), then retry")
        }
    }
}

func currentPaths() -> Paths {
    let userHome = FileManager.default.homeDirectoryForCurrentUser
    var paths = Paths(env: environment, userHome: userHome)
    // App mode / LaunchAgent runs get no environment: home and label come from the bundle itself.
    if let exe = Bundle.main.executablePath, let home = Paths.appModeHome(executablePath: exe),
       let label = Bundle.main.bundleIdentifier {
        paths = Paths(home: home, label: label, launchAgentsDir: paths.launchAgentsDir.path)
    }
    return paths
}

private func runLocal<T: Sendable>(
    timeout: Double,
    _ operation: @escaping @Sendable (any TranslationEngine) async throws -> T
) async throws -> T {
    let engine = EngineFactory.make(env: environment, timeoutSeconds: timeout)
    do {
        return try await withTimeout(seconds: timeout) { try await operation(engine) }
    } catch {
        throw CLIError(error)
    }
}

private func wantsHelp(_ args: ParsedArgs) -> Bool { args.flag("help") || args.flag("h") }

// MARK: - translate

enum TranslateCommand {
    static let help = """
    maclang translate [TEXT] --to LANG [--from LANG|auto] [--strategy high-fidelity|low-latency]
                      [--format text|json|yaml] [--timeout SEC] [--route auto|local|server]

    Translate TEXT (or stdin when TEXT is omitted) on-device. Default --from auto, --timeout 60,
    --format text. --format json prints exactly what the HTTP /translate endpoint returns.
    Without --strategy, maclang always requests high fidelity.
    Outside a GUI login session the request is forwarded to the login-session server (--route).
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        let format = try resolveFormat(args, default: .text, allowed: [.text, .json, .yaml])
        guard let to = try language(args, "to") else { throw CLIError("missing required option: --to", fix: "add the target language: `maclang translate \"Hello\" --to ko`", field: "--to") }
        let fromRaw = try optString(args, "from")
        let from: String? = (fromRaw == nil || fromRaw == "auto") ? nil : try language(args, "from")
        let strat = try strategy(args)
        let timeout = try optDouble(args, "timeout") ?? 60
        let route = try resolveRoute(args)
        let text = try readText(args)

        let result: TranslateResult
        if route == .local {
            let output = try await runLocal(timeout: timeout) { engine in
                try await engine.translate(text, from: from, to: to, strategy: strat)
            }
            result = TranslateResult(text: output.text, detected: output.detected)
        } else {
            var payload: [String: Any] = ["q": text, "source": from ?? "auto", "target": to]
            if let strat { payload["strategy"] = strat.rawValue }
            let body = try JSONSerialization.data(withJSONObject: payload)
            let response = try Forward.call(method: "POST", path: "/translate", body: body, timeout: timeout)
            do {
                guard let first = try Wire.decodeTranslateResponse(response.body).results.first else {
                    throw CLIError("malformed server response", code: .internalError)
                }
                result = first
            } catch let e as LangError { throw CLIError(e) }
        }
        switch format {
        case .text:
            IO.emitText(result.text + "\n")
        case .json, .yaml:
            IO.emitText(render(Wire.translateResponse([result], batch: false, alternatives: 0), as: format))
        }
        return 0
    }
}

// MARK: - detect

enum DetectCommand {
    static let help = """
    maclang detect [TEXT] [--format text|json|yaml]

    Detect the language of TEXT (or stdin) with NaturalLanguage. Always local, works in any session.
    text prints the top language code; json/yaml list up to 3 candidates with confidence 0-100.
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        let format = try resolveFormat(args, default: .text, allowed: [.text, .json, .yaml])
        let text = try readText(args)
        let found = NLDetector.detect(text, max: 3)
        guard let top = found.first else {
            throw CLIError("could not detect the language", code: .unableToDetect,
                           fix: "pass longer text, or skip detection and give the language yourself (`maclang translate … --from <code>`)", field: "TEXT")
        }
        switch format {
        case .text: IO.emitText(top.language + "\n")
        case .json, .yaml: IO.emitText(render(Wire.detect(found), as: format))
        }
        return 0
    }
}

// MARK: - languages

enum LanguagesCommand {
    static let help = """
    maclang languages [--from LANG] [--strategy S] [--format yaml|json] [--timeout SEC] [--route auto|local|server]

    List translation languages and the targets installed for each. --from limits the work to one
    source language (47 lookups on the local path). Without --from the local path takes about
    16 seconds; the server caches the catalog.
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        let format = try resolveFormat(args, default: .yaml, allowed: [.json, .yaml])
        let from = try language(args, "from")
        let strat = try strategy(args)
        let timeout = try optDouble(args, "timeout") ?? 60
        let route = try resolveRoute(args)
        var entries: [LanguageEntry]
        if route == .local {
            entries = try await runLocal(timeout: timeout) { engine in
                try await engine.languages(strategy: strat, from: from)
            }
        } else {
            let path = strat.map { "/languages?strategy=\($0.rawValue)" } ?? "/languages"
            let response = try Forward.call(method: "GET", path: path, body: nil, timeout: timeout)
            do { entries = try Wire.decodeLanguages(response.body) } catch { throw CLIError(error) }
            if let from {
                entries = entries.filter { $0.code == from }
                if entries.isEmpty { throw CLIError("unsupported source language: \(from)", code: .unsupportedLanguage, field: "--from", received: from) }
            }
        }
        IO.emitText(render(Wire.languages(entries), as: format))
        return 0
    }
}

// MARK: - speak

enum SpeakCommand {
    static let help = """
    maclang speak [TEXT] --out FILE|- [--voice V] [--language L] [--speed X] [--format wav|pcm]
                  [--timeout SEC] [--route auto|local|server]

    Speak TEXT (or stdin when TEXT is omitted) with an on-device voice and write the audio to FILE,
    or to stdout with `--out -`. --format wav (default) is 16-bit mono 24 kHz WAV; pcm is the same
    samples without a header. --voice takes an id or a name from `maclang voices` (default: the best
    voice for the text's language), --speed 0.25 to 4.0 (default 1.0, approximate; the
    synthesizer's rate saturates at 2.0, so 2.0 to 4.0 sound the same), --timeout defaults to 30. Text that produces no audio fails with no_audio (exit 65).
    Outside a GUI login session the request is forwarded to the login-session server (--route).
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }

        guard let out = try optString(args, "out") else {
            throw CLIError("missing required option: --out", fix: "write to a file with `--out speech.wav`, or to stdout with `--out -`", field: "--out")
        }
        let format = try speechFormat(args)
        let speed = try speechSpeed(args)
        let languageCode = try voiceLanguage(args)
        let voice = try optString(args, "voice")
        let timeout = try optDouble(args, "timeout") ?? 30
        let route = try resolveRoute(args)
        let text = try readText(args, examples: .speak)
        do { try SpeechInput.validate(text, field: "TEXT") } catch { throw CLIError(error) }
        let request = SpeechRequest(input: text, voice: voice, language: languageCode, speed: speed, format: format)

        let audio: Data
        if route == .local {
            let service = SpeechService(engine: EngineFactory.makeSpeech(env: environment))
            do { audio = try await withTimeout(seconds: timeout) { try await service.speak(request) } }
            catch { throw CLIError(error) }
        } else {
            var payload: [String: Any] = ["input": text, "speed": speed, "response_format": format.rawValue]
            if let voice { payload["voice"] = voice }
            if let languageCode { payload["language"] = languageCode }
            let body = try JSONSerialization.data(withJSONObject: payload)
            let response = try Forward.call(method: "POST", path: "/v1/audio/speech", body: body, timeout: timeout)
            guard SpeechResponseCheck.matches(contentType: response.headers["content-type"], format: format) else {
                throw CLIError("malformed server response", code: .internalError,
                               fix: "the server answered with an unexpected body; compare `maclang --version` with the server version (`maclang service status`) and restart it with `maclang service stop && maclang service start`")
            }
            audio = response.body
        }

        if out == "-" {
            IO.emitData(audio)
        } else {
            do { try audio.write(to: URL(fileURLWithPath: out), options: .atomic) }
            catch {
                throw CLIError("could not write \(out): \((error as NSError).localizedDescription)",
                               fix: "choose a writable path in an existing directory, e.g. `--out speech.wav`, or write to stdout with `--out -`",
                               field: "--out", received: out)
            }
        }
        return 0
    }

    private static func speechFormat(_ args: ParsedArgs) throws -> SpeechFormat {
        guard let raw = try optString(args, "format") else { return .wav }
        guard let format = SpeechFormat(rawValue: raw) else {
            throw CLIError("invalid --format: \(raw) (expected wav|pcm)", fix: "use `--format wav` (16-bit mono 24 kHz) or `--format pcm` (raw s16le 24 kHz); mp3/opus/aac/flac are not supported", field: "--format", received: raw)
        }
        return format
    }

    private static func speechSpeed(_ args: ParsedArgs) throws -> Double {
        if args.flag("speed") { throw CLIError("--speed requires a value", fix: "pass a number from 0.25 to 4.0, e.g. `--speed 1.2`", field: "--speed") }
        guard let raw = args.option("speed") else { return 1.0 }
        guard let value = Double(raw), value.isFinite, (0.25...4.0).contains(value) else {
            throw CLIError("invalid --speed: \(raw) (expected a number from 0.25 to 4.0)", fix: "use a number from 0.25 to 4.0, e.g. `--speed 1.2`, or omit it", field: "--speed", received: raw)
        }
        return value
    }
}

private func voiceLanguage(_ args: ParsedArgs) throws -> String? {
    guard let raw = try optString(args, "language") else { return nil }
    do { return try VoiceLanguage.normalize(raw, field: "--language") } catch { throw CLIError(error) }
}

// MARK: - voices

enum VoicesCommand {
    static let help = """
    maclang voices [--language L] [--format yaml|json]

    List the installed speech voices (id, name, language, quality), best first within each language.
    --language keeps the voices whose language starts with L (for example ko). Always local, works in any
    session. --format json prints exactly what the HTTP GET /voices endpoint returns.
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        let format = try resolveFormat(args, default: .yaml, allowed: [.json, .yaml])
        let languageCode = try voiceLanguage(args)
        let voices = VoiceInfo.filter(EngineFactory.makeSpeech(env: environment).voices(), language: languageCode)
        IO.emitText(render(Wire.voices(voices), as: format))
        return 0
    }
}

// MARK: - transcribe

enum TranscribeCommand {
    static let help = """
    maclang transcribe FILE [--language L] [--format text|json|verbose_json|srt|vtt] [--timeout SEC] [--route auto|local|server]
    maclang transcribe --list-languages [--format yaml|json]

    Transcribe an audio file (WAV, AIFF, CAF, M4A/AAC, MP3, FLAC; `-` reads the bytes from stdin) with
    the on-device speech recognizer and print the text. --language takes a code such as ko or en-US
    (optional when only one language is installed). Only installed languages work: maclang does not
    download speech models, and an uninstalled language fails with not_installed (exit 69).
    --format json prints exactly what the HTTP endpoint returns ({"text":"…"}); verbose_json adds the
    language, the duration and sentence segments with start and end seconds, srt and vtt print subtitles. --timeout defaults to 600:
    recognition of a long recording takes minutes.
    Outside a GUI login session the request is forwarded to the login-session server (--route).
    --list-languages prints the installed and supported recognition languages (always local).
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help", "list-languages"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        if args.flag("list-languages") {
            let format = try resolveFormat(args, default: .yaml, allowed: [.json, .yaml])
            let service = TranscriptionService(engine: EngineFactory.makeTranscription(env: environment))
            async let installedLocales = service.installedLocales()
            async let supportedLocales = service.supportedLocales()
            let (installed, supported) = await (installedLocales, supportedLocales)
            IO.emitText(render(Wire.transcriptionLanguages(installed: installed, supported: supported), as: format))
            return 0
        }

        let timeout = try optDouble(args, "timeout") ?? TranscriptionTimeout.defaultSeconds
        let format = try formatOption(args)
        let languageRaw = try optString(args, "language")
        guard args.positionals.count <= 1 else {
            throw CLIError("expected a single FILE argument, got \(args.positionals.count)",
                           fix: "transcribe one file at a time: `maclang transcribe speech.wav --language ko`", field: "FILE",
                           received: args.positionals.joined(separator: " "))
        }
        guard let file = args.firstPositional else {
            throw CLIError("missing the audio FILE", fix: "pass an audio file or `-` for stdin: `maclang transcribe speech.wav --language ko`", field: "FILE")
        }
        let route = try resolveRoute(args)

        var stdinBytes: Data?
        if file == "-" {
            let bytes = FileHandle.standardInput.readDataToEndOfFile()
            stdinBytes = bytes
            guard !bytes.isEmpty else {
                throw CLIError("stdin has no audio", fix: "pipe an audio file: `maclang transcribe - --language ko < speech.wav`", field: "FILE", received: "-")
            }
        } else {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue,
                  FileManager.default.isReadableFile(atPath: file) else {
                throw CLIError("cannot read the audio file", fix: "pass the path of a readable audio file, e.g. `maclang transcribe speech.wav --language ko`",
                               field: "FILE", received: file)
            }
        }

        let audio = stdinBytes
        let text: String
        // Timed formats render from the verbose output: built locally, or decoded from the server's verbose_json.
        var timed: TranscriptionOutput?
        if route == .local {
            let service = TranscriptionService(engine: EngineFactory.makeTranscription(env: environment))
            let url = URL(fileURLWithPath: file)
            let transcript: Transcript
            do {
                transcript = try await withTimeout(seconds: timeout) {
                    if let audio { return try await service.transcribe(audio: audio, language: languageRaw) }
                    return try await service.transcribe(fileURL: url, language: languageRaw)
                }
            } catch { throw CLIError(TranscriptionTimeout.rewrite(error, seconds: timeout, local: true)) }
            text = transcript.text
            if format.isTimed { timed = TranscriptionOutput(transcript) }
        } else {
            let body: Data
            if let audio { body = audio } else {
                guard let bytes = FileManager.default.contents(atPath: file) else {
                    throw CLIError("cannot read the audio file", fix: "pass the path of a readable audio file, e.g. `maclang transcribe speech.wav --language ko`",
                                   field: "FILE", received: file)
                }
                body = bytes
            }
            var query = format.isTimed ? "response_format=verbose_json" : "response_format=json"
            if let languageRaw {
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
                query += "&language=" + (languageRaw.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
            }
            let response = try Forward.call(method: "POST", path: "/v1/audio/transcriptions?\(query)", body: body,
                                            contentType: "application/octet-stream", timeout: timeout)
            do {
                if format.isTimed {
                    let out = try Wire.decodeVerboseTranscription(response.body)
                    timed = out
                    text = out.text
                } else {
                    text = try Wire.decodeTranscriptionResponse(response.body)
                }
            } catch { throw CLIError(error) }
        }

        switch format {
        case .json: IO.emitText(Wire.jsonBody(Wire.transcription(text: text)))
        case .text: IO.emitText(text + "\n")
        case .verboseJSON, .srt, .vtt: IO.emitText(timed.flatMap { format.render($0) } ?? "")
        }
        return 0
    }

    static let formatNames = "text|json|verbose_json|srt|vtt"

    /// `--format`: text (default), json, or a timed format (verbose_json, srt, vtt).
    private static func formatOption(_ args: ParsedArgs) throws -> TranscriptionFormat {
        guard let raw = args.option("format") else {
            if args.flag("format") { throw CLIError("--format requires a value", fix: "pass one of \(formatNames), e.g. `--format srt`", field: "--format") }
            return .text
        }
        guard let format = TranscriptionFormat(rawValue: raw) else {
            throw CLIError("invalid --format: \(raw) (expected \(formatNames))", fix: "use `--format \(formatNames)`", field: "--format", received: raw)
        }
        return format
    }
}

// MARK: - doctor

enum DoctorCommand {
    static let help = """
    maclang doctor [--format yaml|json]

    Report the session kind, engine, paths, bundle, LaunchAgent and server status. Outside a GUI
    login session the Translation framework is never called.
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        let format = try resolveFormat(args, default: .yaml, allowed: [.json, .yaml])

        let paths = currentPaths()
        let config = try loadConfig(paths)
        let engine = EngineKind(env: environment)
        let session = Launcher.sessionKind()
        let fm = FileManager.default

        let bundleExists = fm.fileExists(atPath: paths.appBundle.path)
        var bundleVersion: YAMLValue = .null
        if bundleExists,
           let data = try? Data(contentsOf: paths.appBundle.appendingPathComponent("Contents/Info.plist")),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let v = plist["CFBundleShortVersionString"] as? String {
            bundleVersion = .string(v)
        }

        let loaded = Launcher.launchctl(["print", "gui/\(getuid())/\(paths.label)"], timeout: 2)?.status == 0

        let health = ServerClient(host: config.clientHost, port: config.port).probe(timeout: 1)

        let os = ProcessInfo.processInfo.operatingSystemVersion
        var pairs: [(String, YAMLValue)] = [
            ("version", .string(Version.current)),
            ("macos", .string("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")),
            ("session", .string(session.name)),
            ("strategy_api", .bool(AppleTranslationEngine.strategyAPIAvailable)),
            ("engine", .string(engine == .mock ? "mock" : "apple-translation")),
            ("home", .string(paths.home.path)),
            ("label", .string(paths.label)),
            ("bundle", .dict([("path", .string(paths.appBundle.path)), ("exists", .bool(bundleExists)),
                              ("version", bundleVersion)])),
            ("agent", .dict([("plist", .string(paths.agentPlist.path)),
                             ("installed", .bool(fm.fileExists(atPath: paths.agentPlist.path))),
                             ("loaded", .bool(loaded))])),
            ("server", .dict([("host", .string(config.host)), ("port", .int(config.port)),
                              ("state", .string(health.name)), ("reachable", .bool(health.info != nil)),
                              ("version", health.info.map { .string($0.version) } ?? .null)])),
        ]
        if session == .gui, engine == .apple {
            let status = (try? await withTimeout(seconds: 5) { await AppleAvailability.englishToKoreanStatus() }) ?? "unknown"
            pairs.append(("translation", .dict([("en_to_ko", .string(status))])))
        }
        IO.emitText(render(.dict(pairs), as: format))
        return 0
    }
}

// MARK: - generate

enum GenerateCommand {
    static let help = """
    maclang generate [PROMPT] [--instructions TEXT] [--temperature T] [--max-tokens N] [--schema FILE]
                     [--stream] [--format text|json] [--timeout SEC] [--route auto|local|server]

    Generate text from PROMPT (or stdin when PROMPT is omitted) with the on-device language model.
    --instructions sets system-level directions, --temperature takes 0 to 2, --max-tokens 1 to 8192
    (the context holds prompt plus response). --schema answers with JSON that follows the JSON Schema
    in FILE (types object, string, integer, number, boolean, array; properties, required, items, string
    enum, local $ref). --stream prints the text piece by piece as the model produces it (text only, not
    with --format json; a --schema answer arrives in one piece). --format json prints an OpenAI chat completion,
    like the HTTP endpoint (token counts in usage are always 0). --timeout defaults to 120: the first
    call after a cold start loads the model and can take about 45 seconds.
    Outside a GUI login session the request is forwarded to the login-session server (--route).
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help", "stream"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        let format = try resolveFormat(args, default: .text, allowed: [.text, .json])
        let stream = args.flag("stream")
        if stream, format == .json {
            throw CLIError("--stream prints text and cannot be combined with --format json",
                           fix: "drop --stream to print the whole chat completion as JSON, or drop --format json to stream text",
                           field: "--stream")
        }
        let instructions = try optString(args, "instructions")
        let temperature = try temperatureOption(args)
        let maxTokens = try maxTokensOption(args)
        let schema = try schemaOption(args)
        let timeout = try optDouble(args, "timeout") ?? 120
        let route = try resolveRoute(args)
        let prompt = try readText(args, examples: .generate)

        var messages: [ChatMessage] = []
        if let instructions { messages.append(ChatMessage(role: .system, content: instructions)) }
        messages.append(ChatMessage(role: .user, content: prompt))
        let request = ChatRequest(messages: messages, temperature: temperature, maxTokens: maxTokens, stream: stream,
                                  format: schema.map { .jsonSchema($0.node) } ?? .text)
        if stream { return try await streamGenerate(request, schema: schema?.raw, route: route, timeout: timeout) }

        let content: String
        var serverBody: Data?
        if route == .local {
            let engine = EngineFactory.makeGeneration(env: environment)
            do { content = try await withTimeout(seconds: timeout) { try await engine.generate(request) } }
            catch { throw CLIError(error) }
        } else {
            let body = try JSONSerialization.data(withJSONObject: payload(request, schema: schema?.raw))
            let response = try Forward.call(method: "POST", path: "/v1/chat/completions", body: body, timeout: timeout)
            do { content = try Wire.decodeChatResponse(response.body) } catch { throw CLIError(error) }
            serverBody = response.body
        }

        switch format {
        case .json:
            if let serverBody {
                IO.emitData(serverBody)
            } else {
                let value = Wire.chatCompletion(content: content, id: Wire.newChatCompletionID(), created: Int(Date().timeIntervalSince1970))
                IO.emitText(Wire.jsonBody(value))
            }
        case .text, .yaml:
            IO.emitText(content + "\n")
        }
        return 0
    }

    /// `--stream`: every piece goes to stdout as soon as it arrives, then one newline. A failure after
    /// some output still ends the line before the error is reported.
    private static func streamGenerate(_ request: ChatRequest, schema: Any?, route: Route, timeout: Double) async throws -> Int32 {
        let printed = Printed()
        do {
            if route == .local {
                let engine = EngineFactory.makeGeneration(env: environment)
                do {
                    _ = try await withTimeout(seconds: timeout) {
                        try await engine.generate(request, onDelta: { piece in printed.emit(piece) })
                    }
                } catch { throw CLIError(error) }
            } else {
                let body = try JSONSerialization.data(withJSONObject: payload(request, schema: schema))
                try Forward.streamChat(body: body, timeout: timeout) { piece in printed.emit(piece) }
            }
        } catch {
            if printed.any { IO.emitText("\n") }
            throw error
        }
        IO.emitText("\n")
        return 0
    }

    /// The JSON body the server route sends; `schema` is the `--schema` file's JSON as read.
    private static func payload(_ request: ChatRequest, schema: Any?) -> [String: Any] {
        var payload: [String: Any] = ["messages": request.messages.map { ["role": $0.role.rawValue, "content": $0.content] }]
        if let temperature = request.temperature { payload["temperature"] = temperature }
        if let maxTokens = request.maxTokens { payload["max_tokens"] = maxTokens }
        if request.stream { payload["stream"] = true }
        if let schema { payload["response_format"] = ["type": "json_schema", "json_schema": ["name": "response", "schema": schema]] }
        return payload
    }

    /// `--schema FILE`: a JSON Schema from the supported subset, validated here so both routes fail the same
    /// way (the field names the schema path, as the server would) before anything is sent.
    private static func schemaOption(_ args: ParsedArgs) throws -> (raw: Any, node: JSONSchemaNode)? {
        if args.flag("schema") { throw CLIError("--schema requires a file", fix: "pass a JSON Schema file, e.g. `--schema answer.schema.json`", field: "--schema") }
        guard let path = args.option("schema") else { return nil }
        guard let bytes = FileManager.default.contents(atPath: path) else {
            throw CLIError("cannot read the schema file", fix: "pass the path of a readable JSON Schema file, e.g. `--schema answer.schema.json`",
                           field: "--schema", received: path)
        }
        guard let raw = try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed]) else {
            throw CLIError("the schema file is not JSON", fix: "put one JSON Schema object in the file, e.g. {\"type\":\"object\",\"properties\":{\"answer\":{\"type\":\"string\"}},\"required\":[\"answer\"]}",
                           field: "--schema", received: path)
        }
        do { return (raw, try JSONSchemaSubset.parse(raw, name: "response")) }
        catch { throw CLIError(error) }
    }

    /// Whether anything reached stdout yet (written from the engine's task).
    private final class Printed: Sendable {
        private let state = Mutex(false)
        var any: Bool { state.withLock { $0 } }
        func emit(_ piece: String) {
            state.withLock { $0 = true }
            IO.emitText(piece)
        }
    }

    private static func temperatureOption(_ args: ParsedArgs) throws -> Double? {
        if args.flag("temperature") { throw CLIError("--temperature requires a value", fix: "pass a number from 0 to 2, e.g. `--temperature 0.7`", field: "--temperature") }
        guard let raw = args.option("temperature") else { return nil }
        guard let value = Double(raw), value.isFinite, (0...2).contains(value) else {
            throw CLIError("invalid --temperature: \(raw) (expected a number from 0 to 2)", fix: "use a number from 0 to 2, e.g. `--temperature 0.7`, or omit it", field: "--temperature", received: raw)
        }
        return value
    }

    private static func maxTokensOption(_ args: ParsedArgs) throws -> Int? {
        if args.flag("max-tokens") { throw CLIError("--max-tokens requires a value", fix: "pass an integer from 1 to \(Wire.maxChatTokens), e.g. `--max-tokens 256`", field: "--max-tokens") }
        guard let raw = args.option("max-tokens") else { return nil }
        guard let value = Int(raw), (1...Wire.maxChatTokens).contains(value) else {
            throw CLIError("invalid --max-tokens: \(raw) (expected an integer from 1 to \(Wire.maxChatTokens))",
                           fix: "use an integer from 1 to \(Wire.maxChatTokens) (the context holds the prompt plus the response), e.g. `--max-tokens 256`, or omit it", field: "--max-tokens", received: raw)
        }
        return value
    }
}

// MARK: - serve

enum ServeCommand {
    static let help = """
    maclang serve [--host H] [--port N] [--max-body-kib K] [--max-audio-mib M] [--engine-timeout SEC]
                  [--generate-timeout SEC] [--transcribe-timeout SEC]

    Run the HTTP server: LibreTranslate-compatible translation (POST /translate, POST /detect,
    GET /languages), OpenAI-compatible speech (POST /v1/audio/speech, GET /voices), transcription
    (POST /v1/audio/transcriptions) and chat completions (POST /v1/chat/completions, GET /v1/models),
    and GET /health.
    Host and port default to <home>/config.json (127.0.0.1:9091). --max-body-kib
    defaults to 1024 (all paths but transcription), --max-audio-mib to 25 (transcription uploads),
    --engine-timeout to 30, --generate-timeout to 120 (the first generation after a cold start
    loads the model and can take about 45 seconds) and --transcribe-timeout to 600 (long recordings). The real engine needs a GUI login session; the
    command refuses to start (exit 75) without one.
    """

    static func run(_ rest: [String]) async throws -> Int32 {
        let args = ArgParser.parse(rest, booleanFlags: ["help"])
        if wantsHelp(args) { IO.emitText(help + "\n"); return 0 }
        let hostFlag = try optString(args, "host")
        let portFlag = try optInt(args, "port")
        let maxBodyKiB = try optInt(args, "max-body-kib") ?? 1024
        let maxAudioMiB = try optInt(args, "max-audio-mib") ?? 25
        let engineTimeout = try optDouble(args, "engine-timeout") ?? 30
        let generateTimeout = try optDouble(args, "generate-timeout") ?? 120
        // Test-only knob: the production idle timeout is 30 s.
        let idleTimeoutMs = environment["MACLANG_IDLE_TIMEOUT_MS"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil } ?? 30_000
        let transcribeTimeout = try optDouble(args, "transcribe-timeout") ?? TranscriptionTimeout.defaultSeconds
        if let p = portFlag, !(1...65535).contains(p) { throw CLIError("invalid --port: \(p) (expected 1-65535)", fix: "use a port from 1 to 65535, e.g. `--port 9091`", field: "--port", received: "\(p)") }
        guard maxBodyKiB > 0 else { throw CLIError("invalid --max-body-kib: \(maxBodyKiB) (expected a positive integer)", fix: "use a positive number of KiB, e.g. `--max-body-kib 1024`", field: "--max-body-kib", received: "\(maxBodyKiB)") }

        guard (1...100_000).contains(maxAudioMiB) else { throw CLIError("invalid --max-audio-mib: \(maxAudioMiB) (expected 1 to 100000)", fix: "use a number of MiB from 1 to 100000, e.g. `--max-audio-mib 25`", field: "--max-audio-mib", received: "\(maxAudioMiB)") }

        let engineKind = EngineKind(env: environment)
        let session = Launcher.sessionKind()
        if engineKind == .apple, session != .gui {
            throw CLIError("the apple engine needs a GUI login session (current session: \(session.name)); nothing was bound",
                           code: .sessionUnavailable,
                           fix: "from SSH use `maclang service install` (a LaunchAgent in your desktop session) or just `maclang translate …` (it forwards to the login-session server)",
                           field: "session", received: session.name)
        }

        let paths = currentPaths()
        let config = try loadConfig(paths)

        let settings = ServerSettings(
            host: hostFlag ?? config.host, port: portFlag ?? config.port,
            maxBodyBytes: maxBodyKiB * 1024, maxAudioBytes: maxAudioMiB * 1024 * 1024, engineTimeout: engineTimeout, idleTimeoutMs: idleTimeoutMs, generateTimeout: generateTimeout, transcribeTimeout: transcribeTimeout,
            engineName: engineKind == .mock ? "mock" : "apple-translation",
            session: session.name, label: paths.label,
            supervised: environment["XPC_SERVICE_NAME"] == paths.label)
        let engine = EngineFactory.make(env: environment, timeoutSeconds: engineTimeout)
        let speech = SpeechService(engine: EngineFactory.makeSpeech(env: environment))
        let transcription = TranscriptionService(engine: EngineFactory.makeTranscription(env: environment))
        // An upload is unlinked as soon as it is decoded, but a crash or kill in between can leave one behind.
        TranscriptionService.removeStaleUploads()
        let generation = EngineFactory.makeGeneration(env: environment)
        return await HTTPServer.run(settings: settings, engine: engine, speech: speech, transcription: transcription, generation: generation)
    }
}
