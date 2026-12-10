// Mapping adapted from mac-local-vision JSONSchemaMapper.swift (MIT, same author).
import Foundation
import FoundationModels
import LangCore

/// Turns a validated `JSONSchemaNode` into the FoundationModels schema that guides generation.
/// Only schema types are touched (no session, no model), so it runs under plain `swift test`.
enum GenerationSchemaBuilder {
    static func schema(_ node: JSONSchemaNode) throws(EngineError) -> GenerationSchema {
        do { return try GenerationSchema(root: dynamic(node), dependencies: []) }
        catch { throw unusableSchema() }
    }

    static func dynamic(_ node: JSONSchemaNode) -> DynamicGenerationSchema {
        switch node {
        case .object(let name, let description, let properties):
            return DynamicGenerationSchema(name: name, description: description, properties: properties.map {
                DynamicGenerationSchema.Property(name: $0.name, description: $0.description, schema: dynamic($0.node), isOptional: $0.isOptional)
            })
        case .string: return DynamicGenerationSchema(type: String.self)
        case .stringEnum(let name, let description, let choices): return DynamicGenerationSchema(name: name, description: description, anyOf: choices)
        case .integer: return DynamicGenerationSchema(type: Int.self)
        case .number: return DynamicGenerationSchema(type: Double.self)
        case .boolean: return DynamicGenerationSchema(type: Bool.self)
        case .array(let item): return DynamicGenerationSchema(arrayOf: dynamic(item))
        }
    }
}
