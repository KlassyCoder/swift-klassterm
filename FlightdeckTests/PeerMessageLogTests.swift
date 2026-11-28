import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice C: what the message log popover, the rail
/// badge and its tooltip render, computed by the workspace (the views take
/// these values, SP-16; their rendering is manual-pass row MP-10). Row M17
/// (live names, snapshots for a deleted pane), the log's window (24 h,
/// newest first, the workstream's panes on either side), the refusal texts
/// plan section 3.5 names, dismiss through the workspace, and the rail's
/// `waitingMessages` / `waitingBlockedReasons` (Amendment 1, section 3.3).
@MainActor
@Suite("Peer message log and rail badge (Slice C)")
struct PeerMessageLogTests {
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture

    private func log(_ fixture: P) -> [PeerMessageLogRow] {
        fixture.workspace.peerMessageLog(forWorkstream: fixture.alpha, inWindow: fixture.window)
    }

    private func row(_ fixture: P, _ id: PeerMessageID) throws -> PeerMessageLogRow {
        try #require(log(fixture).first { $0.id == id }, "the log lists the message")
    }

    /// A real message/workstream store with FK-valid dormant panes. No
    /// listener or child process is needed to send or project log rows.
    private struct PersistedLogWorld {
        let workspace: PaneWorkspace
        let store: GRDBPeerMessageStore
        let alpha: WorkstreamID
        let window: WindowID
        let alice: PeerEndpoint
        let bert: PeerEndpoint
    }

