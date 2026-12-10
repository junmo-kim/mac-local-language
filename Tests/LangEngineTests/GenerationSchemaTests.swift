import Testing
import Foundation
import Synchronization
import FoundationModels
import LangCore
@testable import LangEngine

private func node(_ json: String, name: String = "response") throws -> JSONSchemaNode {
    try JSONSchemaSubset.parse(try JSONSerialization.jsonObject(with: Data(json.utf8)), name: name)
}

@Suite("E-GEN structured output")
struct GenerationSchemaTests {
    static let schemas = [
        #"{"type":"object","properties":{"merchant":{"type":"string"},"total":{"type":"number"},"count":{"type":"integer"},"paid":{"type":"boolean"}},"required":["merchant","total"]}"#,
        #"{"type":"object","properties":{"status":{"type":"string","enum":["open","closed"]},"tags":{"type":"array","items":{"type":"string"}}},"required":["status"]}"#,
        #"{"type":"object","properties":{"address":{"type":"object","properties":{"city":{"type":"string"},"zip":{"type":"string"}},"required":["city"]}},"required":["address"]}"#,
        #"{"type":"array","items":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}}"#,
        #"{"enum":["a","b"]}"#,
        ##"{"$defs":{"P":{"type":"object","properties":{"x":{"type":"integer"}},"required":["x"]}},"type":"object","properties":{"a":{"$ref":"#/$defs/P"},"b":{"type":"array","items":{"$ref":"#/$defs/P"}}},"required":["a","b"]}"##,
    ]

    @Test("E-GEN-5 every accepted schema assembles into a GenerationSchema without a model call")
    func builds() throws {
        for json in Self.schemas {
            _ = try GenerationSchemaBuilder.schema(try node(json))
        }
    }

    @Test("E-GEN-6 the mock answers with JSON that has every property of the schema")
    func mockJSON() async throws {
        let schema = try node(#"{"type":"object","properties":{"city":{"type":"string"},"population":{"type":"number"}},"required":["city"]}"#)
        let text = try await MockGenerationEngine().generate(instructions: nil, prompt: "capital?", temperature: nil, maxTokens: nil,
                                                            format: .jsonSchema(schema), onDelta: nil)
        #expect(text == #"{"city":"mock","population":0}"#)
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(parsed.keys) == ["city", "population"])
    }

    @Test("E-GEN-6 a streamed schema answer is one piece with the whole JSON; failures still come first")
    func mockStream() async throws {
        let schema = try node(#"{"type":"object","properties":{"a":{"type":"string"}}}"#)
        let pieces = Mutex<[String]>([])
        let text = try await MockGenerationEngine(delayMs: 50).generate(instructions: nil, prompt: "q", temperature: nil, maxTokens: nil,
                                                                       format: .jsonSchema(schema), onDelta: { p in pieces.withLock { $0.append(p) } })
        #expect(pieces.withLock { $0 } == [text])
        #expect(text == #"{"a":"mock"}"#)
        await #expect(throws: EngineError.self) {
            try await MockGenerationEngine().generate(instructions: nil, prompt: "[[blocked]]", temperature: nil, maxTokens: nil,
                                                      format: .jsonSchema(schema), onDelta: nil)
        }
    }

    @Test("E-GEN-6 a chat request carries its format to the engine")
    func chatRequest() async throws {
        let request = ChatRequest(messages: [ChatMessage(role: .user, content: "u")], format: .jsonSchema(.array(.boolean)))
        #expect(try await MockGenerationEngine().generate(request) == "[false]")
    }
}
