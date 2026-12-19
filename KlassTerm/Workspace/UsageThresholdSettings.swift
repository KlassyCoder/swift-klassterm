import Foundation
import Observation

/// Usage Threshold Preferences: the footer's warning and critical
/// thresholds, persisted in `UserDefaults` under two keys. A `nil` defaults
/// store keeps changes in memory only.
///
/// The stored pair is decoded once at init (`UsageThresholds.decode`); an
/// external edit of the defaults while the app runs is not observed, and the
/// next successful change writes the in-app pair over it. Every successful
/// change writes both keys, so a surviving invalid partner cannot void it at
/// the next launch.
@MainActor
@Observable
final class UsageThresholdSettings {
    static let warningKey = "usage.warningThresholdPercent"
    static let criticalKey = "usage.criticalThresholdPercent"

    @ObservationIgnored private let defaults: UserDefaults?

    private(set) var current: UsageThresholds
    /// True while a stored value was present but unusable at load. Set only
    /// by the load; cleared by a successful change or Restore Defaults.
    private(set) var storedValuesWereInvalid: Bool

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        let decoded = UsageThresholds.decode(
            storedWarning: defaults?.object(forKey: Self.warningKey),
            storedCritical: defaults?.object(forKey: Self.criticalKey)
        )
        self.current = decoded.thresholds
        self.storedValuesWereInvalid = decoded.storedValuesWereInvalid
    }

    var persistsChanges: Bool { defaults != nil }

    /// Restore Defaults has something to do: the pair differs from the
    /// defaults, or the stored values could not be read.
    var canRestoreDefaults: Bool { current != .defaults || storedValuesWereInvalid }

    /// Refuses (returns false, writes nothing) unless the result still
    /// satisfies `1 <= warning < critical <= 100`.
    @discardableResult
    func setWarning(_ percent: Int) -> Bool {
        guard let candidate = UsageThresholds(warning: percent, critical: current.critical) else { return false }
        commit(candidate)
        return true
    }

    /// Refuses (returns false, writes nothing) unless the result still
    /// satisfies `1 <= warning < critical <= 100`.
    @discardableResult
    func setCritical(_ percent: Int) -> Bool {
        guard let candidate = UsageThresholds(warning: current.warning, critical: percent) else { return false }
        commit(candidate)
        return true
    }

    /// Removes both keys (so unreadable values go too) and returns to 70/90.
    func restoreDefaults() {
        defaults?.removeObject(forKey: Self.warningKey)
        defaults?.removeObject(forKey: Self.criticalKey)
        current = .defaults
        storedValuesWereInvalid = false
    }

    private func commit(_ candidate: UsageThresholds) {
        current = candidate
        storedValuesWereInvalid = false
        defaults?.set(candidate.warning, forKey: Self.warningKey)
        defaults?.set(candidate.critical, forKey: Self.criticalKey)
    }
}
