import Foundation
import Testing
@testable import KlassTerm

/// Codex New Thread Adoption, batch A: the pure decision
/// `CodexConversationAdoption.decide`, rows CA1-CA13q of the plan's
/// "Adoption decision" table (decisions D1 and D2).
///
/// **Provenance of every expected value.** The adopted id in every `.adopt`
/// expectation is the event's own `session_id` literal (or the pending
/// literal, rows CA13p), written out below and never read back from
/// `decide`. The three reason strings asserted exactly (`"no session id"`,
/// `"same id"`, `"no stored id"`) are the plan's own (rows CA7b, CA12,
/// CA12b). Every other refusal is asserted as "not an adoption", because
/// the plan names no reason for it; each one is paired with a positive
/// control that differs from it in exactly one input and must adopt, so a
/// fixture that cannot adopt at all cannot pass.
///
/// `isMainSession` is never a literal here: it is computed by the
/// production `MainSessionPredicate.isMainSession` (the same predicate
/// `AttentionCenter.route` uses) over a fake, literal-only `isContained`,
/// with a premise check on its answer before any decision is asserted.
/// Rows CA7 and CA7b go through the production `HookEvent.decode`, so the
/// trailing junk reaches `decide` exactly as the tolerant decoder delivers
/// it.
///
/// All identifiers are synthetic; no test reads `~/.codex` or a real
/// folder.
@Suite("Codex conversation adoption decision (Codex New Thread Adoption, batch A)")
struct CodexConversationAdoptionDecisionTests {

    // MARK: - Literals

    /// The pane's stored conversation (the abandoned thread in the incident).
    static let a = "c0dea000-0000-4000-8000-00000000000a"
    /// The conversation the TUI moved to (`/new`, `/clear`, `/fork`, `/resume`).
    static let b = "c0deb000-0000-4000-8000-00000000000b"
    /// A pending id left by an earlier refused persist (rows CA13p, CA13q).
    static let p = "c0dec000-0000-4000-8000-00000000000c"

    static let paneFolder = "/private/tmp/kt-codex-adopt/proj"
    static let worktreeCWD = "/private/tmp/kt-codex-adopt/proj/.claude/worktrees/agent-a0000000000000001"
    static let siblingCWD = "/private/tmp/kt-codex-adopt/proj2"
    static let outsideCWD = "/private/tmp/kt-codex-adopt-other"
    static let unresolvableCWD = "/private/tmp/kt-codex-adopt/unresolvable"

    static func uuid(_ string: String) throws -> UUID {
        try #require(UUID(uuidString: string), "fixture: the literal is a UUID")
    }

