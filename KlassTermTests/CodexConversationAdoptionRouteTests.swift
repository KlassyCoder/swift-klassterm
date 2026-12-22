import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Codex New Thread Adoption, batch B: the session and route half of
/// adoption (plan rows CA1r-CA23, CU3, CU5, CT1-CT3, CP1-CP4; decisions D1,
/// D2; safety properties SP1-SP4, SP8, SP9), plus CA24 from the review
/// (finding 8).
///
/// **Driven through `AttentionCenter.route`** with a registered token, never
/// by calling `CodexConversationAdoption.decide`: the route is where the
/// main-session predicate meets the real pane folder and where the call
/// order (adoption before `noteDiscoveredSessionID`) lives. The exceptions
/// are CA18 and CA18s, which also call `applyCodexConversationAdoption`
/// directly on a Claude and a shell pane to prove its own CLI gate.
///
/// **Folders are real temp directories whose names contain a space**, the
/// pane is opened on the UNRESOLVED `TestScratch` path and every hook's
/// `cwd` is the CANONICAL one, as in `ConversationAdoptionTests` (whose
/// private fixtures are copied here).
///
/// **Provenance.** Every id literal is synthetic and written out below;
/// every expected id, persist list and callback list is built from those
/// literals, never read back from the code under test. The Codex resume
/// argv `["resume", <uuid>]` is `CLILaunchPlan`'s documented contract
/// (row LP-codex), written here as a literal pair.
///
/// **Clocks.** No assertion here compares a timestamp. `route` and
/// `applyHookEvent` read their own default `Date()` for the rate limiter
/// and attention state, which none of these rows observe. The
/// `.resumeFailed` setup (CA21) relies on `PaneSession.resumeFailureWindow`
/// (3 s) measured against real time between a synchronous spawn and an
/// immediate simulated exit.
///
/// Not observable here: the plan's "no fault log for B" clauses (CA1r,
/// CA11, CA15) name `os.Logger` output, which no test seam reads.
@MainActor
@Suite("Codex conversation adoption on a live pane (Codex New Thread Adoption, batch B)")
struct CodexConversationAdoptionRouteTests {

    // MARK: - Literals

    /// Stored conversation.
    static let a = "c0dea000-0000-4000-8000-00000000000a"
    /// The conversation the TUI moved to.
    static let b = "c0deb000-0000-4000-8000-00000000000b"
    /// A third conversation (a second `/new`, or a free id).
    static let c = "c0dec000-0000-4000-8000-00000000000c"

    static func uuid(_ string: String) throws -> UUID {
        try #require(UUID(uuidString: string), "fixture: the literal is a UUID")
    }

    // MARK: - Pane-level fixtures (copied from `ConversationAdoptionTests`)

