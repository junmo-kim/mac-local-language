import Testing
import Foundation
@testable import LangCore

private func decode(_ body: String) throws -> ChatRequest {
    try Wire.decodeChat(body: Data(body.utf8), contentType: "application/json")
}

private func decodeError(_ body: String) -> LangError? {
    do { _ = try decode(body); return nil }
    catch let e as LangError { return e } catch { return LangError(.internalError, "other") }
}

@Suite("U-GEN chat completion streaming: request, chunks, deltas, SSE")
struct ChatStreamTests {
    static let base = #""messages":[{"role":"user","content":"x"}]"#

    // MARK: U-GEN-5 decoding

    @Test("U-GEN-5 stream true is accepted, stream_options.include_usage is read")
    func streamAccepted() throws {
        let plain = try decode("{\(Self.base)}")
        #expect(plain.stream == false)
        #expect(plain.includeUsage == false)
        let s = try decode("{\(Self.base),\"stream\":true}")
        #expect(s.stream == true)
        #expect(s.includeUsage == false)
        let u = try decode("{\(Self.base),\"stream\":true,\"stream_options\":{\"include_usage\":true}}")
        #expect(u.includeUsage == true)
        let n = try decode("{\(Self.base),\"stream\":true,\"stream_options\":null}")
        #expect(n.includeUsage == false)
    }

    @Test("U-GEN-5 malformed stream_options fail on the field; without streaming they are ignored")
    func streamOptions() throws {
        let notObject = decodeError("{\(Self.base),\"stream\":true,\"stream_options\":true}")
        #expect(notObject?.code == .invalidRequest)
        #expect(notObject?.field == "stream_options")
        let notBool = decodeError("{\(Self.base),\"stream\":true,\"stream_options\":{\"include_usage\":\"yes\"}}")
        #expect(notBool?.field == "stream_options.include_usage")
        #expect(notBool?.received == "yes")
        let ignored = try decode("{\(Self.base),\"stream\":false,\"stream_options\":7}")
        #expect(ignored.stream == false)
        #expect(ignored.includeUsage == false)
        #expect(decodeError("{\(Self.base),\"stream\":\"yes\"}")?.field == "stream")
    }

    // MARK: U-GEN-6 chunk bytes

    @Test("U-GEN-6 role, content, finish and usage chunks have fixed bytes")
    func chunkBytes() {
        let head = #"{"id":"chatcmpl-1","object":"chat.completion.chunk","created":7,"model":"apple-on-device","choices":"#
        #expect(Wire.compactJSON(Wire.chatChunk(id: "chatcmpl-1", created: 7, delta: .role)) ==
                head + #"[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#)
        #expect(Wire.compactJSON(Wire.chatChunk(id: "chatcmpl-1", created: 7, delta: .content("안녕 \"x\""))) ==
                head + #"[{"index":0,"delta":{"content":"안녕 \"x\""},"finish_reason":null}]}"#)
        #expect(Wire.compactJSON(Wire.chatChunk(id: "chatcmpl-1", created: 7, delta: .stop)) ==
                head + #"[{"index":0,"delta":{},"finish_reason":"stop"}]}"#)
        #expect(Wire.compactJSON(Wire.chatUsageChunk(id: "chatcmpl-1", created: 7)) ==
                head + #"[],"usage":{"prompt_tokens":0,"completion_tokens":0,"total_tokens":0}}"#)
    }

    @Test("U-GEN-6 server-sent event framing and the done marker")
    func eventFraming() {
        #expect(SSE.event(#"{"a":1}"#) == Data("data: {\"a\":1}\n\n".utf8))
        #expect(SSE.done == Data("data: [DONE]\n\n".utf8))
        #expect(SSE.contentType == "text/event-stream; charset=utf-8")
    }

    // MARK: U-GEN-7 deltas and decoding

    @Test("U-GEN-7 a delta is what a cumulative snapshot adds; anything else is skipped")
    func deltas() {
        #expect(StreamDelta.next(sent: "", snapshot: "서울은") == "서울은")
        #expect(StreamDelta.next(sent: "서울은", snapshot: "서울은 대한민국") == " 대한민국")
        #expect(StreamDelta.next(sent: "서울은", snapshot: "서울은") == nil)
        #expect(StreamDelta.next(sent: "서울은", snapshot: "부산은 항구") == nil)
        #expect(StreamDelta.next(sent: "서울은 길다", snapshot: "서울은") == nil)
        // A ZWJ sequence that grows across snapshots still yields the added scalars.
        #expect(StreamDelta.next(sent: "a👨", snapshot: "a👨\u{200D}👩") == "\u{200D}👩")
    }

    @Test("U-GEN-7 streamed events decode to content, error or done")
    func streamedEvents() throws {
        let chunk = { (d: Wire.ChunkDelta) in Wire.compactJSON(Wire.chatChunk(id: "chatcmpl-1", created: 7, delta: d)) }
        #expect(try Wire.decodeStreamedEvent(chunk(.role)) == .chunk(content: nil))
        #expect(try Wire.decodeStreamedEvent(chunk(.content("서울"))) == .chunk(content: "서울"))
        #expect(try Wire.decodeStreamedEvent(chunk(.stop)) == .chunk(content: nil))
        #expect(try Wire.decodeStreamedEvent(Wire.compactJSON(Wire.chatUsageChunk(id: "chatcmpl-1", created: 7))) == .chunk(content: nil))
        #expect(try Wire.decodeStreamedEvent("[DONE]") == .done)
        let error = Wire.compactJSON(Wire.errorBody(LangError(.contentBlocked, "blocked")))
        #expect(try Wire.decodeStreamedEvent(error) == .error(Data(error.utf8)))
        #expect(throws: LangError.self) { try Wire.decodeStreamedEvent("not json") }
        #expect(throws: LangError.self) { try Wire.decodeStreamedEvent(#"{"choices":1}"#) }
    }

    @Test("U-GEN-7 the decoder joins split bytes and returns each event's data")
    func decoder() {
        var d = SSEDecoder()
        #expect(d.feed(Data("data: {\"a\"".utf8)) == [])
        #expect(d.feed(Data(":1}\n".utf8)) == [])
        #expect(d.feed(Data("\ndata: x\r\n\r\ndata: [DONE]\n\n".utf8)) == [#"{"a":1}"#, "x", "[DONE]"])
        var m = SSEDecoder()
        #expect(m.feed(Data(": comment\nevent: message\ndata: a\ndata: b\n\n".utf8)) == ["a\nb"])
        // A multi-byte character split across reads survives.
        let bytes = Array("data: 한\n\n".utf8)
        var k = SSEDecoder()
        #expect(k.feed(Data(bytes[0..<7])) == [])
        #expect(k.feed(Data(bytes[7...])) == ["한"])
    }
}
