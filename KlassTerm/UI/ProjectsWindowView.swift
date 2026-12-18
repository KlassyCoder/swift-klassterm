import SwiftUI

/// Workstream Close and Project Manager, slice D (plan section 4.4, rows
/// P1-P30): "Manage Projects…" - create, edit and delete a project, each
/// through a `PaneWorkspace` verb so rollback (SP-9), the pane-name
/// propagation (SP-12) and the live-pane detach on delete (SP-10) always
/// run, never through `ProjectRegistry` directly.
///
/// **Project Settings Modal (plan step 13):** rename, change folder,
/// environment, display profile and MCP membership moved into one
/// per-project sheet (`ProjectSettingsView`). The row menu holds Project
/// Settings and Delete only. The sheet's model receives the workspace's
/// rename and change-folder verbs as closures and the app-built `services`,
/// so the sheet itself never sees a `PaneWorkspace`.
///
/// **A single-instance `Window` scene, not adopted as a console window**
/// (`KlassTermApp.swift`, property SP-14) - this view mints no `WindowID`
/// and never touches `PaneWorkspace.windows`.
///
/// **Reads `workspace.<property>` only for `registry`**, both on
/// `WindowScopedSelectionSourceScanTests`'s reviewed roster - every other
/// fact (pane counts, running counts, environment/secure-variable counts,
/// the display-profile assignment, the worktree branch) comes back from a
/// `PaneWorkspace` METHOD call (`projectDeletionImpact(id:)`,
/// `displayProfileName(forProject:)`), never a second property this file
/// would have to earn a roster entry for.
struct ProjectsWindowView: View {
    let workspace: PaneWorkspace
    /// Built in `KlassTermApp.swift` from the workspace's registries.
    let services: ProjectSettingsServices

    @State private var settingsModel: ProjectSettingsModel?
    @State private var confirmingDeleteID: UUID?
    @State private var outcomeMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Projects")
                .font(.headline)
                .padding()

            if workspace.registry.isReadOnly {
                Text("KlassTerm's database is read-only; projects cannot be changed right now.")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }

            if let outcomeMessage {
                Text(outcomeMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }

            if workspace.registry.projects.isEmpty {
                Text("No projects yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(workspace.registry.projectsInDisplayOrder) { project in
                        row(for: project)
                    }
                }
                .listStyle(.inset)
                // Attached to the stable List, never inside a transient
                // row Menu - one dialog shared by every row, keyed on
                // `confirmingDeleteID`.
                .confirmationDialog(
                    "Remove this project?",
                    isPresented: Binding(
                        get: { confirmingDeleteID != nil },
                        set: { if !$0 { confirmingDeleteID = nil } }
                    ),
                    presenting: confirmingDeleteID.flatMap { workspace.projectDeletionImpact(id: $0) }
                ) { _ in
                    Button("Remove", role: .destructive) {
                        if let id = confirmingDeleteID {
                            outcomeMessage = workspace.deleteProject(id: id).message
                        }
                        confirmingDeleteID = nil
                    }
                    Button("Cancel", role: .cancel) {
                        confirmingDeleteID = nil
                    }
                } message: { impact in
                    Text(impact.confirmationMessage)
                }
            }

            Divider()

            HStack {
                addFolderButton
                Spacer()
            }
            .padding()
        }
        .frame(minWidth: 560, minHeight: 420)
        // One sheet for the whole window, on the stable outer stack: never
        // inside a row or its Menu, whose content is torn down on dismiss.
        .sheet(item: $settingsModel) { model in
            ProjectSettingsView(model: model)
        }
    }

    @ViewBuilder
    private func row(for project: ProjectRecord) -> some View {
        let impact = workspace.projectDeletionImpact(id: project.id)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.displayName)
                        .font(.body)
                    Text(project.folderPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(detailLine(for: project, impact: impact))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(summaryLine(for: project, impact: impact))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if workspace.registry.availability(for: project.id) == .missing {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help("Folder is missing")
                }

                Spacer()

                Menu {
                    projectSettingsButton(for: project)
                    Divider()
                    deleteButton(for: project)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("Project actions for \(project.displayName)")
            }
        }
        .padding(.vertical, 4)
    }

    /// Branch, pane count, worktree marker - plan section 4.4's row layout.
    private func detailLine(for project: ProjectRecord, impact: ProjectDeletionImpact?) -> String {
        var parts: [String] = []
        if let branch = project.defaultBranch {
            parts.append(branch)
        }
        if let impact {
            let paneWord = impact.savedPaneCount == 1 ? "pane" : "panes"
            parts.append("\(impact.savedPaneCount) \(paneWord)")
            if let worktreeBranch = impact.worktreeBranch {
                parts.append("worktree: \(worktreeBranch)")
            }
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// Question 5 (a)'s summary line: variable count plus the assigned
    /// display profile's name, or "Default" for none.
    private func summaryLine(for project: ProjectRecord, impact: ProjectDeletionImpact?) -> String {
        let variableCount = impact?.variableCount ?? 0
        let variableWord = variableCount == 1 ? "variable" : "variables"
        let profileName = workspace.displayProfileName(forProject: project.id) ?? "Default"
        return "\(variableCount) environment \(variableWord) \u{00B7} Display profile: \(profileName)"
    }

    private func addFolder() {
        guard let path = FolderPicker.chooseFolder() else { return }
        let displayName = URL(fileURLWithPath: path).lastPathComponent
        outcomeMessage = workspace.createProject(folderPath: path, displayName: displayName).message
    }

    // MARK: - Amendment 5, finding 7: every read-only-disabled control explains itself

    /// The conditional-help pattern `NewWorktreeSheet.createButton` already
    /// uses: `.help("")` installs an EMPTY tooltip rather than none at all
    /// (there is no `Text?`/optional overload on this SDK), so the help is
    /// applied only in the read-only branch rather than fed an empty string
    /// for the writable case.
    @ViewBuilder
    private var addFolderButton: some View {
        let button = Button("Add Folder…", action: addFolder)
            .disabled(workspace.registry.isReadOnly)
        if workspace.registry.isReadOnly {
            button.help(ProjectMutationOutcome.refusedReadOnly.message ?? "")
        } else {
            button
        }
    }

    /// Opens the project's settings sheet. Deliberately not read-only
    /// disabled: the sheet opens read-only and explains each section.
    @ViewBuilder
    private func projectSettingsButton(for project: ProjectRecord) -> some View {
        Button("Project Settings\u{2026}") {
            settingsModel = ProjectSettingsModel(
                projectID: project.id,
                projects: workspace.registry,
                services: services,
                rename: { workspace.renameProject(id: $0, to: $1) },
                changeFolder: { workspace.changeProjectFolder(id: $0, to: $1) }
            )
        }
    }

    @ViewBuilder
    private func deleteButton(for project: ProjectRecord) -> some View {
        let button = Button("Delete…", role: .destructive) {
            confirmingDeleteID = project.id
        }
        .disabled(workspace.registry.isReadOnly)
        if workspace.registry.isReadOnly {
            button.help(ProjectMutationOutcome.refusedReadOnly.message ?? "")
        } else {
            button
        }
    }
}
