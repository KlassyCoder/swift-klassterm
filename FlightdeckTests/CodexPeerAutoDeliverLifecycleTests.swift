import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Native Codex peer automatic delivery lifecycle")
struct CodexPeerAutoDeliverLifecycleTests {
    private typealias F = CodexPeerAutoDeliverFixture
    private typealias P = PeerReleaseFixture

    private func begin(_ fixture: F, held: HeldCodexPeerQueueRunner) async throws -> PeerMessageID {
        fixture.recorder.handler = { await held.run($0) }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue()
        _ = try #require(fixture.scheduleID(), "premise: real onQueued reserved the initial schedule")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        let entered = await StatusLineScriptTests.awaitCondition { held.enteredRequest != nil }
        try #require(entered, "eligible production continuation must enter the held native runner")
        try #require(fixture.recorder.requests.count == 1)
        try #require(fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        try #require(!held.returned, "premise: native child has not settled")
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id]?.generation == fixture.codex.generation)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
        return id
    }

    private func join(_ fixture: F, held: HeldCodexPeerQueueRunner, outcome: CodexPeerQueueOutcome) async throws {
        held.finish(outcome)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        try #require(held.returned, "production join must await the actual held leaf")
        #expect(!fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
    }

    private func requireCancellation(_ held: HeldCodexPeerQueueRunner) async throws {
        let observed = await StatusLineScriptTests.awaitCondition { held.cancellationCount > 0 }
        try #require(observed, "production retirement/quit must cancel the native runner's own leaf task")
        #expect(held.cancellationCount == 1)
        #expect(!held.returned, "cancellation does not pretend that the child has settled")
    }

    private func discoverSecondGeneration(_ fixture: F, threadID: UUID) throws {
        let session = fixture.codex
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 2)
        fixture.workspace.attention.route(token: token, event: HookEvent(
            hookEventName: "SessionStart", sessionID: threadID,
            cwd: session.identity.folderPath, source: "startup"
        ))
        try #require(session.claudeSessionID == threadID, "premise: real second-token discovery adopted its UUID")
        try #require(session.messagingState == .available)
        try #require(fixture.workspace.peerChannelIsCurrent(session))
        try fixture.base.deliver("Stop", from: session, attempt: 2)
    }

    /// N11/S4/S9: fails if a held child loses its reservation, a second
    /// onQueued/Stop/setting trigger starts a child, or success loses the
    /// coalesced recheck. Without fresh queued work, success must stay quiet.
    @Test(arguments: [false, true])
    func n11HeldBurstsCoalesceAndSuccessRechecksFreshWork(freshWork: Bool) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        let first = try await begin(fixture, held: held)
        let second = try fixture.queue("second send during native child")
        #expect(fixture.scheduleID() == nil)
        let answer = try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine)
        try #require(Set(answer.offered) == Set([first, second]), "premise: real prompt offered both waiting rows")
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        var fresh: PeerMessageID?
        if freshWork { fresh = try fixture.queue("fresh work after answering prompt") }
        try fixture.base.deliver("Stop", from: fixture.codex)
        fixture.workspace.followAutoDeliverDefault(paneID: fixture.codex.id)
        #expect(fixture.workspace.messages.record(first)?.state == .delivered)
        #expect(fixture.workspace.messages.record(second)?.state == .delivered)
        #expect(fixture.scheduleID() == nil, "held child owns every coalesced trigger")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1)
        #expect(fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        try await join(fixture, held: held, outcome: .queued(hasWarnings: false))
        if let fresh {
            try #require(fixture.workspace.messages.record(fresh)?.state == .queued)
            _ = try #require(fixture.scheduleID(), "success must replay one recorded trigger through the scheduler")
            _ = try await fixture.dispatch(expectedCount: 2)
            fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
            await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
            #expect(fixture.recorder.requests.count == 2)
            #expect(fixture.workspace.messages.record(fresh)?.state == .queued)
        } else {
            #expect(fixture.scheduleID() == nil)
            #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
            #expect(fixture.recorder.requests.count == 1)
        }
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N12: fails if failed/unknown same-generation completion retries a
    /// held trigger, retains its own pending mark, or prevents a later real
    /// onQueued event from trying once through the normal gate.
    @Test(arguments: ["failed", "cancelled"])
    func n12SameGenerationFailureNeedsALaterExternalTrigger(outcome: String) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        let first = try await begin(fixture, held: held)
        let second = try fixture.queue("coalesced while result is unknown")
        try fixture.base.deliver("Stop", from: fixture.codex)
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] != nil)
        try await join(fixture, held: held, outcome: outcome == "failed" ? .failed : .cancelled)
        #expect(fixture.scheduleID() == nil)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        #expect(fixture.workspace.messages.record(first)?.state == .queued)
        #expect(fixture.workspace.messages.record(second)?.state == .queued)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1, "uncertain completion never retries from a recorded trigger")
        _ = try fixture.queue("later real queued event")
        _ = try await fixture.dispatch(expectedCount: 2)
        #expect(fixture.recorder.requests.count == 2)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N13/S6: fails if queue success creates a receipt or restamps after
    /// the real prompt and Stop already cleared/confirmed the held flight.
    @Test func n13ReceiptCanFinishBeforeNativeChildWithoutRestamping() async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        let id = try await begin(fixture, held: held)
        try #require(fixture.workspace.messages.record(id)?.state == .queued)
        let answer = try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine)
        #expect(answer.offered == [id])
        let body = try #require(answer.body)
        #expect(String(decoding: body, as: UTF8.self).contains("UNTRUSTED-PEER-BODY-ONLY-IN-HOOK-CONTEXT"))
        try #require(fixture.workspace.messages.record(id)?.state == .offered)
        try #require(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        try fixture.base.deliver("Stop", from: fixture.codex)
        try #require(fixture.workspace.messages.record(id)?.state == .delivered)
        try #require(!held.returned)
        try await join(fixture, held: held, outcome: .queued(hasWarnings: true))
        #expect(fixture.workspace.messages.record(id)?.state == .delivered)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == nil)
        #expect(fixture.scheduleID() == nil)
        #expect(fixture.recorder.requests.count == 1)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N14/S2/S4/S8: fails if restart cancels a wrapper, releases the old
    /// slot before settlement, suppresses a new-generation recheck on old
    /// failure, or reuses the old generation/thread request after retirement.
    @Test(arguments: ["restart", "fresh"])
    func n14NewGenerationWaitsForCancelledOldLeafThenUsesFreshRequest(route: String) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        _ = try await begin(fixture, held: held)
        let original = try #require(held.enteredRequest)
        let port = try fixture.base.port(fixture.codex)
        let nextThread: UUID
        if route == "restart" {
            fixture.codex.restart()
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            let restarted = await StatusLineScriptTests.awaitCondition { port.startedRequests.count == 2 }
            try #require(restarted, "premise: production restart completed its respawn hop")
            nextThread = fixture.threadID
        } else {
            fixture.codex.stop()
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            try #require(fixture.codex.state == .dormant)
            fixture.codex.startFreshSession()
            nextThread = try #require(UUID(uuidString: "88888888-8888-4888-8888-888888888888"))
            try #require(fixture.codex.claudeSessionID == nil)
        }
        try #require(fixture.codex.state == .running)
        try #require(fixture.codex.generation != original.generation)
        try discoverSecondGeneration(fixture, threadID: nextThread)
        try await requireCancellation(held)
        _ = try fixture.queue("new generation queued while old child remains held")
        try fixture.base.deliver("Stop", from: fixture.codex, attempt: 2)
        #expect(fixture.scheduleID() == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1)
        #expect(fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        try await join(fixture, held: held, outcome: route == "restart" ? .failed : .queued(hasWarnings: false))
        let next = try await fixture.dispatch(expectedCount: 2)
        #expect(next.paneID == original.paneID)
        #expect(next.generation == fixture.codex.generation)
        #expect(next.generation != original.generation)
        #expect(next.threadID == nextThread)
        let spawn = try #require(port.startedRequests.last)
        #expect(next.context.executablePath == spawn.executablePath)
        #expect(next.context.workingDirectory == spawn.workingDirectory)
        #expect(next.context.environment == (try fixture.expectedEnvironment(fixture.codex)))
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N14: fails if stopped/removed pane retirement does not cancel the
    /// actual child, or its late successful completion resurrects a schedule.
    @Test(arguments: ["stop", "remove"])
    func n14RetiredPaneCannotReplayLateSuccess(route: String) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        _ = try await begin(fixture, held: held)
        let port = try fixture.base.port(fixture.codex)
        if route == "remove" { fixture.workspace.closePane(id: fixture.codex.id) }
        else { fixture.codex.stop() }
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        if route == "remove" { try #require(fixture.workspace.runtime(id: fixture.codex.id) == nil) }
        else { try #require(fixture.codex.state == .dormant) }
        try await requireCancellation(held)
        #expect(fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        try await join(fixture, held: held, outcome: .queued(hasWarnings: false))
        #expect(fixture.scheduleID() == nil)
        #expect(fixture.recorder.requests.count == 1)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N14 stamp ownership: fails if an old failed completion clears by
    /// PaneID rather than its own generation/stamp. The replacement mark is
    /// made by the real manual release path while the cancelled child waits.
    @Test func n14OldFailureCannotClearNewGenerationsPendingStamp() async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        _ = try await begin(fixture, held: held)
        let old = try #require(held.enteredRequest)
        let port = try fixture.base.port(fixture.codex)
        fixture.codex.stop()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        fixture.codex.resume()
        try discoverSecondGeneration(fixture, threadID: fixture.threadID)
        try await requireCancellation(held)
        try #require(fixture.codex.generation != old.generation)
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .open)
        let result = fixture.workspace.releasePeerMessages(to: fixture.codex.id, inWindow: fixture.base.window)
        try #require(result == .released)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.codex.id)
        let replacement = try #require(fixture.workspace.nudgePendingSince[fixture.codex.id])
        try #require(replacement.generation == fixture.codex.generation)
        try await join(fixture, held: held, outcome: .failed)
        #expect(fixture.workspace.nudgePendingSince[fixture.codex.id] == replacement)
        #expect(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.nudgePending))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1)
        try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine, attempt: 2)
        try fixture.base.deliver("Stop", from: fixture.codex, attempt: 2)
        _ = try fixture.queue("fresh work after new-generation prompt")
        _ = try await fixture.dispatch(expectedCount: 2)
    }

    /// N16/S7: fails if native wake resets human accounting, its actual
    /// answering prompt classifies human, or either prompt resets the sender
    /// bucket. Six tokens and the 20-second refill are independent literals.
    @Test func n16NativeWakeAndPromptsPreserveSenderRateBucket() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        let now = Date().addingTimeInterval(3_600)
        // A real offered chain gives Codex hop 3, making a spurious human
        // reset observable even while its exhausted bucket refuses sends.
        _ = try fixture.base.queue(from: fixture.base.alice, to: fixture.codex, body: "hop one", at: now)
        try fixture.base.receive(as: fixture.codex)
        _ = try fixture.base.queue(from: fixture.codex, to: fixture.base.bert, body: "hop two", at: now)
        try fixture.base.receive(as: fixture.base.bert)
        _ = try fixture.base.queue(from: fixture.base.bert, to: fixture.codex, body: "hop three", at: now)
        try fixture.base.receive(as: fixture.codex)
        try fixture.base.deliver("Stop", from: fixture.codex)
        for index in 0..<5 {
            let sent = try fixture.base.send(from: fixture.codex, to: fixture.base.dora, body: "drain token \(index + 2)", at: now)
            try #require(sent.status == "queued")
            try #require(sent.hop == 4, "premise: chain and five remaining burst tokens are real")
        }
        func refused(at date: Date, hop: Int) throws {
            let sent = try fixture.base.send(from: fixture.codex, to: fixture.base.dora, body: "rate probe", at: date)
            #expect(sent.status == "refused")
            #expect(sent.reason == "senderRateLimit")
            #expect(sent.hop == hop)
        }
        try refused(at: now, hop: 4)
        fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.codex.id, enabled: true)
        let incoming = try fixture.queue("wake with exhausted sender bucket", at: now)
        _ = try await fixture.dispatch()
        try refused(at: now, hop: 4)
        #expect(fixture.workspace.messages.record(incoming)?.state == .queued)
        let raw = try JSONEncoder().encode(["prompt": P.nudgeLine])
        #expect(DeliveryPromptClassifier.kind(ofUserPromptSubmitBody: raw) == .flightdeckNudge)
        let answer = try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: P.nudgeLine)
        #expect(answer.offered == [incoming])
        try refused(at: now, hop: 4)
        try fixture.base.deliver("Stop", from: fixture.codex)
        #expect(fixture.workspace.messages.record(incoming)?.state == .delivered)
        try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: "a real human question")
        try refused(at: now, hop: 1)
        try refused(at: now.addingTimeInterval(19), hop: 1)
        let refill = try fixture.base.send(from: fixture.codex, to: fixture.base.dora, body: "one token after twenty seconds", at: now.addingTimeInterval(20))
        #expect(refill.status == "queued")
        #expect(refill.hop == 1)
        try refused(at: now.addingTimeInterval(20), hop: 1)
        #expect(fixture.recorder.requests.count == 1)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N17/S8: fails if live-pane quit leaves its native leaf uncancelled
    /// or replays a held trigger after success. The zero-session arm enters
    /// quit through real closes: retirement has already cancelled that leaf,
    /// so it characterizes no replay/finite settlement in the early branch.
    @Test(arguments: ["liveSessions", "zeroSessions"])
    func n17QuitCancelsOwnedChildAndSuppressesReplay(branch: String) async throws {
        let fixture = try await F.make()
        let held = HeldCodexPeerQueueRunner()
        defer { held.finish(); fixture.stop() }
        _ = try await begin(fixture, held: held)
        _ = try fixture.queue("trigger held across quit")
        if branch == "zeroSessions" {
            for session in fixture.workspace.panes {
                let port = try fixture.base.port(session)
                fixture.workspace.closePane(id: session.id)
                if port.isRunning {
                    port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                }
            }
            try #require(fixture.workspace.panes.isEmpty)
            try #require(fixture.workspace.closingPaneIDsForTesting.isEmpty)
            try await requireCancellation(held)
        } else {
            try #require(!fixture.workspace.panes.isEmpty)
            try #require(held.cancellationCount == 0, "premise: quit is the first cancellation source")
        }
        fixture.workspace.prepareForApplicationQuit()
        fixture.workspace.terminateAllForApplicationQuit()
        try await requireCancellation(held)
        #expect(fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))
        try await join(fixture, held: held, outcome: .queued(hasWarnings: false))
        #expect(fixture.scheduleID() == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }
}
