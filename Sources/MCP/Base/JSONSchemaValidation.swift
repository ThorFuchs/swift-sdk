import Foundation

/// A JSON Schema engine the SDK can use to check tool arguments and results.
///
/// The SDK carries schemas as ``Value`` and ships no engine. Pass a conforming
/// type to `Server.init(schemaValidator:)` to turn validation on.
///
/// A conforming engine:
/// - treats a schema without `$schema` as JSON Schema 2020-12, and throws
///   ``JSONSchemaValidationError/Reason/unsupportedDialect`` for a dialect it
///   does not support;
/// - accepts boolean schemas (`true`, `false`) and ignores keywords it does not
///   know, such as `x-mcp-header`, as 2020-12 requires;
/// - compares numbers by value (`1` and `1.0` are equal, and `1.0` is an
///   integer); integers beyond `Int` reach it as `Double`;
/// - never fetches a `$ref` on its own, and throws
///   ``JSONSchemaValidationError/Reason/unresolvedReference`` for one it
///   cannot resolve offline, instead of treating it as permissive (SEP-2106);
/// - bounds its work, compiling and validating, and throws
///   ``JSONSchemaValidationError/Reason/limitExceeded`` past its bounds.
///
/// Before calling ``compile(_:)``, the SDK itself refuses schemas with a
/// `$ref` outside the document and schemas nested deeper than
/// ``JSONSchemaValidationError/maximumSchemaDepth``.
public protocol JSONSchemaValidator: Sendable {
    /// Prepares a schema once, so that each later check reuses it.
    func compile(_ schema: Value) throws(JSONSchemaValidationError) -> any CompiledJSONSchema
}

/// A schema prepared by a ``JSONSchemaValidator``.
public protocol CompiledJSONSchema: Sendable {
    /// Checks one instance. An instance that does not conform is a result,
    /// not an error; this throws only when the check cannot finish.
    func validate(_ instance: Value) throws(JSONSchemaValidationError) -> JSONSchemaValidationResult
}

/// The verdict of one schema check.
public struct JSONSchemaValidationResult: Hashable, Sendable {
    /// One reason an instance does not conform.
    public struct Issue: Hashable, Sendable {
        /// JSON Pointer to the failing part of the instance (`""` for the whole instance).
        public var instanceLocation: String
        /// JSON Pointer to the failing keyword in the schema.
        public var keywordLocation: String
        /// A short description, for people.
        public var message: String

        /// Creates an issue.
        public init(instanceLocation: String, keywordLocation: String, message: String) {
            self.instanceLocation = instanceLocation
            self.keywordLocation = keywordLocation
            self.message = message
        }
    }

    /// Why the instance does not conform; empty when it conforms.
    public var issues: [Issue]
    /// Whether the instance conforms.
    public var isValid: Bool { issues.isEmpty }

    /// Creates a verdict. An invalid verdict has at least one issue.
    public init(issues: [Issue] = []) {
        self.issues = issues
    }

    /// A conforming instance.
    public static let valid = JSONSchemaValidationResult()
}

/// A schema that cannot be used, or a check that cannot finish.
public struct JSONSchemaValidationError: Error, Hashable, Sendable, CustomStringConvertible {
    /// What went wrong.
    ///
    /// Open to new values in minor releases; a `switch` needs a `default`.
    public struct Reason: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public var description: String { rawValue }
        /// `$schema` names a dialect the engine does not support.
        public static let unsupportedDialect = Reason(rawValue: "unsupportedDialect")
        /// The schema is not valid in its dialect.
        public static let invalidSchema = Reason(rawValue: "invalidSchema")
        /// A `$ref` cannot be resolved without fetching it.
        public static let unresolvedReference = Reason(rawValue: "unresolvedReference")
        /// A bound on the work was reached.
        public static let limitExceeded = Reason(rawValue: "limitExceeded")
    }

    /// How deeply the SDK lets subschemas nest before it refuses a schema.
    public static let maximumSchemaDepth = 64

    /// What went wrong.
    public var reason: Reason
    /// Details, for people.
    public var message: String

    /// Creates an error.
    public init(_ reason: Reason, _ message: String) {
        self.reason = reason
        self.message = message
    }

    public var description: String { "\(reason): \(message)" }
}

// MARK: - SDK-side checks

enum SchemaPrecheck {
    /// Values of these keywords are data, not subschemas, so a `$ref` key inside them is not a reference.
    private static let dataKeywords: Set<String> = ["const", "enum", "default", "examples"]
    private static let maximumNodes = 100_000

