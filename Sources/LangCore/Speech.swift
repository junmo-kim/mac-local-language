import Foundation

// Speech synthesis vocabulary shared by the CLI, the HTTP server and the engine: request shape,
// voice description and selection, rate mapping and audio containers. Pure logic (Foundation only).

public enum VoiceQuality: Int, Sendable, Comparable {
    case `default` = 1
    case enhanced = 2
    case premium = 3

    /// `AVSpeechSynthesisVoiceQuality` raw values (1, 2, 3); anything else counts as default.
    public init(rawQuality: Int) {
        self = VoiceQuality(rawValue: rawQuality) ?? .default
    }

    public var name: String {
        switch self {
        case .default: return "default"
        case .enhanced: return "enhanced"
        case .premium: return "premium"
        }
    }

    public static func < (lhs: VoiceQuality, rhs: VoiceQuality) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct VoiceInfo: Sendable, Equatable {
    public let id: String
    public let name: String
    /// BCP-47 identifier as the system reports it, for example `ko-KR`.
    public let language: String
    public let quality: VoiceQuality

    public init(id: String, name: String, language: String, quality: VoiceQuality) {
        self.id = id
        self.name = name
        self.language = language
        self.quality = quality
    }

    /// Voices whose primary language subtag is `language`'s (all voices when `language` is nil).
    public static func filter(_ voices: [VoiceInfo], language: String?) -> [VoiceInfo] {
        guard let language else { return voices }
        let wanted = VoiceLanguage.primary(language)
        return voices.filter { VoiceLanguage.primary($0.language) == wanted }
    }

    /// Best voice first: higher quality, then ascending id.
    static func isPreferred(_ a: VoiceInfo, over b: VoiceInfo) -> Bool {
        a.quality != b.quality ? a.quality > b.quality : a.id < b.id
    }
}

public enum SpeechFormat: String, Sendable, Equatable {
    case wav
    case pcm

    public var contentType: String {
        switch self {
        case .wav: return "audio/wav"
        case .pcm: return "audio/pcm"
        }
    }
}

public struct SpeechRequest: Sendable, Equatable {
    public var input: String
    public var voice: String?
    /// Canonical language code, nil when not given.
    public var language: String?
    public var speed: Double
    public var format: SpeechFormat

    public init(input: String, voice: String? = nil, language: String? = nil, speed: Double = 1.0, format: SpeechFormat = .wav) {
        self.input = input
        self.voice = voice
        self.language = language
        self.speed = speed
        self.format = format
    }
}

public enum SpeechInput {
    /// The text rules every route shares (`POST /v1/audio/speech` and the CLI, local or forwarded):
    /// not blank, at most `Wire.maxSpeechCharacters` characters. `field` names the caller's input
    /// (`input` in the API, `TEXT` on the command line).
    public static func validate(_ input: String, field: String) throws(LangError) {
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LangError(.invalidRequest, "\(field) must not be empty", fix: "send non-blank text in \(field)", field: field)
        }
        guard input.count <= Wire.maxSpeechCharacters else {
            throw LangError(.invalidRequest, "\(field) has more than \(Wire.maxSpeechCharacters) characters",
                            fix: "send at most \(Wire.maxSpeechCharacters) characters per request and split longer text into several requests",
                            field: field, received: "\(input.count) characters")
        }
    }
}

public enum VoiceLanguage {
    /// Script and region subtags only: `xx-INVALID` is not a language filter.
    private static let syntax = try! NSRegularExpression(pattern: "^[A-Za-z]{2,3}([-_]([A-Za-z]{4}|[A-Za-z]{2}|[0-9]{3}))*$")

    /// Lowercased primary language subtag (`ko-KR` -> `ko`).
    public static func primary(_ identifier: String) -> String {
        let head = identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? identifier
        return head.lowercased()
    }

    /// Validate and canonicalize a `language` input of the speech API and the `voices` command.
    public static func normalize(_ input: String, field: String) throws(LangError) -> String {
        let range = NSRange(input.startIndex..., in: input)
        guard syntax.firstMatch(in: input, range: range) != nil else {
            throw LangError(.invalidRequest, "invalid language code: \(input)",
                            fix: "use a language code such as ko, en, ja, en-US or zh-TW; list the installed voices with `maclang voices` (HTTP: GET /voices)",
                            field: field, received: input)
        }
        do { return try LanguageCode.normalize(input, field: field) }
        catch { throw LangError(.invalidRequest, "invalid language code: \(input)", fix: error.fix, field: field, received: input) }
    }
}

