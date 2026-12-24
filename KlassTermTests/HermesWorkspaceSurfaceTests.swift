import Foundation
import GRDB
import Testing
@testable import KlassTerm

/// Hermes Agent Support, test batch 4: workspace, store and surface
/// exclusions (rows D1, D1b, D3, D3a, D3b, D4 (a)-(d) and (f), D5b, D6, D7,
/// D8, D9, D13, K8's restore half and SP-H2w). Row D4 (e) lives in
/// `NewPaneSheetModelTests`; D2, D5, D10 and D11 were batch 1.
///
/// Every workspace here is the in-memory `PaneWorkspace` over
/// `FakeWorkstreamStore` and `FakeChildProcessPort` (nothing forks, execs
/// or signals a real process), or, where a row is about SQL, the real GRDB
/// store over a scratch database. Restored rows are seeded into the store
/// BEFORE the workspace exists, then restored by `loadPersistedState()`,
/// the production restore path.
///
/// **Provenance of every expected value.** Titles are literals copied from
/// Amendment 2 section 5.1 (the 62-character handle, batch B6) or, for a UUID minted during the test, built by
/// hand from the literal prefix and suffix (`handBuiltTitle(for:)`), never
/// by calling `HermesSessionHandle.title(for:)`. Messages, refusal names
/// and paths are literals.
///
/// **Every Hermes negative has a Claude or Codex positive in the same
/// body**, built through the same fixture, so an absence is about Hermes
/// and not about a fixture that never reaches the gate.
///
/// **Declared green before implementation (Amendment 1 section 7):** D3,
/// D3a, D3b, D4 (f), D5b, D7 and D9 pin base code that already excludes a
/// new kind (or a stub arm that already equals the correct value). Each
/// such test says so in its doc comment and names the mutation that must
/// turn it red.
@MainActor
@Suite("Hermes Agent panes: workspace, store and surface exclusions (batch 4)")
struct HermesWorkspaceSurfaceTests {
    private typealias W = PerWindowWorkspaceFixture

    // MARK: - Literals with independent provenance

    static let titlePrefixLiteral = "KlassTerm "
    /// Amendment 2 section 5.1: 16 characters, so a handle title is
    /// 10 + 36 + 16 = 62.
    static let titleSuffixLiteral = " - do not rename"

    static let fixtureUUIDString = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
    static let codexUUIDString = "0C0DE000-1111-4222-8333-444455556666"
    static let claudeUUIDString = "C1A0DE00-AAAA-4BBB-8CCC-DDDDEEEEFFFF"
    static let shellUUIDString = "5E11E000-9999-4888-8777-666655554444"

    static func handBuiltTitle(for id: UUID) -> String {
        titlePrefixLiteral + id.uuidString.lowercased() + titleSuffixLiteral
    }

    static func freshArgv(_ id: UUID) -> [String] {
        ["chat", "-c", handBuiltTitle(for: id), "--create-if-missing"]
    }

    private static func uuid(_ literal: String) throws -> UUID {
        let id = try #require(UUID(uuidString: literal), "premise: the UUID literal parses")
        try #require(id.uuidString == literal, "premise: the UUID literal is its own uppercase uuidString")
        return id
    }

    /// The handle a fresh Hermes argv names: element 2 with the literal
    /// prefix and suffix stripped. `nil` when the argv is not the fresh
    /// four-element shape, so a sentinel argv halts the caller's
    /// `#require` instead of indexing.
    static func handle(fromFreshArgv args: [String]) -> UUID? {
        guard args.count == 4, args.first == "chat", args.dropFirst().first == "-c",
              args.last == "--create-if-missing",
              let title = args.dropFirst(2).first,
              title.hasPrefix(titlePrefixLiteral), title.hasSuffix(titleSuffixLiteral),
              title.count == titlePrefixLiteral.count + 36 + titleSuffixLiteral.count else { return nil }
        let middle = title.dropFirst(titlePrefixLiteral.count).dropLast(titleSuffixLiteral.count)
        return UUID(uuidString: String(middle))
    }

    private static func failure<T, E>(_ result: Result<T, E>) -> E? {
        if case .failure(let error) = result { return error }
        return nil
    }

    private static func teardown(_ workspace: PaneWorkspace) {
        for wake in workspace.scheduledAutoDelivers.values { wake.task.cancel() }
        for timer in workspace.promptScheduleTimersForTesting.values { timer.task.cancel() }
        workspace.attention.stop()
        for pane in workspace.panes {
            let port = pane.port as? FakeChildProcessPort
            pane.close()
            if let port, port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
        }
    }

