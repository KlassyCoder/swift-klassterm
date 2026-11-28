import Foundation
import Testing
@testable import Flightdeck

/// Name lookup batch 2: real workspace directory, wire router and MessageCenter.
/// Rate policy is the approved sibling plan's burst 6 / refill 20 s. Hop is
/// diagnostic; N18's old hop-refusal arm is superseded by that sibling plan.
@MainActor
@Suite("Peer names through messaging")
struct PeerNameMessagingTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture
    private typealias R = MCPToolRouterTests
    private let t0 = F.t0

    private final class QueuedCalls { var panes: [PaneID] = [] }

    private struct World {
        let workspace: PaneWorkspace
        let store: InMemoryPeerMessageStore
        let router: MCPToolRouter
        let alpha: WorkstreamID
        let beta: WorkstreamID
        let caller: PaneSession
        let peer: PaneSession
        let other: PaneSession
        let queued: QueuedCalls
    }

    private struct Answer {
        let isError: Bool
        let text: String
        var json: JSONValue? { try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
    }

    private struct List: Decodable {
        let workstreamId: String
        let sessions: [PeerSessionSummary]
    }

    private func world() throws -> World {
        let store = InMemoryPeerMessageStore()
        let workspace = try R.makeWorkspace(seed: FakeWorkstreamStore(), messages: store)
        workspace.loadPersistedState()
        let alpha = try W.createWorkstream(workspace, "Alpha")
        let beta = try W.createWorkstream(workspace, "Beta")
        W.openWindow(workspace, hosting: [alpha, beta])
        let caller = try W.openRunningPane(workspace, "Caller", in: alpha)
        let peer = workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Project", workstreamID: alpha, cli: .codex, select: false)
        try #require(peer.state == .running)
        let other = try W.openRunningPane(workspace, "Other", in: beta)
        let queued = QueuedCalls()
        workspace.messages.onQueued = { queued.panes.append($0) }
        return World(workspace: workspace, store: store, router: MCPToolRouter(directory: workspace, messages: workspace.messages), alpha: alpha, beta: beta, caller: caller, peer: peer, other: other, queued: queued)
    }

    private func title(_ pane: PaneSession, _ value: String) throws {
        let source: String
        if pane.cli == .claude {
            if pane.mainSessionTranscriptPath == nil {
                let sessionID = try #require(pane.claudeSessionID)
                let path = TestScratch.root.appendingPathComponent("name-fixture-\(pane.id.rawValue.uuidString).jsonl").path
                _ = pane.applyConversationAdoption(for: HookEvent(hookEventName: "SessionStart", sessionID: sessionID, transcriptPath: path), isMainSession: true)
            }
            source = try #require(pane.mainSessionTranscriptPath)
        } else {
            source = "codex:name-fixture"
        }
        try #require(pane.noteSessionTitle(RankedTitle(title: value, tier: .customTitle), forSource: source))
        try #require(pane.sessionTitle == value, "premise: live title applied")
    }

    private func request(tool: String, arguments: [String: JSONValue]) throws -> Data {
        try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .number(7), "method": .string("tools/call"),
            "params": .object(["name": .string(tool), "arguments": .object(arguments)])
        ]))
    }

    private func call(_ router: MCPToolRouter, caller: PaneID, tool: String = "send_message", arguments: [String: JSONValue] = [:], at now: Date? = nil) throws -> Answer {
        let response = router.handle(callerPane: caller, callerToken: SpawnToken.mint(), body: try request(tool: tool, arguments: arguments), at: now ?? t0)
        try #require(response.status == 200)
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: try #require(response.body))
        let result = try #require(envelope.result)
        return Answer(isError: result.isError ?? false, text: try #require(result.content?.first?.text))
    }

    private func named(_ name: String, body: String = "hello", scope: WorkstreamID? = nil) -> [String: JSONValue] {
        var args: [String: JSONValue] = ["toName": .string(name), "body": .string(body)]
        if let scope { args["workstreamId"] = .string(scope.rawValue.uuidString) }
        return args
    }

    private func byID(_ id: PaneID, body: String = "hello") -> [String: JSONValue] {
        ["toPaneId": .string(id.rawValue.uuidString), "body": .string(body)]
    }

    @discardableResult
    private func queued(_ answer: Answer, in world: World, to recipient: PaneID, body: String = "hello", center: MessageCenter? = nil) throws -> PeerMessageID {
        #expect(!answer.isError, "queued send is not a tool error: \(answer.text)")
        #expect(answer.json?["status"] == .string("queued"), "expected queued JSON: \(answer.text)")
        let raw = try #require(answer.json?["messageId"]?.stringValue, "queued JSON names its durable row: \(answer.text)")
        let id = PeerMessageID(rawValue: try #require(UUID(uuidString: raw)))
        let record = try #require((center ?? world.workspace.messages).record(id))
        #expect(record.state == .queued)
        #expect(record.recipientPaneID == recipient)
        #expect(record.senderPaneID == world.caller.id)
        #expect(record.body == body)
        return id
    }

    private func listed(_ world: World, scope: WorkstreamID? = nil) throws -> List {
        let args: [String: JSONValue] = scope.map { ["workstreamId": .string($0.rawValue.uuidString)] } ?? [:]
        let answer = try call(world.router, caller: world.caller.id, tool: "list_sessions", arguments: args)
        try #require(!answer.isError)
        return try JSONDecoder().decode(List.self, from: Data(answer.text.utf8))
    }

    private func nameFailure(_ answer: Answer, reason: String, name: String, scope: WorkstreamID, candidates: [PaneID] = []) {
        #expect(answer.isError)
        #expect(answer.json?["status"] == .string("refused"), "resolution error JSON: \(answer.text)")
        #expect(answer.json?["reason"] == .string(reason))
        #expect(answer.json?["name"] == .string(name))
        #expect(answer.json?["workstreamId"] == .string(scope.rawValue.uuidString.lowercased()))
        let values: [JSONValue]
        if case .array(let rows)? = answer.json?["candidates"] { values = rows }
        else { Issue.record("resolution error carries candidates array: \(answer.text)"); return }
        #expect(values.compactMap { $0["paneId"]?.stringValue?.lowercased() } == candidates.map(F.lower))
    }

    /// N1/N2/N3. Production edit: fill discovery from displayName, omit
    /// sessionTitle, alias the old project name, or retain UUID-only parsing.
    @Test func liveClaudeAndCodexLabelsAndFallbackEnterTheRealSendPath() throws {
        let w = try world()
        let claude = try W.openRunningPane(w.workspace, "Project", in: w.alpha)
        try title(w.peer, "Codex Repair")
        try title(claude, "Claude Repair")
        try #require(w.peer.displayName == claude.displayName && w.peer.id != claude.id)
        let sessions = try listed(w).sessions
        for (pane, name, cli) in [(w.peer, "Codex Repair", "codex"), (claude, "Claude Repair", "claude")] {
            let summary = try #require(sessions.first { $0.paneId.lowercased() == F.lower(pane.id) })
            #expect(summary.name == name)
            #expect(summary.sessionTitle == name)
            #expect(summary.displayName == "Project")
            #expect(summary.cli == cli)
        }
        let fallback = try W.openRunningPane(w.workspace, "Fallback", in: w.alpha)
        try #require(fallback.sessionTitle == nil)
        let fallbackSummary = try #require(try listed(w).sessions.first { $0.paneId.lowercased() == F.lower(fallback.id) })
        #expect(fallbackSummary.name == "Fallback")
        #expect(fallbackSummary.sessionTitle == nil) // Characterization, paired with name.
        try queued(call(w.router, caller: w.caller.id, arguments: named("Codex Repair")), in: w, to: w.peer.id)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Claude Repair")), in: w, to: claude.id)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Fallback")), in: w, to: fallback.id)
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Project")), reason: "recipientNameNotFound", name: "Project", scope: w.alpha)
        #expect(try w.store.loadAll().count == 3)
        #expect(w.queued.panes == [w.peer.id, claude.id, fallback.id])
    }

    /// N4. Production edit: search globally on a default-scope miss, or
    /// ignore explicit scope and select the caller's own duplicate.
    @Test func namesStayInTheCurrentWorkstreamUnlessExplicitlyScoped() throws {
        let w = try world()
        try title(w.peer, "Repair")
        try title(w.other, "Repair")
        try #require(w.peer.workstreamID != w.other.workstreamID)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair", scope: w.beta)), in: w, to: w.other.id)
        try title(w.other, "Only Beta")
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Only Beta")), reason: "recipientNameNotFound", name: "Only Beta", scope: w.alpha)
        #expect(try w.store.loadAll().count == 2)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Only Beta", scope: w.beta)), in: w, to: w.other.id)
    }

    /// N11 wire integration. Production edit: case-fold, prefix-match,
    /// recognize display suffixes, or escape a decoded label before lookup.
    @Test(arguments: ["Repair", "repair", "Repair extra", "Repair #1", "Repair \"quoted\"\nnext", "Repair\\path"])
    func exactLabelsRoundTripThroughTheProductionListAndSend(name: String) throws {
        let w = try world()
        try title(w.peer, name)
        let summary = try #require(try listed(w).sessions.first { $0.paneId.lowercased() == F.lower(w.peer.id) })
        #expect(summary.name == name)
        #expect(summary.sessionTitle == name)
        try queued(call(w.router, caller: w.caller.id, arguments: named(name)), in: w, to: w.peer.id)
        let different = name + " extra"
        try #require(different != name)
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named(different)), reason: "recipientNameNotFound", name: different, scope: w.alpha)
        #expect(try w.store.loadAll().count == 1)
        #expect(w.queued.panes == [w.peer.id])
    }

    /// N11 Unicode integration. Production edit: compare UTF-8 bytes,
    /// rather than Swift's canonically equivalent String equality.
    @Test func canonicallyEquivalentSelectorsReachTheSamePaneThroughTheRouter() throws {
        let w = try world()
        let composed = "Caf\u{00E9}"
        let decomposed = "Cafe\u{0301}"
        try #require(composed == decomposed && Array(composed.utf8) != Array(decomposed.utf8))
        try title(w.peer, composed)
        try queued(call(w.router, caller: w.caller.id, arguments: named(decomposed)), in: w, to: w.peer.id)
    }

    /// N5/N7. Production edit: choose the first duplicate, reverse candidate
    /// order, omit candidate metadata, or cache ambiguity after rename/delete.
    @Test(arguments: [false, true])
    func ambiguityClearsAfterRenameOrDeletion(deleteDuplicate: Bool) throws {
        let w = try world()
        let duplicate = try W.openRunningPane(w.workspace, "Duplicate project", in: w.alpha)
        try title(w.peer, "Repair")
        try title(duplicate, "Repair")
        let before = try listed(w).sessions
        try #require(before.contains { $0.paneId.lowercased() == F.lower(w.peer.id) })
        try #require(before.contains { $0.paneId.lowercased() == F.lower(duplicate.id) })
        let ids = before.filter { $0.paneId.lowercased() == F.lower(w.peer.id) || $0.paneId.lowercased() == F.lower(duplicate.id) }.compactMap { UUID(uuidString: $0.paneId).map(PaneID.init) }
        try #require(ids.count == 2)
        let answer = try call(w.router, caller: w.caller.id, arguments: named("Repair"))
        nameFailure(answer, reason: "ambiguousRecipientName", name: "Repair", scope: w.alpha, candidates: ids)
        if case .array(let candidates)? = answer.json?["candidates"] {
            for (id, display, cli) in [(w.peer.id, "Project", "codex"), (duplicate.id, "Duplicate project", "claude")] {
                let row = try #require(candidates.first { $0["paneId"]?.stringValue?.lowercased() == F.lower(id) })
                #expect(row["name"] == .string("Repair"))
                #expect(row["displayName"] == .string(display))
                #expect(row["cli"] == .string(cli))
                #expect(row["lifecycle"] == .string("running"))
            }
        }
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        if deleteDuplicate { w.workspace.closePane(id: duplicate.id) }
        else { try title(duplicate, "Renamed") }
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
        #expect(w.queued.panes == [w.peer.id])
    }

    /// N5 reversed roster. Production edit: return the first matching
    /// roster entry, or sort candidates instead of preserving directory order.
    @Test(arguments: [false, true])
    func ambiguityPreservesBothRosterOrders(reverse: Bool) throws {
        let w = try world()
        let duplicate = try W.openRunningPane(w.workspace, "Duplicate", in: w.alpha)
        try title(w.peer, "Repair")
        try title(duplicate, "Repair")
        // Reorder through production workspace membership, not a fake roster.
        if reverse {
            w.workspace.movePane(id: w.peer.id, toWorkstream: w.beta)
            w.workspace.movePane(id: w.peer.id, toWorkstream: w.alpha)
        }
        let ordered = try listed(w).sessions.filter { $0.paneId.lowercased() == F.lower(w.peer.id) || $0.paneId.lowercased() == F.lower(duplicate.id) }
        let expected: [PaneID] = reverse ? [duplicate.id, w.peer.id] : [w.peer.id, duplicate.id]
        try #require(ordered.map { $0.paneId.lowercased() } == expected.map(F.lower), "premise: both roster orders constructed")
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Repair")), reason: "ambiguousRecipientName", name: "Repair", scope: w.alpha, candidates: expected)
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        try title(duplicate, "Renamed")
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
    }

    /// N6. Production edit: exclude the sender to break an ambiguity, or
    /// treat a sole caller match as name-not-found rather than selfAddressed.
    @Test func theCallerParticipatesInAmbiguityAndSelfSendUsesTheExistingGuard() throws {
        let w = try world()
        try title(w.caller, "Repair")
        try title(w.peer, "Repair")
        let order = try listed(w).sessions.filter { $0.paneId.lowercased() == F.lower(w.caller.id) || $0.paneId.lowercased() == F.lower(w.peer.id) }.compactMap { UUID(uuidString: $0.paneId).map(PaneID.init) }
        try #require(order.count == 2)
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Repair")), reason: "ambiguousRecipientName", name: "Repair", scope: w.alpha, candidates: order)
        #expect(try w.store.loadAll().isEmpty)
        try title(w.peer, "Peer")
        let selfSend = try call(w.router, caller: w.caller.id, arguments: named("Repair"))
        #expect(!selfSend.isError)
        #expect(selfSend.json?["reason"] == .string("selfAddressed"))
        let refused = try #require(try w.store.loadAll().first)
        #expect(refused.state == .refused)
        #expect(refused.refusal == .selfAddressed)
        #expect(w.queued.panes.isEmpty)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Peer")), in: w, to: w.peer.id)
    }

    /// N8/N19/N20/N21. Production edit: freeze a roster, retain old aliases,
    /// or resolve a queued row's mutable name again after it was admitted.
    @Test func renamesAndNameReuseAffectOnlyTheNextLookup() throws {
        let w = try world()
        let successor = try W.openRunningPane(w.workspace, "Successor", in: w.alpha)
        try title(w.peer, "Old")
        try title(successor, "Other")
        let oldList = try listed(w)
        #expect(oldList.sessions.first { $0.paneId.lowercased() == F.lower(w.peer.id) }?.name == "Old")
        let first = try queued(call(w.router, caller: w.caller.id, arguments: named("Old", body: "before rename")), in: w, to: w.peer.id, body: "before rename")
        try title(w.peer, "New")
        #expect(try listed(w).sessions.first { $0.paneId.lowercased() == F.lower(w.peer.id) }?.name == "New")
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Old")), reason: "recipientNameNotFound", name: "Old", scope: w.alpha)
        try queued(call(w.router, caller: w.caller.id, arguments: named("New")), in: w, to: w.peer.id)
        try title(successor, "Old")
        try queued(call(w.router, caller: w.caller.id, arguments: named("Old")), in: w, to: successor.id)
        #expect(w.workspace.messages.record(first)?.recipientPaneID == w.peer.id)
        #expect(w.workspace.messages.record(first)?.createdAt == t0)
        let pulled = try call(w.router, caller: w.peer.id, tool: "receive_messages")
        let output = try JSONDecoder().decode(R.ReceiveOutput.self, from: Data(pulled.text.utf8))
        #expect(output.messages.joined().contains("before rename"))
        #expect(output.messages.joined().contains(F.lower(first)))
        #expect(w.workspace.messages.record(first)?.state == .offered)
        let successorPull = try call(w.router, caller: successor.id, tool: "receive_messages")
        #expect(!successorPull.text.contains("before rename"))
        #expect(w.queued.panes == [w.peer.id, w.peer.id, successor.id])
    }

    /// N9/N20 deletion. Production edit: retain a removed recipient in lookup
    /// or omit the existing recipientDeleted transition for its queued row.
    @Test func removingARecipientInvalidatesLookupAndTerminalizesItsQueue() throws {
        let w = try world()
        try title(w.peer, "Repair")
        let id = try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
        w.workspace.closePane(id: w.peer.id)
        try #require(w.workspace.peerEndpoint(for: w.peer.id) == nil)
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Repair")), reason: "recipientNameNotFound", name: "Repair", scope: w.alpha)
        #expect(try w.store.loadAll().count == 1)
        #expect(w.queued.panes == [w.peer.id])
        #expect(w.workspace.messages.record(id)?.state == .recipientDeleted)
        #expect(w.workspace.messages.record(id)?.recipientPaneID == nil)
        let replacement = try W.openRunningPane(w.workspace, "Replacement", in: w.alpha)
        try title(replacement, "Repair")
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: replacement.id)
    }

    /// N10/N20 move. Production edit: use spawn membership for lookup, apply
    /// own scope to UUID sends, or rebind an existing queue on workstream move.
    @Test func movingARecipientChangesNameScopeAndPreservesUUIDRouting() throws {
        let w = try world()
        try title(w.peer, "Repair")
        let first = try queued(call(w.router, caller: w.caller.id, arguments: named("Repair", body: "move keeps me")), in: w, to: w.peer.id, body: "move keeps me")
        w.workspace.movePane(id: w.peer.id, toWorkstream: w.beta)
        try #require(w.peer.workstreamID == w.beta)
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Repair")), reason: "recipientNameNotFound", name: "Repair", scope: w.alpha)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair", scope: w.beta)), in: w, to: w.peer.id)
        try queued(call(w.router, caller: w.caller.id, arguments: byID(w.peer.id)), in: w, to: w.peer.id) // Existing ID characterization.
        let pulled = try call(w.router, caller: w.peer.id, tool: "receive_messages")
        #expect(pulled.text.contains("move keeps me"))
        #expect(w.workspace.messages.record(first)?.state == .offered)
        #expect(w.workspace.messages.record(first)?.recipientPaneID == w.peer.id)
    }

    /// N20 expiry. Production edit: refresh createdAt on rename/move, or
    /// renew expiry by re-resolving a name. Seven days is 7*24*60*60=604800 s.
    @Test func renameAndMoveDoNotRenewQueuedExpiry() throws {
        let w = try world()
        try title(w.peer, "Old")
        let id = try queued(call(w.router, caller: w.caller.id, arguments: named("Old")), in: w, to: w.peer.id)
        try title(w.peer, "New")
        w.workspace.movePane(id: w.peer.id, toWorkstream: w.beta)
        #expect(w.workspace.messages.record(id)?.createdAt == t0)
        let pulled = try call(w.router, caller: w.peer.id, tool: "receive_messages", at: t0.addingTimeInterval(604_801))
        let output = try JSONDecoder().decode(R.ReceiveOutput.self, from: Data(pulled.text.utf8))
        #expect(output.messages.isEmpty)
        #expect(w.workspace.messages.record(id)?.state == .expired)
        #expect(w.workspace.messages.record(id)?.recipientPaneID == w.peer.id)
        try queued(call(w.router, caller: w.caller.id, arguments: named("New", scope: w.beta), at: t0.addingTimeInterval(604_801)), in: w, to: w.peer.id)
    }

    /// N12. Production edit: discard dormant/notStarted or unavailable
    /// peers, spawn on discovery, or include shell/API/unsupported distractors.
    @Test func restoredDormantTitlesStayAddressableWithoutSpawning() throws {
        let seed = FakeWorkstreamStore()
        let alpha = try seed.createWorkstream(name: "Alpha")
        let dormant = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Project", claudeSessionId: UUID(), ordinal: 0, sessionTitle: "Restored")
        let chat = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Restored", kind: .apiChat, ordinal: 1, sessionTitle: "Restored")
        let future = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Restored", kind: .unsupported("future"), ordinal: 2, sessionTitle: "Restored")
        for record in [dormant, chat, future] { _ = try seed.insertPane(record) }
        let store = InMemoryPeerMessageStore()
        let workspace = try R.makeWorkspace(seed: seed, messages: store)
        workspace.loadPersistedState()
        W.openWindow(workspace, hosting: [alpha.id])
        let caller = try W.openRunningPane(workspace, "Caller", in: alpha.id)
        let shell = workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: "Restored", workstreamID: alpha.id, cli: .shell, select: false)
        try #require(shell.state == .running)
        guard case .terminal(let session)? = workspace.runtime(id: dormant.id) else { Issue.record("restored terminal exists"); return }
        try #require(session.state == .dormant && session.sessionTitle == "Restored")
        let port = try W.port(for: session)
        let generation = port.currentGeneration
        let router = MCPToolRouter(directory: workspace, messages: workspace.messages)
        let listing = try call(router, caller: caller.id, tool: "list_sessions")
        let rows = try JSONDecoder().decode(List.self, from: Data(listing.text.utf8)).sessions
        #expect(Set(rows.map { $0.paneId.lowercased() }) == Set([F.lower(caller.id), F.lower(dormant.id)]))
        let restored = try #require(rows.first { $0.paneId.lowercased() == F.lower(dormant.id) })
        #expect(restored.name == "Restored")
        #expect(restored.sessionTitle == "Restored")
        #expect(restored.lifecycle == "dormant")
        #expect(restored.messaging == "notStarted")
        #expect(rows.first { $0.paneId.lowercased() == F.lower(caller.id) }?.messaging == "unavailable")
        let sent = try call(router, caller: caller.id, arguments: named("Restored"))
        #expect(sent.json?["status"] == .string("queued"))
        #expect(sent.json?["recipientLifecycle"] == .string("dormant"))
        let record = try #require(try store.loadAll().first)
        #expect(record.recipientPaneID == dormant.id)
        #expect(record.senderPaneID == caller.id)
        #expect(session.state == .dormant)
        #expect(port.currentGeneration == generation)
    }

    /// N12 stale. Production edit: filter the directory by current listener
    /// availability, preventing a stale but still addressable peer from queuing.
    @Test func staleMessagingDoesNotRemoveANameFromTheRoster() async throws {
        let w = try world()
        w.workspace.attention.start()
        defer { w.workspace.attention.stop() }
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = w.workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready)
        guard case .ready(let initialPort) = w.workspace.attention.listenerState else { return }
        let peer = try W.openRunningPane(w.workspace, "Stale", in: w.alpha)
        try title(peer, "Stale title")
        try #require(peer.messagingState == .available)
        w.workspace.attention.retryListener()
        let moved = await StatusLineScriptTests.awaitCondition {
            if case .ready(let port) = w.workspace.attention.listenerState { return port != initialPort }
            return false
        }
        try #require(moved, "premise: listener changed ports")
        let rows = try listed(w).sessions
        #expect(rows.first { $0.paneId.lowercased() == F.lower(peer.id) }?.messaging == "stale")
        try queued(call(w.router, caller: w.caller.id, arguments: named("Stale title")), in: w, to: peer.id)
    }

    /// N13. Production edit: treat a present invalid selector as absent,
    /// choose one of two selectors, or admit a request with neither selector.
    @Test(arguments: ["both", "neither", "name-null", "name-number", "name-object", "name-array", "id-null", "id-number", "id-object", "id-array"])
    func malformedRecipientSelectorsHaveNoSideEffects(shape: String) throws {
        let w = try world()
        try title(w.peer, "Repair")
        var args = named("Repair")
        switch shape {
        case "both": args["toPaneId"] = .string(w.peer.id.rawValue.uuidString)
        case "neither": args.removeValue(forKey: "toName")
        default:
            let bad: JSONValue
            if shape.hasSuffix("null") { bad = .null }
            else if shape.hasSuffix("number") { bad = .number(3) }
            else if shape.hasSuffix("object") { bad = .object([:]) }
            else { bad = .array([]) }
            let key = shape.hasPrefix("name") ? "toName" : "toPaneId"
            args = ["body": .string("hello"), key: bad]
        }
        let answer = try call(w.router, caller: w.caller.id, arguments: args)
        #expect(answer.isError)
        #expect(!answer.text.isEmpty)
        #expect(answer.text.contains("toName") || answer.text.contains("toPaneId"), "selector error identifies the selector: \(answer.text)")
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
        try queued(call(w.router, caller: w.caller.id, arguments: byID(w.peer.id)), in: w, to: w.peer.id)
        #expect(try w.store.loadAll().count == 2)
    }

    /// N13 presence XOR. Production edit: fall back to either valid selector
    /// when the other is present but null/non-string, ignoring the second key.
    @Test(arguments: ["toName", "toPaneId"], [JSONValue.null, .number(9), .object([:]), .array([])])
    func invalidPresentSelectorCannotFallBackToTheOtherArm(selector: String, value: JSONValue) throws {
        let w = try world()
        try title(w.peer, "Repair")
        var args = selector == "toName" ? byID(w.peer.id) : named("Repair")
        args[selector] = value
        let answer = try call(w.router, caller: w.caller.id, arguments: args)
        #expect(answer.isError)
        #expect(answer.text.contains("toName") && answer.text.contains("toPaneId"))
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
    }

    /// N14. Production edit: silently use own scope for malformed/unknown
    /// explicit scope, or ignore a scope attached to the UUID arm.
    @Test(arguments: ["malformed", "unknown", "null", "number", "object", "array", "id-scope"])
    func invalidExplicitScopesRefuseBeforeSending(shape: String) throws {
        let w = try world()
        try title(w.peer, "Repair")
        var args = named("Repair")
        let expected: String
        switch shape {
        case "malformed": args["workstreamId"] = .string("\(w.alpha.rawValue.uuidString) junk"); expected = "workstreamId"
        case "unknown": args["workstreamId"] = .string(WorkstreamID().rawValue.uuidString); expected = "unknown workstreamId"
        case "null": args["workstreamId"] = .null; expected = "workstreamId"
        case "number": args["workstreamId"] = .number(7); expected = "workstreamId"
        case "object": args["workstreamId"] = .object([:]); expected = "workstreamId"
        case "array": args["workstreamId"] = .array([]); expected = "workstreamId"
        default: args = byID(w.peer.id); args["workstreamId"] = .string(w.alpha.rawValue.uuidString); expected = "workstreamId"
        }
        let answer = try call(w.router, caller: w.caller.id, arguments: args)
        #expect(answer.isError)
        #expect(answer.text.contains(expected), "scope error: \(answer.text)")
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair", scope: w.alpha)), in: w, to: w.peer.id)
    }

    /// N15. Production edit: trim valid names, accept an invalid name as a
    /// miss, or default missing/non-string body rather than reject it.
    @Test(arguments: ["", " ", "\t\n", "missing-body", "body-null", "body-number", "body-object", "body-array"])
    func invalidNamesAndBodiesRefuseBeforeSending(shape: String) throws {
        let w = try world()
        try title(w.peer, " Repair ")
        var args = named(" Repair ")
        if shape == "missing-body" { args.removeValue(forKey: "body") }
        else if shape == "body-null" { args["body"] = .null }
        else if shape == "body-number" { args["body"] = .number(8) }
        else if shape == "body-object" { args["body"] = .object([:]) }
        else if shape == "body-array" { args["body"] = .array([]) }
        else { args["toName"] = .string(shape) }
        let answer = try call(w.router, caller: w.caller.id, arguments: args)
        if shape.contains("body") {
            #expect(answer.isError)
            #expect(answer.text == "body is required")
        } else {
            nameFailure(answer, reason: "invalidRecipientName", name: shape, scope: w.alpha)
        }
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        try queued(call(w.router, caller: w.caller.id, arguments: named(" Repair ")), in: w, to: w.peer.id)
    }

    /// N16 schema. Production edit: retain root required toPaneId, permit
    /// both selectors, allow workstreamId on UUID arm, or omit name guidance.
    @Test func discoveryAdvertisesTheRecipientXORAndScopeContract() throws {
        let w = try world()
        let response = w.router.handle(callerPane: w.caller.id, callerToken: SpawnToken.mint(), body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8), at: t0)
        let json = try JSONDecoder().decode(JSONValue.self, from: try #require(response.body))
        guard case .array(let tools)? = json["result"]?["tools"] else { Issue.record("tools/list has actual tool array"); return }
        try #require(tools.count == 5)
        let send = try #require(tools.first { $0["name"] == .string("send_message") })
        let schema = try #require(send["inputSchema"])
        #expect(schema["type"] == .string("object"))
        #expect(schema["required"] == .array([.string("body")]))
        #expect(schema["additionalProperties"] != .bool(false))
        for key in ["toPaneId", "toName", "workstreamId", "body", "inReplyTo"] {
            #expect(schema["properties"]?[key]?["type"] == .string("string"), "\(key) schema")
        }
        // Evaluate the actual advertised subset, so alternate valid encodings
        // of `not`/`anyOf`/`required` do not impose an implementation spelling.
        #expect(accepts(schema, keys: ["body", "toName"]))
        #expect(accepts(schema, keys: ["body", "toName", "workstreamId"]))
        #expect(accepts(schema, keys: ["body", "toPaneId"]))
        #expect(!accepts(schema, keys: ["body"]))
        #expect(!accepts(schema, keys: ["body", "toPaneId", "toName"]))
        #expect(!accepts(schema, keys: ["body", "toPaneId", "workstreamId"]))
        #expect(!accepts(schema, keys: ["toName"]))
        if case .array(let branches)? = schema["oneOf"] { #expect(branches.count == 2) }
        else { Issue.record("send schema has two oneOf selector branches") }
        let description = try #require(send["description"]?.stringValue).lowercased()
        for word in ["toname", "exact", "workstream", "default", "ambig", "list_sessions", "paneid"] { #expect(description.contains(word), "name guidance includes \(word)") }
        try title(w.peer, "Repair")
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
    }

    private func accepts(_ schema: JSONValue, keys: Set<String>) -> Bool {
        if case .array(let required)? = schema["required"], !required.compactMap(\.stringValue).allSatisfy(keys.contains) { return false }
        if let excluded = schema["not"], accepts(excluded, keys: keys) { return false }
        if case .array(let any)? = schema["anyOf"], !any.contains(where: { accepts($0, keys: keys) }) { return false }
        if case .array(let all)? = schema["allOf"], !all.allSatisfy({ accepts($0, keys: keys) }) { return false }
        if case .array(let one)? = schema["oneOf"], one.filter({ accepts($0, keys: keys) }).count != 1 { return false }
        return true
    }

    /// N16 trailing junk. Production edit: decode a name-send prefix and
    /// ignore trailing bytes. The same complete JSON body is the permit.
    @Test func trailingJunkCannotReachNameResolutionOrEnqueue() throws {
        let w = try world()
        try title(w.peer, "Repair")
        let clean = try request(tool: "send_message", arguments: named("Repair"))
        let junk = w.router.handle(callerPane: w.caller.id, callerToken: SpawnToken.mint(), body: clean + Data(" junk".utf8), at: t0)
        #expect(junk.status == 400) // Existing parser characterization.
        let envelope = try JSONDecoder().decode(R.RPCEnvelope.self, from: try #require(junk.body))
        #expect(envelope.error?.code == -32700)
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
        #expect(w.queued.panes == [w.peer.id])
    }

    /// N17. Production edit: trust sender/fromPaneId or allow an unknown
    /// caller to resolve a recipient. Listener auth stays characterized by
    /// MessagingRouteTests.anUnknownTokenOnMCPGets403AndNeverReachesTheRouter
    /// and MessagingWorkspaceWiringTests' authenticated /mcp fixture.
    @Test func onlyTheAuthenticatedCallerSuppliesSenderIdentity() throws {
        let w = try world()
        try title(w.peer, "Repair")
        let unknown = PaneID()
        try #require(w.workspace.peerEndpoint(for: unknown) == nil)
        let refused = try call(w.router, caller: unknown, arguments: named("Repair"))
        #expect(refused.isError)
        #expect(refused.text == "caller is not a known pane")
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        var args = named("Repair")
        args["fromPaneId"] = .string(w.other.id.rawValue.uuidString)
        args["sender"] = .object(["paneId": .string(w.other.id.rawValue.uuidString)])
        try #require(w.other.id != w.caller.id)
        try queued(call(w.router, caller: w.caller.id, arguments: args), in: w, to: w.peer.id)
    }

    /// N18 guards. Production edit: bypass MessageCenter validation/rate/
    /// backlog/read-only on the name arm. Each arm builds independent ID and
    /// name worlds and checks a literal refusal plus a paired allowed send.
    @Test(arguments: ["emptyBody", "bodyTooLong", "invalidCharacters", "senderRateLimit", "recipientQueueFull", "storeUnavailable"])
    func namesAndIDsUseTheSameExistingSendGuards(reason: String) throws {
        for useName in [false, true] {
            let w = try world()
            try title(w.peer, "Repair")
            var center = w.workspace.messages
            var router = w.router
            let permit = try queued(call(router, caller: w.caller.id, arguments: useName ? named("Repair") : byID(w.peer.id)), in: w, to: w.peer.id)
            try #require(center.record(permit)?.state == .queued)
            var body = "hello"
            switch reason {
            case "emptyBody": body = ""
            case "bodyTooLong": body = String(repeating: "x", count: 4_001)
            case "invalidCharacters": body = "bad\u{0000}body"
            case "senderRateLimit":
                // One permit above plus five more drains exactly burst 6.
                for _ in 0..<5 { try queued(call(router, caller: w.caller.id, arguments: byID(w.peer.id)), in: w, to: w.peer.id) }
            case "recipientQueueFull":
                // 1 existing + 49 independently seeded queued rows = cap 50.
                for _ in 0..<49 { _ = try w.store.insert(F.record(from: w.other.id, to: w.peer.id)) }
                center.load(now: t0)
                try #require(try w.store.loadAll().filter { $0.recipientPaneID == w.peer.id && !$0.state.isTerminal }.count == 50)
            case "storeUnavailable":
                center = MessageCenter(store: w.store, isReadOnly: true)
                center.load(now: t0)
                router = MCPToolRouter(directory: w.workspace, messages: center)
            default: Issue.record("unhandled guard fixture"); return
            }
            let queuedBefore = try w.store.loadAll().filter { $0.state == .queued }.count
            let callbacks = w.queued.panes.count
            let answer = try call(router, caller: w.caller.id, arguments: useName ? named("Repair", body: body) : byID(w.peer.id, body: body))
            #expect(!answer.isError, "uniquely resolved send keeps SendResult isError behavior: \(answer.text)")
            #expect(answer.json?["status"] == .string("refused"))
            #expect(answer.json?["reason"] == .string(reason))
            #expect(try w.store.loadAll().filter { $0.state == .queued }.count == queuedBefore)
            #expect(w.queued.panes.count == callbacks)
            if reason != "storeUnavailable" {
                let raw = try #require(answer.json?["messageId"]?.stringValue)
                let id = PeerMessageID(rawValue: try #require(UUID(uuidString: raw)))
                #expect(center.record(id)?.state == .refused)
                #expect(center.record(id)?.refusal?.rawValue == reason)
            }
            if reason == "senderRateLimit" {
                try queued(call(router, caller: w.caller.id, arguments: useName ? named("Repair") : byID(w.peer.id), at: t0.addingTimeInterval(20)), in: w, to: w.peer.id)
            } else if reason == "recipientQueueFull" {
                try #require(center.dismiss(permit))
                try queued(call(router, caller: w.caller.id, arguments: useName ? named("Repair") : byID(w.peer.id)), in: w, to: w.peer.id)
            }
        }
    }

    /// N18 sibling-rate integration. Production edit: retain a hop>4 stop
    /// on either recipient arm. A real receive supplies hop 4 to the sender;
    /// no test pokes the send guard. The reply must queue at diagnostic hop 5.
    @Test(arguments: [false, true])
    func diagnosticHopFiveIsAllowedForBothRecipientSelectors(useName: Bool) throws {
        let w = try world()
        try title(w.peer, "Repair")
        let seed = try w.store.insert(F.record(from: w.peer.id, to: w.caller.id, body: "hop-four input", hop: 4))
        w.workspace.messages.load(now: t0)
        let received = try call(w.router, caller: w.caller.id, tool: "receive_messages")
        #expect(received.text.contains("hop-four input"))
        try #require(w.workspace.messages.record(seed.id)?.state == .offered)
        let answer = try call(w.router, caller: w.caller.id, arguments: useName ? named("Repair") : byID(w.peer.id))
        let id = try queued(answer, in: w, to: w.peer.id)
        #expect(answer.json?["hop"] == .number(5))
        #expect(w.workspace.messages.record(id)?.hop == 5)
    }

    /// N22. Production edit: reserve a token, insert a refusal row or fire
    /// onQueued before a name resolves uniquely. Two resolution failures plus
    /// six successes still permit burst 6; seventh refuses, +20 grants one.
    @Test func resolutionFailuresSpendNeitherRowsCallbacksNorRateTokens() throws {
        let w = try world()
        let duplicate = try W.openRunningPane(w.workspace, "Duplicate", in: w.alpha)
        try title(w.peer, "Repair")
        try title(duplicate, "Repair")
        let ids = try listed(w).sessions.filter { $0.paneId.lowercased() == F.lower(w.peer.id) || $0.paneId.lowercased() == F.lower(duplicate.id) }.compactMap { UUID(uuidString: $0.paneId).map(PaneID.init) }
        try #require(ids.count == 2)
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Repair")), reason: "ambiguousRecipientName", name: "Repair", scope: w.alpha, candidates: ids)
        nameFailure(try call(w.router, caller: w.caller.id, arguments: named("Missing")), reason: "recipientNameNotFound", name: "Missing", scope: w.alpha)
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        try title(duplicate, "Renamed")
        for _ in 0..<6 { try queued(call(w.router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id) }
        #expect(try w.store.loadAll().count == 6)
        #expect(w.queued.panes == Array(repeating: w.peer.id, count: 6))
        let limited = try call(w.router, caller: w.caller.id, arguments: named("Repair"))
        #expect(limited.json?["reason"] == .string("senderRateLimit"))
        #expect(try w.store.loadAll().count == 7) // Six queued + one persisted refusal.
        #expect(w.queued.panes.count == 6)
        try queued(call(w.router, caller: w.caller.id, arguments: named("Repair"), at: t0.addingTimeInterval(20)), in: w, to: w.peer.id)
        let limitedAgain = try call(w.router, caller: w.caller.id, arguments: named("Repair"), at: t0.addingTimeInterval(20))
        #expect(limitedAgain.json?["reason"] == .string("senderRateLimit"))
        #expect(w.queued.panes.count == 7)
    }

    /// N19/N23's only scripted directory: observe exactly one roster read
    /// before endpoint validation, and represent an impossible corrupt UUID.
    private final class ScriptedDirectory: PeerDirectory {
        let base: PaneWorkspace
        var events: [String] = []
        var corruptPaneID: PaneID?
        init(_ base: PaneWorkspace) { self.base = base }
        func peerEndpoint(for paneID: PaneID) -> PeerEndpoint? { events.append("endpoint:\(F.lower(paneID))"); return base.peerEndpoint(for: paneID) }
        func peerWorkstreams() -> [PeerWorkstreamSummary] { base.peerWorkstreams() }
        func peerSessions(inWorkstream id: WorkstreamID, caller: PaneID) -> [PeerSessionSummary]? {
            events.append("roster")
            guard let roster = base.peerSessions(inWorkstream: id, caller: caller) else { return nil }
            guard let corruptPaneID else { return roster }
            // Decode literal wire data to keep corruption independent of the
            // initializer under test, whose actual production input is UUID.
            return roster.map { row in
                guard row.paneId.lowercased() == F.lower(corruptPaneID) else { return row }
                let wire = JSONValue.object([
                    "paneId": .string("not-a-pane-id"), "name": .string("Repair"),
                    "sessionTitle": .string("Repair"), "displayName": .string("Project"),
                    "folder": .string("/fixture"), "branch": .null, "cli": .string("codex"),
                    "attention": .string("idle"), "lifecycle": .string("running"),
                    "messaging": .string("unavailable"), "isYou": .bool(false)
                ])
                do { return try JSONDecoder().decode(PeerSessionSummary.self, from: JSONEncoder().encode(wire)) }
                catch { Issue.record("corrupt-roster fixture must decode: \(error)"); return row }
            }
        }
        func peerLifecycle(for paneID: PaneID) -> String? { base.peerLifecycle(for: paneID) }
        func peerDeliveryTarget(for paneID: PaneID) -> PeerDeliveryTarget? { base.peerDeliveryTarget(for: paneID) }
    }

    /// N19. Production edit: resolve twice, cache the initial roster, call
    /// send before resolving, or retain a name instead of the matched UUID.
    @Test func oneLiveRosterSnapshotPrecedesOneSendAndLaterRenameCannotRetargetIt() throws {
        let w = try world()
        let directory = ScriptedDirectory(w.workspace)
        let router = MCPToolRouter(directory: directory, messages: w.workspace.messages)
        try title(w.peer, "Old")
        _ = try call(router, caller: w.caller.id, tool: "list_sessions")
        try title(w.peer, "New")
        directory.events.removeAll()
        let id = try queued(call(router, caller: w.caller.id, arguments: named("New")), in: w, to: w.peer.id)
        #expect(directory.events.filter { $0 == "roster" }.count == 1)
        let rosterPosition = try #require(directory.events.firstIndex(of: "roster"))
        let recipientPosition = try #require(directory.events.firstIndex(of: "endpoint:\(F.lower(w.peer.id))"))
        #expect(rosterPosition < recipientPosition)
        #expect(directory.events.filter { $0 == "endpoint:\(F.lower(w.peer.id))" }.count == 1)
        try title(w.peer, "After")
        #expect(w.workspace.messages.record(id)?.recipientPaneID == w.peer.id)
        #expect(w.workspace.messages.record(id)?.state == .queued)
    }

    /// N23. Production edit: force-unwrap a matched roster id, fabricate a
    /// UUID on decode failure or send to an alternate row after corruption.
    @Test func aMatchedMalformedRosterIDIsAnExplicitErrorWithoutSending() throws {
        let w = try world()
        try title(w.peer, "Repair")
        let directory = ScriptedDirectory(w.workspace)
        directory.corruptPaneID = w.peer.id
        let router = MCPToolRouter(directory: directory, messages: w.workspace.messages)
        let badRoster = try #require(directory.peerSessions(inWorkstream: w.alpha, caller: w.caller.id))
        // The corrupt wire row bypasses batch 1's initializer sentinel.
        try #require(w.peer.sessionTitle == "Repair")
        try #require(badRoster.contains { $0.paneId == "not-a-pane-id" && $0.name == "Repair" }, "premise: the matching roster UUID is malformed")
        let refused = try call(router, caller: w.caller.id, arguments: named("Repair"))
        #expect(refused.isError)
        #expect(refused.text.lowercased().contains("pane"), "explicit invalid roster-id error: \(refused.text)")
        #expect(try w.store.loadAll().isEmpty)
        #expect(w.queued.panes.isEmpty)
        directory.corruptPaneID = nil
        try queued(call(router, caller: w.caller.id, arguments: named("Repair")), in: w, to: w.peer.id)
    }
}
