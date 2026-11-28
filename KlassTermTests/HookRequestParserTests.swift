import Foundation
import Testing
@testable import KlassTerm

/// Drives `HookRequestParser.parse(_:maxBody:)` as pure byte buffers - no
/// socket, no `HookListener`. Covers recovery-matrix rows 10, 14, 15 and the
/// wire-level half of falsifiability property P5 ("the listener never
/// accepts a request that did not come from one of our hooks" / "the token
/// check runs before the body is surfaced"). The token-REGISTRY half of P5
/// (an unknown or retired, but well-FORMED, token) is `AttentionCenterTests`'
/// job - see `HookRequestParser`'s own header comment for why that split is
/// deliberate.
@Suite("HookRequestParser")
struct HookRequestParserTests {
    private let validToken = String(repeating: "a", count: 64)
    private let maxBody = 262_144

    /// Builds a raw HTTP/1.1 request as bytes. `headers` is `[(name,
    /// value)]`, not a dictionary, so a test can plant a DUPLICATE or
    /// oddly-cased header deliberately.
    private func makeRequest(
        method: String = "POST",
        path: String = "/hook",
        headers: [(String, String)],
        body: String
    ) -> [UInt8] {
        var text = "\(method) \(path) HTTP/1.1\r\n"
        for (name, value) in headers {
            text += "\(name): \(value)\r\n"
        }
        text += "\r\n"
        text += body
        return Array(text.utf8)
    }

    private func defaultHeaders(token: String, bodyLength: Int) -> [(String, String)] {
        [
            ("X-KlassTerm-Token", token),
            ("Content-Type", "application/json"),
            ("Content-Length", "\(bodyLength)"),
            ("Connection", "close"),
        ]
    }

    // MARK: - Happy path

    @Test func validRequestWithTokenAndCompleteBodyReturnsAuthorized() {
        let body = "{\"hook_event_name\":\"SessionStart\"}"
        let request = makeRequest(headers: defaultHeaders(token: validToken, bodyLength: body.utf8.count), body: body)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .authorized(let token, let receivedBody) = outcome else {
            Issue.record("expected .authorized, got \(outcome)")
            return
        }
        #expect(token.hex == validToken)
        #expect(String(data: receivedBody, encoding: .utf8) == body)
    }

    @Test func theFlightdeckTokenHeaderDoesNotAuthorizeKlassTermHooksOrMessaging() {
        for path in ["/hook", "/statusline", "/deliver", "/mcp"] {
            let headers = [("X-Flightdeck-Token", validToken), ("Content-Length", "0")]
            let request = makeRequest(path: path, headers: headers, body: "")
            guard case .reject(let status, _) = HookRequestParser.parse(request, maxBody: maxBody) else {
                Issue.record("expected the Flightdeck header to be rejected for \(path)")
                continue
            }
            #expect(status == 401)
        }
    }

    // MARK: - Matrix row 10: malformed / non-JSON body is NOT this parser's job

    /// The parser has no opinion about the BODY's content beyond its byte
    /// length - a non-JSON body still reaches `.authorized` here.
    /// `HookEvent.decode` (a separate layer, exercised by
    /// `HookRequestParserTests`'s sibling `PaneAttentionSignalTests`/
    /// `HookEventTests`-shaped coverage inside `AttentionCenterTests`) is
    /// what actually rejects malformed JSON with a 400.
    @Test func nonJSONBodyStillReachesAuthorizedTheBodyIsOpaqueToTheParser() {
        let body = "not json at all"
        let request = makeRequest(headers: defaultHeaders(token: validToken, bodyLength: body.utf8.count), body: body)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .authorized = outcome else {
            Issue.record("expected .authorized, got \(outcome)")
            return
        }
    }

    // MARK: - Path / method (404 / 405)

