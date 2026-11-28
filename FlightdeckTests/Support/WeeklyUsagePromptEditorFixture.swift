import Foundation
import Testing
@testable import Flightdeck

/// Editor boundary spy only. Persistence and admission are covered by the real
/// SQLite fixture in batch 2; this spy records the exact workspace edit command.
@MainActor
enum WeeklyUsagePromptEditorFixture {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let source = UsageSourceKey.claude(configDir: nil)

    static func draft(body: String = "Wrap up the clicked pane") -> WeeklyUsagePromptDraft {
        WeeklyUsagePromptDraft(body: body, remainingPercent: "5", removeAfterDelivery: false)
    }

    static func record(paneID: PaneID, fired: Bool = false) -> WeeklyUsagePromptRecord {
        WeeklyUsagePromptRecord(id: PromptScheduleID(), paneID: paneID, revision: 7,
            definition: WeeklyUsagePromptDefinition(body: "Original weekly request", remainingPercent: 5,
                removeAfterDelivery: false, source: source), cycle: 3, firedCycle: fired ? 3 : nil,
            lastEvidence: nil, resetFloor: nil, boundMessageID: fired ? PeerMessageID() : nil,
            rateTokens: 4, rateRefillAt: now)
    }

    @MainActor
    final class Store: PeerMessageStore {
        let interval = PromptScheduleEditorFixture.Store()
        var rows: [PaneID: WeeklyUsagePromptRecord] = [:]
        var writeError: WeeklyUsagePromptError?
        private(set) var commands: [WeeklyUsagePromptCommand] = []
        var editCommands: [WeeklyUsagePromptCommand] {
            commands.filter { switch $0 { case .save, .remove: return true; default: return false } }
        }
        func loadAll() throws -> [PeerMessageRecord] { try interval.loadAll() }
        func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord { try interval.insert(record) }
        func update(_ records: [PeerMessageRecord]) throws { try interval.update(records) }
        func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int {
            try interval.deleteTerminal(olderThan: cutoff, keepingNewest: keepingNewest)
        }
        func loadAutoDeliverOverrides() throws -> [PaneID: Bool] { try interval.loadAutoDeliverOverrides() }
        func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws { try interval.setAutoDeliver(paneID: paneID, enabled) }
        func loadAutoDeliverDefault() throws -> Bool { try interval.loadAutoDeliverDefault() }
        func setAutoDeliverDefault(_ enabled: Bool) throws { try interval.setAutoDeliverDefault(enabled) }
        func loadPromptSchedules() throws -> [PromptScheduleRecord] { try interval.loadPromptSchedules() }
        func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation {
            try interval.applyPromptSchedule(command, at: now)
        }
        func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord] { Array(rows.values) }
        func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation {
            commands.append(command)
            if let writeError { throw writeError }
            let result: WeeklyUsagePromptRecord?
            switch command {
            case .save(let paneID, let expected, let definition):
                let old = rows[paneID]
                let version = old.map { PromptScheduleVersion(scheduleID: $0.id, revision: $0.revision) }
                guard version == expected else { throw WeeklyUsagePromptError.staleRevision }
                let saved = WeeklyUsagePromptRecord(id: old?.id ?? PromptScheduleID(), paneID: paneID,
                    revision: (old?.revision ?? 0) + 1, definition: definition, cycle: old?.cycle ?? 0,
                    firedCycle: old?.firedCycle, lastEvidence: old?.lastEvidence, resetFloor: old?.resetFloor,
                    boundMessageID: old?.boundMessageID, rateTokens: old?.rateTokens ?? 6,
                    rateRefillAt: old?.rateRefillAt ?? now)
                rows[paneID] = saved
                result = saved
            case .remove(let paneID, let expected):
                guard let old = rows[paneID], old.id == expected.scheduleID,
                      old.revision == expected.revision else { throw WeeklyUsagePromptError.staleRevision }
                rows[paneID] = nil
                result = nil
            case .expire(let paneID): result = rows[paneID]
            case .observe: throw WeeklyUsagePromptError.unavailable
            }
            return WeeklyUsagePromptMutation(record: result, changedMessages: [], insertedMessage: nil, removedTerminalIDs: [])
        }
    }

    @MainActor
    struct Rig {
        let workspace: PaneWorkspace
        let store: Store
        let firstWindow: WindowID
        let secondWindow: WindowID
        let first: PaneRecord
        let clicked: PaneRecord
        let selected: PaneRecord
        let shell: PaneRecord
        let chat: PaneRecord

        func capture(inWindow: WindowID? = nil) -> WeeklyUsagePromptEditTarget {
            let row = store.rows[clicked.id]
            return WeeklyUsagePromptEditTarget(id: UUID(), paneID: clicked.id, windowID: inWindow ?? secondWindow,
                displayName: clicked.displayName, source: WeeklyUsagePromptEditorFixture.source,
                originalVersion: row.map { PromptScheduleVersion(scheduleID: $0.id, revision: $0.revision) },
                originalDefinition: row?.definition)
        }

        func editor(_ target: WeeklyUsagePromptEditTarget? = nil) -> WeeklyUsagePromptEditorModel {
            let target = target ?? capture()
            let row = store.rows[target.paneID]
            return WeeklyUsagePromptEditorModel(target: target, draft: row.map {
                WeeklyUsagePromptDraft(body: $0.definition.body, remainingPercent: String($0.definition.remainingPercent),
                    removeAfterDelivery: $0.definition.removeAfterDelivery)
            } ?? WeeklyUsagePromptEditorFixture.draft(), status: row.map { .armed(record: $0, evidence: nil, blockedReason: nil) } ?? .none,
                onSave: { workspace.applyWeeklyUsagePrompt(target, draft: $0) },
                onRemove: { workspace.removeWeeklyUsagePrompt(target) })
        }

        func finish() {
            workspace.prepareForApplicationQuit()
            workspace.panes.forEach { $0.close() }
            workspace.attention.stop()
        }
    }

    static func make(existing: Bool = true) throws -> Rig {
        let owners = FakeWorkstreamStore()
        let one = try owners.createWorkstream(name: "First window")
        let two = try owners.createWorkstream(name: "Second window")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let first = PaneRecord(workstreamId: one.id, projectId: nil, folderPath: folder, displayName: "Same label", cli: .claude, ordinal: 0)
        let clicked = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "Same label", cli: .claude, ordinal: 0)
        let selected = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "Selected", cli: .codex, ordinal: 1)
        let shell = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "Shell", cli: .shell, ordinal: 2)
        let chat = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "API", kind: .apiChat, ordinal: 3)
        for pane in [first, clicked, selected, shell, chat] { _ = try owners.insertPane(pane) }
        let store = Store()
        if existing { store.rows[clicked.id] = record(paneID: clicked.id) }
        let monitor = UsageMonitor(codexReader: nil, installedKinds: { [.claude, .codex] }, pollingPermitted: false)
        let workspace = try PaneWorkspace(registryStore: StubProjectRegistryStore(), workstreamStore: owners,
            portFactory: { FakeChildProcessPort() }, locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(), spawnPermittedOverride: false,
            windowStore: FakeWindowStore(), secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(),
            apiChatStore: FakeAPIChatStore(pane: APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "synthetic")),
            peerMessageStore: store, usageMonitor: monitor,
            mcpSecureValueStore: InMemorySecureValueStore(), codexConfigReader: { _ in nil }, mcpHomeDirectory: TestScratch.root.path)
        workspace.loadPersistedState()
        let firstWindow = workspace.windows.claimWindow()
        let secondWindow = workspace.windows.claimWindow()
        workspace.windows.host(workstream: one.id, in: firstWindow)
        workspace.windows.host(workstream: two.id, in: secondWindow)
        workspace.selectPane(id: selected.id)
        workspace.selectPane(id: first.id)
        workspace.windows.noteWindowBecameKey(firstWindow)
        try #require(firstWindow != secondWindow && clicked.id != first.id && clicked.id != selected.id)
        try #require(workspace.commandTargetPane?.id == first.id)
        try #require(workspace.windows.selectedPane(inWorkstream: two.id) == selected.id)
        guard case .terminal(let session)? = workspace.runtime(id: clicked.id) else {
            Issue.record("fixture premise: clicked row restores a terminal runtime")
            throw WeeklyUsagePromptError.paneGone
        }
        try #require(session.cli == .claude && session.claudeConfigDir == nil)
        return Rig(workspace: workspace, store: store, firstWindow: firstWindow, secondWindow: secondWindow,
            first: first, clicked: clicked, selected: selected, shell: shell, chat: chat)
    }
}
