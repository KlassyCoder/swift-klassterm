import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P4a amendment section D.8's 17 wiring tests: `PaneWorkspace`'s worktree
/// lifecycle wired end-to-end through `createWorktreePane`/`closePane`/
/// `closeDecision`/`performTeardown`/`retryTeardown`/`deleteWorkstream`,
/// never the pure `WorktreePlan`/`WorktreeTeardownCoordinator` types in
/// isolation (those already have their own suites). Every workspace here is
/// built with `registryStore:` + `workstreamStore:` + `worktreeStore:` +
/// `portFactory: { FakeChildProcessPort() }` + `spawnPermittedOverride:
/// true` + `gitService:` + `gitPathResolver:` - the in-memory branch of
/// `PaneWorkspace.init`, so no real database and (except W13, which
/// deliberately needs the opposite) no real GRDB file is ever touched.
///
/// **W14 landed at round 3, at the bottom of this file** (needs the private
/// `makeWorkspace`/`makeActiveWorktreePane`/`port(for:)` fixtures above,
/// which only this struct can see - it could not have lived in a separate
/// file the way `WorktreeRecordTeardownAffordanceTests.swift` (W17) does,
/// since W17 is pure and needs none of them).
@MainActor
@Suite("PaneWorkspace worktree wiring", .serialized)
struct PaneWorkspaceWorktreeWiringTests {

    // MARK: - Fixtures

    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.worktree-wiring-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// The ordinary fixture every test but W13 uses: the in-memory branch
    /// (`registryStore`+`workstreamStore`+`worktreeStore` all supplied), a
    /// scripted `git` (never a real subprocess), and a real, resolvable
    /// `gitPathResolver` unless the test overrides it (row 24's
    /// `.gitUnavailable` case). `git` has NO default value - constructing a
    /// `ScriptedGitWorktreeService()` (a `@MainActor` type) as a default
    /// ARGUMENT expression is evaluated outside this function's own
    /// isolation and does not compile, the identical trap `PaneWorkspace
    /// .init`'s own header comment documents for `locator`/`portFactory`;
    /// every call site in this file already constructs its own `git`
    /// explicitly (most need to hold a reference to it anyway, to script
    /// results or read `invocations`), so there is no caller this default
    /// would have served.
    private func makeWorkspace(
        git: ScriptedGitWorktreeService,
        gitPathResolver: @escaping () -> String? = { "/usr/bin/env" },
        workstreamStore: (any WorkstreamStore)? = nil,
        worktreeStore: (any WorktreeStore)? = nil,
        // Amendment 5 (row R5-1c): a store the test keeps a reference to,
        // so it can script the project save to fail. `nil` keeps every
        // existing call site's fresh stub.
        registryStore: StubProjectRegistryStore? = nil
    ) -> (workspace: PaneWorkspace, workstream: WorkstreamID) {
        let workspace = PaneWorkspace(
            registryStore: registryStore ?? StubProjectRegistryStore(),
            workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
            worktreeStore: worktreeStore ?? InMemoryWorktreeStore(),
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: git,
            gitPathResolver: gitPathResolver,
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            windowStore: FakeWindowStore()
        )
        // `PaneSession.applyGeometry(size:)` is the ONLY thing that moves a
        // session out of `.idle` into `attemptSpawn()` when no geometry has
        // EVER been broadcast (`openPane`'s own doc comment: "if no pane
        // has EVER been laid out yet, lastContentSize is nil and this
        // session stays .idle"). Without this, `port.start(...)` never
        // runs, `FakeChildProcessPort.currentGeneration` stays `0`, and
        // `simulateTermination(generation: 1, ...)` (every W8/W9/W10/W11
        // fixture's own close step) silently matches nothing - exactly
        // `PaneWorkspaceTests`' own `contentSizeDidChange` call before
        // every pane it opens. P5.3: geometry is per window, so the
        // broadcast goes to one claimed window hosting the workstream.
        let workstream = workspace.createWorkstream(name: "M")!.id
        let window = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        return (workspace, workstream)
    }

