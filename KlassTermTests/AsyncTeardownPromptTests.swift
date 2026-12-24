import AppKit
import Foundation
import os
import Testing
@testable import KlassTerm

/// A test-owned gate installed on `ScriptedGitWorktreeService.onStatusPorcelain`
/// (awaited as the FIRST line of `statusPorcelain`, before the invocation
/// is logged). Parks exactly the `parkedCallIndex`-th `git status
/// --porcelain` call (counting only calls for `onlyFolderPath` when one is
/// given) until `release()` - every other call passes straight through.
/// The folder filter exists because the coordinator's own precheck read
/// and a probe's read are otherwise indistinguishable: a gate that parked
/// the precheck would wedge the tracked teardown task a test is awaiting,
/// which is exactly what happened on the first run of row T24 against the
/// stub. Because the gate closure runs INSIDE the calling task, the
/// `Task.isCancelled` it reads after resuming is THAT task's flag: the only
/// way a test can observe that a superseded probe was genuinely cancelled
/// (rows T10/T11/T12/T24) rather than merely having its result dropped.
///
/// **Never awaits "parked" unboundedly.** `awaitParked` yields a bounded
/// number of times and returns whether the probe reached the gate, so a
/// stub that starts no probe reddens on a premise assertion instead of
/// wedging the suite (the profile's hang tripwire is a last resort, not a
/// fixture strategy).
@MainActor
private final class StatusPorcelainGate {
    private let parkedCallIndex: Int
    private let onlyFolderPath: String?
    private(set) var callCount = 0
    private(set) var isParked = false
    private var parked: CheckedContinuation<Void, Never>?
    /// `Task.isCancelled` as read by the parked caller immediately after
    /// `release()` resumed it; `nil` until then.
    private(set) var cancellationObservedAfterRelease: Bool?

    init(parkingCall parkedCallIndex: Int = 1, onlyFolderPath: String? = nil) {
        self.parkedCallIndex = parkedCallIndex
        self.onlyFolderPath = onlyFolderPath
    }

    func install(on git: ScriptedGitWorktreeService) {
        git.onStatusPorcelain = { [self] folderPath in
            if let onlyFolderPath, folderPath != onlyFolderPath { return }
            callCount += 1
            guard callCount == parkedCallIndex else { return }
            isParked = true
            await withCheckedContinuation { continuation in
                parked = continuation
            }
            cancellationObservedAfterRelease = Task.isCancelled
        }
    }

    /// The probe `presentTeardownPrompt` starts is a main-actor `Task`
    /// queued behind the caller; one `Task.yield()` from the test hands it
    /// its first turn, and it runs synchronously to the gate (there is no
    /// earlier suspension point). Bounded anyway.
    func awaitParked(maxYields: Int = 32) async -> Bool {
        for _ in 0..<maxYields where !isParked {
            await Task.yield()
        }
        return isParked
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}

/// The async teardown prompt (2026-09-11 ship run, following P4b-1): the
/// sheet appears IMMEDIATELY with `TeardownMeasurements.pending`, the git
/// status read and the DerivedData freeze run behind it as a cancellable
/// probe, and the result lands on the prompt only if it is still the same
/// prompt. Recovery matrix rows T1-T24, driven end to end through
/// `PaneWorkspace` (`presentTeardownPrompt`/`dismissTeardownPrompt`/
/// `prepareWorktreeTeardownPrompt`/`closeDecision`/`performTeardown`/
/// `terminateAllForApplicationQuit`), never through the pure view
/// functions (`WorktreeTeardownConfirmationLabelTests` covers those).
///
/// Fixtures are copies of `PaneWorkspaceWorktreeWiringTests`' private ones
/// (that file's own header records why they cannot be shared): the
/// in-memory `PaneWorkspace.init` branch, a scripted `git`, a real temp
/// directory the scripted `git worktree add` "creates", and a scratch
/// `derivedDataRootOverride` so no fixture can ever reach the developer's
/// real `~/Library/Developer/Xcode/DerivedData`.
@MainActor
@Suite("Async teardown prompt", .serialized)
struct AsyncTeardownPromptTests {

    // MARK: - Fixtures

    /// No force-unwrap and no `try!` anywhere in this file: a fixture
    /// failure is a thrown `#require`, never a killed test host.
    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.async-teardown-prompt-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeTempRoot() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("klassterm-async-teardown-prompt-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// `derivedDataRoot` is NOT created here: an absent root is the
    /// ordinary "never opened this worktree in Xcode" case (row T3). Tests
    /// that need a readable root create it themselves.
    private func makeWorkspace(
        git: ScriptedGitWorktreeService,
        root: URL,
        gitPathResolver: @escaping () -> String? = { "/usr/bin/env" },
        quitDrainDuration: TimeInterval = 1.5
    ) throws -> (workspace: PaneWorkspace, workstream: WorkstreamID, derivedDataRoot: URL) {
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            worktreeStore: InMemoryWorktreeStore(),
            portFactory: { FakeChildProcessPort() },
            locator: try Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: git,
            gitPathResolver: gitPathResolver,
            derivedDataRootOverride: derivedDataRoot,
            spawnPermittedOverride: true,
            quitDrainDuration: quitDrainDuration,
            windowStore: FakeWindowStore()
        )
        let workstream = try #require(workspace.createWorkstream(name: "M")).id
        // See `PaneWorkspaceWorktreeWiringTests.makeWorkspace`: without a
        // geometry broadcast no session ever leaves `.idle`, and
        // `simulateTermination(generation: 1, ...)` matches nothing. P5.3:
        // geometry is per window, so one claimed window hosts the
        // workstream and receives the broadcast.
        let window = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        return (workspace, workstream, derivedDataRoot)
    }

    private func makeSourceProject(in root: URL, git: ScriptedGitWorktreeService) throws -> ProjectRecord {
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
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

    private struct TestSetupFailure: Error {}

    /// A genuine `.active` worktree row with a live, attached pane, reached
    /// through `createWorktreePane` exactly as production reaches it.
    /// `git.onAdd` creates the REAL target directory (the scripted service
    /// never touches the filesystem), so the stored `worktreePath` is the
    /// canonical, existing path every later step resolves.
    @discardableResult
    private func makeActiveWorktreePane(
        workspace: PaneWorkspace,
        git: ScriptedGitWorktreeService,
        workstream: WorkstreamID,
        root: URL,
        branch: String = "feature"
    ) async throws -> (paneID: PaneID, worktreeID: WorktreeID, record: WorktreeRecord) {
        let sourceProject = try makeSourceProject(in: root, git: git)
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
            // Amendment 2: `cli` is required, not defaulted. Nothing in
            // this suite asserts anything about the pane's CLI, so this is
            // compile-only churn and no expected value moves.
            cli: .claude
        )
        git.onAdd = nil
        guard case .opened(let paneID) = outcome, let record = workspace.worktrees.record(forPane: paneID) else {
            Issue.record("setup: createWorktreePane did not reach .opened, got \(outcome)")
            throw TestSetupFailure()
        }
        return (paneID, record.id, record)
    }

    /// Closes the worktree's owning pane with no teardown attached and
    /// confirms its termination - the state a sheet-initiated (`paneID ==
    /// nil`) prompt is presented against.
    private func closeOwnerPaneWithoutTeardown(workspace: PaneWorkspace, paneID: PaneID) throws {
        let fake = try port(for: workspace, paneID: paneID)
        workspace.closePane(id: paneID)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
    }

    /// Same bounded loop as the wiring suite's helper of the same name.
    private func settleTeardowns(_ workspace: PaneWorkspace) async {
        for _ in 0..<8 {
            await Task.yield()
            await workspace.awaitTeardownsForTesting()
        }
    }

