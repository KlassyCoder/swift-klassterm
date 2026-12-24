import AppKit
import Foundation
import SwiftUI
import Testing
@testable import KlassTerm

@MainActor
@Suite("API chat pane integration")
struct APIChatPaneIntegrationTests {
    private enum IntegrationFixtureError: Error { case recoveryFailed }
    enum ChatRestoreFailure: CaseIterable, Equatable, Sendable {
        case missingChild
        case childReadThrows
        case turnsReadThrows
    }

    enum StaleProviderMutation: CaseIterable, Sendable {
        case disable
        case delete
    }

    /// PaneRuntime's additive model surface and SP25 action-folder input. Production edit that makes this
    /// fail: expose terminal-only state through chat or lose pane identity,
    /// folder, title, or kind while wrapping the session.
    @Test func chatRuntimeKeepsThePersistedPaneIdentityAndFolder() throws {
        let pane = PaneRecord(workstreamId: WorkstreamID(), projectId: nil, folderPath: "/tmp/project", displayName: "API Chat", cli: .claude, ordinal: 0)
        let chat = APIChatPaneRecord(paneId: pane.id, providerId: nil, model: "model")
        let providerStore = IntegrationProviderStore()
        let providers = AIProviderRegistry(store: providerStore, secureStore: InMemorySecureValueStore())
        let store = FakeAPIChatStore(pane: chat)
        let client = APIChatClient(transport: IntegrationTransport())
        let session = APIChatSession(pane: pane, record: chat, turns: [], providers: providers, store: store, client: client)
        let runtime = PaneRuntime.apiChat(session)

        #expect(runtime.id == pane.id)
        #expect(runtime.displayName == "API Chat")
        #expect(runtime.folderPath == "/tmp/project")
        #expect(runtime.kind == .apiChat)
    }

