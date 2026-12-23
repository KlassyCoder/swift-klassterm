import Foundation
import GRDB
import Testing
@testable import KlassTerm

/// Review recovery cases share the actual migrated SQLite owner. Only the
/// exact transition under test is failed; other writes keep their real SQL.
@MainActor
struct PromptScheduleRecoveryFixture {
    let world: PromptScheduleStoreFixture
    let target: PeerDeliveryTarget
    let saved: PromptScheduleRecord
    let message: PeerMessageRecord
    let token: SpawnToken

    static var now: Date { PromptScheduleStoreFixture.now }

    static func make(olderPeer: Bool = false) throws -> Self {
        let world = try PromptScheduleStoreFixture.make()
        if olderPeer { _ = try world.peer(to: world.claude.id, body: "older ordinary neighbor") }
        world.center.load(now: now)
        let saved = try world.save()
        let message = try world.admit(saved)
        let endpoint = try #require(world.directory.peerEndpoint(for: saved.paneID))
        let target = PeerMessagingFixtures.target(for: endpoint, folder: PerWindowWorkspaceFixture.makeTempDirectory())
        let fixture = Self(world: world, target: target, saved: saved, message: message, token: .mint())
        try #require(!world.center.autoDeliverWhenIdle(paneID: saved.paneID))
        try #require(try world.persisted(saved.paneID)?.rateTokens == 5)
        try #require(try world.persisted(saved.paneID)?.lastAdmittedOrdinal == 0)
        try #require(world.center.record(message.id) == message && message.state == .queued)
        return fixture
    }

    func disk() throws -> PeerMessageRecord {
        try #require(try world.store.loadAll().first { $0.id == message.id })
    }

    func fail(_ from: PeerMessageState, _ to: PeerMessageState) throws {
        try world.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_exact_schedule_transition BEFORE UPDATE ON peerMessage
                WHEN OLD.id = '\(message.id.rawValue.uuidString.lowercased())'
                  AND OLD.state = '\(from.rawValue)' AND NEW.state = '\(to.rawValue)'
                BEGIN SELECT RAISE(ABORT, 'injected scheduled transition'); END;
                """)
        }
    }

    func removeFailure() throws {
        try world.database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_exact_schedule_transition") }
    }

    func hook(_ name: String, token owner: SpawnToken? = nil, tool: String? = nil,
              subagent: Bool = false, scheduled: Bool = false, at date: Date? = nil,
              clock: (() -> Date)? = nil, acceptedAt: Date? = nil) throws -> DeliveryAnswer {
        let instant = date ?? Self.now
        let owner = owner ?? token
        let event = HookEvent(hookEventName: name, agentID: subagent ? "recovery-child" : nil,
            cwd: target.folder, toolUseID: tool)
        try #require(world.center.isMainDelivery(event: event, token: owner, pane: target) == !subagent)
        let raw = try JSONEncoder().encode(["prompt": scheduled
            ? PromptScheduleDeliveryFixture.nudge(message.id) : "human prompt"])
        return world.center.deliveryResponse(event: event, token: owner, pane: target,
            acceptedAt: acceptedAt ?? instant, at: instant,
            promptKind: DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: raw), clock: clock ?? { instant })
    }

    func toolOffer(token owner: SpawnToken? = nil) -> (text: String?, more: Bool, receipts: [PeerMessageRecord], offered: [PeerMessageID]) {
        world.center.receiveTrackingOffers(token: owner ?? token, pane: target, toolUseID: "recovery-tool", at: Self.now)
    }

    func expectPaused(at date: Date? = nil) {
        #expect(world.center.promptScheduleStatus(paneID: saved.paneID, at: date ?? Self.now) == .unavailable(.persistenceFailed))
    }

    func expectSnapshot(_ before: PeerMessageRecord, consent: PromptScheduleRecord) throws {
        #expect(try disk() == before)
        #expect(world.center.record(message.id) == before)
        #expect(try world.persisted(saved.paneID) == consent)
        #expect(world.center.schedule(paneID: saved.paneID) == consent)
        #expect(before.terminalAt == nil, "failed transitions never manufacture an execution receipt")
    }
}
