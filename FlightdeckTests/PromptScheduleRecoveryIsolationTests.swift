import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Prompt schedule live recovery isolation")
struct PromptScheduleRecoveryIsolationTests {
    private typealias F = PromptScheduleRecoveryFixture

    /// RF7a / finding 10. Falsifier: reuse startup load during live edit,
    /// retiring another token's ordinary offer and reseeding its owed receipt.
    /// No-abort cases are paired permits for both real consent operations.
    @Test(arguments: ["save", "cancel"], [false, true])
    func pausedEditPreservesOrdinaryOfferAndOwedReceiptRF7a(_ operation: String, _ aborts: Bool) throws {
        let f = try F.make()
        let ordinaryOwner = SpawnToken.mint()
        let owed = try sendPeer(f, body: "ordinary receipt still owed to sender")
        try #require(try f.hook("UserPromptSubmit", token: ordinaryOwner).offered == [owed.id])
        _ = try f.hook("Stop", token: ordinaryOwner)
        let delivered = try disk(f, owed.id)
        try #require(delivered.state == .delivered && delivered.terminalAt == F.now)
        try #require(f.world.center.record(owed.id) == delivered)
        // The sender has never called receive, so this confirmed receipt is owed.
        let live = try sendPeer(f, body: "ordinary offer still owned by U")
        try #require(try f.hook("UserPromptSubmit", token: ordinaryOwner).offered == [live.id])
        let offered = try disk(f, live.id)
        try #require(offered.state == .offered && offered.offeredVia == .hook && offered.terminalAt == nil)
        try #require(f.world.center.record(live.id) == offered)

        try scheduledAttempt(f, aborts: aborts)
        #expect(try disk(f, live.id) == offered)
        #expect(f.world.center.record(live.id) == offered)
        #expect(try disk(f, owed.id) == delivered)
        #expect(f.world.center.record(owed.id) == delivered)
        try edit(f, operation: operation)

        #expect(try disk(f, live.id) == offered, "live edit must preserve the unrelated persisted offer")
        #expect(f.world.center.record(live.id) == offered, "live edit must preserve its memory mirror")
        #expect(try disk(f, owed.id) == delivered)
        #expect(f.world.center.record(owed.id) == delivered)
        let senderEndpoint = try #require(f.world.directory.peerEndpoint(for: f.world.codex.id))
        let sender = PeerMessagingFixtures.target(for: senderEndpoint)
        let receipts = f.world.center.receive(token: .mint(), pane: sender, toolUseID: nil, at: F.now).receipts
        #expect(receipts.first { $0.id == owed.id } == delivered,
            "recovery must not mark an unread ordinary delivery receipt as already reported")
        #expect(!f.world.center.receive(token: .mint(), pane: sender, toolUseID: nil, at: F.now)
            .receipts.contains { $0.id == owed.id }, "the real receive reports the owed receipt once")

        _ = try f.hook("Stop", token: .mint())
        #expect(try disk(f, live.id) == offered, "another token cannot confirm U's offer")
        #expect(f.world.center.record(live.id) == offered)
        _ = try f.hook("Stop", token: ordinaryOwner)
        var confirmed = offered
        confirmed.state = .delivered
        confirmed.terminalAt = F.now
        #expect(try disk(f, live.id) == confirmed, "U still owns and can confirm its ordinary offer after edit")
        #expect(f.world.center.record(live.id) == confirmed)
    }

    /// RF7b / finding 11. Falsifier: live edit clears the still-current
    /// scheduled scope, allowing its next automatic tool boundary to offer P.
    /// The same token remains live; only a later human submit resets scope.
    @Test(arguments: ["save", "cancel"], [false, true])
    func pausedEditPreservesScheduledTurnScopeRF7b(_ operation: String, _ aborts: Bool) throws {
        let f = try F.make()
        let peer = try sendPeer(f, body: "P must wait for a fresh human prompt")
        try #require(!f.world.center.autoDeliverWhenIdle(paneID: f.saved.paneID))
        try scheduledAttempt(f, aborts: aborts)
        try #require(try disk(f, peer.id) == peer)
        try #require(f.world.center.record(peer.id) == peer)
        try edit(f, operation: operation)
        #expect(!f.world.center.autoDeliverWhenIdle(paneID: f.saved.paneID))
        #expect(try disk(f, peer.id) == peer)
        #expect(f.world.center.record(peer.id) == peer)

        // No Stop, SessionStart, human submit or token retirement intervenes.
        let automatic = try f.hook("PostToolUse", tool: "live-scheduled-turn")
        #expect(automatic.offered.isEmpty && automatic.body == nil,
            "the same scheduled turn must not automatically release ordinary content after recovery")
        #expect(try disk(f, peer.id) == peer)
        #expect(f.world.center.record(peer.id) == peer)

        let human = try f.hook("UserPromptSubmit")
        #expect(human.offered == [peer.id], "paired permit: a fresh human prompt resets this token's scheduled scope")
        #expect(try PromptScheduleDeliveryFixture.context(human).contains(peer.body))
        let permitted = try disk(f, peer.id)
        #expect(permitted.state == .offered && permitted.offeredVia == .hook && permitted.terminalAt == nil)
        #expect(f.world.center.record(peer.id) == permitted)
    }

    private func sendPeer(_ f: F, body: String) throws -> PeerMessageRecord {
        let sender = try #require(f.world.directory.peerEndpoint(for: f.world.codex.id))
        let sent = f.world.center.send(from: sender, toPaneID: f.saved.paneID, body: body,
            inReplyTo: nil, directory: f.world.directory, at: F.now)
        try #require(sent.status == "queued" && sent.refusal == nil)
        let id = try #require(sent.messageID)
        let peer = try disk(f, id)
        try #require(peer.state == .queued && peer.origin == .peer && peer.body == body)
        try #require(f.world.center.record(id) == peer)
        return peer
    }

    private func disk(_ f: F, _ id: PeerMessageID) throws -> PeerMessageRecord {
        try #require(try f.world.store.loadAll().first { $0.id == id })
    }

    private func scheduledAttempt(_ f: F, aborts: Bool) throws {
        let consent = try #require(try f.world.persisted(f.saved.paneID))
        if aborts { try f.fail(.queued, .offered) }
        let scheduled = try f.hook("UserPromptSubmit", scheduled: true)
        if aborts {
            try #require(scheduled.offered.isEmpty && scheduled.body == nil)
            f.expectPaused()
            try f.expectSnapshot(f.message, consent: consent)
            try f.removeFailure()
        } else {
            try #require(scheduled.offered == [f.message.id])
            let offered = try f.disk()
            try #require(offered.state == .offered)
            try #require(f.world.center.record(f.message.id) == offered)
        }
    }

    private func edit(_ f: F, operation: String) throws {
        let version = PromptScheduleStoreFixture.version(f.saved)
        if operation == "save" {
            let result = f.world.center.savePromptSchedule(paneID: f.saved.paneID, expected: version,
                draft: PromptScheduleStoreFixture.draft(body: "explicit revised consent"), at: F.now)
            let saved = try #require(try? result.get(), "the explicit real save must succeed")
            #expect(saved.id == f.saved.id && saved.revision == f.saved.revision + 1)
            #expect(saved.definition.body == "explicit revised consent")
            #expect(try f.world.persisted(f.saved.paneID) == saved)
            #expect(f.world.center.schedule(paneID: f.saved.paneID) == saved)
        } else {
            let result = f.world.center.cancelPromptSchedule(paneID: f.saved.paneID, expected: version, at: F.now)
            _ = try #require(try? result.get(), "the explicit real cancellation must succeed")
            #expect(try f.world.persisted(f.saved.paneID) == nil)
            #expect(f.world.center.schedule(paneID: f.saved.paneID) == nil)
        }
        #expect(f.world.center.promptScheduleStatus(paneID: f.saved.paneID, at: F.now) != .unavailable(.persistenceFailed))
    }
}