    /// Amendment 9 A9-R3 value boundary and positive controls. Production
    /// edit that makes this fail: accept a missing, disabled, unsupported, or
    /// malformed provider, accept out-of-range values, or reject exact caps.
    @Test func workspaceChatCreationPredicateValidatesLiveProviderAndExactValueCaps() throws {
        let valid = AIProviderRecord(name: "Valid", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "model")
        let disabled = AIProviderRecord(name: "Disabled", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "model", isEnabled: false)
        let unsupported = AIProviderRecord(name: "Unsupported", kind: .unsupported("future-provider"), baseURL: "https://future.example/v1", defaultModel: "model")
        let malformed = AIProviderRecord(name: "Malformed", kind: .openAICompatible, baseURL: "not a URL", defaultModel: "model")
        let store = IntegrationProviderStore(rows: [valid, disabled, unsupported, malformed])
        let workspace = try Self.makeWorkspace(
            workstreamStore: FakeWorkstreamStore(),
            chatStore: FakeAPIChatStore(),
            providerStore: store,
            transport: IntegrationTransport()
        )
        workspace.loadPersistedState()
        let exactModel = String(repeating: "m", count: APIChatLimits.modelIdentifierBytes)
        let exactPrompt = String(repeating: "p", count: APIChatLimits.systemPromptBytes)

        #expect(workspace.canOpenAPIChatPane(providerID: valid.id, model: "model", systemPrompt: nil))
        let acceptsExactCaps = workspace.canOpenAPIChatPane(
            providerID: valid.id,
            model: exactModel,
            systemPrompt: exactPrompt
        )
        #expect(acceptsExactCaps)
        #expect(!workspace.canOpenAPIChatPane(providerID: nil, model: "model", systemPrompt: nil))
        #expect(!workspace.canOpenAPIChatPane(providerID: UUID(), model: "model", systemPrompt: nil))
        #expect(!workspace.canOpenAPIChatPane(providerID: disabled.id, model: "model", systemPrompt: nil))
        #expect(!workspace.canOpenAPIChatPane(providerID: unsupported.id, model: "model", systemPrompt: nil))
        #expect(!workspace.canOpenAPIChatPane(providerID: malformed.id, model: "model", systemPrompt: nil))
        #expect(!workspace.canOpenAPIChatPane(providerID: valid.id, model: "   ", systemPrompt: nil))
        #expect(!workspace.canOpenAPIChatPane(
            providerID: valid.id,
            model: String(repeating: "m", count: APIChatLimits.modelIdentifierBytes + 1),
            systemPrompt: nil
        ))
        #expect(!workspace.canOpenAPIChatPane(
            providerID: valid.id,
            model: "model",
            systemPrompt: String(repeating: "p", count: APIChatLimits.systemPromptBytes + 1)
        ))
    }

    /// Amendment 9 A9-R4 mutation boundary. Production edit that makes this
    /// fail: validate only when the chooser first renders, then let Open
    /// persist a pane after its selected provider is disabled or deleted.
    @Test(arguments: StaleProviderMutation.allCases)
    func workspaceRefusesStaleProviderWithoutMutatingPaneState(
        _ mutation: StaleProviderMutation
    ) throws {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Stale provider")
        let provider = AIProviderRecord(name: "Initially valid", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "model")
        let providerStore = IntegrationProviderStore(rows: [provider])
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: FakeAPIChatStore(),
            providerStore: providerStore,
            transport: IntegrationTransport()
        )
        workspace.loadPersistedState()
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream.id], key: true)
        let panesBefore = workstreamStore.panes
        let selectedBefore = workspace.presentedPane(inWindow: window)?.id
        switch mutation {
        case .disable:
            guard case .saved = workspace.aiProviders.setEnabled(id: provider.id, false) else {
                Issue.record("premise: provider could not be disabled")
                return
            }
        case .delete:
            guard case .saved = workspace.aiProviders.remove(id: provider.id) else {
                Issue.record("premise: provider could not be deleted")
                return
            }
        }

        let opened = workspace.openAPIChatPane(
            projectID: nil,
            folderPath: "/private/stale-provider",
            displayName: "Must not open",
            workstreamID: workstream.id,
            providerID: provider.id,
            model: "model"
        )

        #expect(opened == nil)
        #expect(workstreamStore.panes == panesBefore)
        #expect(workstreamStore.apiChatPanes.isEmpty)
        #expect((workspace.workstreams.panesByWorkstream[workstream.id] ?? []).isEmpty)
        #expect(workspace.presentedPane(inWindow: window)?.id == selectedBefore)
    }

    /// Amendment 9 A9-P4 positive control. Production edit that makes this
    /// fail: make the shared precondition reject a live supported provider,
    /// or omit the atomic base/child creation for a valid request.
    @Test func workspaceOpensValidProviderAndPersistsOneChatPane() throws {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Valid provider")
        let provider = AIProviderRecord(name: "Valid", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "model")
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: FakeAPIChatStore(),
            providerStore: IntegrationProviderStore(rows: [provider]),
            transport: IntegrationTransport()
        )
        workspace.loadPersistedState()

        let opened = workspace.openAPIChatPane(
            projectID: nil,
            folderPath: "/private/valid-provider",
            displayName: "Valid chat",
            workstreamID: workstream.id,
            providerID: provider.id,
            model: "model",
            systemPrompt: "prompt"
        )

        let session = try #require(opened)
        #expect(workstreamStore.panes.count == 1)
        #expect(workstreamStore.apiChatPanes.count == 1)
        #expect(workstreamStore.apiChatPanes[session.id]?.providerId == provider.id)
        guard case .apiChat(let runtime)? = workspace.runtime(id: session.id) else {
            Issue.record("valid chat did not become a runtime")
            return
        }
        #expect(runtime.id == session.id)
    }

    /// Amendment 9 A9-R12 workspace reader. Production edit that makes this
    /// fail: change `systemPrompt?.utf8.count` to `.count` in
    /// `PaneWorkspace.canOpenAPIChatPane`.
    @Test func workspaceOpenUsesUTF8SystemPromptLimitBeforeAnyPaneMutation() throws {
        let asciiExact = String(repeating: "s", count: APIChatLimits.systemPromptBytes)
        let multibyteSameCharacters = String(repeating: "é", count: APIChatLimits.systemPromptBytes)
        try #require(asciiExact.count == APIChatLimits.systemPromptBytes)
        try #require(asciiExact.utf8.count == APIChatLimits.systemPromptBytes)
        try #require(multibyteSameCharacters.count == APIChatLimits.systemPromptBytes)
        try #require(multibyteSameCharacters.utf8.count == APIChatLimits.systemPromptBytes * 2)

        let permittedWorkstreams = FakeWorkstreamStore()
        let permittedWorkstream = try permittedWorkstreams.createWorkstream(name: "ASCII prompt")
        let provider = AIProviderRecord(name: "Valid", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "model")
        let permitted = try Self.makeWorkspace(
            workstreamStore: permittedWorkstreams,
            chatStore: FakeAPIChatStore(),
            providerStore: IntegrationProviderStore(rows: [provider]),
            transport: IntegrationTransport()
        )
        permitted.loadPersistedState()
        let opened = permitted.openAPIChatPane(
            projectID: nil, folderPath: "/private/ascii-prompt", displayName: "ASCII prompt",
            workstreamID: permittedWorkstream.id, providerID: provider.id, model: "model",
            systemPrompt: asciiExact
        )
        let session = try #require(opened)
        #expect(session.record.systemPrompt?.utf8.count == APIChatLimits.systemPromptBytes)
        #expect(session.record.systemPrompt?.utf8.elementsEqual(asciiExact.utf8) == true)
        #expect(permittedWorkstreams.panes.count == 1)
        let persistedChild = try #require(permittedWorkstreams.apiChatPanes[session.id])
        #expect(persistedChild.systemPrompt?.utf8.count == APIChatLimits.systemPromptBytes)
        #expect(persistedChild.systemPrompt?.utf8.elementsEqual(asciiExact.utf8) == true)

        let refusedWorkstreams = FakeWorkstreamStore()
        let refusedWorkstream = try refusedWorkstreams.createWorkstream(name: "Multibyte prompt")
        let refused = try Self.makeWorkspace(
            workstreamStore: refusedWorkstreams,
            chatStore: FakeAPIChatStore(),
            providerStore: IntegrationProviderStore(rows: [provider]),
            transport: IntegrationTransport()
        )
        refused.loadPersistedState()
        let rejected = refused.openAPIChatPane(
            projectID: nil, folderPath: "/private/multibyte-prompt", displayName: "Multibyte prompt",
            workstreamID: refusedWorkstream.id, providerID: provider.id, model: "model",
            systemPrompt: multibyteSameCharacters
        )
        #expect(rejected == nil)
        #expect(refusedWorkstreams.panes.isEmpty)
        #expect(refusedWorkstreams.apiChatPanes.isEmpty)
    }

    /// Amendment 9 A9-R14 creation normalization. Production edit that makes
    /// this fail: persist `model` rather than `trimmedModel` in
    /// `PaneWorkspace.openAPIChatPane`.
    @Test func workspaceOpenPersistsTheCanonicalTrimmedModel() throws {
        let workstreams = FakeWorkstreamStore()
        let workstream = try workstreams.createWorkstream(name: "Trimmed model")
        let provider = AIProviderRecord(name: "Valid", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "model")
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreams,
            chatStore: FakeAPIChatStore(),
            providerStore: IntegrationProviderStore(rows: [provider]),
            transport: IntegrationTransport()
        )
        workspace.loadPersistedState()

        let session = try #require(workspace.openAPIChatPane(
            projectID: nil, folderPath: "/private/trimmed-model", displayName: "Trimmed model",
            workstreamID: workstream.id, providerID: provider.id, model: "  model  "
        ))
        #expect(session.record.model == "model")
        #expect(workstreams.apiChatPanes[session.id]?.model == "model")
        #expect(session.record.model != "  model  ")
        #expect(workstreams.apiChatPanes[session.id]?.model != "  model  ")
    }

    /// Amendment 9 A9-R4/A9-R16 chooser liveness wiring, rewritten for the
    /// New Pane sheet's single footer Open (plan section 7.2). Production
    /// edit that makes this fail: leave either Add Folder (footer or empty
    /// state) or the footer Open enabled, let `canOpen(projects:)` skip the
    /// predicate, or let Add Folder bypass its tested helper.
    @Test func chooserRoutesEveryChatOpenActionThroughWorkspacePrecondition() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/ProjectChooserSheet.swift")
        )
        try #require(Self.occurrences(of: "Button(\"Add Folder…\", action: addFolder)", in: source) == 2)
        for suffix in Self.suffixes(after: "Button(\"Add Folder…\", action: addFolder)", in: source) {
            #expect(String(suffix.prefix(180)).contains(".disabled(!canOpenSelectedPane)"))
        }
        let openButtons = Self.suffixes(after: "Button(\"Open\")", in: source)
        try #require(!openButtons.isEmpty, "the sheet has no Open button")
        for suffix in openButtons {
            let chain = String(suffix.prefix(240)).components(separatedBy: .whitespacesAndNewlines).joined()
            #expect(chain.contains(".disabled(!canOpen(projects:projects))"))
        }
        let canOpen = try #require(Self.region(from: "func canOpen(projects:", to: "private ", in: source),
                                   "the sheet has no canOpen(projects:)")
        #expect(canOpen.contains("canOpenSelectedPane"))
        let predicate = try #require(Self.region(from: "private var canOpenSelectedPane", to: "private var ", in: source))
        #expect(predicate.contains("workspace.canOpenAPIChatPane("))
        let openAction = try #require(Self.region(from: "private func open(project:", to: "private func ", in: source))
        let addAction = try #require(Self.region(from: "private func addFolder()", to: "private ", in: source))
        #expect(openAction.contains("guard canOpenSelectedPane"))
        #expect(addAction.contains("Self.prepareAddFolder("))
    }

    /// R22 / SP20. Production edit that makes this fail: resolve an unknown
    /// persisted pane kind as a terminal runtime or erase its raw value.
    @Test func unavailableRuntimePreservesUnknownPaneKindWithoutSpawning() {
        let pane = PaneRecord(workstreamId: WorkstreamID(), projectId: nil, folderPath: "/tmp/project", displayName: "Future Pane", cli: .claude, ordinal: 0)
        let runtime = PaneRuntime.unavailable(pane, "future-pane")
        #expect(runtime.id == pane.id)
        #expect(runtime.kind == .unsupported("future-pane"))
    }

    /// R16 / RF8. Production edit that makes this fail: ignore a failed
    /// interrupted-turn recovery, restore the chat as ready, and permit a
    /// new request while durable history may still contain a pending turn.
    @Test func failedPendingTurnRecoveryLeavesTheRestoredChatUnavailableAndCannotSend() async throws {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Recovered")
        let provider = AIProviderRecord(
            name: "Local",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.openAIBaseURL,
            defaultModel: "model"
        )
        let pane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/private/restored-chat",
            displayName: "Recovered Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        try workstreamStore.insertPane(pane)
        let chat = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        let pending = APIChatTurnRecord(
            paneId: pane.id,
            ordinal: 0,
            userText: "possibly already billed",
            state: .pending,
            providerNameAtSend: provider.name,
            modelAtSend: "model"
        )
        let chatStore = FakeAPIChatStore(pane: chat, turns: [pending])
        chatStore.recoverError = IntegrationFixtureError.recoveryFailed
        let transport = RecordingWorkspaceChatTransport()
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: chatStore,
            providerStore: IntegrationProviderStore(rows: [provider]),
            transport: transport
        )

        workspace.loadPersistedState()
        #expect(chatStore.calls.contains(.recover), "premise: bootstrap attempted pending-turn recovery")
        #expect(chatStore.turns.first?.state == .pending, "premise: recovery failed with a durable pending turn still present")
        let runtime = try #require(workspace.runtime(id: pane.id), "the persisted pane must remain represented after recovery failure")
        let unavailable: Bool
        switch runtime {
        case .unavailable:
            unavailable = true
        case .apiChat(let session):
            unavailable = false
            await session.requestSend(text: "must not be sent")
        case .terminal:
            unavailable = false
        }
        await Self.yieldForWork()

        #expect(unavailable, "a chat whose pending-turn recovery failed was restored as an available runtime")
        #expect(await transport.callCount() == 0)
    }

    /// Durable-history restore safety. Production edit that makes this fail:
    /// omit a base pane whose chat child is missing/unreadable, or replace a
    /// failed turn read with an available session carrying empty history.
    @Test(arguments: ChatRestoreFailure.allCases)
    func chatRestoreFailureMaterializesUnavailableRuntime(
        _ failure: ChatRestoreFailure
    ) throws {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Restore failure")
        let pane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/private/restore-failure",
            displayName: "Conversation",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        try workstreamStore.insertPane(pane)
        let child = APIChatPaneRecord(paneId: pane.id, providerId: nil, model: "model")
        let chatStore = FakeAPIChatStore(pane: failure == .missingChild ? nil : child)
        switch failure {
        case .missingChild:
            break
        case .childReadThrows:
            chatStore.loadPaneError = IntegrationFixtureError.recoveryFailed
        case .turnsReadThrows:
            chatStore.loadTurnsError = IntegrationFixtureError.recoveryFailed
        }
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: chatStore,
            providerStore: IntegrationProviderStore(),
            transport: IntegrationTransport()
        )

        workspace.loadPersistedState()

        #expect(chatStore.calls.contains(.loadPane(pane.id)), "premise: restore attempted the chat child read")
        if failure == .turnsReadThrows {
            #expect(chatStore.calls.contains(.loadTurns(pane.id)), "premise: restore attempted the turn read")
        }
        let runtime = try #require(workspace.runtime(id: pane.id), "base chat pane disappeared instead of becoming unavailable")
        switch runtime {
        case .unavailable(let restoredPane, let reason):
            #expect(restoredPane.id == pane.id)
            #expect(!reason.isEmpty)
        case .apiChat(let session):
            Issue.record("restore exposed an available empty conversation with \(session.turns.count) turns")
        case .terminal:
            Issue.record("chat restore failure materialized a terminal runtime")
        }
        let windowID = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream.id])
        workspace.selectPane(id: pane.id)
        #expect(workspace.presentedRuntime(inWindow: windowID)?.id == pane.id)
        workspace.closePane(id: pane.id)
        #expect(workspace.runtime(id: pane.id)?.id == nil)
        #expect(!workstreamStore.panes.contains(where: { $0.id == pane.id }))
    }

    /// Restored chat rail state. Production edit that makes this fail: leave
    /// every restored session `.ready`, derive from an older turn, or collapse
    /// failed and interrupted history into one badge.
    @Test func railUsesTheLatestRestoredFailedOrInterruptedTurn() throws {
        func restoredRow(
            latestState: APIChatTurnState,
            failureCode: APIChatFailureCode,
            expectedBadge: String
        ) throws -> RailRowModel {
            let workstreamStore = FakeWorkstreamStore()
            let workstream = try workstreamStore.createWorkstream(name: expectedBadge)
            let pane = PaneRecord(
                workstreamId: workstream.id,
                projectId: nil,
                folderPath: "/private/restored-\(expectedBadge.lowercased())",
                displayName: "Restored \(expectedBadge)",
                cli: .claude,
                kind: .apiChat,
                ordinal: 0
            )
            try workstreamStore.insertPane(pane)
            let older = APIChatTurnRecord(
                paneId: pane.id,
                ordinal: 0,
                userText: "older",
                assistantText: "older reply",
                assistantBytes: 11,
                state: .complete,
                providerNameAtSend: "Provider",
                modelAtSend: "model"
            )
            let latest = APIChatTurnRecord(
                paneId: pane.id,
                ordinal: 1,
                userText: "latest",
                state: latestState,
                failureCode: failureCode,
                providerNameAtSend: "Provider",
                modelAtSend: "model"
            )
            let chatStore = FakeAPIChatStore(
                pane: APIChatPaneRecord(paneId: pane.id, providerId: nil, model: "model"),
                turns: [older, latest]
            )
            let workspace = try Self.makeWorkspace(
                workstreamStore: workstreamStore,
                chatStore: chatStore,
                providerStore: IntegrationProviderStore(),
                transport: IntegrationTransport()
            )
            workspace.loadPersistedState()
            let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream.id])
            let rows = workspace.railModel(inWindow: window).sections.flatMap(\.rows)
            let row = try #require(rows.first { $0.id == pane.id }, "premise: restored chat has a rail row")
            #expect(row.stateBadge == expectedBadge)
            return row
        }

        let failed = try restoredRow(latestState: .failed, failureCode: .timeout, expectedBadge: "Failed")
        let interrupted = try restoredRow(latestState: .interrupted, failureCode: .interrupted, expectedBadge: "Interrupted")
        #expect(failed.id != interrupted.id, "premise: independent restored conversations were exercised")
    }

    /// S2. Reusing the preceding status or deriving its tint from Working
    /// fails as the same offscreen pane prepares, sends, and gets a reply.
    @Test func railProjectsLiveChatStatusAlongsideWorkingAttention() async throws {
        let preparationGate = APIChatPreparationGate()
        let responseGate = APIChatPreparationGate()
        let transport = RecordingWorkspaceChatTransport(beforeResponse: { await responseGate.pause() })
        let fixture = try Self.makeWorkspaceLifecycleFixture(
            transport: transport,
            beforePreparation: { await preparationGate.pause() }
        )
        let chat = fixture.chat
        try #require(chat.state == .ready && !chat.hasUnseenReply, "premise: a new chat is ready")
        try #require(fixture.workspace.presentedRuntime(inWindow: fixture.windowID)?.id == fixture.terminal.id,
                     "premise: the terminal is presented, so the chat reply will be unseen")

        func chatRow() -> RailRowModel? {
            fixture.workspace.railModel(inWindow: fixture.windowID).sections.flatMap(\.rows).first { $0.id == chat.id }
        }
        let ready = chatRow()
        let send = Task { await chat.requestSend(text: "Send from an offscreen pane") }
        for _ in 0..<200 {
            if case .preparing = chat.state { break }
            await Task.yield()
        }
        let preparingState = chat.state
        let preparing = chatRow()

        await preparationGate.release()
        let sendResult = await send.value
        let sendingState = chat.state
        let turnID = chat.turns.last?.id
        let sending = chatRow()

        await responseGate.release()
        for _ in 0..<200 {
            if chat.hasUnseenReply { break }
            await Task.yield()
        }
        let reply = chatRow()

        guard case .preparing = preparingState else {
            Issue.record("premise: the chat did not pause in preparing")
            return
        }
        try #require(sendResult == .started, "premise: the prepared request started")
        let pendingID = try #require(turnID)
        try #require(sendingState == .sending(pendingID), "premise: the response gate held the pending turn")
        try #require(chat.turns.last?.id == pendingID && chat.turns.last?.state == .complete,
                     "premise: the fake transport completed that same turn")
        try #require(chat.state == .ready && chat.hasUnseenReply, "premise: the completed reply is unseen")

        let readyRow = try #require(ready)
        let preparingRow = try #require(preparing)
        let sendingRow = try #require(sending)
        let replyRow = try #require(reply)
        #expect(readyRow.status.text == "Ready")
        #expect(readyRow.status.tint == .green)
        #expect(readyRow.attentionBadge == nil)
        #expect(preparingRow.status.text == "Preparing…")
        #expect(preparingRow.status.tint == .yellow)
        #expect(preparingRow.attentionBadge == "Working")
        #expect(sendingRow.status.text == "Sending…")
        #expect(sendingRow.status.tint == .yellow)
        #expect(sendingRow.attentionBadge == "Working")
        #expect(replyRow.status.text == "Reply ready")
        #expect(replyRow.status.tint == .green)
        #expect(replyRow.attentionBadge == nil)
    }

    /// S2. Leaving the no-runtime rail fallback gray fails even if its
    /// status text continues to identify the missing conversation.
    @Test func railProjectsUnavailableStatusForAChatWithoutARuntime() throws {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Missing conversation")
        let pane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/tmp/rail-missing-conversation",
            displayName: "Missing conversation",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        try workstreamStore.insertPane(pane)
        let chatStore = FakeAPIChatStore()
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: chatStore,
            providerStore: IntegrationProviderStore(),
            transport: IntegrationTransport()
        )
        workspace.loadPersistedState()
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream.id])
        try #require(chatStore.calls.contains(.loadPane(pane.id)), "premise: restore found the base pane")
        try #require(workspace.apiChatPanes[pane.id] == nil, "premise: missing settings prevented chat creation")

        let rows = workspace.railModel(inWindow: window).sections.flatMap(\.rows)
        let row = try #require(rows.first { $0.id == pane.id })
        #expect(row.status.text == "Unavailable")
        #expect(row.status.tint == .red)
        #expect(row.attentionBadge == nil)
    }

    /// Offscreen completion state. Production edit that makes this fail:
    /// show a response completed while another runtime is presented as
    /// ordinary Ready, or retain Reply ready after presenting its chat.
    @Test func offscreenCompletedReplyIsReadyUntilTheChatIsPresented() async throws {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Reply ready")
        let terminal = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: PerWindowWorkspaceFixture.makeTempDirectory(),
            displayName: "Presented terminal",
            cli: .claude,
            ordinal: 0
        )
        try workstreamStore.insertPane(terminal)
        let chatPane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/private/offscreen-reply",
            displayName: "Offscreen chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 1
        )
        try workstreamStore.insertPane(chatPane)
        let provider = AIProviderRecord(
            name: "Keyless OpenAI",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.openAIBaseURL,
            defaultModel: "model"
        )
        let chatStore = FakeAPIChatStore(
            pane: APIChatPaneRecord(paneId: chatPane.id, providerId: provider.id, model: "model")
        )
        let transport = RecordingWorkspaceChatTransport()
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: chatStore,
            providerStore: IntegrationProviderStore(rows: [provider]),
            transport: transport
        )
        workspace.loadPersistedState()
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream.id], key: true)
        workspace.selectPane(id: terminal.id)
        guard case .terminal(let presentedTerminal) = workspace.presentedRuntime(inWindow: window) else {
            Issue.record("premise: terminal was not presented while the completed chat was offscreen")
            return
        }
        try #require(presentedTerminal.id == terminal.id)
        guard case .apiChat(let offscreenChat) = workspace.runtime(id: chatPane.id) else {
            Issue.record("premise: restored chat runtime is available")
            return
        }
        try #require(offscreenChat.id != presentedTerminal.id, "premise: completion belongs to the offscreen runtime")
        try #require(await offscreenChat.requestSend(text: "question") == .started, "premise: offscreen Send started")
        await Self.yieldForWork()
        try #require(offscreenChat.turns.first?.state == .complete, "premise: the offscreen reply completed")
        #expect(await transport.callCount() == 1)

        func chatRow() throws -> RailRowModel {
            let rows = workspace.railModel(inWindow: window).sections.flatMap(\.rows)
            return try #require(rows.first { $0.id == chatPane.id })
        }
        #expect(try chatRow().stateBadge == "Reply ready")

        workspace.selectPane(id: chatPane.id)
        guard case .apiChat(let presentedChat) = workspace.presentedRuntime(inWindow: window) else {
            Issue.record("premise: selecting the chat did not present its runtime")
            return
        }
        try #require(presentedChat.id == chatPane.id)
        #expect(try chatRow().stateBadge == "Ready")
    }

    /// Amendment 9 A9-R8 mounted completion. Production edit that makes this
    /// fail: set unseen reply after a response completes in an already
    /// presented APIChatPaneView, or remove the mounted view's clearing path.
    @Test func completionWhileChatViewIsMountedNeverSettlesAsReplyReady() async throws {
        let transport = SuspendingAPIChatTransport()
        let fixture = try Self.makeWorkspaceLifecycleFixture(transport: transport)
        let success = APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"choices":[{"message":{"content":"answer"}}]}"#.utf8)
        )
        func chatBadge() throws -> String? {
            let rows = fixture.workspace.railModel(inWindow: fixture.windowID).sections.flatMap(\.rows)
            return try #require(rows.first { $0.id == fixture.chat.id }).stateBadge
        }

        try #require(await fixture.chat.requestSend(text: "offscreen premise") == .started)
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 1)
        await transport.resumeNext(with: success)
        await Self.yieldForWork()
        try #require(fixture.chat.hasUnseenReply, "premise: offscreen completion became unseen")
        try #require(try chatBadge() == "Reply ready")

        fixture.workspace.selectPane(id: fixture.chat.id)
        let hostingView = NSHostingView(rootView: APIChatPaneView(
            session: fixture.chat,
            providers: fixture.workspace.aiProviders
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        hostingView.frame = window.contentView?.bounds ?? .zero
        hostingView.layoutSubtreeIfNeeded()
        await Self.yieldForWork()
        try #require(!fixture.chat.hasUnseenReply, "premise: the mounted view acknowledged the earlier reply")
        try #require(try chatBadge() == "Ready")

        try #require(await fixture.chat.requestSend(text: "complete while mounted") == .started)
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 2)
        await transport.resumeNext(with: success)

        var observedCompletion = false
        for _ in 0..<200 {
            await Task.yield()
            if fixture.chat.turns.last?.state == .complete {
                observedCompletion = true
                #expect(!fixture.chat.hasUnseenReply)
                #expect(try chatBadge() == "Ready")
                break
            }
        }
        #expect(observedCompletion)
        withExtendedLifetime(window) {}
    }

    /// Amendment 9 A9-R10 behavioral close lifecycle. Production edit that
    /// makes this fail: remove `requestTask?.cancel()` from the sending arm
    /// of `APIChatSession.cancel()` while leaving interruption persistence.
    @Test func closeSendingChatConfirmsInterruptsAndReopensWithoutAutomaticResend() async throws {
        let transport = SuspendingAPIChatTransport()
        let fixture = try Self.makeWorkspaceLifecycleFixture(transport: transport)
        fixture.workspace.selectPane(id: fixture.chat.id)
        try #require(await fixture.chat.requestSend(text: "close while sending") == .started)
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 1)
        let turnID = try #require(fixture.chat.turns.first?.id)
        try #require(fixture.store.turns.first?.state == .pending, "premise: pending row was durable")
        #expect(await transport.cancellationCount() == 0)

        let declined = fixture.workspace.closeWorkstream(
            fixture.workstream.id,
            inWindow: fixture.windowID,
            stoppingActivePanes: false
        )
        #expect(declined == .needsConfirmation(activePaneNames: ["Sending chat"]))
        #expect(fixture.workspace.windows.window(hosting: fixture.workstream.id) == fixture.windowID)
        #expect(fixture.chat.state == .sending(turnID))
        #expect(!fixture.store.calls.contains(.interrupt(turnID)))
        #expect(await transport.cancellationCount() == 0)

        let confirmed = fixture.workspace.closeWorkstream(
            fixture.workstream.id,
            inWindow: fixture.windowID,
            stoppingActivePanes: true
        )
        #expect(confirmed == .closed(stoppedPaneCount: 1))
        #expect(fixture.workspace.windows.window(hosting: fixture.workstream.id) == nil)
        #expect(fixture.chat.state == .interrupted(turnID))
        #expect(fixture.store.calls.contains(.interrupt(turnID)))
        #expect(fixture.store.turns.first?.state == .interrupted)
        #expect(fixture.store.turns.first?.failureCode == .interrupted)
        #expect(await transport.cancellationCount() == 1)
        await transport.resumeNext(with: APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"choices":[{"message":{"content":"late"}}]}"#.utf8)
        ))
        await Self.yieldForWork()
        #expect(!fixture.store.calls.contains(.complete(turnID, "late")))
        #expect(await transport.cancellationCount() == 1)

        fixture.workspace.showWorkstream(fixture.workstream.id, inWindow: fixture.windowID)
        #expect(fixture.workspace.windows.window(hosting: fixture.workstream.id) == fixture.windowID)
        let rows = fixture.workspace.railModel(inWindow: fixture.windowID).sections.flatMap(\.rows)
        #expect(rows.first(where: { $0.id == fixture.chat.id })?.stateBadge == "Interrupted")
        #expect(await transport.recordedCalls().count == 1)
        #expect(await transport.cancellationCount() == 1)

        #expect(await fixture.chat.requestRetry(turnID: turnID) == .started)
        await Self.yieldForWork()
        #expect(await transport.recordedCalls().count == 2)
        await transport.resumeNext(with: APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"choices":[{"message":{"content":"retried"}}]}"#.utf8)
        ))
        await Self.yieldForWork()
        #expect(await transport.cancellationCount() == 1)
    }

    /// Amendment 9 A9-R11 preparing close boundary. Production edit that
    /// makes this fail: omit preparing chats from confirmation, mutate the
    /// store or transport before preparation finishes, or let a released
    /// preparation continue after confirmed close and reopen.
    @Test func closePreparingChatConfirmsAndCancelsBeforeStoreOrNetwork() async throws {
        let gate = APIChatPreparationGate()
        let transport = SuspendingAPIChatTransport()
        let fixture = try Self.makeWorkspaceLifecycleFixture(
            transport: transport,
            beforePreparation: { await gate.pause() }
        )
        fixture.workspace.selectPane(id: fixture.chat.id)
        let send = Task { await fixture.chat.requestSend(text: "close during preparation") }
        await gate.waitUntilEntered()
        guard case .preparing = fixture.chat.state else {
            Issue.record("premise: Send did not pause in preparation")
            await gate.release()
            _ = await send.value
            return
        }
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.isEmpty)
        #expect(await transport.recordedCalls().isEmpty)

        let declined = fixture.workspace.closeWorkstream(
            fixture.workstream.id,
            inWindow: fixture.windowID,
            stoppingActivePanes: false
        )
        #expect(declined == .needsConfirmation(activePaneNames: ["Sending chat"]))
        #expect(fixture.workspace.windows.window(hosting: fixture.workstream.id) == fixture.windowID)
        guard case .preparing = fixture.chat.state else {
            Issue.record("declined close cancelled preparation")
            await gate.release()
            _ = await send.value
            return
        }

        let confirmed = fixture.workspace.closeWorkstream(
            fixture.workstream.id,
            inWindow: fixture.windowID,
            stoppingActivePanes: true
        )
        #expect(confirmed == .closed(stoppedPaneCount: 1))
        #expect(fixture.chat.state == .ready)
        #expect(fixture.store.turns.isEmpty)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.isEmpty)
        #expect(await transport.recordedCalls().isEmpty)

        await gate.release()
        #expect(await send.value == .refused)
        await Self.yieldForWork()
        #expect(fixture.store.turns.isEmpty)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.isEmpty)
        #expect(await transport.recordedCalls().isEmpty)

        fixture.workspace.showWorkstream(fixture.workstream.id, inWindow: fixture.windowID)
        let rows = fixture.workspace.railModel(inWindow: fixture.windowID).sections.flatMap(\.rows)
        #expect(rows.first(where: { $0.id == fixture.chat.id })?.stateBadge == "Ready")
        #expect(await transport.recordedCalls().isEmpty)
    }

    /// Mixed command lifecycle. Production edit that makes this fail:
    /// resolve a chat command target but route its move through the
    /// terminal-only `panes` collection before updating persisted membership.
    @Test func moveCommandMovesThePresentedChatToTheDestinationWorkstream() throws {
        let workstreamStore = FakeWorkstreamStore()
        let source = try workstreamStore.createWorkstream(name: "Source")
        let destination = try workstreamStore.createWorkstream(name: "Destination")
        let pane = PaneRecord(
            workstreamId: source.id,
            projectId: nil,
            folderPath: "/private/movable-chat",
            displayName: "Movable Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        try workstreamStore.insertPane(pane)
        let chatStore = FakeAPIChatStore(
            pane: APIChatPaneRecord(paneId: pane.id, providerId: nil, model: "model")
        )
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: chatStore,
            providerStore: IntegrationProviderStore(),
            transport: IntegrationTransport()
        )
        workspace.loadPersistedState()
        let window = PerWindowWorkspaceFixture.openWindow(
            workspace,
            hosting: [source.id, destination.id],
            key: true
        )
        workspace.selectPane(id: pane.id)
        let presented = try #require(workspace.presentedRuntime(inWindow: window), "premise: the window presents a runtime")
        guard case .apiChat(let selectedChat) = presented else {
            Issue.record("premise: the presented command target is not the restored API chat")
            return
        }
        try #require(selectedChat.id == pane.id, "premise: the command target is the seeded chat")
        try #require(workspace.workstreams.panesByWorkstream[source.id]?.contains(where: { $0.id == pane.id }) == true)

        workspace.moveCommandTargetPane(toWorkstream: destination.id)

        #expect(workstreamStore.panes.first(where: { $0.id == pane.id })?.workstreamId == destination.id)
        #expect(workspace.workstreams.panesByWorkstream[destination.id]?.contains(where: { $0.id == pane.id }) == true)
        #expect((workspace.workstreams.panesByWorkstream[source.id]?.contains(where: { $0.id == pane.id }) ?? false) == false)
    }

    /// Amendment 1 mixed rail/selection contract. Production edit that makes
    /// this fail: leave rail, ordinal selection, cycling, or close fallback
    /// on the terminal-only visible list.
    @Test func workspaceSourceRoutesMixedOperationsThroughRuntimeResolution() throws {
        let source = try Self.productionSource("Workspace/PaneWorkspace.swift")
        #expect(source.contains("func runtime(id: PaneID) -> PaneRuntime?"))
        #expect(source.contains("func presentedRuntime(inWindow"))
        #expect(source.contains("func visiblePaneRuntimes(inWindow"))
        #expect(source.contains("railModel(inWindow"))
        #expect(source.contains("visiblePaneRuntimes(inWindow:"))
    }

    /// SP23. Production edit that makes this fail: resume chat runtimes or
    /// call a generic start/resume operation across every pane kind, or
    /// return to resolving only terminal sessions before the switch.
    @Test func resumeWorkstreamSwitchesExplicitlyOverRuntimeKind() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("Workspace/PaneWorkspace.swift")
        )
        let region = try #require(Self.region(from: "func resumeWorkstream", to: "func ", in: source))
        #expect(region.contains("runtime(id: paneID)"))
        #expect(region.contains("switch runtime"))
        #expect(region.contains("case .terminal"))
        #expect(region.contains("case .apiChat"))
        #expect(region.contains("case .unavailable"))
        #expect(region.contains("session.resume()"))
        #expect(!region.contains(".send("))
    }

    /// R15 / SP24. Production edit that makes this fail: count only running
    /// terminal children when deciding whether workstream close interrupts
    /// active work.
    @Test func closeConfirmationIncludesSendingChatsAndTerminalProcesses() throws {
        let source = try Self.productionSource("Workspace/PaneWorkspace.swift")
        let region = try #require(Self.region(from: "func closeWorkstream", to: "func ", in: source))
        #expect(region.contains("activePaneNames"))
        #expect(source.contains("APIChatSessionState.sending") || source.contains("case .sending"))
    }

    /// R14. Production edit that makes this fail: cascade a workstream delete
    /// before cancelling its live API chat tasks.
    @Test func workstreamDeleteCancelsChatBeforeDeletingRows() throws {
        let source = try Self.productionSource("Workspace/PaneWorkspace.swift")
        let region = try #require(Self.region(from: "func deleteWorkstream", to: "func ", in: source))
        let cancel = try #require(region.range(of: ".cancel()"), "no chat cancellation in deleteWorkstream")
        let delete = try #require(region.range(of: "workstreams.deleteWorkstream"), "no workstream delete call")
        #expect(cancel.lowerBound < delete.lowerBound)
    }

    /// R13. Production edit that makes this fail: remove a chat pane row
    /// before cancelling and advancing its request generation.
    @Test func closePaneCancelsChatBeforeTheCommonRemovalPath() throws {
        let source = try Self.productionSource("Workspace/PaneWorkspace.swift")
        let region = try #require(Self.region(from: "func closePane", to: "func ", in: source))
        let cancel = try #require(region.range(of: ".cancel()"), "no chat cancellation in closePane")
        let remove = try #require(region.range(of: "workstreams.removePane"), "no common pane removal call")
        #expect(cancel.lowerBound < remove.lowerBound)
    }

    /// Kind-specific UI/actions and SP25 action half. Production edit that makes this fail: offer
    /// Restart to a chat, omit a refusal outcome, copy turns on duplicate, or
    /// use the terminal count as the total mixed pane count.
    @Test func chatActionsAndRailModelHaveExplicitMixedKindFields() throws {
        let actionSource = try Self.productionSource("Workspace/PaneAction.swift")
        let railSource = try Self.productionSource("Workspace/RailModel.swift")
        let workspaceSource = try Self.productionSource("Workspace/PaneWorkspace.swift")
        #expect(actionSource.contains("refusedUnsupportedForPaneKind"))
        #expect(railSource.contains("terminalPaneCount"))
        #expect(workspaceSource.contains("case .apiChat"))
        #expect(workspaceSource.contains("Duplicate"))
        #expect(workspaceSource.contains("turns: []") || workspaceSource.contains("turns:[]"))
        #expect(workspaceSource.contains("performOpenInFinder"))
        #expect(workspaceSource.contains("performOpenTerminal"))
        #expect(workspaceSource.contains("folderPath"))
    }

    /// Provider/model UI reachability, rewritten per plan 6.2: the old
    /// `chat.contains("TextEditor")` became vacuous for the composer because
    /// the system-prompt editor alone satisfies it. Production edit that
    /// makes this fail: render the Settings or chat pane shell without the
    /// reviewed controls, drop the composer text view, or leave the message
    /// field without its visible "Message" label and accessible name (plan
    /// step 4a; project rule: every text field has both).
    @Test func providerSettingsAndChatPaneExposeTheRequiredControls() throws {
        let settings = try Self.productionSource("UI/AIProviderSettingsView.swift")
        let chat = LaunchWiringSourceScanTests.strippingComments(try Self.productionSource("UI/APIChatPaneView.swift"))
        for label in ["Add", "Edit", "Delete", "Test Connection", "Enabled"] {
            #expect(settings.contains(label), "missing provider setting control \(label)")
        }
        for label in ["Send", "Retry", "Retry Save"] {
            #expect(chat.contains(label), "missing chat control \(label)")
        }
        #expect(chat.contains("APIChatComposerTextView("))
        #expect(chat.contains("Text(\"Message\")"))
        #expect(chat.contains("accessibilityLabel: \"Message\""))
        #expect(chat.contains("LazyVStack"))
    }

    /// Amendment 2 / R20 rendered-action chain. Production edit that makes
    /// this fail: call the lister or registry directly from the button,
    /// invoke the tested action twice, or bind the picker to different state.
    @Test func testConnectionButtonCallsTheTestedEditorActionExactlyOnce() throws {
        let raw = try Self.productionSource("UI/AIProviderSettingsView.swift")
        let settings = LaunchWiringSourceScanTests.strippingComments(raw)
        try #require(settings.contains("func testConnection() async"), "anti-vacuity: the tested editor action declaration is missing")
        let label = "Button(\"Test Connection\")"
        try #require(settings.contains(label), "anti-vacuity: the rendered Test Connection button is missing")
        let closure = try #require(Self.bracedClosure(after: label, in: settings))

        #expect(Self.occurrences(of: "await model.testConnection()", in: closure) == 1)
        #expect(Self.occurrences(of: "model.draft.defaultModel", in: settings) >= 2)
        for forbidden in ["APIChatClient", ".listModels(", "registry.update(", "registry.add("] {
            #expect(!closure.contains(forbidden), "Test Connection bypasses the editor action through \(forbidden)")
        }
    }

    /// Amendment 5 UI chain for C2-C5. Production edit that makes this fail:
    /// render a generic confirmation without the normalized origin or
    /// payload class, or bypass the tested confirm/decline model actions.
    @Test func providerSettingsRendersNamedOneShotModelDiscoveryConsentActions() throws {
        let settings = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/AIProviderSettingsView.swift")
        )
        let viewStart = try #require(settings.range(of: "struct AIProviderSettingsView"), "premise: provider Settings view exists")
        let view = String(settings[viewStart.lowerBound...])
        try #require(view.contains("Button(\"Test Connection\")"), "premise: Test Connection remains rendered")
        try #require(view.contains("case .awaitingConsent"), "anti-vacuity: Settings does not render pending destination consent")

        #expect(view.contains("consent.origin.displayName"))
        #expect(view.contains("modelDiscoveryCredential"))
        #expect(Self.occurrences(of: "await model.confirmConnectionTestConsent(id:", in: view) == 1)
        #expect(Self.occurrences(of: "model.declineConnectionTestConsent(id:", in: view) == 1)
        #expect(!view.contains("Are you sure?"))
    }

    /// Amendment 5 UI chain for C9-C12. Production edit that makes this
    /// fail: call direct send/retry methods, omit either the destination or
    /// conversation payload label, or leave confirmation/decline unwired.
    @Test func chatViewRequestsAndConfirmsNamedConversationConsentWithoutDirectSend() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        try #require(chat.contains("Button(\"Send\")"), "premise: Send remains rendered")
        try #require(chat.contains("Button(\"Retry\")"), "premise: Retry remains rendered")

        #expect(chat.contains("requestSend("))
        #expect(chat.contains("requestRetry("))
        #expect(chat.contains("pendingDestinationConsent"))
        #expect(chat.contains("consent.origin.displayName"))
        #expect(chat.contains("conversationHistoryAndConfiguredCredential"))
        #expect(chat.contains("confirmDestinationConsent(id:"))
        #expect(chat.contains("declineDestinationConsent(id:"))
        #expect(!chat.contains("session.send("))
        #expect(!chat.contains("session.retry("))
        #expect(!chat.contains("Are you sure?"))
    }

    /// Amendment 6 Send ownership. Production edit that makes this fail:
    /// clear an edited draft after confirming an older Send, preserve an
    /// unchanged successfully started Send, or clear after a refused action.
    @Test func composerStateClearsOnlyTheMatchingStartedSend() {
        let consentID = UUID()
        let consent = APIChatDestinationConsent(
            id: consentID,
            origin: APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443),
            payloadClass: .conversationHistoryAndConfiguredCredential
        )

        var unchanged = APIChatComposerState(text: "captured draft")
        unchanged.applySendRequest(capturedText: "captured draft", result: .consentRequired(consent))
        unchanged.applyConsentConfirmation(id: consentID, result: .started)
        #expect(unchanged.text.isEmpty)

        var edited = APIChatComposerState(text: "captured draft")
        edited.applySendRequest(capturedText: "captured draft", result: .consentRequired(consent))
        edited.text = "newer independent draft"
        edited.applyConsentConfirmation(id: consentID, result: .started)
        #expect(edited.text == "newer independent draft")

        var immediate = APIChatComposerState(text: "immediate send")
        immediate.applySendRequest(capturedText: "immediate send", result: .started)
        #expect(immediate.text.isEmpty)

        var refused = APIChatComposerState(text: "preserve refusal")
        refused.applySendRequest(capturedText: "preserve refusal", result: .refused)
        #expect(refused.text == "preserve refusal")
    }

    /// Amendment 6 Retry and invalidation behavior. Production edit that
    /// makes this fail: clear a draft for Retry, decline, a stale consent id,
    /// a refused confirmation, or a token invalidated by synchronization.
    @Test func composerStatePreservesDraftForRetryDeclineRefusalReplayAndInvalidation() {
        let consent = APIChatDestinationConsent(
            id: UUID(),
            origin: APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443),
            payloadClass: .conversationHistoryAndConfiguredCredential
        )

        var retry = APIChatComposerState(text: "separate retry draft")
        retry.applyRetryRequest(result: .consentRequired(consent))
        retry.applyConsentConfirmation(id: consent.id, result: .started)
        #expect(retry.text == "separate retry draft")

        var declined = APIChatComposerState(text: "declined draft")
        let declinedText = declined.text
        declined.applySendRequest(capturedText: declinedText, result: .consentRequired(consent))
        declined.applyConsentDecline(id: consent.id)
        declined.applyConsentConfirmation(id: consent.id, result: .started)
        #expect(declined.text == "declined draft")

        var refused = APIChatComposerState(text: "refused draft")
        let refusedText = refused.text
        refused.applySendRequest(capturedText: refusedText, result: .consentRequired(consent))
        refused.applyConsentConfirmation(id: consent.id, result: .refused)
        refused.applyConsentConfirmation(id: consent.id, result: .started)
        #expect(refused.text == "refused draft")

        var stale = APIChatComposerState(text: "stale draft")
        let staleText = stale.text
        stale.applySendRequest(capturedText: staleText, result: .consentRequired(consent))
        stale.synchronize(activeConsentID: UUID())
        stale.applyConsentConfirmation(id: consent.id, result: .started)
        #expect(stale.text == "stale draft")
    }

    /// Amendment 7 value interleaving. Production edit that makes this fail:
    /// clear an already pending Send marker when a competing Retry is refused,
    /// or replace a pending Retry marker when a competing Send is refused.
    @Test func refusedCompetingGesturePreservesTheOriginalPendingComposerAction() throws {
        let sendConsent = APIChatDestinationConsent(
            id: UUID(),
            origin: APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443),
            payloadClass: .conversationHistoryAndConfiguredCredential
        )
        var pendingSend = APIChatComposerState(text: "unchanged send draft")
        pendingSend.applySendRequest(
            capturedText: "unchanged send draft",
            result: .consentRequired(sendConsent)
        )
        try #require(pendingSend.pendingConsentID == sendConsent.id, "premise: Send installed its marker")

        pendingSend.applyRetryRequest(result: .refused)
        #expect(pendingSend.pendingConsentID == sendConsent.id)
        #expect(pendingSend.text == "unchanged send draft")
        pendingSend.applyConsentConfirmation(id: sendConsent.id, result: .started)
        #expect(pendingSend.text.isEmpty)
        #expect(pendingSend.pendingConsentID == nil)

        let retryConsent = APIChatDestinationConsent(
            id: UUID(),
            origin: sendConsent.origin,
            payloadClass: .conversationHistoryAndConfiguredCredential
        )
        var pendingRetry = APIChatComposerState(text: "independent retry draft")
        pendingRetry.applyRetryRequest(result: .consentRequired(retryConsent))
        try #require(pendingRetry.pendingConsentID == retryConsent.id, "premise: Retry installed its marker")

        let independentDraft = pendingRetry.text
        pendingRetry.applySendRequest(capturedText: independentDraft, result: .refused)
        #expect(pendingRetry.pendingConsentID == retryConsent.id)
        #expect(pendingRetry.text == "independent retry draft")
        pendingRetry.applyConsentConfirmation(id: retryConsent.id, result: .started)
        #expect(pendingRetry.text == "independent retry draft")
        #expect(pendingRetry.pendingConsentID == nil)
    }

    /// Amendment 7 real Send-first interleaving. Production edit that makes
    /// this fail: let a refused Retry erase the UI marker for the real pending
    /// Send, leaving its unchanged captured composer uncleared on confirmation.
    @Test func realPendingSendSurvivesRefusedRetryThenClearsOnConfirmation() async throws {
        let fixture = Self.makeComposerInterleavingFixture()
        let turn = fixture.retryableTurn
        var composer = APIChatComposerState(text: "send after interrupted turn")
        let capturedText = composer.text
        let sendResult = await fixture.session.requestSend(text: capturedText)
        composer.applySendRequest(capturedText: capturedText, result: sendResult)
        guard case .consentRequired(let sendConsent) = sendResult else {
            Issue.record("premise: custom Send did not request consent")
            return
        }
        try #require(composer.pendingConsentID == sendConsent.id, "premise: Send marker matches the real consent")

        let retryResult = await fixture.session.requestRetry(turnID: turn.id)
        try #require(retryResult == .refused, "premise: session refused Retry while Send consent was pending")
        composer.applyRetryRequest(result: retryResult)
        #expect(composer.pendingConsentID == sendConsent.id)
        #expect(composer.text == capturedText)

        let confirmation = await fixture.session.confirmDestinationConsent(id: sendConsent.id)
        composer.applyConsentConfirmation(id: sendConsent.id, result: confirmation)
        await Self.yieldForWork()
        #expect(confirmation == .started)
        #expect(composer.text.isEmpty)
        #expect(composer.pendingConsentID == nil)
        #expect(fixture.store.turns.last?.userText == capturedText)
        #expect(await fixture.transport.callCount() == 1)
    }

    /// Amendment 7 symmetric permit. Production edit that makes this fail:
    /// let a refused Send replace the UI marker for a real pending Retry, or
    /// clear an unrelated draft when the original Retry is confirmed.
    @Test func realPendingRetrySurvivesRefusedSendAndPreservesComposerOnConfirmation() async throws {
        let fixture = Self.makeComposerInterleavingFixture()
        let turn = fixture.retryableTurn
        var composer = APIChatComposerState(text: "unrelated draft")
        let retryResult = await fixture.session.requestRetry(turnID: turn.id)
        composer.applyRetryRequest(result: retryResult)
        guard case .consentRequired(let retryConsent) = retryResult else {
            Issue.record("premise: custom Retry did not request consent")
            return
        }
        try #require(composer.pendingConsentID == retryConsent.id, "premise: Retry marker matches the real consent")

        let sendResult = await fixture.session.requestSend(text: composer.text)
        try #require(sendResult == .refused, "premise: session refused Send while Retry consent was pending")
        let draftBeforeRefusal = composer.text
        composer.applySendRequest(capturedText: draftBeforeRefusal, result: sendResult)
        #expect(composer.pendingConsentID == retryConsent.id)
        #expect(composer.text == draftBeforeRefusal)

        let confirmation = await fixture.session.confirmDestinationConsent(id: retryConsent.id)
        composer.applyConsentConfirmation(id: retryConsent.id, result: confirmation)
        await Self.yieldForWork()
        #expect(confirmation == .started)
        #expect(composer.text == "unrelated draft")
        #expect(composer.pendingConsentID == nil)
        #expect(fixture.store.turns.count == 1)
        #expect(fixture.store.turns.first?.id == turn.id)
        #expect(await fixture.transport.callCount() == 1)
    }

    /// Amendment 6 real-session interleaving. Production edit that makes
    /// this fail: send the newly edited composer instead of the consented
    /// captured text, or erase that new draft after the old Send starts.
    @Test func editedComposerSurvivesWhileRealSessionSendsTheCapturedText() async throws {
        let provider = AIProviderRecord(
            name: "Custom",
            kind: .openAICompatible,
            baseURL: "https://custom.example/v1",
            defaultModel: "model"
        )
        let account = AIProviderRegistry.account(for: provider.id)
        let providers = AIProviderRegistry(
            store: IntegrationProviderStore(rows: [provider]),
            secureStore: RecordingSecureValueStore(items: [account: "key"])
        )
        providers.load()
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/composer-interleaving",
            displayName: "Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let record = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        let store = FakeAPIChatStore(pane: record)
        let transport = RecordingWorkspaceChatTransport()
        let session = APIChatSession(
            pane: pane,
            record: record,
            turns: [],
            providers: providers,
            store: store,
            client: APIChatClient(transport: transport)
        )
        var composer = APIChatComposerState(text: "captured old text")
        let capturedText = composer.text
        let requestResult = await session.requestSend(text: capturedText)
        composer.applySendRequest(capturedText: capturedText, result: requestResult)
        guard case .consentRequired(let consent) = requestResult else {
            Issue.record("premise: custom Send did not request consent")
            return
        }

        composer.text = "new text typed while consent is open"
        let confirmationResult = await session.confirmDestinationConsent(id: consent.id)
        composer.applyConsentConfirmation(id: consent.id, result: confirmationResult)
        await Self.yieldForWork()

        #expect(confirmationResult == .started)
        #expect(store.turns.first?.userText == "captured old text")
        #expect(composer.text == "new text typed while consent is open")
        #expect(await transport.callCount() == 1)
    }

    // MARK: - API Chat Composer batch 2 (real session and scans)

    /// Row B1 (race, SP7; plan section 5 fixture). The custom consent is
    /// cleared at confirm start, so the view's `onChange` runs
    /// `synchronize(activeConsentID: nil)` while the confirmation is still
    /// in `client.prepare`. Production edit that makes this fail: let
    /// `synchronize` drop a confirming marker (the item 2 defect: the started
    /// send leaves its draft in the composer), or make the first
    /// `beginConsentConfirmation` refuse. Paired positives: the request is
    /// really issued (turn row and one transport call) and the draft is
    /// untouched until the result arrives.
    @Test func confirmedCustomSendClearsItsDraftWhenTheConsentClearsMidConfirmation() async throws {
        let gate = APIChatPreparationGate()
        let fixture = Self.makeGatedChatFixture(
            baseURL: "https://custom.example/v1",
            beforePreparation: { await gate.pause() }
        )
        let session = fixture.session
        var composer = APIChatComposerState(text: "race draft")
        let capturedText = composer.text
        let request = await session.requestSend(text: capturedText)
        composer.applySendRequest(capturedText: capturedText, result: request)
        guard case .consentRequired(let consent) = request else {
            Issue.record("premise: custom Send did not request consent")
            return
        }
        try #require(composer.pendingConsentID == consent.id, "premise: the composer marker matches the real consent")
        let start = composer.beginConsentConfirmation(id: consent.id)
        try #require(start == .begin, "first Allow click must begin the confirmation")

        let confirm = Task { await session.confirmDestinationConsent(id: consent.id) }
        guard await Self.waitUntil({ Self.isPreparing(session) }) else {
            await gate.release()
            _ = await confirm.value
            Issue.record("premise: the confirmation did not pause in preparation")
            return
        }
        await gate.waitUntilEntered()
        #expect(session.pendingDestinationConsent == nil, "premise: the consent the view observes is already gone")
        composer.synchronize(activeConsentID: session.pendingDestinationConsent?.id)
        #expect(composer.pendingConsentID == consent.id)
        #expect(composer.text == capturedText)

        await gate.release()
        let result = await confirm.value
        composer.applyConsentConfirmation(id: consent.id, result: result)
        await Self.yieldForWork()

        #expect(result == .started)
        #expect(composer.text == "")
        #expect(composer.pendingConsentID == nil)
        #expect(composer.isConfirmingConsent == false)
        #expect(fixture.store.turns.last?.userText == capturedText)
        #expect(await fixture.transport.callCount() == 1)
    }

    /// Row A8. A composer chord while a request is `.preparing` and then
    /// `.sending`. Production edit that makes this fail: route the chord
    /// around `requestSend`'s in-flight guard (a second request starts),
    /// clear the draft on the refusal, or leave `isSubmittable` refusing real
    /// text so the chord never reaches the session (the composer path is
    /// `isSubmittable` then `requestSend` then `applySendRequest`). The
    /// session refusals themselves are existing behaviour (characterisation);
    /// the final permit proves they come from the in-flight state.
    @Test func composerChordDuringPreparingOrSendingIsRefusedAndKeepsTheDraft() async throws {
        try #require(APIChatComposerState.isSubmittable("second while preparing"), "the chord's submit guard must accept real text")
        try #require(APIChatComposerState.isSubmittable("second while sending"), "the chord's submit guard must accept real text")
        let prepareGate = APIChatPreparationGate()
        let responseGate = APIChatPreparationGate()
        let fixture = Self.makeGatedChatFixture(
            baseURL: AIProviderPreset.openAIBaseURL,
            beforePreparation: { await prepareGate.pause() },
            beforeResponse: { await responseGate.pause() }
        )
        let session = fixture.session
        let first = Task { await session.requestSend(text: "first message") }
        guard await Self.waitUntil({ Self.isPreparing(session) }) else {
            await prepareGate.release()
            await responseGate.release()
            _ = await first.value
            Issue.record("premise: the official send did not pause in preparation")
            return
        }
        await prepareGate.waitUntilEntered()

        var composer = APIChatComposerState(text: "second while preparing")
        let preparingDraft = composer.text
        let preparingResult = await session.requestSend(text: preparingDraft)
        composer.applySendRequest(capturedText: preparingDraft, result: preparingResult)
        #expect(preparingResult == .refused)
        #expect(composer.text == preparingDraft)
        #expect(composer.pendingConsentID == nil)

        await prepareGate.release()
        let firstResult = await first.value
        #expect(firstResult == .started)
        guard case .sending = session.state else {
            await responseGate.release()
            await Self.yieldForWork()
            Issue.record("premise: the official send is not in flight")
            return
        }
        var transportEntered = false
        for _ in 0..<200 {
            if await fixture.transport.callCount() == 1 { transportEntered = true; break }
            await Task.yield()
        }
        #expect(transportEntered, "premise: the first request reached the transport")

        composer.text = "second while sending"
        let sendingDraft = composer.text
        let sendingResult = await session.requestSend(text: sendingDraft)
        composer.applySendRequest(capturedText: sendingDraft, result: sendingResult)
        #expect(sendingResult == .refused)
        #expect(composer.text == sendingDraft)
        #expect(fixture.store.turns.count == 1)
        #expect(await fixture.transport.callCount() == 1)

        await responseGate.release()
        let settled = await Self.waitUntil({ session.state == .ready })
        #expect(settled, "premise: the first reply completed")
        let permitted = await session.requestSend(text: sendingDraft)
        composer.applySendRequest(capturedText: sendingDraft, result: permitted)
        await Self.yieldForWork()
        #expect(permitted == .started)
        #expect(composer.text == "")
        #expect(fixture.store.turns.count == 2)
        #expect(await fixture.transport.callCount() == 2)
    }

    /// Row A9. A composer chord while the custom consent prompt is open.
    /// Production edit that makes this fail: let the chord auto-confirm the
    /// open consent, start a request, replace the pending marker, or clear
    /// the draft; or leave `isSubmittable` refusing real text. The session
    /// refusal is existing behaviour (characterisation). Permit: after
    /// Decline, the same chord asks for a fresh consent.
    @Test func composerChordWhileConsentIsPendingIsRefusedAndLeavesThePromptOpen() async throws {
        try #require(APIChatComposerState.isSubmittable("draft while consent is open"), "the chord's submit guard must accept real text")
        let fixture = Self.makeGatedChatFixture(baseURL: "https://custom.example/v1", beforePreparation: {})
        let session = fixture.session
        var composer = APIChatComposerState(text: "first draft")
        let first = await session.requestSend(text: "first draft")
        composer.applySendRequest(capturedText: "first draft", result: first)
        guard case .consentRequired(let consent) = first else {
            Issue.record("premise: custom Send did not request consent")
            return
        }

        composer.text = "draft while consent is open"
        let chordDraft = composer.text
        let chord = await session.requestSend(text: chordDraft)
        composer.applySendRequest(capturedText: chordDraft, result: chord)
        #expect(chord == .refused)
        #expect(session.pendingDestinationConsent?.id == consent.id)
        #expect(composer.pendingConsentID == consent.id)
        #expect(composer.text == chordDraft)
        #expect(fixture.store.turns.isEmpty)
        #expect(await fixture.transport.callCount() == 0)

        session.declineDestinationConsent(id: consent.id)
        composer.applyConsentDecline(id: consent.id)
        let afterDecline = await session.requestSend(text: chordDraft)
        guard case .consentRequired(let fresh) = afterDecline else {
            Issue.record("permit: the chord after Decline did not request a fresh consent")
            return
        }
        #expect(fresh.id != consent.id)
        #expect(await fixture.transport.callCount() == 0)
    }

    /// Row A7 (scan) and plan step 4c. Production edit that makes this fail:
    /// drop the `isSubmittable` guard from `submitComposer` (Cmd+Return on an
    /// empty or whitespace-only draft would call `requestSend`), move it
    /// after the request Task starts, keep a second send body outside
    /// `submitComposer`, or leave Send's `.disabled` on its own trimming
    /// rule instead of the shared check.
    @Test func submitComposerGuardsSubmittabilityBeforeStartingTheRequestTask() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let body = try #require(
            Self.bracedClosure(after: "private func submitComposer()", in: chat),
            "anti-vacuity: submitComposer is declared"
        )
        let guardRange = try #require(body.range(of: "guard APIChatComposerState.isSubmittable("))
        let taskRange = try #require(body.range(of: "Task {"))
        #expect(guardRange.lowerBound < taskRange.lowerBound)
        #expect(body.contains("await session.requestSend(text:"))
        #expect(body.contains("composerState.applySendRequest(capturedText:"))
        #expect(Self.occurrences(of: "session.requestSend(", in: chat) == 1)
        #expect(chat.contains(".disabled(!APIChatComposerState.isSubmittable(composerState.text))"))
    }

    /// Row A15 (SP9, plan finding 8). Production edit that makes this fail:
    /// remove `.id(session.id)` from the chat pane, so switching a window
    /// between two chat panes keeps one view identity and pane A's draft and
    /// submit closure send to pane B's provider.
    @Test func chatPaneViewIdentityFollowsTheSession() throws {
        let root = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/ConsoleRootView.swift")
        )
        let chatCase = try #require(
            Self.region(from: "case .apiChat(let session):", to: "case .unavailable", in: root),
            "anti-vacuity: the root view renders the chat case"
        )
        try #require(chatCase.contains("APIChatPaneView(session: session, providers: providers)"), "premise: the chat case renders the pane view")
        #expect(chatCase.contains(".id(session.id)"))
    }

    /// Row C9 (scan). Production edit that makes this fail: drop the
    /// `ScrollViewReader`, the transcript-revision `onChange`, its
    /// `scrollTo(transcriptBottomID, anchor: .bottom)`, or the bottom marker,
    /// so new turns and replies stay below the fold.
    @Test func transcriptScrollsToTheLatestTurnOnEachRevision() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        try #require(chat.contains("ScrollViewReader"), "anti-vacuity: the transcript has a scroll reader")
        let onChange = try #require(
            Self.bracedClosure(after: ".onChange(of: APIChatTranscriptRevision.make(turns: session.turns))", in: chat),
            "the transcript revision drives an onChange"
        )
        #expect(onChange.contains("scrollTo(transcriptBottomID, anchor: .bottom)"))
        #expect(chat.contains(".id(transcriptBottomID)"))
        #expect(chat.contains(".id(turn.id)"))
    }

    /// Row D18 (scan). Production edit that makes this fail: render "Always
    /// Allow for This Provider" outside `if session.canRememberDestinationApproval`
    /// (a read-only registry or a failed approval load would offer an
    /// approval that cannot be saved), render it twice, or put Allow Once
    /// behind the same condition (one-shot consent must stay available).
    @Test func alwaysAllowIsRenderedOnlyWhenApprovalsCanBeRemembered() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let gated = try #require(
            Self.bracedClosure(after: "if session.canRememberDestinationApproval", in: chat),
            "anti-vacuity: the approval condition is rendered"
        )
        #expect(gated.contains("Button(\"Always Allow for This Provider\")"))
        #expect(Self.occurrences(of: "Button(\"Always Allow for This Provider\")", in: chat) == 1)
        #expect(chat.contains("Button(\"Allow Once\")"))
        #expect(!gated.contains("Button(\"Allow Once\")"))
    }

    /// SP6 (scan). Production edit that makes this fail: remove the
    /// `window?.firstResponder === self` guard or the `hasMarkedText()` input
    /// from the composer's `performKeyEquivalent`, drop the `keyDown`
    /// fallback, add an NSEvent monitor, `.onKeyPress`, or a
    /// `keyboardShortcut` to the composer or the chat pane, or claim Return
    /// as a menu key equivalent in PaneCommands (always-enabled reserved
    /// items would take Cmd+Return from every terminal pane).
    @Test func commandReturnChordIsScopedToTheFirstResponderComposer() throws {
        let composer = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatComposerTextView.swift")
        )
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let commands = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("App/PaneCommands.swift")
        )
        let keyEquivalent = try #require(
            Self.bracedClosure(after: "override func performKeyEquivalent(with", in: composer),
            "anti-vacuity: the composer overrides performKeyEquivalent"
        )
        #expect(keyEquivalent.contains("window?.firstResponder === self"))
        #expect(keyEquivalent.contains("APIChatComposerKeyPolicy.action("))
        #expect(keyEquivalent.contains("hasMarkedText()"))
        #expect(composer.contains("override func keyDown(with"))
        for forbidden in ["addLocalMonitorForEvents", "addGlobalMonitorForEvents", "onKeyPress", "keyboardShortcut"] {
            #expect(!composer.contains(forbidden), "composer uses \(forbidden)")
            #expect(!chat.contains(forbidden), "chat pane uses \(forbidden)")
        }
        try #require(commands.contains(".keyboardShortcut("), "anti-vacuity: PaneCommands still declares shortcuts")
        #expect(!commands.contains("keyboardShortcut(.return"))
        #expect(!commands.contains("KeyEquivalent.return"))
        #expect(!commands.contains("keyboardShortcut(\"\\r\""))
    }

    /// Amendment 6 rendered chain, rewritten per plan 6.2 for the composer
    /// change (also the B3 view scan). Production edit that makes this fail:
    /// bypass the tested composer state from any control; start a consent
    /// Task before, or without, `beginConsentConfirmation` returning
    /// `.begin` (a double-click would start a second confirmation); drop
    /// `rememberForProvider: true` from Always or add it to Allow Once; bind
    /// the composer elsewhere; leave the consent buttons enabled while
    /// confirming; or directly clear the draft from Retry or a confirmation.
    @Test func chatViewRoutesConsentComposerChangesThroughTheTestedState() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let submit = try #require(Self.bracedClosure(after: "private func submitComposer()", in: chat), "premise: submitComposer exists")
        let send = try #require(Self.bracedClosure(after: "Button(\"Send\")", in: chat), "premise: Send button closure exists")
        let retry = try #require(Self.bracedClosure(after: "Button(\"Retry\")", in: chat), "premise: Retry button closure exists")
        let once = try #require(Self.bracedClosure(after: "Button(\"Allow Once\")", in: chat), "premise: Allow Once closure exists")
        let always = try #require(Self.bracedClosure(after: "Button(\"Always Allow for This Provider\")", in: chat), "premise: Always closure exists")
        let decline = try #require(Self.bracedClosure(after: "Button(\"Decline\"", in: chat), "premise: decline closure exists")

        #expect(chat.contains("@State private var composerState"))
        #expect(chat.contains("APIChatComposerTextView(text: $composerState.text"))
        #expect(send.contains("submitComposer()"))
        #expect(submit.contains("composerState.applySendRequest(capturedText:"))
        #expect(submit.contains("result:"))
        #expect(retry.contains("composerState.applyRetryRequest(result:"))
        for (name, closure) in [("Allow Once", once), ("Always Allow", always)] {
            let begin = closure.range(of: "guard composerState.beginConsentConfirmation(id: consent.id) == .begin else")
            let task = closure.range(of: "Task {")
            if let begin, let task {
                #expect(begin.lowerBound < task.lowerBound, "\(name) starts its Task before beginning the confirmation")
            } else {
                Issue.record("\(name) lacks the begin guard or its Task")
            }
            #expect(closure.contains("composerState.applyConsentConfirmation(id:"), "\(name) bypasses applyConsentConfirmation")
            #expect(closure.contains("result:"), "\(name) does not pass the result")
            #expect(!closure.contains("composerState.text = \"\""), "\(name) clears the draft directly")
            #expect(!closure.contains("composer = \"\""), "\(name) clears the draft directly")
        }
        #expect(always.contains("rememberForProvider: true"))
        #expect(!once.contains("rememberForProvider: true"))
        #expect(chat.contains(".disabled(composerState.isConfirmingConsent)"))
        #expect(!chat.contains("Button(\"Allow conversation send\")"))
        #expect(decline.contains("composerState.applyConsentDecline(id:"))
        #expect(chat.contains("composerState.synchronize(activeConsentID:"))
        #expect(!retry.contains("composer = \"\""))
        #expect(!retry.contains("composerState.text = \"\""))
    }

    /// U1 approved presets. Production edit that makes this fail: omit one
    /// approved day-one preset or add an unapproved provider-specific wire.
    @Test func providerMenuOffersExactlyTheApprovedPresetNames() throws {
        let settings = try Self.productionSource("UI/AIProviderSettingsView.swift")
        for name in ["OpenAI", "LM Studio", "Anthropic"] {
            #expect(settings.contains(name), "missing approved preset \(name)")
        }
        for unapproved in ["Ollama", "Gemini", "Bedrock"] {
            #expect(!settings.contains(unapproved), "unapproved preset \(unapproved)")
        }
    }

    private static func productionSource(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("KlassTerm/\(relativePath)"), encoding: .utf8)
    }

    private static func makeWorkspace(
        workstreamStore: FakeWorkstreamStore,
        chatStore: FakeAPIChatStore,
        providerStore: IntegrationProviderStore,
        transport: any APIChatTransport,
        beforePreparation: @escaping @Sendable () async -> Void = {}
    ) throws -> PaneWorkspace {
        let branchProbe: (String) async -> GitBranchProbe.Info = { _ in
            GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        }
        return try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreamStore,
            portFactory: { FakeChildProcessPort() },
            locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: branchProbe,
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            providerSecureValueStore: InMemorySecureValueStore(),
            aiProviderStore: providerStore,
            apiChatStore: chatStore,
            apiChatTransport: transport,
            apiChatBeforePreparation: beforePreparation
        )
    }

    private static func yieldForWork() async {
        for _ in 0..<200 { await Task.yield() }
    }

    private struct WorkspaceLifecycleFixture {
        let workspace: PaneWorkspace
        let windowID: WindowID
        let workstream: WorkstreamRecord
        let terminal: PaneRecord
        let chat: APIChatSession
        let store: FakeAPIChatStore
    }

    private static func makeWorkspaceLifecycleFixture(
        transport: any APIChatTransport,
        beforePreparation: @escaping @Sendable () async -> Void = {}
    ) throws -> WorkspaceLifecycleFixture {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Chat lifecycle")
        let terminal = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: PerWindowWorkspaceFixture.makeTempDirectory(),
            displayName: "Terminal",
            cli: .claude,
            ordinal: 0
        )
        try workstreamStore.insertPane(terminal)
        let chatPane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/private/chat-lifecycle",
            displayName: "Sending chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 1
        )
        try workstreamStore.insertPane(chatPane)
        let provider = AIProviderRecord(
            name: "Official OpenAI",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.openAIBaseURL,
            defaultModel: "model"
        )
        let store = FakeAPIChatStore(
            pane: APIChatPaneRecord(paneId: chatPane.id, providerId: provider.id, model: "model")
        )
        let workspace = try Self.makeWorkspace(
            workstreamStore: workstreamStore,
            chatStore: store,
            providerStore: IntegrationProviderStore(rows: [provider]),
            transport: transport,
            beforePreparation: beforePreparation
        )
        workspace.loadPersistedState()
        let windowID = PerWindowWorkspaceFixture.openWindow(
            workspace,
            hosting: [workstream.id],
            key: true
        )
        workspace.selectPane(id: terminal.id)
        guard case .apiChat(let chat)? = workspace.runtime(id: chatPane.id) else {
            throw IntegrationFixtureError.recoveryFailed
        }
        return WorkspaceLifecycleFixture(
            workspace: workspace,
            windowID: windowID,
            workstream: workstream,
            terminal: terminal,
            chat: chat,
            store: store
        )
    }

    private struct ComposerInterleavingFixture {
        let session: APIChatSession
        let store: FakeAPIChatStore
        let transport: RecordingWorkspaceChatTransport
        let retryableTurn: APIChatTurnRecord
    }

    private static func makeComposerInterleavingFixture() -> ComposerInterleavingFixture {
        let provider = AIProviderRecord(
            name: "Custom",
            kind: .openAICompatible,
            baseURL: "https://custom.example/v1",
            defaultModel: "model"
        )
        let account = AIProviderRegistry.account(for: provider.id)
        let providers = AIProviderRegistry(
            store: IntegrationProviderStore(rows: [provider]),
            secureStore: RecordingSecureValueStore(items: [account: "key"])
        )
        providers.load()
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/composer-interleaving",
            displayName: "Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let retryableTurn = APIChatTurnRecord(
            paneId: pane.id,
            ordinal: 0,
            userText: "retry this turn",
            state: .interrupted,
            failureCode: .interrupted,
            providerNameAtSend: provider.name,
            modelAtSend: "model"
        )
        let turns = [retryableTurn]
        let record = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        let store = FakeAPIChatStore(pane: record, turns: turns)
        let transport = RecordingWorkspaceChatTransport()
        let session = APIChatSession(
            pane: pane,
            record: record,
            turns: turns,
            providers: providers,
            store: store,
            client: APIChatClient(transport: transport)
        )
        return ComposerInterleavingFixture(
            session: session,
            store: store,
            transport: transport,
            retryableTurn: retryableTurn
        )
    }

    private struct GatedChatFixture {
        let session: APIChatSession
        let store: FakeAPIChatStore
        let transport: RecordingWorkspaceChatTransport
    }

    /// A keyed chat session with no turns whose client pauses in
    /// `beforePreparation` and whose transport pauses in `beforeResponse`.
    private static func makeGatedChatFixture(
        baseURL: String,
        beforePreparation: @escaping @Sendable () async -> Void,
        beforeResponse: @escaping @Sendable () async -> Void = {}
    ) -> GatedChatFixture {
        let provider = AIProviderRecord(
            name: "Gated",
            kind: .openAICompatible,
            baseURL: baseURL,
            defaultModel: "model"
        )
        let account = AIProviderRegistry.account(for: provider.id)
        let providers = AIProviderRegistry(
            store: IntegrationProviderStore(rows: [provider]),
            secureStore: RecordingSecureValueStore(items: [account: "key"])
        )
        providers.load()
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/composer-gated",
            displayName: "Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let record = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        let store = FakeAPIChatStore(pane: record)
        let transport = RecordingWorkspaceChatTransport(beforeResponse: beforeResponse)
        let session = APIChatSession(
            pane: pane,
            record: record,
            turns: [],
            providers: providers,
            store: store,
            client: APIChatClient(transport: transport, beforePreparation: beforePreparation)
        )
        return GatedChatFixture(session: session, store: store, transport: transport)
    }

    /// The bounded wait from `yieldForWork` (200 yields), stopping early.
    private static func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    private static func isPreparing(_ session: APIChatSession) -> Bool {
        if case .preparing = session.state { return true }
        return false
    }

    private static func region(from startNeedle: String, to nextNeedle: String, in source: String) -> String? {
        guard let start = source.range(of: startNeedle) else { return nil }
        let tail = source[start.lowerBound...]
        guard let next = tail.range(of: nextNeedle, range: start.upperBound..<tail.endIndex) else {
            return String(tail)
        }
        return String(tail[..<next.lowerBound])
    }

    private static func bracedClosure(after needle: String, in source: String) -> String? {
        guard let needleRange = source.range(of: needle),
              let open = source.range(of: "{", range: needleRange.upperBound..<source.endIndex)
        else { return nil }
        var depth = 0
        var index = open.lowerBound
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[open.lowerBound...index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = source.startIndex
        while let range = source.range(of: needle, range: start..<source.endIndex) {
            count += 1
            start = range.upperBound
        }
        return count
    }

    private static func suffixes(after needle: String, in source: String) -> [Substring] {
        guard !needle.isEmpty else { return [] }
        var result: [Substring] = []
        var start = source.startIndex
        while let range = source.range(of: needle, range: start..<source.endIndex) {
            result.append(source[range.upperBound...])
            start = range.upperBound
        }
        return result
    }
}

