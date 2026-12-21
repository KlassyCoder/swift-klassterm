import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Pane Actions slice 5, the live-pane half of adoption and titles
/// (Amendment 1 sections 3.1-3.3, rows N1-N3, N16-N22, N27, N30, N31,
/// N37-N42; properties SP-N2, SP-N3, SP-N4, SP-N10, SP-N11, SP-N12).
///
/// **Driven through `AttentionCenter.route`**, never by calling the
/// decision functions directly (except row N30, which exists to test the
/// session method against a misclassified event): the route is where the
/// main-session predicate meets the real pane folder, so the tests hold
/// whichever of `route` or `PaneSession` the implementation puts each step
/// in. Real `PaneSession`s spawned through `FakeChildProcessPort`, the
/// `AttentionCenterTests` recipe.
///
/// **Folders are real temp directories whose names contain a space**
/// (Amendment 1 section 7, after `AttentionCenterTests` AT11), and the pane
/// is opened on the UNRESOLVED `FileManager.temporaryDirectory` path
/// (`/var/folders/...`) while every hook's `cwd` is the CANONICAL one
/// (`/private/var/folders/...`), which is what Claude Code reports from
/// `getcwd`. A predicate comparing strings rather than canonical components
/// refuses every event here. The worktree sub-session directory is created
/// for real where a test needs it, so the containment premise holds and only
/// the worktrees exclusion can refuse it.
///
/// Transcript paths in this file are strings only; nothing here reads a
/// transcript (the reading half is `SessionTitleRefreshTests`). No test
/// touches the user's real `~/.claude` or `~/.codex`.
@MainActor
@Suite("Conversation adoption on a live pane (Pane Actions slice 5)")
struct ConversationAdoptionTests {

    // MARK: - Literals (Amendment 1 section 6)

    static let c1 = "00000002-abcd-4000-8000-000000000002"
    static let c2 = "00000003-abcd-4000-8000-000000000003"
    static let d = "00000001-abcd-4000-8000-000000000001"
    static let w = "00000004-abcd-4000-8000-000000000004"
    static let e = "4a1f0c2e-9b7d-4e55-8c21-3f6a0d9e7b10"
    static let worktreeName = "agent-a0000000000000001"

    static let hClear = #"{"session_id":"00000001-abcd-4000-8000-000000000001","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000001-abcd-4000-8000-000000000001.jsonl","cwd":"/private/tmp/fd-vn1/proj","scratchpad_dir":"/private/tmp/x","hook_event_name":"SessionStart","source":"clear"}"#
    static let hResume = #"{"session_id":"00000002-abcd-4000-8000-000000000002","prompt_id":"00000005-abcd-4000-8000-000000000005","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000002-abcd-4000-8000-000000000002.jsonl","cwd":"/private/tmp/fd-vn1/proj","hook_event_name":"SessionStart","source":"resume","model":"claude-haiku-4-5-20251001","seconds_since_last_response":20,"context_tokens":46103,"prompt_cache_likely_expired":false,"estimated_cache_write_usd":0.0922}"#
    static let hSubagent = #"{"session_id":"00000004-abcd-4000-8000-000000000004","prompt_id":"00000006-abcd-4000-8000-000000000006","agent_id":"a0000000000000001","agent_type":"general-purpose","hook_event_name":"SubagentStart","cwd":"/private/tmp/fd-vn1/proj/.claude/worktrees/agent-a0000000000000001","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000004-abcd-4000-8000-000000000004.jsonl"}"#

    static func uuid(_ string: String) throws -> UUID {
        try #require(UUID(uuidString: string), "fixture: \(string) is a UUID")
    }

    /// A transcript path for `id` in the fixture's projects directory. A
    /// string only: nothing in this file reads it.
    static func transcriptPath(_ id: UUID) -> String {
        "/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/\(id.uuidString.lowercased()).jsonl"
    }

    // MARK: - Fixtures

