import Foundation
import Testing
@testable import KlassTerm

/// Source-level layout contract for the usage footer. Rendering, the column
/// fit at 200 and 360 pt rail widths, colour levels, dimming, hover text and
/// VoiceOver output remain manual rows V1 to V9; this suite pins the code
/// structure that makes those checks meaningful.
///
/// Every scan first `#require`s that it read `UsageStatusBar.swift` and found
/// its anchor block, so a renamed block fails loudly instead of passing an
/// absence check against nothing.
@Suite("Usage progress bar layout")
struct UsageProgressBarScanTests {
    private static func source() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("KlassTerm/UI/UsageStatusBar.swift")
        let source = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        try #require(source.contains("struct UsageStatusBar"), "scan premise: UsageStatusBar.swift was not read")
        return source
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }

    private static func block(_ label: String, in source: String) throws -> String {
        let found = try #require(
            ProjectsWindowScanTests.block(after: label, in: source),
            "the block after the anchor could not be brace-matched"
        )
        return found.body
    }

    /// **V1, V4.** The `ForEach(rows)` body renders one `providerBlock(row)`
    /// per row, and the stale dimming (0.55) is applied to that whole block
    /// after it, so the header dims with the rows. A `Divider()` separates
    /// provider blocks. Neither a `GeometryReader` nor a `Color.clear`
    /// placeholder appears in the body. The opacity string occurs exactly
    /// once in the file, so no second slot can carry its own copy.
    ///
    /// Production edit that makes this fail: drop `providerBlock(row)` for an
    /// inline layout; apply the opacity to only the window rows or only the
    /// header (it then precedes or is absent after the call); duplicate the
    /// opacity string; remove the divider; reintroduce a `GeometryReader` or
    /// `Color.clear` slot in the row loop.
    @Test func eachProviderBlockIsDimmedAsOneUnitWhenStale() throws {
        let source = try Self.source()
        let body = try Self.block("ForEach(rows)", in: source)
        let blockCall = try #require(body.range(of: "providerBlock(row)"), "the row loop does not render providerBlock(row)")
        let opacity = try #require(body.range(of: ".opacity(row.isStale ? 0.55 : 1)"), "the row loop does not dim a stale row")
        #expect(blockCall.upperBound <= opacity.lowerBound, "the stale opacity is not applied after the provider block")
        #expect(Self.occurrences(of: ".opacity(row.isStale ? 0.55 : 1)", in: source) == 1, "the stale opacity is not applied in exactly one place")
        #expect(body.contains("Divider()"), "provider blocks are not separated by a divider")
        #expect(!body.contains("GeometryReader"), "the row loop measures its own width")
        #expect(!body.contains("Color.clear"), "the row loop fabricates a placeholder")
    }

    /// **V2, V3, V8.** The provider block shows the bold label and the age
    /// on one header line, the header is one VoiceOver element labelled by
    /// `row.headerAccessibilityLabel`, the second line renders only when
    /// `detail` is non-empty (never an empty `Text`), and the session row is
    /// rendered before the weekly row, each only when present.
    ///
    /// Production edit that makes this fail: render weekly before session;
    /// drop the `if let` on either progress model (a blank slot returns);
    /// render `Text(row.detail)` unconditionally; drop the age, or unwrap it
    /// and draw nothing (`if let age = row.ageText { EmptyView() }`); label
    /// the header with `row.text`; or measure with a `GeometryReader`.
    @Test func providerBlockRendersHeaderDetailAndWindowsInOrder() throws {
        let source = try Self.source()
        let body = try Self.block("private func providerBlock", in: source)
        let session = try #require(body.range(of: "if let session = row.sessionProgress"), "the block has no session row gate")
        let weekly = try #require(body.range(of: "if let weekly = row.weeklyProgress"), "the block has no weekly row gate")
        #expect(session.lowerBound < weekly.lowerBound, "weekly is rendered before session")
        #expect(body.contains("Text(row.label)"), "the header does not render the label")
        #expect(body.contains("row.ageText"), "the header does not render the age")
        #expect(body.contains("Text(age)"), "the header does not draw the unwrapped age")
        #expect(body.contains(".accessibilityLabel(row.headerAccessibilityLabel)"), "the header is not labelled for VoiceOver by the age-aware label")
        let gate = try #require(body.range(of: "if !row.detail.isEmpty"), "the second line is not gated on a non-empty detail")
        let detailText = try #require(body.range(of: "Text(row.detail)"), "the second line does not render the detail")
        #expect(gate.upperBound <= detailText.lowerBound, "the detail text is rendered outside its non-empty gate")
        #expect(!body.contains("GeometryReader"), "the provider block measures its own width")
    }

    /// **V1, V7, V8.** A window row draws its label and its reset cell, is
    /// one VoiceOver element carrying the model's full sentence, draws the
    /// bar from the model's fraction and level, and sets its percent in
    /// monospaced digits. The row body has no `GeometryReader` (only the bar
    /// measures its own track).
    ///
    /// Production edit that makes this fail: drop `.accessibilityElement(
    /// children: .ignore)` (the bar, percent and reset become separate
    /// focus stops); label with something other than
    /// `progress.accessibilityLabel`; draw the bar from a constant; drop
    /// the monospaced digits (the column jitters each tick); measure in the
    /// row; remove the `Text(progress.label)` cell (the "5h"/"7d" column
    /// vanishes) or the `resetCell(progress)` call (the reset column
    /// vanishes) while the accessibility element still speaks them.
    @Test func windowRowIsOneAccessibleElementWithTheBarAndMonospacedPercent() throws {
        let source = try Self.source()
        let body = try Self.block("private func windowRow", in: source)
        #expect(body.contains(".accessibilityElement(children: .ignore)"))
        #expect(body.contains(".accessibilityLabel(progress.accessibilityLabel)"))
        #expect(body.contains("UsageBar(fraction: progress.fraction, level: progress.level)"))
        #expect(body.contains(".monospacedDigit()"))
        #expect(body.contains("Text(progress.label)"), "the window row does not draw its window label")
        #expect(body.contains("resetCell(progress)"), "the window row does not draw its reset cell")
        #expect(!body.contains("GeometryReader"), "the window row measures its own width")
    }

    /// **V6, V9.** File-wide absences of the retired slot layout and of
    /// anything that would add a ticker, a native progress view, a visible
    /// full reading or an unreadable `.tertiary` caption; file-wide presences
    /// of the material band and the conditional tooltip. `.help(` occurs once
    /// and only after the `if let resetHelp` guard, so a passed reset (no
    /// reset text) never installs an empty tooltip.
    ///
    /// Production edit that makes this fail: keep `progressSlot`,
    /// `slotSpacing`, `progressRowHeight` or `summary(label:detail:)`; add
    /// `Color.clear`, `ProgressView(` or a `TimelineView`; render or label
    /// with `row.text`; use `.tertiary` text; drop `.thinMaterial`; call
    /// `.help(...)` unconditionally (an empty tooltip box on a passed reset).
    @Test func retiredLayoutIsGoneAndTheTooltipIsConditional() throws {
        let source = try Self.source()
        let absent = [
            "progressSlot", "slotSpacing", "progressRowHeight", "Color.clear", "ProgressView(",
            "TimelineView", "Text(row.text)", "accessibilityLabel(row.text)", "summary(label:", ".tertiary",
        ]
        let present = absent.filter { source.contains($0) }
        #expect(present.isEmpty, "retired or forbidden tokens remain in the footer view")

        #expect(source.contains(".background(.thinMaterial)"), "the footer lost its material band")
        let guardRange = try #require(source.range(of: "if let resetHelp = progress.resetAccessibilityText"), "the reset tooltip is not gated on a reset sentence")
        #expect(Self.occurrences(of: ".help(", in: source) == 1, "the footer does not install exactly one tooltip")
        let help = try #require(source.range(of: ".help("), "the footer installs no tooltip")
        #expect(guardRange.upperBound <= help.lowerBound, "the tooltip is installed outside its guard")
    }

    /// **V5, V6, R48 (source half).** The bar is a capsule track with a
    /// capsule fill: a quaternary track 4 pt high, an animation that is
    /// gated by the Reduce Motion environment value (the `@Environment` line
    /// alone does not satisfy the scan) and keyed to the fraction, and a
    /// fill drawn in `level.barColor`. Usage Threshold Preferences (D9)
    /// moved the three level colours (accent, orange, red) out of the bar
    /// into `extension UsageLevel { var barColor }`, shared with the
    /// Settings swatches, so the colours are pinned in that block and are
    /// absent from the bar (one mapping, not two that can drift). The
    /// behaviour of the mapping is pinned by `UsageLevelBarColorTests`. The
    /// one `GeometryReader` in the file lives inside the bar, so the row
    /// layout stays unmeasured. Paired positive for the absence checks: the
    /// same scanner does see `Capsule()` and the reader in the bar, and the
    /// colour tokens in the extension.
    ///
    /// Production edit that makes this fail: use a native `ProgressView`
    /// track (no capsule); a taller or untokenised track; an animation that
    /// ignores Reduce Motion, such as `.animation(.easeOut(duration: 0.25),
    /// value: fraction)` with the `@Environment` property left unused; key
    /// the animation to something other than `fraction`; fill the bar from
    /// a private copy of the mapping instead of `level.barColor` (the bar
    /// and the swatches can disagree); drop a level colour from the
    /// extension; or move the `GeometryReader` out of the bar into a row.
    @Test func theBarIsACapsuleThatHonoursReduceMotionAndDrawsEveryLevelColour() throws {
        let source = try Self.source()
        let body = try Self.block("private struct UsageBar", in: source)
        #expect(body.contains("Capsule()"))
        #expect(body.contains(".fill(.quaternary)"))
        #expect(body.contains(".frame(height: 4)"))
        #expect(body.contains("@Environment(\\.accessibilityReduceMotion) private var reduceMotion"), "the bar does not read the Reduce Motion setting")
        #expect(body.contains(".animation(reduceMotion ? nil :"), "the bar's animation is not gated by Reduce Motion")
        #expect(body.contains("value: fraction"), "the bar's animation is not keyed to the fraction")
        #expect(body.contains("Capsule().fill(level.barColor)"), "the bar's fill is not drawn in level.barColor")
        let barColours = ["Color.accentColor", ".orange", ".red"].filter { body.contains($0) }
        #expect(barColours.isEmpty, "the bar keeps its own copy of the level colours")

        let mapping = try Self.block("extension UsageLevel", in: source)
        try #require(mapping.contains("var barColor"), "scan premise: the extension block declares barColor")
        #expect(mapping.contains("Color.accentColor"), "the mapping has no accent colour")
        #expect(mapping.contains(".orange"), "the mapping has no orange")
        #expect(mapping.contains(".red"), "the mapping has no red")

        let inBar = Self.occurrences(of: "GeometryReader", in: body)
        let inFile = Self.occurrences(of: "GeometryReader", in: source)
        #expect(inFile == inBar, "a GeometryReader sits outside the bar's own track")
    }

    /// **V1, V6, V7.** The reset cell draws the model's short reset text
    /// (`progress.resetText`), so the countdown is on screen and not only in
    /// the tooltip and the spoken sentence. The `.help` guard is pinned in
    /// `retiredLayoutIsGoneAndTheTooltipIsConditional`.
    ///
    /// Production edit that makes this fail: render an empty or constant
    /// string in the reset cell, or stop reading `progress.resetText` (the
    /// column is blank on every row while the tooltip and VoiceOver still
    /// work).
    @Test func theResetCellDrawsTheShortResetText() throws {
        let source = try Self.source()
        let body = try Self.block("private func resetCell", in: source)
        #expect(body.contains("progress.resetText"), "the reset cell does not draw the short reset text")
    }
}
