import Foundation
import Network
import Testing
@testable import Flightdeck

/// `HookListener`'s own state machine (`handleListenerState(_:)` over
/// `NWListener.State`), driven directly with synthetic states rather than
/// only through a real socket - the exact gap the P3 review named as F4:
/// this suite did not exist at all before the review, which is how the
/// `start()`-also-resets-`hasRetriedSinceLastReady` bug (an infinite
/// `.waiting` retry loop that never reaches `.failed`, so
/// `lastListenerFailure` never surfaces and matrix row 2's banner never
/// appears) shipped with zero coverage. `handleListenerState` is
/// `internal`, not `private`, exactly so this suite can call it directly.
///
/// **Each test `stop()`s its own listener before returning.**
/// `handleListenerState(.waiting(...))` genuinely calls `retry()` ->
/// `stop()` + `start()`, which spins up a REAL (if momentary, loopback-only,
/// ephemeral-port) `NWListener` - `PaneWorkspace.bootstrap()` avoids this
/// under the test host by gating `attention.start()` itself (see
/// `PaneWorkspaceTests.bootstrapNeverStartsTheAttentionListenerUnderTheTestHost`),
/// but `HookListener` itself is deliberately NOT self-gating (the plan's
/// own file table only hard-gates `AttentionNotifier`, never `HookListener`),
/// so a dedicated suite exercising the listener's own state machine is
/// expected to do this. Plan step 1.5 measured that a loopback-only
/// `NWListener` does not trigger a macOS Application Firewall prompt, which
/// is what makes this safe to do inside an unattended test run.
@MainActor
@Suite("HookListener state machine")
struct HookListenerTests {
    /// Matrix row 3, and **the F4 fix itself**: ONE automatic retry on
    /// `.waiting`, then `.failed` - never an infinite loop. Falsifying edit:
    /// restore `hasRetriedSinceLastReady = false` at the top of `start()` -
    /// this test would then see `state` land back at `.starting` (not
    /// `.failed`) after the SECOND `.waiting`, because `retry()`'s own call
    /// to `start()` would have silently re-armed the one-shot retry flag.
    @Test func waitingRetriesExactlyOnceThenFails() {
        let listener = HookListener()
        defer { listener.stop() }

        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))
        // The one automatic retry: `retry()` -> `stop()` (-> `.idle`) ->
        // `start()` (-> `.starting`).
        #expect(listener.state == .starting)

        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))
        guard case .failed = listener.state else {
            Issue.record("expected .failed after the second .waiting, got \(listener.state)")
            return
        }
    }

    /// The negative pairing: a THIRD `.waiting` after already `.failed` must
    /// not retry again either.
    @Test func aThirdWaitingAfterAlreadyFailedStaysFailed() {
        let listener = HookListener()
        defer { listener.stop() }
        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))
        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))
        guard case .failed = listener.state else {
            Issue.record("setup: expected .failed, got \(listener.state)")
            return
        }

        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))

        guard case .failed = listener.state else {
            Issue.record("expected .failed to persist, got \(listener.state)")
            return
        }
    }

    /// `.failed(...)` (a hard failure, not `.waiting`) must reach `.failed`
    /// immediately, with no retry attempted at all.
    @Test func aHardFailedStateNeverRetries() {
        let listener = HookListener()
        defer { listener.stop() }

        listener.handleListenerState(.failed(NWError.posix(.EADDRINUSE)))

        guard case .failed = listener.state else {
            Issue.record("expected .failed, got \(listener.state)")
            return
        }
    }

    /// `.cancelled`/`.setup` are both explicit no-ops - `state` must not
    /// move at all.
    @Test func cancelledAndSetupAreNoOps() {
        let listener = HookListener()
        defer { listener.stop() }
        #expect(listener.state == .idle) // setup

        listener.handleListenerState(.cancelled)
        #expect(listener.state == .idle)

        listener.handleListenerState(.setup)
        #expect(listener.state == .idle)
    }

    /// A LATER `.waiting`, after the listener has genuinely reached `.ready`
    /// in between, gets its OWN single retry - `hasRetriedSinceLastReady`
    /// must be scoped to "since the last `.ready`," never "ever."
    /// `handleListenerState(.ready)` resets the flag UNCONDITIONALLY, before
    /// its own port-read guard, so this holds even when (as here) `.ready`
    /// is driven synthetically and lands on the "no assigned port" failure
    /// branch rather than a genuine `.ready(port:)` - the property under
    /// test is the flag reset, not the resulting state of this one call.
    @Test func waitingAfterAGenuineReadyGetsItsOwnFreshRetry() {
        let listener = HookListener()
        defer { listener.stop() }
        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))
        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))
        guard case .failed = listener.state else {
            Issue.record("setup: expected .failed, got \(listener.state)")
            return
        }

        listener.handleListenerState(.ready)

        listener.handleListenerState(.waiting(NWError.posix(.EADDRINUSE)))
        // The fresh retry, not an immediate `.failed` - proves the flag was
        // actually reset by the intervening `.ready`, not merely that this
        // is the listener's first-ever `.waiting`.
        #expect(listener.state == .starting)
    }
}
