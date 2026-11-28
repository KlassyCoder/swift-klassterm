import Foundation
import Testing
@testable import Flightdeck

/// B4 records the actual store commands issued by workspace and MessageCenter.
/// B1 independently covers GRDB CAS and rollback; this boundary supplies
/// committed rows, stale-version refusals and I/O failures without SQL seeding.
@MainActor
enum PromptScheduleEditorFixture {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    static func draft(body: String = "Review current progress") -> PromptScheduleDraft {
        PromptScheduleDraft(body: body, startAt: now, endAt: now.addingTimeInterval(3600),
                            intervalValue: "5", intervalUnit: .minutes)
    }

    static func record(paneID: PaneID, ended: Bool = false) -> PromptScheduleRecord {
        PromptScheduleRecord(id: PromptScheduleID(), paneID: paneID, revision: 7,
            definition: PromptScheduleDefinition(body: "Original persisted prompt",
                startAt: ended ? .distantPast : now,
                endAt: ended ? Date(timeIntervalSince1970: 1) : now.addingTimeInterval(3600), intervalSeconds: 300),
            lastAdmittedOrdinal: nil, rateTokens: 6, rateRefillAt: now)
    }

    static func draft(_ record: PromptScheduleRecord) -> PromptScheduleDraft {
        PromptScheduleDraft(body: record.definition.body, startAt: record.definition.startAt,
            endAt: record.definition.endAt, intervalValue: "300", intervalUnit: .seconds)
    }

    @MainActor
    final class Store: PeerMessageStore {
        func loadWeeklyUsagePromptTriggers() throws -> [WeeklyUsagePromptRecord] { [] }
        func applyWeeklyUsagePrompt(_ command: WeeklyUsagePromptCommand, at now: Date) throws -> WeeklyUsagePromptMutation {
            throw WeeklyUsagePromptStubNotImplemented()
        }
        let messages = InMemoryPeerMessageStore()
        var rows: [PaneID: PromptScheduleRecord] = [:]
        var readError: PromptScheduleError?
        var writeError: PromptScheduleError?
        private(set) var commands: [PromptScheduleCommand] = []
        var editCommands: [PromptScheduleCommand] {
            commands.filter {
                switch $0 { case .save, .cancel: return true; default: return false }
            }
        }

        func loadAll() throws -> [PeerMessageRecord] { try messages.loadAll() }
        func insert(_ record: PeerMessageRecord) throws -> PeerMessageRecord { try messages.insert(record) }
        func update(_ records: [PeerMessageRecord]) throws { try messages.update(records) }
        func deleteTerminal(olderThan cutoff: Date, keepingNewest: Int) throws -> Int {
            try messages.deleteTerminal(olderThan: cutoff, keepingNewest: keepingNewest)
        }
        func loadAutoDeliverOverrides() throws -> [PaneID: Bool] { try messages.loadAutoDeliverOverrides() }
        func setAutoDeliver(paneID: PaneID, _ enabled: Bool?) throws { try messages.setAutoDeliver(paneID: paneID, enabled) }
        func loadAutoDeliverDefault() throws -> Bool { try messages.loadAutoDeliverDefault() }
        func setAutoDeliverDefault(_ enabled: Bool) throws { try messages.setAutoDeliverDefault(enabled) }
        func loadPromptSchedules() throws -> [PromptScheduleRecord] {
            if let readError { throw readError }
            return Array(rows.values)
        }
        func applyPromptSchedule(_ command: PromptScheduleCommand, at now: Date) throws -> PromptScheduleMutation {
            commands.append(command)
            if let writeError { throw writeError }
            let result: PromptScheduleRecord?
            switch command {
            case .save(let paneID, let expected, let definition):
                let old = rows[paneID]
                let current = old.map { PromptScheduleVersion(scheduleID: $0.id, revision: $0.revision) }
                guard current == expected else { throw PromptScheduleError.staleRevision }
                let row = PromptScheduleRecord(id: old?.id ?? PromptScheduleID(), paneID: paneID,
                    revision: (old?.revision ?? 0) + 1, definition: definition,
                    lastAdmittedOrdinal: nil, rateTokens: old?.rateTokens ?? 6, rateRefillAt: now)
                rows[paneID] = row
                result = row
            case .cancel(let paneID, let expected):
                guard let old = rows[paneID], old.id == expected.scheduleID,
                      old.revision == expected.revision else { throw PromptScheduleError.staleRevision }
                rows[paneID] = nil
                result = nil
            case .expire(let paneID): result = rows[paneID]
            case .admit: throw PromptScheduleError.unavailable
            }
            return PromptScheduleMutation(schedule: result, changedMessages: [], insertedMessage: nil, removedTerminalIDs: [])
        }
    }

