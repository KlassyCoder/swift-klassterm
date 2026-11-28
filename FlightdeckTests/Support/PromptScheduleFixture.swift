import Foundation
import Testing
@testable import Flightdeck

/// Script only transaction results, not scheduler policy. B1 owns atomic
/// admission; these tests exercise actual workspace timers, gates and tasks.
@MainActor
final class PromptScheduleWorkspaceStore: PeerMessageStore {
    func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord] { [] }
    func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation {
        throw WeeklyUsagePromptStubNotImplemented()
    }
    let backing = SeededPromptDeliveryStore(schedules: [])
    let realStore: InMemoryPeerMessageStore?
    init(realSchedules: Bool = false) { realStore = realSchedules ? InMemoryPeerMessageStore() : nil }
    private var owner: any PeerMessageStore {
        if let realStore { return realStore }
        return backing
    }
    var failScheduleRead = false
    var nextAdmission: PeerMessageRecord?
    var nextEdit: PromptScheduleMutation?
    private(set) var commands: [PromptScheduleCommand] = []
    var schedules: [PromptScheduleRecord] {
        get { backing.schedules }
        set { backing.schedules = newValue }
    }
    func loadAll() throws -> [PeerMessageRecord] { try owner.loadAll() }
    func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord { try owner.insert(record) }
    func update(_ records: [PeerMessageRecord]) throws { try owner.update(records) }
    func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int {
        try owner.deleteTerminal(olderThan: cutoff, keepingNewest: keepingNewest)
    }
    func loadAutoDeliverOverrides() throws -> [PaneID: Bool] { try owner.loadAutoDeliverOverrides() }
    func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws { try owner.setAutoDeliver(paneID: paneID, enabled) }
    func loadAutoDeliverDefault() throws -> Bool { try owner.loadAutoDeliverDefault() }
    func setAutoDeliverDefault(_ enabled: Bool) throws { try owner.setAutoDeliverDefault(enabled) }
    func loadPromptSchedules() throws -> [PromptScheduleRecord] {
        if failScheduleRead { throw PromptScheduleError.unavailable }
        if let realStore { return try realStore.loadPromptSchedules() }
        return schedules
    }
    func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation {
        commands.append(command)
        if let realStore { return try realStore.applyPromptSchedule(command, at: now) }
        switch command {
        case .admit:
            let inserted = try nextAdmission.map { try insert($0) }
            nextAdmission = nil
            return PromptScheduleMutation(schedule: schedules.first, changedMessages: [], insertedMessage: inserted, removedTerminalIDs: [])
        case .save, .cancel:
            let mutation = try #require(nextEdit, "fixture premise: edit has a scripted committed result")
            nextEdit = nil
            try update(mutation.changedMessages)
            schedules = mutation.schedule.map { [$0] } ?? []
            return mutation
        case .expire:
            return try backing.applyPromptSchedule(command, at: now)
        }
    }
    var admissionCount: Int {
        commands.filter { if case .admit = $0 { return true }; return false }.count
    }
}

@MainActor
struct PromptScheduleFixture {
    final class Clock { var now = Date().addingTimeInterval(1_000) }
    let base: PeerReleaseFixture
    let store: PromptScheduleWorkspaceStore
    let sleeper: HeldPromptScheduleSleeper
    let clock: Clock
    let runner: PromptScheduleHeldRunner
    let session: PaneSession
    let seed: FakeWorkstreamStore
    var workspace: PaneWorkspace { base.workspace }

