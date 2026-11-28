import Foundation
import GRDB
import Testing
@testable import Flightdeck

@MainActor
@Suite("Weekly usage fractional SQLite timestamps")
struct WeeklyUsageTimestampTests {
    private typealias F = WeeklyUsagePromptFixture

    private func source(_ cli: CLIKind) -> UsageSourceKey {
        cli == .codex ? .codex(sessionsRoot: "/tmp/weekly-fractional/sessions") : .claude(configDir: "/tmp/weekly-fractional")
    }

    private func pane(_ cli: CLIKind, in f: F) -> PaneID { cli == .codex ? f.world.codex.id : f.world.claude.id }

    private func instant(_ seconds: Double) throws -> Date {
        let date = Date(timeIntervalSinceReferenceDate: seconds)
        try #require(date.timeIntervalSinceReferenceDate == seconds)
        try #require((seconds * 1_000).rounded() != seconds * 1_000,
                     "premise: fractional input is not millisecond aligned")
        return date
    }

    private func evidence(_ source: UsageSourceKey, used: Double, observed: Date, reset: Date?, after: Date? = nil) -> WeeklyUsageEvidence {
        WeeklyUsageEvidence(source: source, usedPercent: used, resetsAt: reset, observedAt: observed,
                            provenanceID: "fractional-weekly-source", after: after)
    }

    private func save(_ f: F, cli: CLIKind, at now: Date) throws -> WeeklyUsagePromptRecord {
        let result = try f.store.applyWeeklyUsagePrompt(.save(paneID: pane(cli, in: f), expected: nil,
            definition: F.definition(source: source(cli))), at: now)
        let record = try #require(result.record)
        try #require(record.cycle == 0 && record.firedCycle == nil && record.lastEvidence == nil)
        return record
    }

    private func record(_ saved: WeeklyUsagePromptRecord, in store: GRDBPeerMessageStore) throws -> WeeklyUsagePromptRecord {
        try #require(try store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
    }

    private func observe(_ saved: WeeklyUsagePromptRecord, sample: WeeklyUsageEvidence, store: GRDBPeerMessageStore,
                         at now: Date, allowed: Bool = true) throws -> WeeklyUsagePromptMutation {
        try store.applyWeeklyUsagePrompt(.observe(version: F.version(saved), evidence: sample, admissionAllowed: allowed), at: now)
    }

    private func rows(_ saved: WeeklyUsagePromptRecord, in store: GRDBPeerMessageStore) throws -> [PeerMessageRecord] {
        try store.loadAll().filter { $0.scheduleID == saved.id }
    }

    /// S11P. Falsifier: encode any new timestamp as Date/TEXT or decode reference seconds as Unix seconds.
    @Test(arguments: [CLIKind.claude, .codex], [0.1234, 0.1238])
    func exactReferenceSecondsSurviveCloseAndReopenS11P(cli: CLIKind, tail: Double) throws {
        let f = try F.make()
        let start = try instant(800_000_000 + tail)
        let saved = try save(f, cli: cli, at: start)
        try f.world.database.queue.close()
        let emptyStore = try f.reopen()
        let empty = try record(saved, in: emptyStore)
        #expect(empty.lastEvidence == nil && empty.resetFloor == nil && empty.boundMessageID == nil)
        #expect(empty.rateRefillAt.timeIntervalSinceReferenceDate == 800_000_000 + tail)
        let nullTypes = try emptyStore.queue.read {
            try String.fetchAll($0, sql: """
                SELECT typeof(evidenceResetAt) FROM paneUsagePromptTrigger WHERE id = ?
                UNION ALL SELECT typeof(evidenceObservedAt) FROM paneUsagePromptTrigger WHERE id = ?
                UNION ALL SELECT typeof(evidenceAfter) FROM paneUsagePromptTrigger WHERE id = ?
                UNION ALL SELECT typeof(resetFloor) FROM paneUsagePromptTrigger WHERE id = ?
                """, arguments: [saved.id, saved.id, saved.id, saved.id])
        }
        #expect(nullTypes == ["null", "null", "null", "null"])
        let reset = try instant(800_010_000 + tail)
        let lowerBound = try instant(799_999_980 + tail)
        let initial = evidence(source(cli), used: 99, observed: start, reset: reset, after: lowerBound)
        _ = try observe(saved, sample: initial, store: emptyStore, at: start, allowed: false)
        let newerDate = try instant(800_000_001 + tail)
        let replenished = evidence(source(cli), used: 96, observed: newerDate, reset: reset, after: lowerBound)
        let transition = try observe(saved, sample: replenished, store: emptyStore, at: newerDate, allowed: false)
        try #require(transition.record?.cycle == 1 && transition.record?.resetFloor == newerDate,
                     "premise: the public observation transaction establishes a genuine reset floor")
        try emptyStore.queue.close()
        let reopened = try f.reopen()
        let actual = try record(saved, in: reopened)
        let accepted = try #require(actual.lastEvidence)
        #expect(accepted.observedAt.timeIntervalSinceReferenceDate == 800_000_001 + tail)
        #expect(accepted.resetsAt?.timeIntervalSinceReferenceDate == 800_010_000 + tail)
        #expect(accepted.after?.timeIntervalSinceReferenceDate == 799_999_980 + tail)
        #expect(actual.resetFloor?.timeIntervalSinceReferenceDate == 800_000_001 + tail)
        #expect(actual.rateRefillAt.timeIntervalSinceReferenceDate == 800_000_000 + tail)
        let types = try reopened.queue.read {
            try String.fetchAll($0, sql: """
                SELECT typeof(evidenceResetAt) FROM paneUsagePromptTrigger WHERE id = ?
                UNION ALL SELECT typeof(evidenceObservedAt) FROM paneUsagePromptTrigger WHERE id = ?
                UNION ALL SELECT typeof(evidenceAfter) FROM paneUsagePromptTrigger WHERE id = ?
                UNION ALL SELECT typeof(resetFloor) FROM paneUsagePromptTrigger WHERE id = ?
                UNION ALL SELECT typeof(rateRefillAt) FROM paneUsagePromptTrigger WHERE id = ?
                """, arguments: [saved.id, saved.id, saved.id, saved.id, saved.id])
        }
        #expect(types == ["real", "real", "real", "real", "real"])
    }

    /// S2P. Falsifier: round observed/reset dates and turn an identical raw callback into a synthetic cycle.
    /// The upward tail is a characterization control; the downward tail reaches the duplicate UUID assertion.
    @Test(arguments: [CLIKind.claude, .codex], [0.1234, 0.1238])
    func identicalRawSampleKeepsOneOccurrenceAcrossTransactionsS2P(cli: CLIKind, tail: Double) throws {
        let f = try F.make()
        let start = try instant(800_000_000 + tail)
        let reset = try instant(800_010_000 + tail)
        let raw = evidence(source(cli), used: 95, observed: start, reset: reset)
        try #require(raw.observedAt.timeIntervalSinceReferenceDate == 800_000_000 + tail)
        try #require(raw.resetsAt?.timeIntervalSinceReferenceDate == 800_010_000 + tail)
        let saved = try save(f, cli: cli, at: start)
        let admitted = try observe(saved, sample: raw, store: f.store, at: start)
        let first = try #require(admitted.insertedMessage)
        let baseline = try record(saved, in: f.store)
        try #require(baseline.cycle == 0 && baseline.firedCycle == 0 && baseline.boundMessageID == first.id)
        try #require(first.occurrenceIndex == 0 && baseline.resetFloor == nil)
        try #require(try rows(saved, in: f.store).map(\.id) == [first.id])
        // Baseline value failures must not stop execution before the duplication property is reached.
        #expect(baseline.lastEvidence?.observedAt.timeIntervalSinceReferenceDate == 800_000_000 + tail)
        #expect(baseline.lastEvidence?.resetsAt?.timeIntervalSinceReferenceDate == 800_010_000 + tail)
        let repeated = try observe(saved, sample: raw, store: f.store, at: start.addingTimeInterval(1))
        #expect(repeated.record?.cycle == 0 && repeated.record?.firedCycle == 0)
        #expect(repeated.insertedMessage == nil && repeated.changedMessages.isEmpty)
        #expect(repeated.record?.boundMessageID == first.id && repeated.record?.resetFloor == nil)
        #expect(repeated.record?.lastEvidence == raw)
        try f.world.database.queue.close()
        let reopened = try f.reopen()
        let replay = try observe(saved, sample: raw, store: reopened, at: start.addingTimeInterval(2))
        #expect(replay.record?.cycle == 0 && replay.record?.firedCycle == 0)
        #expect(replay.insertedMessage == nil && replay.changedMessages.isEmpty)
        #expect(replay.record?.boundMessageID == first.id && replay.record?.resetFloor == nil)
        #expect(replay.record?.lastEvidence?.observedAt.timeIntervalSinceReferenceDate == 800_000_000 + tail,
                "repeated receipts must preserve the original observation age")
        let persisted = try rows(saved, in: reopened)
        #expect(persisted.map(\.id) == [first.id])
        #expect(persisted.map(\.occurrenceIndex) == [0] && persisted.map(\.state) == [.queued])
    }

    /// S4P. Falsifier: quantize dates, tolerate distinct sub-millisecond evidence, or suppress genuine replenishment.
    @Test(arguments: [CLIKind.claude, .codex], [0.1234, 0.1238])
    func distinctSubMillisecondReplenishmentCreatesOneNewOccurrenceS4P(cli: CLIKind, tail: Double) throws {
        let f = try F.make()
        let start = try instant(800_000_000 + tail)
        let next = try instant(800_000_000 + tail + 0.0001)
        try #require(next > start && next.timeIntervalSince(start) < 0.001)
        let reset = try instant(800_010_000 + tail)
        let saved = try save(f, cli: cli, at: start)
        let initial = evidence(source(cli), used: 99, observed: start, reset: reset)
        let admitted = try observe(saved, sample: initial, store: f.store, at: start)
        let first = try #require(admitted.insertedMessage)
        try #require(first.occurrenceIndex == 0)
        let replenished = evidence(source(cli), used: 96, observed: next, reset: reset)
        try #require(replenished.resetsAt == initial.resetsAt && replenished.usedPercent < initial.usedPercent)
        let crossing = try observe(saved, sample: replenished, store: f.store, at: next)
        #expect(crossing.record?.cycle == 1 && crossing.record?.firedCycle == 1)
        #expect(crossing.changedMessages.map(\.id) == [first.id])
        #expect(crossing.changedMessages.map(\.state) == [.dismissed])
        let second = try #require(crossing.insertedMessage, "a proven lower still-low observation must create cycle 1")
        #expect(second.id != first.id && second.occurrenceIndex == 1)
        #expect(crossing.record?.boundMessageID == second.id && crossing.record?.resetFloor == next)
        for store in [f.store] {
            let repeatResult = try observe(saved, sample: replenished, store: store, at: next.addingTimeInterval(1))
            #expect(repeatResult.record?.cycle == 1 && repeatResult.insertedMessage == nil && repeatResult.changedMessages.isEmpty)
        }
        try f.world.database.queue.close()
        let reopened = try f.reopen()
        let replay = try observe(saved, sample: replenished, store: reopened, at: next.addingTimeInterval(2))
        #expect(replay.record?.cycle == 1 && replay.record?.firedCycle == 1)
        #expect(replay.insertedMessage == nil && replay.changedMessages.isEmpty)
        #expect(try rows(saved, in: reopened).map(\.id) == [first.id, second.id])
        #expect(try rows(saved, in: reopened).map(\.occurrenceIndex) == [0, 1])
    }

    private func centerAdmission(cli: CLIKind, peerEarlier: Bool = false) throws -> (F, WeeklyUsagePromptRecord, PeerMessageRecord, Date) {
        let f = try F.make()
        let start = try instant(800_000_000.1234)
        let reset = try instant(peerEarlier ? 800_700_000.1238 : 800_010_000.1238)
        let owner = pane(cli, in: f)
        let key = source(cli)
        f.world.center.usagePromptSourceIsCurrent = { id, current in id == owner && current == key }
        let saved = try f.world.center.saveWeeklyUsagePrompt(paneID: owner, expected: nil,
            draft: WeeklyUsagePipelineFixture.draft(), source: key, at: start).get()
        let id = try #require(try f.world.center.evaluateWeeklyUsagePrompt(paneID: owner,
            evidence: evidence(key, used: 95, observed: start, reset: reset), directory: f.world.directory,
            admissionAllowed: true, at: start).get())
        let message = try #require(try rows(saved, in: f.store).first { $0.id == id })
        try #require(message.occurrenceIndex == 0 && message.state == .queued)
        return (f, saved, message, reset)
    }

    /// S5P mirror. Falsifier: return/mirror the inserted candidate before SQLite's legacy peer date encoding.
    @Test(arguments: [CLIKind.claude, .codex])
    func fractionalAdmissionMirrorsCanonicalWholePeerRowS5P(cli: CLIKind) throws {
        let (f, saved, message, reset) = try centerAdmission(cli: cli)
        try #require(message.createdAt != Date(timeIntervalSinceReferenceDate: 800_000_000.1234),
                     "premise: legacy peer dates actually pass through the millisecond codec")
        try #require(message.expiresAt.map { $0 > reset } == true)
        #expect(f.world.center.record(message.id) == message, "all canonical peer fields, including seq and dates, must match SQLite")
        let separate = try F.make()
        let start = try instant(800_000_000.1234)
        let trigger = try save(separate, cli: cli, at: start)
        let result = try observe(trigger, sample: evidence(source(cli), used: 95, observed: start, reset: reset),
                                 store: separate.store, at: start)
        let returned = try #require(result.insertedMessage)
        let canonical = try #require(try rows(trigger, in: separate.store).first { $0.id == returned.id })
        #expect(returned == canonical, "the real GRDB transaction must return the whole canonical inserted row")
        #expect(message.scheduleID == saved.id)
    }

    /// S5P exposure. Falsifier: omit the precise reset boundary or the earlier canonical peer expiry check.
    /// peerEarlier is a green characterization control; both permit cases are beyond the evidence admission age.
    @Test(arguments: [CLIKind.claude, .codex], [false, true])
    func exactResetAndCanonicalPeerExpiryBoundWakeAndOfferS5P(cli: CLIKind, peerEarlier: Bool) throws {
        for permit in [true, false] {
            let (f, saved, message, reset) = try centerAdmission(cli: cli, peerEarlier: peerEarlier)
            let peerExpiry = try #require(message.expiresAt)
            if peerEarlier { try #require(peerExpiry < reset) }
            else { try #require(peerExpiry > reset, "premise: peer expiry rounded above the precise weekly reset") }
            let boundary = peerEarlier ? peerExpiry : reset
            let at = permit ? boundary.addingTimeInterval(-0.0001) : boundary
            try #require(at.timeIntervalSince(Date(timeIntervalSinceReferenceDate: 800_000_000.1234)) > 3_600)
            let reason = PeerWakeReason.scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: saved.revision)
            #expect(f.world.center.wakeIsAuthorized(reason, paneID: saved.paneID, at: at) == permit)
            #expect(f.world.center.automaticWakeReason(paneID: saved.paneID, at: at) == (permit ? reason : nil))
            let endpoint = try #require(f.world.directory.peerEndpoint(for: saved.paneID))
            let answer = f.world.center.receiveTrackingOffers(token: .mint(), pane: PeerMessagingFixtures.target(for: endpoint),
                                                              toolUseID: "fractional-expiry", at: at)
            #expect(answer.offered == (permit ? [message.id] : []))
            #expect(answer.text?.contains(saved.definition.body) == (permit ? true : nil))
        }
    }
}
