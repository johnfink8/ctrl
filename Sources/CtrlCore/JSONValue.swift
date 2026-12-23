import Foundation

/// Typed JSON value for OpenAI tool schemas, tool call arguments, and structured logs.
/// Supports canonical sorted-key encoding (critical for prefix KV cache invariance)
/// and defensive coercion for LLM outputs (e.g. Qwen4 emitting `"submit": "True"`).
public enum JSONValue: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        var dict: [String: JSONValue] = [:]
        dict.reserveCapacity(elements.count)
        for (k, v) in elements { dict[k] = v }
        self = .object(dict)
    }
}

public extension JSONValue {
    /// Deterministic compact JSON string with sorted keys (ensures byte-identical Zone 0 tool schemas).
    func canonicalJSONString() throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try enc.encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    /// Strict typed accessors.
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    /// Defensive boolean coercion for LLM tool arguments.
    /// Accepts JSON booleans, `"true"`/`"True"`/`"false"`/`"False"` (empirically observed from `qwen4-35b-a3b`),
    /// and integer `0`/`1`. Rejects ambiguous strings instead of silently defaulting.
    var coercedBool: Bool? {
        switch self {
        case .bool(let b): return b
        case .int(0): return false
        case .int(1): return true
        case .string(let raw):
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// Defensive integer coercion for LLM tool arguments (e.g. `"42"` or exact integral double `42.0`).
    /// Uses `Int(exactly:)` so oversized floats like `Double(Int.max)` (2^63) or `1e20` return `nil` cleanly instead of trapping.
    var coercedInt: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d):
            guard d.isFinite else { return nil }
            return Int(exactly: d)
        case .string(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let i = Int(trimmed) { return i }
            if let d = Double(trimmed), d.isFinite {
                return Int(exactly: d)
            }
            return nil
        default: return nil
        }
    }

    /// Defensive double coercion for LLM tool arguments (e.g. `"909.5"`, `909`).
    var coercedDouble: Double? {
        switch self {
        case .double(let d) where d.isFinite: return d
        case .int(let i): return Double(i)
        case .string(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let d = Double(trimmed), d.isFinite { return d }
            return nil
        default: return nil
        }
    }

    /// Defensive string coercion for scalar fields when a model sends a number/bool where text is expected.
    var coercedString: String? {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d) where d.isFinite: return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }
}

public enum ToolArgError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingRequired(String)
    case invalidType(field: String, expected: String, got: JSONValue)
    case outOfRange(field: String, detail: String)

    public var description: String {
        switch self {
        case .missingRequired(let k): return "missing required argument '\(k)'"
        case .invalidType(let field, let expected, let got):
            return "invalid argument '\(field)': expected \(expected), got \(got)"
        case .outOfRange(let field, let detail):
            return "argument '\(field)' out of range: \(detail)"
        }
    }
}

/// Validated, coercion-aware boundary reader for LLM tool call arguments.
public struct ToolArguments: Equatable, Sendable {
    public let raw: [String: JSONValue]

    public init(_ raw: [String: JSONValue]) {
        self.raw = raw
    }

    public func requireString(_ key: String) throws -> String {
        guard let v = raw[key] else { throw ToolArgError.missingRequired(key) }
        guard let s = v.coercedString else {
            throw ToolArgError.invalidType(field: key, expected: "string", got: v)
        }
        return s
    }

    public func optionalString(_ key: String) throws -> String? {
        guard let v = raw[key], v != .null else { return nil }
        guard let s = v.coercedString else {
            throw ToolArgError.invalidType(field: key, expected: "string", got: v)
        }
        return s
    }

    public func requireInt(_ key: String) throws -> Int {
        guard let v = raw[key] else { throw ToolArgError.missingRequired(key) }
        guard let i = v.coercedInt else {
            throw ToolArgError.invalidType(field: key, expected: "integer", got: v)
        }
        return i
    }

    public func optionalInt(_ key: String) throws -> Int? {
        guard let v = raw[key], v != .null else { return nil }
        guard let i = v.coercedInt else {
            throw ToolArgError.invalidType(field: key, expected: "integer", got: v)
        }
        return i
    }

    public func requireDouble(_ key: String) throws -> Double {
        guard let v = raw[key] else { throw ToolArgError.missingRequired(key) }
        guard let d = v.coercedDouble else {
            throw ToolArgError.invalidType(field: key, expected: "number", got: v)
        }
        return d
    }

    public func optionalDouble(_ key: String) throws -> Double? {
        guard let v = raw[key], v != .null else { return nil }
        guard let d = v.coercedDouble else {
            throw ToolArgError.invalidType(field: key, expected: "number", got: v)
        }
        return d
    }

    public func optionalBool(_ key: String) throws -> Bool? {
        guard let v = raw[key], v != .null else { return nil }
        guard let b = v.coercedBool else {
            throw ToolArgError.invalidType(field: key, expected: "boolean", got: v)
        }
        return b
    }

    public func requireBool(_ key: String) throws -> Bool {
        guard let v = raw[key] else { throw ToolArgError.missingRequired(key) }
        guard let b = v.coercedBool else {
            throw ToolArgError.invalidType(field: key, expected: "boolean", got: v)
        }
        return b
    }

    public func optionalStringArray(_ key: String) throws -> [String]? {
        guard let v = raw[key], v != .null else { return nil }
        switch v {
        case .array(let items):
            var out: [String] = []
            for item in items {
                guard let s = item.coercedString else {
                    throw ToolArgError.invalidType(field: key, expected: "array of strings", got: v)
                }
                out.append(s)
            }
            return out
        case .string(let single):
            let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]"),
               let data = trimmed.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([String].self, from: data) {
                return parsed
            }
            if trimmed.contains(",") {
                return trimmed.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
            return [trimmed]
        default:
            throw ToolArgError.invalidType(field: key, expected: "array of strings", got: v)
        }
    }
}
