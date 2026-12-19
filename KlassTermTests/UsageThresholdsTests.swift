import Foundation
import Testing
@testable import KlassTerm

/// One `(warning, critical)` pair offered to `UsageThresholds.init?`.
nonisolated struct UsageThresholdPairCase: Sendable, CustomTestStringConvertible {
    let warning: Int
    let critical: Int
    var testDescription: String { "(\(warning), \(critical))" }
}

/// A valid pair and the two stepper ranges it must produce.
nonisolated struct UsageThresholdRangeCase: Sendable, CustomTestStringConvertible {
    let warning: Int
    let critical: Int
    let warningRange: ClosedRange<Int>
    let criticalRange: ClosedRange<Int>
    var testDescription: String { "(\(warning), \(critical))" }
}

nonisolated let usageThresholdAcceptedPairs: [UsageThresholdPairCase] = [
    UsageThresholdPairCase(warning: 70, critical: 90),
    UsageThresholdPairCase(warning: 1, critical: 2),
    UsageThresholdPairCase(warning: 99, critical: 100),
    UsageThresholdPairCase(warning: 50, critical: 60),
    UsageThresholdPairCase(warning: 1, critical: 100),
]

nonisolated let usageThresholdRefusedPairs: [UsageThresholdPairCase] = [
    UsageThresholdPairCase(warning: 0, critical: 50),
    UsageThresholdPairCase(warning: 50, critical: 101),
    UsageThresholdPairCase(warning: 50, critical: 50),
    UsageThresholdPairCase(warning: 60, critical: 50),
    UsageThresholdPairCase(warning: 100, critical: 100),
    UsageThresholdPairCase(warning: -1, critical: 50),
    UsageThresholdPairCase(warning: Int.max, critical: Int.max),
]

nonisolated let usageThresholdRangeCases: [UsageThresholdRangeCase] = [
    UsageThresholdRangeCase(warning: 70, critical: 90, warningRange: 1...89, criticalRange: 71...100),
    UsageThresholdRangeCase(warning: 1, critical: 2, warningRange: 1...1, criticalRange: 2...100),
    UsageThresholdRangeCase(warning: 99, critical: 100, warningRange: 1...99, criticalRange: 100...100),
    UsageThresholdRangeCase(warning: 50, critical: 60, warningRange: 1...59, criticalRange: 51...100),
]

/// Usage Threshold Preferences, the pure value type: the pair guard
/// (`1 <= warning < critical <= 100`), the stepper ranges derived from it,
/// the label and VoiceOver text, and the strict decode of non-finite stored
/// numbers. Rows R14, R32, R33, R34 and the `percentRange` cap.
///
/// Every expected value is a literal typed from the plan's matrix, never a
/// value read back from `UsageThresholds.defaults` or the type under test.
@Suite("Usage thresholds value")
struct UsageThresholdsTests {

    /// Builds a pair the guard must accept, with a premise that it holds
    /// exactly the given values (recorded, not halting, so the assertions
    /// after it are still observed).
    private static func pair(_ warning: Int, _ critical: Int) throws -> UsageThresholds {
        let thresholds = try #require(UsageThresholds(warning: warning, critical: critical), "premise: the guard accepts this pair")
        #expect(thresholds.warning == warning && thresholds.critical == critical, "premise: the pair holds the values it was built from")
        return thresholds
    }

    /// The cap on a threshold: whole percents 1 through 100.
    ///
    /// Production edit that makes this fail: widen the cap to `0...100` or
    /// `1...99`, or leave the sentinel range.
    @Test func thePercentCapIsOneThroughOneHundred() {
        #expect(UsageThresholds.percentRange == 1...100)
    }

    /// **R32, SP2 (accepted half).** Each pair inside `1 <= w < c <= 100`
    /// constructs and stores exactly its two values. (1, 2) and (99, 100)
    /// are the tightest pairs at each end; (1, 100) is the widest. Paired
    /// with the refusals below so a guard that refuses everything fails here.
    ///
    /// Production edit that makes this fail: check `w + 1 < c` (refuses
    /// (1, 2)); cap at 99 (refuses (99, 100)); swap the stored fields; store
    /// a clamped value.
    @Test(arguments: usageThresholdAcceptedPairs)
    func theGuardAcceptsAnOrderedPairInRange(_ testCase: UsageThresholdPairCase) throws {
        let thresholds = try #require(UsageThresholds(warning: testCase.warning, critical: testCase.critical), "the guard refused a valid pair")
        #expect(thresholds.warning == testCase.warning)
        #expect(thresholds.critical == testCase.critical)
    }

    /// **R32, SP2 (refused half).** 0 and -1 are below the cap, 101 above
    /// it, (50, 50) and (100, 100) are equal (warning must be strictly
    /// below critical), (60, 50) is inverted, and (`Int.max`, `Int.max`) is
    /// both out of range and equal without trapping.
    ///
    /// Production edit that makes this fail: check `w <= c` (accepts (50,
    /// 50) and (100, 100)); check only the order (accepts (0, 50) and (50,
    /// 101)); check only the range (accepts (60, 50)); always succeed (the
    /// stub).
    @Test(arguments: usageThresholdRefusedPairs)
    func theGuardRefusesAnUnorderedOrOutOfRangePair(_ testCase: UsageThresholdPairCase) {
        #expect(UsageThresholds(warning: testCase.warning, critical: testCase.critical) == nil)
    }

