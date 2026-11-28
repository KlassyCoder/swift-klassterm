import Foundation
import os
import Testing
@testable import Flightdeck

/// P4b-1's fifth defect, wired end to end through `PaneWorkspace
/// .prepareWorktreeTeardownPrompt` - `DerivedDataTeardownSequencingTests`
/// covers the coordinator's own disk cleanup step; this file is the ONE
/// thing only `PaneWorkspace` itself can prove, since `derivedDataRoot`
/// (from `derivedDataRootOverride`) and the `Task.detached` wrapping both
/// live on `buildTeardownPrompt`, not on the coordinator.
@MainActor
@Suite("PaneWorkspace disk cleanup wiring")
struct PaneWorkspaceDiskCleanupWiringTests {
    private func makeTempRoot() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-pane-workspace-disk-cleanup-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Incremented only from the main actor - the whole point is to
    /// observe main-actor SCHEDULING opportunities, not merely to count
    /// safely from anywhere.
    @MainActor
    private final class MainActorPingCounter {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    /// The release K8's gated freeze waits on. Armed at the probe's git
    /// gate; fired by the first ping iteration that runs after it.
    @MainActor
    private final class FreezeRelease {
        let semaphore = DispatchSemaphore(value: 0)
        var armed = false
        private(set) var fired = false
        func fireIfArmed() {
            guard armed, !fired else { return }
            fired = true
            semaphore.signal()
        }
    }

    /// Every call of the gated freeze, accumulated (never last-writer-wins):
    /// how many there were, whether ANY ran on the main thread, whether ANY
    /// wait expired, and whether any wait expired before the probe's git
    /// gate had been reached.
    private struct FreezeObservation: Sendable {
        var calls = 0
        var anyOnMainThread = false
        var anyWaitTimedOut = false
        var anyTimedOutBeforeGate = false
    }