    /// One DerivedData candidate under `derivedDataRoot` whose `info.plist`
    /// names `<worktreePath>/KlassTerm.xcodeproj` as its `WorkspacePath` -
    /// the FILE, never the directory (the P4b-1 manual pass confirmed that
    /// is the shape Xcode writes). Returns the bytes written under the
    /// candidate, for `totalSizeBytes` provenance.
    @discardableResult
    private func writeMatchingCandidate(named name: String, derivedDataRoot: URL, worktreePath: String, payloadBytes: Int = 5) throws -> (candidate: URL, bytesWritten: Int) {
        let candidate = derivedDataRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        let plistData = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": worktreePath + "/KlassTerm.xcodeproj"], format: .xml, options: 0)
        try plistData.write(to: candidate.appendingPathComponent("info.plist"))
        let payload = Data(repeating: 0x78, count: payloadBytes)
        try payload.write(to: candidate.appendingPathComponent("payload.bin"))
        return (candidate, plistData.count + payload.count)
    }

    /// A mutable box for `gitPathResolver`'s return value, same as the
    /// wiring suite's - lets a test flip "git is available" to "git just
    /// disappeared" partway through, on the SAME workspace instance.
    private final class GitPathBox {
        var path: String?
        init(path: String?) { self.path = path }
    }

    private func statusReads(_ git: ScriptedGitWorktreeService) -> [ScriptedGitWorktreeService.Invocation] {
        git.invocations.filter { $0.subcommand == "status" }
    }

    private func destructiveInvocations(_ git: ScriptedGitWorktreeService) -> [ScriptedGitWorktreeService.Invocation] {
        git.invocations.filter { $0.arguments.contains("remove") || $0.arguments.contains("prune") || $0.subcommand == "branch" }
    }

    // MARK: - T1: the prompt is presented synchronously, pending, before any git read

    /// **Row T1.** `presentTeardownPrompt` sets `teardownPrompt` before it
    /// returns - one main-actor turn, no `await` - with `measurements ==
    /// .pending`, and the probe it starts has not read git by the time the
    /// prompt is visible (the gate parks it BEFORE the invocation is
    /// logged). Falsifying edit: await the git status read inside
    /// `presentTeardownPrompt` before assigning `teardownPrompt` (the
    /// P4b-1 `buildTeardownPrompt` shape) - the prompt is then `.resolved`
    /// on return and the status read is already in the log.
    @Test func presentingIsSynchronousAndPendingWithTheProbeBehindIt() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gate = StatusPorcelainGate()
        gate.install(on: git)
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let statusReadsBefore = statusReads(git).count

