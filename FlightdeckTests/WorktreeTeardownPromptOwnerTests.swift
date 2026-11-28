import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, A2-1 points 7 to 9: the teardown prompt names ONE
/// window, and only that window presents it. Property A2-P4, rows A2-R13
/// and A2-R14 - the first latent instance of the "one flag, N windows"
/// class (amendment section 3.4): both windows used to resolve `.console`
/// and both presented the same sheet over different panes.
///
/// **Two layers, named.** `WorktreeTeardownConfirmation.presents(prompt:
/// inWindow:isWorktreesSheetPresented:host:)` is the pure, static, view-free
/// helper the sheet's `presentedPrompt` must be a one-line call to (SP-3's
/// shape); `PaneWorkspace.presentedTeardownPrompt(inWindow:)` is the model
/// read. The signature half of A2-P4 - `owningWindowID` is a non-optional
/// `let` with no default, so a prompt cannot be constructed without naming
/// a window - has no runnable falsification and is stated here as such.
/// That the view's `presentedPrompt` actually calls the helper is source
/// text no test here can see.
///
/// The model cases use a scripted git service and a scratch DerivedData
/// root (`PerWindowWorkspaceFixture.makeWorkspace(git:)`), so every probe
/// `presentTeardownPrompt` starts completes fast and touches nothing real;
/// each such test joins its probes before returning.
///
/// **T-5 (2026-09-20 Flaky Suite Repair): the join lost its wall clock,
/// and the assertion got stronger.** Both model cases used to end with
/// `#expect(await awaitTeardownProbeCompletions(atLeast: baseline + 2))`,
/// a 5 s POLLED CEILING. The work behind it is microseconds - one scripted
/// git call, one `contentsOfDirectory` that fails against a scratch root
/// that is never created, two actor hops - so a miss was never the probe
/// being slow. What consumed the budget was other `@MainActor` tests: Swift
/// Testing runs a synchronous `@MainActor @Test func ... throws` as one
/// uninterrupted main-actor block, and a body in that shape that spawns
/// subprocesses and calls `Process.waitUntilExit()` holds the main thread
/// for its whole duration, during which neither this poll nor the probes it
/// waits for can run at all. Both of these tests are among the five this
/// slice exists for, and both failed exactly that way.
///
/// `awaitAllTeardownProbesForTesting()` has no deadline: it joins every
/// probe this workspace started that has not run its final act, tracked OR
/// retired, so the wait costs exactly the probes' own duration and the
/// count that follows can be EXACT (`== baseline + 2`) rather than
/// `>= baseline + 2 within 5 s`. Failure rate structurally zero, and a
/// stronger assertion than the one it replaces.
///
/// *Falsifier for the mechanism (SP-F5):* delete the move into
/// `retiredTeardownProbeTasks` from `cancelCurrentTeardownProbe`. The join
/// then returns before the cancelled probe has finished and the exact
/// count reads `baseline + 1`. A clean red, not a hang.
///
/// **Precondition, and it is why `awaitTeardownProbeCompletions(atLeast:
/// timeout:)` stays on the type rather than being deleted:** the ceiling
/// -free join must never be called while a
/// `ScriptedGitWorktreeService.onStatusPorcelain` gate is installed and
/// unreleased, because a probe parked at a gate would wedge it. Neither
/// test here installs one. The gate tests in `AsyncTeardownPromptTests`
/// keep the polled join, and release before joining.
@MainActor
@Suite("Teardown prompt owner (P5.3 Amendment 2, A2-P4)")
struct WorktreeTeardownPromptOwnerTests {
    private typealias F = PerWindowWorkspaceFixture

    private func record(worktreePath: String = "/tmp/repo-worktrees/feature") -> WorktreeRecord {
        WorktreeRecord(repoPath: "/tmp/repo", worktreePath: worktreePath, branch: "feature", state: .active)
    }

    private func prompt(paneID: PaneID?, owningWindowID: WindowID) -> PaneWorkspace.WorktreeTeardownPrompt {
        PaneWorkspace.WorktreeTeardownPrompt(paneID: paneID, worktreeRecord: record(), measurements: .pending, changeCountMismatch: nil, owningWindowID: owningWindowID)
    }

    // MARK: - A2-P4: the static helper

