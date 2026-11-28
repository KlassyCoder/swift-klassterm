import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 3, A3-1: **a teardown that has to ask again asks in a
/// window that exists.** Properties A3-P1 and A3-P2; recovery rows A3-R1,
/// A3-R2 and A3-R3.
///
/// **The defect these exist for.** At `8c3074a` the pane-close teardown
/// reached `performTeardown` through
/// `closePane(id:teardown:) -> pendingTeardowns -> drainPendingTeardown ->
/// startTeardown`, none of which carried a window, and `startTeardown`
/// called the un-windowed overload, which forwarded with a freshly minted
/// `WindowID()`. When the uncommitted-change count moved between the
/// confirmation and the teardown, the row-22 re-ask was stamped with that
/// fabricated id, `presentedTeardownPrompt(inWindow:)` returned `nil` for
/// every window, and the user's confirmed teardown ended in silence with
/// the pane already closed.
///
/// **Why no existing test caught it, and what these do differently.**
/// Every T23/T24 case asserts through the raw `workspace.teardownPrompt`
/// property, never through `presentedTeardownPrompt(inWindow:)`. The test
/// drove the value; nothing drove the value's PRESENTABILITY. So each body
/// here asserts BOTH: that the re-ask exists at all
/// (`workspace.teardownPrompt != nil`) and that some open window can
/// present it. Those two together are what distinguish "generated but
/// unrenderable" (the shipped defect) from "never generated" (a different
/// defect entirely), and a single assertion could not.
///
/// **The fixture is derived from production's own path and never calls
/// `performTeardown` directly** (A3-P1's anti-vacuity): a direct call is
/// the shape that has been green throughout this defect's life. Every body
/// goes
/// `closeDecision(forPaneClosing:inWindow:) -> actions(for:now:) ->
/// teardownConfirmationDecision -> closePane(id:teardown:) ->
/// simulateTermination -> awaitTeardownsForTesting`, which is exactly
/// `ConsoleRootView.onCloseAndRemove`'s route.
///
/// **Two windows, and the front one is NOT the owner.** A fixture where
/// the owner and the frontmost window are the same cannot discriminate
/// "the window that asked" from "whatever window is in front", and the
/// whole design decision in A3-1 point 4 is about which of the two is
/// used when. So B is made key in every body: the owner is A, the front
/// window is B, and they differ.
///
/// **T-5, widened per Amendment 2 A-5 (2026-09-20 Flaky Suite Repair): the
/// three `awaitTeardownPromptResolution()` calls in this file are gone.**
/// Two of this suite's three tests are the most recently observed flakes,
/// and neither is Mechanism A: both use `ScriptedGitWorktreeService` and
/// fork no `git` at all. They went through
/// `awaitTeardownPromptResolution(timeout:)`, which is a SECOND wrapper
/// over the same `awaitTestCondition` 5 s wall-clock poll the teardown
/// -probe join uses, and whose budget is consumed by other `@MainActor`
/// tests holding the main thread across a synchronous, subprocess-spawning
/// body. The plan's original T-5 replaced only
/// `awaitTeardownProbeCompletions` and would have left these two exactly
/// as flaky as it found them.
///
/// `awaitCurrentTeardownProbeForTesting()` is the ceiling-free counterpart
/// that already existed here (AM-11): it joins the tracked probe `Task`
/// behind the CURRENT prompt, so the wait costs exactly that probe's own
/// duration, and the `.resolved` check that follows does the asserting. An
/// absent entry is terminal by construction - the wrapping `Task` clears
/// `teardownProbeTasks[promptID]` only AFTER `resolveTeardownMeasurements`
/// has returned, in the same main-actor turn as its write-back - so both
/// orderings converge on that same check. No new production API.
///
/// **Precondition:** unsafe while a
/// `ScriptedGitWorktreeService.onStatusPorcelain` gate is installed and
/// unreleased. This suite installs none.
@MainActor
@Suite("Teardown re-ask window (P5.3 Amendment 3, A3-1)")
struct TeardownReAskWindowTests {
    private typealias F = PerWindowWorkspaceFixture

