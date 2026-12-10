import Testing
import Foundation
@testable import LangCore

private func json(_ s: String) -> Data { Data(s.utf8) }

private func decode(_ s: String, contentType: String? = "application/json") throws -> SpeechRequest {
    try Wire.decodeSpeech(body: json(s), contentType: contentType)
}

/// Run `body` and return the `LangError` it throws (fails the test when nothing is thrown).
private func failure(_ body: () throws -> Void) -> LangError? {
    do { try body() } catch let e as LangError { return e } catch { return nil }
    Issue.record("expected a LangError")
    return nil
}

@Suite("U-SPK speech requests, voices and audio containers")
struct SpeechTests {
    // MARK: U-SPK-1 decodeSpeech

    @Test("U-SPK-1 xiaozhi-shaped JSON decodes with defaults")
    func xiaozhi() throws {
        let r = try decode(#"{"model":"yuna","input":"안녕하세요","voice":"yuna","response_format":"wav","speed":1.0}"#)
        #expect(r.input == "안녕하세요")
        #expect(r.voice == "yuna")
        #expect(r.format == .wav)
        #expect(r.speed == 1.0)
        #expect(r.language == nil)
    }

    @Test("U-SPK-1 only input is required; model and instructions are ignored")
    func minimal() throws {
        let r = try decode(#"{"input":"hi","model":"anything","instructions":"whisper"}"#)
        #expect(r.voice == nil)
        #expect(r.format == .wav)
        #expect(r.speed == 1.0)
    }

    @Test("U-SPK-1 form body, pcm and numeric speed from a string")
    func form() throws {
        let r = try decode("input=hello+w%C3%B6rld&voice=Mocka&response_format=pcm&speed=1.5&language=ko-KR",
                           contentType: "application/x-www-form-urlencoded")
        #expect(r.input == "hello wörld")
        #expect(r.voice == "Mocka")
        #expect(r.format == .pcm)
        #expect(r.speed == 1.5)
        #expect(r.language == "ko")
    }

    @Test("U-SPK-1 input missing, blank or over 4096 characters")
    func inputErrors() {
        let missing = failure { _ = try decode(#"{"voice":"x"}"#) }
        #expect(missing?.code == .invalidRequest)
        #expect(missing?.field == "input")
        let blank = failure { _ = try decode(#"{"input":" \n\t "}"#) }
        #expect(blank?.code == .invalidRequest)
        #expect(blank?.field == "input")
        let notString = failure { _ = try decode(#"{"input":["a"]}"#) }
        #expect(notString?.field == "input")

        let ok = String(repeating: "가", count: 4096)
        #expect((try? decode(#"{"input":"\#(ok)"}"#))?.input.count == 4096)
        let tooLong = failure { _ = try decode(#"{"input":"\#(ok)가"}"#) }
        #expect(tooLong?.code == .invalidRequest)
        #expect(tooLong?.field == "input")
        #expect(tooLong?.fix.contains("4096") == true)
    }

    @Test("U-SPK-1 the shared input check serves the decoder and the CLI with the caller's field name")
    func sharedInputCheck() throws {
        try SpeechInput.validate("hello", field: "TEXT")
        try SpeechInput.validate(String(repeating: "가", count: 4096), field: "TEXT")
        let long = failure { try SpeechInput.validate(String(repeating: "a", count: 4097), field: "TEXT") }
        #expect(long?.code == .invalidRequest)
        #expect(long?.field == "TEXT")
        #expect(long?.received == "4097 characters")
        #expect(long?.fix.contains("4096") == true)
        let blank = failure { try SpeechInput.validate(" \n", field: "TEXT") }
        #expect(blank?.code == .invalidRequest)
        #expect(blank?.field == "TEXT")
        // the decoder reports exactly what the shared check reports, under its own field
        let viaDecoder = failure { _ = try decode(#"{"input":"\#(String(repeating: "a", count: 4097))"}"#) }
        let direct = failure { try SpeechInput.validate(String(repeating: "a", count: 4097), field: "input") }
        #expect(viaDecoder == direct)
    }

    @Test("U-SPK-1 unsupported response_format echoes the value with the exact fix")
    func formatErrors() {
        for fmt in ["mp3", "opus", "aac", "flac"] {
            let e = failure { _ = try decode(#"{"input":"hi","response_format":"\#(fmt)"}"#) }
            #expect(e?.code == .invalidRequest)
            #expect(e?.field == "response_format")
            #expect(e?.received == fmt)
            #expect(e?.fix == #"use "response_format":"wav" (16-bit mono 24 kHz) or "pcm" (raw s16le 24 kHz); mp3/opus/aac/flac are not supported"#)
        }
    }

    @Test("U-SPK-1 speed outside 0.25...4.0 or not a number")
    func speedErrors() throws {
        for bad in ["0.2", "4.1", "\"fast\"", "true", "-1"] {
            let e = failure { _ = try decode(#"{"input":"hi","speed":\#(bad)}"#) }
            #expect(e?.code == .invalidRequest, "speed \(bad)")
            #expect(e?.field == "speed", "speed \(bad)")
        }
        #expect(try decode(#"{"input":"hi","speed":0.25}"#).speed == 0.25)
        #expect(try decode(#"{"input":"hi","speed":4}"#).speed == 4.0)
        #expect(try decode(#"{"input":"hi","speed":"2"}"#).speed == 2.0)
        let nan = failure { _ = try decode("input=hi&speed=nan", contentType: "application/x-www-form-urlencoded") }
        #expect(nan?.field == "speed")
    }

    @Test("U-SPK-1 stream_format accepts audio only")
    func streamFormat() throws {
        _ = try decode(#"{"input":"hi","stream_format":"audio"}"#)
        let e = failure { _ = try decode(#"{"input":"hi","stream_format":"sse"}"#) }
        #expect(e?.code == .invalidRequest)
        #expect(e?.field == "stream_format")
        #expect(e?.received == "sse")
        #expect(e?.fix == "omit stream_format; maclang returns the whole file")
    }

    @Test("U-SPK-1 language is normalized; invalid codes are invalid_request")
    func language() throws {
        #expect(try decode(#"{"input":"hi","language":"en-US"}"#).language == "en")
        #expect(try decode(#"{"input":"hi","language":"zh-Hant"}"#).language == "zh-TW")
        let e = failure { _ = try decode(#"{"input":"hi","language":"xx-INVALID"}"#) }
        #expect(e?.code == .invalidRequest)
        #expect(e?.field == "language")
        #expect(e?.received == "xx-INVALID")
    }

    @Test("U-SPK-1 a body that is not an object is rejected")
    func badBody() {
        let e = failure { _ = try decode("not json") }
        #expect(e?.code == .invalidRequest)
    }

    // MARK: U-SPK-2 VoiceQuality

    @Test("U-SPK-2 quality raw values map 1,2,3 and unknown values to default")
    func quality() {
        #expect(VoiceQuality(rawQuality: 1) == .default)
        #expect(VoiceQuality(rawQuality: 2) == .enhanced)
        #expect(VoiceQuality(rawQuality: 3) == .premium)
        #expect(VoiceQuality(rawQuality: 0) == .default)
        #expect(VoiceQuality(rawQuality: 9) == .default)
        #expect(VoiceQuality.premium > .enhanced)
        #expect(VoiceQuality.enhanced > .default)
        #expect(VoiceQuality.premium.name == "premium")
        #expect(VoiceQuality.enhanced.name == "enhanced")
        #expect(VoiceQuality.default.name == "default")
    }

    // MARK: U-SPK-3 VoiceResolver

    private static let yunaPremium = VoiceInfo(id: "com.apple.voice.premium.ko-KR.Yuna", name: "Yuna (Premium)", language: "ko-KR", quality: .premium)
    private static let yuna = VoiceInfo(id: "com.apple.voice.compact.ko-KR.Yuna", name: "Yuna", language: "ko-KR", quality: .default)
    private static let sora = VoiceInfo(id: "com.apple.voice.compact.ko-KR.Sora", name: "Sora", language: "ko-KR", quality: .default)
    private static let samantha = VoiceInfo(id: "com.apple.voice.compact.en-US.Samantha", name: "Samantha", language: "en-US", quality: .enhanced)
    private static let eddyEn = VoiceInfo(id: "com.apple.eloquence.en-US.Eddy", name: "Eddy (English (US))", language: "en-US", quality: .default)
    private static let eddyFr = VoiceInfo(id: "com.apple.eloquence.fr-FR.Eddy", name: "Eddy (French (France))", language: "fr-FR", quality: .enhanced)
    private static let all = [samantha, yuna, yunaPremium, sora, eddyFr, eddyEn]

    private func resolve(_ voice: String?, language: String? = nil, detected: String? = nil, system: String = "en",
                         voices: [VoiceInfo] = SpeechTests.all) throws -> VoiceInfo {
        try VoiceResolver.resolve(voice: voice, language: language, detected: detected, systemLanguage: system, voices: voices)
    }

    @Test("U-SPK-3 absent, empty and OpenAI preset voices pick the best voice of the language")
    func automatic() throws {
        #expect(try resolve(nil, detected: "ko") == Self.yunaPremium)
        #expect(try resolve("", detected: "ko") == Self.yunaPremium)
        for preset in ["alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse", "marin", "cedar", "Alloy", "NOVA"] {
            #expect(try resolve(preset, detected: "ko") == Self.yunaPremium, "\(preset)")
        }
        // an explicit language beats the detected one
        #expect(try resolve(nil, language: "en", detected: "ko") == Self.samantha)
        // no language information at all: the system language
        #expect(try resolve(nil, detected: nil, system: "ko") == Self.yunaPremium)
        #expect(try resolve(nil, detected: nil, system: "en") == Self.samantha)
    }

    @Test("U-SPK-3 ties on quality are broken by ascending id")
    func tieBreak() throws {
        // two default-quality Korean voices: Sora (…Sora) < Yuna (…Yuna)
        let voices = [Self.yuna, Self.sora]
        #expect(try resolve(nil, detected: "ko", voices: voices) == Self.sora)
    }

    @Test("U-SPK-3 'yuna' resolves to the premium voice, by name or exact id")
    func byName() throws {
        #expect(try resolve("yuna", detected: "ko") == Self.yunaPremium)
        #expect(try resolve("Yuna", detected: "ko") == Self.yunaPremium)
        #expect(try resolve("Yuna (Premium)", detected: "ko") == Self.yunaPremium)
        #expect(try resolve(Self.yuna.id, detected: "ko") == Self.yuna)
        #expect(try resolve(Self.yunaPremium.id, language: "en") == Self.yunaPremium)
        #expect(try resolve("sora", detected: "ko") == Self.sora)
    }

    @Test("U-SPK-3 a name shared by several languages prefers the preferred language")
    func sameNameManyLanguages() throws {
        #expect(try resolve("eddy", language: "en") == Self.eddyEn)
        #expect(try resolve("eddy", language: "fr") == Self.eddyFr)
        // nothing in the preferred language: best quality among the name matches
        #expect(try resolve("eddy", language: "ko") == Self.eddyFr)
    }

    @Test("U-SPK-3 an unknown voice is unsupported_voice and echoes the input")
    func unknownVoice() {
        let e = failure { _ = try resolve("nope", detected: "ko") }
        #expect(e?.code == .unsupportedVoice)
        #expect(e?.field == "voice")
        #expect(e?.received == "nope")
        #expect(e?.fix == "list voices with `maclang voices --language <code>` (HTTP: GET /voices?language=<code>) and pass an id or name, or omit voice for the best voice of the text's language")
    }

    @Test("U-SPK-3 an explicit language without any voice is unsupported_language")
    func languageWithoutVoice() {
        let explicit = failure { _ = try resolve(nil, language: "ja") }
        #expect(explicit?.code == .unsupportedLanguage)
        #expect(explicit?.field == "language")
        #expect(explicit?.received == "ja")
        #expect(explicit?.fix.contains("Manage Voices") == true)
        let preset = failure { _ = try resolve("alloy", language: "ja", detected: "ko") }
        #expect(preset?.code == .unsupportedLanguage)
        #expect(preset?.received == "ja")
    }

    @Test("U-SPK-3 a detected language without a voice is only a hint: system language, then best overall")
    func detectedWithoutVoice() throws {
        // NaturalLanguage calls "hi" Catalan; no ca voice is installed
        #expect(try resolve(nil, detected: "ca", system: "ko") == Self.yunaPremium)
        #expect(try resolve("alloy", detected: "ja", system: "en") == Self.samantha)
        #expect(try resolve(nil, detected: "ja", system: "zz") == Self.yunaPremium)
    }

    @Test("U-SPK-3 failed detection falls back to the system language, then to the overall best voice")
    func detectionFailure() throws {
        #expect(try resolve(nil, detected: nil, system: "ko") == Self.yunaPremium)
        // system language has no voice and nothing was asked for: best voice overall
        #expect(try resolve(nil, detected: nil, system: "ja") == Self.yunaPremium)
    }

    // MARK: U-SPK-4 SpeechRate

    @Test("U-SPK-4 speed maps to AVSpeech rate 0.5 x speed, clamped to 0...1")
    func rate() {
        #expect(SpeechRate.fromSpeed(1.0) == 0.5)
        #expect(SpeechRate.fromSpeed(0.25) == 0.125)
        #expect(SpeechRate.fromSpeed(2.0) == 1.0)
        #expect(SpeechRate.fromSpeed(4.0) == 1.0)
        #expect(SpeechRate.fromSpeed(-3) == 0.0)
    }

    // MARK: U-SPK-5/6 AudioContainer

    private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
    private func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)] }

    @Test("U-SPK-5 wav is a 44-byte RIFF header plus little-endian samples")
    func wav() {
        let samples: [Int16] = [0, 1, -1, 32767, -32768, 258]
        let data = [UInt8](AudioContainer.wav(samples: samples))
        let dataBytes = samples.count * 2
        var expected: [UInt8] = []
        expected += Array("RIFF".utf8) + le32(36 + dataBytes) + Array("WAVE".utf8)
        expected += Array("fmt ".utf8) + le32(16) + le16(1) + le16(1) + le32(24000) + le32(48000) + le16(2) + le16(16)
        expected += Array("data".utf8) + le32(dataBytes)
        #expect(Array(data[0..<44]) == expected)
        #expect(data.count == 44 + dataBytes)
        #expect(Array(data[44...]) == [0x00, 0x00, 0x01, 0x00, 0xff, 0xff, 0xff, 0x7f, 0x00, 0x80, 0x02, 0x01])
    }

    @Test("U-SPK-5 an empty wav is just the header with zero data size")
    func wavEmpty() {
        let data = [UInt8](AudioContainer.wav(samples: []))
        #expect(data.count == 44)
        #expect(Array(data[4..<8]) == le32(36))
        #expect(Array(data[40..<44]) == le32(0))
    }

    @Test("U-SPK-6 pcm is the samples as little-endian bytes and nothing else")
    func pcm() {
        let data = [UInt8](AudioContainer.pcm(samples: [1, -2, 0x1234]))
        #expect(data == [0x01, 0x00, 0xfe, 0xff, 0x34, 0x12])
        #expect(AudioContainer.pcm(samples: []).isEmpty)
    }

    // MARK: U-SPK-7 Wire.voices

    @Test("U-SPK-7 voices encode as a sorted JSON array: language asc, quality desc, id asc")
    func voicesWire() {
        let body = Wire.jsonBody(Wire.voices(Self.all))
        let expected = "["
            + #"{"id":"com.apple.voice.compact.en-US.Samantha","name":"Samantha","language":"en-US","quality":"enhanced"},"#
            + #"{"id":"com.apple.eloquence.en-US.Eddy","name":"Eddy (English (US))","language":"en-US","quality":"default"},"#
            + #"{"id":"com.apple.eloquence.fr-FR.Eddy","name":"Eddy (French (France))","language":"fr-FR","quality":"enhanced"},"#
            + #"{"id":"com.apple.voice.premium.ko-KR.Yuna","name":"Yuna (Premium)","language":"ko-KR","quality":"premium"},"#
            + #"{"id":"com.apple.voice.compact.ko-KR.Sora","name":"Sora","language":"ko-KR","quality":"default"},"#
            + #"{"id":"com.apple.voice.compact.ko-KR.Yuna","name":"Yuna","language":"ko-KR","quality":"default"}"#
            + "]\n"
        #expect(body == expected)
        #expect(Wire.jsonBody(Wire.voices([])) == "[]\n")
    }

    @Test("U-SPK-7 filtering by language compares the primary subtag")
    func voicesFilter() {
        #expect(VoiceInfo.filter(Self.all, language: "ko").count == 3)
        #expect(VoiceInfo.filter(Self.all, language: "en").count == 2)
        #expect(VoiceInfo.filter(Self.all, language: "ja").isEmpty)
        #expect(VoiceInfo.filter(Self.all, language: nil).count == 6)
    }

    // MARK: U-SPK-8 error table

    @Test("U-SPK-8 new codes: unsupported_voice 400/69, no_audio 422/65")
    func errorTable() {
        #expect(ErrorCode.unsupportedVoice.rawValue == "unsupported_voice")
        #expect(ErrorCode.unsupportedVoice.httpStatus == 400)
        #expect(ErrorCode.unsupportedVoice.exitCode.rawValue == 69)
        #expect(ErrorCode.noAudio.rawValue == "no_audio")
        #expect(ErrorCode.noAudio.httpStatus == 422)
        #expect(ErrorCode.noAudio.exitCode.rawValue == 65)
        #expect(ErrorCode.exitCode(forCode: "no_audio", httpStatus: 422).rawValue == 65)
        #expect(ErrorCode.exitCode(forCode: "unsupported_voice", httpStatus: 400).rawValue == 69)
        #expect(ErrorCode.noAudio.defaultFix.contains("maclang doctor"))
        #expect(ErrorCode.notFound.defaultFix.contains("POST /v1/audio/speech"))
        #expect(ErrorCode.notFound.defaultFix.contains("GET /voices"))
        #expect(ErrorCode.methodNotAllowed.defaultFix.contains("POST /v1/audio/speech"))
        #expect(ErrorCode.methodNotAllowed.defaultFix.contains("GET /voices"))
    }

    // MARK: U-SPK-9 response check

    @Test("U-SPK-9 content type must match the requested format, ignoring case and parameters")
    func responseCheck() {
        #expect(SpeechResponseCheck.matches(contentType: "audio/wav", format: .wav))
        #expect(SpeechResponseCheck.matches(contentType: "audio/pcm", format: .pcm))
        #expect(SpeechResponseCheck.matches(contentType: "Audio/WAV", format: .wav))
        #expect(SpeechResponseCheck.matches(contentType: "audio/wav; charset=binary", format: .wav))
        #expect(SpeechResponseCheck.matches(contentType: "  audio/pcm ;rate=24000", format: .pcm))
        #expect(!SpeechResponseCheck.matches(contentType: "audio/wav", format: .pcm))
        #expect(!SpeechResponseCheck.matches(contentType: "audio/pcm", format: .wav))
        #expect(!SpeechResponseCheck.matches(contentType: "application/json", format: .wav))
        #expect(!SpeechResponseCheck.matches(contentType: nil, format: .wav))
        #expect(!SpeechResponseCheck.matches(contentType: "", format: .wav))
    }

    @Test("SpeechFormat content types")
    func contentTypes() {
        #expect(SpeechFormat.wav.contentType == "audio/wav")
        #expect(SpeechFormat.pcm.contentType == "audio/pcm")
    }
}