    static func make(cli: CLIKind = .claude, completedTurn: Bool = true, realSchedules: Bool = false) async throws -> Self {
        let seed = FakeWorkstreamStore()
        let alpha = try seed.createWorkstream(name: "Schedule fixtures")
        let dormant = PaneRecord(workstreamId: alpha.id, projectId: nil,
            folderPath: PerWindowWorkspaceFixture.makeTempDirectory(), displayName: "Dormant",
            claudeSessionId: UUID(), cli: .claude, ordinal: 0)
        _ = try seed.insertPane(dormant)
        let store = PromptScheduleWorkspaceStore(realSchedules: realSchedules)
        let runner = PromptScheduleHeldRunner()
        let workspace = try PaneWorkspace(registryStore: StubProjectRegistryStore(), workstreamStore: seed,
            portFactory: { FakeChildProcessPort() }, locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true, quitDrainDuration: 0,
            windowStore: FakeWindowStore(), apiChatStore: FakeAPIChatStore(),
            attentionNotifier: FakeAttentionNotifier(), peerMessageStore: store,
            codexPeerQueueRunner: { await runner.run($0) })
        let sleeper = HeldPromptScheduleSleeper()
        let clock = Clock()
        workspace.promptScheduleNowForTesting = { clock.now }
        workspace.promptScheduleSleepForTesting = { try await sleeper.sleep($0) }
        workspace.attention.now = { clock.now }
        workspace.loadPersistedState()
        workspace.attention.start()
        // Existing fixture readiness waits for the loopback socket only.
        // No timer, gate or race assertion depends on its polling.
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }; return false
        }
        try #require(ready, "fixture premise: loopback listener is ready")
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [alpha.id], key: true)
        let alice = try PerWindowWorkspaceFixture.openRunningPane(workspace, "Sender", in: alpha.id)
        let bert = try PerWindowWorkspaceFixture.openRunningPane(workspace, "Other", in: alpha.id)
        guard case .terminal(let dora)? = workspace.runtime(id: dormant.id) else {
            Issue.record("fixture premise: persisted dormant pane exists")
            throw CancellationError()
        }
        let session = workspace.openPane(projectID: nil, folderPath: PerWindowWorkspaceFixture.makeTempDirectory(),
            displayName: "Scheduled recipient", workstreamID: alpha.id, cli: cli, select: false)
        let base = PeerReleaseFixture(workspace: workspace, window: window, alpha: alpha.id,
            alice: alice, bert: bert, cleo: session, dora: dora,
            router: MCPToolRouter(directory: workspace, messages: workspace.messages))
        if cli == .codex {
            let thread = try #require(UUID(uuidString: "ab333333-3333-4333-8333-333333333333"))
            let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
            workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
                sessionID: thread, cwd: session.identity.folderPath, source: "startup"))
        }
        for pane in [alice, bert] { try base.deliver("Stop", from: pane) }
        if completedTurn { try base.deliver("Stop", from: session) }
        try #require(session.state == .running && session.messagingState == .available)
        try #require(!workspace.messages.autoDeliverMayNudge(paneID: session.id), "fixture premise: ordinary auto-deliver is OFF")
        return Self(base: base, store: store, sleeper: sleeper, clock: clock, runner: runner, session: session, seed: seed)
    }

    func record(revision: Int64 = 1, start: Date? = nil, end: Date? = nil,
                id: PromptScheduleID = PromptScheduleID(), ordinal: Int64? = nil) -> PromptScheduleRecord {
        PromptScheduleRecord(id: id, paneID: session.id, revision: revision,
            definition: PromptScheduleDefinition(body: "review saved progress", startAt: start ?? clock.now.addingTimeInterval(60),
                endAt: end, intervalSeconds: 60), lastAdmittedOrdinal: ordinal, rateTokens: 5, rateRefillAt: clock.now)
    }

    func message(_ schedule: PromptScheduleRecord, index: Int64 = 0, state: PeerMessageState = .queued) -> PeerMessageRecord {
        PeerMessageRecord(seq: nil, id: PeerMessageID(), senderPaneID: nil, senderName: "User scheduled prompt",
            senderWorkstreamName: "Schedule fixtures", recipientPaneID: session.id, recipientName: session.displayName,
            body: schedule.definition.body, hop: 1, inReplyTo: nil, state: state, refusal: nil, createdAt: clock.now,
            offeredAt: state == .offered ? clock.now : nil, offeredVia: state == .offered ? .hook : nil,
            toolUseID: nil, terminalAt: nil, origin: .scheduledPrompt, scheduleID: schedule.id,
            scheduleRevision: schedule.revision, occurrenceIndex: index,
            expiresAt: schedule.definition.endAt ?? clock.now.addingTimeInterval(600))
    }

    func arm(_ schedule: PromptScheduleRecord? = nil, queued: Bool = false) throws -> PromptScheduleRecord {
        let row = schedule ?? record()
        store.schedules = [row]
        let occurrence = message(row)
        if queued { _ = try store.insert(occurrence) }
        else { store.nextAdmission = occurrence }
        workspace.reloadPromptScheduleWorkForTesting()
        try #require(try store.loadPromptSchedules() == [row], "fixture premise: persisted consent is exact")
        return row
    }

    func timer() throws -> PaneWorkspace.PromptScheduleTimer {
        try #require(workspace.promptScheduleTimersForTesting[session.id], "an active persisted schedule must own a timer")
    }

    func firstSleep() async throws -> (PaneWorkspace.PromptScheduleTimer, HeldPromptScheduleSleeper.Entry) {
        let timer = try timer()
        let entered = await sleeper.entered(after: 0, task: timer.task, timerID: timer.id, purpose: .timer)
        let entry = try #require(entered, "owned timer must enter the injected sleeper before completing")
        try #require(entry.request.purpose == .timer && entry.request.timerID == timer.id)
        try #require(entry.request.duration > .zero && entry.request.duration <= .seconds(60), "timer must sleep a positive duration capped at sixty seconds")
        return (timer, entry)
    }

    func releaseTimer(_ timer: PaneWorkspace.PromptScheduleTimer, entry: HeldPromptScheduleSleeper.Entry) async throws {
        let offset = sleeper.entries.count
        sleeper.release(entry)
        let next = await sleeper.entered(after: offset, task: timer.task, purpose: .timer)
        if let next {
            try #require(next.request.duration > .zero && next.request.duration <= .seconds(60))
        } else {
            let current = try self.timer()
            try #require(current.id != timer.id, "completed active timer must have a distinct replacement")
            let next = await sleeper.entered(after: offset, task: current.task, timerID: current.id, purpose: .timer)
            let entry = try #require(next, "completed callback must re-arm its active schedule")
            try #require(entry.request.duration > .zero && entry.request.duration <= .seconds(60))
        }
    }

    @discardableResult
    func due(at now: Date? = nil) async throws -> PeerMessageID {
        let schedules = try store.loadPromptSchedules()
        let schedule = try #require(schedules.first)
        let (timer, entry) = try await firstSleep()
        clock.now = now ?? schedule.definition.startAt
        try await releaseTimer(timer, entry: entry)
        let pending = try #require(workspace.messages.messages(involving: [session.id], since: .distantPast).first { $0.origin == .scheduledPrompt && $0.state == .queued },
            "real due continuation must admit one queued scheduled occurrence")
        return pending.id
    }

    func target(_ schedule: PromptScheduleRecord) -> PromptScheduleEditTarget {
        PromptScheduleEditTarget(id: UUID(), paneID: session.id, windowID: base.window,
            displayName: session.displayName, originalVersion: PromptScheduleVersion(scheduleID: schedule.id, revision: schedule.revision),
            originalDefinition: schedule.definition)
    }

    func cancel(_ schedule: PromptScheduleRecord) throws {
        var changed = try store.loadAll().filter { $0.origin == .scheduledPrompt && $0.state == .queued }
        for index in changed.indices { changed[index].state = .dismissed; changed[index].terminalAt = clock.now }
        store.nextEdit = PromptScheduleMutation(schedule: nil, changedMessages: changed, insertedMessage: nil, removedTerminalIDs: [])
        let result = workspace.cancelPromptSchedule(target(schedule))
        guard case .success = result else { Issue.record("workspace cancel must commit scripted result"); throw CancellationError() }
    }

    func replace(_ schedule: PromptScheduleRecord) throws -> PromptScheduleRecord {
        let replacement = record(revision: schedule.revision + 1, id: schedule.id)
        var changed = try store.loadAll().filter { $0.origin == .scheduledPrompt && $0.state == .queued }
        for index in changed.indices { changed[index].state = .dismissed; changed[index].terminalAt = clock.now }
        store.nextEdit = PromptScheduleMutation(schedule: replacement, changedMessages: changed, insertedMessage: nil, removedTerminalIDs: [])
        let draft = PromptScheduleDraft(body: replacement.definition.body, startAt: replacement.definition.startAt,
            endAt: nil, intervalValue: "60", intervalUnit: .seconds)
        let result = workspace.applyPromptSchedule(target(schedule), draft: draft)
        guard case .success(let saved) = result else { Issue.record("workspace update must commit scripted result"); throw CancellationError() }
        if store.realStore == nil {
            try #require(saved == replacement)
            store.nextAdmission = message(replacement)
        } else {
            try #require(saved.id == schedule.id && saved.revision == schedule.revision + 1)
            try #require(saved.definition == replacement.definition)
        }
        return saved
    }

    func saveNew(start: Date) throws -> PromptScheduleRecord {
        let target = PromptScheduleEditTarget(id: UUID(), paneID: session.id, windowID: base.window,
            displayName: session.displayName, originalVersion: nil, originalDefinition: nil)
        let draft = PromptScheduleDraft(body: "review saved progress", startAt: start,
            endAt: nil, intervalValue: "60", intervalUnit: .seconds)
        let result = workspace.applyPromptSchedule(target, draft: draft)
        guard case .success(let saved) = result else {
            Issue.record("new consent must save through the actual workspace and owned store")
            throw CancellationError()
        }
        return saved
    }

    func reserveNative() throws -> Task<Void, Never> {
        _ = try #require(workspace.autoDeliverScheduleIDForTesting(paneID: session.id), "scheduled consent must reserve a wake while peer auto-deliver is OFF")
        workspace.performScheduledAutoDeliverForTesting(paneID: session.id)
        let flight = try #require(workspace.codexPeerQueueFlights[session.id], "scheduled Codex wake must reserve the actual native task")
        try #require(runner.requests.isEmpty, "premise: reservation and changes precede the MainActor task hop")
        try #require(!flight.task.isCancelled, "premise: native reservation owns an uncanceled task")
        try #require(workspace.nudgePendingSince[session.id] == nil, "premise: native nudge commit has not happened")
        return flight.task
    }

    func expectedEnvironment() throws -> [String: String] {
        let port = try base.port(session)
        let spawn = try #require(port.startedRequests.last)
        var environment: [String: String] = [:]
        for entry in spawn.environment {
            let fields = entry.components(separatedBy: "=")
            let key = try #require(fields.first)
            try #require(fields.count >= 2)
            if key.hasPrefix("FLIGHTDECK_MCP_SECRET_") { continue }
            let value = fields.dropFirst().joined(separator: "=")
            if let existing = environment[key] { try #require(existing == value) }
            else { environment[key] = value }
        }
        return environment
    }

    @MainActor
    struct Restored {
        let workspace: PaneWorkspace
        let session: PaneSession
        let sleeper: HeldPromptScheduleSleeper
        let runner: PromptScheduleHeldRunner
        func stop() {
            sleeper.finish(); runner.finish()
            for timer in workspace.promptScheduleTimersForTesting.values { timer.task.cancel() }
            workspace.attention.stop()
            for pane in workspace.panes { pane.close() }
        }
    }

    /// A second workspace loads the exact same persisted pane/message owners.
    /// No openPane/resume/listener startup can turn a restored row into a child.
    func reopen() throws -> Restored {
        let sleeper = HeldPromptScheduleSleeper()
        let runner = PromptScheduleHeldRunner()
        let workspace = try PaneWorkspace(registryStore: StubProjectRegistryStore(), workstreamStore: seed,
            portFactory: { FakeChildProcessPort() }, locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true, quitDrainDuration: 0, windowStore: FakeWindowStore(),
            apiChatStore: FakeAPIChatStore(), attentionNotifier: FakeAttentionNotifier(), peerMessageStore: store,
            codexPeerQueueRunner: { await runner.run($0) })
        workspace.promptScheduleNowForTesting = { clock.now }
        workspace.promptScheduleSleepForTesting = { try await sleeper.sleep($0) }
        workspace.attention.now = { clock.now }
        workspace.loadPersistedState()
        guard case .terminal(let restored)? = workspace.runtime(id: session.id) else {
            Issue.record("fixture premise: the same immutable pane restored into a new workspace")
            throw CancellationError()
        }
        try #require(workspace.panes.allSatisfy { $0.state == .dormant })
        for pane in workspace.panes {
            try #require(try PerWindowWorkspaceFixture.port(for: pane).startedRequests.isEmpty,
                "fixture premise: restored panes never spawned")
        }
        return Restored(workspace: workspace, session: restored, sleeper: sleeper, runner: runner)
    }

    func stop() {
        sleeper.finish()
        runner.finish()
        for timer in workspace.promptScheduleTimersForTesting.values { timer.task.cancel() }
        for wake in workspace.scheduledAutoDelivers.values { wake.task.cancel() }
        for pending in workspace.pendingReleaseReturns.values { pending.task.cancel() }
        base.stop()
        for pane in workspace.panes {
            pane.close()
            if let port = pane.port as? FakeChildProcessPort, port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
        }
    }
}
