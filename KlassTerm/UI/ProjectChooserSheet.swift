import SwiftUI
import os

enum ProjectChooserAddFolderPreparation: Equatable {
    case cancelled
    case configurationInvalid
    case addFailed(ProjectAddError, path: String)
    case registered(ProjectRecord)
}

/// Lists registry projects (name, path, branch, missing badge), with
/// "Add Folder…" and, per project, "Open". Attaches to `ConsoleRootView` as a
/// sheet driven by `workspace.presentation(inWindow:).isProjectChooserPresented`
/// (P5.3 Amendment 2: per-window, not a global flag) - a `Menu`'s content
/// closure cannot host a sheet itself, so `PaneCommands`'s "New Pane…" item
/// only flips that flag (via `presentProjectChooserInFrontWindow(target:)`,
/// P5.3 Amendment 3, A3-2); this view is what actually presents.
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
    @State private var selectedProject: ProjectRecord?
    @State private var mcpDraft = SessionMCPSelectionDraft()
    @State private var mcpChoices: [SessionMCPServerChoice] = []
    @State private var canReloadMCPServers = false

    /// Which CLI a pane opened from this sheet runs (plan section 4.1: "the
    /// CLI choice is made once, at pane creation, and never changes").
    ///
    /// **Deliberately plain `@State`, not `WindowPresentation` state, and
    /// deliberately reset to `.claude` every time this sheet is presented
    /// rather than persisted.** Two different decisions, each argued
    /// separately because the plan left both open:
    ///
    /// - Not `WindowPresentation`: unlike
    ///   `projectChooserTargetWorkstreamID`, nothing outside this view ever
    ///   needs to set the CLI choice before the sheet appears - there is no
    ///   sibling view (no `WorkstreamHeaderRowView`-shaped "New Codex
    ///   Pane…" entry point) that seeds it the way "New Pane in
    ///   Workstream…" seeds the workstream target. **Amendment 2 gives
    ///   `NewWorktreeSheet` its own `selectedCLI` and its own `CLIChooser`,
    ///   which IS a sibling view with CLI state - but it still does not
    ///   seed this one**: the two sheets create panes through different
    ///   entry points (`ProjectChooserSheet`'s "Open"/"Add Folder" versus
    ///   `createWorktreePane`), each choice is local to the creation it is
    ///   about, and nothing outside either view reads or writes either
    ///   state. The ruling survives; only the premise that no sibling
    ///   exists is now stale, and this sentence says so rather than
    ///   reading as though it never happened. A value nothing outside
    ///   this view reads or writes stays local. Move it only if another
    ///   part of the window needs to read it.
    /// - Reset rather than persisted: SwiftUI destroys this view's `@State`
    ///   every time `.sheet(isPresented:)` flips back to `false`
    ///   (`ConsoleRootView`'s sheet is a fresh `ProjectChooserSheet(...)`
    ///   value each presentation), so `.claude`'s declared default already
    ///   IS "reset every time" with no extra code. Chosen over persisting
    ///   the last pick because Codex is the less common choice and its own
    ///   needs-you marker (`PaneRowView.needsYouAvailabilityBadge`) is a
    ///   permanent caveat on the pane it creates - a sheet that silently
    ///   remembered "Codex" from the last pane and stayed on it while the
    ///   user's attention was on the workstream picker or the folder
    ///   dialog would create a second Codex pane by inertia, not by
    ///   choice. Claude staying the explicit, reasserted default matches
    ///   `PaneWorkspace.openPane(cli:)`'s own default `[V:PaneWorkspace
    ///   .swift:1223, 1250]`, so a caller that skips the picker entirely
    ///   (there is none in production, but a future call site could) and
    ///   this sheet's un-touched state agree.
    @State private var selectedCLI: CLIKind = .claude
    @State private var opensAPIChat = false
    @State private var selectedProviderID: UUID?
    @State private var selectedModel = ""
    @State private var systemPrompt = ""
    @State private var openError: String?

    init(workspace: PaneWorkspace, providers: AIProviderRegistry, windowID: WindowID) {
        self.workspace = workspace
        self.providers = providers
        self.windowID = windowID
        _chooserTargetWorkstreamID = State(initialValue: workspace.presentation(inWindow: windowID).projectChooserTargetWorkstreamID)
    }

    var body: some View {
        let contextError = targetedContextError
        VStack(alignment: .leading, spacing: 0) {
            Text("Projects")
                .font(.headline)
                .padding()

            workstreamPicker
                .padding(.horizontal)
                .padding(.bottom, 8)

            Picker("Pane type", selection: $opensAPIChat) {
                Text("Terminal").tag(false)
                Text("API Chat").tag(true)
            }
            .pickerStyle(.menu)
            .accessibilityLabel("Pane type")
            .padding(.horizontal)
            if opensAPIChat {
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
                .padding(.horizontal)
                TextField("Model", text: $selectedModel).accessibilityLabel("Model").padding(.horizontal)
                Text("System prompt (optional)").font(.caption).padding(.horizontal)
                TextEditor(text: $systemPrompt)
                    .frame(height: 72)
                    .accessibilityLabel("System prompt")
                    .padding(.horizontal)
                if !hasValidEnabledProvider {
                    Text("Add or enable a valid provider in Settings > AI Providers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                }
            } else {
                CLIChooser(selection: $selectedCLI)
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
            }

            if workspace.registry.projects.isEmpty {
                VStack(spacing: 8) {
                    Text("No projects yet.")
                        .foregroundStyle(.secondary)
                    Button("Add Folder…", action: addFolder)
                        .disabled(!canOpenSelectedPane)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isTargetedWorkstreamChooser {
                projectPicker(missingSelectedFolder: contextError == .missingFolder)
            } else {
                List {
                    ForEach(workspace.registry.projectsInDisplayOrder) { project in
                        row(for: project)
                    }
                }
                .listStyle(.inset)
            }

            if showsSessionMCPServers, currentProject != nil, effectiveSelection != nil {
                sessionMCPControls
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }

            if let addFolderError {
                Text(addFolderError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
            if let message = contextError?.message ?? openError {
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
                Button("Close") {
                    dismiss()
                }
                if isTargetedWorkstreamChooser {
                    targetedOpenButton(contextError: contextError)
                }
            }
            .padding()
        }
        .frame(minWidth: 480, minHeight: 360)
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
            if isTargetedWorkstreamChooser, selection == nil {
                selectWorkstream(nil)
            }
        }
        .onChange(of: showsSessionMCPServers) { _, _ in
            openError = nil
            resetMCPDraft()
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
                  workspace.isTargetedChooserWorkstream(selectedWorkstreamID, inWindow: windowID)
            else { return nil }
            return selectedWorkstreamID
        }
        return Self.clampedSelection(selectedWorkstreamID, in: hostedWorkstreams)
    }

    private var canOpenSelectedPane: Bool {
        guard effectiveSelection != nil else { return false }
        guard opensAPIChat else { return true }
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

    private var showsSessionMCPServers: Bool {
        isTargetedWorkstreamChooser && !opensAPIChat && selectedCLI.carriesConversation
    }

    private var mcpCatalogUnavailable: Bool {
        workspace.sessionMCPCatalogIsUnavailable()
    }

    private var currentProject: ProjectRecord? {
        guard let selectedProject,
              workspace.registry.record(id: selectedProject.id)?.folderPath == selectedProject.folderPath
        else { return nil }
        return selectedProject
    }

    private var targetedContextError: PaneMCPSelectionError? {
        guard isTargetedWorkstreamChooser else { return nil }
        guard let workstreamID = effectiveSelection else { return .staleWorkstream }
        guard selectedProject != nil else { return nil }
        guard let project = currentProject else { return .staleProject }
        guard workspace.canOpenProjectFromWorkstreamChooser(projectID: project.id, workstreamID: workstreamID, inWindow: windowID)
        else {
            return workspace.workstreamChooserIsReadOnly() ? .readOnly : .missingFolder
        }
        return nil
    }

    private func selectWorkstream(_ workstreamID: WorkstreamID?) {
        selectedWorkstreamID = workstreamID
        guard isTargetedWorkstreamChooser else { return }
        guard let liveWorkstreamID = effectiveSelection else {
            selectedWorkstreamID = nil
            selectProject(selectedProjectID: nil)
            return
        }
        let defaultProjectID = workspace.defaultProjectForWorkstreamChooser(workstreamID: liveWorkstreamID, inWindow: windowID)
        selectProject(selectedProjectID: defaultProjectID)
    }

    private func selectProject(selectedProjectID: UUID?) {
        openError = nil
        addFolderError = nil
        selectedProject = selectedProjectID.flatMap { workspace.registry.record(id: $0) }
        resetMCPDraft()
    }

    private func resetMCPDraft() {
        canReloadMCPServers = false
        guard showsSessionMCPServers, let project = currentProject, let workstreamID = effectiveSelection else {
            mcpDraft = SessionMCPSelectionDraft()
            mcpChoices = []
            return
        }
        mcpDraft = workspace.chooserMCPSelectionDraft(projectID: project.id, workstreamID: workstreamID)
        mcpChoices = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstreamID)
    }

    private var sessionMCPControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("MCP Servers").font(.headline)
            SessionMCPServerChecklist(choices: mcpChoices, draft: $mcpDraft, catalogUnavailable: mcpCatalogUnavailable)
            Button("Use Inherited Servers") {
                guard let project = currentProject, let workstreamID = effectiveSelection else { return }
                mcpDraft = workspace.chooserMCPInheritedDraft(projectID: project.id, workstreamID: workstreamID)
                mcpChoices = workspace.chooserMCPServerChoices(projectID: project.id, workstreamID: workstreamID)
                openError = nil
                canReloadMCPServers = false
            }
            .disabled(mcpCatalogUnavailable || mcpDraft.selection == .inherited)
            if canReloadMCPServers {
                Button("Reload MCP Servers") {
                    selectProject(selectedProjectID: selectedProject?.id)
                }
            }
        }
    }

    /// A workstream is REQUIRED to open any pane (`pane.workstreamId NOT NULL`) -
    /// this is what picks it, whether the pane comes from "Add Folder…" or
    /// an existing project's "Open" row. Slice A (Workstream Close and
    /// Project Manager): the picker itself is the shared `WorkstreamPicker`
    /// (a `.menu` pop-up, SP-13), not an inlined segmented control - see
    /// that file for the `.accessibilityLabel`/`.labelsHidden()`/visible
    /// `Text("Workstream:")` reasoning (CLAUDE.md's cross-cutting rule for
    /// a control whose built-in label is hidden).
    ///
    /// With zero HOSTED workstreams, `effectiveSelection` is `nil`, and
    /// every action below that needs a workstream (`Button.disabled
    /// (effectiveSelection == nil)`, on both "Add Folder…" buttons and
    /// each row's "Open") is disabled rather than left to fail silently -
    /// a plain SwiftUI `Button.disabled(...)` in a SHEET, unlike a
    /// `Commands` menu item, is not subject to CLAUDE.md's "never
    /// `.disabled`" rule (that rule is specifically about `NSMenuItem` key
    /// equivalents being swallowed silently; nothing here intercepts a
    /// keystroke the terminal wants).
    private var workstreamPicker: some View {
        WorkstreamPicker(
            workstreams: hostedWorkstreams,
            selection: Binding(
                get: { effectiveSelection },
                set: { selectWorkstream($0) }
            ),
            totalWorkstreamCount: workspace.workstreams.workstreams.count
        )
    }

    private func projectPicker(missingSelectedFolder: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Picker("Project", selection: Binding(
                    get: { currentProject?.id },
                    set: { selectProject(selectedProjectID: $0) }
                )) {
                    ForEach(workspace.registry.projectsInDisplayOrder) { project in
                        HStack {
                            projectLabel(for: project)
                            missingFolderBadge(for: project, folderIsMissing: missingSelectedFolder && selectedProject?.id == project.id)
                        }
                        .id(project.id)
                        .tag(Optional(project.id))
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .accessibilityLabel("Project")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
            }
            .frame(minHeight: 80, maxHeight: 180)
            .onChange(of: selectedWorkstreamID, initial: true) { _, _ in
                guard let projectID = currentProject?.id else { return }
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

    @ViewBuilder
    private func row(for project: ProjectRecord) -> some View {
        HStack {
            projectLabel(for: project)
            missingFolderBadge(for: project)

            Spacer()

            Button("Open") {
                guard canOpenSelectedPane, let effectiveSelection else { return }
                open(project: project, workstreamID: effectiveSelection)
            }
            .disabled(!canOpenSelectedPane)
        }
    }

    private func open(project: ProjectRecord, workstreamID: WorkstreamID) {
        openError = nil
        if opensAPIChat {
            guard Self.systemPromptIsValid(systemPrompt) else {
                openError = "System prompt must be 64 KiB or less."
                return
            }
        }
        guard canOpenSelectedPane else {
            openError = "Choose a valid enabled provider and model before opening API Chat."
            return
        }
        if isTargetedWorkstreamChooser {
            let result: Result<PaneID, PaneMCPSelectionError>
            if opensAPIChat {
                result = workspace.openAPIChatFromWorkstreamChooser(
                    projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstreamID,
                    providerID: selectedProviderID, model: selectedModel, systemPrompt: systemPrompt, inWindow: windowID
                )
            } else {
                result = workspace.openPaneFromWorkstreamChooser(
                    projectID: project.id, expectedFolderPath: project.folderPath, workstreamID: workstreamID,
                    cli: selectedCLI, draft: mcpDraft, inWindow: windowID
                )
            }
            if case .failure(let error) = result {
                openError = error.message
                canReloadMCPServers = error == .staleDraft || error == .catalogUnavailable
                return
            }
        } else if opensAPIChat {
            guard workspace.openAPIChatPane(projectID: project.id, folderPath: project.folderPath, displayName: project.displayName, workstreamID: workstreamID, providerID: selectedProviderID, model: selectedModel, systemPrompt: systemPrompt) != nil else {
                openError = "Could not create the API chat pane."
                return
            }
        } else {
            workspace.openPane(record: project, workstreamID: workstreamID, cli: selectedCLI)
        }
        dismiss()
    }

    private func targetedOpenButton(contextError: PaneMCPSelectionError?) -> some View {
        Button("Open") {
            guard let workstreamID = effectiveSelection else {
                openError = PaneMCPSelectionError.staleWorkstream.message
                return
            }
            guard let project = selectedProject else { return }
            open(project: project, workstreamID: workstreamID)
        }
        .keyboardShortcut(.defaultAction)
        .disabled(selectedProject == nil || !canOpenSelectedPane || contextError != nil)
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
            // sheet happens to open. `refreshBranches()`'s own doc comment
            // explains the P1 bug this fixes - `addFolder()` used to call
            // `dismiss()` right after opening the pane, so the MOST
            // RECENTLY ADDED project (this one) was never probed at all.
            Task {
                await workspace.registry.refreshBranch(for: record.id)
            }
            if isTargetedWorkstreamChooser {
                selectProject(selectedProjectID: record.id)
            } else {
                open(project: record, workstreamID: targetWorkstreamID)
            }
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
