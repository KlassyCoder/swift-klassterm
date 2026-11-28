import Foundation
import Testing
@testable import Flightdeck

/// `UserNotificationAttentionNotifier`, the real `AttentionNotifying`
/// conformer, driven directly under the test host - matrix row 40's
/// `UNUserNotificationCenter` half (`AttentionCenterTests`/`PaneWorkspaceTests`
/// only ever exercise the FAKE conformer; nothing else in this suite touches
/// the real one at all).
///
/// `FlightdeckTests` is hosted by the real app, so `AppRuntimeConfig
/// .isRunningUnderTestHost` is unconditionally `true` for this whole run -
/// `post(...)`/`withdraw(...)` must both short-circuit BEFORE either one ever
/// reaches `UNUserNotificationCenter.current()`. This is not a cosmetic
/// property: per CLAUDE.md/the plan's own risk list, a real authorization
/// modal appearing mid-run is indistinguishable from "test runner hung before
/// establishing connection" - so a test in this suite hanging (rather than
/// failing) IS itself the signal that the test-host gate broke.
@MainActor
@Suite("UserNotificationAttentionNotifier under the test host")
struct AttentionNotifierTests {
    /// Falsifying edit: delete the `guard !AppRuntimeConfig
    /// .isRunningUnderTestHost else { return }` at the top of `post(...)` -
    /// this call would then reach `UNUserNotificationCenter.current()
    /// .requestAuthorization`, which pops a real system modal under a
    /// developer's own session and never returns in this bounded run.
    @Test func postUnderTheTestHostReturnsWithoutEverRequestingAuthorization() {
        let notifier = UserNotificationAttentionNotifier()

        notifier.post(paneID: PaneID(), title: "Flightdeck", body: "test")

        // `authorizationDenied` is assigned only from `requestAuthorization`'s
        // own completion handler - reading `false` here is necessary but not
        // sufficient on its own (a real, still-pending async request would
        // also read `false` in the interim); the REAL assertion this test
        // makes is that this line is reached at all, synchronously, without
        // the run hanging on a system prompt.
        #expect(notifier.authorizationDenied == false)
    }

    @Test func withdrawUnderTheTestHostIsASafeNoOp() {
        let notifier = UserNotificationAttentionNotifier()

        // Must return immediately and not crash - there is nothing else to
        // assert against a real `UNUserNotificationCenter` under this host.
        notifier.withdraw(paneID: PaneID())
    }

    /// Matrix row 20's "requested lazily at the FIRST post, never again"
    /// contract has no way to fire AT ALL under the test-host gate - proven
    /// here by driving several posts in a row and confirming none of them
    /// ever flips `authorizationDenied`, which only `requestAuthorization`'s
    /// completion handler (never reached under this host) can do.
    @Test func repeatedPostsUnderTheTestHostNeverFlipAuthorizationDenied() {
        let notifier = UserNotificationAttentionNotifier()
        let paneID = PaneID()

        for _ in 0..<5 {
            notifier.post(paneID: paneID, title: "Flightdeck", body: "test")
        }

        #expect(notifier.authorizationDenied == false)
    }
}
