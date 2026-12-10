import Testing
import Foundation
@testable import LangCore

private func crlf(_ s: String) -> Data { Data(s.replacingOccurrences(of: "\n", with: "\r\n").utf8) }

/// Multipart body: each part is (headers, payload) with the header block written as plain lines.
private func multipart(_ boundary: String, _ parts: [(String, Data)], closing: Bool = true) -> Data {
    var out = Data()
    for (headers, payload) in parts {
        out.append(Data("--\(boundary)\r\n".utf8))
        out.append(crlf(headers + "\n\n"))
        out.append(payload)
        out.append(Data("\r\n".utf8))
    }
    if closing { out.append(Data("--\(boundary)--\r\n".utf8)) }
    return out
}

private func failure(_ body: () throws -> Void) -> LangError? {
    do { try body() } catch let e as LangError { return e } catch { return nil }
    Issue.record("expected a LangError")
    return nil
}

private let ctype = "multipart/form-data; boundary=XyZ"

@Suite("U-STT transcription: multipart, locales, formats")
struct TranscriptionTests {
    // MARK: U-STT-1 multipart

    @Test("U-STT-1 a file and fields parse in order")
    func multipartNormal() throws {
        let body = multipart("XyZ", [
            ("Content-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\nContent-Type: audio/wav", Data("RIFFdata".utf8)),
            ("Content-Disposition: form-data; name=\"model\"", Data("whisper-1".utf8)),
            ("Content-Disposition: form-data; name=\"language\"", Data("ko".utf8)),
        ])
        let parts = try MultipartParser.parse(body: body, contentType: ctype)
        #expect(parts.map(\.name) == ["file", "model", "language"])
        #expect(parts[0].filename == "a.wav")
        #expect(parts[0].contentType == "audio/wav")
        #expect(parts[0].data == Data("RIFFdata".utf8))
        #expect(String(decoding: parts[2].data, as: UTF8.self) == "ko")
        #expect(parts[1].filename == nil)
    }

    @Test("U-STT-1 a quoted boundary works; binary CRLF and boundary-like text inside a file survive")
    func multipartBinary() throws {
        let payload = Data([0x00, 0x0D, 0x0A, 0xFF, 0x0D, 0x0A, 0x0D, 0x0A]) + Data("\r\n--XyQ-other-boundary\r\n".utf8) + Data([0x0D])
        let body = multipart("XyZ", [("Content-Disposition: form-data; name=\"file\"; filename=\"a;b.bin\"", payload)])
        let parts = try MultipartParser.parse(body: body, contentType: "multipart/form-data; charset=utf-8; boundary=\"XyZ\"")
        #expect(parts.count == 1)
        #expect(parts[0].data == payload)
        #expect(parts[0].filename == "a;b.bin")
    }

    @Test("U-STT-1 a missing closing boundary or boundary parameter is a body error with a curl example")
    func multipartBroken() throws {
        let open = multipart("XyZ", [("Content-Disposition: form-data; name=\"file\"", Data("x".utf8))], closing: false)
        let e = failure { _ = try MultipartParser.parse(body: open, contentType: ctype) }
        #expect(e?.code == .invalidRequest)
        #expect(e?.field == "body")
        #expect(e?.fix.contains("curl -F file=@speech.wav") == true)
        let nob = failure { _ = try MultipartParser.parse(body: open, contentType: "multipart/form-data") }
        #expect(nob?.code == .invalidRequest)
        #expect(nob?.field == "Content-Type")
        let none = failure { _ = try MultipartParser.parse(body: Data("hello".utf8), contentType: ctype) }
        #expect(none?.field == "body")
        let empty = failure { _ = try MultipartParser.parse(body: Data(), contentType: ctype) }
        #expect(empty?.code == .invalidRequest)
    }

    @Test("U-STT-1 the first part with a name wins; nameless parts and preambles are ignored")
    func multipartDuplicates() throws {
        var body = Data("preamble text\r\n".utf8)
        body.append(multipart("XyZ", [
            ("Content-Disposition: form-data; name=\"file\"", Data("first".utf8)),
            ("Content-Disposition: form-data; name=\"file\"", Data("second".utf8)),
            ("Content-Type: text/plain", Data("nameless".utf8)),
        ]))
        let parts = try MultipartParser.parse(body: body, contentType: ctype)
        #expect(parts.count == 2)
        let request = try Wire.decodeTranscription(body: body, contentType: ctype, query: nil)
        #expect(request.audio == Data("first".utf8))
    }

    // MARK: U-STT-2 locale resolution

    private func resolve(_ requested: String?, installed: [String] = ["ko-KR"], supported: [String] = ["en-US", "ja-JP", "ko-KR"],
                         system: String = "en-US") throws -> String {
        try TranscriptionLocale.resolve(requested: requested, installed: installed, supported: supported, systemLanguage: system)
    }

