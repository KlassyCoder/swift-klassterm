import Foundation
import Observation

/// Project Settings Modal (plan step 9, Plan Amendment 1 step 9): one row of
/// the modal's MCP Servers tab for one project. `rows(...)` is pure: it
/// reads only its arguments, so the view computes it once per body.
nonisolated struct ProjectMCPServerRow: Identifiable, Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable { case global, projects, workstream }

    let id: UUID
    let name: String
    let kind: Kind
    /// `.projects` only; `false` otherwise.
    let isAssigned: Bool
    /// `.projects` only; `0` otherwise.
    let otherProjectCount: Int
    let isEnabled: Bool
    let canToggle: Bool
    let detail: String

    private static let separator = " \u{00B7} "

    private static func projectCount(_ count: Int) -> String {
        count == 1 ? "1 other project" : "\(count) other projects"
    }

    /// Order: kind (global, projects, workstream), then name, then id.
    /// `detail` joins, in order, the registry's not-applied reason,
    /// "Disabled", and the kind part. `canToggle` omits `isEnabled` (a
    /// disabled server can still be assigned) and, per Plan Amendment 1,
    /// the last project (unchecking it leaves the server unassigned).
    static func rows(
        servers: [MCPServerRecord],
        projectID: UUID,
        workstreamName: (WorkstreamID) -> String?,
        isReadOnly: Bool
    ) -> [ProjectMCPServerRow] {
        let effectiveIDs = Set(MCPServerResolution.effective(servers, projectID: projectID, workstreamID: nil).map(\.id))
        let built: [ProjectMCPServerRow] = servers.map { record in
            let reason = MCPServerRegistry.notAppliedReason(for: record)
            var kind = Kind.global
            var isAssigned = false
            var others = 0
            var canToggle = false
            let kindPart: String
            switch record.scope {
            case .global:
                if record.isEnabled, reason == nil, !effectiveIDs.contains(record.id) {
                    kindPart = "Replaced in this project by the project server with the same name"
                } else {
                    kindPart = "Always on for every project"
                }
            case .projects(let ids):
                kind = .projects
                isAssigned = ids.contains(projectID)
                others = ids.subtracting([projectID]).count
                let conflict = !isAssigned && MCPServerValidation.wouldConflict(serverID: record.id, name: record.name, addingProject: projectID, in: servers)
                canToggle = !isReadOnly && reason == nil && !conflict
                if isAssigned {
                    kindPart = others == 0
                        ? "Only this project uses it; unchecking leaves it assigned to no project"
                        : "Also used by \(projectCount(others))"
                } else if conflict {
                    kindPart = "Another server named \(record.name) already applies to this project"
                } else if ids.isEmpty {
                    kindPart = "No projects assigned"
                } else {
                    kindPart = "Used by \(projectCount(others))"
                }
            case .workstream(let id):
                kind = .workstream
                kindPart = "Workstream: \(workstreamName(id) ?? "?"). Edit it in Settings > MCP Servers."
            }
            var parts: [String] = []
            if let reason { parts.append(reason) }
            if !record.isEnabled { parts.append("Disabled") }
            parts.append(kindPart)
            return ProjectMCPServerRow(
                id: record.id,
                name: record.name,
                kind: kind,
                isAssigned: isAssigned,
                otherProjectCount: others,
                isEnabled: record.isEnabled,
                canToggle: canToggle,
                detail: parts.joined(separator: separator)
            )
        }
        func rank(_ kind: Kind) -> Int {
            switch kind {
            case .global: return 0
            case .projects: return 1
            case .workstream: return 2
            }
        }
        return built.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return rank(lhs.kind) < rank(rhs.kind) }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

