import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

/// Hermes Agent Support, test batch 5: worktree teardown and workstream
/// stop warnings (Amendment 1 section 3.4 rows T1, T1w, T3, T3w, T4;
/// safety property SP-H10; decision D3), extended in batch B6 for
/// Amendment 2 (rows T6, T6b, T6c, T7, T1r, T1r-c, T1r-d, T3d, T3d-g,
/// T3d-o, T3d-w; SP-H10'; decisions D8, D9, D10): Close and Delete
/// Workstream refuse to stop a running Hermes pane on a confirmation whose
/// dialog did not warn about it, and the change-count re-confirmation
/// repeats the Hermes line. KlassTerm cannot see or stop a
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

    // MARK: - B6 (Amendment 2): fixtures

    private static let layoutSize = CGSize(width: 800, height: 600)

    private static func signals(_ session: PaneSession) throws -> [Int32] {
        try W.port(for: session).signals.map { entry in entry.signal }
    }

    private static func isResolved(_ measurements: TeardownMeasurements?) -> Bool {
        if case .resolved = measurements { return true }
        return false
    }

    /// Amendment 2 section 6, T6 steps 1-2: one workstream `W` hosted by a
    /// claimed window that has never laid out, so a pane opened in it
    /// stays `.idle` until its own `applyGeometry`. `P1` (Claude) and `H`
    /// (Hermes) are opened idle; `P1` is then started.
    private struct CloseFixture {
        let workspace: PaneWorkspace
        let window: WindowID
        let workstream: WorkstreamID
        let p1: PaneSession
        let h: PaneSession
    }

    private static func makeCloseFixture() throws -> CloseFixture {
        let workspace = try W.makeWorkspace()
        let workstream = try W.createWorkstream(workspace, "W")
        let window = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        try #require(workspace.lastContentSize == nil, "fixture premise: nothing has laid out, so a new pane stays idle")
        try #require(workspace.windows.window(hosting: workstream) == window, "fixture premise: the window hosts W")
        let p1 = Self.open(workspace, "P1", in: workstream, cli: .claude)
        let h = Self.open(workspace, "H", in: workstream, cli: .hermes)
        p1.applyGeometry(size: layoutSize)
        try #require(p1.state == .running && p1.hasLiveChild, "fixture premise: P1 runs")
        try #require(h.state == .idle && !h.hasLiveChild, "fixture premise: H has no child yet")
        try #require(h.cli == .hermes && p1.cli == .claude, "fixture premise: H is the Hermes pane and P1 the Claude pane")
        return CloseFixture(workspace: workspace, window: window, workstream: workstream, p1: p1, h: h)
    }

    // MARK: - T6, T6b, T6c: Close Workstream's confirm-time Hermes guard (D8)

    /// **Row T6 (Amendment 2 D8, SP-H10' (a) and (b)).** Asked with a
    /// running Claude pane and an idle Hermes pane, the dialog names `P1`
    /// and carries no Hermes warning. The Hermes pane starts before the
    /// confirm. The unwarned confirm (`hermesDisconnectWarned: false`)
    /// stops nothing, closes nothing, and asks again with both names. The
    /// re-asked dialog's confirm (`true`) closes and signals both.
    ///
    /// The existing K9 test (`WorkstreamCloseTests
    /// .aConfirmationActsOnTheLiveSetAtConfirmTime`, no Hermes pane, default
    /// flag) stays green, which is what rules out "re-ask whenever the live
    /// set changed".
    ///
    /// Production edit that makes this fail: ignore `hermesDisconnectWarned`
    /// in `closeWorkstream` (step 5 closes, today's code); re-ask whenever a
    /// running Hermes pane is present regardless of the flag (step 6 never
    /// closes); run the Hermes guard after `windows.closeWorkstream` (step 5
    /// leaves the workstream closed).
    ///
    /// **Predicted RED at the B6 stub** at step 5: the unwarned confirm
    /// returns `.closed(stoppedPaneCount: 2)` and both panes read
    /// `[SIGTERM]`; the window no longer hosts W. Step 6 then reads
    /// `.refusedNotHostedHere`.
    @Test func anUnwarnedConfirmAsksAgainWhenAHermesPaneStartedAfterTheAsk() throws {
        let f = try Self.makeCloseFixture()
        defer { Self.teardown(f.workspace) }

        // Step 3: the ask, and the flag the header records for its dialog.
        let asked = f.workspace.closeWorkstream(f.workstream, inWindow: f.window, stoppingActivePanes: false)
        try #require(asked == .needsConfirmation(activePaneNames: ["P1"]), "fixture premise: the dialog names only P1, got \(asked)")
        try #require(!f.workspace.workstreamCloseStopsHermesPane(f.workstream), "fixture premise: the dialog carried no Hermes warning")

        // Step 4: the Hermes pane starts between the ask and the confirm.
        f.h.applyGeometry(size: Self.layoutSize)
        try #require(f.h.state == .running && f.h.hasLiveChild, "fixture premise: H started before the confirm")

        // Step 5: the unwarned confirm refuses and asks again.
        let unwarned = f.workspace.closeWorkstream(f.workstream, inWindow: f.window, stoppingActivePanes: true, hermesDisconnectWarned: false)
        #expect(unwarned == .needsConfirmation(activePaneNames: ["P1", "H"]), "an unwarned confirm stopped a Hermes pane the dialog never mentioned")
        #expect(try Self.signals(f.p1).isEmpty, "the refused confirm signalled P1")
        #expect(try Self.signals(f.h).isEmpty, "the refused confirm signalled the Hermes pane")
        #expect(f.workspace.windows.window(hosting: f.workstream) == f.window, "the refused confirm unhosted the workstream")
        #expect(!f.workspace.windows.isClosed(f.workstream), "the refused confirm marked the workstream closed")

        // Step 6: the re-asked dialog warned, so its confirm closes.
        let warned = f.workspace.closeWorkstream(f.workstream, inWindow: f.window, stoppingActivePanes: true, hermesDisconnectWarned: true)
        #expect(warned == .closed(stoppedPaneCount: 2), "the warned confirm did not close (a re-ask trap)")
        #expect(try Self.signals(f.p1) == [SIGTERM])
        #expect(try Self.signals(f.h) == [SIGTERM])
    }

    /// **Row T6b.** The Hermes pane was running at the ask, so the dialog
    /// warned (the header's flag reads `true`); the confirm with `true`
    /// closes and signals both.
    ///
    /// **Declared green at the B6 stub** (today's behaviour already
    /// matches). Mutation that must turn it red: re-ask whenever a running
    /// Hermes pane is present, ignoring `hermesDisconnectWarned`.
    @Test func aWarnedConfirmClosesAndStopsTheHermesPane() throws {
        let f = try Self.makeCloseFixture()
        defer { Self.teardown(f.workspace) }
        f.h.applyGeometry(size: Self.layoutSize)
        try #require(f.h.state == .running, "fixture premise: H runs at the ask")

        let asked = f.workspace.closeWorkstream(f.workstream, inWindow: f.window, stoppingActivePanes: false)
        try #require(asked == .needsConfirmation(activePaneNames: ["P1", "H"]), "fixture premise: the dialog names both, got \(asked)")
        try #require(f.workspace.workstreamCloseStopsHermesPane(f.workstream), "fixture premise: the dialog carried the Hermes warning")

        let confirmed = f.workspace.closeWorkstream(f.workstream, inWindow: f.window, stoppingActivePanes: true, hermesDisconnectWarned: true)
        #expect(confirmed == .closed(stoppedPaneCount: 2))
        #expect(try Self.signals(f.p1) == [SIGTERM])
        #expect(try Self.signals(f.h) == [SIGTERM])
    }

    /// **Row T6c.** The dialog warned, then the Hermes child exited before
    /// the confirm: the stale warning is accepted (it hides nothing
    /// destructive) and the confirm closes, stopping only `P1`.
    ///
    /// **Declared green at the B6 stub.** Mutation that must turn it red:
    /// count the stale flag as a stop (`stoppedPaneCount` 2), or treat a
    /// warned confirm with no running Hermes pane as a refusal.
    @Test func aStaleHermesWarningIsAcceptedAtConfirm() throws {
        let f = try Self.makeCloseFixture()
        defer { Self.teardown(f.workspace) }
        f.h.applyGeometry(size: Self.layoutSize)
        try #require(f.h.state == .running, "fixture premise: H runs at the ask")
        let asked = f.workspace.closeWorkstream(f.workstream, inWindow: f.window, stoppingActivePanes: false)
        try #require(asked == .needsConfirmation(activePaneNames: ["P1", "H"]), "fixture premise: the dialog names both, got \(asked)")
        try #require(f.workspace.workstreamCloseStopsHermesPane(f.workstream), "fixture premise: the dialog warned")

        let port = try W.port(for: f.h)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(!f.h.hasLiveChild, "fixture premise: the Hermes child exited before the confirm")

        let confirmed = f.workspace.closeWorkstream(f.workstream, inWindow: f.window, stoppingActivePanes: true, hermesDisconnectWarned: true)
        #expect(confirmed == .closed(stoppedPaneCount: 1))
        #expect(try Self.signals(f.p1) == [SIGTERM])
        #expect(try Self.signals(f.h).isEmpty, "an exited Hermes pane was signalled")
    }

    // MARK: - T7: the header passes the recorded flag (source scan)

    /// **Row T7 (SP-H10' (e)).** Source scan of
    /// `WorkstreamHeaderRowView.swift` and `WorkstreamRailView.swift`:
    /// the Close item asks with `onCloseWorkstream(false, false)` exactly
    /// once; the dialog confirms with `onCloseWorkstream(true, <recorded>)`
    /// exactly once, where `<recorded>` is the identifier T4's matcher
    /// finds assigned in the `.needsConfirmation` arm; there are exactly two
    /// calls in all, neither result is discarded (`_ = onCloseWorkstream(`
    /// absent, and no line starts with the bare call); the arm's assignment
    /// is exactly `<recorded> = onWorkstreamCloseStopsHermesPane()` and no
    /// negated form exists; the rail's closure takes two parameters and
    /// passes them as `stoppingActivePanes:` and `hermesDisconnectWarned:`.
    ///
    /// Vacuity guards: the header source is the header's; the arm is found
    /// and stores the names; the rail builds the header.
    ///
    /// Production edit that makes this fail: confirm with
    /// `onCloseWorkstream(true, true)` or with a negated flag; record
    /// `= !onWorkstreamCloseStopsHermesPane()`; keep `_ =` on the confirm;
    /// have the rail pass a literal for `hermesDisconnectWarned:` or drop it.
    ///
    /// **Predicted RED at the B6 stub** (header and rail unchanged): the
    /// `onCloseWorkstream(false, false)` and `onCloseWorkstream(true,
    /// pendingCloseIncludesHermesPane)` counts (0), the `_ =` discard, and
    /// the rail's two-parameter `#require` (one parameter today). The exact
    /// assignment, the negation check and the total count (2) pass.
    ///
    /// **Review round 2, row 18 (b) and (c), added after implementation.**
    /// The close dialog's confirm is exactly
    /// `presentCloseOutcome(onCloseWorkstream(true, <recorded>),
    /// deferPresentation: true)` (once, inside the close dialog's buttons),
    /// and the menu item is exactly
    /// `presentCloseOutcome(onCloseWorkstream(false, false),
    /// deferPresentation: false)` (paired positive: the menu presents at
    /// once); `deferPresentation: true` appears once in the file. In
    /// `presentCloseOutcome`, whitespace-collapsed, the `.needsConfirmation`
    /// arm reads `if deferPresentation { Task { @MainActor in
    /// isConfirmingClose = true } } else { isConfirmingClose = true }`
    /// (SwiftUI resets `isPresented` after a dialog action returns, so a
    /// re-ask set synchronously from the confirm shows nothing); the
    /// inverted `if !deferPresentation` is rejected.
    ///
    /// Mutations that must turn this red (post-implementation rows; red is
    /// observed by mutation, never by commit order): A26 (the confirm passes
    /// `deferPresentation: false`), red on the exact confirm count (0) and
    /// on the `deferPresentation: true` count; A27 (in `presentCloseOutcome`,
    /// replace `Task { @MainActor in isConfirmingClose = true }` with
    /// `isConfirmingClose = true`, removing the deferred re-present), red on
    /// the arm's exact collapsed text; inverting the branch to
    /// `if !deferPresentation`, red on the same text and on the negation
    /// check.
    @Test func theHeaderConfirmsCloseWithTheFlagItRecordedForTheDialog() throws {
        let header = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        let arm = try #require(Self.span(of: header, from: "case .needsConfirmation(let activePaneNames):", to: "case "), "scan premise: the Close outcome handles .needsConfirmation")
        try #require(arm.contains("pendingCloseActivePaneNames = activePaneNames"), "scan premise: the arm is the one that stores the names")
        let recorded = try #require(Self.assignedIdentifier(in: arm, fromExpressionContaining: "orkstreamCloseStopsHermesPane"), "the .needsConfirmation arm does not record the Hermes flag")

        #expect(arm.contains("\(recorded) = onWorkstreamCloseStopsHermesPane()"), "the arm does not record exactly onWorkstreamCloseStopsHermesPane()")
        #expect(!header.contains("= !onWorkstreamCloseStopsHermesPane"), "the header records a negated Hermes flag")

        #expect(NewWorktreeTargetTests.occurrences(of: "onCloseWorkstream(false, false)", in: header) == 1, "the Close item does not ask with (false, false)")
        #expect(NewWorktreeTargetTests.occurrences(of: "onCloseWorkstream(true, \(recorded))", in: header) == 1, "the confirm does not pass the flag recorded for the dialog")
        #expect(NewWorktreeTargetTests.occurrences(of: "onCloseWorkstream(", in: header) == 2, "the header calls onCloseWorkstream other than once to ask and once to confirm")
        #expect(!header.contains("_ = onCloseWorkstream("), "the header discards a close outcome (the re-ask would be lost)")
        let bareCalls = header.components(separatedBy: "\n").filter { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("onCloseWorkstream(")
        }
        #expect(bareCalls.isEmpty, "a close outcome is computed and dropped: \(bareCalls)")

        // Row 18 (b): the confirm re-presents on the next main-actor turn;
        // the menu item presents at once (paired positive).
        let closeButtons = try #require(Self.span(of: header, from: "isPresented: $isConfirmingClose", to: "} message: {"), "scan premise: the close dialog has buttons and a message")
        let confirm = "presentCloseOutcome(onCloseWorkstream(true, \(recorded)), deferPresentation: true)"
        #expect(NewWorktreeTargetTests.occurrences(of: confirm, in: header) == 1, "the close confirm does not hand its outcome to presentCloseOutcome with deferPresentation: true")
        #expect(closeButtons.contains(confirm), "the deferred close confirm is not the close dialog's button action")
        #expect(NewWorktreeTargetTests.occurrences(of: "presentCloseOutcome(onCloseWorkstream(false, false), deferPresentation: false)", in: header) == 1, "paired positive: the Close menu item does not present its outcome immediately")
        #expect(NewWorktreeTargetTests.occurrences(of: "deferPresentation: true)", in: header) == 1, "deferPresentation: true is passed other than once (by the confirm)")

        // Row 18 (c): the deferred branch re-presents inside a main-actor Task.
        let presenter = try #require(Self.span(of: header, from: "private func presentCloseOutcome(_ outcome: WorkstreamCloseOutcome, deferPresentation: Bool) {", to: "case .refusedNotHostedHere:"), "scan premise: presentCloseOutcome is declared and handles .refusedNotHostedHere")
        try #require(presenter.contains("case .needsConfirmation(let activePaneNames):"), "scan premise: presentCloseOutcome handles .needsConfirmation")
        let squeezedPresenter = Self.squeezed(presenter)
        #expect(squeezedPresenter.contains("if deferPresentation { Task { @MainActor in isConfirmingClose = true } } else { isConfirmingClose = true }"), "presentCloseOutcome does not defer the re-ask into a main-actor Task: \(squeezedPresenter)")
        #expect(!squeezedPresenter.contains("if !deferPresentation"), "presentCloseOutcome inverts deferPresentation")

        let rail = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamRailView.swift")
        try #require(rail.contains("WorkstreamHeaderRowView("), "scan premise: the rail builds the header")
        let closure = try #require(Self.closureSource(in: rail, after: "onCloseWorkstream: {"), "scan premise: the rail wires onCloseWorkstream with a closure")
        let parameters = Self.closureParameters(closure)
        try #require(parameters.count == 2, "the rail's close closure does not take (stopping, warned): \(closure)")
        let stopping = try #require(parameters.first)
        let warned = try #require(parameters.last)
        #expect(closure.contains("closeWorkstream(section.id, inWindow: windowID, stoppingActivePanes: \(stopping), hermesDisconnectWarned: \(warned))"), "the rail does not pass the header's flag through to closeWorkstream: \(closure)")
    }

    // MARK: - T1r, T1r-c, T1r-d: the change-count re-confirmation carries the CLI (D9)

    private struct WorktreePaneFixture {
        let workspace: PaneWorkspace
        let git: ScriptedGitWorktreeService
        let window: WindowID
        let paneID: PaneID
    }

    /// Amendment 2 section 6, T1r: one laid-out window hosting one
    /// workstream, and a worktree pane of `cli` created through
    /// `createWorktreePane` (the shape of
    /// `TeardownReAskWindowTests.makeFixture`, one window).
    private static func makeWorktreePaneFixture(cli: CLIKind) async throws -> WorktreePaneFixture {
        let git = ScriptedGitWorktreeService()
        let workspace = try W.makeWorkspace(git: git)
        let workstream = try W.createWorkstream(workspace, "Teardown")
        let window = W.openWindow(workspace, hosting: [workstream])
        try #require(workspace.windows.openWindowIDs.contains(window), "fixture premise: the asking window is open, so the re-ask presents in it")

        let root = URL(fileURLWithPath: W.makeTempDirectory(), isDirectory: true)
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        git.repositoryToplevelResult = .success(repoDir.path)
        let sourceProject = ProjectRecord(folderPath: repoDir.path, displayName: "Repo")
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path
        git.onAdd = {
            try? FileManager.default.createDirectory(atPath: targetPath, withIntermediateDirectories: true)
        }
        let outcome = await workspace.createWorktreePane(
            sourceProject: sourceProject,
            branch: "feature",
            baseRef: "main",
            targetPath: targetPath,
            workstreamID: workstream,
            cli: cli
        )
        git.onAdd = nil
        guard case .opened(let paneID) = outcome else {
            Issue.record("fixture premise: createWorktreePane reached .opened, got \(outcome)")
            throw CancellationError()
        }
        let session = try #require(workspace.sessionForTesting(id: paneID), "fixture premise: the worktree pane has a live session")
        try #require(session.state == .running, "fixture premise: the worktree pane reached .running, so its termination can be simulated; it is \(session.state)")
        try #require(session.cli == cli, "fixture premise: the worktree pane runs \(cli)")
        try #require(workspace.worktrees.record(forPane: paneID) != nil, "fixture premise: the pane owns a worktree")
        return WorktreePaneFixture(workspace: workspace, git: git, window: window, paneID: paneID)
    }

    /// The confirm route up to the decision: the pane-close prompt against
    /// a clean worktree (`uncommittedChangeCount == 0`), resolved, then
    /// `teardownConfirmationDecision`. Returns the request, the prompt is
    /// dismissed (the destructive button's order).
    private static func confirmPaneCloseWithTeardown(_ f: WorktreePaneFixture, cli: CLIKind) async throws -> PaneWorkspace.WorktreeTeardownRequest {
        let workspace = f.workspace
        f.git.statusPorcelainResult = .success("")
        let decision = await workspace.closeDecision(forPaneClosing: f.paneID, inWindow: f.window)
        guard case .confirm(let presented) = decision else {
            Issue.record("fixture premise: closeDecision offered a confirmation, got \(decision)")
            throw CancellationError()
        }
        try #require(presented.closingPaneCLI == cli, "fixture premise: the first prompt records the closing pane's CLI (I4)")
        await workspace.awaitCurrentTeardownProbeForTesting()
        try #require(Self.isResolved(workspace.teardownPrompt?.measurements), "fixture premise: the first prompt resolved; measurements are \(String(describing: workspace.teardownPrompt?.measurements))")
        let resolved = try #require(workspace.teardownPrompt, "fixture premise: the prompt is still up")
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: resolved, now: Date(timeIntervalSince1970: 1_800_000_000)).authorization, "fixture premise: the destructive action is authorized")
        try #require(authorization.uncommittedChangeCount == 0, "fixture premise: the user confirmed against a clean worktree")

        let confirmation = workspace.teardownConfirmationDecision(for: resolved, authorization: authorization)
        workspace.dismissTeardownPrompt()
        guard case .closePaneWithTeardown(let paneID, let request) = confirmation else {
            Issue.record("fixture premise: a pane-close prompt decided .closePaneWithTeardown, got \(confirmation)")
            throw CancellationError()
        }
        try #require(paneID == f.paneID, "fixture premise: the decision closes the fixture pane")
        return request
    }

    /// Closes the pane with `request`, makes the worktree read 3 changes
    /// when the teardown re-reads it after the pane's death, and joins the
    /// teardown with `TeardownReAskWindowTests`' yield-then-join loop (8
    /// iterations, precedent; see that suite's
    /// `confirmTeardownAndLetItRefuse` for why a bare join is wrong here).
    private static func closeAndLetTheTeardownRefuse(_ f: WorktreePaneFixture, request: PaneWorkspace.WorktreeTeardownRequest) async throws {
        let workspace = f.workspace
        let fake = try W.port(for: try #require(workspace.sessionForTesting(id: f.paneID), "fixture premise: the pane is still live"))
        workspace.closePane(id: f.paneID, teardown: request)
        f.git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")
        fake.simulateTermination(generation: fake.currentGeneration, rawWaitStatus: 0)
        for _ in 0..<8 {
            await Task.yield()
            await workspace.awaitTeardownsForTesting()
        }
    }

    /// **Row T1r (Amendment 2 D9, SP-H10' (d)).** Closing a running Hermes
    /// pane that owns a worktree, confirmed against a clean status, with 3
    /// changes by the time the teardown re-reads after the pane's death:
    /// the teardown refuses and re-presents a prompt with `paneID == nil`,
    /// `ChangeCountMismatch(expectedCount: 0, foundCount: 3)` and
    /// `closingPaneCLI == .hermes`, both before and after the re-ask's own
    /// probe resolves, and its message carries the Hermes line immediately
    /// before the branch line.
    ///
    /// Production edit that makes this fail: build the request in
    /// `teardownConfirmationDecision` without `closingPaneCLI:`; have
    /// `startTeardown` drop `request.closingPaneCLI`; have the mismatch
    /// re-present in `performTeardown` omit `closingPaneCLI:`; have
    /// `presentTeardownPrompt` ignore its parameter when `paneID == nil`.
    ///
    /// **Predicted RED at the B6 stub** on both `closingPaneCLI == .hermes`
    /// lines (the stub never sets the request field, so the re-present
    /// reads `nil`) and on the message line (no Hermes line). The
    /// `paneID == nil`, mismatch and `.resolved` lines pass.
    @Test func theChangeCountReconfirmationForAHermesPaneRepeatsTheHermesLine() async throws {
        let f = try await Self.makeWorktreePaneFixture(cli: .hermes)
        defer { Self.teardown(f.workspace) }
        let request = try await Self.confirmPaneCloseWithTeardown(f, cli: .hermes)
        try await Self.closeAndLetTheTeardownRefuse(f, request: request)

        let reAsk = try #require(f.workspace.teardownPrompt, "no change-count re-confirmation was presented")
        #expect(reAsk.paneID == nil, "the re-confirmation names a pane")
        #expect(reAsk.changeCountMismatch == PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch(expectedCount: 0, foundCount: 3))
        #expect(reAsk.closingPaneCLI == .hermes, "the re-confirmation forgot it closes a Hermes pane")

        await f.workspace.awaitCurrentTeardownProbeForTesting()
        let resolved = try #require(f.workspace.teardownPrompt, "the re-confirmation disappeared while its probe ran")
        #expect(Self.isResolved(resolved.measurements), "the re-confirmation's probe did not resolve it; measurements are \(resolved.measurements)")
        #expect(resolved.id == reAsk.id, "a different prompt replaced the re-confirmation")
        #expect(resolved.closingPaneCLI == .hermes, "the resolved re-confirmation forgot it closes a Hermes pane")
        #expect(WorktreeTeardownConfirmation.message(for: resolved).contains(Self.hermesTeardownLine + "\nThe branch itself is left in place; delete it separately from Manage Worktrees if wanted."), "the re-confirmation's message does not repeat the Hermes line before the branch line")
        f.workspace.dismissTeardownPrompt()
    }

    /// **Row T1r-c (control).** The same route with a Codex pane: the
    /// re-confirmation records `.codex` and its message has no Hermes line.
    ///
    /// Production edit that makes this fail: set `closingPaneCLI = .hermes`
    /// for every CLI (the message negative fails); carry only `.hermes`
    /// and drop other CLIs (the `.codex` line fails).
    ///
    /// **Predicted at the B6 stub**: the message negative is GREEN (the
    /// declared green-at-stub half); the `closingPaneCLI == .codex` line is
    /// RED (the stub's re-present reads `nil`), contrary to Amendment 2
    /// section 8's "declared green" for T1r-c as a whole.
    @Test func theChangeCountReconfirmationForACodexPaneHasNoHermesLine() async throws {
        let f = try await Self.makeWorktreePaneFixture(cli: .codex)
        defer { Self.teardown(f.workspace) }
        let request = try await Self.confirmPaneCloseWithTeardown(f, cli: .codex)
        try await Self.closeAndLetTheTeardownRefuse(f, request: request)

        let reAsk = try #require(f.workspace.teardownPrompt, "no change-count re-confirmation was presented")
        try #require(reAsk.changeCountMismatch == PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch(expectedCount: 0, foundCount: 3), "fixture premise: this is the change-count re-confirmation")
        await f.workspace.awaitCurrentTeardownProbeForTesting()
        let resolved = try #require(f.workspace.teardownPrompt, "the re-confirmation disappeared while its probe ran")
        #expect(resolved.closingPaneCLI == .codex, "the re-confirmation does not record the closed Codex pane")
        #expect(!WorktreeTeardownConfirmation.message(for: resolved).contains(Self.hermesTeardownLine), "a Codex pane's re-confirmation carries the Hermes line")
        f.workspace.dismissTeardownPrompt()
    }

    /// **Row T1r-d.** `teardownConfirmationDecision` for a resolved
    /// pane-close prompt carries the prompt's CLI on the request:
    /// `.hermes` for a Hermes pane, `.codex` for the Codex control (so a
    /// hard-coded `.hermes` fails).
    ///
    /// Production edit that makes this fail: build the
    /// `WorktreeTeardownRequest` in `teardownConfirmationDecision` without
    /// `closingPaneCLI: prompt.closingPaneCLI`, or with a literal.
    ///
    /// **Predicted RED at the B6 stub** on both `request.closingPaneCLI`
    /// lines (`nil`).
    @Test func theDestructiveDecisionCarriesTheClosingPanesCLI() async throws {
        let hermes = try await Self.makeWorktreePaneFixture(cli: .hermes)
        defer { Self.teardown(hermes.workspace) }
        let hermesRequest = try await Self.confirmPaneCloseWithTeardown(hermes, cli: .hermes)
        #expect(hermesRequest.closingPaneCLI == .hermes, "the Hermes pane's teardown request does not carry its CLI")

        let codex = try await Self.makeWorktreePaneFixture(cli: .codex)
        defer { Self.teardown(codex.workspace) }
        let codexRequest = try await Self.confirmPaneCloseWithTeardown(codex, cli: .codex)
        #expect(codexRequest.closingPaneCLI == .codex, "control: the Codex pane's teardown request does not carry its CLI")
    }

    // MARK: - T3d: Delete Workstream's message (D10)

    /// **Row T3d.** `deleteConfirmationMessage(paneCount:worktreeCount:
    /// mcpServerCount:includesHermesPane:)` against Amendment 2 section
    /// 5.3's literal table. With `includesHermesPane: false` (and the
    /// parameter omitted) each message is byte-identical to the header's
    /// shipped private message for the same counts (the "unmodified"
    /// worktree sentence); with `true` the worktree sentence drops
    /// "unmodified" and the Hermes sentence (T3's, verbatim) comes last.
    ///
    /// Production edit that makes this fail: drop the Hermes sentence; keep
    /// "unmodified" when warning; add the sentence regardless of the flag
    /// (the `false` rows fail); reorder the sentences.
    ///
    /// **Predicted RED at the B6 stub**: every line (`"STUB"`).
    @Test func theDeleteConfirmationSaysARunningHermesTurnContinues() {
        typealias H = WorkstreamHeaderRowView
        #expect(H.deleteConfirmationMessage(paneCount: 2, worktreeCount: 1, mcpServerCount: 1, includesHermesPane: false)
            == "This closes 2 panes in this workstream. This cannot be undone. 1 worktree will be left behind, unmodified, and remain reachable from Manage Worktrees. 1 MCP server scoped to this workstream will be deleted.")
        #expect(H.deleteConfirmationMessage(paneCount: 2, worktreeCount: 1, mcpServerCount: 1, includesHermesPane: true)
            == "This closes 2 panes in this workstream. This cannot be undone. 1 worktree will be left behind and remain reachable from Manage Worktrees. 1 MCP server scoped to this workstream will be deleted. " + Self.hermesStopSentence)
        #expect(H.deleteConfirmationMessage(paneCount: 1, worktreeCount: 0, mcpServerCount: 0, includesHermesPane: true)
            == "This closes 1 pane in this workstream. This cannot be undone. " + Self.hermesStopSentence)
        #expect(H.deleteConfirmationMessage(paneCount: 1, worktreeCount: 0, mcpServerCount: 0, includesHermesPane: false)
            == "This closes 1 pane in this workstream. This cannot be undone.")
        #expect(H.deleteConfirmationMessage(paneCount: 1, worktreeCount: 0, mcpServerCount: 0)
            == "This closes 1 pane in this workstream. This cannot be undone.", "control: the default changed the message")
        #expect(H.deleteConfirmationMessage(paneCount: 3, worktreeCount: 2, mcpServerCount: 0, includesHermesPane: true)
            == "This closes 3 panes in this workstream. This cannot be undone. 2 worktrees will be left behind and remain reachable from Manage Worktrees. " + Self.hermesStopSentence)
        #expect(H.deleteConfirmationMessage(paneCount: 3, worktreeCount: 2, mcpServerCount: 0, includesHermesPane: false)
            == "This closes 3 panes in this workstream. This cannot be undone. 2 worktrees will be left behind, unmodified, and remain reachable from Manage Worktrees.")
        #expect(H.deleteConfirmationMessage(paneCount: 3, worktreeCount: 2, mcpServerCount: 0)
            == "This closes 3 panes in this workstream. This cannot be undone. 2 worktrees will be left behind, unmodified, and remain reachable from Manage Worktrees.", "control: the default changed the message")
    }

    // MARK: - T3d-g, T3d-o: Delete Workstream's confirm-time Hermes guard (D8)

    /// **Row T3d-g (SP-H10' (a) for delete).** Asked with a running Claude
    /// pane and an idle Hermes pane (no warning), the Hermes pane then
    /// starts: the unwarned delete returns `.needsHermesConfirmation` and
    /// closes, signals and deletes nothing. The warned delete then returns
    /// `.deleted`, the workstream is gone and neither pane is live.
    /// Control in the same body: a second workstream holding only a running
    /// Claude pane deletes with the default argument.
    ///
    /// Production edit that makes this fail: ignore `hermesDisconnectWarned`
    /// in `deleteWorkstream` (today's code; the first call deletes); check
    /// the guard after the first `closePane` (one pane is closed); refuse
    /// regardless of the flag (the warned call never deletes).
    ///
    /// **Predicted RED at the B6 stub**: the first call returns `.deleted`,
    /// and the four "nothing changed" lines after it fail (the workstream
    /// and both panes are gone, both signalled). The control and the warned
    /// call's absence lines pass.
    @Test func anUnwarnedDeleteAsksAgainWhenAHermesPaneStartedAfterTheAsk() throws {
        let f = try Self.makeCloseFixture()
        defer { Self.teardown(f.workspace) }

        // Control: a Claude-only workstream deletes on the default.
        let claudeOnly = try W.createWorkstream(f.workspace, "Claude only")
        f.workspace.windows.host(workstream: claudeOnly, in: f.window)
        let claude = Self.open(f.workspace, "Claude", in: claudeOnly, cli: .claude)
        claude.applyGeometry(size: Self.layoutSize)
        try #require(claude.state == .running, "fixture premise: the control's Claude pane runs")
        #expect(f.workspace.deleteWorkstream(id: claudeOnly) == .deleted, "control: a workstream without a Hermes pane was not deleted")
        #expect(!f.workspace.workstreams.workstreams.contains { $0.id == claudeOnly }, "control: the Claude-only workstream still exists")

        // The dialog did not warn: H was idle when it was built.
        try #require(!f.workspace.workstreamCloseStopsHermesPane(f.workstream), "fixture premise: the delete dialog carried no Hermes warning")
        f.h.applyGeometry(size: Self.layoutSize)
        try #require(f.h.state == .running && f.h.hasLiveChild, "fixture premise: H started before the confirm")

        let unwarned = f.workspace.deleteWorkstream(id: f.workstream, hermesDisconnectWarned: false)
        #expect(unwarned == .needsHermesConfirmation, "an unwarned delete stopped a Hermes pane the dialog never mentioned")
        #expect(f.workspace.workstreams.workstreams.contains { $0.id == f.workstream }, "the refused delete deleted the workstream")
        let liveIDs = f.workspace.panes.map(\.id)
        #expect(liveIDs.contains(f.p1.id) && liveIDs.contains(f.h.id), "the refused delete closed a pane")
        #expect(try Self.signals(f.p1).isEmpty, "the refused delete signalled P1")
        #expect(try Self.signals(f.h).isEmpty, "the refused delete signalled the Hermes pane")

        let warned = f.workspace.deleteWorkstream(id: f.workstream, hermesDisconnectWarned: true)
        #expect(warned == .deleted, "the warned delete did not delete (a re-ask trap)")
        #expect(!f.workspace.workstreams.workstreams.contains { $0.id == f.workstream }, "the warned delete left the workstream")
        let remaining = f.workspace.panes.map(\.id)
        #expect(!remaining.contains(f.p1.id) && !remaining.contains(f.h.id), "the warned delete left a pane live")
    }

    /// **Row T3d-o.** A workstream whose only Hermes pane is `.dormant`
    /// (beside a resumed Claude pane) deletes with the default argument:
    /// the guard uses the same predicate as the close warning, which does
    /// not count a dormant Hermes pane.
    ///
    /// **Declared green at the B6 stub.** Mutation that must turn it red:
    /// count a dormant Hermes pane in the delete guard (any Hermes row, or
    /// `state != .closed`).
    @Test func aDormantHermesPaneDoesNotBlockADelete() throws {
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
        try #require(!workspace.workstreamCloseStopsHermesPane(stored.id), "fixture premise: the shared predicate does not count the dormant Hermes pane")

        #expect(workspace.deleteWorkstream(id: stored.id) == .deleted)
        #expect(!workspace.workstreams.workstreams.contains { $0.id == stored.id }, "the workstream with a dormant Hermes pane was not deleted")
    }

    // MARK: - T3d-w: the header's delete path (source scan)

    /// **Row T3d-w (SP-H10' (e) and (f) for delete).** Source scan of
    /// `WorkstreamHeaderRowView.swift` and `WorkstreamRailView.swift`: the
    /// Delete item records `<flag> = onWorkstreamCloseStopsHermesPane()`
    /// (exact spelling, no negation) before `isConfirmingDelete = true`;
    /// the delete dialog's message is
    /// `Text(Self.deleteConfirmationMessage(paneCount: paneCount,
    /// worktreeCount: worktreeCount, mcpServerCount: mcpServerCount,
    /// includesHermesPane: <flag>))` (or the type-qualified spelling); its
    /// destructive button calls `onDeleteWorkstream(<flag>)`, the only call
    /// in the file, and uses the result (no `_ =`, no bare statement, no
    /// `action: onDeleteWorkstream`); the rail's delete closure takes one
    /// parameter and passes it as `hermesDisconnectWarned:`.
    ///
    /// Vacuity guards: the header source is the header's; the delete
    /// dialog's title literal `"Delete \u{201C}\(workstream.name)\u{201D}?"`
    /// is found; the `case .delete:` arm is found.
    ///
    /// Production edit that makes this fail: keep `Text(deleteConfirmationMessage)`
    /// (the private property); pass a literal or negated flag to the
    /// message or to `onDeleteWorkstream`; record the flag after setting
    /// `isConfirmingDelete`; wire the rail to `deleteWorkstream(id:)`
    /// without the flag.
    ///
    /// **Predicted RED at the B6 stub** (header and rail unchanged): the
    /// `#require` on the recorded flag in the `case .delete:` arm (no
    /// assignment there today).
    ///
    /// **Review round 2, row 18 (a), added after implementation.** The
    /// destructive button, whitespace-collapsed, reads
    /// `if onDeleteWorkstream(<flag>) == .needsHermesConfirmation { <flag> =
    /// true Task { @MainActor in isConfirmingDelete = true } }`: a refused
    /// delete re-asks WITH the Hermes sentence (the flag set to `true`
    /// first, so the re-asked confirm is a warned one and does not loop),
    /// re-presented on the next main-actor turn. `!= .needsHermesConfirmation`
    /// is rejected; `isConfirmingDelete = true` appears exactly twice in the
    /// file (the Delete item and the deferred re-ask).
    ///
    /// Mutations that must turn this red (post-implementation rows; red is
    /// observed by mutation): A25 (drop `pendingDeleteIncludesHermesPane =
    /// true` from the re-ask), red on the collapsed re-ask text; A28
    /// (replace `Task { @MainActor in isConfirmingDelete = true }` with
    /// `isConfirmingDelete = true`), red on the same text; A28b (delete the
    /// `Task { ... }` line entirely), red on the same text and on the
    /// `isConfirmingDelete = true` count (1).
    @Test func theHeaderPassesTheDeleteFlagToTheMessageAndTheWorkspace() throws {
        let header = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        let titleLiteral = "\"Delete \u{201C}\\(workstream.name)\u{201D}?\""
        let titleRange = try #require(header.range(of: titleLiteral), "scan premise: the delete dialog's title literal is found")
        let afterTitle = String(header[titleRange.upperBound...])
        let buttons = try #require(Self.span(of: afterTitle, from: "isPresented: $isConfirmingDelete", to: "} message: {"), "scan premise: the delete dialog has buttons and a message")
        let messageBlock = try #require(Self.span(of: afterTitle, from: "} message: {", to: "}"), "scan premise: the delete dialog has a message block")

        let arm = try #require(Self.span(of: header, from: "case .delete:", to: "isConfirmingDelete = true"), "scan premise: the Delete item presents the dialog")
        let flag = try #require(Self.assignedIdentifier(in: arm, fromExpressionContaining: "orkstreamCloseStopsHermesPane"), "the Delete item does not record the Hermes flag before presenting the dialog")
        #expect(arm.contains("\(flag) = onWorkstreamCloseStopsHermesPane()"), "the Delete item does not record exactly onWorkstreamCloseStopsHermesPane()")
        #expect(!header.contains("= !onWorkstreamCloseStopsHermesPane"), "the header records a negated Hermes flag")

        let call = "deleteConfirmationMessage(paneCount: paneCount, worktreeCount: worktreeCount, mcpServerCount: mcpServerCount, includesHermesPane: \(flag))"
        #expect(messageBlock.contains("Text(Self." + call + ")") || messageBlock.contains("Text(WorkstreamHeaderRowView." + call + ")"), "the delete dialog's Text does not pass the recorded flag to deleteConfirmationMessage: \(messageBlock)")

        #expect(buttons.contains("onDeleteWorkstream(\(flag))"), "the destructive button does not pass the recorded flag")
        #expect(NewWorktreeTargetTests.occurrences(of: "onDeleteWorkstream(", in: header) == 1, "the header calls onDeleteWorkstream other than once")
        #expect(!buttons.contains("action: onDeleteWorkstream"), "the destructive button still calls the closure with no flag")
        #expect(!header.contains("_ = onDeleteWorkstream("), "the header discards the delete outcome (the re-ask would be lost)")
        let bareCalls = header.components(separatedBy: "\n").filter { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("onDeleteWorkstream(")
        }
        #expect(bareCalls.isEmpty, "a delete outcome is computed and dropped: \(bareCalls)")

        // Row 18 (a): the refused delete re-asks with the Hermes flag set,
        // on the next main-actor turn.
        let reAsk = "if onDeleteWorkstream(\(flag)) == .needsHermesConfirmation { \(flag) = true Task { @MainActor in isConfirmingDelete = true } }"
        let squeezedButtons = Self.squeezed(buttons)
        #expect(squeezedButtons.contains(reAsk), "the delete dialog's destructive action does not set the flag and re-present in a main-actor Task: \(squeezedButtons)")
        #expect(!squeezedButtons.contains("!= .needsHermesConfirmation"), "the delete re-ask fires on every outcome but the Hermes refusal")
        #expect(NewWorktreeTargetTests.occurrences(of: "isConfirmingDelete = true", in: header) == 2, "the delete dialog is presented other than from the Delete item and the deferred re-ask")

        let rail = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamRailView.swift")
        try #require(rail.contains("WorkstreamHeaderRowView("), "scan premise: the rail builds the header")
        let closure = try #require(Self.closureSource(in: rail, after: "onDeleteWorkstream: {"), "scan premise: the rail wires onDeleteWorkstream with a closure")
        let parameters = Self.closureParameters(closure)
        let warned = try #require(parameters.count == 1 ? parameters.first : nil, "the rail's delete closure does not take the warned flag: \(closure)")
        #expect(closure.contains("deleteWorkstream(id: section.id, hermesDisconnectWarned: \(warned))"), "the rail does not pass the header's flag through to deleteWorkstream: \(closure)")
    }

    // MARK: - Review round 2, row 19: the rail's Hermes predicate (source scan)

    /// **Review round 2, row 19.** The rail wires the header's
    /// `onWorkstreamCloseStopsHermesPane:` with exactly
    /// `{ workspace.workstreamCloseStopsHermesPane(section.id) }`
    /// (whitespace-collapsed), and no negated
    /// `!workspace.workstreamCloseStopsHermesPane(` exists in the rail. A
    /// negated predicate makes Close record "no Hermes" while a Hermes pane
    /// runs, so every confirm is refused and re-asked forever, and Delete
    /// never warns.
    ///
    /// Vacuity guards: the rail builds the header; the label appears exactly
    /// once and its closure is found.
    ///
    /// Mutation that must turn this red: A29, in `WorkstreamRailView.swift`
    /// replace `{ workspace.workstreamCloseStopsHermesPane(section.id) }`
    /// with `{ !workspace.workstreamCloseStopsHermesPane(section.id) }` (red
    /// on the exact closure and on the negation check); also `{ false }` or
    /// another workstream's id (red on the exact closure).
    ///
    /// **Post-implementation row** (production already correct): green at
    /// `8ffafd0`, red only under A29.
    @Test func theRailAsksTheWorkspaceForTheHermesFlagUnnegated() throws {
        let rail = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamRailView.swift")
        try #require(rail.contains("WorkstreamHeaderRowView("), "scan premise: the rail builds the header")
        try #require(NewWorktreeTargetTests.occurrences(of: "onWorkstreamCloseStopsHermesPane:", in: rail) == 1, "scan premise: the rail passes the Hermes predicate exactly once")
        let closure = try #require(Self.closureSource(in: rail, after: "onWorkstreamCloseStopsHermesPane: {"), "scan premise: the rail wires the Hermes predicate with a closure")

        #expect(Self.squeezed(closure) == "workspace.workstreamCloseStopsHermesPane(section.id)", "the rail's Hermes predicate is not exactly the workspace's answer for this section: \(closure)")
        #expect(!Self.squeezed(rail).contains("!workspace.workstreamCloseStopsHermesPane("), "the rail negates the Hermes predicate")
    }

    /// `squeezed` and the exact-text comparisons rows 18 and 19 rely on,
    /// against synthetic sources: a reformatted but equivalent spelling
    /// matches (positives); a negated predicate, a literal predicate, a
    /// re-ask without the flag assignment and an immediate re-present do
    /// not (negatives).
    ///
    /// Production edit that makes this fail: none; this pins the matcher
    /// (a `squeezed` that drops tokens, or keeps newlines, fails a case).
    ///
    /// **Green by design**: a characterisation row of the scanner.
    @Test func theCollapsedTextMatcherAcceptsReformattingAndRejectsTheMutants() throws {
        let predicate = "workspace.workstreamCloseStopsHermesPane(section.id)"
        let reformatted = try #require(Self.closureSource(in: "x(onWorkstreamCloseStopsHermesPane: {\n    workspace.workstreamCloseStopsHermesPane(section.id)\n})", after: "onWorkstreamCloseStopsHermesPane: {"))
        let negated = try #require(Self.closureSource(in: "x(onWorkstreamCloseStopsHermesPane: { !workspace.workstreamCloseStopsHermesPane(section.id) })", after: "onWorkstreamCloseStopsHermesPane: {"))
        let literal = try #require(Self.closureSource(in: "x(onWorkstreamCloseStopsHermesPane: { false })", after: "onWorkstreamCloseStopsHermesPane: {"))
        #expect(Self.squeezed(reformatted) == predicate)
        #expect(Self.squeezed(negated) != predicate, "a negated predicate matched")
        #expect(Self.squeezed(literal) != predicate, "a literal predicate matched")

        let reAsk = "if onDeleteWorkstream(flag) == .needsHermesConfirmation { flag = true Task { @MainActor in isConfirmingDelete = true } }"
        let good = "if onDeleteWorkstream(flag) == .needsHermesConfirmation {\n    flag = true\n    Task { @MainActor in isConfirmingDelete = true }\n}"
        let noFlag = "if onDeleteWorkstream(flag) == .needsHermesConfirmation {\n    Task { @MainActor in isConfirmingDelete = true }\n}"
        let immediate = "if onDeleteWorkstream(flag) == .needsHermesConfirmation {\n    flag = true\n    isConfirmingDelete = true\n}"
        #expect(Self.squeezed(good).contains(reAsk))
        #expect(!Self.squeezed(noFlag).contains(reAsk), "a re-ask without the flag assignment matched (A25)")
        #expect(!Self.squeezed(immediate).contains(reAsk), "an immediate re-present matched")
    }

    /// The scan helpers added for T7 and T3d-w, against synthetic sources:
    /// `closureSource` returns the body up to the closure's own closing
    /// brace; `closureParameters` reads `a, b in` and returns `[]` for a
    /// closure with no parameter list.
    ///
    /// Production edit that makes this fail: none; this pins the matchers,
    /// so loosening them (reading past the closing brace, or splitting a
    /// parameterless body into names) fails a case.
    ///
    /// **Green before implementation by design** (it tests test code; a
    /// declared characterisation row of the scanner).
    @Test func theClosureMatchersReadOnlyTheClosuresOwnParameters() throws {
        let two = "x(onCloseWorkstream: { stopping, warned in w.closeWorkstream(id, stoppingActivePanes: stopping, hermesDisconnectWarned: warned) }, onDeleteWorkstream: { w.deleteWorkstream(id: id) })"
        let twoBody = try #require(Self.closureSource(in: two, after: "onCloseWorkstream: {"))
        #expect(Self.closureParameters(twoBody) == ["stopping", "warned"])
        #expect(!twoBody.contains("deleteWorkstream"), "the closure source ran past its own closing brace")

        let none = try #require(Self.closureSource(in: two, after: "onDeleteWorkstream: {"))
        #expect(Self.closureParameters(none) == [], "a parameterless closure yielded parameter names")
        #expect(Self.closureSource(in: two, after: "onResumeWorkstream: {") == nil)
    }

    /// The text of the closure that opens right after `marker` (which ends
    /// with its `{`), up to and excluding its matching `}`; `nil` when the
    /// marker is absent or the braces do not balance.
    private static func closureSource(in source: String, after marker: String) -> String? {
        guard let range = source.range(of: marker) else { return nil }
        var depth = 1
        var index = range.upperBound
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[range.upperBound..<index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// The parameter names of a closure body (`a, b in ...` gives
    /// `["a", "b"]`); `[]` when the body has no `in` parameter list.
    private static func closureParameters(_ body: String) -> [String] {
        guard let inRange = body.range(of: " in ") else { return [] }
        let head = body[body.startIndex..<inRange.lowerBound]
        let names = head.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !names.isEmpty, names.allSatisfy({ name in
            !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }) else { return [] }
        return names
    }

    // MARK: - Scan helpers

    /// `source` with every run of whitespace (newlines included) collapsed
    /// to one space and the ends trimmed, so an exact-text check tolerates
    /// reformatting but not a changed token.
    private static func squeezed(_ source: String) -> String {
        source.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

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
