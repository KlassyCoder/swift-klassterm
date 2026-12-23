import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("Native Codex peer dispatch task hop")
struct CodexPeerAutoDeliverTaskHopTests {
    private typealias F = CodexPeerAutoDeliverFixture

    /// Returns the actual production task while this synchronous MainActor
    /// turn still prevents it from entering runCodexPeerQueue.
    private func reserve(_ fixture: F) throws -> (PeerMessageID, Task<Void, Never>) {
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue()
        _ = try #require(fixture.scheduleID())
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .open)
        try #require(fixture.codex.lastKeystrokeAt == nil)
        try #require(fixture.codex.codexPeerQueueRequest() != nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        let flight = try #require(fixture.workspace.codexPeerQueueFlights[fixture.codex.id], "premise: outer gate reserved the native task")
        try #require(!flight.task.isCancelled)
        try #require(fixture.recorder.requests.isEmpty, "premise: reserved task has not entered the runner")
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil, "premise: native commit point has not stamped a nudge")
        return (id, flight.task)
    }

    private func matchingPermit() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (id, task) = try reserve(fixture)
        await task.value
        try #require(fixture.recorder.requests.count == 1, "matching unchanged reservation must invoke the native runner")
        let request = try #require(fixture.recorder.requests.first)
        #expect(request.paneID == fixture.codex.id)
        #expect(request.threadID == fixture.threadID)
        #expect(request.generation == fixture.codex.generation)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(!fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    private func expectRefused(_ fixture: F, task: Task<Void, Never>, expectedBytes: [UInt8] = []) async throws {
        // Capture and join the reserved handle, even if a retirement removes
        // directory state. No second scheduler call can mask a missing flight.
        await task.value
        #expect(fixture.recorder.requests.isEmpty, "post-reservation blocker must prevent the native runner invocation")
        #expect(!fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        #expect(try fixture.base.bytes(fixture.codex) == expectedBytes)
    }

    /// F6 permit: fails if the post-hop validator refuses a still-current,
    /// enabled, idle reservation instead of invoking its exact native request.
    @Test func unchangedReservationReachesRunnerAfterTaskHop() async throws {
        try await matchingPermit()
    }

    /// F6/N3: fails if runCodexPeerQueue drops its live effective-setting
    /// read after the outer continuation already reserved the native task.
    @Test(arguments: ["pane", "default"])
    func revokedSettingAfterReservationRefusesRunner(route: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (id, task) = try reserve(fixture)
        if route == "pane" {
            fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.codex.id, enabled: false)
        } else {
            fixture.workspace.setAutoDeliverPeerMessagesDefault(false)
        }
        try #require(!fixture.workspace.messages.autoDeliverMayNudge(paneID: fixture.codex.id))
        try #require(!task.isCancelled, "premise: setting refusal must come from the fresh gate")
        try #require(fixture.workspace.messages.record(id)?.state == .queued)
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .open)
        try await expectRefused(fixture, task: task)
    }

    /// F6/N8: fails if runCodexPeerQueue trusts the outer waiting-count
    /// snapshot after receive, dismiss or expiry drains the actual queue.
    @Test(arguments: ["receive", "dismiss", "expired"])
    func drainedQueueAfterReservationRefusesRunner(change: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (id, task) = try reserve(fixture)
        switch change {
        case "receive":
            try fixture.base.receive(as: fixture.codex)
            try #require(fixture.workspace.messages.record(id)?.state == .offered)
        case "dismiss":
            fixture.workspace.dismissPeerMessage(id)
            try #require(fixture.workspace.messages.record(id)?.state == .dismissed)
        default:
            let original = try #require(fixture.workspace.messages.record(id))
            let aged = PeerMessagingFixtures.record(
                id: original.id, seq: original.seq, from: original.senderPaneID,
                senderName: original.senderName, senderWorkstreamName: original.senderWorkstreamName,
                to: original.recipientPaneID, recipientName: original.recipientName,
                body: original.body, hop: original.hop, createdAt: Date().addingTimeInterval(-604_801)
            )
            try fixture.store.update([aged])
            fixture.workspace.messages.load()
            try #require(fixture.workspace.messages.record(id)?.state == .expired)
        }
        try #require((fixture.workspace.messages.waitingCounts(for: [fixture.codex.id])[fixture.codex.id] ?? 0) == 0)
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .open)
        try #require(!task.isCancelled, "premise: empty queue alone must refuse the reserved task")
        try await expectRefused(fixture, task: task)
    }

    /// F6/N6/N7: fails if the post-hop full gate uses attention or listener
    /// eligibility captured before the task reservation. No input or queue
    /// change supplies a sibling refusal in these cases.
    @Test(arguments: ["needsYou", "working", "listenerStopped"])
    func changedLiveGateAfterReservationRefusesRunner(change: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (id, task) = try reserve(fixture)
        switch change {
        case "needsYou":
            try fixture.base.raiseIdleNeedsYou(fixture.codex)
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.needsYou))
        case "working":
            let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: fixture.codex.id, attempt: 1)
            fixture.workspace.attention.route(token: token, event: HookEvent(
                hookEventName: "UserPromptSubmit", sessionID: fixture.threadID,
                promptID: "post-reservation-turn", cwd: fixture.codex.identity.folderPath
            ))
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.working))
        default:
            fixture.workspace.attention.stop()
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.channelStale))
        }
        try #require(fixture.workspace.messages.record(id)?.state == .queued)
        try #require(fixture.workspace.messages.autoDeliverMayNudge(paneID: fixture.codex.id))
        try #require(fixture.codex.codexPeerQueueRequest() != nil)
        try #require(!task.isCancelled, "premise: full gate alone must refuse the reserved task")
        try await expectRefused(fixture, task: task)
    }

    /// F6/N6: fails if runCodexPeerQueue drops its quiet-period check.
    /// Real prompt submission clears possibleDraft and consumes the original
    /// row; a fresh send proves waiting work remains at the task entry.
    ///
    /// Rewritten for Delivery Input Safety: the human presses Return after
    /// `a`, before the prompt is processed, because a submit acknowledges
    /// only the keys up to the newest keyboard Return (Codex: `a` = 1,
    /// Return = 2 and boundary 2, acknowledgement 2). `typedAt` is the
    /// Return's stamp, the last keystroke the quiet period measures from.
    /// Passes on base and after the change.
    @Test func recentInputAfterReservationRefusesRunnerWithOtherwiseOpenGate() async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (id, task) = try reserve(fixture)
        fixture.codex.sendFromKeyboard([0x61])
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.possibleDraft))
        fixture.codex.sendFromKeyboard([0x0d])
        let typedAt = try #require(fixture.codex.lastKeystrokeAt)
        // Amendment 1 (D3-A1): a human prompt, since a nudge prompt with no
        // nudge mark live acknowledges nothing.
        let answer = try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: "the human's own prompt")
        try #require(answer.offered == [id])
        let fresh = try fixture.queue("waiting after the real submitted prompt")
        try #require(fresh != id)
        try #require(fixture.workspace.messages.record(fresh)?.state == .queued)
        try #require(fixture.workspace.messages.waitingCounts(for: [fixture.codex.id])[fixture.codex.id] == 1)
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .open, "premise: possible draft and attention gates are open")
        try #require(Date().timeIntervalSince(typedAt) < 10, "premise: only the recent-input quiet period is closed")
        try #require(!task.isCancelled)
        try await expectRefused(fixture, task: task, expectedBytes: [0x61, 0x0d])
        _ = try #require(fixture.scheduleID(), "input after reservation must keep the queued wake scheduled")
        fixture.workspace.attention.now = { typedAt.addingTimeInterval(10) }
        _ = try await fixture.dispatch()
        #expect(try fixture.base.bytes(fixture.codex) == [0x61, 0x0d])
    }

    /// Typing after reservation permits a native wake after the quiet period.
    /// A real unsubmitted draft must still block manual terminal delivery.
    ///
    /// Rewritten for Delivery Input Safety, `submitted: true` arm only: the
    /// human presses Return after `a`, before the prompt is processed,
    /// because a submit acknowledges only the keys up to the newest
    /// keyboard Return (Codex: `a` = 1, Return = 2 and boundary 2,
    /// acknowledgement 2). In that arm `typedAt` becomes the Return's stamp
    /// and the expected bytes gain `0x0d`. Passes on base and after the
    /// change.
    @Test(arguments: [false, true])
    func nativeWakeAfterReservationLeavesTerminalInputAlone(submitted: Bool) async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (id, task) = try reserve(fixture)
        let flightID = try #require(fixture.workspace.codexPeerQueueFlights[fixture.codex.id]?.id)
        let request = try #require(fixture.codex.codexPeerQueueRequest())
        fixture.codex.sendFromKeyboard([0x61])
        var typedAt = try #require(fixture.codex.lastKeystrokeAt)
        let spawnedAt = try #require(fixture.codex.spawnedAt)
        try #require(typedAt > spawnedAt, "premise: real input occurred after this generation's spawn")
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.possibleDraft))

        var waitingID = id
        var expectedBytes: [UInt8] = [0x61]
        if submitted {
            fixture.codex.sendFromKeyboard([0x0d])
            typedAt = try #require(fixture.codex.lastKeystrokeAt)
            expectedBytes = [0x61, 0x0d]
            // Amendment 1 (D3-A1): a human prompt, since a nudge prompt with
            // no nudge mark live acknowledges nothing.
            let answer = try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: "the human's own prompt")
            try #require(answer.offered == [id], "premise: real prompt submission consumed the original row")
            waitingID = try fixture.queue("waiting after the submitted draft")
            try #require(waitingID != id)
        }
        // No suspension since reserve: the actual production task still
        // cannot enter. Its dispatch clock has the same provenance in both
        // arms; 60 - 0 = 60 seconds exceeds the literal 10-second interval.
        let dispatchAt = typedAt.addingTimeInterval(60)
        fixture.workspace.attention.now = { dispatchAt }
        try #require(fixture.workspace.attention.now() == dispatchAt)
        try #require(dispatchAt.timeIntervalSince(typedAt) == 60)
        try #require(dispatchAt.timeIntervalSince(typedAt) >= 10, "premise: recent input cannot shadow the draft guard")
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == (submitted ? .open : .closed(.possibleDraft)))
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        try #require(fixture.workspace.unsentNudgeSetAt[fixture.codex.id] == nil)
        try #require(fixture.workspace.messages.autoDeliverMayNudge(paneID: fixture.codex.id))
        try #require(fixture.workspace.messages.record(waitingID)?.state == .queued)
        try #require(fixture.workspace.messages.waitingCounts(for: [fixture.codex.id])[fixture.codex.id] == 1)
        try #require(fixture.codex.codexPeerQueueRequest() == request)
        try #require(!task.isCancelled)
        try #require(fixture.workspace.codexPeerQueueFlights[fixture.codex.id]?.id == flightID)
        try #require(fixture.recorder.requests.isEmpty, "premise: draft and clock changes completed before the reserved task entered")

        await task.value
        #expect(fixture.recorder.requests == [request])
        #expect(!fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        #expect(try fixture.base.bytes(fixture.codex) == expectedBytes)
        if !submitted {
            #expect(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.possibleDraft))
        }
        #expect(fixture.codex.lastKeystrokeAt == typedAt)
        #expect(fixture.workspace.messages.record(waitingID)?.state == .queued)
    }

    /// F6/N14 cancellation isolation: fails if runCodexPeerQueue omits
    /// Task.isCancelled. The same production cancellation entry used by
    /// retirement is exercised while runtime, context and all gates stay open.
    @Test func cancelledReservationWithLiveContextRefusesRunner() async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (id, task) = try reserve(fixture)
        let request = try #require(fixture.codex.codexPeerQueueRequest())
        fixture.workspace.cancelCodexPeerQueue(paneID: fixture.codex.id)
        try #require(task.isCancelled)
        try #require(fixture.codex.codexPeerQueueRequest() == request)
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .open)
        try #require(fixture.workspace.messages.autoDeliverMayNudge(paneID: fixture.codex.id))
        try #require(fixture.workspace.messages.record(id)?.state == .queued)
        try await expectRefused(fixture, task: task)
    }

    /// F6/N14: fails if a reserved cancelled request is dispatched after
    /// real token retirement instead of revalidating cancellation, runtime
    /// and confirmed context. These retirement protections intentionally
    /// overlap; deleting only one may be caught by a sibling guard.
    @Test(arguments: ["stop", "remove"])
    func retiredPaneBeforeTaskEntryNeverInvokesRunner(route: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        let (_, task) = try reserve(fixture)
        let port = try fixture.base.port(fixture.codex)
        if route == "remove" { fixture.workspace.closePane(id: fixture.codex.id) }
        else { fixture.codex.stop() }
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(task.isCancelled, "premise: real token retirement cancelled the already-reserved task")
        try #require(fixture.codex.codexPeerQueueRequest() == nil)
        if route == "remove" { try #require(fixture.workspace.runtime(id: fixture.codex.id) == nil) }
        else { try #require(fixture.codex.state == .dormant) }
        try #require(fixture.recorder.requests.isEmpty, "premise: retirement completed before task entry")
        try await expectRefused(fixture, task: task)
        #expect(fixture.scheduleID() == nil)
    }
}
