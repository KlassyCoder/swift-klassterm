import Foundation
import Observation
import SwiftUI

/// Settings > MCP Servers (plan section 5.11): the row summary, the editor
/// model, the list model, and the view. Takes registries as parameters and
/// never holds a `PaneWorkspace` reference (`WindowScopedSelectionSourceScanTests`'
/// roster, and `MCPServerSettingsSourceScanTests.mcpSettingsNeverReachesAPaneWorkspace`).
///
/// Copies `AIProviderSettingsView`'s structure (plan section 5.11): the same
/// header/status/message/empty-or-list shape, the same row shape (bold name,
/// capsule tags, a `.switch` Toggle, an ellipsis `Menu`), the same
/// `.confirmationDialog`/`.sheet(item:)` placement outside the row `Menu`,
/// and the same `.help` discipline (attached only on a disabled branch,
/// never `.help("")` and never a ternary).

// MARK: - Row summary

nonisolated struct MCPServerRowSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let tags: [String]
    let detail: String
    let isEnabled: Bool
    let canToggleEnabled: Bool
    let canEdit: Bool
    let canDelete: Bool
    var definitionIDLabel: String? = nil

    var accessibilityName: String {
        [name, definitionIDLabel].compactMap { $0 }.joined(separator: ", ")
    }

    /// `notAppliedReason` is the single source of truth for whether this row
    /// may be mutated at all (edited or toggled) - `MCPServerRegistry
    /// .notAppliedReason(for:)`'s own answer, never re-derived here from
    /// `record.transport` a second time. Delete is refused only by
    /// `isReadOnly` (an unsupported or invalid-name row can still be
    /// deleted, R20).
    static func make(
        record: MCPServerRecord,
        projectName: (UUID) -> String?,
        workstreamName: (WorkstreamID) -> String?,
        isReadOnly: Bool,
        notAppliedReason: String?,
        definitionIDLabel: String? = nil
    ) -> MCPServerRowSummary {
        let transportTag: String
        switch record.transport {
        case .stdio: transportTag = "stdio"
        case .http: transportTag = "HTTP"
        case .unsupported: transportTag = "Unsupported"
        }
        let scopeTag: String
        switch record.scope {
        case .global:
            scopeTag = "Global"
        case .projects(let ids):
            let knownNames = ids.compactMap(projectName).sorted()
            let names = knownNames + Array(repeating: "?", count: ids.count - knownNames.count)
            if ids.isEmpty {
                scopeTag = "No projects assigned"
            } else {
                scopeTag = "\(ids.count == 1 ? "Project" : "Projects"): \(names.joined(separator: ", "))"
            }
        case .workstream(let id):
            scopeTag = "Workstream: \(workstreamName(id) ?? "?")"
        }

        var detail: String
        switch record.transport {
        case .http:
            detail = record.url ?? ""
        default:
            detail = ([record.command ?? ""] + record.arguments).joined(separator: " ")
        }
        let secureCount = record.environment.filter(\.isSecure).count + record.headers.filter(\.isSecure).count
        if secureCount > 0 {
            detail += " \u{00B7} \(secureCount) secure"
        }

        let canMutate = !isReadOnly && notAppliedReason == nil
        return MCPServerRowSummary(
            id: record.id,
            name: record.name,
            tags: [transportTag, scopeTag],
            detail: detail,
            isEnabled: record.isEnabled,
            canToggleEnabled: canMutate,
            canEdit: canMutate,
            canDelete: !isReadOnly,
            definitionIDLabel: definitionIDLabel
        )
    }
}

nonisolated struct MCPServerScopeChoice: Identifiable, Hashable, Sendable {
    let scope: MCPServerScope
    let label: String
    var id: MCPServerScope { scope }
}

nonisolated enum MCPServerScopeKind: Hashable, Sendable { case global, projects, workstream }
nonisolated struct MCPServerProjectChoice: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let folderPath: String
    let isMissing: Bool
}

nonisolated enum MCPServerEditorSaveResult: Equatable, Sendable {
    case saved(MCPServerRecord)
    case stayOpen(message: String)
    case ignored
}

// MARK: - Editor model

@MainActor
@Observable
final class MCPServerEditorModel: Identifiable {
    var draft: MCPServerDraft {
        didSet { invalidateConnectionTest() }
    }
    let presentationID: UUID
    private(set) var existingServerID: UUID?
    private(set) var isClosed: Bool = false
    private(set) var saveMessage: String?
    private(set) var connectionTestStatus: MCPConnectionTestStatus = .idle
    var isConnectionTestInFlight: Bool { connectionTestTask != nil }

    nonisolated var id: UUID { presentationID }

    @ObservationIgnored private let registry: MCPServerRegistry
    @ObservationIgnored private let connectionTester: any MCPServerConnectionTesting
    @ObservationIgnored private var connectionTestID: UUID?
    private var connectionTestTask: Task<Void, Never>?
    /// R59: read fresh at `save()` time, never captured once at presentation
    /// - the registry itself holds no project/workstream reference to check
    /// this, so the settings model (which does) supplies it live.
    @ObservationIgnored private let liveProjectIDs: () -> Set<UUID>
    @ObservationIgnored private let liveWorkstreamIDs: () -> Set<WorkstreamID>
    @ObservationIgnored private var baseline: MCPServerRecord?
    /// Stored ids (matched the same way `baseline` is, by `existingEntryID
    /// ?? id`) whose secret failed to write on the LAST save that touched
    /// them - a `.savedWithoutSecrets` names them, and the row is left
    /// secure in storage with no Keychain item. Replaced wholesale on every
    /// `.savedWithoutSecrets` (an id absent from the new `names` list has
    /// since been written successfully and is dropped), so this can never
    /// go stale across a retry.
    @ObservationIgnored private var failedSecretEntryIDs: Set<UUID> = []

