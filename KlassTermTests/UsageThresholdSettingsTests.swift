import Foundation
import Testing
@testable import KlassTerm

/// The persisted key literals, typed here (not read from the store's
/// constants) so a renamed key reddens the reading tests too. File-scope
/// immutable strings, so the nonisolated fixture type can read them.
private let usageWarningKeyLiteral = "usage.warningThresholdPercent"
private let usageCriticalKeyLiteral = "usage.criticalThresholdPercent"

/// Usage Threshold Preferences, the store: what `UsageThresholdSettings`
/// reads from a defaults domain at init (rows R1-R13, R15-R19), what its
/// setters and Restore Defaults write (R20-R27), the memory-only store
/// (R28), an external write while running (R29), domain isolation (R30) and
/// the persisted format (R31).
///
/// Every test uses its own fresh `UserDefaults(suiteName:)` (the
/// `MessagingSpawnWiringTests` pattern), emptied before use and after, and
/// never `UserDefaults.standard`. Stored values are written before the store
/// is built unless the test says otherwise. Every expected value is a
/// literal from the plan's matrix with its arithmetic in the doc comment;
/// the defaults are 70 (warning) and 90 (critical).
@MainActor
@Suite("Usage threshold settings store")
struct UsageThresholdSettingsTests {
    /// A fresh, empty, isolated defaults domain.
    private struct DefaultsDomain {
        let name: String
        let defaults: UserDefaults

        init() throws {
            name = "com.klassconcepts.KlassTerm.tests.usage-thresholds.\(UUID().uuidString)"
            defaults = try #require(UserDefaults(suiteName: name), "premise: a fresh suite opens")
            defaults.removePersistentDomain(forName: name)
        }

        func tearDown() {
            defaults.removePersistentDomain(forName: name)
        }

        var warning: Any? { defaults.object(forKey: usageWarningKeyLiteral) }
        var critical: Any? { defaults.object(forKey: usageCriticalKeyLiteral) }
        var hasWarning: Bool { warning != nil }
        var hasCritical: Bool { critical != nil }
    }

    /// Writes the given raw values (a `nil` leaves the key absent), checks
    /// the suite holds exactly that presence, and builds a store over it.
    private static func store(over suite: DefaultsDomain, warning: Any?, critical: Any?) -> UsageThresholdSettings {
        if let warning { suite.defaults.set(warning, forKey: usageWarningKeyLiteral) }
        if let critical { suite.defaults.set(critical, forKey: usageCriticalKeyLiteral) }
        let wroteWarning = warning != nil
        let wroteCritical = critical != nil
        #expect(suite.hasWarning == wroteWarning, "premise: the warning key's presence is what the test wrote")
        #expect(suite.hasCritical == wroteCritical, "premise: the critical key's presence is what the test wrote")
        return UsageThresholdSettings(defaults: suite.defaults)
    }

    private static func expectState(
        _ settings: UsageThresholdSettings,
        warning: Int,
        critical: Int,
        invalid: Bool,
        _ comment: Comment,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(settings.current.warning == warning, comment, sourceLocation: sourceLocation)
        #expect(settings.current.critical == critical, comment, sourceLocation: sourceLocation)
        #expect(settings.storedValuesWereInvalid == invalid, comment, sourceLocation: sourceLocation)
    }

    /// Loads one stored pair into a fresh suite and checks the decoded state.
    private static func expectLoad(
        warning stored: Any?,
        critical storedCritical: Any?,
        gives warning: Int,
        _ critical: Int,
        invalid: Bool,
        _ comment: Comment,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = store(over: suite, warning: stored, critical: storedCritical)
        expectState(settings, warning: warning, critical: critical, invalid: invalid, comment, sourceLocation: sourceLocation)
    }

    // MARK: - Reading at init

    /// **R1.** A fresh install (neither key) reads the defaults, 70/90, and
    /// is not flagged.
    ///
    /// Production edit that makes this fail: read with
    /// `integer(forKey:)` (absent reads 0, invalid); flag a missing key;
    /// start from anything but 70/90.
    @Test func aFreshInstallReadsTheDefaults() throws {
        try Self.expectLoad(warning: nil, critical: nil, gives: 70, 90, invalid: false, "R1")
    }

