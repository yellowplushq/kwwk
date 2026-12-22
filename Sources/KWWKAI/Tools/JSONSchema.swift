import Foundation

/// Tiny JSONSchema validator covering the subset of the spec actually used by
/// tool parameter schemas: `type`, `properties`, `required`, `items`,
/// `enum`, `anyOf`. Errors are thrown as `JSONSchemaError` so callers can show
/// actionable messages.
public enum JSONSchemaError: Error, Equatable, CustomStringConvertible {
    case typeMismatch(path: String, expected: String, got: String)
    case missingRequired(path: String, key: String)
    case notInEnum(path: String, allowed: [String])
    case noneMatched(path: String)

    public var description: String {
        switch self {
        case .typeMismatch(let p, let e, let g): return "\(p): expected \(e), got \(g)"
        case .missingRequired(let p, let k): return "\(p): missing required property '\(k)'"
        case .notInEnum(let p, let allowed): return "\(p): must be one of \(allowed)"
        case .noneMatched(let p): return "\(p): did not match any variant"
        }
    }
}

public enum JSONSchema {

    /// Validate `value` against the `schema`. Throws on the first violation.
    public static func validate(_ value: JSONValue, against schema: JSONValue, path: String = "$") throws {
        guard case .object(let s) = schema else { return } // Non-object schema is permissive.

        // anyOf
        if case .array(let variants) = s["anyOf"] ?? .null, !variants.isEmpty {
            var lastError: Error?
            for variant in variants {
                do {
                    try validate(value, against: variant, path: path)
                    return
                } catch {
                    lastError = error
                }
            }
            if lastError != nil {
                throw JSONSchemaError.noneMatched(path: path)
            }
        }

        // enum
        if case .array(let choices) = s["enum"] ?? .null, !choices.isEmpty {
            if !choices.contains(value) {
                let rendered = choices.map { Self.describe($0) }
                throw JSONSchemaError.notInEnum(path: path, allowed: rendered)
            }
        }

        // type
        if case .string(let typeName) = s["type"] ?? .null {
            try validateType(value, typeName: typeName, path: path)
        }

        // object properties + required
        if case .object(let obj) = value {
            if case .array(let required) = s["required"] ?? .null {
                for item in required {
                    if case .string(let key) = item, obj[key] == nil {
                        throw JSONSchemaError.missingRequired(path: path, key: key)
                    }
                }
            }
            if case .object(let props) = s["properties"] ?? .null {
                for (key, sub) in props {
                    if let v = obj[key] {
                        try validate(v, against: sub, path: "\(path).\(key)")
                    }
                }
            }
        }

        // array items
        if case .array(let arr) = value, let itemsSchema = s["items"] {
            for (i, item) in arr.enumerated() {
                try validate(item, against: itemsSchema, path: "\(path)[\(i)]")
            }
        }
    }

    private static func validateType(_ value: JSONValue, typeName: String, path: String) throws {
        let actual = Self.describe(value)
        let ok: Bool
        switch typeName {
        case "string": ok = { if case .string = value { return true } else { return false } }()
        case "integer": ok = { if case .int = value { return true } else { return false } }()
        case "number": ok = { if case .int = value { return true }
                               if case .double = value { return true }
                               return false }()
        case "boolean": ok = { if case .bool = value { return true } else { return false } }()
        case "array": ok = { if case .array = value { return true } else { return false } }()
        case "object": ok = { if case .object = value { return true } else { return false } }()
        case "null": ok = { if case .null = value { return true } else { return false } }()
        default: ok = true
        }
        if !ok {
            throw JSONSchemaError.typeMismatch(path: path, expected: typeName, got: actual)
        }
    }

    /// Validate `value` against `schema`, collecting every violation rather
    /// than stopping at the first error. Keys are traversed in sorted order
    /// so diagnostics are deterministic.
    public static func validateAll(_ value: JSONValue, against schema: JSONValue, path: String = "$") -> [JSONSchemaError] {
        var errors: [JSONSchemaError] = []
        collectErrors(value, against: schema, path: path, into: &errors)
        return errors
    }

    private static func collectErrors(
        _ value: JSONValue,
        against schema: JSONValue,
        path: String,
        into errors: inout [JSONSchemaError]
    ) {
        guard case .object(let s) = schema else { return }

        // anyOf
        if case .array(let variants) = s["anyOf"] ?? .null, !variants.isEmpty {
            let matched = variants.contains { validateAll(value, against: $0, path: path).isEmpty }
            if !matched {
                errors.append(.noneMatched(path: path))
                return
            }
        }

        // enum
        if case .array(let choices) = s["enum"] ?? .null, !choices.isEmpty {
            if !choices.contains(value) {
                let rendered = choices.map { Self.describe($0) }
                errors.append(.notInEnum(path: path, allowed: rendered))
            }
        }

        // type
        if case .string(let typeName) = s["type"] ?? .null {
            do {
                try validateType(value, typeName: typeName, path: path)
            } catch let schemaError as JSONSchemaError {
                errors.append(schemaError)
                return
            } catch {
                return
            }
        }

        // object properties + required
        if case .object(let obj) = value {
            if case .array(let required) = s["required"] ?? .null {
                for item in required {
                    if case .string(let key) = item, obj[key] == nil {
                        errors.append(.missingRequired(path: path, key: key))
                    }
                }
            }
            if case .object(let props) = s["properties"] ?? .null {
                for key in props.keys.sorted() {
                    if let sub = props[key], let v = obj[key] {
                        collectErrors(v, against: sub, path: "\(path).\(key)", into: &errors)
                    }
                }
            }
        }

        // array items
        if case .array(let arr) = value, let itemsSchema = s["items"] {
            for (i, item) in arr.enumerated() {
                collectErrors(item, against: itemsSchema, path: "\(path)[\(i)]", into: &errors)
            }
        }
    }

