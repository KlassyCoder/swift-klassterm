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

/// Why the selection allows no MCP servers, or that it does.
nonisolated enum NewPaneMCPSectionState: Equatable, Sendable {
    case enabled
    case disabled(String)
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

    /// Whether the row draws the state red: true only for `.failed`.
    var isFailure: Bool {
        if case .failed = self { return true }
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

/// The MCP servers the user chose: the (context, draft, choices) last
/// accepted with Done in the picker (anything but None), or last carried
/// over (Amendment 1 section 2.1).
nonisolated struct NewPaneMCPCarrySource: Equatable, Sendable {
    let context: NewPaneMCPDraftContext
    let draft: SessionMCPSelectionDraft
    let choices: [SessionMCPServerChoice]
}

/// The chosen servers rebuilt for a new context: the draft to install and
/// the labels of the servers that are no longer available.
nonisolated struct NewPaneMCPCarryOver: Equatable, Sendable {
    let draft: SessionMCPSelectionDraft
    let droppedNames: [String]

    var keepsNothing: Bool { draft.selection == .explicit([]) }
}

/// What a move does with the chosen servers.
nonisolated enum NewPaneMCPCarryDecision: Equatable, Sendable {
    case nothingChosen
    case hold
    case carry(NewPaneMCPDraftContext)
    case ask(NewPaneMCPDraftContext)
}

/// The carry-over prompt's answers.
nonisolated enum NewPaneMCPCarryAnswer: Equatable, Sendable {
    case carryOver
    case discard
    case cancel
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
/// built for, the seeded workstream, the scroll-request counter, and the
/// chosen MCP servers with how a move to another project carries them over.
/// It holds no workspace reference; the sheet passes the projects (in display
/// order) and the effective workstream into every query.
nonisolated struct NewPaneSheetModel: Equatable, Sendable {
    /// The project count at which the filter field appears. Below it the
    /// stored text is ignored, so a hidden field can never hide rows.
    static let filterThreshold: Int = 8
    static let noWorkstreamMessage: String = "Choose a workstream to set MCP servers."
    static let noProjectMessage: String = "Select a project to choose its MCP servers."

    static let emptyCatalogMessage: String = "No KlassTerm MCP servers are available. Add or enable one in Settings > MCP Servers."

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
    /// The servers the user last chose with Done (anything but None) or
    /// last carried over. Outlives every draft rebuild, so a later move to
    /// another project can still carry them.
    private(set) var chosenServers: NewPaneMCPCarrySource?
    /// What the last carry over did that the user should know, or nil.
    /// Cleared by every draft install.
    private(set) var carryNotice: String?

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
        carryNotice = nil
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

    // MARK: - MCP picker modal

    /// The refusal shown when the (project, workstream) the picker was
    /// opened for is no longer the current one.
    static let contextChangedMessage: String = "The project or workstream changed. Choose MCP servers again."

    /// "Inherited", "None", or the selected servers' names in `choices`
    /// order (`name`, or `name (definitionIDLabel)` when the choice has a
    /// label), joined with ", ". When a selected id has no choice (the
    /// catalog moved since the last rebuild) the names would be incomplete,
    /// so it falls back to "N selected".
    static func selectionSummary(_ selection: PaneMCPSelection, choices: [SessionMCPServerChoice]) -> String {
        switch selection {
        case .inherited:
            return "Inherited"
        case .explicit(let ids):
            guard !ids.isEmpty else { return "None" }
            let selected = choices.filter { ids.contains($0.id) }
            guard selected.count == ids.count else { return "\(ids.count) selected" }
            return selected
                .map { choice in choice.definitionIDLabel.map { "\(choice.name) (\($0))" } ?? choice.name }
                .joined(separator: ", ")
        }
    }

    /// The refusal line the picker draws: `blockingMessage ?? doneRefusal`,
    /// or nil when the catalog is unavailable and that line is the
    /// catalog's own message (the checklist already draws it).
    static func pickerRefusalLine(
        blockingMessage: String?,
        doneRefusal: String?,
        catalogUnavailable: Bool
    ) -> String? {
        guard let line = blockingMessage ?? doneRefusal else { return nil }
        if catalogUnavailable, line == PaneMCPSelectionError.catalogUnavailable.message { return nil }
        return line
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
        let section = mcpSectionState(projects: projects, workstreamID: workstreamID)
        // The catalog outranks the workstream and the project, but not the
        // pane type, which `mcpSectionState` alone decides.
        if paneType.carriesConversation {
            switch catalog {
            case .unavailable:
                return .failed(reason: PaneMCPSelectionError.catalogUnavailable.message)
            case .empty:
                return .disabled(reason: Self.emptyCatalogMessage)
            case .hasChoices:
                break
            }
        }
        if case .disabled(let message) = section { return .disabled(reason: message) }
        guard let context = requiredDraftContext(projects: projects, workstreamID: workstreamID),
              draftContext == context
        else { return .disabled(reason: Self.contextChangedMessage) }
        return .enabled(summary: Self.selectionSummary(mcpDraft.selection, choices: mcpChoices))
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
        chosenServers = draft.selection == .explicit([])
            ? nil
            : NewPaneMCPCarrySource(context: context, draft: draft, choices: choices)
        return nil
    }

    // MARK: - Carrying the chosen MCP servers over (Amendment 1)

    /// The notice when a carry over is refused because the context moved.
    static let carryOverRefusedMessage: String =
        "The project or workstream changed before the MCP servers could be carried over. They are kept until you choose a project."

    /// `name`, or `name (definitionIDLabel)` when the choice has a label.
    private static func label(_ choice: SessionMCPServerChoice) -> String {
        choice.definitionIDLabel.map { "\(choice.name) (\($0))" } ?? choice.name
    }

    /// The chosen servers rebuilt for a target's fresh choices and
    /// inherited draft. Inherited carries as the target's own inherited
    /// draft. An explicit selection carries as a new draft of the chosen ids
    /// that are among the fresh eligible choices (fresh definitions, the
    /// fresh choices' order, no baseline or preview); the rest are named as
    /// dropped: by the chosen draft's definitions, then the chosen choices,
    /// then "an unnamed server".
    static func carryOver(
        _ source: NewPaneMCPCarrySource,
        choices: [SessionMCPServerChoice],
        inherited: SessionMCPSelectionDraft
    ) -> NewPaneMCPCarryOver {
        guard case .explicit(let ids) = source.draft.selection else {
            return NewPaneMCPCarryOver(draft: inherited, droppedNames: [])
        }
        let kept = choices.filter { ids.contains($0.id) && $0.isEligible }
        let keptIDs = Set(kept.map(\.id))
        let droppedIDs = ids.subtracting(keptIDs)
        var names: [String] = []
        var named = Set<UUID>()
        for choice in source.draft.selectedDefinitions where droppedIDs.contains(choice.id) && named.insert(choice.id).inserted {
            names.append(label(choice))
        }
        for choice in source.choices where droppedIDs.contains(choice.id) && named.insert(choice.id).inserted {
            names.append(label(choice))
        }
        names += Array(repeating: "an unnamed server", count: droppedIDs.count - named.count)
        return NewPaneMCPCarryOver(
            draft: SessionMCPSelectionDraft(selection: .explicit(keptIDs), selectedDefinitions: kept),
            droppedNames: names
        )
    }

    /// The notice after a carry over, or nil when nothing was dropped.
    static func carryOverNotice(_ carry: NewPaneMCPCarryOver) -> String? {
        guard !carry.droppedNames.isEmpty else { return nil }
        if carry.keepsNothing {
            return "None of the chosen MCP servers are still available, so none were carried over."
        }
        return "Not carried over (no longer available): \(carry.droppedNames.joined(separator: ", "))."
    }

    /// The carry-over prompt's title.
    static func carryPromptTitle(targetName: String) -> String {
        "Carry over your MCP servers to \u{201C}\(targetName)\u{201D}?"
    }

    /// The carry-over prompt's message: what Carry Over keeps, what is no
    /// longer available (only when something is), what Discard does, and
    /// where Cancel returns (only when it can).
    static func carryPromptMessage(carry: NewPaneMCPCarryOver, targetName: String, returnName: String?) -> String {
        let target = "\u{201C}\(targetName)\u{201D}"
        var parts: [String] = []
        if carry.draft.selection == .inherited {
            parts.append("Carry Over uses the inherited servers for \(target).")
        } else {
            let labels = carry.draft.selectedDefinitions.map(label).joined(separator: ", ")
            parts.append("Carry Over keeps \(labels) for \(target).")
        }
        if !carry.droppedNames.isEmpty {
            parts.append("No longer available, so not carried over: \(carry.droppedNames.joined(separator: ", ")).")
        }
        parts.append("Discard starts with none.")
        if let returnName {
            parts.append("Cancel returns to \u{201C}\(returnName)\u{201D}.")
        }
        return parts.joined(separator: " ")
    }

    /// Forgets the chosen servers.
    mutating func discardChosenServers() {
        chosenServers = nil
    }

    /// What the move that made the current selection does with the chosen
    /// servers.
    func carryDecision(projects: [ProjectRecord], workstreamID: WorkstreamID?, prompting: Bool) -> NewPaneMCPCarryDecision {
        guard let chosenServers else { return .nothingChosen }
        guard let required = requiredDraftContext(projects: projects, workstreamID: workstreamID) else { return .hold }
        if !prompting || !paneType.carriesConversation || required.projectID == chosenServers.context.projectID {
            return .carry(required)
        }
        return .ask(required)
    }

    /// The project Cancel returns to, when it can: the chosen servers'
    /// project, visible at the same id and folder, in the same workstream.
    func restorableProjectName(projects: [ProjectRecord], workstreamID: WorkstreamID?) -> String? {
        guard let chosenServers, workstreamID == chosenServers.context.workstreamID else { return nil }
        return visibleProjects(projects).first {
            $0.id == chosenServers.context.projectID && $0.folderPath == chosenServers.context.folderPath
        }?.displayName
    }

    /// Applies a carry-over answer for `target` with fresh inputs.
    mutating func answerCarryPrompt(
        _ answer: NewPaneMCPCarryAnswer,
        target: NewPaneMCPDraftContext,
        choices: [SessionMCPServerChoice],
        inherited: SessionMCPSelectionDraft,
        projects: [ProjectRecord],
        workstreamID: WorkstreamID?,
        catalog: NewPaneMCPCatalogStatus
    ) {
        switch answer {
        case .discard:
            chosenServers = nil
            return
        case .cancel:
            if let chosenServers, restorableProjectName(projects: projects, workstreamID: workstreamID) != nil {
                select(projectID: chosenServers.context.projectID, in: projects)
                installDraft(chosenServers.draft, choices: chosenServers.choices, for: chosenServers.context)
                scrollRequest += 1
                return
            }
        case .carryOver:
            break
        }
        guard let chosenServers else { return }
        guard catalog == .hasChoices else { return }
        guard requiredDraftContext(projects: projects, workstreamID: workstreamID) == target else {
            carryNotice = Self.carryOverRefusedMessage
            return
        }
        let carry = Self.carryOver(chosenServers, choices: choices, inherited: inherited)
        installDraft(carry.draft, choices: choices, for: target)
        self.chosenServers = carry.keepsNothing
            ? nil
            : NewPaneMCPCarrySource(context: target, draft: carry.draft, choices: choices)
        carryNotice = Self.carryOverNotice(carry)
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
