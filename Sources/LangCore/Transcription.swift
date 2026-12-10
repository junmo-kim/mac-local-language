import Foundation

// Speech recognition vocabulary shared by the CLI, the HTTP server and the engine: response formats,
// locale resolution and the OpenAI-compatible request shape. Pure logic (Foundation only).

public enum TranscriptionFormat: String, Sendable, Equatable {
    case json
    case text
    /// OpenAI `verbose_json`: language, duration, text and timed segments.
    case verboseJSON = "verbose_json"
    /// SubRip subtitles.
    case srt
    /// WebVTT subtitles.
    case vtt

    public var contentType: String {
        switch self {
        case .json, .verboseJSON: return "application/json; charset=utf-8"
        case .text, .srt: return "text/plain; charset=utf-8"
        case .vtt: return "text/vtt; charset=utf-8"
        }
    }

    /// Whether the format needs segment times (the CLI's server route then asks for verbose_json).
    public var isTimed: Bool { self == .verboseJSON || self == .srt || self == .vtt }

    /// The body for a timed format; nil for json and text.
    public func render(_ out: TranscriptionOutput) -> String? {
        switch self {
        case .json, .text: return nil
        case .verboseJSON: return Wire.jsonBody(Wire.verboseTranscription(out))
        case .srt: return Subtitles.srt(out.segments)
        case .vtt: return Subtitles.vtt(out.segments)
        }
    }

    /// `response_format` value: nil or empty means json.
    public static func decode(_ raw: String?, field: String = "response_format") throws(LangError) -> TranscriptionFormat {
        guard let raw, !raw.isEmpty else { return .json }
        guard let format = TranscriptionFormat(rawValue: raw) else {
            throw LangError(.invalidRequest, "unsupported response_format: \(raw)",
                            fix: "use \"response_format\": json (default), text, verbose_json, srt or vtt",
                            field: field, received: raw)
        }
        return format
    }
}

public struct TranscriptionRequest: Sendable, Equatable {
    public var audio: Data
    /// As the client sent it (`ko`, `en-US`); resolved against the installed locales later.
    public var language: String?
    public var format: TranscriptionFormat

    public init(audio: Data, language: String? = nil, format: TranscriptionFormat = .json) {
        self.audio = audio
        self.language = language
        self.format = format
    }
}

/// Recognition runs minutes on long recordings, so it has its own, longer limit than translation.
public enum TranscriptionTimeout {
    public static let defaultSeconds: Double = 600

    /// A `timeout` error that points at the transcription limits (`local`: the CLI's own `--timeout`).
    /// Any other error is returned unchanged.
    public static func rewrite(_ error: LangError, seconds: Double, local: Bool) -> LangError {
        guard error.code == .timeout else { return error }
        let shown = seconds == seconds.rounded() ? "\(Int(seconds))" : "\(seconds)"
        let fix = local
            ? "the recording took longer than \(shown) s: raise `--timeout` (now \(shown) s) or split the recording into shorter parts"
            : "the recording took longer than \(shown) s: raise `serve --transcribe-timeout` (now \(shown) s; the CLI's own wait is `transcribe --timeout`) or split the recording into shorter parts; check `maclang service status`"
        return LangError(.timeout, error.message, fix: fix, field: error.field, received: error.received)
    }
}

public enum TranscriptionLocale {
    static let listCommand = "maclang transcribe --list-languages"

    private static func primary(_ identifier: String) -> String { VoiceLanguage.primary(identifier) }

