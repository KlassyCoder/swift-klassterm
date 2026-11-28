import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions and Display Profiles, slice 1: needs-you raise logging.
/// Recovery-matrix rows A1 to A7 (plan section 2.1) and safety properties
/// SP-A1 and SP-A2 (section 3).
///
/// **Logging only.** The user chose Q12 (a): no raising decision changes in
/// this slice. SP-A3 is held by `PaneAttentionSignalTests`, unedited; this
/// file adds no assertion about WHETHER an event raises, only that the new
/// predicate agrees with the machine that already decides it, and that a
/// raise leaves one diagnostic naming its cause.
///
/// **Expected values are typed literals from the plan's section 5.1**, never
/// built by calling production formatting. The pane id renders as
/// `PaneID.rawValue.uuidString` (upper case, the convention every other
/// `Log` line that names a pane uses, e.g. `AttentionCenter.swift:197`); the
/// session id renders lower case, as the plan's literal states. Both
/// fixture UUIDs contain hex letters so the case of each is observable.
///
/// **Secrets.** A hook payload can carry a prompt (`message`), paths (`cwd`,
/// `transcript_path`) and ids the plan does not list. Every literal test
/// below sets those fields to distinctive values, so exact equality with
/// the plan's field list is also the proof that nothing else leaks in.
@MainActor
@Suite("Needs-you raise diagnostic (Pane Actions slice 1)")
struct NeedsYouRaiseDiagnosticTests {

    // MARK: - Fixtures

    private static let paneUUIDString = "5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B"
    private static let sessionUUIDString = "0A1B2C3D-4E5F-4A6B-9C8D-7E6F5A4B3C2D"
    /// `sessionUUIDString`, lower-cased by hand (independent of
    /// `String.lowercased()`).
    private static let sessionLower = "0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d"

    private static let secretMessage = "SECRET-PROMPT please read /Users/someone/private/notes.txt"
    private static let secretCwd = "/Users/someone/private-cwd"
    private static let secretTranscript = "/Users/someone/.claude/projects/x/SECRET-TRANSCRIPT.jsonl"
    private static let secretAgentID = "ab6fc5d6e3636c6f0"
    private static let secretPromptID = "prompt-SECRET-42"

    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    private func paneID() throws -> PaneID {
        PaneID(try #require(UUID(uuidString: Self.paneUUIDString), "premise: the fixture pane UUID parses"))
    }

    private func sessionID() throws -> UUID {
        try #require(UUID(uuidString: Self.sessionUUIDString), "premise: the fixture session UUID parses")
    }

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.raise-diagnostic-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// An unspawned session with a fixed `PaneID`. `applyHookEvent` does not
    /// read `state`, so no spawn is needed; the raise premise is read off
    /// `attentionSignal.needsYouSince` instead of `attention`.
    private func makeSession(cli: CLIKind) throws -> PaneSession {
        PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: FakeChildProcessPort(),
            spawnPermitted: false,
            id: try paneID(),
            cli: cli,
            locator: try Self.succeedingLocator()
        )
    }

    /// A main-session `PermissionRequest`, every excluded field populated.
    private func mainPermissionRequest(tool: String = "Write") throws -> HookEvent {
        HookEvent(
            hookEventName: "PermissionRequest",
            sessionID: try sessionID(),
            promptID: Self.secretPromptID,
            toolName: tool,
            cwd: Self.secretCwd,
            transcriptPath: Self.secretTranscript,
            permissionMode: "default"
        )
    }

    private static func assertNoExcludedField(_ diagnostic: String?) {
        guard let diagnostic else { return }
        #expect(!diagnostic.contains("SECRET"), "a payload field outside the plan's list reached the diagnostic: \(diagnostic)")
        #expect(!diagnostic.contains("/Users/someone"), "a payload path reached the diagnostic: \(diagnostic)")
        #expect(!diagnostic.contains(secretAgentID), "the raw agent_id reached the diagnostic; only its presence is logged: \(diagnostic)")
    }

