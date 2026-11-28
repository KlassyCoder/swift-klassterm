import Foundation
import GRDB
import Testing
@testable import Flightdeck

@MainActor
@Suite("Weekly usage prompt delivery authority")
struct WeeklyUsagePromptDeliveryTests {
    private typealias F = WeeklyUsagePipelineFixture

    /// Finding 1. Mutant: remove mirrorDeliveredWeeklyUsagePrompts(changed)
    /// from MessageCenter.commitScheduledTransition, or publish cleanup before
    /// store.update succeeds. Literal discriminators: .none and no indexed pane
    /// immediately after .delivered/.deliveredToSubagent; failed UPDATE retains
    /// the exact offered UUID and consent until explicit load recovery.
    @Test(arguments: ["hook", "tool", "subagent"], [false, true])
    func oneShotReceiptUpdatesDurableConsentAndLiveSourceIndex(receipt: String, fails: Bool) async throws {
        let f = try await F.make()
        defer { f.stop() }
        let (saved, message) = try f.arm(remove: true)
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(admitted.boundMessageID == message.id && admitted.firedCycle == 0 && admitted.cycle == 0)
        try #require(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .fired(record: admitted, waitingState: .queued))
        try #require(f.center.usagePromptPaneIDs(for: f.source).contains(f.session.id))
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: f.session.id, attempt: 1)
        try #require(f.workspace.attention.authorizedLivePane(token: token, at: f.clock.current)?.id == f.session.id)
        let toolID = "weekly-one-shot-receipt"
        if receipt == "hook" {
            let answer = try f.base.deliver("UserPromptSubmit", from: f.session,
                prompt: PromptScheduleDeliveryFixture.nudge(message.id), acceptedAt: f.clock.current)
            try #require(answer.offered == [message.id])
            try #require(try PromptScheduleDeliveryFixture.context(answer).contains(saved.definition.body))
        } else {
            let request = #"{"jsonrpc":"2.0","id":71,"method":"tools/call","params":{"name":"receive_messages","arguments":{},"_meta":{"claudecode/toolUseId":"weekly-one-shot-receipt"}}}"#
            let response = f.base.router.handle(callerPane: f.session.id, callerToken: token,
                body: Data(request.utf8), at: f.clock.current)
            try #require(response.status == 200)
            let body = try #require(response.body)
            try #require(response.offered == [message.id])
            try #require(String(decoding: body, as: UTF8.self).contains(saved.definition.body))
        }
        let offered = try f.disk(message.id)
        try #require(offered.state == .offered && f.center.record(message.id) == offered)
        try #require(offered.offeredVia == (receipt == "hook" ? .hook : .tool))
        try #require(offered.toolUseID == (receipt == "hook" ? nil : toolID))
        try #require(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .fired(record: admitted, waitingState: .offered))

