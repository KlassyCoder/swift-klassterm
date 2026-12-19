import SwiftUI
import os

enum ProjectChooserAddFolderPreparation: Equatable {
    case cancelled
    case configurationInvalid
    case addFailed(ProjectAddError, path: String)
    case registered(ProjectRecord)
}

/// The "New Pane" sheet: one sheet for every entry point (the rail's "New
/// Pane in Workstream…", the menu's "New Pane…" and the empty-pane button).
/// A fixed-frame sheet with no outer scroller holds the workstream, the Type control (Claude Code,
/// Codex, Terminal or API Chat), the API Chat fields, the project list with
/// its filter, and an MCP Servers… button with a summary of the selection,
/// which opens `NewPaneMCPServersSheet` over this sheet to edit a copy of
/// the draft; the footer has
/// "Add Folder…", "Manage Projects…", Cancel (Esc) and Open (Return). A
/// double-click on a project row opens it. Attaches to `ConsoleRootView` as
/// a sheet driven by `workspace.presentation(inWindow:).isProjectChooserPresented`
/// (P5.3 Amendment 2: per-window, not a global flag) - a `Menu`'s content
/// closure cannot host a sheet itself, so `PaneCommands`'s "New Pane…" item
/// only flips that flag (via `presentProjectChooserInFrontWindow(target:)`,
/// P5.3 Amendment 3, A3-2); this view is what actually presents.
///
/// Servers chosen with Done are remembered; a user move to another project
/// asks whether to carry them over, and every other move carries them
/// silently when they still apply.
///
/// Every Open, targeted or not, goes through the guarded
/// `PaneWorkspace` chooser verbs, so a missing folder, a read-only store, a
/// workstream no longer hosted in this window and a stale MCP draft are
/// refused the same way on both paths. The per-presentation state lives in
/// `NewPaneSheetModel`.
///
/// **Workstream Close and Project Manager, slice D (question 8 (a)):**
/// per-row Rename… and Remove are gone. The Projects window
/// (`UI/ProjectsWindowView.swift`) is the one place a project is created,
/// renamed, its folder changed, or deleted, each through a confirmed,
/// rollback-safe `PaneWorkspace` verb - this sheet's own "Manage
/// Projects…" footer button opens it.
struct ProjectChooserSheet: View {
    /// Amendment 8 test-first seam; the chooser will call this before Open.
    static func systemPromptIsValid(_ value: String) -> Bool {
        value.utf8.count <= APIChatLimits.systemPromptBytes
    }

    /// The project list's floor. The list is the sheet's only scroller and
    /// its only greedy child: it takes whatever height the fixed parts leave,
    /// and never less than this (about one and a half rows).
    private static let projectListMinHeight: CGFloat = 64

    /// The gap between the sheet's three groups (fields, project, MCP).
    private static let sectionSpacing: CGFloat = 20

    let workspace: PaneWorkspace
    let providers: AIProviderRegistry

    /// P5.3 Amendment 2 (A2-3): the window this sheet was presented in -
    /// scopes `workstreamPicker` to `workspace.chooserWorkstreams(inWindow:)`
    /// rather than every workstream in the registry (defect D3).
    let windowID: WindowID

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var addFolderError: String?

    /// Keep the entry point for this presentation even if its live target is withdrawn.
    @State private var chooserTargetWorkstreamID: WorkstreamID?
    @State private var selectedWorkstreamID: WorkstreamID?

