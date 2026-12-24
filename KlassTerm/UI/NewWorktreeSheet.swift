import SwiftUI

/// "New Worktree Pane…" - creates a `git worktree`, registers it as a
/// project, and opens a pane against it, via
/// `PaneWorkspace.createWorktreePane(...)`. Attaches to `ConsoleRootView` as
/// a sheet driven by `workspace.presentation(inWindow:).isNewWorktreeSheetPresented`
/// (P5.3 Amendment 2: per-window), the same "a `Menu`'s content closure
/// cannot host a sheet itself" reasoning as `ProjectChooserSheet`.
struct NewWorktreeSheet: View {
    let workspace: PaneWorkspace

    /// P5.3 Amendment 2 (A2-3): the window this sheet was presented in -
    /// scopes `workstreamPicker` to `workspace.chooserWorkstreams(inWindow:)`
    /// rather than every workstream in the registry (row A2-R17).
    let windowID: WindowID

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var selectedProjectID: UUID?
    @State private var branch: String = ""
    @State private var baseRef: String = ""
    @State private var targetPath: String = ""
    @State private var targetPathManuallyEdited = false
    /// Amendment 3, finding 1 (row R3-1d): mirrors `targetPathManuallyEdited`
    /// - once the user edits `baseRef` directly, a later source-project pick
    /// must not overwrite it.
    @State private var baseRefManuallyEdited = false
    @State private var selectedWorkstreamID: WorkstreamID?
    @State private var isCreating = false
    @State private var creationError: String?

    /// Which CLI the worktree pane this sheet creates runs (Amendment 2,
    /// section 5.2: "the worktree it creates ... is otherwise unchanged.
    /// ... defaulting to Claude Code and resetting to it every time the
    /// sheet is presented"). Plain `@State`, reset rather than persisted:
    /// SwiftUI destroys this view's `@State` every time the sheet is
    /// dismissed, so `.claude`'s declared default already IS "reset every
    /// time" with no extra code, and this sheet's choice does not seed - or
    /// get seeded by - the New Pane sheet's `NewPaneSheetModel.paneType`.
    @State private var selectedCLI: CLIKind = .claude

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Worktree Pane")
                .font(.headline)

            sourceProjectPicker
            branchField
            baseRefField
            targetPathField
            workstreamPicker
            CLIChooser(selection: $selectedCLI)

