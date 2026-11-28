import Foundation
import Testing
@testable import Flightdeck

/// Review item 4: `ConsoleRootView.needsYouControlLabel(count:)` exists, per
/// its own doc comment, "so the label is testable independent of the view
/// body", and nothing tested it - the indirection bought nothing. The
/// control renders this text beside `exclamationmark.triangle.fill` and is
/// always enabled, including at zero (plan section 4.4: at zero the popover
/// carries the A3 footer, the only place the app says "N panes cannot
/// report attention"), so the zero label must be a real, non-empty string.
///
/// `@MainActor` explicitly: `ConsoleRootView` is a SwiftUI `View` in the app
/// target, main-actor isolated under `SWIFT_DEFAULT_ACTOR_ISOLATION`, and
/// `FlightdeckTests` does not inherit that default.
@MainActor
@Suite("Needs-you control label")
struct NeedsYouControlLabelTests {
    /// Falsifying edits: drop the count from the label (`"Needs you"` for
    /// every input); return `""` at zero (the control would render as a
    /// bare icon exactly when its popover is the only path to the A3
    /// footer); pluralise or reword so the label shifts width as the count
    /// changes.
    @Test(arguments: [
        (0, "Needs you: 0"),
        (1, "Needs you: 1"),
        (20, "Needs you: 20"),
    ])
    func labelNamesTheCountIncludingZero(count: Int, expected: String) {
        #expect(ConsoleRootView.needsYouControlLabel(count: count) == expected)
    }
}