        func confirm(toolUseID: String = "weekly-one-shot-receipt") throws {
            if receipt == "hook" {
                try f.base.deliver("Stop", from: f.session, acceptedAt: f.clock.current)
            } else {
                let sessionID = try #require(f.session.claudeSessionID)
                var object = ["hook_event_name": "PostToolUse", "session_id": sessionID.uuidString,
                    "cwd": f.session.identity.folderPath, "tool_use_id": toolUseID]
                if receipt == "subagent" { object["agent_id"] = "weekly-receipt-subagent" }
                let body = try JSONEncoder().encode(object)
                let event = try #require(HookEvent.decode(body))
                let handler = try #require(f.workspace.attention.onDeliveryRequest)
                _ = handler(token, event, body, f.clock.current)
            }
        }
        if receipt != "hook" {
            try confirm(toolUseID: "different-tool-call")
            try #require(try f.disk(message.id) == offered, "a different PostToolUse must not confirm this scoped tool offer")
        }
        if fails {
            try await f.world.database.queue.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER fail_weekly_receipt BEFORE UPDATE ON peerMessage
                    WHEN OLD.id = '\(message.id.rawValue.uuidString.lowercased())'
                      AND NEW.state IN ('delivered', 'deliveredToSubagent')
                    BEGIN SELECT RAISE(ABORT, 'injected weekly receipt failure'); END;
                    """)
            }
        }
        try confirm()
        if fails {
            #expect(try f.disk(message.id) == offered && f.center.record(message.id) == offered)
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [admitted])
            #expect(f.center.usagePromptPaneIDs(for: f.source).contains(f.session.id))
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .unavailable(.persistenceFailed))
            try await f.world.database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_weekly_receipt") }
            try confirm()
            f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
            #expect(try f.disk(message.id) == offered && f.center.record(message.id) == offered)
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [admitted])
            #expect(f.center.usagePromptPaneIDs(for: f.source).contains(f.session.id))
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .unavailable(.persistenceFailed))
            f.center.load(now: f.clock.current)
            #expect(try f.disk(message.id).state == .unconfirmed)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .fired(record: admitted, waitingState: .unconfirmed))
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [admitted])
            #expect(f.center.usagePromptPaneIDs(for: f.source).contains(f.session.id))
        } else {
            let delivered = try f.disk(message.id)
            #expect(delivered.state == (receipt == "subagent" ? .deliveredToSubagent : .delivered))
            #expect(delivered.terminalAt == f.clock.current && f.center.record(message.id) == delivered)
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers().isEmpty)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .none)
            #expect(!f.center.usagePromptPaneIDs(for: f.source).contains(f.session.id))
        }
        #expect(try f.rows().map(\.id) == [message.id])
    }

    /// Finding 4 / B5. Mutant: scheduledOwnershipIsValid's .unavailable
    /// returns false instead of nil. Literal discriminator: .offered (same
    /// complete row) plus .unavailable(.persistenceFailed), versus .dismissed
    /// for proven revocation and .queued for a compatible configured source.
    @Test(arguments: ["compatible", "unavailable", "revoked"])
    func heldHTTPWriteFailureDistinguishesUnknownOwnershipFromRevocation(ownership: String) async throws {
        let environment = FakeEnvironmentVariableStore()
        let f = try await F.make(environmentStore: environment,
            claudeConfigDir: PerWindowWorkspaceFixture.makeTempDirectory())
        defer { f.stop() }
        let (saved, message) = try f.arm()
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        let configured = try #require(environment.rows.first { $0.name == "CLAUDE_CONFIG_DIR" })
        let request = try f.request(message.id)
        await f.writer.waitForWrite()
        let bytes = try #require(f.writer.bytes)
        try #require(String(decoding: bytes, as: UTF8.self).contains(saved.definition.body))
        let offered = try f.disk(message.id)
        try #require(offered.id == message.id && offered.state == .offered && offered.offeredVia == .hook)
        try #require(f.center.record(message.id) == offered && f.writer.completions == 0)
        if ownership == "unavailable" {
            environment.loadError = FakeEnvironmentStoreError(operation: "held weekly ownership read")
            f.workspace.environment.load()
            try #require(f.workspace.environment.loadFailure != nil && f.workspace.environment.variables.isEmpty)
            try #require(environment.row(id: configured.id) == configured, "read failure leaves the actual configuration intact")
        } else if ownership == "revoked" {
            try f.driftSource()
        }
        let disposition: WeeklyUsagePromptSourceDisposition = ownership == "unavailable" ? .unavailable : (ownership == "revoked" ? .revoked : .compatible)
        try #require(f.center.weeklyUsageSourceDisposition(paneID: f.session.id, source: f.source) == disposition)
        try #require(try f.disk(message.id) == offered && f.center.record(message.id) == offered)
        try f.writer.fail()
        _ = await request.value
        #expect(f.writer.completions == 1)
        let after = try f.disk(message.id)
        #expect(after.state == (ownership == "unavailable" ? .offered : (ownership == "revoked" ? .dismissed : .queued)))
        #expect(f.center.record(message.id) == after)
        #expect(try f.rows().map(\.id) == [message.id])
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [admitted])
        #expect(f.center.usagePromptPaneIDs(for: f.source).contains(f.session.id))
        if ownership == "unavailable" {
            #expect(after == offered, "unknown ownership preserves every field of the exact exposed UUID")
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .unavailable(.persistenceFailed))
            environment.loadError = nil
            f.workspace.environment.load()
            try #require(f.workspace.environment.loadFailure == nil && f.workspace.environment.variables.contains(configured))
            f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
            try f.base.deliver("Stop", from: f.session, acceptedAt: f.clock.current)
            #expect(try f.disk(message.id) == offered && f.center.record(message.id) == offered)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .unavailable(.persistenceFailed))
            f.center.load(now: f.clock.current)
            #expect(try f.disk(message.id).state == .unconfirmed)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .fired(record: admitted, waitingState: .unconfirmed))
        } else {
            #expect(!f.center.scheduledTransitionPaused)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .fired(record: admitted, waitingState: after.state))
        }
    }

    /// Paired permit enters each CLI's real dispatch, with peer preference off.
    private func permit(_ cli: CLIKind) async throws {
        let f = try await F.make(cli: cli)
        defer { f.stop() }
        let (record, message) = try f.arm()
        let reason = PeerWakeReason.scheduledPrompt(messageID: message.id, scheduleID: record.id, revision: 1)
        try #require(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        if cli == .codex {
            let task = try f.reserveNative()
            let request = try #require(await f.runner.entered(task: task))
            try #require(request.wakeReason == reason)
            f.runner.finish(.queued(hasWarnings: false)); await task.value
            let bytes = try f.base.bytes(f.session)
            try #require(f.runner.requests.count == 1 && bytes.isEmpty)
        } else {
            f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
            let pending = try #require(f.workspace.pendingReleaseReturns[f.session.id])
            let entry = try #require(await f.sleeper.entered(after: 0, task: pending.task, purpose: .returnKey))
            try #require(pending.wakeReason == reason)
            f.sleeper.release(entry); await pending.task.value
            try #require(f.base.bytes(f.session) == Array(PromptScheduleDeliveryFixture.nudge(message.id).utf8) + [13])
        }
        try #require(f.disk(message.id).state == .queued)
    }

    /// D1. Falsifier: consult peer auto-deliver preference for usage, offer
    /// neighboring consent, or send the saved body through the transport.
    @Test(arguments: [CLIKind.claude, .codex])
    func usageConsentHasItsOwnWakeAndContext(cli: CLIKind) async throws {
        try await permit(cli)
        let f = try await F.make(cli: cli)
        defer { f.stop() }
        let (saved, message) = try f.arm()
        let ordinary = try f.base.queue(from: f.base.alice, to: f.session, body: "ordinary neighbor", at: f.clock.current)
        let interval = try f.center.savePromptSchedule(paneID: f.session.id, expected: nil,
            draft: PromptScheduleStoreFixture.draft(body: "independent interval", start: f.clock.current), at: f.clock.current).get()
        let intervalID = try #require(try f.center.admitScheduledPrompt(paneID: f.session.id,
            expected: PromptScheduleStoreFixture.version(interval), directory: f.workspace, at: f.clock.current).get())
        try #require(interval.id != saved.id && intervalID != message.id && ordinary != message.id)
        try #require(!f.center.autoDeliverWhenIdle(paneID: f.session.id))
        let answer = try f.base.deliver("UserPromptSubmit", from: f.session,
            prompt: PromptScheduleDeliveryFixture.nudge(message.id), acceptedAt: f.clock.current)
        #expect(answer.offered == [message.id])
        let context = try PromptScheduleDeliveryFixture.context(answer)
        #expect(context.contains(saved.definition.body))
        #expect(!context.contains("ordinary neighbor") && !context.contains("independent interval"))
        #expect(try f.disk(ordinary).state == .queued && f.disk(intervalID).state == .queued)
        #expect(try f.base.bytes(f.session).isEmpty)
    }

    /// D2. Falsifier: accept saved A merely because the configured B has
    /// fresh usage; omit the source check from offer or wake authority.
    @Test(arguments: [CLIKind.claude, .codex])
    func changedSourceBlocksAdmissionOfferAndWake(cli: CLIKind) async throws {
        try await permit(cli)
        let f = try await F.make(cli: cli)
        defer { f.stop() }
        let (saved, message) = try f.arm()
        let reason = PeerWakeReason.scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: 1)
        try #require(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        try f.driftSource()
        #expect(!f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        let answer = try f.base.deliver("UserPromptSubmit", from: f.session,
            prompt: PromptScheduleDeliveryFixture.nudge(message.id), acceptedAt: f.clock.current)
        #expect(answer.offered.isEmpty && answer.body == nil)
        f.runner.holdFirst = false
        f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
        await f.workspace.awaitCodexPeerQueueForTesting(paneID: f.session.id)
        #expect(try f.runner.requests.isEmpty && f.base.bytes(f.session).isEmpty)
        #expect(try f.disk(message.id).state == .dismissed)
        // Restoring the confirmed public source and a genuinely newer week
        // is a permit through the same workspace/source resolver.
        let variableName = cli == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"
        let variable = try #require(f.workspace.environment.variables.first { $0.name == variableName })
        f.workspace.environment.delete(id: variable.id)
        if case .codex(let root) = f.source {
            try #require(f.workspace.environment.add(name: "CODEX_HOME", value: (root as NSString).deletingLastPathComponent, isSecure: false, projectID: nil) == nil)
        }
        f.clock.current = f.clock.current.addingTimeInterval(20)
        _ = try f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: f.evidence(used: 0), directory: f.workspace, admissionAllowed: true, at: f.clock.current).get()
        f.clock.current = f.clock.current.addingTimeInterval(20)
        let replacement = try #require(try f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: f.evidence(), directory: f.workspace, admissionAllowed: true, at: f.clock.current).get())
        #expect(replacement != message.id)
        #expect(f.center.automaticWakeReason(paneID: f.session.id, at: f.clock.current) == .scheduledPrompt(messageID: replacement, scheduleID: saved.id, revision: 1))
    }

    /// S8/D1/D3. Falsifier: retain a one-shot queued row through reset,
    /// report its retained consent as Armed, or authorize its stale UUID for
    /// automatic transport/context; unchanged consent is the paired permit.
    @Test(arguments: [CLIKind.claude, .codex], [false, true])
    func automaticRemovalQueuedResetClosesWakeAndContext(cli: CLIKind, reset: Bool) async throws {
        let f = try await F.make(cli: cli)
        defer { f.stop() }
        let saved = try f.saved(remove: true)
        let initial = f.evidence(used: 99)
        let result = f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: initial,
            directory: f.workspace, admissionAllowed: true, at: f.clock.current)
        #expect(result.map { $0 != nil } == .success(true))
        let id = try #require(try result.get())
        let message = try f.disk(id)
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(admitted.cycle == 0 && admitted.firedCycle == 0 && admitted.boundMessageID == id)
        try #require(message.state == .queued && message.occurrenceIndex == 0 && f.center.record(id) == message)
        try #require(try f.rows().map(\.id) == [id])
        let reason = PeerWakeReason.scheduledPrompt(messageID: id, scheduleID: saved.id, revision: saved.revision)
        try #require(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        try #require(f.center.automaticWakeReason(paneID: f.session.id, at: f.clock.current) == reason)
        if reset {
            f.clock.current = f.clock.current.addingTimeInterval(1)
            let newer = WeeklyUsageEvidence(source: f.source, usedPercent: 96, resetsAt: initial.resetsAt,
                observedAt: f.clock.current, provenanceID: initial.provenanceID, after: initial.after)
            // Same deadline and provenance; remaining increases from 1 to 4.
            let reevaluated = try f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: newer,
                directory: f.workspace, admissionAllowed: true, at: f.clock.current).get()
            #expect(reevaluated == nil)
            let current = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
            #expect(current.cycle == 1 && current.lastEvidence == newer)
            #expect(current.firedCycle == 0 && current.boundMessageID == id && current.revision == saved.revision)
            #expect(try f.disk(id).state == .dismissed && f.disk(id).terminalAt == f.clock.current)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .fired(record: current, waitingState: .dismissed))
            #expect(f.center.automaticWakeReason(paneID: f.session.id, at: f.clock.current) == nil)
            #expect(!f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
            f.runner.holdFirst = false
            f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
            await f.workspace.awaitCodexPeerQueueForTesting(paneID: f.session.id)
            #expect(f.runner.requests.isEmpty && f.workspace.pendingReleaseReturns[f.session.id] == nil)
            #expect(try f.base.bytes(f.session).isEmpty)
        } else {
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .fired(record: admitted, waitingState: .queued))
            if cli == .codex {
                let task = try f.reserveNative()
                let request = try #require(await f.runner.entered(task: task))
                #expect(request.wakeReason == reason)
                f.runner.finish(.queued(hasWarnings: false)); await task.value
                #expect(try f.runner.requests.count == 1 && f.base.bytes(f.session).isEmpty)
            } else {
                f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
                let pending = try #require(f.workspace.pendingReleaseReturns[f.session.id])
                let entry = try #require(await f.sleeper.entered(after: 0, task: pending.task, purpose: .returnKey))
                #expect(pending.wakeReason == reason)
                f.sleeper.release(entry); await pending.task.value
                #expect(try f.base.bytes(f.session) == Array(PromptScheduleDeliveryFixture.nudge(id).utf8) + [13])
            }
            #expect(try f.disk(id).state == .queued)
            #expect(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        }
        let answer = try f.base.deliver("UserPromptSubmit", from: f.session,
            prompt: PromptScheduleDeliveryFixture.nudge(id), acceptedAt: f.clock.current)
        #expect(answer.offered == (reset ? [] : [id]))
        if reset { #expect(answer.body == nil) }
        else { #expect(try PromptScheduleDeliveryFixture.context(answer).contains(saved.definition.body)) }
        #expect(try f.rows().map(\.id) == [id], "reset cannot create a replacement occurrence")
        try f.remove(saved)
    }

    /// D3. Falsifier: trust the nudge's original consent after its actual
    /// Return sleeper resumes following removal, source drift or weekly reset.
    @Test(arguments: ["unchanged", "remove", "source", "reset"])
    func heldClaudeReturnRechecksExactUsageAuthority(change: String) async throws {
        try await permit(.claude)
        let f = try await F.make()
        defer { f.stop() }
        let (saved, message) = try f.arm()
        f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
        let pending = try #require(f.workspace.pendingReleaseReturns[f.session.id])
        try #require(pending.wakeReason == .scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: 1))
        let entry = try #require(await f.sleeper.entered(after: 0, task: pending.task, purpose: .returnKey))
        let before = try f.base.bytes(f.session)
        try #require(before == Array(PromptScheduleDeliveryFixture.nudge(message.id).utf8))
        switch change {
        case "remove": try f.remove(saved)
        case "source": try f.driftSource()
        case "reset":
            f.clock.current = f.clock.current.addingTimeInterval(20)
            _ = try f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: f.evidence(used: 0), directory: f.workspace, admissionAllowed: true, at: f.clock.current).get()
            try #require(try f.disk(message.id).state == .dismissed)
        default: break
        }
        f.sleeper.release(entry); await pending.task.value
        #expect(try f.base.bytes(f.session) == before + (change == "unchanged" ? [13] : []))
        let answer = try f.base.deliver("UserPromptSubmit", from: f.session,
            prompt: PromptScheduleDeliveryFixture.nudge(message.id), acceptedAt: f.clock.current)
        #expect(answer.offered == (change == "unchanged" ? [message.id] : []))
    }

    /// D4. Falsifier: enter the native runner using captured consent or
    /// generation after revocation between synchronous reservation and actor hop.
    @Test(arguments: ["unchanged", "remove", "source", "generation"])
    func heldNativeReservationRechecksAfterHop(change: String) async throws {
        try await permit(.codex)
        let f = try await F.make(cli: .codex)
        defer { f.stop() }
        let (saved, message) = try f.arm()
        let original = try #require(f.session.codexPeerQueueRequest())
        f.runner.holdFirst = change == "unchanged"
        let task = try f.reserveNative()
        try #require(f.runner.requests.isEmpty)
        var restart: Task<Void, Never>?
        switch change {
        case "remove": try f.remove(saved)
        case "source": try f.driftSource()
        case "generation":
            f.session.restart()
            let port = try f.base.port(f.session)
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            restart = try #require(f.session.restartTaskForTesting)
            try #require(f.session.codexPeerQueueRequest() == nil)
        default: break
        }
        try #require(f.runner.requests.isEmpty, "premise: all revocations preceded the actor hop")
        if change == "unchanged" {
            let request = try #require(await f.runner.entered(task: task))
            #expect(request.context == original.context)
            #expect(request.wakeReason == .scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: 1))
            f.runner.finish(.queued(hasWarnings: false))
        }
        await task.value
        if let restart { await restart.value; try #require(f.session.generation > original.generation) }
        #expect(f.runner.requests.count == (change == "unchanged" ? 1 : 0))
        #expect(try f.base.bytes(f.session).isEmpty)
    }

    /// D5. Falsifier: drop a canceled child slot before actual settlement,
    /// fall back to PTY, leak prompt body in argv, or equate queue exit with receipt.
    @Test(arguments: [false, true])
    func nativeFlightOwnsSlotUntilChildSettles(remove: Bool) async throws {
        let f = try await F.make(cli: .codex)
        defer { f.stop() }
        let (saved, message) = try f.arm(remove: true)
        let task = try f.reserveNative()
        let request = try #require(await f.runner.entered(task: task))
        let flight = try #require(f.workspace.codexPeerQueueFlights[f.session.id])
        try #require(!f.runner.held.returned && f.runner.requests.count == 1)
        let invocation = CodexPeerQueueTransport.invocation(for: request)
        #expect(invocation.arguments == ["queue", "--thread", request.threadID.uuidString, "--message", PromptScheduleDeliveryFixture.nudge(message.id), "--resume"])
        #expect(!invocation.arguments.contains(saved.definition.body))
        if remove {
            try f.remove(saved)
            #expect(task.isCancelled && f.runner.held.cancellationCount == 1)
        }
        #expect(f.workspace.codexPeerQueueFlights[f.session.id]?.id == flight.id)
        f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
        #expect(f.runner.requests.count == 1 && !f.runner.held.returned)
        f.runner.finish(remove ? .cancelled : .queued(hasWarnings: false)); await task.value
        #expect(f.workspace.codexPeerQueueFlights[f.session.id] == nil)
        #expect(try f.base.bytes(f.session).isEmpty)
        #expect(try f.disk(message.id).state == (remove ? .dismissed : .queued))
        if !remove {
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers().contains { $0.id == saved.id })
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) != .none)
        }
    }

    /// D6. Falsifier: recover only interval consent, requeue an old usage
    /// cycle after reset/removal, or dismiss current consent on writer failure.
    @Test(arguments: ["current", "remove", "reset", "source"])
    func actualHeldResponseFailureUsesCurrentUsageConsent(change: String) async throws {
        let f = try await F.make()
        defer { f.stop() }
        let (saved, message) = try f.arm()
        let request = try f.request(message.id)
        await f.writer.waitForWrite()
        let bytes = try #require(f.writer.bytes, "the actual listener writer must hold the offered context")
        try #require(String(decoding: bytes, as: UTF8.self).contains(saved.definition.body))
        let offered = try f.disk(message.id)
        try #require(offered.state == .offered && f.center.record(message.id) == offered)
        if change == "remove" { try f.remove(saved) }
        if change == "source" { try f.driftSource() }
        if change == "reset" {
            f.clock.current = f.clock.current.addingTimeInterval(20)
            _ = try f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: f.evidence(used: 0), directory: f.workspace, admissionAllowed: true, at: f.clock.current).get()
            try #require(try f.disk(message.id) == offered, "offered content remains exposed until its writer settles")
            let current = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
            try #require(current.cycle == 1 && current.firedCycle == 0)
        }
        try f.writer.fail(); _ = await request.value
        #expect(f.writer.completions == 1)
        let after = try f.disk(message.id)
        #expect(after.state == (change == "current" ? .queued : .dismissed))
        #expect(f.center.record(message.id) == after)
        let target = try #require(f.workspace.peerDeliveryTarget(for: f.session.id))
        let retry = f.center.receiveTrackingOffers(token: .mint(), pane: target, toolUseID: "weekly-retry", at: f.clock.current)
        #expect(retry.offered == (change == "current" ? [message.id] : []))
        if change == "current" { #expect(retry.text?.contains(saved.definition.body) == true) }
    }

    /// D6T. Falsifier: use exposure readiness to dismiss an owned occurrence
    /// after its actual HTTP writer fails; requeue revoked or expired offers.
    @Test(arguments: ["current", "channel-unavailable", "remove", "reset", "source", "expired"])
    func actualHeldResponseFailureRetainsOwnedOccurrenceWhileChannelIsUnavailable(change: String) async throws {
        let f = try await F.make()
        defer { f.stop() }
        f.clock.current = Date(timeIntervalSince1970: floor(f.clock.current.timeIntervalSince1970))
        let (saved, message) = try f.arm()
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(admitted.cycle == 0 && admitted.firedCycle == 0 && admitted.boundMessageID == message.id)
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: f.session.id, attempt: 1)
        try #require(f.workspace.attention.authorizedLivePane(token: token, at: f.clock.current)?.id == f.session.id)
        let request = try f.request(message.id)
        await f.writer.waitForWrite()
        let bytes = try #require(f.writer.bytes, "the real authenticated /deliver writer must hold this occurrence's body")
        try #require(String(decoding: bytes, as: UTF8.self).contains(saved.definition.body))
        let offered = try f.disk(message.id)
        try #require(offered.id == message.id && offered.state == .offered && offered.offeredVia == .hook)
        try #require(offered.offeredAt == f.clock.current && f.center.record(message.id) == offered)
        try #require(f.writer.completions == 0)
        if change == "channel-unavailable" {
            f.workspace.attention.stop()
            try #require(!f.workspace.peerChannelIsCurrent(f.session))
            try #require(f.workspace.attention.authorizedLivePane(token: token, at: f.clock.current)?.id == f.session.id,
                "listener closure retains the authenticated spawn's ownership")
        }
        if change == "remove" { try f.remove(saved) }
        if change == "source" { try f.driftSource() }
        if change == "reset" {
            let baseline = try #require(admitted.lastEvidence)
            f.clock.current = f.clock.current.addingTimeInterval(20)
            let reset = WeeklyUsageEvidence(source: f.source, usedPercent: 0, resetsAt: baseline.resetsAt,
                observedAt: f.clock.current, provenanceID: baseline.provenanceID, after: baseline.after)
            _ = try f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: reset,
                directory: f.workspace, admissionAllowed: true, at: f.clock.current).get()
            let advanced = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
            try #require(advanced.cycle == 1 && advanced.firedCycle == 0 && advanced.boundMessageID == message.id)
        }
        if change == "expired" { f.clock.current = try #require(message.expiresAt) }
        try #require(try f.disk(message.id) == offered && f.center.record(message.id) == offered,
            "the offered premise must survive the gate change before the retained completion fails")
        try f.writer.fail()
        _ = await request.value
        #expect(f.writer.completions == 1)
        let after = try f.disk(message.id)
        let retainsOwnership = change == "current" || change == "channel-unavailable"
        let expected: PeerMessageState = retainsOwnership ? .queued : (change == "expired" ? .expired : .dismissed)
        #expect(after.state == expected, "temporary channel closure must requeue the same owned UUID")
        #expect(f.center.record(message.id) == after)
        #expect(try f.rows().map(\.id) == [message.id])
        if retainsOwnership {
            #expect(after.offeredAt == nil && after.offeredVia == nil && after.toolUseID == nil && after.terminalAt == nil)
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id } == admitted)
        }
        let reason = PeerWakeReason.scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: saved.revision)
        #expect(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current) == (change == "current"))
        let target = try #require(f.workspace.peerDeliveryTarget(for: f.session.id))
        let retry = f.center.receiveTrackingOffers(token: .mint(), pane: target, toolUseID: "held-writer-retry", at: f.clock.current)
        #expect(retry.offered == (change == "current" ? [message.id] : []))
        if change == "current" { #expect(retry.text?.contains(saved.definition.body) == true) }
        if change == "channel-unavailable" {
            #expect(f.center.automaticWakeReason(paneID: f.session.id, at: f.clock.current) == nil)
            f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
            #expect(try f.base.bytes(f.session).isEmpty && f.runner.requests.isEmpty)
            #expect(try f.disk(message.id).state == .queued)
        }
    }

    /// D7. Falsifier: publish a failed transition, clear uncertainty on an
    /// automatic callback, or reload by retiring an unrelated token's live offer.
    @Test(arguments: [false, true])
    func failedTransitionStaysPausedUntilExplicitRecovery(fails: Bool) async throws {
        let f = try await F.make()
        defer { f.stop() }
        let (_, message) = try f.arm()
        let other = try f.base.queue(from: f.base.alice, to: f.base.bert, body: "unrelated live offer", at: f.clock.current)
        let otherAnswer = try f.base.deliver("UserPromptSubmit", from: f.base.bert, acceptedAt: f.clock.current)
        try #require(otherAnswer.offered == [other])
        let live = try f.disk(other)
        try #require(live.state == .offered)
        let answer = try f.base.deliver("UserPromptSubmit", from: f.session,
            prompt: PromptScheduleDeliveryFixture.nudge(message.id), acceptedAt: f.clock.current)
        try #require(answer.offered == [message.id])
        let offered = try f.disk(message.id)
        try #require(offered.state == .offered)
        if fails {
            try await f.world.database.queue.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER fail_weekly_response BEFORE UPDATE ON peerMessage
                    WHEN OLD.id = '\(message.id.rawValue.uuidString.lowercased())' AND NEW.state = 'queued'
                    BEGIN SELECT RAISE(ABORT, 'injected weekly response failure'); END;
                    """)
            }
        }
        f.center.noteResponseSendFailed([message.id], at: f.clock.current)
        if fails {
            #expect(try f.disk(message.id) == offered && f.center.record(message.id) == offered)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .unavailable(.persistenceFailed))
            try await f.world.database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_weekly_response") }
            try f.post(week: 96)
            f.workspace.reconcilePromptScheduleTimers()
            try f.base.deliver("Stop", from: f.session, acceptedAt: f.clock.current)
            #expect(try f.disk(message.id) == offered)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) == .unavailable(.persistenceFailed))
            f.center.load(now: f.clock.current)
            #expect(try f.disk(message.id).state == .unconfirmed)
            #expect(f.center.weeklyUsagePromptStatus(paneID: f.session.id, at: f.clock.current) != .unavailable(.persistenceFailed))
        } else {
            #expect(try f.disk(message.id).state == .queued)
        }
        #expect(try f.disk(other) == live && f.center.record(other) == live)
        try f.base.deliver("Stop", from: f.base.bert, acceptedAt: f.clock.current)
        #expect(try f.disk(other).state == .delivered, "unrelated offer ownership survives explicit recovery")
    }

    /// S5 delivery composition. Falsifier: ignore the immutable occurrence
    /// deadline in hook offer or wake authority while consent remains present.
    @Test(arguments: ["known-week-reset", "seven-day-fallback"])
    func occurrenceDeadlineClosesRealContextAndWake(shape: String) async throws {
        let f = try await F.make()
        defer { f.stop() }
        let saved = try f.saved()
        let reset = shape == "known-week-reset" ? f.clock.current.addingTimeInterval(1_000) : nil
        let evidence = WeeklyUsageEvidence(source: f.source, usedPercent: 95, resetsAt: reset,
            observedAt: f.clock.current, provenanceID: "deadline-test-digest", after: nil)
        let result = f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id, evidence: evidence, directory: f.workspace, admissionAllowed: true, at: f.clock.current)
        #expect(result.map { $0 != nil } == .success(true))
        let id = try #require(try result.get())
        let queued = try f.disk(id)
        let deadline = try #require(queued.expiresAt)
        // 7 * 24 * 60 * 60 = 604800, independent of the production limit.
        try #require(deadline == f.clock.current.addingTimeInterval(shape == "known-week-reset" ? 1_000 : 604_800))
        let reason = PeerWakeReason.scheduledPrompt(messageID: id, scheduleID: saved.id, revision: 1)
        try #require(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        let allowed = try f.base.deliver("UserPromptSubmit", from: f.session,
            prompt: PromptScheduleDeliveryFixture.nudge(id), acceptedAt: f.clock.current)
        try #require(allowed.offered == [id])
        try #require(try PromptScheduleDeliveryFixture.context(allowed).contains(saved.definition.body))
        f.center.noteResponseSendFailed([id], at: f.clock.current)
        try #require(try f.disk(id).state == .queued)
        f.clock.current = deadline
        #expect(!f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        let refused = try f.base.deliver("UserPromptSubmit", from: f.session,
            prompt: PromptScheduleDeliveryFixture.nudge(id), acceptedAt: f.clock.current)
        #expect(refused.offered.isEmpty && refused.body == nil)
        f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
        #expect(try f.base.bytes(f.session).isEmpty)
        let persisted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        #expect(persisted.firedCycle == 0, "expiry cannot restore this cycle's admission authority")
    }
}