    /// Component-wise containment on literals, no filesystem. `nil` (cannot
    /// resolve) for any query about `unresolvableCWD`.
    static func fakeIsContained(_ candidate: String, _ ancestor: String) -> Bool? {
        if candidate.hasPrefix(unresolvableCWD) { return nil }
        let candidateComponents = candidate.split(separator: "/")
        let ancestorComponents = ancestor.split(separator: "/")
        guard candidateComponents.count >= ancestorComponents.count else { return false }
        return Array(candidateComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    static func isMain(_ event: HookEvent) -> Bool {
        MainSessionPredicate.isMainSession(event, paneFolder: paneFolder, isContained: fakeIsContained)
    }

    /// `decide` with `isMainSession` computed by the production predicate.
    static func decide(
        _ event: HookEvent,
        stored: UUID?,
        pending: UUID? = nil,
        confirmed: Bool
    ) -> CodexConversationAdoption.Decision {
        CodexConversationAdoption.decide(
            event: event,
            storedID: stored,
            pendingID: pending,
            storedIDConfirmedThisGeneration: confirmed,
            isMainSession: isMain(event)
        )
    }

    static func adopts(_ decision: CodexConversationAdoption.Decision) -> Bool {
        if case .adopt = decision { return true }
        return false
    }

    /// A main-session event: no `agent_id`, `cwd` is the pane folder.
    static func mainEvent(_ name: String, id: UUID?, source: String? = nil) -> HookEvent {
        HookEvent(hookEventName: name, sessionID: id, cwd: paneFolder, source: source)
    }

    // MARK: - Adopting rows

    struct AdoptRow: Sendable, CustomTestStringConvertible {
        let row: String
        let eventName: String
        let source: String?
        let confirmed: Bool
        let pending: String?
        let eventID: String
        /// Always a literal from the top of the file, equal to `eventID`.
        let expectedAdoptedID: String

        var testDescription: String { row }
    }

    static let adoptRows: [AdoptRow] = {
        let b = CodexConversationAdoptionDecisionTests.b
        let p = CodexConversationAdoptionDecisionTests.p
        return [
            AdoptRow(row: "CA1 clear, confirmed", eventName: "SessionStart", source: "clear", confirmed: true, pending: nil, eventID: b, expectedAdoptedID: b),
            AdoptRow(row: "CA2 startup (the incident's /new), confirmed", eventName: "SessionStart", source: "startup", confirmed: true, pending: nil, eventID: b, expectedAdoptedID: b),
            AdoptRow(row: "CA3 fork, confirmed", eventName: "SessionStart", source: "fork", confirmed: true, pending: nil, eventID: b, expectedAdoptedID: b),
            AdoptRow(row: "CA4 resume (in-TUI /resume), confirmed", eventName: "SessionStart", source: "resume", confirmed: true, pending: nil, eventID: b, expectedAdoptedID: b),
            AdoptRow(row: "CA5b startup, not confirmed", eventName: "SessionStart", source: "startup", confirmed: false, pending: nil, eventID: b, expectedAdoptedID: b),
            AdoptRow(row: "CA5b clear, not confirmed", eventName: "SessionStart", source: "clear", confirmed: false, pending: nil, eventID: b, expectedAdoptedID: b),
            AdoptRow(row: "CA5b fork, not confirmed (D2: fork is a new-thread source)", eventName: "SessionStart", source: "fork", confirmed: false, pending: nil, eventID: b, expectedAdoptedID: b),
            AdoptRow(row: "CA13p pending retry on SessionStart compact", eventName: "SessionStart", source: "compact", confirmed: true, pending: p, eventID: p, expectedAdoptedID: p),
            AdoptRow(row: "CA13p pending retry on SessionStart with no source", eventName: "SessionStart", source: nil, confirmed: true, pending: p, eventID: p, expectedAdoptedID: p),
            AdoptRow(row: "CA13p pending retry on an unconfirmed resume", eventName: "SessionStart", source: "resume", confirmed: false, pending: p, eventID: p, expectedAdoptedID: p),
            AdoptRow(row: "CA13p pending retry on UserPromptSubmit", eventName: "UserPromptSubmit", source: nil, confirmed: true, pending: p, eventID: p, expectedAdoptedID: p),
            AdoptRow(row: "CA13p pending retry on PreToolUse", eventName: "PreToolUse", source: nil, confirmed: true, pending: p, eventID: p, expectedAdoptedID: p),
            AdoptRow(row: "CA13p pending retry on PermissionRequest", eventName: "PermissionRequest", source: nil, confirmed: true, pending: p, eventID: p, expectedAdoptedID: p),
            AdoptRow(row: "CA13p pending retry on Stop", eventName: "Stop", source: nil, confirmed: true, pending: p, eventID: p, expectedAdoptedID: p),
            AdoptRow(row: "CA13p control: a pending id does not block a new-thread SessionStart for another id", eventName: "SessionStart", source: "clear", confirmed: true, pending: p, eventID: b, expectedAdoptedID: b),
        ]
    }()

    /// **Rows CA1, CA2, CA3, CA4, CA5b and CA13p, one theory row each.**
    /// With stored A: a main-session `SessionStart` whose `source` is
    /// exactly `startup`, `clear` or `fork` adopts its id whether or not the
    /// generation has confirmed A (D2); `resume` adopts once A is confirmed;
    /// and an id equal to a pending refused-persist id is retried on any
    /// main-session event, before the event-name and source checks (plan
    /// Step 1 order). The last row proves a pending id does not shadow an
    /// ordinary new-thread adoption of a different id.
    ///
    /// Production edit that makes this fail: drop any source from the
    /// adopting set (CA1-CA3, CA5b); require confirmation for `startup`,
    /// `clear` or `fork` (CA5b); refuse a confirmed `resume` (CA4); move the
    /// pending check after the `SessionStart`-only or source check (CA13p
    /// rows on other events, `compact`, no source, unconfirmed resume); or
    /// return the stored id instead of the event's.
    @Test(arguments: CodexConversationAdoptionDecisionTests.adoptRows)
    func aMainSessionEventAdoptsPerD2AndThePendingRetry(_ row: AdoptRow) throws {
        let stored = try Self.uuid(Self.a)
        let eventID = try Self.uuid(row.eventID)
        let expected = try Self.uuid(row.expectedAdoptedID)
        let pending = try row.pending.map { try Self.uuid($0) }
        let event = Self.mainEvent(row.eventName, id: eventID, source: row.source)

        try #require(Self.isMain(event), "premise: the row's event is the main session")
        try #require(eventID != stored, "premise: the event names an id other than the stored one")

        let decision = Self.decide(event, stored: stored, pending: pending, confirmed: row.confirmed)
        #expect(decision == .adopt(expected), "\(row.row)")
    }

    // MARK: - CA5, the corrected AT10

    /// **Row CA5 (SP3), the corrected AT10.** KlassTerm launched `codex
    /// resume A` and the first `SessionStart source:resume` names B before
    /// this generation ever confirmed A: not adopted. Paired positive: the
    /// identical event once A is confirmed adopts B (row CA4), so the
    /// confirmation flag is the only thing that refuses it.
    ///
    /// Production edit that makes this fail: drop the
    /// `storedIDConfirmedThisGeneration` check from the `resume` branch; or
    /// treat `resume` as a new-thread source.
    @Test func anUnconfirmedResumeNamingAnotherIDIsNotAdopted() throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)
        let event = Self.mainEvent("SessionStart", id: reported, source: "resume")
        try #require(Self.isMain(event), "premise: the resume event is the main session")

        let refused = Self.decide(event, stored: stored, confirmed: false)
        #expect(!Self.adopts(refused), "an unconfirmed resume reporting another id must not adopt")

        let permitted = Self.decide(event, stored: stored, confirmed: true)
        #expect(permitted == .adopt(reported), "control: the same resume adopts once the stored id is confirmed")
    }

