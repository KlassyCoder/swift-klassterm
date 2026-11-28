import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Weekly usage evidence")
struct WeeklyUsageEvidenceTests {
    private typealias F = WeeklyUsageTestValues
    private let source = UsageSourceKey.claude(configDir: "/weekly/claude-A")
    private let codexSource = UsageSourceKey.codex(sessionsRoot: "/weekly/codex-A/sessions")
    private let token = SpawnToken(hex: String(repeating: "a", count: 64))

    private func monitor() -> UsageMonitor {
        UsageMonitor(codexReader: nil, installedKinds: { [.claude, .codex] }, pollingPermitted: false)
    }
    private func claudeBody(week: Double? = 95, fiveHour: Double? = nil, reset: Double = 10_000) -> Data {
        var parts: [String] = []
        if let week { parts.append("\"seven_day\":{\"used_percentage\":\(week),\"resets_at\":\(reset)}") }
        if let fiveHour { parts.append("\"five_hour\":{\"used_percentage\":\(fiveHour),\"resets_at\":10000}") }
        return Data(("{\"session_id\":\"synthetic-session-A\",\"rate_limits\":{" + parts.joined(separator: ",") + "}}").utf8)
    }
    private func post(_ monitor: UsageMonitor, _ body: Data, at seconds: Double, configDir: String = "/weekly/claude-A") {
        monitor.ingestClaudeStatusLine(body, receivedAt: F.date(seconds), configDir: configDir, source: token)
    }
    private func codexLine(time: String = "1970-01-01T00:01:40.000Z", used: Double = 95, minutes: Int = 10_080, slot: String = "primary", reset: Double = 1_000) -> String {
        "{\"timestamp\":\"\(time)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"\(slot)\":{\"used_percent\":\(used),\"window_minutes\":\(minutes),\"resets_at\":\(reset)}}}}"
    }
    private func weekly(_ line: String, dropFirstLine: Bool = false) -> WeeklyUsageEvidence? {
        UsageParsers.codexWeeklyEvidence(fromTails: [(data: Data(line.utf8), dropFirstLine: dropFirstLine)], source: codexSource)
    }

