import Foundation
import Observation

/// Usage Threshold Preferences: the footer's warning and critical
/// thresholds, persisted in `UserDefaults` under two keys. A `nil` defaults
/// store keeps changes in memory only.
///
/// Test-first stub: `current` is the sentinel pair, nothing is read or
/// written, and every setter refuses. The keys are the final literals.
@MainActor
@Observable
final class UsageThresholdSettings {
    static let warningKey = "usage.warningThresholdPercent"
    static let criticalKey = "usage.criticalThresholdPercent"

    @ObservationIgnored private let defaults: UserDefaults?

    private(set) var current: UsageThresholds = .defaults
    private(set) var storedValuesWereInvalid = false

    init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    var persistsChanges: Bool { false }

    var canRestoreDefaults: Bool { false }

    @discardableResult
    func setWarning(_ percent: Int) -> Bool {
        false
    }

    @discardableResult
    func setCritical(_ percent: Int) -> Bool {
        false
    }

    func restoreDefaults() {}
}
