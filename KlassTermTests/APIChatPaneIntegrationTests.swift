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

    /// Amendment 5 UI chain for C9-C12, revised for API Chat Composer
    /// Amendment 1 (the view reaches the request and consent seam only
    /// through the session's composer flow methods, which call
    /// `requestSend`, `requestRetry`, `confirmDestinationConsent`, and
    /// `declineDestinationConsent` themselves). Production edit that makes
    /// this fail: call direct send/retry methods or the request/consent seam
    /// from the view, omit either the destination or conversation payload
    /// label, or leave send, retry, confirmation, or decline unwired.
    @Test func chatViewRequestsAndConfirmsNamedConversationConsentWithoutDirectSend() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        try #require(chat.contains("Button(\"Send\")"), "premise: Send remains rendered")
        try #require(chat.contains("Button(\"Retry\")"), "premise: Retry remains rendered")

        #expect(chat.contains("session.submitComposer()"))
        #expect(chat.contains("session.retryFromComposer(turnID:"))
        #expect(chat.contains("pendingDestinationConsent"))
        #expect(chat.contains("consent.origin.displayName"))
        #expect(chat.contains("conversationHistoryAndConfiguredCredential"))
        #expect(chat.contains("session.confirmComposerConsent(id:"))
        #expect(chat.contains("session.declineComposerConsent(id:"))
        for seam in ["requestSend(", "requestRetry(", "confirmDestinationConsent(", "declineDestinationConsent("] {
            #expect(!chat.contains(seam), "the view bypasses the composer flow through \(seam)")
        }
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

    // MARK: - API Chat Composer batch 2 (real session and scans), revised for Amendment 1

    /// Row B1 (race, SP7; Amendment 1 fixture 6.1). The composer lives in the
    /// session, and the session synchronizes the marker itself when it clears
    /// the consent at confirm start. Production edit that makes this fail:
    /// let `synchronize(activeConsentID: nil)` (run inside
    /// `setPendingDestinationConsent`) drop a confirming marker (the item 2
    /// defect: the started send leaves its draft), have `confirmComposerConsent`
    /// skip `beginConsentConfirmation`, or have `submitComposer` skip
    /// `composer.applySendRequest`. Paired positives: the request is really
    /// issued (turn row, one transport call) and the draft is untouched and
    /// locked until the result arrives.
    @Test func confirmedCustomSendClearsItsDraftWhenTheConsentClearsMidConfirmation() async throws {
        let fixture = Self.makeGatedCustomComposerFixture()
        let session = fixture.session
        session.composer.text = "hello"
        guard case .consentRequired(let consent)? = await session.submitComposer() else {
            Issue.record("premise: submitComposer on a custom provider did not request consent")
            return
        }
        try #require(session.composer.pendingConsentID == consent.id, "premise: the session recorded the Send marker")
        try #require(session.composer.locksDraftForPendingSend, "premise: a pending Send consent locks the draft")

        let confirm = Task { await session.confirmComposerConsent(id: consent.id, rememberForProvider: false) }
        guard await Self.gateEntered(fixture.gate) else {
            await fixture.gate.release()
            _ = await confirm.value
            Issue.record("premise: the confirmation did not pause in preparation")
            return
        }
        await fixture.gate.waitUntilEntered()
        #expect(session.pendingDestinationConsent == nil, "premise: the consent is consumed at confirm start")
        #expect(session.composer.pendingConsentID == consent.id)
        #expect(session.composer.isConfirmingConsent)
        #expect(session.composer.locksDraftForPendingSend)
        #expect(session.composer.text == "hello")

        await fixture.gate.release()
        let result = await confirm.value
        await Self.yieldForWork()

        #expect(result == .started)
        #expect(session.composer.text == "")
        #expect(session.composer.pendingConsentID == nil)
        #expect(session.composer.locksDraftForPendingSend == false)
        #expect(fixture.store.turns.last?.userText == "hello")
        #expect(await fixture.transport.callCount() == 1)
    }

    /// Row B17 (SP7, fixture 6.1 variant). A programmatic edit during the
    /// gated confirming suspension survives the started send (the UI locks
    /// the draft, but the state rule must hold). Production edit that makes
    /// this fail: clear the draft on `.started` without comparing it with the
    /// captured text, or send the edited text instead of the captured one.
    /// Paired positive: the captured "hello" is what was sent.
    @Test func draftEditedDuringConfirmationSurvivesTheStartedSend() async throws {
        let fixture = Self.makeGatedCustomComposerFixture()
        let session = fixture.session
        session.composer.text = "hello"
        guard case .consentRequired(let consent)? = await session.submitComposer() else {
            Issue.record("premise: submitComposer on a custom provider did not request consent")
            return
        }
        let confirm = Task { await session.confirmComposerConsent(id: consent.id, rememberForProvider: false) }
        guard await Self.gateEntered(fixture.gate) else {
            await fixture.gate.release()
            _ = await confirm.value
            Issue.record("premise: the confirmation did not pause in preparation")
            return
        }
        await fixture.gate.waitUntilEntered()
        session.composer.text = "edited"

        await fixture.gate.release()
        let result = await confirm.value
        await Self.yieldForWork()

        #expect(result == .started)
        #expect(session.composer.text == "edited")
        #expect(session.composer.pendingConsentID == nil)
        #expect(fixture.store.turns.last?.userText == "hello")
        #expect(await fixture.transport.callCount() == 1)
    }

    /// Row B16. A consent created by a direct `requestSend` leaves no composer
    /// marker; two composer confirmations then both begin, the session
    /// consumes the token once, and nothing clears the unrelated draft.
    /// Production edit that makes this fail: have `beginConsentConfirmation`
    /// refuse when no marker matches (the first confirmation never runs),
    /// let the session honour the consent twice, or clear the draft on a
    /// started send with no marker. Paired positive: one turn and one
    /// transport call for the direct message.
    @Test func twoComposerConfirmationsWithoutAMarkerConsumeTheConsentOnce() async throws {
        let fixture = Self.makeGatedCustomComposerFixture()
        let session = fixture.session
        session.composer.text = "unrelated draft"
        guard case .consentRequired(let consent) = await session.requestSend(text: "direct message") else {
            Issue.record("premise: the direct custom request did not ask for consent")
            return
        }
        try #require(session.composer.pendingConsentID == nil, "premise: a direct request leaves no composer marker")

        let first = Task { await session.confirmComposerConsent(id: consent.id, rememberForProvider: false) }
        guard await Self.gateEntered(fixture.gate) else {
            await fixture.gate.release()
            _ = await first.value
            Issue.record("the first composer confirmation never reached preparation")
            return
        }
        await fixture.gate.waitUntilEntered()
        let second = await session.confirmComposerConsent(id: consent.id, rememberForProvider: false)
        #expect(second == .refused)

        await fixture.gate.release()
        let firstResult = await first.value
        await Self.yieldForWork()
        #expect(firstResult == .started)
        #expect(session.composer.text == "unrelated draft")
        #expect(session.composer.pendingConsentID == nil)
        #expect(fixture.store.turns.count == 1)
        #expect(fixture.store.turns.last?.userText == "direct message")
        #expect(await fixture.transport.callCount() == 1)
    }

    /// Row A8. A composer chord while the confirmed request is `.preparing`
    /// and then `.sending`. Production edit that makes this fail: route the
    /// chord around `requestSend`'s in-flight guard (a second request
    /// starts), clear or replace the draft or marker on the refusal, or
    /// leave `submitComposer` unimplemented. The final permit proves the
    /// refusals come from the in-flight state.
    @Test func composerChordDuringPreparingOrSendingIsRefusedAndKeepsTheDraft() async throws {
        let responseGate = APIChatPreparationGate()
        let fixture = Self.makeGatedCustomComposerFixture(beforeResponse: { await responseGate.pause() })
        let session = fixture.session
        session.composer.text = "first message"
        guard case .consentRequired(let consent)? = await session.submitComposer() else {
            await responseGate.release()
            Issue.record("premise: submitComposer on a custom provider did not request consent")
            return
        }
        let confirm = Task { await session.confirmComposerConsent(id: consent.id, rememberForProvider: false) }
        guard await Self.gateEntered(fixture.gate) else {
            await fixture.gate.release()
            await responseGate.release()
            _ = await confirm.value
            Issue.record("premise: the confirmation did not pause in preparation")
            return
        }
        await fixture.gate.waitUntilEntered()

        #expect(Self.isPreparing(session))
        let preparingChord = await session.submitComposer()
        #expect(preparingChord == .refused)
        #expect(session.composer.text == "first message")
        #expect(session.composer.pendingConsentID == consent.id)
        #expect(session.composer.isConfirmingConsent)

        await fixture.gate.release()
        let confirmed = await confirm.value
        #expect(confirmed == .started)
        #expect(session.composer.text == "")
        guard case .sending = session.state else {
            await responseGate.release()
            await Self.yieldForWork()
            Issue.record("premise: the confirmed send is not in flight")
            return
        }
        var transportEntered = false
        for _ in 0..<200 {
            if await fixture.transport.callCount() == 1 { transportEntered = true; break }
            await Task.yield()
        }
        #expect(transportEntered, "premise: the first request reached the transport")

        session.composer.text = "second while sending"
        let sendingChord = await session.submitComposer()
        #expect(sendingChord == .refused)
        #expect(session.composer.text == "second while sending")
        #expect(session.pendingDestinationConsent == nil)
        #expect(fixture.store.turns.count == 1)
        #expect(await fixture.transport.callCount() == 1)

        await responseGate.release()
        let settled = await Self.waitUntil({ session.state == .ready })
        #expect(settled, "premise: the first reply completed")
        let permitted = await session.submitComposer()
        #expect(Self.isConsentRequest(permitted), "permit: once ready, the chord asks for a fresh consent")
        #expect(session.composer.text == "second while sending")
    }

    /// Row A9. A composer chord while the custom consent prompt is open.
    /// Production edit that makes this fail: let the chord auto-confirm the
    /// open consent, start a request, replace the pending marker, or clear
    /// the draft; or have `declineComposerConsent` leave the consent, the
    /// marker, or the draft lock behind. Permit: after Decline, the same
    /// chord asks for a fresh consent.
    @Test func composerChordWhileConsentIsPendingIsRefusedAndLeavesThePromptOpen() async throws {
        let fixture = Self.makeGatedCustomComposerFixture()
        let session = fixture.session
        session.composer.text = "first draft"
        guard case .consentRequired(let consent)? = await session.submitComposer() else {
            Issue.record("premise: submitComposer on a custom provider did not request consent")
            return
        }

        let chord = await session.submitComposer()
        #expect(chord == .refused)
        #expect(session.pendingDestinationConsent?.id == consent.id)
        #expect(session.composer.pendingConsentID == consent.id)
        #expect(session.composer.isConfirmingConsent == false)
        #expect(session.composer.text == "first draft")
        #expect(fixture.store.turns.isEmpty)
        #expect(await fixture.transport.callCount() == 0)

        session.declineComposerConsent(id: consent.id)
        #expect(session.pendingDestinationConsent == nil)
        #expect(session.composer.pendingConsentID == nil)
        #expect(session.composer.locksDraftForPendingSend == false)
        #expect(session.composer.text == "first draft")
        guard case .consentRequired(let fresh)? = await session.submitComposer() else {
            Issue.record("permit: the chord after Decline did not request a fresh consent")
            return
        }
        #expect(fresh.id != consent.id)
        #expect(await fixture.transport.callCount() == 0)
    }

    /// Row A18 (session arm, Amendment 1, 3.7). Production edit that makes
    /// this fail: let a 300,000-byte draft reach the consent prompt, drop or
    /// clear the oversized draft, or refuse a draft of exactly 262,144 bytes
    /// (an off-by-one cap). Note: `requestSend`'s own `textIsSendable` also
    /// refuses an oversized text, so this arm cannot see whether
    /// `submitComposer` skips the call; the A7 scan pins that guard.
    @Test func oversizedComposerDraftIsRefusedAndKeptWhileTheCapIsSendable() async throws {
        try #require(APIChatLimits.userMessageBytes == 262_144)
        let fixture = Self.makeGatedCustomComposerFixture()
        let session = fixture.session
        let oversized = String(repeating: "a", count: 300_000)
        try #require(oversized.utf8.count == 300_000)
        session.composer.text = oversized
        let refused = await session.submitComposer()
        #expect(refused == .refused)
        #expect(session.pendingDestinationConsent == nil)
        #expect(session.composer.pendingConsentID == nil)
        #expect(session.composer.text == oversized)

        let atCap = String(repeating: "b", count: 262_144)
        try #require(atCap.utf8.count == 262_144)
        session.composer.text = atCap
        let permitted = await session.submitComposer()
        #expect(Self.isConsentRequest(permitted))
        #expect(session.composer.text == atCap)
        #expect(await fixture.transport.callCount() == 0)
    }

    /// Row B10 (session level; the hosted swap is B3h). Each pane's session
    /// owns its own composer. Production edit that makes this fail: share
    /// one composer between sessions (a static, a workspace-level draft, or
    /// view state), or have `submitComposer` send another pane's text.
    /// Paired positive: B's submit sends B's text, and A's draft and store
    /// are untouched.
    @Test func eachChatSessionOwnsAnIndependentComposerDraft() async throws {
        let paneA = Self.makeGatedCustomComposerFixture()
        let paneB = Self.makeGatedCustomComposerFixture()
        await paneA.gate.release()
        await paneB.gate.release()
        paneA.session.composer.text = "alpha"
        paneB.session.composer.text = "beta"
        try #require(paneA.session.id != paneB.session.id, "premise: two distinct panes")

        guard case .consentRequired(let consentB)? = await paneB.session.submitComposer() else {
            Issue.record("premise: submitComposer in pane B did not request consent")
            return
        }
        #expect(paneA.session.composer.text == "alpha")
        #expect(paneA.session.composer.pendingConsentID == nil)
        #expect(paneA.session.pendingDestinationConsent == nil)

        let started = await paneB.session.confirmComposerConsent(id: consentB.id, rememberForProvider: false)
        await Self.yieldForWork()
        #expect(started == .started)
        #expect(paneB.session.composer.text == "")
        #expect(paneB.store.turns.last?.userText == "beta")
        #expect(paneA.session.composer.text == "alpha")
        #expect(paneA.store.turns.isEmpty)
        #expect(await paneA.transport.callCount() == 0)
    }

    /// Row B15. A pending Send consent survives switching away from the chat
    /// pane and back. Production edit that makes this fail: withdraw the
    /// consent or drop the marker on deselection, unlock the draft, or
    /// rebuild the session on reselection. Premise: the terminal pane really
    /// was presented in between.
    @Test func pendingSendConsentSurvivesSwitchingAwayAndBack() async throws {
        let fixture = try Self.makeWorkspaceLifecycleFixture(
            transport: RecordingWorkspaceChatTransport(),
            baseURL: "https://custom.example/v1"
        )
        fixture.workspace.selectPane(id: fixture.chat.id)
        fixture.chat.composer.text = "captured draft"
        guard case .consentRequired(let consent)? = await fixture.chat.submitComposer() else {
            Issue.record("premise: submitComposer on a custom provider did not request consent")
            return
        }
        fixture.workspace.selectPane(id: fixture.terminal.id)
        #expect(fixture.workspace.presentedRuntime(inWindow: fixture.windowID)?.id == fixture.terminal.id)
        fixture.workspace.selectPane(id: fixture.chat.id)
        guard case .apiChat(let chat)? = fixture.workspace.runtime(id: fixture.chat.id) else {
            Issue.record("premise: the chat runtime is gone after reselection")
            return
        }
        #expect(chat === fixture.chat)
        #expect(chat.pendingDestinationConsent?.id == consent.id)
        #expect(chat.composer.pendingConsentID == consent.id)
        #expect(chat.composer.locksDraftForPendingSend)
        #expect(chat.composer.text == "captured draft")
    }

    /// Row B12. Moving the workstream to another window keeps the same
    /// session and its draft. Production edit that makes this fail: rebuild
    /// the chat session (or its composer) when the hosting window changes.
    /// Paired positive: the moved pane's composer still submits its draft.
    @Test func composerDraftSurvivesMovingTheWorkstreamToAnotherWindow() async throws {
        let fixture = try Self.makeWorkspaceLifecycleFixture(
            transport: RecordingWorkspaceChatTransport(),
            baseURL: "https://custom.example/v1"
        )
        fixture.workspace.selectPane(id: fixture.chat.id)
        fixture.chat.composer.text = "travelling draft"
        let second = PerWindowWorkspaceFixture.openWindow(fixture.workspace, hosting: [], key: true)
        try #require(second != fixture.windowID, "premise: a second window")
        fixture.workspace.showWorkstream(fixture.workstream.id, inWindow: second)
        try #require(
            fixture.workspace.windows.window(hosting: fixture.workstream.id) == second,
            "premise: the workstream moved to the second window"
        )
        guard case .apiChat(let chat)? = fixture.workspace.runtime(id: fixture.chat.id) else {
            Issue.record("premise: the chat runtime is gone after the move")
            return
        }
        #expect(chat === fixture.chat)
        #expect(chat.composer.text == "travelling draft")
        guard case .consentRequired? = await chat.submitComposer() else {
            Issue.record("the moved pane's composer did not submit its draft")
            return
        }
        #expect(chat.composer.text == "travelling draft")
        #expect(chat.composer.locksDraftForPendingSend)
    }

    /// Row B13. Closing and reopening the workstream with a draft and a
    /// pending Send consent keeps the draft, withdraws the consent, drops
    /// the marker, and unlocks the draft. Production edit that makes this
    /// fail: leave `closeWorkstream` without `withdrawPendingDestinationConsent`
    /// (the prompt reappears on reopen), clear the draft on withdrawal, keep
    /// the marker or the lock, or count a pending consent as an active pane.
    @Test func closingAWorkstreamWithdrawsThePendingConsentAndKeepsTheDraft() async throws {
        let fixture = try Self.makeWorkspaceLifecycleFixture(
            transport: RecordingWorkspaceChatTransport(),
            baseURL: "https://custom.example/v1"
        )
        fixture.workspace.selectPane(id: fixture.chat.id)
        fixture.chat.composer.text = "draft at close"
        guard case .consentRequired(let consent)? = await fixture.chat.submitComposer() else {
            Issue.record("premise: submitComposer on a custom provider did not request consent")
            return
        }
        try #require(fixture.chat.composer.pendingConsentID == consent.id, "premise: the marker is recorded")

        let outcome = fixture.workspace.closeWorkstream(
            fixture.workstream.id,
            inWindow: fixture.windowID,
            stoppingActivePanes: false
        )
        #expect(outcome == .closed(stoppedPaneCount: 0))
        fixture.workspace.showWorkstream(fixture.workstream.id, inWindow: fixture.windowID)
        guard case .apiChat(let chat)? = fixture.workspace.runtime(id: fixture.chat.id) else {
            Issue.record("premise: the chat runtime is gone after reopen")
            return
        }
        #expect(chat === fixture.chat)
        #expect(chat.pendingDestinationConsent == nil)
        #expect(chat.composer.pendingConsentID == nil)
        #expect(chat.composer.locksDraftForPendingSend == false)
        #expect(chat.composer.text == "draft at close")
    }

    /// Row D53. After a workstream close withdraws a pending consent, the
    /// old consent can no longer be confirmed and the next submit asks again.
    /// Production edit that makes this fail: keep the withdrawn consent
    /// confirmable (a close and reopen would send without a fresh prompt),
    /// or leave the session unable to offer a new consent after the
    /// withdrawal. Paired positive: a fresh consent with a new id.
    @Test func withdrawnConsentCannotBeConfirmedAfterReopenAndANewOneIsOffered() async throws {
        let transport = RecordingWorkspaceChatTransport()
        let fixture = try Self.makeWorkspaceLifecycleFixture(
            transport: transport,
            baseURL: "https://custom.example/v1"
        )
        fixture.workspace.selectPane(id: fixture.chat.id)
        fixture.chat.composer.text = "draft at close"
        guard case .consentRequired(let consent)? = await fixture.chat.submitComposer() else {
            Issue.record("premise: submitComposer on a custom provider did not request consent")
            return
        }
        _ = fixture.workspace.closeWorkstream(fixture.workstream.id, inWindow: fixture.windowID, stoppingActivePanes: false)
        fixture.workspace.showWorkstream(fixture.workstream.id, inWindow: fixture.windowID)
        #expect(fixture.chat.pendingDestinationConsent == nil)

        let stale = await fixture.chat.confirmComposerConsent(id: consent.id, rememberForProvider: false)
        await Self.yieldForWork()
        #expect(stale == .refused)
        #expect(fixture.store.turns.isEmpty)
        #expect(await transport.callCount() == 0)

        guard case .consentRequired(let fresh)? = await fixture.chat.submitComposer() else {
            Issue.record("permit: no fresh consent after the withdrawal")
            return
        }
        #expect(fresh.id != consent.id)
        #expect(fixture.chat.composer.pendingConsentID == fresh.id)
    }

    /// Amendment 1, 3.1 (session source). Every write to
    /// `pendingDestinationConsent` outside the initializer goes through
    /// `setPendingDestinationConsent`, which also synchronizes the composer.
    /// Production edit that makes this fail: assign `pendingDestinationConsent`
    /// directly in `offerConsent`, `confirmDestinationConsent`,
    /// `declineDestinationConsent`, `cancel`, `markUnavailable`, or
    /// `withdrawPendingDestinationConsent` (that write would skip the marker
    /// synchronization), or drop the `composer.synchronize` call from the
    /// setter.
    @Test func everyPendingConsentWriteGoesThroughTheSynchronizingSetter() throws {
        let session = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("APIChat/APIChatSession.swift")
        )
        let initializer = try #require(
            Self.bracedClosure(after: "init(\n        pane: PaneRecord,", in: session),
            "anti-vacuity: the session initializer is found"
        )
        let setter = try #require(
            Self.bracedClosure(after: "func setPendingDestinationConsent(", in: session),
            "the synchronizing setter is declared"
        )
        let needle = "pendingDestinationConsent = "
        #expect(Self.occurrences(of: needle, in: setter) == 1)
        #expect(setter.contains("composer.synchronize(activeConsentID:"))
        #expect(Self.occurrences(of: needle, in: session) - Self.occurrences(of: needle, in: initializer) == 1)
    }

    /// Row A7 (scan) and Amendment 1, 3.1 and 3.7. Production edit that makes
    /// this fail: drop the `isSubmittable` or `exceedsMessageLimit` guard from
    /// the session's `submitComposer` (or place it after `requestSend`), skip
    /// `composer.applySendRequest`, call `requestSend` from the view, or leave
    /// Send's `.disabled` without the shared checks.
    @Test func submitComposerGuardsSubmittabilityBeforeStartingTheRequestTask() throws {
        let session = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("APIChat/APIChatSession.swift")
        )
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let body = try #require(
            Self.bracedClosure(after: "func submitComposer() async -> APIChatActionResult?", in: session),
            "anti-vacuity: submitComposer is declared on the session"
        )
        let request = try #require(body.range(of: "await requestSend(text:"), "submitComposer calls requestSend")
        let submittable = try #require(body.range(of: "APIChatComposerState.isSubmittable("))
        let limit = try #require(body.range(of: "APIChatComposerState.exceedsMessageLimit("))
        #expect(submittable.lowerBound < request.lowerBound)
        #expect(limit.lowerBound < request.lowerBound)
        #expect(body.contains("composer.applySendRequest(capturedText:"))
        #expect(!chat.contains("requestSend("))
        #expect(chat.contains("APIChatComposerState.isSubmittable(session.composer.text)"))
        #expect(chat.contains("APIChatComposerState.exceedsMessageLimit(session.composer.text)"))
    }

    /// Row A19 (scan; the hosted half is B3h). Production edit that makes
    /// this fail: let the Send button submit while the composer has marked
    /// text (an IME composition would send without its uncommitted text),
    /// check the guard after the submit starts, or give the text view a
    /// different handle from the one Send reads.
    @Test func sendButtonRefusesWhileTheComposerHasMarkedText() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let send = try #require(Self.bracedClosure(after: "Button(\"Send\")", in: chat), "premise: Send button closure exists")
        let markedGuard = try #require(send.range(of: "guard !composerHandle.hasMarkedText else"), "Send guards on marked text")
        let submit = try #require(send.range(of: "session.submitComposer()"), "Send submits through the session")
        #expect(markedGuard.lowerBound < submit.lowerBound)
        #expect(chat.contains("handle: composerHandle"))
    }

    /// Row A15 (SP9, plan finding 8; Amendment 1 keeps it for the remaining
    /// view-owned state). Production edit that makes this fail: remove
    /// `.id(session.id)` from the chat pane, so switching a window between
    /// two chat panes reuses the composer height, settings drafts, and
    /// presentation id of the other pane.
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

    /// Review finding 4 (render half; plan step 4f; declared
    /// characterisation: green before the fix, it pins what the fix must
    /// keep). A SwiftUI `Text` has no `NSView`, so this is a scan, pinned to
    /// what the block draws rather than to the property existing. Production
    /// edit that makes this fail: drop the notice, draw something other than
    /// `Text(notice)` under `if let notice = session.destinationApprovalNotice`.
    @Test func approvalSaveNoticeIsDrawnUnderItsOwnCondition() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let block = try #require(
            Self.bracedClosure(after: "if let notice = session.destinationApprovalNotice", in: chat),
            "the pane renders the approval-save notice under its own condition"
        )
        #expect(block.contains("Text(notice)"), "the block draws the notice text")
    }

    /// Review finding 10 (Codex 26), tightened by findings 34 and 40. A retry
    /// consent resends an earlier turn's text, not the composer draft, so its
    /// prompt must say so; the send prompt keeps its wording (the paired
    /// positive). The scan reads the string literals of the consent block
    /// (from `if let consent = session.pendingDestinationConsent` to the
    /// notice). The retry prompt is the only literal inside the braces of
    /// `if session.pendingConsentIsForRetry {`; it says resend or retry, does
    /// not say "failed message" (interrupted turns retry too) or "the new
    /// message", names the credential, and interpolates the destination. The
    /// plan's send wording appears exactly once, outside those braces. The
    /// Retry button's accessibility hint does not say "failed message"
    /// either. Production edit that makes this fail: invert or drop the
    /// `pendingConsentIsForRetry` branch (the send prompt would sit inside it
    /// or the retry prompt outside it), reword the send prompt, say "failed
    /// message" in the retry prompt or the Retry hint (current code), or
    /// drop the destination or credential from the retry prompt.
    @Test func retryConsentNamesTheResendAndTheSendConsentKeepsItsWording() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let block = try #require(
            Self.region(from: "if let consent = session.pendingDestinationConsent", to: "if let notice = session.destinationApprovalNotice", in: chat),
            "anti-vacuity: the pane renders the destination consent block before the notice"
        )
        let literals = Self.stringLiterals(in: block)
        try #require(!literals.isEmpty, "anti-vacuity: the consent block has string literals")
        let compactBlock = block.filter { !$0.isWhitespace }
        try #require(compactBlock.components(separatedBy: "pendingConsentIsForRetry").count - 1 == 1,
            "the consent block reads pendingConsentIsForRetry exactly once")
        try #require(compactBlock.contains("ifsession.pendingConsentIsForRetry{"),
            "the branch condition is exactly `if session.pendingConsentIsForRetry {` (no negation, no comparison)")
        let retryBranch = try #require(
            Self.bracedClosure(after: "if session.pendingConsentIsForRetry {", in: block),
            "anti-vacuity: the consent block branches on pendingConsentIsForRetry"
        )
        let retryLiterals = Self.stringLiterals(in: retryBranch)
        let sendPrompt = "\"Send the new message and conversation history, along with the configured API credential, to \\(consent.origin.displayName)?\""
        try #require(retryLiterals.count == 1, "the retry branch holds exactly one prompt literal: \(retryLiterals)")
        let retryPrompt = try #require(retryLiterals.first)

        #expect(literals.filter { $0 == sendPrompt }.count == 1, "the send consent keeps its wording")
        #expect(!retryLiterals.contains(sendPrompt), "the send prompt is outside the retry branch")
        let lowered = retryPrompt.lowercased()
        #expect(lowered.contains("resend") || lowered.contains("retry"), "the retry prompt says it resends")
        #expect(!lowered.contains("failed message"), "an interrupted turn retries too, so the prompt cannot call it failed")
        #expect(!lowered.contains("the new message"), "the retry prompt is not the send prompt")
        #expect(retryPrompt.contains("credential") && retryPrompt.contains("\\(consent.origin.displayName)"),
            "the retry prompt names the credential and the destination")

        let retryButton = try #require(
            Self.region(from: "Button(\"Retry\")", to: "if case .unsavedResponse", in: chat),
            "anti-vacuity: the pane renders the Retry button before Retry Save"
        )
        let hint = try #require(
            Self.stringLiterals(in: retryButton).first { $0.lowercased().contains("destination confirmation") },
            "the Retry button has its accessibility hint"
        )
        #expect(!hint.lowercased().contains("failed message"), "the Retry hint does not call every retryable turn failed")
    }

    /// SP6 (scan; Amendment 1, 3.2). Production edit that makes this fail:
    /// remove the `window?.firstResponder === self` guard from the composer's
    /// `performKeyEquivalent` or its `keyDown` fallback, drop the
    /// `hasMarkedText()` input, add an NSEvent monitor, `.onKeyPress`, or a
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
        let keyDown = try #require(
            Self.bracedClosure(after: "override func keyDown(with", in: composer),
            "the composer overrides keyDown"
        )
        #expect(keyEquivalent.contains("window?.firstResponder === self"))
        #expect(keyEquivalent.contains("APIChatComposerKeyPolicy.action("))
        #expect(keyEquivalent.contains("hasMarkedText()"))
        #expect(keyDown.contains("window?.firstResponder === self"))
        #expect(keyDown.contains("APIChatComposerKeyPolicy.action("))
        for forbidden in ["addLocalMonitorForEvents", "addGlobalMonitorForEvents", "onKeyPress", "keyboardShortcut"] {
            #expect(!composer.contains(forbidden), "composer uses \(forbidden)")
            #expect(!chat.contains(forbidden), "chat pane uses \(forbidden)")
        }
        try #require(commands.contains(".keyboardShortcut("), "anti-vacuity: PaneCommands still declares shortcuts")
        #expect(!commands.contains("keyboardShortcut(.return"))
        #expect(!commands.contains("KeyEquivalent.return"))
        #expect(!commands.contains("keyboardShortcut(\"\\r\""))
    }

    /// Amendment 6 rendered chain, rewritten per plan 6.2 and Amendment 1,
    /// section 7 (session-owned composer). Production edit that makes this
    /// fail: keep a view-owned `composerState`; bind the text view to anything
    /// but `$session.composer.text`; send, retry, confirm, or decline from the
    /// view without the session's composer flow methods; drop or swap
    /// `rememberForProvider` between Allow Once and Always; keep the view's
    /// `.onChange(of: session.pendingDestinationConsent` (the session
    /// synchronizes now, and the view may not be mounted); leave the consent
    /// buttons enabled while confirming; or clear the draft directly.
    @Test func chatViewRoutesConsentComposerChangesThroughTheTestedState() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("UI/APIChatPaneView.swift")
        )
        let send = try #require(Self.bracedClosure(after: "Button(\"Send\")", in: chat), "premise: Send button closure exists")
        let retry = try #require(Self.bracedClosure(after: "Button(\"Retry\")", in: chat), "premise: Retry button closure exists")
        let once = try #require(Self.bracedClosure(after: "Button(\"Allow Once\")", in: chat), "premise: Allow Once closure exists")
        let always = try #require(Self.bracedClosure(after: "Button(\"Always Allow for This Provider\")", in: chat), "premise: Always closure exists")
        let decline = try #require(Self.bracedClosure(after: "Button(\"Decline\"", in: chat), "premise: decline closure exists")

        #expect(!chat.contains("composerState"))
        #expect(chat.contains("APIChatComposerTextView(text: $session.composer.text"))
        #expect(send.contains("session.submitComposer()"))
        #expect(retry.contains("session.retryFromComposer(turnID:"))
        #expect(once.contains("session.confirmComposerConsent(id: consent.id, rememberForProvider: false)"))
        #expect(always.contains("session.confirmComposerConsent(id: consent.id, rememberForProvider: true)"))
        #expect(decline.contains("session.declineComposerConsent(id: consent.id)"))
        #expect(!chat.contains(".onChange(of: session.pendingDestinationConsent"))
        #expect(chat.contains(".disabled(session.composer.isConfirmingConsent)"))
        #expect(!chat.contains("Button(\"Allow conversation send\")"))
        for (name, closure) in [("Send", send), ("Retry", retry), ("Allow Once", once), ("Always Allow", always), ("Decline", decline)] {
            #expect(!closure.contains("composer.text = "), "\(name) writes the draft directly")
        }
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
        beforePreparation: @escaping @Sendable () async -> Void = {},
        baseURL: String = AIProviderPreset.openAIBaseURL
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
            name: baseURL == AIProviderPreset.openAIBaseURL ? "Official OpenAI" : "Custom",
            kind: .openAICompatible,
            baseURL: baseURL,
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

    private struct GatedCustomComposerFixture {
        let session: APIChatSession
        let store: FakeAPIChatStore
        let transport: RecordingWorkspaceChatTransport
        let gate: APIChatPreparationGate
    }

    /// Amendment 1 fixture 6: a keyed custom provider
    /// (`https://custom.example/v1`), no turns (state `.ready`), a fake store,
    /// a recording transport that pauses in `beforeResponse`, and a client
    /// that pauses in preparation until `gate.release()`.
    private static func makeGatedCustomComposerFixture(
        beforeResponse: @escaping @Sendable () async -> Void = {}
    ) -> GatedCustomComposerFixture {
        let gate = APIChatPreparationGate()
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
            client: APIChatClient(transport: transport, beforePreparation: { await gate.pause() })
        )
        return GatedCustomComposerFixture(session: session, store: store, transport: transport, gate: gate)
    }

    /// Bounded entry check (200 yields, the `yieldForWork` bound): `true`
    /// once the gate has been entered, `false` if it never is, so a refused
    /// action cannot hang the test on `waitUntilEntered()`.
    private static func gateEntered(_ gate: APIChatPreparationGate) async -> Bool {
        for _ in 0..<200 {
            if await gate.hasEntered() { return true }
            await Task.yield()
        }
        return await gate.hasEntered()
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

    private static func isConsentRequest(_ result: APIChatActionResult?) -> Bool {
        if case .consentRequired? = result { return true }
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

    /// The double-quoted string literals in `source`, quotes included and
    /// escapes (such as `\(`) left as written. Single-line literals only.
    private static func stringLiterals(in source: String) -> [String] {
        var literals: [String] = []
        var current: String?
        var escaped = false
        for character in source {
            if var literal = current {
                literal.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    literals.append(literal)
                    current = nil
                    continue
                } else if character == "\n" {
                    current = nil
                    continue
                }
                current = literal
            } else if character == "\"" {
                current = "\""
            }
        }
        return literals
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

    func hasEntered() -> Bool { entered }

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