    init(
        existingServerID: UUID?,
        draft: MCPServerDraft,
        registry: MCPServerRegistry,
        liveProjectIDs: @escaping () -> Set<UUID> = { [] },
        liveWorkstreamIDs: @escaping () -> Set<WorkstreamID> = { [] },
        presentationID: UUID = UUID(),
        baseline: MCPServerRecord? = nil,
        connectionTester: any MCPServerConnectionTesting = MCPServerConnectionTester()
    ) {
        self.existingServerID = existingServerID
        self.draft = draft
        self.registry = registry
        self.liveProjectIDs = liveProjectIDs
        self.liveWorkstreamIDs = liveWorkstreamIDs
        self.presentationID = presentationID
        self.baseline = baseline
        self.connectionTester = connectionTester
    }

    @discardableResult
    func testConnection() -> Task<Void, Never>? {
        guard !isClosed, !isConnectionTestInFlight else { return nil }
        if firstBlankFailedSecretName() != nil {
            connectionTestStatus = .failed(.missingCredential)
            return nil
        }

        switch registry.connectionTestConfiguration(for: draft, editingID: existingServerID, baseline: baseline) {
        case .failure(let failure):
            connectionTestStatus = .failed(failure)
            return nil
        case .success(let configuration):
            let attemptID = UUID()
            let editingID = existingServerID
            let expectedRecord = baseline
            connectionTestID = attemptID
            connectionTestStatus = .testing
            let task = Task { [weak self, connectionTester] in
                let cancelledBeforeStart = Task.isCancelled
                let transport = Task<Result<Void, MCPConnectionTestFailure>, Never>.detached(priority: .userInitiated) {
                    guard !cancelledBeforeStart, !Task.isCancelled else { return .failure(.cancelled) }
                    return await connectionTester.test(configuration)
                }
                let result = await withTaskCancellationHandler {
                    await transport.value
                } onCancel: {
                    transport.cancel()
                }

                guard let self else { return }
                // Keep the slot occupied until the transport has finished
                // cleanup, even if this draft has invalidated publication.
                self.connectionTestTask = nil
                guard !self.isClosed, self.connectionTestID == attemptID else { return }
                self.connectionTestID = nil
                if let editingID, self.registry.servers.first(where: { $0.id == editingID }) != expectedRecord {
                    self.connectionTestStatus = .failed(.settingsChanged)
                    return
                }
                if Task.isCancelled {
                    self.connectionTestStatus = .failed(.cancelled)
                    return
                }
                switch result {
                case .success: self.connectionTestStatus = .connected
                case .failure(let failure): self.connectionTestStatus = .failed(failure)
                }
            }
            connectionTestTask = task
            return task
        }
    }

    private func invalidateConnectionTest() {
        connectionTestID = nil
        connectionTestTask?.cancel()
        connectionTestStatus = .idle
    }

    /// Amendment 1 finding 2: whether the entry draft `id` (of `kind`)
    /// names an entry that is secure IN STORAGE (matched through the
    /// baseline by `existingEntryID ?? id`, the same identity rule finding 1
    /// gives `diffEntries`), so a blank value keeps the stored secret. A
    /// plain entry switched to Secure in the draft, or a brand-new secure
    /// entry, answers `false` regardless of what the draft's own `isSecure`
    /// says - only storage decides.
    ///
    /// Review fix N2: also `false` for an entry whose secret FAILED to write
    /// on the last save (`failedSecretEntryIDs`) - the row is secure in
    /// storage with no Keychain item, so "keep the currently stored value"
    /// is a lie for it specifically; `save()` refuses a blank value for one
    /// of these outright rather than silently committing a secure row that
    /// can never be read back.
    func keepsStoredSecureValue(kind: MCPEntryKind, id: UUID) -> Bool {
        guard kind == draft.transport.usedEntryKind else { return false }
        let drafts = kind == .environment ? draft.environment : draft.headers
        guard let entryDraft = drafts.first(where: { $0.id == id }) else { return false }
        let matchID = entryDraft.existingEntryID ?? entryDraft.id
        guard !failedSecretEntryIDs.contains(matchID) else { return false }
        let stored = kind == .environment ? baseline?.environment : baseline?.headers
        return stored?.first(where: { $0.id == matchID })?.isSecure ?? false
    }

    var title: String { existingServerID == nil ? "Add MCP Server" : "Edit MCP Server" }
    var saveButtonTitle: String { existingServerID == nil ? "Add" : "Save" }

    var scopeKind: MCPServerScopeKind {
        switch draft.scope {
        case .global: return .global
        case .projects: return .projects
        case .workstream: return .workstream
        }
    }
    var selectedProjectIDs: Set<UUID> {
        if case .projects(let ids) = draft.scope { return ids }
        return []
    }
    /// Plan Amendment 1 step 8b: a Projects-scope draft with nothing
    /// checked (a saved, unassigned server).
    var isAssignedToNoProject: Bool { scopeKind == .projects && selectedProjectIDs.isEmpty }
    func selectScopeKind(_ kind: MCPServerScopeKind, defaultWorkstreamID: WorkstreamID?) {
        guard !isClosed, kind != scopeKind else { return }
        switch kind {
        case .global: draft.scope = .global
        case .projects: draft.scope = .projects([])
        case .workstream:
            guard let defaultWorkstreamID else { return }
            draft.scope = .workstream(defaultWorkstreamID)
        }
    }

    func setProjectSelected(_ id: UUID, _ selected: Bool) {
        guard !isClosed, case .projects(var ids) = draft.scope else { return }
        if selected { ids.insert(id) } else { ids.remove(id) }
        draft.scope = .projects(ids)
    }

    func selectWorkstream(_ id: WorkstreamID) {
        guard !isClosed, scopeKind == .workstream else { return }
        draft.scope = .workstream(id)
    }

