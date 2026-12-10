// Validation adapted from mac-local-vision JSONSchemaMapper.swift (MIT, same author).
import Foundation

// The JSON Schema subset that structured output accepts, validated without FoundationModels so CI tests
// every rule and a bad schema fails before any model call. LangEngine maps the resulting tree onto
// FoundationModels' dynamic generation schemas.

/// A validated schema. Named nodes (objects, string enums) carry a path name (`response`,
/// `response.address`, `response.tags[]`) that is unique within the schema, as FoundationModels requires.
public indirect enum JSONSchemaNode: Sendable, Equatable {
    case object(name: String, description: String?, properties: [JSONSchemaProperty])
    case string
    case stringEnum(name: String, description: String?, choices: [String])
    case integer
    case number
    case boolean
    case array(JSONSchemaNode)
}

public struct JSONSchemaProperty: Sendable, Equatable {
    public var name: String
    public var description: String?
    public var node: JSONSchemaNode
    /// Not listed in `required`: the model may leave it out.
    public var isOptional: Bool

    public init(name: String, description: String?, node: JSONSchemaNode, isOptional: Bool) {
        self.name = name
        self.description = description
        self.node = node
        self.isOptional = isOptional
    }
}

/// What a chat completion must look like.
public enum ChatResponseFormat: Sendable, Equatable {
    case text
    /// `response_format` json_schema: the content is JSON that follows the schema.
    case jsonSchema(JSONSchemaNode)
}

public enum JSONSchemaSubset {
    /// Where schema errors point (the OpenAI request field), followed by the path inside the schema.
    public static let field = "response_format.json_schema.schema"
    static let maxDepth = 10
    static let maxProperties = 100

    static let supported = "maclang supports type (object, string, integer, number, boolean, array), properties, required, items, enum of strings, local $ref to $defs, additionalProperties false and annotations (title, description, default, examples)"

    /// Keywords allowed on every node. Anything else is rejected by name rather than ignored, so the
    /// model never "succeeds" while dropping a constraint the caller asked for.
    private static let nodeKeywords: Set<String> = [
        "type", "properties", "required", "items", "enum", "additionalProperties", "$ref",
        "title", "description", "default", "examples", "$comment",
    ]
    /// Additionally allowed at the root.
    private static let rootKeywords: Set<String> = ["$schema", "$id", "$defs", "definitions"]

    /// Validate `schema` (a decoded JSON value) and build its tree; `name` names the root.
    public static func parse(_ schema: Any, name: String) throws(LangError) -> JSONSchemaNode {
        guard let root = schema as? [String: Any] else {
            throw invalid("the schema must be a JSON object", path: "", fix: "send a JSON Schema object, e.g. {\"type\":\"object\",\"properties\":{\"answer\":{\"type\":\"string\"}},\"required\":[\"answer\"]}")
        }
        var definitions: [String: Any] = [:]
        for key in ["$defs", "definitions"] {
            guard let raw = root[key] else { continue }
            guard let dict = raw as? [String: Any] else {
                throw invalid("\(key) must be an object of named schemas", path: "", fix: "send \"\(key)\":{\"Name\":{…schema…}}")
            }
            for (k, v) in dict { definitions["#/\(key)/\(k)"] = v }
        }
        return try Parser(definitions: definitions).node(root, name: name, path: "", depth: 0, isRoot: true)
    }

    private struct Parser {
        let definitions: [String: Any]

