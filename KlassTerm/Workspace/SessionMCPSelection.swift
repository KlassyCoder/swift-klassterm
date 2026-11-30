import Foundation

nonisolated struct SessionMCPServerChoice: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let scope: MCPServerScope
    let scopeLabel: String
    let isEligible: Bool
    let updatedAt: Date
    var definitionIDLabel: String? = nil

    var accessibilityName: String {
        [name, scopeLabel, definitionIDLabel, isEligible ? nil : "Disabled"]
            .compactMap { $0 }
            .joined(separator: ", ")
    }
}

nonisolated struct SessionMCPSelectionDraft: Equatable, Sendable {
    var selection: PaneMCPSelection = .explicit([])
    var inheritedBaseline: Set<UUID>? = nil
    var selectedDefinitions: [SessionMCPServerChoice] = []
    private(set) var inheritedDefinitions: [SessionMCPServerChoice]? = nil

    var checkedIDs: Set<UUID> {
        switch selection {
        case .inherited: inheritedBaseline ?? []
        case .explicit(let ids): ids
        }
    }

    mutating func setSelected(_ isSelected: Bool, choice: SessionMCPServerChoice) {
        var ids = checkedIDs
        guard ids.contains(choice.id) != isSelected, !isSelected || choice.isEligible else { return }
        if selection == .inherited, inheritedBaseline != nil {
            // Keep the preview intact while the explicit choices are edited.
            inheritedDefinitions = selectedDefinitions
        }
        if isSelected {
            ids.subtract(selectedDefinitions.lazy.filter { $0.name == choice.name }.map(\.id))
            ids.insert(choice.id)
            selectedDefinitions.removeAll { $0.name == choice.name }
            selectedDefinitions.append(choice)
        } else {
            ids.remove(choice.id)
            selectedDefinitions.removeAll { $0.id == choice.id }
        }
        selection = .explicit(ids)
    }
}

nonisolated enum PaneMCPSelectionError: Error, Equatable {
    case staleWorkstream
    case staleProject
    case missingFolder
    case staleDraft
    case unsupportedPane
    case openFailed
    case readOnly
    case selectionUnavailable
    case catalogUnavailable
    case unavailablePane
    case staleTarget
    case busyPane
    case missingConversationID
    case ineligibleSelection
    case writeFailed

    var message: String {
        switch self {
        case .staleWorkstream: "This workstream is no longer available in this window. Choose another workstream."
        case .staleProject: "This project changed or was removed. Select a project again."
        case .missingFolder: "This project's folder is missing. Choose an available project."
        case .staleDraft: "The available MCP servers changed. Review the selections again."
        case .unsupportedPane: "Only Claude Code and Codex terminal panes support session MCP servers."
        case .openFailed: "Could not open the pane. Check its settings and try again."
        case .readOnly: "Pane settings are read-only."
        case .selectionUnavailable: "Could not read this pane's MCP server selection."
        case .catalogUnavailable: "Could not load the KlassTerm MCP servers."
        case .unavailablePane: "This pane is no longer available."
        case .staleTarget: "This pane changed. Reopen MCP Servers to try again."
        case .busyPane: "This pane is stopping. Try again once it has finished."
        case .missingConversationID: "This session is still waiting for its conversation ID. Try again in a moment."
        case .ineligibleSelection: "Select available MCP servers with distinct names."
        case .writeFailed: "Could not save the MCP server selection. Try again."
        }
    }
}

struct SessionMCPEditTarget: Equatable {
    let paneID: PaneID
    let windowID: WindowID
    let workstreamID: WorkstreamID
    let projectID: UUID?
    let folderPath: String
    let generation: Int
    let sessionID: UUID?
    let lifecycle: PaneSessionState
    let originalSelection: PaneMCPSelection
}

nonisolated enum SessionMCPRestartAuthorization: Equatable {
    case request
    case confirmed(hideWarning: Bool)
}

nonisolated enum SessionMCPEditOutcome: Equatable {
    case unchanged
    case confirmationRequired
    case restartRequested
    case savedForNextStart
}

@MainActor
struct SessionMCPRestartPreference {
    private static let key = "sessionMCP.suppressRestartWarning"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var suppressWarning: Bool {
        get { defaults.bool(forKey: Self.key) }
        nonmutating set { defaults.set(newValue, forKey: Self.key) }
    }
}