    private struct TestSetupFailure: Error {}

    /// `true` only for `.resolved`.
    ///
    /// The expectation reports whether the asynchronous measurement settled.
    private func isResolved(_ measurements: TeardownMeasurements?) -> Bool {
        if case .resolved = measurements { return true }
        return false
    }

    /// The anti-vacuity control for `isResolved`, over its whole domain.
    /// A classifier stuck at `true` - the dangerous direction, which would
    /// let every join below pass without the probe ever landing - fails
    /// both negatives here. GREEN by design: it pins the instrument.
    @Test func theResolvedClassifierDiscriminatesEveryMeasurementsState() {
        let landed = TeardownMeasurements.resolved(
            uncommittedChangeCount: 0,
            uncommittedChangeCountWasMeasured: true,
            derivedData: DerivedDataSweeper.DerivedDataMatchSet(
                worktreePath: "/tmp/does-not-matter",
                matches: [],
                rootWasReadable: false,
                totalSizeBytes: 0,
                totalSizeIsLowerBound: false,
                frozenAt: Date(timeIntervalSince1970: 0)
            )
        )
        #expect(isResolved(landed))
        #expect(!isResolved(.pending), "the classifier calls a still-pending probe resolved, so every join in this suite would pass before its probe landed")
        #expect(!isResolved(nil), "the classifier calls an absent prompt resolved")
    }

    /// A and B adopted in that order (so A is the lower ordinal), the
    /// workstream hosted in A, and B made key - so `frontmostWindowID` is
    /// B while the teardown's owner will be A.
    private struct Fixture {
        let workspace: PaneWorkspace
        let git: ScriptedGitWorktreeService
        let a: WindowID
        let b: WindowID
        let paneID: PaneID
        let worktreeID: WorktreeID
        let record: WorktreeRecord
        let root: URL
    }

    private func makeFixture() async throws -> Fixture {
        let git = ScriptedGitWorktreeService()
        let workspace = try F.makeWorkspace(git: git)
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let workstream = try F.createWorkstream(workspace, "M")
        workspace.windows.host(workstream: workstream, in: a)
        workspace.windows.noteWindowBecameKey(b)

        let root = URL(fileURLWithPath: F.makeTempDirectory(), isDirectory: true)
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

        // Premises, before anything is asserted about behaviour. The
        // `.running` check is load-bearing: if the pane never spawned,
        // `simulateTermination` would match nothing, the drain would
        // never fire, and every assertion below would fail for a reason
        // that has nothing to do with which window owns the re-ask.
        let session = try #require(workspace.sessionForTesting(id: paneID), "premise: the created worktree pane has a live session")
        try #require(session.state == .running, "premise: the worktree pane reached .running, so its termination can be simulated; it is \(session.state)")
        try #require(a != b, "premise: two distinct windows")
        try #require(workspace.windows.openWindowIDs == [a, b], "premise: both windows are open")
        try #require(workspace.windows.frontmostWindowID == b, "premise: B is the front window, so owner and frontmost DIFFER")
        return Fixture(workspace: workspace, git: git, a: a, b: b, paneID: paneID, worktreeID: record.id, record: record, root: root)
    }