    /// A1-P2 precedent: the only path that writes a typed value into a
    /// secure (or plain) entry's draft slot, guarded against a write
    /// arriving after this presentation has already closed.
    func setEntryValue(kind: MCPEntryKind, id: UUID, _ value: String) {
        guard !isClosed else { return }
        switch kind {
        case .environment:
            guard let index = draft.environment.firstIndex(where: { $0.id == id }) else { return }
            draft.environment[index].value = value
        case .header:
            guard let index = draft.headers.firstIndex(where: { $0.id == id }) else { return }
            draft.headers[index].value = value
        }
    }

    /// Ends this presentation. Idempotent: clears every typed secure value
    /// (SP1-shaped: nothing a late write could reach survives), so a
    /// dismissed Add sheet leaves no secret sitting in memory.
    func close() {
        isClosed = true
        invalidateConnectionTest()
        for index in draft.environment.indices where draft.environment[index].isSecure {
            draft.environment[index].value = ""
        }
        for index in draft.headers.indices where draft.headers[index].isSecure {
            draft.headers[index].value = ""
        }
        failedSecretEntryIDs = []
    }

    /// Review fix N2: the name of the first draft entry that is secure,
    /// blank, and would otherwise be read as "keep the stored value" while
    /// its last write actually failed (no Keychain item exists for it) -
    /// `nil` when no such entry is being saved blank.
    private func firstBlankFailedSecretName() -> String? {
        guard let kind = draft.transport.usedEntryKind else { return nil }
        let entries = kind == .environment ? draft.environment : draft.headers
        return entries.first {
            $0.isSecure && $0.value.isEmpty && failedSecretEntryIDs.contains($0.existingEntryID ?? $0.id)
        }?.name
    }

    func save() -> MCPServerEditorSaveResult {
        guard !isClosed else { return .ignored }
        guard !registry.isReadOnly else {
            return stayOpen("MCP server settings are read-only.")
        }

        // Review fix N2: checked before the registry's own validation, which
        // cannot see this - the stored row is marked secure regardless of
        // whether the Keychain write that was supposed to accompany it ever
        // succeeded, so `MCPServerValidation` would happily let a blank
        // value "keep" a secret that does not exist. Refuses with the same
        // literal `.missingValue` wording a genuinely new blank secret gets.
        if let failedName = firstBlankFailedSecretName() {
            return stayOpen(MCPServerValidationError.missingValue(failedName).mcpServerSettingsMessage)
        }

        switch draft.scope {
        case .global:
            break
        case .projects(let ids):
            guard ids.isSubset(of: liveProjectIDs()) else {
                return stayOpen("This server's project no longer exists. Choose another scope.")
            }
        case .workstream(let id):
            guard liveWorkstreamIDs().contains(id) else {
                return stayOpen("This server's workstream no longer exists. Choose another scope.")
            }
        }

        let outcome: MCPServerMutationOutcome
        if let existingServerID {
            guard let current = registry.servers.first(where: { $0.id == existingServerID }) else {
                return stayOpen("This server no longer exists. Cancel to close the editor.")
            }
            guard current == baseline else {
                return stayOpen("This server was changed while the editor was open. Cancel and reopen it to edit the current settings.")
            }
            outcome = registry.update(id: existingServerID, draft: draft)
        } else {
            outcome = registry.add(draft)
        }

        switch outcome {
        case .saved(let record):
            close()
            return .saved(record)
        case .savedWithoutSecrets(let record, let names):
            invalidateConnectionTest()
            // The row committed under a new id (add mode) or the same id
            // (edit mode); either way this editor now edits that row, so a
            // retry updates it instead of inserting a duplicate.
            existingServerID = record.id
            baseline = registry.servers.first(where: { $0.id == record.id })
            // Amendment 1 finding 1: rebase every draft entry that now
            // names a stored entry of the same kind (by `id` or
            // `existingEntryID`) onto that stored id, so a retry with the
            // SAME drafts is recognised as editing the entry it already
            // wrote, not adding (and tombstoning) a duplicate. Typed values
            // are kept, so the retry writes the failed ones again.
            draft.environment = Self.rebased(draft.environment, against: record.environment)
            draft.headers = Self.rebased(draft.headers, against: record.headers)
            // Review fix N2: replaced wholesale from THIS outcome's own
            // `names`, not merged - an id absent here just wrote
            // successfully (its name is not in `names`) and must stop being
            // remembered as failed.
            failedSecretEntryIDs = Set((record.environment + record.headers).filter { names.contains($0.name) }.map(\.id))
            return stayOpen("The server was saved, but \(names.joined(separator: ", ")) could not be written to the Keychain. Save again to retry, or Cancel to keep the server without it. Running panes keep their current settings until restarted.")
        case .refused(let error):
            return stayOpen(error.mcpServerSettingsMessage)
        case .saveFailed(let reason):
            if existingServerID != nil {
                let current = registry.servers.first(where: { $0.id == existingServerID })
                if current != baseline { invalidateConnectionTest() }
                baseline = current
            }
            return stayOpen("Could not save: \(reason).")
        }
    }

    private func stayOpen(_ message: String) -> MCPServerEditorSaveResult {
        saveMessage = message
        return .stayOpen(message: message)
    }

    /// Amendment 1 finding 1: for each draft whose `existingEntryID ?? id`
    /// names an entry in `stored`, sets `existingEntryID` to that id -
    /// otherwise the draft is left exactly as it was (a genuinely new,
    /// still-unsaved entry stays new).
    private static func rebased(_ drafts: [MCPServerEntryDraft], against stored: [MCPServerEntry]) -> [MCPServerEntryDraft] {
        drafts.map { entry in
            var entry = entry
            let matchID = entry.existingEntryID ?? entry.id
            if stored.contains(where: { $0.id == matchID }) {
                entry.existingEntryID = matchID
            }
            return entry
        }
    }
}