    /// **K8, recovery matrix row 58 / SP-7.** Proves the async prompt's
    /// probe (`resolveTeardownMeasurements`) genuinely LEAVES the main actor
    /// for its freeze-and-size walk, rather than merely being wrapped in
    /// syntax that looks like it does.
    ///
    /// **Rewritten at the async-teardown-prompt slice (2026-09-11).** The
    /// P4b-1 version counted main-actor "ping" turns across an
    /// `await prepareWorktreeTeardownPrompt(...)` that itself awaited the
    /// walk. That function now returns synchronously (the prompt is
    /// presented `.pending` and the walk runs in a separate probe `Task`),
    /// so the old fixture would have gone red on CORRECT code: with no
    /// suspension between starting the ping task and cancelling it, the
    /// ping never got a turn and `count > 0` failed. The plan's claim that
    /// K8's assertion did not change was wrong; only its falsifying edit
    /// survives.
    ///
    /// The new discriminator, with the same "provably zero" shape: the
    /// ping count is sampled TWICE from inside the probe's own execution -
    /// once at the git-status gate (`onStatusPorcelain`, which runs inside
    /// the probe task, before the walk is awaited) and once at the
    /// write-back (`withObservationTracking`'s `onChange` fires
    /// synchronously, on the main actor, as `teardownPrompt` is mutated).
    /// If the walk runs detached, the probe suspends on the detached
    /// handle between those two points, the main actor is free, and the
    /// ping advances: delta > 0. If the walk ran ON the main actor, the
    /// probe never suspends between the gate and the write-back (a
    /// same-actor `async` call does not hop), so the ping cannot run even
    /// once: delta is exactly 0. The gated freeze below makes the detached
    /// case's advance hold by construction, not by timing: the freeze
    /// cannot return before a ping iteration that began after the gate
    /// has run, and the write-back cannot happen before the freeze
    /// returns, so `writeBack > gate` by program order.
    ///
    /// **AM-4 (reworded 2026-09-22, Main-Actor Test Load Amendments 2 and
    /// 3).** K8 must run the REAL `DerivedDataSweeper.freeze` and must
    /// prove that it runs off the main actor. The ban on an instant
    /// override stands. A recording-only or canned
    /// `derivedDataFreezeOverride` is still forbidden in K8: it returns at
    /// once, so it would pass even if run ON the main actor. K8 may
    /// install the override only as a GATE that (1) calls the real
    /// `freeze`; (2) when called off the main thread, waits until a ping
    /// iteration that began after the probe's git gate has released it,
    /// bounded by a 10 s wait that K8 asserts never expires; (3) when
    /// called on the main thread, where no release can ever come, records
    /// that and returns at once; and (4) records every call. So the gate
    /// is never instant on the path where the walk is detached, and on the
    /// main thread K8 reddens on the recorded thread.
    ///
    /// What changed: K8 used to rely on the 4,000-file walk still running
    /// when the probe reached its `.value` await. That was a timing
    /// assumption, and it failed on the build host when the probe's own
    /// main-actor job stalled longer than the walk (Amendment 1). The gate
    /// makes that ordering hold by construction. The 4000-file candidate
    /// is kept so K8 runs the real walk; it no longer carries timing.
    /// The gate's 10 s wait is the only way out that bypasses the
    /// release, and K8 asserts it never expires: in correct code it can
    /// expire only if the main actor gets no turn at all for 10 s after
    /// the probe suspends, which is a finding in its own right, not noise.
    ///
    /// **This covers the PROMPT side only.** `WorktreeTeardownCoordinator
    /// .runSteps`'s own recompute-and-delete is a SEPARATE hazard with its
    /// own test, `DerivedDataTeardownSequencingTests`' K12.
    ///
    /// **The join is deterministic, never a wall clock (AM-11, P5.3
    /// amendment 1; property AM-P18).** This test used to wait through
    /// `awaitTeardownPromptResolution()`, the 5 s polled ceiling its 29
    /// sibling callers still use. It is the ONLY caller that also spins a
    /// tight, unbounded main-actor ping loop for the whole wait AND runs
    /// the real 4,000-file `.utility` walk, so under a saturated build box
    /// the walk is deprioritised while the spinner burns a core for the
    /// full ceiling: measured 2 red runs in 5 at `f93d985`. The ceiling is
    /// not relaxed for anyone; this one caller joins the probe's own
    /// tracked `Task` via `awaitCurrentTeardownProbeForTesting()` instead,
    /// so the spinner lives exactly as long as the probe. The ping loop
    /// stays tight (`await Task.yield()`, no sleep interval): a sleeping
    /// ping would make `writeBack > gate` depend on the walk outlasting
    /// the tick, a wall-clock assumption this property does not carry.
    /// `TeardownAuthorizationConstructionScanTests
    /// .k8JoinsTheProbeTaskAndNeverPollsTheWallClockCeiling` is the
    /// tripwire that keeps the polled helper out of this body.
    ///
    /// Falsifying edits, in `resolveTeardownMeasurements` (Main-Actor Test
    /// Load, Amendment 3, section C-2). M-1, un-detach: replace the
    /// probe's `Task.detached(priority: .utility)` around `freeze(root,
    /// worktreePath)` with a bare `let derivedData = freeze(root,
    /// worktreePath)` and delete `let derivedData = await
    /// freezeHandle.value`. Under `SWIFT_DEFAULT_ACTOR_ISOLATION =
    /// MainActor` the walk then runs ON the main actor inside the probe's
    /// job: the thread flag is `true`, no timeout is paid, and the delta
    /// is 0. M-1b, a main-actor `Task` in place of `Task.detached`: the
    /// thread flag is `true`, no timeout, and the delta may be > 0, so
    /// only the thread assertion reddens (the pre-2026-09-22 K8 could
    /// pass this one). M-2, the walk detached but the main thread blocked
    /// synchronously until it finishes, after the git gate: the thread
    /// flag is `false`, the 10 s wait expires with the gate already
    /// reached (armed, but no main-actor turn can fire the release), and
    /// the delta is 0. P4b-1's fifth defect, the freeze awaited BEFORE the
    /// git read: the thread flag is `false`, the 10 s wait expires with
    /// the gate NOT yet reached (the release was never armed), and the
    /// delta is 0 with a large gate count. MF-3, a second freeze call on
    /// the main actor ahead of the detached one: the thread flag is `true`
    /// (flags are OR-accumulated), no timeout, the delta is > 0, and the
    /// call count is 2. Two shapes pay the 10 s: M-2, and the fifth
    /// defect. The timeout message names which, from whether the git gate
    /// had been reached when the wait expired.
    ///
    /// **Blind spot (partly guarded).** K8 always installs the gate, so no
    /// test runs the probe with `derivedDataFreezeOverride == nil` under a
    /// thread or turn check. A production edit that makes the probe behave
    /// differently when the override is absent would escape K8.
    /// Nor does K8 ever execute the `??` fallback closure, so an on-main
    /// hop written INSIDE that closure (MF-6: wrapping its walk in
    /// `DispatchQueue.main.sync`) is invisible to K8 however the probe
    /// body is shaped. `DerivedDataFreezeSeamScanTests` guards both, by
    /// source text only: the identifier may be read only in the one `??`
    /// fallback expression, that fallback closure must be exactly the bare
    /// `DerivedDataSweeper.freeze(root: root, worktreePath: worktreePath)`
    /// call, the resolved `freeze` may be called only inside the probe's
    /// `Task.detached`, and that handle may be awaited only after the git
    /// read. **Still unguarded:** a branch on some OTHER test-only signal
    /// (`derivedDataRootOverride`, `spawnPermittedOverride`, an
    /// environment check), or on the override through a helper the scan
    /// does not read; a respelled resolved call (the scan matches the
    /// exact spelling; K8's call count still covers it on the gated path);
    /// a git read reordered in a way the scan's text-position comparison
    /// cannot see (see the scan's own header); and, inferred rather than
    /// measured, an on-main hop inside `DerivedDataSweeper.freeze` itself.
    /// Corrected 2026-09-22 (Main-Actor Test Load, Amendment 3 doc pass -
    /// this used to say only the thread flag misses it): the delta
    /// assertion cannot see it either, because the release fires before
    /// `freeze` is entered, so `writeBack > gate` already holds and K8
    /// stays fully green regardless of where inside `freeze` the hop
    /// lands. Resolving the override once in `init` would close the named
    /// branch shape structurally. That is a production edit, deferred
    /// (Main-Actor Test Load, Amendment 3).
    @Test func theFreezeAndSizeMeasurementDoNotStarveTheMainActor() async throws {
        let root = makeTempRoot()
        let derivedDataRoot = root.appendingPathComponent("DerivedData", isDirectory: true)
        let worktreeDir = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        let worktreePath = try CanonicalPathGuard.canonical(worktreeDir.path)
        let projectFile = worktreePath + "/Flightdeck.xcodeproj"

        let candidate = derivedDataRoot.appendingPathComponent("Flightdeck-large", isDirectory: true)
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        let plist = ["WorkspacePath": projectFile]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: candidate.appendingPathComponent("info.plist"))
        let fileData = Data("x".utf8)
        for index in 0..<4000 {
            try fileData.write(to: candidate.appendingPathComponent("file-\(index).txt"))
        }

