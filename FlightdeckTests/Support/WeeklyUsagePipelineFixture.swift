import Foundation
import GRDB
import Network
import Testing
@testable import Flightdeck

/// Actual SQLite consent, workspace callbacks, listener, PTY and native flight.
/// Only time, the blocking spans and the Codex file-read result are injected.
@MainActor
struct WeeklyUsagePipelineFixture {
    typealias W = PerWindowWorkspaceFixture
    @MainActor final class Tails {
        var data = Data()
        var calls = 0
        var root = ""
        func read() -> [String: CodexUsageResult] {
            calls += 1
            return [root: UsageParsers.codexResult(fromTails: [(data: data, dropFirstLine: false)])]
        }
    }
    let world: PromptScheduleStoreFixture
    let base: PeerReleaseFixture
    let session: PaneSession
    let sleeper: HeldPromptScheduleSleeper
    let runner: PromptScheduleHeldRunner
    let writer: HeldPromptScheduleResponseSender
    let clock: ScriptedClock
    let tails: Tails
    let source: UsageSourceKey
    let listenerPort: UInt16
    let weeklyResetAt: Date
    var workspace: PaneWorkspace { base.workspace }
    var center: MessageCenter { workspace.messages }

    static func make(cli: CLIKind = .claude, completedTurn: Bool = true, startListener: Bool = true,
                     environmentStore: (any EnvironmentVariableStore)? = nil, claudeConfigDir: String? = nil) async throws -> Self {
        let world = try PromptScheduleStoreFixture.make()
        let runner = PromptScheduleHeldRunner()
        let writer = HeldPromptScheduleResponseSender()
        let tails = Tails()
        let monitor = UsageMonitor(codexReader: { tails.read() }, installedKinds: { [.claude, .codex] }, pollingPermitted: false)
        monitor.start()
        let workspace = try PaneWorkspace(registryStore: StubProjectRegistryStore(), workstreamStore: world.panes,
            portFactory: { FakeChildProcessPort() }, locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(), spawnPermittedOverride: true,
            quitDrainDuration: 0, windowStore: FakeWindowStore(), environmentStore: environmentStore, secureValueStore: InMemorySecureValueStore(),
            apiChatStore: FakeAPIChatStore(), attentionNotifier: FakeAttentionNotifier(), peerMessageStore: world.store,
            attentionListener: HookListener(responseSender: writer.sender), usageMonitor: monitor,
            codexPeerQueueRunner: { await runner.run($0) })
        // Legacy peer and interval rows encode dates at millisecond precision.
        // Keep their exact row comparisons stable; fractional weekly storage has
        // independent explicit dates in WeeklyUsageTimestampTests.
        let clock = ScriptedClock(Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 1_000))
        let sleeper = HeldPromptScheduleSleeper()
        workspace.promptScheduleNowForTesting = { clock.read() }
        workspace.promptScheduleSleepForTesting = { try await sleeper.sleep($0) }
        workspace.attention.now = { clock.read() }
        workspace.loadPersistedState()
        // Readiness is unrelated to the held race assertions; use the checked
        // loopback fixture's bounded startup wait, then preserve the live token.
        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }; return false
        }
        try #require(ready)
        guard case .ready(let port) = workspace.attention.listenerState else { throw CancellationError() }
        let workstream = try W.createWorkstream(workspace, "Weekly pipeline")
        let window = W.openWindow(workspace, hosting: [workstream], key: true)
        let alice = try W.openRunningPane(workspace, "Weekly sender", in: workstream)
        let bert = try W.openRunningPane(workspace, "Unrelated owner", in: workstream)
        let codexHome = TestScratch.root.appendingPathComponent("weekly-public-\(UUID().uuidString)").path
        if cli == .codex {
            try #require(workspace.environment.add(name: "CODEX_HOME", value: codexHome, isSecure: false, projectID: nil) == nil)
        }
        if let claudeConfigDir {
            try #require(workspace.environment.add(name: "CLAUDE_CONFIG_DIR", value: claudeConfigDir, isSecure: false, projectID: nil) == nil)
        }
        let session = workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Weekly recipient", workstreamID: workstream, cli: cli, select: false)
        guard case .terminal(let dora)? = workspace.runtime(id: world.claude.id) else { throw CancellationError() }
        let base = PeerReleaseFixture(workspace: workspace, window: window, alpha: workstream,
            alice: alice, bert: bert, cleo: session, dora: dora, router: MCPToolRouter(directory: workspace, messages: workspace.messages))
        if cli == .codex {
            let thread = try #require(UUID(uuidString: "ab333333-3333-4333-8333-333333333333"))
            let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
            workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart", sessionID: thread,
                cwd: session.identity.folderPath, source: "startup"))
            try #require(session.codexSessionIndexPath == codexHome + "/session_index.jsonl", "premise: source is latched by a successful child launch")
        } else {
            try #require(session.claudeConfigDir == claudeConfigDir)
        }
        for pane in [alice, bert] { try base.deliver("Stop", from: pane, acceptedAt: clock.current) }
        if completedTurn { try base.deliver("Stop", from: session, acceptedAt: clock.current) }
        try #require(session.state == .running && session.messagingState == .available)
        try #require(!workspace.messages.autoDeliverWhenIdle(paneID: session.id))
        let paneID = session.id
        let count = try await world.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM pane WHERE id = ?", arguments: [paneID]) }
        try #require(count == 1, "premise: recipient and messages share one real SQLite owner")
        let source: UsageSourceKey = cli == .codex ? .codex(sessionsRoot: codexHome + "/sessions") : .claude(configDir: claudeConfigDir)
        tails.root = codexHome + "/sessions"
        if !startListener { workspace.attention.stop() }
        return Self(world: world, base: base, session: session, sleeper: sleeper, runner: runner,
            writer: writer, clock: clock, tails: tails, source: source, listenerPort: port,
            weeklyResetAt: clock.current.addingTimeInterval(10_000))
    }

    static func draft(body: String = "Wrap up the current weekly work", remove: Bool = false) -> WeeklyUsagePromptDraft {
        WeeklyUsagePromptDraft(body: body, remainingPercent: "5", removeAfterDelivery: remove)
    }
    func evidence(used: Double = 95, source override: UsageSourceKey? = nil) -> WeeklyUsageEvidence {
        WeeklyUsageEvidence(source: override ?? source, usedPercent: used, resetsAt: clock.current.addingTimeInterval(1_000),
            observedAt: clock.current, provenanceID: "weekly-public-test-digest", after: nil)
    }
    func saved(paneID: PaneID? = nil, remove: Bool = false) throws -> WeeklyUsagePromptRecord {
        let result = center.saveWeeklyUsagePrompt(paneID: paneID ?? session.id, expected: nil,
            draft: Self.draft(remove: remove), source: source, at: clock.current)
        #expect(result.map(\.revision) == .success(1), "weekly save must reject the unavailable production stub")
        let record = try result.get()
        try #require(try world.store.loadWeeklyUsagePromptTriggers().contains(record))
        try #require(center.usagePromptPaneIDs(for: source).contains(record.paneID))
        return record
    }
    func admit(_ record: WeeklyUsagePromptRecord) throws -> PeerMessageRecord {
        let result = center.evaluateWeeklyUsagePrompt(paneID: record.paneID, evidence: evidence(), directory: workspace,
            admissionAllowed: true, at: clock.current)
        #expect(result.map { $0 != nil } == .success(true), "eligible evidence must enter the owned weekly transaction")
        let id = try #require(try result.get())
        let message = try disk(id)
        try #require(message.origin == .scheduledPrompt && message.state == .queued)
        try #require(message.scheduleID == record.id && message.scheduleRevision == 1 && message.occurrenceIndex == 0)
        try #require(center.record(id) == message)
        return message
    }
    func arm(remove: Bool = false) throws -> (WeeklyUsagePromptRecord, PeerMessageRecord) {
        let record = try saved(remove: remove)
        return (record, try admit(record))
    }
    func disk(_ id: PeerMessageID) throws -> PeerMessageRecord {
        try #require(try world.store.loadAll().first { $0.id == id })
    }
    func rows(paneID: PaneID? = nil) throws -> [PeerMessageRecord] {
        try world.store.loadAll().filter { $0.recipientPaneID == (paneID ?? session.id) && $0.origin == .scheduledPrompt }
    }
    func target(_ record: WeeklyUsagePromptRecord) -> WeeklyUsagePromptEditTarget {
        WeeklyUsagePromptEditTarget(id: UUID(), paneID: record.paneID, windowID: base.window,
            displayName: session.displayName, source: source, originalVersion: WeeklyUsagePromptFixture.version(record), originalDefinition: record.definition)
    }
    func remove(_ record: WeeklyUsagePromptRecord) throws {
        let result = workspace.removeWeeklyUsagePrompt(target(record))
        #expect(result.map { _ in true } == .success(true))
        _ = try result.get()
        try #require(try world.store.loadWeeklyUsagePromptTriggers().allSatisfy { $0.id != record.id })
    }
    func driftSource() throws {
        let name = session.cli == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"
        if let old = workspace.environment.variables.first(where: { $0.name == name && $0.projectId == nil }) {
            workspace.environment.delete(id: old.id)
            try #require(workspace.environment.variables.allSatisfy { $0.id != old.id })
        }
        try #require(workspace.environment.add(name: name, value: TestScratch.root.appendingPathComponent("other-weekly-source").path, isSecure: false, projectID: nil) == nil)
        workspace.reconcileWeeklyUsagePrompt(paneID: session.id)
    }
    func reserveNative() throws -> Task<Void, Never> {
        _ = try #require(workspace.autoDeliverScheduleIDForTesting(paneID: session.id))
        workspace.performScheduledAutoDeliverForTesting(paneID: session.id)
        let flight = try #require(workspace.codexPeerQueueFlights[session.id])
        try #require(runner.requests.isEmpty && !flight.task.isCancelled)
        try #require(workspace.nudgePendingSince[session.id] == nil)
        return flight.task
    }
    func post(week: Double?, five: Double? = nil, weeklyReset: Date? = nil, token explicitToken: SpawnToken? = nil) throws {
        var limits: [String: [String: Double]] = [:]
        if let week { limits["seven_day"] = ["used_percentage": week, "resets_at": (weeklyReset ?? weeklyResetAt).timeIntervalSince1970] }
        if let five { limits["five_hour"] = ["used_percentage": five, "resets_at": clock.current.addingTimeInterval(10_000).timeIntervalSince1970] }
        let body = try JSONSerialization.data(withJSONObject: ["session_id": "weekly-source", "rate_limits": limits])
        let token = try explicitToken ?? PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
        workspace.attention.routeStatusLine(token: token, body: body, at: clock.current)
    }
    func codexTail(week: Int = 95, fiveHourOnlyAfter: Bool = false) -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let reset = clock.current.addingTimeInterval(1_000).timeIntervalSince1970
        func line(at date: Date, minutes: Int, used: Int) -> String {
            "{\"timestamp\":\"\(iso.string(from: date))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"primary\":{\"used_percent\":\(used),\"window_minutes\":\(minutes),\"resets_at\":\(reset)}}}}\n"
        }
        let weekly = line(at: clock.current.addingTimeInterval(fiveHourOnlyAfter ? -100 : 0), minutes: 10_080, used: week)
        let five = fiveHourOnlyAfter ? line(at: clock.current, minutes: 300, used: 10) : ""
        return Data((weekly + five).utf8)
    }
    func request(_ id: PeerMessageID) throws -> Task<MessagingRouteTests.CurlResult, Never> {
        let sessionID = try #require(session.claudeSessionID)
        let body = try JSONEncoder().encode(["hook_event_name": "UserPromptSubmit", "session_id": sessionID.uuidString,
            "cwd": session.identity.folderPath, "prompt": PromptScheduleDeliveryFixture.nudge(id)])
        let headers = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1).appendingPathComponent("headers").path
        return Task {
            let result = await MessagingRouteTests.curl(port: listenerPort, path: "/deliver", headersPath: headers, body: String(decoding: body, as: UTF8.self))
            writer.requestFinished()
            return result
        }
    }
    func stop() {
        writer.cleanUp(); sleeper.finish(); runner.finish()
        for timer in workspace.promptScheduleTimersForTesting.values { timer.task.cancel() }
        for wake in workspace.scheduledAutoDelivers.values { wake.task.cancel() }
        for pending in workspace.pendingReleaseReturns.values { pending.task.cancel() }
        workspace.usageMonitor.stop(); workspace.attention.stop()
        for pane in workspace.panes {
            pane.close()
            if let port = pane.port as? FakeChildProcessPort, port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
        }
    }
}