    /// **R2 (the permit for every refusal below).** A stored valid pair, W 50
    /// and C 80 as integers, reads as 50/80, not flagged.
    ///
    /// Production edit that makes this fail: ignore the stored values;
    /// read the keys swapped; flag any present key.
    @Test func aStoredValidPairIsRead() throws {
        try Self.expectLoad(warning: 50, critical: 80, gives: 50, 80, invalid: false, "R2")
    }

    /// **R3.** One key only, the pair still ordered: W 50 with C absent
    /// reads 50 and the default 90, so 50/90, not flagged (a missing key is
    /// not invalid).
    ///
    /// Production edit that makes this fail: fall back to 70/90 whenever a
    /// key is missing; flag a missing key.
    @Test func oneStoredKeyCombinesWithTheOtherDefault() throws {
        try Self.expectLoad(warning: 50, critical: nil, gives: 50, 90, invalid: false, "R3")
    }

    /// **R4, SP2.** Each value passes its own check but the pair does not:
    /// C 60 alone is in range, but the default warning 70 >= 60, so the
    /// pair falls back to 70/90, flagged.
    ///
    /// Production edit that makes this fail: check each key but not the
    /// pair (gives 70/60, which breaks the order and empties the stepper
    /// ranges).
    @Test func aStoredCriticalBelowTheDefaultWarningFallsBack() throws {
        try Self.expectLoad(warning: nil, critical: 60, gives: 70, 90, invalid: true, "R4")
    }

    /// **R5, SP2.** The other direction: W 95 with C absent; 95 >= the
    /// default critical 90, so 70/90, flagged.
    ///
    /// Production edit that makes this fail: check each key but not the
    /// pair (gives 95/90).
    @Test func aStoredWarningAboveTheDefaultCriticalFallsBack() throws {
        try Self.expectLoad(warning: 95, critical: nil, gives: 70, 90, invalid: true, "R5")
    }

    /// **R6, SP2.** An equal pair, W 80 and C 80: warning must be strictly
    /// below critical, so 70/90, flagged.
    ///
    /// Production edit that makes this fail: check `warning <= critical`.
    @Test func anEqualStoredPairFallsBack() throws {
        try Self.expectLoad(warning: 80, critical: 80, gives: 70, 90, invalid: true, "R6")
    }

    /// **R7, SP2.** An inverted pair, W 90 and C 70: 70/90, flagged (not
    /// swapped into 70/90 silently, which would clear the flag).
    ///
    /// Production edit that makes this fail: swap an inverted pair instead
    /// of rejecting it (flag stays false); skip the pair check.
    @Test func anInvertedStoredPairFallsBack() throws {
        try Self.expectLoad(warning: 90, critical: 70, gives: 70, 90, invalid: true, "R7")
    }

    /// **R8.** Below the cap: W 0 is invalid, so warning is the default 70;
    /// with C 90 that is 70/90, flagged.
    ///
    /// Production edit that makes this fail: allow 0 (the range `0...100`).
    @Test func aStoredZeroIsInvalid() throws {
        try Self.expectLoad(warning: 0, critical: 90, gives: 70, 90, invalid: true, "R8")
    }

    /// **R9.** Above the cap: C 101 is invalid, so critical is the default
    /// 90; W 50 survives, so 50/90, flagged.
    ///
    /// Production edit that makes this fail: allow 101; clamp 101 to 100
    /// (gives 50/100); fall back for the whole pair (gives 70/90).
    @Test func aStoredValueAboveOneHundredIsInvalid() throws {
        try Self.expectLoad(warning: 50, critical: 101, gives: 50, 90, invalid: true, "R9")
    }

    /// **R10.** A negative value, W -5 with C 90: 70/90, flagged.
    ///
    /// Production edit that makes this fail: check only the upper bound.
    @Test func aStoredNegativeIsInvalid() throws {
        try Self.expectLoad(warning: -5, critical: 90, gives: 70, 90, invalid: true, "R10")
    }

