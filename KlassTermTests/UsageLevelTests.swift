import Foundation
import Testing
@testable import KlassTerm

/// One level boundary: a raw percent and the level it must give.
nonisolated struct UsageLevelCase: Sendable, CustomTestStringConvertible {
    let percent: Double
    let level: UsageLevel
    var testDescription: String { "\(percent) is \(level)" }
}

/// A displayed-percent boundary through the real row path: the raw
/// percent, the text the footer shows, and the level of its bar.
nonisolated struct UsageLevelRowCase: Sendable, CustomTestStringConvertible {
    let percent: Double
    let valueText: String
    let level: UsageLevel
    var testDescription: String { "\(percent) shows \(valueText)" }
}

nonisolated let usageLevelCases: [UsageLevelCase] = [
    UsageLevelCase(percent: 0, level: .normal),
    UsageLevelCase(percent: 50, level: .normal),
    UsageLevelCase(percent: 69.4, level: .normal),
    UsageLevelCase(percent: 69.5, level: .warning),
    UsageLevelCase(percent: 69.9, level: .warning),
    UsageLevelCase(percent: 70, level: .warning),
    UsageLevelCase(percent: 80, level: .warning),
    UsageLevelCase(percent: 89.4, level: .warning),
    UsageLevelCase(percent: 89.5, level: .critical),
    UsageLevelCase(percent: 90, level: .critical),
    UsageLevelCase(percent: 100, level: .critical),
    UsageLevelCase(percent: 250, level: .critical),
]

nonisolated let usageLevelRowCases: [UsageLevelRowCase] = [
    UsageLevelRowCase(percent: 0, valueText: "0%", level: .normal),
    UsageLevelRowCase(percent: 69.4, valueText: "69%", level: .normal),
    UsageLevelRowCase(percent: 69.5, valueText: "70%", level: .warning),
    UsageLevelRowCase(percent: 70, valueText: "70%", level: .warning),
    UsageLevelRowCase(percent: 89.4, valueText: "89%", level: .warning),
    UsageLevelRowCase(percent: 89.5, valueText: "90%", level: .critical),
    UsageLevelRowCase(percent: 90, valueText: "90%", level: .critical),
    UsageLevelRowCase(percent: 100, valueText: "100%", level: .critical),
    UsageLevelRowCase(percent: 100.1, valueText: "100%+", level: .critical),
]

/// The usage footer's colour level: normal below 70, warning from 70, and
/// critical from 90, judged on the same rounded whole percent the row
/// displays (so a bar never reads "70%" in the normal colour). Thresholds
/// are on the whole percent with `>=`.
///
/// Every expected value is a literal typed from the plan, with the rounding
/// arithmetic in the doc comment of the row that needs it.
@Suite("Usage level")
struct UsageLevelTests {
    private static let root = "/h/.codex/sessions"
    private static let t0 = Date(timeIntervalSince1970: 1_790_690_000)

