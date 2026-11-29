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
}