    // MARK: - Row A1 / SP-A1: a PermissionRequest raise records its diagnostic

    /// **Row A1, SP-A1.** A Claude `PermissionRequest` raises (unchanged)
    /// and now leaves exactly the plan's diagnostic, main session, so
    /// `agent=absent`. The negative arm first: a `Stop` raises nothing and
    /// leaves no diagnostic.
    ///
    /// Production edit that makes this fail: delete the diagnostic build
    /// and store from `PaneSession.applyHookEvent(_:at:)`, or render the
    /// session id upper case, or add `cwd`/`prompt_id` to the line.
    @Test func aPermissionRequestRaiseRecordsItsDiagnostic() throws {
        let session = try makeSession(cli: .claude)

        session.applyHookEvent(HookEvent(hookEventName: "Stop", sessionID: try sessionID(), promptID: "p0"), at: epoch)
        try #require(session.attentionSignal.needsYouSince == nil, "premise: Stop does not raise")
        #expect(session.lastNeedsYouRaiseDiagnostic == nil, "a non-raising event left a raise diagnostic")

        session.applyHookEvent(try mainPermissionRequest(), at: epoch)
        try #require(session.attentionSignal.needsYouSince == epoch, "premise: the Claude PermissionRequest raised")

        let expected = "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=Write permission_mode=default session=0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d"
        #expect(session.lastNeedsYouRaiseDiagnostic == expected)
        Self.assertNoExcludedField(session.lastNeedsYouRaiseDiagnostic)
    }

    /// **SP-A1, the log half.** The stored diagnostic proves the line is
    /// built; only a source read proves it is written to the persisted log,
    /// and that what it writes is the SAME value that was stored, not some
    /// other interpolation that happens to satisfy the same shape (one
    /// `.notice(` call, `privacy: .public`, mentions `raiseDiagnostic(`).
    /// So the check is exact, not shape-only: the single `.notice(` call's
    /// text, whitespace-normalised, must equal
    /// `.notice("\(diagnostic, privacy: .public)")` verbatim - `privacy:
    /// .public` because a `.private` or default-privacy interpolation reads
    /// `<private>` in a Release build, which defeats the point: U-1 is
    /// answered from the user's Release log. The same extracted body must
    /// also assign `lastNeedsYouRaiseDiagnostic = diagnostic`, and build
    /// that value through `let diagnostic = PaneAttentionSignal
    /// .raiseDiagnostic(`.
    ///
    /// Production edit that makes this fail: delete the `Log.attention
    /// .notice` write; log at `.info` or `.debug` (not persisted); drop
    /// `privacy: .public`; log twice per raise; or interpolate anything
    /// other than `diagnostic` into the `.notice(` call - e.g. logging
    /// `event.message` instead, which would leave
    /// `lastNeedsYouRaiseDiagnostic` holding the correct diagnostic while
    /// the persisted log published the raw prompt text, exactly the leak
    /// SP-A1 exists to prevent.
    @Test func theRaiseDiagnosticIsWrittenOnceAtNoticeWithPublicPrivacy() throws {
        let thisFile = URL(fileURLWithPath: #filePath)
        let source = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Flightdeck/Session/PaneSession.swift")
        let raw = try String(contentsOf: source, encoding: .utf8)
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)

        let body = try #require(
            Self.functionBody(named: "func applyHookEvent(_ event: HookEvent, at now: Date)", in: stripped),
            "premise: applyHookEvent(_:at:) not found in PaneSession.swift; the scan's anchor is stale"
        )
        try #require(body.contains("attentionSignal.applying("), "premise: the extracted body is the hook-event path")

