import Foundation

// OpenAI-compatible chat completions vocabulary shared by the CLI, the HTTP server and the engine:
// request decoding, prompt building and response encoding. Pure logic (Foundation only).

public enum ChatRole: String, Sendable, Equatable {
    case system
    case developer
    case user
    case assistant
}

public struct ChatMessage: Sendable, Equatable {
    public var role: ChatRole
    public var content: String
    public init(role: ChatRole, content: String) {
        self.role = role
        self.content = content
    }
}

public struct ChatRequest: Sendable, Equatable {
    public var messages: [ChatMessage]
    public var temperature: Double?
    public var maxTokens: Int?
    /// `"stream": true`: answer with server-sent `chat.completion.chunk` events.
    public var stream: Bool
    /// `stream_options.include_usage`: end the stream with a usage chunk (counts are always 0).
    public var includeUsage: Bool
    /// `response_format`: plain text or schema-constrained JSON.
    public var format: ChatResponseFormat
    public init(messages: [ChatMessage], temperature: Double? = nil, maxTokens: Int? = nil,
                stream: Bool = false, includeUsage: Bool = false, format: ChatResponseFormat = .text) {
        self.messages = messages
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.stream = stream
        self.includeUsage = includeUsage
        self.format = format
    }
}

/// How a message list becomes the on-device model's instructions and prompt (the framework takes a
/// single prompt string, so earlier turns are rendered as a transcript).
public enum ChatPrompt {
    public static func build(_ messages: [ChatMessage]) -> (instructions: String?, prompt: String) {
        let system = messages.filter { $0.role == .system || $0.role == .developer }
            .map(\.content).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let instructions = system.isEmpty ? nil : system.joined(separator: "\n\n")
        let turns = messages.filter { $0.role == .user || $0.role == .assistant }
        guard let last = turns.last else { return (instructions, "") }
        let earlier = turns.dropLast()
        guard !earlier.isEmpty else { return (instructions, last.content) }
        let lines = earlier.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.content }
        return (instructions, "Conversation so far:\n" + lines.joined(separator: "\n") + "\n\nUser: " + last.content)
    }
}

extension Wire {
    public static let chatModelID = "apple-on-device"
    /// Context window of the on-device model, in tokens (prompt plus response).
    public static let maxChatTokens = 8192
    static let imageFix = "send text only; for images use macvis ask (https://github.com/junmo-kim/mac-local-vision)"

    // MARK: request decoding

    /// OpenAI `/v1/chat/completions` request (JSON only). `model` and the sampling extras (`top_p`, `user`,
    /// `seed`, ...) are ignored; streaming, tools, several choices and structured output are rejected.
    public static func decodeChat(body: Data, contentType: String?) throws(LangError) -> ChatRequest {
        guard let obj = try? JSONSerialization.jsonObject(with: body), let dict = obj as? [String: Any] else {
            throw LangError(.invalidRequest, "body must be a JSON object",
                            fix: "send a JSON object with Content-Type: application/json, e.g. {\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}")
        }
        func value(_ key: String) -> Any? {
            guard let v = dict[key], !(v is NSNull) else { return nil }
            return v
        }

        guard let rawMessages = value("messages") else {
            throw LangError(.invalidRequest, "missing required field: messages",
                            fix: "add \"messages\": {\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}", field: "messages")
        }
        guard let list = rawMessages as? [Any], !list.isEmpty else {
            throw LangError(.invalidRequest, "messages must be a non-empty array",
                            fix: "send {\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}", field: "messages")
        }
        var messages: [ChatMessage] = []
        for (i, item) in list.enumerated() {
            messages.append(try decodeChatMessage(item, index: i))
        }
        let lastIndex = messages.count - 1
        guard messages[lastIndex].role == .user else {
            throw LangError(.invalidRequest, "the last message must have the user role",
                            fix: "end messages with a {\"role\":\"user\",\"content\":\"…\"} entry", field: "messages",
                            received: messages[lastIndex].role.rawValue)
        }
        guard !messages[lastIndex].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LangError(.invalidRequest, "the last user message must not be empty", fix: "send non-blank text in the last user message",
                            field: "messages[\(lastIndex)].content")
        }