    @Test("U-STT-2 a language code picks the installed locale with the same language")
    func resolveExplicit() throws {
        #expect(try resolve("ko") == "ko-KR")
        #expect(try resolve("ko-KR") == "ko-KR")
        #expect(try resolve("KO_kr") == "ko-KR")
        #expect(try resolve("en", installed: ["en-GB", "en-US"], system: "en-US") == "en-US")
        #expect(try resolve("en", installed: ["en-GB", "en-US"], system: "ko-KR") == "en-GB")
        #expect(try resolve("en-GB", installed: ["en-GB", "en-US"], system: "en-US") == "en-GB")
    }

    @Test("U-STT-2 a supported but uninstalled language is not_installed with the echo and the installed list")
    func resolveNotInstalled() {
        let e = failure { _ = try resolve("ja", installed: ["ko-KR", "en-US"]) }
        #expect(e?.code == .notInstalled)
        #expect(e?.field == "language")
        #expect(e?.received == "ja")
        #expect(e?.fix.contains("en-US, ko-KR") == true)
        #expect(e?.fix.contains("maclang transcribe --list-languages") == true)
        #expect(e?.fix.contains("does not download") == true)
    }

    @Test("U-STT-2 an unsupported language is unsupported_language; bad syntax carries the field")
    func resolveUnsupported() {
        let e = failure { _ = try resolve("xx") }
        #expect(e?.code == .unsupportedLanguage)
        #expect(e?.received == "xx")
        #expect(e?.fix.contains("--list-languages") == true)
        for malformed in ["korean", "not a language", "k"] {
            let bad = failure { _ = try resolve(malformed) }
            #expect(bad?.code == .invalidRequest, "\(malformed)")
            #expect(bad?.field == "language")
            #expect(bad?.received == malformed)
            #expect(bad?.fix.contains("maclang transcribe --list-languages") == true)
            #expect(bad?.fix.contains("maclang languages") == false, "translation's pointer must not leak")
        }
    }

    @Test("U-STT-2 without a language: one installed locale, else the system language, else invalid_request")
    func resolveOmitted() throws {
        #expect(try resolve(nil, installed: ["ko-KR"]) == "ko-KR")
        #expect(try resolve("", installed: ["ko-KR"]) == "ko-KR")
        #expect(try resolve(nil, installed: ["en-US", "ko-KR"], system: "ko-KR") == "ko-KR")
        #expect(try resolve(nil, installed: ["en-GB", "en-US"], system: "en-US") == "en-US")
        let e = failure { _ = try resolve(nil, installed: ["en-US", "ko-KR"], system: "ja-JP") }
        #expect(e?.code == .invalidRequest)
        #expect(e?.field == "language")
        #expect(e?.fix.contains("installed: en-US, ko-KR") == true)
        #expect(e?.fix.contains("pass \"language\"") == true)
        let none = failure { _ = try resolve(nil, installed: []) }
        #expect(none?.code == .notInstalled)
    }

    // MARK: U-STT-3 formats and bodies

    @Test("U-STT-3 json and text are accepted, anything else is rejected with the OpenAI names")
    func formats() throws {
        #expect(try TranscriptionFormat.decode(nil) == .json)
        #expect(try TranscriptionFormat.decode("") == .json)
        #expect(try TranscriptionFormat.decode("json") == .json)
        #expect(try TranscriptionFormat.decode("text") == .text)
        for bad in ["xml", "Verbose_JSON", "srt "] {   // v0.3 accepts verbose_json, srt and vtt (U-STT-8)
            let e = failure { _ = try TranscriptionFormat.decode(bad) }
            #expect(e?.code == .invalidRequest)
            #expect(e?.field == "response_format")
            #expect(e?.received == bad)
            #expect(e?.fix.contains("json") == true && e?.fix.contains("text") == true)
        }
        #expect(TranscriptionFormat.text.contentType == "text/plain; charset=utf-8")
    }