        let git = ScriptedGitWorktreeService()
        let worktreeStore = InMemoryWorktreeStore()
        let release = FreezeRelease()
        let releaseSemaphore = release.semaphore
        let observation = OSAllocatedUnfairLock<FreezeObservation>(initialState: FreezeObservation())
        // Set by the git gate. The override runs off the main actor, so it
        // cannot read `release.armed`; this is what it reads instead.
        let gateReached = OSAllocatedUnfairLock(initialState: false)
        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            worktreeStore: worktreeStore,
            portFactory: { FakeChildProcessPort() },
            gitService: git,
            gitPathResolver: { "/usr/bin/env" },
            derivedDataRootOverride: derivedDataRoot,
            // The gated freeze: waits until the main actor has had a turn after
            // the probe's git gate, then runs the REAL walk. Never instant, never
            // canned - AM-4 as reworded (Main-Actor Test Load, Amendment 2).
            derivedDataFreezeOverride: { root, worktreePath in
                let onMainThread = Thread.isMainThread
                // On the main thread no release can ever come (firing needs a
                // main-actor turn): record and fall through rather than burn 10 s.
                let timedOut = onMainThread ? false : (releaseSemaphore.wait(timeout: .now() + .seconds(10)) == .timedOut)
                let gateSeen = gateReached.withLock { $0 }
                observation.withLock {
                    $0.calls += 1
                    $0.anyOnMainThread = $0.anyOnMainThread || onMainThread
                    $0.anyWaitTimedOut = $0.anyWaitTimedOut || timedOut
                    $0.anyTimedOutBeforeGate = $0.anyTimedOutBeforeGate || (timedOut && !gateSeen)
                }
                return DerivedDataSweeper.freeze(root: root, worktreePath: worktreePath)
            },
            spawnPermittedOverride: true
        )
        let record = WorktreeRecord(repoPath: root.appendingPathComponent("repo").path, worktreePath: worktreePath, branch: "feature", state: .active)
        try worktreeStore.insert(record)
        workspace.worktrees.load()
        // P5.3 Amendment 3: this fixture claimed no window before A3-1 -
        // `prepareWorktreeTeardownPrompt(forWorktree:)`'s un-windowed
        // sibling is deleted, so a real window is needed to drive it.
        let window = workspace.windows.claimWindow()

