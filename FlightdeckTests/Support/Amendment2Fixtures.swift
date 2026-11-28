import Foundation
import Network
import Testing
@testable import Flightdeck

/// A `PeerMessageStore` over `InMemoryPeerMessageStore` with a hook run
/// before every `update`, so a test can advance a clock at the exact moment
/// an offer commits (row RD1) or make a later write fail (row RD2).
@MainActor
final class HookedPeerMessageStore: PeerMessageStore {
    func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord] { try inner.loadWeeklyUsagePromptTriggers() }
    func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation {
        try inner.applyWeeklyUsagePrompt(command, at: now)
    }
    let inner = InMemoryPeerMessageStore()
    /// Called with the 1-based update count before each `update`; a throw
    /// fails that update without changing anything.
    var beforeUpdate: ((Int) throws -> Void)?
    private(set) var updateCount = 0

    func loadAll() throws -> [PeerMessageRecord] { try inner.loadAll() }
    func loadPromptSchedules() throws -> [PromptScheduleRecord] { try inner.loadPromptSchedules() }
    func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation {
        try inner.applyPromptSchedule(command, at: now)
    }
    func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord { try inner.insert(record) }
    func update(_ records: [PeerMessageRecord]) throws {
        updateCount += 1
        try beforeUpdate?(updateCount)
        try inner.update(records)
    }
    func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int { try inner.deleteTerminal(olderThan: cutoff, keepingNewest: keepingNewest) }
    /// Auto-Deliver Default (row AD16): while `true`, both auto-deliver
    /// setting writes (`setAutoDeliver`, `setAutoDeliverDefault`) throw
    /// `HookedStoreFailure` without reaching `inner`.
    var failSettingWrites = false

    func loadAutoDeliverOverrides() throws -> [PaneID: Bool] { try inner.loadAutoDeliverOverrides() }
    func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws {
        guard !failSettingWrites else { throw HookedStoreFailure() }
        try inner.setAutoDeliver(paneID: paneID, enabled)
    }
    func loadAutoDeliverDefault() throws -> Bool { try inner.loadAutoDeliverDefault() }
    func setAutoDeliverDefault(_ enabled: Bool) throws {
        guard !failSettingWrites else { throw HookedStoreFailure() }
        try inner.setAutoDeliverDefault(enabled)
    }
}

struct HookedStoreFailure: Error {}

/// A clock a test drives. `read()` returns the next scripted value, then
/// sticks at the last one; `current` can be moved by hand.
@MainActor
final class ScriptedClock {
    private var scripted: [Date] = []
    var current: Date
    private(set) var reads = 0

    init(_ start: Date) {
        current = start
    }

    /// The next reads return these values in order, then stay at the last.
    func script(_ values: [Date]) {
        scripted = values
    }

    func read() -> Date {
        reads += 1
        if !scripted.isEmpty {
            current = scripted.removeFirst()
        }
        return current
    }
}

/// Records what a `HookListener.ResponseSender` was asked to write, cancels
/// the connection without writing, and reports failure: a response write
/// that fails at the socket (rows RD3, RD4).
@MainActor
final class FailingResponseSender {
    private(set) var written: [Data] = []

    func record(_ data: Data) {
        written.append(data)
    }

    var sender: HookListener.ResponseSender {
        { [weak self] connection, data, completion in
            connection.cancel()
            MainActor.assumeIsolated {
                self?.record(data)
                completion(false)
            }
        }
    }
}

/// A listener-backed workspace for the Amendment 2 delivery rows: the
/// workspace's own loopback listener (built over `listener` when given),
/// `attention.now` on a `ScriptedClock`, one hosted workstream "Alpha", and
/// Alice and Bert (Claude) spawned against the listener.
@MainActor
struct Amendment2ListenerFixture {
    typealias W = PerWindowWorkspaceFixture
    typealias R = MCPToolRouterTests

    let workspace: PaneWorkspace
    let port: UInt16
    let workstream: WorkstreamID
    let alice: PaneSession
    let bert: PaneSession
    let router: MCPToolRouter
    let clock: ScriptedClock

    static func make(store: any PeerMessageStore, listener: HookListener? = nil) async throws -> Amendment2ListenerFixture {
        let branchProbe: (String) async -> GitBranchProbe.Info = { _ in
            GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        }
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: branchProbe,
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            apiChatStore: FakeAPIChatStore(),
            attentionNotifier: FakeAttentionNotifier(),
            peerMessageStore: store,
            attentionListener: listener
        )
        workspace.loadPersistedState()
        let clock = ScriptedClock(Date())
        workspace.attention.now = { clock.read() }
        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready, "fixture premise: the workspace's listener reached .ready")
        guard case .ready(let port) = workspace.attention.listenerState else { throw CancellationError() }
        let workstream = try W.createWorkstream(workspace, "Alpha")
        W.openWindow(workspace, hosting: [workstream])
        let alice = try W.openRunningPane(workspace, "Alice", in: workstream)
        let bert = try W.openRunningPane(workspace, "Bert", in: workstream)
        return Amendment2ListenerFixture(workspace: workspace, port: port, workstream: workstream, alice: alice, bert: bert, router: MCPToolRouter(directory: workspace, messages: workspace.messages), clock: clock)
    }

    func stop() {
        workspace.attention.stop()
    }

    func headers(_ session: PaneSession) -> String {
        HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1).appendingPathComponent("headers").path
    }

    /// `send_message` from Alice to `recipient` through the router.
    func send(to recipient: PaneSession, body: String) throws -> PeerMessageID {
        let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"toPaneId\":\"\(recipient.id.rawValue.uuidString)\",\"body\":\"\(body)\"}}}"
        let response = router.handle(callerPane: alice.id, callerToken: SpawnToken.mint(), body: Data(request.utf8), at: Date())
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: try #require(response.body, "send_message answered"))
        let text = try #require(envelope.result?.content?.first?.text, "a tool result")
        let output = try JSONDecoder().decode(R.SendOutput.self, from: Data(text.utf8))
        return PeerMessageID(rawValue: try #require(output.messageId.flatMap(UUID.init(uuidString:)), "queued: \(text)"))
    }

    /// Bert's own main-session hook event JSON.
    func bertEvent(_ name: String) throws -> String {
        let session = try #require(bert.claudeSessionID, "fixture premise: Bert's session id was minted")
        return "{\"hook_event_name\":\"\(name)\",\"session_id\":\"\(session.uuidString)\",\"cwd\":\"\(bert.identity.folderPath)\"}"
    }
}
