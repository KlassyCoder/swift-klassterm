import Foundation
import Testing
@testable import Flightdeck

/// P5.1 rows A24-A28 and the popover's pure string functions. Every
/// function under test is a `static`, non-private, pure function over value
/// types (plan section 4.6) - the same testability shape as
/// `WorktreesSheet.diskCleanupLine(for:)` and its test. Expected strings
/// are the plan's own literals (A24: `"59s"`, `"1m 00s"`, `"59m 59s"`,
/// `"1h 00m"`; A26: `"36h 12m"`; A25/A27: `"0s"`); the arithmetic behind
/// every input is shown at the call site so no expected value is derived
/// from the function under test.
///
/// Not `@MainActor`: nothing here touches `PaneWorkspace`, `PaneSession`, or
/// a view instance - only static functions and a value-type entry.
@Suite("AttentionQueuePopover strings (P5.1)")
struct AttentionQueuePopoverTests {
    /// A fixed, arbitrary instant. Every `since` below is derived from it by
    /// subtracting a literal number of seconds, so the elapsed value is the
    /// literal, independent of the wall clock.
    private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private static func elapsed(_ seconds: TimeInterval) -> String {
        AttentionQueuePopover.elapsedText(since: now.addingTimeInterval(-seconds), now: now)
    }

    // MARK: - Row A24: boundaries, truncation toward zero, no rounding up

    /// **Row A24.** 59.6 s must read `"59s"`, never `"60s"` or `"1m 00s"`;
    /// 3599.6 s must read `"59m 59s"`, never `"1h 00m"` or `"59m 60s"`. The
    /// plan's rule: one non-negative integer second count computed once by
    /// truncation, then decomposed, so `"0m 60s"`/`"0h 60m"` are unreachable
    /// by construction. Falsifying edits: round instead of truncate
    /// (`59.6 -> "1m 00s"`, `3599.6 -> "1h 00m"`); decompose before
    /// truncating (`3599.6 -> "59m 60s"`); drop the zero-padding on the
    /// minor unit (`60 -> "1m 0s"`); include seconds past an hour
    /// (`3600 -> "1h 00m 00s"`).
    @Test(arguments: [
        (59.6, "59s"),
        (60.0, "1m 00s"),
        (61.0, "1m 01s"),
        (3599.6, "59m 59s"),
        (3600.0, "1h 00m"),
        (3661.0, "1h 01m"),
    ])
    func elapsedTextTruncatesTowardZeroAndNeverRoundsIntoTheNextUnit(seconds: TimeInterval, expected: String) {
        #expect(Self.elapsed(seconds) == expected)
    }

    // MARK: - Row A25: a future `needsYouSince` clamps to zero

    /// **Row A25.** A clock step can leave `needsYouSince` in the future.
    /// Elapsed clamps to zero and renders `"0s"`: never negative, never
    /// empty. Falsifying edit: drop the `max(0, ...)` before the
    /// conversion (`-5 -> "-5s"`, or a crash on a negative count).
    @Test(arguments: [5.0, 0.4, 86_400.0])
    func aFutureNeedsYouSinceRendersZeroSeconds(secondsInTheFuture: TimeInterval) {
        let text = AttentionQueuePopover.elapsedText(since: Self.now.addingTimeInterval(secondsInTheFuture), now: Self.now)
        #expect(text == "0s")
    }

    // MARK: - Row A26: past a day, hours keep counting

    /// **Row A26.** 36 h 12 m = 36 * 3600 + 12 * 60 = 129_600 + 720 =
    /// 130_320 s renders `"36h 12m"` - no day component, no modulo 24.
    /// 24 h exactly = 86_400 s renders `"24h 00m"`. Falsifying edit: add a
    /// day component or `% 24` on hours (`"1d 12h 12m"`, `"12h 12m"`).
    @Test(arguments: [
        (130_320.0, "36h 12m"),
        (86_400.0, "24h 00m"),
    ])
    func elapsedPastADayRendersHoursWithoutWrapping(seconds: TimeInterval, expected: String) {
        #expect(Self.elapsed(seconds) == expected)
    }

    // MARK: - Row A27: degenerate inputs

