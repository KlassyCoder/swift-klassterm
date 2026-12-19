import CoreFoundation
import Foundation

/// Usage Threshold Preferences: the whole displayed percents at or above
/// which a usage footer bar is drawn as a warning or as critical.
///
/// Invariant: `1 <= warning < critical <= 100`. The only public constructor
/// and `decode` both enforce it, so the stepper ranges below are never empty.
nonisolated struct UsageThresholds: Equatable, Sendable {
    /// The whole percents a threshold may take. A displayed percent can
    /// exceed 100 ("100%+"), so with the cap at 100 an over-full window is
    /// always critical.
    static let percentRange: ClosedRange<Int> = 1...100
    static let defaults = UsageThresholds(uncheckedWarning: 70, critical: 90)

    let warning: Int
    let critical: Int

    /// `nil` unless both values are in `percentRange` and `warning` is
    /// strictly below `critical`.
    init?(warning: Int, critical: Int) {
        guard Self.percentRange.contains(warning),
              Self.percentRange.contains(critical),
              warning < critical else { return nil }
        self.warning = warning
        self.critical = critical
    }

    private init(uncheckedWarning warning: Int, critical: Int) {
        self.warning = warning
        self.critical = critical
    }

    /// Everything from the floor up to one below the critical value.
    var warningStepperRange: ClosedRange<Int> { Self.percentRange.lowerBound...(critical - 1) }
    /// Everything from one above the warning value up to the cap.
    var criticalStepperRange: ClosedRange<Int> { (warning + 1)...Self.percentRange.upperBound }

    // Plain `String`s built with `String(_:)`, so the view uses the
    // non-localized `Text(_: String)` overload and no grouping separator or
    // format-string `%` hazard applies.
    var warningText: String { "Warning at " + String(warning) + "%" }
    var criticalText: String { "Critical at " + String(critical) + "%" }
    var warningAccessibilityValue: String { String(warning) + " percent" }
    var criticalAccessibilityValue: String { String(critical) + " percent" }

    /// Reads a stored pair. Each key is decoded on its own (an absent key is
    /// its default; a present but unusable one is its default and marks the
    /// result invalid); then the pair must satisfy the order guard, or both
    /// fall back to the defaults, again marked invalid.
    static func decode(storedWarning: Any?, storedCritical: Any?) -> UsageThresholdsDecodeResult {
        var invalid = false
        func read(_ stored: Any?, fallback: Int) -> Int {
            guard let stored else { return fallback }
            if let value = wholePercent(stored) { return value }
            invalid = true
            return fallback
        }
        let warning = read(storedWarning, fallback: defaults.warning)
        let critical = read(storedCritical, fallback: defaults.critical)
        guard let pair = UsageThresholds(warning: warning, critical: critical) else {
            return UsageThresholdsDecodeResult(thresholds: .defaults, storedValuesWereInvalid: true)
        }
        return UsageThresholdsDecodeResult(thresholds: pair, storedValuesWereInvalid: invalid)
    }

    /// A stored value is usable only if it is a number (not a boolean, which
    /// would read as 0 or 1; not a string), finite, integral, and in
    /// `percentRange`. Compared as `Double` before converting, so a huge
    /// value cannot trap.
    private static func wholePercent(_ stored: Any) -> Int? {
        guard let number = stored as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value == value.rounded(),
              value >= Double(percentRange.lowerBound),
              value <= Double(percentRange.upperBound) else { return nil }
        return Int(value)
    }
}

/// The thresholds read from storage, and whether a stored value was present
/// but unusable (so the defaults are in use in its place).
nonisolated struct UsageThresholdsDecodeResult: Equatable, Sendable {
    let thresholds: UsageThresholds
    let storedValuesWereInvalid: Bool
}