    /// Refuses, before any engine sees it, a schema that references something outside
    /// the document or nests too deeply. A `$ref` must be a fragment (`#...`) or name
    /// an `$id` declared in the document.
    static func check(_ schema: Value) throws(JSONSchemaValidationError) {
        var ids: Set<String> = []
        var refs: [String] = []
        var stack: [(Value, Int)] = [(schema, 0)]
        var nodes = 0
        while let (value, depth) = stack.popLast() {
            nodes += 1
            guard nodes <= maximumNodes else {
                throw JSONSchemaValidationError(.limitExceeded, "the schema has more than \(maximumNodes) nodes")
            }
            guard depth <= JSONSchemaValidationError.maximumSchemaDepth else {
                throw JSONSchemaValidationError(
                    .limitExceeded, "the schema nests deeper than \(JSONSchemaValidationError.maximumSchemaDepth)")
            }
            switch value {
            case .object(let object):
                if case .string(let id)? = object["$id"] { ids.insert(id.split(separator: "#", maxSplits: 1).first.map(String.init) ?? id) }
                if case .string(let ref)? = object["$ref"] { refs.append(ref) }
                if case .string(let ref)? = object["$dynamicRef"] { refs.append(ref) }
                for (key, child) in object where !dataKeywords.contains(key) {
                    stack.append((child, depth + 1))
                }
            case .array(let array):
                for child in array { stack.append((child, depth + 1)) }
            default:
                break
            }
        }
        for ref in refs where !ref.hasPrefix("#") {
            let document = ref.split(separator: "#", maxSplits: 1).first.map(String.init) ?? ref
            guard ids.contains(document) else {
                throw JSONSchemaValidationError(.unresolvedReference, "$ref outside the document")
            }
        }
    }
}

/// The compiled schemas of one tool, or why they could not be compiled.
struct ToolSchemaChecks: Sendable {
    let input: Swift.Result<any CompiledJSONSchema, JSONSchemaValidationError>
    let output: Swift.Result<any CompiledJSONSchema, JSONSchemaValidationError>?
    /// Whether the output schema can only be met by an object (`"type": "object"`).
    let outputIsObject: Bool

    init(tool: Tool, validator: any JSONSchemaValidator) {
        input = Self.compile(tool.inputSchema, validator)
        output = tool.outputSchema.map { Self.compile($0, validator) }
        outputIsObject = tool.outputSchema?.objectValue?["type"] == "object"
    }

    private static func compile(
        _ schema: Value, _ validator: any JSONSchemaValidator
    ) -> Swift.Result<any CompiledJSONSchema, JSONSchemaValidationError> {
        Swift.Result { () throws(JSONSchemaValidationError) in
            try SchemaPrecheck.check(schema)
            return try validator.compile(schema)
        }
    }

    /// The first schema that cannot be used, if any.
    var unusable: (kind: String, error: JSONSchemaValidationError)? {
        if case .failure(let error) = input { return ("input", error) }
        if case .failure(let error)? = output { return ("output", error) }
        return nil
    }

    /// Text shown to the model: control characters dropped, length capped.
    static func modelText(_ text: String, limit: Int = 200) -> String {
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isNoncharacterCodePoint && !(0...0x1F).contains($0.value) && $0.value != 0x7F }))
        return kept.count > limit ? String(kept.prefix(limit)) + "..." : kept
    }

    /// `nil` when the call may run, else the message of the tool error.
    func checkArguments(_ arguments: [String: Value]?, tool: String) -> String? {
        let name = Self.modelText(tool, limit: 128)
        if let (kind, error) = unusable {
            return "Tool '\(name)' cannot be called: its \(kind) schema cannot be used (\(error.reason))."
        }
        do throws(JSONSchemaValidationError) {
            let verdict = try input.get().validate(.object(arguments ?? [:]))
            guard !verdict.isValid else { return nil }
            let shown = verdict.issues.prefix(5).map {
                "\(Self.modelText($0.instanceLocation.isEmpty ? "/" : $0.instanceLocation, limit: 120)): \(Self.modelText($0.message))"
            }
            let more = verdict.issues.count > shown.count ? " (\(verdict.issues.count - shown.count) more)" : ""
            return "Invalid arguments for tool '\(name)': " + shown.joined(separator: "; ") + more
        } catch {
            return "The arguments of tool '\(name)' could not be validated (\(error.reason))."
        }
    }

    /// The issues of a result that must not be returned, else `nil`.
    ///
    /// At revisions where `structuredContent` must be an object, a result without it
    /// passes unless the output schema requires an object.
    func checkResult(_ result: CallTool.Result, objectOnly: Bool) -> [String]? {
        guard let output, result.resultType == .complete, !result.isError else { return nil }
        guard let structured = result.structuredContent else {
            if objectOnly && !outputIsObject { return nil }
            return ["no structured content"]
        }
        do throws(JSONSchemaValidationError) {
            let verdict = try output.get().validate(structured)
            return verdict.isValid ? nil : verdict.issues.map { "\($0.instanceLocation.isEmpty ? "/" : $0.instanceLocation): \($0.message)" }
        } catch {
            return ["could not be validated (\(error))"]
        }
    }
}
