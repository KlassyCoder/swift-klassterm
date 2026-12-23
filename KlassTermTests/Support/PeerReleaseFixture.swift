import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Slice C: one workspace for the release,
/// auto-deliver and log suites.
///
/// Workstream "Alpha" (hosted in a KEY window, so `selectPane(id:)`
/// discharges needs-you the way a visit does) holds Dora (Claude, restored
/// `.dormant` from the seeded store) and Alice, Bert and Cleo (Claude,
/// spawned AFTER the workspace's own loopback listener is ready, so each
/// holds a registered token and `messagingState == .available`). Messages
/// are sent through the production MCP router; `/deliver` requests go
/// through the closure the workspace itself wired onto `attention`.
///
/// Every test that uses this stays synchronous after `make()` returns, so
/// the release's own 150 ms return and auto-deliver's 2 s schedule can
/// never run between a test's steps; the tests drive those continuations
/// through the two `...ForTesting` entry points.
///
/// Amendment 2: `make()` delivers one main-session `Stop` per spawned pane
/// (F1, O13), and every `UserPromptSubmit` it sends carries a `prompt`
/// (F6). Both are input changes; no existing expectation changes.
@MainActor
struct PeerReleaseFixture {
    typealias W = PerWindowWorkspaceFixture
    typealias R = MCPToolRouterTests

    /// Plan section 3.7's nudge line, written out here (independent of
    /// `PeerMessageText.releaseNudge`).
    static let nudgeLine = "KlassTerm: peer messages are waiting; they are attached to this prompt as untrusted peer content."
    static var nudgeBytes: [UInt8] { Array(nudgeLine.utf8) }

    let workspace: PaneWorkspace
    let window: WindowID
    let alpha: WorkstreamID
    let alice: PaneSession
    let bert: PaneSession
    let cleo: PaneSession
    let dora: PaneSession
    let router: MCPToolRouter