    @MainActor
    struct Rig {
        let workspace: PaneWorkspace
        let owners: FakeWorkstreamStore
        let store: Store
        let firstWindow: WindowID
        let secondWindow: WindowID
        let first: PaneRecord
        let clicked: PaneRecord
        let secondSelected: PaneRecord
        let shell: PaneRecord
        let chat: PaneRecord

        /// Apply tests build an input from fixture facts, independently of
        /// begin's inert declaration, so they reach their own production seam.
        func capture(_ pane: PaneRecord? = nil, inWindow windowID: WindowID? = nil) -> PromptScheduleEditTarget {
            let pane = pane ?? clicked
            let row = store.rows[pane.id]
            return PromptScheduleEditTarget(id: UUID(), paneID: pane.id,
                windowID: windowID ?? (pane.id == first.id ? firstWindow : secondWindow),
                displayName: pane.displayName,
                originalVersion: row.map { PromptScheduleVersion(scheduleID: $0.id, revision: $0.revision) },
                originalDefinition: row?.definition)
        }

        func editor(_ target: PromptScheduleEditTarget? = nil) -> PromptScheduleEditorModel {
            let target = target ?? capture()
            let row = store.rows[target.paneID]
            return PromptScheduleEditorModel(target: target,
                draft: row.map { PromptScheduleEditorFixture.draft($0) } ?? PromptScheduleEditorFixture.draft(),
                status: row.map { .active(record: $0, nextDueAt: $0.definition.startAt, waitingState: nil, blockedReason: nil) } ?? .none,
                onSave: { workspace.applyPromptSchedule(target, draft: $0) },
                onCancelSchedule: { workspace.cancelPromptSchedule(target) })
        }

        func finish() {
            workspace.prepareForApplicationQuit()
            workspace.panes.forEach { $0.close() }
            workspace.attention.stop()
        }
    }

    static func make(existing: Bool = true, ended: Bool = false, unreadable: Bool = false) throws -> Rig {
        let owners = FakeWorkstreamStore()
        let one = try owners.createWorkstream(name: "First window")
        let two = try owners.createWorkstream(name: "Second window")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let first = PaneRecord(workstreamId: one.id, projectId: nil, folderPath: folder, displayName: "Same label", cli: .claude, ordinal: 0)
        let clicked = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "Same label", cli: .codex, ordinal: 0)
        let selected = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "Selected row", cli: .claude, ordinal: 1)
        let shell = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "Shell", cli: .shell, ordinal: 2)
        let chat = PaneRecord(workstreamId: two.id, projectId: nil, folderPath: folder, displayName: "API", kind: .apiChat, ordinal: 3)
        for pane in [first, clicked, selected, shell, chat] { _ = try owners.insertPane(pane) }
        let store = Store()
        if existing { store.rows[clicked.id] = record(paneID: clicked.id, ended: ended) }
        if unreadable { store.readError = .unavailable }
        let workspace = try PaneWorkspace(registryStore: StubProjectRegistryStore(), workstreamStore: owners,
            portFactory: { FakeChildProcessPort() }, locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(), spawnPermittedOverride: false,
            windowStore: FakeWindowStore(), secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(),
            apiChatStore: FakeAPIChatStore(pane: APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "synthetic")),
            peerMessageStore: store,
            mcpSecureValueStore: InMemorySecureValueStore(), codexConfigReader: { _ in nil }, mcpHomeDirectory: TestScratch.root.path)
        workspace.loadPersistedState()
        let firstWindow = workspace.windows.claimWindow()
        let secondWindow = workspace.windows.claimWindow()
        workspace.windows.host(workstream: one.id, in: firstWindow)
        workspace.windows.host(workstream: two.id, in: secondWindow)
        workspace.selectPane(id: selected.id)
        workspace.selectPane(id: first.id)
        workspace.windows.noteWindowBecameKey(firstWindow)
        try #require(workspace.runtime(id: clicked.id) != nil && workspace.runtime(id: first.id) != nil)
        try #require(workspace.windows.selectedPane(inWorkstream: two.id) == selected.id)
        try #require(workspace.commandTargetPane?.id == first.id && workspace.windows.keyWindowID == firstWindow)
        try #require(clicked.id != first.id && clicked.id != selected.id && firstWindow != secondWindow)
        return Rig(workspace: workspace, owners: owners, store: store, firstWindow: firstWindow,
                   secondWindow: secondWindow, first: first, clicked: clicked, secondSelected: selected, shell: shell, chat: chat)
    }
}