    /// Production's own confirm-and-close route, taken from window
    /// `window`, with the worktree clean at confirmation time and dirty by
    /// the time the teardown re-reads it, which is how the
    /// `.changeCountChanged` refusal is produced. Returns nothing: every
    /// body asserts on the workspace afterwards.
    ///
    /// The `windowsClosedBeforeTermination` hook runs between the
    /// confirmation and the pane's death, which is production's own
    /// ordering for rows A3-R2 and A3-R3: the window closes while the
    /// pane's close ladder is still running.
    ///
    /// **The join at the end is not `awaitTeardownsForTesting()`, and the
    /// trap is worth stating in general terms because the next teardown
    /// test will reach for that helper by name.**
    /// `awaitTeardownsForTesting()` joins `teardownTasks`, and a teardown
    /// launched through `startTeardown(request:)` does not populate that
    /// dictionary until its UNSTRUCTURED `Task` begins running:
    /// `teardownTasks[worktreeID] = task` lives inside `performTeardown`,
    /// which that task has not entered yet. `simulateTermination` delivers
    /// synchronously, so calling `awaitTeardownsForTesting()` on the next
    /// line iterates an EMPTY dictionary, joins nothing, and returns
    /// without ever suspending. It is a correct join only for a teardown
    /// already in flight.
    ///
    /// `PaneWorkspaceWorktreeWiringTests.settleTeardowns` is the existing
    /// correct join for this path and this is its shape, deliberately
    /// duplicated rather than invented: yield first, so the unstructured
    /// task can reach the assignment, and only then join.
    ///
    /// **Iteration count: precedent, not derivation.** The path needs one
    /// iteration in principle (one `Task.yield()` lets the outer task run
    /// to `await task.value`, by which point `teardownTasks` is populated
    /// and the join is real), and 8 is copied from `settleTeardowns` so
    /// this codebase has ONE shape for this join rather than two. **If it
    /// is ever not enough the result is a VISIBLE red, never a false
    /// green**, and that is a property of the assertions rather than of
    /// this loop: a teardown that has not run leaves `lastTeardownFailure`
    /// nil, which `T-A3-1c` asserts on directly, and `T-A3-1`/`T-A3-1b`
    /// both follow this call with a genuine join on the re-ask's own probe
    /// plus an explicit `.resolved` check (T-5, 2026-09-20; this used to
    /// name `awaitTeardownPromptResolution()`, whose 5 s wall clock was
    /// itself the flake, and the argument is unchanged by the swap because
    /// what it rests on is the ASSERTIONS, not the wait). There is no
    /// interleaving in which the
    /// banner is set but the re-ask is not yet presented, because
    /// `applyTeardownOutcomeToBanner` and the row-22 re-present sit in the
    /// same synchronous block of `performTeardown`'s inner task with no
    /// `await` between them.
    private func confirmTeardownAndLetItRefuse(
        _ fixture: Fixture,
        from window: WindowID,
        windowsClosedBeforeTermination: [WindowID] = []
    ) async throws {
        let workspace = fixture.workspace
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        fixture.git.statusPorcelainResult = .success("")
        let decision = await workspace.closeDecision(forPaneClosing: fixture.paneID, inWindow: window)
        guard case .confirm(let presented) = decision else {
            Issue.record("setup: closeDecision did not offer a confirmation, got \(decision)")
            throw TestSetupFailure()
        }
        try #require(presented.owningWindowID == window, "premise: the prompt names the window the close was requested in")
        // T-5, widened per Amendment 2 A-5. See this suite's header.
        await workspace.awaitCurrentTeardownProbeForTesting()
        try #require(isResolved(workspace.teardownPrompt?.measurements), "premise: the prompt's probe did not resolve it; measurements are \(String(describing: workspace.teardownPrompt?.measurements))")
        let resolved = try #require(workspace.teardownPrompt, "premise: the prompt is still up")
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: resolved, now: now).authorization, "premise: the destructive action is authorized")
        try #require(authorization.uncommittedChangeCount == 0, "premise: the user confirmed against a clean worktree, so a later count of 3 is a genuine mismatch")

        // The destructive button: dismiss first, then act on the decision
        // (`WorktreeTeardownConfirmation.runDestructiveAction`'s order).
        let confirmation = workspace.teardownConfirmationDecision(for: resolved, authorization: authorization)
        workspace.dismissTeardownPrompt()
        guard case .closePaneWithTeardown(let paneID, let request) = confirmation else {
            Issue.record("setup: a pane-close prompt did not decide .closePaneWithTeardown, got \(confirmation)")
            throw TestSetupFailure()
        }
        let fake = try F.port(for: try #require(workspace.sessionForTesting(id: paneID), "premise: the pane is still live"))
        workspace.closePane(id: paneID, teardown: request)

        for closing in windowsClosedBeforeTermination {
            workspace.windows.closeWindow(closing)
        }

        // The worktree moved underneath the confirmed teardown.
        fixture.git.statusPorcelainResult = .success("M a.txt\nM b.txt\nM c.txt\n")
        fake.simulateTermination(generation: fake.currentGeneration, rawWaitStatus: 0)

        // See this function's doc comment: a bare `awaitTeardownsForTesting()`
        // here joins nothing, because `startTeardown`'s unstructured Task
        // has not yet populated `teardownTasks`. Yield first, then join,
        // the shape `PaneWorkspaceWorktreeWiringTests.settleTeardowns`
        // already uses for this path.
        for _ in 0..<8 {
            await Task.yield()
            await workspace.awaitTeardownsForTesting()
        }
    }

    // MARK: - Row A3-R1: the owning window is still open

    /// **T-A3-1, property A3-P2, row A3-R1.** The pane is closed from A
    /// with a teardown attached while B is the front window. The teardown
    /// refuses `.changeCountChanged`, and the re-ask appears in A, the
    /// window that asked, and in no other window.
    ///
    /// Two windows are required and B must be in front: with one window,
    /// or with the owner also frontmost, an implementation that resolves
    /// the front window unconditionally passes.
    ///
    /// Production edit that makes it fail: have `startTeardown(request:)`
    /// pass `windows.frontmostWindowID ?? WindowID()` instead of
    /// `request.owningWindowID` - `presentedTeardownPrompt(inWindow: a)?
    /// .changeCountMismatch` moves from non-nil to `nil` and
    /// `presentedTeardownPrompt(inWindow: b)` moves from `nil` to the
    /// prompt.
    ///
    /// **RED by design at the stub.** `WorktreeTeardownRequest.owningWindowID`
    /// exists but `teardownConfirmationDecision` fills it with
    /// `stubOwningWindowID`, and `startTeardown` still forwards to the
    /// un-windowed `performTeardown`, so the re-ask is owned by a
    /// fabricated id no window matches.
    @Test func aPaneCloseTeardownThatRefusesReAsksInTheWindowThatAsked() async throws {
        let fixture = try await makeFixture()
        let workspace = fixture.workspace
        try await confirmTeardownAndLetItRefuse(fixture, from: fixture.a)
        // T-5, widened per Amendment 2 A-5. See this suite's header.
        await workspace.awaitCurrentTeardownProbeForTesting()
        #expect(isResolved(workspace.teardownPrompt?.measurements), "the re-ask's own probe did not resolve it; measurements are \(String(describing: workspace.teardownPrompt?.measurements))")

        // The re-ask exists at all. Asserted separately from its
        // presentability so a red here versus below says which half broke.
        let reAsk = try #require(workspace.teardownPrompt, "no re-ask was generated at all - this is a different defect from the unrenderable one")
        #expect(reAsk.changeCountMismatch?.expectedCount == 0, "the re-ask does not name the count the user confirmed against")
        #expect(reAsk.changeCountMismatch?.foundCount == 3, "the re-ask does not name the count the teardown found")

        // The property: it is presentable, and by exactly one window.
        #expect(workspace.presentedTeardownPrompt(inWindow: fixture.a)?.changeCountMismatch != nil, "the re-ask is not presentable by A, the window that asked - the user's confirmed teardown ends in silence")
        #expect(workspace.presentedTeardownPrompt(inWindow: fixture.b) == nil, "the re-ask is presentable by B as well as A - every window would show the same dialog")
        #expect(workspace.presentedTeardownPrompt(inWindow: fixture.a)?.id == reAsk.id, "A presents a different prompt from the one that exists")
    }

    // MARK: - Row A3-R2: the owning window closed before the refusal

    /// **T-A3-1b, property A3-P1, row A3-R2.** Same route, but A closes
    /// between the confirmation and the pane's death - production's own
    /// ordering, the window going away while the close ladder is still
    /// running. The re-ask cannot appear in A, so it appears in the front
    /// window, B. Nothing is lost silently.
    ///
    /// The positive control for "an implementation that presents in every
    /// window cannot pass" is `T-A3-1` above, where A is open and B's read
    /// is `nil`; here the pair is B non-nil and the closed A still `nil`,
    /// so a resolution that ignored `openWindowIDs` and kept the owner
    /// would fail the first assertion while an unconditional broadcast
    /// would fail the second.
    ///
    /// Production edit that makes it fail: in `performTeardown`'s
    /// re-present, drop the open-window resolution and pass `windowID`
    /// through unconditionally - `presentedTeardownPrompt(inWindow: b)`
    /// moves from non-nil to `nil`.
    ///
    /// **RED by design at the stub**, for the same reason as `T-A3-1`.
    @Test func aReAskWhoseOwningWindowClosedAppearsInTheFrontWindow() async throws {
        let fixture = try await makeFixture()
        let workspace = fixture.workspace
        try await confirmTeardownAndLetItRefuse(fixture, from: fixture.a, windowsClosedBeforeTermination: [fixture.a])
        // T-5, widened per Amendment 2 A-5. See this suite's header.
        await workspace.awaitCurrentTeardownProbeForTesting()
        #expect(isResolved(workspace.teardownPrompt?.measurements), "the re-ask's own probe did not resolve it; measurements are \(String(describing: workspace.teardownPrompt?.measurements))")

        try #require(workspace.windows.openWindowIDs == [fixture.b], "premise: A is closed and B is the only open window")
        try #require(workspace.windows.frontmostWindowID == fixture.b, "premise: B is the front window")

        let reAsk = try #require(workspace.teardownPrompt, "no re-ask was generated at all")
        #expect(reAsk.changeCountMismatch?.foundCount == 3, "the re-ask does not name the count the teardown found")

        #expect(workspace.presentedTeardownPrompt(inWindow: fixture.b) != nil, "the re-ask is not presentable by B, the only open window - it is owned by a window that no longer exists and nobody can show it")
        #expect(workspace.presentedTeardownPrompt(inWindow: fixture.a) == nil, "the re-ask is still owned by the CLOSED window A, so nothing renders it")
    }

    // MARK: - Row A3-R3: two guarded values combining past the guard

    /// **T-A3-1c, row A3-R3, the range-guard combination input.** The
    /// owning window is closed AND no other window is open. Neither guard
    /// alone refuses this: the owner-is-open check alone would fall
    /// through to a frontmost that does not exist, and a frontmost-only
    /// resolution has nothing to resolve. No prompt is presented at all,
    /// and the banner that already names the refusal is the user's notice.
    ///
    /// `lastTeardownFailure` is the positive control that distinguishes
    /// "refused, and the user was told" from "lost": without it, a
    /// `teardownPrompt == nil` assertion passes just as well when the
    /// teardown never ran.
    ///
    /// Production edit that makes it fail: let the resolution fall back to
    /// a fabricated id rather than refusing - `workspace.teardownPrompt`
    /// moves from `nil` to a prompt no window can present, which is
    /// exactly the shipped defect.
    ///
    /// **RED by design at the stub**: the stub re-presents unconditionally
    /// with a fabricated id, so `teardownPrompt` is non-nil.
    @Test func aReAskWithNoWindowOpenIsRefusedVisiblyRatherThanLost() async throws {
        let fixture = try await makeFixture()
        let workspace = fixture.workspace
        try await confirmTeardownAndLetItRefuse(fixture, from: fixture.a, windowsClosedBeforeTermination: [fixture.a, fixture.b])

        try #require(workspace.windows.openWindowIDs.isEmpty, "premise: no window is open")
        try #require(workspace.windows.frontmostWindowID == nil, "premise: there is no front window to fall back to")

        #expect(workspace.teardownPrompt == nil, "a re-ask was presented with no window open - it is owned by an id nothing can match, which is the defect A3-1 exists to fix")
        #expect(workspace.lastTeardownFailure != nil, "the refusal left no banner, so the teardown is indistinguishable from one that silently succeeded")
        #expect(workspace.lastTeardownFailure?.contains("Open Manage Worktrees to retry") == true, "the banner does not name the remedy; got \(String(describing: workspace.lastTeardownFailure))")
    }
}