    @Test("U-STT-3 the json body is {\"text\":…} with a newline and keeps Korean as is")
    func jsonBytes() {
        #expect(Wire.jsonBody(Wire.transcription(text: "거실 불 켜")) == "{\"text\":\"거실 불 켜\"}\n")
        #expect(Wire.jsonBody(Wire.transcription(text: "")) == "{\"text\":\"\"}\n")
        #expect(Wire.jsonBody(Wire.transcriptionLanguages(installed: ["ko-KR"], supported: ["ko-KR", "en-US"]))
                == "{\"installed\":[\"ko-KR\"],\"supported\":[\"en-US\",\"ko-KR\"]}\n")
        #expect((try? Wire.decodeTranscriptionResponse(Data("{\"text\":\"안녕\"}\n".utf8))) == "안녕")
        #expect(failure { _ = try Wire.decodeTranscriptionResponse(Data("[]".utf8)) }?.code == .internalError)
    }

    @Test("U-STT-3 multipart fields: language and response_format are read, the rest is ignored")
    func decodeMultipart() throws {
        let body = multipart("XyZ", [
            ("Content-Disposition: form-data; name=\"file\"; filename=\"a.wav\"", Data("AUDIO".utf8)),
            ("Content-Disposition: form-data; name=\"model\"", Data("whisper-1".utf8)),
            ("Content-Disposition: form-data; name=\"language\"", Data("ko".utf8)),
            ("Content-Disposition: form-data; name=\"response_format\"", Data("text".utf8)),
            ("Content-Disposition: form-data; name=\"prompt\"", Data("hello".utf8)),
            ("Content-Disposition: form-data; name=\"temperature\"", Data("0.2".utf8)),
            ("Content-Disposition: form-data; name=\"timestamp_granularities[]\"", Data("word".utf8)),
        ])
        let r = try Wire.decodeTranscription(body: body, contentType: ctype, query: nil)
        #expect(r == TranscriptionRequest(audio: Data("AUDIO".utf8), language: "ko", format: .text))
        let minimal = multipart("XyZ", [("Content-Disposition: form-data; name=\"file\"", Data("A".utf8)),
                                        ("Content-Disposition: form-data; name=\"language\"", Data())])
        let m = try Wire.decodeTranscription(body: minimal, contentType: "Multipart/Form-Data; boundary=XyZ", query: nil)
        #expect(m.language == nil)
        #expect(m.format == .json)
        let noFile = multipart("XyZ", [("Content-Disposition: form-data; name=\"model\"", Data("x".utf8))])
        let e = failure { _ = try Wire.decodeTranscription(body: noFile, contentType: ctype, query: nil) }
        #expect(e?.field == "file")
        let bad = multipart("XyZ", [("Content-Disposition: form-data; name=\"file\"", Data("A".utf8)),
                                    ("Content-Disposition: form-data; name=\"response_format\"", Data("xml".utf8))])
        #expect(failure { _ = try Wire.decodeTranscription(body: bad, contentType: ctype, query: nil) }?.received == "xml")
    }

    @Test("U-STT-3 raw audio takes its options from the query; other content types are refused")
    func decodeRaw() throws {
        let audio = Data([1, 2, 3, 13, 10])
        for ct in ["audio/wav", "audio/x-m4a", "application/octet-stream", "Audio/WAV; codecs=1"] {
            let r = try Wire.decodeTranscription(body: audio, contentType: ct, query: "language=ko&response_format=text")
            #expect(r == TranscriptionRequest(audio: audio, language: "ko", format: .text), "\(ct)")
        }
        #expect(try Wire.decodeTranscription(body: audio, contentType: "audio/wav", query: nil)
                == TranscriptionRequest(audio: audio, language: nil, format: .json))
        for ct in ["application/json", "text/plain", nil] as [String?] {
            let e = failure { _ = try Wire.decodeTranscription(body: audio, contentType: ct, query: nil) }
            #expect(e?.code == .invalidRequest)
            #expect(e?.field == "Content-Type")
            #expect(e?.fix == "send multipart/form-data with a \"file\" part (curl -F file=@speech.wav -F model=whisper-1 …) or the raw audio bytes with Content-Type: audio/wav")
        }
        #expect(failure { _ = try Wire.decodeTranscription(body: audio, contentType: "audio/wav", query: "response_format=xml") }?.field == "response_format")
    }

    // MARK: U-STT-5 timeout wording

    @Test("U-STT-5 a transcription timeout names the transcription limits, never --engine-timeout")
    func timeoutFix() {
        let base = LangError(.timeout, "engine call timed out after 1.0s")
        let server = TranscriptionTimeout.rewrite(base, seconds: 600, local: false)
        #expect(server.code == .timeout)
        #expect(server.message == base.message)
        #expect(server.fix.contains("--transcribe-timeout"))
        #expect(server.fix.contains("transcribe --timeout"))
        #expect(server.fix.contains("600"))
        #expect(!server.fix.contains("--engine-timeout"))
        let local = TranscriptionTimeout.rewrite(base, seconds: 45, local: true)
        #expect(local.fix.contains("`--timeout`"))
        #expect(local.fix.contains("45"))
        #expect(!local.fix.contains("--engine-timeout"))
        // other errors pass through untouched
        let other = LangError(.invalidRequest, "x", field: "file")
        #expect(TranscriptionTimeout.rewrite(other, seconds: 600, local: false) == other)
    }

    // MARK: U-STT-4 request builder

    @Test("U-STT-4 the request builder defaults to JSON and takes a content type")
    func builder() {
        let json = String(decoding: HTTPRequestBuilder.build(method: "POST", path: "/x", host: "h", body: Data("{}".utf8)), as: UTF8.self)
        #expect(json.contains("Content-Type: application/json\r\nContent-Length: 2\r\n"))
        let audio = String(decoding: HTTPRequestBuilder.build(method: "POST", path: "/v1/audio/transcriptions?language=ko", host: "h",
                                                              body: Data([1, 2, 3]), contentType: "application/octet-stream"), as: UTF8.self)
        #expect(audio.hasPrefix("POST /v1/audio/transcriptions?language=ko HTTP/1.1\r\n"))
        #expect(audio.contains("Content-Type: application/octet-stream\r\nContent-Length: 3\r\n"))
        let get = String(decoding: HTTPRequestBuilder.build(method: "GET", path: "/health", host: "h", body: nil, contentType: "audio/wav"), as: UTF8.self)
        #expect(!get.contains("Content-Type"))
    }
}
