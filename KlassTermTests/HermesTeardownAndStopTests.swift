import Foundation
import Testing
@testable import KlassTerm

/// Hermes Agent Support, test batch 5: worktree teardown and workstream
/// stop warnings (Amendment 1 section 3.4 rows T1, T1w, T3, T3w, T4;
/// safety property SP-H10; decision D3). KlassTerm cannot see or stop a
/// Hermes gateway turn, so where the user commits to removing a worktree
/// or stopping a workstream it says a running Hermes turn continues.
/// Nothing is blocked and no interrupt is sent (Q14).
///
/// Rows not here: T2 (residual, README only, no test) and T5 (a Hermes-side
/// race with no KlassTerm suspension point; manual M12).
///
/// **Provenance of every expected value.** The Hermes line, the Hermes
/// sentence and the existing prompt text are literals copied from
/// Amendment 1 section 3.4 and from the shipped literals
/// (`WorktreeTeardownConfirmationLabelTests`, `WorkstreamCloseTests`),
/// never built by calling the production builders.
///
/// **Every warning has its control in the same body**: a Claude, Codex or
/// Terminal pane, or no running Hermes pane, gives byte-identical existing
/// text or `false`. So each body is red at the stub on its Hermes
/// assertion, and an implementation that warns for every pane cannot pass.
///
/// Workspaces are the in-memory `PaneWorkspace` over `FakeWorkstreamStore`,
/// `FakeChildProcessPort`, `InMemoryWorktreeStore` and
/// `ScriptedGitWorktreeService` (`PerWindowWorkspaceFixture`): nothing
/// forks, execs or signals a real process, and no teardown is ever
/// performed, so no folder is touched.
@MainActor
@Suite("Hermes Agent panes: teardown and workstream stop warnings (batch 5)")
struct HermesTeardownAndStopTests {
    private typealias W = PerWindowWorkspaceFixture

    // MARK: - Literals with independent provenance

    /// Amendment 1 section 3.4, row T1, verbatim.
    static let hermesTeardownLine = "This is a Hermes Agent pane. Closing it only disconnects it from its Hermes session, so a turn that is still running continues in Hermes and may keep changing files in this worktree. Stop that turn in Hermes before removing the worktree."

    /// Amendment 1 section 3.4, row T3, verbatim.
    static let hermesStopSentence = "A Hermes Agent pane is only disconnected; a turn it started keeps running in Hermes."

    /// The shipped close confirmation's fixed sentence (Workstream Close
    /// Amendment 1 section 4.1; the same literal `WorkstreamCloseTests`
    /// pins).
    static let closeFixedSentence = "Nothing is deleted. Reopen the workstream and choose Resume to continue; a pane with a saved conversation resumes it, and a terminal pane starts a new shell."

    static let worktreePath = "/tmp/repo-worktrees/feature"

    /// Today's `.pending` message for a pane-close prompt over
    /// `record()`: path, branch, then the two constant closing lines.
    static let pendingMessageToday = "/tmp/repo-worktrees/feature\nBranch: feature\nThe branch itself is left in place; delete it separately from Manage Worktrees if wanted.\nThis cannot be undone."

    /// The same prompt for a Hermes pane: the Hermes line on its own line,
    /// immediately before the branch line.
    static let pendingMessageHermes = "/tmp/repo-worktrees/feature\nBranch: feature\n" + hermesTeardownLine + "\nThe branch itself is left in place; delete it separately from Manage Worktrees if wanted.\nThis cannot be undone."

    /// Today's message for `.resolved(count: 2, measured: true)` with an
    /// empty, readable DerivedData set (no DerivedData sentence).
    static let resolvedMessageToday = "/tmp/repo-worktrees/feature\nBranch: feature\n2 uncommitted change(s) will be discarded if you remove the worktree.\nThe branch itself is left in place; delete it separately from Manage Worktrees if wanted.\nThis cannot be undone."

    static let resolvedMessageHermes = "/tmp/repo-worktrees/feature\nBranch: feature\n2 uncommitted change(s) will be discarded if you remove the worktree.\n" + hermesTeardownLine + "\nThe branch itself is left in place; delete it separately from Manage Worktrees if wanted.\nThis cannot be undone."