        let noticeCalls = Self.callTexts(of: ".notice(", in: body)
        #expect(noticeCalls.count == 1, "expected exactly one .notice( write per raise path in applyHookEvent(_:at:), found \(noticeCalls.count)")
        if let call = noticeCalls.first {
            let normalized = Self.normalizingWhitespace(call)
            #expect(
                normalized == ".notice(\"\\(diagnostic, privacy: .public)\")",
                "the raise diagnostic is not logged verbatim as .notice(\"\\(diagnostic, privacy: .public)\"), found: \(normalized)"
            )
        }
        #expect(body.contains("lastNeedsYouRaiseDiagnostic = diagnostic"), "applyHookEvent(_:at:) does not store the built diagnostic in lastNeedsYouRaiseDiagnostic")
        #expect(body.contains("let diagnostic = PaneAttentionSignal.raiseDiagnostic("), "applyHookEvent(_:at:) does not build diagnostic through PaneAttentionSignal.raiseDiagnostic(event:paneID:)")
    }

    /// Scanner self-test, so an empty `callTexts` result can never be a
    /// broken matcher, and so a `normalizingWhitespace` that fails to
    /// collapse a multi-line call (or that mangles single-line text) can
    /// never make `theRaiseDiagnosticIsWrittenOnceAtNoticeWithPublicPrivacy`
    /// pass or fail for the wrong reason. No production edit makes this
    /// fail.
    @Test func theScanHelpersFindAKnownBodyAndCall() throws {
        let text = "func f(a: Int) {\n  if x { y() }\n  Log.attention.notice(\"\\(d, privacy: .public)\")\n}\nfunc g() {}"
        let body = try #require(Self.functionBody(named: "func f(a: Int)", in: text))
        #expect(body.contains("y()"))
        #expect(!body.contains("func g"))
        let calls = Self.callTexts(of: ".notice(", in: body)
        #expect(calls.count == 1)
        #expect(calls.first?.contains("privacy: .public") == true)
        #expect(Self.callTexts(of: ".notice(", in: "Log.x.info(\"a\")").isEmpty)

        #expect(Self.normalizingWhitespace("  a\n\tb   c ") == "a b c")
        #expect(Self.normalizingWhitespace(".notice(\"\\(d,\n    privacy: .public)\")") == ".notice(\"\\(d, privacy: .public)\")")
    }

    // MARK: - Row A2: a subagent raise names the agent type

    /// **Row A2**, and the plan's section 5.1 literal verbatim, reached from
    /// the wire: the payload is plan section 1.6's measured `default`-mode
    /// subagent `PermissionRequest` shape (`agent_id`
    /// `ab6fc5d6e3636c6f0`, `agent_type` `general-purpose`), decoded by
    /// `HookEvent.decode`. The agent's id is never logged, only its presence
    /// and type.
    ///
    /// Production edit that makes this fail: render `agent=present(<id>)`
    /// instead of the type; or leave `agent_type` undecoded, which renders
    /// `agent=present(-)`.
    @Test func aSubagentRaiseNamesTheAgentType() throws {
        let json = """
        {"hook_event_name":"PermissionRequest","session_id":"\(Self.sessionUUIDString)",\
        "agent_id":"\(Self.secretAgentID)","agent_type":"general-purpose",\
        "tool_name":"Write","permission_mode":"default",\
        "cwd":"\(Self.secretCwd)","transcript_path":"\(Self.secretTranscript)",\
        "prompt_id":"\(Self.secretPromptID)","permission_suggestions":[]}
        """
        let event = try #require(HookEvent.decode(Data(json.utf8)), "premise: the measured payload shape decodes")
        try #require(event.agentID == Self.secretAgentID, "premise: agent_id decoded")

        let diagnostic = PaneAttentionSignal.raiseDiagnostic(event: event, paneID: try paneID())

        #expect(diagnostic == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=present(general-purpose) tool=Write permission_mode=default session=0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d")
        Self.assertNoExcludedField(diagnostic)
    }

    /// **Row A2's edge.** An `agent_id` with no `agent_type` renders
    /// `agent=present(-)`, never `agent=absent`: a subagent whose type a
    /// future CLI stops sending must still read as a subagent.
    ///
    /// Production edit that makes this fail: key agent presence off
    /// `agentType` instead of `agentID`.
    @Test func anAgentIDWithNoTypeRendersPresentDash() throws {
        let event = HookEvent(hookEventName: "PermissionRequest", sessionID: try sessionID(), agentID: Self.secretAgentID, toolName: "Bash", permissionMode: "default")

        let diagnostic = PaneAttentionSignal.raiseDiagnostic(event: event, paneID: try paneID())

        #expect(diagnostic == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=present(-) tool=Bash permission_mode=default session=0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d")
        Self.assertNoExcludedField(diagnostic)
    }

    // MARK: - Row A3: a Notification raise names its type, never its message

    /// **Row A3.** A raising `Notification` (`permission_prompt`) leaves a
    /// diagnostic naming the type and excluding the `message`, which is
    /// where a prompt's text can arrive. Checked at the session, so the
    /// stored line is the one `applyHookEvent` produced.
    ///
    /// **Fixture changed 2026-09-25 (Background Agent Attention, N1):**
    /// this used `idle_prompt`, which no longer raises; `permission_prompt`
    /// is still in `raisingNotificationTypes`, so the row's subject (the
    /// diagnostic's shape for a Notification raise) is unchanged.
    ///
    /// Production edit that makes this fail: log `event.message` (or the
    /// signal's `needsYouReason`, which holds it); or omit
    /// `notification_type`.
    @Test func aNotificationRaiseNamesItsType() throws {
        let session = try makeSession(cli: .claude)
        let event = HookEvent(
            hookEventName: "Notification",
            sessionID: try sessionID(),
            notificationType: "permission_prompt",
            message: Self.secretMessage,
            cwd: Self.secretCwd,
            transcriptPath: Self.secretTranscript,
            permissionMode: "auto"
        )

        session.applyHookEvent(event, at: epoch)
        try #require(session.attentionSignal.needsYouSince == epoch, "premise: permission_prompt raises (SP-A3, unchanged)")

        #expect(session.lastNeedsYouRaiseDiagnostic == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=Notification notification_type=permission_prompt agent=absent tool=- permission_mode=auto session=0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d")
        Self.assertNoExcludedField(session.lastNeedsYouRaiseDiagnostic)
    }

    // MARK: - Row A4 / SP-A2: the predicate agrees with the machine

    /// **Row A4, SP-A2.** For every fixture event on every CLI kind,
    /// `raiseReason(for:kind:)` is non-`nil` exactly when a fresh signal's
    /// `applying` raises, and equals the reason it records. The fixture
    /// covers every lifecycle event name the machine switches on, a Codex-
    /// only and an unknown name, and every `notification_type` in both
    /// production sets plus an unknown one and an absent one. The Codex
    /// `PermissionRequest` (V-CX7) is the row's named case: no raise, so no
    /// reason.
    ///
    /// **Corrected: `applying` is not an independent oracle any more.**
    /// Since the Pane Actions slice 1 refactor, `applying(_:kind:at:)`
    /// derives its own raising decisions from `Self.raiseReason(for:kind:)`
    /// (see that method's call sites inside `PaneAttentionSignal.swift`), so
    /// a change to `raiseReason` moves `applying`'s output with it and the
    /// loop below can never observe the two disagreeing. What the loop
    /// still catches is the one drift `raiseReason` cannot cause: a raise
    /// added to (or removed from) `applying` directly, OUTSIDE
    /// `raiseReason` - plan row SP-A2, the exact drift the shared predicate
    /// exists to make impossible.
    ///
    /// Production edit that makes this fail: make `applying` raise (or stop
    /// raising) for some event by a path that does not go through
    /// `raiseReason` for that decision.
    ///
    /// A `raiseReason` edit is caught elsewhere in the suite, not by this
    /// loop: returning a reason for `agent_completed` is caught by
    /// `PaneAttentionSignalTests.notificationWithAKnownNonRaisingTypeDoesNotRaise`
    /// (it calls `applying` directly and asserts it does not raise for that
    /// type; since `applying` now raises whenever `raiseReason` does, that
    /// edit makes `applying` raise too, and that test catches it). Returning
    /// a reason for a Codex `PermissionRequest` is caught by this test's own
    /// direct assertion below (`raiseReason(for: codexPermission, kind:
    /// .codex) == nil`), which reads `raiseReason` alone and never goes
    /// through `applying`.
    @Test func raiseReasonAgreesWithApplyingForEveryFixtureEvent() throws {
        var events: [HookEvent] = [
            HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"),
            HookEvent(hookEventName: "PreToolUse", promptID: "p1", toolName: "Bash"),
            HookEvent(hookEventName: "PermissionRequest", promptID: "p1", toolName: "Write", permissionMode: "default"),
            HookEvent(hookEventName: "PermissionRequest", agentID: Self.secretAgentID, toolName: "Write", agentType: "general-purpose"),
            HookEvent(hookEventName: "Stop", promptID: "p1"),
            // Background Agent Attention, row N4: the two newly registered
            // lifecycle events, with and without a snapshot, the
            // agent-carrying `Stop` (row A31), and `StopFailure`. None may
            // raise, and `raiseReason` must agree.
            HookEvent(hookEventName: "SubagentStart", promptID: "p1", agentID: Self.secretAgentID, agentType: "general-purpose"),
            HookEvent(hookEventName: "SubagentStop", promptID: "p1", agentID: Self.secretAgentID, agentType: "general-purpose"),
            HookEvent(hookEventName: "SubagentStop", promptID: "p1", agentID: Self.secretAgentID, agentType: "", backgroundTasks: [HookBackgroundTask(id: Self.secretAgentID, type: "subagent", status: "running")]),
            HookEvent(hookEventName: "Stop", promptID: "p1", agentID: Self.secretAgentID),
            HookEvent(hookEventName: "Stop", promptID: "p2", backgroundTasks: [HookBackgroundTask(id: "a1", type: "subagent", status: "running")]),
            HookEvent(hookEventName: "StopFailure", promptID: "p1"),
            HookEvent(hookEventName: "SessionStart", source: "startup"),
            HookEvent(hookEventName: "Interrupt"),
            HookEvent(hookEventName: "SomeFutureEvent"),
            HookEvent(hookEventName: "Notification"),
            HookEvent(hookEventName: "Notification", notificationType: "brand_new_type_2027", message: "m"),
        ]
        let typedTypes = ["permission_prompt", "idle_prompt", "agent_needs_input", "agent_completed", "auth_success", "push_notification"]
        let allTypes = Set(typedTypes)
            .union(PaneAttentionSignal.raisingNotificationTypes)
            .union(PaneAttentionSignal.nonRaisingNotificationTypes)
        for type in allTypes.sorted() {
            events.append(HookEvent(hookEventName: "Notification", notificationType: type, message: "message for \(type)"))
            events.append(HookEvent(hookEventName: "Notification", notificationType: type))
        }

        let kinds = CLIKind.allCases
        try #require(kinds.contains(.claude) && kinds.contains(.codex), "premise: both agent CLIs are in the fixture")

        for kind in kinds {
            let oracle = events.map { PaneAttentionSignal().applying($0, kind: kind, at: epoch).needsYouReason }
            let raisingCount = oracle.filter { $0 != nil }.count
            try #require(raisingCount > 0, "premise: the fixture has a raising event for \(kind)")
            try #require(raisingCount < oracle.count, "premise: the fixture has a non-raising event for \(kind)")

            for (event, expected) in zip(events, oracle) {
                let actual = PaneAttentionSignal.raiseReason(for: event, kind: kind)
                #expect(actual == expected, "raiseReason disagrees with applying for \(event.hookEventName)/\(event.notificationType ?? "-") on \(kind): \(actual ?? "nil") vs \(expected ?? "nil")")
            }
        }

        // The row's named case, stated on its own.
        let codexPermission = HookEvent(hookEventName: "PermissionRequest", promptID: "t1", toolName: "shell")
        #expect(PaneAttentionSignal.raiseReason(for: codexPermission, kind: .codex) == nil, "a Codex PermissionRequest must not have a raise reason (V-CX7)")
        #expect(PaneAttentionSignal.raiseReason(for: codexPermission, kind: .claude) != nil, "the identical Claude PermissionRequest must")
    }

    /// **Row A4 at the session.** A Codex `PermissionRequest` raises
    /// nothing and so records no diagnostic; the identical event on a
    /// Claude pane records one. A non-raising `Notification` records none on
    /// either.
    ///
    /// Production edit that makes this fail: build and store the diagnostic
    /// for every `PermissionRequest` (or every event) instead of gating it
    /// on `raiseReason(for:kind:)`; or drop the store.
    @Test func aCodexPermissionRequestRecordsNoDiagnosticWhileAClaudeOneDoes() throws {
        let event = try mainPermissionRequest()
        let quiet = HookEvent(hookEventName: "Notification", sessionID: try sessionID(), notificationType: "agent_completed", message: Self.secretMessage)

        let codex = try makeSession(cli: .codex)
        codex.applyHookEvent(quiet, at: epoch)
        codex.applyHookEvent(event, at: epoch)
        try #require(codex.attentionSignal.needsYouSince == nil, "premise: the Codex PermissionRequest did not raise (S1)")
        #expect(codex.lastNeedsYouRaiseDiagnostic == nil, "a Codex PermissionRequest left a raise diagnostic")

        let claude = try makeSession(cli: .claude)
        claude.applyHookEvent(quiet, at: epoch)
        try #require(claude.attentionSignal.needsYouSince == nil, "premise: agent_completed does not raise")
        #expect(claude.lastNeedsYouRaiseDiagnostic == nil, "a non-raising Notification left a raise diagnostic")
        claude.applyHookEvent(event, at: epoch)
        try #require(claude.attentionSignal.needsYouSince == epoch, "premise: the Claude PermissionRequest raised")
        #expect(claude.lastNeedsYouRaiseDiagnostic == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=Write permission_mode=default session=0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d")
    }

    // MARK: - Row A5: a raise while already raised still logs

    /// **Row A5.** A second raise while needs-you is already raised leaves
    /// the signal unchanged (the premise, `#require`d), and still records a
    /// fresh diagnostic. The second event differs only in its tool, so the
    /// stored line changing to `tool=Bash` proves it was rebuilt rather than
    /// left over.
    ///
    /// Production edit that makes this fail: build the diagnostic inside
    /// `applyHookEvent`'s `if next != attentionSignal` guard.
    @Test func aSecondRaiseWhileRaisedStillLogs() throws {
        let session = try makeSession(cli: .claude)

        session.applyHookEvent(try mainPermissionRequest(tool: "Write"), at: epoch)
        let afterFirst = session.attentionSignal
        try #require(afterFirst.needsYouSince == epoch, "premise: the first PermissionRequest raised")
        #expect(session.lastNeedsYouRaiseDiagnostic == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=Write permission_mode=default session=0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d")

        session.applyHookEvent(try mainPermissionRequest(tool: "Bash"), at: epoch.addingTimeInterval(5))
        try #require(session.attentionSignal == afterFirst, "premise: the second raise left the signal unchanged, so the change guard would skip it")

        #expect(session.lastNeedsYouRaiseDiagnostic == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=Bash permission_mode=default session=0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d")
    }

    // MARK: - Rows A6 and A7: absent and odd fields

    /// **Rows A6 and A7.** Every optional field absent renders `-` (and no
    /// agent renders `agent=absent`). A `permission_mode` with trailing
    /// junk, or a value no CLI sends today, is logged verbatim, never
    /// parsed, normalised or dropped. The positive control is the known
    /// value `default`.
    ///
    /// Production edit that makes this fail: parse `permission_mode` into an
    /// enum and log its case (or `-` for an unknown value); trim or
    /// sanitise the value; or render an absent field as `nil` or an empty
    /// string.
    @Test func aDiagnosticToleratesAbsentFields() throws {
        let pane = try paneID()

        let bare = PaneAttentionSignal.raiseDiagnostic(event: HookEvent(hookEventName: "PermissionRequest"), paneID: pane)
        #expect(bare == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=- permission_mode=- session=-")

        let junk = PaneAttentionSignal.raiseDiagnostic(event: HookEvent(hookEventName: "PermissionRequest", permissionMode: "auto\u{0}x"), paneID: pane)
        #expect(junk == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=- permission_mode=auto\u{0}x session=-")

        let unknown = PaneAttentionSignal.raiseDiagnostic(event: HookEvent(hookEventName: "PermissionRequest", permissionMode: "someFutureMode"), paneID: pane)
        #expect(unknown == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=- permission_mode=someFutureMode session=-")

        let known = PaneAttentionSignal.raiseDiagnostic(event: HookEvent(hookEventName: "PermissionRequest", permissionMode: "default"), paneID: pane)
        #expect(known == "needs-you raised: pane=5E1F0C2A-9B3D-4E6F-8A1B-2C3D4E5F6A7B event=PermissionRequest notification_type=- agent=absent tool=- permission_mode=default session=-")
    }

    /// **Row A6/A7 at the wire.** `permission_mode` and `agent_type` decode
    /// when present as strings, and a non-string value for either is a
    /// per-field `nil` that never costs the event or its other fields (the
    /// same F12 tolerance every optional `HookEvent` field has).
    ///
    /// Production edit that makes this fail: leave either field undecoded
    /// (the positive arm), or decode it with a bare `decodeIfPresent`
    /// instead of `decodeTolerantString` (the tolerance arm: the whole event
    /// decodes to `nil`).
    @Test func permissionModeAndAgentTypeDecodeTolerantly() throws {
        let good = """
        {"hook_event_name":"PermissionRequest","permission_mode":"default","agent_id":"a1","agent_type":"general-purpose","tool_name":"Write"}
        """
        let decoded = try #require(HookEvent.decode(Data(good.utf8)), "premise: a well-formed payload decodes")
        #expect(decoded.permissionMode == "default")
        #expect(decoded.agentType == "general-purpose")

        let odd = """
        {"hook_event_name":"PermissionRequest","permission_mode":42,"agent_type":{"nested":true},"tool_name":"Write"}
        """
        let tolerated = try #require(HookEvent.decode(Data(odd.utf8)), "a non-string permission_mode or agent_type threw the whole event away")
        #expect(tolerated.permissionMode == nil)
        #expect(tolerated.agentType == nil)
        #expect(tolerated.toolName == "Write", "a sibling field was lost alongside the malformed one")
        #expect(tolerated.hookEventName == "PermissionRequest")
    }

    // MARK: - Scan helpers

    /// The brace-balanced body (between, and excluding, the outer braces)
    /// of the first declaration whose text starts with `signature`, in
    /// comment-stripped source. String literals are not tracked; the bodies
    /// this reads contain no brace inside a literal.
    static func functionBody(named signature: String, in source: String) -> String? {
        guard let start = source.range(of: signature) else { return nil }
        guard let open = source[start.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            let c = source[index]
            if c == "{" { depth += 1 }
            if c == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[source.index(after: open)..<index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// The full text of every call beginning with `opener` (which ends in
    /// `(`) in `text`, through its balancing `)`.
    static func callTexts(of opener: String, in text: String) -> [String] {
        var results: [String] = []
        var searchStart = text.startIndex
        while let found = text.range(of: opener, range: searchStart..<text.endIndex) {
            var depth = 1
            var index = found.upperBound
            while index < text.endIndex, depth > 0 {
                let c = text[index]
                if c == "(" { depth += 1 }
                if c == ")" { depth -= 1 }
                index = text.index(after: index)
            }
            results.append(String(text[found.lowerBound..<index]))
            searchStart = index
        }
        return results
    }

    /// Collapses every run of whitespace (spaces, tabs, newlines) to a
    /// single space and trims the ends, so a call broken across lines by
    /// formatting still compares equal to its single-line form. Does not
    /// touch non-whitespace characters, so it never masks a real content
    /// difference (e.g. `diagnostic` vs `event.message`).
    static func normalizingWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