    /// **T-A3-7, property A3-P7's host half (P5.3 Amendment 3, A3-4),
    /// replacing T-A2-4.** `presents(...)` is now a PURE HOST PARTITION
    /// over the four `(paneID nil-or-not) x (sheet up-or-not)`
    /// combinations: a `paneID == nil` prompt with the Worktrees sheet up
    /// resolves to `.worktreesSheet`, and every other combination to
    /// `.console`. Both hosts are asserted for every combination, so
    /// exactly four rows are `true` and four are `false` and a helper
    /// that returns one constant cannot pass.
    ///
    /// **Why the owner check left this helper.** A2-P4 named its
    /// falsifying edit as "delete the `prompt.owningWindowID == windowID`
    /// check from `WorktreeTeardownConfirmation.presentedPrompt`". That
    /// edit did not change production, because the owner check was
    /// DUPLICATED: `PaneWorkspace.presentedTeardownPrompt(inWindow:)`
    /// already filters on it before `presents(...)` re-checks it, so the
    /// named edit left the sheet's behaviour identical. A3-4 removes the
    /// unreachable copy rather than the reachable one, and the owner half
    /// of A3-P7 is pinned by `T-A2-13` and `T-A2-14` below, which drive
    /// the accessor that actually gates it.
    ///
    /// Production edit that makes it fail: drop the `prompt.paneID != nil`
    /// disjunct from `host(for:isWorktreesSheetPresented:)` - the
    /// `(hasPane: true, sheetOpen: true)` rows swap hosts.
    ///
    /// **RED by design at the stub**: the new 3-parameter overload
    /// returns `false` for every input, so all four `true` rows reject it.
    @Test(arguments: [
        (hasPane: true, sheetOpen: false, expectedHost: TeardownPromptHost.console),
        (hasPane: true, sheetOpen: true, expectedHost: TeardownPromptHost.console),
        (hasPane: false, sheetOpen: false, expectedHost: TeardownPromptHost.console),
        (hasPane: false, sheetOpen: true, expectedHost: TeardownPromptHost.worktreesSheet),
    ])
    func exactlyOneHostPresentsAPromptAndTheSheetOnlyTakesAPanelessOne(hasPane: Bool, sheetOpen: Bool, expectedHost: TeardownPromptHost) {
        let prompt = prompt(paneID: hasPane ? PaneID() : nil, owningWindowID: WindowID())
        let otherHost: TeardownPromptHost = expectedHost == .console ? .worktreesSheet : .console

        #expect(WorktreeTeardownConfirmation.presents(prompt: prompt, isWorktreesSheetPresented: sheetOpen, host: expectedHost), "the host that must present this prompt does not")
        #expect(!WorktreeTeardownConfirmation.presents(prompt: prompt, isWorktreesSheetPresented: sheetOpen, host: otherHost), "both hosts present the same prompt, so the sheet appears twice")
        // The helper and the partition it is now nothing but cannot
        // disagree: that IS the point of removing the owner term.
        #expect(WorktreeTeardownConfirmation.host(for: prompt, isWorktreesSheetPresented: sheetOpen) == expectedHost, "the partition itself disagrees with the expected host")
    }

    // MARK: - Row A2-R13: the owning window closes

    /// **T-A2-13, row A2-R13, RE-POINTED at property A3-P7 (P5.3
    /// Amendment 3, A3-4).** This body is unchanged and stays GREEN: it
    /// is declared here as a characterisation row, not an oversight. It
    /// becomes A3-P7's owner-half catcher because A3-4 makes
    /// `presentedTeardownPrompt(inWindow:)` the SINGLE owner gate, so
    /// A3-P7's falsifying edit ("delete `prompt.owningWindowID == id`
    /// from `presentedTeardownPrompt(inWindow:)`") moves this body's
    /// `presentedTeardownPrompt(inWindow: b) == nil` from `nil` to the
    /// prompt. A2-P4's own named edit pointed at the duplicated copy in
    /// the view helper and therefore bit nothing.
    ///
    /// A prompt owned by A is presentable by A
    /// (the positive control) and by nobody else; after A closes through
    /// production's own path, no OPEN window presents it - it is inert -
    /// and the next `presentTeardownPrompt` from B is B's. Production edit
    /// that makes it fail: make `presentedTeardownPrompt(inWindow:)` return
    /// `teardownPrompt` regardless of owner - B's read moves from `nil` to
    /// the prompt. **Accepted, not cleaned up**: nothing here pins whether
    /// `teardownPrompt` itself is cleared at the close; only that no open
    /// window can present it.
    @Test func closingTheOwningWindowLeavesThePromptPresentableByNoOpenWindow() async throws {
        let git = ScriptedGitWorktreeService()
        let workspace = try F.makeWorkspace(git: git)
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let baseline = workspace.completedTeardownProbeCountForTesting

        let owned = workspace.presentTeardownPrompt(paneID: nil, record: record(), inWindow: a)
        #expect(owned.owningWindowID == a, "the prompt does not name the window that asked")
        #expect(workspace.presentedTeardownPrompt(inWindow: a)?.id == owned.id, "the positive control: the owner cannot present its own prompt")
        #expect(workspace.presentedTeardownPrompt(inWindow: b) == nil, "a prompt A asked for is presentable by B")

        workspace.windows.noteWindowWillClose(a)
        try #require(workspace.windows.openWindowIDs == [b], "premise: only B is open")
        for open in workspace.windows.openWindowIDs {
            #expect(workspace.presentedTeardownPrompt(inWindow: open) == nil, "after its owner closed, the prompt is still presentable by an open window")
        }

        let next = workspace.presentTeardownPrompt(paneID: nil, record: record(), inWindow: b)
        #expect(next.owningWindowID == b)
        #expect(workspace.presentedTeardownPrompt(inWindow: b)?.id == next.id, "the next prompt, asked for by B, is not B's")

        // T-5. See this suite's header for why this join changed shape.
        await workspace.awaitAllTeardownProbesForTesting()
        #expect(workspace.completedTeardownProbeCountForTesting == baseline + 2, "expected exactly the two probes this body started to have run their final act; the counter reads \(workspace.completedTeardownProbeCountForTesting) against a baseline of \(baseline)")
        #expect(workspace.retiredTeardownProbeCountForTesting == 0, "SP-F6: the retired-probe map did not self-empty; it holds \(workspace.retiredTeardownProbeCountForTesting) entries after every probe ran its final act")
    }