    /// The pane type (plan section 4.1: "the CLI choice is made once, at
    /// pane creation, and never changes"), the project filter and
    /// selection, and the MCP draft with the context it was built for.
    ///
    /// **Deliberately plain `@State`, not `WindowPresentation` state, and
    /// deliberately reset to Claude Code every time this sheet is presented
    /// rather than persisted.** Two different decisions, each argued
    /// separately because the plan left both open:
    ///
    /// - Not `WindowPresentation`: unlike
    ///   `projectChooserTargetWorkstreamID`, nothing outside this view ever
    ///   needs to set the pane type before the sheet appears - there is no
    ///   sibling view that seeds it the way "New Pane in Workstream…"
    ///   seeds the workstream target. `NewWorktreeSheet` has its own
    ///   `selectedCLI` and its own `CLIChooser`, but it does not seed this
    ///   one: the two sheets create panes through different entry points,
    ///   each choice is local to the creation it is about, and nothing
    ///   outside either view reads or writes either state. A value nothing
    ///   outside this view reads or writes stays local. Move it only if
    ///   another part of the window needs to read it.
    /// - Reset rather than persisted: SwiftUI destroys this view's `@State`
    ///   every time `.sheet(isPresented:)` flips back to `false`
    ///   (`ConsoleRootView`'s sheet is a fresh `ProjectChooserSheet(...)`
    ///   value each presentation), so the model's declared default already
    ///   IS "reset every time" with no extra code. Chosen over persisting
    ///   the last pick because Codex is the less common choice and its own
    ///   needs-you marker (`PaneRowView.needsYouAvailabilityBadge`) is a
    ///   permanent caveat on the pane it creates - a sheet that silently
    ///   remembered "Codex" from the last pane and stayed on it while the
    ///   user's attention was on the workstream picker or the folder
    ///   dialog would create a second Codex pane by inertia, not by
    ///   choice. Claude staying the explicit, reasserted default matches
    ///   `PaneWorkspace.openPane(cli:)`'s own default, so a caller that
    ///   skips the picker entirely and this sheet's un-touched state agree.
    @State private var model = NewPaneSheetModel()
    @State private var canReloadMCPServers = false
    @State private var mcpEditor: MCPEditorRoute?
    @State private var carryPrompt: MCPCarryPrompt?
    @State private var selectedProviderID: UUID?
    @State private var selectedModel = ""
    @State private var systemPrompt = ""
    @State private var openError: String?
    /// Set once an Open has succeeded, just before `dismiss()`: the sheet
    /// stays on screen through the dismiss animation, so a second Open event
    /// (double-click then Return, a second click) must not insert a second pane.
    @State private var hasOpened = false

    init(workspace: PaneWorkspace, providers: AIProviderRegistry, windowID: WindowID) {
        self.workspace = workspace
        self.providers = providers
        self.windowID = windowID
        _chooserTargetWorkstreamID = State(initialValue: workspace.presentation(inWindow: windowID).projectChooserTargetWorkstreamID)
    }

