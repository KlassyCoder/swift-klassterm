import Foundation
import Testing
@testable import Flightdeck

/// Source-level layout contract for the usage footer. Rendering and native
/// track inset equality remain manual rows U4/U5; this suite pins the code
/// structure that makes those checks meaningful.
@Suite("Usage progress bar layout")
struct UsageProgressBarScanTests {
    private static func source() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Flightdeck/UI/UsageStatusBar.swift")
        let source = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        try #require(source.contains("struct UsageStatusBar"), "scan premise: UsageStatusBar.swift was not read")
        return source
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }

    /// **R28/R29/R31/R34, SP17.** Each usage row owns one GeometryReader;
    /// session is rendered before weekly, and the two calls receive the one
    /// shared slot width calculated from available width and spacing. This
    /// catches conditional omission and swapped-slot implementations rather
    /// than accepting loose token presence elsewhere in the file.
    ///
    /// Production edit that makes this fail: keep the text-only footer,
    /// conditionally omit the session slot, swap known slots, calculate each
    /// width independently, or remove either slot's stale opacity modifier.
    @Test func everyNumericRowUsesOneMeasuredTwoSlotLayoutInSemanticOrder() throws {
        let source = try Self.source()
        let row = try #require(
            ProjectsWindowScanTests.block(after: "ForEach(rows)", in: source),
            "the rows ForEach could not be brace-matched"
        )
        #expect(row.body.contains("if row.sessionProgress != nil || row.weeklyProgress != nil"), "status-only rows can fabricate a progress layout")
        #expect(Self.occurrences(of: "GeometryReader", in: row.body) == 1, "one usage row does not own exactly one GeometryReader")
        let geometry = try #require(
            ProjectsWindowScanTests.block(after: "GeometryReader", in: row.body),
            "the row has no brace-matched GeometryReader"
        )
        #expect(geometry.body.contains("let slotWidth = max(0, (geometry.size.width - slotSpacing) / 2)"), "slot width is not derived once from available width and spacing")

        let session = try #require(geometry.body.range(of: "progressSlot(row.sessionProgress, width: slotWidth)"), "the measured row has no session slot")
        let weekly = try #require(geometry.body.range(of: "progressSlot(row.weeklyProgress, width: slotWidth)"), "the measured row has no weekly slot")
        let slotsAreInSemanticOrder = session.lowerBound < weekly.lowerBound
        #expect(slotsAreInSemanticOrder, "weekly is rendered before session")
        #expect(Self.occurrences(of: "width: slotWidth", in: geometry.body) == 2, "the two slots do not receive the same width value exactly once each")
        guard slotsAreInSemanticOrder else { return }
        let sessionModifiers = geometry.body[session.upperBound..<weekly.lowerBound]
        let weeklyModifiers = geometry.body[weekly.upperBound...]
        #expect(sessionModifiers.contains(".opacity(row.isStale ? 0.55 : 1)"), "the session slot does not become subdued when its row is stale")
        #expect(weeklyModifiers.contains(".opacity(row.isStale ? 0.55 : 1)"), "the weekly slot does not become subdued when its row is stale")
        let afterGeometry = geometry.rest.drop(while: { $0.isWhitespace })
        #expect(afterGeometry.hasPrefix(".frame(height: progressRowHeight)"), "the GeometryReader has no directly applied bounded height")
    }

    /// **R28/R32/R33/R38/R39, SP15/SP19.** The one slot helper renders a
    /// real linear ProgressView for present data and a same-sized clear,
    /// accessibility-hidden placeholder for absence. Stale styling is
    /// driven by the row, and this leaf view owns no timer.
    ///
    /// **Rewritten for Rail Header and Usage Text Polish (SP-4, recovery
    /// row U6).** This used to pin `Text(row.text)` as the visible summary;
    /// that behaviour is deliberately inverted. The visible summary is now
    /// `Text(Self.summary(label: row.label, detail: row.detail))` (bold
    /// label, bar-deduplicated detail), and the full reading `row.text`
    /// survives as that same `Text`'s accessibility label, so VoiceOver
    /// still hears every value. `Text(row.text)` must be gone: rendering it
    /// visibly would show each barred value twice again.
    ///
    /// Production edit that makes this fail: remove the blank session slot,
    /// expose it to VoiceOver, add another ticker, drop the summary line,
    /// keep rendering `Text(row.text)`, remove `.accessibilityLabel(row.text)`
    /// from the summary, or pass it `row.label`/`row.detail` instead.
    @Test func slotHelperSeparatesRealProgressFromSilentPlaceholder() throws {
        let source = try Self.source()
        let helper = try #require(
            ProjectsWindowScanTests.block(after: "private func progressSlot", in: source),
            "the shared progress-slot helper was not found"
        )
        #expect(helper.body.contains("if let progress"), "the helper does not distinguish present and absent data")
        #expect(helper.body.contains("ProgressView(value: progress.fraction)"), "present data does not render its model fraction")
        #expect(helper.body.contains(".progressViewStyle(.linear)"), "the progress view is not linear")
        #expect(helper.body.contains("Color.clear"), "the absent slot has no equal-sized visual placeholder")
        #expect(helper.body.contains(".accessibilityHidden(true)"), "the absent slot is announced to accessibility")
        #expect(helper.body.contains(".frame(width: width)"), "the helper does not apply the measured width to both branches")
        #expect(source.contains("row.isStale"), "stale rows no longer drive subdued styling")
        #expect(!source.contains("TimelineView"), "UsageStatusBar introduced a second ticker instead of using the rail footer ticker")
        #expect(!source.contains("Text(row.text)"), "the full reading is still rendered visibly, duplicating the bars' values")
        let summaryStart = try #require(
            source.range(of: "Text(Self.summary(label: row.label, detail: row.detail))"),
            "the visible summary is not the bold-label summary of this row"
        )
        let progressGate = try #require(
            source.range(of: "if row.sessionProgress != nil || row.weeklyProgress != nil"),
            "scan premise: the progress row gate was not found"
        )
        try #require(summaryStart.upperBound < progressGate.lowerBound, "the summary line is not rendered before the progress row")
        let summaryModifiers = source[summaryStart.upperBound..<progressGate.lowerBound]
        #expect(summaryModifiers.contains(".accessibilityLabel(row.text)"), "the summary line does not give VoiceOver the full reading")
        #expect(summaryModifiers.contains(".font(.caption)"), "scan premise: the summary's own modifiers were not isolated")
    }

    /// **Rail Header and Usage Text Polish, plan section 7 (user decision
    /// Q1).** The visible summary is two runs: the WHOLE label, suffix
    /// included, strongly emphasized (bold), then " · " and the detail with
    /// no emphasis. Equal attributes coalesce into one run, so a plain
    /// label reads as one run and fails the count.
    ///
    /// Production edit that makes this fail: return the label without the
    /// emphasis (mutation M5); bold the detail too; bold only "Claude" and
    /// not " (D1)"; drop the separator; or return the sentinel (the stub).
    @Test func summaryBoldsOnlyTheLabel() throws {
        let summary = UsageStatusBar.summary(label: "Claude (D1)", detail: "0 min ago")
        #expect(String(summary.characters) == "Claude (D1) · 0 min ago")
        let runs = Array(summary.runs)
        try #require(runs.count == 2, "the summary is not exactly a bold run and a plain run")
        let labelRun = try #require(runs.first)
        let detailRun = try #require(runs.last)
        #expect(String(summary[labelRun.range].characters) == "Claude (D1)")
        let labelIntent: InlinePresentationIntent? = labelRun.inlinePresentationIntent
        #expect(labelIntent == InlinePresentationIntent.stronglyEmphasized, "the label is not bold")
        #expect(String(summary[detailRun.range].characters) == " · 0 min ago")
        let detailIntent: InlinePresentationIntent? = detailRun.inlinePresentationIntent
        #expect(detailIntent == nil, "the detail is emphasized too")
    }
}
