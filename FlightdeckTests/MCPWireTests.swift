import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: the JSON-RPC wire for the `flightdeck`
/// MCP server (rows T2, T5, T7, T16, T17). Pure. The same behaviour through
/// the production router is in `MCPToolRouterTests`.
///
/// Expected codes are JSON-RPC 2.0's: -32700 parse error, -32600 invalid
/// request. Measured decoder facts (plan M17): trailing junk throws, `{}{}`
/// throws, a trailing newline is accepted, a duplicate key keeps the first.
@Suite("MCPWire")
struct MCPWireTests {
    private func parse(_ text: String) -> MCPParseOutcome {
        MCPWire.parse(Data(text.utf8))
    }

    /// A request with a number id and no params.
    ///
    /// Production edit that makes this fail: drop the id, or read the id
    /// as a string.
    @Test func aRequestParsesWithItsIdAndMethod() {
        #expect(parse(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#) == .request(id: .number(1), method: "tools/list", params: nil))
        #expect(parse("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n") == .request(id: .number(1), method: "tools/list", params: nil), "a trailing newline is accepted (M17)")
    }

    /// A string id and a params object: the params come back as JSON that
    /// decodes to the same object.
    ///
    /// Production edit that makes this fail: lose params; coerce the id.
    @Test func aRequestCarriesItsParams() throws {
        let outcome = parse(#"{"jsonrpc":"2.0","id":"abc","method":"tools/call","params":{"name":"send_message","arguments":{"body":"hi"}}}"#)
        guard case .request(let id, let method, let params) = outcome else {
            Issue.record("expected .request, got \(outcome)")
            return
        }
        #expect(id == .string("abc"))
        #expect(method == "tools/call")
        struct Params: Decodable { let name: String; let arguments: [String: String] }
        let decoded = try JSONDecoder().decode(Params.self, from: try #require(params, "params were dropped"))
        #expect(decoded.name == "send_message")
        #expect(decoded.arguments == ["body": "hi"])
    }

    /// **Row T5's parse half.** No `id` is a notification.
    ///
    /// Production edit that makes this fail: treat a missing id as id 0.
    @Test func aMessageWithNoIdIsANotification() {
        #expect(parse(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == .notification(method: "notifications/initialized"))
    }

    /// **Row T7, the parser's trailing-junk rows.** Not JSON at all: -32700
    /// for trailing junk, two concatenated objects, an empty body, and a
    /// truncated object.
    ///
    /// Production edit that makes this fail: a prefix parse (accepts the
    /// junk and `{}{}`), or `JSONSerialization` with fragments allowed.
    @Test func mcpParserRejectsUnparseableBodiesAsParseErrors() {
        let valid = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        for body in [valid + " trailing", valid + valid, "", #"{"jsonrpc":"2.0","id":1,"#] {
            guard case .invalid(let code, _) = parse(body) else {
                Issue.record("expected .invalid for \(body.debugDescription), got \(parse(body))")
                continue
            }
            #expect(code == -32700, "\(body.debugDescription) is a parse error")
        }
        guard case .request = parse(valid) else {
            Issue.record("paired positive: the valid body must parse")
            return
        }
    }

    /// **Row T7, well-formed JSON that is not a request.** A missing
    /// `jsonrpc`, a `jsonrpc` other than `"2.0"`, and a `method` that is not
    /// a string are -32600.
    ///
    /// Production edit that makes this fail: default `jsonrpc`; coerce the
    /// method.
    @Test func mcpParserRejectsInvalidRequestsAsInvalidRequest() {
        for body in [
            #"{"id":1,"method":"tools/list"}"#,
            #"{"jsonrpc":"1.0","id":1,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":1,"method":42}"#,
        ] {
            guard case .invalid(let code, _) = parse(body) else {
                Issue.record("expected .invalid for \(body), got \(parse(body))")
                continue
            }
            #expect(code == -32600, "\(body) is an invalid request")
        }
    }

    /// **Row T7, a batch and a non-finite number.** A top-level array (a
    /// batch, which this server does not support) and `1e999` are refused.
    /// The plan names both -32700 and -32600 for this group without saying
    /// which applies to which, so either is accepted here; `.request` is
    /// not.
    ///
    /// Production edit that makes this fail: accept a batch; decode through
    /// `JSONSerialization` (which crashes or yields infinity on `1e999`).
    @Test func mcpParserRejectsABatchAndANonFiniteNumber() {
        for body in [
            #"[{"jsonrpc":"2.0","id":1,"method":"tools/list"}]"#,
            #"{"jsonrpc":"2.0","id":1e999,"method":"tools/list"}"#,
        ] {
            guard case .invalid(let code, _) = parse(body) else {
                Issue.record("expected .invalid for \(body), got \(parse(body))")
                continue
            }
            #expect(code == -32700 || code == -32600, "\(body) is refused with a JSON-RPC code, got \(code)")
        }
    }

    /// **Row T16.** A duplicated `method` key keeps the first value (M17),
    /// an accepted case, harmless because the token authenticates.
    ///
    /// Production edit that makes this fail: last-wins decoding, or
    /// refusing the body.
    @Test func aDuplicateKeyKeepsTheFirstValue() {
        #expect(parse(#"{"jsonrpc":"2.0","id":1,"method":"initialize","method":"tools/list"}"#) == .request(id: .number(1), method: "initialize", params: nil))
    }

    /// **Row T17's codec.** A number id round-trips as a bare JSON number
    /// and a string id as a bare JSON string; a boolean is not an id.
    ///
    /// Production edit that makes this fail: the synthesized enum coding
    /// (`{"number":{"_0":7}}`), or stringifying numbers.
    @Test func idTypeIsPreservedByTheCodec() throws {
        #expect(try JSONEncoder().encode(JSONRPCID.number(7)) == Data("7".utf8))
        #expect(try JSONEncoder().encode(JSONRPCID.string("7")) == Data(#""7""#.utf8))
        #expect(try JSONDecoder().decode(JSONRPCID.self, from: Data("7".utf8)) == .number(7))
        #expect(try JSONDecoder().decode(JSONRPCID.self, from: Data(#""7""#.utf8)) == .string("7"))
        #expect((try? JSONDecoder().decode(JSONRPCID.self, from: Data("true".utf8))) == nil)
    }

    /// **Row T2.** Each supported version is echoed; anything else, and a
    /// missing one, gets `2025-06-18`.
    ///
    /// Production edit that makes this fail: always answer the newest;
    /// echo an unsupported version.
    @Test func initializeNegotiatesTheProtocolVersion() {
        for version in ["2025-11-25", "2025-06-18", "2025-03-26"] {
            #expect(MCPWire.negotiatedProtocolVersion(requested: version) == version)
        }
        #expect(MCPWire.negotiatedProtocolVersion(requested: "2024-11-05") == "2025-06-18")
        #expect(MCPWire.negotiatedProtocolVersion(requested: nil) == "2025-06-18")
        #expect(Set(MCPWire.supportedProtocolVersions) == ["2025-11-25", "2025-06-18", "2025-03-26"])
        #expect(MCPWire.fallbackProtocolVersion == "2025-06-18")
    }

    /// **Row R-R8 (SP-U12), rewritten from
    /// `theToolNamesAreTheFourPlannedTools`.** The five tool names,
    /// exactly, each once. `get_usage` is the Usage MCP Tool's addition.
    ///
    /// Production edit that makes this fail: drop `get_usage` from
    /// `toolNames` (M-R2); rename or add a tool; list one twice.
    @Test func theToolNamesAreTheFivePlannedTools() {
        #expect(Set(MCPWire.toolNames) == ["list_workstreams", "list_sessions", "send_message", "receive_messages", "get_usage"])
        #expect(MCPWire.toolNames.count == 5)
    }

    /// A result response is HTTP 200 with `{jsonrpc:"2.0", id, result}` and
    /// the id keeps its type.
    ///
    /// Production edit that makes this fail: wrap the result twice; lose
    /// the id's type; a status other than 200.
    @Test func aResultResponseIsTwoHundredWithTheEchoedId() throws {
        let response = MCPWire.resultResponse(id: .string("x-1"), resultJSON: Data(#"{"answer":42}"#.utf8))
        #expect(response.status == 200)
        struct Envelope: Decodable { let jsonrpc: String; let id: String; let result: [String: Int] }
        let envelope = try JSONDecoder().decode(Envelope.self, from: try #require(response.body, "a result has a body"))
        #expect(envelope.jsonrpc == "2.0")
        #expect(envelope.id == "x-1")
        #expect(envelope.result == ["answer": 42])
    }

    /// An error response carries the HTTP status it is given and an
    /// explicit `"id":null` when there is no id (row T7).
    ///
    /// Production edit that makes this fail: omit the null id; always 200.
    @Test func anErrorResponseCarriesANullIdAndItsStatus() throws {
        let response = MCPWire.errorResponse(id: nil, code: -32700, message: "Parse error", httpStatus: 400)
        #expect(response.status == 400)
        let body = try #require(response.body, "an error has a body")
        #expect(String(decoding: body, as: UTF8.self).contains(#""id":null"#))
        struct Envelope: Decodable {
            struct Failure: Decodable { let code: Int; let message: String }
            let jsonrpc: String
            let error: Failure
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: body)
        #expect(envelope.jsonrpc == "2.0")
        #expect(envelope.error.code == -32700)
        #expect(envelope.error.message == "Parse error")

        let withID = MCPWire.errorResponse(id: .number(3), code: -32601, message: "Method not found", httpStatus: 200)
        #expect(withID.status == 200)
        #expect(String(decoding: withID.body ?? Data(), as: UTF8.self).contains(#""id":3"#), "paired: a present id is echoed as a number")
    }
}