extension MCPServerValidationError {
    var mcpServerSettingsMessage: String {
        switch self {
        case .invalidName:
            return "Enter a name using letters, digits, hyphens and underscores, up to 32 bytes."
        case .reservedName:
            return "\"klassterm\" is reserved and cannot be used as a server name."
        case .duplicateNameInScope:
            return "A server with this name already exists in this scope."
        case .scopeNoLongerExists:
            return "This scope no longer exists. Choose another scope."
        case .serverLimitReached:
            return "KlassTerm supports at most 64 MCP servers."
        case .missingCommand:
            return "Enter a command."
        case .commandTooLong:
            return "The command must be at most 1024 bytes."
        case .tooManyArguments:
            return "At most 64 arguments are allowed."
        case .argumentTooLarge:
            return "An argument must be at most 32768 bytes."
        case .containsNUL:
            return "Values cannot contain a NUL byte."
        case .invalidURL:
            return "Enter a valid http or https URL."
        case .urlTooLong:
            return "The URL must be at most 2048 bytes."
        case .invalidEntryName(let kind, let name):
            return "\(name) is not a valid \(kind == .environment ? "environment variable" : "header") name."
        case .duplicateEntryName(let kind, let name):
            return "\(name) is already used by another \(kind == .environment ? "environment variable" : "header")."
        case .headerValueNotAllowed(let name):
            return "The value of \(name) contains a character headers cannot carry."
        case .valueTooLarge(let name):
            return "The value of \(name) must be at most 32768 bytes."
        case .tooManyEntries(let kind):
            return "At most 32 \(kind == .environment ? "environment variables" : "headers") are allowed."
        case .missingValue(let name):
            return "Enter a value for \(name)."
        case .tooManySecureEntries:
            return "At most 64 secure entries are allowed in total."
        case .totalTooLarge(let limit, let measured):
            return "This pane's MCP servers would need \(measured) bytes on the command line and in the environment, over the \(limit)-byte limit."
        case .unsupportedTransport:
            return "This transport is not supported by this version of KlassTerm."
        case .notProjectScoped:
            return "Only project-scoped servers can be turned on or off for one project."
        }
    }
}

// MARK: - List model

@MainActor
@Observable
final class MCPServerSettingsModel {
    let registry: MCPServerRegistry
    private(set) var editor: MCPServerEditorModel?
    private(set) var pendingDeletionID: UUID?
    private(set) var message: String?

    @ObservationIgnored private let projects: ProjectRegistry
    @ObservationIgnored private let workstreams: WorkstreamRegistry
    @ObservationIgnored private let affectedRunningPaneIDs: (MCPServerScope, UUID?) -> Set<PaneID>?
    @ObservationIgnored private let connectionTester: any MCPServerConnectionTesting

    init(
        registry: MCPServerRegistry,
        projects: ProjectRegistry,
        workstreams: WorkstreamRegistry,
        connectionTester: any MCPServerConnectionTesting = MCPServerConnectionTester(),
        affectedRunningPaneIDs: @escaping (MCPServerScope, UUID?) -> Set<PaneID>?
    ) {
        self.registry = registry
        self.projects = projects
        self.workstreams = workstreams
        self.affectedRunningPaneIDs = affectedRunningPaneIDs
        self.connectionTester = connectionTester
    }

    /// Plan section 4 sort: global first, then projects by display name,
    /// then workstreams in registry order; by name within a scope.
    var rows: [MCPServerRowSummary] {
        let projectOrder = Dictionary(uniqueKeysWithValues: sortedProjects.enumerated().map { ($1.id, $0) })
        let workstreamOrder = Dictionary(uniqueKeysWithValues: workstreams.workstreams.enumerated().map { ($1.id, $0) })
        let projectNames = Dictionary(uniqueKeysWithValues: projects.projects.map { ($0.id, $0.displayName) })
        let workstreamNames = Dictionary(uniqueKeysWithValues: workstreams.workstreams.map { ($0.id, $0.name) })
        let definitionLabels = registry.duplicateDefinitionLabels
        func rank(_ scope: MCPServerScope) -> (Int, Int) {
            switch scope {
            case .global: return (0, 0)
            case .projects(let ids): return (1, ids.compactMap { projectOrder[$0] }.min() ?? Int.max)
            case .workstream(let id): return (2, workstreamOrder[id] ?? Int.max)
            }
        }
        let sorted = registry.servers.sorted { a, b in
            let ra = rank(a.scope), rb = rank(b.scope)
            if ra.0 != rb.0 { return ra.0 < rb.0 }
            if ra.1 != rb.1 { return ra.1 < rb.1 }
            if a.name != b.name { return a.name < b.name }
            return a.id.uuidString < b.id.uuidString
        }
        return sorted.map { record in
            MCPServerRowSummary.make(
                record: record,
                projectName: { projectNames[$0] },
                workstreamName: { workstreamNames[$0] },
                isReadOnly: registry.isReadOnly,
                notAppliedReason: registry.notAppliedReason(for: record.id),
                definitionIDLabel: definitionLabels[record.id]
            )
        }
    }

    var statusMessages: [String] {
        var lines: [String] = []
        if let loadFailure = registry.loadFailure { lines.append(loadFailure) }
        if registry.isReadOnly { lines.append("MCP server settings are read-only.") }
        return lines
    }

    /// Compatibility enumeration for callers inspecting singleton scopes.
    /// The editor renders separate scope modes and live project checkboxes.
    var scopeChoices: [MCPServerScopeChoice] {
        var choices = [MCPServerScopeChoice(scope: .global, label: "Global")]
        for project in sortedProjects {
            choices.append(MCPServerScopeChoice(scope: .project(project.id), label: "Project: \(project.displayName)"))
        }
        for workstream in workstreams.workstreams {
            choices.append(MCPServerScopeChoice(scope: .workstream(workstream.id), label: "Workstream: \(workstream.name)"))
        }
        return choices
    }