    /// F4 (P4b-1 review): every `PaneWorkspace` construction in this file
    /// passes `derivedDataRootOverride:` this, rather than relying on
    /// `PaneWorkspace.init`'s fallback to the real, developer's own
    /// `~/Library/Developer/Xcode/DerivedData`. Without it, any fixture
    /// here whose teardown reaches `WorktreeTeardownCoordinator.runSteps`
    /// - several do - drives the live delete path (`DerivedDataSweeper
    /// .freeze`/`.remove`) against the REAL DerivedData root one call away
    /// from `remove`. Safe today only by ACCIDENT of fixture choice: this
    /// suite's `/var/folders/...` worktree paths cannot be contained by
    /// any real `WorkspacePath`, so `freeze` never actually matches
    /// anything - not a guard, and not something a future fixture change
    /// could be trusted to preserve.
    private func makeDerivedDataRootOverride() -> URL {
        makeTempRoot().appendingPathComponent("DerivedData", isDirectory: true)
    }

    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-worktree-wiring-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A REAL source-repo directory (git itself is scripted, but
    /// `createWorktreePane`'s own canonicalization/filesystem checks are
    /// real, per D.3 - "filesystem probes stay real"). Also scripts
    /// `git.repositoryToplevelResult` to this real directory's path -
    /// `ScriptedGitWorktreeService`'s own default (`.success("")`) is an
    /// EMPTY string, and `createWorktreePane`'s row-1 check
    /// (`!toplevel.isEmpty`) refuses `.notAGitRepository` on exactly that,
    /// before validation or any later git call ever runs - every fixture in
    /// this file needs this scripted, not just the ones that read
    /// `repoPath` back.
    private func makeSourceProject(in root: URL, git: ScriptedGitWorktreeService) -> ProjectRecord {
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try! FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        git.repositoryToplevelResult = .success(repoDir.path)
        return ProjectRecord(folderPath: repoDir.path, displayName: "Repo")
    }

    /// P5.3 Amendment 3, A3-1 point 2: `WorktreeTeardownRequest` now names
    /// the window that asked. `makeWorkspace` above claims exactly one
    /// window (the geometry broadcast needs one), and this is it - so
    /// every request below drives a REAL claimed window rather than a
    /// fabricated id, which is strictly better evidence than the
    /// un-windowed form these call sites used before.
    private func claimedWindow(_ workspace: PaneWorkspace) throws -> WindowID {
        try #require(workspace.windows.windows.first?.id, "fixture premise: makeWorkspace claimed no window")
    }

    private func port(for workspace: PaneWorkspace, paneID: PaneID) throws -> FakeChildProcessPort {
        let session = try #require(workspace.sessionForTesting(id: paneID))
        return try #require(session.port as? FakeChildProcessPort)
    }

    /// Drives `createWorktreePane` to a genuine `.active` row with a live,
    /// attached pane - the state every W7-W17 fixture below starts from,
    /// same as production reaches it. `git.onAdd` creates the REAL target
    /// directory, standing in for what a real `git worktree add` would have
    /// done on disk (the scripted service itself never touches the
    /// filesystem) - without this, `createWorktreePane`'s own post-add
    /// `CanonicalPathGuard.canonical(targetPath)` call fails (nothing was
    /// ever created) and the row lands `.unknown`, not `.active`.
    ///
    /// **Amendment 2: `cli` is a fixture parameter defaulted `.claude`,
    /// even though `createWorktreePane`'s own parameter is deliberately
    /// undefaulted.** The two defaults answer different questions. On the
    /// production signature a default is exactly what let a worktree pane
    /// be silently Claude for seven increments, so there is none. Here
    /// every existing W7-W17 fixture is indifferent to the CLI and asserts
    /// nothing about it, so a default is what keeps their expected values
    /// from moving; the one test that IS about the CLI passes `.codex`
    /// explicitly.
    @discardableResult
    private func makeActiveWorktreePane(
        workspace: PaneWorkspace,
        git: ScriptedGitWorktreeService,
        workstream: WorkstreamID,
        root: URL,
        branch: String = "feature",
        cli: CLIKind = .claude
    ) async throws -> (paneID: PaneID, worktreeID: WorktreeID, targetPath: String, sourceProject: ProjectRecord) {
        let sourceProject = makeSourceProject(in: root, git: git)
        let targetPath = root.appendingPathComponent("repo-worktrees/\(branch)", isDirectory: true).path
        git.onAdd = {
            try? FileManager.default.createDirectory(atPath: targetPath, withIntermediateDirectories: true)
        }
        let outcome = await workspace.createWorktreePane(
            sourceProject: sourceProject,
            branch: branch,
            baseRef: "main",
            targetPath: targetPath,
            workstreamID: workstream,
            cli: cli
        )
        git.onAdd = nil
        guard case .opened(let paneID) = outcome, let record = workspace.worktrees.record(forPane: paneID) else {
            Issue.record("setup: createWorktreePane did not reach .opened, got \(outcome)")
            throw TestSetupFailure()
        }
        return (paneID, record.id, targetPath, sourceProject)
    }

    private struct TestSetupFailure: Error {}

    /// P4b-1: none of this file's hand-built `TeardownAuthorization`s in
    /// this file need a real DerivedData fixture - `DerivedDataTeardownSequencingTests.swift`
    /// exercises that. An empty, `rootWasReadable: true` match set is the
    /// neutral placeholder.
    private func emptyDerivedData() -> DerivedDataSweeper.DerivedDataMatchSet {
        DerivedDataSweeper.DerivedDataMatchSet(worktreePath: "/tmp/irrelevant", matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())
    }

    /// Closes the worktree's OWNING pane, with no teardown request
    /// attached, and confirms its termination - moving it out of `panes`
    /// entirely. `performTeardown(worktreeID:authorization:)` always passes
    /// `closingPaneID: nil` (it is the ALREADY-CONFIRMED-DEAD, close-driven
    /// path in real production, reached only from `drainPendingTeardown`
    /// after the closing pane is already gone), so calling it directly
    /// while the owner is still live would ALWAYS refuse `.paneStillOpen`
    /// first, before ever reaching whichever OTHER refusal a test wants to
    /// isolate - this is what makes every other W12 sub-case actually
    /// reach the refusal it names, rather than masking it behind a P6
    /// refusal on the owner's own pane.
    private func closeOwnerPaneWithoutTeardown(workspace: PaneWorkspace, paneID: PaneID) throws {
        let fake = try port(for: workspace, paneID: paneID)
        workspace.closePane(id: paneID)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
    }

    /// `drainPendingTeardown(for:)` creates a bare `Task { await self?
    /// .performTeardown(...) }` - creating that `Task` is synchronous, but
    /// its BODY does not run until the `@MainActor` executor is next free
    /// to give it a turn. `awaitTeardownsForTesting()` only awaits
    /// `teardownTasks`' CURRENT entries, so calling it immediately after a
    /// termination-confirming action (before the executor has ever handed
    /// that freshly-created `Task` a turn) can observe `teardownTasks` as
    /// still empty and return having awaited nothing at all - a genuine
    /// race, not a flaky test: `await Task.yield()` forces this test's own
    /// suspension, giving the queued `Task` its first turn (enough to reach
    /// its own `teardownTasks[worktreeID] = task` write and suspend on
    /// `await task.value`) before `awaitTeardownsForTesting()` ever reads
    /// the dictionary.
    /// Lets any teardown started by a pane's death run to completion.
    ///
    /// **Bounded on purpose, and the bound is the point.** An earlier
    /// version of this helper recursed into itself instead of awaiting the
    /// workspace, so it never returned. That hung
    /// `teardownDoesNotStartUntilThePanesDeathIsConfirmed` forever, and
    /// because the wiring suite is `.serialized`, every test after it never
    /// ran: one broken helper turned the whole suite into zero signal
    /// rather than one failure. A test helper that can wait forever is a
    /// worse failure than a test that is simply wrong, so this loops a
    /// fixed number of times and then returns no matter what.
    ///
    /// Several passes rather than one: `drainPendingTeardown` creates its
    /// `Task` without awaiting it, so the first `yield` is what lets that
    /// task register itself in `teardownTasks`, and a later pass catches
    /// anything that registered while an earlier `await` was suspended.
    private func settleTeardowns(_ workspace: PaneWorkspace) async {
        for _ in 0..<8 {
            await Task.yield()
            await workspace.awaitTeardownsForTesting()
        }
    }

    /// A mutable box for `gitPathResolver`'s return value - lets a test flip
    /// "git is available" to "git just disappeared" partway through, on the
    /// SAME workspace instance, rather than only ever constructing a
    /// workspace that never had git in the first place.
    private final class GitPathBox {
        var path: String?
        init(path: String?) { self.path = path }
    }

    // MARK: - Review finding 2: makeWorktreeReconciler()'s seam has its own coverage

    /// F13 fixed `WorktreesSheet.checkNow()` building its OWN
    /// `WorktreeReconciler()`, which bypassed the injected `gitService`/
    /// `gitPathResolver` seams entirely and could fork real git regardless
    /// of what a test injected. That fix itself had zero coverage:
    /// reverting `checkWorktreesNow()` to build its own
    /// `WorktreeReconciler(worktrees: worktrees, resumeTeardown: ...)`
    /// left the suite green.
    ///
    /// `gitPathResolver: { nil }` is what makes the two implementations
    /// observably different. The correct implementation routes through
    /// `makeWorktreeReconciler()`, so `reconcileAtLaunch()`'s own
    /// top-level `guard let gitPath = gitPath() else { return }` refuses
    /// immediately - the `.tearingDown` row is never even reached, so
    /// `resumeTeardown`/`retryTeardown` never run and the injected
    /// scripted `git` never sees a call. A reverted implementation builds
    /// a reconciler with `WorktreeReconciler.init`'s own DEFAULT `gitPath`
    /// (a real `GitExecutableLocator`, which resolves on this machine
    /// regardless of the `{ nil }` injected into `PaneWorkspace.init`), so
    /// reconciliation proceeds and DOES call `resumeTeardown` for the
    /// `.tearingDown` row - which reaches `PaneWorkspace.retryTeardown`,
    /// and `retryTeardown` uses `self.gitService`, the SAME injected
    /// scripted double, so `invocations` stops being empty.
    ///
    /// Falsifying edit: revert `checkWorktreesNow()` to
    /// `await WorktreeReconciler(worktrees: worktrees, resumeTeardown: { [weak self] id in await self?.retryTeardown(worktreeID: id) }).reconcileAtLaunch()`.
    @Test func checkWorktreesNowRoutesThroughTheInjectedGitSeamRatherThanBuildingItsOwnReconciler() async throws {
        let git = ScriptedGitWorktreeService()
        let (workspace, _) = makeWorkspace(git: git, gitPathResolver: { nil })
        let record = workspace.worktrees.insert(WorktreeRecord(repoPath: "/tmp/repo", worktreePath: "/tmp/repo-worktrees/feature", branch: "feature", state: .tearingDown))
        try #require(record != nil, "setup: insert failed")

        await workspace.checkWorktreesNow()

        #expect(git.invocations.isEmpty)
    }

    /// Same reasoning as the test above, for `bootstrap()`'s own
    /// reconciliation `Task` - the OTHER of the two callers F13's own doc
    /// comment names (`makeWorktreeReconciler()`: "`bootstrap()` and
    /// `checkWorktreesNow()` ... both go through this"). Falsifying edit:
    /// revert the `Task { ... }` inside `bootstrap()` to build its own
    /// `WorktreeReconciler()` instead of calling `self.makeWorktreeReconciler()`.
    @Test func bootstrapsReconciliationRoutesThroughTheInjectedGitSeamRatherThanBuildingItsOwnReconciler() async throws {
        let git = ScriptedGitWorktreeService()
        let (workspace, _) = makeWorkspace(git: git, gitPathResolver: { nil })
        let record = workspace.worktrees.insert(WorktreeRecord(repoPath: "/tmp/repo", worktreePath: "/tmp/repo-worktrees/feature", branch: "feature", state: .tearingDown))
        try #require(record != nil, "setup: insert failed")

        workspace.bootstrap()
        await workspace.awaitBootstrapReconciliationForTesting()

        #expect(git.invocations.isEmpty)
    }

    /// Review finding 7. `reconcileAtLaunch()` sweeps EVERY non-`.removed`
    /// row, not only whichever row a user clicked "Check Now" on - on a
    /// read-only database it would still resume an UNRELATED `.tearingDown`
    /// row, which refuses `.readOnlyDatabase` and banners about a row
    /// nobody touched by clicking "Check Now". Uses the real GRDB branch
    /// (like `aReadOnlyDatabaseNeverOffersTheDestructiveOptionAndClosesThePaneWithABanner`
    /// above) because the in-memory branch's `WorktreeRegistry` is always
    /// constructed with `isReadOnly: false` - there is no way to inject a
    /// read-only in-memory store, so this property can only be observed
    /// through the real "a newer build already wrote this schema" path.
    /// Falsifying edit: delete the `guard !worktrees.isReadOnly else {
    /// return }` at the top of `checkWorktreesNow()`.
    @Test func checkWorktreesNowRefusesOnAReadOnlyDatabaseAndBannersNothing() async throws {
        let dbURL = FlightdeckDatabase.defaultFileURL
        // Same reasoning as the read-only fixture above: only ever touch
        // the three sqlite-related files by NAME.
        func removeSqliteFiles() {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
            }
        }
        removeSqliteFiles()
        defer { removeSqliteFiles() }

        let git = ScriptedGitWorktreeService()
        let worktreeID: WorktreeID
        do {
            let writableWorkspace = PaneWorkspace(
                portFactory: { FakeChildProcessPort() },
                locator: Self.succeedingLocator(),
                branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
                gitService: git,
                gitPathResolver: { "/usr/bin/env" },
                derivedDataRootOverride: makeDerivedDataRootOverride(),
                spawnPermittedOverride: true
            )
            writableWorkspace.bootstrap()
            // A `.tearingDown` row is exactly what would otherwise get
            // swept into `resumeTeardown` -> `retryTeardown` and banner.
            let record = writableWorkspace.worktrees.insert(WorktreeRecord(repoPath: "/tmp/repo", worktreePath: "/tmp/repo-worktrees/feature", branch: "feature", state: .tearingDown))
            worktreeID = try #require(record?.id, "setup: insert failed")
            #expect(!writableWorkspace.worktrees.isReadOnly) // setup: genuinely writable so far
        }

        try sqlite3Exec(dbURL.path, "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_a_future_build');")

        let readOnlyWorkspace = PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: git,
            gitPathResolver: { "/usr/bin/env" },
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true
        )
        readOnlyWorkspace.bootstrap()

        #expect(readOnlyWorkspace.worktrees.isReadOnly) // setup precondition
        #expect(readOnlyWorkspace.worktrees.record(id: worktreeID)?.state == .tearingDown) // setup: the row genuinely survived

        await readOnlyWorkspace.checkWorktreesNow()

