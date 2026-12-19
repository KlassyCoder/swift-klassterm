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

/// How the MCP Servers section is laid out: the fixed-height box (checklist
/// or a disabled message, then the Reset row), or one message at its natural
/// height. Depends only on the pane type and the catalog, never on the
/// selection.
nonisolated enum NewPaneMCPLayout: Equatable, Sendable {
    case fixedHeight
    case compact(String)
}

/// The KlassTerm MCP catalog as the New Pane sheet sees it: it has servers
/// to choose, it is empty, or it could not be loaded. Unavailable wins over
/// a stale `hasChoices`.
nonisolated enum NewPaneMCPCatalogStatus: Equatable, Sendable {
    case hasChoices
    case empty
    case unavailable

    init(hasChoices: Bool, isUnavailable: Bool) {
        if isUnavailable {
            self = .unavailable
        } else {
            self = hasChoices ? .hasChoices : .empty
        }
    }
}

/// What the New Pane sheet's `MCP Servers…` button shows: enabled with a
/// summary of the selection, disabled with the reason, or failed (the
/// catalog could not be loaded; drawn red) with the reason.
nonisolated enum NewPaneMCPButtonState: Equatable, Sendable {
    case enabled(summary: String)
    case disabled(reason: String)
    case failed(reason: String)

    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    /// The summary or the reason.
    var text: String {
        switch self {
        case .enabled(let summary): summary
        case .disabled(let reason), .failed(let reason): reason
        }
    }
}