    struct Folder {
        /// The path the pane is opened on (unresolved, `/var/folders/...`).
        let paneFolder: String
        /// What a hook reports as `cwd` (canonical, `/private/var/...`).
        let cwd: String
        /// `<cwd>/.claude/worktrees/agent-a0000000000000001`.
        let worktreeCWD: String
    }

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.adoption-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeFolder(withWorktree: Bool = false) throws -> Folder {
        let url = TestScratch.root
            .appendingPathComponent("klassterm adoption \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let canonical = try CanonicalPathGuard.canonical(url.path)
        let worktree = canonical + "/.claude/worktrees/" + Self.worktreeName
        if withWorktree {
            try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        }
        try #require(url.path.contains(" "), "premise: the pane folder contains a space")
        return Folder(paneFolder: url.path, cwd: canonical, worktreeCWD: worktree)
    }

    /// Records every persist ATTEMPT and every SUCCESSFUL persist the pane
    /// makes through `onSessionIDMinted`, and can refuse the next N.
    @MainActor
    final class PersistLog {
        struct Refused: Error {}
        var refusalsRemaining = 0
        private(set) var attempts: [UUID] = []
        private(set) var persisted: [UUID] = []

        func persist(_ id: UUID) throws {
            attempts.append(id)
            if refusalsRemaining > 0 {
                refusalsRemaining -= 1
                throw Refused()
            }
            persisted.append(id)
        }
    }

    /// A `.running` pane on `folder`, launched with `stored` (so the plan is
    /// `.resume(stored)` and nothing is minted), wired to `log`.
    private func makeRunningPane(
        _ folder: Folder,
        stored: UUID?,
        cli: CLIKind = .claude,
        log: PersistLog,
        id: PaneID = PaneID()
    ) throws -> (PaneSession, FakeChildProcessPort) {
        let port = FakeChildProcessPort()
        let session = PaneSession(
            identity: PaneIdentity(folderPath: folder.paneFolder),
            port: port,
            spawnPermitted: true,
            id: id,
            claudeSessionID: stored,
            cli: cli,
            locator: try Self.succeedingLocator()
        )
        session.onSessionIDMinted = { _, sessionID in try log.persist(sessionID) }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        try #require(session.state == .running, "premise: the pane spawned; got \(session.state)")
        try #require(session.claudeSessionID == stored, "premise: the pane holds its launch id")
        return (session, port)
    }

    private func makeCenter(_ sessions: [PaneSession]) -> AttentionCenter {
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        center.resolvePane = { id in sessions.first(where: { $0.id == id }) }
        return center
    }

    private func register(_ session: PaneSession, in center: AttentionCenter) -> SpawnToken {
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        return token
    }

    private func sessionStart(_ id: UUID?, source: String?, cwd: String?, path: String? = nil, agentID: String? = nil) -> HookEvent {
        HookEvent(hookEventName: "SessionStart", sessionID: id, agentID: agentID, cwd: cwd, transcriptPath: path ?? id.map(Self.transcriptPath), source: source)
    }

    private func event(_ name: String, _ id: UUID?, cwd: String?, path: String? = nil, agentID: String? = nil, promptID: String? = nil) -> HookEvent {
        HookEvent(hookEventName: name, sessionID: id, promptID: promptID, agentID: agentID, cwd: cwd, transcriptPath: path ?? id.map(Self.transcriptPath))
    }

    /// A V-N1 fixture with its `cwd` replaced (the recorded
    /// `/private/tmp/fd-vn1/proj` does not exist on the test host), and,
    /// when `id` is given, its `session_id` and `transcript_path` too.
    private func verbatim(_ json: String, cwd: String, id: UUID? = nil) throws -> HookEvent {
        let recorded = try #require(HookEvent.decode(Data(json.utf8)), "the V-N1 record decodes")
        return HookEvent(
            hookEventName: recorded.hookEventName,
            sessionID: id ?? recorded.sessionID,
            promptID: recorded.promptID,
            agentID: recorded.agentID,
            notificationType: recorded.notificationType,
            message: recorded.message,
            toolName: recorded.toolName,
            cwd: cwd,
            transcriptPath: id.map(Self.transcriptPath) ?? recorded.transcriptPath,
            source: recorded.source,
            permissionMode: recorded.permissionMode,
            agentType: recorded.agentType
        )
    }

    // MARK: - Row N1: the title source

    /// **Row N1.** A main-session event's `transcript_path` becomes the
    /// title source, together with its session id; a later main-session
    /// `Stop` on the same conversation keeps it.
    ///
    /// Production edit that makes this fail: never record the source; or
    /// record it only on `SessionStart`, so a pane launched before
    /// KlassTerm's listener was ready never gets one.
    @Test func aMainSessionEventUpdatesTheTranscriptSource() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: sessionStart(c1, source: "startup", cwd: folder.cwd))

        #expect(pane.mainSessionTranscriptPath == Self.transcriptPath(c1))
        #expect(pane.mainSessionTranscriptSessionID == c1)