    private func makePersistedLogWorld() throws -> PersistedLogWorld {
        let folder = W.makeTempDirectory()
        let database = try FlightdeckDatabase.open(fileURL: URL(fileURLWithPath: folder).appendingPathComponent("peer-log.sqlite"), legacyRegistryURL: nil)
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let alpha = try workstreams.createWorkstream(name: "Alpha")
        let alice = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: folder, displayName: "Alice", ordinal: 0)
        let bert = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: folder, displayName: "Bert", ordinal: 1)
        _ = try workstreams.insertPane(alice)
        _ = try workstreams.insertPane(bert)
        let store = GRDBPeerMessageStore(queue: database.queue)
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreams,
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            apiChatStore: FakeAPIChatStore(),
            attentionNotifier: FakeAttentionNotifier(),
            peerMessageStore: store
        )
        workspace.loadPersistedState()
        let window = W.openWindow(workspace, hosting: [alpha.id])
        let sender = try #require(workspace.peerEndpoint(for: alice.id), "fixture premise: the stored sender is addressable")
        let recipient = try #require(workspace.peerEndpoint(for: bert.id), "fixture premise: the stored recipient is addressable")
        try #require(sender.isAddressable && recipient.isAddressable)
        return PersistedLogWorld(workspace: workspace, store: store, alpha: alpha.id, window: window, alice: sender, bert: recipient)
    }

    private func persistedRow(_ world: PersistedLogWorld, _ id: PeerMessageID) throws -> PeerMessageLogRow {
        let rows = world.workspace.peerMessageLog(forWorkstream: world.alpha, inWindow: world.window)
        return try #require(rows.first { $0.id == id }, "the actual workspace log projects the stored row")
    }

    /// The log lists messages involving Alpha's panes from the last 24
    /// hours, newest first; a message from 25 hours ago is out.
    ///
    /// Production edit that makes this fail: oldest first; no 24 h window.
    @Test func theLogListsRecentMessagesNewestFirst() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let now = Date()
        let stale = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "stale", at: now.addingTimeInterval(-25 * 3_600))
        let older = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "older", at: now.addingTimeInterval(-60))
        let newer = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "newer", at: now.addingTimeInterval(-30))
        let ids = log(fixture).map(\.id)
        #expect(ids == [newer, older])
        #expect(!ids.contains(stale))
    }

    /// One row, field by field: live names, the recipient's pane, hop, the
    /// whole body and a one-line preview, and (Bert idle, running,
    /// available) both actions enabled with no blocked reason.
    ///
    /// Production edit that makes this fail: a multi-line preview; release
    /// disabled on an open gate; a blocked reason on an open gate.
    @Test func aRowCarriesTheMessageAndItsActions() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "line one\nline two")
        let entry = try row(fixture, id)
        #expect(entry.senderName == "Alice")
        #expect(entry.recipientName == "Bert")
        #expect(entry.recipientPaneID == fixture.bert.id)
        #expect(entry.hop == 1)
        #expect(entry.body == "line one\nline two")
        #expect(!entry.preview.contains("\n"))
        #expect(entry.preview.hasPrefix("line one"))
        #expect(!entry.stateLabel.isEmpty)
        #expect(entry.refusalText == nil)
        #expect(entry.canDismiss)
        #expect(entry.canRelease)
        #expect(entry.releaseBlockedReason == nil)
    }

    /// **Row RG11 for `.working`.** While Bert is mid-turn, his row cannot
    /// release and says so in the amendment's words; it can still be
    /// dismissed.
    ///
    /// Production edit that makes this fail: enable release regardless of
    /// the gate.
    @Test func theLogRowSaysWhyReleaseIsBlocked() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "busy")
        fixture.bert.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "turn-9"))
        let entry = try row(fixture, id)
        #expect(entry.canRelease == false)
        #expect(entry.releaseBlockedReason == "This pane is mid-turn; messages will attach at its next boundary.")
        #expect(entry.canDismiss)
    }

    /// **Rate limiting R13.** A real rate refusal explains temporary
    /// exhaustion, waiting, explicit retry and no automatic resend. Its
    /// admitted predecessor proves the log's dismiss action is available
    /// for queued messages; the refusal stays terminal after retry.
    ///
    /// Production edit that makes this fail: retain the old opaque rate
    /// text, omit any recovery instruction, or enable actions on refused
    /// rows. aRowCarriesTheMessageAndItsActions covers release's permit.
    @Test func refusedRowsExplainTheirGuard() throws {
        let world = try makePersistedLogWorld()
        defer { world.workspace.attention.stop() }
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        var queued: [PeerMessageID] = []
        for index in 0..<6 {
            let sent = world.workspace.messages.send(from: world.alice, toPaneID: world.bert.paneID, body: "burst \(index)", inReplyTo: nil, directory: world.workspace, at: now)
            try #require(sent.status == "queued", "fixture premise: six valid sends consume the burst")
            queued.append(try #require(sent.messageID))
        }
        let queuedID = try #require(queued.first)
        let queuedRow = try persistedRow(world, queuedID)
        #expect(queuedRow.stateLabel == "queued")
        #expect(queuedRow.canDismiss)
        #expect(queuedRow.refusalText == nil)
        let rated = world.workspace.messages.send(from: world.alice, toPaneID: world.bert.paneID, body: "seventh", inReplyTo: nil, directory: world.workspace, at: now)
        try #require(rated.status == "refused" && rated.refusal == .senderRateLimit, "fixture premise: a real rate refusal produced the row")
        let ratedID = try #require(rated.messageID, "the refused send is stored")
        let stored = try #require(try world.store.loadAll().first { $0.id == ratedID })
        #expect(stored.state == .refused)
        #expect(stored.state.isTerminal)
        let ratedRow = try persistedRow(world, ratedID)
        #expect(ratedRow.stateLabel == "refused")
        #expect(ratedRow.refusalText == "Refused: temporary sender rate limit (6, then 1 per 20 s). Wait at least 20 s and retry; this attempt will not be resent automatically.")
        #expect(!ratedRow.canDismiss)
        #expect(!ratedRow.canRelease)

        let retry = world.workspace.messages.send(from: world.alice, toPaneID: world.bert.paneID, body: "explicit retry", inReplyTo: nil, directory: world.workspace, at: now.addingTimeInterval(20))
        #expect(retry.status == "queued")
        let retryID = try #require(retry.messageID)
        #expect(retryID != ratedID)
        #expect(try persistedRow(world, retryID).refusalText == nil)
        #expect(world.workspace.messages.record(ratedID) == stored)
        #expect(try world.store.loadAll().first { $0.id == ratedID } == stored)
    }

    /// **Rate limiting R13, historical compatibility.** A legacy refusal
    /// is seeded directly into real GRDB, then restored into the workspace;
    /// the log describes the former limit and offers no action. A queued
    /// hop-5 row alongside it keeps its diagnostic hop and dismiss action.
    ///
    /// Production edit that makes this fail: label hopLimit as a current
    /// cap, drop its decoder, requeue the historical refusal, or suppress
    /// high-hop queued rows from the log.
    @Test func historicalHopRefusalIsLabeledLegacyAndStaysTerminal() throws {
        let world = try makePersistedLogWorld()
        defer { world.workspace.attention.stop() }
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let legacy = try world.store.insert(PeerMessagingFixtures.record(from: world.alice.paneID, to: world.bert.paneID, body: "historical fifth hop", hop: 5, state: .refused, refusal: .hopLimit, createdAt: now, terminalAt: now))
        let queued = try world.store.insert(PeerMessagingFixtures.record(from: world.alice.paneID, to: world.bert.paneID, body: "queued fifth hop", hop: 5, createdAt: now))
        try #require(try world.store.loadAll() == [legacy, queued], "fixture premise: both FK-valid rows persist")
        world.workspace.messages.load(now: now)
        let queuedRow = try persistedRow(world, queued.id)
        #expect(queuedRow.hop == 5)
        #expect(queuedRow.stateLabel == "queued")
        #expect(queuedRow.canDismiss)
        #expect(queuedRow.refusalText == nil)
        let legacyRow = try persistedRow(world, legacy.id)
        #expect(legacyRow.hop == 5)
        #expect(legacyRow.stateLabel == "refused")
        #expect(legacyRow.refusalText == "Refused: legacy hop limit reached")
        #expect(!legacyRow.canDismiss)
        #expect(!legacyRow.canRelease)
        #expect(world.workspace.messages.record(legacy.id) == legacy)
        #expect(try world.store.loadAll() == [legacy, queued])
        #expect(world.workspace.messages.waitingCounts(for: [world.bert.paneID], at: now) == [world.bert.paneID: 1])
    }

    /// Recipient backlog wording remains unchanged, with a real refusal
    /// stored after fifty admitted sends spaced to avoid rate exhaustion.
    ///
    /// Production edit that makes this fail: show the raw queue-full enum
    /// or replace its backlog explanation with rate-recovery advice.
    @Test func recipientBacklogRefusalExplainsItsGuard() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let now = Date()
        let start = now.addingTimeInterval(-3_000)
        for index in 0..<50 {
            _ = try fixture.queue(from: fixture.bert, to: fixture.dora, body: "backlog \(index)", at: start.addingTimeInterval(Double(index) * 20))
        }
        let full = try #require(try fixture.send(from: fixture.bert, to: fixture.dora, body: "one too many", at: now.addingTimeInterval(20)).id, "stored")
        #expect(try row(fixture, full).refusalText == "Refused: recipient has 50 waiting")
    }

    /// **Row M17.** Renamed, Bert's row shows his live name; with Alice
    /// closed, her row keeps her snapshot name.
    ///
    /// Production edit that makes this fail: show only snapshots; show
    /// nothing for a deleted sender.
    @Test func logRowsPreferLiveNames() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "names")
        fixture.bert.displayName = "Robert"
        #expect(try row(fixture, id).recipientName == "Robert")
        fixture.workspace.closePane(id: fixture.alice.id)
        #expect(try row(fixture, id).senderName.contains("Alice"))
    }

    /// Dismiss through the workspace: the message is `dismissed` and its row
    /// no longer offers dismiss or release.
    ///
    /// Production edit that makes this fail: leave `dismissPeerMessage`
    /// unwired.
    @Test func dismissThroughTheWorkspace() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        let id = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "dismiss")
        #expect(try row(fixture, id).canDismiss, "premise")
        fixture.workspace.dismissPeerMessage(id)
        #expect(fixture.workspace.messages.record(id)?.state == .dismissed)
        let after = try row(fixture, id)
        #expect(!after.canDismiss)
        #expect(!after.canRelease)
    }

    // MARK: - The rail

    /// The rail model counts `queued` messages per visible pane (Bert two,
    /// Dora one; Cleo's pulled message is not waiting and she is absent),
    /// and names why release is blocked where it is (Dora is not running);
    /// Bert's reason appears once he needs the human.
    ///
    /// Production edit that makes this fail: count `offered`; include
    /// zero-count panes (every existing rail equality would change); omit
    /// the blocked reasons.
    @Test func theRailCountsWaitingMessagesAndSaysWhyReleaseIsBlocked() async throws {
        let fixture = try await P.make()
        defer { fixture.stop() }
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "b1")
        _ = try fixture.queue(from: fixture.alice, to: fixture.bert, body: "b2")
        _ = try fixture.queue(from: fixture.alice, to: fixture.dora, body: "d1")
        _ = try fixture.queue(from: fixture.alice, to: fixture.cleo, body: "c1")
        try fixture.receive(as: fixture.cleo)
        let rail = fixture.workspace.railModel(inWindow: fixture.window)
        #expect(rail.waitingMessages == [fixture.bert.id: 2, fixture.dora.id: 1])
        #expect(rail.waitingBlockedReasons == [fixture.dora.id: "This pane is not running. Resume it to deliver."])
        try W.raise(fixture.bert, promptID: "prompt-rail")
        let raised = fixture.workspace.railModel(inWindow: fixture.window)
        #expect(raised.waitingBlockedReasons[fixture.bert.id] == "This pane is waiting for you. Open it to clear Needs you, then deliver.")
    }

    /// The badge's tooltip: nothing for zero, "N peer message(s) waiting"
    /// otherwise, with the blocked reason appended.
    ///
    /// Production edit that makes this fail: a tooltip for zero; drop the
    /// reason.
    @Test func theBadgeTooltipCountsAndExplains() {
        #expect(PeerWaitingBadge.helpText(count: 0, blockedReason: nil) == nil)
        #expect(PeerWaitingBadge.helpText(count: 2, blockedReason: nil) == "2 peer message(s) waiting")
        let reason = "This pane is not running. Resume it to deliver."
        let blocked = PeerWaitingBadge.helpText(count: 1, blockedReason: reason)
        #expect(blocked?.hasPrefix("1 peer message(s) waiting") == true)
        #expect(blocked?.contains(reason) == true)
    }
}