    var body: some View {
        let projects = workspace.registry.projectsInDisplayOrder
        let catalog = currentCatalogStatus
        let blockingError = contextError(projects: projects)
        VStack(alignment: .leading, spacing: 0) {
            Text("New Pane")
                .font(.headline)
                .padding([.top, .horizontal])
                .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: Self.sectionSpacing) {
                VStack(alignment: .leading, spacing: 8) {
                    workstreamPicker
                    CLIChooser(paneType: $model.paneType)
                    if model.paneType == .apiChat {
                        Picker("Provider", selection: $selectedProviderID) {
                            Text("Select provider").tag(UUID?.none)
                            ForEach(providers.providers.filter(\.isEnabled)) { provider in
                                Text(provider.name).tag(Optional(provider.id))
                            }
                        }
                        .onChange(of: selectedProviderID) { _, id in
                            if let provider = providers.providers.first(where: { $0.id == id }) {
                                selectedModel = provider.defaultModel
                            }
                        }
                        HStack {
                            Text("Model:")
                            TextField("Model", text: $selectedModel).accessibilityLabel("Model")
                        }
                        Text("System prompt (optional)").font(.caption)
                        TextEditor(text: $systemPrompt)
                            .frame(height: 72)
                            .accessibilityLabel("System prompt")
                        if !hasValidEnabledProvider {
                            Text("Add or enable a valid provider in Settings > AI Providers.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Project").font(.headline)
                    projectSection(projects: projects)
                }
                .frame(maxHeight: .infinity, alignment: .top)

                mcpButtonRow(projects: projects, catalog: catalog)
            }
            .padding(.horizontal)
            .padding(.bottom, 12)
            .frame(maxHeight: .infinity, alignment: .top)

            if let addFolderError {
                Text(addFolderError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
            if let notice = model.carryNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(notice).padding(.horizontal)
            }
            if let message = blockingError?.message ?? openError {
                Text(message).font(.caption).foregroundStyle(.red).padding(.horizontal)
            }

            Divider()

            HStack {
                Button("Add Folder…", action: addFolder)
                    .disabled(!canOpenSelectedPane)
                Button("Manage Projects…") {
                    openWindow(id: "projects")
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Open") { openSelected() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canOpen(projects: projects))
            }
            .padding()
        }
        .frame(width: 560, height: 600)
        .onAppear {
            selectWorkstream(chooserTargetWorkstreamID ?? workspace.presentedWorkstream(inWindow: windowID))
            if let provider = providers.providers.first(where: { $0.isEnabled }) {
                selectedProviderID = provider.id
                selectedModel = provider.defaultModel
            }
            Task {
                await workspace.registry.refreshBranches()
            }
        }
        .onChange(of: effectiveSelection) { _, selection in
            if model.needsReseed(for: selection) {
                carryPrompt = nil
                selectWorkstream(selection)
                settleChosenServers(prompting: false)
            }
        }
        .onChange(of: model.paneType) { _, _ in
            openError = nil
        }
        .onChange(of: catalog) { _, _ in
            resetMCPDraft()
            settleChosenServers(prompting: false)
        }
        .onChange(of: workspace.registry.projects.count) { _, count in
            model.projectCountDidChange(count)
        }
        .sheet(item: $mcpEditor) { route in
            NewPaneMCPServersSheet(
                workspace: workspace,
                seed: route.seed,
                projectName: route.projectName,
                blockingMessage: model.mcpEditRefusal(for: route.seed.context, projects: projects,
                                                      workstreamID: effectiveSelection, catalog: catalog),
                onDone: { draft, choices in commitMCPEdit(draft, choices: choices, for: route.seed.context) }
            )
        }
        .confirmationDialog(
            carryPrompt?.title ?? "",
            isPresented: Binding(get: { carryPrompt != nil }, set: { if !$0 { carryPrompt = nil } }),
            titleVisibility: .visible,
            presenting: carryPrompt
        ) { prompt in
            Button("Keep Servers") { answerCarryPrompt(prompt, .carryOver) }
                .keyboardShortcut(.defaultAction)
            Button("Start with None", role: .destructive) { answerCarryPrompt(prompt, .discard) }
            Button("Cancel", role: .cancel) { answerCarryPrompt(prompt, .cancel) }
        } message: { prompt in
            Text(prompt.message)
        }
    }

    /// P5.3 Amendment 2 (A2-3 point 1): this window's hosted workstreams,
    /// in registry order - never the global list.
    private var hostedWorkstreams: [WorkstreamRecord] {
        workspace.chooserWorkstreams(inWindow: windowID)
    }

    private var effectiveSelection: WorkstreamID? {
        if isTargetedWorkstreamChooser {
            guard let selectedWorkstreamID,
                  workspace.presentation(inWindow: windowID).projectChooserTargetWorkstreamID == chooserTargetWorkstreamID,
                  workspace.isChooserWorkstream(selectedWorkstreamID, inWindow: windowID)
            else { return nil }
            return selectedWorkstreamID
        }
        return Self.clampedSelection(selectedWorkstreamID, in: hostedWorkstreams)
    }

    private var canOpenSelectedPane: Bool {
        guard effectiveSelection != nil else { return false }
        guard model.paneType == .apiChat else { return true }
        return workspace.canOpenAPIChatPane(
            providerID: selectedProviderID,
            model: selectedModel,
            systemPrompt: systemPrompt
        )
    }

    private var hasValidEnabledProvider: Bool {
        providers.providers.contains { provider in
            workspace.canOpenAPIChatPane(
                providerID: provider.id,
                model: provider.defaultModel,
                systemPrompt: nil
            )
        }
    }

    private var isTargetedWorkstreamChooser: Bool {
        chooserTargetWorkstreamID != nil
    }

    private var currentCatalogStatus: NewPaneMCPCatalogStatus {
        NewPaneMCPCatalogStatus(hasChoices: workspace.chooserMCPCatalogHasChoices(), isUnavailable: workspace.sessionMCPCatalogIsUnavailable())
    }

    /// One presentation of the MCP picker: a fresh `id` per open, so a
    /// reopened picker rebuilds its copy from its seed.
    private struct MCPEditorRoute: Identifiable {
        let id = UUID()
        let seed: NewPaneMCPEditorSeed
        let projectName: String
    }

    /// One carry-over question: a fresh `id` per question, the context it
    /// asks about, and its text, computed when it was raised.
    private struct MCPCarryPrompt: Identifiable {
        let id = UUID()
        let target: NewPaneMCPDraftContext
        let title: String
        let message: String
    }

    /// Why Open is refused for the current selection, if it is. Recomputed
    /// every body pass, so restoring a missing folder re-enables Open.
    private func contextError(projects: [ProjectRecord]) -> PaneMCPSelectionError? {
        guard let workstreamID = effectiveSelection else {
            return isTargetedWorkstreamChooser ? .staleWorkstream : nil
        }
        guard model.selection != nil else { return nil }
        guard let project = model.currentProject(in: projects) else {
            return model.selectionIsStale(in: projects) ? .staleProject : nil
        }
        guard workspace.canOpenProjectFromWorkstreamChooser(projectID: project.id, workstreamID: workstreamID, inWindow: windowID)
        else {
            return workspace.workstreamChooserIsReadOnly() ? .readOnly : .missingFolder
        }
        return nil
    }

    private func canOpen(projects: [ProjectRecord]) -> Bool {
        guard canOpenSelectedPane,
              carryPrompt == nil,
              contextError(projects: projects) == nil,
              let workstreamID = effectiveSelection
        else { return false }
        return model.openRequest(projects: projects, workstreamID: workstreamID) != nil
    }

    private func selectWorkstream(_ workstreamID: WorkstreamID?) {
        selectedWorkstreamID = workstreamID
        guard let liveWorkstreamID = effectiveSelection else {
            selectedWorkstreamID = nil
            selectProject(selectedProjectID: nil)
            return
        }
        let defaultProjectID = workspace.defaultProjectForWorkstreamChooser(workstreamID: liveWorkstreamID, inWindow: windowID)
        selectProject(selectedProjectID: defaultProjectID)
    }

    /// A programmatic selection (workstream change, Add Folder): seeds the
    /// model, which also requests a scroll to the row.
    private func selectProject(selectedProjectID: UUID?) {
        openError = nil
        addFolderError = nil
        model.seed(
            projectID: selectedProjectID,
            workstreamID: effectiveSelection,
            in: workspace.registry.projectsInDisplayOrder
        )
        resetMCPDraft()
    }

    /// A user selection (click, arrow key, deselect): never scrolls.
    private func chooseProject(_ id: UUID?) {
        openError = nil
        addFolderError = nil
        model.select(projectID: id, in: workspace.registry.projectsInDisplayOrder)
        resetMCPDraft()
        settleChosenServers(prompting: true)
    }

    /// Routes a filter edit to the model; the draft is rebuilt only when the
    /// edit moved the selection.
    private func applyFilter(_ text: String) {
        if model.setFilterText(text, projects: workspace.registry.projectsInDisplayOrder) {
            resetMCPDraft()
            settleChosenServers(prompting: false)
        }
    }

    /// Rebuilds the draft and its choices for the model's current (project,
    /// workstream) context, or clears them when there is none. Always
    /// rebuilds; there is no shortcut when the context is unchanged.
    private func resetMCPDraft() {
        canReloadMCPServers = false
        guard let context = model.requiredDraftContext(
            projects: workspace.registry.projectsInDisplayOrder,
            workstreamID: effectiveSelection
        ) else {
            model.installDraft(SessionMCPSelectionDraft(), choices: [], for: nil)
            return
        }
        model.installDraft(
            workspace.chooserMCPSelectionDraft(projectID: context.projectID, workstreamID: context.workstreamID),
            choices: workspace.chooserMCPServerChoices(projectID: context.projectID, workstreamID: context.workstreamID),
            for: context
        )
    }

    /// Reload after a stale refusal: rebuilds the draft, then carries the
    /// chosen servers that are still available back into it.
    private func reloadMCPServers() {
        resetMCPDraft()
        settleChosenServers(prompting: false)
    }

    /// After a move: carries the chosen MCP servers into the new context,
    /// asks first (a user move to another project), or holds them (no
    /// current project). A programmatic move never asks and never replaces
    /// a pending question.
    private func settleChosenServers(prompting: Bool) {
        guard prompting || carryPrompt == nil else { return }
        let projects = workspace.registry.projectsInDisplayOrder
        switch model.carryDecision(projects: projects, workstreamID: effectiveSelection, prompting: prompting) {
        case .nothingChosen, .hold:
            return
        case .carry(let target):
            resolveChosenServers(.carryOver, into: target)
        case .ask(let target):
            guard mcpEditor == nil, let chosen = model.chosenServers,
                  let project = model.currentProject(in: projects)
            else {
                resolveChosenServers(.carryOver, into: target)
                return
            }
            let preview = NewPaneSheetModel.carryOver(
                chosen,
                choices: workspace.chooserMCPServerChoices(projectID: target.projectID, workstreamID: target.workstreamID),
                inherited: workspace.chooserMCPInheritedDraft(projectID: target.projectID, workstreamID: target.workstreamID)
            )
            guard !preview.keepsNothing else {
                resolveChosenServers(.carryOver, into: target)
                return
            }
            carryPrompt = MCPCarryPrompt(
                target: target,
                title: NewPaneSheetModel.carryPromptTitle(targetName: project.displayName),
                message: NewPaneSheetModel.carryPromptMessage(
                    carry: preview, targetName: project.displayName,
                    returnName: model.restorableProjectName(projects: projects, workstreamID: effectiveSelection)
                )
            )
        }
    }

    /// The dialog's answer: withdraws this question (not a newer one) and
    /// acts on fresh state.
    private func answerCarryPrompt(_ prompt: MCPCarryPrompt, _ answer: NewPaneMCPCarryAnswer) {
        if carryPrompt?.id == prompt.id { carryPrompt = nil }
        resolveChosenServers(answer, into: prompt.target)
    }

    /// Applies an answer with fresh reads of the registry, the workstream,
    /// the catalog, and the target's choices and inherited servers.
    private func resolveChosenServers(_ answer: NewPaneMCPCarryAnswer, into target: NewPaneMCPDraftContext) {
        model.answerCarryPrompt(
            answer, target: target,
            choices: workspace.chooserMCPServerChoices(projectID: target.projectID, workstreamID: target.workstreamID),
            inherited: workspace.chooserMCPInheritedDraft(projectID: target.projectID, workstreamID: target.workstreamID),
            projects: workspace.registry.projectsInDisplayOrder,
            workstreamID: effectiveSelection, catalog: currentCatalogStatus
        )
    }

    /// A workstream the user picked: reseeds like any workstream change,
    /// then carries, asks about, or holds the chosen MCP servers.
    private func userSelectWorkstream(_ workstreamID: WorkstreamID?) {
        selectWorkstream(workstreamID)
        settleChosenServers(prompting: true)
    }

    /// Opens the MCP picker on a copy of the current draft. Reads the
    /// registry and catalog fresh (the button's closure may be a pass old).
    private func presentMCPEditor() {
        guard !hasOpened, mcpEditor == nil else { return }
        guard carryPrompt == nil else { return }
        let projects = workspace.registry.projectsInDisplayOrder
        guard let seed = model.mcpEditorSeed(projects: projects, workstreamID: effectiveSelection, catalog: currentCatalogStatus),
              let project = model.currentProject(in: projects)
        else { return }
        mcpEditor = MCPEditorRoute(seed: seed, projectName: project.displayName)
    }

    /// Applies the picker's copy when its context is still current; returns
    /// the refusal otherwise. Fresh reads, so a stale refusal on screen
    /// cannot let a commit through.
    private func commitMCPEdit(
        _ draft: SessionMCPSelectionDraft,
        choices: [SessionMCPServerChoice],
        for context: NewPaneMCPDraftContext
    ) -> String? {
        let refusal = model.commitMCPEdit(
            draft, choices: choices, for: context,
            projects: workspace.registry.projectsInDisplayOrder,
            workstreamID: effectiveSelection, catalog: currentCatalogStatus
        )
        if refusal == nil { openError = nil }
        return refusal
    }

    /// The MCP row: a button that opens the server picker for the current
    /// (project, workstream), the selection summary or the reason the button
    /// is disabled, and Reload after a stale refusal while the button is
    /// enabled.
    private func mcpButtonRow(projects: [ProjectRecord], catalog: NewPaneMCPCatalogStatus) -> some View {
        let state = model.mcpButtonState(projects: projects, workstreamID: effectiveSelection, catalog: catalog)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button("MCP Servers…") { presentMCPEditor() }
                .disabled(!state.isEnabled)
                .accessibilityValue(Text(state.text))
            Text(state.text)
                .foregroundStyle(state.isFailure ? Color.red : Color.secondary)
                .lineLimit(2)
                .help(state.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            if canReloadMCPServers, state.isEnabled {
                Button("Reload MCP Servers") { reloadMCPServers() }
            }
        }
    }

    /// A workstream is REQUIRED to open any pane (`pane.workstreamId NOT NULL`) -
    /// this is what picks it, for every entry point. Slice A (Workstream
    /// Close and Project Manager): the picker itself is the shared
    /// `WorkstreamPicker` (a `.menu` pop-up, SP-13), not an inlined
    /// segmented control - see that file for the
    /// `.accessibilityLabel`/`.labelsHidden()`/visible `Text("Workstream:")`
    /// reasoning (CLAUDE.md's cross-cutting rule for a control whose
    /// built-in label is hidden).
    ///
    /// With zero HOSTED workstreams, `effectiveSelection` is `nil`, and
    /// every action that needs a workstream is refused rather than left to
    /// fail silently: Open is disabled through `canOpen(projects:)`, and
    /// `openSelected()` reports `.staleWorkstream` if it is reached anyway.
    /// A plain SwiftUI `Button.disabled(...)` in a SHEET, unlike a
    /// `Commands` menu item, is not subject to CLAUDE.md's "never
    /// `.disabled`" rule (that rule is specifically about `NSMenuItem` key
    /// equivalents being swallowed silently; nothing here intercepts a
    /// keystroke the terminal wants).
    private var workstreamPicker: some View {
        WorkstreamPicker(
            workstreams: hostedWorkstreams,
            selection: Binding(
                get: { effectiveSelection },
                set: { userSelectWorkstream($0) }
            ),
            totalWorkstreamCount: workspace.workstreams.workstreams.count
        )
    }

    /// The Project section: the filter field (only at
    /// `NewPaneSheetModel.filterThreshold` projects or more), then the empty
    /// state, the no-match line, or the list, each with the list's flexible
    /// frame so switching between them never shifts the MCP section.
    @ViewBuilder
    private func projectSection(projects: [ProjectRecord]) -> some View {
        if NewPaneSheetModel.showsFilter(projectCount: projects.count) {
            TextField(
                "Filter",
                text: Binding(get: { model.filterText }, set: { applyFilter($0) }),
                prompt: Text("Name or folder")
            )
            .accessibilityLabel("Filter projects")
        }
        if projects.isEmpty {
            VStack(spacing: 8) {
                Text("No projects yet.")
                    .foregroundStyle(.secondary)
                Button("Add Folder…", action: addFolder)
                    .disabled(!canOpenSelectedPane)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: Self.projectListMinHeight, maxHeight: .infinity)
        } else if model.visibleProjects(projects).isEmpty {
            Text(NewPaneSheetModel.noMatchMessage(filter: model.filterText))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .frame(minHeight: Self.projectListMinHeight, maxHeight: .infinity)
        } else {
            projectList(
                projects: projects,
                missingSelectedFolder: contextError(projects: projects) == .missingFolder
            )
        }
    }

    /// A native selectable list over the model's visible projects. A click
    /// goes through `chooseProject`; a double-click opens through
    /// `openSelected()`, only on the single selected row. The list scrolls
    /// only when `model.scrollRequest` changes (a seed or a filter edit),
    /// synchronously, so a click never moves it.
    private func projectList(projects: [ProjectRecord], missingSelectedFolder: Bool) -> some View {
        ScrollViewReader { proxy in
            List(selection: Binding(get: { model.currentProject(in: projects)?.id }, set: { chooseProject($0) })) {
                ForEach(model.visibleProjects(projects)) { project in
                    HStack {
                        projectLabel(for: project)
                        missingFolderBadge(for: project, folderIsMissing: missingSelectedFolder && model.selection?.projectID == project.id)
                    }
                    .tag(project.id)
                }
            }
            .contextMenu(forSelectionType: UUID.self, menu: { _ in }, primaryAction: { ids in
                if model.isPrimaryAction(on: ids) { openSelected() }
            })
            .accessibilityLabel("Projects")
            .listStyle(.bordered)
            .frame(minHeight: Self.projectListMinHeight, maxHeight: .infinity)
            .onChange(of: model.scrollRequest, initial: true) { _, _ in
                guard let projectID = model.selection?.projectID else { return }
                proxy.scrollTo(projectID, anchor: .center)
            }
        }
    }

    private func projectLabel(for project: ProjectRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(project.displayName)
                .font(.body)
            Text(project.folderPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let branch = project.defaultBranch {
                Text(branch)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func missingFolderBadge(for project: ProjectRecord, folderIsMissing: Bool = false) -> some View {
        if folderIsMissing || workspace.registry.availability(for: project.id) == .missing {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("Folder is missing")
                .help("Folder is missing")
        }
    }

    /// The one Open path for the button, Return and a double-click: the
    /// visible, current selection in the effective workstream.
    private func openSelected() {
        guard !hasOpened else { return }
        guard carryPrompt == nil else { return }
        let projects = workspace.registry.projectsInDisplayOrder
        guard let workstreamID = effectiveSelection else {
            openError = PaneMCPSelectionError.staleWorkstream.message
            return
        }
        guard let project = model.currentProject(in: projects) else { return }
        open(project: project, workstreamID: workstreamID)
    }

    private func open(project: ProjectRecord, workstreamID: WorkstreamID) {
        guard !hasOpened else { return }
        openError = nil
        if model.paneType == .apiChat {
            guard Self.systemPromptIsValid(systemPrompt) else {
                openError = "System prompt must be 64 KiB or less."
                return
            }
        }
        guard canOpenSelectedPane else {
            openError = "Choose a valid enabled provider and model before opening API Chat."
            return
        }
        guard let request = model.openRequest(projects: workspace.registry.projectsInDisplayOrder, workstreamID: workstreamID),
              request.project.id == project.id
        else {
            openError = PaneMCPSelectionError.staleDraft.message
            canReloadMCPServers = true
            return
        }
        let result: Result<PaneID, PaneMCPSelectionError>
        switch request.paneType {
        case .apiChat:
            result = workspace.openAPIChatFromWorkstreamChooser(
                projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstreamID,
                providerID: selectedProviderID, model: selectedModel, systemPrompt: systemPrompt, inWindow: windowID
            )
        case .cli(let cli):
            result = workspace.openPaneFromWorkstreamChooser(
                projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstreamID,
                cli: cli, draft: request.draft, inWindow: windowID
            )
        }
        if case .failure(let error) = result {
            openError = error.message
            canReloadMCPServers = error == .staleDraft || error == .catalogUnavailable
            return
        }
        hasOpened = true
        dismiss()
    }

    private func addFolder() {
        addFolderError = nil
        guard let targetWorkstreamID = effectiveSelection else { return }

        switch Self.prepareAddFolder(
            isEligible: {
                canOpenSelectedPane
                    && effectiveSelection == targetWorkstreamID
            },
            chooseFolder: { FolderPicker.chooseFolder() },
            registerProject: { path, name in
                workspace.registry.addProject(folderPath: path, displayName: name)
            }
        ) {
        case .cancelled:
            return
        case .configurationInvalid:
            if isTargetedWorkstreamChooser, effectiveSelection != targetWorkstreamID {
                addFolderError = PaneMCPSelectionError.staleWorkstream.message
            } else {
                addFolderError = "Choose a valid enabled provider and model before opening API Chat."
            }
        case .registered(let record):
            // P2 §0.5 fix: probe THIS record's branch directly, rather than
            // relying on `refreshBranches()` being re-run the next time this
            // sheet happens to appear, so the most recently added project
            // is probed too.
            Task {
                await workspace.registry.refreshBranch(for: record.id)
            }
            // Add Folder selects the new project on both paths and never
            // opens a pane; the filter is cleared first so the new row is
            // visible and the selection is not moved to a filter match.
            model.clearFilter()
            selectProject(selectedProjectID: record.id)
            settleChosenServers(prompting: true)
        case .addFailed(let error, let path):
            addFolderError = Self.message(for: error, path: path)
            Log.ui.error("ProjectChooserSheet: addProject failed for \(path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// P5.3 Amendment 2 (A2-3 point 3, property A2-P9): the copy shown in
    /// place of the workstream picker when this window's chooser list is
    /// empty. Says "this window" whenever `totalCount > 0`, and only
    /// claims there are no workstreams at all when `totalCount == 0` -
    /// AM-6's lesson applied to a second surface: narrowing the list to
    /// the window's hosted workstreams changed what its empty message
    /// means. `static` and non-private, following
    /// `WorkstreamRailView.emptyStateMessage(totalWorkstreamCount:)`.
    ///
    /// **P5.3 Amendment 3, A3-6: `hostedCount:` is gone.** The call site
    /// (`WorkstreamPicker.body`, since Workstream Close and Project
    /// Manager slice A - both sheets render through it now, rather than
    /// each calling this function from its own inlined picker) is already
    /// inside an `if workstreams.isEmpty` branch, so `hostedCount` had
    /// exactly one reachable value, `0`; the unreachable arm returned
    /// `""`, which rendered as an empty `Text` - the `isFinal` shape this
    /// project has already removed once. This function is now the ONE
    /// definition; `WorkstreamPicker` calls it directly rather than
    /// through a pure-forwarder static per sheet, which A3-6 deleted.
    ///
    /// **Workstream Close and Project Manager, slice A (plan defect D6,
    /// rows A4/A5): both literals inverted to their final text**, per that
    /// run's Amendment 1 section 12.2 "Copy follow-up" - the "rail footer"
    /// wording is gone (Pane Actions slice 6 moved "New Workstream" to the
    /// toolbar), and the non-zero arm names the toolbar's "Open Workstream"
    /// and the Workstream menu's "Show Workstream in This Window" (a new
    /// menu slice E splits out of the old "Panes" menu, which slice E
    /// itself renames "Pane").
    ///
    /// 2026-09-24: both toolbar items went icon-only (they overflowed the
    /// rail), so each toolbar title is now followed by the icon the user
    /// actually sees; the quoted title is the item's tooltip.
    static func workstreamPickerMessage(totalCount: Int) -> String {
        guard totalCount > 0 else {
            return "Create a workstream first (toolbar: \u{201C}New Workstream\u{201D}, the + button)."
        }
        return WorkstreamRailView.emptyStateMessage(totalWorkstreamCount: totalCount)
            + " Use \u{201C}Open Workstream\u{201D} in the toolbar (the arrow button) or \u{201C}Show Workstream in This Window\u{201D} in the Workstream menu, or create one with the toolbar\u{2019}s \u{201C}New Workstream\u{201D} (+) button."
    }

    /// P5.3 Amendment 2 (A2-3 point 4, row A2-R9): the selection, clamped
    /// to the window's CURRENT list on every body pass - `selected` if the
    /// list contains it, else the list's first element, else `nil`. A
    /// `Picker` whose selection is absent from its content renders blank
    /// while "Open" stays enabled, which would open the pane into another
    /// window's workstream - the exact defect D3 fixes. Pure and `static`
    /// so the clamp is testable; that `body` calls it is not observable
    /// from `KlassTermTests`.
    ///
    static func clampedSelection(_ selected: WorkstreamID?, in list: [WorkstreamRecord]) -> WorkstreamID? {
        if let selected, list.contains(where: { $0.id == selected }) {
            return selected
        }
        return list.first?.id
    }

    private static func message(for error: ProjectAddError, path: String) -> String {
        switch error {
        case .notFound:
            return "\(path) does not exist."
        case .notADirectory:
            return "\(path) is not a folder."
        case .unreadable:
            return "\(path) is not readable."
        case .saveFailed(let reason):
            // Amendment 5, finding 1: the same "the change could not be
            // saved" sentence `ProjectMutationOutcome.saveFailed`'s own
            // message uses (Amendment 5, finding 9) - this sheet's folder
            // was fine; the problem is the write, not the folder, so it
            // gets the save-failure wording rather than one of the
            // folder-shaped sentences above.
            return "The change could not be saved: \(reason)"
        }
    }
}

extension ProjectChooserSheet {
    /// Amendment 9 A9-F9: recheck eligibility after the native picker
    /// returns and before the project registration side effect.
    @MainActor
    static func prepareAddFolder(
        isEligible: () -> Bool,
        chooseFolder: () -> String?,
        registerProject: (
            _ folderPath: String,
            _ displayName: String
        ) -> Result<ProjectRecord, ProjectAddError>
    ) -> ProjectChooserAddFolderPreparation {
        guard isEligible() else { return .configurationInvalid }
        guard let path = chooseFolder() else { return .cancelled }
        guard isEligible() else { return .configurationInvalid }

        let displayName = URL(fileURLWithPath: path).lastPathComponent
        switch registerProject(path, displayName) {
        case .success(let record):
            return .registered(record)
        case .failure(let error):
            return .addFailed(error, path: path)
        }
    }
}
