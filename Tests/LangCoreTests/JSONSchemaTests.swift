import Testing
import Foundation
@testable import LangCore

private func parse(_ json: String, name: String = "response") throws(LangError) -> JSONSchemaNode {
    let object = try! JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    return try JSONSchemaSubset.parse(object, name: name)
}

private func parseError(_ json: String) -> LangError? {
    do { _ = try parse(json); return nil } catch { return error }
}

private func chatFormat(_ responseFormat: String) throws -> ChatResponseFormat {
    try Wire.decodeChat(body: Data(#"{"messages":[{"role":"user","content":"x"}],"response_format":\#(responseFormat)}"#.utf8),
                        contentType: "application/json").format
}

private func chatError(_ responseFormat: String) -> LangError? {
    do { _ = try chatFormat(responseFormat); return nil } catch let e as LangError { return e } catch { return nil }
}

@Suite("U-GEN structured output: the JSON Schema subset")
struct JSONSchemaTests {
    static let field = "response_format.json_schema.schema"

    // MARK: U-GEN-8 accepted schemas

    @Test("U-GEN-8 a flat object maps every type, sorted, with optional properties")
    func flat() throws {
        let node = try parse(#"{"type":"object","properties":{"total":{"type":"number"},"merchant":{"type":"string","description":"shop"},"count":{"type":"integer"},"paid":{"type":"boolean"}},"required":["merchant","total"]}"#)
        #expect(node == .object(name: "response", description: nil, properties: [
            .init(name: "count", description: nil, node: .integer, isOptional: true),
            .init(name: "merchant", description: "shop", node: .string, isOptional: false),
            .init(name: "paid", description: nil, node: .boolean, isOptional: true),
            .init(name: "total", description: nil, node: .number, isOptional: false),
        ]))
    }

    @Test("U-GEN-8 enums, arrays and nested objects get path names")
    func nested() throws {
        let node = try parse(#"{"type":"object","properties":{"status":{"type":"string","enum":["open","closed"]},"tags":{"type":"array","items":{"type":"string"}},"address":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}},"required":["status","tags","address"]}"#)
        #expect(node == .object(name: "response", description: nil, properties: [
            .init(name: "address", description: nil, node: .object(name: "response.address", description: nil, properties: [
                .init(name: "city", description: nil, node: .string, isOptional: false),
            ]), isOptional: false),
            .init(name: "status", description: nil, node: .stringEnum(name: "response.status", description: nil, choices: ["open", "closed"]), isOptional: false),
            .init(name: "tags", description: nil, node: .array(.string), isOptional: false),
        ]))
    }

    @Test("U-GEN-8 a non-object root, an enum without type, and annotations are accepted")
    func rootsAndAnnotations() throws {
        #expect(try parse(#"{"type":"array","items":{"type":"integer"}}"#) == .array(.integer))
        #expect(try parse(#"{"enum":["a","b"],"title":"Choice"}"#) == .stringEnum(name: "response", description: nil, choices: ["a", "b"]))
        let annotated = try parse(#"{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"x","$comment":"c","title":"T","description":"D","type":"object","properties":{"a":{"type":"string","default":"z","examples":["q"],"title":"A"}},"required":["a"],"additionalProperties":false}"#)
        #expect(annotated == .object(name: "response", description: "D", properties: [.init(name: "a", description: nil, node: .string, isOptional: false)]))
    }

    @Test("U-GEN-8 local $ref to $defs or definitions is inlined (pydantic shape)")
    func refs() throws {
        let pydantic = #"""
        {"$defs":{"Address":{"properties":{"city":{"title":"City","type":"string"}},"required":["city"],"title":"Address","type":"object","additionalProperties":false}},
         "properties":{"name":{"title":"Name","type":"string"},"home":{"$ref":"#/$defs/Address"},"past":{"items":{"$ref":"#/$defs/Address"},"title":"Past","type":"array"}},
         "required":["name","home","past"],"title":"Person","type":"object","additionalProperties":false}
        """#
        let address = { (path: String) in JSONSchemaNode.object(name: path, description: nil, properties: [.init(name: "city", description: nil, node: .string, isOptional: false)]) }
        #expect(try parse(pydantic, name: "person") == .object(name: "person", description: nil, properties: [
            .init(name: "home", description: nil, node: address("person.home"), isOptional: false),
            .init(name: "name", description: nil, node: .string, isOptional: false),
            .init(name: "past", description: nil, node: .array(address("person.past[]")), isOptional: false),
        ]))
        #expect(try parse(##"{"definitions":{"N":{"type":"integer"}},"type":"array","items":{"$ref":"#/definitions/N"}}"##) == .array(.integer))
    }

    // MARK: U-GEN-9 rejected schemas

    @Test("U-GEN-9 an unsupported keyword names itself, its path and the supported set")
    func unsupportedKeyword() {
        let e = parseError(#"{"type":"object","properties":{"age":{"type":"integer","minimum":0}}}"#)
        #expect(e?.code == .invalidRequest)
        #expect(e?.field == "\(Self.field).properties.age")
        #expect(e?.received == "minimum")
        #expect(e?.message == #"unsupported JSON Schema keyword "minimum" at .properties.age"#)
        #expect(e?.fix.hasPrefix(#"remove "minimum" at .properties.age; maclang supports type (object, string, integer, number, boolean, array)"#) == true)
        for (schema, keyword, path) in [
            (#"{"anyOf":[{"type":"string"},{"type":"null"}]}"#, "anyOf", ""),
            (#"{"type":"string","pattern":"^a"}"#, "pattern", ""),
            (#"{"type":"string","format":"date"}"#, "format", ""),
            (#"{"type":"object","properties":{"a":{"type":"string"}},"additionalProperties":true}"#, "additionalProperties", ""),
            (#"{"type":"array","items":{"type":"string"},"minItems":1}"#, "minItems", ""),
            (#"{"type":"array","items":{"type":"object","properties":{"x":{"type":"string","const":"a"}}}}"#, "const", ".items.properties.x"),
        ] {
            let e = parseError(schema)
            #expect(e?.received == keyword, "\(schema)")
            #expect(e?.field == Self.field + path, "\(schema)")
        }
        // $defs is only accepted at the root.
        #expect(parseError(#"{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"string"}},"$defs":{}}}}"#)?.received == "$defs")
    }

    @Test("U-GEN-9 structural problems fail with the path and a fix")
    func structural() {
        let cases: [(String, String, String)] = [
            (#"{"properties":{"a":{"type":"string"}}}"#, "", "type"),
            (#"{"type":["string","null"]}"#, "", "type"),
            (#"{"type":"object","properties":{}}"#, "", "properties"),
            (#"{"type":"object"}"#, "", "properties"),
            (#"{"type":"object","properties":{"a":{"type":"string"}},"required":"a"}"#, "", "required"),
            (#"{"type":"object","properties":{"a":{"type":"string"}},"required":["b"]}"#, "", "required"),
            (#"{"type":"array"}"#, "", "items"),
            (#"{"type":"array","items":[{"type":"string"}]}"#, "", "items"),
            (#"{"type":"string","enum":[]}"#, "", "enum"),
            (#"{"type":"string","enum":[1,2]}"#, "", "enum"),
            (#"{"type":"integer","enum":["1"]}"#, "", "enum"),
            (#"{"type":"null"}"#, "", "type"),
            (##"{"$ref":"#/$defs/Missing"}"##, "", "$ref"),
            (#"{"$ref":"https://example.com/schema.json"}"#, "", "$ref"),
            (#"{"type":"object","properties":{"a":"string"}}"#, ".properties.a", "schema"),
            (#""string""#, "", "schema"),
        ]
        for (schema, path, what) in cases {
            let e = parseError(schema)
            #expect(e?.code == .invalidRequest, "\(schema)")
            #expect(e?.field == Self.field + path, "\(schema)")
            #expect(e?.message.contains(what) == true, "\(schema): \(e?.message ?? "nil")")
            #expect(e?.fix.isEmpty == false, "\(schema)")
        }
    }

    @Test("U-GEN-9 recursive references and oversized schemas are refused")
    func limits() {
        let recursive = parseError(##"{"$defs":{"Node":{"type":"object","properties":{"next":{"$ref":"#/$defs/Node"}}}},"$ref":"#/$defs/Node"}"##)
        #expect(recursive?.message.contains("nesting") == true)
        let many = (0..<101).map { "\"p\($0)\":{\"type\":\"string\"}" }.joined(separator: ",")
        #expect(parseError("{\"type\":\"object\",\"properties\":{\(many)}}")?.message.contains("100") == true)
    }

    @Test("U-GEN-9 response_format: text, json_schema, json_object and the rest")
    func responseFormats() throws {
        #expect(try chatFormat(#"{"type":"text"}"#) == .text)
        let named = try chatFormat(#"{"type":"json_schema","json_schema":{"name":"city_answer","strict":true,"schema":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"],"additionalProperties":false}}}"#)
        #expect(named == .jsonSchema(.object(name: "city_answer", description: nil, properties: [.init(name: "city", description: nil, node: .string, isOptional: false)])))
        let unnamed = try chatFormat(#"{"type":"json_schema","json_schema":{"schema":{"type":"string"}}}"#)
        #expect(unnamed == .jsonSchema(.string))
        let jsonObject = chatError(#"{"type":"json_object"}"#)
        #expect(jsonObject?.field == "response_format.type")
        #expect(jsonObject?.received == "json_object")
        #expect(jsonObject?.fix.contains(#""type":"json_schema""#) == true)
        #expect(chatError(#"{"type":"xml"}"#)?.field == "response_format.type")
        #expect(chatError(#""text""#)?.field == "response_format")
        #expect(chatError(#"{"type":"json_schema"}"#)?.field == "response_format.json_schema")
        #expect(chatError(#"{"type":"json_schema","json_schema":{"name":"x"}}"#)?.field == "response_format.json_schema.schema")
        #expect(chatError(#"{"type":"json_schema","json_schema":{"name":"bad name!","schema":{"type":"string"}}}"#)?.field == "response_format.json_schema.name")
        #expect(chatError(#"{"type":"json_schema","json_schema":{"schema":{"type":"integer","minimum":1}}}"#)?.received == "minimum")
    }

    // MARK: U-GEN-10 sample values

    @Test("U-GEN-10 the mock's sample value fills every property deterministically")
    func sample() throws {
        let node = try parse(#"{"type":"object","properties":{"s":{"type":"string"},"e":{"enum":["x","y"]},"i":{"type":"integer"},"n":{"type":"number"},"b":{"type":"boolean"},"a":{"type":"array","items":{"type":"object","properties":{"k":{"type":"string"}}}}}}"#)
        #expect(Wire.compactJSON(JSONSchemaSample.value(node)) == #"{"a":[{"k":"mock"}],"b":false,"e":"x","i":0,"n":0,"s":"mock"}"#)
        #expect(Wire.compactJSON(JSONSchemaSample.value(.array(.number))) == "[0]")
    }
}
