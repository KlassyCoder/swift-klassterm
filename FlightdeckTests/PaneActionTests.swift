import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 2: the pane action model, rows H1-H10, H12, H13,
/// H15 and H17 of the plan's recovery matrix (section 2.2), below the view.
/// H11 is `OpenInFinderWorkspaceOpenScanTests`, H14 is manual (MP-H2), H16
/// and U-2 are `CompactHeaderHostingProbeTests`, and the header text is
/// `PaneHeaderModelTests`.
///
/// **Expected values come from the fixture, never from the code under
/// test.** A folder is the path this file created and passed to
/// `openPane`, premise-checked equal to the pane's canonical
/// `identity.folderPath` before it is relied on. A source session id is
/// the one the source minted (or was handed) before the action ran, read
/// before the action and compared after it. Notice texts are section 5.2's
/// literals.
///
/// **What no test here can see.** Which surfaces render these actions,
/// and that the Panes menu items stay enabled, are view facts:
/// `PaneActionSurfacesScanTests` guards the first as source text and
/// MP-H3 checks both by hand. Whether a real Finder window shows the
/// folder's contents is MP-H4 (U-3).
@MainActor
@Suite("Pane actions (Pane Actions slice 2)")
struct PaneActionTests {
    private typealias F = PerWindowWorkspaceFixture

    // MARK: - Fixtures

    /// Every port the workspace's `portFactory` has handed out, in order.
    /// Its count is the factory's call count, which is how H6 and H17 see
    /// that nothing was spawned, independent of `panes`.
    @MainActor
    final class PortLog {
        private(set) var ports: [FakeChildProcessPort] = []
        func make() -> FakeChildProcessPort {
            let port = FakeChildProcessPort()
            ports.append(port)
            return port
        }
    }

    /// The injected `folderRevealer`: records every path it is asked to
    /// reveal and answers `result`.
    @MainActor
    final class RevealLog {
        var result = true
        private(set) var paths: [String] = []
        func reveal(_ path: String) -> Bool {
            paths.append(path)
            return result
        }
    }

    /// `PerWindowWorkspaceFixture.makeWorkspace`'s recipe (in-memory
    /// stores, scripted locator, fixed "not a repository" branch probe,
    /// scratch DerivedData root, fake ports), plus the two seams this
    /// slice needs: a counting port factory and an optional revealer. A
    /// non-nil `git` adds the worktree seams `PaneWorkspaceWorktreeWiringTests`
    /// uses (the scripted service and a fixed git path).
    private func makeWorkspace(
        ports: PortLog,
        revealer: RevealLog? = nil,
        workstreamStore: FakeWorkstreamStore? = nil,
        git: ScriptedGitWorktreeService? = nil
    ) throws -> PaneWorkspace {
        var folderRevealer: (@MainActor (String) -> Bool)?
        if let revealer {
            folderRevealer = { path in revealer.reveal(path) }
        }
        return try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
            worktreeStore: InMemoryWorktreeStore(),
            portFactory: { ports.make() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: git,
            gitPathResolver: { "/usr/bin/env" },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            folderRevealer: folderRevealer
        )
    }

    /// A running pane on a fresh folder this test owns, with the premise
    /// that the pane's canonical folder is exactly the path passed in, so
    /// that path can serve as an independent expected value.
    private func openRunningPane(
        _ workspace: PaneWorkspace,
        _ name: String,
        in workstream: WorkstreamID,
        projectID: UUID? = nil,
        cli: CLIKind = .claude,
        select: Bool = false
    ) throws -> (session: PaneSession, folder: String) {
        let folder = F.makeTempDirectory()
        let session = workspace.openPane(projectID: projectID, folderPath: folder, displayName: name, workstreamID: workstream, cli: cli, select: select)
        try #require(session.state == .running, "fixture premise: \(name) did not reach .running against its fake port")
        try #require(session.identity.folderPath == folder, "fixture premise: the pane's canonical folder \(session.identity.folderPath) is not the path the test created, \(folder)")
        return (session, folder)
    }

