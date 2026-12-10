import Foundation
@testable import CrowCore

/// Just enough JSON Schema 2020-12 to check values against the runtime
/// contract's `schema.json` in Swift, so the fixtures are validated on every
/// CI lane, not only by the sidecar's Node tests (CROW-1613).
///
/// It knows the keywords `schema.json` uses. Any other keyword is reported as
/// an error, so a schema change it can't follow fails loudly instead of
/// passing a document by ignoring a rule.
struct AgentRuntimeSchemaValidator {
    let root: AgentRuntimeJSON

    private static let annotations: Set<String> = ["$schema", "$id", "title", "description", "$defs"]

    /// Every way `value` breaks the schema, or the named `$defs` entry; empty
    /// when it conforms.
    func errors(_ value: AgentRuntimeJSON, against definition: String? = nil) -> [String] {
        var found: [String] = []
        let schema = definition.map { self.definition($0) } ?? root
        validate(value, schema, at: "$", into: &found)
        return found
    }

    /// The `properties` names of a `$defs` entry.
    func propertyNames(of definition: String) -> Set<String> {
        guard case .object(let properties) = self.definition(definition)["properties"] else { return [] }
        return Set(properties.keys)
    }

    func definition(_ name: String) -> AgentRuntimeJSON {
        root["$defs"]?[name] ?? .bool(false)
    }

    private func resolve(_ reference: String) -> AgentRuntimeJSON {
        let prefix = "#/$defs/"
        guard reference.hasPrefix(prefix) else { return .bool(false) }
        return definition(String(reference.dropFirst(prefix.count)))
    }

    private func conforms(_ value: AgentRuntimeJSON, _ schema: AgentRuntimeJSON) -> Bool {
        var found: [String] = []
        validate(value, schema, at: "$", into: &found)
        return found.isEmpty
    }

    private func validate(
        _ value: AgentRuntimeJSON, _ schema: AgentRuntimeJSON, at path: String, into errors: inout [String]
    ) {
        if case .bool(let allowed) = schema {
            if !allowed { errors.append("\(path): nothing is allowed here") }
            return
        }
        guard case .object(let keywords) = schema else {
            errors.append("\(path): the schema is not an object")
            return
        }
        for (keyword, rule) in keywords {
            if Self.annotations.contains(keyword) || keyword == "then" { continue }
            switch keyword {
            case "$ref":
                validate(value, resolve(rule.stringValue ?? ""), at: path, into: &errors)
            case "type":
                if !Self.hasType(value, rule.stringValue ?? "") {
                    errors.append("\(path): not of type \(rule.stringValue ?? "?")")
                }
            case "enum":
                if case .array(let allowed) = rule, !allowed.contains(value) {
                    errors.append("\(path): \(value) is not in the enum")
                }
            case "const":
                if value != rule { errors.append("\(path): \(value) is not \(rule)") }
            case "required":
                guard case .object(let fields) = value, case .array(let names) = rule else { continue }
                for name in names.compactMap(\.stringValue) where fields[name] == nil {
                    errors.append("\(path): missing \(name)")
                }
            case "properties":
                guard case .object(let fields) = value, case .object(let schemas) = rule else { continue }
                for (name, fieldSchema) in schemas {
                    if let field = fields[name] { validate(field, fieldSchema, at: "\(path).\(name)", into: &errors) }
                }
            case "additionalProperties":
                guard case .object(let fields) = value else { continue }
                let known: Set<String>
                if case .object(let schemas) = keywords["properties"] { known = Set(schemas.keys) } else { known = [] }
                for (name, field) in fields where !known.contains(name) {
                    validate(field, rule, at: "\(path).\(name)", into: &errors)
                }
            case "minProperties":
                if case .object(let fields) = value, case .number(let minimum) = rule, Double(fields.count) < minimum {
                    errors.append("\(path): fewer than \(Int(minimum)) properties")
                }
            case "items":
                guard case .array(let elements) = value else { continue }
                for (index, element) in elements.enumerated() {
                    validate(element, rule, at: "\(path)[\(index)]", into: &errors)
                }
            case "minItems", "maxItems":
                guard case .array(let elements) = value, case .number(let bound) = rule else { continue }
                let count = Double(elements.count)
                if keyword == "minItems" ? count < bound : count > bound {
                    errors.append("\(path): \(elements.count) items break \(keyword) \(Int(bound))")
                }
            case "uniqueItems":
                if case .array(let elements) = value, rule == .bool(true), Set(elements).count != elements.count {
                    errors.append("\(path): items are not unique")
                }
            case "allOf":
                guard case .array(let schemas) = rule else { continue }
                for sub in schemas { validate(value, sub, at: path, into: &errors) }
            case "oneOf":
                guard case .array(let schemas) = rule else { continue }
                let matches = schemas.filter { conforms(value, $0) }.count
                if matches != 1 { errors.append("\(path): matches \(matches) of oneOf, not 1") }
            case "if":
                if conforms(value, rule), let then = keywords["then"] {
                    validate(value, then, at: path, into: &errors)
                }
            case "pattern":
                guard case .string(let text) = value, let pattern = rule.stringValue else { continue }
                let regex = try? NSRegularExpression(pattern: pattern)
                let range = NSRange(text.startIndex..., in: text)
                if regex?.firstMatch(in: text, range: range) == nil {
                    errors.append("\(path): \"\(text)\" does not match \(pattern)")
                }
            case "minLength", "maxLength":
                guard case .string(let text) = value, case .number(let bound) = rule else { continue }
                let length = Double(text.unicodeScalars.count)
                if keyword == "minLength" ? length < bound : length > bound {
                    errors.append("\(path): length \(Int(length)) breaks \(keyword) \(Int(bound))")
                }
            case "minimum", "maximum":
                guard case .number(let number) = value, case .number(let bound) = rule else { continue }
                if keyword == "minimum" ? number < bound : number > bound {
                    errors.append("\(path): \(number) breaks \(keyword) \(bound)")
                }
            default:
                errors.append("\(path): the validator does not know the keyword \(keyword)")
            }
        }
    }

    private static func hasType(_ value: AgentRuntimeJSON, _ type: String) -> Bool {
        switch (type, value) {
        case ("object", .object), ("array", .array), ("string", .string),
             ("boolean", .bool), ("null", .null), ("number", .number):
            return true
        case ("integer", .number(let number)):
            return number == number.rounded()
        default:
            return false
        }
    }
}