    static let hermesUUIDString = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
    static let claudeUUIDString = "C1A0DE00-AAAA-4BBB-8CCC-DDDDEEEEFFFF"

    // MARK: - Fixtures

    private static func record(paneID: PaneID? = nil, worktreePath: String = worktreePath) -> WorktreeRecord {
        WorktreeRecord(paneId: paneID, repoPath: "/tmp/repo", worktreePath: worktreePath, branch: "feature", state: .active)
    }

    private static func emptyDerivedData() -> DerivedDataSweeper.DerivedDataMatchSet {
        DerivedDataSweeper.DerivedDataMatchSet(
            worktreePath: worktreePath,
            matches: [],
            rootWasReadable: true,
            totalSizeBytes: 0,
            totalSizeIsLowerBound: false,
            frozenAt: Date()
        )
    }

    private static func pendingPrompt(closingPaneCLI: CLIKind??) -> PaneWorkspace.WorktreeTeardownPrompt {
        var prompt = PaneWorkspace.WorktreeTeardownPrompt(paneID: PaneID(), worktreeRecord: record(), measurements: .pending, changeCountMismatch: nil, owningWindowID: WindowID())
        if let closingPaneCLI {
            prompt.closingPaneCLI = closingPaneCLI
        }
        return prompt
    }

    private static func resolvedPrompt(closingPaneCLI: CLIKind??) -> PaneWorkspace.WorktreeTeardownPrompt {
        var prompt = PaneWorkspace.WorktreeTeardownPrompt(
            paneID: PaneID(),
            worktreeRecord: record(),
            measurements: .resolved(uncommittedChangeCount: 2, uncommittedChangeCountWasMeasured: true, derivedData: emptyDerivedData()),
            changeCountMismatch: nil,
            owningWindowID: WindowID()
        )
        if let closingPaneCLI {
            prompt.closingPaneCLI = closingPaneCLI
        }
        return prompt
    }

    private static func uuid(_ literal: String) throws -> UUID {
        let id = try #require(UUID(uuidString: literal), "premise: the UUID literal parses")
        try #require(id.uuidString == literal, "premise: the UUID literal is its own uppercase uuidString")
        return id
    }

