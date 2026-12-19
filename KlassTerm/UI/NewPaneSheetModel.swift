import Foundation

/// The project a New Pane sheet has selected: its id and the folder path it
/// had when it was selected. A project whose path has since changed is no
/// longer the same selection (`NewPaneSheetModel.selectionIsStale`).
nonisolated struct NewPaneProjectSelection: Equatable, Sendable {
    let projectID: UUID
    let folderPath: String
}

/// The (project, folder, workstream) an MCP draft was built for. Open
/// refuses a conversational pane whose draft was built for another context.
nonisolated struct NewPaneMCPDraftContext: Equatable, Sendable {
    let projectID: UUID
    let folderPath: String
    let workstreamID: WorkstreamID
}

/// What the always-present MCP Servers section shows: the checklist, or one
/// message explaining why it is disabled.
nonisolated enum NewPaneMCPSectionState: Equatable, Sendable {
    case enabled
    case disabled(String)
}

/// Everything Open needs, captured from one consistent model state.
nonisolated struct NewPaneOpenRequest: Equatable, Sendable {
    let project: ProjectRecord
    let workstreamID: WorkstreamID
    let paneType: NewPaneType
    let draft: SessionMCPSelectionDraft
}

/// The New Pane sheet's per-presentation state, as a pure value: pane type,
/// project filter, project selection, the MCP draft and the context it was
/// built for, the seeded workstream, and the scroll-request counter. It
/// holds no workspace reference; the sheet passes the projects (in display
/// order) and the effective workstream into every query.
///
/// **STUB (New Pane sheet layout, step 2):** every member returns a sentinel
/// or does nothing, so no assertion a correct implementation satisfies can
/// pass against it.
nonisolated struct NewPaneSheetModel: Equatable, Sendable {
    static let filterThreshold: Int = .max
    static let noWorkstreamMessage: String = "STUB"
    static let noProjectMessage: String = "STUB"

    static func noConversationMessage(for type: NewPaneType) -> String { "STUB" }

    static func noMatchMessage(filter: String) -> String { "STUB" }

    static func showsFilter(projectCount: Int) -> Bool { false }

    static func matches(_ project: ProjectRecord, filter: String) -> Bool { false }

    var paneType: NewPaneType = .cli(.claude)
    var mcpDraft = SessionMCPSelectionDraft()
    private(set) var filterText = ""
    private(set) var selection: NewPaneProjectSelection?
    private(set) var seededWorkstreamID: WorkstreamID?
    private(set) var mcpChoices: [SessionMCPServerChoice] = []
    private(set) var draftContext: NewPaneMCPDraftContext?
    private(set) var scrollRequest = 0

    init() {}

    func visibleProjects(_ projects: [ProjectRecord]) -> [ProjectRecord] { [] }

    func currentProject(in projects: [ProjectRecord]) -> ProjectRecord? { nil }

    func selectionIsStale(in projects: [ProjectRecord]) -> Bool { false }

    /// Stores the filter text. Under an active filter, a selection that is
    /// hidden, stale or nil moves to the first visible match (nil when
    /// nothing matches). Returns whether the selection changed, so the sheet
    /// knows to rebuild the MCP draft.
    @discardableResult
    mutating func setFilterText(_ text: String, projects: [ProjectRecord]) -> Bool { false }

    mutating func clearFilter() {}

    mutating func projectCountDidChange(_ count: Int) {}

    /// A user selection (click, arrow key, deselect). No scroll request and
    /// no filter fallback.
    mutating func select(projectID: UUID?, in projects: [ProjectRecord]) {}

    /// A programmatic selection (workstream change, Add Folder). Records the
    /// seeded workstream and requests a scroll. Under an active filter that
    /// hides the project, or with no project, takes the first visible match.
    mutating func seed(projectID: UUID?, workstreamID: WorkstreamID?, in projects: [ProjectRecord]) {}

    func needsReseed(for workstreamID: WorkstreamID?) -> Bool { false }

    func requiredDraftContext(projects: [ProjectRecord], workstreamID: WorkstreamID?) -> NewPaneMCPDraftContext? {
        nil
    }

    mutating func installDraft(
        _ draft: SessionMCPSelectionDraft,
        choices: [SessionMCPServerChoice],
        for context: NewPaneMCPDraftContext?
    ) {}

    func mcpSectionState(projects: [ProjectRecord], workstreamID: WorkstreamID?) -> NewPaneMCPSectionState {
        .disabled("STUB")
    }

    func canResetToInherited(
        projects: [ProjectRecord],
        workstreamID: WorkstreamID?,
        catalogUnavailable: Bool
    ) -> Bool {
        false
    }

    func openRequest(projects: [ProjectRecord], workstreamID: WorkstreamID?) -> NewPaneOpenRequest? { nil }

    func isPrimaryAction(on ids: Set<UUID>) -> Bool { false }
}