    private static func region(_ identifier: String) -> String? {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).dropFirst()
            .map(String.init).first { ($0.count == 2 && $0.allSatisfy(\.isLetter)) || ($0.count == 3 && $0.allSatisfy(\.isNumber)) }?
            .uppercased()
    }

    /// Choose among locales that already share a language: a region the caller asked for, then the
    /// system's region, then the smallest identifier.
    private static func pick(_ candidates: [String], requestedRegion: String?, systemLanguage: String) -> String {
        let systemRegion = region(systemLanguage)
        func rank(_ id: String) -> Int {
            let r = region(id)
            if let requestedRegion, r == requestedRegion { return 0 }
            if let systemRegion, r == systemRegion { return 1 }
            return 2
        }
        return candidates.sorted { (rank($0), $0) < (rank($1), $1) }[0]
    }

    /// The installed locale that serves `requested` (or the only sensible one when it is nil).
    /// - Parameters:
    ///   - requested: the client's `language`, any BCP-47-like tag.
    ///   - installed: locales whose speech model is on the Mac.
    ///   - supported: locales the framework could use after a model install.
    ///   - systemLanguage: the system's preferred language, to break ties.
    public static func resolve(requested: String?, installed: [String], supported: [String],
                               systemLanguage: String) throws(LangError) -> String {
        let installedList = installed.sorted().joined(separator: ", ")
        if let requested, !requested.isEmpty {
            let normalized: String
            do { normalized = try LanguageCode.normalize(requested, field: "language") }
            catch {
                // Translation's wording points at `maclang languages`; here the pointer is the recognizer's list.
                throw LangError(.invalidRequest, "invalid language code: \(requested)",
                                fix: "use a language code such as ko, en or en-US; list the recognition languages with `\(listCommand)`",
                                field: "language", received: requested)
            }
            let wanted = primary(normalized)
            let matches = installed.filter { primary($0) == wanted }
            if !matches.isEmpty {
                return pick(matches, requestedRegion: region(requested), systemLanguage: systemLanguage)
            }
            if supported.contains(where: { primary($0) == wanted }) {
                throw LangError(.notInstalled, "the speech recognition model for \(requested) is not installed",
                                fix: "pick an installed language: \(installedList.isEmpty ? "(none)" : installedList) (see `\(listCommand)`); maclang does not download speech models",
                                field: "language", received: requested)
            }
            throw LangError(.unsupportedLanguage, "speech recognition does not support \(requested)",
                            fix: "check the supported languages with `\(listCommand)` and pass one of them as ISO 639-1 (e.g. \"ko\")",
                            field: "language", received: requested)
        }
        guard !installed.isEmpty else {
            throw LangError(.notInstalled, "no speech recognition language is installed",
                            fix: "no speech model is installed on this Mac (see `\(listCommand)`); maclang does not download speech models",
                            field: "language")
        }
        if installed.count == 1 { return installed[0] }
        let system = installed.filter { primary($0) == primary(systemLanguage) }
        if !system.isEmpty { return pick(system, requestedRegion: nil, systemLanguage: systemLanguage) }
        throw LangError(.invalidRequest, "cannot choose among \(installed.count) installed languages",
                        fix: "pass \"language\" (ISO 639-1, e.g. \"ko\"); installed: \(installedList)",
                        field: "language")
    }
}

extension Wire {
    /// `{"text":"…"}` — the OpenAI json response, also the CLI's `--format json`.
    public static func transcription(text: String) -> YAMLValue {
        .dict([("text", .string(text))])
    }

    /// `{"installed":[…],"supported":[…]}`, both sorted.
    public static func transcriptionLanguages(installed: [String], supported: [String]) -> YAMLValue {
        .dict([("installed", .array(installed.sorted().map { .string($0) })),
               ("supported", .array(supported.sorted().map { .string($0) }))])
    }

    /// The `text` of a server's json transcription response.
    public static func decodeTranscriptionResponse(_ data: Data) throws(LangError) -> String {
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let text = dict["text"] as? String else {
            throw LangError(.internalError, "malformed server response", fix: "the server answered with an unexpected body; compare `maclang --version` with the server version (`maclang service status`) and restart it with `maclang service stop && maclang service start`")
        }
        return text
    }

    static let transcriptionContentTypeFix = "send multipart/form-data with a \"file\" part (curl -F file=@speech.wav -F model=whisper-1 …) or the raw audio bytes with Content-Type: audio/wav"

    /// OpenAI `/v1/audio/transcriptions` request: multipart (`file`, `language`, `response_format`; `model`,
    /// `prompt`, `temperature` and `timestamp_granularities[]` are accepted and ignored) or raw audio
    /// (`audio/*` or `application/octet-stream`, options in the query string).
    public static func decodeTranscription(body: Data, contentType: String?, query: String?) throws(LangError) -> TranscriptionRequest {
        let media = contentType?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if media == "multipart/form-data" {
            let parts = try MultipartParser.parse(body: body, contentType: contentType ?? "")
            guard let file = parts.first(where: { $0.name == "file" }) else {
                throw LangError(.invalidRequest, "missing required part: file",
                                fix: "add the audio as a \"file\" part: `\(MultipartParser.curlExample)`", field: "file")
            }
            func text(_ name: String) -> String? {
                parts.first { $0.name == name }.map { String(decoding: $0.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            return TranscriptionRequest(audio: file.data, language: text("language").flatMap { $0.isEmpty ? nil : $0 },
                                        format: try TranscriptionFormat.decode(text("response_format")))
        }
        if media.hasPrefix("audio/") || media == "application/octet-stream" {
            let params = parseForm(query ?? "")
            let language = (params["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return TranscriptionRequest(audio: body, language: language,
                                        format: try TranscriptionFormat.decode(params["response_format"] as? String))
        }
        throw LangError(.invalidRequest, "unsupported Content-Type for transcription",
                        fix: transcriptionContentTypeFix, field: "Content-Type", received: contentType ?? "")
    }
}
