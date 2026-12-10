import Testing
import Foundation
@testable import LangCore

private func json(_ s: String) -> Data { Data(s.utf8) }

private func decodeError(_ body: String) -> LangError? {
    do { _ = try Wire.decodeChat(body: json(body), contentType: "application/json"); return nil }
    catch let e as LangError { return e } catch { return LangError(.internalError, "other") }
}

@Suite("U-GEN chat completions: request, prompt, response")
struct ChatTests {
    // MARK: U-GEN-1 decoding

    @Test("U-GEN-1 a plain string message with defaults")
    func plain() throws {
        let r = try Wire.decodeChat(body: json(#"{"model":"gpt-4o","messages":[{"role":"user","content":"hi"}],"top_p":0.5,"user":"u","seed":1}"#),
                                    contentType: "application/json")
        #expect(r.messages == [ChatMessage(role: .user, content: "hi")])
        #expect(r.temperature == nil)
        #expect(r.maxTokens == nil)
    }

    @Test("U-GEN-1 content parts, every role, options, explicit defaults")
    func parts() throws {
        let r = try Wire.decodeChat(body: json("""
        {"messages":[{"role":"system","content":"s"},{"role":"developer","content":[{"type":"text","text":"d1"},{"type":"text","text":"d2"}]},
        {"role":"assistant","content":"a"},{"role":"user","content":[{"type":"text","text":"q"}]}],
        "temperature":0.5,"max_tokens":100,"max_completion_tokens":50,"stream":false,"n":1,"response_format":{"type":"text"},"tools":null,"tool_choice":null}
        """), contentType: "application/json; charset=utf-8")
        #expect(r.messages.map(\.role) == [.system, .developer, .assistant, .user])
        #expect(r.messages[1].content == "d1\nd2")
        #expect(r.temperature == 0.5)
        #expect(r.maxTokens == 50)   // max_completion_tokens wins
        let t = try Wire.decodeChat(body: json(#"{"messages":[{"role":"user","content":"x"}],"temperature":2,"max_tokens":8192}"#), contentType: nil)
        #expect(t.temperature == 2)
        #expect(t.maxTokens == 8192)
    }

    @Test("U-GEN-1 messages missing, empty, mistyped or not ending with a user turn")
    func messages() {
        #expect(decodeError("{}")?.field == "messages")
        #expect(decodeError(#"{"messages":[]}"#)?.field == "messages")
        #expect(decodeError(#"{"messages":"hi"}"#)?.field == "messages")
        #expect(decodeError("[]")?.code == .invalidRequest)
        let last = decodeError(#"{"messages":[{"role":"user","content":"a"},{"role":"assistant","content":"b"}]}"#)
        #expect(last?.code == .invalidRequest)
        #expect(last?.field == "messages")
        #expect(last?.received == "assistant")
        let role = decodeError(#"{"messages":[{"role":"user","content":"a"},{"role":"tool","content":"b"},{"role":"user","content":"c"}]}"#)
        #expect(role?.field == "messages[1].role")
        #expect(role?.received == "tool")
        #expect(decodeError(#"{"messages":[{"role":"user"}]}"#)?.field == "messages[0].content")
        #expect(decodeError(#"{"messages":["x"]}"#)?.field == "messages[0]")
        let blank = decodeError(#"{"messages":[{"role":"user","content":"  \n"}]}"#)
        #expect(blank?.field == "messages[0].content")
    }

    @Test("U-GEN-1 an image part points to macvis ask")
    func image() {
        let e = decodeError(#"{"messages":[{"role":"user","content":[{"type":"text","text":"a"},{"type":"image_url","image_url":{"url":"x"}}]}]}"#)
        #expect(e?.code == .invalidRequest)
        #expect(e?.field == "messages[0].content")
        #expect(e?.received == "image_url")
        #expect(e?.fix == "send text only; for images use macvis ask (https://github.com/junmo-kim/mac-local-vision)")
    }

    @Test("U-GEN-1 unsupported options are rejected with the field and the received value")
    func options() {
        let base = #""messages":[{"role":"user","content":"x"}]"#
        // v0.3 streams `"stream": true` (U-GEN-5); a non-boolean is still rejected.
        let stream = decodeError("{\(base),\"stream\":1}")
        #expect(stream?.field == "stream")
        #expect(stream?.fix == #"send "stream": true for server-sent events or false for one JSON completion"#)
        let n = decodeError("{\(base),\"n\":2}")
        #expect(n?.field == "n")
        #expect(n?.received == "2")
        // v0.3 accepts json_schema (U-GEN-9); json_object is still refused, now on the type field.
        #expect(decodeError("{\(base),\"response_format\":{\"type\":\"json_object\"}}")?.field == "response_format.type")
        #expect(decodeError("{\(base),\"response_format\":\"text\"}")?.field == "response_format")
        let tools = decodeError("{\(base),\"tools\":[]}")
        #expect(tools?.field == "tools")
        #expect(tools?.fix == "remove tools; tool calling is not supported")
        #expect(decodeError("{\(base),\"tool_choice\":\"auto\"}")?.field == "tool_choice")
        #expect(decodeError("{\(base),\"max_tokens\":0}")?.field == "max_tokens")
        #expect(decodeError("{\(base),\"max_tokens\":8193}")?.received == "8193")
        #expect(decodeError("{\(base),\"max_tokens\":1.5}")?.field == "max_tokens")
        #expect(decodeError("{\(base),\"max_completion_tokens\":0}")?.field == "max_completion_tokens")
        let temp = decodeError("{\(base),\"temperature\":2.1}")
        #expect(temp?.field == "temperature")
        #expect(temp?.received == "2.1")
        #expect(decodeError("{\(base),\"temperature\":-0.1}")?.field == "temperature")
        #expect(decodeError("{\(base),\"temperature\":\"hot\"}")?.field == "temperature")
    }

    // MARK: U-GEN-2 prompt building

    @Test("U-GEN-2 system and developer messages join into the instructions")
    func instructions() {
        let p = ChatPrompt.build([
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .developer, content: "Use Korean."),
            ChatMessage(role: .user, content: "hi"),
        ])
        #expect(p.instructions == "Be brief.\n\nUse Korean.")
        #expect(p.prompt == "hi")
    }

    @Test("U-GEN-2 earlier turns render as a transcript before the last user message")
    func history() {
        let p = ChatPrompt.build([
            ChatMessage(role: .user, content: "a"),
            ChatMessage(role: .assistant, content: "b"),
            ChatMessage(role: .system, content: "late system"),
            ChatMessage(role: .user, content: "c"),
            ChatMessage(role: .assistant, content: "d"),
            ChatMessage(role: .user, content: "e"),
        ])
        #expect(p.instructions == "late system")
        #expect(p.prompt == "Conversation so far:\nUser: a\nAssistant: b\nUser: c\nAssistant: d\n\nUser: e")
    }

    @Test("U-GEN-2 no history and no system message leave only the prompt")
    func bare() {
        let p = ChatPrompt.build([ChatMessage(role: .user, content: "solo\nline")])
        #expect(p.instructions == nil)
        #expect(p.prompt == "solo\nline")
    }

    // MARK: U-GEN-3 response bytes

    @Test("U-GEN-3 the completion JSON has a fixed key order")
    func completion() {
        let body = Wire.jsonBody(Wire.chatCompletion(content: "안녕 \"q\"", id: "chatcmpl-abc", created: 1_765_000_000))
        #expect(body == #"{"id":"chatcmpl-abc","object":"chat.completion","created":1765000000,"model":"apple-on-device","choices":[{"index":0,"message":{"role":"assistant","content":"안녕 \"q\""},"finish_reason":"stop"}],"usage":{"prompt_tokens":0,"completion_tokens":0,"total_tokens":0}}"# + "\n")
    }

    @Test("U-GEN-3 generated ids are chatcmpl- plus 32 lowercase hex digits")
    func ids() {
        let id = Wire.newChatCompletionID()
        #expect(id.hasPrefix("chatcmpl-"))
        let hex = id.dropFirst("chatcmpl-".count)
        #expect(hex.count == 32)
        #expect(hex.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(Wire.newChatCompletionID() != id)
    }

    @Test("U-GEN-3 the model list bytes")
    func models() {
        #expect(Wire.jsonBody(Wire.models) == #"{"object":"list","data":[{"id":"apple-on-device","object":"model","created":0,"owned_by":"apple"}]}"# + "\n")
    }

    @Test("U-GEN-3 a completion body decodes back to its content; anything else is malformed")
    func decodeResponse() throws {
        let body = Wire.jsonBody(Wire.chatCompletion(content: "hello", id: "chatcmpl-1", created: 1))
        #expect(try Wire.decodeChatResponse(json(body)) == "hello")
        for bad in ["not json", "[]", #"{"choices":[]}"#, #"{"choices":[{"message":{"content":5}}]}"#] {
            do { _ = try Wire.decodeChatResponse(json(bad)); Issue.record("expected failure for \(bad)") }
            catch { #expect(error.code == .internalError); #expect(error.message == "malformed server response") }
        }
    }

    // MARK: U-GEN-4 error codes

    @Test("U-GEN-4 the new codes map to their HTTP and exit pairs")
    func codes() {
        #expect(ErrorCode.contentBlocked.rawValue == "content_blocked")
        #expect(ErrorCode.contentBlocked.httpStatus == 422)
        #expect(ErrorCode.contentBlocked.exitCode.rawValue == 65)
        #expect(ErrorCode.modelUnavailable.rawValue == "model_unavailable")
        #expect(ErrorCode.modelUnavailable.httpStatus == 503)
        #expect(ErrorCode.modelUnavailable.exitCode.rawValue == 75)
        #expect(ErrorCode.modelUnavailable.defaultFix.contains("maclang doctor"))
        #expect(ErrorCode.notFound.defaultFix.contains("POST /v1/chat/completions"))
        #expect(ErrorCode.notFound.defaultFix.contains("GET /v1/models"))
        #expect(ErrorCode.methodNotAllowed.defaultFix.contains("POST /v1/chat/completions"))
        #expect(ErrorCode.methodNotAllowed.defaultFix.contains("GET /v1/models"))
    }
}