    // MARK: - CA6, compact

    /// **Row CA6.** `SessionStart source:compact` naming B is never adopted,
    /// confirmed or not. Paired positive: the same event with `source:clear`
    /// adopts B in both confirmation states.
    ///
    /// Production edit that makes this fail: treat any `SessionStart` with a
    /// new id as a switch; or add `compact` to the adopting sources.
    @Test(arguments: [true, false])
    func aCompactSessionStartIsNeverAdopted(confirmed: Bool) throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)
        let compact = Self.mainEvent("SessionStart", id: reported, source: "compact")
        try #require(Self.isMain(compact), "premise: the compact event is the main session")

        #expect(!Self.adopts(Self.decide(compact, stored: stored, confirmed: confirmed)), "compact must not adopt")

        let clear = Self.mainEvent("SessionStart", id: reported, source: "clear")
        #expect(Self.decide(clear, stored: stored, confirmed: confirmed) == .adopt(reported), "control: clear adopts")
    }

    // MARK: - CA7, trailing junk and near misses in `source`

    struct SourceJunkRow: Sendable, CustomTestStringConvertible {
        let label: String
        /// Spliced verbatim into the JSON object after `cwd`.
        let jsonFragment: String
        /// What the tolerant decoder must hand on (premise).
        let expectedDecodedSource: String?

        var testDescription: String { label }
    }

    static let sourceJunkRows: [SourceJunkRow] = [
        SourceJunkRow(label: "trailing space", jsonFragment: #","source":"clear ""#, expectedDecodedSource: "clear "),
        SourceJunkRow(label: "trailing newline", jsonFragment: #","source":"clear\n""#, expectedDecodedSource: "clear\n"),
        SourceJunkRow(label: "trailing letter", jsonFragment: #","source":"clearx""#, expectedDecodedSource: "clearx"),
        SourceJunkRow(label: "upper case", jsonFragment: #","source":"CLEAR""#, expectedDecodedSource: "CLEAR"),
        SourceJunkRow(label: "empty string", jsonFragment: ",\"source\":\"\"", expectedDecodedSource: ""),
        SourceJunkRow(label: "absent", jsonFragment: "", expectedDecodedSource: nil),
        SourceJunkRow(label: "JSON null", jsonFragment: #","source":null"#, expectedDecodedSource: nil),
        SourceJunkRow(label: "non-string", jsonFragment: #","source":5"#, expectedDecodedSource: nil),
    ]

    static func sessionStartJSON(sessionID: String, fragment: String) -> Data {
        Data((#"{"hook_event_name":"SessionStart","session_id":""# + sessionID + #"","cwd":""# + paneFolder + "\"" + fragment + "}").utf8)
    }

    /// **Row CA7 (and CU5's fail-safe).** A `source` that is not exactly one
    /// of the adopting strings never adopts: trailing whitespace or letters,
    /// another case, empty, absent, `null`, or a non-string the tolerant
    /// decoder turns into `nil`. Every payload goes through
    /// `HookEvent.decode`, with a premise on the decoded `source`. Paired
    /// positive per row: the same payload with exactly `"clear"` adopts B.
    /// The generation is confirmed, so a `resume`-like near miss could not
    /// be refused by the confirmation rule instead.
    ///
    /// Production edit that makes this fail: trim or case-fold `source`
    /// before matching; match by prefix or `contains`; or treat a missing
    /// `source` as `startup`.
    @Test(arguments: CodexConversationAdoptionDecisionTests.sourceJunkRows)
    func aSourceThatIsNotAnExactMatchNeverAdopts(_ row: SourceJunkRow) throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)

        let event = try #require(HookEvent.decode(Self.sessionStartJSON(sessionID: Self.b, fragment: row.jsonFragment)), "premise: the junk payload still decodes")
        #expect(event.hookEventName == "SessionStart")
        #expect(event.sessionID == reported)
        #expect(event.source == row.expectedDecodedSource, "premise: the decoder hands on the junk unchanged")
        try #require(Self.isMain(event), "premise: the decoded event is the main session")

        #expect(!Self.adopts(Self.decide(event, stored: stored, confirmed: true)), "a near-miss source must not adopt")

        let exact = try #require(HookEvent.decode(Self.sessionStartJSON(sessionID: Self.b, fragment: #","source":"clear""#)), "premise: the exact payload decodes")
        #expect(exact.source == "clear")
        #expect(Self.decide(exact, stored: stored, confirmed: true) == .adopt(reported), "control: an exact clear adopts")
    }

    // MARK: - CA7b, trailing junk in `session_id`

    /// Each is the B literal with junk appended; `UUID(uuidString:)` accepts
    /// only the bare 36-character form.
    static let sessionIDJunkSuffixes: [String] = ["x", " ", #"\n"#]

    /// **Row CA7b.** A `session_id` with trailing junk decodes to `nil`
    /// through the existing `UUID(uuidString:)`, and the decision is
    /// `.ignore("no session id")` (the plan's reason), even when the pending
    /// id is B, because the missing id is checked first. Paired positive:
    /// the bare id adopts B.
    ///
    /// Production edits that make this fail: use a different reason string
    /// for a missing id; or salvage a UUID from the junk in `HookEvent`'s
    /// decoder (the decoded-id expectation fails and B is adopted). Checking
    /// `isMainSession` before the event's id (p17) is equivalent for this
    /// body and survives: the event is the main session, so either order
    /// returns `no session id`. Only a non-main event with a missing id
    /// would tell the two orders apart, and none is driven here.
    @Test(arguments: CodexConversationAdoptionDecisionTests.sessionIDJunkSuffixes)
    func aSessionIDWithTrailingJunkIsIgnoredAsMissing(suffix: String) throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)

        let event = try #require(HookEvent.decode(Self.sessionStartJSON(sessionID: Self.b + suffix, fragment: #","source":"clear""#)), "premise: the payload decodes")
        #expect(event.hookEventName == "SessionStart")
        #expect(event.source == "clear")
        #expect(event.sessionID == nil, "premise: the junk id decodes to nil")
        try #require(Self.isMain(event), "premise: the event is otherwise the main session")

        #expect(Self.decide(event, stored: stored, confirmed: true) == .ignore("no session id"))
        #expect(Self.decide(event, stored: stored, pending: reported, confirmed: true) == .ignore("no session id"))

        let bare = try #require(HookEvent.decode(Self.sessionStartJSON(sessionID: Self.b, fragment: #","source":"clear""#)), "premise: the bare payload decodes")
        #expect(bare.sessionID == reported)
        #expect(Self.decide(bare, stored: stored, confirmed: true) == .adopt(reported), "control: the bare id adopts")
    }

    // MARK: - CA8, CA9, CA10: not the main session

    struct NotMainRow: Sendable, CustomTestStringConvertible {
        let row: String
        let agentID: String?
        let cwd: String?

        var testDescription: String { row }
    }

    static let notMainRows: [NotMainRow] = [
        NotMainRow(row: "CA8 agent_id set, pane cwd", agentID: "a0000000000000001", cwd: CodexConversationAdoptionDecisionTests.paneFolder),
        NotMainRow(row: "CA9 no cwd", agentID: nil, cwd: nil),
        NotMainRow(row: "CA9 cwd outside the pane folder", agentID: nil, cwd: CodexConversationAdoptionDecisionTests.outsideCWD),
        NotMainRow(row: "CA9 sibling folder sharing the string prefix", agentID: nil, cwd: CodexConversationAdoptionDecisionTests.siblingCWD),
        NotMainRow(row: "CA9 cwd that cannot be resolved", agentID: nil, cwd: CodexConversationAdoptionDecisionTests.unresolvableCWD),
        NotMainRow(row: "CA10 worktree sub-session cwd", agentID: nil, cwd: CodexConversationAdoptionDecisionTests.worktreeCWD),
    ]

    /// **Rows CA8, CA9, CA10 (SP1).** A `SessionStart source:clear` naming B
    /// that is not the main session (an `agent_id`; no `cwd`; a `cwd`
    /// outside, beside, or unresolvable; a `.claude/worktrees` sub-session)
    /// is not adopted, with the generation confirmed. A premise checks the
    /// production predicate's answer. Paired positive: the same event with
    /// no `agent_id` and the pane folder as `cwd` is main and adopts B.
    ///
    /// Production edit that makes this fail: drop the `isMainSession` guard
    /// in `decide`; or ignore `isMainSession` for `SessionStart`.
    @Test(arguments: CodexConversationAdoptionDecisionTests.notMainRows)
    func aSessionStartThatIsNotTheMainSessionIsNotAdopted(_ row: NotMainRow) throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)
        let event = HookEvent(hookEventName: "SessionStart", sessionID: reported, agentID: row.agentID, cwd: row.cwd, source: "clear")
        try #require(!Self.isMain(event), "premise: the production predicate says this is not the main session")

        #expect(!Self.adopts(Self.decide(event, stored: stored, confirmed: true)), "\(row.row)")

        let control = Self.mainEvent("SessionStart", id: reported, source: "clear")
        try #require(Self.isMain(control), "premise: the control is the main session")
        #expect(Self.decide(control, stored: stored, confirmed: true) == .adopt(reported), "control: the main-session clear adopts")
    }

    // MARK: - CA11, only `SessionStart` adopts

    static let nonSessionStartEvents: [String] = ["UserPromptSubmit", "PreToolUse", "PermissionRequest", "Stop"]

    /// **Row CA11 (SP2).** A main-session `UserPromptSubmit`, `PreToolUse`,
    /// `PermissionRequest` or `Stop` naming B is not adopted, with no
    /// pending id. It is checked twice: without a `source`, and carrying
    /// `source:"clear"`, so an implementation that reads only `source` and
    /// not the event name is caught. Paired positive: `SessionStart
    /// source:clear` naming B adopts.
    ///
    /// Production edit that makes this fail: accept any main-session event
    /// with a new id; or branch on `source` without checking
    /// `hookEventName == "SessionStart"`.
    @Test(arguments: CodexConversationAdoptionDecisionTests.nonSessionStartEvents)
    func onlySessionStartAdopts(eventName: String) throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)
        let bare = Self.mainEvent(eventName, id: reported)
        let withSource = Self.mainEvent(eventName, id: reported, source: "clear")
        try #require(Self.isMain(bare) && Self.isMain(withSource), "premise: both events are the main session")

        #expect(!Self.adopts(Self.decide(bare, stored: stored, confirmed: true)), "a non-SessionStart event must not adopt")
        #expect(!Self.adopts(Self.decide(withSource, stored: stored, confirmed: true)), "a non-SessionStart event carrying source clear must not adopt")

        let sessionStart = Self.mainEvent("SessionStart", id: reported, source: "clear")
        #expect(Self.decide(sessionStart, stored: stored, confirmed: true) == .adopt(reported), "control: SessionStart clear adopts")
    }

    // MARK: - CA12, the stored id itself

    static let allSources: [String?] = ["startup", "resume", "clear", "fork", "compact", nil]

    /// **Row CA12.** A main-session `SessionStart` naming the stored id is
    /// `.ignore("same id")` (the plan's reason) for every source and both
    /// confirmation states; the caller, not `decide`, marks the generation
    /// confirmed. Paired positive: B with `source:clear` adopts, so the
    /// refusal is the id, not the event.
    ///
    /// Production edit that makes this fail: check the source or the
    /// confirmation before the same-id check (an unconfirmed `resume` or a
    /// `compact` would then give another reason); adopt the stored id again;
    /// or use a different reason string.
    @Test(arguments: CodexConversationAdoptionDecisionTests.allSources, [true, false])
    func aSessionStartNamingTheStoredIDIsSameID(source: String?, confirmed: Bool) throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)
        let same = Self.mainEvent("SessionStart", id: stored, source: source)
        try #require(Self.isMain(same), "premise: the event is the main session")

        #expect(Self.decide(same, stored: stored, confirmed: confirmed) == .ignore("same id"))

        let other = Self.mainEvent("SessionStart", id: reported, source: "clear")
        #expect(Self.decide(other, stored: stored, confirmed: confirmed) == .adopt(reported), "control: another id with clear adopts")
    }

    // MARK: - CA12b, no stored id

    static let adoptingSources: [String] = ["startup", "clear", "fork", "resume"]

    /// **Row CA12b.** With no stored id (a fresh launch's first sight), a
    /// main-session `SessionStart` is `.ignore("no stored id")` (the plan's
    /// reason): first sight stays with `noteDiscoveredSessionID`. Paired
    /// positive: the same event with stored A adopts B; only the stored id
    /// differs (both confirmed).
    ///
    /// Production edit that makes this fail: adopt when nothing is stored
    /// (taking first sight away from `noteDiscoveredSessionID`); or use a
    /// different reason string.
    @Test(arguments: CodexConversationAdoptionDecisionTests.adoptingSources)
    func aSessionStartWithNoStoredIDIsLeftToFirstSight(source: String) throws {
        let stored = try Self.uuid(Self.a)
        let reported = try Self.uuid(Self.b)
        let event = Self.mainEvent("SessionStart", id: reported, source: source)
        try #require(Self.isMain(event), "premise: the event is the main session")

        #expect(Self.decide(event, stored: nil, confirmed: true) == .ignore("no stored id"))

        #expect(Self.decide(event, stored: stored, confirmed: true) == .adopt(reported), "control: with a stored id the same event adopts")
    }

    // MARK: - CA13q, a pending id is retried only from the main session

    struct PendingNotMainRow: Sendable, CustomTestStringConvertible {
        let label: String
        let eventName: String
        let source: String?
        let agentID: String?
        let cwd: String?

        var testDescription: String { label }
    }

    static let pendingNotMainRows: [PendingNotMainRow] = [
        PendingNotMainRow(label: "Stop with agent_id", eventName: "Stop", source: nil, agentID: "a0000000000000001", cwd: CodexConversationAdoptionDecisionTests.paneFolder),
        PendingNotMainRow(label: "UserPromptSubmit with agent_id", eventName: "UserPromptSubmit", source: nil, agentID: "a0000000000000001", cwd: CodexConversationAdoptionDecisionTests.paneFolder),
        PendingNotMainRow(label: "SessionStart clear outside the pane folder", eventName: "SessionStart", source: "clear", agentID: nil, cwd: CodexConversationAdoptionDecisionTests.outsideCWD),
        PendingNotMainRow(label: "Stop from a worktree sub-session", eventName: "Stop", source: nil, agentID: nil, cwd: CodexConversationAdoptionDecisionTests.worktreeCWD),
    ]

    /// **Row CA13q.** With pending id P, a non-main event naming P is not
    /// adopted. Paired positive: the same event name and source from the
    /// main session adopts P (row CA13p), so the main-session guard, not
    /// the event, refuses it.
    ///
    /// Production edit that makes this fail: check the pending id before
    /// `isMainSession`; or retry the pending id on any event that names it.
    @Test(arguments: CodexConversationAdoptionDecisionTests.pendingNotMainRows)
    func aPendingIDIsNotRetriedFromANonMainEvent(_ row: PendingNotMainRow) throws {
        let stored = try Self.uuid(Self.a)
        let pending = try Self.uuid(Self.p)
        let event = HookEvent(hookEventName: row.eventName, sessionID: pending, agentID: row.agentID, cwd: row.cwd, source: row.source)
        try #require(!Self.isMain(event), "premise: the production predicate says this is not the main session")

        #expect(!Self.adopts(Self.decide(event, stored: stored, pending: pending, confirmed: true)), "\(row.label)")

        let control = Self.mainEvent(row.eventName, id: pending, source: row.source)
        try #require(Self.isMain(control), "premise: the control is the main session")
        #expect(Self.decide(control, stored: stored, pending: pending, confirmed: true) == .adopt(pending), "control: the main-session event retries the pending id")
    }
}
