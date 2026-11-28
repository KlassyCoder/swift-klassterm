import Foundation
import Testing
@testable import Flightdeck

/// Literal fixtures shared with the evidence suite; no expected value calls policy code.
nonisolated enum WeeklyUsageTestValues {
    static let source = UsageSourceKey.claude(configDir: "/weekly/claude-A")
    static func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
    static func evidence(_ used: Double = 95, at seconds: Double = 100, reset: Double? = 1_000, provenance: String? = "public-proof-A", after: Double? = nil, source: UsageSourceKey = .claude(configDir: "/weekly/claude-A")) -> WeeklyUsageEvidence {
        WeeklyUsageEvidence(source: source, usedPercent: used, resetsAt: reset.map(date), observedAt: date(seconds), provenanceID: provenance, after: after.map(date))
    }
    static func record(threshold: Int = 5, cycle: Int64 = 0, fired: Int64? = nil, previous: WeeklyUsageEvidence? = nil, floor: Double? = nil, removeAfterDelivery: Bool = false) -> WeeklyUsagePromptRecord {
        WeeklyUsagePromptRecord(id: PromptScheduleID(), paneID: PaneID(), revision: 1,
            definition: WeeklyUsagePromptDefinition(body: "Wrap up", remainingPercent: threshold, removeAfterDelivery: removeAfterDelivery, source: source),
            cycle: cycle, firedCycle: fired, lastEvidence: previous, resetFloor: floor.map(date),
            boundMessageID: nil, rateTokens: 6, rateRefillAt: date(100))
    }
    static func expected(_ evidence: WeeklyUsageEvidence?, cycle: Int64 = 0, floor: Double? = nil, remaining: Double? = nil, admit: Bool = false) -> Result<WeeklyUsagePromptEvaluation, WeeklyUsagePromptError> {
        .success(WeeklyUsagePromptEvaluation(acceptedEvidence: evidence, cycle: cycle, resetFloor: floor.map(date), remainingPercent: remaining, shouldAdmit: admit))
    }
}

@Suite("Weekly usage prompt policy")
struct WeeklyUsagePromptPolicyTests {
    private typealias F = WeeklyUsageTestValues
    private func draft(_ threshold: String = "5", body: String = "Wrap up") -> WeeklyUsagePromptDraft {
        WeeklyUsagePromptDraft(body: body, remainingPercent: threshold, removeAfterDelivery: false)
    }

    /// P1. Falsifier: make the remaining threshold exclusive, or compare used with 5.
    @Test(arguments: [94.99, 95.0, 96.0])
    func thresholdBoundary(_ used: Double) {
        let sample = F.evidence(used)
        // These literals are 100 - used; threshold 5 includes equality.
        let remaining: Double = used == 94.99 ? 5.010000000000005 : (used == 95 ? 5 : 4)
        let shouldAdmit = used != 94.99
        #expect(WeeklyUsagePromptPolicy.evaluate(record: F.record(), evidence: sample, at: F.date(100)) == F.expected(sample, remaining: remaining, admit: shouldAdmit))
    }

    /// P2. Falsifier: allow numeric prefixes, overflow, fractions, signs or out-of-range thresholds.
    @Test(arguments: ["", "-1", "101", "5.5", "5junk", "9223372036854775808", "+5", "５"])
    func thresholdParsingRefuses(_ text: String) {
        #expect(WeeklyUsagePromptPolicy.validate(draft(text), source: F.source) == .failure(.invalidThreshold))
        #expect(WeeklyUsagePromptPolicy.validate(draft("5"), source: F.source) == .success(WeeklyUsagePromptDefinition(body: "Wrap up", remainingPercent: 5, removeAfterDelivery: false, source: F.source)))
    }

    /// P2. Falsifier: reject either inclusive endpoint or fail to preserve removal consent.
    @Test(arguments: [0, 100])
    func thresholdEndpointsPermit(_ value: Int) {
        var input = draft(String(value))
        input.removeAfterDelivery = true
        #expect(WeeklyUsagePromptPolicy.validate(input, source: F.source) == .success(WeeklyUsagePromptDefinition(body: "Wrap up", remainingPercent: value, removeAfterDelivery: true, source: F.source)))
    }

