import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("User prompt schedule workspace ownership")
struct PromptScheduleWorkspaceTests {
    private typealias F = PromptScheduleFixture

    /// An independent eligible control also guards every negative fixture.
    private func permit(_ cli: CLIKind) async throws {
        let fixture = try await F.make(cli: cli)
        defer { fixture.stop() }
        let schedule = try fixture.arm()
        let id = try await fixture.due()
        try #require(fixture.store.admissionCount == 1)
        try #require(fixture.workspace.messages.record(id)?.origin == .scheduledPrompt)
        try #require(!fixture.workspace.messages.autoDeliverMayNudge(paneID: fixture.session.id))
        _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id), "scheduled consent must reserve a default-off wake")
        if cli == .codex {
            let task = try fixture.reserveNative()
            let entered = await fixture.runner.entered(task: task)
            let request = try #require(entered, "eligible scheduled Codex task must enter its native runner")
            try #require(request.wakeReason == .scheduledPrompt(messageID: id, scheduleID: schedule.id, revision: schedule.revision))
            let port = try fixture.base.port(fixture.session)
            let spawn = try #require(port.startedRequests.last)
            let environment = try fixture.expectedEnvironment()
            try #require(request.context.executablePath == spawn.executablePath)
            try #require(request.context.workingDirectory == spawn.workingDirectory)
            try #require(request.context.environment == environment)
            let invocation = CodexPeerQueueTransport.invocation(for: request)
            try #require(invocation.arguments == ["queue", "--thread", request.threadID.uuidString,
                "--message", PromptScheduleDeliveryFixture.nudge(id), "--resume"])
            try #require(invocation.environment == environment)
            try #require(invocation.workingDirectory?.path == spawn.workingDirectory)
            fixture.runner.finish(.queued(hasWarnings: false))
            await task.value
            try #require(try fixture.base.bytes(fixture.session).isEmpty)
        } else {
            fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
            let expected = Array(PromptScheduleDeliveryFixture.nudge(id).utf8)
            try #require(try fixture.base.bytes(fixture.session) == expected, "eligible scheduled Claude wake must write only the fixed occurrence nudge")
            try #require(fixture.workspace.pendingReleaseReturns[fixture.session.id] != nil)
        }
        try #require(fixture.workspace.messages.record(id)?.state == .queued)
        try #require(!fixture.workspace.messages.autoDeliverWhenIdle(paneID: fixture.session.id))
    }

    /// R27 falsifier: use peer preference as the only wake authority, or
    /// treat ordinary waiting peers as scheduled consent.
    @Test(arguments: [CLIKind.claude, .codex])
    func r27DueTimerWakesOnlyItsOwnConsentWithPeerPreferenceOff(cli: CLIKind) async throws {
        try await permit(cli)
        let fixture = try await F.make(cli: cli)
        defer { fixture.stop() }
        fixture.runner.holdFirst = false
        _ = try fixture.base.queue(from: fixture.base.alice, to: fixture.session, body: "ordinary waiting peer")
        try #require(fixture.workspace.messages.waitingCounts(for: [fixture.session.id])[fixture.session.id] == 1)
        fixture.workspace.reloadPromptScheduleWorkForTesting()
        #expect(fixture.workspace.promptScheduleTimersForTesting.isEmpty)
        #expect(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id) == nil)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
        #expect(fixture.runner.requests.isEmpty)
        #expect(try fixture.base.bytes(fixture.session).isEmpty)
        #expect(!fixture.workspace.messages.autoDeliverWhenIdle(paneID: fixture.session.id))
    }

    /// R28 falsifier: omit one full gate at the actual action. Every arm
    /// starts with a positive dispatch through that same CLI's real path.
    @Test(arguments: [CLIKind.claude, .codex],
          ["notRunning", "working", "needsYou", "channelStale", "freshTurn", "unsent", "pending"])
    func r28ScheduledWakeRechecksEveryLiveGate(cli: CLIKind, blocker: String) async throws {
        try await permit(cli)
        let fixture = try await F.make(cli: cli, completedTurn: blocker != "freshTurn")
        defer { fixture.stop() }
        fixture.runner.holdFirst = false
        _ = try fixture.arm()
        _ = try await fixture.due()
        // Fresh-turn refusal is durable, so it need not reserve a wake.
        if blocker != "freshTurn" {
            _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id), "premise: callback reserved an eligible wake before the blocker")
        }
        switch blocker {
        case "notRunning":
            fixture.session.stop()
            let port = try fixture.base.port(fixture.session)
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            try #require(fixture.session.state == .dormant)
        case "working":
            fixture.session.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit",
                sessionID: fixture.session.claudeSessionID, promptID: "busy", cwd: fixture.session.identity.folderPath), at: fixture.clock.now)
            try #require(fixture.session.attention(at: fixture.clock.now) == .working)
        case "needsYou":
            try fixture.base.raiseIdleNeedsYou(fixture.session)
        case "channelStale":
            fixture.workspace.attention.stop()
            try #require(!fixture.workspace.peerChannelIsCurrent(fixture.session))
        case "freshTurn":
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.session.id) == .closed(.noCompletedTurn))
        case "unsent":
            fixture.workspace.unsentNudgeSetAt[fixture.session.id] = PeerGenerationStamp(generation: fixture.session.generation, at: fixture.clock.now)
            try #require(fixture.workspace.unsentNudgeSetAt[fixture.session.id] != nil)
        default:
            fixture.workspace.nudgePendingSince[fixture.session.id] = PeerGenerationStamp(generation: fixture.session.generation, at: fixture.clock.now)
            try #require(fixture.workspace.nudgePendingSince[fixture.session.id] != nil)
        }
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        let task = fixture.workspace.codexPeerQueueFlights[fixture.session.id]?.task
        await task?.value
        #expect(fixture.runner.requests.isEmpty)
        #expect(try fixture.base.bytes(fixture.session).isEmpty)
    }

    /// R29 falsifier: apply native Codex's ordinary false-draft exemption
    /// to scheduled requests, or keep refusing after a human really submits.
    @Test(arguments: [CLIKind.claude, .codex])
    func r29DraftBlocksScheduleAndHumanSubmissionLiftsIt(cli: CLIKind) async throws {
        try await permit(cli)
        let fixture = try await F.make(cli: cli)
        defer { fixture.stop() }
        fixture.runner.holdFirst = false
        let schedule = try fixture.arm()
        let id = try await fixture.due()
        let initialWake = try #require(fixture.workspace.scheduledAutoDelivers[fixture.session.id])
        let reason = PeerWakeReason.scheduledPrompt(messageID: id, scheduleID: schedule.id, revision: schedule.revision)
        try #require(initialWake.wakeReason == reason)
        fixture.session.sendFromKeyboard([0x61])
        let typedAt = try #require(fixture.session.lastKeystrokeAt)
        let spawnedAt = try #require(fixture.session.spawnedAt)
        try #require(typedAt > spawnedAt)
        let dueAt = fixture.clock.now
        fixture.clock.now = max(fixture.clock.now, typedAt.addingTimeInterval(60))
        try #require(fixture.clock.now >= dueAt && fixture.clock.now.timeIntervalSince(typedAt) >= 60)
        let consent = try #require(fixture.workspace.messages.schedule(paneID: fixture.session.id))
        let queued = try #require(fixture.workspace.messages.record(id))
        try #require(consent == schedule && queued.state == .queued)
        try #require(queued.scheduleID == schedule.id && queued.scheduleRevision == schedule.revision)
        try #require(fixture.clock.now >= consent.definition.startAt)
        let expiry = try #require(queued.expiresAt)
        try #require(fixture.clock.now < expiry)
        if let end = consent.definition.endAt { try #require(fixture.clock.now < end) }
        try #require(fixture.workspace.messages.automaticWakeReason(paneID: fixture.session.id, at: fixture.clock.now) == reason)
        try #require(fixture.workspace.messages.wakeIsAuthorized(reason, paneID: fixture.session.id, at: fixture.clock.now))
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.session.id) == .closed(.possibleDraft))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
        #expect(fixture.runner.requests.isEmpty)
        #expect(try fixture.base.bytes(fixture.session) == [0x61])
        try #require(fixture.workspace.messages.record(id)?.state == .queued)
        // Delivery Input Safety rewrite: the human presses Return before the
        // submit is processed, since a prompt acknowledges only keys up to
        // the newest keyboard Return. The clock already sits at least 60 s
        // past `typedAt`, so the Return (real time, milliseconds later)
        // leaves the 10 s quiet period passed. Passes on base too.
        fixture.session.sendFromKeyboard([0x0d])
        let submitted = try fixture.base.deliver("UserPromptSubmit", from: fixture.session, prompt: "I submit my draft", acceptedAt: fixture.clock.now)
        try #require(submitted.offered.isEmpty, "human submit must not offer the scheduled occurrence")
        try fixture.base.deliver("Stop", from: fixture.session, acceptedAt: fixture.clock.now)
        try #require(fixture.workspace.messages.record(id)?.state == .queued, "human automatic boundary must not consume the scheduled request")
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.session.id) == .open)
        let freshWake = try #require(fixture.workspace.scheduledAutoDelivers[fixture.session.id], "human submit followed by Stop must permit a fresh scheduled wake")
        try #require(freshWake.id != initialWake.id && freshWake.wakeReason == reason)
        try #require(fixture.workspace.messages.wakeIsAuthorized(reason, paneID: fixture.session.id, at: fixture.clock.now))
        if cli == .codex {
            let task = try fixture.reserveNative()
            let entered = await fixture.runner.entered(task: task)
            _ = try #require(entered)
            fixture.runner.finish(.queued(hasWarnings: false)); await task.value
            #expect(fixture.runner.requests.count == 1)
            #expect(try fixture.base.bytes(fixture.session) == [0x61, 0x0d])
        } else {
            fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
            let typed: [UInt8] = [0x61, 0x0d]
            #expect(try fixture.base.bytes(fixture.session) == typed + Array(PromptScheduleDeliveryFixture.nudge(id).utf8))
        }
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(!fixture.workspace.messages.autoDeliverWhenIdle(paneID: fixture.session.id))
        // The unchanged ordinary native path still permits an unsubmitted
        // composer after quiet time, as its existing regression suite asserts.
    }

    /// R30 falsifier: trust the nudge's first gate when its held Return
    /// resumes, or discharge the attention ledger on programmatic input.
    @Test func r30DelayedReturnRechecksNeedsYouAndPreservesLedger() async throws {
        try await permit(.claude)
        let fixture = try await F.make()
        defer { fixture.stop() }
        _ = try fixture.arm()
        let id = try await fixture.due()
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        let pending = try #require(fixture.workspace.pendingReleaseReturns[fixture.session.id])
        let offset = fixture.sleeper.entries.count
        let entered = await fixture.sleeper.entered(after: offset, task: pending.task, purpose: .returnKey)
        let entry = try #require(entered, "actual delayed Return must enter the held sleeper")
        try #require(entry.request.purpose == .returnKey)
        let bytes = try fixture.base.bytes(fixture.session)
        try #require(bytes == Array(PromptScheduleDeliveryFixture.nudge(id).utf8))
        try fixture.base.raiseIdleNeedsYou(fixture.session)
        let ledger = fixture.session.lastDischargedAt
        let reason = fixture.session.lastDischargeReason
        fixture.sleeper.release(entry)
        await pending.task.value
        #expect(try fixture.base.bytes(fixture.session) == bytes)
        #expect(fixture.workspace.unsentNudgeSetAt[fixture.session.id] != nil)
        #expect(fixture.session.lastDischargedAt == ledger)
        #expect(fixture.session.lastDischargeReason == reason)
        #expect(fixture.session.attention == .needsYou)
    }

    /// R31 falsifier: advance the draft acknowledgement sequence (which
    /// replaced the deleted `lastHumanPromptAt` stamp) at scheduled submit time,
    /// erasing a later keystroke, or leave its owned pending marker uncleared.
    @Test(arguments: [CLIKind.claude, .codex])
    func r31ScheduledSubmitKeepsLaterDraftAndBlocksNextWake(cli: CLIKind) async throws {
        try await permit(cli)
        let fixture = try await F.make(cli: cli)
        defer { fixture.stop() }
        let schedule = try fixture.arm()
        let first = try await fixture.due()
        let firstRecord = try #require(fixture.workspace.messages.record(first))
        let firstOccurrence = try #require(firstRecord.occurrenceIndex)
        let firstExpiry = try #require(firstRecord.expiresAt)
        try #require(firstOccurrence == 0 && firstRecord.state == .queued)
        try #require(fixture.clock.now >= schedule.definition.startAt && fixture.clock.now < firstExpiry)
        if let end = schedule.definition.endAt { try #require(fixture.clock.now < end) }
        var task: Task<Void, Never>?
        if cli == .codex {
            let reserved = try fixture.reserveNative()
            task = reserved
            let entered = await fixture.runner.entered(task: reserved)
            _ = try #require(entered, "premise: the native child is already entered before typing")
        } else {
            fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
            _ = try #require(fixture.workspace.pendingReleaseReturns[fixture.session.id])
        }
        let baseline = fixture.session.lastKeystrokeAt ?? fixture.session.spawnedAt
        fixture.session.sendFromKeyboard([0x62])
        let typedAt = try #require(fixture.session.lastKeystrokeAt)
        let earlier = try #require(baseline)
        try #require(typedAt > earlier)
        let answer = try fixture.base.deliver("UserPromptSubmit", from: fixture.session, prompt: PromptScheduleDeliveryFixture.nudge(first), acceptedAt: fixture.clock.now)
        try #require(answer.offered == [first])
        try #require(answer.body != nil)
        let offered = try #require(fixture.workspace.messages.record(first))
        try #require(offered.state == .offered && offered.offeredVia == .hook && offered.offeredAt == fixture.clock.now)
        try #require(fixture.workspace.nudgePendingSince[fixture.session.id] == nil)
        try fixture.base.deliver("Stop", from: fixture.session, acceptedAt: fixture.clock.now)
        try #require(fixture.workspace.messages.record(first)?.state == .delivered)
        if let task { fixture.runner.finish(.queued(hasWarnings: false)); await task.value }
        let second = fixture.message(schedule, index: 1)
        _ = try fixture.store.insert(second)
        let dueAt = fixture.clock.now
        fixture.clock.now = max(fixture.clock.now, typedAt.addingTimeInterval(60))
        try #require(fixture.clock.now >= dueAt && fixture.clock.now.timeIntervalSince(typedAt) >= 60)
        fixture.workspace.reloadPromptScheduleWorkForTesting()
        fixture.workspace.scheduleAutoDeliverIfNeeded(paneID: fixture.session.id)
        let consent = try #require(fixture.workspace.messages.schedule(paneID: fixture.session.id))
        let queued = try #require(fixture.workspace.messages.record(second.id))
        let secondOccurrence = try #require(queued.occurrenceIndex)
        try #require(consent == schedule && queued.state == .queued)
        try #require(queued.scheduleID == schedule.id && queued.scheduleRevision == schedule.revision)
        try #require(secondOccurrence == 1 && secondOccurrence > firstOccurrence)
        try #require(fixture.clock.now >= consent.definition.startAt)
        let expiry = try #require(queued.expiresAt)
        try #require(fixture.clock.now < expiry)
        if let end = consent.definition.endAt { try #require(fixture.clock.now < end) }
        let reason = PeerWakeReason.scheduledPrompt(messageID: second.id, scheduleID: schedule.id, revision: schedule.revision)
        try #require(fixture.workspace.messages.automaticWakeReason(paneID: fixture.session.id, at: fixture.clock.now) == reason)
        try #require(fixture.workspace.messages.wakeIsAuthorized(reason, paneID: fixture.session.id, at: fixture.clock.now))
        let wake = try #require(fixture.workspace.scheduledAutoDelivers[fixture.session.id])
        try #require(wake.wakeReason == reason)
        let before = try fixture.base.bytes(fixture.session)
        let calls = fixture.runner.requests.count
        try #require(fixture.workspace.peerReleaseGate(paneID: fixture.session.id) == .closed(.possibleDraft), "scheduled hook must preserve the later unsubmitted draft")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
        #expect(fixture.runner.requests.count == calls)
        #expect(try fixture.base.bytes(fixture.session) == before)
        #expect(fixture.session.lastKeystrokeAt == typedAt)
        #expect(fixture.workspace.messages.record(second.id)?.state == .queued)
    }

    /// R32 falsifier: compare only PaneID, or remove the replacement timer
    /// before checking the old timer UUID and revision.
    @Test func r32OldTimerCannotInsertOrRemoveReplacementTimer() async throws {
        let fixture = try await F.make()
        defer { fixture.stop() }
        let first = try fixture.arm()
        let (old, entry) = try await fixture.firstSleep()
        let second = try fixture.replace(first)
        let replacement = try fixture.timer()
        try #require(replacement.id != old.id && replacement.version.revision == second.revision)
        try #require(old.task.isCancelled, "premise: replacement invalidated old timer")
        let admissions = fixture.store.admissionCount
        // Call the exact production continuation as well: a canceled Task's
        // early exit must not shadow the timer UUID/revision check itself.
        fixture.workspace.reconcilePromptSchedule(paneID: fixture.session.id, timerID: old.id, version: old.version)
        fixture.sleeper.release(entry)
        await old.task.value
        #expect(fixture.store.admissionCount == admissions)
        #expect(fixture.workspace.promptScheduleTimersForTesting[fixture.session.id]?.id == replacement.id)
        let id = try await fixture.due()
        #expect(fixture.workspace.messages.record(id)?.scheduleRevision == second.revision)
        #expect(fixture.store.admissionCount == admissions + 1)
    }

    /// R33 falsifier: validate consent only at the two-second enqueue,
    /// allowing its canceled, superseded or ended callback to dispatch later.
    @Test(arguments: [CLIKind.claude, .codex], ["cancel", "update", "end"])
    func r33HeldWakeRevalidatesConsentAtAction(cli: CLIKind, change: String) async throws {
        try await permit(cli)
        let fixture = try await F.make(cli: cli)
        defer { fixture.stop() }
        let end = change == "end" ? fixture.clock.now.addingTimeInterval(90) : nil
        let schedule = try fixture.arm(fixture.record(end: end))
        _ = try await fixture.due()
        fixture.runner.holdFirst = false
        let wake = try #require(fixture.workspace.scheduledAutoDelivers[fixture.session.id])
        let entered = await fixture.sleeper.entered(after: 0, task: wake.task, timerID: wake.id, purpose: .wake)
        let entry = try #require(entered, "actual two-second wake must enter held sleeper")
        try #require(entry.request.timerID == wake.id && entry.request.purpose == .wake && entry.request.duration == .seconds(2))
        switch change {
        case "cancel": try fixture.cancel(schedule)
        case "update": _ = try fixture.replace(schedule)
        default:
            fixture.clock.now = try #require(end)
            try #require(!wake.task.isCancelled, "premise: exclusive end closes authority without canceling the held wake")
            try #require(fixture.workspace.scheduledAutoDelivers[fixture.session.id]?.id == wake.id)
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.session.id) == .open)
        }
        let before = try fixture.base.bytes(fixture.session)
        fixture.sleeper.release(entry)
        await wake.task.value
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
        #expect(try fixture.base.bytes(fixture.session) == before)
        #expect(fixture.runner.requests.isEmpty)
        // A committed replacement is a fresh opportunity, not permanent
        // suppression left behind by invalidating the old wake.
        if change == "update" {
            _ = try await fixture.due()
            _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id))
        }
    }

    /// R34 falsifier: omit final confirmed-context, generation or consent
    /// check after Task creation. Reservation/change are one MainActor turn.
    @Test(arguments: ["unchanged", "retirement", "generation", "cancel", "end"])
    func r34NativeReservationRevalidatesAfterActorHop(change: String) async throws {
        try await permit(.codex)
        let fixture = try await F.make(cli: .codex)
        defer { fixture.stop() }
        let end = change == "end" ? fixture.clock.now.addingTimeInterval(90) : nil
        let schedule = try fixture.arm(fixture.record(end: end))
        let id = try await fixture.due()
        let original = try #require(fixture.session.codexPeerQueueRequest())
        fixture.runner.holdFirst = change == "unchanged"
        let task = try fixture.reserveNative()
        let flightID = try #require(fixture.workspace.codexPeerQueueFlights[fixture.session.id]?.id)
        var restart: Task<Void, Never>?
        switch change {
        case "retirement":
            fixture.session.stop()
            let port = try fixture.base.port(fixture.session)
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            try #require(fixture.session.codexPeerQueueRequest() == nil)
            try #require(task.isCancelled)
        case "generation":
            try #require(fixture.session.restartTaskForTesting == nil)
            fixture.session.restart()
            let port = try fixture.base.port(fixture.session)
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            restart = try #require(fixture.session.restartTaskForTesting, "actual restart must expose its exact scheduled task")
            try #require(fixture.session.codexPeerQueueRequest() == nil)
            try #require(task.isCancelled)
        case "cancel": try fixture.cancel(schedule)
        case "end":
            fixture.clock.now = try #require(end)
            try #require(!task.isCancelled, "premise: exclusive end closes authority without task cancellation")
            try #require(fixture.session.codexPeerQueueRequest() == original)
            try #require(fixture.workspace.codexPeerQueueFlights[fixture.session.id]?.id == flightID)
            try #require(fixture.workspace.messages.record(id)?.state == .queued)
            try #require(fixture.workspace.peerReleaseGate(paneID: fixture.session.id) == .open)
        default: break
        }
        try #require(fixture.runner.requests.isEmpty, "premise: every mutation completed before reserved task entry")
        if let restart {
            await restart.value
            try #require(fixture.session.generation > original.generation)
            try #require(fixture.session.codexPeerQueueRequest() != original)
        }
        if change == "unchanged" {
            let entered = await fixture.runner.entered(task: task)
            let request = try #require(entered)
            #expect(request.context == original.context)
            #expect(request.wakeReason == .scheduledPrompt(messageID: id, scheduleID: schedule.id, revision: schedule.revision))
            fixture.runner.finish(.queued(hasWarnings: false))
        }
        await task.value
        #expect(fixture.runner.requests.count == (change == "unchanged" ? 1 : 0))
        if change != "unchanged" { #expect(fixture.workspace.nudgePendingSince[fixture.session.id] == nil) }
        #expect(try fixture.base.bytes(fixture.session).isEmpty)
    }

    /// R35 falsifier: erase the native flight on schedule cancellation,
    /// permitting an overlapping child before the canceled runner settles.
    @Test func r35CanceledNativeChildRetainsSlotUntilActualCompletion() async throws {
        let fixture = try await F.make(cli: .codex)
        defer { fixture.stop() }
        let schedule = try fixture.arm()
        _ = try await fixture.due()
        let task = try fixture.reserveNative()
        let entered = await fixture.runner.entered(task: task)
        _ = try #require(entered, "premise: actual first native runner span is held")
        let flight = try #require(fixture.workspace.codexPeerQueueFlights[fixture.session.id])
        try fixture.cancel(schedule)
        #expect(task.isCancelled)
        #expect(fixture.runner.held.cancellationCount == 1)
        #expect(fixture.workspace.codexPeerQueueFlights[fixture.session.id]?.id == flight.id)
        try #require(!fixture.runner.held.returned)
        let replacement = try fixture.arm()
        _ = try await fixture.due()
        fixture.workspace.scheduleAutoDeliverIfNeeded(paneID: fixture.session.id)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        #expect(fixture.runner.requests.count == 1)
        #expect(fixture.workspace.codexPeerQueueFlights[fixture.session.id]?.id == flight.id)
        fixture.runner.finish(.cancelled)
        await task.value
        try #require(fixture.workspace.codexPeerQueueFlights[fixture.session.id] == nil)
        // A later external lifecycle event can now start eligible work.
        try fixture.base.deliver("Stop", from: fixture.session)
        _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id))
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
        #expect(fixture.runner.requests.count == 2)
        #expect(fixture.store.schedules.first?.id == replacement.id)
        #expect(fixture.store.schedules.first?.revision == replacement.revision)
    }

    /// R36/R24 falsifier: retry directly from same-generation failure, or
    /// treat successful queue exit as delivered and discharge attention.
    @Test(arguments: ["failed", "queued"])
    func r36NativeCompletionNeedsExternalRetryAndInventsNoReceipt(outcome: String) async throws {
        let fixture = try await F.make(cli: .codex)
        defer { fixture.stop() }
        _ = try fixture.arm()
        let id = try await fixture.due()
        let task = try fixture.reserveNative()
        let entered = await fixture.runner.entered(task: task)
        _ = try #require(entered)
        try fixture.base.raiseIdleNeedsYou(fixture.session)
        let ledger = fixture.session.lastDischargedAt
        let reason = fixture.session.lastDischargeReason
        fixture.workspace.scheduleAutoDeliverIfNeeded(paneID: fixture.session.id)
        try #require(fixture.workspace.codexPeerQueueFlights[fixture.session.id]?.recheckRequested == true)
        fixture.runner.finish(outcome == "failed" ? .failed : .queued(hasWarnings: false))
        await task.value
        #expect(fixture.runner.requests.count == 1)
        #expect(fixture.workspace.messages.record(id)?.state == .queued)
        #expect(fixture.session.lastDischargedAt == ledger)
        #expect(fixture.session.lastDischargeReason == reason)
        #expect(fixture.session.attention == .needsYou, "a native outcome cannot discharge a live raise")
        #expect(try fixture.base.bytes(fixture.session).isEmpty)
        if outcome == "failed" {
            try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id) == nil, "failed completion must not immediately retry its recorded recheck")
            fixture.workspace.selectPane(id: fixture.session.id)
            try #require(fixture.session.attention == .idle)
            let timer = try fixture.timer()
            fixture.clock.now = fixture.clock.now.addingTimeInterval(60)
            fixture.workspace.reconcilePromptSchedule(paneID: fixture.session.id, timerID: timer.id, version: timer.version)
            _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id), "next real interval is a fresh retry opportunity")
            fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
            await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
            #expect(fixture.runner.requests.count == 2)
        }
    }

    /// R37 falsifier: timer resumes a stopped pane, quit allows a new
    /// launch, or retirement abandons cancellation of its owned child.
    @Test(arguments: ["stop", "restart", "quit"])
    func r37LifecycleInvalidatesTimerReturnAndNativeAuthority(action: String) async throws {
        try await permit(.claude)
        let fixture = try await F.make(cli: .codex)
        let claude = try await F.make()
        defer { claude.stop(); fixture.stop() }
        _ = try fixture.arm()
        _ = try await fixture.due()
        let task = try fixture.reserveNative()
        let entered = await fixture.runner.entered(task: task)
        _ = try #require(entered)
        _ = try claude.arm()
        let claudeID = try await claude.due()
        claude.workspace.performScheduledAutoDeliverForTesting(paneID: claude.session.id)
        let pending = try #require(claude.workspace.pendingReleaseReturns[claude.session.id])
        let oldTimer = try fixture.timer()
        let generation = fixture.session.generation
        try #require(fixture.session.restartTaskForTesting == nil && claude.session.restartTaskForTesting == nil)
        switch action {
        case "quit": fixture.workspace.terminateAllForApplicationQuit(); claude.workspace.terminateAllForApplicationQuit()
        case "restart": fixture.session.restart(); claude.session.restart()
        default: fixture.session.stop(); claude.session.stop()
        }
        let port = try fixture.base.port(fixture.session)
        let claudePort = try claude.base.port(claude.session)
        if port.isRunning { port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0) }
        if claudePort.isRunning { claudePort.simulateTermination(generation: claudePort.currentGeneration, rawWaitStatus: 0) }
        var restart: Task<Void, Never>?
        var claudeRestart: Task<Void, Never>?
        if action == "restart" {
            restart = try #require(fixture.session.restartTaskForTesting)
            claudeRestart = try #require(claude.session.restartTaskForTesting)
        }
        #expect(task.isCancelled)
        #expect(fixture.runner.held.cancellationCount == 1)
        fixture.workspace.reconcilePromptSchedule(paneID: fixture.session.id, timerID: oldTimer.id, version: oldTimer.version)
        claude.workspace.performPendingReleaseReturnForTesting(paneID: claude.session.id)
        #expect(try claude.base.bytes(claude.session) == Array(PromptScheduleDeliveryFixture.nudge(claudeID).utf8))
        #expect(fixture.runner.requests.count == 1)
        if action == "stop" { #expect(fixture.session.state == .dormant) }
        if action == "quit" {
            #expect(fixture.workspace.codexPeerQueueIsQuitting)
            #expect(fixture.workspace.promptScheduleTimersForTesting.isEmpty)
        }
        fixture.runner.finish(.cancelled); await task.value
        pending.task.cancel()
        claude.sleeper.finish()
        await pending.task.value
        if action == "restart" {
            await restart?.value
            await claudeRestart?.value
            try #require(fixture.session.generation > generation)
            #expect(fixture.workspace.nudgePendingSince[fixture.session.id] == nil)
        }
        if action != "quit" {
            if action == "stop" { fixture.session.resume() }
            let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: fixture.session.id, attempt: 2)
            fixture.workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
                sessionID: fixture.session.claudeSessionID, cwd: fixture.session.identity.folderPath, source: "resume"))
            try fixture.base.deliver("Stop", from: fixture.session, attempt: 2)
            _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id), "current generation must re-evaluate saved consent after actual resume/restart")
            fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
            await fixture.workspace.awaitCodexPeerQueueForTesting(paneID: fixture.session.id)
            #expect(fixture.runner.requests.count == 2)
            #expect(fixture.runner.requests.last?.generation == fixture.session.generation)
        }
    }

    /// R38 falsifier: omit initial timer-entry recovery, replay missed
    /// slots or offered history, or spawn dormant panes during recovery.
    @Test(arguments: ["queued", "offered", "none"])
    func r38RelaunchCoalescesWithoutStartingDormantPane(state: String) async throws {
        try await permit(.claude)
        let fixture = try await F.make()
        defer { fixture.stop() }
        let now = fixture.clock.now
        let record = fixture.record(start: now.addingTimeInterval(-300), ordinal: state == "none" ? nil : 0)
        try #require(record.definition.startAt == now.addingTimeInterval(-300))
        try #require(record.definition.intervalSeconds == 60)
        try #require(PromptSchedulePolicy.latestDueOrdinal(startAt: record.definition.startAt,
            intervalSeconds: record.definition.intervalSeconds, at: now) == 5)
        fixture.store.schedules = [record]
        var oldID: PeerMessageID?
        if state != "none" {
            let old = try fixture.store.insert(fixture.message(record, state: state == "offered" ? .offered : .queued))
            oldID = old.id
        }
        if state != "queued" { fixture.store.nextAdmission = fixture.message(record, index: 5) }
        fixture.stop()
        let restored = try fixture.reopen()
        defer { restored.stop() }
        let workspace = restored.workspace
        let timer = try #require(workspace.promptScheduleTimersForTesting[fixture.session.id], "restored active consent must own a timer without resuming its pane")
        let entered = await restored.sleeper.entered(after: 0, task: timer.task, timerID: timer.id, purpose: .timer)
        let entry = try #require(entered, "restored timer must perform initial recovery before its first owned sleep")
        try #require(entry.request.timerID == timer.id && entry.request.purpose == .timer)
        #expect(entry.request.duration == .seconds(60))
        let scheduled = workspace.messages.messages(involving: [fixture.session.id], since: .distantPast).filter { $0.origin == .scheduledPrompt }
        let queued = scheduled.filter { $0.state == .queued }
        try #require(queued.count == 1, "initial timer entry must coalesce exactly one queued occurrence before sleeping")
        let occurrence = try #require(queued.first)
        #expect(occurrence.scheduleID == record.id)
        #expect(occurrence.scheduleRevision == record.revision)
        #expect(workspace.panes.allSatisfy { $0.state == .dormant })
        #expect(restored.runner.requests.isEmpty)
        for pane in workspace.panes { #expect(try PerWindowWorkspaceFixture.port(for: pane).startedRequests.isEmpty) }
        if let oldID, state == "offered" {
            #expect(workspace.messages.record(oldID)?.state == .unconfirmed)
            #expect(occurrence.id != oldID)
        }
        if let oldID, state == "queued" {
            #expect(occurrence.id == oldID)
            #expect(occurrence.occurrenceIndex == 0)
        } else {
            #expect(occurrence.occurrenceIndex == 5)
        }
        // Initial entry admits the latest due slot without spawning. The
        // held next slot stays anchored at start + 6*60 = now + 60.
    }

    /// R39 falsifier: require selectedPaneID/a live console window for a
    /// timer's runtime lookup, or bind schedule ownership to its old window.
    @Test(arguments: ["allClosed", "moved"])
    func r39TimerFollowsRuntimeWithoutWindowSelection(route: String) async throws {
        try await permit(.codex)
        let fixture = try await F.make(cli: .codex)
        defer { fixture.stop() }
        _ = try fixture.arm()
        let (timer, entry) = try await fixture.firstSleep()
        let oldWindow = fixture.base.window
        try #require(fixture.workspace.windows.selectedPane(inWorkstream: fixture.base.alpha) != fixture.session.id, "premise: the scheduled recipient is unselected")
        if route == "allClosed" {
            fixture.workspace.windows.closeWindow(oldWindow)
            try #require(fixture.workspace.windows.openWindowIDs.isEmpty)
        } else {
            let newWindow = PerWindowWorkspaceFixture.openWindow(fixture.workspace, hosting: [], key: false)
            fixture.workspace.showWorkstream(fixture.base.alpha, inWindow: newWindow)
            try #require(fixture.workspace.windows.window(hosting: fixture.base.alpha) == newWindow)
        }
        let schedule = try #require(fixture.store.schedules.first)
        fixture.clock.now = schedule.definition.startAt
        try await fixture.releaseTimer(timer, entry: entry)
        _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id), "a running scheduled pane wakes without a selected window")
        let task = try fixture.reserveNative()
        let entered = await fixture.runner.entered(task: task)
        let request = try #require(entered)
        #expect(request.paneID == fixture.session.id)
        fixture.runner.finish(.queued(hasWarnings: false)); await task.value
    }

    /// R45 falsifier: trust cancellation alone, re-arm from a stale due
    /// cursor, omit the 60-second wall horizon, or replay after backward time.
    @Test(arguments: [86_400.0, -86_400.0])
    func r45ClockJumpAndIgnoredCancellationRecomputeBoundedHorizon(jump: Double) async throws {
        try await permit(.claude)
        // This row uses the actual in-memory store policy, not scripted
        // transaction outputs, so high-water replay remains discriminating
        // after the previous occurrence is terminal and no longer blocks.
        let fixture = try await F.make(realSchedules: true)
        defer { fixture.stop() }
        let start = fixture.clock.now.addingTimeInterval(172_800)
        let first = try fixture.saveNew(start: start)
        let (old, entry) = try await fixture.firstSleep()
        #expect(entry.request.duration == .seconds(60), "a far wall date must be checked again within one minute")
        let second = try fixture.replace(first)
        let replacement = try fixture.timer()
        try #require(replacement.id != old.id)
        let (_, freshEntry) = try await fixture.firstSleep()
        fixture.clock.now = fixture.clock.now.addingTimeInterval(jump)
        fixture.workspace.reconcilePromptSchedule(paneID: fixture.session.id, timerID: old.id, version: old.version)
        fixture.sleeper.release(entry)
        await old.task.value
        #expect(fixture.store.admissionCount == 0)
        #expect(fixture.workspace.promptScheduleTimersForTesting[fixture.session.id]?.id == replacement.id)
        // A fresh timer must recompute from current wall time, including
        // a forward jump past the replacement's due date, once only.
        let id: PeerMessageID
        if jump > 0 {
            // (86,400 - 60) / 60 = 1,439, from the replacement anchor.
            try await fixture.releaseTimer(replacement, entry: freshEntry)
            let rows = fixture.workspace.messages.messages(involving: [fixture.session.id], since: .distantPast)
            let latest = try #require(rows.first { $0.origin == .scheduledPrompt && $0.state == .queued })
            id = latest.id
            #expect(fixture.workspace.messages.record(id)?.occurrenceIndex == 1_439)
        } else {
            try await fixture.releaseTimer(replacement, entry: freshEntry)
            #expect(fixture.workspace.messages.messages(involving: [fixture.session.id], since: .distantPast).isEmpty)
            let (_, recomputed) = try await fixture.firstSleep()
            #expect(recomputed.request.duration == .seconds(60))
            id = try await fixture.due()
        }
        let occurrence = try #require(fixture.workspace.messages.record(id))
        #expect(occurrence.scheduleRevision == second.revision)
        fixture.workspace.dismissPeerMessage(id)
        try #require(fixture.workspace.messages.record(id)?.state == .dismissed, "premise: outstanding-message guard cannot shadow the persisted ordinal guard")
        let ids = fixture.workspace.messages.messages(involving: [fixture.session.id], since: .distantPast).map(\.id)
        // Forward arm: clock is still after start at ordinal 1, but its
        // persisted high-water ordinal is 1,439. Backward arm is before start.
        fixture.clock.now = second.definition.startAt.addingTimeInterval(jump > 0 ? 60 : -86_400)
        let current = try fixture.timer()
        fixture.workspace.reconcilePromptSchedule(paneID: fixture.session.id, timerID: current.id, version: current.version)
        #expect(fixture.workspace.messages.messages(involving: [fixture.session.id], since: .distantPast).map(\.id) == ids)
        #expect(fixture.sleeper.entries.count < 32)
    }

    /// R46 falsifier: erase unknown consent on failed read, permit its
    /// queued body/wake, or fail to restore exact consent after explicit reload.
    @Test func r46FailedScheduleReadPausesOnlyScheduledAuthorityUntilReload() async throws {
        try await permit(.claude)
        let fixture = try await F.make()
        defer { fixture.stop() }
        let now = fixture.clock.now
        let record = try fixture.arm(fixture.record(start: now), queued: true)
        try #require(record.definition.startAt == now)
        try #require(PromptSchedulePolicy.latestDueOrdinal(startAt: record.definition.startAt,
            intervalSeconds: record.definition.intervalSeconds, at: now) == 0)
        try #require(fixture.workspace.messages.schedule(paneID: fixture.session.id) == record)
        let scheduled = try #require(try fixture.store.loadAll().first { $0.origin == .scheduledPrompt })
        try #require(scheduled.state == .queued)
        try #require(scheduled.scheduleID == record.id && scheduled.scheduleRevision == record.revision)
        try #require(scheduled.occurrenceIndex == 0)
        let expiresAt = try #require(scheduled.expiresAt)
        try #require(expiresAt > now)
        try #require(!fixture.workspace.messages.autoDeliverWhenIdle(paneID: fixture.session.id))
        fixture.store.failScheduleRead = true
        fixture.workspace.reloadPromptScheduleWorkForTesting()
        #expect(fixture.workspace.messages.promptScheduleStatus(paneID: fixture.session.id, at: fixture.clock.now) == .unavailable(.unavailable))
        #expect(fixture.workspace.promptScheduleTimersForTesting[fixture.session.id] == nil)
        fixture.workspace.scheduleAutoDeliverIfNeeded(paneID: fixture.session.id)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        #expect(try fixture.base.bytes(fixture.session).isEmpty)
        let hidden = try fixture.base.deliver("UserPromptSubmit", from: fixture.session, prompt: PromptScheduleDeliveryFixture.nudge(scheduled.id))
        #expect(hidden.offered.isEmpty)
        let peer = try fixture.base.queue(from: fixture.base.alice, to: fixture.session, body: "peer remains available")
        try #require(peer != scheduled.id)
        try fixture.base.receive(as: fixture.session)
        #expect(fixture.workspace.messages.record(peer)?.state == .offered)
        #expect(fixture.workspace.messages.record(scheduled.id) == scheduled)
        #expect(try fixture.store.loadAll().filter { $0.origin == .scheduledPrompt && $0.state == .queued }.map(\.id) == [scheduled.id])
        fixture.store.failScheduleRead = false
        fixture.workspace.reloadPromptScheduleWorkForTesting()
        #expect(fixture.workspace.messages.schedule(paneID: fixture.session.id) == record)
        #expect(try fixture.store.loadPromptSchedules() == [record])
        #expect(fixture.workspace.messages.record(scheduled.id) == scheduled)
        #expect(try fixture.store.loadAll().filter { $0.origin == .scheduledPrompt && $0.state == .queued }.map(\.id) == [scheduled.id])
        _ = try fixture.timer()
        try fixture.base.deliver("Stop", from: fixture.session)
        _ = try #require(fixture.workspace.autoDeliverScheduleIDForTesting(paneID: fixture.session.id), "successful reload restores the existing queued consent's next opportunity")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.session.id)
        #expect(try fixture.base.bytes(fixture.session) == Array(PromptScheduleDeliveryFixture.nudge(scheduled.id).utf8))
        #expect(fixture.workspace.messages.record(scheduled.id) == scheduled)
        #expect(!fixture.workspace.messages.autoDeliverWhenIdle(paneID: fixture.session.id))
    }
}