@MainActor
private final class IntegrationProviderStore: AIProviderStore {
    private var rows: [AIProviderRecord]
    private var tombstones: [String] = []

    init(rows: [AIProviderRecord] = []) {
        self.rows = rows
    }

    func loadAll() throws -> [AIProviderRecord] { rows }
    func insert(_ record: AIProviderRecord) throws { rows.append(record) }
    func update(_ record: AIProviderRecord) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else { return }
        rows[index] = record
    }
    func delete(id: UUID, tombstoningAccount account: String) throws {
        rows.removeAll { $0.id == id }
        if !tombstones.contains(account) { tombstones.append(account) }
    }
    func insertTombstone(account: String) throws {
        if !tombstones.contains(account) { tombstones.append(account) }
    }
    func deleteTombstone(account: String) throws { tombstones.removeAll { $0 == account } }
    func loadTombstones() throws -> [String] { tombstones }
}

private actor APIChatPreparationGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private actor RecordingWorkspaceChatTransport: APIChatTransport {
    private var requests: [URLRequest] = []
    private let beforeResponse: @Sendable () async -> Void

    init(beforeResponse: @escaping @Sendable () async -> Void = {}) {
        self.beforeResponse = beforeResponse
    }

    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        requests.append(request)
        await beforeResponse()
        return APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"choices":[{"message":{"content":"answer"}}]}"#.utf8)
        )
    }

    func callCount() -> Int { requests.count }
}

private struct IntegrationTransport: APIChatTransport {
    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        APIChatHTTPResponse(statusCode: 200, data: Data())
    }
}
