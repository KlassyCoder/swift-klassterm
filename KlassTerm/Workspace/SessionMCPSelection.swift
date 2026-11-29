import Foundation

nonisolated struct SessionMCPServerChoice: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let scopeLabel: String
    let isEligible: Bool
    let updatedAt: Date
}

nonisolated struct SessionMCPSelectionDraft: Equatable, Sendable {
    var selection: PaneMCPSelection = .inherited
    var inheritedBaseline: Set<UUID>? = nil
    var selectedDefinitions: [SessionMCPServerChoice] = []
}

nonisolated enum PaneMCPSelectionError: Error, Equatable {
    case staleWorkstream
    case staleProject
    case missingFolder
    case staleDraft
    case unsupportedPane
    case openFailed
    case chooserStub
    case unavailablePane
    case staleTarget
    case busyPane
    case missingConversationID
    case ineligibleSelection
    case writeFailed
    case editorStub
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
    init(defaults: UserDefaults) {}

    var suppressWarning: Bool {
        get { false }
        nonmutating set {}
    }
}