        func node(_ dict: [String: Any], name: String, path: String, depth: Int, isRoot: Bool = false) throws(LangError) -> JSONSchemaNode {
            if depth > maxDepth {
                throw invalid("nesting exceeds the maximum depth (\(maxDepth)) at \(shown(path))", path: path,
                              fix: "flatten the schema to at most \(maxDepth) levels; recursive $ref is not supported")
            }
            for key in dict.keys.sorted() where !nodeKeywords.contains(key) && !(isRoot && rootKeywords.contains(key)) {
                throw unsupported(key, path: path)
            }
            if let flag = dict["additionalProperties"] {
                guard let b = flag as? NSNumber, CFGetTypeID(b) == CFBooleanGetTypeID(), !b.boolValue else { throw unsupported("additionalProperties", path: path) }
            }
            if let ref = dict["$ref"] {
                guard let target = ref as? String, let resolved = definitions[target] else {
                    throw invalid("$ref \(ref) does not point to a schema in $defs or definitions", path: path,
                                  fix: "use a local reference such as \"$ref\":\"#/$defs/Name\" with \"$defs\":{\"Name\":{…}} at the schema root")
                }
                guard var targetDict = resolved as? [String: Any] else {
                    throw invalid("$ref \(target) must point to a schema object", path: path, fix: "make the referenced definition a schema object")
                }
                if let description = dict["description"] { targetDict["description"] = description }
                return try node(targetDict, name: name, path: path, depth: depth + 1)
            }
            let description = dict["description"] as? String
            let rawType = dict["type"]
            if rawType == nil, let choices = dict["enum"] {
                return try stringEnum(choices, name: name, description: description, path: path)
            }
            guard let type = rawType as? String else {
                throw invalid("type must be one of object, string, integer, number, boolean or array", path: path,
                              fix: "give the node a single \"type\"; to make a property optional, leave it out of \"required\" instead of adding \"null\"")
            }
            if type != "string", dict["enum"] != nil {
                throw invalid("enum is only supported on strings", path: path, fix: "remove \"enum\" or make the node {\"type\":\"string\",\"enum\":[…]}")
            }
            switch type {
            case "object": return try object(dict, name: name, description: description, path: path, depth: depth)
            case "string":
                if let choices = dict["enum"] { return try stringEnum(choices, name: name, description: description, path: path) }
                return .string
            case "integer": return .integer
            case "number": return .number
            case "boolean": return .boolean
            case "array":
                guard let items = dict["items"] as? [String: Any] else {
                    throw invalid("an array needs a single schema object in items", path: path,
                                  fix: "send \"items\":{\"type\":\"string\"} (tuple items are not supported)")
                }
                return .array(try node(items, name: name + "[]", path: path + ".items", depth: depth + 1))
            default:
                throw invalid("type must be one of object, string, integer, number, boolean or array", path: path,
                              fix: "give the node a single \"type\"; to make a property optional, leave it out of \"required\" instead of adding \"null\"")
            }
        }

        private func object(_ dict: [String: Any], name: String, description: String?, path: String, depth: Int) throws(LangError) -> JSONSchemaNode {
            guard let properties = dict["properties"] as? [String: Any], !properties.isEmpty else {
                throw invalid("an object needs a non-empty properties object", path: path,
                              fix: "send \"properties\":{\"answer\":{\"type\":\"string\"}}")
            }
            guard properties.count <= maxProperties else {
                throw invalid("an object may have at most \(maxProperties) properties", path: path, fix: "split the object into nested objects")
            }
            var required: Set<String> = []
            if let raw = dict["required"] {
                guard let names = raw as? [String] else {
                    throw invalid("required must be an array of property names", path: path, fix: "send \"required\":[\"answer\"]")
                }
                if let unknown = names.first(where: { properties[$0] == nil }) {
                    throw invalid("required names \(unknown), which is not in properties", path: path, fix: "list only names that appear in \"properties\"")
                }
                required = Set(names)
            }
            var mapped: [JSONSchemaProperty] = []
            for key in properties.keys.sorted() {
                let childPath = path + ".properties.\(key)"
                guard let sub = properties[key] as? [String: Any] else {
                    throw invalid("property \(key) must be a schema object", path: childPath, fix: "send \"\(key)\":{\"type\":\"string\"}")
                }
                let child = try node(sub, name: "\(name).\(key)", path: childPath, depth: depth + 1)
                mapped.append(JSONSchemaProperty(name: key, description: sub["description"] as? String, node: child, isOptional: !required.contains(key)))
            }
            return .object(name: name, description: description, properties: mapped)
        }

        private func stringEnum(_ raw: Any, name: String, description: String?, path: String) throws(LangError) -> JSONSchemaNode {
            guard let choices = raw as? [String] else {
                throw invalid("enum must be an array of strings", path: path, fix: "send \"enum\":[\"a\",\"b\"] with \"type\":\"string\"")
            }
            guard !choices.isEmpty else { throw invalid("enum must not be empty", path: path, fix: "list at least one choice in \"enum\"") }
            return .stringEnum(name: name, description: description, choices: choices)
        }
    }

    private static func shown(_ path: String) -> String { path.isEmpty ? "the schema root" : path }

    static func unsupported(_ keyword: String, path: String) -> LangError {
        LangError(.invalidRequest, "unsupported JSON Schema keyword \"\(keyword)\" at \(shown(path))",
                  fix: "remove \"\(keyword)\" at \(shown(path)); \(supported)", field: field + path, received: keyword)
    }

    static func invalid(_ message: String, path: String, fix: String) -> LangError {
        LangError(.invalidRequest, "invalid JSON Schema: \(message)", fix: fix, field: field + path)
    }
}

/// A deterministic value that satisfies a schema: what the mock engine answers with structured output.
public enum JSONSchemaSample {
    public static func value(_ node: JSONSchemaNode) -> YAMLValue {
        switch node {
        case .object(_, _, let properties): return .dict(properties.map { ($0.name, value($0.node)) })
        case .string: return .string("mock")
        case .stringEnum(_, _, let choices): return .string(choices[0])
        case .integer: return .int(0)
        case .number: return .double(0)
        case .boolean: return .bool(false)
        case .array(let item): return .array([value(item)])
        }
    }
}