    private static func open(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, cli: CLIKind) -> PaneSession {
        workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: name, workstreamID: workstream, cli: cli, select: false)
    }

    private static func openRunning(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, cli: CLIKind) throws -> PaneSession {
        let session = open(workspace, name, in: workstream, cli: cli)
        try #require(session.state == .running, "fixture premise: \(name) reached .running against its fake port")
        try #require(session.cli == cli, "fixture premise: \(name) runs the CLI it was opened with")
        try #require(session.hasLiveChild, "fixture premise: \(name) has a live child")
        return session
    }

    private static func restored(_ workspace: PaneWorkspace, _ id: PaneID) throws -> PaneSession {
        guard case .terminal(let session)? = workspace.runtime(id: id) else {
            Issue.record("fixture premise: the seeded row restored as a terminal pane")
            throw CancellationError()
        }
        return session
    }

    /// Attaches a fresh `.active` worktree record to `paneID` through the
    /// registry, the state `worktrees.record(forPane:)` reads.
    private static func attachWorktree(_ workspace: PaneWorkspace, to paneID: PaneID, path: String) throws -> WorktreeRecord {
        let inserted = try #require(workspace.worktrees.insert(record(worktreePath: path)), "fixture premise: the in-memory worktree registry accepted the record")
        workspace.worktrees.attach(worktreeID: inserted.id, paneID: paneID)
        let attached = try #require(workspace.worktrees.record(forPane: paneID), "fixture premise: the worktree is attached to the pane")
        try #require(attached.id == inserted.id, "fixture premise: the pane's worktree is the one just attached")
        return attached
    }

    private static func teardown(_ workspace: PaneWorkspace) {
        workspace.attention.stop()
        for pane in workspace.panes {
            let port = pane.port as? FakeChildProcessPort
            pane.close()
            if let port, port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
        }
    }

    // MARK: - T1: the teardown message

    /// **Row T1, `.pending`.** A pane-close prompt whose `closingPaneCLI`
    /// is `.hermes` renders the Hermes line as its own line, immediately
    /// before "The branch itself is left in place ...". Controls in the
    /// same body: `.claude`, `.codex`, `.shell`, an explicit `nil` and the
    /// field never set each render today's message byte for byte.
    ///
    /// Production edit that makes this fail: drop the Hermes line from
    /// `WorktreeTeardownConfirmation.message(for:)`; append it after
    /// "This cannot be undone."; add it for every non-`nil` CLI (the Claude
    /// control fails).
    ///
    /// **Predicted RED at the stub** on the first `#expect` (the stub's
    /// `message(for:)` ignores `closingPaneCLI`, so the Hermes prompt
    /// renders `pendingMessageToday`).
    @Test func aPendingHermesPaneClosePromptSaysARunningTurnContinues() {
        #expect(WorktreeTeardownConfirmation.message(for: Self.pendingPrompt(closingPaneCLI: .some(.hermes))) == Self.pendingMessageHermes, "the Hermes pane's pending teardown message does not carry the Hermes line before the branch line")

        #expect(WorktreeTeardownConfirmation.message(for: Self.pendingPrompt(closingPaneCLI: .none)) == Self.pendingMessageToday, "control: a prompt with the field absent changed")
        let controls: [CLIKind?] = [.claude, .codex, .shell, nil]
        for cli in controls {
            #expect(WorktreeTeardownConfirmation.message(for: Self.pendingPrompt(closingPaneCLI: .some(cli))) == Self.pendingMessageToday, "control: a \(String(describing: cli)) pane's pending teardown message is not today's")
        }
    }

    /// **Row T1, `.resolved(count: 2, measured: true)`.** As above, with
    /// the change-count sentence present: the Hermes line sits after it and
    /// before the branch line.
    ///
    /// Production edit that makes this fail: place the Hermes line before
    /// the change-count sentence; render it only while `.pending`; add it
    /// for Codex too.
    ///
    /// **Predicted RED at the stub** on the first `#expect`.
    @Test func aResolvedHermesPaneClosePromptSaysARunningTurnContinues() {
        #expect(WorktreeTeardownConfirmation.message(for: Self.resolvedPrompt(closingPaneCLI: .some(.hermes))) == Self.resolvedMessageHermes, "the Hermes pane's resolved teardown message does not carry the Hermes line before the branch line")

        #expect(WorktreeTeardownConfirmation.message(for: Self.resolvedPrompt(closingPaneCLI: .none)) == Self.resolvedMessageToday, "control: a prompt with the field absent changed")
        let controls: [CLIKind?] = [.claude, .codex, .shell, nil]
        for cli in controls {
            #expect(WorktreeTeardownConfirmation.message(for: Self.resolvedPrompt(closingPaneCLI: .some(cli))) == Self.resolvedMessageToday, "control: a \(String(describing: cli)) pane's resolved teardown message is not today's")
        }
    }

    // MARK: - T1w: the workspace sets closingPaneCLI

    /// **Row T1w.** Closing a running Hermes pane that owns a worktree,
    /// through `prepareWorktreeTeardownPrompt(forPaneClosing:inWindow:)`,
    /// presents a prompt with `closingPaneCLI == .hermes`, and its message
    /// carries the Hermes line. Controls in the same body: a Codex pane's
    /// prompt says `.codex` and its message lacks the line; the Worktrees
    /// sheet path for the Hermes pane's own worktree
    /// (`prepareWorktreeTeardownPrompt(forWorktree:inWindow:)`, no pane
    /// closed) says `nil` even though the worktree row still names the
    /// Hermes pane.
    ///
    /// Production edit that makes this fail: never set `closingPaneCLI` in
    /// `presentTeardownPrompt`; set it from the worktree row's `paneId` for
    /// the sheet path too (the sheet control fails); hard-code `.hermes`.
    ///
    /// **Predicted RED at the stub** on
    /// `hermesPrompt.closingPaneCLI == .hermes` (the stub never sets it;
    /// it reads `nil`). The Codex `.codex` expectation is red too.
    @Test func closingAHermesPaneThatOwnsAWorktreeMarksThePromptHermes() async throws {
        let git = ScriptedGitWorktreeService()
        let workspace = try W.makeWorkspace(git: git)
        defer { Self.teardown(workspace) }
        let workstream = try W.createWorkstream(workspace, "Teardown")
        let window = W.openWindow(workspace, hosting: [workstream])
        let hermes = try Self.openRunning(workspace, "Hermes", in: workstream, cli: .hermes)
        let codex = try Self.openRunning(workspace, "Codex", in: workstream, cli: .codex)
        let hermesWorktree = try Self.attachWorktree(workspace, to: hermes.id, path: "/tmp/repo-worktrees/hermes")
        _ = try Self.attachWorktree(workspace, to: codex.id, path: "/tmp/repo-worktrees/codex")

        let hermesPrompt = try #require(await workspace.prepareWorktreeTeardownPrompt(forPaneClosing: hermes.id, inWindow: window), "fixture premise: a worktree-owning Hermes pane gets a teardown prompt")
        try #require(hermesPrompt.paneID == hermes.id, "fixture premise: the prompt closes the Hermes pane")
        #expect(hermesPrompt.closingPaneCLI == .hermes, "the Hermes pane's teardown prompt does not record that it closes a Hermes pane")
        #expect(workspace.teardownPrompt?.closingPaneCLI == .hermes, "the presented teardown prompt does not record the Hermes pane")
        #expect(WorktreeTeardownConfirmation.message(for: hermesPrompt).contains(Self.hermesTeardownLine), "the Hermes pane's presented prompt does not say a running turn continues")

        let codexPrompt = try #require(await workspace.prepareWorktreeTeardownPrompt(forPaneClosing: codex.id, inWindow: window), "fixture premise: a worktree-owning Codex pane gets a teardown prompt")
        try #require(codexPrompt.paneID == codex.id, "fixture premise: the prompt closes the Codex pane")
        #expect(codexPrompt.closingPaneCLI == .codex, "control: the Codex pane's teardown prompt does not record Codex")
        #expect(!WorktreeTeardownConfirmation.message(for: codexPrompt).contains(Self.hermesTeardownLine), "control: the Codex pane's prompt carries the Hermes line")

        try #require(workspace.worktrees.record(id: hermesWorktree.id)?.paneId == hermes.id, "fixture premise: the Hermes worktree row still names the Hermes pane")
        let sheetPrompt = try #require(await workspace.prepareWorktreeTeardownPrompt(forWorktree: hermesWorktree.id, inWindow: window), "fixture premise: the sheet path presents a prompt for the Hermes worktree")
        try #require(sheetPrompt.paneID == nil, "fixture premise: the sheet path closes no pane")
        #expect(sheetPrompt.closingPaneCLI == nil, "control: the sheet path, which closes no pane, records a closing CLI")
        #expect(!WorktreeTeardownConfirmation.message(for: sheetPrompt).contains(Self.hermesTeardownLine), "control: the sheet path's prompt carries the Hermes line")

        await workspace.awaitAllTeardownProbesForTesting()
        workspace.dismissTeardownPrompt()
    }

    // MARK: - T3: the close confirmation message

    /// **Row T3.** `closeConfirmationMessage(activePaneNames: ["H"],
    /// includesHermesPane: true)` is today's message, one space, then the
    /// Hermes sentence. Controls in the same body: `includesHermesPane:
    /// false` and the parameter omitted give today's message byte for
    /// byte, for one and for two names.
    ///
    /// Production edit that makes this fail: drop the sentence; join it
    /// without the space; append it regardless of the flag (the controls
    /// fail); put it before the fixed sentence.
    ///
    /// **Predicted RED at the stub** on the first `#expect` (the stub
    /// ignores `includesHermesPane`).
    @Test func theWorkstreamStopConfirmationSaysARunningHermesTurnContinues() {
        let todayOne = "This stops 1 running pane: \u{201C}H\u{201D}. " + Self.closeFixedSentence
        let todayTwo = "This stops 2 running panes: \u{201C}H\u{201D} and \u{201C}C\u{201D}. " + Self.closeFixedSentence

        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["H"], includesHermesPane: true) == todayOne + " " + Self.hermesStopSentence, "the stop confirmation does not add the Hermes sentence")
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["H", "C"], includesHermesPane: true) == todayTwo + " " + Self.hermesStopSentence, "the two-name stop confirmation does not add the Hermes sentence")

        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["H"], includesHermesPane: false) == todayOne, "control: includesHermesPane false changed today's message")
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["H"]) == todayOne, "control: the default changed today's message")
        #expect(WorkstreamHeaderRowView.closeConfirmationMessage(activePaneNames: ["H", "C"], includesHermesPane: false) == todayTwo, "control: includesHermesPane false changed today's two-name message")
    }

    // MARK: - T3w: workstreamCloseStopsHermesPane

    /// **Row T3w, live and exited.** A workstream holding a running Hermes
    /// pane and a running Claude pane answers `true`; once the Hermes
    /// child exits (the Claude pane still live) it answers `false`.
    /// Control in the same body: a second workstream whose live panes are
    /// Claude, Codex and Terminal only answers `false` (an implementation
    /// that answers "any live pane" fails here).
    ///
    /// Production edit that makes this fail: return `false`; test `cli ==
    /// .hermes` without `hasLiveChild` (the exited half fails); test
    /// `hasLiveChild` without the CLI (the control fails); resolve panes
    /// from another workstream.
    ///
    /// **Predicted RED at the stub** on the first `#expect` (the stub
    /// returns `false`).
    @Test func aWorkstreamWithARunningHermesPaneWarnsAndOneWithoutDoesNot() throws {
        let workspace = try W.makeWorkspace()
        defer { Self.teardown(workspace) }
        let withHermes = try W.createWorkstream(workspace, "With Hermes")
        let withoutHermes = try W.createWorkstream(workspace, "Without Hermes")
        W.openWindow(workspace, hosting: [withHermes, withoutHermes])
        let hermes = try Self.openRunning(workspace, "Hermes", in: withHermes, cli: .hermes)
        _ = try Self.openRunning(workspace, "Claude", in: withHermes, cli: .claude)
        _ = try Self.openRunning(workspace, "Claude 2", in: withoutHermes, cli: .claude)
        _ = try Self.openRunning(workspace, "Codex", in: withoutHermes, cli: .codex)
        _ = try Self.openRunning(workspace, "Terminal", in: withoutHermes, cli: .shell)

        #expect(workspace.workstreamCloseStopsHermesPane(withHermes), "a workstream with a running Hermes pane does not report that closing it stops one")
        #expect(!workspace.workstreamCloseStopsHermesPane(withoutHermes), "control: a workstream of live Claude, Codex and Terminal panes reports a Hermes pane")

        let port = try W.port(for: hermes)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(!hermes.hasLiveChild, "fixture premise: the Hermes child exited")
        try #require(workspace.panes.contains { $0.cli == .claude && $0.hasLiveChild }, "fixture premise: a live non-Hermes pane remains")
        #expect(!workspace.workstreamCloseStopsHermesPane(withHermes), "a workstream whose Hermes child has exited still reports a running Hermes pane")
    }

    /// **Row T3w, dormant.** A restored workstream whose only Hermes pane
    /// is `.dormant`, beside a resumed (live) Claude pane, answers `false`;
    /// after the Hermes pane resumes it answers `true`, so the `false` is
    /// about dormancy and not a fixture that never reaches the check.
    ///
    /// Production edit that makes this fail: count a dormant Hermes pane
    /// (any Hermes row, or `state != .closed`); return `false` always.
    ///
    /// **Predicted RED at the stub** on the last `#expect` (after the
    /// resume, the stub still returns `false`).
    @Test func aDormantHermesPaneDoesNotWarnUntilItResumes() throws {
        let store = FakeWorkstreamStore()
        let stored = try store.createWorkstream(name: "Restored")
        let hermesRow = PaneRecord(workstreamId: stored.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Hermes",
                                   claudeSessionId: try Self.uuid(Self.hermesUUIDString), cli: .hermes, ordinal: 0)
        let claudeRow = PaneRecord(workstreamId: stored.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Claude",
                                   claudeSessionId: try Self.uuid(Self.claudeUUIDString), cli: .claude, ordinal: 1)
        for row in [hermesRow, claudeRow] { _ = try store.insertPane(row) }
        let workspace = try W.makeWorkspace(workstreamStore: store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        W.openWindow(workspace, hosting: [stored.id])
        let hermes = try Self.restored(workspace, hermesRow.id)
        let claude = try Self.restored(workspace, claudeRow.id)
        try #require(hermes.cli == .hermes && hermes.state == .dormant, "fixture premise: the Hermes row restored dormant")
        claude.resume()
        try #require(claude.hasLiveChild, "fixture premise: the Claude row resumed with a live child")

        #expect(!workspace.workstreamCloseStopsHermesPane(stored.id), "a dormant Hermes pane is reported as one the close would stop")

        hermes.resume()
        try #require(hermes.hasLiveChild, "fixture premise: the Hermes row resumed with a live child")
        #expect(workspace.workstreamCloseStopsHermesPane(stored.id), "a resumed Hermes pane is not reported as one the close would stop")
    }

    // MARK: - T4: the header records the flag and passes it

    /// **Row T4.** Source scan of `WorkstreamHeaderRowView.swift`: the
    /// `.needsConfirmation(let activePaneNames):` arm assigns a stored
    /// value from `workstreamCloseStopsHermesPane` (recorded at the click,
    /// beside `pendingCloseActivePaneNames`), and every
    /// `closeConfirmationMessage(activePaneNames:` call passes the stored
    /// names AND `includesHermesPane:` that same stored value. The value
    /// must reach the workspace: either the header calls
    /// `workspace.workstreamCloseStopsHermesPane(workstream.id)` or the rail
    /// wires a closure calling `workspace.workstreamCloseStopsHermesPane(section.id)`
    /// (the header holds no workspace at `b14b380`; it gets closures from
    /// `WorkstreamRailView`).
    ///
    /// Vacuity guards: the header source is the header's; the arm is found
    /// by its existing literal and contains the existing
    /// `pendingCloseActivePaneNames = activePaneNames`; the
    /// `closeConfirmationMessage` declaration line is found and excluded
    /// so it cannot count as a call.
    ///
    /// Production edit that makes this fail: compute the flag but pass
    /// `includesHermesPane: false` (or omit it); record it outside the arm
    /// (at render time); wire the rail's closure to `{ false }`.
    ///
    /// **Predicted RED at the stub** on "the arm does not record" (the
    /// header is unchanged).
    @Test func theHeaderRecordsTheHermesFlagAtTheClickAndPassesItToTheMessage() throws {
        let header = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        let arm = try #require(Self.span(of: header, from: "case .needsConfirmation(let activePaneNames):", to: "case "), "scan premise: the Close item handles .needsConfirmation")
        try #require(arm.contains("pendingCloseActivePaneNames = activePaneNames"), "scan premise: the arm is the one that stores the names")

        let recorded = Self.assignedIdentifier(in: arm, fromExpressionContaining: "orkstreamCloseStopsHermesPane")
        #expect(recorded != nil, "the .needsConfirmation arm does not record workstreamCloseStopsHermesPane")

        let lines = header.components(separatedBy: "\n")
        let declarations = lines.filter { $0.contains("func closeConfirmationMessage(") }
        try #require(declarations.count == 1, "scan premise: exactly one closeConfirmationMessage declaration line to exclude")
        let callSites = lines.filter { !$0.contains("func closeConfirmationMessage(") }.joined(separator: "\n")
        let calls = NewWorktreeTargetTests.occurrences(of: "closeConfirmationMessage(activePaneNames:", in: callSites)
        try #require(calls >= 1, "scan premise: the dialog calls closeConfirmationMessage")
        if let recorded {
            let passing = NewWorktreeTargetTests.occurrences(of: "closeConfirmationMessage(activePaneNames: pendingCloseActivePaneNames, includesHermesPane: \(recorded))", in: callSites)
            #expect(passing >= 1, "the confirmation Text does not pass the recorded flag as includesHermesPane")
            #expect(passing == calls, "a closeConfirmationMessage call passes something other than the recorded flag")
        }

        let rail = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamRailView.swift")
        try #require(rail.contains("WorkstreamHeaderRowView("), "scan premise: the rail builds the header")
        let callsDirectly = header.contains("workspace.workstreamCloseStopsHermesPane(workstream.id)")
        let wiredThroughRail = rail.contains("workspace.workstreamCloseStopsHermesPane(section.id)")
        #expect(callsDirectly || wiredThroughRail, "neither the header nor the rail asks the workspace whether this workstream's close stops a Hermes pane")
    }

    /// The scan helpers' own positives and negatives (trailing junk): an
    /// arm that assigns the flag yields its identifier; an arm that only
    /// calls it, or assigns a literal, yields `nil`; the span stops at the
    /// next `case `.
    ///
    /// Production edit that makes this fail: none; this pins the matcher,
    /// so loosening `assignedIdentifier` (accepting a bare call or a
    /// compound left-hand side) fails a negative.
    ///
    /// **Green before implementation by design** (it tests test code; a
    /// declared characterisation row of the scanner).
    @Test func theRecordingMatcherAcceptsOnlyAnAssignmentFromTheFlag() throws {
        let recordsIt = """
            case .needsConfirmation(let activePaneNames):
                pendingCloseActivePaneNames = activePaneNames
                pendingCloseIncludesHermesPane = workstreamCloseStopsHermesPane()
                isConfirmingClose = true
            case .refusedNotHostedHere:
            """
        let onlyCallsIt = """
            case .needsConfirmation(let activePaneNames):
                pendingCloseActivePaneNames = activePaneNames
                _ = workstreamCloseStopsHermesPane()
            case .refusedNotHostedHere:
            """
        let elsewhere = """
            case .needsConfirmation(let activePaneNames):
                pendingCloseActivePaneNames = activePaneNames
            case .refusedNotHostedHere:
                flag = workspace.workstreamCloseStopsHermesPane(workstream.id)
            """
        let recordsSpan = try #require(Self.span(of: recordsIt, from: "case .needsConfirmation(let activePaneNames):", to: "case "))
        let callsSpan = try #require(Self.span(of: onlyCallsIt, from: "case .needsConfirmation(let activePaneNames):", to: "case "))
        let elsewhereSpan = try #require(Self.span(of: elsewhere, from: "case .needsConfirmation(let activePaneNames):", to: "case "))

        #expect(Self.assignedIdentifier(in: recordsSpan, fromExpressionContaining: "orkstreamCloseStopsHermesPane") == "pendingCloseIncludesHermesPane")
        #expect(Self.assignedIdentifier(in: callsSpan, fromExpressionContaining: "orkstreamCloseStopsHermesPane") == nil, "a discarded call counts as recording")
        #expect(Self.assignedIdentifier(in: elsewhereSpan, fromExpressionContaining: "orkstreamCloseStopsHermesPane") == nil, "the span runs past the next case")
    }

    // MARK: - Scan helpers

    /// The text from the first `start` to the first `end` after it.
    private static func span(of source: String, from start: String, to end: String) -> String? {
        guard let lower = source.range(of: start) else { return nil }
        guard let upper = source.range(of: end, range: lower.upperBound..<source.endIndex) else { return nil }
        return String(source[lower.lowerBound..<upper.lowerBound])
    }

    /// The single identifier assigned (`name = ...`) on a line of `block`
    /// whose right-hand side contains `needle`; `nil` when no such line
    /// exists or the left-hand side is not a plain identifier (`_`
    /// included, which is a discard, not a record).
    private static func assignedIdentifier(in block: String, fromExpressionContaining needle: String) -> String? {
        for line in block.components(separatedBy: "\n") {
            guard let equals = line.range(of: " = ") else { continue }
            let lhs = line[line.startIndex..<equals.lowerBound].trimmingCharacters(in: .whitespaces)
            let rhs = line[equals.upperBound...]
            guard rhs.contains(needle) else { continue }
            guard !lhs.isEmpty, lhs != "_",
                  lhs.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                  let first = lhs.first, !first.isNumber else { continue }
            return lhs
        }
        return nil
    }
}
