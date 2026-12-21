import Foundation

/// A JSON Schema engine the SDK can use to check tool arguments and results.
///
/// The SDK carries schemas as ``Value`` and ships no engine. Pass a conforming
/// type to `Server.init(schemaValidator:)` or `Client.init(schemaValidator:)`
/// to turn validation on.
///
/// A conforming engine:
/// - treats a schema without `$schema` as JSON Schema 2020-12, and throws
///   ``JSONSchemaValidationError/Code/unsupportedDialect`` for a dialect it
///   does not support;
/// - ignores keywords it does not know, such as `x-mcp-header`, as 2020-12
///   requires for unknown keywords;
/// - never fetches a `$ref` from the network on its own, and throws
///   ``JSONSchemaValidationError/Code/unresolvedReference`` for a reference
///   it cannot resolve, instead of treating it as permissive (SEP-2106);
/// - bounds its work on compiling and on validating, and throws
///   ``JSONSchemaValidationError/Code/limitExceeded`` past those bounds.
public protocol JSONSchemaValidator: Sendable {
    /// Prepares a schema once, so that each later check reuses it.
    ///
    /// - Throws: ``JSONSchemaValidationError`` when the schema cannot be used.
    func compile(_ schema: Value) throws -> any CompiledJSONSchema
}

/// A schema prepared by a ``JSONSchemaValidator``.
public protocol CompiledJSONSchema: Sendable {
    /// Checks one instance. An instance that does not conform is a result,
    /// not an error.
    ///
    /// - Throws: ``JSONSchemaValidationError`` when the check cannot finish,
    ///   for example because a work limit is reached.
    func validate(_ instance: Value) throws -> JSONSchemaValidationResult
}

/// The verdict of one schema check.
public struct JSONSchemaValidationResult: Hashable, Sendable {
    /// One reason an instance does not conform.
    public struct Issue: Hashable, Sendable {
        /// JSON Pointer to the failing part of the instance.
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

    /// Whether the instance conforms.
    public var isValid: Bool
    /// Why it does not conform; may be empty.
    public var issues: [Issue]

    /// Creates a verdict.
    public init(isValid: Bool, issues: [Issue] = []) {
        self.isValid = isValid
        self.issues = issues
    }

    /// A conforming instance.
    public static let valid = JSONSchemaValidationResult(isValid: true)
}

/// A schema that cannot be used, or a check that cannot finish.
public struct JSONSchemaValidationError: Error, Hashable, Sendable, CustomStringConvertible {
    /// What went wrong. Open type: new codes can appear in minor releases.
    public struct Code: Hashable, Sendable, CustomStringConvertible {
        /// The raw code.
        public let rawValue: String
        /// Creates a code.
        public init(_ rawValue: String) { self.rawValue = rawValue }
        /// `$schema` names a dialect the engine does not support.
        public static let unsupportedDialect = Code("unsupportedDialect")
        /// The schema is not valid in its dialect.
        public static let invalidSchema = Code("invalidSchema")
        /// A `$ref` cannot be resolved without fetching it.
        public static let unresolvedReference = Code("unresolvedReference")
        /// A bound on the engine's work was reached.
        public static let limitExceeded = Code("limitExceeded")
        public var description: String { rawValue }
    }

    /// What went wrong.
    public var code: Code
    /// Details, for people.
    public var message: String

    /// Creates an error.
    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code): \(message)" }
}

/// The compiled schemas of one tool, or why they could not be compiled.
struct ToolSchemaChecks: Sendable {
    let input: Swift.Result<any CompiledJSONSchema, JSONSchemaValidationError>
    let output: Swift.Result<any CompiledJSONSchema, JSONSchemaValidationError>?

    init(tool: Tool, validator: any JSONSchemaValidator) {
        input = Self.compile(tool.inputSchema, validator)
        output = tool.outputSchema.map { Self.compile($0, validator) }
    }

    private static func compile(
        _ schema: Value, _ validator: any JSONSchemaValidator
    ) -> Swift.Result<any CompiledJSONSchema, JSONSchemaValidationError> {
        do {
            return .success(try validator.compile(schema))
        } catch let error as JSONSchemaValidationError {
            return .failure(error)
        } catch {
            return .failure(.init(.invalidSchema, "\(error)"))
        }
    }

    /// `nil` when the arguments conform, else the message of the tool error.
    func checkArguments(_ arguments: [String: Value]?, tool: String) -> String? {
        check(.object(arguments ?? [:]), against: input, what: "arguments", tool: tool)
    }

    /// `nil` when the result may be returned, else the message of the tool error.
    func checkResult(_ result: CallTool.Result, tool: String) -> String? {
        guard let output, result.resultType == .complete, !result.isError else { return nil }
        guard let structured = result.structuredContent else {
            return "Tool '\(MCPRequestHeaders.sanitized(tool))' has an output schema but returned no structured content."
        }
        return check(structured, against: output, what: "structured content", tool: tool)
    }

    private func check(
        _ instance: Value,
        against schema: Swift.Result<any CompiledJSONSchema, JSONSchemaValidationError>,
        what: String,
        tool: String
    ) -> String? {
        let name = MCPRequestHeaders.sanitized(tool)
        do {
            let verdict = try schema.get().validate(instance)
            guard !verdict.isValid else { return nil }
            let shown = verdict.issues.prefix(5).map {
                "\(MCPRequestHeaders.sanitized($0.instanceLocation.isEmpty ? "/" : $0.instanceLocation)): \(MCPRequestHeaders.sanitized($0.message))"
            }
            let more = verdict.issues.count > shown.count ? " (\(verdict.issues.count - shown.count) more)" : ""
            return "Invalid \(what) for tool '\(name)': " + shown.joined(separator: "; ") + more
        } catch let error as JSONSchemaValidationError {
            return "The \(what) of tool '\(name)' could not be validated (\(error.code))."
        } catch {
            return "The \(what) of tool '\(name)' could not be validated."
        }
    }
}
