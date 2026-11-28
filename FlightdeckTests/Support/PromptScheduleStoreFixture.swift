import Foundation
import GRDB
import Testing
@testable import Flightdeck

/// B1 uses the production database owner and the same store injected into MessageCenter.
@MainActor
struct PromptScheduleStoreFixture {
    nonisolated static let now = Date(timeIntervalSince1970: 1_790_000_000)
    let url: URL
    let database: FlightdeckDatabase
    let panes: GRDBWorkstreamStore
    let store: GRDBPeerMessageStore
    let center: MessageCenter
    let directory: FakePeerDirectory
    let claude: PaneRecord
    let codex: PaneRecord
    let shell: PaneRecord
    let apiChat: PaneRecord

    static func make() throws -> Self {
        let directoryURL = TestScratch.root.appendingPathComponent("prompt-schedule-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let url = directoryURL.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil, "fixture premise: writable migrated production database")
        let panes = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try panes.createWorkstream(name: "Schedule owners")
        let claude = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/schedule-claude", displayName: "Claude", cli: .claude, ordinal: 0)
        let codex = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/schedule-codex", displayName: "Codex", cli: .codex, ordinal: 1)
        let shell = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/schedule-shell", displayName: "Shell", cli: .shell, ordinal: 2)
        let apiChat = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/schedule-chat", displayName: "API", kind: .apiChat, ordinal: 3)
        let directory = FakePeerDirectory()
        for pane in [claude, codex, shell, apiChat] {
            _ = try panes.insertPane(pane)
            directory.add(PeerMessagingFixtures.endpoint(pane.id, name: pane.displayName, workstream: workstream.id, cli: pane.cli, addressable: pane.kind == .terminal && pane.cli != .shell))
        }
        try #require(try database.queue.read { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") } == 1, "fixture premise: the linked SQLite connection enforces foreign keys")
        let store = GRDBPeerMessageStore(queue: database.queue)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: Self.now)
        return Self(url: url, database: database, panes: panes, store: store, center: center, directory: directory, claude: claude, codex: codex, shell: shell, apiChat: apiChat)
    }

    static func draft(body: String = "Review progress", start: Date = Self.now, end: Date? = nil, interval: String = "60") -> PromptScheduleDraft {
        PromptScheduleDraft(body: body, startAt: start, endAt: end, intervalValue: interval, intervalUnit: .seconds)
    }

    static func version(_ record: PromptScheduleRecord) -> PromptScheduleVersion {
        PromptScheduleVersion(scheduleID: record.id, revision: record.revision)
    }

    func save(_ pane: PaneID? = nil, draft: PromptScheduleDraft? = nil, expected: PromptScheduleVersion? = nil) throws -> PromptScheduleRecord {
        let result = center.savePromptSchedule(paneID: pane ?? claude.id, expected: expected, draft: draft ?? Self.draft(), at: Self.now)
        #expect(result.map(\.revision) == .success((expected?.revision ?? 0) + 1), "schedule save reaches the owned store and returns the committed revision")
        return try #require(try? result.get(), "schedule save must succeed before this row exercises its transition")
    }

    func admit(_ record: PromptScheduleRecord, at now: Date = Self.now) throws -> PeerMessageRecord {
        let result = center.admitScheduledPrompt(paneID: record.paneID, expected: Self.version(record), directory: directory, at: now)
        #expect(result.map { $0 != nil } == .success(true), "a due eligible occurrence is admitted through MessageCenter")
        let messageID = try #require(try? result.get())
        return try #require(try store.loadAll().first { $0.id == messageID })
    }

    func persisted(_ pane: PaneID) throws -> PromptScheduleRecord? {
        try store.loadPromptSchedules().first { $0.paneID == pane }
    }

    func reopen() throws -> (GRDBPeerMessageStore, MessageCenter) {
        let reopened = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!reopened.isReadOnly)
        let store = GRDBPeerMessageStore(queue: reopened.queue)
        let center = MessageCenter(store: store, isReadOnly: false)
        center.load(now: Self.now)
        return (store, center)
    }

    func transition(_ record: PeerMessageRecord, to state: PeerMessageState, at now: Date = Self.now) throws {
        var changed = record
        changed.state = state
        if state == .offered {
            changed.offeredAt = now
            changed.offeredVia = .hook
        }
        if state.isTerminal { changed.terminalAt = now }
        try store.update([changed])
        try #require(try store.loadAll().first { $0.id == record.id }?.state == state, "fixture premise: real persisted message state transition")
    }

    func peer(to pane: PaneID, state: PeerMessageState = .queued, at now: Date = Self.now, body: String = "ordinary peer") throws -> PeerMessageRecord {
        try store.insert(PeerMessagingFixtures.record(from: codex.id, to: pane, body: body, state: state, createdAt: now, terminalAt: state.isTerminal ? now : nil))
    }
}