    /// `MCPToolRouterTests.makeWorkspace`'s recipe with the locator as a
    /// parameter (K8 needs one that finds nothing).
    private static func makeWorkspace(
        seed: FakeWorkstreamStore,
        messages: (any PeerMessageStore)? = nil,
        locator: CLIExecutableLocator? = nil
    ) throws -> PaneWorkspace {
        let messages = messages ?? InMemoryPeerMessageStore()
        return try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: seed,
            portFactory: { FakeChildProcessPort() },
            locator: locator ?? W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            apiChatStore: FakeAPIChatStore(),
            attentionNotifier: FakeAttentionNotifier(),
            peerMessageStore: messages,
            codexPeerQueueRunner: nil
        )
    }

    private static func restored(_ workspace: PaneWorkspace, _ id: PaneID) throws -> PaneSession {
        guard case .terminal(let session)? = workspace.runtime(id: id) else {
            Issue.record("fixture premise: the seeded row restored as a terminal pane")
            throw CancellationError()
        }
        return session
    }

    private static func open(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, cli: CLIKind) -> PaneSession {
        workspace.openPane(projectID: nil, folderPath: W.makeTempDirectory(), displayName: name, workstreamID: workstream, cli: cli, select: false)
    }

    private static func openRunning(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, cli: CLIKind) throws -> PaneSession {
        let session = open(workspace, name, in: workstream, cli: cli)
        try #require(session.state == .running, "fixture premise: \(name) reached .running against its fake port")
        return session
    }

    private static func lastArguments(_ session: PaneSession) throws -> [String] {
        try #require(try W.port(for: session).startedRequests.last, "fixture premise: \(session.displayName) started a request").arguments
    }

    private static func temporaryDatabase() throws -> KlassTermDatabase {
        let directory = TestScratch.root.appendingPathComponent("klassterm-hermes-b4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try KlassTermDatabase.open(fileURL: directory.appendingPathComponent("klassterm.sqlite"), legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil, "premise: the scratch database opened writable")
        return database
    }

    // MARK: - SP-H2w: the workspace persists the handle before Hermes starts

    /// **SP-H2w body 1 (SP-H2, workspace half).** `openPane(cli: .hermes)`
    /// through the real `PaneWorkspace.wire`: the fresh argv names a handle
    /// `u` (parsed from argv element 2 by stripping the literal prefix and
    /// suffix), the store received exactly one session-id write for the
    /// pane, `[u]`, into a row that held `nil` at that instant, the row
    /// holds `u`, and the live session's handle is `u`.
    ///
    /// Production edit that makes this fail: delete the
    /// `session.onSessionIDMinted = ...` line in `PaneWorkspace.wire` (an
    /// absent callback counts as success, so the pane spawns with a handle
    /// recorded nowhere: zero writes); make `plan(.hermes, nil)` return
    /// `.fresh(nil)` (no mint, no write, no parseable handle).
    ///
    /// **Predicted RED at the stub**: the stub mints nothing, so the write
    /// log for the pane is empty (`0 == 1`) and the argv is `["STUB"]`; the
    /// `#require` on the parsed handle halts there.
    /// **Predicted RED at the B6 stub** (Amendment 2): the write-count lines
    /// pass; the `#require` on the parsed handle halts, because the stub's
    /// argv title ends in Amendment 1's suffix, not `" - do not rename"`.
    @Test func openingAHermesPanePersistsItsHandleThroughTheWorkspaceBeforeItStarts() throws {
        let store = FakeWorkstreamStore()
        let workspace = try W.makeWorkspace(workstreamStore: store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "SP-H2w")
        W.openWindow(workspace, hosting: [workstream])

        let hermes = try Self.openRunning(workspace, "Hermes", in: workstream, cli: .hermes)
        let writes = store.sessionIDWriteLog.filter { $0.paneID == hermes.id }
        #expect(writes.count == 1, "the workspace wrote \(writes.count) session ids for the Hermes pane")
        #expect(writes.allSatisfy { $0.prior == nil }, "the Hermes pane's row held a handle before its own spawn persisted one")

        let args = try Self.lastArguments(hermes)
        let u = try #require(Self.handle(fromFreshArgv: args), "the Hermes argv names no parseable handle: \(args)")
        #expect(args == Self.freshArgv(u))
        #expect(writes.map(\.written) == [u])
        #expect(store.panes.first { $0.id == hermes.id }?.claudeSessionId == u, "the Hermes row does not hold the handle its argv names")
        #expect(hermes.claudeSessionID == u)
    }

    /// **SP-H2w body 2 (SP-H2, fail closed).** With the store's session-id
    /// write scripted to throw, `openPane(cli: .hermes)` starts nothing: the
    /// pane is `.preflightFailed`, its port's `startedRequests` is empty and
    /// its row holds no handle. Premise and paired control in the same
    /// body: a Claude pane opened under the same scripted failure is refused
    /// the same way, so the injection reaches the persist call.
    ///
    /// Production edit that makes this fail: delete the
    /// `onSessionIDMinted` wiring in `PaneWorkspace.wire` (nothing throws,
    /// so Hermes starts); make `plan(.hermes, nil)` return `.fresh(nil)`
    /// (nothing to persist, so Hermes starts); persist after `port.start`.
    ///
    /// **Predicted RED at the stub**: nothing is minted, so nothing throws:
    /// state `.running` and one started request.
    @Test func aRefusedHandleWriteStartsNoHermesProcess() throws {
        struct WriteRefused: Error {}
        let store = FakeWorkstreamStore()
        let workspace = try W.makeWorkspace(workstreamStore: store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "SP-H2w fail closed")
        W.openWindow(workspace, hosting: [workstream])
        store.updatePaneSessionIDError = WriteRefused()

        let claude = Self.open(workspace, "Claude control", in: workstream, cli: .claude)
        guard case .preflightFailed = claude.state else {
            Issue.record("premise: the scripted write failure refuses a Claude spawn, got \(claude.state)")
            return
        }
        try #require(try W.port(for: claude).startedRequests.isEmpty, "premise: the refused Claude spawn started nothing")

        let hermes = Self.open(workspace, "Hermes", in: workstream, cli: .hermes)
        if case .preflightFailed = hermes.state {} else {
            Issue.record("a Hermes pane whose handle could not be persisted is \(hermes.state), not .preflightFailed")
        }
        #expect(try W.port(for: hermes).startedRequests.isEmpty, "a Hermes process started although its handle was recorded nowhere")
        #expect(store.panes.first { $0.id == hermes.id }?.claudeSessionId == nil)
    }

    // MARK: - D8: duplicate mints its own handle

    /// **Row D8 (SP-H5 (a), (b)).** Duplicating a running Hermes pane: the
    /// duplicate is `.hermes`, has spawned exactly once, and holds a handle
    /// `d` that differs from the source's handle and from its own pane id.
    /// The pre-spawn point is observed through the store's write log: the
    /// duplicate's row held `nil` at the instant its own spawn persisted
    /// `d` (the spawn runs synchronously inside `openPane` through cached
    /// geometry, so the write log is the only place that instant is
    /// visible). The row holds `d` afterwards and the argv is the fresh form
    /// with `d`'s hand-built title.
    ///
    /// Production edit that makes this fail: copy the source's handle in
    /// `duplicatePane` (`d == s`, and the argv becomes a resume); derive the
    /// handle from the pane id (`d == duplicate.id.rawValue`); make
    /// `plan(.hermes, nil)` return `.fresh(nil)` (no `d`).
    ///
    /// **Predicted RED at the stub**: the source itself mints nothing, so
    /// the `#require` on its handle halts.
    /// **Predicted RED at the B6 stub** (Amendment 2): only the last line,
    /// the argv against the fresh form of `d`'s hand-built 62-character
    /// title.
    @Test func aDuplicatedHermesPaneMintsItsOwnHandleIntoAnEmptyRow() throws {
        let store = FakeWorkstreamStore()
        let workspace = try W.makeWorkspace(workstreamStore: store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "D8")
        W.openWindow(workspace, hosting: [workstream])

        let source = try Self.openRunning(workspace, "Hermes source", in: workstream, cli: .hermes)
        let s = try #require(source.claudeSessionID, "the source Hermes pane minted no handle")

        let duplicate = try #require(workspace.duplicatePane(id: source.id), "duplicatePane returned nil")
        #expect(duplicate.cli == .hermes)
        #expect(duplicate.state == .running)
        #expect(try W.port(for: duplicate).startedRequests.count == 1)
        let d = try #require(duplicate.claudeSessionID, "the duplicate's own spawn minted no handle")
        #expect(d != s, "the duplicate reuses the source's handle")
        #expect(d != duplicate.id.rawValue, "the duplicate's handle is its own pane id")
        #expect(store.sessionIDWriteLog.filter { $0.paneID == duplicate.id }.map(\.prior) == [nil],
                "the duplicate's row did not hold nil at the instant its own spawn persisted its handle")
        #expect(store.panes.first { $0.id == duplicate.id }?.claudeSessionId == d)
        #expect(try Self.lastArguments(duplicate) == Self.freshArgv(d))
    }

    // MARK: - D1: not a peer

    /// **Row D1 (SP-H6 (a)).** A running Hermes pane is absent from the
    /// roster `list_sessions` returns (`peerSessions(inWorkstream:caller:)`,
    /// the directory call the router makes) and its endpoint is not
    /// addressable; `send_message` to it through the production router is
    /// refused `unsupportedRecipient`. Paired positive in the same
    /// workspace: a running Codex pane is listed, addressable, and a send
    /// to it queues.
    ///
    /// Production edit that makes this fail: return `true` from
    /// `PaneWorkspace.isAddressable(cli:)` for `.hermes`.
    ///
    /// **Predicted RED at the stub**: `isAddressable` is stubbed `true`, so
    /// Hermes is listed and the send queues.
    @Test func aRunningHermesPaneIsNotListedAndASendToItIsRefused() async throws {
        let fixture = try await PeerReleaseFixture.make()
        defer { fixture.stop(); Self.teardown(fixture.workspace) }
        let hermes = try Self.openRunning(fixture.workspace, "Hermes", in: fixture.alpha, cli: .hermes)
        let codex = try Self.openRunning(fixture.workspace, "Codex", in: fixture.alpha, cli: .codex)

        let roster = try #require(fixture.workspace.peerSessions(inWorkstream: fixture.alpha, caller: fixture.alice.id), "premise: the workstream lists")
        let listed = roster.map(\.paneId)
        #expect(listed.contains(codex.id.rawValue.uuidString), "paired positive: the Codex pane is listed")
        #expect(!listed.contains(hermes.id.rawValue.uuidString), "the Hermes pane is listed as a peer")
        #expect(fixture.workspace.peerEndpoint(for: codex.id)?.isAddressable == true)
        #expect(fixture.workspace.peerEndpoint(for: hermes.id)?.isAddressable == false)

        let toCodex = try fixture.send(from: fixture.alice, to: codex, body: "codex receives")
        #expect(toCodex.status == "queued", "paired positive: a send to the Codex pane queues")
        let toHermes = try fixture.send(from: fixture.alice, to: hermes, body: "hermes never receives")
        #expect(toHermes.status == "refused")
        #expect(toHermes.reason == "unsupportedRecipient")
    }

    // MARK: - D1b: a restored queue and override never wake Hermes

    /// **Row D1b (SP-H6 (c)).** A restored Hermes row with a queued peer
    /// message and a per-pane auto-deliver override ON, resumed to
    /// `.running` while the attention listener is ready, then
    /// `scheduleAutoDeliverIfNeeded(paneID:)`: no scheduled auto-deliver,
    /// no bytes written to its PTY, the waiting count unchanged (1), and
    /// `messagingState == .notApplicable`. Paired positive in the same
    /// workspace: a restored Claude row seeded the same way, resumed and
    /// given one main-session `Stop` through the production `/deliver`
    /// closure, has a scheduled auto-deliver.
    ///
    /// What the Hermes side cannot isolate: it gets no completed turn (a
    /// Hermes pane has no token to deliver a `Stop` with), so the schedule
    /// and byte assertions would also hold for a pane that merely never
    /// finished a turn. The discriminating assertion is `messagingState`.
    ///
    /// Production edit that makes this fail: give Hermes a messaging
    /// channel (let the hook outer gate in `attemptSpawn` admit it:
    /// `messagingState` becomes `.available`).
    ///
    /// **Predicted RED at the stub**: the hook branch runs for Hermes, so
    /// `messagingState == .available`.
    @Test func aRestoredQueueAndOverrideNeverGiveAHermesPaneAMessagingChannel() async throws {
        let seed = FakeWorkstreamStore()
        let alpha = try seed.createWorkstream(name: "D1b")
        let handle = try Self.uuid(Self.fixtureUUIDString)
        let claudeID = try Self.uuid(Self.claudeUUIDString)
        let sender = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Sender", claudeSessionId: UUID(), cli: .claude, ordinal: 0)
        let hermesRow = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Hermes", claudeSessionId: handle, cli: .hermes, ordinal: 1)
        let claudeRow = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Claude", claudeSessionId: claudeID, cli: .claude, ordinal: 2)
        for row in [sender, hermesRow, claudeRow] { _ = try seed.insertPane(row) }

        let messages = InMemoryPeerMessageStore()
        for recipient in [hermesRow, claudeRow] {
            _ = try messages.insert(PeerMessageRecord(
                seq: nil, id: PeerMessageID(), senderPaneID: sender.id, senderName: "Sender",
                senderWorkstreamName: "D1b", recipientPaneID: recipient.id, recipientName: recipient.displayName,
                body: "written by another build", hop: 1, inReplyTo: nil, state: .queued, refusal: nil,
                createdAt: Date(), offeredAt: nil, offeredVia: nil, toolUseID: nil, terminalAt: nil))
            try messages.setAutoDeliver(paneID: recipient.id, true)
        }

        let workspace = try Self.makeWorkspace(seed: seed, messages: messages)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        workspace.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = workspace.attention.listenerState { return true }
            return false
        }
        try #require(ready, "fixture premise: the workspace's listener reached .ready")
        W.openWindow(workspace, hosting: [alpha.id], key: true)

        let hermes = try Self.restored(workspace, hermesRow.id)
        let claude = try Self.restored(workspace, claudeRow.id)
        try #require(hermes.state == .dormant && claude.state == .dormant, "fixture premise: both rows restored dormant")
        try #require(try messages.loadAutoDeliverOverrides()[hermesRow.id] == true, "fixture premise: the stored override is ON for the Hermes row")
        try #require(workspace.messages.autoDeliverMayNudge(paneID: claude.id), "fixture premise: the restored override is ON for the Claude row")
        try #require(workspace.messages.waitingCounts(for: [hermes.id])[hermes.id] == 1, "fixture premise: one restored message waits for Hermes")

        // Paired positive first: the Claude row reaches a scheduled wake.
        claude.resume()
        try #require(claude.state == .running, "fixture premise: the Claude row resumed")
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: claude.id, attempt: 1)
        let folder = claude.identity.folderPath
        let event = HookEvent(hookEventName: "Stop", sessionID: claudeID, promptID: nil, agentID: nil, cwd: folder, source: nil)
        let body = try JSONEncoder().encode(["hook_event_name": "Stop", "cwd": folder, "session_id": claudeID.uuidString])
        let handler = try #require(workspace.attention.onDeliveryRequest, "the workspace wires /deliver")
        _ = handler(token, event, body, Date())
        workspace.scheduleAutoDeliverIfNeeded(paneID: claude.id)
        #expect(workspace.scheduledAutoDelivers[claude.id] != nil, "paired positive: the restored Claude row's queue and override schedule a wake")

        hermes.resume()
        try #require(hermes.state == .running, "fixture premise: the Hermes row resumed")
        workspace.scheduleAutoDeliverIfNeeded(paneID: hermes.id)
        #expect(hermes.messagingState == .notApplicable, "a resumed Hermes pane has messaging state \(hermes.messagingState)")
        #expect(workspace.scheduledAutoDelivers[hermes.id] == nil, "an auto-deliver wake was scheduled for a Hermes pane")
        #expect(try W.port(for: hermes).sentData.isEmpty, "bytes were written to a Hermes pane's PTY")
        #expect(workspace.messages.waitingCounts(for: [hermes.id])[hermes.id] == 1)
    }

    // MARK: - D3: prompt schedules and weekly usage prompts refuse Hermes

    /// **Row D3 (SP-H6 (b)), the save half.** Saving a prompt schedule for
    /// a running Hermes pane fails `PromptScheduleError.unsupportedPane`,
    /// and saving a weekly usage prompt for it fails
    /// `WeeklyUsagePromptError.unsupportedPane`. Paired positives in the
    /// same workspace: the same prompt-schedule draft saves for a running
    /// Codex pane, and a weekly-prompt edit for that Codex pane is not
    /// refused as unsupported.
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**:
    /// both gates are base `claude || codex` checks. Mutation that must
    /// turn it red: widen the gate in `validatePromptScheduleTarget` or in
    /// `validateWeeklyTarget` to `cli != .shell`.
    @Test func savingAPromptScheduleOrWeeklyPromptForHermesIsRefused() throws {
        let store = FakeWorkstreamStore()
        let workspace = try Self.makeWorkspace(seed: store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let workstream = try W.createWorkstream(workspace, "D3")
        let window = W.openWindow(workspace, hosting: [workstream], key: true)
        let hermes = try Self.openRunning(workspace, "Hermes", in: workstream, cli: .hermes)
        let codex = try Self.openRunning(workspace, "Codex", in: workstream, cli: .codex)

        let draft = PromptScheduleDraft(body: "review saved progress", startAt: Date().addingTimeInterval(3_600),
                                        endAt: nil, intervalValue: "60", intervalUnit: .seconds)
        func target(_ session: PaneSession) -> PromptScheduleEditTarget {
            PromptScheduleEditTarget(id: UUID(), paneID: session.id, windowID: window, displayName: session.displayName,
                                     originalVersion: nil, originalDefinition: nil)
        }
        let codexSave = workspace.applyPromptSchedule(target(codex), draft: draft)
        #expect(Self.failure(codexSave) == nil, "paired positive: the same schedule saves for Codex, got \(codexSave)")
        #expect(Self.failure(workspace.applyPromptSchedule(target(hermes), draft: draft)) == .unsupportedPane)

        let codexWeekly = workspace.beginWeeklyUsagePromptEdit(paneID: codex.id, inWindow: window)
        #expect(Self.failure(codexWeekly) != .unsupportedPane, "paired positive: a Codex weekly prompt is not refused as unsupported")
        let weeklyTarget = WeeklyUsagePromptEditTarget(
            id: UUID(), paneID: hermes.id, windowID: window, displayName: hermes.displayName,
            source: .codex(sessionsRoot: "/fixture/.codex/sessions"), originalVersion: nil, originalDefinition: nil)
        let weeklyDraft = WeeklyUsagePromptDraft(body: "check the weekly budget", remainingPercent: "20", removeAfterDelivery: false)
        #expect(Self.failure(workspace.applyWeeklyUsagePrompt(weeklyTarget, draft: weeklyDraft)) == .unsupportedPane)
    }

    /// Reads a production source file next to this test target.
    private static func productionSource(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(relativePath)
        let text = try String(contentsOf: url, encoding: .utf8)
        try #require(!text.isEmpty, "vacuity guard: \(relativePath) read empty")
        return text
    }

    private static func body(of declaration: String, in source: String) throws -> String {
        let start = try #require(source.range(of: declaration), "vacuity guard: \(declaration) not found")
        let afterDeclaration = source[start.upperBound...]
        let bodyStart = try #require(afterDeclaration.range(of: "var body: some View"), "vacuity guard: \(declaration) has no body")
        let afterBody = afterDeclaration[bodyStart.upperBound...]
        let end = afterBody.range(of: "private ")?.lowerBound ?? afterBody.endIndex
        return String(afterBody[..<end])
    }

    /// **Row D3, the menu half.** Neither menu item renders for a Hermes
    /// pane: `PromptScheduleMenuItem.body` and `WeeklyUsagePromptMenuItem
    /// .body` each gate their `Button` on the exact two-CLI spelling and
    /// never name `.hermes` or a `!= .shell` widening. Vacuity guard and
    /// paired positive: each body is found, holds its `Button(`, and the
    /// gate spelling the scan requires is present.
    ///
    /// What this cannot prove: that SwiftUI hides the item (a source scan;
    /// the gate is the only branch in each body).
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**.
    /// Mutation that must turn it red: widen either gate to
    /// `cli != .shell`, or add `|| session.cli == .hermes`.
    @Test func neitherMenuItemRendersForAHermesPane() throws {
        let schedule = try Self.body(of: "struct PromptScheduleMenuItem", in: Self.productionSource("KlassTerm/UI/PromptScheduleMenuItem.swift"))
        try #require(schedule.contains("Button("), "vacuity guard: the prompt-schedule body holds its Button")
        #expect(schedule.contains("session.cli == .claude || session.cli == .codex"))
        #expect(!schedule.contains(".hermes") && !schedule.contains("!= .shell"))

        let weekly = try Self.body(of: "struct WeeklyUsagePromptMenuItem", in: Self.productionSource("KlassTerm/UI/WeeklyUsagePromptMenuItem.swift"))
        try #require(weekly.contains("Button("), "vacuity guard: the weekly-prompt body holds its Button")
        #expect(weekly.contains("if cli == .claude || cli == .codex {"))
        #expect(!weekly.contains(".hermes") && !weekly.contains("!= .shell"))
    }

    // MARK: - D3a: a restored schedule never arms for Hermes

    /// **Row D3a (SP-H6 (b)).** A restored Hermes row whose prompt schedule
    /// is already active in the message store (written by another build),
    /// plus an overdue queued scheduled occurrence for it: after
    /// `loadPersistedState()` (which restores, loads messages and runs
    /// `reconcilePromptScheduleTimers()`), the Hermes pane owns no timer,
    /// no new scheduled occurrence was admitted for it, and the overdue
    /// occurrence is `.expired`. Paired positive with the same seed: the
    /// restored Codex row owns a timer.
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**:
    /// `refreshPromptScheduleTimer`'s gate is the base `claude || codex`
    /// check. Mutation that must turn it red: widen it to `cli != .shell`
    /// (the Hermes pane then owns a timer).
    @Test func aRestoredHermesScheduleNeverArmsATimer() throws {
        let now = Date().addingTimeInterval(1_000)
        let seed = FakeWorkstreamStore()
        let alpha = try seed.createWorkstream(name: "D3a")
        let hermesRow = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Hermes",
                                   claudeSessionId: try Self.uuid(Self.fixtureUUIDString), cli: .hermes, ordinal: 0)
        let codexRow = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Codex",
                                  claudeSessionId: try Self.uuid(Self.codexUUIDString), cli: .codex, ordinal: 1)
        for row in [hermesRow, codexRow] { _ = try seed.insertPane(row) }

        let messages = InMemoryPeerMessageStore()
        let definition = PromptScheduleDefinition(body: "review saved progress", startAt: now.addingTimeInterval(60), endAt: nil, intervalSeconds: 60)
        var schedules: [PaneID: PromptScheduleRecord] = [:]
        for row in [hermesRow, codexRow] {
            let mutation = try messages.applyPromptSchedule(.save(paneID: row.id, expected: nil, definition: definition), at: now)
            schedules[row.id] = try #require(mutation.schedule, "premise: the seeded schedule saved for \(row.displayName)")
        }
        let hermesSchedule = try #require(schedules[hermesRow.id])
        let overdue = try messages.insert(PeerMessageRecord(
            seq: nil, id: PeerMessageID(), senderPaneID: nil, senderName: "User scheduled prompt",
            senderWorkstreamName: "D3a", recipientPaneID: hermesRow.id, recipientName: "Hermes",
            body: definition.body, hop: 1, inReplyTo: nil, state: .queued, refusal: nil, createdAt: now.addingTimeInterval(-600),
            offeredAt: nil, offeredVia: nil, toolUseID: nil, terminalAt: nil, origin: .scheduledPrompt,
            scheduleID: hermesSchedule.id, scheduleRevision: hermesSchedule.revision, occurrenceIndex: 0,
            expiresAt: now.addingTimeInterval(-60)))
        try #require(overdue.hasValidSource, "premise: the seeded occurrence is a valid scheduled envelope")

        let sleeper = HeldPromptScheduleSleeper()
        let workspace = try Self.makeWorkspace(seed: seed, messages: messages)
        defer { sleeper.finish(); Self.teardown(workspace) }
        workspace.promptScheduleNowForTesting = { now }
        workspace.promptScheduleSleepForTesting = { try await sleeper.sleep($0) }
        workspace.loadPersistedState()
        let hermes = try Self.restored(workspace, hermesRow.id)
        _ = try Self.restored(workspace, codexRow.id)
        try #require(hermes.state == .dormant, "fixture premise: the Hermes row restored dormant")

        #expect(workspace.promptScheduleTimersForTesting[codexRow.id] != nil, "paired positive: the restored Codex schedule owns a timer")
        #expect(workspace.promptScheduleTimersForTesting[hermesRow.id] == nil, "a restored Hermes schedule owns a timer")
        let scheduledForHermes = workspace.messages.messages(involving: [hermesRow.id], since: .distantPast).filter { $0.origin == .scheduledPrompt }
        #expect(scheduledForHermes.map(\.id) == [overdue.id], "a scheduled occurrence was admitted for a Hermes pane")
        #expect(workspace.messages.record(overdue.id)?.state == .expired)
    }

    // MARK: - D3b: a restored weekly prompt is revoked for Hermes

    /// **Row D3b (SP-H6 (b)).** A restored Hermes row with a weekly usage
    /// prompt already saved in the message store:
    /// `weeklyUsagePromptSourceDisposition(paneID:source:) == .revoked`,
    /// and `beginWeeklyUsagePromptEdit` fails `.unsupportedPane`. Paired
    /// positive with the same seed: the restored Codex row's disposition for
    /// the same source (the default Codex sessions root, written here as
    /// `<home>/.codex/sessions`) is `.compatible`, and its edit is not
    /// refused as unsupported.
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**:
    /// both reads are base `claude || codex` checks. Mutation that must turn
    /// it red: widen the gate in `weeklyUsagePromptSourceDisposition` or in
    /// `beginWeeklyUsagePromptEdit` to `cli != .shell`.
    @Test func aRestoredHermesWeeklyPromptIsRevoked() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        try #require(!home.hasSuffix("/"), "premise: the home path has no trailing slash")
        let root = home + "/.codex/sessions"
        let source = UsageSourceKey.codex(sessionsRoot: root)

        let seed = FakeWorkstreamStore()
        let alpha = try seed.createWorkstream(name: "D3b")
        let hermesRow = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Hermes",
                                   claudeSessionId: try Self.uuid(Self.fixtureUUIDString), cli: .hermes, ordinal: 0)
        let codexRow = PaneRecord(workstreamId: alpha.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Codex",
                                  claudeSessionId: try Self.uuid(Self.codexUUIDString), cli: .codex, ordinal: 1)
        for row in [hermesRow, codexRow] { _ = try seed.insertPane(row) }

        let messages = InMemoryPeerMessageStore()
        let definition = WeeklyUsagePromptDefinition(body: "check the weekly budget", remainingPercent: 20, removeAfterDelivery: false, source: source)
        let saved = try messages.applyWeeklyUsagePrompt(.save(paneID: hermesRow.id, expected: nil, definition: definition), at: Date())
        try #require(saved.record?.paneID == hermesRow.id, "premise: the weekly prompt saved for the Hermes row")

        let workspace = try Self.makeWorkspace(seed: seed, messages: messages)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let window = W.openWindow(workspace, hosting: [alpha.id], key: true)
        _ = try Self.restored(workspace, hermesRow.id)
        _ = try Self.restored(workspace, codexRow.id)

        #expect(workspace.weeklyUsagePromptSourceDisposition(paneID: codexRow.id, source: source) == .compatible,
                "paired positive: the Codex row owns the default Codex source")
        #expect(Self.failure(workspace.beginWeeklyUsagePromptEdit(paneID: codexRow.id, inWindow: window)) != .unsupportedPane)
        #expect(workspace.weeklyUsagePromptSourceDisposition(paneID: hermesRow.id, source: source) == .revoked)
        #expect(Self.failure(workspace.beginWeeklyUsagePromptEdit(paneID: hermesRow.id, inWindow: window)) == .unsupportedPane)
    }

    // MARK: - D4: session MCP selection

    /// **Row D4 (a) and (c).** Opening a Hermes pane stores `.inherited`
    /// (no explicit rows), through both `openPane(cli: .hermes)` and the
    /// workstream chooser's `openPaneFromWorkstreamChooser(cli: .hermes,
    /// draft: <explicit empty draft>)`, read back from the real GRDB store.
    /// Paired positives in the same database: a Codex pane opened each way
    /// stores `.explicit([])`.
    ///
    /// Production edit that makes this fail: default the selection from
    /// `carriesConversation` again (or route Hermes through the
    /// conversation branch) in `PaneWorkspace.openPane` or
    /// `openPaneFromWorkstreamChooser`.
    ///
    /// **Predicted RED at the stub**: `supportsPerSpawnChannels` is stubbed
    /// `true` for Hermes, so both Hermes panes store `.explicit([])`.
    @Test func openingAHermesPaneStoresAnInheritedMCPSelection() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("D4 project")
        let workstream = try W.createWorkstream(workspace, "D4")
        let window = W.openWindow(workspace, hosting: [workstream], key: true)
        let disk = GRDBWorkstreamStore(queue: fixture.queue)

        let codex = fixture.open(project, in: workstream, cli: .codex)
        let hermes = fixture.open(project, in: workstream, cli: .hermes)
        #expect(try disk.readMCPSelection(paneID: codex.id) == .explicit([]), "paired positive: openPane stores explicit rows for Codex")
        #expect(try disk.readMCPSelection(paneID: hermes.id) == .inherited)

        let draft = SessionMCPSelectionDraft(selection: .explicit([]))
        let codexChosen = try #require(try? workspace.openPaneFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
            cli: .codex, draft: draft, inWindow: window).get(), "premise: the chooser opens a Codex pane")
        let hermesChosen = try #require(try? workspace.openPaneFromWorkstreamChooser(
            projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstream,
            cli: .hermes, draft: draft, inWindow: window).get(), "the chooser refused to open a Hermes pane")
        #expect(try disk.readMCPSelection(paneID: codexChosen) == .explicit([]), "paired positive: the chooser stores the Codex draft")
        #expect(try disk.readMCPSelection(paneID: hermesChosen) == .inherited)
    }

    /// **Row D4 (b).** The real GRDB store refuses
    /// `insertPane(_:mcpSelection: .explicit(_))` for a Hermes record with
    /// `PaneMCPSelectionStoreError.unsupportedPane` and writes no pane row.
    /// The explicit set is empty so no foreign key is involved. Paired
    /// positive in the same database: the same call for a Codex record
    /// succeeds.
    ///
    /// Production edit that makes this fail: gate the explicit insert on
    /// `carriesConversation` again, or drop the gate.
    ///
    /// **Predicted RED at the stub**: the gate reads the stubbed
    /// `supportsPerSpawnChannels` (`true`), so the Hermes insert succeeds.
    @Test func theStoreRefusesAnExplicitSelectionForAHermesRecord() throws {
        let database = try Self.temporaryDatabase()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "D4b")
        let codex = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d4b-codex",
                               displayName: "Codex", cli: .codex, ordinal: 0)
        let hermes = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d4b-hermes",
                                displayName: "Hermes", cli: .hermes, ordinal: 1)

        #expect(throws: Never.self) { _ = try store.insertPane(codex, mcpSelection: .explicit([])) }
        #expect(throws: PaneMCPSelectionStoreError.unsupportedPane) { _ = try store.insertPane(hermes, mcpSelection: .explicit([])) }
        #expect(try store.loadAll().panes.map(\.id) == [codex.id], "the refused Hermes insert left a pane row")
    }

    /// **Row D4 (d).** The session MCP editor refuses a running Hermes pane:
    /// `canEditSessionMCPServers` is `false` and `beginSessionMCPEdit` fails
    /// `.unsupportedPane`. Paired positive in the same window: a running
    /// Codex pane can be edited.
    ///
    /// Production edit that makes this fail: gate `sessionMCPEditPane` on
    /// `carriesConversation` again.
    ///
    /// **Predicted RED at the stub**: the gate reads the stubbed
    /// `supportsPerSpawnChannels` (`true`), so the Hermes pane is editable.
    @Test func theSessionMCPEditorRefusesAHermesPane() throws {
        let fixture = try SessionMCPWorkspaceFixture()
        defer { fixture.closeAll() }
        let workspace = fixture.workspace
        let project = try fixture.registerProject("D4d project")
        let workstream = try W.createWorkstream(workspace, "D4d")
        let window = W.openWindow(workspace, hosting: [workstream], key: true)
        let codex = fixture.open(project, in: workstream, cli: .codex)
        let hermes = fixture.open(project, in: workstream, cli: .hermes)
        try #require(codex.state == .running && hermes.state == .running, "fixture premise: both panes are running")

        #expect(workspace.canEditSessionMCPServers(paneID: codex.id, inWindow: window), "paired positive: the Codex pane is editable")
        #expect(Self.failure(workspace.beginSessionMCPEdit(paneID: codex.id, inWindow: window)) == nil)
        #expect(!workspace.canEditSessionMCPServers(paneID: hermes.id, inWindow: window))
        #expect(Self.failure(workspace.beginSessionMCPEdit(paneID: hermes.id, inWindow: window)) == .unsupportedPane)
    }

    /// **Row D4 (f).** The real store's `replaceMCPSelection` refuses a
    /// Hermes row `.unsupportedPane` and leaves its selection `.inherited`.
    /// Paired positive in the same database: the same replace for a Codex
    /// row succeeds.
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**:
    /// `replaceMCPSelection` checks a raw `cli IN ('claude','codex')`
    /// allowlist at base. Mutation that must turn it red: drop that check
    /// (or widen it to every terminal pane).
    @Test func theStoreRefusesToReplaceAHermesSelection() throws {
        let database = try Self.temporaryDatabase()
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "D4f")
        let codex = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d4f-codex",
                               displayName: "Codex", cli: .codex, ordinal: 0)
        let hermes = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d4f-hermes",
                                displayName: "Hermes", cli: .hermes, ordinal: 1)
        _ = try store.insertPane(codex, mcpSelection: .inherited)
        _ = try store.insertPane(hermes, mcpSelection: .inherited)
        try #require(try store.readMCPSelection(paneID: hermes.id) == .inherited, "premise: the Hermes row starts inherited")

        #expect(throws: Never.self) { try store.replaceMCPSelection(paneID: codex.id, expected: .inherited, selection: .explicit([])) }
        #expect(try store.readMCPSelection(paneID: codex.id) == .explicit([]), "paired positive: the Codex replace committed")
        #expect(throws: PaneMCPSelectionStoreError.unsupportedPane) {
            try store.replaceMCPSelection(paneID: hermes.id, expected: .inherited, selection: .explicit([]))
        }
        #expect(try store.readMCPSelection(paneID: hermes.id) == .inherited)
    }

    // MARK: - D5b: Codex auto-compaction store

    /// **Row D5b.** `GRDBCodexAutoCompactionStore` refuses a Hermes pane
    /// `.unsupportedPane` on read and on write, while a Codex pane in the
    /// same database reads without error.
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**:
    /// the store's owner check is raw Codex-only at base. Mutation that must
    /// turn it red: accept any non-Claude `cli` in that owner check.
    @Test func theCodexAutoCompactionStoreRefusesAHermesPane() throws {
        let database = try Self.temporaryDatabase()
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreams.createWorkstream(name: "D5b")
        let codex = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d5b-codex",
                               displayName: "Codex", claudeSessionId: try Self.uuid(Self.codexUUIDString), cli: .codex, ordinal: 0)
        let hermes = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d5b-hermes",
                                displayName: "Hermes", claudeSessionId: try Self.uuid(Self.fixtureUUIDString), cli: .hermes, ordinal: 1)
        for pane in [codex, hermes] { _ = try workstreams.insertPane(pane) }
        try #require(try workstreams.loadAll().panes.map(\.cli) == [.codex, .hermes], "premise: both owners persisted with their kinds")

        let store = GRDBCodexAutoCompactionStore(queue: database.queue, isReadOnly: database.isReadOnly)
        #expect(throws: Never.self) { try store.readOverride(paneID: codex.id) }
        #expect(throws: CodexAutoCompactionError.unsupportedPane) { try store.readOverride(paneID: hermes.id) }
    }

    // MARK: - D6: usage report

    /// **Row D6.** A `get_usage` report for a Hermes caller names no account:
    /// `cli == "hermes"`, `accountId == nil`, `accountUnknownReason ==
    /// "noAccount"`, and no listed account is the caller's. Paired positive
    /// in the same body: a Claude caller over the same readings is marked
    /// on the default Claude account with no reason.
    ///
    /// Production edit that makes this fail: give `.hermes` any other
    /// reason in `UsageReport`'s caller switch, or treat it as a Claude
    /// caller.
    ///
    /// **Predicted RED at the stub**: the stub reason is `"STUB"`.
    @Test func aHermesCallerHasNoUsageAccount() {
        typealias U = UsageReportTests
        let claudeReadings: [String?: ClaudeUsageState] = [nil: U.claudePinned(observedAt: U.t0)]
        let claude = U.report(claude: claudeReadings, caller: UsageCaller(paneID: U.callerID, cli: .claude))
        #expect(claude.you.accountId == "claude:default", "paired positive: a Claude caller is marked")
        #expect(claude.you.accountUnknownReason == nil)

        let report = U.report(claude: claudeReadings, caller: UsageCaller(paneID: U.callerID, cli: .hermes))
        #expect(report.you.cli == "hermes")
        #expect(report.you.accountId == nil)
        #expect(report.you.accountUnknownReason == "noAccount")
        #expect(report.accounts.allSatisfy { !$0.isYou })
    }

    // MARK: - D7, D9, D13 and K8: restore

    /// The restore seed shared by D7, D9 and D13: one workstream holding a
    /// Hermes row (handle = the fixture UUID, a session title an older
    /// build could have written), a Claude row with a title, a Codex row
    /// and a Terminal row carrying a stale id.
    private struct RestoreSeed {
        let store: FakeWorkstreamStore
        let workstream: WorkstreamID
        let hermes: PaneRecord
        let claude: PaneRecord
        let codex: PaneRecord
        let shell: PaneRecord
    }

    private static func restoreSeed() throws -> RestoreSeed {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Restore")
        let hermes = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Hermes",
                                claudeSessionId: try uuid(fixtureUUIDString), cli: .hermes, ordinal: 0, sessionTitle: "Old Claude title")
        let claude = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Claude",
                                claudeSessionId: try uuid(claudeUUIDString), cli: .claude, ordinal: 1, sessionTitle: "Claude title")
        let codex = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Codex",
                               claudeSessionId: try uuid(codexUUIDString), cli: .codex, ordinal: 2)
        let shell = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: W.makeTempDirectory(), displayName: "Shell",
                               claudeSessionId: try uuid(shellUUIDString), cli: .shell, ordinal: 3)
        for row in [hermes, claude, codex, shell] { _ = try store.insertPane(row) }
        try #require(store.panes.first { $0.id == hermes.id }?.sessionTitle == "Old Claude title", "premise: the seeded Hermes row carries a title")
        try #require(hermes.claudeSessionId?.uuidString == fixtureUUIDString, "premise: the Hermes row's handle is the fixture literal")
        try #require(codex.claudeSessionId?.uuidString == codexUUIDString, "premise: the Codex row's id is the Codex literal")
        return RestoreSeed(store: store, workstream: workstream.id, hermes: hermes, claude: claude, codex: codex, shell: shell)
    }

    /// **Row D9.** A Hermes row with a stored handle restores `.dormant`
    /// with exactly that handle, in memory and on disk (no clearing write).
    /// Paired positives in the same restore: the Terminal row's stale id is
    /// cleared in memory and by one `nil` write (the base rule this must
    /// not be widened to), and the Claude row keeps its id.
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**:
    /// restore clears only `.shell`'s stale id at base. Mutation that must
    /// turn it red: clear the id at restore for every kind except
    /// `.claude`/`.codex`.
    @Test func aRestoredHermesPaneKeepsItsHandle() throws {
        let seed = try Self.restoreSeed()
        let workspace = try W.makeWorkspace(workstreamStore: seed.store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let hermes = try Self.restored(workspace, seed.hermes.id)
        let claude = try Self.restored(workspace, seed.claude.id)
        let shell = try Self.restored(workspace, seed.shell.id)

        #expect(shell.claudeSessionID == nil, "paired positive: the Terminal row's stale id is cleared")
        #expect(seed.store.sessionIDWriteLog.filter { $0.paneID == seed.shell.id }.map(\.written) == [nil])
        #expect(claude.claudeSessionID == seed.claude.claudeSessionId)

        #expect(hermes.state == .dormant)
        #expect(hermes.claudeSessionID == seed.hermes.claudeSessionId)
        #expect(seed.store.sessionIDWriteLog.filter { $0.paneID == seed.hermes.id }.isEmpty, "restore wrote to the Hermes row's handle")
        #expect(seed.store.panes.first { $0.id == seed.hermes.id }?.claudeSessionId == seed.hermes.claudeSessionId)
    }

    /// **Row D13 (Amendment 1 D5).** A restored Hermes row whose stored
    /// `sessionTitle` is `"Old Claude title"` (written by an older build
    /// that degraded it to Claude) restores with `sessionTitle == nil`.
    /// Paired positive in the same restore: the Claude row keeps
    /// `"Claude title"`.
    ///
    /// Production edit that makes this fail: restore `initialSessionTitle`
    /// on `carriesConversation` (Hermes is `true` there), or for every
    /// kind.
    ///
    /// **Predicted RED at the stub**: the restore gate reads the stubbed
    /// `supportsPerSpawnChannels` (`true`), so the title is restored.
    @Test func aRestoredHermesPaneDropsAStaleSessionTitle() throws {
        let seed = try Self.restoreSeed()
        let workspace = try W.makeWorkspace(workstreamStore: seed.store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let claude = try Self.restored(workspace, seed.claude.id)
        let hermes = try Self.restored(workspace, seed.hermes.id)
        #expect(claude.sessionTitle == "Claude title", "paired positive: a restored Claude row keeps its title")
        #expect(hermes.sessionTitle == nil, "a restored Hermes pane shows the stale title \(hermes.sessionTitle ?? "")")
    }

    /// **Row D7.** KlassTerm has no session-title source for a Hermes pane:
    /// `sessionTitleSource(for:)` is `nil` for a restored Hermes pane that
    /// holds a handle, so no title refresh ever starts for it (the refresh
    /// entry returns before reading when the source is `nil`; the
    /// refresh's own `.hermes` arm is unreachable behind it). Paired
    /// positive in the same restore: the restored Codex pane with a stored
    /// id has a Codex source naming that id.
    ///
    /// **Declared GREEN before implementation (Amendment 1 section 7)**: the
    /// stub arm already returns `nil`. Mutation that must turn it red:
    /// return a `SessionTitleSource` for `.hermes` (for example route it to
    /// the Codex arm).
    @Test func aHermesPaneHasNoSessionTitleSource() throws {
        let seed = try Self.restoreSeed()
        let workspace = try W.makeWorkspace(workstreamStore: seed.store)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        let codex = try Self.restored(workspace, seed.codex.id)
        let hermes = try Self.restored(workspace, seed.hermes.id)
        try #require(hermes.claudeSessionID != nil, "premise: the Hermes pane holds a handle, so a nil source is not about a missing id")

        let codexSource = workspace.sessionTitleSource(for: codex)
        #expect(codexSource?.cli == .codex, "paired positive: a restored Codex pane has a Codex title source")
        #expect(codexSource?.sessionID == seed.codex.claudeSessionId)
        #expect(workspace.sessionTitleSource(for: hermes) == nil)
    }

    /// **Row K8, the restore half.** A Hermes row restored on a Mac without
    /// Hermes (a database copied over): resuming it fails preflight with a
    /// reason that says `hermes not found` and names `KlassTermHermesPath`,
    /// and the stored handle is untouched in memory and on disk (no
    /// session-id write). Paired positive on the same Mac: the restored
    /// Codex row's preflight names `KlassTermCodexPath`, so the failing
    /// locator is what refuses both.
    ///
    /// The locator is the production candidate composition
    /// (`CLIExecutableLocator.allCandidatePaths`) over a home of `/H`, a
    /// throwaway defaults suite, and nothing executable.
    ///
    /// Production edit that makes this fail: give `.hermes` another
    /// override key; clear or rewrite `claudeSessionID` on a preflight
    /// failure.
    ///
    /// **Predicted RED at the stub**: the stub key is `"STUB"`, so the
    /// reason does not name `KlassTermHermesPath`. The handle assertions
    /// pass at the stub.
    @Test func aRestoredHermesPaneOnAMacWithoutHermesFailsPreflightAndKeepsItsHandle() throws {
        let suiteName = "com.klassconcepts.KlassTerm.tests.hermes-k8.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName), "premise: a throwaway defaults suite can be created")
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in CLIExecutableLocator.allCandidatePaths(kind: kind, homeDirectory: "/H", listVersions: { _ in [] }) },
            isExecutable: { _ in false }
        )

        let seed = try Self.restoreSeed()
        let workspace = try Self.makeWorkspace(seed: seed.store, locator: locator)
        defer { Self.teardown(workspace) }
        workspace.loadPersistedState()
        W.openWindow(workspace, hosting: [seed.workstream])
        let codex = try Self.restored(workspace, seed.codex.id)
        let hermes = try Self.restored(workspace, seed.hermes.id)
        try #require(hermes.state == .dormant && codex.state == .dormant, "fixture premise: both rows restored dormant")

        codex.resume()
        guard case .preflightFailed(let codexReason) = codex.state else {
            Issue.record("premise: the failing locator refuses the Codex resume, got \(codex.state)")
            return
        }
        #expect(codexReason.contains("KlassTermCodexPath"), "paired positive: the Codex reason names its own key")

        hermes.resume()
        guard case .preflightFailed(let reason) = hermes.state else {
            Issue.record("a Hermes resume on a Mac without Hermes is \(hermes.state), not .preflightFailed")
            return
        }
        #expect(reason.hasPrefix("hermes not found."), "Hermes preflight reason: \(reason)")
        #expect(reason.contains("KlassTermHermesPath"), "the Hermes preflight reason does not name KlassTermHermesPath: \(reason)")
        #expect(hermes.claudeSessionID == seed.hermes.claudeSessionId, "the failed preflight changed the stored handle in memory")
        #expect(seed.store.sessionIDWriteLog.filter { $0.paneID == seed.hermes.id }.isEmpty, "the failed preflight wrote to the Hermes row's handle")
        #expect(try W.port(for: hermes).startedRequests.isEmpty)
    }
}