    private var sortedProjects: [ProjectRecord] {
        projects.projects.sorted {
            if $0.displayName != $1.displayName { return $0.displayName < $1.displayName }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    func projectChoices(including selectedIDs: Set<UUID>) -> [MCPServerProjectChoice] {
        let live = sortedProjects.map {
            MCPServerProjectChoice(id: $0.id, name: $0.displayName, folderPath: $0.folderPath, isMissing: false)
        }
        let liveIDs = Set(live.map(\.id))
        let missing = selectedIDs.subtracting(liveIDs).sorted { $0.uuidString < $1.uuidString }.map {
            MCPServerProjectChoice(id: $0, name: "Deleted project", folderPath: "", isMissing: true)
        }
        return live + missing
    }

    var workstreamScopeChoices: [MCPServerScopeChoice] {
        workstreams.workstreams.map { MCPServerScopeChoice(scope: .workstream($0.id), label: "Workstream: \($0.name)") }
    }

    func workstreamPickerChoices(including currentID: WorkstreamID?) -> [WorkstreamPickerChoice] {
        var choices = WorkstreamPicker.choices(for: workstreams.workstreams)
        if let currentID, !choices.contains(where: { $0.id == currentID }) {
            choices.append(WorkstreamPickerChoice(id: currentID, label: "Deleted workstream"))
        }
        return choices
    }

    var canAddServer: Bool {
        !registry.isReadOnly && registry.servers.count < MCPServerLimits.maxServers
    }

    var addServerDisabledReason: String? {
        if registry.isReadOnly { return "MCP server settings are read-only." }
        if registry.servers.count >= MCPServerLimits.maxServers { return "KlassTerm supports at most 64 MCP servers." }
        return nil
    }

    var pendingDeletionName: String? {
        guard let pendingDeletionID else { return nil }
        return registry.servers.first(where: { $0.id == pendingDeletionID })?.name
    }

    func presentAdd() {
        editor?.close()
        editor = MCPServerEditorModel(
            existingServerID: nil,
            draft: Self.newDraft(),
            registry: registry,
            liveProjectIDs: { [weak self] in Set(self?.projects.projects.map(\.id) ?? []) },
            liveWorkstreamIDs: { [weak self] in Set(self?.workstreams.workstreams.map(\.id) ?? []) },
            connectionTester: connectionTester
        )
    }

    func presentEdit(id: UUID) {
        editor?.close()
        editor = nil
        guard let record = registry.servers.first(where: { $0.id == id }) else {
            message = "This server no longer exists."
            return
        }
        if let reason = registry.notAppliedReason(for: id) {
            message = reason
            return
        }
        editor = MCPServerEditorModel(
            existingServerID: id,
            draft: Self.draft(for: record),
            registry: registry,
            liveProjectIDs: { [weak self] in Set(self?.projects.projects.map(\.id) ?? []) },
            liveWorkstreamIDs: { [weak self] in Set(self?.workstreams.workstreams.map(\.id) ?? []) },
            baseline: record,
            connectionTester: connectionTester
        )
    }

    func dismissEditor(ifCurrentIs presentationID: UUID) {
        guard let editor, editor.presentationID == presentationID else { return }
        editor.close()
        self.editor = nil
    }

    /// Unions the OLD and NEW scope's running panes (R3): a server moved
    /// from one scope to another must tell both which panes to restart.
    func saveEditor(ifCurrentIs presentationID: UUID) {
        guard let editor, editor.presentationID == presentationID else { return }
        let serverID = editor.existingServerID
        let oldScope = serverID.flatMap { id in registry.servers.first(where: { $0.id == id })?.scope }
        guard case .saved(let record) = editor.save() else { return }
        self.editor = nil
        var affected = affectedRunningPaneIDs(record.scope, serverID)
        if let oldScope, oldScope != record.scope {
            let previouslyAffected = affectedRunningPaneIDs(oldScope, serverID)
            if let current = affected, let previous = previouslyAffected {
                affected = current.union(previous)
            } else {
                affected = nil
            }
        }
        message = restartMessage(prefix: "Saved \(record.name).", affectedCount: affected?.count)
    }

    /// Routes the row switch through `registry.setEnabled(id:_:)` only -
    /// never a full `registry.update`, which would also rewrite every other
    /// field.
    func setEnabled(id: UUID, _ enabled: Bool) {
        let outcome = registry.setEnabled(id: id, enabled)
        switch outcome {
        case .saved(let record):
            let affected = affectedRunningPaneIDs(record.scope, id)
            let verb = enabled ? "Enabled" : "Disabled"
            message = restartMessage(prefix: "\(verb) \(record.name).", affectedCount: affected?.count)
        case .savedWithoutSecrets:
            break
        case .refused(let error):
            message = "Could not save: \(error.mcpServerSettingsMessage)"
        case .saveFailed(let reason):
            message = "Could not save: \(reason)."
        }
    }

    func requestDelete(id: UUID) {
        guard !registry.isReadOnly, registry.servers.contains(where: { $0.id == id }) else { return }
        pendingDeletionID = id
    }

    func confirmDelete() {
        guard let id = pendingDeletionID else { return }
        pendingDeletionID = nil
        if editor?.existingServerID == id {
            editor?.close()
            editor = nil
        }
        guard let scope = registry.servers.first(where: { $0.id == id })?.scope else { return }
        // Deleting the definition also removes any explicit links to it.
        let affected = affectedRunningPaneIDs(scope, id)
        switch registry.remove(id: id) {
        case .saved(let record):
            message = restartMessage(prefix: "Deleted \(record.name).", affectedCount: affected?.count)
        case .savedWithoutSecrets:
            break
        case .refused(let error):
            message = "Could not delete: \(error.mcpServerSettingsMessage)"
        case .saveFailed(let reason):
            message = "Could not delete: \(reason)."
        }
    }

    func cancelDelete() {
        pendingDeletionID = nil
    }

    private func restartMessage(prefix: String, affectedCount: Int?) -> String {
        guard let affectedCount else { return "\(prefix) Restart affected running panes to apply." }
        guard affectedCount > 0 else { return prefix }
        let word = affectedCount == 1 ? "pane" : "panes"
        return "\(prefix) Restart \(affectedCount) running \(word) to apply."
    }

    static func newDraft() -> MCPServerDraft {
        MCPServerDraft(name: "", scope: .global, transport: .stdio, isEnabled: true, command: "", arguments: [], url: "", environment: [], headers: [])
    }

    static func draft(for record: MCPServerRecord) -> MCPServerDraft {
        MCPServerDraft(
            name: record.name,
            scope: record.scope,
            transport: record.transport,
            isEnabled: record.isEnabled,
            command: record.command ?? "",
            arguments: record.arguments,
            url: record.url ?? "",
            environment: record.environment.map { MCPServerEntryDraft(id: UUID(), existingEntryID: $0.id, name: $0.name, isSecure: $0.isSecure, value: $0.value ?? "") },
            headers: record.headers.map { MCPServerEntryDraft(id: UUID(), existingEntryID: $0.id, name: $0.name, isSecure: $0.isSecure, value: $0.value ?? "") }
        )
    }
}

// MARK: - Views

struct MCPServerSettingsView: View {
    let registry: MCPServerRegistry
    let projects: ProjectRegistry
    let workstreams: WorkstreamRegistry
    let affectedRunningPaneIDs: (MCPServerScope, UUID?) -> Set<PaneID>?

    @State private var settings: MCPServerSettingsModel

    init(
        registry: MCPServerRegistry,
        projects: ProjectRegistry,
        workstreams: WorkstreamRegistry,
        affectedRunningPaneIDs: @escaping (MCPServerScope, UUID?) -> Set<PaneID>?
    ) {
        self.registry = registry
        self.projects = projects
        self.workstreams = workstreams
        self.affectedRunningPaneIDs = affectedRunningPaneIDs
        _settings = State(initialValue: MCPServerSettingsModel(registry: registry, projects: projects, workstreams: workstreams, affectedRunningPaneIDs: affectedRunningPaneIDs))
    }

    var body: some View {
        let rows = settings.rows
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("MCP Servers").font(.title2).bold()
                Spacer()
                addServerButton
            }

            ForEach(settings.statusMessages, id: \.self) { line in
                Text(line).font(.caption).foregroundStyle(.red)
            }
            if let message = settings.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Text("No MCP servers yet.").foregroundStyle(.secondary)
                    addServerButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(rows) { row in
                        MCPServerRowView(row: row, settings: settings)
                    }
                }
                .confirmationDialog(
                    "Delete \"\(settings.pendingDeletionName ?? "")\"?",
                    isPresented: Binding(
                        get: { settings.pendingDeletionID != nil },
                        set: { isPresented in if !isPresented { settings.cancelDelete() } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button("Delete", role: .destructive) { settings.confirmDelete() }
                    Button("Cancel", role: .cancel) { settings.cancelDelete() }
                } message: {
                    Text("Panes that use it keep it until they restart. Its secure values are removed from the Keychain.")
                }
            }
        }
        .padding()
        .sheet(item: Binding(
            get: { settings.editor },
            set: { _ in } // The sheet content dismisses its own presentation in onDisappear.
        )) { editor in
            MCPServerEditorSheet(settings: settings, model: editor)
        }
    }