    /// **R33, SP3.** The warning stepper runs from 1 to one below critical
    /// and the critical stepper from one above warning to 100, so neither
    /// can reach its partner and neither range is empty at the extremes:
    /// (70, 90) gives 1...89 and 71...100; (1, 2) gives 1...1 and 2...100;
    /// (99, 100) gives 1...99 and 100...100; (50, 60) gives 1...59 and
    /// 51...100.
    ///
    /// Production edit that makes this fail: let warning reach critical
    /// (`1...critical`); start critical at warning (`warning...100`); start
    /// warning at 0; cap critical at 99.
    @Test(arguments: usageThresholdRangeCases)
    func theStepperRangesStopShortOfThePartner(_ testCase: UsageThresholdRangeCase) throws {
        let thresholds = try Self.pair(testCase.warning, testCase.critical)
        #expect(thresholds.warningStepperRange == testCase.warningRange)
        #expect(thresholds.criticalStepperRange == testCase.criticalRange)
    }

    /// **R34.** The stepper labels and their VoiceOver values are plain
    /// strings built from the whole percent: (70, 90) reads "Warning at
    /// 70%", "Critical at 90%", "70 percent", "90 percent"; (1, 100) reads
    /// "Warning at 1%", "Critical at 100%", "1 percent", "100 percent".
    ///
    /// Production edit that makes this fail: swap the two labels; drop the
    /// percent sign; speak "%" instead of "percent"; build the text from a
    /// formatter that adds grouping or a decimal ("70.0%").
    @Test func theLabelsAndSpokenValuesNameTheWholePercent() throws {
        let standard = try Self.pair(70, 90)
        #expect(standard.warningText == "Warning at 70%")
        #expect(standard.criticalText == "Critical at 90%")
        #expect(standard.warningAccessibilityValue == "70 percent")
        #expect(standard.criticalAccessibilityValue == "90 percent")

        let widest = try Self.pair(1, 100)
        #expect(widest.warningText == "Warning at 1%")
        #expect(widest.criticalText == "Critical at 100%")
        #expect(widest.warningAccessibilityValue == "1 percent")
        #expect(widest.criticalAccessibilityValue == "100 percent")
    }

    /// **R14, SP4.** A non-finite stored number (NaN, +infinity, -infinity,
    /// as the `NSNumber` a defaults read returns) is invalid and never
    /// converted (an `Int(_:)` of any of them traps the host). With the
    /// warning value invalid and critical 90, warning falls back to its
    /// default: 70/90, flagged. With warning 50 and the critical value
    /// invalid, critical falls back to 90: 50/90, flagged, which shows each
    /// key is judged on its own.
    ///
    /// Production edit that makes this fail: accept any `NSNumber` and
    /// convert with `Int(n.doubleValue)` (traps); check `isFinite` on one
    /// key only; fall back to 70/90 for the whole pair when one key is bad
    /// (the 50/90 case reads 70/90); forget to set the flag.
    @Test func aNonFiniteStoredNumberIsInvalid() {
        for bad in [Double.nan, Double.infinity, -Double.infinity] {
            let badWarning = UsageThresholds.decode(storedWarning: NSNumber(value: bad), storedCritical: NSNumber(value: 90))
            #expect(badWarning.thresholds.warning == 70, "warning \(bad) did not fall back to 70")
            #expect(badWarning.thresholds.critical == 90, "warning \(bad) disturbed critical 90")
            #expect(badWarning.storedValuesWereInvalid, "warning \(bad) was not flagged")

            let badCritical = UsageThresholds.decode(storedWarning: NSNumber(value: 50), storedCritical: NSNumber(value: bad))
            #expect(badCritical.thresholds.warning == 50, "critical \(bad) disturbed warning 50")
            #expect(badCritical.thresholds.critical == 90, "critical \(bad) did not fall back to 90")
            #expect(badCritical.storedValuesWereInvalid, "critical \(bad) was not flagged")
        }
    }

    /// **R14's paired permit (the pure-decode form of R2).** Two finite,
    /// integral, in-range, ordered numbers decode to exactly themselves with
    /// the flag clear, so `aNonFiniteStoredNumberIsInvalid` is not passed by
    /// a decode that always returns 70/90 flagged.
    ///
    /// Production edit that makes this fail: always return the defaults;
    /// set the flag whenever a key is present; read the keys swapped.
    @Test func aValidStoredPairDecodesToItself() {
        let decoded = UsageThresholds.decode(storedWarning: NSNumber(value: 50), storedCritical: NSNumber(value: 80))
        #expect(decoded.thresholds.warning == 50)
        #expect(decoded.thresholds.critical == 80)
        #expect(decoded.storedValuesWereInvalid == false)
    }
}
