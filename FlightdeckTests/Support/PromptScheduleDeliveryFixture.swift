import Foundation
import Testing
@testable import Flightdeck

/// Seed persisted source metadata without depending on B1 admission stubs.
/// All offers, classifiers, framing and confirmations use production code.
@MainActor
struct PromptScheduleDeliveryFixture {
    static let now = PeerMessagingFixtures.t0
    let store: SeededPromptDeliveryStore
    let center: MessageCenter
    let directory: FakePeerDirectory
    let sender: PeerEndpoint
    let target: PeerDeliveryTarget
    let schedule: PromptScheduleRecord

    static func make(cli: CLIKind = .claude, readOnly: Bool = false) throws -> Self {
        let paneID = PaneID()
        let workstream = WorkstreamID()
        let sender = PeerMessagingFixtures.endpoint(name: "User scheduled prompt", workstream: workstream)
        let recipient = PeerMessagingFixtures.endpoint(paneID, name: "recipient", workstream: workstream, cli: cli)
        let target = PeerMessagingFixtures.target(for: recipient, folder: PerWindowWorkspaceFixture.makeTempDirectory())
        let directory = FakePeerDirectory()
        directory.add(sender)
        directory.add(recipient)
        let schedule = PromptScheduleRecord(id: PromptScheduleID(), paneID: paneID, revision: 7,
            definition: PromptScheduleDefinition(body: "review progress", startAt: now, endAt: nil, intervalSeconds: 60),
            lastAdmittedOrdinal: 3, rateTokens: 5, rateRefillAt: now)
        let store = SeededPromptDeliveryStore(schedules: [schedule])
        let center = MessageCenter(store: store, isReadOnly: readOnly)
        center.load(now: now)
        try #require(!center.autoDeliverWhenIdle(paneID: paneID), "fixture premise: ordinary peer auto-deliver is OFF")
        return Self(store: store, center: center, directory: directory, sender: sender, target: target, schedule: schedule)
    }

    func scheduled(body: String = "review progress", origin: PeerMessageOrigin = .scheduledPrompt,
                   complete: Bool = true, expiresAt: Date? = nil) -> PeerMessageRecord {
        PeerMessageRecord(seq: nil, id: PeerMessageID(), senderPaneID: nil, senderName: "User scheduled prompt",
            senderWorkstreamName: "alpha", recipientPaneID: target.paneID, recipientName: target.displayName,
            body: body, hop: 1, inReplyTo: nil, state: .queued, refusal: nil, createdAt: Self.now,
            offeredAt: nil, offeredVia: nil, toolUseID: nil, terminalAt: nil, origin: origin,
            scheduleID: complete ? schedule.id : nil, scheduleRevision: complete ? 7 : nil,
            occurrenceIndex: complete ? 3 : nil, expiresAt: expiresAt ?? Self.now.addingTimeInterval(600))
    }

    func peer(body: String = "ordinary peer") -> PeerMessageRecord {
        PeerMessagingFixtures.record(from: sender.paneID, senderName: sender.displayName, to: target.paneID, body: body)
    }

    func seed(_ records: [PeerMessageRecord]) throws {
        for record in records { _ = try store.insert(record) }
        center.load(now: Self.now)
        let persisted = try store.loadAll()
        try #require(Set(persisted.map(\.id)) == Set(records.map(\.id)), "fixture premise: seeded queue has exactly the intended identities")
        try #require(persisted.allSatisfy { $0.state == .queued }, "fixture premise: every input is queued before the production offer")
    }

    /// This input grammar is a literal, independent of the production formatter.
    static func nudge(_ id: PeerMessageID) -> String {
        "Flightdeck has a user-scheduled prompt waiting (message \(id.rawValue.uuidString.lowercased())). Read the attached scheduled request."
    }

    func hook(_ name: String, token: SpawnToken, prompt: String? = nil, at date: Date? = nil) throws -> DeliveryAnswer {
        let when = date ?? Self.now
        let raw = try JSONEncoder().encode(["prompt": prompt ?? "human prompt"])
        let kind = DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: raw)
        let event = HookEvent(hookEventName: name, cwd: target.folder)
        try #require(center.isMainDelivery(event: event, token: token, pane: target), "fixture premise: real folder passes the production main-session gate")
        return center.deliveryResponse(event: event, token: token, pane: target,
            acceptedAt: when, at: when, promptKind: kind, clock: { when })
    }

    static func context(_ answer: DeliveryAnswer) throws -> String {
        struct Output: Decodable {
            struct Specific: Decodable { let additionalContext: String }
            let hookSpecificOutput: Specific
        }
        let body = try #require(answer.body, "a permitted offer must carry hook JSON")
        return try JSONDecoder().decode(Output.self, from: body).hookSpecificOutput.additionalContext
    }
}

/// A scripted store boundary, with production in-memory message persistence.
/// Schedule loading, committed cancel output and deadline expiry are scripted.
/// Real expiry SQL and cadence decisions are covered by B1, not this spy.
@MainActor
final class SeededPromptDeliveryStore: PeerMessageStore {
    func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord] { [] }
    func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation {
        throw WeeklyUsagePromptStubNotImplemented()
    }
    let messages = InMemoryPeerMessageStore()
    var schedules: [PromptScheduleRecord]
    var nextMutation: PromptScheduleMutation?
    private(set) var commands: [PromptScheduleCommand] = []

    init(schedules: [PromptScheduleRecord]) { self.schedules = schedules }
    func loadAll() throws -> [PeerMessageRecord] { try messages.loadAll() }
    func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord { try messages.insert(record) }
    func update(_ records: [PeerMessageRecord]) throws { try messages.update(records) }
    func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int {
        try messages.deleteTerminal(olderThan: cutoff, keepingNewest: keepingNewest)
    }
    func loadAutoDeliverOverrides() throws -> [PaneID: Bool] { try messages.loadAutoDeliverOverrides() }
    func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws { try messages.setAutoDeliver(paneID: paneID, enabled) }
    func loadAutoDeliverDefault() throws -> Bool { try messages.loadAutoDeliverDefault() }
    func setAutoDeliverDefault(_ enabled: Bool) throws { try messages.setAutoDeliverDefault(enabled) }
    func loadPromptSchedules() throws -> [PromptScheduleRecord] { schedules }
    func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation {
        commands.append(command)
        if case .expire(let paneID) = command {
            var changed: [PeerMessageRecord] = []
            for var row in try messages.loadAll() where row.recipientPaneID == paneID && row.origin == .scheduledPrompt && row.state == .queued {
                guard let deadline = row.expiresAt, now >= deadline else { continue }
                row.state = .expired
                row.terminalAt = now
                changed.append(row)
            }
            try messages.update(changed)
            return PromptScheduleMutation(schedule: schedules.first, changedMessages: changed, insertedMessage: nil, removedTerminalIDs: [])
        }
        if case .cancel = command, let mutation = nextMutation {
            nextMutation = nil
            try messages.update(mutation.changedMessages)
            schedules = mutation.schedule.map { [$0] } ?? []
            return mutation
        }
        return PromptScheduleMutation(schedule: schedules.first, changedMessages: [], insertedMessage: nil, removedTerminalIDs: [])
    }
}