    /// **Row A27.** Zero and sub-second both render `"0s"`, never `""` and
    /// never `"-0s"`. Falsifying edit: an empty string for a zero count, or
    /// formatting the raw `TimeInterval` (`0.4 -> "0.4s"`).
    @Test(arguments: [0.0, 0.4, 0.999])
    func zeroAndSubSecondRenderZeroSeconds(seconds: TimeInterval) {
        #expect(Self.elapsed(seconds) == "0s")
    }

    // MARK: - Row A3's footer and row A28's empty state

    /// **Row A3 (footer half).** Zero renders NOTHING (the
    /// `WorktreesSheet.diskCleanupLine(for:)` precedent); a non-zero count
    /// is named with the sanctioned wording "cannot report attention",
    /// never "Idle". Singular/plural follows `diskCleanupLine`'s own
    /// precedent (`"1 ... folder"` / `"3 ... folders"`). Falsifying edits:
    /// render `"0 panes cannot report attention"` at zero; word it "Idle".
    @Test func footerTextIsNilAtZeroAndNamesTheCountOtherwise() {
        #expect(AttentionQueuePopover.footerText(unavailablePaneCount: 0) == nil)
        #expect(AttentionQueuePopover.footerText(unavailablePaneCount: 1) == "1 pane cannot report attention")
        #expect(AttentionQueuePopover.footerText(unavailablePaneCount: 2) == "2 panes cannot report attention")
    }

    /// **Row A28.** With zero panes needing attention the popover still
    /// opens (the control is no longer `.disabled` at zero) and says
    /// "Nothing needs you right now", plus the A3 footer when any pane
    /// cannot report - the only place the app says so when the queue looks
    /// reassuringly empty. Falsifying edits: return `""` at zero; omit the
    /// footer from the non-zero case.
    @Test func emptyStateTextSaysNothingNeedsYouAndCarriesTheFooterWhenAnyPaneCannotReport() {
        #expect(AttentionQueuePopover.emptyStateText(unavailablePaneCount: 0) == "Nothing needs you right now")

        let withUnavailable = AttentionQueuePopover.emptyStateText(unavailablePaneCount: 3)
        #expect(withUnavailable.hasPrefix("Nothing needs you right now"))
        #expect(withUnavailable.contains("3 panes cannot report attention"))
    }

    // MARK: - Row strings

    private static func entry(
        paneDisplayName: String,
        workstreamName: String,
        reason: String,
        windowLabel: String? = nil,
        lastDischargeReason: DischargeReason? = nil,
        lastDischargedAt: Date? = nil
    ) -> PaneWorkspace.AttentionQueueEntry {
        PaneWorkspace.AttentionQueueEntry(
            id: PaneID(),
            paneDisplayName: paneDisplayName,
            workstreamName: workstreamName,
            windowLabel: windowLabel,
            needsYouSince: now,
            reason: reason,
            isInCollapsedWorkstream: false,
            lastDischargeReason: lastDischargeReason,
            lastDischargedAt: lastDischargedAt
        )
    }

    // MARK: - The ledger line (review item 3)

    /// **The nil case renders nothing**, following `footerText`'s
    /// zero-renders-nil precedent: a pane no human action has ever cleared
    /// has no "why did this clear" to answer. Also the belt-and-braces
    /// half-set case (a reason with no timestamp) renders nothing rather
    /// than a line with a hole in it. Falsifying edits: return `""` or a
    /// "never cleared" sentence for `nil`; render the reason without the
    /// timestamp when only the reason is set.
    @Test func rowLedgerLineIsNilWhenTheLedgerIsNil() {
        let never = Self.entry(paneDisplayName: "P", workstreamName: "W", reason: "Needs your permission")
        #expect(AttentionQueuePopover.rowLedgerLine(for: never, now: Self.now) == nil)

        let halfSet = Self.entry(paneDisplayName: "P", workstreamName: "W", reason: "Needs your permission", lastDischargeReason: .selected, lastDischargedAt: nil)
        #expect(AttentionQueuePopover.rowLedgerLine(for: halfSet, now: Self.now) == nil)
    }

