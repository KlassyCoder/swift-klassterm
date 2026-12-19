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

/// One level boundary under custom thresholds: the pair, a raw percent,
/// and the level it must give.
nonisolated struct UsageCustomLevelCase: Sendable, CustomTestStringConvertible {
    let warning: Int
    let critical: Int
    let percent: Double
    let level: UsageLevel
    var testDescription: String { "(\(warning), \(critical)): \(percent) is \(level)" }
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

/// R36: (50, 60). 49.4 rounds to 49 (normal); 49.5 rounds to 50 (warning,
/// where the raw 49.5 would be normal); 59.4 rounds to 59 (warning); 59.5
/// rounds to 60 (critical, where the raw 59.5 would be warning).
nonisolated let usageMidThresholdCases: [UsageCustomLevelCase] = [
    UsageCustomLevelCase(warning: 50, critical: 60, percent: 0, level: .normal),
    UsageCustomLevelCase(warning: 50, critical: 60, percent: 49.4, level: .normal),
    UsageCustomLevelCase(warning: 50, critical: 60, percent: 49.5, level: .warning),
    UsageCustomLevelCase(warning: 50, critical: 60, percent: 59.4, level: .warning),
    UsageCustomLevelCase(warning: 50, critical: 60, percent: 59.5, level: .critical),
    UsageCustomLevelCase(warning: 50, critical: 60, percent: 60, level: .critical),
    UsageCustomLevelCase(warning: 50, critical: 60, percent: 100.1, level: .critical),
]

/// R37: the extreme pairs. (1, 100): 0.4 rounds to 0 (normal), 0.5 to 1
/// (warning), 99.4 to 99 (warning), 99.5 to 100 (critical), 100.4 to 100
/// (critical), 250 is over 100 (critical). (99, 100): 98.4 rounds to 98
/// (normal), 98.5 to 99 (warning), 99.4 to 99 (warning), 99.5 to 100
/// (critical).
nonisolated let usageExtremeThresholdCases: [UsageCustomLevelCase] = [
    UsageCustomLevelCase(warning: 1, critical: 100, percent: 0.4, level: .normal),
    UsageCustomLevelCase(warning: 1, critical: 100, percent: 0.5, level: .warning),
    UsageCustomLevelCase(warning: 1, critical: 100, percent: 99.4, level: .warning),
    UsageCustomLevelCase(warning: 1, critical: 100, percent: 99.5, level: .critical),
    UsageCustomLevelCase(warning: 1, critical: 100, percent: 100.4, level: .critical),
    UsageCustomLevelCase(warning: 1, critical: 100, percent: 250, level: .critical),
    UsageCustomLevelCase(warning: 99, critical: 100, percent: 98.4, level: .normal),
    UsageCustomLevelCase(warning: 99, critical: 100, percent: 98.5, level: .warning),
    UsageCustomLevelCase(warning: 99, critical: 100, percent: 99.4, level: .warning),
    UsageCustomLevelCase(warning: 99, critical: 100, percent: 99.5, level: .critical),
]

/// The usage footer's colour level: normal below the warning threshold,
/// warning from it, and critical from the critical threshold, judged on the
/// same rounded whole percent the row displays (so a bar never reads "70%"
/// in the normal colour at the default thresholds). Thresholds are on the
/// whole percent with `>=`. The defaults are 70 and 90; Usage Threshold
/// Preferences lets the user change them (rows R35 to R40).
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

    /// The same Codex weekly bar, through `rows(..., thresholds:)`.
    private static func weekly(_ percent: Double, resetsAt: Date?, now: Date, thresholds: UsageThresholds) throws -> UsageProgressModel {
        let reading = CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: .week, usedPercent: percent, resetsAt: resetsAt)], observedAt: t0)
        let rows = UsageFormatting.rows(installed: [.codex], claude: [:], codex: [root: .reading(reading)], now: now, thresholds: thresholds)
        let row = try #require(rows.first, "expected one Codex row")
        return try #require(row.weeklyProgress, "expected a weekly bar")
    }

    /// Builds a pair the guard must accept, with a premise (recorded, not
    /// halting) that it holds exactly the given values.
    private static func pair(_ warning: Int, _ critical: Int) throws -> UsageThresholds {
        let thresholds = try #require(UsageThresholds(warning: warning, critical: critical), "premise: the guard accepts this pair")
        #expect(thresholds.warning == warning && thresholds.critical == critical, "premise: the pair holds the values it was built from")
        return thresholds
    }

    /// **R35.** The level table at the default thresholds (70, 90), passed
    /// as `.defaults` (this row is about the defaults). Each boundary is
    /// judged on the rounded whole
    /// percent: 69.4 rounds to 69 (normal), 69.5 to 70 (warning, where the
    /// raw 69.5 would be normal), 89.4 to 89 (warning), 89.5 to 90 (critical,
    /// where the raw 89.5 would be warning). The normal rows pass against a
    /// stub that always returns `.normal`; the warning and critical rows
    /// are the ones that prove the function, and the 69.5 and 89.5 rows
    /// separate rounded from raw.
    ///
    /// Production edit that makes this fail: compare the raw percent (69.5
    /// reads normal, 89.5 reads warning); use `>` instead of `>=` (70 reads
    /// normal, 90 reads warning); change either default; return `.normal`
    /// (the stub).
    @Test(arguments: usageLevelCases)
    func levelFollowsTheRoundedPercent(_ testCase: UsageLevelCase) {
        #expect(UsageLevel.level(usedPercent: testCase.percent, thresholds: .defaults) == testCase.level)
    }

    /// **R35, R31's value half.** The default thresholds are 70 and 90, and
    /// the level at each default is the level it names while one point
    /// below is not: 70 is warning, 69 normal, 90 critical, 89 warning.
    ///
    /// Production edit that makes this fail: change either default in
    /// `UsageThresholds.defaults` (the boundary rows fail too, so a changed
    /// default that the function ignores is caught here).
    @Test func thresholdsAreSeventyAndNinety() {
        #expect(UsageThresholds.defaults.warning == 70)
        #expect(UsageThresholds.defaults.critical == 90)
        #expect(UsageLevel.level(usedPercent: 70, thresholds: .defaults) == .warning)
        #expect(UsageLevel.level(usedPercent: 69, thresholds: .defaults) == .normal)
        #expect(UsageLevel.level(usedPercent: 90, thresholds: .defaults) == .critical)
        #expect(UsageLevel.level(usedPercent: 89, thresholds: .defaults) == .warning)
    }

    /// **R36, SP1.** Custom thresholds (50, 60) decide the level, on the
    /// rounded whole percent: see `usageMidThresholdCases` for the
    /// arithmetic. 49.5 and 59.5 separate rounded from raw; 49.5, 59.4 and
    /// 59.5 separate the user's thresholds from the defaults (all three are
    /// normal at 70/90). The normal rows are the paired negatives.
    ///
    /// Production edit that makes this fail: ignore `thresholds` and use
    /// fixed 70/90 (49.5, 59.4, 59.5, 60 and 100.1 read normal); compare the
    /// raw percent (49.5 reads normal, 59.5 warning); swap warning and
    /// critical in the comparison; return `.normal` (the stub).
    @Test(arguments: usageMidThresholdCases)
    func customThresholdsDecideTheLevelOnTheRoundedPercent(_ testCase: UsageCustomLevelCase) throws {
        let thresholds = try Self.pair(testCase.warning, testCase.critical)
        #expect(UsageLevel.level(usedPercent: testCase.percent, thresholds: thresholds) == testCase.level)
    }

    /// **R37.** The extreme pairs (1, 100) and (99, 100) behave at their
    /// edges: see `usageExtremeThresholdCases` for the arithmetic. 100.4
    /// and 250 under a critical of 100 are critical, so an over-full window
    /// is always critical.
    ///
    /// Production edit that makes this fail: use `>` instead of `>=` (0.5
    /// reads normal at warning 1, 99.5 reads warning at critical 100); test
    /// critical only when the percent is at most 100 (250 reads warning);
    /// return `.normal` (the stub).
    @Test(arguments: usageExtremeThresholdCases)
    func extremeThresholdsHoldAtTheirEdges(_ testCase: UsageCustomLevelCase) throws {
        let thresholds = try Self.pair(testCase.warning, testCase.critical)
        #expect(UsageLevel.level(usedPercent: testCase.percent, thresholds: thresholds) == testCase.level)
    }

    /// **R38, SP7.** A huge finite percent (1e19, and the largest finite
    /// `Double`) is critical under (70, 90) and (1, 100) and never traps:
    /// both are far above any critical threshold. Window percents are
    /// unbounded above after the shared guard, so this input is reachable.
    /// If the level converts the percent to `Int`, this test crashes the
    /// test host rather than failing an assertion.
    ///
    /// Production edit that makes this fail: compare
    /// `Int(usedPercent.rounded()) >= critical` (traps); return `.normal`
    /// (the stub).
    @Test func aHugeFinitePercentIsCriticalWithoutTrapping() throws {
        let standard = try Self.pair(70, 90)
        let widest = try Self.pair(1, 100)
        for thresholds in [standard, widest] {
            for percent in [1e19, Double.greatestFiniteMagnitude] {
                #expect(UsageLevel.level(usedPercent: percent, thresholds: thresholds) == .critical, "\(percent) is not critical")
            }
        }
    }

    /// **R39, SP1.** The thresholds passed to `UsageFormatting.rows` reach
    /// every bar on both CLI paths and both barred windows. Under (50, 60):
    /// a Codex weekly 49.5 shows "50%" and is a warning (normal at 70/90);
    /// a Codex weekly 59.5 shows "60%" and is critical (normal at 70/90); a
    /// Claude 5h 49.5 shows "50%" and is a warning, and its 7d 59.5 shows
    /// "60%" and is critical, in one reading; a Claude 5h 49.4 shows "49%"
    /// and stays normal (the paired negative: a level that ignores rounding
    /// or reads every bar as alarming fails here).
    ///
    /// Production edit that makes this fail: leave `rows` ignoring
    /// `thresholds` (the stub); pass `.defaults` instead of the argument at
    /// any of `claudeRows`, `codexRows`, `claudeRow`, `codexRow`,
    /// `readingRow` or `progress(for:...)`; thread it to the session bar but
    /// not the weekly one.
    @Test func theThresholdsReachEveryBarThroughTheRowPath() throws {
        let thresholds = try Self.pair(50, 60)
        let future = Self.t0.addingTimeInterval(400_000)

        let codexWarning = try Self.weekly(49.5, resetsAt: future, now: Self.t0, thresholds: thresholds)
        #expect(codexWarning.valueText == "50%")
        #expect(codexWarning.level == .warning)
        let codexCritical = try Self.weekly(59.5, resetsAt: future, now: Self.t0, thresholds: thresholds)
        #expect(codexCritical.valueText == "60%")
        #expect(codexCritical.level == .critical)

        let claudeReading = CLIUsageReading(
            kind: .claude,
            windows: [
                UsageWindow(kind: .fiveHour, usedPercent: 49.5, resetsAt: Self.t0.addingTimeInterval(10_000)),
                UsageWindow(kind: .week, usedPercent: 59.5, resetsAt: future),
            ],
            observedAt: Self.t0
        )
        let claudeRows = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(claudeReading)], codex: [:], now: Self.t0, thresholds: thresholds)
        let claudeRow = try #require(claudeRows.first, "expected one Claude row")
        let session = try #require(claudeRow.sessionProgress, "expected a Claude session bar")
        let week = try #require(claudeRow.weeklyProgress, "expected a Claude weekly bar")
        #expect(session.valueText == "50%")
        #expect(session.level == .warning)
        #expect(week.valueText == "60%")
        #expect(week.level == .critical)

        let quietReading = CLIUsageReading(
            kind: .claude,
            windows: [UsageWindow(kind: .fiveHour, usedPercent: 49.4, resetsAt: Self.t0.addingTimeInterval(10_000))],
            observedAt: Self.t0
        )
        let quietRows = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(quietReading)], codex: [:], now: Self.t0, thresholds: thresholds)
        let quiet = try #require(quietRows.first?.sessionProgress, "expected a Claude session bar")
        #expect(quiet.valueText == "49%")
        #expect(quiet.level == .normal)
    }

    /// **R40.** A passed reset is normal under any thresholds. Under (1, 2)
    /// a Codex weekly 5 with a future reset shows "5%" and is critical (5 is
    /// at or above 2, and would be normal at 70/90, so the positive proves
    /// the custom pair reached the bar); the same reading with its reset 1 s
    /// before the reading and `now` 60 s after shows "reset" and is normal.
    /// (The plan's row uses 95, which is critical at 70/90 as well, so it
    /// could not tell whether the custom pair reached the bar.)
    ///
    /// Production edit that makes this fail: derive the level before the
    /// passed-reset check in `progress`; leave `rows` ignoring `thresholds`
    /// (the live bar reads normal).
    @Test func aPassedResetIsNormalUnderCustomThresholds() throws {
        let thresholds = try Self.pair(1, 2)
        let live = try Self.weekly(5, resetsAt: Self.t0.addingTimeInterval(400_000), now: Self.t0, thresholds: thresholds)
        #expect(live.valueText == "5%", "premise: the live bar shows its percent")
        #expect(live.level == .critical)

        let passed = try Self.weekly(5, resetsAt: Self.t0.addingTimeInterval(-1), now: Self.t0.addingTimeInterval(60), thresholds: thresholds)
        #expect(passed.valueText == "reset", "premise: the reset has passed")
        #expect(passed.level == .normal)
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