        var stream = false
        var includeUsage = false
        if let s = value("stream") {
            guard let b = bool(s) else {
                throw LangError(.invalidRequest, "stream must be a boolean", fix: "send \"stream\": true for server-sent events or false for one JSON completion", field: "stream", received: "\(s)")
            }
            stream = b
        }
        if stream, let options = value("stream_options") {
            guard let o = options as? [String: Any] else {
                throw LangError(.invalidRequest, "stream_options must be an object", fix: "send \"stream_options\":{\"include_usage\":true} or omit it", field: "stream_options", received: "\(options)")
            }
            if let raw = o["include_usage"], !(raw is NSNull) {
                guard let b = bool(raw) else {
                    throw LangError(.invalidRequest, "stream_options.include_usage must be a boolean", fix: "send \"stream_options\":{\"include_usage\":true} or omit it", field: "stream_options.include_usage", received: "\(raw)")
                }
                includeUsage = b
            }
        }
        if let n = value("n") {
            guard let i = integer(n), i == 1 else {
                throw LangError(.invalidRequest, "only n = 1 is supported", fix: "send \"n\": 1 or omit it", field: "n", received: "\(n)")
            }
        }
        var format = ChatResponseFormat.text
        if let f = value("response_format") { format = try decodeResponseFormat(f) }
        for key in ["tools", "tool_choice"] where value(key) != nil {
            throw LangError(.invalidRequest, "\(key) is not supported", fix: "remove tools; tool calling is not supported", field: key)
        }