    @Test func wrongPathRejects404() {
        let request = makeRequest(path: "/nope", headers: defaultHeaders(token: validToken, bodyLength: 0), body: "")

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 404)
    }

    @Test func wrongMethodRejects405() {
        let request = makeRequest(method: "GET", headers: defaultHeaders(token: validToken, bodyLength: 0), body: "")

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 405)
    }

    @Test func malformedRequestLineRejects400() {
        let request = Array("GARBAGE\r\nX-KlassTerm-Token: \(validToken)\r\n\r\n".utf8)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 400)
    }

    // MARK: - Property P5's four wire-level token cases

    @Test func missingTokenHeaderRejects401() {
        let body = "{}"
        var headers = defaultHeaders(token: validToken, bodyLength: body.utf8.count)
        headers.removeAll { $0.0 == "X-KlassTerm-Token" }
        let request = makeRequest(headers: headers, body: body)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 401)
    }

    /// "Wrong token" at the wire level: present, but not the required
    /// 64-hex-character shape (too short here) - `HookRequestParser` cannot
    /// know whether a syntactically valid token is actually REGISTERED (see
    /// this suite's own header comment), but a malformed one is rejected
    /// unconditionally.
    @Test func malformedTokenHeaderRejects401() {
        let body = "{}"
        let request = makeRequest(headers: defaultHeaders(token: "not-a-real-token", bodyLength: body.utf8.count), body: body)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 401)
    }

    /// "Token on the wrong line": the token text sits ON THE REQUEST LINE
    /// itself (never parsed as a header at all - only lines strictly
    /// between the request line and the blank-line terminator are walked as
    /// headers), so it must never be picked up as if it were the real
    /// `X-KlassTerm-Token` header. Path and method are both left valid
    /// here specifically so the failure is attributable to the token check,
    /// not to an incidentally-also-wrong path/method.
    @Test func tokenPresentOnlyOnTheRequestLineNotAsARealHeaderRejects401() {
        let body = "{}"
        var text = "POST /hook HTTP/1.1 X-KlassTerm-Token:\(validToken)\r\n"
        text += "Content-Length: \(body.utf8.count)\r\n\r\n"
        text += body
        let request = Array(text.utf8)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 401)
    }

    @Test func emptyTokenHeaderValueRejects401() {
        let body = "{}"
        let request = makeRequest(headers: [("X-KlassTerm-Token", ""), ("Content-Length", "\(body.utf8.count)")], body: body)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 401)
    }

    /// The core ordering claim in `HookRequestParser`'s own header comment:
    /// the token gate runs BEFORE `Content-Length` is even inspected. A
    /// request with BOTH a missing token AND a missing `Content-Length`
    /// must report 401, never 411 - proving the token check really does run
    /// first, not merely happening to also catch this particular malformed
    /// request.
    @Test func missingTokenTakesPriorityOverMissingContentLength() {
        let request = makeRequest(headers: [("Content-Type", "application/json")], body: "{}")

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 401)
    }

    // MARK: - Content-Length (411 / 413)

    @Test func missingContentLengthRejects411() {
        let request = makeRequest(headers: [("X-KlassTerm-Token", validToken)], body: "{}")

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 411)
    }

    @Test func contentLengthOverCapRejects413() {
        let request = makeRequest(headers: defaultHeaders(token: validToken, bodyLength: maxBody + 1), body: "")

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 413)
    }

    /// Boundary: exactly at the cap succeeds.
    @Test func contentLengthExactlyAtCapIsAccepted() {
        let body = String(repeating: "x", count: 16)
        // Claim a Content-Length equal to `maxBody` but only actually send
        // `body`'s real length - the point here is only that the CAP check
        // (`contentLength <= maxBody`) itself passes at the boundary, not
        // that the full declared body has arrived (that is a separate,
        // `.needMoreData` concern covered below).
        let request = makeRequest(headers: [("X-KlassTerm-Token", validToken), ("Content-Length", "\(maxBody)")], body: body)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        // Not enough body bytes actually arrived yet for a `Content-Length`
        // this large, so this must be `.needMoreData`, NOT `.reject(413,...)` -
        // proving the cap check itself accepted `maxBody` rather than
        // rejecting on the boundary.
        guard case .needMoreData = outcome else {
            Issue.record("expected .needMoreData (cap accepted, body incomplete), got \(outcome)")
            return
        }
    }

    // MARK: - Transfer-Encoding (matrix row 15)

    @Test func transferEncodingPresentRejects400EvenWithAValidTokenAndContentLength() {
        let body = "{}"
        var headers = defaultHeaders(token: validToken, bodyLength: body.utf8.count)
        headers.append(("Transfer-Encoding", "chunked"))
        let request = makeRequest(headers: headers, body: body)

        let outcome = HookRequestParser.parse(request, maxBody: maxBody)

        guard case .reject(let status, _) = outcome else {
            Issue.record("expected .reject, got \(outcome)")
            return
        }
        #expect(status == 400)
    }

    // MARK: - Split-across-reads (`.needMoreData`)

    @Test func headersNotYetTerminatedReturnsNeedMoreData() {
        let partial = Array("POST /hook HTTP/1.1\r\nX-KlassTerm-Token: \(validToken)\r\n".utf8)

        let outcome = HookRequestParser.parse(partial, maxBody: maxBody)

        guard case .needMoreData = outcome else {
            Issue.record("expected .needMoreData, got \(outcome)")
            return
        }
    }

    @Test func completeHeadersButPartialBodyReturnsNeedMoreDataThenAuthorizedOnceComplete() {
        let body = "{\"hook_event_name\":\"Stop\"}"
        let full = makeRequest(headers: defaultHeaders(token: validToken, bodyLength: body.utf8.count), body: body)
        let headerOnlyLength = full.count - body.utf8.count
        let partial = Array(full.prefix(headerOnlyLength + 3)) // headers complete, body cut short

        let partialOutcome = HookRequestParser.parse(partial, maxBody: maxBody)
        guard case .needMoreData = partialOutcome else {
            Issue.record("expected .needMoreData for a truncated body, got \(partialOutcome)")
            return
        }

        // `HookListener` re-parses from scratch with the larger, now-complete
        // buffer - simulated here by calling `parse` again with the full bytes.
        let completeOutcome = HookRequestParser.parse(full, maxBody: maxBody)
        guard case .authorized(_, let receivedBody) = completeOutcome else {
            Issue.record("expected .authorized once the full body arrived, got \(completeOutcome)")
            return
        }
        #expect(String(data: receivedBody, encoding: .utf8) == body)
    }
}