        center.route(token: token, event: event("Stop", c1, cwd: folder.cwd + "/src", promptID: "p1"))
        #expect(pane.mainSessionTranscriptPath == Self.transcriptPath(c1))
        #expect(log.attempts.isEmpty, "a same-id event persisted something")
    }

    // MARK: - Rows N2/N3/N17/N27: worktree sub-sessions and subagents

    /// **Rows N2 and N3, SP-N2.** After a main event sets the source, a
    /// worktree sub-session's `Stop` (its own transcript), a subagent's
    /// `PreToolUse` (`agent_id` set, pane-folder `cwd`, its own transcript)
    /// and a subagent-shaped `SessionStart resume` with a new id change
    /// neither the source nor the stored id.
    ///
    /// Production edit that makes this fail: record the source from every
    /// event carrying `transcript_path`; drop the worktrees exclusion; or
    /// drop the `agent_id` check.
    @Test func aWorktreeSubSessionEventNeverChangesTheTitleSource() throws {
        let folder = try makeFolder(withWorktree: true)
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: sessionStart(c1, source: "startup", cwd: folder.cwd))
        #expect(pane.mainSessionTranscriptPath == Self.transcriptPath(c1), "positive control: the main event set the source")

        center.route(token: token, event: event("Stop", d, cwd: folder.worktreeCWD, path: "/Users/test/.claude/projects/worktree/\(Self.d).jsonl", promptID: "w1"))
        center.route(token: token, event: event("PreToolUse", c1, cwd: folder.cwd, path: "/Users/test/.claude/projects/subagent/agent.jsonl", agentID: "a0000000000000001", promptID: "a1"))
        center.route(token: token, event: sessionStart(d, source: "resume", cwd: folder.cwd, agentID: "a0000000000000001"))

        #expect(pane.mainSessionTranscriptPath == Self.transcriptPath(c1))
        #expect(pane.mainSessionTranscriptSessionID == c1)
        #expect(pane.claudeSessionID == c1)
        #expect(log.attempts.isEmpty)
    }

    /// **Row N17, SP-N2: the discriminating row** (Amendment 1 section 1
    /// item 5). The 2.1.257 `--fork-session` sub-session fires
    /// `SessionStart` with a new id, no `agent_id`, from
    /// `<folder>/.claude/worktrees/<name>`, which IS inside the pane folder
    /// (the premise, checked with the real guard). Neither `resume` nor
    /// `clear` from there adopts or holds anything. Control: the same
    /// `resume` from the pane folder adopts.
    ///
    /// Production edit that makes this fail: drop the worktrees exclusion
    /// from `MainSessionPredicate`.
    @Test func aWorktreeSubSessionSessionStartIsNeverAdopted() throws {
        let folder = try makeFolder(withWorktree: true)
        try #require(CanonicalPathGuard.contains(folder.cwd, folder.worktreeCWD), "premise: the worktree cwd resolves inside the pane folder")
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let e = try Self.uuid(Self.e)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: sessionStart(d, source: "resume", cwd: folder.worktreeCWD))
        center.route(token: token, event: sessionStart(e, source: "clear", cwd: folder.worktreeCWD))
        center.route(token: token, event: event("Stop", e, cwd: folder.worktreeCWD, promptID: "w1"))

        #expect(pane.claudeSessionID == c1)
        #expect(pane.pendingClearSessionID == nil)
        #expect(log.attempts.isEmpty)

        center.route(token: token, event: sessionStart(d, source: "resume", cwd: folder.cwd))
        #expect(log.persisted == [d], "positive control: the same resume from the pane folder is adopted")
    }

    /// **Row N27, SP-N2, V-N1 record 17.** A worktree subagent's
    /// `SubagentStart` (parent's id W, `agent_id` set, worktree `cwd`) after
    /// the pane has a title from W's transcript: the source, the title, the
    /// stored id and the pending id are all unchanged. Not delivered today
    /// (KlassTerm does not register Subagent* events); defence for a
    /// future registration. The title arm is the positive control: it is
    /// set before the record arrives.
    ///
    /// Production edit that makes this fail: reset the title or re-point
    /// the source on any event with a `transcript_path`.
    @Test func aSubagentEventWithAWorktreeCWDNeverChangesTitleSourceOrID() throws {
        let folder = try makeFolder(withWorktree: true)
        let w = try Self.uuid(Self.w)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: w, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)
        let recorded = try verbatim(Self.hSubagent, cwd: folder.worktreeCWD)
        let wPath = try #require(recorded.transcriptPath, "premise: record 17 carries the parent's transcript path")

        center.route(token: token, event: sessionStart(w, source: "startup", cwd: folder.cwd, path: wPath))
        #expect(pane.noteSessionTitle(RankedTitle(title: "Agent tool with worktree isolation", tier: .aiTitle), forSource: wPath))
        #expect(pane.sessionTitle == "Agent tool with worktree isolation", "positive control: W's title is known")

        center.route(token: token, event: recorded)

        #expect(pane.claudeSessionID == w)
        #expect(pane.mainSessionTranscriptPath == wPath)
        #expect(pane.sessionTitle == "Agent tool with worktree isolation")
        #expect(pane.pendingClearSessionID == nil)
        #expect(log.attempts.isEmpty)
    }

    /// **Row N30.** Belt and braces for SP-N3: a Subagent* event that the
    /// predicate somehow classifies as main still never adopts, because
    /// only `SessionStart` and `Stop` can. Control: a forced-main
    /// `SessionStart resume` does adopt.
    ///
    /// Production edit that makes this fail: adopt on any event carrying a
    /// new id when `isMainSession` is true.
    @Test func aSubagentEventNeverAdoptsEvenIfMisclassifiedAsMain() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)

        let start = pane.applyConversationAdoption(for: HookEvent(hookEventName: "SubagentStart", sessionID: d, agentID: "a0000000000000001", cwd: folder.cwd, source: "resume"), isMainSession: true)
        let stop = pane.applyConversationAdoption(for: HookEvent(hookEventName: "SubagentStop", sessionID: d, agentID: "a0000000000000001", cwd: folder.cwd), isMainSession: true)

        #expect(start == .ignore("not SessionStart or Stop"))
        #expect(stop == .ignore("not SessionStart or Stop"))
        #expect(pane.claudeSessionID == c1)
        #expect(log.attempts.isEmpty)

        let control = pane.applyConversationAdoption(for: sessionStart(d, source: "resume", cwd: folder.cwd), isMainSession: true)
        #expect(control == .adopt(d))
        #expect(log.persisted == [d])
        #expect(pane.claudeSessionID == d)
    }

    // MARK: - Rows N41/N18: what is not adopted

    /// **Row N41, the integration half.** A `SessionStart resume` with no
    /// `cwd` is never the main session, so it adopts nothing; this is also
    /// why every existing `AttentionCenterTests` Claude fixture stays inert.
    /// Control: the same event with the pane folder's `cwd` adopts.
    ///
    /// Production edit that makes this fail: treat a missing `cwd` as the
    /// pane folder.
    @Test func anEventWithNoCWDIsNeverAdopted() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: sessionStart(d, source: "resume", cwd: nil))
        #expect(pane.claudeSessionID == c1)
        #expect(log.attempts.isEmpty)
        #expect(pane.mainSessionTranscriptPath == nil)

        center.route(token: token, event: sessionStart(d, source: "resume", cwd: folder.cwd))
        #expect(log.persisted == [d], "positive control: with the pane folder's cwd the resume is adopted")
        #expect(pane.claudeSessionID == d)
    }

    /// **Row N18, SP-N3.** An unfamiliar id on `UserPromptSubmit`,
    /// `PreToolUse`, `PermissionRequest`, `Notification` or a `Stop` with no
    /// pending clear, all from the main session, is never adopted. Control:
    /// the same id on a main-session `SessionStart resume` is.
    ///
    /// Production edit that makes this fail: adopt any unfamiliar id on a
    /// main-session event (the rejected "adopt on disagreement" design).
    @Test func anUnfamiliarIDOnAnOrdinaryEventIsNotAdopted() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        for name in ["UserPromptSubmit", "PreToolUse", "PermissionRequest", "Stop"] {
            center.route(token: token, event: event(name, d, cwd: folder.cwd, promptID: "p-\(name)"))
        }
        center.route(token: token, event: HookEvent(hookEventName: "Notification", sessionID: d, notificationType: "idle_prompt", cwd: folder.cwd, transcriptPath: Self.transcriptPath(d)))

        #expect(pane.claudeSessionID == c1)
        #expect(pane.pendingClearSessionID == nil)
        #expect(log.attempts.isEmpty)

        center.route(token: token, event: sessionStart(d, source: "resume", cwd: folder.cwd))
        #expect(log.persisted == [d], "positive control: the same id on a resume is adopted")
    }

    // MARK: - Rows N16/N16b/N37/N38/N42: resume, clear and the pending id

    /// **Row N16, the live-pane half (V-N1 records 5-7).** A pane launched
    /// with the never-prompted minted C2 receives the fixture `/resume`
    /// record: C1 is persisted first, then believed, and the title source
    /// switches to C1's transcript. The workspace half (the reader and the
    /// persisted title) is `SessionTitleRefreshTests.anInPaneResumeFromANeverPromptedMintedIDIsAdopted`.
    ///
    /// Production edit that makes this fail: require the stored id's
    /// transcript to exist before adopting; or set `claudeSessionID`
    /// without persisting.
    @Test func aResumeFromTheMintedIDIsAdoptedAndSwitchesTheTitleSource() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let c2 = try Self.uuid(Self.c2)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c2, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: sessionStart(c2, source: "startup", cwd: folder.cwd))
        center.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd))

        #expect(log.persisted == [c1])
        #expect(pane.claudeSessionID == c1)
        #expect(pane.mainSessionTranscriptSessionID == c1)
        #expect(pane.mainSessionTranscriptPath?.hasSuffix("00000002-abcd-4000-8000-000000000002.jsonl") == true)
        #expect(pane.pendingClearSessionID == nil)
    }

    /// **Row N16b, SP-N3.** The fixture `/clear` record (V-N1 record 11) is
    /// held pending, NOT adopted: the stored id stays C1 and nothing is
    /// persisted, so a quit before any prompt relaunches the pre-clear
    /// conversation. The title source does switch to D (a live title is
    /// shown for it). A main-session `UserPromptSubmit` for D does not
    /// adopt; the first main-session `Stop` for D (record 13) does.
    ///
    /// Production edit that makes this fail: adopt directly at
    /// `SessionStart source:"clear"`; or adopt on the first event of any
    /// kind carrying the pending id.
    @Test func aClearIsHeldUntilItsFirstMainSessionStopThenAdopted() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: try verbatim(Self.hClear, cwd: folder.cwd))

        #expect(pane.pendingClearSessionID == d)
        #expect(pane.claudeSessionID == c1)
        #expect(log.attempts.isEmpty)
        #expect(pane.mainSessionTranscriptSessionID == d)
        #expect(pane.mainSessionTranscriptPath?.hasSuffix("00000001-abcd-4000-8000-000000000001.jsonl") == true)

        center.route(token: token, event: event("UserPromptSubmit", d, cwd: folder.cwd, promptID: "three"))
        #expect(log.attempts.isEmpty, "a UserPromptSubmit adopted the pending id")

        center.route(token: token, event: event("Stop", d, cwd: folder.cwd, promptID: "three"))
        #expect(log.persisted == [d])
        #expect(pane.claudeSessionID == d)
        #expect(pane.pendingClearSessionID == nil)
    }

    /// **Row N37, the resume arm of Amendment 1's race fixture.** A clear
    /// is pending (D); a resume into E arrives: E is adopted and D dropped,
    /// so a later `Stop` for D adopts nothing.
    ///
    /// Production edit that makes this fail: keep the pending id across an
    /// adopted resume; or refuse a resume while a clear is pending.
    @Test func aResumeWhilePendingAdoptsTheResumedIDAndDropsThePending() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let e = try Self.uuid(Self.e)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: try verbatim(Self.hClear, cwd: folder.cwd))
        #expect(pane.pendingClearSessionID == d)

        center.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd, id: e))
        #expect(log.persisted == [e])
        #expect(pane.claudeSessionID == e)
        #expect(pane.pendingClearSessionID == nil)

        center.route(token: token, event: event("Stop", d, cwd: folder.cwd, promptID: "late"))
        #expect(log.persisted == [e], "a Stop for the dropped pending id adopted it")
        #expect(pane.claudeSessionID == e)
    }

    /// **Row N38, SP-N12, the restart arm of Amendment 1's race fixture.**
    /// A pending clear does not survive its generation: after `restart()`
    /// respawns, the pending id is gone and a `Stop` for it on the NEW
    /// token adopts nothing. `close()` clears it too. The positive control,
    /// a second pane with no restart, adopts D on the same `Stop`.
    ///
    /// Production edit that makes this fail: do not clear the pending id in
    /// `attemptSpawn` (or in `close`).
    @Test func aPendingClearDoesNotSurviveARestart() async throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)

        // Restart arm.
        let log = PersistLog()
        let (pane, port) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let firstToken = register(pane, in: center)
        center.route(token: firstToken, event: try verbatim(Self.hClear, cwd: folder.cwd))
        #expect(pane.pendingClearSessionID == d, "setup: the clear is pending before the restart")

        pane.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try await waitUntil { port.startedRequests.count == 2 && pane.state == .running }
        try #require(port.startedRequests.count == 2, "premise: the restart respawned")

        #expect(pane.pendingClearSessionID == nil)
        #expect(pane.claudeSessionID == c1)
        #expect(log.attempts.isEmpty)

        let secondToken = register(pane, in: center)
        center.route(token: secondToken, event: event("Stop", d, cwd: folder.cwd, promptID: "after-restart"))
        #expect(log.attempts.isEmpty, "a Stop for a pending id from a previous generation adopted it")
        #expect(pane.claudeSessionID == c1)

        // Close arm.
        let closeLog = PersistLog()
        let (closing, closingPort) = try makeRunningPane(folder, stored: c1, log: closeLog)
        let closeCenter = makeCenter([closing])
        let closeToken = register(closing, in: closeCenter)
        closeCenter.route(token: closeToken, event: try verbatim(Self.hClear, cwd: folder.cwd))
        closing.close()
        closingPort.simulateTermination(generation: closingPort.currentGeneration, rawWaitStatus: 0)
        #expect(closing.pendingClearSessionID == nil)

        // Positive control: no restart, the same Stop adopts.
        let controlLog = PersistLog()
        let (control, _) = try makeRunningPane(folder, stored: c1, log: controlLog)
        let controlCenter = makeCenter([control])
        let controlToken = register(control, in: controlCenter)
        controlCenter.route(token: controlToken, event: try verbatim(Self.hClear, cwd: folder.cwd))
        controlCenter.route(token: controlToken, event: event("Stop", d, cwd: folder.cwd, promptID: "control"))
        #expect(controlLog.persisted == [d])
    }

    /// **Row N42.** The persist of a pending clear is refused at its first
    /// `Stop`: the stored id is unchanged and the id STAYS pending, so the
    /// next main-session `Stop` retries and adopts it.
    ///
    /// Production edit that makes this fail: clear the pending id before
    /// the persist succeeds; or set `claudeSessionID` before persisting.
    @Test func aRefusedPendingAdoptionIsRetriedAtTheNextStop() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: try verbatim(Self.hClear, cwd: folder.cwd))
        log.refusalsRemaining = 1
        center.route(token: token, event: event("Stop", d, cwd: folder.cwd, promptID: "first"))

        #expect(log.attempts == [d])
        #expect(log.persisted.isEmpty)
        #expect(pane.claudeSessionID == c1)
        #expect(pane.pendingClearSessionID == d)

        center.route(token: token, event: event("Stop", d, cwd: folder.cwd, promptID: "second"))
        #expect(log.persisted == [d])
        #expect(pane.claudeSessionID == d)
        #expect(pane.pendingClearSessionID == nil)
    }

    // MARK: - Row N19: the unique index

    /// **Row N19, the stored-id half.** Pane A resumes into a conversation
    /// pane B already holds; the real partial unique index
    /// `idx_pane_claudeSession` refuses the write, so A keeps its id in
    /// memory and on disk, and B is untouched. Control: a resume into an id
    /// no pane holds is adopted and written. The row badge the plan also
    /// names has no named member to observe and is not asserted here.
    ///
    /// Production edit that makes this fail: set `claudeSessionID` before
    /// (or regardless of) the persist.
    @Test func anAdoptionCollisionLeavesTheStoredID() throws {
        let directory = TestScratch.root.appendingPathComponent("klassterm-adoption-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try KlassTermDatabase.open(fileURL: directory.appendingPathComponent("klassterm.sqlite"), legacyRegistryURL: nil)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "N19")
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let e = try Self.uuid(Self.e)
        let w = try Self.uuid(Self.w)
        let paneA = PaneID()
        let paneB = PaneID()
        try store.insertPane(PaneRecord(id: paneA, workstreamId: workstream.id, projectId: nil, folderPath: folder.paneFolder, displayName: "A", claudeSessionId: e, ordinal: 0))
        try store.insertPane(PaneRecord(id: paneB, workstreamId: workstream.id, projectId: nil, folderPath: folder.paneFolder, displayName: "B", claudeSessionId: c1, ordinal: 1))

        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: e, log: log, id: paneA)
        pane.onSessionIDMinted = { id, sessionID in try store.updatePaneSessionID(id: id, to: sessionID) }
        let center = makeCenter([pane])
        let token = register(pane, in: center)

        center.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd))

        #expect(pane.claudeSessionID == e)
        let afterCollision = try store.loadAll().panes
        #expect(afterCollision.first(where: { $0.id == paneA })?.claudeSessionId == e)
        #expect(afterCollision.first(where: { $0.id == paneB })?.claudeSessionId == c1)

        center.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd, id: w))
        #expect(pane.claudeSessionID == w, "positive control: a resume into a free id is adopted")
        #expect(try store.loadAll().panes.first(where: { $0.id == paneA })?.claudeSessionId == w)
    }

    // MARK: - Rows N20/N21/N22

    /// **Row N20, rewritten 2026-12-21 (Codex New Thread Adoption rows
    /// CA4r and CA18; it used to be `codexNeverAdopts`).** Codex no longer
    /// never adopts: a Codex TUI switches conversations in process. A Codex
    /// pane that learned A at startup (first sight, which confirms the
    /// generation) adopts a main-session `SessionStart resume` for B, and
    /// then a `clear` for C directly, with no pending `/clear` hold: Claude's
    /// hold-until-`Stop` rule (`pendingClearSessionID`) never applies to a
    /// Codex pane. Control: a Claude pane given the same `clear` holds it
    /// pending and persists nothing, so the two CLIs' rules stay separate.
    ///
    /// Every event carries the pane folder's canonical `cwd`, so the
    /// main-session predicate admits it.
    ///
    /// Production edit that makes this fail: never call
    /// `applyCodexConversationAdoption` from `route`; drop its `.codex`
    /// gate in favour of routing Codex events into
    /// `ClaudeConversationAdoption.decide` (a Codex `clear` would then be
    /// held pending, not adopted); or refuse a confirmed `resume`.
    @Test func codexAdoptsAConfirmedInTUIResumeAndNeverHoldsAPendingClear() throws {
        let folder = try makeFolder()
        let a = try Self.uuid(Self.e)
        let b = try Self.uuid(Self.d)
        let c = try Self.uuid(Self.w)
        let log = PersistLog()
        let (codex, _) = try makeRunningPane(folder, stored: nil, cli: .codex, log: log)
        let center = makeCenter([codex])
        let token = register(codex, in: center)
        center.route(token: token, event: sessionStart(a, source: "startup", cwd: folder.cwd))
        try #require(codex.claudeSessionID == a, "premise: the Codex pane learned its id at startup")
        try #require(log.persisted == [a], "premise: exactly the startup id was persisted")

        center.route(token: token, event: sessionStart(b, source: "resume", cwd: folder.cwd))
        #expect(codex.claudeSessionID == b)
        #expect(log.persisted == [a, b])

        center.route(token: token, event: sessionStart(c, source: "clear", cwd: folder.cwd))
        #expect(codex.claudeSessionID == c, "a Codex clear is adopted at its SessionStart")
        #expect(codex.pendingClearSessionID == nil, "a Codex pane never holds a pending clear")
        #expect(log.persisted == [a, b, c])

        let claudeLog = PersistLog()
        let (claude, _) = try makeRunningPane(folder, stored: try Self.uuid(Self.c2), log: claudeLog)
        let claudeCenter = makeCenter([claude])
        let claudeToken = register(claude, in: claudeCenter)
        claudeCenter.route(token: claudeToken, event: sessionStart(c, source: "clear", cwd: folder.cwd))
        #expect(claude.pendingClearSessionID == c, "control: a Claude pane holds the same clear pending")
        #expect(claudeLog.attempts.isEmpty, "control: a Claude clear persists nothing before its Stop")
    }

    /// **Row N21.** `/compact` keeps the id: a main-session `SessionStart
    /// compact` for the stored id persists nothing, holds nothing and keeps
    /// the known title. Control: a resume into another id is adopted.
    ///
    /// Production edit that makes this fail: treat `compact` as a source
    /// change (resetting the title), or persist on every `SessionStart`.
    @Test func aCompactWithTheSameIDIsANoOp() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)
        center.route(token: token, event: sessionStart(c1, source: "startup", cwd: folder.cwd))
        #expect(pane.noteSessionTitle(RankedTitle(title: "Before compact", tier: .aiTitle), forSource: Self.transcriptPath(c1)))

        center.route(token: token, event: sessionStart(c1, source: "compact", cwd: folder.cwd))

        #expect(log.attempts.isEmpty)
        #expect(pane.pendingClearSessionID == nil)
        #expect(pane.sessionTitle == "Before compact")

        center.route(token: token, event: sessionStart(d, source: "resume", cwd: folder.cwd))
        #expect(log.persisted == [d], "positive control: a resume into another id is adopted")
    }

    /// **Row N22, the mint-once rule.** After adopting C1, the next spawn
    /// passes `--resume C1`, never `--session-id` and never the old C2, and
    /// nothing is minted or persisted by the respawn.
    ///
    /// Production edit that makes this fail: adopt into a field
    /// `CLILaunchPlan` does not read; or mint a fresh id on the respawn.
    @Test func afterAdoptionTheNextPlanResumesTheAdoptedID() async throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let c2 = try Self.uuid(Self.c2)
        let log = PersistLog()
        let (pane, port) = try makeRunningPane(folder, stored: c2, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)
        center.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd))
        #expect(log.persisted == [c1])

        pane.restart()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try await waitUntil { port.startedRequests.count == 2 }
        let respawn = try #require(port.startedRequests.last, "premise: the restart respawned")
        let arguments = respawn.arguments.map { $0.lowercased() }

        let resumeIndex = try #require(arguments.firstIndex(of: "--resume"), "the respawn does not resume")
        let resumedID = arguments.dropFirst(resumeIndex + 1).first
        #expect(resumedID == Self.c1)
        #expect(!arguments.contains("--session-id"))
        #expect(!arguments.contains(Self.c2))
        #expect(log.persisted == [c1], "the respawn persisted another id")
    }

    // MARK: - Titles on the live pane (N31, N40)

    /// **Row N31, SP-N11, fixture T10 at the pane level.** With
    /// `("Flight Deck Worker", .customTitle)` known for the source, a read
    /// whose window split the pair and found only the `ai-title` never
    /// demotes it. A same-tier read (a second `/rename`) still replaces it.
    /// Control: the same AI read after a source change (a resume into E) IS
    /// applied.
    ///
    /// Production edit that makes this fail: drop the tier guard; or apply
    /// it across sources.
    @Test func aWindowSplitBetweenCustomAndAITitleKeepsTheCustomTitle() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let e = try Self.uuid(Self.e)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c1, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)
        let source = Self.transcriptPath(c1)
        center.route(token: token, event: sessionStart(c1, source: "startup", cwd: folder.cwd))
        let renamed = RankedTitle(title: "Flight Deck Worker", tier: .customTitle)
        let split = RankedTitle(title: "What's next in this project", tier: .aiTitle)

        #expect(pane.noteSessionTitle(renamed, forSource: source))
        #expect(!pane.noteSessionTitle(split, forSource: source))
        #expect(pane.sessionTitle == "Flight Deck Worker")
        #expect(pane.sessionTitleTier == .customTitle)

        #expect(pane.noteSessionTitle(RankedTitle(title: "Renamed twice", tier: .customTitle), forSource: source))
        #expect(pane.sessionTitle == "Renamed twice")

        center.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd, id: e))
        #expect(pane.noteSessionTitle(split, forSource: Self.transcriptPath(e)))
        #expect(pane.sessionTitle == "What's next in this project")
        #expect(pane.sessionTitleTier == .aiTitle)
    }

    /// **Row N40.** A source change resets the in-memory title and its tier
    /// to `nil`: once on an adopted resume, once on a held clear. Without
    /// the reset, the tier guard would keep the old conversation's
    /// `custom-title` on the new one.
    ///
    /// Production edit that makes this fail: keep the title across a
    /// source change.
    @Test func aSourceChangeResetsTheTitleAndItsTier() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let c2 = try Self.uuid(Self.c2)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c2, log: log)
        let center = makeCenter([pane])
        let token = register(pane, in: center)
        center.route(token: token, event: sessionStart(c2, source: "startup", cwd: folder.cwd))
        #expect(pane.noteSessionTitle(RankedTitle(title: "Old conversation", tier: .customTitle), forSource: Self.transcriptPath(c2)))
        #expect(pane.sessionTitle == "Old conversation", "positive control: a title is known before the change")

        center.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd))
        #expect(pane.sessionTitle == nil)
        #expect(pane.sessionTitleTier == nil)
        #expect(pane.mainSessionTranscriptSessionID == c1)

        #expect(pane.noteSessionTitle(RankedTitle(title: "Resumed conversation", tier: .aiTitle), forSource: Self.transcriptPath(c1)))
        center.route(token: token, event: try verbatim(Self.hClear, cwd: folder.cwd))
        #expect(pane.sessionTitle == nil)
        #expect(pane.sessionTitleTier == nil)
    }

    // MARK: - `adoptLiveConversationID` and shells

    /// **The persist-then-believe primitive** (Amendment 1 section 3.2's
    /// "Persistence"). A refused persist returns `false` and leaves the id;
    /// an accepted one returns `true` and sets it. A terminal pane never
    /// adopts (SP-T1).
    ///
    /// Production edit that makes this fail: assign `claudeSessionID` before
    /// calling `onSessionIDMinted`; or let `.shell` through.
    @Test func adoptingALiveIDPersistsBeforeBelievingIt() throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let c2 = try Self.uuid(Self.c2)
        let log = PersistLog()
        let (pane, _) = try makeRunningPane(folder, stored: c2, log: log)

        log.refusalsRemaining = 1
        #expect(!pane.adoptLiveConversationID(c1))
        #expect(pane.claudeSessionID == c2)

        #expect(pane.adoptLiveConversationID(c1))
        #expect(pane.claudeSessionID == c1)
        #expect(log.attempts == [c1, c1])
        #expect(log.persisted == [c1])

        let shellLog = PersistLog()
        let (shell, _) = try makeRunningPane(folder, stored: nil, cli: .shell, log: shellLog)
        #expect(!shell.adoptLiveConversationID(c1))
        #expect(shell.claudeSessionID == nil)
        #expect(shellLog.attempts.isEmpty)
    }

    /// **Shells never adopt or take a title source** (the brief; SP-T1). A
    /// terminal pane receiving main-session-shaped `resume`, `clear` and
    /// `Stop` events holds no id, no pending id and no source. Control: a
    /// Claude pane on the same folder adopts the same resume.
    ///
    /// Production edit that makes this fail: gate adoption on `!= .codex`
    /// instead of `== .claude`.
    @Test func aShellPaneNeverAdoptsOrTakesATitleSource() throws {
        let folder = try makeFolder()
        let c2 = try Self.uuid(Self.c2)
        let d = try Self.uuid(Self.d)
        let log = PersistLog()
        let (shell, _) = try makeRunningPane(folder, stored: nil, cli: .shell, log: log)
        let center = makeCenter([shell])
        let token = register(shell, in: center)

        center.route(token: token, event: sessionStart(d, source: "resume", cwd: folder.cwd))
        center.route(token: token, event: sessionStart(d, source: "clear", cwd: folder.cwd))
        center.route(token: token, event: event("Stop", d, cwd: folder.cwd, promptID: "s1"))

        #expect(shell.claudeSessionID == nil)
        #expect(shell.pendingClearSessionID == nil)
        #expect(shell.mainSessionTranscriptPath == nil)
        #expect(log.attempts.isEmpty)

        let claudeLog = PersistLog()
        let (claude, _) = try makeRunningPane(folder, stored: c2, log: claudeLog)
        let claudeCenter = makeCenter([claude])
        let claudeToken = register(claude, in: claudeCenter)
        claudeCenter.route(token: claudeToken, event: sessionStart(d, source: "resume", cwd: folder.cwd))
        #expect(claudeLog.persisted == [d], "positive control: a Claude pane adopts the same resume")
    }

    // MARK: - Helpers

    /// Polls `condition` on the main actor, for at most about `seconds`.
    /// Bounded, so a regression reads as a failed expectation, not a hang.
    private func waitUntil(seconds: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