    /// **R11.** Far out of range, W 7000 and W `Int.max`, each with C 90:
    /// 70/90, flagged, and no trap.
    ///
    /// Production edit that makes this fail: clamp into range and then
    /// repair the pair (gives 89/90 unflagged); convert `doubleValue` to
    /// `Int` before the range check (`Int(Double(Int.max))` traps the host,
    /// a crash rather than an assertion).
    @Test func aFarOutOfRangeStoredValueIsInvalid() throws {
        try Self.expectLoad(warning: 7000, critical: 90, gives: 70, 90, invalid: true, "R11 7000")
        try Self.expectLoad(warning: Int.max, critical: 90, gives: 70, 90, invalid: true, "R11 Int.max")
    }

    /// **Bound pairs read back (review finding 7, falsifier B15).** Stored
    /// integer pairs sitting on the edges of `1...100` are accepted exactly,
    /// not flagged: 1/100 (both bounds at once), 99/100 (critical on the
    /// upper bound, warning 99 < 100), and 1/2 (warning on the lower bound,
    /// critical 2 > 1). Premise: each pair is in order and every value is
    /// inside 1...100, so any rejection comes from a bound check alone.
    /// Expected values are the stored values themselves.
    ///
    /// Production edit that makes this fail, in
    /// `KlassTerm/Workspace/UsageThresholds.swift` `wholePercent`:
    /// - upper bound, before `value <= Double(percentRange.upperBound) else { return nil }`,
    ///   after `value < Double(percentRange.upperBound) else { return nil }`.
    ///   Stored critical 100 is rejected: 1/100 reads 1/90 flagged, and
    ///   99/100 reads 70/90 flagged (the 99 >= default critical 90 pair
    ///   check falls back).
    /// - lower bound, before `value >= Double(percentRange.lowerBound),`,
    ///   after `value > Double(percentRange.lowerBound),`. Stored warning 1
    ///   is rejected: 1/100 reads 70/100 flagged, and 1/2 reads 70/90
    ///   flagged (70 >= 2 falls back).
    @Test func storedBoundValuesAreReadBack() throws {
        try Self.expectLoad(warning: 1, critical: 100, gives: 1, 100, invalid: false, "bound 1/100")
        try Self.expectLoad(warning: 99, critical: 100, gives: 99, 100, invalid: false, "bound 99/100")
        try Self.expectLoad(warning: 1, critical: 2, gives: 1, 2, invalid: false, "bound 1/2")
    }