    /// The argument following `flag`, or `nil` when `flag` is absent or
    /// last. Never indexes past the end.
    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag) else { return nil }
        let next = arguments.index(after: index)
        guard arguments.indices.contains(next) else { return nil }
        return arguments[next]
    }

    private static func mentions(_ id: UUID, in arguments: [String]) -> Bool {
        let needle = id.uuidString.lowercased()
        return arguments.contains { $0.lowercased().contains(needle) }
    }

    /// Every persisted pane row, workstream by workstream, as ids.
    private static func rowIDs(_ workspace: PaneWorkspace) -> [PaneID] {
        workspace.workstreams.workstreams.flatMap { workstream in
            (workspace.workstreams.panesByWorkstream[workstream.id] ?? []).map(\.id)
        }
    }

    // MARK: - The action list and its literals

    /// Section 4.2's context-menu order, with slice 3's Open in Terminal
    /// inserted after Open in Finder (section 5.2): Duplicate, Open in
    /// Finder, Open in Terminal, Restart, Close, every one enabled for a
    /// running pane on an existing folder.
    ///
    /// Production edit that makes it fail: reorder the list, drop an
    /// action, or disable one for a running pane. **RED at the slice 3
    /// stub (predicted)**: `openTerminalHere` is declared last, so the
    /// list ends `.close, .openTerminalHere`.
    @Test func aRunningPaneOffersEveryActionInMenuOrderAllEnabled() throws {
        let workspace = try makeWorkspace(ports: PortLog())
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])
        let (pane, _) = try openRunningPane(workspace, "P", in: workstream)

        let items = workspace.paneActions(for: pane.id)

        #expect(items.map(\.action) == [.duplicate, .openInFinder, .openTerminalHere, .restart, .close])
        #expect(items.allSatisfy { $0.isEnabled && $0.disabledReason == nil }, "a running pane on an existing folder had a disabled action: \(items)")
    }

    /// Section 5.2's literals, which the header's `.help`/accessibility
    /// labels and the context menu both render.
    ///
    /// Slice 3 adds Open in Terminal, `"Open in Terminal"` with the
    /// `"terminal"` symbol (section 5.2).
    ///
    /// Production edit that makes it fail: change any title or symbol
    /// name. **RED at the slice 3 stub (predicted)**: `.openTerminalHere`'s
    /// title and symbol are both `""`.
    @Test func everyPaneActionCarriesItsDecidedTitleAndSymbol() {
        let expected: [PaneAction: (title: String, symbol: String)] = [
            .duplicate: ("Duplicate", "plus.square.on.square"),
            .openInFinder: ("Open in Finder", "folder"),
            .openTerminalHere: ("Open in Terminal", "terminal"),
            .restart: ("Restart", "arrow.clockwise"),
            .close: ("Close", "xmark"),
        ]
        #expect(Set(PaneAction.allCases) == Set(expected.keys), "slices 2 and 3 declare exactly these five actions")
        for action in PaneAction.allCases {
            #expect(action.title == expected[action]?.title, "\(action) title")
            #expect(action.systemImage == expected[action]?.symbol, "\(action) systemImage")
        }
    }

    // MARK: - H1: Duplicate a Claude pane

    /// **Row H1; property SP-H1.** Duplicating a running Claude pane opens
    /// a new pane in the same workstream, appended at its end (section
    /// 11.2), selected and so presented in the same window, with the
    /// source's project, folder, workstream and CLI. It spawns fresh: its
    /// argv carries `--session-id` with its OWN newly minted id, never the
    /// source's, and never `--resume`. The source is untouched.
    ///
    /// Production edit that makes it fail: pass
    /// `claudeSessionID: source.claudeSessionID` into the duplicate (argv
    /// becomes a resume of the source's id, and the mint assertions move);
    /// or `select: false` (the presented-pane assertion moves); or insert
    /// the duplicate directly below the source (the row order moves).
    /// **RED at the stub**: the outcome is `.revealFailed("STUB")`.
    @Test func duplicateMintsItsOwnSessionIDAndNeverTheSources() throws {
        let ports = PortLog()
        let workspace = try makeWorkspace(ports: ports)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let projectID = UUID()
        let (source, folder) = try openRunningPane(workspace, "swift-flightdeck", in: workstream, projectID: projectID, select: true)
        let sourceSessionID = try #require(source.claudeSessionID, "premise: the source minted a session id at spawn")
        let (other, _) = try openRunningPane(workspace, "Other", in: workstream)
        let portsBefore = ports.ports.count
        let sourcePort = try F.port(for: source)
        try #require(sourcePort.startedRequests.count == 1, "premise: the source spawned exactly once")

        let outcome = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window)

        guard case .duplicated(let duplicateID) = outcome else {
            Issue.record("expected .duplicated, got \(outcome)")
            return
        }
        #expect(duplicateID != source.id)
        let duplicate = try #require(workspace.panes.first(where: { $0.id == duplicateID }), "the duplicate is not a live pane")
        #expect(ports.ports.count == portsBefore + 1, "the duplicate must get exactly one new port")
        #expect(duplicate.state == .running)
        #expect(duplicate.cli == .claude)
        #expect(duplicate.projectID == projectID)
        #expect(duplicate.workstreamID == workstream)
        #expect(duplicate.identity.folderPath == folder)

        let request = try #require(try F.port(for: duplicate).startedRequests.first, "the duplicate never spawned")
        let duplicateSessionID = try #require(duplicate.claudeSessionID, "the duplicate minted no session id")
        #expect(duplicateSessionID != sourceSessionID)
        #expect(Self.value(after: "--session-id", in: request.arguments)?.lowercased() == duplicateSessionID.uuidString.lowercased())
        #expect(!request.arguments.contains("--resume"), "a duplicate is a fresh conversation: \(request.arguments)")
        #expect(!Self.mentions(sourceSessionID, in: request.arguments), "the duplicate's argv names the source's session id: \(request.arguments)")

        let rows = workspace.workstreams.panesByWorkstream[workstream] ?? []
        #expect(rows.map(\.id) == [source.id, other.id, duplicateID], "the duplicate is appended at the end of the source's workstream")
        let row = try #require(rows.first(where: { $0.id == duplicateID }))
        #expect(row.claudeSessionId == duplicateSessionID)
        #expect(row.cli == .claude)
        #expect(row.projectId == projectID)
        #expect(row.folderPath == folder)

        #expect(workspace.presentedPane(inWindow: window)?.id == duplicateID, "the duplicate is selected, so the same window shows it")
        #expect(source.claudeSessionID == sourceSessionID)
        #expect(sourcePort.startedRequests.count == 1, "duplicating must not respawn the source")
    }

    // MARK: - H2: Duplicate a Codex pane

    /// **Row H2; property SP-H2.** A Codex source gives a Codex duplicate,
    /// in the live session and the persisted row. The source has an id
    /// (learned from a hook, the only way a Codex pane gets one); the
    /// duplicate has none until its own `SessionStart`, and its argv never
    /// names the source's. Goes through `duplicatePane(id:)` directly, so
    /// both entry points are covered.
    ///
    /// Production edit that makes it fail: drop `cli:` from the duplicate's
    /// `openPane` call (it defaults to `.claude`); or carry the source's
    /// id. **RED at the stub**: `duplicatePane(id:)` returns `nil`.
    @Test func duplicateOfACodexPaneIsACodexPane() throws {
        let workspace = try makeWorkspace(ports: PortLog())
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])
        let (source, folder) = try openRunningPane(workspace, "Codex", in: workstream, cli: .codex)
        try #require(source.claudeSessionID == nil, "premise: a fresh Codex pane has no id until SessionStart")
        let discovered = UUID()
        try #require(source.noteDiscoveredSessionID(discovered), "premise: the source persisted a discovered id")
        try #require(source.claudeSessionID == discovered)

        let duplicate = try #require(workspace.duplicatePane(id: source.id), "duplicatePane returned nil for a live Codex pane")

        #expect(duplicate.id != source.id)
        #expect(duplicate.cli == .codex)
        #expect(duplicate.claudeSessionID == nil)
        #expect(duplicate.identity.folderPath == folder)
        let row = try #require(workspace.workstreams.panesByWorkstream[workstream]?.first(where: { $0.id == duplicate.id }), "the duplicate has no persisted row")
        #expect(row.cli == .codex)
        #expect(row.claudeSessionId == nil)
        let request = try #require(try F.port(for: duplicate).startedRequests.first, "the duplicate never spawned")
        #expect(!Self.mentions(discovered, in: request.arguments), "the Codex duplicate's argv names the source's id: \(request.arguments)")
        #expect(!request.arguments.contains("--session-id"), "Codex has no --session-id: \(request.arguments)")
    }

    // MARK: - H4: Duplicate a pane with no project

    /// **Row H4.** A pane with `projectID: nil` duplicates to
    /// `projectID: nil`; the paired positive, in the same body, shows a
    /// non-nil project is carried rather than dropped.
    ///
    /// Production edit that makes it fail: duplicate with `projectID: nil`
    /// always (the positive arm moves), or look the project up by folder
    /// and fill one in (the nil arm moves). **RED at the stub**:
    /// `duplicatePane(id:)` returns `nil`.
    @Test func duplicateOfAPaneWithNoProjectKeepsNilProject() throws {
        let workspace = try makeWorkspace(ports: PortLog())
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])

        let (withProject, _) = try openRunningPane(workspace, "WithProject", in: workstream, projectID: UUID())
        let projectID = try #require(withProject.projectID, "premise: the positive source has a project")
        let positive = try #require(workspace.duplicatePane(id: withProject.id), "duplicatePane returned nil for a live pane")
        #expect(positive.projectID == projectID)
        #expect(workspace.workstreams.panesByWorkstream[workstream]?.first(where: { $0.id == positive.id })?.projectId == projectID)

        let (noProject, _) = try openRunningPane(workspace, "NoProject", in: workstream, projectID: nil)
        try #require(noProject.projectID == nil, "premise: the negative source has no project")
        let duplicate = try #require(workspace.duplicatePane(id: noProject.id), "duplicatePane returned nil for a live pane")
        #expect(duplicate.projectID == nil)
        let row = try #require(workspace.workstreams.panesByWorkstream[workstream]?.first(where: { $0.id == duplicate.id }), "the duplicate has no persisted row")
        #expect(row.projectId == nil)
    }

    // MARK: - H5: Duplicate when the row cannot be saved

    /// **Row H5.** When the duplicate's row cannot be written, `openPane`'s
    /// F2 guard tears the new pane down: no live pane is left without a
    /// rail row, no child was ever started for it, and the failure banner
    /// is set. The positive control in the same body shows the identical
    /// call opens a pane when the write succeeds.
    ///
    /// **The fixture uses `FakeWorkstreamStore.insertPaneError`, not a
    /// read-only database.** `PaneWorkspace.init` builds
    /// `WorkstreamRegistry(isReadOnly: false)` on the in-memory branch and
    /// has no seam for a read-only registry; both refusals reach the same
    /// F2 guard through `insertPane` leaving no row. Which outcome value
    /// `performPaneAction` reports for this case is not specified by the
    /// plan, so it is not pinned.
    ///
    /// Production edit that makes it fail: duplicate by constructing and
    /// appending a `PaneSession` directly rather than through `openPane`
    /// (bypassing the F2 guard). **RED at the stub**: the positive control
    /// gets `.revealFailed("STUB")`.
    @Test func duplicateUnderReadOnlyLeavesNoLivePane() throws {
        let ports = PortLog()
        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(ports: ports, workstreamStore: store)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let (source, _) = try openRunningPane(workspace, "Source", in: workstream)

        guard case .duplicated = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window) else {
            Issue.record("positive control: duplicate did not open a pane while the store accepts writes")
            return
        }
        try #require(workspace.lastPaneOpenFailure == nil, "premise: no failure banner before the failing write")
        let panesBefore = workspace.panes.map(\.id)
        let rowsBefore = Self.rowIDs(workspace)
        let portsBefore = ports.ports.count
        struct InsertFailure: Error {}
        store.insertPaneError = InsertFailure()

        _ = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window)

        #expect(workspace.panes.map(\.id) == panesBefore, "a duplicate with no row is still a live pane")
        #expect(Self.rowIDs(workspace) == rowsBefore)
        #expect(workspace.lastPaneOpenFailure != nil, "the failed duplicate set no banner")
        #expect(ports.ports.dropFirst(portsBefore).allSatisfy { $0.startedRequests.isEmpty }, "a child was started for a pane that was never saved")
        #expect(workspace.selectedPaneID.map { panesBefore.contains($0) } ?? true, "selection names a pane that does not exist")
        #expect(source.state == .running)
    }

    // MARK: - Review finding 1: a failed duplicate reports itself

    /// **Review finding 1 (row H5's outcome).** When the duplicate's new
    /// pane cannot be opened (its row write fails, so `openPane`'s F2
    /// guard tears it down and sets `lastPaneOpenFailure`), the action
    /// returns `.duplicateFailed(<reason>)` and posts
    /// `"Duplicate failed. <reason>"` in the window it was performed in,
    /// where the reason is `lastPaneOpenFailure` verbatim (coordinator
    /// decision; the fallback reason is `"The pane could not be opened."`),
    /// never doubled punctuation such as `".."`. It never
    /// reports the failure as a Finder reveal. The permit, in the same
    /// body: with the store accepting writes the same call duplicates
    /// and posts no notice.
    ///
    /// The fallback reason `"The pane could not be opened."` (no
    /// `lastPaneOpenFailure`) has no test: at f8df46a `duplicatePane`
    /// returns nil only when the source is gone, which `performPaneAction`
    /// refuses first as `.refusedPaneGone`, or when `openPane`'s F2 guard
    /// fired, which always sets `lastPaneOpenFailure`.
    ///
    /// Production edit that makes it fail: return `.revealFailed(...)`
    /// for a failed duplicate, post no notice, or wrap the reason as
    /// `"Could not duplicate the pane: <reason>."` (e0227c6's text).
    /// **RED at e0227c6 (predicted)**: the notice is
    /// `"Could not duplicate the pane: <reason>."`, not
    /// `"Duplicate failed. <reason>"`; the outcome assertion passes.
    @Test func aFailedDuplicateReportsItselfAndPostsANotice() throws {
        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(ports: PortLog(), workstreamStore: store)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let (source, _) = try openRunningPane(workspace, "Source", in: workstream)

        guard case .duplicated = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window) else {
            Issue.record("permit: duplicate did not open a pane while the store accepts writes")
            return
        }
        #expect(workspace.presentation(inWindow: window).paneActionNotice == nil, "permit: a successful duplicate posts no notice")
        try #require(workspace.lastPaneOpenFailure == nil, "premise: no open failure before the failing write")

        struct InsertFailure: Error {}
        store.insertPaneError = InsertFailure()
        let outcome = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window)

        let reason = try #require(workspace.lastPaneOpenFailure, "premise: the failed open set lastPaneOpenFailure")
        #expect(outcome == .duplicateFailed(reason))
        let notice = workspace.presentation(inWindow: window).paneActionNotice
        #expect(notice == "Duplicate failed. \(reason)")
        #expect(notice?.contains("..") == false, "the notice doubles its punctuation: \(String(describing: notice))")
    }

    // MARK: - Review finding 2: duplicating a pane whose folder is gone

    /// **Review finding 2 (coordinator decision, mirroring Open in
    /// Finder).** A duplicate of a pane whose folder no longer exists is
    /// refused before anything is created: `.refusedFolderMissing(<folder>)`,
    /// the notice `"Cannot duplicate: the folder no longer exists at
    /// <folder>."` in the performing window, no new live pane, no pane
    /// row, and the port factory never runs. The permit, in the same body:
    /// before the folder is deleted, the same call duplicates.
    ///
    /// Production edit that makes it fail: duplicate without checking the
    /// folder (the new pane opens, fails its pre-flight, and its row
    /// persists). **RED at f8df46a (predicted)**: the outcome is
    /// `.duplicated(<new id>)`, since `openPane` persists the row and the
    /// pane lands `.preflightFailed` rather than being refused.
    @Test func duplicateOfAPaneWhoseFolderIsGoneIsRefused() throws {
        let ports = PortLog()
        let workspace = try makeWorkspace(ports: ports)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let (source, folder) = try openRunningPane(workspace, "Source", in: workstream)

        guard case .duplicated = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window) else {
            Issue.record("permit: duplicate of a pane on an existing folder did not duplicate")
            return
        }

        try FileManager.default.removeItem(atPath: folder)
        try #require(!FileManager.default.fileExists(atPath: folder), "premise: the folder is gone")
        let panesBefore = workspace.panes.map(\.id)
        let rowsBefore = Self.rowIDs(workspace)
        let portsBefore = ports.ports.count

        let outcome = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window)

        #expect(outcome == .refusedFolderMissing(folder))
        #expect(workspace.presentation(inWindow: window).paneActionNotice == "Cannot duplicate: the folder no longer exists at \(folder).")
        #expect(workspace.panes.map(\.id) == panesBefore, "a pane was opened on a missing folder")
        #expect(Self.rowIDs(workspace) == rowsBefore, "a pane row was written for a missing folder")
        #expect(ports.ports.count == portsBefore, "the port factory ran for a refused duplicate")
    }

    // MARK: - Review finding 3: a later success clears the window's stale notice

    /// **Review finding 3 (coordinator decision).** A failure's notice is
    /// cleared by the next SUCCESSFUL action in the same window: here
    /// Open in Finder, then Restart, then Duplicate, each after a fresh
    /// failure has re-posted the notice. A success in one window never
    /// touches another window's notice: window B's notice, posted by its
    /// own failure, survives all three of window A's successes.
    ///
    /// Production edit that makes it fail: clear notices only through
    /// `dismissPaneActionNotice` (A's stale notice survives), or clear
    /// every window's notice on any success (B's is lost). **RED at
    /// f8df46a (predicted)**: after the successful Open in Finder, A's
    /// notice is still `"Finder could not open <P's folder>."`.
    @Test func aLaterSuccessClearsTheWindowsStaleNotice() throws {
        let revealer = RevealLog()
        let workspace = try makeWorkspace(ports: PortLog(), revealer: revealer)
        let workstreamA = try F.createWorkstream(workspace, "A")
        let workstreamB = try F.createWorkstream(workspace, "B")
        let windowA = F.openWindow(workspace, hosting: [workstreamA])
        let windowB = F.openWindow(workspace, hosting: [workstreamB])
        let (paneA, folderA) = try openRunningPane(workspace, "PA", in: workstreamA)
        let (paneB, folderB) = try openRunningPane(workspace, "PB", in: workstreamB)
        let staleA = "Finder could not open \(folderA)."
        let staleB = "Finder could not open \(folderB)."

        revealer.result = false
        try #require(workspace.performPaneAction(.openInFinder, paneID: paneB.id, inWindow: windowB) == .revealFailed(folderB), "premise: B's failure")
        try #require(workspace.presentation(inWindow: windowB).paneActionNotice == staleB, "premise: B's notice is posted")

        // Open in Finder succeeds.
        try #require(workspace.performPaneAction(.openInFinder, paneID: paneA.id, inWindow: windowA) == .revealFailed(folderA), "premise: A's failure")
        try #require(workspace.presentation(inWindow: windowA).paneActionNotice == staleA, "premise: A's notice is posted")
        revealer.result = true
        #expect(workspace.performPaneAction(.openInFinder, paneID: paneA.id, inWindow: windowA) == .revealedInFinder)
        #expect(workspace.presentation(inWindow: windowA).paneActionNotice == nil, "a successful Open in Finder left A's stale notice")
        #expect(workspace.presentation(inWindow: windowB).paneActionNotice == staleB, "A's success cleared B's notice")

        // Restart succeeds.
        revealer.result = false
        try #require(workspace.performPaneAction(.openInFinder, paneID: paneA.id, inWindow: windowA) == .revealFailed(folderA), "premise: A's second failure")
        try #require(workspace.presentation(inWindow: windowA).paneActionNotice == staleA, "premise: A's notice is re-posted")
        #expect(workspace.performPaneAction(.restart, paneID: paneA.id, inWindow: windowA) == .restarted)
        #expect(workspace.presentation(inWindow: windowA).paneActionNotice == nil, "a successful Restart left A's stale notice")
        #expect(workspace.presentation(inWindow: windowB).paneActionNotice == staleB, "A's restart cleared B's notice")

        // Duplicate succeeds.
        try #require(workspace.performPaneAction(.openInFinder, paneID: paneA.id, inWindow: windowA) == .revealFailed(folderA), "premise: A's third failure")
        try #require(workspace.presentation(inWindow: windowA).paneActionNotice == staleA, "premise: A's notice is re-posted")
        guard case .duplicated = workspace.performPaneAction(.duplicate, paneID: paneA.id, inWindow: windowA) else {
            Issue.record("the duplicate did not succeed")
            return
        }
        #expect(workspace.presentation(inWindow: windowA).paneActionNotice == nil, "a successful Duplicate left A's stale notice")
        #expect(workspace.presentation(inWindow: windowB).paneActionNotice == staleB, "A's duplicate cleared B's notice")
    }

    // MARK: - H6: an action on a pane that closed after the menu was built

    /// **Row H6, fixture 6.1; property SP-H3.** P is captured, then closed,
    /// so it sits in `closingPanes` and no longer in `panes`. Every action
    /// on P's id is refused `.refusedPaneGone`: nothing opens, nothing is
    /// spawned (the port factory's count is unchanged), no row is written,
    /// P receives no further signal (its record stays exactly
    /// `[SIGTERM]`, and it stays `.terminating(.close)` rather than being
    /// flipped to a restart that would respawn an owner-less child), no
    /// close request is recorded and no reveal happens. The refusal posts
    /// section 5.2's "That pane has closed." in the window it was
    /// performed in. Positive control: the same duplicate before the close
    /// returns `.duplicated`.
    ///
    /// Production edit that makes it fail: resolve the target from
    /// `closingPanes`, or from a session captured when the menu was built,
    /// rather than from live `panes` at call time. **RED at the stub**:
    /// the positive control gets `.revealFailed("STUB")`.
    @Test func aPaneActionOnAClosedPaneIsRefusedAndOpensNothing() throws {
        let ports = PortLog()
        let revealer = RevealLog()
        let workspace = try makeWorkspace(ports: ports, revealer: revealer)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let (pane, _) = try openRunningPane(workspace, "P", in: workstream)
        let paneID = pane.id
        let port = try F.port(for: pane)

        guard case .duplicated = workspace.performPaneAction(.duplicate, paneID: paneID, inWindow: window) else {
            Issue.record("positive control: duplicate on a live pane did not return .duplicated")
            return
        }

        workspace.closePane(id: paneID)
        try #require(!workspace.panes.contains(where: { $0.id == paneID }), "premise: P left panes")
        try #require(workspace.closingPaneIDsForTesting.contains(paneID), "premise: P is held in closingPanes")
        try #require(port.signals.map { $0.signal } == [SIGTERM], "premise: the close sent exactly SIGTERM")
        let panesBefore = workspace.panes.map(\.id)
        let rowsBefore = Self.rowIDs(workspace)
        let portsBefore = ports.ports.count

        #expect(workspace.performPaneAction(.duplicate, paneID: paneID, inWindow: window) == .refusedPaneGone)
        #expect(workspace.panes.map(\.id) == panesBefore)
        #expect(Self.rowIDs(workspace) == rowsBefore)
        #expect(ports.ports.count == portsBefore, "the port factory ran for a closed pane")
        #expect(workspace.presentation(inWindow: window).paneActionNotice == "That pane has closed.")

        #expect(workspace.performPaneAction(.restart, paneID: paneID, inWindow: window) == .refusedPaneGone)
        #expect(port.signals.map { $0.signal } == [SIGTERM], "a restart reached a closing pane")
        #expect(pane.state == .terminating(intent: .close))

        #expect(workspace.performPaneAction(.close, paneID: paneID, inWindow: window) == .refusedPaneGone)
        #expect(workspace.pendingWorktreeCloseRequest == nil)

        #expect(workspace.performPaneAction(.openInFinder, paneID: paneID, inWindow: window) == .refusedPaneGone)
        #expect(revealer.paths.isEmpty)
    }

    // MARK: - H7: Duplicate a dormant pane

    /// **Row H7.** A pane restored `.dormant` (through production's own
    /// adoption, never hand-set) duplicates to a pane that spawns fresh
    /// at the hosting window's laid-out geometry (non-zero pixel fields,
    /// which SwiftTerm's unlaid-out default never has), with its own
    /// minted id and never `--resume` of the stored one. The source stays
    /// `.dormant` and never spawns.
    ///
    /// Production edit that makes it fail: implement Duplicate by
    /// resuming the source, or by carrying its stored id (argv becomes
    /// `--resume <stored>`); or open the duplicate `select: false` with no
    /// geometry seed (it stays `.idle`). **RED at the stub**: the outcome
    /// is `.revealFailed("STUB")`.
    @Test func duplicateOfADormantPaneStartsFreshAndLeavesTheSourceDormant() throws {
        let store = FakeWorkstreamStore()
        let restored = try store.createWorkstream(name: "Restored")
        let storedSessionID = UUID()
        try store.insertPane(PaneRecord(workstreamId: restored.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "Dormant", claudeSessionId: storedSessionID, ordinal: 0))
        let workspace = try makeWorkspace(ports: PortLog(), workstreamStore: store)
        let window = F.adoptWindow(workspace)
        let source = try #require(workspace.panes.first(where: { $0.displayName == "Dormant" }), "premise: adoption restored the persisted pane")
        try #require(source.state == .dormant, "premise: a restored pane is dormant")
        try #require(workspace.windows.window(hosting: restored.id) == window, "premise: the adopted window hosts the restored workstream")
        let sourcePort = try F.port(for: source)
        try #require(sourcePort.startedRequests.isEmpty, "premise: the dormant source never spawned")

        let outcome = workspace.performPaneAction(.duplicate, paneID: source.id, inWindow: window)

        guard case .duplicated(let duplicateID) = outcome else {
            Issue.record("expected .duplicated, got \(outcome)")
            return
        }
        let duplicate = try #require(workspace.panes.first(where: { $0.id == duplicateID }))
        #expect(duplicate.state == .running)
        let requests = try F.port(for: duplicate).startedRequests
        #expect(requests.count == 1)
        let request = try #require(requests.first, "the duplicate never spawned")
        #expect(request.initialWindowSize.ws_col > 0 && request.initialWindowSize.ws_row > 0)
        #expect(request.initialWindowSize.ws_xpixel > 0, "the duplicate spawned at SwiftTerm's unlaid-out default, not the window's geometry")
        let duplicateSessionID = try #require(duplicate.claudeSessionID, "the duplicate minted no session id")
        #expect(duplicateSessionID != storedSessionID)
        #expect(Self.value(after: "--session-id", in: request.arguments)?.lowercased() == duplicateSessionID.uuidString.lowercased())
        #expect(!request.arguments.contains("--resume"))
        #expect(!Self.mentions(storedSessionID, in: request.arguments))

        #expect(source.state == .dormant)
        #expect(sourcePort.startedRequests.isEmpty, "duplicating resumed the dormant source")
        #expect(source.claudeSessionID == storedSessionID)
    }

    // MARK: - H8, H9, H10: Open in Finder

    /// **Row H8.** An existing folder is handed to the revealer exactly
    /// once, as the pane's folder itself (section 11 answer 3: the folder,
    /// not its parent), with no notice and nothing opened.
    ///
    /// Production edit that makes it fail: reveal the parent directory;
    /// or call `NSWorkspace` directly instead of the seam (the revealer
    /// records nothing). **RED at the stub**: the outcome is
    /// `.revealFailed("STUB")` and the revealer is never called.
    @Test func openInFinderCallsTheRevealerWithTheFolder() throws {
        let ports = PortLog()
        let revealer = RevealLog()
        let workspace = try makeWorkspace(ports: ports, revealer: revealer)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let (pane, folder) = try openRunningPane(workspace, "P", in: workstream)
        let panesBefore = workspace.panes.map(\.id)
        let portsBefore = ports.ports.count

        let outcome = workspace.performPaneAction(.openInFinder, paneID: pane.id, inWindow: window)

        #expect(outcome == .revealedInFinder)
        #expect(revealer.paths == [folder])
        #expect(workspace.presentation(inWindow: window).paneActionNotice == nil)
        #expect(workspace.panes.map(\.id) == panesBefore)
        #expect(ports.ports.count == portsBefore)
    }

    /// **Row H9.** After the folder is deleted, Open in Finder never calls
    /// the revealer, reports `.refusedFolderMissing(<folder>)`, and posts
    /// section 5.2's notice in the window it was performed in and no
    /// other. The notice is dismissible. Paired positive in the same body:
    /// before the deletion the same call reaches the revealer.
    ///
    /// Production edit that makes it fail: skip the existence check (the
    /// revealer is called for a missing folder); post the notice through
    /// a global rather than the performing window's presentation (the
    /// other window's assertion moves); or leave `dismissPaneActionNotice`
    /// empty. **RED at the stub**: the positive control gets
    /// `.revealFailed("STUB")`.
    @Test func openInFinderOnAMissingFolderCallsNoRevealerAndPostsANotice() throws {
        let revealer = RevealLog()
        let workspace = try makeWorkspace(ports: PortLog(), revealer: revealer)
        let workstream = try F.createWorkstream(workspace, "W")
        let otherWorkstream = try F.createWorkstream(workspace, "Other")
        let window = F.openWindow(workspace, hosting: [workstream])
        let otherWindow = F.openWindow(workspace, hosting: [otherWorkstream])
        let (pane, folder) = try openRunningPane(workspace, "P", in: workstream)

        #expect(workspace.performPaneAction(.openInFinder, paneID: pane.id, inWindow: window) == .revealedInFinder, "positive control")
        try #require(revealer.paths == [folder], "positive control: the revealer was not called with the existing folder")

        try FileManager.default.removeItem(atPath: folder)
        try #require(!FileManager.default.fileExists(atPath: folder), "premise: the folder is gone")

        let outcome = workspace.performPaneAction(.openInFinder, paneID: pane.id, inWindow: window)

        #expect(outcome == .refusedFolderMissing(folder))
        #expect(revealer.paths == [folder], "the revealer was called for a missing folder")
        #expect(workspace.presentation(inWindow: window).paneActionNotice == "Cannot open in Finder: the folder no longer exists at \(folder).")
        #expect(workspace.presentation(inWindow: otherWindow).paneActionNotice == nil, "the notice leaked into another window")

        workspace.dismissPaneActionNotice(inWindow: window)
        #expect(workspace.presentation(inWindow: window).paneActionNotice == nil, "the notice did not dismiss")
    }

    /// **Row H10.** A revealer that answers `false` becomes
    /// `.revealFailed(<folder>)` and section 5.2's notice. Paired positive
    /// in the same body: the same folder with a revealer answering `true`
    /// is `.revealedInFinder` with no notice.
    ///
    /// Production edit that makes it fail: ignore the revealer's `Bool`.
    /// **RED at the stub**: the positive arm gets `.revealFailed("STUB")`,
    /// and the negative arm's payload is `"STUB"`, not the folder.
    @Test func aRevealerFailureBecomesANotice() throws {
        let revealer = RevealLog()
        let workspace = try makeWorkspace(ports: PortLog(), revealer: revealer)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let (pane, folder) = try openRunningPane(workspace, "P", in: workstream)

        revealer.result = true
        #expect(workspace.performPaneAction(.openInFinder, paneID: pane.id, inWindow: window) == .revealedInFinder)
        #expect(workspace.presentation(inWindow: window).paneActionNotice == nil)

        revealer.result = false
        let outcome = workspace.performPaneAction(.openInFinder, paneID: pane.id, inWindow: window)

        #expect(outcome == .revealFailed(folder))
        #expect(revealer.paths == [folder, folder])
        #expect(workspace.presentation(inWindow: window).paneActionNotice == "Finder could not open \(folder).")
    }

    // MARK: - H12: Close from a pane surface

    /// **Row H12; property SP-H6.** Close from a pane surface closes
    /// nothing itself: it records `pendingWorktreeCloseRequest` naming the
    /// pane and the window it was performed in (so that window's existing
    /// `.onChange` runs the worktree close decision), for an ordinary pane
    /// and for a worktree-owning pane alike. The performing window is
    /// deliberately NOT the front window, so an implementation that
    /// forwarded to `requestCloseOfCommandTargetPane()` would name the
    /// wrong window and the wrong pane.
    ///
    /// Production edit that makes it fail: `perform(.close)` calls
    /// `closePane(id:)` directly (the pane leaves `panes`, its port records
    /// SIGTERM, and a worktree-owning pane's teardown prompt is skipped);
    /// or it records the front window. **RED at the stub**: the outcome is
    /// `.revealFailed("STUB")` and no request is recorded.
    @Test func closeActionRecordsACloseRequestAndClosesNothingDirectly() async throws {
        // An ordinary pane, in a window that is not the front window.
        do {
            let workspace = try makeWorkspace(ports: PortLog())
            let front = try F.createWorkstream(workspace, "Front")
            let back = try F.createWorkstream(workspace, "Back")
            let frontWindow = F.openWindow(workspace, hosting: [front], key: true)
            let backWindow = F.openWindow(workspace, hosting: [back])
            let (pane, _) = try openRunningPane(workspace, "P", in: back)
            try #require(workspace.commandTargetWindowID == frontWindow, "premise: the front window is not the one the action is performed in")
            let port = try F.port(for: pane)

            let outcome = workspace.performPaneAction(.close, paneID: pane.id, inWindow: backWindow)

            #expect(outcome == .closeRequested)
            #expect(workspace.pendingWorktreeCloseRequest == PaneWorkspace.WorktreeCloseRequest(paneID: pane.id, windowID: backWindow))
            #expect(workspace.pendingCloseRequest(inWindow: backWindow) == pane.id)
            #expect(workspace.pendingCloseRequest(inWindow: frontWindow) == nil)
            #expect(workspace.panes.contains(where: { $0.id == pane.id }), "the close action closed the pane directly")
            #expect(pane.state == .running)
            #expect(port.signals.isEmpty, "the close action signalled the child directly")
        }

        // A worktree-owning pane: the request is what lets the teardown
        // prompt appear.
        do {
            let git = ScriptedGitWorktreeService()
            let workspace = try makeWorkspace(ports: PortLog(), git: git)
            let workstream = try F.createWorkstream(workspace, "W")
            let window = F.openWindow(workspace, hosting: [workstream])
            let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream)
            let owner = try #require(workspace.panes.first(where: { $0.id == fixture.paneID }))
            try #require(owner.state == .running, "premise: the worktree pane is running")

            let outcome = workspace.performPaneAction(.close, paneID: owner.id, inWindow: window)

            #expect(outcome == .closeRequested)
            #expect(workspace.pendingWorktreeCloseRequest == PaneWorkspace.WorktreeCloseRequest(paneID: owner.id, windowID: window))
            #expect(workspace.panes.contains(where: { $0.id == owner.id }))
            #expect(try F.port(for: owner).signals.isEmpty)
            #expect(workspace.worktrees.record(forPane: owner.id)?.id == fixture.worktreeID, "the worktree lost its owner")
        }
    }

    // MARK: - H13: Restart

    /// **Row H13.** Restart acts on the live session resolved at call
    /// time: SIGTERM with a restart intent, and on the child's exit the
    /// same pane respawns; no pane is added. The negative (a restart on a
    /// closing pane sends nothing) is H6's restart arm.
    ///
    /// Production edit that makes it fail: route `.restart` to `close()`
    /// (the intent reads `.close` and nothing respawns); or make it a
    /// no-op. **RED at the stub**: the outcome is `.revealFailed("STUB")`
    /// and no signal is sent.
    @Test func restartActionRestartsTheLiveSession() async throws {
        let workspace = try makeWorkspace(ports: PortLog())
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let (pane, _) = try openRunningPane(workspace, "P", in: workstream)
        let port = try F.port(for: pane)
        let panesBefore = workspace.panes.map(\.id)

        let outcome = workspace.performPaneAction(.restart, paneID: pane.id, inWindow: window)

        #expect(outcome == .restarted)
        #expect(port.signals.map { $0.signal } == [SIGTERM])
        #expect(pane.state == .terminating(intent: .restart))

        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        for _ in 0..<50 where port.startedRequests.count < 2 {
            await Task.yield()
        }
        #expect(port.startedRequests.count == 2, "the restarted pane did not respawn")
        #expect(pane.state == .running)
        #expect(workspace.panes.map(\.id) == panesBefore, "restart changed the pane list")
    }

    // MARK: - H15: a notice for a window that has closed

    /// **Row H15; property SP-H7 (`presentationByWindow.count <=
    /// openWindowIDs.count`).** A failing action performed for a window
    /// that has closed stores no notice for it: no presentation entry is
    /// created for the closed id. Positive control in the same body: the
    /// same failing action for that window while it is still open stores
    /// the notice there.
    ///
    /// Production edit that makes it fail: write the notice with
    /// `presentationByWindow[id, default:]` and no `openWindowIDs` guard.
    /// **RED at the stub**: the positive control's notice is `nil`.
    @Test func aPaneActionNoticeForAClosedWindowIsNotStored() throws {
        let revealer = RevealLog()
        let workspace = try makeWorkspace(ports: PortLog(), revealer: revealer)
        let workstream = try F.createWorkstream(workspace, "W")
        let otherWorkstream = try F.createWorkstream(workspace, "Other")
        let window = F.openWindow(workspace, hosting: [workstream])
        F.openWindow(workspace, hosting: [otherWorkstream])
        let (pane, folder) = try openRunningPane(workspace, "P", in: workstream)
        try FileManager.default.removeItem(atPath: folder)
        try #require(!FileManager.default.fileExists(atPath: folder), "premise: the folder is gone, so the action fails with a notice")

        _ = workspace.performPaneAction(.openInFinder, paneID: pane.id, inWindow: window)
        #expect(workspace.presentation(inWindow: window).paneActionNotice == "Cannot open in Finder: the folder no longer exists at \(folder).", "positive control: an open window stores the notice")

        workspace.windows.closeWindow(window)
        try #require(!workspace.windows.openWindowIDs.contains(window), "premise: the window is closed")
        try #require(workspace.windows.presentationByWindow[window] == nil, "premise: closing the window pruned its presentation")
        try #require(workspace.panes.contains(where: { $0.id == pane.id }), "premise: closing a window leaves its pane live")

        _ = workspace.performPaneAction(.openInFinder, paneID: pane.id, inWindow: window)

        #expect(workspace.windows.presentationByWindow[window] == nil, "a notice was stored for a closed window")
        #expect(workspace.presentation(inWindow: window).paneActionNotice == nil)
        #expect(workspace.windows.presentationByWindow.count <= workspace.windows.openWindowIDs.count)
        #expect(revealer.paths.isEmpty)
    }

    // MARK: - H17: the Panes menu with no window open

    /// **Row H17.** "Duplicate Pane" from the Panes menu with no window
    /// open is a guarded no-op: `nil`, nothing opened, nothing spawned.
    /// Positive control in the same body: once a window presents the pane,
    /// the same call duplicates it.
    ///
    /// Production edit that makes it fail: fall back to the app-global
    /// `selectedPaneID` when no window is open (the negative arm
    /// duplicates). **RED at the stub**: the negative arm gets
    /// `.revealFailed("STUB")`, not `nil`.
    @Test func menuDuplicateWithNoWindowIsANoOp() throws {
        let ports = PortLog()
        let workspace = try makeWorkspace(ports: ports)
        let workstream = try F.createWorkstream(workspace, "W")
        let pane = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "P", workstreamID: workstream, cli: .claude, select: true)
        try #require(workspace.commandTargetWindowID == nil, "premise: no window is open")
        try #require(workspace.selectedPaneID == pane.id, "premise: the global cursor names the pane, so a fallback to it would act")
        let panesBefore = workspace.panes.map(\.id)
        let portsBefore = ports.ports.count

        #expect(workspace.performPaneActionOnCommandTarget(.duplicate) == nil)
        #expect(workspace.panes.map(\.id) == panesBefore)
        #expect(ports.ports.count == portsBefore)

        F.openWindow(workspace, hosting: [workstream])
        workspace.selectPane(id: pane.id)
        try #require(workspace.commandTargetPane?.id == pane.id, "premise: the front window presents the pane")

        guard case .duplicated(let duplicateID)? = workspace.performPaneActionOnCommandTarget(.duplicate) else {
            Issue.record("positive control: the menu duplicate did not duplicate the front window's pane")
            return
        }
        #expect(workspace.panes.contains(where: { $0.id == duplicateID }))
        #expect(workspace.panes.count == panesBefore.count + 1)
    }

    // MARK: - Worktree fixture (H3, H12)

    private struct WorktreeFixture {
        let paneID: PaneID
        let worktreeID: WorktreeID
        let targetPath: String
    }

    private struct FixtureSetupFailure: Error {}

    /// `PaneWorkspaceWorktreeWiringTests.makeActiveWorktreePane`'s recipe:
    /// a real source directory, a scripted `git` whose `add` creates the
    /// real target directory, and production's own `createWorktreePane`,
    /// to a genuine `.active` row owned by a live pane.
    private func makeActiveWorktreePane(workspace: PaneWorkspace, git: ScriptedGitWorktreeService, workstream: WorkstreamID) async throws -> WorktreeFixture {
        let root = URL(fileURLWithPath: F.makeTempDirectory(), isDirectory: true)
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        git.repositoryToplevelResult = .success(repoDir.path)
        let sourceProject = ProjectRecord(folderPath: repoDir.path, displayName: "Repo")
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path
        git.onAdd = {
            try? FileManager.default.createDirectory(atPath: targetPath, withIntermediateDirectories: true)
        }
        let outcome = await workspace.createWorktreePane(sourceProject: sourceProject, branch: "feature", baseRef: "main", targetPath: targetPath, workstreamID: workstream, cli: .claude)
        git.onAdd = nil
        guard case .opened(let paneID) = outcome, let record = workspace.worktrees.record(forPane: paneID) else {
            Issue.record("fixture premise: createWorktreePane did not reach .opened with a record, got \(outcome)")
            throw FixtureSetupFailure()
        }
        return WorktreeFixture(paneID: paneID, worktreeID: record.id, targetPath: record.worktreePath)
    }

    private func emptyDerivedData() -> DerivedDataSweeper.DerivedDataMatchSet {
        DerivedDataSweeper.DerivedDataMatchSet(worktreePath: "/tmp/irrelevant", matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())
    }

    private func authorization() -> WorktreeTeardownCoordinator.TeardownAuthorization {
        .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData())
    }

    /// Closes `paneID` with no teardown attached and confirms its death,
    /// so it leaves `panes` and `closingPanes`.
    private func closeAndConfirm(_ workspace: PaneWorkspace, _ paneID: PaneID) throws {
        let session = try #require(workspace.panes.first(where: { $0.id == paneID }), "premise: \(paneID) is live before its close")
        let port = try F.port(for: session)
        workspace.closePane(id: paneID)
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(!workspace.closingPaneIDsForTesting.contains(paneID), "premise: \(paneID)'s termination was delivered")
    }

    // MARK: - H3: Duplicate a worktree-owning pane

    /// **Row H3, first half; property SP-H2.** The duplicate of a
    /// worktree-owning pane opens in the worktree folder but is never
    /// attached to the worktree record: the record still names the source
    /// as its pane, and no record names the duplicate. The premise
    /// (`record(forPane:)` finds the source's worktree) is the positive
    /// half of the same lookup.
    ///
    /// Production edit that makes it fail: attach the duplicate to the
    /// source's worktree (`worktrees.attachPane`, or duplicating through
    /// `createWorktreePane`). **RED at the stub**: the outcome is
    /// `.revealFailed("STUB")`.
    @Test func duplicateIsNeverAttachedToTheSourcesWorktree() async throws {
        let git = ScriptedGitWorktreeService()
        let workspace = try makeWorkspace(ports: PortLog(), git: git)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream)
        try #require(workspace.worktrees.record(forPane: fixture.paneID)?.id == fixture.worktreeID, "premise: the source owns the worktree")
        let sourceFolder = try #require(workspace.panes.first(where: { $0.id == fixture.paneID }), "premise: the owner is live").identity.folderPath
        try #require(sourceFolder == PaneIdentity(folderPath: fixture.targetPath).folderPath, "premise: the owner sits in the worktree folder")

        let outcome = workspace.performPaneAction(.duplicate, paneID: fixture.paneID, inWindow: window)

        guard case .duplicated(let duplicateID) = outcome else {
            Issue.record("expected .duplicated, got \(outcome)")
            return
        }
        let duplicate = try #require(workspace.panes.first(where: { $0.id == duplicateID }))
        #expect(duplicate.identity.folderPath == sourceFolder, "the duplicate is not in the worktree folder")
        #expect(workspace.worktrees.record(forPane: duplicateID) == nil, "the duplicate was attached to a worktree")
        #expect(workspace.worktrees.record(forPane: fixture.paneID)?.id == fixture.worktreeID, "the source lost its worktree")
    }

    /// **Row H3, second half.** With the duplicate open in the worktree
    /// folder, tearing the worktree down after its owner has closed is
    /// refused `.paneStillOpen`, naming the duplicate by id. The permit, in
    /// the same body: once the duplicate has closed too, the identical
    /// teardown removes the worktree.
    ///
    /// Production edit that makes it fail: duplicate into a different
    /// folder (nothing blocks the teardown); or drop the live-pane half of
    /// `teardownFolderLists()`. **RED at the stub**: the duplicate outcome
    /// is `.revealFailed("STUB")`.
    @Test func teardownRefusesWhileADuplicateIsOpen() async throws {
        let git = ScriptedGitWorktreeService()
        let workspace = try makeWorkspace(ports: PortLog(), git: git)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream)

        guard case .duplicated(let duplicateID) = workspace.performPaneAction(.duplicate, paneID: fixture.paneID, inWindow: window) else {
            Issue.record("the worktree pane did not duplicate")
            return
        }
        try closeAndConfirm(workspace, fixture.paneID)

        let refused = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: authorization(), inWindow: window)

        guard case .refused(.paneStillOpen(let blockingID, _, _)) = refused else {
            Issue.record("expected .refused(.paneStillOpen) naming the duplicate, got \(refused)")
            return
        }
        #expect(blockingID == duplicateID)
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.state == .active)

        try closeAndConfirm(workspace, duplicateID)
        let permitted = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: authorization(), inWindow: window)
        #expect(permitted == .removed, "permit: with the duplicate closed the teardown must proceed")
    }
}