    /// E1. Falsifier: use the combined reading's observedAt for weekly freshness.
    @Test(arguments: ["five-hour-only", "unchanged-week-with-five-hour-change"])
    func weeklyFreshnessIsIndependent(_ variant: String) throws {
        let monitor = monitor()
        post(monitor, claudeBody(week: 95, fiveHour: 10), at: 100)
        let first = try #require(monitor.weeklyEvidence(for: source), "E1 fresh authenticated weekly evidence must publish")
        try #require(first.usedPercent == 95 && first.observedAt == F.date(100))
        post(monitor, claudeBody(week: variant == "five-hour-only" ? nil : 95, fiveHour: 20), at: 4_100)
        let kept = try #require(monitor.weeklyEvidence(for: source))
        #expect(kept.observedAt == F.date(100))
        #expect(kept.after == first.after)
        #expect(kept.provenanceID == first.provenanceID)
        let previous = F.record(previous: first)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: previous, evidence: kept, at: F.date(4_100)) == F.expected(first))
        post(monitor, claudeBody(week: 96), at: 4_200)
        let fresh = try #require(monitor.weeklyEvidence(for: source))
        #expect(fresh.usedPercent == 96 && fresh.observedAt == F.date(4_200))
        #expect(WeeklyUsagePromptPolicy.evaluate(record: previous, evidence: fresh, at: F.date(4_200)) == F.expected(fresh, remaining: 4, admit: true))
    }

    /// E1/P9. Falsifier: derive weekly after from the combined five-hour source history.
    @Test func weeklyOrderingLowerBoundIgnoresFiveHourChanges() throws {
        let monitor = monitor()
        post(monitor, claudeBody(week: 95, fiveHour: 10), at: 100)
        let first = try #require(monitor.weeklyEvidence(for: source))
        try #require(first.observedAt == F.date(100))
        post(monitor, claudeBody(week: nil, fiveHour: 20), at: 500)
        post(monitor, claudeBody(week: 0, fiveHour: 20), at: 600)
        let reset = try #require(monitor.weeklyEvidence(for: source))
        #expect(reset.usedPercent == 0)
        #expect(reset.observedAt == F.date(600))
        #expect(reset.after == F.date(100), "weekly lower bound is the prior weekly receipt, never the five-hour-only change at 500")
        #expect(reset.provenanceID == first.provenanceID)
        let proof = try #require(reset.provenanceID)
        #expect(!proof.isEmpty)
        #expect(!proof.contains(token.hex), "public provenance must not retain the spawn capability")
    }

    /// E2. Falsifier: select newest any-window record or identify week by primary/secondary position.
    @Test(arguments: ["primary", "secondary"])
    func codexWeeklySelection(_ slot: String) throws {
        let week = codexLine(slot: slot)
        let fiveHour = codexLine(time: "1970-01-01T00:03:20.000Z", used: 7, minutes: 300)
        let newerWeek = codexLine(time: "1970-01-01T00:02:30.000Z", used: 96, slot: slot)
        let tails: [(data: Data, dropFirstLine: Bool)] = [
            (Data((week + "\n" + fiveHour + "\n").utf8), false),
            (Data((newerWeek + "\n").utf8), false)
        ]
        // 00:02:30 is epoch 150; 00:03:20 is epoch 200 and is five-hour-only.
        let selected = try #require(UsageParsers.codexWeeklyEvidence(fromTails: tails, source: codexSource), "E2 weekly evidence must survive the newer five-hour record")
        #expect(selected == WeeklyUsageEvidence(source: codexSource, usedPercent: 96, resetsAt: F.date(1_000), observedAt: F.date(150), provenanceID: nil, after: nil))
        let display = UsageParsers.codexResult(fromTails: tails)
        guard case .reading(let reading) = display else { Issue.record("premise: established display parser must still return its newest reading"); return }
        #expect(reading.observedAt == F.date(200))
        #expect(reading.windows.map(\.kind) == [.fiveHour])
        #expect(reading.windows.map(\.usedPercent) == [7])
    }

    /// E2. Falsifier: overwrite monitor weekly evidence with a newer five-hour-only refresh.
    @Test func codexMonitorRetainsWeeklyTimestamp() async throws {
        let root = "/weekly/codex-A/sessions"
        var calls = 0
        let monitor = UsageMonitor(codexReader: {
            calls += 1
            let kind: UsageWindowKind = calls == 1 ? .week : .fiveHour
            let used = calls == 1 ? 95.0 : 7.0
            let observed = calls == 1 ? 100.0 : 200.0
            return [root: .reading(CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: kind, usedPercent: used, resetsAt: F.date(1_000))], observedAt: F.date(observed)))]
        }, installedKinds: { [.codex] }, pollingPermitted: false)
        monitor.start()
        defer { monitor.stop() }
        await monitor.refreshCodex()
        try #require(calls == 1)
        let first = try #require(monitor.weeklyEvidence(for: codexSource), "E2 refresh must publish the initial weekly sample")
        #expect(first.observedAt == F.date(100) && first.usedPercent == 95)
        await monitor.refreshCodex()
        try #require(calls == 2)
        #expect(monitor.weeklyEvidence(for: codexSource) == first)
    }

    /// E3. Falsifier: parse an unterminated, trailing-junk or clipped Codex record.
    @Test(arguments: ["trailing-junk", "unterminated", "truncated-tail", "truncated-json"])
    func evidenceRequiresWholeRecords(_ variant: String) throws {
        let valid = codexLine()
        let good = try #require(weekly(valid + "\n"), "E3 paired whole-line control must produce evidence")
        #expect(good.usedPercent == 95 && good.observedAt == F.date(100))
        switch variant {
        case "trailing-junk": #expect(weekly(valid + "junk\n") == nil)
        case "unterminated": #expect(weekly(valid) == nil)
        case "truncated-tail": #expect(weekly(valid + "\n", dropFirstLine: true) == nil)
        default: #expect(weekly(String(valid.dropLast(3)) + "\n") == nil)
        }
        #expect(weekly(valid + "\n" + valid) == good, "a whole earlier line survives a later partial write")
    }

    /// E3. Falsifier: let malformed Claude JSON clear or replace accepted weekly evidence.
    @Test(arguments: ["trailing-junk", "truncated-json"])
    func malformedClaudeLeavesWeeklyEvidence(_ variant: String) throws {
        let monitor = monitor()
        let valid = claudeBody()
        post(monitor, valid, at: 100)
        let before = try #require(monitor.weeklyEvidence(for: source), "E3 paired valid Claude post must publish")
        let malformed = variant == "trailing-junk" ? valid + Data("junk".utf8) : Data(valid.dropLast())
        post(monitor, malformed, at: 200)
        #expect(monitor.weeklyEvidence(for: source) == before)
    }

    /// E4. Falsifier: choose another source's first available reading, or retain yielded authority.
    @Test func evidenceIsScopedAndYieldRevokesIt() throws {
        let monitor = monitor()
        post(monitor, claudeBody(), at: 100)
        let good = try #require(monitor.weeklyEvidence(for: source), "E4 known scope paired permit")
        #expect(good.source == source)
        #expect(monitor.weeklyEvidence(for: .claude(configDir: "/weekly/claude-B")) == nil)
        #expect(monitor.weeklyEvidence(for: codexSource) == nil)
        monitor.noteClaudeYielded(configDir: "/weekly/claude-A")
        #expect(monitor.weeklyEvidence(for: source) == nil)
        post(monitor, claudeBody(), at: 200)
        #expect(monitor.weeklyEvidence(for: source)?.usedPercent == 95)
    }

    /// E4. Falsifier: authorize weekly work from an unattributed Claude post or a five-hour-only first post.
    @Test(arguments: ["unattributed", "five-hour-only"])
    func claudeNeedsAuthenticatedWeeklyEvidence(_ variant: String) throws {
        let monitor = monitor()
        if variant == "unattributed" {
            monitor.ingestClaudeStatusLine(claudeBody(), receivedAt: F.date(100), configDir: "/weekly/claude-A", source: nil)
        } else {
            post(monitor, claudeBody(week: nil, fiveHour: 95), at: 100)
        }
        #expect(monitor.weeklyEvidence(for: source) == nil)
        post(monitor, claudeBody(), at: 200)
        let positive = try #require(monitor.weeklyEvidence(for: source), "E4 authenticated weekly post paired permit")
        #expect(positive.usedPercent == 95 && positive.source == source)
    }

    /// E4. Falsifier: let a scope/provider mismatch authorize a saved trigger.
    @Test(arguments: ["other-config", "other-provider"])
    func evidenceEligibilityMatchesSavedSource(_ variant: String) {
        let wrong: UsageSourceKey = variant == "other-config" ? .claude(configDir: "/weekly/claude-B") : codexSource
        let incoming = F.evidence(source: wrong)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: F.record(), evidence: incoming, at: F.date(100)) == F.expected(nil))
        let right = F.evidence()
        #expect(WeeklyUsagePromptPolicy.evaluate(record: F.record(), evidence: right, at: F.date(100)) == F.expected(right, remaining: 5, admit: true))
    }

    /// E4. Falsifier: infer weekly usage from five-hour-only or drifted records.
    @Test(arguments: ["five-hour", "drift", "empty"])
    func missingWeeklyWindowRefuses(_ variant: String) throws {
        let positive = try #require(weekly(codexLine() + "\n"), "E4 valid weekly record paired permit")
        #expect(positive.usedPercent == 95)
        let missing: String
        switch variant {
        case "five-hour": missing = codexLine(minutes: 300) + "\n"
        case "drift": missing = "{\"timestamp\":\"1970-01-01T00:01:40.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"unknown\":{\"used_percent\":95}}}}\n"
        default: missing = ""
        }
        #expect(weekly(missing) == nil)
    }

    /// E5. Falsifier: change inclusive age 3600 to exclusive, allow future observations, or reuse expired windows.
    @Test(arguments: ["at-age-boundary", "past-age-boundary", "future", "reset-equal-now", "past-reset", "nil-reset"])
    func evidenceAgeAndReset(_ variant: String) {
        let now: Double = 5_000
        let observed: Double
        let reset: Double?
        switch variant {
        case "at-age-boundary": observed = 1_400; reset = 6_000
        case "past-age-boundary": observed = 1_399.999; reset = 6_000
        case "future": observed = 5_000.001; reset = 6_000
        case "reset-equal-now": observed = 4_900; reset = 5_000
        case "past-reset": observed = 4_900; reset = 4_999
        default: observed = 4_900; reset = nil
        }
        let incoming = F.evidence(at: observed, reset: reset)
        let permitted = variant == "at-age-boundary" || variant == "nil-reset"
        #expect(WeeklyUsagePromptPolicy.evaluate(record: F.record(), evidence: incoming, at: F.date(now)) == (permitted ? F.expected(incoming, remaining: 5, admit: true) : F.expected(nil)))
        let fresh = F.evidence(at: 4_900, reset: 6_000)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: F.record(), evidence: fresh, at: F.date(now)) == F.expected(fresh, remaining: 5, admit: true))
    }

    /// E6. Falsifier: clamp NaN, infinity or negative input before validating evidence.
    @Test(arguments: ["nan", "infinity", "negative", "over-100"])
    func finiteRemaining(_ variant: String) {
        let used: Double
        switch variant {
        case "nan": used = .nan
        case "infinity": used = .infinity
        case "negative": used = -0.001
        default: used = 105
        }
        let sample = F.evidence(used)
        let expected = variant == "over-100" ? F.expected(sample, remaining: 0, admit: true) : F.expected(nil)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: F.record(threshold: 0), evidence: sample, at: F.date(100)) == expected)
        let positive = F.evidence(100)
        #expect(WeeklyUsagePromptPolicy.evaluate(record: F.record(threshold: 0), evidence: positive, at: F.date(100)) == F.expected(positive, remaining: 0, admit: true))
    }

    /// E6. Falsifier: drop the parser's combined observation-plus-window reset bound.
    @Test func parserResetWindowBound() throws {
        // observed 100 + week 604800 + tolerance 300 = latest accepted epoch 605200.
        let boundary = try #require(weekly(codexLine(reset: 605_200) + "\n"), "E6 inclusive combined range control")
        #expect(boundary.resetsAt == F.date(605_200))
        #expect(weekly(codexLine(reset: 605_200.001) + "\n") == nil)
    }

    /// E1/W3 declaration path. Falsifier: omit callback, invoke before publication, or suppress repeat receipts.
    @Test func callbackSeesPublishedStateAndRepeatsWithoutFreshening() throws {
        let monitor = monitor()
        var callbacks: [UsageSourceKey] = []
        var snapshots: [WeeklyUsageEvidence?] = []
        monitor.onWeeklyUsageChanged = { [weak monitor] source in
            callbacks.append(source)
            snapshots.append(monitor?.weeklyEvidence(for: source))
        }
        post(monitor, claudeBody(), at: 100)
        #expect(callbacks == [source], "weekly callback must be synchronous after publication")
        let first = try #require(snapshots.first)
        let published = try #require(first)
        try #require(published.observedAt == F.date(100))
        post(monitor, claudeBody(), at: 200)
        #expect(callbacks == [source, source])
        #expect(snapshots == [published, published], "repeat receipt permits retry without inventing new evidence age")
    }
}