    struct Folder {
        /// The path the pane is opened on (unresolved, `/var/folders/...`).
        let paneFolder: String
        /// What a hook reports as `cwd` (canonical, `/private/var/...`).
        let cwd: String
    }

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.codex-adoption-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeFolder() throws -> Folder {
        let url = TestScratch.root
            .appendingPathComponent("klassterm codex adoption \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let canonical = try CanonicalPathGuard.canonical(url.path)
        try #require(url.path.contains(" "), "premise: the pane folder contains a space")
        return Folder(paneFolder: url.path, cwd: canonical)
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

    /// A main-actor flag a spawned task sets when it finishes.
    @MainActor
    final class Flag {
        var isSet = false
    }

    /// Every `onCodexConversationAdopted` call, in order.
    @MainActor
    final class AdoptionCallbacks {
        private(set) var paneIDs: [PaneID] = []
        private(set) var previousIDs: [UUID] = []

        func record(_ paneID: PaneID, _ previous: UUID) {
            paneIDs.append(paneID)
            previousIDs.append(previous)
        }
    }

    /// One running pane, its fake port, its own `AttentionCenter` and the
    /// token currently registered for it.
    @MainActor
    final class Rig {
        let folder: Folder
        let pane: PaneSession
        let port: FakeChildProcessPort
        let log: PersistLog
        let callbacks: AdoptionCallbacks
        let center: AttentionCenter
        private(set) var token: SpawnToken

        init(folder: Folder, pane: PaneSession, port: FakeChildProcessPort, log: PersistLog, callbacks: AdoptionCallbacks, center: AttentionCenter, token: SpawnToken) {
            self.folder = folder
            self.pane = pane
            self.port = port
            self.log = log
            self.callbacks = callbacks
            self.center = center
            self.token = token
        }

        func route(_ event: HookEvent) {
            center.route(token: token, event: event)
        }

        /// A new token for a respawned generation, as `onTokenMinted` would.
        func registerNewToken() {
            token = SpawnToken.mint()
            _ = center.register(token: token, paneID: pane.id)
        }

        /// A main-session `SessionStart` (pane `cwd`, no `agent_id`).
        func start(_ id: UUID?, source: String?) -> HookEvent {
            HookEvent(hookEventName: "SessionStart", sessionID: id, cwd: folder.cwd, source: source)
        }

        /// Any other event; main session unless `agentID` is given.
        func event(_ name: String, _ id: UUID?, agentID: String? = nil, promptID: String? = nil) -> HookEvent {
            HookEvent(hookEventName: name, sessionID: id, promptID: promptID, agentID: agentID, cwd: folder.cwd)
        }
    }

    /// A `.running` pane on a fresh folder (or `folder`), launched with
    /// `stored` (a `.resume` plan when non-nil), wired to a `PersistLog`
    /// and an `AdoptionCallbacks`, with a registered token.
    private func makeRig(stored: UUID?, cli: CLIKind = .codex, folder: Folder? = nil, id: PaneID = PaneID()) throws -> Rig {
        let folder = try folder ?? makeFolder()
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
        let log = PersistLog()
        let callbacks = AdoptionCallbacks()
        session.onSessionIDMinted = { _, sessionID in try log.persist(sessionID) }
        session.onCodexConversationAdopted = { paneID, previous in callbacks.record(paneID, previous) }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        try #require(session.state == .running, "premise: the pane spawned; got \(session.state)")
        try #require(session.claudeSessionID == stored, "premise: the pane holds its launch id")
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        center.resolvePane = { requested in requested == session.id ? session : nil }
        let token = SpawnToken.mint()
        _ = center.register(token: token, paneID: session.id)
        return Rig(folder: folder, pane: session, port: port, log: log, callbacks: callbacks, center: center, token: token)
    }

    /// A Codex pane resume-launched on A whose generation has confirmed A
    /// (its first routed hook is `SessionStart resume A`). Premise: the
    /// confirming hook persisted nothing and changed nothing.
    private func makeConfirmedRig(folder: Folder? = nil) throws -> Rig {
        let a = try Self.uuid(Self.a)
        let rig = try makeRig(stored: a, folder: folder)
        rig.route(rig.start(a, source: "resume"))
        try #require(rig.pane.claudeSessionID == a, "premise: the confirming hook kept A")
        try #require(rig.log.attempts.isEmpty, "premise: the confirming hook persisted nothing")
        return rig
    }

    /// The last spawn's argv ends with Codex's resume subcommand for `id`.
    private func lastLaunchResumes(_ port: FakeChildProcessPort, _ id: UUID) -> Bool {
        guard let last = port.startedRequests.last else { return false }
        return Array(last.arguments.suffix(2)) == ["resume", id.uuidString]
    }

    /// Polls `condition` on the main actor for at most `seconds`. Bounded,
    /// so a regression reads as a failed expectation, not a hang.
    private func waitUntil(seconds: Double = 5, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// `restart()` and the simulated exit of the current child, then wait
    /// for the respawn. Premise: exactly one more spawn, running.
    private func restartAndRespawn(_ rig: Rig) async throws {
        let before = rig.port.startedRequests.count
        rig.pane.restart()
        rig.port.simulateTermination(generation: rig.port.currentGeneration, rawWaitStatus: 0)
        try await waitUntil { rig.port.startedRequests.count == before + 1 && rig.pane.state == .running }
        try #require(rig.port.startedRequests.count == before + 1, "premise: the restart respawned once")
        try #require(rig.pane.state == .running, "premise: the respawned pane is running")
        rig.registerNewToken()
    }

    /// Sets up a refused adoption: confirmed A, the next persist refused,
    /// then `SessionStart clear B`. Requires B pending (row CA13's own
    /// behaviour, so against the stub this halts the dependent rows).
    private func makeRigWithPendingB() throws -> Rig {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()
        rig.log.refusalsRemaining = 1
        rig.route(rig.start(b, source: "clear"))
        try #require(rig.log.attempts == [b], "setup: the adoption of B was attempted once and refused")
        try #require(rig.pane.claudeSessionID == a, "setup: a refused persist leaves A")
        try #require(rig.pane.pendingCodexAdoptionID == b, "setup: the refused adoption left B pending")
        return rig
    }

    // MARK: - CA1r, CA4r, CA5b, CA12r: adoption through the route

    /// **Row CA1r (D1, SP4).** A resume-launched Codex pane confirms A, then
    /// a main-session `SessionStart clear` names B: the pane now holds B,
    /// B was persisted exactly once, `onCodexConversationAdopted` reported
    /// `(pane, A)` once, and the generation reads confirmed.
    ///
    /// Production edit that makes this fail: never call
    /// `applyCodexConversationAdoption` from `route`; skip the persist; skip
    /// the callback or pass the new id instead of the previous one; or leave
    /// the generation unconfirmed after the confirming hook or the adoption.
    @Test func aConfirmedClearIsAdoptedPersistedAndReported() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()
        #expect(rig.pane.codexStoredIDConfirmedThisGeneration, "a SessionStart naming the stored id confirms the generation")

        rig.route(rig.start(b, source: "clear"))

        #expect(rig.pane.claudeSessionID == b)
        #expect(rig.log.attempts == [b])
        #expect(rig.log.persisted == [b])
        #expect(rig.callbacks.paneIDs == [rig.pane.id])
        #expect(rig.callbacks.previousIDs == [a])
        #expect(rig.pane.codexStoredIDConfirmedThisGeneration)
        #expect(rig.pane.pendingCodexAdoptionID == nil)
    }

    /// **Row CA4r (inverts the old `codexNeverAdopts`).** A fresh Codex pane
    /// learns A at startup (first sight, by `noteDiscoveredSessionID`, which
    /// now also confirms the generation), then a main-session `SessionStart
    /// resume` names B: adopted. Persist order `[A, B]`; one callback with
    /// previous A.
    ///
    /// Production edit that makes this fail: do not confirm the generation
    /// on a first-sight persist (the `resume` would then be refused as
    /// CA5); or refuse every `resume`.
    @Test func aFirstSightThenAnInTUIResumeIsAdopted() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeRig(stored: nil)
        rig.route(rig.start(a, source: "startup"))
        try #require(rig.pane.claudeSessionID == a, "premise: first sight learned A")
        try #require(rig.log.persisted == [a], "premise: first sight persisted A once")
        #expect(rig.pane.codexStoredIDConfirmedThisGeneration, "a first-sight persist confirms the generation")

        rig.route(rig.start(b, source: "resume"))

        #expect(rig.pane.claudeSessionID == b)
        #expect(rig.log.persisted == [a, b])
        #expect(rig.callbacks.previousIDs == [a])
    }

    /// **Row CA5b, routed.** A resume-launched pane on A whose FIRST routed
    /// hook is a new-thread `SessionStart` (`startup`, `clear` or `fork`)
    /// naming B adopts B without any confirming hook: Codex never mints on a
    /// resume, so a new-thread source names the thread the TUI is in.
    ///
    /// Production edit that makes this fail: require confirmation for every
    /// source; or drop a new-thread source from the adopting set.
    @Test(arguments: ["startup", "clear", "fork"])
    func aNewThreadSourceAdoptsWithoutConfirmation(source: String) throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeRig(stored: a)
        try #require(lastLaunchResumes(rig.port, a), "premise: the pane was launched as codex resume A")

        rig.route(rig.start(b, source: source))

        #expect(rig.pane.claudeSessionID == b)
        #expect(rig.log.persisted == [b])
        #expect(rig.callbacks.previousIDs == [a])
    }