    @ViewBuilder
    private var addServerButton: some View {
        let button = Button("Add Server") { settings.presentAdd() }
            .disabled(!settings.canAddServer)
        if let reason = settings.addServerDisabledReason {
            button.help(reason)
        } else {
            button
        }
    }
}

private struct MCPServerRowView: View {
    let row: MCPServerRowSummary
    let settings: MCPServerSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.name).font(.headline)
                Spacer()
                enabledToggle
                actionsMenu
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(row.tags, id: \.self) { tag in
                    Text(tag)
                        .font(.caption2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.15)))
                }
            }
            if let definitionIDLabel = row.definitionIDLabel {
                Text(verbatim: definitionIDLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(row.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private var enabledToggle: some View {
        let toggle = Toggle("Enabled", isOn: Binding(
            get: { row.isEnabled },
            set: { settings.setEnabled(id: row.id, $0) }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
        .disabled(!row.canToggleEnabled)
        .accessibilityLabel("Enabled, \(row.accessibilityName)")
        if let reason = disabledMutationReason(canAct: row.canToggleEnabled) {
            toggle.help(reason)
        } else {
            toggle
        }
    }

    @ViewBuilder
    private var actionsMenu: some View {
        Menu {
            editButton
            Divider()
            deleteButton
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 24)
        .accessibilityLabel("Server actions for \(row.accessibilityName)")
    }

    @ViewBuilder
    private var editButton: some View {
        let button = Button("Edit\u{2026}") { settings.presentEdit(id: row.id) }
            .disabled(!row.canEdit)
        if let reason = disabledMutationReason(canAct: row.canEdit) {
            button.help(reason)
        } else {
            button
        }
    }

    @ViewBuilder
    private var deleteButton: some View {
        let button = Button("Delete\u{2026}", role: .destructive) { settings.requestDelete(id: row.id) }
            .disabled(!row.canDelete)
        if !row.canDelete {
            button.help("MCP server settings are read-only.")
        } else {
            button
        }
    }

    private func disabledMutationReason(canAct: Bool) -> String? {
        guard !canAct else { return nil }
        if settings.registry.isReadOnly { return "MCP server settings are read-only." }
        return settings.registry.notAppliedReason(for: row.id) ?? "This server was created by a newer version of KlassTerm and cannot be edited here."
    }
}

/// The Add/Edit modal (plan section 5.11), presented per presentation with
/// `.sheet(item:)`. `settings` only receives the two calls that can end this
/// presentation (Cancel, Save); every other field reads and writes `model`
/// directly.
struct MCPServerEditorSheet: View {
    let settings: MCPServerSettingsModel
    let model: MCPServerEditorModel

    var body: some View {
        VStack(spacing: 0) {
            Text(model.title).font(.title2).bold().padding()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    labeledField("Name", caption: "Letters, digits, hyphens and underscores, up to 32. Tools appear as mcp__NAME__tool.") {
                        TextField("", text: Binding(get: { model.draft.name }, set: { model.draft.name = $0 }))
                            .accessibilityLabel("Name")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Scope").font(.headline)
                        Picker("", selection: Binding(
                            get: { model.scopeKind },
                            set: { model.selectScopeKind($0, defaultWorkstreamID: defaultWorkstreamID) }
                        )) {
                            Text("Global").tag(MCPServerScopeKind.global)
                            Text("Projects").tag(MCPServerScopeKind.projects)
                            Text(settings.workstreamScopeChoices.isEmpty && model.scopeKind != .workstream ? "Workstream (unavailable)" : "Workstream")
                                .tag(MCPServerScopeKind.workstream)
                                .disabled(settings.workstreamScopeChoices.isEmpty && model.scopeKind != .workstream)
                        }
                        .labelsHidden()
                        .accessibilityLabel("Scope")
                        if model.scopeKind == .projects {
                            projectCheckboxes
                        } else if model.scopeKind == .workstream {
                            workstreamPicker
                        }
                        Text("A server in a project or workstream replaces a same-named server from a broader scope, for panes there.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Transport").font(.headline)
                        Picker("", selection: Binding(get: { model.draft.transport }, set: { model.draft.transport = $0 })) {
                            Text("stdio").tag(MCPTransport.stdio)
                            Text("HTTP").tag(MCPTransport.http)
                        }
                        .labelsHidden()
                        .accessibilityLabel("Transport")
                        Text("stdio runs a command on this Mac. HTTP connects to a streamable HTTP server.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if model.draft.transport == .stdio {
                        stdioFields
                    } else if model.draft.transport == .http {
                        httpFields
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Enabled", isOn: Binding(get: { model.draft.isEnabled }, set: { model.draft.isEnabled = $0 }))
                        Text("Disabled servers are not given to new panes.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding()
            }

            Divider()
            VStack(spacing: 8) {
                if let saveMessage = model.saveMessage {
                    Text(saveMessage).font(.caption).foregroundStyle(.orange)
                }
                if model.connectionTestStatus == .testing {
                    ProgressView("Testing connection")
                        .controlSize(.small)
                } else if let message = model.connectionTestStatus.message {
                    Text(message).font(.caption)
                }
                HStack {
                    Button("Test Connection") { model.testConnection() }
                        .disabled(model.isConnectionTestInFlight)
                    Spacer()
                    Button("Cancel", role: .cancel) { settings.dismissEditor(ifCurrentIs: model.presentationID) }
                        .keyboardShortcut(.cancelAction)
                    saveButton
                }
            }
            .padding()
        }
        .frame(minWidth: 480, minHeight: 520)
        .onDisappear { settings.dismissEditor(ifCurrentIs: model.presentationID) }
    }

    private var defaultWorkstreamID: WorkstreamID? {
        guard let scope = settings.workstreamScopeChoices.first?.scope,
              case .workstream(let id) = scope else { return nil }
        return id
    }

    private var projectCheckboxes: some View {
        let choices = settings.projectChoices(including: model.selectedProjectIDs)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(choices) { project in
                Toggle(isOn: Binding(
                    get: { model.selectedProjectIDs.contains(project.id) },
                    set: { model.setProjectSelected(project.id, $0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.name)
                        Text(project.isMissing ? project.id.uuidString : project.folderPath)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel("\(project.name), \(project.isMissing ? project.id.uuidString : project.folderPath)")
            }
            if choices.isEmpty {
                Text("No projects available.").font(.caption).foregroundStyle(.secondary)
            }
            if model.isAssignedToNoProject {
                Text("No projects selected. Enabled servers can still be attached to individual sessions.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var workstreamPicker: some View {
        let currentID: WorkstreamID?
        if case .workstream(let id) = model.draft.scope {
            currentID = id
        } else {
            currentID = nil
        }
        return WorkstreamPicker(
            choices: settings.workstreamPickerChoices(including: currentID),
            selection: Binding(
                get: {
                    if case .workstream(let id) = model.draft.scope { return id }
                    return nil
                },
                set: { id in
                    guard let id else { return }
                    model.selectWorkstream(id)
                }
            ),
            emptyMessage: "No workstreams available."
        )
    }

    @ViewBuilder
    private var stdioFields: some View {
        labeledField("Command", caption: "An absolute path, or a command found on the pane's PATH.") {
            TextField("", text: Binding(get: { model.draft.command }, set: { model.draft.command = $0 }))
                .accessibilityLabel("Command")
        }
        argumentsSection
        entriesSection(kind: .environment, title: "Environment")
    }

    @ViewBuilder
    private var httpFields: some View {
        labeledField("URL", caption: "An http or https URL. Not secret: Codex panes receive it on their command line, where other processes on this Mac can read it. Put tokens in a Secure header, not in the URL.") {
            TextField("", text: Binding(get: { model.draft.url }, set: { model.draft.url = $0 }))
                .accessibilityLabel("URL")
        }
        entriesSection(kind: .header, title: "Headers")
    }

    @ViewBuilder
    private var argumentsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Arguments").font(.headline)
            ForEach(Array(model.draft.arguments.enumerated()), id: \.offset) { index, _ in
                HStack {
                    Text("Argument \(index + 1)")
                    TextField("", text: Binding(
                        get: { model.draft.arguments.indices.contains(index) ? model.draft.arguments[index] : "" },
                        set: { newValue in if model.draft.arguments.indices.contains(index) { model.draft.arguments[index] = newValue } }
                    ))
                    .accessibilityLabel("Argument \(index + 1)")
                    Button {
                        if model.draft.arguments.indices.contains(index) { model.draft.arguments.remove(at: index) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .accessibilityLabel("Remove argument \(index + 1)")
                }
            }
            Button("Add Argument") { model.draft.arguments.append("") }
            Text("Not secret. Codex panes receive these on their command line, where other processes on this Mac can read them. Claude Code expands ${NAME} in these values; Codex does not.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func entriesSection(kind: MCPEntryKind, title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            ForEach(Array(entries(for: kind).enumerated()), id: \.element.id) { index, entry in
                MCPServerEntryRowView(kind: kind, index: index, entry: entry, model: model)
            }
            Button(kind == .environment ? "Add Environment Variable" : "Add Header") {
                addEntry(kind: kind)
            }
            Text("Secure values stay in the Keychain and reach the pane through its environment, where the CLI and the programs it runs can read them. Other values are not secret.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func entries(for kind: MCPEntryKind) -> [MCPServerEntryDraft] {
        kind == .environment ? model.draft.environment : model.draft.headers
    }

    private func addEntry(kind: MCPEntryKind) {
        let entry = MCPServerEntryDraft(id: UUID(), existingEntryID: nil, name: "", isSecure: false, value: "")
        switch kind {
        case .environment: model.draft.environment.append(entry)
        case .header: model.draft.headers.append(entry)
        }
    }

    // `.help` only while disabled, matching `MCPServerSettingsView.addServerButton`.
    @ViewBuilder
    private var saveButton: some View {
        let button = Button(model.saveButtonTitle) { settings.saveEditor(ifCurrentIs: model.presentationID) }
            .keyboardShortcut(.defaultAction)
            .disabled(settings.registry.isReadOnly)
        if settings.registry.isReadOnly {
            button.help("MCP server settings are read-only.")
        } else {
            button
        }
    }

    @ViewBuilder
    private func labeledField<Field: View>(_ label: String, caption: String, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.headline)
            field()
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// One argument-shaped row for an environment or header entry: a Name row
/// and a Value row (Amendment 1 finding 10), each with a visible label -
/// `Text("Name")`/`Text("Value")` - beside its field, plus a visible Secure
/// toggle and a remove button on the Value row. A dedicated `View` struct,
/// not a closure built inline in a `ForEach`, so index lookups by id stay
/// correct as rows are added and removed.
///
/// Accessibility labels carry `index` (the row's 1-based position) so two
/// rows never share a label, even though their VISIBLE labels ("Name",
/// "Value") are identical on purpose.
private struct MCPServerEntryRowView: View {
    let kind: MCPEntryKind
    let index: Int
    let entry: MCPServerEntryDraft
    let model: MCPServerEditorModel

    private var kindWordCapitalized: String { kind == .environment ? "Environment variable" : "Header" }
    private var kindWordLower: String { kind == .environment ? "environment variable" : "header" }
    private var ordinal: Int { index + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Name")
                TextField("", text: Binding(
                    get: { currentEntry?.name ?? "" },
                    set: { newValue in setName(newValue) }
                ))
                .accessibilityLabel("\(kindWordCapitalized) \(ordinal) name")
            }
            HStack {
                Text("Value")
                if entry.isSecure {
                    SecureField("", text: Binding(
                        get: { currentEntry?.value ?? "" },
                        set: { model.setEntryValue(kind: kind, id: entry.id, $0) }
                    ))
                    .accessibilityLabel("\(kindWordCapitalized) \(ordinal) value")
                } else {
                    TextField("", text: Binding(
                        get: { currentEntry?.value ?? "" },
                        set: { model.setEntryValue(kind: kind, id: entry.id, $0) }
                    ))
                    .accessibilityLabel("\(kindWordCapitalized) \(ordinal) value")
                }

                Toggle("Secure", isOn: Binding(
                    get: { currentEntry?.isSecure ?? false },
                    set: { newValue in setSecure(newValue) }
                ))
                .accessibilityLabel("Secure, \(kindWordLower) \(ordinal)")

                Button {
                    remove()
                } label: {
                    Image(systemName: "minus.circle")
                }
                .accessibilityLabel("Remove \(kindWordLower) \(ordinal)")
            }
            if model.keepsStoredSecureValue(kind: kind, id: entry.id) {
                Text("Leave blank to keep the currently stored value.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var currentEntry: MCPServerEntryDraft? {
        (kind == .environment ? model.draft.environment : model.draft.headers).first { $0.id == entry.id }
    }

    private func setName(_ value: String) {
        switch kind {
        case .environment:
            guard let index = model.draft.environment.firstIndex(where: { $0.id == entry.id }) else { return }
            model.draft.environment[index].name = value
        case .header:
            guard let index = model.draft.headers.firstIndex(where: { $0.id == entry.id }) else { return }
            model.draft.headers[index].name = value
        }
    }

    private func setSecure(_ value: Bool) {
        switch kind {
        case .environment:
            guard let index = model.draft.environment.firstIndex(where: { $0.id == entry.id }) else { return }
            model.draft.environment[index].isSecure = value
        case .header:
            guard let index = model.draft.headers.firstIndex(where: { $0.id == entry.id }) else { return }
            model.draft.headers[index].isSecure = value
        }
    }

    private func remove() {
        switch kind {
        case .environment:
            model.draft.environment.removeAll { $0.id == entry.id }
        case .header:
            model.draft.headers.removeAll { $0.id == entry.id }
        }
    }
}