    /// Compact one-line summary of an object parameter schema listing required
    /// and optional fields with their types (and short enum choices).
    public static func parameterSummary(for schema: JSONValue) -> String? {
        guard case .object(let s) = schema else { return nil }
        let props: [String: JSONValue]
        if case .object(let p) = s["properties"] ?? .null {
            props = p
        } else {
            props = [:]
        }
        var requiredOrdered: [String] = []
        var requiredSet: Set<String> = []
        if case .array(let req) = s["required"] ?? .null {
            for item in req {
                if case .string(let key) = item, requiredSet.insert(key).inserted {
                    requiredOrdered.append(key)
                }
            }
        }
        let optionalOrdered = props.keys.filter { !requiredSet.contains($0) }.sorted()
        guard !requiredOrdered.isEmpty || !optionalOrdered.isEmpty else { return nil }

        func formatField(_ key: String) -> String {
            let typeText = compactTypeDescription(props[key] ?? .null)
            return "\(key) (\(typeText))"
        }

        var parts: [String] = []
        if !requiredOrdered.isEmpty {
            parts.append("required: " + requiredOrdered.map(formatField).joined(separator: ", "))
        }
        if !optionalOrdered.isEmpty {
            parts.append("optional: " + optionalOrdered.map(formatField).joined(separator: ", "))
        }
        return "Parameters — " + parts.joined(separator: "; ")
    }

    /// Format one or more schema validation errors together with a compact
    /// parameter summary so callers can fix every invalid/missing field in one retry.
    public static func formatValidationErrors(
        _ errors: [JSONSchemaError],
        schema: JSONValue
    ) -> String {
        let issuesText: String
        if errors.count == 1, let only = errors.first {
            issuesText = only.description
        } else {
            issuesText = "\(errors.count) validation errors: "
                + errors.map(\.description).joined(separator: "; ")
        }
        if let summary = parameterSummary(for: schema) {
            return "\(issuesText). \(summary)"
        }
        return issuesText
    }

    /// Rank likely intended tool names from `candidates` for a misspelled or
    /// partial `query`, combining edit distance with token/substring overlap.
    public static func closestToolNames(
        for query: String,
        in candidates: [String],
        limit: Int = 3
    ) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, !candidates.isEmpty, limit > 0 else { return [] }
        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0).inserted }
        let needleTokens = Set(needle.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))

        let scored: [(name: String, score: Double)] = unique.compactMap { candidate in
            let lower = candidate.lowercased()
            if lower == needle { return (candidate, 1.0) }
            let dist = levenshteinDistance(needle, lower)
            let maxLen = max(needle.count, lower.count)
            let editSim = maxLen > 0 ? 1.0 - (Double(dist) / Double(maxLen)) : 0.0
            let substringBoost: Double = (lower.contains(needle) || needle.contains(lower)) ? 0.25 : 0.0
            let candTokens = Set(lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            let sharedTokens = needleTokens.intersection(candTokens).count
            let unionTokens = needleTokens.union(candTokens).count
            let tokenSim = unionTokens > 0 ? Double(sharedTokens) / Double(unionTokens) : 0.0
            let score = max(editSim + substringBoost, tokenSim * 0.9 + substringBoost)
            let maxAllowedEdit = max(2, maxLen / 2)
            let passes = dist <= maxAllowedEdit || substringBoost > 0 || sharedTokens > 0
            return (passes && score >= 0.4) ? (candidate, score) : nil
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.name < rhs.name
            }
            .prefix(limit)
            .map(\.name)
    }

    private static func compactTypeDescription(_ schema: JSONValue) -> String {
        guard case .object(let obj) = schema else { return "any" }
        if case .array(let choices) = obj["enum"] ?? .null, !choices.isEmpty, choices.count <= 6 {
            let rendered = choices.map { Self.describe($0) }.joined(separator: " | ")
            if rendered.count <= 64 { return rendered }
        }
        if case .string(let typeName) = obj["type"] ?? .null {
            if typeName == "array", let items = obj["items"] {
                return "array<\(compactTypeDescription(items))>"
            }
            return typeName
        }
        if case .array(let variants) = obj["anyOf"] ?? .null, !variants.isEmpty {
            return variants.map { compactTypeDescription($0) }.joined(separator: " | ")
        }
        return "any"
    }

    private static func levenshteinDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost
                )
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    public static func describe(_ v: JSONValue) -> String {
        switch v {
        case .null: return "null"
        case .bool: return "boolean"
        case .int: return "integer"
        case .double: return "number"
        case .string(let s): return "\"\(s)\""
        case .array: return "array"
        case .object: return "object"
        }
    }
}