    /// **Row CA12r.** A resume-launched pane on A whose first routed hook is
    /// ANY main-session event naming A is confirmed by it, so a following
    /// `SessionStart resume` naming B is adopted. Paired negative per arm: an
    /// identical pane whose first hook is the `resume` B adopts nothing
    /// (row CA5r), so the confirming event is the only difference.
    ///
    /// Production edit that makes this fail: confirm only on `SessionStart`;
    /// never confirm from a hook naming the stored id; or drop the
    /// confirmation check (the negative arm then adopts).
    @Test(arguments: ["SessionStart", "UserPromptSubmit", "PreToolUse", "Stop"])
    func anyEventNamingTheStoredIDConfirmsTheGeneration(confirmingEvent: String) throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)

        let unconfirmed = try makeRig(stored: a)
        unconfirmed.route(unconfirmed.start(b, source: "resume"))
        #expect(unconfirmed.pane.claudeSessionID == a, "an unconfirmed resume naming B must not adopt")
        #expect(unconfirmed.log.attempts.isEmpty)
        #expect(unconfirmed.callbacks.previousIDs.isEmpty)

        let rig = try makeRig(stored: a)
        let confirming = confirmingEvent == "SessionStart"
            ? rig.start(a, source: "resume")
            : rig.event(confirmingEvent, a, promptID: "confirm-turn")
        rig.route(confirming)
        try #require(rig.log.attempts.isEmpty, "premise: the confirming event persisted nothing")
        #expect(rig.pane.codexStoredIDConfirmedThisGeneration)

        rig.route(rig.start(b, source: "resume"))
        #expect(rig.pane.claudeSessionID == b)
        #expect(rig.log.persisted == [b])
    }

    // MARK: - CA13, CA14: refused persists

    /// **Row CA13 (SP4, persist then believe).** The adoption's persist is
    /// refused: the pane keeps A, B is held as the pending adoption id, and
    /// no callback fires. The next main-session `Stop` naming B retries,
    /// persists, adopts, clears the pending id and reports `(pane, A)`.
    ///
    /// Production edit that makes this fail: assign `claudeSessionID`
    /// before persisting, or swallow the throw; fail to record the pending
    /// id; never retry it on a non-`SessionStart` event; or keep it after a
    /// successful retry.
    @Test func aRefusedAdoptionIsHeldPendingAndRetriedAtTheNextMainSessionStop() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()
        rig.log.refusalsRemaining = 1

        rig.route(rig.start(b, source: "clear"))
        #expect(rig.log.attempts == [b], "the adoption was attempted")
        #expect(rig.log.persisted.isEmpty)
        #expect(rig.pane.claudeSessionID == a, "a refused persist must not be believed")
        #expect(rig.pane.pendingCodexAdoptionID == b)
        #expect(rig.callbacks.previousIDs.isEmpty, "no callback for a refused adoption")

        rig.route(rig.event("Stop", b, promptID: "retry-turn"))
        #expect(rig.log.attempts == [b, b])
        #expect(rig.log.persisted == [b])
        #expect(rig.pane.claudeSessionID == b)
        #expect(rig.pane.pendingCodexAdoptionID == nil)
        #expect(rig.callbacks.previousIDs == [a])
    }

    /// **Row CA14, against the real store.** Another pane already holds B,
    /// so the real partial unique index `idx_pane_claudeSession` refuses the
    /// write: this pane keeps A in memory and on disk, the other keeps B, B
    /// is pending, and the next main-session `Stop` naming B retries and is
    /// refused again. Positive control: a `clear` into a free id C is
    /// adopted and written, and clears the pending id.
    ///
    /// Production edit that makes this fail: set `claudeSessionID`
    /// regardless of the persist; do not retry the pending id; or keep a
    /// stale pending id after a later successful adoption.
    @Test func anAdoptionCollisionWithAnotherPaneKeepsTheStoredID() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let c = try Self.uuid(Self.c)
        let directory = TestScratch.root.appendingPathComponent("klassterm-codex-adoption-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try KlassTermDatabase.open(fileURL: directory.appendingPathComponent("klassterm.sqlite"), legacyRegistryURL: nil)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "CA14")
        let folder = try makeFolder()
        let thisPane = PaneID()
        let otherPane = PaneID()
        try store.insertPane(PaneRecord(id: thisPane, workstreamId: workstream.id, projectId: nil, folderPath: folder.paneFolder, displayName: "This", claudeSessionId: a, cli: .codex, ordinal: 0))
        try store.insertPane(PaneRecord(id: otherPane, workstreamId: workstream.id, projectId: nil, folderPath: folder.paneFolder, displayName: "Other", claudeSessionId: b, cli: .codex, ordinal: 1))

        let rig = try makeConfirmedRig(folder: folder)
        var attempts: [UUID] = []
        rig.pane.onSessionIDMinted = { _, sessionID in
            attempts.append(sessionID)
            try store.updatePaneSessionID(id: thisPane, to: sessionID)
        }
        func stored(_ id: PaneID) throws -> UUID? {
            try store.loadAll().panes.first(where: { $0.id == id })?.claudeSessionId
        }

        rig.route(rig.start(b, source: "clear"))
        #expect(attempts == [b], "the adoption reached the store")
        #expect(rig.pane.claudeSessionID == a)
        #expect(try stored(thisPane) == a)
        #expect(try stored(otherPane) == b)
        #expect(rig.pane.pendingCodexAdoptionID == b)

        rig.route(rig.event("Stop", b, promptID: "retry-turn"))
        #expect(attempts == [b, b], "the pending id is retried per main-session event")
        #expect(rig.pane.claudeSessionID == a)
        #expect(try stored(otherPane) == b)

        rig.route(rig.start(c, source: "clear"))
        #expect(rig.pane.claudeSessionID == c, "positive control: a clear into a free id is adopted")
        #expect(try stored(thisPane) == c)
        #expect(rig.pane.pendingCodexAdoptionID == nil)
    }

    // MARK: - CA15, CA16, CA17: after an adoption

    /// **Rows CA15 and CA16 (SP2).** After adopting B, a late `Stop` from the
    /// old conversation naming A is not adopted back (only `SessionStart`
    /// adopts). Paired positive: a `SessionStart resume` naming A (the user
    /// resumed the old conversation) is adopted back, persisted after B,
    /// with callbacks reporting A then B as the previous ids.
    ///
    /// Production edit that makes this fail: adopt on any main-session
    /// event naming a known id; or refuse a confirmed `resume`.
    @Test func aLateStopFromTheOldConversationIsNotAdoptedButAResumeOfItIs() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()
        rig.route(rig.start(b, source: "clear"))
        try #require(rig.pane.claudeSessionID == b, "setup: B adopted")

        rig.route(rig.event("Stop", a, promptID: "old-turn"))
        #expect(rig.pane.claudeSessionID == b, "a Stop naming the old id must not adopt it back")
        #expect(rig.log.persisted == [b])

        rig.route(rig.start(a, source: "resume"))
        #expect(rig.pane.claudeSessionID == a, "a resume of the old conversation adopts it back")
        #expect(rig.log.persisted == [b, a])
        #expect(rig.callbacks.previousIDs == [a, b])
    }

    /// **Row CA17.** Two `/new` in a row: A, then B, then C. Persisted
    /// `[B, C]`; two callbacks with previous ids A then B.
    ///
    /// Production edit that makes this fail: adopt only once per generation;
    /// or report the new id as the previous one.
    @Test func twoNewConversationsInARowAreBothAdopted() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let c = try Self.uuid(Self.c)
        let rig = try makeConfirmedRig()

        rig.route(rig.start(b, source: "startup"))
        rig.route(rig.start(c, source: "startup"))

        #expect(rig.pane.claudeSessionID == c)
        #expect(rig.log.persisted == [b, c])
        #expect(rig.callbacks.previousIDs == [a, b])
    }

    // MARK: - CA18, CA18s: the CLI gates

    /// **Row CA18 (SP8).** A Claude pane receives the same Codex-shaped
    /// events (`SessionStart startup` and `fork` naming B, and a confirming
    /// `resume` naming its own A): the Codex path never runs, so nothing is
    /// persisted, no Codex pending id or confirmation is recorded, and a
    /// direct `applyCodexConversationAdoption` call refuses too. Paired
    /// positive: a Codex pane given the same `startup` B adopts it, and a
    /// direct call on a Codex pane adopts.
    ///
    /// Production edit that makes this fail: drop the `.codex` gate in
    /// `applyCodexConversationAdoption`; or route Codex events into
    /// `ClaudeConversationAdoption.decide`.
    @Test func aClaudePaneNeverRunsTheCodexAdoptionPath() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let claude = try makeRig(stored: a, cli: .claude)
        claude.route(claude.start(a, source: "resume"))
        claude.route(claude.start(b, source: "startup"))
        claude.route(claude.start(b, source: "fork"))
        let direct = claude.pane.applyCodexConversationAdoption(for: claude.start(b, source: "startup"), isMainSession: true)

        #expect(direct != .adopt(b), "a Claude pane's Codex path must refuse")
        #expect(claude.pane.claudeSessionID == a)
        #expect(claude.log.attempts.isEmpty)
        #expect(claude.pane.pendingCodexAdoptionID == nil)
        #expect(!claude.pane.codexStoredIDConfirmedThisGeneration)
        #expect(claude.callbacks.previousIDs.isEmpty)

        let codex = try makeConfirmedRig()
        codex.route(codex.start(b, source: "startup"))
        #expect(codex.pane.claudeSessionID == b, "control: a Codex pane adopts the same startup")

        let directCodex = try makeConfirmedRig()
        let directDecision = directCodex.pane.applyCodexConversationAdoption(for: directCodex.start(b, source: "startup"), isMainSession: true)
        #expect(directDecision == .adopt(b), "control: a direct call on a Codex pane adopts")
        #expect(directCodex.pane.claudeSessionID == b)
    }

    /// **Row CA18s (SP9).** A shell pane (constructed with a stored id A, so
    /// the "no stored id" rule cannot be what refuses it) receives
    /// main-session `startup`, `clear` and `resume` events naming B: it
    /// never adopts or persists, and a direct call refuses. Paired positive:
    /// a Codex pane adopts the same `startup` B.
    ///
    /// Production edit that makes this fail: gate the Codex path on
    /// `cli.carriesConversation` or `!= .claude` instead of `== .codex`.
    @Test func aShellPaneNeverAdopts() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let shell = try makeRig(stored: a, cli: .shell)
        shell.route(shell.start(b, source: "startup"))
        shell.route(shell.start(b, source: "clear"))
        shell.route(shell.start(b, source: "resume"))
        let direct = shell.pane.applyCodexConversationAdoption(for: shell.start(b, source: "startup"), isMainSession: true)

        #expect(direct != .adopt(b))
        #expect(shell.pane.claudeSessionID == a)
        #expect(shell.log.attempts.isEmpty)
        #expect(shell.pane.pendingCodexAdoptionID == nil)

        let codex = try makeConfirmedRig()
        codex.route(codex.start(b, source: "startup"))
        #expect(codex.pane.claudeSessionID == b, "control: a Codex pane adopts the same startup")
    }

    // MARK: - CA19, CA20, CA21, CA22: generations

    /// **Row CA19.** A fresh launch's first `SessionStart startup` A is
    /// minted by `noteDiscoveredSessionID` exactly once (a repeat of the
    /// same id persists nothing more) and confirms the generation.
    ///
    /// Production edit that makes this fail: do not set the confirmation on
    /// a first-sight persist; or let the adoption path persist the first
    /// sight as well (two persists of A).
    @Test func aFreshLaunchMintsItsFirstIDOnceAndConfirmsTheGeneration() throws {
        let a = try Self.uuid(Self.a)
        let rig = try makeRig(stored: nil)
        try #require(!rig.pane.codexStoredIDConfirmedThisGeneration, "premise: a fresh generation starts unconfirmed")

        rig.route(rig.start(a, source: "startup"))
        rig.route(rig.start(a, source: "startup"))

        #expect(rig.pane.claudeSessionID == a)
        #expect(rig.log.attempts == [a])
        #expect(rig.pane.codexStoredIDConfirmedThisGeneration)
        #expect(rig.callbacks.previousIDs.isEmpty, "first sight is not an adoption")
    }

    /// **Row CA20 (SP3).** Generation 1 confirmed A; after `restart()` the
    /// confirmation does not survive the spawn, so generation 2's first hook
    /// `SessionStart resume` naming B is not adopted. Paired positive: a
    /// second pane with no restart adopts the same `resume` B.
    ///
    /// Production edit that makes this fail: skip the reset of
    /// `codexStoredIDConfirmedThisGeneration` in `attemptSpawn()`.
    @Test func theConfirmationDoesNotSurviveARestart() async throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeRig(stored: nil)
        rig.route(rig.start(a, source: "startup"))
        try #require(rig.pane.claudeSessionID == a, "setup: generation 1 learned A")

        try await restartAndRespawn(rig)
        try #require(lastLaunchResumes(rig.port, a), "premise: generation 2 was launched as codex resume A")
        #expect(!rig.pane.codexStoredIDConfirmedThisGeneration, "the confirmation is reset at the spawn")

        rig.route(rig.start(b, source: "resume"))
        #expect(rig.pane.claudeSessionID == a, "an unconfirmed resume after a restart must not adopt")
        #expect(rig.log.persisted == [a])

        let control = try makeRig(stored: nil)
        control.route(control.start(a, source: "startup"))
        control.route(control.start(b, source: "resume"))
        #expect(control.pane.claudeSessionID == b, "control: without a restart the same resume adopts")
    }

    /// **Row CA21.** A pending adoption id does not survive
    /// `startFreshSession()`: after the refused adoption the resume child
    /// exits within the resume-failure window (`.resumeFailed`), Start Fresh
    /// spawns a fresh generation with no id and no pending id, the new
    /// thread C is learned by first sight (CA12b), and a later main-session
    /// `Stop` naming the old pending B adopts nothing (CA15: only
    /// `SessionStart` adopts a non-stored id).
    ///
    /// Ordering matters: C is learned BEFORE the `Stop` B. While the stored
    /// id is nil, a surviving pending B is invisible (the adoption path
    /// needs a previous id, and first sight would mint B regardless), so a
    /// `Stop` B routed first cannot tell a cleared pending id from a
    /// surviving one. Once C is stored, a surviving B would be retried on
    /// that `Stop` (CA13p) and replace C.
    ///
    /// Production edit that makes this fail: skip the reset of
    /// `pendingCodexAdoptionID` in `attemptSpawn()` (the `Stop` B then
    /// adopts B over C: stored id B, attempts `[B, C, B]`, a callback with
    /// previous C).
    @Test func aPendingAdoptionDoesNotSurviveStartFresh() async throws {
        let b = try Self.uuid(Self.b)
        let c = try Self.uuid(Self.c)
        let rig = try makeRigWithPendingB()
        rig.port.simulateTermination(generation: rig.port.currentGeneration, rawWaitStatus: 256)
        try await waitUntil {
            if case .resumeFailed = rig.pane.state { return true }
            return false
        }
        guard case .resumeFailed = rig.pane.state else {
            Issue.record("premise: an early non-zero exit of a resume launch is .resumeFailed")
            return
        }
        try #require(rig.pane.pendingCodexAdoptionID == b, "premise: termination alone does not clear the pending id")

        rig.pane.startFreshSession()
        try await waitUntil { rig.pane.state == .running }
        try #require(rig.pane.state == .running, "premise: Start Fresh spawned")
        rig.registerNewToken()

        #expect(rig.pane.pendingCodexAdoptionID == nil)
        #expect(rig.pane.claudeSessionID == nil)

        rig.route(rig.start(c, source: "startup"))
        #expect(rig.pane.claudeSessionID == c, "first sight applies to the new thread")
        #expect(rig.log.attempts == [b, c], "the refused B, then C's first sight")
        #expect(rig.log.persisted == [c])

        rig.route(rig.event("Stop", b, promptID: "stale-pending"))
        #expect(rig.pane.claudeSessionID == c, "a pending id from the previous generation replaced the new thread")
        #expect(rig.log.attempts == [b, c], "a pending id from the previous generation was retried")
        #expect(rig.log.persisted == [c])
        #expect(rig.callbacks.previousIDs.isEmpty, "first sight is not an adoption, and the stale B must not be adopted")
    }

    /// **Row CA22.** `close()` and `stop()` each drop a pending adoption id.
    ///
    /// Production edit that makes this fail: omit the clear of
    /// `pendingCodexAdoptionID` from `close()` or `stop()`.
    @Test(arguments: ["close", "stop"])
    func closeAndStopDropAPendingAdoption(action: String) throws {
        let rig = try makeRigWithPendingB()
        if action == "close" {
            rig.pane.close()
        } else {
            rig.pane.stop()
        }
        #expect(rig.pane.pendingCodexAdoptionID == nil, "the pending id survived the call itself")
        rig.port.simulateTermination(generation: rig.port.currentGeneration, rawWaitStatus: 0)
        #expect(rig.pane.pendingCodexAdoptionID == nil)
    }

    // MARK: - CA23, CU3, CU5

    /// **Row CA23 (SP1, SP2).** A sub-agent shaped event, `UserPromptSubmit`
    /// with `agent_id` naming B, is not adopted. Paired positive: a
    /// main-session `SessionStart clear` naming B is.
    ///
    /// Production edit that makes this fail: adopt on any event naming a new
    /// id; or ignore `isMainSession`.
    @Test func aSubAgentShapedEventIsNotAdopted() throws {
        let b = try Self.uuid(Self.b)
        let a = try Self.uuid(Self.a)
        let rig = try makeConfirmedRig()

        rig.route(rig.event("UserPromptSubmit", b, agentID: "a0000000000000001", promptID: "sub-turn"))
        #expect(rig.pane.claudeSessionID == a)
        #expect(rig.log.attempts.isEmpty)

        rig.route(rig.start(b, source: "clear"))
        #expect(rig.pane.claudeSessionID == b, "control: the main-session clear adopts")
    }

    /// **Row CU3.** A main-session `UserPromptSubmit` naming B arrives before
    /// `SessionStart` B: the early event adopts nothing, the `SessionStart`
    /// adopts, and B is persisted exactly once.
    ///
    /// Production edit that makes this fail: adopt on `UserPromptSubmit`; or
    /// persist again on a later event once adopted.
    @Test func aPromptBeforeTheSessionStartIsAdoptedOnceAtTheSessionStart() throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()

        rig.route(rig.event("UserPromptSubmit", b, promptID: "early"))
        #expect(rig.pane.claudeSessionID == a)
        #expect(rig.log.attempts.isEmpty)

        rig.route(rig.start(b, source: "clear"))
        rig.route(rig.event("Stop", b, promptID: "early"))
        #expect(rig.pane.claudeSessionID == b)
        #expect(rig.log.attempts == [b])
    }

    /// **Row CU5, routed.** A future Codex that drops `source` or renames
    /// it never adopts (fail-safe). Paired positive: `clear` adopts.
    ///
    /// Production edit that makes this fail: treat a missing or unknown
    /// `source` as a new thread.
    @Test(arguments: [String?.none, "new"])
    func aMissingOrRenamedSourceNeverAdopts(source: String?) throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()

        rig.route(rig.start(b, source: source))
        #expect(rig.pane.claudeSessionID == a)
        #expect(rig.log.attempts.isEmpty)

        rig.route(rig.start(b, source: "clear"))
        #expect(rig.pane.claudeSessionID == b, "control: clear adopts")
    }

    // MARK: - CA24: non-main new-thread SessionStart (review finding 8)

    /// **Row CA24 (SP1, review finding 8).** On a confirmed pane holding A,
    /// a `SessionStart startup` naming a new id B in a non-main shape is
    /// not adopted: `agent_id` set (pane `cwd`), `cwd` outside the pane
    /// folder, or `cwd` inside `<folder>/.claude/worktrees/<name>` (created
    /// on disk, so containment resolves). The pane keeps A, no persist is
    /// attempted, no callback fires and nothing is left pending. Premise per
    /// arm: the production `MainSessionPredicate`, over the same
    /// `CanonicalPathGuard.contains` that `route` uses, answers false for
    /// the shaped event and true for the main-shaped `startup` B. Paired
    /// positive: that main-shaped event on the same pane then adopts B.
    ///
    /// Production edit that makes this fail: pass anything but the
    /// predicate's answer as `isMainSession` from `route` to
    /// `applyCodexConversationAdoption`, for example `true` (b19): every arm
    /// then adopts B. `CodexConversationAdoption.decide` refuses `agent_id`
    /// only through `isMainSession` (`startup` adopts on a stored id
    /// otherwise), so the `agent_id` arm reddens as well; CA23's
    /// `UserPromptSubmit` shape does not, because `decide` refuses any
    /// non-`SessionStart` event by name.
    @Test(arguments: ["agentID", "outsideCwd", "worktreeCwd"])
    func aNonMainNewThreadSessionStartIsNotAdopted(shape: String) throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()
        let shaped: HookEvent
        switch shape {
        case "agentID":
            shaped = HookEvent(hookEventName: "SessionStart", sessionID: b, agentID: "a0000000000000001", cwd: rig.folder.cwd, source: "startup")
        case "outsideCwd":
            let outside = try makeFolder()
            shaped = HookEvent(hookEventName: "SessionStart", sessionID: b, cwd: outside.cwd, source: "startup")
        default:
            let worktree = URL(fileURLWithPath: rig.folder.paneFolder, isDirectory: true)
                .appendingPathComponent(".claude/worktrees/feature", isDirectory: true)
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            let worktreeCwd = try CanonicalPathGuard.canonical(worktree.path)
            shaped = HookEvent(hookEventName: "SessionStart", sessionID: b, cwd: worktreeCwd, source: "startup")
        }
        let isContained: (String, String) -> Bool? = { candidate, ancestor in CanonicalPathGuard.contains(ancestor, candidate) }
        let mainShaped = rig.start(b, source: "startup")
        try #require(!MainSessionPredicate.isMainSession(shaped, paneFolder: rig.pane.identity.folderPath, isContained: isContained),
                     "premise: the \(shape) event is not the main session")
        try #require(MainSessionPredicate.isMainSession(mainShaped, paneFolder: rig.pane.identity.folderPath, isContained: isContained),
                     "premise: the same startup B without the shape is the main session")

        rig.route(shaped)
        #expect(rig.pane.claudeSessionID == a, "a non-main SessionStart must not move the pane off A")
        #expect(rig.log.attempts.isEmpty, "a non-main SessionStart must not persist anything")
        #expect(rig.callbacks.previousIDs.isEmpty, "a non-main SessionStart must not report an adoption")
        #expect(rig.pane.pendingCodexAdoptionID == nil)

        rig.route(mainShaped)
        #expect(rig.pane.claudeSessionID == b, "control: the main-shaped startup adopts")
        #expect(rig.log.persisted == [b])
        #expect(rig.callbacks.previousIDs == [a])
    }

    // MARK: - CP1: restart after adoption

    /// **Row CP1.** After adopting B, `restart()` launches `codex resume B`.
    ///
    /// Production edit that makes this fail: adopt into a field
    /// `CLILaunchPlan` does not read; or keep the launch id in a separate
    /// copy taken at construction.
    @Test func aRestartAfterAdoptionResumesTheAdoptedConversation() async throws {
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let rig = try makeConfirmedRig()
        try #require(lastLaunchResumes(rig.port, a), "premise: generation 1 resumed A")
        rig.route(rig.start(b, source: "clear"))

        try await restartAndRespawn(rig)

        let launch = try #require(rig.port.startedRequests.last, "premise: the respawn recorded a request")
        #expect(Array(launch.arguments.suffix(2)) == ["resume", b.uuidString])
    }

    // MARK: - Workspace fixtures (titles, CP2-CP4)

    /// A real `PaneWorkspace` (the `SessionTitleMonitoringTests` recipe) over
    /// `store`, with an injected Codex index reader, one hosted key window,
    /// and one running Codex pane that has learned A through
    /// `workspace.attention.route`.
    @MainActor
    struct WorkspaceRig {
        let workspace: PaneWorkspace
        let index: SessionTitleRefreshTests.IndexReader
        let workstream: WorkstreamID
        let window: WindowID
        let pane: PaneSession
        let cwd: String
        let token: SpawnToken

        func route(_ event: HookEvent) {
            workspace.attention.route(token: token, event: event)
        }

        func start(_ id: UUID, source: String) -> HookEvent {
            HookEvent(hookEventName: "SessionStart", sessionID: id, cwd: cwd, source: source)
        }
    }

    private static func makeWorkspace(store: any WorkstreamStore, index: SessionTitleRefreshTests.IndexReader) throws -> PaneWorkspace {
        let suite = "com.klassconcepts.KlassTerm.tests.codex-adoption-workspace.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let locator = CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
        return try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: store,
            portFactory: { FakeChildProcessPort() }, locator: locator,
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false,
                currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("codex-adoption-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            providerSecureValueStore: InMemorySecureValueStore(),
            aiProviderStore: SessionTitleMonitoringTests.ProviderStore(),
            apiChatStore: FakeAPIChatStore(),
            transcriptTailReader: { _, _ in nil },
            codexIndexReader: { _ in await index.read() })
    }

    private func makeWorkspaceRig(store: any WorkstreamStore) throws -> WorkspaceRig {
        let a = try Self.uuid(Self.a)
        let index = SessionTitleRefreshTests.IndexReader()
        index.serve(SessionTitleRefreshTests.codexIndex([(Self.a, "Old")]))
        let workspace = try Self.makeWorkspace(store: store, index: index)
        let workstream = try #require(workspace.createWorkstream(name: "Codex adoption")?.id)
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream], key: true)
        let folder = try makeFolder()
        let pane = workspace.openPane(projectID: nil, folderPath: folder.paneFolder,
            displayName: "Codex pane", workstreamID: workstream, cli: .codex, select: false)
        try #require(pane.state == .running, "premise: the workspace pane spawned")
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: pane.id), "premise: the test token registered")
        let rig = WorkspaceRig(workspace: workspace, index: index, workstream: workstream, window: window, pane: pane, cwd: folder.cwd, token: token)
        rig.route(rig.start(a, source: "startup"))
        try #require(pane.claudeSessionID == a, "premise: the workspace pane learned A by first sight")
        return rig
    }

    /// Waits (bounded) for `condition`, then requires it.
    private func requireEventually(_ message: Comment, seconds: Double = 5, _ condition: () -> Bool) async throws {
        try await waitUntil(seconds: seconds, condition)
        try #require(condition(), message)
    }

    /// Settles a known title "Old" for A, visible and durable.
    private func settleOldTitle(_ rig: WorkspaceRig, store: FakeWorkstreamStore) async throws {
        let outcome = await rig.workspace.refreshSessionTitle(for: rig.pane.id)
        try #require(outcome == .settled, "premise: the A title read settled")
        try #require(rig.pane.sessionTitle == "Old", "premise: A's title is known")
        try #require(store.panes.first(where: { $0.id == rig.pane.id })?.sessionTitle == "Old", "premise: A's title is durable")
    }

    // MARK: - CT1, CT2, CT3: titles

    /// **Row CT1.** With A's title "Old" known, adopting B resets the
    /// in-memory title and tier to `nil` synchronously at the routed
    /// `SessionStart`, the title source now names B, and the next refresh
    /// applies B's index name "New" visibly and durably.
    ///
    /// Production edit that makes this fail: skip the title reset at
    /// adoption; or adopt into a field `sessionTitleSource` does not read.
    @Test func adoptionResetsTheTitleAndTheNextRefreshReadsTheNewConversation() async throws {
        let b = try Self.uuid(Self.b)
        let store = FakeWorkstreamStore()
        let rig = try makeWorkspaceRig(store: store)
        try await settleOldTitle(rig, store: store)

        rig.route(rig.start(b, source: "clear"))
        #expect(rig.pane.sessionTitle == nil, "the old conversation's title survived the adoption")
        #expect(rig.pane.sessionTitleTier == nil)
        #expect(rig.workspace.sessionTitleSource(for: rig.pane)?.sessionID == b)

        rig.index.serve(SessionTitleRefreshTests.codexIndex([(Self.a, "Old"), (Self.b, "New")]))
        let outcome = await rig.workspace.refreshSessionTitle(for: rig.pane.id)
        #expect(outcome == .settled)
        #expect(rig.pane.sessionTitle == "New")
        #expect(store.panes.first(where: { $0.id == rig.pane.id })?.sessionTitle == "New")
    }

    /// **Row CT2.** B has no index name yet: after adoption a refresh finds
    /// nothing for B, so the in-memory title stays `nil` while the persisted
    /// title keeps A's "Old" until B is named (the documented residual).
    ///
    /// Production edit that makes this fail: skip the title reset at
    /// adoption (the pane keeps showing "Old"); or clear the persisted
    /// title at adoption.
    @Test func adoptionOfAnUnnamedConversationLeavesNoTitleInMemory() async throws {
        let b = try Self.uuid(Self.b)
        let store = FakeWorkstreamStore()
        let rig = try makeWorkspaceRig(store: store)
        try await settleOldTitle(rig, store: store)

        rig.route(rig.start(b, source: "clear"))
        try #require(rig.pane.claudeSessionID == b, "setup: B adopted")
        _ = await rig.workspace.refreshSessionTitle(for: rig.pane.id)

        #expect(rig.pane.sessionTitle == nil)
        #expect(store.panes.first(where: { $0.id == rig.pane.id })?.sessionTitle == "Old")
    }

    /// **Row CT3.** A title read for A is parked in the index reader when B
    /// is adopted; released with an A title "Stale", it never applies, and
    /// after an awaited refresh (index still naming only A) the pane shows
    /// no title. Paired positive: once the index names B, the next refresh
    /// applies it.
    ///
    /// Production edit that makes this fail: skip the adoption (the pane
    /// keeps A, so the A read's title applies); or drop the source check in
    /// `refreshSessionTitle` together with the request-id supersession.
    @Test func aTitleReadInFlightForTheOldConversationIsDiscarded() async throws {
        let b = try Self.uuid(Self.b)
        let store = FakeWorkstreamStore()
        let rig = try makeWorkspaceRig(store: store)
        try await settleOldTitle(rig, store: store)

        rig.index.setParking(true)
        let workspace = rig.workspace
        let paneID = rig.pane.id
        let finished = Flag()
        let read = Task { @MainActor in
            _ = await workspace.refreshSessionTitle(for: paneID)
            finished.isSet = true
        }
        try await requireEventually("premise: the A read parked in the reader") { rig.index.parkedCount == 1 }

        rig.route(rig.start(b, source: "clear"))
        rig.index.setParking(false)
        rig.index.resumeAllParked(with: SessionTitleRefreshTests.codexIndex([(Self.a, "Stale")]))
        try await requireEventually("premise: the released read finished") { finished.isSet }
        await read.value

        #expect(rig.pane.sessionTitle != "Stale")
        _ = await rig.workspace.refreshSessionTitle(for: rig.pane.id)
        #expect(rig.pane.sessionTitle == nil, "the pane still shows a title from the old conversation")
        #expect(store.panes.first(where: { $0.id == rig.pane.id })?.sessionTitle != "Stale")

        rig.index.serve(SessionTitleRefreshTests.codexIndex([(Self.a, "Old"), (Self.b, "Fresh")]))
        _ = await rig.workspace.refreshSessionTitle(for: rig.pane.id)
        #expect(rig.pane.sessionTitle == "Fresh", "control: B's own name applies")
    }

    // MARK: - CP2, CP3, CP4: persistence through the workspace

    /// **Row CP2, against the real store.** A workspace over a real GRDB
    /// database adopts B through its own wiring; a second workspace opened
    /// on the same database file (a relaunch) restores the pane `.dormant`
    /// holding B, and Resume launches `codex resume B`.
    ///
    /// Production edit that makes this fail: persist the adoption anywhere
    /// but `pane.claudeSessionId` (or not at all), or skip the persist and
    /// only set the in-memory id.
    @Test func aRelaunchAfterAdoptionRestoresAndResumesTheAdoptedConversation() async throws {
        let b = try Self.uuid(Self.b)
        let directory = TestScratch.root.appendingPathComponent("klassterm-codex-relaunch-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("klassterm.sqlite")
        let firstDatabase = try KlassTermDatabase.open(fileURL: fileURL, legacyRegistryURL: nil)
        let rig = try makeWorkspaceRig(store: GRDBWorkstreamStore(queue: firstDatabase.queue))
        rig.route(rig.start(b, source: "clear"))
        #expect(rig.pane.claudeSessionID == b, "the first launch adopted B")

        let relaunchDatabase = try KlassTermDatabase.open(fileURL: fileURL, legacyRegistryURL: nil)
        let relaunched = try Self.makeWorkspace(store: GRDBWorkstreamStore(queue: relaunchDatabase.queue), index: SessionTitleRefreshTests.IndexReader())
        relaunched.loadPersistedState()
        guard case .terminal(let restored)? = relaunched.runtime(id: rig.pane.id) else {
            Issue.record("premise: the relaunch restored the pane as a terminal pane")
            return
        }
        try #require(restored.state == .dormant, "premise: a restored pane is dormant")
        #expect(restored.claudeSessionID == b, "the relaunch restored the pre-adoption id")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        restored.attach(to: container)
        restored.containerDidLayout(size: container.bounds.size)
        restored.resume()
        let port = try PerWindowWorkspaceFixture.port(for: restored)
        try await requireEventually("premise: Resume spawned") { port.startedRequests.count == 1 }
        #expect(lastLaunchResumes(port, b), "Resume does not resume the adopted conversation")
    }

    /// **Row CP3.** After adopting B, closing the workstream (stopping the
    /// pane) and reopening it keeps B: the stopped pane and its row hold B,
    /// and Resume launches `codex resume B`.
    ///
    /// Production edit that makes this fail: adopt in memory only; or
    /// restore the launch id on stop.
    @Test func closingAndReopeningTheWorkstreamKeepsTheAdoptedConversation() async throws {
        let b = try Self.uuid(Self.b)
        let store = FakeWorkstreamStore()
        let rig = try makeWorkspaceRig(store: store)
        rig.route(rig.start(b, source: "clear"))

        let outcome = rig.workspace.closeWorkstream(rig.workstream, inWindow: rig.window, stoppingActivePanes: true)
        try #require(outcome == .closed(stoppedPaneCount: 1), "premise: the workstream closed, stopping one pane")
        let port = try PerWindowWorkspaceFixture.port(for: rig.pane)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try await requireEventually("premise: the stopped pane is dormant") { rig.pane.state == .dormant }

        rig.workspace.showWorkstreamInFrontWindow(rig.workstream)
        try #require(rig.workspace.windows.window(hosting: rig.workstream) == rig.window, "premise: the workstream is hosted again")
        #expect(rig.pane.claudeSessionID == b)
        #expect(store.panes.first(where: { $0.id == rig.pane.id })?.claudeSessionId == b)

        let before = port.startedRequests.count
        rig.pane.resume()
        try await requireEventually("premise: Resume spawned") { port.startedRequests.count == before + 1 }
        #expect(lastLaunchResumes(port, b))
    }

    /// **Row CP4.** The registry refuses the write at adoption (a read-only
    /// store): the pane keeps A in memory and in the row, and B is pending.
    /// Once writes work again, the next main-session `Stop` naming B adopts
    /// and writes it.
    ///
    /// Production edit that makes this fail: believe B before the registry
    /// write succeeds; or drop the pending retry.
    @Test func aReadOnlyRegistryAtAdoptionLeavesThePendingRetry() throws {
        struct ReadOnly: Error {}
        let a = try Self.uuid(Self.a)
        let b = try Self.uuid(Self.b)
        let store = FakeWorkstreamStore()
        let rig = try makeWorkspaceRig(store: store)
        store.updatePaneSessionIDError = ReadOnly()

        rig.route(rig.start(b, source: "clear"))
        #expect(rig.pane.claudeSessionID == a)
        #expect(store.panes.first(where: { $0.id == rig.pane.id })?.claudeSessionId == a)
        #expect(rig.pane.pendingCodexAdoptionID == b)

        store.updatePaneSessionIDError = nil
        rig.route(rig.event("Stop", b))
        #expect(rig.pane.claudeSessionID == b)
        #expect(store.panes.first(where: { $0.id == rig.pane.id })?.claudeSessionId == b)
        #expect(rig.pane.pendingCodexAdoptionID == nil)
    }
}

extension CodexConversationAdoptionRouteTests.WorkspaceRig {
    /// A main-session event other than `SessionStart`.
    func event(_ name: String, _ id: UUID) -> HookEvent {
        HookEvent(hookEventName: name, sessionID: id, promptID: "workspace-turn", cwd: cwd)
    }
}