    /// `messages` (Auto-Deliver Default Plan Amendment 1): the store the
    /// workspace is built over, so a test can hold its own reference to it
    /// (for example to set `failNextOverridesLoad`). `nil` (the default)
    /// builds a fresh store here, in the main-actor body, keeping every
    /// existing caller unchanged; a default argument of
    /// `InMemoryPeerMessageStore()` would be evaluated nonisolated and
    /// cannot call that `@MainActor` initializer.
    static func make(messages: InMemoryPeerMessageStore? = nil, quitDrainDuration: TimeInterval = 0.05, codexPeerQueueRunner: (@MainActor @Sendable (CodexPeerQueueRequest) async -> CodexPeerQueueOutcome)? = nil) async throws -> PeerReleaseFixture {
        let seed = FakeWorkstreamStore()
        let alpha = try seed.createWorkstream(name: "Alpha")
        let doraRecord = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Dora", claudeSessionId: UUID(), cli: .claude, ordinal: 0)
        _ = try seed.insertPane(doraRecord)
        let workspace = try R.makeWorkspace(seed: seed, messages: messages ?? InMemoryPeerMessageStore(), quitDrainDuration: quitDrainDuration, codexPeerQueueRunner: codexPeerQueueRunner)
        workspace.loadPersistedState()
        guard case .terminal(let dora)? = workspace.runtime(id: doraRecord.id) else {
            Issue.record("fixture premise: Dora restored as a terminal pane")
            throw CancellationError()
        }
        try #require(dora.state == .dormant, "fixture premise: Dora is dormant")

        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready, "fixture premise: the workspace's listener reached .ready")
        let window = W.openWindow(workspace, hosting: [alpha.id], key: true)
        let alice = try W.openRunningPane(workspace, "Alice", in: alpha.id)
        let bert = try W.openRunningPane(workspace, "Bert", in: alpha.id)
        let cleo = try W.openRunningPane(workspace, "Cleo", in: alpha.id)
        for session in [alice, bert, cleo] {
            try #require(session.messagingState == .available, "fixture premise: \(session.displayName) is registered with the MCP server")
            try #require(session.attention == .idle, "fixture premise: \(session.displayName) is idle")
        }
        let fixture = PeerReleaseFixture(workspace: workspace, window: window, alpha: alpha.id, alice: alice, bert: bert, cleo: cleo, dora: dora, router: MCPToolRouter(directory: workspace, messages: workspace.messages))
        // Amendment 2, F1 (O13): the gate opens only after a main-session
        // `Stop` from the pane's current token in this generation, so each
        // spawned pane completes one turn through the production `/deliver`
        // closure. Never set by hand.
        for session in [alice, bert, cleo] {
            try fixture.deliver("Stop", from: session)
        }
        return fixture
    }

    func stop() {
        workspace.attention.stop()
    }

    func port(_ session: PaneSession) throws -> FakeChildProcessPort {
        try W.port(for: session)
    }

    /// Every byte written to `session`'s PTY, in order.
    func bytes(_ session: PaneSession) throws -> [UInt8] {
        try port(session).sentData.flatMap { $0 }
    }

    struct Sent {
        let status: String
        let reason: String?
        let hop: Int?
        let id: PeerMessageID?
    }

    /// `send_message` through the production router, as `from`.
    @discardableResult
    func send(from sender: PaneSession, to recipient: PaneSession, body: String, at now: Date? = nil) throws -> Sent {
        let encodedBody = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
        let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"toPaneId\":\"\(recipient.id.rawValue.uuidString)\",\"body\":\(encodedBody)}}}"
        let response = router.handle(callerPane: sender.id, callerToken: SpawnToken.mint(), body: Data(request.utf8), at: now ?? Date())
        let responseBody = try #require(response.body, "send_message answered")
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: responseBody)
        let text = try #require(envelope.result?.content?.first?.text, "a tool result")
        let output = try JSONDecoder().decode(R.SendOutput.self, from: Data(text.utf8))
        return Sent(status: output.status, reason: output.reason, hop: output.hop, id: output.messageId.flatMap(UUID.init(uuidString:)).map { PeerMessageID(rawValue: $0) })
    }

    /// A send that must queue; returns its id.
    func queue(from sender: PaneSession, to recipient: PaneSession, body: String, at now: Date? = nil) throws -> PeerMessageID {
        let sent = try send(from: sender, to: recipient, body: body, at: now)
        try #require(sent.status == "queued", "fixture premise: the send queued (\(sent.reason ?? "no reason"))")
        return try #require(sent.id, "fixture premise: the queued send has an id")
    }

    /// `receive_messages` through the production router, as `session`.
    func receive(as session: PaneSession) throws {
        let request = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"receive_messages","arguments":{}}}"#
        let response = router.handle(callerPane: session.id, callerToken: SpawnToken.mint(), body: Data(request.utf8), at: Date())
        try #require(response.status == 200, "receive_messages answered")
    }

    /// The prompt a `UserPromptSubmit` fixture carries when a test names
    /// none: an ordinary human string (Amendment 2, F6 and section 5 item 3:
    /// a `UserPromptSubmit` with no `prompt` classifies `.unknown` and no
    /// longer resets the hop chain, so the fixture supplies one).
    static let humanPrompt = "hello"

    /// A main-session `/deliver` request from `session`'s own token, through
    /// the closure the workspace wired onto `attention`, with the raw body
    /// the listener would pass. `prompt` is included on `UserPromptSubmit`
    /// (default `humanPrompt`); `attempt` names the spawn whose token is
    /// used (a respawn is attempt 2). `acceptedAt` can share an injected
    /// attention clock; existing callers keep the real-time default.
    ///
    /// Worktree Main Session Delivery (additive; every default reproduces
    /// the request this built before): `cwd` (default the pane folder) and
    /// `sessionID` (default `session.claudeSessionID`) go into BOTH the
    /// `HookEvent` and the JSON body, so the two can never disagree.
    /// `omitSessionID` leaves `session_id` out of both (and then needs no
    /// minted id). `agentID` and `source` are added to both only when
    /// given. `rawBody` replaces the encoded body byte for byte (the
    /// trailing-junk row); the event is still built from the other values.
    ///
    /// Idle Reconcile Delivery (additive): `promptID` goes into BOTH the
    /// `HookEvent` and the JSON body (`prompt_id`) only when given.
    @discardableResult
    func deliver(
        _ eventName: String,
        from session: PaneSession,
        prompt: String? = nil,
        attempt: Int = 1,
        acceptedAt: Date = Date(),
        cwd: String? = nil,
        sessionID: UUID? = nil,
        omitSessionID: Bool = false,
        agentID: String? = nil,
        source: String? = nil,
        rawBody: Data? = nil,
        promptID: String? = nil
    ) throws -> DeliveryAnswer {
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: session.id, attempt: attempt)
        let eventSessionID: UUID?
        if omitSessionID {
            eventSessionID = nil
        } else if let sessionID {
            eventSessionID = sessionID
        } else {
            eventSessionID = try #require(session.claudeSessionID, "fixture premise: a Claude session id was minted")
        }
        let eventCWD = cwd ?? session.identity.folderPath
        let event = HookEvent(hookEventName: eventName, sessionID: eventSessionID, promptID: promptID, agentID: agentID, cwd: eventCWD, source: source)
        var object: [String: String] = [
            "hook_event_name": eventName,
            "cwd": eventCWD,
        ]
        if let eventSessionID {
            object["session_id"] = eventSessionID.uuidString
        }
        if let agentID {
            object["agent_id"] = agentID
        }
        if let source {
            object["source"] = source
        }
        if let promptID {
            object["prompt_id"] = promptID
        }
        if eventName == "UserPromptSubmit" {
            object["prompt"] = prompt ?? Self.humanPrompt
        }
        let body = try rawBody ?? JSONEncoder().encode(object)
        let handler = try #require(workspace.attention.onDeliveryRequest, "the workspace wires /deliver")
        return handler(token, event, body, acceptedAt)
    }

    /// Worktree Main Session Delivery: creates
    /// `<folder>/.claude/worktrees/<name>/KlassCRM` on disk and returns it,
    /// after requiring that it resolves inside `folder` AND under
    /// `<folder>/.claude/worktrees`, both by the production
    /// `CanonicalPathGuard.contains` and by an independent `realpath(3)`
    /// prefix check. Without the directory, base would refuse the event for
    /// the wrong reason (containment fails closed on a missing path).
    static func worktreeCWD(inFolder folder: String, name: String) throws -> String {
        let worktrees = folder + "/.claude/worktrees"
        let path = worktrees + "/" + name + "/KlassCRM"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let canonicalFolder = try #require(Self.realPath(folder), "fixture premise: the pane folder resolves")
        let canonicalPath = try #require(Self.realPath(path), "fixture premise: the worktree cwd resolves")
        try #require(canonicalPath.hasPrefix(canonicalFolder + "/"), "fixture premise: realpath puts the worktree cwd inside the pane folder")
        try #require(canonicalPath.hasPrefix(canonicalFolder + "/.claude/worktrees/"), "fixture premise: realpath puts the worktree cwd under .claude/worktrees")
        try #require(CanonicalPathGuard.contains(folder, path), "fixture premise: the production guard puts the worktree cwd inside the pane folder")
        try #require(CanonicalPathGuard.contains(worktrees, path), "fixture premise: the production guard puts the worktree cwd under .claude/worktrees")
        return path
    }

    /// `worktreeCWD(inFolder:name:)` for `session`'s own folder.
    func worktreeCWD(_ session: PaneSession, name: String = "wt-1") throws -> String {
        try Self.worktreeCWD(inFolder: session.identity.folderPath, name: name)
    }

    /// `realpath(3)` with a C-allocated buffer, `nil` on failure.
    private static func realPath(_ path: String) -> String? {
        guard let resolved = path.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Raises needs-you on an IDLE pane the way the app can: a `Notification`
    /// of type `permission_prompt`, which raises today and keeps raising after
    /// `background-agent-attention` merges (that branch stops only
    /// `idle_prompt`). Unlike a bare `PermissionRequest`, it adopts no prompt
    /// id, so a visit returns the pane to `.idle`. Premises: the raise took,
    /// and no turn became active.
    func raiseIdleNeedsYou(_ session: PaneSession) throws {
        session.applyHookEvent(HookEvent(hookEventName: "Notification", notificationType: "permission_prompt"))
        try #require(session.attention == .needsYou, "fixture premise: the permission_prompt Notification raised needs-you on \(session.displayName)")
        try #require(session.attentionSignal.activePromptID == nil, "fixture premise: the raise started no turn on \(session.displayName)")
    }

    /// Bert holding hop 3 by a live chain: Alice->Bert (1), Bert pulls,
    /// Bert->Cleo (2), Cleo pulls, Cleo->Bert (3), Bert pulls. Premise:
    /// his next send is hop 4.
    func putBertAtHopThree() throws {
        _ = try queue(from: alice, to: bert, body: "chain one")
        try receive(as: bert)
        _ = try queue(from: bert, to: cleo, body: "chain two")
        try receive(as: cleo)
        _ = try queue(from: cleo, to: bert, body: "chain three")
        try receive(as: bert)
    }
}
