import Foundation
import GRDB
import Network
import Testing
@testable import Flightdeck

/// Holds the actual listener writer, after the offer transaction and before
/// its real failure completion. Entry is signalled by a continuation.
@MainActor
final class HeldPromptScheduleResponseSender {
    private(set) var bytes: Data?
    private var connection: NWConnection?
    private var completion: (@MainActor (Bool) -> Void)?
    private var waiter: CheckedContinuation<Void, Never>?
    private var requestDidFinish = false
    private(set) var completions = 0

    var sender: HookListener.ResponseSender {
        { [self] connection, bytes, completion in
            self.connection = connection
            self.bytes = bytes
            self.completion = completion
            waiter?.resume()
            waiter = nil
        }
    }

    func waitForWrite() async {
        if bytes != nil || requestDidFinish { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func requestFinished() {
        // A refused request must fail the writer-entry premise, not leave
        // an unresumable wait after curl's own bounded request finishes.
        requestDidFinish = true
        waiter?.resume()
        waiter = nil
    }

    func fail() throws {
        let callback = try #require(completion, "the actual listener writer must be held")
        completion = nil
        connection?.cancel()
        connection = nil
        completions += 1
        callback(false)
    }

    func cleanUp() {
        connection?.cancel()
        connection = nil
        if let callback = completion {
            completion = nil
            callback(false)
        }
    }
}

/// The workspace's delivery and failure closures use the same real store as
/// consent/admission, and the recipient itself is persisted by that owner.
@MainActor
struct HeldPromptScheduleResponseFixture {
    let world: PromptScheduleStoreFixture
    let workspace: PaneWorkspace
    let pane: PaneSession
    let port: UInt16
    let clock: ScriptedClock
    let writer: HeldPromptScheduleResponseSender

    static func make() async throws -> Self {
        typealias W = PerWindowWorkspaceFixture
        let world = try PromptScheduleStoreFixture.make()
        let writer = HeldPromptScheduleResponseSender()
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: world.panes,
            portFactory: { FakeChildProcessPort() }, locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(), spawnPermittedOverride: true,
            quitDrainDuration: 0.05, windowStore: FakeWindowStore(), apiChatStore: FakeAPIChatStore(),
            attentionNotifier: FakeAttentionNotifier(), peerMessageStore: world.store,
            attentionListener: HookListener(responseSender: writer.sender))
        let clock = ScriptedClock(PromptScheduleStoreFixture.now)
        workspace.attention.now = { clock.read() }
        workspace.promptScheduleNowForTesting = { clock.read() }
        workspace.loadPersistedState()
        workspace.attention.start()
        var finishedSetup = false
        defer { if !finishedSetup { workspace.attention.stop() } }
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready)
        guard case .ready(let port) = workspace.attention.listenerState else { throw CancellationError() }
        let workstream = try W.createWorkstream(workspace, "Held schedule response")
        W.openWindow(workspace, hosting: [workstream])
        let pane = try W.openRunningPane(workspace, "Scheduled recipient", in: workstream)
        let paneID = pane.id
        try #require(workspace.peerDeliveryTarget(for: paneID) != nil)
        let persistedPaneCount = try await world.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM pane WHERE id = ?", arguments: [paneID])
        }
        try #require(persistedPaneCount == 1, "the running recipient belongs to the same SQLite owner")
        finishedSetup = true
        return Self(world: world, workspace: workspace, pane: pane, port: port, clock: clock, writer: writer)
    }

    func request(_ id: PeerMessageID) throws -> Task<MessagingRouteTests.CurlResult, Never> {
        let session = try #require(pane.claudeSessionID)
        let body = try JSONEncoder().encode(["hook_event_name": "UserPromptSubmit",
            "session_id": session.uuidString, "cwd": pane.identity.folderPath,
            "prompt": PromptScheduleDeliveryFixture.nudge(id)])
        let headers = HookConfigWriter.attemptDirectory(paneID: pane.id, attempt: 1).appendingPathComponent("headers").path
        return Task {
            let result = await MessagingRouteTests.curl(port: port, path: "/deliver", headersPath: headers,
                body: String(decoding: body, as: UTF8.self))
            writer.requestFinished()
            return result
        }
    }

    func stop() {
        writer.cleanUp()
        workspace.attention.stop()
    }
}