        var temperature: Double?
        if let t = value("temperature") {
            guard let d = number(t), (0...2).contains(d) else {
                throw LangError(.invalidRequest, "temperature must be a number from 0 to 2", fix: "send \"temperature\":0.7 (0 to 2), or omit it", field: "temperature", received: "\(t)")
            }
            temperature = d
        }
        var maxTokens: Int?
        for key in ["max_completion_tokens", "max_tokens"] {
            guard let v = value(key) else { continue }
            guard let i = integer(v), (1...maxChatTokens).contains(i) else {
                throw LangError(.invalidRequest, "\(key) must be an integer from 1 to \(maxChatTokens)",
                                fix: "send \"\(key)\":256 (1 to \(maxChatTokens); the context holds the prompt plus the response), or omit it", field: key, received: "\(v)")
            }
            maxTokens = i
            break
        }
        return ChatRequest(messages: messages, temperature: temperature, maxTokens: maxTokens, stream: stream, includeUsage: includeUsage, format: format)
    }

    static let jsonSchemaExample = #"{"type":"json_schema","json_schema":{"name":"answer","schema":{"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"]}}}"#

    /// `response_format`: text, or json_schema with a schema from the supported subset. JSON mode
    /// (`json_object`) has no schema to constrain the on-device model, so it is refused with the
    /// json_schema equivalent.
    private static func decodeResponseFormat(_ raw: Any) throws(LangError) -> ChatResponseFormat {
        guard let dict = raw as? [String: Any] else {
            throw LangError(.invalidRequest, "response_format must be an object",
                            fix: "send \"response_format\":{\"type\":\"text\"} or \"response_format\":\(jsonSchemaExample)", field: "response_format", received: "\(raw)")
        }
        let type = dict["type"] as? String
        switch type {
        case "text":
            return .text
        case "json_schema":
            guard let spec = dict["json_schema"] as? [String: Any] else {
                throw LangError(.invalidRequest, "response_format json_schema needs a json_schema object",
                                fix: "send \"response_format\":\(jsonSchemaExample)", field: "response_format.json_schema")
            }
            var name = "response"
            if let rawName = spec["name"], !(rawName is NSNull) {
                guard let n = rawName as? String, (1...64).contains(n.count),
                      n.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-" }) else {
                    throw LangError(.invalidRequest, "json_schema.name must be 1 to 64 letters, digits, underscores or dashes",
                                    fix: "send a name such as \"answer\" or omit it", field: "response_format.json_schema.name", received: "\(rawName)")
                }
                name = n
            }
            guard let schema = spec["schema"], !(schema is NSNull) else {
                throw LangError(.invalidRequest, "response_format json_schema needs a schema",
                                fix: "send \"response_format\":\(jsonSchemaExample)", field: JSONSchemaSubset.field)
            }
            return .jsonSchema(try JSONSchemaSubset.parse(schema, name: name))
        case "json_object":
            throw LangError(.invalidRequest, "response_format json_object is not supported",
                            fix: "send \"response_format\":\(jsonSchemaExample); the on-device model needs a schema to guarantee JSON",
                            field: "response_format.type", received: "json_object")
        default:
            throw LangError(.invalidRequest, "unsupported response_format type",
                            fix: "send \"response_format\":{\"type\":\"text\"} or \"response_format\":\(jsonSchemaExample)",
                            field: "response_format.type", received: type ?? "\(dict["type"] ?? "")")
        }
    }

    private static func decodeChatMessage(_ item: Any, index i: Int) throws(LangError) -> ChatMessage {
        guard let dict = item as? [String: Any] else {
            throw LangError(.invalidRequest, "messages[\(i)] must be an object", fix: "send {\"role\":\"user\",\"content\":\"Hello\"} entries", field: "messages[\(i)]")
        }
        guard let rawRole = dict["role"] as? String, let role = ChatRole(rawValue: rawRole) else {
            let received = (dict["role"] as? String) ?? "\(dict["role"] ?? "")"
            throw LangError(.invalidRequest, "messages[\(i)].role must be system, developer, user or assistant",
                            fix: "use the role system, developer, user or assistant", field: "messages[\(i)].role", received: received)
        }
        let field = "messages[\(i)].content"
        switch dict["content"] {
        case let s as String:
            return ChatMessage(role: role, content: s)
        case let parts as [Any]:
            var texts: [String] = []
            for part in parts {
                guard let p = part as? [String: Any], p["type"] as? String == "text", let text = p["text"] as? String else {
                    let type = ((part as? [String: Any])?["type"] as? String) ?? "unknown"
                    throw LangError(.invalidRequest, "only text content parts are supported", fix: imageFix, field: field, received: type)
                }
                texts.append(text)
            }
            return ChatMessage(role: role, content: texts.joined(separator: "\n"))
        default:
            throw LangError(.invalidRequest, "\(field) must be a string or an array of text parts",
                            fix: "send \"content\":\"Hello\" or \"content\":[{\"type\":\"text\",\"text\":\"Hello\"}]", field: field)
        }
    }

    private static func bool(_ v: Any) -> Bool? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func number(_ v: Any) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private static func integer(_ v: Any) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: n)
    }

    // MARK: response encoding (fixed key order)

    /// `chatcmpl-` plus 32 lowercase hex digits.
    public static func newChatCompletionID() -> String {
        "chatcmpl-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Token counts are unknown on-device, so `usage` is always zero.
    public static func chatCompletion(content: String, id: String, created: Int) -> YAMLValue {
        .dict([
            ("id", .string(id)),
            ("object", .string("chat.completion")),
            ("created", .int(created)),
            ("model", .string(chatModelID)),
            ("choices", .array([.dict([
                ("index", .int(0)),
                ("message", .dict([("role", .string("assistant")), ("content", .string(content))])),
                ("finish_reason", .string("stop")),
            ])])),
            ("usage", .dict([("prompt_tokens", .int(0)), ("completion_tokens", .int(0)), ("total_tokens", .int(0))])),
        ])
    }

    /// What one streamed chunk carries.
    public enum ChunkDelta: Sendable, Equatable {
        /// The first chunk: the assistant role and empty content.
        case role
        case content(String)
        /// The last choice chunk: an empty delta and `finish_reason` stop.
        case stop
    }

    /// One `chat.completion.chunk` (fixed key order); `id` and `created` repeat on every chunk of a stream.
    public static func chatChunk(id: String, created: Int, delta: ChunkDelta) -> YAMLValue {
        let deltaValue: YAMLValue
        var finish: YAMLValue = .null
        switch delta {
        case .role: deltaValue = .dict([("role", .string("assistant")), ("content", .string(""))])
        case .content(let text): deltaValue = .dict([("content", .string(text))])
        case .stop:
            deltaValue = .dict([])
            finish = .string("stop")
        }
        return chunkEnvelope(id: id, created: created, choices: .array([.dict([
            ("index", .int(0)), ("delta", deltaValue), ("finish_reason", finish),
        ])]))
    }

    /// The `stream_options.include_usage` chunk: no choices, zero counts.
    public static func chatUsageChunk(id: String, created: Int) -> YAMLValue {
        guard case .dict(var pairs) = chunkEnvelope(id: id, created: created, choices: .array([])) else { return .null }
        pairs.append(("usage", .dict([("prompt_tokens", .int(0)), ("completion_tokens", .int(0)), ("total_tokens", .int(0))])))
        return .dict(pairs)
    }

    private static func chunkEnvelope(id: String, created: Int, choices: YAMLValue) -> YAMLValue {
        .dict([
            ("id", .string(id)),
            ("object", .string("chat.completion.chunk")),
            ("created", .int(created)),
            ("model", .string(chatModelID)),
            ("choices", choices),
        ])
    }

    /// `GET /v1/models` body.
    public static var models: YAMLValue {
        .dict([("object", .string("list")), ("data", .array([.dict([
            ("id", .string(chatModelID)), ("object", .string("model")), ("created", .int(0)), ("owned_by", .string("apple")),
        ])]))])
    }

    // MARK: client-side decoding

    /// One streamed event as the CLI sees it.
    public enum StreamedEvent: Sendable, Equatable {
        /// A chunk; `content` is its delta text, nil for the role, stop and usage chunks.
        case chunk(content: String?)
        /// An error event: the server's error body, to report like an error response.
        case error(Data)
        case done
    }

    /// Decode the data of one server-sent event of a chat completion stream.
    public static func decodeStreamedEvent(_ data: String) throws(LangError) -> StreamedEvent {
        if data == "[DONE]" { return .done }
        guard let dict = (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? [String: Any] else {
            throw LangError(.internalError, "malformed server event", fix: malformedResponseFix)
        }
        if dict["error"] != nil { return .error(Data(data.utf8)) }
        guard let choices = dict["choices"] as? [[String: Any]] else {
            throw LangError(.internalError, "malformed server event", fix: malformedResponseFix)
        }
        let delta = choices.first?["delta"] as? [String: Any]
        let content = delta?["content"] as? String
        return .chunk(content: content.flatMap { $0.isEmpty ? nil : $0 })
    }

    public static let malformedResponseFix = "the server answered with an unexpected body; compare `maclang --version` with the server version (`maclang service status`) and restart it with `maclang service stop && maclang service start`"

    /// `choices[0].message.content` of a server response.
    public static func decodeChatResponse(_ data: Data) throws(LangError) -> String {
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = dict["choices"] as? [[String: Any]], let first = choices.first,
              let message = first["message"] as? [String: Any], let content = message["content"] as? String else {
            throw LangError(.internalError, "malformed server response", fix: "the server answered with an unexpected body; compare `maclang --version` with the server version (`maclang service status`) and restart it with `maclang service stop && maclang service start`")
        }
        return content
    }
}