    /// Names the clearer and how long ago, one line, through the same
    /// `elapsedText` rules: 125 s = 2 * 60 + 5 -> `"2m 05s"`. The four
    /// clearer phrases are this test's decision, pinned here so the
    /// implementer matches them rather than inventing a fifth wording per
    /// call site. Falsifying edits: drop the elapsed (`"Cleared by selecting
    /// it"`); render the enum's raw case name (`"selected"`); swap two
    /// phrases.
    @Test(arguments: [
        (DischargeReason.selected, "Cleared 2m 05s ago by selecting it"),
        (DischargeReason.appBecameActive, "Cleared 2m 05s ago by returning to the app"),
        (DischargeReason.keystroke, "Cleared 2m 05s ago by typing into it"),
        (DischargeReason.windowBecameKey, "Cleared 2m 05s ago by its window becoming key"),
    ])
    func rowLedgerLineNamesTheClearerAndHowLongAgo(reason: DischargeReason, expected: String) {
        let entry = Self.entry(paneDisplayName: "P", workstreamName: "W", reason: "Needs your permission", lastDischargeReason: reason, lastDischargedAt: Self.now.addingTimeInterval(-125))
        #expect(AttentionQueuePopover.rowLedgerLine(for: entry, now: Self.now) == expected)
    }

    /// A `lastDischargedAt` in the future (clock step, row A25's shape)
    /// clamps to `"0s"` through `elapsedText` rather than rendering a
    /// negative or crashing. Falsifying edit: compute the elapsed inline
    /// instead of through `elapsedText`.
    @Test func rowLedgerLineClampsAFutureTimestampToZero() {
        let entry = Self.entry(paneDisplayName: "P", workstreamName: "W", reason: "Needs your permission", lastDischargeReason: .keystroke, lastDischargedAt: Self.now.addingTimeInterval(30))
        #expect(AttentionQueuePopover.rowLedgerLine(for: entry, now: Self.now) == "Cleared 0s ago by typing into it")
    }

    /// Plan section 4.5: each row shows the pane display name, the
    /// workstream name, and the raise reason. The exact layout is the
    /// implementer's; what a row must never do is drop one of the three.
    /// Falsifying edit: build the title from the folder path, or the
    /// subtitle from the reason alone.
    @Test func rowTitleNamesThePaneAndRowSubtitleNamesTheWorkstreamAndTheReason() {
        let entry = Self.entry(paneDisplayName: "PANE-7f3a", workstreamName: "WS-b81c", reason: "Needs your permission")

        #expect(AttentionQueuePopover.rowTitle(for: entry).contains("PANE-7f3a"))
        let subtitle = AttentionQueuePopover.rowSubtitle(for: entry)
        #expect(subtitle.contains("WS-b81c"))
        #expect(subtitle.contains("Needs your permission"))
    }

    /// **P5.3 (C-H): the subtitle names the window when the entry carries
    /// one, and drops nothing else.** With a label, all three of workstream,
    /// window and reason appear; with `nil` the subtitle is unchanged from
    /// the P5.1 form (no "Window" text, no dangling separator). Production
    /// edit that makes it fail: ignore `windowLabel` in `rowSubtitle` (the
    /// labelled subtitle lacks `"WIN-3c9d"` - the state before
    /// implementation); render `"nil"` or a bare `" - "` for the nil case.
    @Test func rowSubtitleNamesTheWindowWhenTheEntryCarriesOneAndIsUnchangedOtherwise() {
        let labelled = Self.entry(paneDisplayName: "P", workstreamName: "WS-b81c", reason: "Needs your permission", windowLabel: "WIN-3c9d")
        let subtitle = AttentionQueuePopover.rowSubtitle(for: labelled)
        #expect(subtitle.contains("WS-b81c"))
        #expect(subtitle.contains("WIN-3c9d"), "the subtitle does not name the window: \(subtitle)")
        #expect(subtitle.contains("Needs your permission"))

        let unlabelled = Self.entry(paneDisplayName: "P", workstreamName: "WS-b81c", reason: "Needs your permission", windowLabel: nil)
        let plain = AttentionQueuePopover.rowSubtitle(for: unlabelled)
        #expect(plain == "WS-b81c - Needs your permission", "the nil-label subtitle changed shape: \(plain)")
        #expect(!plain.contains("nil"))
    }
}