    // MARK: - Row A2-R14: two windows each start a teardown

    /// **T-A2-14, rows A2-R14 and A3-R4, RE-POINTED at property A3-P7.**
    /// Unchanged and GREEN by design, a declared characterisation row:
    /// A3-1 changes nothing about two windows each starting a teardown
    /// (last wins, owner on the value), and `fake1.signals.isEmpty` is
    /// what says the safe direction held.
    ///
    /// A presents a prompt for its pane, then B
    /// presents one for its pane: last wins - A's read is `nil`, B's is
    /// the second prompt, there is still exactly ONE `teardownPrompt`, and
    /// nothing destructive happened to either pane (no signal, both still
    /// in `panes`, both running). Production edit that makes it fail: key
    /// `presentedTeardownPrompt(inWindow:)` on the pane's hosting window
    /// rather than the owner (with the pane hosted in A, A's read stays
    /// non-nil after B's presentation replaced it); keep a prompt per
    /// window (A's read stays the first prompt).
    @Test func aSecondWindowsTeardownPromptReplacesTheFirstWindowsWithoutActingOnEitherPane() async throws {
        let git = ScriptedGitWorktreeService()
        let workspace = try F.makeWorkspace(git: git)
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        let w1 = try F.createWorkstream(workspace, "One")
        let w2 = try F.createWorkstream(workspace, "Two")
        workspace.windows.host(workstream: w1, in: a)
        workspace.windows.host(workstream: w2, in: b)
        let p1 = try F.openRunningPane(workspace, "P1", in: w1, select: true)
        let p2 = try F.openRunningPane(workspace, "P2", in: w2, select: true)
        let fake1 = try F.port(for: p1)
        let fake2 = try F.port(for: p2)
        let baseline = workspace.completedTeardownProbeCountForTesting

        let first = workspace.presentTeardownPrompt(paneID: p1.id, record: record(worktreePath: "/tmp/repo-worktrees/one"), inWindow: a)
        #expect(workspace.presentedTeardownPrompt(inWindow: a)?.id == first.id, "the positive control: A cannot present the prompt it asked for")

        let second = workspace.presentTeardownPrompt(paneID: p2.id, record: record(worktreePath: "/tmp/repo-worktrees/two"), inWindow: b)

        #expect(workspace.presentedTeardownPrompt(inWindow: a) == nil, "the earlier window's sheet did not disappear when a later window started a teardown")
        #expect(workspace.presentedTeardownPrompt(inWindow: b)?.id == second.id)
        #expect(workspace.teardownPrompt?.id == second.id, "more than one prompt exists, or the wrong one survived")
        #expect(fake1.signals.isEmpty, "the superseded prompt's pane was signalled")
        #expect(fake2.signals.isEmpty)
        #expect(workspace.panes.count == 2, "a pane was closed by a prompt being replaced")
        #expect(p1.state == .running)
        #expect(p2.state == .running)

        // T-5. The first prompt's probe is genuinely CANCELLED here (the
        // second `presentTeardownPrompt` does that through production's own
        // path), so this body is the one that distinguishes a join that
        // waits for a retired probe from one that only waits for tracked
        // ones. See this suite's header.
        await workspace.awaitAllTeardownProbesForTesting()
        #expect(workspace.completedTeardownProbeCountForTesting == baseline + 2, "expected exactly the two probes this body started - the cancelled one included - to have run their final act; the counter reads \(workspace.completedTeardownProbeCountForTesting) against a baseline of \(baseline)")
        #expect(workspace.retiredTeardownProbeCountForTesting == 0, "SP-F6: the retired-probe map did not self-empty after a supersession; it holds \(workspace.retiredTeardownProbeCountForTesting) entries")
    }
}
