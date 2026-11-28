import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice B, the pure pieces: `DeliveryGate` (SP-7,
/// rows D7, D8, D13, D19), `DeliveryResponder` (SP-3, D18: exactly one JSON
/// value naming the request's own event), `PeerMessageText
/// .sessionStartInstructions` (plan section 3.6, the 1,500-unit cap), and
/// `HookEvent`'s new `tool_use_id` (plan M14, the tool-offer confirmation
/// key).
///
/// `DeliveryGate` takes its containment check as a closure; the one here is
/// a plain component-prefix check written in this file, so the gate's
/// logic is tested apart from the filesystem. The real-filesystem path runs
/// through `MessageCenterDeliveryTests`.
@Suite("Delivery gate, responder and instructions (Slice B)")
struct DeliveryResponderTests {
    private typealias F = PeerMessagingFixtures

    private static let folder = "/work/pane"

    /// R23 falsifier: scheduled grammar is recognised by suffix, accepts
    /// junk/braces/short UUIDs, or falls through to an ordinary nudge.
    /// Each refused input has the exact valid scheduled input as its permit.
    @Test(arguments: ["prefix", "suffix", "braces", "short", "nonhex", "missing"])
    func scheduledNudgeRequiresTheCompleteUUIDGrammar(_ corruption: String) throws {
        let uuidText = "01234567-89ab-cdef-0123-456789abcdef"
        let uuid = try #require(UUID(uuidString: uuidText))
        let id = PeerMessageID(rawValue: uuid)
        let valid = "Flightdeck has a user-scheduled prompt waiting (message \(uuidText)). Read the attached scheduled request."
        let invalid: String
        switch corruption {
        case "prefix": invalid = "quoted text " + valid
        case "suffix": invalid = valid + " trailing junk"
        case "braces": invalid = valid.replacingOccurrences(of: uuidText, with: "{\(uuidText)}")
        case "short": invalid = valid.replacingOccurrences(of: uuidText, with: "01234567")
        case "nonhex": invalid = valid.replacingOccurrences(of: "89ab", with: "89az")
        default: invalid = valid.replacingOccurrences(of: uuidText, with: "")
        }
        try #require(invalid != valid, "fixture premise: this row actually changes the scheduled nudge")
        let validBody = try JSONEncoder().encode(["prompt": valid])
        let invalidBody = try JSONEncoder().encode(["prompt": invalid])
        #expect(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: validBody) == .scheduledPrompt(id), "paired permit: exact grammar carries its exact UUID")
        let refused = DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: invalidBody)
        #expect(refused == .human || refused == .unknown)
        let malformedJSON = validBody + Data(" junk".utf8)
        #expect(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: malformedJSON) == .unknown)
    }

    /// Test-local containment: `candidate` is `ancestor` or below it.
    private static func contained(_ candidate: String, _ ancestor: String) -> Bool? {
        candidate == ancestor || candidate.hasPrefix(ancestor + "/")
    }

    private func isMain(_ event: HookEvent, known: UUID? = nil) -> Bool {
        // The set form: the known id, or an empty set (accepts any) when
        // none is known - the same answers the single-id form gave.
        DeliveryGate.isMain(event, paneFolder: Self.folder, acceptedSessionIDs: known.map { [$0] } ?? [], isContained: Self.contained)
    }

    // MARK: - DeliveryGate (SP-7)

    /// A main-session event: no `agent_id`, `cwd` inside the folder (the
    /// folder itself and a subfolder), no session id or none known.
    ///
    /// Production edit that makes this fail: require a session id; require
    /// `cwd` to equal the folder exactly.
    @Test func aMainSessionEventIsMain() {
        #expect(isMain(HookEvent(hookEventName: "PostToolUse", cwd: Self.folder)))
        #expect(isMain(HookEvent(hookEventName: "PostToolUse", cwd: Self.folder + "/src/lib")))
        #expect(isMain(HookEvent(hookEventName: "Stop", sessionID: UUID(), cwd: Self.folder)), "no known id: any session id passes")
    }

    /// **Rows D7, D8, D13.** An `agent_id`, a `cwd` under
    /// `<folder>/.claude/worktrees`, a `cwd` outside the folder, a missing
    /// `cwd`, and an unresolvable one are all not main. Paired positive
    /// above.
    ///
    /// Production edit that makes this fail: drop the `agentID` check or
    /// the worktrees check (the SP-7 falsifier); treat `nil` from the
    /// containment check as inside; exclude all of `.claude`.
    @Test func subagentsWorktreesAndOutsidersAreNotMain() {
        #expect(isMain(HookEvent(hookEventName: "PostToolUse", cwd: Self.folder + "/.claude")), "paired positive in this body: `.claude` itself is inside, only `worktrees` below it is excluded")
        #expect(!isMain(HookEvent(hookEventName: "PostToolUse", agentID: "agent-1", cwd: Self.folder)))
        #expect(!isMain(HookEvent(hookEventName: "PostToolUse", cwd: Self.folder + "/.claude/worktrees/wt-1")))
        #expect(!isMain(HookEvent(hookEventName: "PostToolUse", cwd: "/work/elsewhere")))
        #expect(!isMain(HookEvent(hookEventName: "PostToolUse", cwd: "/work/pane-two")), "a sibling sharing the folder's prefix is outside")
        #expect(!isMain(HookEvent(hookEventName: "PostToolUse")))
        let unresolvable = DeliveryGate.isMain(HookEvent(hookEventName: "PostToolUse", cwd: Self.folder), paneFolder: Self.folder, acceptedSessionIDs: [], isContained: { _, _ in nil })
        #expect(!unresolvable)
    }

    /// **Row D19.** When the pane knows its session id, an event carrying a
    /// different one is not main (the 2.1.257 worktree sub-session shape);
    /// the same id, and no id at all, are main.
    ///
    /// Production edit that makes this fail: ignore `acceptedSessionIDs`;
    /// refuse an event with no `session_id`.
    @Test func aForeignSessionIDIsNotMain() {
        let known = UUID()
        #expect(!isMain(HookEvent(hookEventName: "UserPromptSubmit", sessionID: UUID(), cwd: Self.folder), known: known))
        #expect(isMain(HookEvent(hookEventName: "UserPromptSubmit", sessionID: known, cwd: Self.folder), known: known))
        #expect(isMain(HookEvent(hookEventName: "UserPromptSubmit", cwd: Self.folder), known: known))
    }

    // MARK: - DeliveryResponder (SP-3, D18)

    /// The two planned event sets, exactly.
    ///
    /// Production edit that makes this fail: add `Stop` to the content set
    /// (Stop-with-content injects a user turn, plan M5); drop `SessionStart`
    /// from the confirmers.
    @Test func theEventSetsAreThePlannedOnes() {
        #expect(DeliveryResponder.contentEvents == ["UserPromptSubmit", "PostToolUse"])
        #expect(DeliveryResponder.confirmingEvents == ["UserPromptSubmit", "SessionStart", "Stop"])
    }

    /// **Row D18, SP-3.** The body is exactly one JSON value: a strict
    /// decode succeeds (trailing bytes would throw, M17), the last byte is
    /// `}`, and the object has exactly one key whose object has exactly
    /// `hookEventName` (the request's own) and `additionalContext` (the
    /// text, quotes, newline and non-ASCII round-tripped). No `decision`.
    ///
    /// Production edit that makes this fail: hard-code `"PostToolUse"`;
    /// append a newline; add `decision`/`reason`; build the JSON by string
    /// interpolation (the quote breaks it).
    @Test func deliveryResponseIsExactlyOneJSONValue() throws {
        let text = "line \"one\"\nline two \u{1F600} </script>"
        for eventName in ["PostToolUse", "UserPromptSubmit", "SessionStart"] {
            let body = DeliveryResponder.responseBody(eventName: eventName, additionalContext: text)
            #expect(body.last == UInt8(ascii: "}"), "\(eventName): nothing after the closing brace")
            #expect(body.first == UInt8(ascii: "{"))
            struct Output: Decodable {
                struct Specific: Decodable { let hookEventName: String; let additionalContext: String }
                let hookSpecificOutput: Specific
            }
            let decoded = try JSONDecoder().decode(Output.self, from: body)
            #expect(decoded.hookSpecificOutput.hookEventName == eventName)
            #expect(decoded.hookSpecificOutput.additionalContext == text)
            let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any], "\(eventName): a JSON object")
            #expect(Set(object.keys) == ["hookSpecificOutput"])
            let inner = try #require(object["hookSpecificOutput"] as? [String: Any])
            #expect(Set(inner.keys) == ["hookEventName", "additionalContext"])
        }
    }

    // MARK: - SessionStart instructions (plan section 3.6)

    /// The instructions carry what section 3.6 lists: the pane's id and
    /// name, the workstream's name and id labelled as a snapshot with the
    /// instruction to call `list_sessions`, all five tool names (row R-T3:
    /// `get_usage` joined the four at Usage MCP Tool and Reset Fix), and
    /// the untrusted-content sentence. Ids are compared lowercased (their
    /// case is not pinned).
    ///
    /// Production edit that makes this fail: omit the tool names; leave
    /// `get_usage` out of the SessionStart text (M-R5); present the roster
    /// as current rather than a snapshot.
    @Test func sessionStartInstructionsCarryTheListedFacts() {
        let pane = PaneID()
        let workstream = WorkstreamID()
        let text = PeerMessageText.sessionStartInstructions(paneID: pane, paneName: "Bert", workstreamID: workstream, workstreamName: "Payments", waitingCount: 0)
        let lowered = text.lowercased()
        #expect(lowered.contains(F.lower(pane)))
        #expect(text.contains("Bert"))
        #expect(text.contains("Payments"))
        #expect(lowered.contains(workstream.rawValue.uuidString.lowercased()))
        #expect(lowered.contains("snapshot"))
        #expect(lowered.contains("untrusted"))
        for tool in ["list_workstreams", "list_sessions", "send_message", "receive_messages", "get_usage"] {
            #expect(text.contains(tool), "\(tool) is named")
        }
    }

    /// **Row R-T3 (row B27, SP-U12).** The longest template still fits the
    /// 1,500-unit cap uncut: two names at the 64-unit `sanitizedName`
    /// limit and `waitingCount: 50`. The text contains plan section 4
    /// step 9's exact tool sentence and still ends with the waiting
    /// sentence, so the cap cut nothing. Estimate: about 690 units (plan
    /// row B27), so a cut would need the template to more than double.
    ///
    /// Production edit that makes this fail: leave the four-tool sentence
    /// (M-R5); grow the template past the cap so the waiting sentence is
    /// cut.
    @Test func theFiveToolTemplateFitsTheCapUncut() {
        let pane = String(repeating: "p", count: 64)
        let workstream = String(repeating: "w", count: 64)
        let text = PeerMessageText.sessionStartInstructions(paneID: PaneID(), paneName: pane, workstreamID: WorkstreamID(), workstreamName: workstream, waitingCount: 50)
        #expect(text.contains(pane), "premise: a 64-unit name is not cut by sanitizedName")
        #expect(text.contains(workstream), "premise: a 64-unit workstream name is not cut by sanitizedName")
        #expect(text.utf16.count <= 1_500)
        #expect(text.contains("Flightdeck's peer-messaging tools are list_workstreams, list_sessions, send_message and receive_messages; get_usage reads Claude and Codex usage limits. "))
        #expect(text.hasSuffix(" 50 peer message(s) waiting; call receive_messages to read them."))
    }

    /// The waiting count appears when there is one: three waiting changes
    /// the text and names the 3.
    ///
    /// Production edit that makes this fail: never pass the count through.
    @Test func sessionStartInstructionsCarryTheWaitingCount() {
        let pane = PaneID()
        let workstream = WorkstreamID()
        let none = PeerMessageText.sessionStartInstructions(paneID: pane, paneName: "Bert", workstreamID: workstream, workstreamName: "Payments", waitingCount: 0)
        let three = PeerMessageText.sessionStartInstructions(paneID: pane, paneName: "Bert", workstreamID: workstream, workstreamName: "Payments", waitingCount: 3)
        #expect(!none.isEmpty)
        #expect(three != none)
        #expect(three.contains("3"))
    }

    /// The 1,500-unit cap where two values combine: a 300-character pane
    /// name and a 300-character workstream name (each cut to 64 by
    /// `sanitizedName`) and a large count still fit, and the raw 300-run
    /// never appears; a bidi override in a name does not survive.
    ///
    /// Production edit that makes this fail: interpolate the raw names.
    @Test func sessionStartInstructionsStayUnderTheCap() {
        let longPane = String(repeating: "p", count: 300)
        let longWorkstream = String(repeating: "w", count: 300)
        let text = PeerMessageText.sessionStartInstructions(paneID: PaneID(), paneName: longPane, workstreamID: WorkstreamID(), workstreamName: longWorkstream, waitingCount: 50)
        #expect(!text.isEmpty)
        #expect(text.utf16.count <= 1_500)
        #expect(!text.contains(String(repeating: "p", count: 65)))
        #expect(!text.contains(String(repeating: "w", count: 65)))
        let bidi = PeerMessageText.sessionStartInstructions(paneID: PaneID(), paneName: "ev\u{202E}il", workstreamID: WorkstreamID(), workstreamName: "ws", waitingCount: 0)
        #expect(!bidi.unicodeScalars.contains { $0.value == 0x202E })
        #expect(bidi.contains("evil"))
    }

    // MARK: - HookEvent.tool_use_id

    /// `tool_use_id` decodes (M14: it equals the MCP call id), a non-string
    /// value is a per-field `nil` that keeps the event, and trailing junk
    /// still refuses the whole body (the parser's trailing-junk row).
    ///
    /// Production edit that makes this fail: never decode the field; decode
    /// it strictly so a number drops the event.
    @Test func toolUseIDDecodesTolerantly() {
        let event = HookEvent.decode(Data(#"{"hook_event_name":"PostToolUse","tool_use_id":"toolu_9","agent_id":"a1"}"#.utf8))
        #expect(event?.toolUseID == "toolu_9")
        #expect(event?.agentID == "a1")
        let numeric = HookEvent.decode(Data(#"{"hook_event_name":"PostToolUse","tool_use_id":42}"#.utf8))
        #expect(numeric?.hookEventName == "PostToolUse")
        #expect(numeric?.toolUseID == nil)
        #expect(HookEvent.decode(Data(#"{"hook_event_name":"PostToolUse","tool_use_id":"x"} junk"#.utf8)) == nil)
    }
}