public enum SpeechRate {
    /// `AVSpeechUtteranceDefaultSpeechRate` is 0.5; the actual tempo is not linear in the rate.
    public static func fromSpeed(_ speed: Double) -> Float {
        Float(min(1.0, max(0.0, 0.5 * speed)))
    }
}

public enum VoiceResolver {
    static let presets: Set<String> = ["alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse", "marin", "cedar"]

    private static func best(_ voices: [VoiceInfo]) -> VoiceInfo? {
        voices.min { VoiceInfo.isPreferred($0, over: $1) }
    }

    /// Name without the trailing parenthesised qualifier: `Yuna (Premium)` -> `yuna`.
    private static func baseName(_ name: String) -> String {
        let head = name.range(of: " (").map { String(name[..<$0.lowerBound]) } ?? name
        return head.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Choose the voice for a request.
    /// - Parameters:
    ///   - voice: requested voice (id, name, OpenAI preset, empty or nil for automatic).
    ///   - language: explicitly requested language.
    ///   - detected: language detected from the text.
    ///   - systemLanguage: the system's preferred language, used when nothing else is known.
    public static func resolve(voice: String?, language: String?, detected: String?, systemLanguage: String,
                               voices: [VoiceInfo]) throws(LangError) -> VoiceInfo {
        let preferred = VoiceLanguage.primary(language ?? detected ?? systemLanguage)
        let requested = voice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if requested.isEmpty || presets.contains(requested.lowercased()) {
            if let match = best(voices.filter { VoiceLanguage.primary($0.language) == preferred }) { return match }
            if language != nil {
                throw LangError(.unsupportedLanguage, "no installed voice speaks \(preferred)",
                                fix: "install one in System Settings > Accessibility > Spoken Content > System Voice > Manage Voices, or pass `voice` explicitly",
                                field: "language", received: preferred)
            }
            // A detected language is only a hint: NaturalLanguage reads short text unreliably ("hi" is
            // Catalan), so a miss falls back to the system language and then to the best voice overall.
            if detected != nil, let system = best(voices.filter { VoiceLanguage.primary($0.language) == VoiceLanguage.primary(systemLanguage) }) { return system }
            if let any = best(voices) { return any }
            throw LangError(.unsupportedVoice, "no voices are installed", field: "voice", received: requested)
        }

        if let exact = voices.first(where: { $0.id == requested }) { return exact }

        let wanted = baseName(requested)
        let named = voices.filter { baseName($0.name) == wanted }
        if !named.isEmpty {
            let inLanguage = named.filter { VoiceLanguage.primary($0.language) == preferred }
            if let match = best(inLanguage.isEmpty ? named : inLanguage) { return match }
        }
        throw LangError(.unsupportedVoice, "unknown voice: \(requested)", field: "voice", received: requested)
    }
}

public enum AudioContainer {
    /// Sample rate of every response the server and CLI produce.
    public static let sampleRate = 24_000

    /// RIFF/WAVE, PCM 16-bit little-endian, mono, 24000 Hz (44-byte header).
    public static func wav(samples: [Int16]) -> Data {
        let dataBytes = samples.count * 2
        var out = Data(capacity: 44 + dataBytes)
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { out.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { out.append(contentsOf: $0) } }
        out.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        out.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        out.append(pcm(samples: samples))
        return out
    }

    /// Raw signed 16-bit little-endian samples.
    public static func pcm(samples: [Int16]) -> Data {
        var out = Data(capacity: samples.count * 2)
        for s in samples { withUnsafeBytes(of: s.littleEndian) { out.append(contentsOf: $0) } }
        return out
    }
}

public enum SpeechResponseCheck {
    /// True when `contentType` names the media type of `format` (case and parameters ignored).
    public static func matches(contentType: String?, format: SpeechFormat) -> Bool {
        guard let contentType else { return false }
        let media = contentType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return media.trimmingCharacters(in: .whitespaces).lowercased() == format.contentType
    }
}