/// What the MCP picker modal is opened with: the context the draft was
/// built for, a copy of the draft, and the choices from the last rebuild.
nonisolated struct NewPaneMCPEditorSeed: Equatable, Sendable {
    let context: NewPaneMCPDraftContext
    let draft: SessionMCPSelectionDraft
    let choices: [SessionMCPServerChoice]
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
nonisolated struct NewPaneSheetModel: Equatable, Sendable {
    /// The project count at which the filter field appears. Below it the
    /// stored text is ignored, so a hidden field can never hide rows.
    static let filterThreshold: Int = 8
    static let noWorkstreamMessage: String = "Choose a workstream to set MCP servers."
    static let noProjectMessage: String = "Select a project to choose its MCP servers."

    static let emptyCatalogMessage: String = "No KlassTerm MCP servers are available. Add or enable one in Settings > MCP Servers."

    /// Precedence: API Chat, then an unavailable catalog, then an empty
    /// catalog, else the fixed-height box. There is deliberately no project
    /// or workstream input, so no selection change can move the section.
    static func mcpLayout(paneType: NewPaneType, catalogHasChoices: Bool, catalogUnavailable: Bool) -> NewPaneMCPLayout {
        if paneType == .apiChat {
            return .compact(noConversationMessage(for: .apiChat))
        }
        if catalogUnavailable {
            return .compact(PaneMCPSelectionError.catalogUnavailable.message)
        }
        if !catalogHasChoices {
            return .compact(emptyCatalogMessage)
        }
        return .fixedHeight
    }

    static func noConversationMessage(for type: NewPaneType) -> String {
        "\(type.displayName) panes do not use session MCP servers."
    }

    static func noMatchMessage(filter: String) -> String {
        "No projects match \u{201C}\(trimmed(filter))\u{201D}."
    }

    static func showsFilter(projectCount: Int) -> Bool {
        projectCount >= filterThreshold
    }

    /// Whether `project` matches `filter`: the trimmed text is a substring of
    /// the display name or of the folder's last path component, ignoring
    /// case and diacritics. Blank text matches everything.
    static func matches(_ project: ProjectRecord, filter: String) -> Bool {
        let text = trimmed(filter)
        guard !text.isEmpty else { return true }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        // NSString, not URL(fileURLWithPath:), which decomposes non-ASCII
        // names to NFD.
        let folderName = (project.folderPath as NSString).lastPathComponent
        return project.displayName.range(of: text, options: options) != nil
            || folderName.range(of: text, options: options) != nil
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var paneType: NewPaneType = .cli(.claude)
    var mcpDraft = SessionMCPSelectionDraft()
    private(set) var filterText = ""
    private(set) var selection: NewPaneProjectSelection?
    private(set) var seededWorkstreamID: WorkstreamID?
    private(set) var mcpChoices: [SessionMCPServerChoice] = []
    private(set) var draftContext: NewPaneMCPDraftContext?
    private(set) var scrollRequest = 0

    init() {}

    /// The projects the list shows, in the order given. The filter applies
    /// only while the field is shown (`showsFilter`).
    func visibleProjects(_ projects: [ProjectRecord]) -> [ProjectRecord] {
        guard Self.showsFilter(projectCount: projects.count) else { return projects }
        return projects.filter { Self.matches($0, filter: filterText) }
    }

    /// The selected project as it is in `projects` now, when it is visible
    /// and still has the id and folder path it was selected with.
    func currentProject(in projects: [ProjectRecord]) -> ProjectRecord? {
        guard let selection else { return nil }
        return visibleProjects(projects).first {
            $0.id == selection.projectID && $0.folderPath == selection.folderPath
        }
    }

    /// Whether there is a selection that no project in `projects` matches by
    /// id and folder path (deleted or repointed). A rename is not stale, and
    /// a filter hiding the project is not stale.
    func selectionIsStale(in projects: [ProjectRecord]) -> Bool {
        guard let selection else { return false }
        return !projects.contains {
            $0.id == selection.projectID && $0.folderPath == selection.folderPath
        }
    }

    /// Stores the filter text. Under an active filter, a selection that is
    /// hidden, stale or nil moves to the first visible match (nil when
    /// nothing matches). Returns whether the selection changed, so the sheet
    /// knows to rebuild the MCP draft.
    @discardableResult
    mutating func setFilterText(_ text: String, projects: [ProjectRecord]) -> Bool {
        guard text != filterText else { return false }
        filterText = text
        scrollRequest += 1
        let before = selection
        if currentProject(in: projects) == nil {
            applyActiveFilterFallback(projects: projects)
        }
        return selection != before
    }

    mutating func clearFilter() {
        filterText = ""
    }

    /// Drops the stored text once the field is no longer shown.
    mutating func projectCountDidChange(_ count: Int) {
        if !Self.showsFilter(projectCount: count) {
            filterText = ""
        }
    }

    /// A user selection (click, arrow key, deselect). No scroll request and
    /// no filter fallback.
    mutating func select(projectID: UUID?, in projects: [ProjectRecord]) {
        selection = snapshot(ofProjectWithID: projectID, in: projects)
    }

    /// A programmatic selection (workstream change, Add Folder). Records the
    /// seeded workstream and requests a scroll. Under an active filter that
    /// hides the project, or with no project, takes the first visible match.
    mutating func seed(projectID: UUID?, workstreamID: WorkstreamID?, in projects: [ProjectRecord]) {
        selection = snapshot(ofProjectWithID: projectID, in: projects)
        seededWorkstreamID = workstreamID
        scrollRequest += 1
        if selection == nil {
            applyActiveFilterFallback(projects: projects)
        }
    }

    /// Whether the seed was made for a different workstream than
    /// `workstreamID`.
    func needsReseed(for workstreamID: WorkstreamID?) -> Bool {
        seededWorkstreamID != workstreamID
    }

    /// The context a draft must have been built for to be used now: needs
    /// both a workstream and a current project.
    func requiredDraftContext(projects: [ProjectRecord], workstreamID: WorkstreamID?) -> NewPaneMCPDraftContext? {
        guard let workstreamID, let project = currentProject(in: projects) else { return nil }
        return NewPaneMCPDraftContext(
            projectID: project.id, folderPath: project.folderPath, workstreamID: workstreamID
        )
    }

    /// Installs a draft and its choices for `context`. A nil context resets
    /// the draft, the choices and the context together.
    mutating func installDraft(
        _ draft: SessionMCPSelectionDraft,
        choices: [SessionMCPServerChoice],
        for context: NewPaneMCPDraftContext?
    ) {
        guard let context else {
            mcpDraft = SessionMCPSelectionDraft()
            mcpChoices = []
            draftContext = nil
            return
        }
        mcpDraft = draft
        mcpChoices = choices
        draftContext = context
    }

    /// Precedence: a pane type without a conversation, then no workstream,
    /// then no current project.
    func mcpSectionState(projects: [ProjectRecord], workstreamID: WorkstreamID?) -> NewPaneMCPSectionState {
        guard paneType.carriesConversation else {
            return .disabled(Self.noConversationMessage(for: paneType))
        }
        guard workstreamID != nil else { return .disabled(Self.noWorkstreamMessage) }
        guard currentProject(in: projects) != nil else { return .disabled(Self.noProjectMessage) }
        return .enabled
    }

    func canResetToInherited(
        projects: [ProjectRecord],
        workstreamID: WorkstreamID?,
        catalogUnavailable: Bool
    ) -> Bool {
        guard mcpSectionState(projects: projects, workstreamID: workstreamID) == .enabled,
              !catalogUnavailable,
              mcpDraft.selection != .inherited,
              let context = requiredDraftContext(projects: projects, workstreamID: workstreamID)
        else { return false }
        return draftContext == context
    }

    // MARK: - MCP picker modal

    /// The refusal shown when the (project, workstream) the picker was
    /// opened for is no longer the current one.
    static let contextChangedMessage: String = "The project or workstream changed. Choose MCP servers again."

    /// "Inherited", "None", "1 selected" or "N selected".
    static func selectionSummary(_ selection: PaneMCPSelection) -> String {
        switch selection {
        case .inherited: "Inherited"
        case .explicit(let ids): ids.isEmpty ? "None" : "\(ids.count) selected"
        }
    }

    /// Whether the picker's Reset to Inherited is enabled for its copy.
    static func canResetToInherited(
        draft: SessionMCPSelectionDraft,
        catalogUnavailable: Bool,
        isBlocked: Bool
    ) -> Bool {
        !catalogUnavailable && !isBlocked && draft.selection != .inherited
    }

    /// The `MCP Servers…` button's state. Precedence: a pane type without a
    /// conversation, then an unavailable catalog, then an empty catalog,
    /// then no workstream, then no current project, then a draft built for
    /// another context, else enabled with the selection summary.
    func mcpButtonState(
        projects: [ProjectRecord],
        workstreamID: WorkstreamID?,
        catalog: NewPaneMCPCatalogStatus
    ) -> NewPaneMCPButtonState {
        guard paneType.carriesConversation else {
            return .disabled(reason: Self.noConversationMessage(for: paneType))
        }
        switch catalog {
        case .unavailable:
            return .failed(reason: PaneMCPSelectionError.catalogUnavailable.message)
        case .empty:
            return .disabled(reason: Self.emptyCatalogMessage)
        case .hasChoices:
            break
        }
        guard workstreamID != nil else { return .disabled(reason: Self.noWorkstreamMessage) }
        guard currentProject(in: projects) != nil else { return .disabled(reason: Self.noProjectMessage) }
        guard let context = requiredDraftContext(projects: projects, workstreamID: workstreamID),
              draftContext == context
        else { return .disabled(reason: Self.contextChangedMessage) }
        return .enabled(summary: Self.selectionSummary(mcpDraft.selection))
    }

    /// The picker's seed, only while the button is enabled.
    func mcpEditorSeed(
        projects: [ProjectRecord],
        workstreamID: WorkstreamID?,
        catalog: NewPaneMCPCatalogStatus
    ) -> NewPaneMCPEditorSeed? {
        guard mcpButtonState(projects: projects, workstreamID: workstreamID, catalog: catalog).isEnabled,
              let draftContext
        else { return nil }
        return NewPaneMCPEditorSeed(context: draftContext, draft: mcpDraft, choices: mcpChoices)
    }

    /// Why a picker opened for `context` can no longer apply its copy, or
    /// nil when it can.
    func mcpEditRefusal(
        for context: NewPaneMCPDraftContext,
        projects: [ProjectRecord],
        workstreamID: WorkstreamID?,
        catalog: NewPaneMCPCatalogStatus
    ) -> String? {
        let state = mcpButtonState(projects: projects, workstreamID: workstreamID, catalog: catalog)
        guard state.isEnabled else { return state.text }
        guard requiredDraftContext(projects: projects, workstreamID: workstreamID) == context else {
            return Self.contextChangedMessage
        }
        return nil
    }

    /// Installs the picker's copy under `context` when it is still current;
    /// otherwise returns the refusal and changes nothing.
    mutating func commitMCPEdit(
        _ draft: SessionMCPSelectionDraft,
        choices: [SessionMCPServerChoice],
        for context: NewPaneMCPDraftContext,
        projects: [ProjectRecord],
        workstreamID: WorkstreamID?,
        catalog: NewPaneMCPCatalogStatus
    ) -> String? {
        if let refusal = mcpEditRefusal(for: context, projects: projects, workstreamID: workstreamID, catalog: catalog) {
            return refusal
        }
        installDraft(draft, choices: choices, for: context)
        return nil
    }

    /// The request Open sends, or nil when there is no workstream or current
    /// project, or a conversational pane's draft was built for another
    /// context. A Terminal pane ignores the draft and an API Chat pane never
    /// reads it, so neither is held to the context.
    func openRequest(projects: [ProjectRecord], workstreamID: WorkstreamID?) -> NewPaneOpenRequest? {
        guard let workstreamID, let project = currentProject(in: projects) else { return nil }
        if paneType.carriesConversation {
            guard draftContext == requiredDraftContext(projects: projects, workstreamID: workstreamID) else {
                return nil
            }
        }
        return NewPaneOpenRequest(
            project: project, workstreamID: workstreamID, paneType: paneType, draft: mcpDraft
        )
    }

    /// Whether a double-click on `ids` opens: exactly the selected row.
    func isPrimaryAction(on ids: Set<UUID>) -> Bool {
        guard ids.count == 1, let selection else { return false }
        return ids.contains(selection.projectID)
    }

    private func snapshot(ofProjectWithID projectID: UUID?, in projects: [ProjectRecord]) -> NewPaneProjectSelection? {
        guard let projectID,
              let project = visibleProjects(projects).first(where: { $0.id == projectID })
        else { return nil }
        return NewPaneProjectSelection(projectID: project.id, folderPath: project.folderPath)
    }

    /// Under an active filter (shown, and non-blank), selects the first
    /// visible match, or nothing when none matches. Below the threshold or
    /// with blank text the selection is left alone.
    private mutating func applyActiveFilterFallback(projects: [ProjectRecord]) {
        guard Self.showsFilter(projectCount: projects.count),
              !Self.trimmed(filterText).isEmpty
        else { return }
        selection = visibleProjects(projects).first.map {
            NewPaneProjectSelection(projectID: $0.id, folderPath: $0.folderPath)
        }
    }
}