/// `HookEvent.decode(_:)` is the layer immediately above
/// `HookRequestParser.parse`'s `.authorized(token:body:)` - `HookListener`
/// feeds the authorized body straight into this. Kept in the same file
/// since both are "wire body" concerns; there is no separate listener test
/// target to house this in (P3 has no dedicated `HookListenerTests`).
/// Covers matrix row 10 ("malformed / non-JSON body -> 400") and the
/// "things that matter most" item 10 requirement directly: `session_id`
/// must decode as `String` then `UUID(uuidString:)`, never
/// `container.decode(UUID.self)`.
@Suite("HookEvent decode")
struct HookEventDecodeTests {
    // MARK: - Codex 0.155.0 payloads (rows AT2, and F5/F6/F9's measured shape)

    /// Uses the codex-cli 0.155.0 payload shape. The session and turn IDs,
    /// timestamp, and paths are fixtures. The cwd retains a space. Model and
    /// permission mode are present to exercise unmodeled fields.
    private static func codexPayload(
        event: String,
        turnID: String? = "019b76da-a801-7111-8333-000000000003",
        extra: String = ""
    ) -> Data {
        let turn = turnID.map { "\"turn_id\":\"\($0)\"," } ?? ""
        let json = """
        {"session_id":"019b76da-a800-7001-8222-000000000001",\
        "transcript_path":"/Users/test/.codex/sessions/2026/01/01/rollout-2026-01-01T00-00-00-019b76da-a800-7001-8222-000000000001.jsonl",\
        "cwd":"/Users/test/Projects/Example Workspace/terminal",\
        "hook_event_name":"\(event)",\
        "model":"UNRECORDED-model",\
        "permission_mode":"UNRECORDED-permission-mode",\
        \(turn)\(extra)"_trailing":"ignored"}
        """
        return Data(json.utf8)
    }