            // Row 12: the creation sheet says this BEFORE the user commits,
            // per the recovery matrix's own required behaviour. A function
            // of the selected CLI (Amendment 2, matrix rows WT2/WT3) - the
            // moment this sheet can create a Codex pane, telling a Codex
            // user about Claude Code's workspace trust would be wrong copy.
            Text(Self.workspaceTrustCaption(for: selectedCLI))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let creationError {
                Text(creationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                createButton
            }
        }
        .padding()
        .frame(minWidth: 480, minHeight: 360)
        .onAppear {
            // Amendment 3, finding 4: seeded from the CLAMPED workstream
            // (never the raw target), so a target that has since moved,
            // closed or been deleted never seeds a source project through a
            // workstream this window does not host.
            let seed = Self.initialSelection(
                target: workspace.presentation(inWindow: windowID).newWorktreeSheetTargetWorkstreamID,
                presented: workspace.presentedWorkstream(inWindow: windowID),
                hosted: hostedWorkstreams,
                sourceProject: workspace.defaultWorktreeSourceProjectID(forWorkstream:),
                firstProject: workspace.registry.projects.first?.id
            )
            if selectedWorkstreamID == nil {
                selectedWorkstreamID = seed.workstream
            }
            if selectedProjectID == nil {
                selectedProjectID = seed.project
            }
            syncDefaults()
        }
        .onChange(of: selectedProjectID) { syncDefaults() }
        .onChange(of: branch) { syncDefaults() }
    }

    /// P5.3 Amendment 2 (A2-3 point 1, row A2-R17): this window's hosted
    /// workstreams, in registry order - never the global list.
    private var hostedWorkstreams: [WorkstreamRecord] {
        workspace.chooserWorkstreams(inWindow: windowID)
    }

    /// Row A2-R9's shape, applied here too: a selection naming a workstream
    /// since moved to another window or deleted must never stay selected.
    /// Reuses `ProjectChooserSheet.clampedSelection(_:in:)` (property
    /// A2-P8's own precedent) rather than a second copy of the same logic.
    private var effectiveSelection: WorkstreamID? {
        ProjectChooserSheet.clampedSelection(selectedWorkstreamID, in: hostedWorkstreams)
    }

    /// Slice B, defect D4 (rows B10/B11), inverted by Amendment 3 finding 1
    /// (rows R3-1a/R3-1b): `selected` if it names a project in `projects`;
    /// the first project only when there is NO selection at all (the
    /// initial seed); `nil` when `selected` is non-nil but no longer
    /// registered, so a removed source project disables Create instead of
    /// silently switching to a project the user never chose.
    static func clampedProjectSelection(_ selected: UUID?, in projects: [ProjectRecord]) -> UUID? {
        guard let selected else { return projects.first?.id }
        return projects.contains(where: { $0.id == selected }) ? selected : nil
    }

    /// Amendment 3, finding 1 (row R3-1c): the `baseRef` and `targetPath`
    /// a source-project pick produces. Each is recomputed from `project`
    /// unless the user edited it: `baseRef` becomes `project.defaultBranch
    /// ?? "HEAD"`, `targetPath` becomes `WorktreePlan.defaultTargetPath(...)`.
    static func derivedDefaults(
        project: ProjectRecord, branch: String,
        baseRef: String, baseRefEdited: Bool,
        targetPath: String, targetPathEdited: Bool
    ) -> (baseRef: String, targetPath: String) {
        let resolvedBaseRef = baseRefEdited ? baseRef : (project.defaultBranch ?? "HEAD")
        let resolvedTargetPath = targetPathEdited ? targetPath : WorktreePlan.defaultTargetPath(repoPath: project.folderPath, branch: branch)
        return (resolvedBaseRef, resolvedTargetPath)
    }

    /// Amendment 3, finding 4 (rows R3-4a to R3-4d): the sheet's initial
    /// workstream is `clampedSelection(target ?? presented, in: hosted)`,
    /// and its initial project is seeded from THAT clamped workstream,
    /// falling back to `firstProject`.
    static func initialSelection(
        target: WorkstreamID?, presented: WorkstreamID?, hosted: [WorkstreamRecord],
        sourceProject: (WorkstreamID) -> UUID?, firstProject: UUID?
    ) -> (workstream: WorkstreamID?, project: UUID?) {
        let workstream = ProjectChooserSheet.clampedSelection(target ?? presented, in: hosted)
        let project = workstream.flatMap(sourceProject) ?? firstProject
        return (workstream, project)
    }

    /// Row B10's clamp, applied to the stored selection: `canCreate` and
    /// `sourceProject` both read this, never `selectedProjectID` directly,
    /// so a source project removed while the sheet is open can never leave
    /// Create enabled and doing nothing (defect D4).
    private var effectiveProjectSelection: UUID? {
        Self.clampedProjectSelection(selectedProjectID, in: workspace.registry.projects)
    }

    private var canCreate: Bool {
        effectiveProjectSelection != nil
            && effectiveSelection != nil
            && !branch.trimmingCharacters(in: .whitespaces).isEmpty
            && !targetPath.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Review finding 10: `.help("")` installs an EMPTY tooltip, not no
    /// tooltip at all - there is no `Text?`/optional overload of `.help`
    /// on this SDK, so the modifier has to be applied conditionally rather
    /// than fed an empty string for the writable case.
    @ViewBuilder
    private var createButton: some View {
        let button = Button(isCreating ? "Creating…" : "Create") {
            Task { await create() }
        }
        .keyboardShortcut(.defaultAction)
        // F4: same shape as `WorktreesSheet`'s row buttons - a
        // read-only database refuses `worktrees.insert(...)`
        // unconditionally (`WorktreeRegistry`'s own `isReadOnly`
        // guard), so offering "Create" as though it might succeed
        // is the identical lying affordance, disabled here rather
        // than left to surface only after a failed attempt.
        .disabled(!canCreate || isCreating || workspace.worktrees.isReadOnly)
        if workspace.worktrees.isReadOnly {
            button.help("KlassTerm's database is read-only; a new worktree cannot be created right now.")
        } else {
            button
        }
    }

    private var sourceProject: ProjectRecord? {
        guard let effectiveProjectSelection else { return nil }
        return workspace.registry.record(id: effectiveProjectSelection)
    }

    /// Recomputes `baseRef`/`targetPath` defaults whenever the source
    /// project or branch changes, through `derivedDefaults` (Amendment 3,
    /// finding 1, row R3-1c) - each field follows the new project unless
    /// the user edited that field directly.
    private func syncDefaults() {
        guard let sourceProject else { return }
        let defaults = Self.derivedDefaults(
            project: sourceProject, branch: branch,
            baseRef: baseRef, baseRefEdited: baseRefManuallyEdited,
            targetPath: targetPath, targetPathEdited: targetPathManuallyEdited
        )
        baseRef = defaults.baseRef
        targetPath = defaults.targetPath
    }

    @ViewBuilder
    private var sourceProjectPicker: some View {
        if workspace.registry.projects.isEmpty {
            // Slice B kept the old wording; slice D (plan section 4.2/4.4)
            // replaces it now that the button has somewhere to send the
            // user - the Projects window this sheet cannot present itself
            // (a `Menu`'s/sheet's content closure cannot host a second
            // window), so this opens the scene by id instead.
            VStack(alignment: .leading, spacing: 4) {
                Text("Add a project first in Manage Projects\u{2026}")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Manage Projects…") {
                    openWindow(id: "projects")
                }
                .font(.caption)
            }
        } else {
            HStack {
                Text("Source Project:")
                // Amendment 3, finding 1 (row R3-1d): bound to the CLAMPED
                // selection, never the raw `$selectedProjectID` - a project
                // removed while the sheet is open must show no selection,
                // not an id outside this list.
                Picker("Source Project", selection: Binding(
                    get: { effectiveProjectSelection },
                    set: { selectedProjectID = $0 }
                )) {
                    ForEach(workspace.registry.projects) { project in
                        Text(project.displayName).tag(Optional(project.id))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Source Project")
            }
        }
    }

    private var branchField: some View {
        HStack {
            Text("New Branch:")
            TextField("", text: $branch)
                .accessibilityLabel("New branch name")
        }
    }

    private var baseRefField: some View {
        HStack {
            Text("Base Ref:")
            TextField("", text: Binding(
                get: { baseRef },
                set: { baseRef = $0; baseRefManuallyEdited = true }
            ))
            .accessibilityLabel("Base ref")
        }
    }

    private var targetPathField: some View {
        HStack {
            Text("Target Path:")
            TextField("", text: Binding(
                get: { targetPath },
                set: { targetPath = $0; targetPathManuallyEdited = true }
            ))
            .accessibilityLabel("Target path")
        }
    }

    /// Slice A (Workstream Close and Project Manager): renders the shared
    /// `WorkstreamPicker` (a `.menu` pop-up, SP-13), not an inlined
    /// segmented control.
    private var workstreamPicker: some View {
        WorkstreamPicker(
            workstreams: hostedWorkstreams,
            selection: Binding(
                get: { effectiveSelection },
                set: { selectedWorkstreamID = $0 }
            ),
            totalWorkstreamCount: workspace.workstreams.workstreams.count
        )
    }

    /// The pre-commit workspace-trust caption (P4a matrix row 12), as a
    /// function of the CLI the sheet will create the pane with (Amendment
    /// 2, matrix rows WT2/WT3). Follows this codebase's own established
    /// pattern for view-layer copy - a testable static below the view, the
    /// `Text` above it manual - the same shape as `ProjectChooserSheet
    /// .workstreamPickerMessage(totalCount:)`.
    ///
    /// The `.claude` arm is byte-for-byte the literal that was inline in
    /// `body` before this extraction (`NewWorktreeSheetCaptionTests
    /// .theClaudeCaptionIsUnchangedFromTheInlineLiteralItReplaced` pins
    /// this) - a changed `.claude` value means the extraction was done
    /// wrong, not improved.
    ///
    /// The `.codex` arm claims only what F4 and F11 support: no session
    /// start means no `SessionStart` hook, therefore no session id.
    /// Whether a prompt appears at all in the TUI is matrix row WT3's open
    /// `[UNVERIFIED]`, which is why the sentence hedges with "may" rather
    /// than asserting a prompt definitely appears.
    static func workspaceTrustCaption(for cli: CLIKind) -> String {
        switch cli {
        case .claude:
            return "A brand-new worktree folder will prompt Claude Code for workspace trust the first time it opens; attention stays unavailable until that trust is accepted."
        case .codex:
            return "A brand-new worktree folder is not yet trusted by Codex, so the pane may open on a workspace-trust prompt; until it is accepted the session has not started and the pane has no session id."
        case .hermes:
            return "A Hermes Agent pane opens a new Hermes session named for this pane in the new worktree; KlassTerm does not wait on a workspace-trust prompt for it."
        case .shell:
            return "A terminal pane opens the login shell directly; there is no workspace-trust prompt and no session id to wait on."
        }
    }

    private func create() async {
        guard let sourceProject, let effectiveSelection else { return }
        creationError = nil
        isCreating = true
        let outcome = await workspace.createWorktreePane(
            sourceProject: sourceProject,
            branch: branch.trimmingCharacters(in: .whitespaces),
            baseRef: baseRef.trimmingCharacters(in: .whitespaces),
            // A stray trailing space here reaches the filesystem path, the
            // stored row, and the `idx_worktree_path` UNIQUE index
            // untrimmed, unlike `branch`/`baseRef` beside it.
            targetPath: targetPath.trimmingCharacters(in: .whitespaces),
            workstreamID: effectiveSelection,
            cli: selectedCLI
        )
        isCreating = false
        switch outcome {
        case .opened:
            dismiss()
        case .refused(let refusal):
            creationError = refusal.description
        case .gitFailed(let message):
            creationError = message
        }
    }
}