        #expect(readOnlyWorkspace.lastTeardownFailure == nil, "\u{201C}Check Now\u{201D} must not banner about an unrelated row when the database itself is read-only")
    }

    // MARK: - T-A2-4: the worktree sheet's CLI choice reaches the session AND the row

    /// **T-A2-4 (Amendment 2, matrix rows WT1 and WT5). The third
    /// pane-creation entry point.**
    ///
    /// `createWorktreePane` called `openPane(record:workstreamID:)` and
    /// took its `cli: CLIKind = .claude` default, so "New Worktree Pane"
    /// silently produced a Claude pane whatever the user had chosen. The
    /// plan ruled on pane creation in one sentence about "New Pane" and
    /// never mentioned this entry point, which has existed since P4a -
    /// silence, not a decision. Hence the required, undefaulted `cli:`
    /// parameter: the compiler, not a reviewer, is what finds the next
    /// call site.
    ///
    /// **Two assertions, and the SECOND is the one that matters.** The
    /// defect this slice already shipped once was session-right,
    /// row-wrong: the live pane ran the right CLI and the persisted
    /// `pane.cli` column did not, so every Codex pane came back as Claude
    /// after a relaunch and looked entirely normal doing it (Slice A
    /// manual pass, item 11). A test checking only `session.cli` is green
    /// straight through that defect, because restore reads the ROW
    /// (`PaneWorkspace.restorePanes`), never the session that is by then
    /// long gone.
    ///
    /// The store is constructed here rather than left to `makeWorkspace`'s
    /// default so the persisted rows can be read back directly; it is the
    /// same `FakeWorkstreamStore` that default would have supplied.
    ///
    /// Production edit that makes this fail: drop `cli:` from the
    /// `openPane(record:workstreamID:cli:)` call at
    /// `PaneWorkspace.createWorktreePane`'s step e (back to the `.claude`
    /// default), or give `createWorktreePane`'s own `cli` parameter a
    /// default and stop threading it. Either one reddens both assertions.
    /// Hard-coding `.claude` in `PaneRecord`'s construction inside
    /// `openPane` reddens the second alone, which is the shape the manual
    /// pass caught by hand.
    @Test func creatingAWorktreePaneCarriesTheChosenCLIToBothTheSessionAndTheRow() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let store = FakeWorkstreamStore()
        let (workspace, workstream) = makeWorkspace(git: git, workstreamStore: store)

        let created = try await makeActiveWorktreePane(
            workspace: workspace,
            git: git,
            workstream: workstream,
            root: root,
            cli: .codex
        )

        let session = try #require(workspace.panes.first { $0.id == created.paneID }, "premise: the created pane is live in the workspace")
        #expect(session.cli == .codex, "the live session runs the wrong CLI")

        let record = try #require(store.panes.first { $0.id == created.paneID }, "premise: a pane row was persisted for the created pane")
        #expect(record.cli == .codex, "the persisted pane row says .claude, so this pane comes back as Claude after a relaunch")
    }

    // MARK: - W1: creation inserts the row BEFORE any `git worktree add` runs

    /// Row 10, step 22b. Falsifying edit: move `worktrees.insert(...)` in
    /// `createWorktreePane` to AFTER the `gitService.add(...)` call - a
    /// crash between the two would then leave a real worktree directory on
    /// disk with no row naming it at all. Fixture reachability: `onAdd`
    /// fires synchronously INSIDE the scripted `add(...)` call, at the
    /// exact instant the real `git worktree add` would run - reading
    /// `workspace.worktrees.records` from inside it observes the row's
    /// state at that instant, not after the fact.
    @Test func creationInsertsTheRowBeforeAnyGitWorktreeAddRuns() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let sourceProject = makeSourceProject(in: root, git: git)
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path

        var sawRowAtAddTime = false
        git.onAdd = {
            let rows = workspace.worktrees.records
            sawRowAtAddTime = rows.count == 1 && rows.first?.state == .creating && rows.first?.paneId == nil
        }

        _ = await workspace.createWorktreePane(sourceProject: sourceProject, branch: "feature", baseRef: "main", targetPath: targetPath, workstreamID: workstream, cli: .claude)

        #expect(sawRowAtAddTime, "expected a .creating row with paneId == nil to exist the instant git worktree add ran")
    }

    // MARK: - W2: a creation refusal runs no git command and leaves no row

    /// Rows 6, 7; the wiring half of defect C (containment-as-refusal).
    /// Falsifying edit: restore `contains(request.repoPath,
    /// request.targetPath)` as the ONLY row-6 check (today's actual
    /// production code) - `CanonicalPathGuard.contains` fails CLOSED
    /// (returns `false`, "not contained") whenever the candidate cannot be
    /// canonicalized, and the candidate here genuinely cannot: the target is
    /// deliberately NOT pre-created, exactly the state `createWorktreePane`
    /// presents at validation time (rows 1-7 run before any git call, so the
    /// target never exists yet). The old `WorktreePlanTests` fixture
    /// pre-created the target, which is exactly the wrong-state fixture this
    /// amendment retires - this test does not repeat that mistake.
    ///
    /// **Expected RED**: today's `WorktreePlan.validate` uses exactly that
    /// unfixed `contains` call, so it fails to refuse, `git worktree add`
    /// genuinely runs (scripted to succeed), and a row IS left behind.
    @Test func aCreationRefusalRunsNoGitCommandAndLeavesNoRow() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        git.repositoryToplevelResult = .success(repoDir.path)
        let sourceProject = ProjectRecord(folderPath: repoDir.path, displayName: "Repo")
        // Deliberately INSIDE the repo, and deliberately NOT pre-created.
        let targetPath = repoDir.appendingPathComponent("nested-worktree", isDirectory: true).path

        let outcome = await workspace.createWorktreePane(sourceProject: sourceProject, branch: "feature", baseRef: "main", targetPath: targetPath, workstreamID: workstream, cli: .claude)

        #expect(outcome == .refused(.targetPathInsideSourceRepo(targetPath: targetPath)))
        #expect(!git.invocations.contains { $0.arguments.contains("add") }, "no git worktree add may run for a refused creation")
        #expect(workspace.worktrees.records.isEmpty, "a refused creation must leave no row")
    }

    // MARK: - W3: a failed `git worktree add` leaves a `.failedCreate` row with git's message and no pane

    /// Row 8. Falsifying edit: drop the `.failed(let message)` branch's
    /// `worktrees.updateState(..., teardownError: message)` call in
    /// `createWorktreePane` (or substitute a generic string for `message`) -
    /// the row would then either stay `.creating` forever or lose git's own
    /// diagnostic text. Fixture reachability: `git.addResult = .failed(...)`
    /// is exactly the outcome a real `git worktree add` gives for, e.g., an
    /// invalid base ref - the scripted double stands in for the subprocess,
    /// not for the surrounding control flow.
    @Test func aFailedGitAddLeavesAFailedCreateRowWithGitsMessageAndNoPane() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        git.addResult = .failed("fatal: reference is not a tree: main")
        let (workspace, workstream) = makeWorkspace(git: git)
        let sourceProject = makeSourceProject(in: root, git: git)
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path

        let outcome = await workspace.createWorktreePane(sourceProject: sourceProject, branch: "feature", baseRef: "main", targetPath: targetPath, workstreamID: workstream, cli: .claude)

        #expect(outcome == .gitFailed("fatal: reference is not a tree: main"))
        let record = try #require(workspace.worktrees.records.first)
        #expect(record.state == .failedCreate)
        #expect(record.teardownError == "fatal: reference is not a tree: main")
        #expect(workspace.panes.isEmpty, "no pane may open for a failed creation")
        #expect(workspace.registry.projects.isEmpty, "no project may be registered for a failed creation")
    }

    // MARK: - Amendment 5, row R5-1c: the worktree's project cannot be saved

    /// **Row R5-1c (Amendment 5, finding 1).** Git creates the worktree,
    /// but registering its project fails to save. `addProject` now rolls
    /// back and returns `.failure(.saveFailed)`, so `createWorktreePane`
    /// takes its designed recovery: the row goes `.unknown` with the
    /// register-failure text, no pane opens, and no project is left in
    /// memory. Before the fix `addProject` returned `.success` for an
    /// unsaved record and a pane opened against it (with this fake
    /// workstream store the pane row does not even fail its foreign key).
    /// The permit is `makeActiveWorktreePane`'s ordinary success path.
    ///
    /// Production edit that makes this fail (mutation M-R5-1): no rollback
    /// in `addProject`.
    @Test func aWorktreeWhoseProjectCannotBeSavedGoesUnknown() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let registryStore = StubProjectRegistryStore()
        let (workspace, workstream) = makeWorkspace(git: git, registryStore: registryStore)
        let sourceProject = makeSourceProject(in: root, git: git)
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path
        git.onAdd = {
            try? FileManager.default.createDirectory(atPath: targetPath, withIntermediateDirectories: true)
        }
        let panesBefore = workspace.panes.count
        try #require(workspace.registry.projects.isEmpty, "fixture premise: nothing is registered before the creation")
        registryStore.saveError = StubStoreError("fixture: disk full")

        let outcome = await workspace.createWorktreePane(sourceProject: sourceProject, branch: "feature", baseRef: "main", targetPath: targetPath, workstreamID: workstream, cli: .claude)
        git.onAdd = nil

        if case .gitFailed(let message) = outcome {
            #expect(message.hasPrefix("worktree created but could not register its project: "), "the outcome does not name the project registration")
        } else {
            Issue.record("createWorktreePane with an unsavable project returned \(outcome), not .gitFailed")
        }
        let record = try #require(workspace.worktrees.records.first, "fixture premise: git succeeded, so a worktree row exists")
        #expect(record.state == .unknown)
        #expect(record.teardownError?.hasPrefix("worktree created but could not register its project: ") == true)
        #expect(record.teardownError?.contains("fixture: disk full") == true)
        #expect(workspace.panes.count == panesBefore)
        #expect(workspace.registry.projects.isEmpty)
    }

    // MARK: - W4: a timed-out `git worktree add` leaves an `.unknown` row and no pane

    /// Row 9. Falsifying edit: fold the `.timedOut` case into the same
    /// branch as `.failed` (both mapping to `.failedCreate`) - a timeout
    /// means "we genuinely don't know," which `WorktreeReconciler` must
    /// later resolve via `git worktree list --porcelain`, never guess at by
    /// treating it as a clean failure. Fixture reachability:
    /// `git.addResult = .timedOut` is `GitWorktreeService.Outcome`'s own
    /// timeout case, the same value `ProcessRunner`'s real 120s escalation
    /// produces.
    @Test func aTimedOutGitAddLeavesAnUnknownRowAndNoPane() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        git.addResult = .timedOut
        let (workspace, workstream) = makeWorkspace(git: git)
        let sourceProject = makeSourceProject(in: root, git: git)
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path

        let outcome = await workspace.createWorktreePane(sourceProject: sourceProject, branch: "feature", baseRef: "main", targetPath: targetPath, workstreamID: workstream, cli: .claude)

        #expect(outcome == .gitFailed("git worktree add exceeded its timeout"))
        let record = try #require(workspace.worktrees.records.first)
        #expect(record.state == .unknown)
        #expect(workspace.panes.isEmpty)
    }

    // MARK: - W5: the worktree row is attached only when the pane survived

    /// Row 11's ordinary half: a successful creation attaches `paneId`.
    /// Falsifying edit: delete the `worktrees.attach(worktreeID:paneID:)`
    /// call in `createWorktreePane`'s step f - the row would stay
    /// `.active`/`paneId == nil` even for a perfectly healthy pane, making
    /// every worktree row permanently unassociated with its owning pane.
    @Test func theWorktreeRowIsAttachedWhenThePaneSurvives() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)

        let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
        #expect(record.state == .active)
        #expect(record.paneId == fixture.paneID)
        #expect(workspace.panes.contains { $0.id == fixture.paneID })
    }

    /// Row 11's failure half: `openPane`'s own F2 check (a pane row that did
    /// not actually persist) tears the session back down - the worktree row
    /// must stay `.active` with `paneId` left NULL, never left dangling on
    /// a pane that no longer exists and never silently re-attempted.
    /// Falsifying edit: delete the `panes.contains(where: { $0.id ==
    /// session.id })` guard around `worktrees.attach(...)` in
    /// `createWorktreePane`'s step f - it would then attach a paneId that
    /// `openPane` already tore back down. Fixture reachability: scripting
    /// `FakeWorkstreamStore.insertPaneError` to throw is the SAME seam
    /// `PaneWorkspaceTests`' own F2 coverage uses to reach this exact state
    /// through the real `openPane` code path, not a hand-built row.
    @Test func theWorktreeRowStaysActiveWithNilPaneIdWhenThePaneFailedToPersist() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let store = FakeWorkstreamStore()
        let (workspace, workstream) = makeWorkspace(git: git, workstreamStore: store)
        let sourceProject = makeSourceProject(in: root, git: git)
        let targetPath = root.appendingPathComponent("repo-worktrees/feature", isDirectory: true).path
        git.onAdd = {
            try? FileManager.default.createDirectory(atPath: targetPath, withIntermediateDirectories: true)
        }
        store.insertPaneError = StubStoreError("insert refused")

        let outcome = await workspace.createWorktreePane(sourceProject: sourceProject, branch: "feature", baseRef: "main", targetPath: targetPath, workstreamID: workstream, cli: .claude)

        guard case .opened(let paneID) = outcome else {
            Issue.record("expected .opened even though the pane was torn back down, got \(outcome)")
            return
        }
        #expect(!workspace.panes.contains { $0.id == paneID }, "setup: the pane must genuinely have been torn down")
        let record = try #require(workspace.worktrees.records.first)
        #expect(record.state == .active)
        #expect(record.paneId == nil)
        #expect(workspace.lastPaneOpenFailure != nil)
    }

    // MARK: - W6: creation stores the CANONICAL worktree path

    /// So teardown's `realpath(storedPath) == storedPath` precheck (P2's
    /// second enforcement point) can ever pass. Falsifying edit: delete the
    /// `canonicalTargetPath != insertedRecord.worktreePath` re-write in
    /// `createWorktreePane` - a row stored under `/var/...` would then never
    /// match its own `realpath`-resolved form (`/private/var/...`), and
    /// EVERY teardown of a worktree created under the system temp directory
    /// would refuse with `.pathNoLongerResolvesToTheRecordedTarget` forever.
    /// Fixture reachability: the target is placed under
    /// `FileManager.default.temporaryDirectory`, which macOS genuinely
    /// resolves through a `/var` -> `/private/var` symlink - a fabricated
    /// path would not exercise the mismatch this guards against at all.
    @Test func creationStoresTheCanonicalWorktreePathSoTeardownsPrecheckCanPass() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)

        let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
        let canonical = try CanonicalPathGuard.canonical(fixture.targetPath)
        #expect(record.worktreePath == canonical)
        #expect(try CanonicalPathGuard.canonical(record.worktreePath) == record.worktreePath, "the stored path must already BE its own realpath")
    }

    // MARK: - W7: cancelling the confirmation closes nothing and runs no git

    /// Row 34. Falsifying edit: have `closeDecision(forPaneClosing:)`
    /// itself call `closePane`/start a teardown as a side effect rather than
    /// only ever returning a decision for the CALLER to act on - cancelling
    /// (never acting on a `.confirm` result) must leave the pane exactly as
    /// it was.
    ///
    /// **Inverted at the async-teardown-prompt slice (2026-09-11).** This
    /// used to assert exactly ONE git read on deciding, because
    /// `prepareWorktreeTeardownPrompt` awaited `git status --porcelain`
    /// before returning. Deciding now runs ZERO git reads: the prompt is
    /// presented `.pending` and the read happens behind it, in the probe.
    /// The count is asserted at `+0` here and the ONE read is asserted by
    /// the companion below, so the original property ("deciding is one
    /// informational read, never a destructive one") survives as two
    /// halves rather than being weakened to "no reads" - which would also
    /// have stopped distinguishing a decision that skipped the read
    /// entirely from one that merely moved it. Cancelling (dismissing the
    /// prompt) is then asserted through `dismissTeardownPrompt()`, the
    /// real Cancel path, not merely "never acting on the decision".
    @Test func cancellingTheConfirmationClosesNothingAndRunsNoGit() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let invocationsBeforeDecision = git.invocations.count
        let completionsBefore = workspace.completedTeardownProbeCountForTesting

        let decision = await workspace.closeDecision(forPaneClosing: fixture.paneID, inWindow: try claimedWindow(workspace))

        guard case .confirm = decision else {
            Issue.record("expected .confirm for a pane owning a worktree, got \(decision)")
            return
        }
        #expect(git.invocations.count == invocationsBeforeDecision, "deciding runs no git at all any more - the status read belongs to the probe, behind the presented prompt")
        #expect(workspace.teardownPrompt?.paneID == fixture.paneID, "setup: the prompt is genuinely up")

        // Cancel. AM-7: the cancelled probe is untracked; the completion
        // counter is the join.
        workspace.dismissTeardownPrompt()
        #expect(await workspace.awaitTeardownProbeCompletions(atLeast: completionsBefore + 1), "the cancelled probe never completed within the ceiling")

        #expect(workspace.teardownPrompt == nil)
        #expect(workspace.panes.contains { $0.id == fixture.paneID })
        #expect(workspace.pendingTeardownWorktreeIDsForTesting.isEmpty)
        // What must never happen is anything DESTRUCTIVE: no `worktree
        // remove`, `prune`, or branch delete - at most the cancelled
        // probe's own informational status read.
        #expect(!git.invocations.contains { $0.arguments.contains("remove") || $0.arguments.contains("prune") || $0.subcommand == "branch" }, "deciding and cancelling must never mutate the worktree")
        #expect(git.invocations.count <= invocationsBeforeDecision + 1)
    }

    /// W7's companion (the other half of the inverted pin above): the probe
    /// `closeDecision` starts runs EXACTLY ONE `git status --porcelain`
    /// read, against the worktree, once the prompt is up - the P5 fresh
    /// re-read moved, not dropped. Falsifying edit: drop the status read
    /// from the probe (`uncommittedChangeCountWasMeasured` would then
    /// always be `false`), or read twice.
    @Test func decidingStartsAProbeThatRunsExactlyOneStatusRead() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let statusReadsBefore = git.invocations.filter { $0.subcommand == "status" }.count

        let decision = await workspace.closeDecision(forPaneClosing: fixture.paneID, inWindow: try claimedWindow(workspace))
        guard case .confirm = decision else {
            Issue.record("expected .confirm for a pane owning a worktree, got \(decision)")
            return
        }
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let statusReads = git.invocations.filter { $0.subcommand == "status" }
        #expect(statusReads.count == statusReadsBefore + 1, "the probe runs exactly one informational git status read")
        let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
        #expect(statusReads.last?.folderPath == record.worktreePath)
        guard case .resolved(_, let measured, _) = try #require(workspace.teardownPrompt).measurements else {
            Issue.record("the probe must have resolved the prompt")
            return
        }
        #expect(measured == true)
    }

    // MARK: - W8: teardown does not start until the pane's death is confirmed

    /// D3, the headline property of this whole slice. Falsifying edit: call
    /// `drainPendingTeardown(for:)` at the end of `closePane(id:)` instead of
    /// only from `handleSessionDidClose(id:)`/`closingBackstopFired(id:)` -
    /// `git worktree remove` would then run while `claude` may still hold
    /// files open inside the worktree. Fixture reachability:
    /// `FakeChildProcessPort` withholds termination by default (the same
    /// state a genuinely still-running `claude` presents -
    /// `PaneSessionLifecycleTests` already depends on this default), so
    /// `closePane` alone cannot possibly have drained anything yet.
    @Test func teardownDoesNotStartUntilThePanesDeathIsConfirmed() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let fake = try port(for: workspace, paneID: fixture.paneID)
        let invocationsBeforeClose = git.invocations.count
        let request = PaneWorkspace.WorktreeTeardownRequest(
            worktreeID: fixture.worktreeID,
            authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()),
            owningWindowID: try claimedWindow(workspace)
        )

        workspace.closePane(id: fixture.paneID, teardown: request)

        #expect(git.invocations.count == invocationsBeforeClose, "no teardown git call may run before termination is confirmed")

        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        await settleTeardowns(workspace)

        #expect(git.invocations.contains { $0.arguments.contains("remove") }, "git worktree remove must have run once termination was confirmed")
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.state == .removed)
    }

    // MARK: - W9: the 10s backstop also drains a pending teardown

    /// The SECOND drain site D3 names. Falsifying edit: delete the
    /// `drainPendingTeardown(for: id)` call from `closingBackstopFired(id:)` -
    /// a pane whose child wedges (never reports termination) would then
    /// strand its teardown request forever, with the backstop still
    /// correctly releasing the `PaneSession` reference but never running the
    /// worktree removal the user asked for. Fixture reachability: never
    /// calling `simulateTermination` at all, then invoking
    /// `closingBackstopFired(id:)` directly (the same split-out seam
    /// `PaneWorkspaceTests`' own backstop coverage uses), is exactly "10s
    /// passed with no termination delivered."
    @Test func theTenSecondBackstopAlsoDrainsAPendingTeardown() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let request = PaneWorkspace.WorktreeTeardownRequest(
            worktreeID: fixture.worktreeID,
            authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()),
            owningWindowID: try claimedWindow(workspace)
        )

        workspace.closePane(id: fixture.paneID, teardown: request)
        #expect(workspace.closingPaneIDsForTesting.contains(fixture.paneID)) // setup: still mid-close

        workspace.closingBackstopFired(id: fixture.paneID)
        await settleTeardowns(workspace)

        #expect(git.invocations.contains { $0.arguments.contains("remove") })
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.state == .removed)
    }

    // MARK: - W10: closing a pane that is already gone runs its teardown and strands nothing

    /// Section D.7, guard 2. **Expected RED**: today's `closePane(id:
    /// teardown:)` records into `pendingTeardowns` unconditionally, before
    /// checking whether the pane is even still alive anywhere; when it is
    /// not (neither `panes` nor `closingPanes` names it), nothing will ever
    /// drain that entry - `handleSessionDidClose`/`closingBackstopFired` are
    /// only ever called FOR a still-tracked pane. Round 3's fix (D.7) adds a
    /// dedicated guard that runs the teardown immediately in exactly this
    /// case, since a pane already confirmed dead already satisfies D3's own
    /// precondition. Falsifying edit (post-round-3): delete that guard,
    /// reverting to today's silent-stranding behaviour. Fixture
    /// reachability: the pane is first closed and its termination is
    /// genuinely delivered (`simulateTermination`) and drained
    /// (`awaitTeardownsForTesting`), so by the time the SECOND
    /// `closePane(id:teardown:)` call happens, the pane is authentically
    /// gone from both `panes` and `closingPanes` - not a hand-waved id that
    /// was simply never opened.
    @Test func closingAPaneThatIsAlreadyGoneRunsItsTeardownAndStrandsNothing() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let fake = try port(for: workspace, paneID: fixture.paneID)

        // Close the pane fully, with NO teardown attached, so it becomes
        // genuinely gone from every collection.
        workspace.closePane(id: fixture.paneID)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        await settleTeardowns(workspace)
        #expect(workspace.sessionForTesting(id: fixture.paneID) == nil) // setup: genuinely gone

        let request = PaneWorkspace.WorktreeTeardownRequest(
            worktreeID: fixture.worktreeID,
            authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()),
            owningWindowID: try claimedWindow(workspace)
        )
        workspace.closePane(id: fixture.paneID, teardown: request)
        await settleTeardowns(workspace)

        #expect(workspace.pendingTeardownWorktreeIDsForTesting.isEmpty, "a teardown attached to an already-gone pane must never strand forever")
        #expect(git.invocations.contains { $0.arguments.contains("remove") }, "the teardown must have run immediately")
    }

    // MARK: - W11: a teardown attached to a close already in flight still drains

    /// Section D.7, guard 1. Today's `closePane(id:teardown:)` records into
    /// `pendingTeardowns` before the `closingPanes[id] == nil` early-return
    /// guard, so a SECOND `closePane` call for a pane already mid-close
    /// (still in `closingPanes`) correctly attaches the teardown and lets
    /// the FIRST call's eventual termination drain it. Falsifying edit:
    /// move the `pendingTeardowns[id] = teardown` write to AFTER that
    /// early-return guard - a teardown attached to an already-in-flight
    /// close would then be silently dropped.
    @Test func aTeardownAttachedToACloseAlreadyInFlightStillDrains() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let fake = try port(for: workspace, paneID: fixture.paneID)

        // First call: ordinary close, no teardown - the fake withholds
        // termination, so this pane sits in `closingPanes`.
        workspace.closePane(id: fixture.paneID)
        #expect(workspace.closingPaneIDsForTesting.contains(fixture.paneID)) // setup: close in flight

        // Second call, same id, NOW with a teardown attached.
        let request = PaneWorkspace.WorktreeTeardownRequest(
            worktreeID: fixture.worktreeID,
            authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()),
            owningWindowID: try claimedWindow(workspace)
        )
        workspace.closePane(id: fixture.paneID, teardown: request)

        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        await settleTeardowns(workspace)

        #expect(git.invocations.contains { $0.arguments.contains("remove") }, "a teardown attached to an in-flight close must still drain")
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.state == .removed)
    }

    // MARK: - W12: every persistable refusal is written to its row and bannered

    /// Rows 15, 17, 22, 24; P11. **Expected RED**: `WorktreeTeardownCoordinator
    /// .runPrechecks`/`tearDown` return every refusal here as a bare
    /// `.refused(...)` without ever calling `worktrees.updateState(...)` -
    /// there is no `persistRefusal` in production yet (section A). None of
    /// these five sub-cases can currently leave a `teardownError` behind or
    /// add a banner. Falsifying edit (post-round-3): delete the
    /// `persistRefusal` call - every sub-case below reddens identically to
    /// today.
    ///
    /// The `.paneStillOpen` sub-case opens a SECOND REAL pane on the same
    /// folder through `workspace.openPane(...)` - never a hand-built
    /// `liveFolders` tuple - because a hand-built list is exactly the shape
    /// that hid this defect the first time (the amendment's own words).
    @Test func everyPersistableRefusalIsWrittenToItsRowAndBannered() async throws {
        // MARK: .gitUnavailable (row 24)
        do {
            let root = makeTempRoot()
            let git = ScriptedGitWorktreeService()
            // A mutable box, not a fixed `{ nil }` closure: the worktree is
            // created while git IS available (the real, reachable creation
            // path), and only becomes unavailable afterward - the same
            // "git disappeared between spawn and teardown" scenario row 24
            // actually describes, rather than a worktree that could never
            // have been created in the first place.
            let gitPathBox = GitPathBox(path: "/usr/bin/env")
            let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
            let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
            try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
            gitPathBox.path = nil
            let bannersBefore = workspace.registryBanners

            let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

            #expect(outcome == .refused(.gitUnavailable))
            let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
            #expect(record.teardownError != nil, ".gitUnavailable must persist a teardownError naming the reason")
            #expect(record.state == .active)
            #expect(workspace.registryBanners.count > bannersBefore.count, ".gitUnavailable must raise a banner")
        }

        // MARK: .paneStillOpen (row 17)
        //
        // Opus review finding F3: the OWNER pane must be closed FIRST, then
        // the second pane opened, so `blockingPanes` has only ONE live
        // candidate to report - the deliberately-opened "Second" pane.
        // Before this fix, both the owner and "Second" were live
        // simultaneously and `performTeardown` passes `closingPaneID: nil`
        // (never excluding either), so `blocking.first` was always the
        // OWNER pane (opened first) and the assertions below never
        // inspected WHICH pane was named - "Second" was never actually
        // exercised as the blocker.
        do {
            let root = makeTempRoot()
            let git = ScriptedGitWorktreeService()
            let (workspace, workstream) = makeWorkspace(git: git)
            let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
            try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
            // A SECOND real pane on the identical folder, opened AFTER the
            // owner is gone - the only live pane left to be named.
            workspace.openPane(projectID: nil, folderPath: fixture.targetPath, displayName: "Second", workstreamID: workstream, select: false)
            let bannersBefore = workspace.registryBanners

            let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

            guard case .refused(.paneStillOpen(_, let displayName, _)) = outcome else {
                Issue.record("expected .refused(.paneStillOpen), got \(outcome)")
                return
            }
            #expect(displayName == "Second", "the refusal must name the actual blocking pane, not merely refuse")
            let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
            #expect(record.teardownError != nil, ".paneStillOpen must persist a teardownError naming the blocking pane")
            #expect(record.teardownError?.contains("Second") == true, "the persisted teardownError must name the blocking pane, not just refuse silently")
            #expect(record.state == .active)
            #expect(workspace.registryBanners.count > bannersBefore.count)
        }

        // MARK: .changeCountChanged (row 22)
        do {
            let root = makeTempRoot()
            let git = ScriptedGitWorktreeService()
            let (workspace, workstream) = makeWorkspace(git: git)
            let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
            try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
            git.statusPorcelainResult = .success("M a.txt\nM b.txt\n")
            let bannersBefore = workspace.registryBanners

            let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: true, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

            #expect(outcome == .refused(.changeCountChanged(expected: 0, found: 2)))
            let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
            #expect(record.teardownError != nil, ".changeCountChanged must persist a teardownError naming both counts")
            #expect(record.state == .active)
            #expect(workspace.registryBanners.count > bannersBefore.count)
        }

        // MARK: .repoUnreachable
        do {
            let root = makeTempRoot()
            let git = ScriptedGitWorktreeService()
            let (workspace, workstream) = makeWorkspace(git: git)
            let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
            try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
            git.statusPorcelainResult = .timedOut
            let bannersBefore = workspace.registryBanners

            let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

            #expect(outcome == .refused(.repoUnreachable))
            let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
            #expect(record.teardownError != nil, ".repoUnreachable must persist a teardownError")
            #expect(record.state == .active)
            #expect(workspace.registryBanners.count > bannersBefore.count)
        }

        // MARK: .pathNoLongerResolvesToTheRecordedTarget (row 15)
        do {
            let root = makeTempRoot()
            let git = ScriptedGitWorktreeService()
            let (workspace, workstream) = makeWorkspace(git: git)
            let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
            try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
            let recordedPath = try #require(workspace.worktrees.record(id: fixture.worktreeID)?.worktreePath)
            #expect(try CanonicalPathGuard.canonical(recordedPath) == recordedPath) // setup precondition
            try FileManager.default.removeItem(atPath: recordedPath)
            let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: recordedPath, withDestinationPath: elsewhere.path)
            let bannersBefore = workspace.registryBanners

            let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

            #expect(outcome == .refused(.pathNoLongerResolvesToTheRecordedTarget))
            let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
            #expect(record.state == .unknown, "row 15's persisted state must be .unknown")
            #expect(record.teardownError != nil)
            #expect(workspace.registryBanners.count > bannersBefore.count)
        }
    }

    // MARK: - W13: a read-only database never offers the destructive option

    /// Row 37. **Expected RED**: `closeDecision(forPaneClosing:)` does not
    /// check `worktrees.isReadOnly` at all yet (its own doc comment says so
    /// explicitly) - it can never return `.closeAndBanner` today under any
    /// input. Falsifying edit (post-round-3): delete the `isReadOnly` check
    /// `closeDecision` gains - this test reddens again, back to `.confirm`.
    ///
    /// **Fixture reachability, and why this is the one test in this file
    /// that does NOT use the in-memory branch.** `PaneWorkspace.init`'s
    /// injected-store branch hardcodes `isReadOnly: false` for `worktrees`
    /// regardless of what `worktreeStore` is supplied, and the ONLY way
    /// `WorktreeRegistry.isReadOnly` ever becomes `true` through the public
    /// API is a failed `load()` - which ALSO wipes `records` to empty, so
    /// that route can never produce "read-only AND the row is still
    /// visible," which is the actual real-world row-37 state (a SQLite file
    /// stays fully readable even once this app's own R11 flag marks it
    /// read-only). This test reaches the REAL state instead, the same way
    /// `FlightdeckDatabaseTests.aDatabaseWithAnUnknownAppliedMigrationOpensReadOnlyWithAWarning`
    /// does: write a real worktree+pane through a first, fully-writable
    /// `PaneWorkspace` against the real (test-host-redirected, pid-scoped)
    /// default database file, seed a bogus `grdb_migrations` row directly
    /// via `sqlite3` so the NEXT open is `hasBeenSuperseded`, then open a
    /// SECOND `PaneWorkspace` against that SAME file - its `worktrees` is
    /// genuinely `isReadOnly == true` with the row genuinely still loaded,
    /// because a real GRDB read never depends on the app-level flag. No
    /// other test in this suite touches `FlightdeckDatabase.defaultFileURL`
    /// (every other fixture supplies `registryStore`/`workstreamStore`),
    /// so this cannot race any sibling test for that shared, pid-scoped
    /// path.
    @Test func aReadOnlyDatabaseNeverOffersTheDestructiveOptionAndClosesThePaneWithABanner() async throws {
        let dbURL = FlightdeckDatabase.defaultFileURL
        // Only ever touch the three sqlite-related files by NAME, never the
        // whole `stateDirectory` - `bootstrap()` (called by every OTHER test
        // that constructs a `PaneWorkspace`, including ones using the
        // in-memory branch) unconditionally runs `HookConfigWriter
        // .sweepDeadProcesses()` against `stateDirectory/hooks/`, a SIBLING
        // of this file under the same pid-scoped directory - Swift Testing
        // parallelizes across `@Test`s by default, so wiping the whole
        // directory could delete another concurrently-running test's files
        // out from under it.
        func removeSqliteFiles() {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
            }
        }
        removeSqliteFiles()
        defer { removeSqliteFiles() }

        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let paneID: PaneID
        do {
            let writableWorkspace = PaneWorkspace(
                portFactory: { FakeChildProcessPort() },
                locator: Self.succeedingLocator(),
                branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
                gitService: git,
                gitPathResolver: { "/usr/bin/env" },
                derivedDataRootOverride: makeDerivedDataRootOverride(),
                spawnPermittedOverride: true
            )
            writableWorkspace.bootstrap()
            let workstream = writableWorkspace.createWorkstream(name: "M")!.id
            let fixture = try await makeActiveWorktreePane(workspace: writableWorkspace, git: git, workstream: workstream, root: root)
            paneID = fixture.paneID
            #expect(!writableWorkspace.worktrees.isReadOnly) // setup: genuinely writable so far
        }

        try sqlite3Exec(dbURL.path, "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_a_future_build');")

        let readOnlyWorkspace = PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: git,
            gitPathResolver: { "/usr/bin/env" },
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true
        )
        readOnlyWorkspace.bootstrap()

        #expect(readOnlyWorkspace.worktrees.isReadOnly) // setup precondition
        #expect(readOnlyWorkspace.worktrees.record(forPane: paneID) != nil) // setup: the row genuinely survived

        let decision = await readOnlyWorkspace.closeDecision(forPaneClosing: paneID, inWindow: readOnlyWorkspace.windows.claimWindow())

        guard case .closeAndBanner = decision else {
            Issue.record("expected .closeAndBanner for a read-only database, got \(decision)")
            return
        }
    }

    @discardableResult
    private func sqlite3Exec(_ dbPath: String, _ sql: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [dbPath, sql]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - W15: two concurrent teardowns of one worktree are refused

    /// Row 49; `teardownTasks`. Falsifying edit: delete the `guard
    /// teardownTasks[worktreeID] == nil else { return .refused(
    /// .teardownAlreadyInFlight) }` guard from `performTeardown` - two
    /// concurrent teardown requests for the identical worktree (the
    /// close-drain path racing "Retry Teardown" from the sheet) would then
    /// both run `git worktree remove` concurrently against the same
    /// directory. Fixture reachability: both calls go through the real
    /// `performTeardown` entry point via `async let`, on the real
    /// `@MainActor` executor - the SECOND call's guard check cannot run
    /// until the FIRST call has already synchronously inserted its
    /// `teardownTasks` entry and suspended on `await task.value`, so the
    /// ordering this test depends on is a genuine actor-isolation guarantee,
    /// not a race it got lucky on.
    @Test func twoConcurrentTeardownsOfOneWorktreeAreRefused() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        // The owner pane must be gone first - `performTeardown` always
        // passes `closingPaneID: nil`, so a still-live owner would refuse
        // BOTH concurrent calls with `.paneStillOpen` before either ever
        // reached row 49's `teardownAlreadyInFlight` guard at all.
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        let authorization = WorktreeTeardownCoordinator.TeardownAuthorization(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData())
        let window = try claimedWindow(workspace)

        async let first = workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: authorization, inWindow: window)
        async let second = workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: authorization, inWindow: window)
        let (firstOutcome, secondOutcome) = await (first, second)

        let outcomes = [firstOutcome, secondOutcome]
        #expect(outcomes.contains(.refused(.teardownAlreadyInFlight)), "one of the two concurrent calls must be refused")
        #expect(outcomes.contains(.removed), "the other must have actually completed the teardown")
    }

    // MARK: - W16: deleting a workstream closes panes and runs no teardown

    /// Row 35, D6. Falsifying edit: have `deleteWorkstream(id:)` pass a
    /// `WorktreeTeardownRequest` into `closePane(id:teardown:)` for a
    /// worktree-owning pane - D6 requires teardown to stay opt-in PER
    /// CLOSE, never implicit from a workstream-level action; the worktree
    /// row must be left behind, `paneId` NULL, `.active`, for the user to
    /// find later in Manage Worktrees.
    @Test func deleteWorkstreamClosesPanesAndRunsNoTeardown() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let invocationsBeforeDelete = git.invocations.count

        workspace.deleteWorkstream(id: workstream)

        #expect(!workspace.panes.contains { $0.id == fixture.paneID })
        #expect(git.invocations.count == invocationsBeforeDelete, "no git call may run as a side effect of deleting a workstream")
        // `paneId` going back to NULL is a real-GRDB `ON DELETE SET NULL`
        // guarantee (`WorktreeStoreTests` covers that against a real
        // database) - `PaneWorkspace.closePane`'s own `worktrees
        // .detachPane(id:)` call (P4a review finding 13) gives
        // `InMemoryWorktreeStore` the identical behaviour explicitly, since
        // it has no real foreign key to cascade through. What IS this
        // method's own job, and what the STATE assertion below verifies, is
        // that no teardown ever ran and the row was left `.active` exactly
        // as `deleteWorkstream` found it.
        let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
        #expect(record.state == .active)
        #expect(record.paneId == nil, "the closed pane's id must not linger on the worktree row")
    }

    // MARK: - W14: a change-count mismatch re-presents ONCE with the new count and never loops

    /// Section A.4. Pins: (1) a `.changeCountChanged` refusal during a
    /// pane-close-driven teardown presents the ONE prompt type with
    /// `changeCountMismatch` naming the NEW (just-measured) count, not the
    /// stale one the user originally confirmed; (2) driving
    /// `performTeardown(..., isReconfirmation: true)` a second time,
    /// against a worktree that is STILL dirty at a DIFFERENT count,
    /// persists the refusal and never presents a second mismatch prompt -
    /// "Final," per A.4 point 4: an unbounded re-prompt loop against a
    /// worktree a build is actively writing to is a modal trap.
    ///
    /// **Rewritten at the async-teardown-prompt slice (2026-09-11):**
    /// `WorktreeChangeCountReconfirmation`/`pendingChangeCountReconfirmation`
    /// are gone; the reconfirmation is `PaneWorkspace.teardownPrompt` with
    /// `changeCountMismatch != nil`, presented `.pending` with its probe
    /// behind it, so any assertion on its measurements must first
    /// `await awaitTeardownPromptResolution()`. The second attempt mirrors
    /// the sheet's destructive button: dismiss the prompt, then act - so
    /// `teardownPrompt == nil` afterwards is only true if the guard held
    /// (a deleted guard would present a NEW prompt naming 5).
    ///
    /// Falsifying edit: delete the `!isReconfirmation` guard in
    /// `performTeardown` - a second mismatch would then present the prompt
    /// again, looping the confirmation forever against a worktree that
    /// keeps changing under it.
    ///
    /// **This is the ISOLATION test for the guard, not its reachability
    /// test (amendment 1, AM-2).** It passes `isReconfirmation: true` by
    /// hand, which proves the guard works when given `true` and nothing
    /// about whether production ever supplies it - blind-falsifier
    /// mutation 11 (hardcode `false` at the call site) was killed only
    /// because this test supplied the argument itself. The REACHABILITY
    /// test is `AsyncTeardownPromptTests
    /// .theMismatchPromptsDecisionCarriesIsReconfirmationIntoPerformTeardown`,
    /// which takes `isReconfirmation` from
    /// `PaneWorkspace.teardownConfirmationDecision(for:authorization:)`.
    ///
    /// Fixture reachability: both teardown attempts go through the real
    /// `performTeardown` entry point with a REAL, freshly-created `.active`
    /// worktree+pane, and the mismatch itself is produced by scripting
    /// `statusPorcelain` to report a different count than the
    /// authorization claims - not by hand-setting the prompt.
    @Test func aChangeCountMismatchRePresentsOnceWithTheNewCountAndNeverLoops() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)

        // First mismatch: authorization claims 0, reality is 3.
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")
        let request = PaneWorkspace.WorktreeTeardownRequest(
            worktreeID: fixture.worktreeID,
            authorization: .init(uncommittedChangeCount: 0, allowsForce: true, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()),
            owningWindowID: try claimedWindow(workspace)
        )
        workspace.closePane(id: fixture.paneID, teardown: request)
        let fake = try port(for: workspace, paneID: fixture.paneID)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        await settleTeardowns(workspace)

        let reconfirmation = try #require(workspace.teardownPrompt)
        #expect(reconfirmation.worktreeRecord.id == fixture.worktreeID)
        #expect(reconfirmation.paneID == nil)
        #expect(reconfirmation.changeCountMismatch == .init(expectedCount: 0, foundCount: 3))
        #expect(await workspace.awaitTeardownPromptResolution(), "the reconfirmation's probe did not resolve within the ceiling")
        guard case .resolved(let probedCount, _, _) = try #require(workspace.teardownPrompt).measurements else {
            Issue.record("the reconfirmation's probe must resolve")
            return
        }
        #expect(probedCount == 3, "the reconfirmation's own probe measures the NEW count")

        // Second attempt, via the re-confirmation's own destructive button -
        // reality has changed AGAIN, to 5. Must persist and banner, but
        // must NOT present a second mismatch prompt.
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\nM d.txt\nM e.txt\n")
        workspace.dismissTeardownPrompt()
        #expect(workspace.teardownPrompt == nil, "setup: the button's dismissal genuinely cleared the prompt")
        _ = await workspace.performTeardown(
            worktreeID: fixture.worktreeID,
            authorization: .init(uncommittedChangeCount: 3, allowsForce: true, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()),
            isReconfirmation: true,
            inWindow: try claimedWindow(workspace)
        )
        // No join here on purpose: with the guard intact nothing presents
        // and no probe starts, so there is nothing to await; with the guard
        // deleted a new prompt is set synchronously inside the awaited
        // teardown task, which the assertion below sees without any join.

        #expect(workspace.teardownPrompt == nil, "a re-confirmation's OWN mismatch must never re-prompt - that is the unbounded-loop trap A.4 exists to close")
        let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
        #expect(record.teardownError != nil)
    }

    // MARK: - F11: lastTeardownFailure's clearers

    /// **Opus review finding F11.** Section A.3 reasoned explicitly that a
    /// banner which never clears trains users to ignore banners - that
    /// reasoning had no enforcement before this test: the `.removed` clear
    /// in `applyTeardownOutcomeToBanner`, its "a DIFFERENT worktree's
    /// `.removed` must not clear it" guard, and `forgetWorktreeRecord`
    /// entirely were all untested.
    ///
    /// Falsifying edit: delete the `if lastTeardownFailureWorktreeID ==
    /// worktreeID` guard in `applyTeardownOutcomeToBanner`'s `.removed`
    /// case (clearing unconditionally) - this test alone would not catch
    /// that (it clears its OWN worktree either way); see
    /// `lastTeardownFailureIsNotClearedByADifferentWorktreesSuccessfulRemoval`
    /// below for the test that does.
    @Test func lastTeardownFailureClearsOnASuccessfulRemovalOfTheSameWorktree() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)

        gitPathBox.path = nil
        let refusalOutcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))
        #expect(refusalOutcome == .refused(.gitUnavailable))
        try #require(workspace.lastTeardownFailure != nil) // setup: the banner is genuinely up

        gitPathBox.path = "/usr/bin/env"
        let removalOutcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

        #expect(removalOutcome == .removed)
        #expect(workspace.lastTeardownFailure == nil, "a successful removal of the SAME worktree must clear its own banner")
    }

    /// The negative half - a DIFFERENT worktree's success must never
    /// silently clear an unrelated, still-live failure banner. Falsifying
    /// edit: drop the `worktreeID` comparison entirely in
    /// `applyTeardownOutcomeToBanner`'s `.removed` case.
    @Test func lastTeardownFailureIsNotClearedByADifferentWorktreesSuccessfulRemoval() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixtureA = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "banner-owner")
        let fixtureB = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "banner-bystander")
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixtureA.paneID)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixtureB.paneID)

        gitPathBox.path = nil
        let refusalOutcome = await workspace.performTeardown(worktreeID: fixtureA.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))
        #expect(refusalOutcome == .refused(.gitUnavailable))
        let bannerAfterRefusal = try #require(workspace.lastTeardownFailure) // setup: the banner is genuinely up, about A

        gitPathBox.path = "/usr/bin/env"
        let removalOutcome = await workspace.performTeardown(worktreeID: fixtureB.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

        #expect(removalOutcome == .removed) // setup: B genuinely succeeded
        #expect(workspace.lastTeardownFailure == bannerAfterRefusal, "worktree B's success must never clear worktree A's still-live banner")
    }

    /// P4a amendment section A.3's other named clearer.
    @Test func forgetWorktreeRecordClearsLastTeardownFailureForThatWorktreeOnly() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixtureA = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "forget-owner")
        let fixtureB = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "forget-bystander")
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixtureA.paneID)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixtureB.paneID)

        gitPathBox.path = nil
        let refusalOutcome = await workspace.performTeardown(worktreeID: fixtureA.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))
        #expect(refusalOutcome == .refused(.gitUnavailable))
        let bannerAfterRefusal = try #require(workspace.lastTeardownFailure) // setup: the banner is genuinely up, about A

        // Forgetting an UNRELATED worktree's record must not clear it.
        workspace.forgetWorktreeRecord(id: fixtureB.worktreeID)
        // Review finding 9: without this, the assertion above would pass
        // just as well if `forgetWorktreeRecord`/`deleteRow` had silently
        // no-op'd instead of genuinely forgetting B - "the banner did not
        // change" is not evidence that anything happened at all.
        #expect(workspace.worktrees.record(id: fixtureB.worktreeID) == nil, "forgetWorktreeRecord must have actually deleted B's row")
        #expect(workspace.lastTeardownFailure == bannerAfterRefusal, "forgetting a DIFFERENT worktree's record must never clear an unrelated banner")

        // Forgetting the record the banner is ABOUT clears it.
        workspace.forgetWorktreeRecord(id: fixtureA.worktreeID)
        #expect(workspace.lastTeardownFailure == nil, "\"Forget Record\" must clear the banner it is the remedy for")
    }

    /// P4a fixes review: the sheet-initiated removal path
    /// (`prepareWorktreeTeardownPrompt(forWorktree:)` -> `performTeardown`)
    /// is a SEPARATE production entry point from the pane-close-driven one
    /// every other clearer test above exercises via
    /// `closeOwnerPaneWithoutTeardown` + a hand-built authorization - the
    /// Worktrees sheet's "Remove Worktree…" button builds its
    /// `TeardownAuthorization` from a prompt returned by
    /// `prepareWorktreeTeardownPrompt(forWorktree:)`, never by hand. Both
    /// ultimately call the same `performTeardown`, so this pins that the
    /// SHEET'S OWN construction path reaches `applyTeardownOutcomeToBanner`
    /// too, rather than assuming it because the pane-close path does.
    ///
    /// Falsifying edit: delete the `applyTeardownOutcomeToBanner` call at
    /// the end of `performTeardown` - this reddens exactly as the
    /// pane-close-driven clearer tests above would.
    @Test func sheetInitiatedRemovalReachesTheSameClearerAsThePaneCloseDrivenPath() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)

        gitPathBox.path = nil
        let refusalOutcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))
        #expect(refusalOutcome == .refused(.gitUnavailable))
        try #require(workspace.lastTeardownFailure != nil) // setup: the banner is genuinely up

        gitPathBox.path = "/usr/bin/env"
        // The row already has no owning pane (closed above), matching the
        // state the Worktrees sheet's "Remove Worktree…" button presents
        // against - `prompt.paneID` must be `nil` here, unlike every other
        // clearer test's hand-built authorization.
        let presented = try #require(await workspace.prepareWorktreeTeardownPrompt(forWorktree: fixture.worktreeID, inWindow: try claimedWindow(workspace)))
        #expect(presented.paneID == nil, "setup: a sheet-initiated prompt carries no owning pane")
        // The prompt is presented `.pending`; the authorization only exists
        // once its probe has resolved (SP-2), through the ONE gate the
        // sheet's destructive button uses.
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")
        let prompt = try #require(workspace.teardownPrompt)
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).authorization, "setup: the probe resolved and the prompt authorizes")
        workspace.dismissTeardownPrompt()
        let removalOutcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: authorization, inWindow: try claimedWindow(workspace))

        #expect(removalOutcome == .removed)
        #expect(workspace.lastTeardownFailure == nil, "the sheet-initiated removal path must reach the same clearer the pane-close path does")
    }

    /// P4a fixes review: `closeDecision(forPaneClosing:)`'s read-only
    /// branch (roughly line 1348) sets `lastTeardownFailure` directly,
    /// bypassing `applyTeardownOutcomeToBanner` entirely - so it is the ONE
    /// place that has to remember `lastTeardownFailureWorktreeID` on its
    /// own. A banner set without its companion id would be PERMANENTLY
    /// unclearable: `forgetWorktreeRecord`'s own guard
    /// (`if lastTeardownFailureWorktreeID == id`) would never match `nil`,
    /// so even the one remedy that survives a read-only database ("Forget
    /// Record") would silently fail to clear it. `isReadOnly` can only ever
    /// get MORE restrictive per R11, so this cannot be proven by later
    /// driving a `.removed` outcome on the SAME instance the way the other
    /// clearer tests do - `forgetWorktreeRecord` is the only clearer this
    /// state can ever reach, which is exactly why this test exists.
    ///
    /// Falsifying edit: delete `lastTeardownFailureWorktreeID = record.id`
    /// from `closeDecision`'s read-only branch, leaving `lastTeardownFailure`
    /// set on its own.
    @Test func aReadOnlyDatabaseBannerSetByCloseDecisionCanStillBeClearedByForgettingItsRecord() async throws {
        let dbURL = FlightdeckDatabase.defaultFileURL
        // Same isolation reasoning as
        // `aReadOnlyDatabaseNeverOffersTheDestructiveOptionAndClosesThePaneWithABanner`
        // above: touch the three sqlite files by name only, never the whole
        // `stateDirectory`.
        func removeSqliteFiles() {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
            }
        }
        removeSqliteFiles()
        defer { removeSqliteFiles() }

        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let paneID: PaneID
        let worktreeID: WorktreeID
        do {
            let writableWorkspace = PaneWorkspace(
                portFactory: { FakeChildProcessPort() },
                locator: Self.succeedingLocator(),
                branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
                gitService: git,
                gitPathResolver: { "/usr/bin/env" },
                derivedDataRootOverride: makeDerivedDataRootOverride(),
                spawnPermittedOverride: true
            )
            writableWorkspace.bootstrap()
            let workstream = writableWorkspace.createWorkstream(name: "M")!.id
            let fixture = try await makeActiveWorktreePane(workspace: writableWorkspace, git: git, workstream: workstream, root: root)
            paneID = fixture.paneID
            worktreeID = fixture.worktreeID
            #expect(!writableWorkspace.worktrees.isReadOnly) // setup: genuinely writable so far
        }

        try sqlite3Exec(dbURL.path, "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_a_future_build');")

        let readOnlyWorkspace = PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: git,
            gitPathResolver: { "/usr/bin/env" },
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true
        )
        readOnlyWorkspace.bootstrap()
        #expect(readOnlyWorkspace.worktrees.isReadOnly) // setup precondition

        let decision = await readOnlyWorkspace.closeDecision(forPaneClosing: paneID, inWindow: readOnlyWorkspace.windows.claimWindow())
        guard case .closeAndBanner = decision else {
            Issue.record("setup: expected .closeAndBanner for a read-only database, got \(decision)")
            return
        }
        try #require(readOnlyWorkspace.lastTeardownFailure != nil) // setup: the banner is genuinely up

        readOnlyWorkspace.forgetWorktreeRecord(id: worktreeID)

        #expect(readOnlyWorkspace.lastTeardownFailure == nil, "closeDecision's read-only branch must set lastTeardownFailureWorktreeID too, or this banner can never be cleared")
    }

    // MARK: - Smaller: ScriptedGitWorktreeService.onRemove had no caller

    /// `onRemove` existed in `ScriptedGitWorktreeService` with nothing
    /// exercising it. Its own doc comment states the point: proving row
    /// state AT THE INSTANT `git worktree remove` runs - the removal-side
    /// mirror of W1's "the row exists before `git worktree add` runs."
    ///
    /// Falsifying edit: reorder `runSteps` so `worktrees.updateState(...,
    /// state: .tearingDown, ...)` runs AFTER `gitService.remove(...)`
    /// instead of before - this reddens, observing `.active` instead of
    /// `.tearingDown` at call time.
    @Test func theRowIsAlreadyTearingDownAndNotYetFlaggedGitRemovedWhenGitWorktreeRemoveRuns() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)

        var stateAtRemoveTime: WorktreeState?
        var gitRemovedAtRemoveTime: Bool?
        git.onRemove = {
            let record = workspace.worktrees.record(id: fixture.worktreeID)
            stateAtRemoveTime = record?.state
            gitRemovedAtRemoveTime = record?.gitRemoved
        }

        let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

        #expect(outcome == .removed)
        #expect(stateAtRemoveTime == .tearingDown, "the row must already be .tearingDown before git worktree remove ever runs")
        #expect(gitRemovedAtRemoveTime == false, "gitRemoved must not flip true until AFTER git worktree remove actually succeeds")
    }

    // MARK: - UX-defect fix: PaneWorkspace.worktreeSheetNotice

    /// A refusal reaching `lastTeardownFailure` shows in the WINDOW, behind
    /// `WorktreesSheet` - invisible to a user who is already looking at the
    /// sheet. `worktreeSheetNotice` is the second, sheet-scoped surface for
    /// the identical event.
    ///
    /// Falsifying edit: delete the `applyTeardownOutcomeToSheetNotice(...)`
    /// call inside `performTeardown` (either of its two call sites, but
    /// this test exercises the ordinary one that runs after `await
    /// task.value`).
    @Test func sheetInitiatedRefusalSetsTheSheetNoticeNamingTheRightWorktree() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        gitPathBox.path = nil

        let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

        #expect(outcome == .refused(.gitUnavailable)) // setup precondition
        let notice = try #require(workspace.worktreeSheetNotice, "a refusal from the sheet path must set the sheet's own prominent notice")
        #expect(notice.worktreeID == fixture.worktreeID, "the notice must name the worktree that was actually refused")
        #expect(notice.kind == .refused(message: WorktreeTeardownCoordinator.TeardownRefusal.gitUnavailable.persistedMessage), "the notice must carry TeardownRefusal.persistedMessage verbatim, not a second copy of that text")
    }

    /// The positive counterpart: a genuinely successful removal must never
    /// leave a refusal-shaped notice behind - "nothing visibly happened"
    /// was the defect underneath BOTH the missed refusal and the
    /// unconfirmed success, so this pins the success half explicitly rather
    /// than only inferring it from the refusal test above.
    ///
    /// Falsifying edit: change `applyTeardownOutcomeToSheetNotice`'s
    /// `case .removed:` branch to construct `kind: .refused(message: ...)`
    /// instead of `kind: .removed`.
    @Test func aSuccessfulRemovalSetsASuccessNoticeNeverARefusalOne() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream) = makeWorkspace(git: git)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)

        let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

        #expect(outcome == .removed) // setup precondition
        let notice = try #require(workspace.worktreeSheetNotice)
        #expect(notice.worktreeID == fixture.worktreeID)
        #expect(notice.kind == .removed, "a successful removal must never produce a refusal-shaped notice")
    }

    /// "It clears when dismissed" - `dismissWorktreeSheetNotice()` is the
    /// sheet's own dismiss, independent of `lastTeardownFailure`'s clearers.
    /// Falsifying edit: make `dismissWorktreeSheetNotice()` a no-op.
    @Test func dismissingTheSheetNoticeClearsIt() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        gitPathBox.path = nil
        _ = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))
        try #require(workspace.worktreeSheetNotice != nil) // setup: the notice is genuinely up

        workspace.dismissWorktreeSheetNotice()

        #expect(workspace.worktreeSheetNotice == nil)
    }

    /// "It clears ... when a later attempt succeeds" - a second, successful
    /// attempt against the SAME worktree must replace the earlier refusal
    /// notice, not merely leave it standing alongside a success the user
    /// would then have to reconcile by hand.
    ///
    /// Falsifying edit: same as `aSuccessfulRemovalSetsASuccessNoticeNeverARefusalOne`
    /// above - either falsification reddens this test too, since it is the
    /// SAME `applyTeardownOutcomeToSheetNotice` write, just observed after
    /// a prior refusal rather than from a clean start.
    @Test func aLaterSuccessfulAttemptReplacesAPriorRefusalNotice() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)

        gitPathBox.path = nil
        let refusalOutcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))
        #expect(refusalOutcome == .refused(.gitUnavailable))
        guard case .refused = try #require(workspace.worktreeSheetNotice).kind else {
            Issue.record("setup: expected a refusal-shaped notice")
            return
        }

        gitPathBox.path = "/usr/bin/env"
        let removalOutcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: false, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptyDerivedData()), inWindow: try claimedWindow(workspace))

        #expect(removalOutcome == .removed)
        #expect(workspace.worktreeSheetNotice?.kind == .removed, "a later successful attempt must replace the earlier refusal notice")
    }

    /// "It works for retryTeardown/'Resume Teardown' as well as 'Remove
    /// Worktree…'" - `resume(...)` shares `runPrechecks` with `tearDown(...)`,
    /// so the identical `.gitUnavailable` refusal is reachable through
    /// `retryTeardown`, not only `performTeardown`.
    ///
    /// Falsifying edit: delete the `applyTeardownOutcomeToSheetNotice(...)`
    /// call inside `retryTeardown`.
    @Test func retryTeardownAlsoReachesTheSheetNotice() async throws {
        let root = makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        gitPathBox.path = nil

        let outcome = await workspace.retryTeardown(worktreeID: fixture.worktreeID)

        #expect(outcome == .refused(.gitUnavailable)) // setup precondition
        let notice = try #require(workspace.worktreeSheetNotice, "\"Resume Teardown\" must reach the sheet notice too, not only \"Remove Worktree…\"")
        #expect(notice.worktreeID == fixture.worktreeID)
        #expect(notice.kind == .refused(message: WorktreeTeardownCoordinator.TeardownRefusal.gitUnavailable.persistedMessage))
    }

    /// **F5 (P4b-1 review).** `retryTeardown` used to run its
    /// post-processing (log, banner, sheet notice) AFTER `await task.value`
    /// returned rather than inside the tracked task's own closure - the
    /// identical shape commit `3663056` fixed for `performTeardown`, not
    /// applied here. Drives `retryTeardown` the same FIRE-AND-FORGET way
    /// `WorktreesSheet.retryTeardown(_:)` actually calls it (`Task { await
    /// workspace.retryTeardown(...) }`, never awaited directly by the
    /// caller that started it), so a concurrent `awaitTeardownsForTesting()`
    /// - the same helper `settleTeardowns` above already leans on - is what
    /// has to observe the post-processing, not this test's own direct
    /// `await`.
    ///
    /// **What this does and does not prove**: `settleTeardowns`'s
    /// multi-yield loop gives the scheduler many chances to interleave
    /// either way, so this is a strong regression signal, not a
    /// scheduler-level proof the way `PaneWorkspaceDiskCleanupWiringTests`'
    /// `MainActorPingCounter` tests are for main-actor starvation - Swift
    /// does not document a resumption order between multiple awaiters of
    /// one completed `Task`, which is exactly the underlying race
    /// `3663056`'s own commit message names.
    ///
    /// Falsifying edit: move `applyTeardownOutcomeToBanner`/
    /// `applyTeardownOutcomeToSheetNotice`/the refusal log line back OUTSIDE
    /// the tracked `task`'s closure in `retryTeardown`, after `await
    /// task.value`.
    @Test func retryTeardownsPostProcessingIsVisibleOnceAwaitTeardownsForTestingReturnsEvenFireAndForget() async throws {
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, _) = makeWorkspace(git: git, gitPathResolver: { gitPathBox.path })
        gitPathBox.path = nil // row 24: retryTeardown's own resume(...) refuses .gitUnavailable

        let record = workspace.worktrees.insert(WorktreeRecord(repoPath: "/tmp/repo", worktreePath: "/tmp/repo-worktrees/feature", branch: "feature", state: .tearingDown, gitRemoved: true))
        let worktreeID = try #require(record?.id, "setup: insert failed")

        // Fire-and-forget, mirroring WorktreesSheet.retryTeardown(_:)'s own
        // `Task { _ = await workspace.retryTeardown(...) }` - this test
        // never awaits the outcome directly.
        Task { _ = await workspace.retryTeardown(worktreeID: worktreeID) }
        await settleTeardowns(workspace)

        let notice = try #require(workspace.worktreeSheetNotice, "post-processing must be visible once awaitTeardownsForTesting() returns, even when retryTeardown was started fire-and-forget")
        #expect(notice.worktreeID == worktreeID)
        #expect(notice.kind == .refused(message: WorktreeTeardownCoordinator.TeardownRefusal.gitUnavailable.persistedMessage))
    }
}