    /// **Row AT2.** No Codex payload carries `prompt_id`; the turn key is
    /// `turn_id`, and the SAME `turn_id` appears on `UserPromptSubmit`,
    /// `PreToolUse`, `PermissionRequest` and `Stop` within one turn (F6,
    /// measured). Without the fallback, `promptID` decodes `nil` for every
    /// Codex event, so a Codex pane never reads `.working`, `Stop` rings
    /// nothing, and the `stoppedPromptIDs` reordering defence is vacuous.
    ///
    /// The three assertions are one property, not three: `prompt_id` wins
    /// when present, `turn_id` fills in when it is absent, and NEITHER
    /// being present still yields `nil` rather than a fabricated id. The
    /// second and third are what stop an implementation that simply
    /// renamed the key, or one that invented a value when both were
    /// missing.
    ///
    /// Production edit that makes this fail: drop the `?? turn_id` fallback
    /// from `HookEvent.init(from:)`, or put `turn_id` FIRST so it wins over
    /// a present `prompt_id`.
    @Test func turnIdBecomesThePromptIDOnlyWhenPromptIdIsAbsent() throws {
        let codex = try #require(HookEvent.decode(Self.codexPayload(event: "UserPromptSubmit")))
        #expect(codex.hookEventName == "UserPromptSubmit", "premise: the payload decoded at all")
        #expect(codex.promptID == "019b76da-a801-7111-8333-000000000003")

        let both = try #require(HookEvent.decode(Data("""
        {"hook_event_name":"PreToolUse","prompt_id":"p1","turn_id":"019b76da-a801-7111-8333-000000000003"}
        """.utf8)))
        #expect(both.promptID == "p1", "prompt_id must win when both keys are present")

        let neither = try #require(HookEvent.decode(Data("""
        {"hook_event_name":"PreToolUse","tool_name":"Bash"}
        """.utf8)))
        #expect(neither.promptID == nil, "the fallback must not fabricate an id when neither key is present")
    }

    /// **F5 and F9.** Every Codex payload names its own rollout file in
    /// `transcript_path`, and `SessionStart` alone carries `source`. Slice A
    /// carries both and reads neither; Slice B's reviewer resolution reads
    /// the path, and the reason it must come from the payload rather than a
    /// directory scan is Rule 4: identity pinned to a place, never inferred
    /// from a listing.
    ///
    /// The path is asserted in full rather than by a `hasSuffix(".jsonl")`
    /// shape check, which `"STUB-transcript-path"`-class values and any
    /// other plausible string would satisfy. Same lesson as the candidate
    /// lists and the override key.
    ///
    /// Production edit that makes this fail: drop either `CodingKey`, or
    /// decode `source` on every event rather than passing through whatever
    /// the payload carried.
    @Test func codexPayloadsCarryTheirTranscriptPathAndSessionStartCarriesItsSource() throws {
        let start = try #require(HookEvent.decode(Self.codexPayload(event: "SessionStart", turnID: nil, extra: "\"source\":\"startup\",")))
        #expect(start.sessionID == UUID(uuidString: "019b76da-a800-7001-8222-000000000001"), "premise: the payload decoded at all")
        #expect(start.transcriptPath == "/Users/test/.codex/sessions/2026/01/01/rollout-2026-01-01T00-00-00-019b76da-a800-7001-8222-000000000001.jsonl")
        #expect(start.source == "startup")

        let resumed = try #require(HookEvent.decode(Self.codexPayload(event: "SessionStart", turnID: nil, extra: "\"source\":\"resume\",")))
        #expect(resumed.source == "resume", "the two SessionStart sources must be distinguishable, not collapsed to one value")

        // Paired positive: an event with no `source` key gets `nil`, not a
        // fabricated default. Without this, an implementation hardcoding
        // `"startup"` passes both assertions above.
        let stop = try #require(HookEvent.decode(Self.codexPayload(event: "Stop")))
        #expect(stop.source == nil)
        #expect(stop.transcriptPath != nil, "premise: the Stop payload does carry a transcript path, so the nil above is about source alone")
    }

    @Test func decodesAllModeledFieldsFromARealShapedPayload() throws {
        let sessionID = UUID()
        let json = """
        {"hook_event_name":"PreToolUse","session_id":"\(sessionID.uuidString)","prompt_id":"p1","agent_id":"a1","tool_name":"Bash","cwd":"/tmp"}
        """
        let event = try #require(HookEvent.decode(Data(json.utf8)))

        #expect(event.hookEventName == "PreToolUse")
        #expect(event.sessionID == sessionID)
        #expect(event.promptID == "p1")
        #expect(event.agentID == "a1")
        #expect(event.toolName == "Bash")
        #expect(event.cwd == "/tmp")
    }

    /// Matrix row 10 / property P5's neighbor: garbage bytes decode to
    /// `nil`, not a crash or a thrown error escaping `decode(_:)` - this is
    /// what lets `HookListener` turn a malformed body into a plain `400`
    /// response.
    @Test func garbageBytesDecodeToNil() {
        #expect(HookEvent.decode(Data("not json".utf8)) == nil)
    }

    @Test func validJSONMissingHookEventNameDecodesToNil() {
        #expect(HookEvent.decode(Data("{\"session_id\":\"\(UUID().uuidString)\"}".utf8)) == nil)
    }

    /// **The exact property named in the task's "things that matter most"
    /// list, item 10.** Falsifying edit: change `init(from:)` to
    /// `sessionID = try container.decodeIfPresent(UUID.self, forKey:
    /// .sessionID)` - a `session_id` present but not a bare UUID string
    /// (a real, if hypothetical, future Claude Code value) would then throw
    /// out of `init(from:)` entirely, and `decode(_:)`'s `try?` would turn
    /// the WHOLE event into `nil` - discarding `hook_event_name` and every
    /// other field along with it - rather than decoding successfully with
    /// `sessionID == nil`.
    @Test func aSessionIDThatIsNotAUUIDStringDecodesTheRestOfTheEventWithANilSessionIDRatherThanFailingEntirely() throws {
        let json = "{\"hook_event_name\":\"Stop\",\"session_id\":\"not-a-uuid\",\"prompt_id\":\"p1\"}"
        let event = try #require(HookEvent.decode(Data(json.utf8)))

        #expect(event.sessionID == nil)
        #expect(event.hookEventName == "Stop")
        #expect(event.promptID == "p1")
    }

    /// **F12 (P3 review): the `session_id` tolerance above was not extended
    /// to any of the OTHER optional string fields.** `decodeIfPresent
    /// (String.self, forKey:)` alone throws (taking the whole event with it,
    /// via `decode(_:)`'s `try?`) the moment a field is present with a
    /// non-string value - the exact failure item 10 exists to prevent, one
    /// field over. Falsifying edit: revert `promptID`'s line in `init(from:)`
    /// back to `try container.decodeIfPresent(String.self, forKey: .promptID)`
    /// (dropping `decodeTolerantString`) - a future Claude Code build
    /// sending `"prompt_id": 42` would then decode the WHOLE event to `nil`,
    /// discarding `hook_event_name` and everything else along with it,
    /// exactly like the forbidden `UUID.self` form for `session_id` would.
    @Test func aPromptIDThatIsAnIntegerDecodesTheRestOfTheEventWithANilPromptIDRatherThanFailingEntirely() throws {
        let json = "{\"hook_event_name\":\"PreToolUse\",\"prompt_id\":42,\"tool_name\":\"Bash\"}"
        let event = try #require(HookEvent.decode(Data(json.utf8)))

        #expect(event.promptID == nil)
        #expect(event.hookEventName == "PreToolUse")
        #expect(event.toolName == "Bash")
    }

    /// The same property, exercised across every OTHER optional string
    /// field this type carries, not just `promptID` - `agentID`,
    /// `notificationType`, `message`, `toolName`, `cwd` all go through the
    /// identical `decodeTolerantString(_:forKey:)` helper, so a wrong-typed
    /// value in ANY of them must drop only that one field, never the whole
    /// event.
    @Test func aWrongTypedValueInAnyOtherOptionalStringFieldDropsOnlyThatFieldNotTheWholeEvent() throws {
        let json = """
        {"hook_event_name":"Notification","agent_id":1,"notification_type":true,"message":[],"tool_name":{},"cwd":3.14}
        """
        let event = try #require(HookEvent.decode(Data(json.utf8)))

        #expect(event.hookEventName == "Notification")
        #expect(event.agentID == nil)
        #expect(event.notificationType == nil)
        #expect(event.message == nil)
        #expect(event.toolName == nil)
        #expect(event.cwd == nil)
    }
}