    /// **R12 (permit for R13).** An integral `Double`, W 50.0 with C 90, is
    /// accepted as 50: 50/90, not flagged. Premise: the suite returns it as
    /// the `Double` 50. (The plan's row uses 70.0, where acceptance and
    /// fallback both read 70 and only the flag separates them; 50.0
    /// separates them on the value as well.)
    ///
    /// Production edit that makes this fail: reject every number whose
    /// storage type is floating (`CFNumberIsFloatType`), so an integral
    /// 50.0 written by `defaults write -float` is refused; flag any
    /// `Double` even when it is accepted.
    @Test func anIntegralDoubleIsAccepted() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: 50.0, critical: 90)
        #expect(suite.warning as? Double == 50, "premise: the suite holds 50 as a number readable as Double")
        Self.expectState(settings, warning: 50, critical: 90, invalid: false, "R12")
    }

    /// **R13, SP4.** A fractional `Double`, W 50.5 with C 90, is invalid:
    /// 70/90, flagged. Truncating would give 50/90 and rounding 51/90;
    /// neither is a value the user chose.
    ///
    /// Production edit that makes this fail: `Int(n.doubleValue)` (50/90);
    /// `Int(n.doubleValue.rounded())` (51/90); `n.intValue` (50/90).
    @Test func aFractionalDoubleIsInvalid() throws {
        try Self.expectLoad(warning: 50.5, critical: 90, gives: 70, 90, invalid: true, "R13")
    }

    /// **R15, SP4.** A stored Boolean, W `true` with C 90, is invalid, not
    /// 1: 70/90, flagged. Premise: a plain `as? Int` of the stored value
    /// reads 1, so a decoder without the CFBoolean check would give 1/90
    /// unflagged and this row discriminates.
    ///
    /// Production edit that makes this fail: accept any `NSNumber` (or
    /// `as? Int`) without rejecting `CFBoolean`.
    @Test func aStoredBooleanIsInvalid() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: true, critical: 90)
        #expect(suite.warning as? Int == 1, "premise: a plain Int cast reads the stored true as 1")
        Self.expectState(settings, warning: 70, critical: 90, invalid: true, "R15")
    }

    /// **R16, SP4.** A digit string is invalid: W "70" with C 90 gives
    /// 70/90 flagged, and W "50" with C 90 also gives 70/90 flagged, where
    /// a string-coercing reader gives 50/90 unflagged. Premise:
    /// `integer(forKey:)` coerces the stored "50" to 50.
    ///
    /// Production edit that makes this fail: read with
    /// `integer(forKey:)`; parse strings with `Int(_:)`.
    @Test func aStoredDigitStringIsInvalid() throws {
        try Self.expectLoad(warning: "70", critical: 90, gives: 70, 90, invalid: true, "R16 \"70\"")

        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: "50", critical: 90)
        #expect(suite.defaults.integer(forKey: usageWarningKeyLiteral) == 50, "premise: integer(forKey:) coerces the stored string to 50")
        Self.expectState(settings, warning: 70, critical: 90, invalid: true, "R16 \"50\"")
    }

    /// **R17.** Trailing and leading junk around digits ("50abc", "50 ",
    /// " 50", "50%", "50\n"), each with C 90, gives 70/90, flagged.
    ///
    /// Production edit that makes this fail: trim and parse strings; parse
    /// a leading integer prefix.
    @Test func aStoredStringWithJunkIsInvalid() throws {
        for junk in ["50abc", "50 ", " 50", "50%", "50\n"] {
            try Self.expectLoad(warning: junk, critical: 90, gives: 70, 90, invalid: true, "R17 \(junk.debugDescription)")
        }
    }

    /// **R18.** A value of the wrong container type (`Data` of the bytes
    /// "50", an array `[50]`, a dictionary `["w": 50]`, a `Date` 50 s after
    /// the epoch), each with C 90, gives 70/90, flagged.
    ///
    /// Production edit that makes this fail: decode `Data` as UTF-8 digits;
    /// take an array's first element; read a `Date`'s time interval.
    @Test func aStoredValueOfTheWrongTypeIsInvalid() throws {
        let values: [Any] = [Data([0x35, 0x30]), [50], ["w": 50], Date(timeIntervalSince1970: 50)]
        for value in values {
            try Self.expectLoad(warning: value, critical: 90, gives: 70, 90, invalid: true, "R18 \(type(of: value))")
        }
    }

    /// **R19.** One invalid key whose default still orders with the
    /// surviving partner: W "junk" (default 70) with C 95 gives 70/95,
    /// flagged.
    ///
    /// Production edit that makes this fail: fall back for the whole pair
    /// when one key is invalid (gives 70/90).
    @Test func anInvalidKeyKeepsAValidPartner() throws {
        try Self.expectLoad(warning: "junk", critical: 95, gives: 70, 95, invalid: true, "R19")
    }

    // MARK: - Changes

    /// **R20, SP5 (the permit for R21 and R22).** From the defaults,
    /// `setWarning(60)` returns true, the store reads 60/90, and the suite
    /// holds both keys as integers: W 60 and C 90.
    ///
    /// Production edit that makes this fail: write only the changed key
    /// (C absent); write strings; refuse (the stub); not update `current`.
    @Test func aValidChangeStoresTheWholePair() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: nil, critical: nil)
        #expect(settings.setWarning(60))
        Self.expectState(settings, warning: 60, critical: 90, invalid: false, "R20")
        #expect(suite.warning as? Int == 60)
        #expect(suite.critical as? Int == 90)
    }

    /// **R21.** From the defaults, `setWarning(90)` would equal the
    /// critical 90, so it returns false, the store still reads 70/90, and
    /// the suite holds neither key. Paired permit: R20.
    ///
    /// Production edit that makes this fail: accept `warning <= critical`;
    /// write before validating.
    @Test func aChangeOntoThePartnerIsRefused() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: nil, critical: nil)
        #expect(settings.setWarning(90) == false)
        Self.expectState(settings, warning: 70, critical: 90, invalid: false, "R21")
        #expect(!suite.hasWarning)
        #expect(!suite.hasCritical)
    }

    /// **R22.** Out-of-range warnings (0, -1, 101, `Int.max`, `Int.min`)
    /// each return false, leave 70/90, write nothing, and do not trap.
    /// Paired permit: R20.
    ///
    /// Production edit that makes this fail: clamp instead of refusing;
    /// check only the order (accepts 0 and -1); write before validating.
    @Test func anOutOfRangeWarningIsRefused() throws {
        for percent in [0, -1, 101, Int.max, Int.min] {
            let suite = try DefaultsDomain()
            defer { suite.tearDown() }
            let settings = Self.store(over: suite, warning: nil, critical: nil)
            #expect(settings.setWarning(percent) == false, "R22 \(percent) accepted")
            Self.expectState(settings, warning: 70, critical: 90, invalid: false, "R22 \(percent)")
            #expect(!suite.hasWarning, "R22 \(percent) wrote the warning key")
            #expect(!suite.hasCritical, "R22 \(percent) wrote the critical key")
        }
    }

    /// **R23.** Critical bounds from the defaults (70/90): `setCritical(70)`
    /// equals the warning, refused; `setCritical(101)` is above the cap,
    /// refused; `setCritical(100)` is accepted, 70/100; then
    /// `setCritical(71)` (one above warning) is accepted, 70/71, and the
    /// suite holds W 70 and C 71.
    ///
    /// Production edit that makes this fail: cap at 99 (100 refused); allow
    /// `critical >= warning` (70 accepted); refuse everything (the stub).
    @Test func criticalChangesHonourTheirBounds() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: nil, critical: nil)
        #expect(settings.setCritical(70) == false, "70 equals the warning")
        #expect(settings.setCritical(101) == false, "101 is above the cap")
        Self.expectState(settings, warning: 70, critical: 90, invalid: false, "R23 after refusals")
        #expect(!suite.hasCritical, "a refused critical change wrote the key")

        #expect(settings.setCritical(100), "100 is the cap")
        Self.expectState(settings, warning: 70, critical: 100, invalid: false, "R23 at 100")
        #expect(settings.setCritical(71), "71 is one above the warning")
        Self.expectState(settings, warning: 70, critical: 71, invalid: false, "R23 at 71")
        #expect(suite.warning as? Int == 70)
        #expect(suite.critical as? Int == 71)
    }

    /// **R24, SP5, SP8.** Recovery from bad stored state: stored W 90 and
    /// C 70 (inverted) load as 70/90 flagged; `setWarning(60)` returns
    /// true, reads 60/90 and clears the flag; the suite holds W 60 and C
    /// 90 (the inverted C 70 is overwritten); a new store over the same
    /// suite reads 60/90 unflagged.
    ///
    /// Production edit that makes this fail: write only W (the stale C 70
    /// survives and the reload reads 70/90 flagged); never clear the flag
    /// on a successful change.
    @Test func aValidChangeRepairsAnInvalidStoredPair() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: 90, critical: 70)
        Self.expectState(settings, warning: 70, critical: 90, invalid: true, "R24 premise: the inverted pair loads flagged")
        #expect(settings.setWarning(60))
        Self.expectState(settings, warning: 60, critical: 90, invalid: false, "R24 after the change")
        #expect(suite.warning as? Int == 60)
        #expect(suite.critical as? Int == 90)
        let reloaded = UsageThresholdSettings(defaults: suite.defaults)
        Self.expectState(reloaded, warning: 60, critical: 90, invalid: false, "R24 reload")
    }

    /// **R25.** Restore Defaults from a stored 50/80: the store reads
    /// 70/90, unflagged, `canRestoreDefaults` is false, the suite holds
    /// neither key, and a reload reads 70/90 unflagged. Premise: before the
    /// restore it reads 50/80 and can restore.
    ///
    /// Production edit that makes this fail: write 70 and 90 instead of
    /// removing the keys; reset `current` without touching the suite (the
    /// reload reads 50/80); a no-op restore (the stub).
    @Test func restoreDefaultsRemovesBothKeys() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: 50, critical: 80)
        Self.expectState(settings, warning: 50, critical: 80, invalid: false, "R25 premise")
        #expect(settings.canRestoreDefaults, "R25 premise: 50/80 can be restored")
        settings.restoreDefaults()
        Self.expectState(settings, warning: 70, critical: 90, invalid: false, "R25 after restore")
        #expect(settings.canRestoreDefaults == false)
        #expect(!suite.hasWarning)
        #expect(!suite.hasCritical)
        let reloaded = UsageThresholdSettings(defaults: suite.defaults)
        Self.expectState(reloaded, warning: 70, critical: 90, invalid: false, "R25 reload")
    }

    /// **R26, SP8.** Restore Defaults clears junk: stored W "junk" with C 90
    /// loads flagged; after the restore both keys are gone and the flag is
    /// clear.
    ///
    /// Production edit that makes this fail: skip the restore when
    /// `current` already equals 70/90; leave the flag set.
    @Test func restoreDefaultsClearsUnreadableValues() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: "junk", critical: 90)
        #expect(settings.storedValuesWereInvalid, "R26 premise: the junk loads flagged")
        settings.restoreDefaults()
        #expect(!suite.hasWarning)
        #expect(!suite.hasCritical)
        #expect(settings.storedValuesWereInvalid == false)
    }

    /// **R27.** Restore is offered only when there is something to restore:
    /// a clean store at 70/90 cannot restore (the paired negative); after
    /// `setWarning(60)` it can; a store that loaded invalid values (W "50",
    /// C 90, reading 70/90) can, though its pair equals the defaults.
    ///
    /// Production edit that makes this fail: base it on `current !=
    /// .defaults` alone (the invalid case reads false); always true; always
    /// false (the stub).
    @Test func restoreIsOfferedWhenTheStateDiffersFromTheDefaults() throws {
        let clean = try DefaultsDomain()
        defer { clean.tearDown() }
        let settings = Self.store(over: clean, warning: nil, critical: nil)
        #expect(settings.canRestoreDefaults == false, "a clean store offered restore")
        #expect(settings.setWarning(60), "premise: the change is accepted")
        #expect(settings.canRestoreDefaults, "a changed store did not offer restore")

        let invalid = try DefaultsDomain()
        defer { invalid.tearDown() }
        let flagged = Self.store(over: invalid, warning: "50", critical: 90)
        Self.expectState(flagged, warning: 70, critical: 90, invalid: true, "R27 premise: the string loads flagged at the defaults")
        #expect(flagged.canRestoreDefaults, "a flagged store at the defaults did not offer restore")
    }

    /// **R28.** The memory-only store (`defaults: nil`) starts at 70/90,
    /// does not persist, and still changes: `setWarning(60)` gives 60/90,
    /// `setCritical(95)` gives 60/95, and `restoreDefaults()` gives 70/90
    /// with nothing to restore.
    ///
    /// Production edit that makes this fail: refuse changes when there is
    /// no defaults store; report `persistsChanges` true without one.
    @Test func theMemoryOnlyStoreChangesWithoutPersisting() {
        let settings = UsageThresholdSettings(defaults: nil)
        Self.expectState(settings, warning: 70, critical: 90, invalid: false, "R28 start")
        #expect(settings.persistsChanges == false)
        #expect(settings.setWarning(60))
        Self.expectState(settings, warning: 60, critical: 90, invalid: false, "R28 warning")
        #expect(settings.setCritical(95))
        Self.expectState(settings, warning: 60, critical: 95, invalid: false, "R28 critical")
        settings.restoreDefaults()
        Self.expectState(settings, warning: 70, critical: 90, invalid: false, "R28 restore")
        #expect(settings.canRestoreDefaults == false)
    }

    /// **R29 (D10, fixture F2; characterization).** An external write after
    /// the store is built is not observed: the store keeps 70/90 after the
    /// suite gains W 50. The next in-app change writes the in-app pair over
    /// it: `setCritical(95)` gives 70/95 and the suite holds W 70 and C 95.
    ///
    /// Production edit that makes this fail: re-read the suite on each
    /// access (reads 50/90); write only the changed key (the suite keeps
    /// the external W 50).
    @Test func anExternalWriteWhileRunningIsOverwrittenByTheNextChange() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        let settings = Self.store(over: suite, warning: nil, critical: nil)
        suite.defaults.set(50, forKey: usageWarningKeyLiteral)
        #expect(suite.warning as? Int == 50, "premise: the external write is in the suite")
        Self.expectState(settings, warning: 70, critical: 90, invalid: false, "R29 after the external write")
        #expect(settings.setCritical(95))
        Self.expectState(settings, warning: 70, critical: 95, invalid: false, "R29 after the change")
        #expect(suite.warning as? Int == 70)
        #expect(suite.critical as? Int == 95)
    }

    /// **R30, SP6 (the two-domain half).** A change in one domain does not
    /// reach another: `setWarning(60)` on a store over suite A writes A's
    /// W 60 (the paired positive) and leaves suite B with neither key, and
    /// a store over B reads 70/90.
    ///
    /// Production edit that makes this fail: write through
    /// `UserDefaults.standard` or a shared static domain instead of the
    /// injected one.
    @Test func aChangeStaysInItsOwnDomain() throws {
        let suiteA = try DefaultsDomain()
        defer { suiteA.tearDown() }
        let suiteB = try DefaultsDomain()
        defer { suiteB.tearDown() }
        let storeA = Self.store(over: suiteA, warning: nil, critical: nil)
        #expect(storeA.setWarning(60))
        #expect(suiteA.warning as? Int == 60, "the change did not reach its own domain")
        #expect(!suiteB.hasWarning)
        #expect(!suiteB.hasCritical)
        let storeB = UsageThresholdSettings(defaults: suiteB.defaults)
        Self.expectState(storeB, warning: 70, critical: 90, invalid: false, "R30 other domain")
    }

    // MARK: - Persisted format

    /// **R31 (declared characterization).** The two key literals are the
    /// persisted format. Green against the stub, which carries the final
    /// literals; `readsThePersistedKeyLiterals` is the behaviour half.
    ///
    /// Production edit that makes this fail: rename either key (every
    /// user's stored values are orphaned and fall back to 70/90).
    @Test func theKeyLiteralsAreThePersistedFormat() {
        #expect(UsageThresholdSettings.warningKey == "usage.warningThresholdPercent")
        #expect(UsageThresholdSettings.criticalKey == "usage.criticalThresholdPercent")
    }

    /// **R31 (behaviour half).** Values written under the literal key
    /// strings (not the constants) are the ones the store reads: W 40 and
    /// C 85 read as 40/85.
    ///
    /// Production edit that makes this fail: read under any other key
    /// string while the constants keep the literals.
    @Test func readsThePersistedKeyLiterals() throws {
        let suite = try DefaultsDomain()
        defer { suite.tearDown() }
        suite.defaults.set(40, forKey: "usage.warningThresholdPercent")
        suite.defaults.set(85, forKey: "usage.criticalThresholdPercent")
        let settings = UsageThresholdSettings(defaults: suite.defaults)
        Self.expectState(settings, warning: 40, critical: 85, invalid: false, "R31")
    }
}