/// Project Settings Modal (plan section 6): the registries and counters the
/// project modal edits through, built in `KlassTermApp.swift` (plan step
/// 14) so neither `ProjectsWindowView`'s sheet nor `ProjectSettingsView`
/// ever holds a `PaneWorkspace` (Rule 1, SP9).
struct ProjectSettingsServices {
    let environment: EnvironmentRegistry
    let displayProfiles: DisplayProfileRegistry
    let mcpServers: MCPServerRegistry
    let workstreams: WorkstreamRegistry
    /// `(scope project id, variable name) -> running panes that keep the old
    /// value until restarted`, the environment editor's footer count.
    let affectedRunningPaneCount: (UUID?, String?) -> Int
    /// Running panes an MCP change in `scope` would need restarting.
    let affectedRunningMCPPaneIDs: (MCPServerScope) -> Set<PaneID>?
}

/// Project Settings Modal (plan section 6, plan step 9 as amended): one
/// presentation of the project modal for one project. Its scope is the
/// non-optional `projectID` (SP1): a deleted project refuses every verb and
/// never falls back to global. Nothing here caches registry state; every
/// read goes to the registry, so a change made elsewhere (Settings, another
/// section) shows on the next read.
@MainActor
@Observable
final class ProjectSettingsModel: Identifiable {
    /// The presentation id, fresh per open.
    let id = UUID()
    let projectID: UUID

    @ObservationIgnored private let projects: ProjectRegistry
    @ObservationIgnored private let services: ProjectSettingsServices
    @ObservationIgnored private let renameProject: (UUID, String) -> ProjectMutationOutcome
    @ObservationIgnored private let changeProjectFolder: (UUID, String) -> ProjectMutationOutcome

    private static let projectGoneMessage = ProjectMutationOutcome.refusedNotFound.message ?? "That project no longer exists."

    init(
        projectID: UUID,
        projects: ProjectRegistry,
        services: ProjectSettingsServices,
        rename: @escaping (UUID, String) -> ProjectMutationOutcome,
        changeFolder: @escaping (UUID, String) -> ProjectMutationOutcome
    ) {
        self.projectID = projectID
        self.projects = projects
        self.services = services
        self.renameProject = rename
        self.changeProjectFolder = changeFolder
        self.nameDraft = projects.record(id: projectID)?.displayName ?? ""
    }

    // MARK: - Project

    var project: ProjectRecord? { projects.record(id: projectID) }
    var isProjectDeleted: Bool { project == nil }
    var isFolderMissing: Bool {
        project != nil && projects.availability(for: projectID) == .missing
    }

    // MARK: - General

    /// Seeded from the project's name at init.
    var nameDraft: String
    var hasUnsavedName: Bool {
        guard let project else { return false }
        return nameDraft != project.displayName
    }
    private(set) var generalMessage: String? = nil
    private(set) var displayMessage: String? = nil
    private(set) var mcpMessage: String? = nil
    var isGeneralReadOnly: Bool { projects.isReadOnly }
    var isDisplayReadOnly: Bool { services.displayProfiles.isReadOnly }
    var isMCPReadOnly: Bool { services.mcpServers.isReadOnly }

    @discardableResult
    func commitName() -> Bool {
        guard project != nil else {
            generalMessage = Self.projectGoneMessage
            return false
        }
        let outcome = renameProject(projectID, nameDraft)
        generalMessage = outcome.message
        guard outcome == .applied else { return false }
        if let project { nameDraft = project.displayName }
        return true
    }

    func changeFolder(to path: String) {
        guard project != nil else {
            generalMessage = Self.projectGoneMessage
            return
        }
        generalMessage = changeProjectFolder(projectID, path).message
    }

    /// Done: commits a pending name first. `false` keeps the sheet open
    /// (a refused name). A deleted project has nothing to commit. Esc uses
    /// this only with no pending name; otherwise it discards the draft.
    func finish() -> Bool {
        guard project != nil, hasUnsavedName else { return true }
        return commitName()
    }

    /// Esc / "Discard Name Change": reseeds `nameDraft` from the project's
    /// current name and clears `generalMessage`. Never calls `rename`; never
    /// touches any other section. A deleted project: `nameDraft` unchanged,
    /// `generalMessage` cleared.
    func discardNameDraft() {
        if let project { nameDraft = project.displayName }
        generalMessage = nil
    }