        let presented = workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))

        let visible = try #require(workspace.teardownPrompt, "the prompt must be visible the instant presentTeardownPrompt returns")
        #expect(visible.id == presented.id)
        #expect(visible.paneID == fixture.paneID)
        #expect(visible.worktreeRecord.id == fixture.worktreeID)
        #expect(visible.changeCountMismatch == nil)
        #expect(visible.measurements == .pending)
        #expect(statusReads(git).count == statusReadsBefore, "no git read may complete before the prompt is visible")

        // Positive half: the probe genuinely started and parked at the gate.
        #expect(await gate.awaitParked(), "the probe never reached the git status gate - was a probe started at all?")
        #expect(statusReads(git).count == statusReadsBefore, "the gate sits BEFORE the invocation log, so parking must leave the log untouched")
        gate.release()
        #expect(await workspace.awaitTeardownPromptResolution(), "the released probe did not resolve the prompt within the ceiling")
        #expect(statusReads(git).count == statusReadsBefore + 1)
    }

    // MARK: - AM-7: the completion counter is every probe's final act

    /// **AM-7.** `completedTeardownProbeCountForTesting` advances by
    /// exactly one for a probe that resolved its prompt, and by exactly one
    /// for a probe that was cancelled mid-flight and later released - the
    /// cancelled probe is untracked, so this counter is the only thing a
    /// test can join on. The resolved half is asserted immediately after
    /// the resolution poll returns with no further await: the write-back,
    /// the `teardownProbeTasks` removal, and the increment run in ONE
    /// main-actor turn of the probe's task, so no other main-actor code
    /// can observe the prompt resolved but the counter stale. Falsifying
    /// edits: delete the increment (both halves red); make it conditional
    /// on `!Task.isCancelled` or on the write-back having happened (the
    /// cancelled half red). The third case the doc names, a probe whose
    /// write-back the id guard refused, is unreachable by any fixture
    /// today (see `aFirstProbesResultNeverLandsOnASecondPrompt`'s SP-5
    /// note) and is not asserted.
    @Test func everyProbeIncrementsTheCompletionCounterAsItsFinalAct() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let before = workspace.completedTeardownProbeCountForTesting

        // Resolved half.
        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "premise: the probe resolved")
        #expect(workspace.completedTeardownProbeCountForTesting == before + 1, "a resolved probe must have counted itself by the time its resolution is observable")

        // Cancelled half: park, dismiss, release.
        let gate = StatusPorcelainGate()
        gate.install(on: git)
        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await gate.awaitParked(), "premise: the second probe is parked")
        workspace.dismissTeardownPrompt()
        #expect(workspace.completedTeardownProbeCountForTesting == before + 1, "premise: a parked probe has not completed yet")
        gate.release()
        #expect(await workspace.awaitTeardownProbeCompletions(atLeast: before + 2), "the cancelled probe never counted itself within the ceiling")
        #expect(gate.cancellationObservedAfterRelease == true, "premise: it was genuinely cancelled, not merely dropped")
        #expect(workspace.completedTeardownProbeCountForTesting == before + 2)
    }

    // MARK: - T2: the probe resolves with the measured count and the frozen DerivedData set

    /// **Row T2.** Root readable, one matching candidate, two porcelain
    /// lines: the probe writes `.resolved(2, measured: true, derivedData:
    /// one match, rootWasReadable, exact byte total, not a lower bound)`
    /// back onto the SAME prompt. Provenance: the count is the two `M`
    /// lines scripted below; the byte total is `info.plist` bytes as
    /// serialised plus the 5-byte payload, both written by this test.
    /// Falsifying edits: never write back (stays `.pending`); write back
    /// with `computeSizes: false` (size 0); freeze against
    /// `record.repoPath` instead of `record.worktreePath` (zero matches).
    @Test func theProbeResolvesTheCountAndTheFrozenMatchSetOntoTheSamePrompt() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let written = try writeMatchingCandidate(named: "KlassTerm-aaa", derivedDataRoot: derivedDataRoot, worktreePath: fixture.record.worktreePath)
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\n")

        let presented = workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        #expect(prompt.id == presented.id, "resolution must land on the prompt that was presented, not replace it")
        guard case .resolved(let count, let measured, let derivedData) = prompt.measurements else {
            Issue.record("expected .resolved after the probe completed, got \(prompt.measurements)")
            return
        }
        #expect(count == 2)
        #expect(measured == true)
        #expect(derivedData.rootWasReadable == true)
        #expect(derivedData.matches.map(\.canonicalCandidatePath) == [try CanonicalPathGuard.canonical(written.candidate.path)])
        #expect(derivedData.worktreePath == fixture.record.worktreePath)
        #expect(derivedData.totalSizeBytes == Int64(written.bytesWritten))
        #expect(derivedData.totalSizeIsLowerBound == false)
        // The status read was against the worktree, not the source repo.
        #expect(statusReads(git).last?.folderPath == fixture.record.worktreePath)
    }

    // MARK: - T3 / T4: an absent or unreadable root resolves as "could not inspect", never silence

    /// **Row T3.** The DerivedData root does not exist (the fixture never
    /// creates it): the probe resolves with `rootWasReadable == false` and
    /// the rendered message says "could not inspect" - NOT silence, which
    /// is reserved for a readable root with zero matches (row T5). The
    /// brief claimed absence gave silence; `DerivedDataSweeper.candidates`
    /// returns `([], false)` on ANY enumeration failure, absent or
    /// unreadable alike. Falsifying edit: have the probe substitute an
    /// empty `rootWasReadable: true` set when `freeze` reports the root
    /// unreadable.
    @Test func anAbsentRootResolvesAsCouldNotInspectAndTheButtonsEnable() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        #expect(!FileManager.default.fileExists(atPath: derivedDataRoot.path), "premise: the root is genuinely absent")

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(_, _, let derivedData) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(derivedData.rootWasReadable == false)
        #expect(derivedData.matches.isEmpty)
        let text = WorktreeTeardownConfirmation.message(for: prompt)
        #expect(text.contains("could not inspect"))
        #expect(!text.contains("0 Xcode"))
        #expect(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).isEnabled == true)
    }

    /// **Row T4.** The root EXISTS but cannot be enumerated (mode 000) -
    /// same resolution as row T3 by construction. Fixture: the directory
    /// is created and then stripped of every permission bit; restored in
    /// `defer` so the temp tree can be cleaned up. (Would not hold when
    /// run as root, which bypasses permission checks; the build host runs
    /// tests as an ordinary user.) Falsifying edit: same as row T3.
    @Test func anUnreadableRootResolvesAsCouldNotInspect() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try FileManager.default.createDirectory(at: derivedDataRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: derivedDataRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: derivedDataRoot.path) }
        #expect(FileManager.default.fileExists(atPath: derivedDataRoot.path), "premise: the root exists")
        #expect(!FileManager.default.isReadableFile(atPath: derivedDataRoot.path), "premise: the root is unreadable to this process")

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(_, _, let derivedData) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(derivedData.rootWasReadable == false)
        #expect(WorktreeTeardownConfirmation.message(for: prompt).contains("could not inspect"))
    }

    // MARK: - T5: readable root, zero matches - buttons enable, no sentence

    /// **Row T5.** An existing, readable, EMPTY root: the probe resolves
    /// `rootWasReadable: true` with no matches, the message carries no
    /// DerivedData sentence at all (never "0 folders"), and the buttons
    /// enable. Falsifying edit: report `rootWasReadable: false` for an
    /// empty root (the message then wrongly says "could not inspect").
    @Test func aReadableRootWithNoMatchesEnablesTheButtonsAndSaysNothingAboutDerivedData() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try FileManager.default.createDirectory(at: derivedDataRoot, withIntermediateDirectories: true)

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(_, _, let derivedData) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(derivedData.rootWasReadable == true)
        #expect(derivedData.matches.isEmpty)
        #expect(!WorktreeTeardownConfirmation.message(for: prompt).contains("DerivedData"))
        #expect(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).isEnabled == true)
    }

    // MARK: - T6: git timed out / no git at all - resolves unmeasured, allows force

    /// **Row T6, the timed-out half.** The probe resolves with
    /// `uncommittedChangeCountWasMeasured == false` and a placeholder count
    /// of 0; the rendered message says git status could not be read, the
    /// destructive label says the count could not be measured, and the
    /// authorization `allowsForce`. Falsifying edit: treat `.timedOut` as
    /// a measured zero in the probe.
    @Test func aTimedOutStatusReadResolvesUnmeasuredAndAllowsForce() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        git.statusPorcelainResult = .timedOut

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(let count, let measured, _) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(measured == false)
        #expect(count == 0)
        #expect(WorktreeTeardownConfirmation.message(for: prompt).contains("could not read this worktree's current git status"))
        #expect(WorktreeTeardownConfirmation.destructiveLabel(for: prompt).contains("could not be measured"))
        let actions = WorktreeTeardownConfirmation.actions(for: prompt, now: Date())
        #expect(actions.isEnabled == true)
        #expect(actions.authorization?.allowsForce == true)
    }

    /// **Row T6, the no-git half (row 24).** `gitPathResolver` returns
    /// `nil`: the probe never calls `statusPorcelain` at all and resolves
    /// unmeasured. Falsifying edit: treat a `nil` git path as a measured
    /// zero.
    @Test func noGitExecutableResolvesUnmeasuredWithoutCallingGit() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gitPathBox = GitPathBox(path: "/usr/bin/env")
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root, gitPathResolver: { gitPathBox.path })
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        // Flip git away AFTER creation (creation itself needs it), on the
        // SAME workspace - "git just disappeared", not "never had git".
        gitPathBox.path = nil
        let statusReadsBefore = statusReads(git).count

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(let count, let measured, _) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(measured == false)
        #expect(count == 0)
        #expect(statusReads(git).count == statusReadsBefore, "no git path resolved, so no status read may run")
        #expect(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).authorization?.allowsForce == true)
    }

    // MARK: - T10 / SP-4: Cancel while the probe is in flight

    /// **Row T10 / SP-4.** Cancel while the probe is parked: the prompt
    /// clears, the probe is CANCELLED (observed as `Task.isCancelled` from
    /// inside the probe once the gate releases it), and NOTHING else
    /// changes - the pane stays open, no teardown is recorded, the row
    /// stays `.active`, no destructive git ran. The cancelled probe's
    /// completion is joined through `completedTeardownProbeCountForTesting`
    /// (AM-7), never a bare await that could hang. Stated honestly (plan section 8.2): the
    /// "late completion did not mutate the dismissed prompt" half is
    /// unobservable by construction (`teardownPrompt?.measurements = ...`
    /// on `nil` is a no-op with or without the id guard), so it is NOT
    /// asserted here; row T11 covers the write-back guard. Falsifying
    /// edits: drop `cancel()` from `dismissTeardownPrompt()`
    /// (`cancellationObservedAfterRelease` reads `false`); add a
    /// `closePane`/`performTeardown` call to it (the pane count or the
    /// git log changes).
    @Test func cancellingWhileTheProbeIsInFlightCancelsTheProbeAndMutatesNothingElse() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gate = StatusPorcelainGate()
        gate.install(on: git)
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let panesBefore = workspace.panes.map(\.id)
        let invocationsBefore = git.invocations.count
        let completionsBefore = workspace.completedTeardownProbeCountForTesting

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await gate.awaitParked(), "premise: the probe is parked mid-flight")

        workspace.dismissTeardownPrompt()

        #expect(workspace.teardownPrompt == nil)
        gate.release()
        // AM-7: a cancelled probe is untracked and its prompt is gone, so
        // the completion counter is its only join.
        #expect(await workspace.awaitTeardownProbeCompletions(atLeast: completionsBefore + 1), "the cancelled probe never completed within the ceiling")
        #expect(gate.cancellationObservedAfterRelease == true, "the parked probe must observe its own cancellation once released")
        #expect(workspace.teardownPrompt == nil)
        #expect(workspace.panes.map(\.id) == panesBefore, "Cancel must not close the pane")
        #expect(workspace.closingPaneIDsForTesting.isEmpty)
        #expect(workspace.pendingTeardownWorktreeIDsForTesting.isEmpty, "Cancel must not record a teardown")
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.state == .active)
        #expect(destructiveInvocations(git).isEmpty, "Cancel must never run remove/prune/branch delete")
        // The cancelled probe's own status read (after release) is the only
        // git call permitted to appear.
        #expect(git.invocations.count <= invocationsBefore + 1)
    }

    // MARK: - T11 / SP-5: a second prompt while the first probe is in flight

    /// **Row T11 / SP-5, the discriminating race row.** Prompt A's probe
    /// parks at the gate; prompt B (a DIFFERENT worktree) is presented,
    /// which cancels A's probe and replaces the prompt; B's probe runs
    /// through freely (only the first status call is parked) and resolves
    /// B; then A's gate opens and A's probe completes. A's result must
    /// never land on B: the final measurements carry B's worktree path in
    /// their frozen set, never A's, which only A's probe could have
    /// produced. Both worktrees are scripted to 2 changes so the path,
    /// not the count, is the discriminator.
    ///
    /// **Isolation caveat, recorded rather than hidden:** two guards drop
    /// A's write-back - `!Task.isCancelled` (A was cancelled by B's
    /// presentation) and the `teardownPrompt?.id == promptID` check (SP-5).
    /// Because `presentTeardownPrompt` always cancels the outgoing probe,
    /// deleting the id guard ALONE leaves this test green; the falsifying
    /// edit that isolates the id guard is "delete the id guard AND the
    /// cancellation check in the write-back" (or "stop cancelling in
    /// `presentTeardownPrompt` and delete the id guard"). The plan's
    /// single-edit falsifier for SP-5 is not isolable by any fixture while
    /// both guards exist.
    ///
    /// **AM-8, for the next falsifier report:** the id guard is a REDUNDANT
    /// SECOND GUARD (the fourth enforcement kind). A single-edit mutation
    /// deleting the id half alone is EXPECTED TO SURVIVE this test and is
    /// NOT a coverage gap; only the compound edit named above reddens it.
    /// Separately, row T11's own REACHABILITY in the app is UNVERIFIED as
    /// of amendment 1: presenting a second prompt while one is up needs a
    /// menu key equivalent delivered through a window-modal sheet, which
    /// no unit fixture can drive; the requirement stands regardless.
    @Test func aFirstProbesResultNeverLandsOnASecondPrompt() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gate = StatusPorcelainGate(parkingCall: 1)
        gate.install(on: git)
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let a = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "alpha")
        let b = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "beta")
        try #require(a.record.worktreePath != b.record.worktreePath, "premise: the two frozen sets must be distinguishable by path")
        try writeMatchingCandidate(named: "KlassTerm-alpha", derivedDataRoot: derivedDataRoot, worktreePath: a.record.worktreePath)
        try writeMatchingCandidate(named: "KlassTerm-beta", derivedDataRoot: derivedDataRoot, worktreePath: b.record.worktreePath)
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\n")
        let completionsBefore = workspace.completedTeardownProbeCountForTesting

        let promptA = workspace.presentTeardownPrompt(paneID: a.paneID, record: a.record, inWindow: try claimedWindow(workspace))
        #expect(await gate.awaitParked(), "premise: A's probe is parked")

        let promptB = workspace.presentTeardownPrompt(paneID: b.paneID, record: b.record, inWindow: try claimedWindow(workspace))
        try #require(promptA.id != promptB.id)
        #expect(workspace.teardownPrompt?.id == promptB.id, "presenting B replaces A")
        #expect(workspace.teardownPrompt?.measurements == .pending)

        #expect(await workspace.awaitTeardownPromptResolution(), "B's probe did not resolve within the ceiling")
        let resolvedB = try #require(workspace.teardownPrompt)
        #expect(resolvedB.id == promptB.id)
        guard case .resolved(_, _, let bSet) = resolvedB.measurements else {
            Issue.record("premise: B's probe should have resolved B while A stayed parked, got \(resolvedB.measurements)")
            return
        }
        #expect(bSet.worktreePath == b.record.worktreePath)

        // Now let A's probe finish. Its result belongs to nobody. AM-7:
        // A is cancelled and untracked, so the completion counter (A's
        // and B's, two probes) is the only join.
        gate.release()
        #expect(await workspace.awaitTeardownProbeCompletions(atLeast: completionsBefore + 2), "A's cancelled probe never completed within the ceiling")
        #expect(gate.cancellationObservedAfterRelease == true, "A's probe must have been cancelled by B's presentation")
        let final = try #require(workspace.teardownPrompt)
        #expect(final.id == promptB.id)
        guard case .resolved(let count, _, let finalSet) = final.measurements else {
            Issue.record("B must stay resolved, got \(final.measurements)")
            return
        }
        #expect(count == 2)
        #expect(finalSet.worktreePath == b.record.worktreePath, "A's late result landed on B")
        #expect(finalSet.matches.map(\.candidate.lastPathComponent) == ["KlassTerm-beta"])
    }

    // MARK: - Scoped programmatic dismissal: a stale dismissal never clears a newer prompt

    /// **Pins a guard against an interleaving whose reachability is
    /// UNVERIFIED - this is not a reproduced bug.** After AM-1 an action
    /// body dismisses programmatically before its consequence runs; if
    /// that consequence presents a NEW prompt (the row 22 mismatch after a
    /// `.changeCountChanged` refusal) and SwiftUI then writes `nil` back
    /// through the `.sheet(item:)` binding for the OLD dismissal, an
    /// unscoped dismiss would clear the new prompt and, with
    /// `!isReconfirmation`, the user would never be offered it again.
    /// Whether that write-back happens cannot be settled from repo source;
    /// the guard is taken anyway because the loss is silent and permanent.
    ///
    /// Discriminating fixture: present A, present B (A superseded), then
    /// dismiss naming A. Scoped: B stays up, asserted by IDENTITY (`id ==
    /// B.id`), never merely non-nil, so no unrelated branch satisfies it.
    /// Unscoped (the current behaviour, and the falsifying edit: make the
    /// scoped overload call `dismissTeardownPrompt()` without comparing):
    /// B is cleared. Positive companion: dismissing while naming B, the
    /// current prompt, does clear it, so the scoped overload is not merely
    /// inert.
    @Test func aDismissalNamingASupersededPromptLeavesTheCurrentOneUp() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let a = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "alpha")
        let b = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "beta")

        let promptA = workspace.presentTeardownPrompt(paneID: a.paneID, record: a.record, inWindow: try claimedWindow(workspace))
        let promptB = workspace.presentTeardownPrompt(paneID: b.paneID, record: b.record, inWindow: try claimedWindow(workspace))
        try #require(promptA.id != promptB.id)
        #expect(workspace.teardownPrompt?.id == promptB.id, "premise: B is current, A superseded")

        workspace.dismissTeardownPrompt(ifCurrentIs: promptA.id)

        let current = try #require(workspace.teardownPrompt, "a dismissal naming the superseded prompt A cleared the current prompt B")
        #expect(current.id == promptB.id, "the prompt left up must be B itself, not a replacement")
        #expect(current.worktreeRecord.id == b.worktreeID)

        // Positive companion: naming the CURRENT prompt does dismiss.
        workspace.dismissTeardownPrompt(ifCurrentIs: promptB.id)
        #expect(workspace.teardownPrompt == nil)
        #expect(await workspace.awaitTeardownPromptResolution(timeout: 0.05) == false, "premise: nothing is left to resolve")
    }

    // MARK: - T12: application quit during a probe, both branches of the quit ladder

    /// **Row T12, the with-sessions branch.** A pane is live, its prompt is
    /// up and its probe parked; `terminateAllForApplicationQuit()` clears
    /// the prompt and cancels the probe. Falsifying edit: delete the
    /// probe cancel / prompt clear from the phased branch of
    /// `terminateAllForApplicationQuit`. `quitDrainDuration` is shortened
    /// so the bounded drain does not cost 1.5 s per test.
    @Test func quittingWithLiveSessionsCancelsTheProbeAndClearsThePrompt() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gate = StatusPorcelainGate()
        gate.install(on: git)
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root, quitDrainDuration: 0.05)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let completionsBefore = workspace.completedTeardownProbeCountForTesting
        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await gate.awaitParked(), "premise: the probe is parked")
        #expect(!workspace.panes.isEmpty, "premise: this is the with-sessions branch")

        workspace.terminateAllForApplicationQuit()

        #expect(workspace.teardownPrompt == nil)
        gate.release()
        #expect(await workspace.awaitTeardownProbeCompletions(atLeast: completionsBefore + 1), "the cancelled probe never completed within the ceiling")
        #expect(gate.cancellationObservedAfterRelease == true)
        #expect(workspace.teardownPrompt == nil, "a late completion must not resurrect the prompt after quit")
    }

    /// **Row T12, the zero-session early-return branch** (a separate exit,
    /// per plan section 8.3, so one test cannot reach both). A
    /// sheet-initiated prompt for a worktree whose pane is already gone,
    /// with NO panes open at all. Falsifying edit: delete the probe
    /// cancel / prompt clear from the `guard !sessions.isEmpty` early
    /// return.
    @Test func quittingWithNoSessionsCancelsTheProbeAndClearsThePrompt() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gate = StatusPorcelainGate()
        gate.install(on: git)
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root, quitDrainDuration: 0.05)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        #expect(workspace.panes.isEmpty && workspace.closingPaneIDsForTesting.isEmpty, "premise: the zero-session branch")
        let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))
        let completionsBefore = workspace.completedTeardownProbeCountForTesting

        workspace.presentTeardownPrompt(paneID: nil, record: record, inWindow: try claimedWindow(workspace))
        #expect(await gate.awaitParked(), "premise: the probe is parked")

        workspace.terminateAllForApplicationQuit()

        #expect(workspace.teardownPrompt == nil)
        gate.release()
        #expect(await workspace.awaitTeardownProbeCompletions(atLeast: completionsBefore + 1), "the cancelled probe never completed within the ceiling")
        #expect(gate.cancellationObservedAfterRelease == true)
        #expect(workspace.teardownPrompt == nil)
    }

    // MARK: - T13: the owning pane is gone by the time the user confirms

    /// **Row T13.** The prompt is up for pane X; X is closed by another
    /// path (`deleteWorkstream` closes panes with NO teardown attached,
    /// D6) and dies; the user then confirms the destructive action.
    /// `closePane(id:teardown:)`'s guard 2 (no live pane, no close in
    /// flight) runs the teardown immediately, and the worktree is removed
    /// with the authorization the resolved prompt produced. Falsifying
    /// edit: record the request in `pendingTeardowns` for a pane that is
    /// already gone (nothing ever drains it - the row stays `.active`).
    @Test func confirmingAfterTheOwningPaneDiedRunsTheTeardownImmediately() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")
        let prompt = try #require(workspace.teardownPrompt)
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).authorization, "premise: the prompt resolved and authorizes")

        // The pane dies underneath the prompt.
        let fake = try port(for: workspace, paneID: fixture.paneID)
        workspace.deleteWorkstream(id: workstream)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(!workspace.panes.contains { $0.id == fixture.paneID }, "premise: the pane is gone")
        #expect(!workspace.closingPaneIDsForTesting.contains(fixture.paneID), "premise: no close in flight")

        workspace.closePane(id: fixture.paneID, teardown: PaneWorkspace.WorktreeTeardownRequest(worktreeID: fixture.worktreeID, authorization: authorization, owningWindowID: try claimedWindow(workspace)))
        await settleTeardowns(workspace)

        #expect(workspace.pendingTeardownWorktreeIDsForTesting.isEmpty, "guard 2 must run the teardown, never record it for a drain that will never come")
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.state == .removed)
        #expect(git.invocations.contains { $0.arguments.contains("remove") })
    }

    // MARK: - T14: the worktree row is forgotten before the user confirms

    /// **Row T14.** A sheet-initiated prompt is up and resolved; the row is
    /// forgotten ("Forget Record"); confirming then refuses `.noRecord`
    /// and surfaces it through `lastTeardownFailure`. Falsifying edit:
    /// drop the `guard let record` at the top of `runPrechecks` (the
    /// teardown would then proceed against a row that no longer exists).
    @Test func confirmingAfterTheRowWasForgottenRefusesNoRecordAndBanners() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        let record = try #require(workspace.worktrees.record(id: fixture.worktreeID))

        workspace.presentTeardownPrompt(paneID: nil, record: record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")
        let prompt = try #require(workspace.teardownPrompt)
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).authorization, "premise: resolved and authorizing")
        #expect(authorization.uncommittedChangeCount == 0, "premise: the scripted clean tree measured as 0")

        workspace.forgetWorktreeRecord(id: fixture.worktreeID)
        #expect(workspace.worktrees.record(id: fixture.worktreeID) == nil, "premise: the row is gone")

        let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: authorization, inWindow: try claimedWindow(workspace))

        #expect(outcome == .refused(.noRecord))
        #expect(workspace.lastTeardownFailure != nil)
        #expect(destructiveInvocations(git).isEmpty)
    }

    // MARK: - T16: N candidates match one worktree, each with its own budget

    /// **Row T16.** Two candidates naming the same worktree both freeze
    /// into the one match set. The budget arithmetic recorded here, not
    /// enforced (no aggregate cap is added in this slice, per the plan):
    /// `SizeBudget.default.maxDuration` is 3.0 s PER candidate
    /// (`directorySize` takes `let start = Date()` per call), so N
    /// candidates bound the probe at N x 3.0 s - 6.0 s at N = 2 - during
    /// which the buttons stay disabled and Cancel stays live. Whether N >
    /// 1 occurs in practice is UNVERIFIED. Falsifying edit: keep only the
    /// first match in the probe's write-back.
    @Test func twoCandidatesForOneWorktreeBothFreezeIntoThePrompt() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let first = try writeMatchingCandidate(named: "KlassTerm-aaa", derivedDataRoot: derivedDataRoot, worktreePath: fixture.record.worktreePath, payloadBytes: 3)
        let second = try writeMatchingCandidate(named: "KlassTerm-bbb", derivedDataRoot: derivedDataRoot, worktreePath: fixture.record.worktreePath, payloadBytes: 4)

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(_, _, let derivedData) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(Set(derivedData.matches.map(\.candidate.lastPathComponent)) == ["KlassTerm-aaa", "KlassTerm-bbb"])
        #expect(derivedData.totalSizeBytes == Int64(first.bytesWritten + second.bytesWritten))
        #expect(DerivedDataSweeper.SizeBudget.default.maxDuration * 2 == 6.0)
    }

    // MARK: - T17: porcelain trailing junk never adds a phantom change

    /// **Row T17, the parser trailing-junk row**, through the probe rather
    /// than the parser in isolation. A trailing newline (what git always
    /// emits) must not count as a change; a path with an embedded newline
    /// is emitted by porcelain v1 QUOTED with a literal backslash-n (`""a
    /// \nb.txt""`), so it is one line and one change.
    ///
    /// The CRLF row is a **characterisation, not a requirement**: Swift's
    /// `String.split(separator: "\n")` compares `Character`s and `"\r\n"`
    /// is ONE grapheme cluster, so no separator matches and the count is
    /// 1 for two CRLF-terminated lines. The plan claimed "[CR] CRLF still
    /// counts correctly"; it does not. It is harmless because git porcelain
    /// v1 never emits CRLF on macOS, and it is pinned here so nobody
    /// repeats the plan's claim: if this row ever reports 2, the parser
    /// changed to scalar/byte splitting and this comment is stale.
    /// Falsifying edit (first two rows): split with
    /// `omittingEmptySubsequences: false`.
    @Test(arguments: [
        (output: "M a.txt\nM b.txt\n", expected: 2, label: "trailing newline"),
        (output: "?? \"a\\nb.txt\"\n", expected: 1, label: "quoted embedded newline"),
        (output: "M a.txt\r\nM b.txt\r\n", expected: 1, label: "CRLF characterisation - see doc comment"),
    ])
    func porcelainTrailingJunkNeverAddsAPhantomChange(output: String, expected: Int, label: String) async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        git.statusPorcelainResult = .success(output)

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(let count, let measured, _) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(measured == true, "\(label)")
        #expect(count == expected, "\(label)")
    }

    // MARK: - T18: a malformed info.plist skips its candidate, never matches by omission

    /// **Row T18.** A truncated `info.plist` and one whose root is an
    /// array (not a dictionary) are both skipped by
    /// `workspacePath(of:)`'s two `try?` guards; only the well-formed
    /// candidate matches, and the root still counts as readable. Listed
    /// because the parser rule is unconditional; the guards are P4b-1's.
    /// Falsifying edit: replace the `as? [String: Any]` cast with a
    /// force-cast (the array-rooted plist then crashes the host - which is
    /// why this stays a `try?` guard) or make a missing `WorkspacePath`
    /// default to `""` (which `containsWithoutResolving` would then have
    /// to refuse).
    @Test func malformedInfoPlistsSkipTheirCandidatesWithoutMatchingByOmission() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try writeMatchingCandidate(named: "KlassTerm-good", derivedDataRoot: derivedDataRoot, worktreePath: fixture.record.worktreePath)
        let truncated = derivedDataRoot.appendingPathComponent("KlassTerm-truncated", isDirectory: true)
        try FileManager.default.createDirectory(at: truncated, withIntermediateDirectories: true)
        try Data("<?xml version=\"1.0\"?><plist><dict><key>WorkspacePath".utf8).write(to: truncated.appendingPathComponent("info.plist"))
        let arrayRooted = derivedDataRoot.appendingPathComponent("KlassTerm-array", isDirectory: true)
        try FileManager.default.createDirectory(at: arrayRooted, withIntermediateDirectories: true)
        let arrayPlist = try PropertyListSerialization.data(fromPropertyList: [fixture.record.worktreePath + "/KlassTerm.xcodeproj"], format: .xml, options: 0)
        try arrayPlist.write(to: arrayRooted.appendingPathComponent("info.plist"))

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "the probe did not resolve the prompt within the ceiling")

        let prompt = try #require(workspace.teardownPrompt)
        guard case .resolved(_, _, let derivedData) = prompt.measurements else {
            Issue.record("expected .resolved, got \(prompt.measurements)")
            return
        }
        #expect(derivedData.rootWasReadable == true)
        #expect(derivedData.matches.map(\.candidate.lastPathComponent) == ["KlassTerm-good"])
    }

    // MARK: - T21 / T22: a pane-close prompt dismisses the Worktrees sheet first; a sheet prompt does not

    /// **Row T21, a hazard the sheet conversion created - per window at
    /// P5.3 Amendment 2 (A2-1 point 8).** "Close Pane" is always enabled,
    /// so a pane-close prompt can be requested while the Worktrees sheet
    /// is open in the ASKING window; presenting it must dismiss THAT
    /// window's sheet first, so its `ConsoleRootView` never presents two
    /// sheets at once - and must leave another window's Worktrees sheet
    /// alone, since that window is presenting nothing new. Pinned at the
    /// workspace level (`presentTeardownPrompt(paneID:record:inWindow:)`
    /// with `paneID != nil` clears `presentation(inWindow:).isWorktreesSheetPresented`
    /// for `inWindow`), which every request path - the rail's close, the
    /// "Close" button, `PaneCommands` via the owned close request - passes
    /// through. Falsifying edits: stop clearing the asking window's flag
    /// (its read stays `true`); clear every window's (B's read moves to
    /// `false`); keep clearing a global instead (the per-window read never
    /// moves).
    @Test func presentingAPaneClosePromptDismissesTheAskingWindowsWorktreesSheetFirstAndNoOthers() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let asking = try #require(workspace.windows.openWindowIDs.first, "premise: the fixture claimed one window")
        let other = workspace.windows.claimWindow()
        try #require(asking != other)
        workspace.setWorktreesSheetPresented(inWindow: asking, to: true)
        workspace.setWorktreesSheetPresented(inWindow: other, to: true)
        try #require(workspace.presentation(inWindow: asking).isWorktreesSheetPresented, "premise: the Worktrees sheet is up in the asking window")
        try #require(workspace.presentation(inWindow: other).isWorktreesSheetPresented, "premise: the Worktrees sheet is up in the other window too")

        let decision = await workspace.closeDecision(forPaneClosing: fixture.paneID, inWindow: asking)

        guard case .confirm(let prompt) = decision else {
            Issue.record("premise: expected .confirm for a worktree-owning pane, got \(decision)")
            return
        }
        #expect(prompt.owningWindowID == asking, "the prompt does not name the window the close was requested in")
        #expect(workspace.teardownPrompt?.paneID == fixture.paneID, "premise: a pane-close prompt is up")
        #expect(workspace.presentation(inWindow: asking).isWorktreesSheetPresented == false, "the asking window's Worktrees sheet must be dismissed before its console presents the prompt")
        #expect(workspace.presentation(inWindow: other).isWorktreesSheetPresented == true, "another window's Worktrees sheet was dismissed by a prompt it is not presenting")
        #expect(await workspace.awaitTeardownPromptResolution())
    }

    /// **Row T22's companion - per window at P5.3 Amendment 2.** A
    /// sheet-initiated (`paneID == nil`) prompt is presented OVER the
    /// asking window's Worktrees sheet, so presenting it must leave that
    /// sheet up, and the prompt is that window's. Falsifying edit: clear
    /// the asking window's flag unconditionally in `presentTeardownPrompt`.
    /// (The sheet-over-sheet presentation itself is a manual check.)
    @Test func presentingASheetInitiatedPromptLeavesTheAskingWindowsWorktreesSheetUp() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        let asking = try #require(workspace.windows.openWindowIDs.first, "premise: the fixture claimed one window")
        workspace.setWorktreesSheetPresented(inWindow: asking, to: true)
        try #require(workspace.presentation(inWindow: asking).isWorktreesSheetPresented, "premise: the Worktrees sheet is up in the asking window")

        let prompt = try #require(await workspace.prepareWorktreeTeardownPrompt(forWorktree: fixture.worktreeID, inWindow: asking))

        #expect(prompt.paneID == nil, "premise: sheet-initiated")
        #expect(prompt.owningWindowID == asking, "the prompt does not name the window whose sheet asked")
        #expect(workspace.teardownPrompt?.id == prompt.id)
        #expect(workspace.presentation(inWindow: asking).isWorktreesSheetPresented == true)
        #expect(await workspace.awaitTeardownPromptResolution())

        // Row T30: dismissing the teardown sheet (either button, AM-1, or
        // Cancel) leaves the Worktrees sheet up too. Falsifying edit: clear
        // the asking window's flag in `dismissTeardownPrompt()`.
        workspace.dismissTeardownPrompt()
        #expect(workspace.teardownPrompt == nil)
        #expect(workspace.presentation(inWindow: asking).isWorktreesSheetPresented == true, "dismissing the prompt must not take the Worktrees sheet with it")
    }

    // MARK: - T23: a row 22 mismatch presents the prompt immediately, pending, probe behind it

    /// **Row T23.** The teardown's own fresh re-read finds 3 changes where
    /// the authorization said 0 (`.changeCountChanged`); the ONE prompt
    /// type is presented IMMEDIATELY with `changeCountMismatch == (0, 3)`,
    /// `paneID == nil` (the pane is already gone, D3), and `measurements
    /// == .pending`, with its probe parked behind it. Asserted BEFORE the
    /// gate opens (plan section 8.4). The gate parks the SECOND status
    /// call: the first is the coordinator's own precheck read, which must
    /// pass for the mismatch to exist at all.
    ///
    /// Falsifying edit: restore the P4b-1 shape - measure git status and
    /// freeze INLINE inside `performTeardown`'s tracked task ahead of
    /// presenting. The inline status read is then the second call, parks
    /// inside the tracked task, and `settleTeardowns` hangs until the
    /// 180 s execution-time allowance names this test Failed - the
    /// hang IS the observation, per the profile's hang tripwire.
    @Test func aChangeCountMismatchPresentsThePromptImmediatelyWithTheProbeBehindIt() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let gate = StatusPorcelainGate(parkingCall: 2)
        gate.install(on: git)
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try writeMatchingCandidate(named: "KlassTerm-aaa", derivedDataRoot: derivedDataRoot, worktreePath: fixture.record.worktreePath)
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")
        let emptySet = DerivedDataSweeper.DerivedDataMatchSet(worktreePath: fixture.record.worktreePath, matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())
        let request = PaneWorkspace.WorktreeTeardownRequest(
            worktreeID: fixture.worktreeID,
            authorization: .init(uncommittedChangeCount: 0, allowsForce: true, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptySet),
            owningWindowID: try claimedWindow(workspace)
        )

        workspace.closePane(id: fixture.paneID, teardown: request)
        let fake = try port(for: workspace, paneID: fixture.paneID)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        await settleTeardowns(workspace)

        // Before the gate opens: presented, pending, mismatch named.
        let prompt = try #require(workspace.teardownPrompt, "the mismatch must present a prompt")
        #expect(prompt.changeCountMismatch == PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch(expectedCount: 0, foundCount: 3))
        #expect(prompt.paneID == nil)
        #expect(prompt.worktreeRecord.id == fixture.worktreeID)
        #expect(prompt.measurements == .pending)
        #expect(statusReads(git).count == 1, "only the coordinator's precheck read has completed; the probe's is parked")
        #expect(await gate.awaitParked(), "the probe must be parked at the gate, behind the presented prompt")
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.state == .active, "nothing was removed")

        gate.release()
        #expect(await workspace.awaitTeardownPromptResolution(), "the mismatch prompt's probe did not resolve within the ceiling")
        let resolved = try #require(workspace.teardownPrompt)
        #expect(resolved.id == prompt.id)
        guard case .resolved(let count, let measured, let derivedData) = resolved.measurements else {
            Issue.record("expected .resolved after release, got \(resolved.measurements)")
            return
        }
        #expect(count == 3)
        #expect(measured == true)
        #expect(derivedData.matches.count == 1, "the reconfirmation is a NEW authorization moment: freshly frozen, never the stale set the user first confirmed (D-B)")
    }

    // MARK: - T24: a mismatch fires while a different prompt is up

    /// **Row T24 (a consequence of SP-6).** Prompt P for worktree Y is up
    /// with its probe parked; pane X's close-driven teardown then refuses
    /// `.changeCountChanged`. The mismatch prompt for X REPLACES P,
    /// cancelling P's probe; P's late result never lands on the mismatch
    /// prompt. **Severity REDUCED at amendment 1 (AM-5):** once AM-1 lands
    /// the destructive button dismisses BEFORE `performTeardown` runs, so
    /// in the app no user-visible prompt is ever replaced by the mismatch;
    /// this fixture presents P by hand to keep the workspace-level
    /// guarantee pinned anyway.
    /// The gate parks only the first status call FOR Y (P's probe);
    /// the coordinator's precheck read and the mismatch probe's read are
    /// both for X and pass - without that filter, a stub that starts no
    /// probe lets the gate park the precheck and wedge `settleTeardowns`.
    /// Falsifying edit: present the mismatch prompt without cancelling the
    /// outgoing probe (P observes no cancellation), or drop the id guard
    /// AND the cancellation check (Y's frozen set lands on X's prompt).
    @Test func aMismatchWhileAnotherPromptIsUpReplacesItAndCancelsItsProbe() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let x = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "x")
        let y = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root, branch: "y")
        let gate = StatusPorcelainGate(parkingCall: 1, onlyFolderPath: y.record.worktreePath)
        gate.install(on: git)
        try writeMatchingCandidate(named: "KlassTerm-y", derivedDataRoot: derivedDataRoot, worktreePath: y.record.worktreePath)
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")

        let completionsBefore = workspace.completedTeardownProbeCountForTesting
        let promptP = workspace.presentTeardownPrompt(paneID: y.paneID, record: y.record, inWindow: try claimedWindow(workspace))
        #expect(await gate.awaitParked(), "premise: P's probe is parked")

        let emptySet = DerivedDataSweeper.DerivedDataMatchSet(worktreePath: x.record.worktreePath, matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())
        let request = PaneWorkspace.WorktreeTeardownRequest(
            worktreeID: x.worktreeID,
            authorization: .init(uncommittedChangeCount: 0, allowsForce: true, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptySet),
            owningWindowID: try claimedWindow(workspace)
        )
        workspace.closePane(id: x.paneID, teardown: request)
        let fake = try port(for: workspace, paneID: x.paneID)
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        await settleTeardowns(workspace)

        let mismatchPrompt = try #require(workspace.teardownPrompt)
        try #require(mismatchPrompt.id != promptP.id, "the mismatch must REPLACE P, not sit behind it")
        #expect(mismatchPrompt.worktreeRecord.id == x.worktreeID)
        #expect(mismatchPrompt.changeCountMismatch?.foundCount == 3)

        gate.release()
        // AM-7: two probes must complete - P's (cancelled, untracked) and
        // the mismatch prompt's own (which resolves).
        #expect(await workspace.awaitTeardownProbeCompletions(atLeast: completionsBefore + 2), "P's cancelled probe and the mismatch probe did not both complete within the ceiling")
        #expect(await workspace.awaitTeardownPromptResolution(), "the mismatch prompt did not resolve")
        #expect(gate.cancellationObservedAfterRelease == true, "P's probe must have been cancelled when the mismatch prompt replaced it")
        let final = try #require(workspace.teardownPrompt)
        #expect(final.id == mismatchPrompt.id)
        guard case .resolved(_, _, let derivedData) = final.measurements else {
            Issue.record("expected the mismatch prompt to resolve, got \(final.measurements)")
            return
        }
        #expect(derivedData.worktreePath == x.record.worktreePath, "Y's late result landed on X's prompt")
        #expect(derivedData.matches.isEmpty, "only Y has a DerivedData candidate; X's frozen set must be empty")
    }

    // MARK: - AM-2: the destructive button's decision, and SP-12's reachability of isReconfirmation

    /// **AM-2.** `teardownConfirmationDecision(for:authorization:)` is the
    /// ONE place the destructive button's consequence is decided: a
    /// pane-close prompt closes the pane with the teardown attached; a
    /// sheet-initiated prompt tears down directly with `isReconfirmation:
    /// false`; a row 22 mismatch prompt tears down directly with
    /// `isReconfirmation: true`. All three prompts are presented through
    /// production (`presentTeardownPrompt`, and `performTeardown`'s own
    /// mismatch path for the third), never hand-built. Falsifying edits:
    /// return `.performTeardownDirectly` for a `paneID != nil` prompt;
    /// hardcode `isReconfirmation: false`.
    ///
    /// **Hermes Agent Support Amendment 2 (D9, batch B6), inverted pin:**
    /// the pane request now carries the closing pane's CLI,
    /// `closingPaneCLI: .claude` (the fixture pane is opened with
    /// `cli: .claude`), so the row 22 re-confirmation can repeat the Hermes
    /// line. Falsifying edit added: build the pane request without
    /// `closingPaneCLI: prompt.closingPaneCLI` in
    /// `teardownConfirmationDecision`. **Predicted RED at the B6 stub** on
    /// the `.closePaneWithTeardown` equality only (the stub's request
    /// carries `closingPaneCLI == nil`); the premise on the prompt's own
    /// CLI passes (I4 behaviour).
    @Test func theDestructiveDecisionFollowsThePromptsShape() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Pane-close prompt.
        let panePrompt = workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "premise: resolved")
        let resolvedPanePrompt = try #require(workspace.teardownPrompt)
        let paneAuthorization = try #require(WorktreeTeardownConfirmation.actions(for: resolvedPanePrompt, now: now).authorization)
        try #require(resolvedPanePrompt.closingPaneCLI == .claude, "premise: the pane-close prompt records the fixture pane's CLI, Claude")
        #expect(workspace.teardownConfirmationDecision(for: resolvedPanePrompt, authorization: paneAuthorization)
            == .closePaneWithTeardown(fixture.paneID, PaneWorkspace.WorktreeTeardownRequest(worktreeID: fixture.worktreeID, authorization: paneAuthorization, owningWindowID: resolvedPanePrompt.owningWindowID, closingPaneCLI: .claude)))
        #expect(panePrompt.paneID == fixture.paneID)
        workspace.dismissTeardownPrompt()

        // Sheet-initiated prompt.
        workspace.presentTeardownPrompt(paneID: nil, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "premise: resolved")
        let sheetPrompt = try #require(workspace.teardownPrompt)
        let sheetAuthorization = try #require(WorktreeTeardownConfirmation.actions(for: sheetPrompt, now: now).authorization)
        #expect(workspace.teardownConfirmationDecision(for: sheetPrompt, authorization: sheetAuthorization)
            == .performTeardownDirectly(worktreeID: fixture.worktreeID, isReconfirmation: false))
        workspace.dismissTeardownPrompt()

        // Mismatch prompt, reached through performTeardown's own refusal.
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")
        let emptySet = DerivedDataSweeper.DerivedDataMatchSet(worktreePath: fixture.record.worktreePath, matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())
        let refused = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: true, alsoDeleteBranch: false, confirmedAt: now, derivedData: emptySet), inWindow: try claimedWindow(workspace))
        #expect(refused == .refused(.changeCountChanged(expected: 0, found: 3)), "premise: the mismatch refusal")
        #expect(await workspace.awaitTeardownPromptResolution(), "premise: the mismatch prompt resolved")
        let mismatchPrompt = try #require(workspace.teardownPrompt)
        try #require(mismatchPrompt.changeCountMismatch != nil, "premise: a mismatch prompt")
        let mismatchAuthorization = try #require(WorktreeTeardownConfirmation.actions(for: mismatchPrompt, now: now).authorization)
        #expect(workspace.teardownConfirmationDecision(for: mismatchPrompt, authorization: mismatchAuthorization)
            == .performTeardownDirectly(worktreeID: fixture.worktreeID, isReconfirmation: true))
    }

    /// **SP-12, the REACHABILITY test** (`PaneWorkspaceWorktreeWiringTests
    /// .aChangeCountMismatchRePresentsOnceWithTheNewCountAndNeverLoops` is
    /// the ISOLATION test, which passes `isReconfirmation: true` by hand).
    /// Here `isReconfirmation` comes from the production decision and is
    /// carried into `performTeardown` exactly as a host's
    /// `onCloseAndRemove` carries it: the test switches on the decision
    /// and passes whatever it says. With the worktree dirty at a NEW count
    /// the second attempt refuses again and must NOT present a third
    /// prompt. Falsifying edit: hardcode `isReconfirmation: false` in
    /// `teardownConfirmationDecision` - blind-falsifier mutation 11's
    /// edit, which only a test supplying its own `true` could kill before.
    @Test func theMismatchPromptsDecisionCarriesIsReconfirmationIntoPerformTeardown() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, _) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")
        let emptySet = DerivedDataSweeper.DerivedDataMatchSet(worktreePath: fixture.record.worktreePath, matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())
        _ = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: true, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptySet), inWindow: try claimedWindow(workspace))
        #expect(await workspace.awaitTeardownPromptResolution(), "premise: the mismatch prompt resolved")
        let mismatchPrompt = try #require(workspace.teardownPrompt)
        #expect(mismatchPrompt.changeCountMismatch?.foundCount == 3, "premise")
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: mismatchPrompt, now: Date()).authorization)

        // The destructive button: dismiss, decide, act on the decision.
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\nM d.txt\nM e.txt\n")
        let decision = workspace.teardownConfirmationDecision(for: mismatchPrompt, authorization: authorization)
        workspace.dismissTeardownPrompt()
        let outcome: WorktreeTeardownCoordinator.TeardownOutcome
        switch decision {
        case .closePaneWithTeardown:
            Issue.record("a mismatch prompt has no pane; got \(decision)")
            return
        case .performTeardownDirectly(let worktreeID, let isReconfirmation):
            outcome = await workspace.performTeardown(worktreeID: worktreeID, authorization: authorization, isReconfirmation: isReconfirmation, inWindow: try claimedWindow(workspace))
        }

        #expect(outcome == .refused(.changeCountChanged(expected: 3, found: 5)), "premise: the second attempt refused again")
        #expect(workspace.teardownPrompt == nil, "a reconfirmation's own mismatch must never re-prompt; the decision must have carried isReconfirmation: true")
        #expect(workspace.worktrees.record(id: fixture.worktreeID)?.teardownError != nil)
    }

    // MARK: - AM-3 / row T29: a resolved mismatch prompt names its DerivedData, end to end

    /// **Row T29 / SP-10, the end-to-end half.** `performTeardown` refuses
    /// `.changeCountChanged` while a REAL matching candidate sits in the
    /// scratch `derivedDataRootOverride`; the mismatch prompt's own probe
    /// resolves and the message names BOTH the mismatch and the folder the
    /// authorization would delete. This is the state blind-falsifier
    /// mutation 8 survived because no fixture reached it. Falsifying edit:
    /// restore the `else if` in `message(for:)`.
    @Test func aResolvedMismatchPromptNamesItsDerivedDataEndToEnd() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let (workspace, workstream, derivedDataRoot) = try makeWorkspace(git: git, root: root)
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        try writeMatchingCandidate(named: "KlassTerm-aaa", derivedDataRoot: derivedDataRoot, worktreePath: fixture.record.worktreePath)
        try closeOwnerPaneWithoutTeardown(workspace: workspace, paneID: fixture.paneID)
        git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")
        let emptySet = DerivedDataSweeper.DerivedDataMatchSet(worktreePath: fixture.record.worktreePath, matches: [], rootWasReadable: true, totalSizeBytes: 0, totalSizeIsLowerBound: false, frozenAt: Date())

        let outcome = await workspace.performTeardown(worktreeID: fixture.worktreeID, authorization: .init(uncommittedChangeCount: 0, allowsForce: true, alsoDeleteBranch: false, confirmedAt: Date(), derivedData: emptySet), inWindow: try claimedWindow(workspace))

        #expect(outcome == .refused(.changeCountChanged(expected: 0, found: 3)), "premise")
        #expect(await workspace.awaitTeardownPromptResolution(), "premise: the mismatch prompt's probe resolved")
        let prompt = try #require(workspace.teardownPrompt)
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).authorization)
        #expect(authorization.derivedData.matches.count == 1, "premise: the authorization would delete the folder")
        let text = WorktreeTeardownConfirmation.message(for: prompt)
        #expect(text.contains("this worktree now has 3"))
        #expect(text.contains("1 Xcode DerivedData folder"), "the dialog must name what the authorization it produces would delete")
    }

    // MARK: - AM-4 / SP-7b: the freeze starts before the git read is awaited

    /// **SP-7b.** The probe's cost is `max(t_git, t_freeze)`, never the
    /// sum: the freeze is ENTERED before the git read is awaited. Observed
    /// through `derivedDataFreezeOverride`, a recording closure - the only
    /// way to see start-order, since both orderings produce an identical
    /// final value. Fixture: park the git leg on the gate; the freeze must
    /// already have been entered while the probe is parked. Positive
    /// companion: the override's canned set is what lands on the prompt.
    ///
    /// **This is NOT SP-7a.** A recording-only closure is instant, so it
    /// would not starve the main actor even if run on it. K8
    /// (`PaneWorkspaceDiskCleanupWiringTests`) uses this seam only as a
    /// gate around the REAL freeze, never as a recording or canned
    /// stand-in (AM-4, reworded 2026-09-22). Falsifying edit
    /// (blind-falsifier mutation 16 verbatim): start the freeze's
    /// `Task.detached` AFTER `await gitService.statusPorcelain(...)`.
    @Test func theFreezeIsEnteredBeforeTheGitReadIsAwaited() async throws {
        let root = try makeTempRoot()
        let git = ScriptedGitWorktreeService()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let freezeEntered = OSAllocatedUnfairLock(initialState: false)
        let cannedSet = DerivedDataSweeper.DerivedDataMatchSet(worktreePath: "override", matches: [], rootWasReadable: true, totalSizeBytes: 12_345, totalSizeIsLowerBound: false, frozenAt: Date(timeIntervalSince1970: 1_800_000_000))
        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            worktreeStore: InMemoryWorktreeStore(),
            portFactory: { FakeChildProcessPort() },
            locator: try Self.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: git,
            gitPathResolver: { "/usr/bin/env" },
            derivedDataRootOverride: derivedDataRoot,
            derivedDataFreezeOverride: { _, _ in
                freezeEntered.withLock { $0 = true }
                return cannedSet
            },
            spawnPermittedOverride: true,
            windowStore: FakeWindowStore()
        )
        let workstream = try #require(workspace.createWorkstream(name: "M")).id
        let window = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        let fixture = try await makeActiveWorktreePane(workspace: workspace, git: git, workstream: workstream, root: root)
        let gate = StatusPorcelainGate()
        gate.install(on: git)

        workspace.presentTeardownPrompt(paneID: fixture.paneID, record: fixture.record, inWindow: try claimedWindow(workspace))
        #expect(await gate.awaitParked(), "premise: the git leg is parked")
        // The detached freeze runs on another thread; give it a bounded
        // moment to be scheduled, then assert on the CONDITION.
        var entered = false
        for _ in 0..<200 where !entered {
            entered = freezeEntered.withLock { $0 }
            if !entered { try? await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(entered, "the freeze must be entered while the git read is still parked - it was started after the git await, making the cost the sum, not the max")

        gate.release()
        #expect(await workspace.awaitTeardownPromptResolution())
        guard case .resolved(_, _, let derivedData) = try #require(workspace.teardownPrompt).measurements else {
            Issue.record("expected .resolved")
            return
        }
        #expect(derivedData == cannedSet, "the override's result is what lands on the prompt - proves the seam is the freeze the probe actually runs")
    }
}
