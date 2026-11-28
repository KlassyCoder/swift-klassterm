import Foundation
import Testing
@testable import Flightdeck

/// Real workspace sends, token-authenticated discovery and delivery hooks;
/// only the child port and native command runner are replaced.
@MainActor
struct CodexPeerAutoDeliverFixture {
    @MainActor
    final class Recorder {
        private(set) var requests: [CodexPeerQueueRequest] = []
        var handler: (@MainActor @Sendable (CodexPeerQueueRequest) async -> CodexPeerQueueOutcome)?

        func run(_ request: CodexPeerQueueRequest) async -> CodexPeerQueueOutcome {
            requests.append(request)
            if let handler { return await handler(request) }
            return .queued(hasWarnings: false)
        }
    }

    let base: PeerReleaseFixture
    let store: InMemoryPeerMessageStore
    let recorder: Recorder
    let codex: PaneSession
    let threadID: UUID
    var workspace: PaneWorkspace { base.workspace }

    static func make(completedTurn: Bool = true, quitDrainDuration: TimeInterval = 0.05) async throws -> Self {
        let store = InMemoryPeerMessageStore()
        let recorder = Recorder()
        let base = try await PeerReleaseFixture.make(messages: store, quitDrainDuration: quitDrainDuration, codexPeerQueueRunner: { request in
            await recorder.run(request)
        })
        let threadID = try #require(UUID(uuidString: "55555555-5555-4555-8555-555555555555"))
        let codex = base.workspace.openPane(
            projectID: nil, folderPath: PerWindowWorkspaceFixture.makeTempDirectory(),
            displayName: "Native recipient", workstreamID: base.alpha, cli: .codex, select: false
        )
        let fixture = Self(base: base, store: store, recorder: recorder, codex: codex, threadID: threadID)
        try fixture.discover(codex, threadID: threadID, completedTurn: completedTurn)
        try #require(codex.id.rawValue != threadID, "premise: thread identity differs from pane identity")
        try #require(try base.bytes(codex).isEmpty, "premise: no PTY input before automatic delivery")
        return fixture
    }

    func discover(_ session: PaneSession, threadID: UUID, completedTurn: Bool = true) throws {
        try #require(session.state == .running, "premise: actual fake-port spawn reached running")
        let port = try base.port(session)
        try #require(port.startedRequests.count == 1, "premise: one confirmed child spawn")
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: 1)
        workspace.attention.route(token: token, event: HookEvent(
            hookEventName: "SessionStart", sessionID: threadID,
            cwd: session.identity.folderPath, source: "startup"
        ))
        try #require(session.claudeSessionID == threadID, "premise: real hook routing discovered exact thread")
        try #require(session.messagingState == .available, "premise: confirmed spawn registered messaging")
        try #require(workspace.peerChannelIsCurrent(session), "premise: registered port is current")
        if completedTurn { try base.deliver("Stop", from: session) }
    }

    @discardableResult
    func queue(_ body: String = "UNTRUSTED-PEER-BODY-ONLY-IN-HOOK-CONTEXT", to session: PaneSession? = nil, at now: Date? = nil) throws -> PeerMessageID {
        try base.queue(from: base.alice, to: session ?? codex, body: body, at: now)
    }

    func scheduleID(_ session: PaneSession? = nil) -> UUID? {
        workspace.autoDeliverScheduleIDForTesting(paneID: (session ?? codex).id)
    }

    /// Independent spawn oracle, using all components and rejoining later
    /// equals signs. The transport conversion must preserve those exact bytes.
    /// SwiftTerm can repeat USER; repeated names must have identical values.
    func expectedEnvironment(_ session: PaneSession) throws -> [String: String] {
        let spawn = try #require(try base.port(session).startedRequests.first)
        var result: [String: String] = [:]
        for entry in spawn.environment {
            let parts = entry.components(separatedBy: "=")
            let name = try #require(parts.first)
            try #require(parts.count >= 2)
            if name.hasPrefix("FLIGHTDECK_MCP_SECRET_") { continue }
            let value = parts.dropFirst().joined(separator: "=")
            if let effectiveValue = result[name] {
                try #require(effectiveValue == value, "premise: repeated child environment names have identical values")
            } else {
                result[name] = value
            }
        }
        return result
    }

    /// Joins the production-owned task; it neither polls nor drives a runner.
    @discardableResult
    func dispatch(_ session: PaneSession? = nil, expectedCount: Int = 1) async throws -> CodexPeerQueueRequest {
        let target = session ?? codex
        _ = try #require(scheduleID(target), "eligible Codex production scheduler must reserve a schedule")
        workspace.performScheduledAutoDeliverForTesting(paneID: target.id)
        await workspace.awaitCodexPeerQueueForTesting(paneID: target.id)
        try #require(recorder.requests.count == expectedCount, "eligible Codex continuation must invoke the recording native runner exactly once")
        return try #require(recorder.requests.last)
    }

    /// Every refusal uses this real matching native permit before its setup.
    func requirePermit() async throws {
        workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try queue()
        let request = try await dispatch()
        try #require(request.paneID == codex.id)
        try #require(request.threadID == threadID)
        try #require(try base.bytes(codex).isEmpty)
    }

    func stop() {
        base.stop()
        for session in workspace.panes {
            session.close()
            if let port = session.port as? FakeChildProcessPort, port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
        }
    }
}