    /// P3. Falsifier: count characters instead of UTF16, skip body validation, or accept blank prompts.
    @Test func promptValidation() throws {
        let allowed = String(repeating: "😀", count: 2_000)
        try #require(allowed.utf16.count == 4_000 && allowed.count == 2_000)
        #expect(WeeklyUsagePromptPolicy.validate(draft(body: allowed), source: F.source) == .success(WeeklyUsagePromptDefinition(body: allowed, remainingPercent: 5, removeAfterDelivery: false, source: F.source)))
        #expect(WeeklyUsagePromptPolicy.validate(draft(body: allowed + "x"), source: F.source) == .failure(.invalidBody(.bodyTooLong)))
        #expect(WeeklyUsagePromptPolicy.validate(draft(body: ""), source: F.source) == .failure(.emptyPrompt))
        #expect(WeeklyUsagePromptPolicy.validate(draft(body: " \n\t"), source: F.source) == .failure(.emptyPrompt))
        #expect(WeeklyUsagePromptPolicy.validate(draft(body: "a\u{1b}"), source: F.source) == .failure(.invalidBody(.invalidCharacters)))
        #expect(WeeklyUsagePromptPolicy.validate(draft(body: "a\n\tb"), source: F.source) == .success(WeeklyUsagePromptDefinition(body: "a\n\tb", remainingPercent: 5, removeAfterDelivery: false, source: F.source)))
    }

