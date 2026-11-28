import Foundation
@testable import Flightdeck

/// A scripted `AttentionNotifying` conformer - lets `AttentionCenterTests`
/// assert on `notifier.post`/`.withdraw` calls without ever touching the
/// real `UNUserNotificationCenter`, matching `FakeChildProcessPort`'s own
/// precedent one layer down (P1 plan section 3).
///
/// `@MainActor`, matching `AttentionNotifying`'s own isolation requirement -
/// `FlightdeckTests` does not carry the app target's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default, so this must be
/// explicit.
@MainActor
final class FakeAttentionNotifier: AttentionNotifying {
    private(set) var posts: [(paneID: PaneID, title: String, body: String)] = []
    private(set) var withdrawals: [PaneID] = []
    var authorizationDenied = false

    func post(paneID: PaneID, title: String, body: String) {
        posts.append((paneID: paneID, title: title, body: body))
    }

    func withdraw(paneID: PaneID) {
        withdrawals.append(paneID)
    }
}
