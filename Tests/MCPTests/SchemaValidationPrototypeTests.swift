import Foundation
import Testing

@testable import MCP

/// A deliberately tiny engine for tests: `type`, `properties`, `required`, local `$ref`.
private struct TinyEngine: JSONSchemaValidator {
    struct Compiled: CompiledJSONSchema {
        let root: Value
        func validate(_ instance: Value) throws -> JSONSchemaValidationResult {
            var issues: [JSONSchemaValidationResult.Issue] = []
            try check(instance, root, "", "", &issues, depth: 0)
            return .init(isValid: issues.isEmpty, issues: issues)
        }
        func check(_ v: Value, _ s: Value, _ at: String, _ kw: String,
                   _ issues: inout [JSONSchemaValidationResult.Issue], depth: Int) throws {
            guard depth < 32 else { throw JSONSchemaValidationError(.limitExceeded, "too deep") }
            guard let s = s.objectValue else { return }
            if let ref = s["$ref"]?.stringValue {
                let name = String(ref.dropFirst("#/$defs/".count))
                guard let target = root.objectValue?["$defs"]?.objectValue?[name] else {
                    throw JSONSchemaValidationError(.unresolvedReference, ref)
                }
                try check(v, target, at, kw + "/$ref", &issues, depth: depth + 1)
            }
            if let type = s["type"]?.stringValue {
                let ok: Bool = switch (type, v) {
                case ("object", .object), ("array", .array), ("string", .string), ("boolean", .bool),
                     ("integer", .int), ("number", .int), ("number", .double), ("null", .null): true
                default: false
                }
                if !ok { issues.append(.init(instanceLocation: at, keywordLocation: kw + "/type", message: "expected \(type)")) }
            }
            if let object = v.objectValue {
                for case .string(let key) in s["required"]?.arrayValue ?? [] where object[key] == nil {
                    issues.append(.init(instanceLocation: at, keywordLocation: kw + "/required", message: "missing \(key)"))
                }
                for (key, sub) in s["properties"]?.objectValue ?? [:] {
                    if let child = object[key] {
                        try check(child, sub, at + "/" + key, kw + "/properties/" + key, &issues, depth: depth + 1)
                    }
                }
            }
        }
    }
    func compile(_ schema: Value) throws -> any CompiledJSONSchema {
        if let dialect = schema.objectValue?["$schema"]?.stringValue,
            dialect != "https://json-schema.org/draft/2020-12/schema"
        {
            throw JSONSchemaValidationError(.unsupportedDialect, dialect)
        }
        if case .string(let ref)? = schema.objectValue?["$ref"], !ref.hasPrefix("#") {
            throw JSONSchemaValidationError(.unresolvedReference, ref)
        }
        return Compiled(root: schema)
    }
}

private let addTool = Tool(
    name: "add",
    inputSchema: ["type": "object", "properties": ["a": ["type": "integer"], "b": ["type": "integer"]], "required": ["a", "b"]],
    outputSchema: ["type": "object", "properties": ["sum": ["type": "integer"]], "required": ["sum"]])

private func call(_ server: Server, _ name: String, _ args: [String: Value]) async throws -> CallTool.Result {
    try await server.callRegisteredTool(.init(name: name, arguments: args), context: .init(requestID: 1, method: CallTool.name))
}

@Suite("Schema validation prototype")
struct SchemaValidationPrototypeTests {
    @Test func validCallPasses() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        await server.addTool(addTool) { args, _ in
            .structured(["sum": .int((args["a"]?.intValue ?? 0) + (args["b"]?.intValue ?? 0))])
        }
        let result = try await call(server, "add", ["a": 1, "b": 2])
        #expect(!result.isError)
        #expect(result.structuredContent == ["sum": 3])
    }

    @Test func invalidArgumentsBecomeToolErrorAndHandlerDoesNotRun() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        let ran = Locked(false)
        await server.addTool(addTool) { _, _ in ran.withLock { $0 = true }; return .structured(["sum": 0]) }
        let result = try await call(server, "add", ["a": "x"])
        #expect(result.isError)
        print("PROTO input error:", result.content)
        #expect(ran.withLock { $0 } == false)
    }

    @Test func typedOverloadValidatesBeforeDecoding() async throws {
        struct Args: Decodable, Sendable { let a: Int; let b: Int }
        struct Out: Encodable, Sendable { let sum: Int }
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        await server.addTool(addTool, arguments: Args.self, output: Out.self) { a, _ in Out(sum: a.a + a.b) }
        let bad = try await call(server, "add", ["a": 1])
        #expect(bad.isError)
        print("PROTO typed input error:", bad.content)
        let good = try await call(server, "add", ["a": 1, "b": 1])
        #expect(good.structuredContent == ["sum": 2])
    }

    @Test func badOutputBecomesToolError() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        await server.addTool(addTool) { _, _ in .structured(["sum": "three"]) }
        let wrongType = try await call(server, "add", ["a": 1, "b": 2])
        #expect(wrongType.isError)
        print("PROTO output error:", wrongType.content)
        await server.addTool(addTool) { _, _ in .text("no structured content") }
        let missing = try await call(server, "add", ["a": 1, "b": 2])
        #expect(missing.isError)
        await server.addTool(addTool) { _, _ in .error("tool failed") }
        let toolError = try await call(server, "add", ["a": 1, "b": 2])
        #expect(toolError.content == [.text("tool failed")])
    }

    @Test func unusableSchemaFailsClosed() async throws {
        let server = Server(name: "s", version: "1", schemaValidator: TinyEngine())
        let remote = Tool(name: "remote", inputSchema: ["$ref": "https://example.com/schema.json"])
        await server.addTool(remote) { _, _ in .text("must not run") }
        let result = try await call(server, "remote", [:])
        #expect(result.isError)
        print("PROTO unusable:", result.content)
        let draft7 = Tool(name: "d7", inputSchema: ["$schema": "http://json-schema.org/draft-07/schema#", "type": "object"])
        await server.addTool(draft7) { _, _ in .text("must not run") }
        #expect(try await call(server, "d7", [:]).isError)
    }

    @Test func withoutValidatorNothingChanges() async throws {
        let server = Server(name: "s", version: "1")
        await server.addTool(addTool) { _, _ in .structured(["sum": "three"]) }
        let result = try await call(server, "add", ["a": "x"])
        #expect(!result.isError)
    }

    @Test func taskResultIsCheckedWhenTheTaskFinishes() async throws {
        let server = Server(info: .init(name: "s", version: "1"), schemaValidator: TinyEngine())
        await server.serveTasks()
        var tool = addTool
        tool.execution = .taskRequired
        await server.addTool(tool) { _, context in
            try await context.runAsTask { _ in .structured(["sum": "three"]) }
        }
        let (ct, st) = InMemoryTransport.makePair()
        try await server.start(transport: st)
        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(
                protocolMode: .stateless(version: Version.v2026_07_28),
                tasks: .init(minimumPollInterval: .milliseconds(5))))
        try await client.connect(transport: ct)
        defer { Task { await client.disconnect(); await server.stop() } }
        let submission = try await client.submitToolCall(name: "add", arguments: ["a": 1, "b": 2])
        guard case .task(let handle) = submission else {
            Issue.record("expected a task, got \(submission)")
            return
        }
        let result = try await handle.result()
        #expect(result.isError)
        print("PROTO task output error:", result.content)
    }
}
