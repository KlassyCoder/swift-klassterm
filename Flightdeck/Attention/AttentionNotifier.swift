import Foundation
import UserNotifications
import os

/// The backstop the user sees when a pane raises needs-you while the app is
/// backgrounded (`AttentionCenter.route`'s `!isAppActive` branch, matrix row
/// 18). A protocol, not a concrete type directly, so `AttentionCenterTests`
/// can substitute `FakeAttentionNotifier` and assert on calls without ever
/// touching the real `UNUserNotificationCenter` - which, per this file's own
/// hard test-host gate, must never happen under `xcodebuild test` regardless
/// (CLAUDE.md's "the test host is the real app" - a modal authorization
/// prompt appearing mid-test-run is indistinguishable from the documented
/// "test runner hung before establishing connection" failure and has
/// already cost this project two false-regression investigations for a
/// DIFFERENT cause; this gate exists so notifications are never a second
/// one).
@MainActor
protocol AttentionNotifying: AnyObject {
    /// Posts (or REPLACES, since `identifier == paneID.rawValue.uuidString`)
    /// a user notification. Requests authorization lazily on the FIRST call
    /// ever made to this method (matrix row 20), never at app launch.
    ///
    /// **Corrected at the P3 review (F6): this does NOT yet name the
    /// workstream.** Matrix row 18's own wording is "naming workstream +
    /// pane," but `PaneSession` carries no workstream NAME, only
    /// `workstreamID` - `AttentionCenter.route`'s one production caller
    /// composes `body` from `pane.displayName` alone today. Recorded as
    /// open, not implemented in this round; see that call site's own
    /// comment.
    func post(paneID: PaneID, title: String, body: String)
    /// Matrix row 21: withdraws a previously-posted notification for this
    /// pane - `PaneSession.dischargeAttention()`'s one side effect beyond
    /// clearing `attentionSignal`.
    func withdraw(paneID: PaneID)
    /// `true` once a real authorization request has come back denied.
    /// Matrix row 19: the in-app badge/count/shortcut are entirely
    /// unaffected by this - it drives ONE dismissible banner
    /// (`ConsoleRootView`), and this notifier NEVER re-prompts once denied.
    var authorizationDenied: Bool { get }
}

/// The real, `UNUserNotificationCenter`-backed conformer - the only one that
/// ships in the app. `@Observable` so a SwiftUI view reading
/// `.authorizationDenied` through `AttentionCenter.notifier` (an `any
/// AttentionNotifying` existential) still gets Observation's normal
/// invalidation: dispatch to this concrete type's generated accessor is what
/// actually calls the Observation registrar, regardless of how many
/// existential/protocol layers the read went through to get there.
@MainActor
@Observable
final class UserNotificationAttentionNotifier: AttentionNotifying {
    private(set) var authorizationDenied = false

    /// Guards the "lazily at the FIRST post, never at launch" contract
    /// (matrix row 20): flips to `true` the moment authorization has been
    /// requested once, so a SECOND `post(...)` call - even one that arrives
    /// before the first request's completion handler has returned - checks
    /// the CURRENT settings instead of prompting the user a second time.
    @ObservationIgnored
    private var hasRequestedAuthorization = false

    func post(paneID: PaneID, title: String, body: String) {
        guard !AppRuntimeConfig.isRunningUnderTestHost else {
            // See this file's own header comment - never touch
            // `UNUserNotificationCenter` under the test host, full stop.
            Log.attention.info("UserNotificationAttentionNotifier: post skipped under the test host")
            return
        }
        withAuthorization { granted in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            // `identifier = pane uuid` (matrix row 18): a second raise for
            // the SAME pane replaces the previous notification rather than
            // stacking a duplicate one banner-flooding the user.
            let request = UNNotificationRequest(identifier: paneID.rawValue.uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request) { error in
                if let error {
                    Log.attention.error("UserNotificationAttentionNotifier: add(_:) failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    func withdraw(paneID: PaneID) {
        guard !AppRuntimeConfig.isRunningUnderTestHost else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [paneID.rawValue.uuidString])
    }

    /// `granted` reflects the CURRENT authorization status either way:
    /// freshly requested (first call) or read back from
    /// `getNotificationSettings` (every later call) - matrix row 19: NEVER
    /// re-prompts once denied, this is what enforces that, since
    /// `requestAuthorization` itself is only ever invoked from the `!hasRequestedAuthorization`
    /// branch below, exactly once per app run.
    ///
    /// **P3 review, "minor" items: `authorizationDenied` must be written
    /// through on THIS branch too**, not only from `requestAuthorization`'s
    /// own completion handler below. Before this fix, a user who granted
    /// permission once and then revoked it in System Settings would never
    /// see `authorizationDenied` flip `true` again - every LATER `post(...)`
    /// call takes this `getNotificationSettings` branch (never
    /// `requestAuthorization` again, by design), computed `granted` for the
    /// notification decision itself, and then silently discarded it instead
    /// of updating the property `ConsoleRootView`'s row-19 banner binds to.
    private func withAuthorization(_ completion: @escaping (Bool) -> Void) {
        guard !hasRequestedAuthorization else {
            UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
                let granted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
                // `[weak self]` on the TASK, not a reference to the enclosing
                // closure's captured `self` from inside it: the latter is
                // "reference to captured var 'self' in concurrently-executing
                // code", a warning today and an error under the Swift 6
                // language mode. Release's whole-module pass catches this;
                // Debug's per-file compilation does not (CLAUDE.md's standing
                // warning, and plan risk 7).
                Task { @MainActor [weak self] in
                    self?.authorizationDenied = !granted
                    completion(granted)
                }
            }
            return
        }
        hasRequestedAuthorization = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            // Same capture discipline as the branch above.
            Task { @MainActor [weak self] in
                if let error {
                    Log.attention.error("UserNotificationAttentionNotifier: requestAuthorization failed: \(String(describing: error), privacy: .public)")
                }
                self?.authorizationDenied = !granted
                completion(granted)
            }
        }
    }
}