    /// P5. Falsifier: require a later resetsAt to recognize a proven newer decrease.
    @Test(arguments: [1_000.0, 900.0])
    func manualReset(_ reset: Double) throws {
        let old = F.evidence()
        let resetSample = F.evidence(0, at: 200, reset: reset)
        let record = F.record(cycle: 7, fired: 7, previous: old)
        try #require(record.firedCycle == 7 && record.lastEvidence?.usedPercent == 95)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: resetSample, at: F.date(200)) == F.expected(resetSample, cycle: 8, floor: 200, remaining: 100))
        // Literal persisted state after reset. Admission sets firedCycle, not the pure policy.
        let low = F.evidence(95, at: 300, reset: reset)
        let resetRecord = F.record(cycle: 8, fired: 7, previous: resetSample, floor: 200)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: resetRecord, evidence: low, at: F.date(300)) == F.expected(low, cycle: 8, floor: 200, remaining: 5, admit: true))
        let firedRecord = F.record(cycle: 8, fired: 8, previous: low, floor: 200)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: firedRecord, evidence: low, at: F.date(300)) == F.expected(low, cycle: 8, floor: 200, remaining: 5))
    }

    /// P6. Falsifier: require usage to cross above the configured remaining threshold before rearming.
    @Test func resetBelowThreshold() throws {
        let old = F.evidence(99)
        let incoming = F.evidence(96, at: 200)
        let record = F.record(cycle: 3, fired: 3, previous: old)
        try #require(record.definition.remainingPercent == 5 && incoming.usedPercent == 96)
        // 100 - 96 = 4, which is still <= 5. The observed decrease advances 3 to 4.
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: incoming, at: F.date(200)) == F.expected(incoming, cycle: 4, floor: 200, remaining: 4, admit: true))
    }

    /// P7. Falsifier: rearm on clock passage alone, or reject dated rollover from new provenance.
    @Test func naturalRollover() {
        let old = F.evidence(95, reset: 1_000)
        let record = F.record(cycle: 2, fired: 2, previous: old)
        let current = F.evidence(95, at: 1_100, reset: 605_800, provenance: "public-proof-B")
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: current, at: F.date(1_100)) == F.expected(current, cycle: 3, floor: 1_100, remaining: 5, admit: true))
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: old, at: F.date(1_100)) == F.expected(old, cycle: 2))
        let fired = F.record(cycle: 3, fired: 3, previous: current, floor: 1_100)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: fired, evidence: current, at: F.date(1_100)) == F.expected(current, cycle: 3, floor: 1_100, remaining: 5))
    }

    /// P7. Falsifier: apply rollover exception without a newer deadline and a post-deadline observation.
    @Test(arguments: ["same-reset", "nil-reset", "before-deadline"])
    func rolloverRefusesAmbiguousFirstPost(_ variant: String) {
        let old = F.evidence(95, reset: 1_000)
        let record = F.record(cycle: 2, fired: 2, previous: old)
        let reset: Double? = variant == "nil-reset" ? nil : (variant == "same-reset" ? 1_000 : 605_800)
        let seconds = variant == "before-deadline" ? 999.0 : 1_100.0
        let incoming = F.evidence(0, at: seconds, reset: reset, provenance: "public-proof-B")
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: incoming, at: F.date(1_100)) == F.expected(old, cycle: 2))
        let permitted = F.evidence(95, at: 1_100, reset: 605_800, provenance: "public-proof-B")
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: permitted, at: F.date(1_100)) == F.expected(permitted, cycle: 3, floor: 1_100, remaining: 5, admit: true))
    }

    /// P8 pure persisted-value half. Falsifier: let older or equal-date replay overwrite accepted evidence/floor.
    @Test(arguments: [0.0, 95.0])
    func staleReplayKeepsPersistedBaseline(_ replayedUsed: Double) throws {
        let current = F.evidence(0, at: 300)
        let record = F.record(cycle: 9, fired: 8, previous: current, floor: 300)
        try #require(record.lastEvidence?.observedAt == F.date(300) && record.resetFloor == F.date(300))
        let replay = F.evidence(replayedUsed, at: 200)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: replay, at: F.date(350)) == F.expected(current, cycle: 9, floor: 300, remaining: 100))
        let newLow = F.evidence(95, at: 400)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: newLow, at: F.date(400)) == F.expected(newLow, cycle: 9, floor: 300, remaining: 5, admit: true))
    }

    /// P8. Falsifier: accept a conflicting equal-time sample or renew stored freshness from receipt time.
    @Test func equalReplayCannotFreshenOrOverwrite() {
        let current = F.evidence(95, at: 100, reset: 10_000)
        let record = F.record(cycle: 9, fired: 9, previous: current, floor: 100)
        let conflicting = F.evidence(0, at: 100, reset: 10_000)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: conflicting, at: F.date(200)) == F.expected(current, cycle: 9, floor: 100, remaining: 5))
        #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: current, at: F.date(3_701)) == F.expected(current, cycle: 9, floor: 100))
        let unfired = F.record(previous: current)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: unfired, evidence: current, at: F.date(200)) == F.expected(current, remaining: 5, admit: true))
    }

    /// P9. Falsifier: trust a changed provenance's receipt without a proved lower bound.
    @Test(arguments: ["no-after", "below-margin", "at-margin"])
    func crossSourceOrder(_ variant: String) throws {
        let old = F.evidence(95, at: 100)
        let after: Double? = variant == "no-after" ? nil : (variant == "below-margin" ? 109.999 : 110)
        let incoming = F.evidence(0, at: 200, provenance: "public-proof-B", after: after)
        let record = F.record(cycle: 6, fired: 6, previous: old)
        try #require(incoming.provenanceID != old.provenanceID && incoming.observedAt > old.observedAt)
        if variant == "at-margin" {
            #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: incoming, at: F.date(200)) == F.expected(incoming, cycle: 7, floor: 200, remaining: 100))
        } else {
            #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: incoming, at: F.date(200)) == F.expected(old, cycle: 6, remaining: 5))
            let proven = F.evidence(0, at: 300, provenance: "public-proof-B", after: 200)
            #expect(WeeklyUsagePromptPolicy.evaluate(record: record, evidence: proven, at: F.date(300)) == F.expected(proven, cycle: 7, floor: 300, remaining: 100))
        }
    }
}
