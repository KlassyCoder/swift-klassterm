import Foundation
import GRDB
import Testing
@testable import Flightdeck

/// Checked real SQLite owners; no scripted weekly transitions or policy copies.
@MainActor
struct WeeklyUsagePromptFixture {
    nonisolated static let now = Date(timeIntervalSince1970: 1_790_000_000)
    nonisolated static let source = UsageSourceKey.claude(configDir: "/tmp/weekly-public-config")
    let world: PromptScheduleStoreFixture
    var store: GRDBPeerMessageStore { world.store }
    var pane: PaneID { world.claude.id }

    static func make() throws -> Self { Self(world: try .make()) }

    static func definition(remove: Bool = false, body: String = "Wrap up the current work", threshold: Int = 5, source: UsageSourceKey = Self.source) -> WeeklyUsagePromptDefinition {
        WeeklyUsagePromptDefinition(body: body, remainingPercent: threshold, removeAfterDelivery: remove, source: source)
    }

    static func version(_ record: WeeklyUsagePromptRecord) -> PromptScheduleVersion {
        PromptScheduleVersion(scheduleID: record.id, revision: record.revision)
    }

    nonisolated static func evidence(used: Double = 95, offset: Double = 0, reset: Date? = Self.now.addingTimeInterval(1000), provenance: String = "public-digest-A", after: Date? = nil) -> WeeklyUsageEvidence {
        WeeklyUsageEvidence(source: source, usedPercent: used, resetsAt: reset,
            observedAt: now.addingTimeInterval(offset), provenanceID: provenance, after: after)
    }

    /// The assertion exposes the dedicated sentinel instead of hiding it in try?.
    static func apply(_ command: WeeklyUsagePromptCommand, store: any PeerMessageStore, at now: Date = Self.now) throws -> WeeklyUsagePromptMutation {
        do { return try store.applyWeeklyUsagePrompt(command, at: now) }
        catch {
            #expect(String(describing: error) == "weekly transaction succeeds", "production transaction must reach its specified value assertion")
            throw error
        }
    }

    func save(remove: Bool = false, pane: PaneID? = nil) throws -> WeeklyUsagePromptRecord {
        let target = pane ?? self.pane
        let source: UsageSourceKey = target == world.codex.id ? .codex(sessionsRoot: "/tmp/weekly-public-codex/sessions") : Self.source
        let result = try Self.apply(.save(paneID: target, expected: nil, definition: Self.definition(remove: remove, source: source)), store: store)
        let record = try #require(result.record)
        try #require(record.revision == 1 && record.cycle == 0 && record.firedCycle == nil)
        try #require(try store.loadWeeklyUsagePromptTriggers().contains(record))
        return record
    }

    func observe(_ record: WeeklyUsagePromptRecord, _ evidence: WeeklyUsageEvidence = Self.evidence(), allowed: Bool = true, at now: Date = Self.now, store override: (any PeerMessageStore)? = nil) throws -> WeeklyUsagePromptMutation {
        try Self.apply(.observe(version: Self.version(record), evidence: evidence, admissionAllowed: allowed), store: override ?? store, at: now)
    }

    func admitted(_ record: WeeklyUsagePromptRecord, _ evidence: WeeklyUsageEvidence = Self.evidence(), at now: Date = Self.now) throws -> PeerMessageRecord {
        let result = try observe(record, evidence, at: now)
        let message = try #require(result.insertedMessage)
        try #require(message.state == .queued && message.origin == .scheduledPrompt)
        try #require(message.scheduleID == record.id && message.scheduleRevision == record.revision)
        try #require(try store.loadAll().contains(message))
        return message
    }

    func record(in store: (any PeerMessageStore)? = nil, pane: PaneID? = nil) throws -> WeeklyUsagePromptRecord {
        try #require(try (store ?? self.store).loadWeeklyUsagePromptTriggers().first { $0.paneID == (pane ?? self.pane) })
    }

    func messages(_ record: WeeklyUsagePromptRecord, in store: (any PeerMessageStore)? = nil) throws -> [PeerMessageRecord] {
        try (store ?? self.store).loadAll().filter { $0.scheduleID == record.id }
    }

    func reopen() throws -> GRDBPeerMessageStore {
        let database = try FlightdeckDatabase.open(fileURL: world.url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        return GRDBPeerMessageStore(queue: database.queue)
    }

    func state(_ message: PeerMessageRecord, _ state: PeerMessageState, at now: Date = Self.now) throws {
        try world.transition(message, to: state, at: now)
    }
}