    // MARK: - Environment

    /// `projectId == projectID`, sorted by name.
    var variables: [EnvironmentVariableRecord] {
        services.environment.variables
            .filter { $0.projectId == projectID }
            .sorted { $0.name < $1.name }
    }
    var globalVariableCount: Int {
        services.environment.variables.filter { $0.projectId == nil }.count
    }

    /// The registry the shared `EnvironmentScopeEditor` reads and edits rows
    /// through; adds still go through `addVariable`, never the registry.
    var environmentRegistry: EnvironmentRegistry { services.environment }

    /// Running panes that keep a variable's old value until restarted, for
    /// this project's scope.
    func affectedRunningPaneCount(variableName: String?) -> Int {
        services.affectedRunningPaneCount(projectID, variableName)
    }

    func addVariable(name: String, value: String, isSecure: Bool) -> UserEnvironment.Refusal? {
        guard project != nil else { return .saveFailed("this project no longer exists") }
        return services.environment.add(name: name, value: value, isSecure: isSecure, projectID: projectID)
    }

    // MARK: - Display

    var displayProfileChoices: [DisplayProfileRecord] { services.displayProfiles.profiles }
    var assignedDisplayProfileID: DisplayProfileID? {
        services.displayProfiles.snapshot.projectAssignments[projectID]
    }
    /// `"Use the default (<global name>)"`, or
    /// `"Use the default (System Monospaced 12 pt)"` with no global profile.
    var defaultDisplayProfileLabel: String {
        let registry = services.displayProfiles
        let name = registry.profile(id: registry.snapshot.globalProfileID)?.name ?? "System Monospaced 12 pt"
        return "Use the default (\(name))"
    }

    func setDisplayProfile(_ id: DisplayProfileID?) {
        guard project != nil else {
            displayMessage = Self.projectGoneMessage
            return
        }
        guard let refusal = services.displayProfiles.setProject(projectID, to: id) else {
            displayMessage = nil
            return
        }
        switch refusal {
        case .readOnly: displayMessage = "Display profiles cannot be changed while the database is read-only."
        case .emptyName: displayMessage = "A display profile needs a name."
        case .saveFailed(let reason): displayMessage = reason
        }
    }

    // MARK: - MCP servers

    var mcpRows: [ProjectMCPServerRow] {
        let workstreams = services.workstreams.workstreams
        return ProjectMCPServerRow.rows(
            servers: services.mcpServers.servers,
            projectID: projectID,
            workstreamName: { id in workstreams.first(where: { $0.id == id })?.name },
            isReadOnly: services.mcpServers.isReadOnly
        )
    }

    var mcpStatusMessages: [String] {
        var lines: [String] = []
        if let failure = services.mcpServers.loadFailure { lines.append(failure) }
        if services.mcpServers.isReadOnly { lines.append("MCP server settings are read-only.") }
        return lines
    }

    func setMCPServer(_ serverID: UUID, assigned: Bool) {
        guard project != nil else {
            mcpMessage = Self.projectGoneMessage
            return
        }
        switch services.mcpServers.setProjectAssignment(serverID: serverID, projectID: projectID, assigned: assigned) {
        case .saved(let record), .savedWithoutSecrets(let record, _):
            var message = "\(assigned ? "Added to" : "Removed from") \(record.name)."
            if record.scope == .projects([]) { message += " It is now assigned to no project." }
            // The count comes from this project's scope, never the record's
            // new scope (an emptied set would always answer zero).
            switch services.affectedRunningMCPPaneIDs(.projects([projectID]))?.count {
            case let affected? where affected > 0:
                message += " Restart \(affected) running \(affected == 1 ? "pane" : "panes") in this project to apply."
            case nil:
                message += " Restart affected running panes in this project to apply."
            default:
                break
            }
            mcpMessage = message
        case .refused(let error):
            mcpMessage = "Could not save: \(error.mcpServerSettingsMessage)"
        case .saveFailed(let reason):
            mcpMessage = "Could not save: \(reason)."
        }
    }
}