    private static func weekly(_ percent: Double, resetsAt: Date?, now: Date) throws -> UsageProgressModel {
        let reading = CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: .week, usedPercent: percent, resetsAt: resetsAt)], observedAt: t0)
        let rows = UsageFormatting.rows(installed: [.codex], claude: [:], codex: [root: .reading(reading)], now: now)
        let row = try #require(rows.first, "expected one Codex row")
        return try #require(row.weeklyProgress, "expected a weekly bar")
    }

    /// The level table. Each boundary is judged on the rounded whole
    /// percent: 69.4 rounds to 69 (normal), 69.5 to 70 (warning, where the
    /// raw 69.5 would be normal), 89.4 to 89 (warning), 89.5 to 90 (critical,
    /// where the raw 89.5 would be warning). The normal rows pass against a
    /// stub that always returns `.normal`; the warning and critical rows
    /// are the ones that prove the function, and the 69.5 and 89.5 rows
    /// separate rounded from raw.
    ///
    /// Production edit that makes this fail: compare the raw percent (69.5
    /// reads normal, 89.5 reads warning); use `>` instead of `>=` (70 reads
    /// normal, 90 reads warning); change either threshold; return `.normal`
    /// (the stub).
    @Test(arguments: usageLevelCases)
    func levelFollowsTheRoundedPercent(_ testCase: UsageLevelCase) {
        #expect(UsageLevel.level(usedPercent: testCase.percent) == testCase.level)
    }

    /// The thresholds are 70 and 90, and the boundary table above is
    /// consistent with them (the level at each threshold is the level that
    /// threshold names, one rounded point below is not).
    ///
    /// Production edit that makes this fail: change `warningThreshold` or
    /// `criticalThreshold` (the boundary rows fail too, so a changed
    /// constant that the function ignores is caught here).
    @Test func thresholdsAreSeventyAndNinety() {
        #expect(UsageLevel.warningThreshold == 70)
        #expect(UsageLevel.criticalThreshold == 90)
        #expect(UsageLevel.level(usedPercent: UsageLevel.warningThreshold) == .warning)
        #expect(UsageLevel.level(usedPercent: UsageLevel.warningThreshold - 1) == .normal)
        #expect(UsageLevel.level(usedPercent: UsageLevel.criticalThreshold) == .critical)
        #expect(UsageLevel.level(usedPercent: UsageLevel.criticalThreshold - 1) == .warning)
    }

    /// The displayed text and the bar's level agree through the real row
    /// path, so no row reads "70%" in the normal colour or "90%" in the
    /// warning colour. Each case pairs the text with the level: 69.5 shows
    /// "70%" and is a warning; 89.5 shows "90%" and is critical; 69.4 shows
    /// "69%" and is normal; 100.1 is "100%+" and critical.
    ///
    /// Production edit that makes this fail: compute the level from the raw
    /// `usedPercent` in `progress(for:rowLabel:now:)` (69.5 and 89.5 rows);
    /// round the text one way and the level another; ignore the level.
    @Test(arguments: usageLevelRowCases)
    func theBarLevelMatchesTheDisplayedPercent(_ testCase: UsageLevelRowCase) throws {
        let future = Self.t0.addingTimeInterval(400_000)
        let model = try Self.weekly(testCase.percent, resetsAt: future, now: Self.t0)
        #expect(model.valueText == testCase.valueText)
        #expect(model.level == testCase.level)
    }

    /// A window whose reset has passed is normal whatever its stale percent
    /// was: 95 would be critical, but "reset" with an empty bar is not an
    /// alarm. Paired positive: the same 95 with a future reset is critical,
    /// so the fixture does reach the critical band. Both barred kinds are
    /// checked through the real row path.
    ///
    /// Production edit that makes this fail: derive the level from the
    /// window's percent before the passed-reset check in `progress`; keep
    /// the old level on a "reset" row.
    @Test func aPassedResetIsNormal() throws {
        let future = Self.t0.addingTimeInterval(400_000)
        let live = try Self.weekly(95, resetsAt: future, now: Self.t0)
        #expect(live.level == .critical, "premise: 95 with a future reset is critical")

        let passed = try Self.weekly(95, resetsAt: Self.t0.addingTimeInterval(-1), now: Self.t0.addingTimeInterval(60))
        #expect(passed.valueText == "reset", "premise: the reset has passed")
        #expect(passed.level == .normal)

        let claudeReading = CLIUsageReading(
            kind: .claude,
            windows: [UsageWindow(kind: .fiveHour, usedPercent: 95, resetsAt: Self.t0.addingTimeInterval(-1))],
            observedAt: Self.t0
        )
        let claudeRows = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(claudeReading)], codex: [:], now: Self.t0.addingTimeInterval(60))
        let session = claudeRows.first?.sessionProgress
        #expect(session?.valueText == "reset", "premise: the session reset has passed")
        #expect(session?.level == .normal)
    }
}
