import AppKit
import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("Native Codex peer automatic delivery")
struct CodexPeerAutoDeliverTests {
    private typealias F = CodexPeerAutoDeliverFixture
    private typealias P = PeerReleaseFixture
    private typealias W = PerWindowWorkspaceFixture

    private func matchingPermit() async throws {
        let control = try await F.make()
        defer { control.stop() }
        try await control.requirePermit()
    }

    private func assertNoNativeCall(_ fixture: F, to session: PaneSession? = nil) async {
        let target = session ?? fixture.codex
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: target.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: target.id)
        #expect(fixture.recorder.requests.isEmpty)
        #expect(!fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: target.id))
    }

    private func hook(_ fixture: F, _ name: String, session: PaneSession? = nil, promptID: String = "native-turn") throws {
        let target = session ?? fixture.codex
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: target.id, attempt: 1)
        fixture.workspace.attention.route(token: token, event: HookEvent(
            hookEventName: name, sessionID: target.claudeSessionID,
            promptID: promptID, cwd: target.identity.folderPath
        ))
    }

    /// N1/S1/S6: fails if onQueued misses Codex, routes to the PTY, or
    /// treats queue success as delivery. Exact UUID comes from real discovery.
    @Test func n1QueuedEventUsesNativeRunnerWithoutPTYOrReceipt() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue()
        let request = try await fixture.dispatch()
        #expect(request.paneID == fixture.codex.id)
        #expect(request.threadID == fixture.threadID)
        #expect(request.generation == fixture.codex.generation)
        let spawn = try #require(try fixture.base.port(fixture.codex).startedRequests.first)
        #expect(request.context.executablePath == spawn.executablePath)
        #expect(request.context.workingDirectory == spawn.workingDirectory)
        #expect(request.context.environment == (try fixture.expectedEnvironment(fixture.codex)))
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.codex.id)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty, "native automatic delivery schedules no CR")
    }

    /// N2: fails if the default or per-pane override is ignored, Use Default
    /// does not reschedule, or explicit ON remains refused for Codex.
    @Test(arguments: ["defaultOn", "explicitOff", "useDefault", "explicitOnDefaultOff"])
    func n2EffectiveSettingsReachTheExistingScheduler(setting: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        if setting == "explicitOff" || setting == "useDefault" {
            fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.codex.id, enabled: false)
        }
        if setting != "explicitOnDefaultOff" { fixture.workspace.setAutoDeliverPeerMessagesDefault(true) }
        _ = try fixture.queue()
        if setting == "explicitOff" {
            try #require(!fixture.workspace.autoDeliverPeerMessages(paneID: fixture.codex.id))
            #expect(fixture.scheduleID() == nil)
            await assertNoNativeCall(fixture)
        } else {
            if setting == "useDefault" {
                try #require(fixture.scheduleID() == nil, "premise: explicit OFF prevented a schedule")
                fixture.workspace.followAutoDeliverDefault(paneID: fixture.codex.id)
                #expect(fixture.workspace.autoDeliverPeerMessagesFollowsDefault(paneID: fixture.codex.id))
            }
            if setting == "explicitOnDefaultOff" {
                try #require(!fixture.workspace.autoDeliverPeerMessagesDefaultIsOn())
                fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.codex.id, enabled: true)
                #expect(!fixture.workspace.autoDeliverPeerMessagesFollowsDefault(paneID: fixture.codex.id))
            }
            try #require(fixture.workspace.autoDeliverPeerMessages(paneID: fixture.codex.id))
            _ = try await fixture.dispatch()
        }
    }

    /// N3 live revocation: fails if continuation uses the scheduled setting
    /// snapshot rather than re-reading the actual per-pane/default setter.
    @Test(arguments: ["pane", "default"])
    func n3DisablingAfterSchedulingRefusesDispatch(route: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue()
        _ = try #require(fixture.scheduleID(), "premise: enabled Codex scheduled")
        if route == "pane" {
            fixture.workspace.setAutoDeliverPeerMessages(paneID: fixture.codex.id, enabled: false)
        } else {
            fixture.workspace.setAutoDeliverPeerMessagesDefault(false)
        }
        try #require(!fixture.workspace.autoDeliverPeerMessages(paneID: fixture.codex.id))
        await assertNoNativeCall(fixture)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N3 initial read-only: fails if a stored ON setting schedules while
    /// persistence is unavailable. Read-only is fixed at construction; there
    /// is no production transition to make it read-only after scheduling.
    @Test func n3ReadOnlyConstructionRefusesScheduling() async throws {
        try await matchingPermit()
        let seed = FakeWorkstreamStore()
        let stream = try seed.createWorkstream(name: "Read only")
        let thread = try #require(UUID(uuidString: "77777777-7777-4777-8777-777777777777"))
        let pane = PaneRecord(workstreamId: stream.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Read only Codex", claudeSessionId: thread, cli: .codex, ordinal: 0)
        _ = try seed.insertPane(pane)
        let store = InMemoryPeerMessageStore()
        try store.setAutoDeliverDefault(true)
        let record = PeerMessagingFixtures.record(from: nil, to: pane.id, body: "persisted waiting message", createdAt: Date())
        _ = try store.insert(record)
        let blocker = TestScratch.root.appendingPathComponent("native-readonly-blocker-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: blocker)
        let recorder = F.Recorder()
        // A file used as the database parent makes real openOrDegrade fail
        // closed. Supplying only workstreamStore retains that production path.
        let workspace = try PaneWorkspace(
            workstreamStore: seed, portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(), spawnPermittedOverride: true,
            windowStore: FakeWindowStore(), environmentStore: InMemoryEnvironmentVariableStore(),
            apiChatStore: FakeAPIChatStore(),
            databaseFileURL: blocker.appendingPathComponent("klassterm.sqlite"),
            attentionNotifier: FakeAttentionNotifier(), peerMessageStore: store,
            mcpServerStore: InMemoryMCPServerStore(),
            codexPeerQueueRunner: { await recorder.run($0) }
        )
        workspace.loadPersistedState()
        defer { workspace.attention.stop() }
        try #require(workspace.messages.isReadOnly, "premise: real database failure is read-only")
        try #require(workspace.autoDeliverPeerMessages(paneID: pane.id), "premise: stored default remains ON")
        try #require(workspace.messages.waitingCounts(for: [pane.id])[pane.id] == 1)
        guard case .terminal(let session)? = workspace.runtime(id: pane.id) else {
            Issue.record("premise: seeded Codex restored as a terminal")
            return
        }
        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        session.resume()
        let port = try W.port(for: session)
        defer {
            session.close()
            if port.isRunning { port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0) }
        }
        try #require(session.state == .running)
        try #require(session.messagingState == .available)
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
        let event = HookEvent(hookEventName: "Stop", sessionID: thread, cwd: session.identity.folderPath)
        let handler = try #require(workspace.attention.onDeliveryRequest)
        _ = handler(token, event, try JSONEncoder().encode(["hook_event_name": "Stop", "session_id": thread.uuidString, "cwd": session.identity.folderPath]), Date())
        try #require(workspace.peerReleaseGate(paneID: session.id) == .open, "premise: ordinary live gate is open")
        #expect(!workspace.messages.autoDeliverMayNudge(paneID: session.id))
        #expect(workspace.autoDeliverScheduleIDForTesting(paneID: session.id) == nil)
        workspace.performScheduledAutoDeliverForTesting(paneID: session.id)
        await workspace.awaitCodexPeerQueueForTesting(paneID: session.id)
        #expect(recorder.requests.isEmpty)
        #expect(port.sentData.isEmpty)
    }

    /// N4: fails if working attention queues a native wake, peer body goes
    /// through native transport, or real PostToolUse/Stop receipts stop working.
    @Test func n4BusyPaneUsesHookDeliveryAndStopReceipt() async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        try hook(fixture, "UserPromptSubmit")
        try #require(fixture.codex.attention == .working)
        let id = try fixture.queue("BUSY-BODY-ONLY-THROUGH-HOOK")
        _ = try #require(fixture.scheduleID(), "premise: scheduler ignores racing attention")
        await assertNoNativeCall(fixture)
        let answer = try fixture.base.deliver("PostToolUse", from: fixture.codex)
        #expect(answer.offered == [id])
        let body = try #require(answer.body)
        #expect(String(decoding: body, as: UTF8.self).contains("BUSY-BODY-ONLY-THROUGH-HOOK"))
        try #require(fixture.workspace.messages.record(id)?.state == .offered)
        try fixture.base.deliver("Stop", from: fixture.codex)
        #expect(fixture.workspace.messages.record(id)?.state == .delivered)
        #expect(fixture.recorder.requests.isEmpty)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N5: fails if /deliver Stop consults working attention before /hook
    /// Stop can clear it, losing the only schedule for the waiting message.
    @Test func n5DeliveryStopBeforeAttentionStopStillSchedules() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        try hook(fixture, "UserPromptSubmit")
        _ = try fixture.queue()
        let before = try #require(fixture.scheduleID())
        try #require(fixture.codex.attention == .working)
        try fixture.base.deliver("Stop", from: fixture.codex)
        let after = try #require(fixture.scheduleID(), "delivery Stop must schedule while hook attention is still working")
        #expect(after != before)
        try #require(fixture.codex.attention == .working, "premise: /deliver does not feed attention")
        try hook(fixture, "Stop")
        try #require(fixture.codex.attention == .done || fixture.codex.attention == .idle)
        _ = try await fixture.dispatch()
    }

    /// N6/S3: fails if needs-you, quiet period, or unsent
    /// nudge is dropped from the final native gate. Every arm first proves
    /// real runner entry, and pins the distinct blocker before continuation.
    @Test(arguments: ["needsYou", "recentKeystroke", "unsentNudge"])
    func n6FinalInputAndApprovalGuardsRefuse(block: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        var expectedBytes: [UInt8] = []
        if block == "recentKeystroke" {
            // Delivery Input Safety rewrite: Return before the submit, since a
            // prompt acknowledges only keys up to the newest keyboard Return
            // (Codex: `a` = 1, Return = 2 and boundary 2). Passes on base too.
            fixture.codex.sendFromKeyboard([0x61])
            fixture.codex.sendFromKeyboard([0x0d])
            expectedBytes = [0x61, 0x0d]
            let typedAt = try #require(fixture.codex.lastKeystrokeAt)
            // Amendment 1 (D3-A1): a human prompt, since a nudge prompt with
            // no nudge mark live acknowledges nothing.
            try fixture.base.deliver("UserPromptSubmit", from: fixture.codex, prompt: "the human's own prompt")
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .open, "premise: submitted prompt cleared draft")
            try #require(Date().timeIntervalSince(typedAt) < 10, "premise: recent-input guard alone is closed")
        }
        _ = try fixture.queue()
        _ = try #require(fixture.scheduleID())
        if block == "needsYou" {
            try fixture.base.raiseIdleNeedsYou(fixture.codex)
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.needsYou))
        }
        if block == "unsentNudge" {
            let outcome = fixture.workspace.releasePeerMessages(to: fixture.codex.id, inWindow: fixture.base.window)
            try #require(outcome == .released, "premise: manual release remains the guarded PTY action")
            try fixture.base.raiseIdleNeedsYou(fixture.codex)
            fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.codex.id)
            fixture.workspace.selectPane(id: fixture.codex.id)
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.nudgeUnsent))
            expectedBytes = P.nudgeBytes
        }
        await assertNoNativeCall(fixture)
        #expect(try fixture.base.bytes(fixture.codex) == expectedBytes)
    }

    /// Typing and erasing cannot permanently block a native wake.
    /// The quiet-period continuation runs without any new send or hook.
    @Test func erasedInputDefersThenWakesCodex() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        let pane = fixture.codex
        pane.sendFromKeyboard([0x61])
        pane.sendFromKeyboard([0x7f])
        let typedAt = try #require(pane.lastKeystrokeAt)
        try #require(fixture.workspace.peerReleaseGate(paneID: pane.id) == .closed(.possibleDraft))
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue()
        let original = try #require(fixture.scheduleID())
        fixture.workspace.attention.now = { typedAt.addingTimeInterval(9) }
        await assertNoNativeCall(fixture)
        let deferred = try #require(fixture.scheduleID(), "queued work must keep a wake scheduled during the quiet period")
        #expect(deferred != original)
        #expect(fixture.workspace.nudgePendingSince[pane.id] == nil)

        fixture.workspace.attention.now = { typedAt.addingTimeInterval(10) }
        _ = try await fixture.dispatch()
        #expect(fixture.workspace.peerReleaseGate(paneID: pane.id) == .closed(.possibleDraft))
        #expect(try fixture.base.bytes(pane) == [0x61, 0x7f])
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(fixture.scheduleID() == nil)
    }

    /// A restored Codex worker can wake on its authenticated resume hook
    /// before it has completed a turn in the new process.
    @Test(arguments: [false, true])
    func resumedWorkerWakesForQueuedMessages(beforeResume: Bool) async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        let pane = fixture.codex
        let previousGeneration = pane.generation
        let port = try fixture.base.port(pane)
        pane.stop()
        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        try #require(pane.state == .dormant)
        pane.resume()
        try #require(pane.state == .running)
        try #require(pane.generation != previousGeneration)
        try #require(pane.claudeSessionID == fixture.threadID)
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: pane.id, attempt: 2)
        let deliver = try #require(fixture.workspace.attention.onDeliveryRequest)
        func deliverStart(threadID: UUID, source: String) throws {
            let event = HookEvent(hookEventName: "SessionStart", sessionID: threadID,
                                  cwd: pane.identity.folderPath, source: source)
            let body = try JSONEncoder().encode([
                "hook_event_name": "SessionStart",
                "session_id": threadID.uuidString,
                "cwd": pane.identity.folderPath,
                "source": source,
            ])
            let answer = deliver(token, event, body, Date())
            try #require(answer.body != nil, "premise: current token reached the main-session delivery handler")
        }

        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        var message: PeerMessageID?
        if beforeResume { message = try fixture.queue("waiting before the resume hook") }
        #expect(fixture.scheduleID() == nil)
        try deliverStart(threadID: fixture.threadID, source: "startup")
        #expect(fixture.scheduleID() == nil)
        try deliverStart(threadID: UUID(), source: "resume")
        #expect(fixture.scheduleID() == nil)

        try deliverStart(threadID: fixture.threadID, source: "resume")
        if !beforeResume { message = try fixture.queue("waiting after the resume hook") }
        let request = try await fixture.dispatch()
        #expect(request.generation == pane.generation)
        #expect(request.threadID == fixture.threadID)
        let id = try #require(message)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(try fixture.base.bytes(pane).isEmpty)
        #expect(fixture.workspace.peerReleaseGate(paneID: pane.id) == .closed(.noCompletedTurn))
    }

    /// N7: fails if stale/not-ready channel, missing messaging, or the
    /// first-turn barrier is bypassed. A separate current completed permit
    /// reaches the native runner before every refusal setup.
    @Test(arguments: ["listenerStopped", "listenerMoved", "messagingUnavailable", "noCompletedTurn"])
    func n7UnavailableOrStartupPaneRefuses(condition: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make(completedTurn: condition != "noCompletedTurn")
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue()
        if condition == "noCompletedTurn" {
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.noCompletedTurn))
            #expect(fixture.scheduleID() == nil)
        } else {
            _ = try #require(fixture.scheduleID(), "premise: valid pane initially scheduled")
            if condition == "listenerMoved" {
                let oldPort = fixture.codex.messagingPort
                fixture.workspace.attention.retryListener()
                let moved = await StatusLineScriptTests.awaitCondition {
                    if case .ready(let port) = fixture.workspace.attention.listenerState { return port != oldPort }
                    return false
                }
                try #require(moved, "premise: listener now uses a different port")
            } else {
                fixture.workspace.attention.stop()
            }
            if condition == "messagingUnavailable" {
                let port = try fixture.base.port(fixture.codex)
                fixture.codex.stop()
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                fixture.codex.resume()
                try #require(fixture.codex.state == .running)
                guard case .unavailable = fixture.codex.messagingState else {
                    Issue.record("premise: respawn without listener has unavailable messaging")
                    return
                }
                try #require(fixture.codex.claudeSessionID == fixture.threadID)
                try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.messagingUnavailable))
            } else {
                try #require(fixture.workspace.peerReleaseGate(paneID: fixture.codex.id) == .closed(.channelStale))
            }
        }
        await assertNoNativeCall(fixture)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N8 refusal: fails if dispatch uses waiting count captured at send
    /// time after real receive/dismiss/load-expiry removed the queued work.
    @Test(arguments: ["receive", "dismiss", "expired"])
    func n8QueueIsReReadAtContinuation(change: String) async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let id = try fixture.queue()
        _ = try #require(fixture.scheduleID())
        try #require(fixture.workspace.messages.waitingCounts(for: [fixture.codex.id])[fixture.codex.id] == 1)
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
        await assertNoNativeCall(fixture)
    }

    /// N8/S9 permit: fails if native children scale with queued rows rather
    /// than the one pane schedule. Fifty real sends use rate-permitted times.
    @Test func n8FiftyWaitingMessagesProduceOneNativeCall() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let now = Date()
        var ids: [PeerMessageID] = []
        for index in 0..<50 {
            ids.append(try fixture.queue("burst body \(index)", at: now.addingTimeInterval(Double(index) * 20)))
        }
        try #require(fixture.workspace.messages.waitingCounts(for: [fixture.codex.id])[fixture.codex.id] == 50)
        let overflow = try fixture.base.send(from: fixture.base.bert, to: fixture.codex, body: "one too many")
        #expect(overflow.status == "refused")
        #expect(overflow.reason == "recipientQueueFull")
        _ = try await fixture.dispatch()
        #expect(fixture.recorder.requests.count == 1)
        #expect(ids.allSatisfy { fixture.workspace.messages.record($0)?.state == .queued })
    }

    /// N9/S5: fails if a stale continuation removes by PaneID before checking
    /// its UUID. The replacement must remain and subsequently invoke once.
    @Test func n9SupersededScheduleCannotConsumeReplacement() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue()
        let old = try #require(fixture.scheduleID())
        try fixture.base.deliver("Stop", from: fixture.codex)
        let replacement = try #require(fixture.scheduleID())
        try #require(old != replacement, "premise: main Stop replaced the waiting schedule")
        fixture.workspace.runScheduledAutoDeliver(paneID: fixture.codex.id, scheduleID: old)
        #expect(fixture.scheduleID() == replacement)
        #expect(fixture.recorder.requests.isEmpty)
        fixture.workspace.runScheduledAutoDeliver(paneID: fixture.codex.id, scheduleID: replacement)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1)
        #expect(fixture.scheduleID() == nil)
    }

    /// N10/S9: fails if each onQueued replaces the waiting timer or starts
    /// another native child. Independent send IDs prove all three queued.
    @Test func n10BurstPreservesScheduleAndDispatchesOnce() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        let one = try fixture.queue("one")
        let schedule = try #require(fixture.scheduleID())
        let two = try fixture.queue("two")
        #expect(fixture.scheduleID() == schedule)
        let three = try fixture.queue("three")
        #expect(fixture.scheduleID() == schedule)
        try #require(Set([one, two, three]).count == 3)
        try #require(fixture.workspace.messages.waitingCounts(for: [fixture.codex.id])[fixture.codex.id] == 3)
        _ = try await fixture.dispatch()
        #expect(fixture.recorder.requests.count == 1)
    }

    /// N15/S2: fails if same-folder peers share a flight/request or routing
    /// follows the selected pane/name rather than the addressed PaneID.
    @Test func n15SameFolderRenamedRecipientKeepsExactThreadAndContext() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        let second = fixture.workspace.openPane(projectID: nil, folderPath: fixture.codex.identity.folderPath, displayName: "Second", workstreamID: fixture.base.alpha, cli: .codex, select: false)
        let secondThread = try #require(UUID(uuidString: "66666666-6666-4666-8666-666666666666"))
        try fixture.discover(second, threadID: secondThread)
        try #require(second.id != fixture.codex.id)
        try #require(second.identity.folderPath == fixture.codex.identity.folderPath)
        second.displayName = "Renamed second"
        fixture.workspace.selectPane(id: fixture.codex.id)
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue("for renamed second", to: second)
        #expect(fixture.scheduleID() == nil)
        let request = try await fixture.dispatch(second)
        #expect(request.paneID == second.id)
        #expect(request.threadID == secondThread)
        #expect(request.threadID != fixture.threadID)
        let spawn = try #require(try fixture.base.port(second).startedRequests.first)
        #expect(request.context.workingDirectory == spawn.workingDirectory)
        #expect(request.context.executablePath == spawn.executablePath)
        #expect(request.context.environment == (try fixture.expectedEnvironment(second)))
        #expect(try fixture.base.bytes(second).isEmpty)
        #expect(try fixture.base.bytes(fixture.codex).isEmpty)
    }

    /// N18: fails if native dispatch captures Claude/shell/API runtime cases
    /// or Claude loses its fixed nudge and separately gated CR behavior.
    @Test func n18ClaudePTYAndUnsupportedRuntimeBehaviorRemain() async throws {
        try await matchingPermit()
        let fixture = try await F.make()
        defer { fixture.stop() }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.base.queue(from: fixture.base.alice, to: fixture.base.bert, body: "Claude still uses fixed nudge")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.base.bert.id)
        #expect(try fixture.base.bytes(fixture.base.bert) == P.nudgeBytes)
        fixture.workspace.performPendingReleaseReturnForTesting(paneID: fixture.base.bert.id)
        #expect(try fixture.base.bytes(fixture.base.bert) == P.nudgeBytes + [0x0d])
        let shell = fixture.workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Shell", workstreamID: fixture.base.alpha, cli: .shell, select: false)
        try #require(shell.state == .running)
        let refused = try fixture.base.send(from: fixture.base.alice, to: shell, body: "unsupported")
        #expect(refused.status == "refused")
        #expect(refused.reason == "unsupportedRecipient")
        #expect(!fixture.workspace.autoDeliverPeerMessagesIsOffered(paneID: shell.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: shell.id)
        #expect(try fixture.base.bytes(shell).isEmpty)
        // A restored API pane is the real nonterminal runtime even without
        // provider configuration; it is not an absent/unknown pane control.
        let seed = FakeWorkstreamStore()
        let stream = try seed.createWorkstream(name: "API")
        let pane = PaneRecord(workstreamId: stream.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "API", cli: .claude, kind: .apiChat, ordinal: 0)
        _ = try seed.insertPane(pane)
        let apiRecorder = F.Recorder()
        let apiStore = FakeAPIChatStore(pane: APIChatPaneRecord(paneId: pane.id, providerId: nil, model: "fixture-model"))
        let apiWorkspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: seed,
            portFactory: { FakeChildProcessPort() }, locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(), spawnPermittedOverride: true,
            windowStore: FakeWindowStore(), apiChatStore: apiStore,
            attentionNotifier: FakeAttentionNotifier(), peerMessageStore: InMemoryPeerMessageStore(),
            codexPeerQueueRunner: { await apiRecorder.run($0) }
        )
        apiWorkspace.loadPersistedState()
        guard case .apiChat? = apiWorkspace.runtime(id: pane.id) else {
            Issue.record("premise: restored API runtime is a real API chat")
            return
        }
        #expect(!apiWorkspace.autoDeliverPeerMessagesIsOffered(paneID: pane.id))
        apiWorkspace.setAutoDeliverPeerMessagesDefault(true)
        apiWorkspace.performScheduledAutoDeliverForTesting(paneID: pane.id)
        #expect(apiRecorder.requests.isEmpty)
        #expect(fixture.recorder.requests.isEmpty)
    }
}
