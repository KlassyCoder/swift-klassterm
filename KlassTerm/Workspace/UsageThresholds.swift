import Foundation

/// Usage Threshold Preferences: the whole displayed percents at or above
/// which a usage footer bar is drawn as a warning or as critical.
///
/// Test-first stub: every value is the `Int.max` sentinel, every text is a
/// placeholder, and `decode` ignores what is stored. The implementation
/// enforces `1 <= warning < critical <= 100` and defaults to 70 and 90.
nonisolated struct UsageThresholds: Equatable, Sendable {
    static let percentRange: ClosedRange<Int> = Int.max...Int.max
    static let defaults = UsageThresholds(unimplemented: ())

    let warning: Int
    let critical: Int

    init?(warning: Int, critical: Int) {
        self.init(unimplemented: ())
    }

    private init(unimplemented: Void) {
        self.warning = Int.max
        self.critical = Int.max
    }

    var warningStepperRange: ClosedRange<Int> { Int.max...Int.max }
    var criticalStepperRange: ClosedRange<Int> { Int.max...Int.max }

    var warningText: String { "UNIMPLEMENTED-THRESHOLD" }
    var criticalText: String { "UNIMPLEMENTED-THRESHOLD" }
    var warningAccessibilityValue: String { "UNIMPLEMENTED-THRESHOLD" }
    var criticalAccessibilityValue: String { "UNIMPLEMENTED-THRESHOLD" }

    static func decode(storedWarning: Any?, storedCritical: Any?) -> UsageThresholdsDecodeResult {
        UsageThresholdsDecodeResult(thresholds: .defaults, storedValuesWereInvalid: false)
    }
}

/// The thresholds read from storage, and whether a stored value was present
/// but unusable (so the defaults are in use in its place).
nonisolated struct UsageThresholdsDecodeResult: Equatable, Sendable {
    let thresholds: UsageThresholds
    let storedValuesWereInvalid: Bool
}