        let counter = MainActorPingCounter()
        // Sampled from INSIDE the probe, at the git gate (before the walk
        // is awaited). No suspension here - the gate must not itself hand
        // the ping a turn. Arming the release in the same statement means
        // only a ping iteration that begins AFTER the gate can free the walk.
        var countAtGate: Int?
        git.onStatusPorcelain = { _ in countAtGate = counter.count; gateReached.withLock { $0 = true }; release.armed = true }

        let pingTask = Task { @MainActor in
            while !Task.isCancelled {
                counter.increment()
                release.fireIfArmed()
                await Task.yield()
            }
        }

        let presented = await workspace.prepareWorktreeTeardownPrompt(forWorktree: record.id, inWindow: window)
        #expect(presented != nil) // setup

        // Sampled from INSIDE the probe's write-back: `onChange` fires
        // synchronously on the mutating (main) actor, before the value
        // changes, one shot.
        var countAtWriteBack: Int?
        withObservationTracking {
            _ = workspace.teardownPrompt
        } onChange: {
            MainActor.assumeIsolated {
                countAtWriteBack = counter.count
            }
        }

        // AM-11: a deterministic join on the probe's own Task, never a
        // polled wall-clock ceiling - see the doc comment above. The
        // `.resolved` check below is what asserts; this only waits.
        await workspace.awaitCurrentTeardownProbeForTesting()
        pingTask.cancel()
        _ = await pingTask.value

        let gate = try #require(countAtGate, "the probe never reached the git status gate")
        let writeBack = try #require(countAtWriteBack, "the probe never wrote its measurements back")
        guard case .resolved(_, _, let derivedData) = try #require(workspace.teardownPrompt).measurements else {
            Issue.record("the probe must have resolved the prompt")
            return
        }
        #expect(derivedData.matches.count == 1) // setup: the walk had a real candidate to walk
        let seen = observation.withLock { $0 }
        let freezeCalls = seen.calls
        try #require(freezeCalls > 0, "the probe never entered the freeze")
        #expect(freezeCalls == 1, "the probe ran the freeze \(freezeCalls) times - one walk per probe is the contract, and a second call can hide an on-main walk behind a gated, detached one")
        let freezeRanOnMainThread = seen.anyOnMainThread
        #expect(freezeRanOnMainThread == false, "the DerivedData freeze ran ON the main thread - the probe's freeze-and-size walk is not detached (SP-7a)")
        let freezeWaitTimedOut = seen.anyWaitTimedOut
        let timeoutCause = seen.anyTimedOutBeforeGate
            ? "the probe awaited the freeze BEFORE reaching its git gate, so the release was never armed - the walk and the git read are serialised (SP-7b ordering, P4b-1's fifth defect)"
            : "the release was armed at the git gate but no main-actor turn came for 10 s - either the ping no longer fires the release (fixture regression) or the main actor was blocked while the detached walk waited"
        #expect(freezeWaitTimedOut == false, "the gated freeze's 10 s wait expired: \(timeoutCause)")
        let deltaCause = freezeWaitTimedOut ? timeoutCause : "the freeze-and-size walk is not genuinely detached"
        #expect(writeBack > gate, "the main actor got ZERO turns between the probe's git gate and its write-back (gate \(gate), write-back \(writeBack), freeze calls \(freezeCalls), on main thread: \(freezeRanOnMainThread), wait timed out: \(freezeWaitTimedOut)) - \(deltaCause)")
    }
}
