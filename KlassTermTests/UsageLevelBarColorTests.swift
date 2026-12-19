import SwiftUI
import Testing
@testable import KlassTerm

/// Usage Threshold Preferences D9 (absorbing the 2026-12-17 deferred
/// finding 4): the level-to-colour mapping is `UsageLevel.barColor`,
/// shared by the footer bar and the Settings swatches, so it can be pinned
/// by behaviour rather than only by source text. Rows R48 and R50.
///
/// `@MainActor` because the app target's default isolation makes
/// `barColor` main-actor isolated and the test target has no default.
@MainActor
@Suite("Usage level bar colour")
struct UsageLevelBarColorTests {

    /// **R50 (premise for R48).** `Color` equality distinguishes the
    /// colours this suite compares: orange equals orange, and orange,
    /// red and the accent colour differ pairwise. If `Color` compared
    /// everything equal, R48 would pass against any mapping. Green before
    /// implementation by design (it tests SwiftUI, not the app); its job is
    /// to make a green R48 mean something.
    ///
    /// Production edit that makes this fail: none in the app; a SwiftUI
    /// change to `Color` equality would.
    @Test func colourEqualityIsMeaningful() {
        #expect(Color.orange == Color.orange)
        #expect(Color.orange != Color.red)
        #expect(Color.orange != Color.accentColor)
        #expect(Color.red != Color.accentColor)
    }

    /// **R48, SP10.** Normal is the accent colour, warning orange, critical
    /// red; the three levels draw three different colours.
    ///
    /// Production edit that makes this fail: swap `.orange` and `.red`;
    /// draw normal in `.green` or `.primary`; one colour for every level
    /// (the stub's purple).
    @Test func eachLevelHasItsColour() {
        #expect(UsageLevel.normal.barColor == Color.accentColor)
        #expect(UsageLevel.warning.barColor == Color.orange)
        #expect(UsageLevel.critical.barColor == Color.red)
        #expect(UsageLevel.warning.barColor != UsageLevel.critical.barColor, "warning and critical share a colour")
        #expect(UsageLevel.normal.barColor != UsageLevel.warning.barColor, "normal and warning share a colour")
    }
}
