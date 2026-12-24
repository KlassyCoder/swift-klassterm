import SwiftUI

/// Project Settings Modal (plan step 12): one project's settings in one
/// sheet, four tabs - General (name, folder), Environment (this project's
/// variables), Display (this project's display profile) and MCP Servers
/// (which servers apply to this project).
///
/// **Takes a model, never the app's pane store (Rule 1, SP9).** Everything
/// it reads or writes goes through `ProjectSettingsModel`, whose services
/// are built in `KlassTermApp.swift`. The model's scope is the project's
/// own id, so a deleted project can never fall back to global (SP1): the
/// modal then shows only the not-found notice and Done.
///
/// **The footer is a sibling of the tab body, never inside a `ScrollView`.**
/// Done commits a pending valid name first and stays open on a refused one.
/// With a pending name, Discard Name Change is the cancel action (Esc): it
/// discards only that draft and closes. Otherwise Done is the cancel action.
///
/// Every control a read-only section disables explains itself with a
/// conditional `.help` (`.help("")` would install an empty tooltip). Every
/// text field has a visible adjacent label plus an explicit
/// `.accessibilityLabel`. Native selector geometry and navigation have rendered
/// coverage; keyboard, VoiceOver and sheet flows retain manual acceptance rows.
struct ProjectSettingsView: View {
    @Bindable var model: ProjectSettingsModel

    private enum ProjectSettingsSection: Hashable {
        case general, environment, display, mcpServers
    }

    @State private var selectedSection = ProjectSettingsSection.general

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    /// Written before `openSettings()` so Settings opens on MCP Servers.
    @AppStorage(SettingsTab.storageKey) private var storedTab = SettingsTab.environment.rawValue

    private static let generalReadOnlyReason = "KlassTerm's database is read-only; projects cannot be changed right now."
    private static let displayReadOnlyReason = "Display profiles cannot be changed while the database is read-only."

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.project?.displayName ?? "Project deleted")
                .font(.headline)
                .padding()

            Divider()

            if model.isProjectDeleted {
                Text(ProjectMutationOutcome.refusedNotFound.message ?? "")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Read once per body, never per row.
                let rows = model.mcpRows
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Section:")
                        Picker("Project settings section", selection: $selectedSection) {
                            Text("General").tag(ProjectSettingsSection.general)
                            Text("Environment").tag(ProjectSettingsSection.environment)
                            Text("Display").tag(ProjectSettingsSection.display)
                            Text("MCP Servers").tag(ProjectSettingsSection.mcpServers)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel("Project settings section")
                        .frame(maxWidth: .infinity)
                    }

                    // Keep editor-owned drafts mounted while selection changes.
                    // The overlay leaves the available height to the sheet.
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .overlay(alignment: .topLeading) {
                            ZStack(alignment: .topLeading) {
                                generalTab
                                    .opacity(selectedSection == .general ? 1 : 0)
                                    .allowsHitTesting(selectedSection == .general)
                                    .disabled(selectedSection != .general)
                                    .accessibilityHidden(selectedSection != .general)
                                environmentTab
                                    .opacity(selectedSection == .environment ? 1 : 0)
                                    .allowsHitTesting(selectedSection == .environment)
                                    .disabled(selectedSection != .environment)
                                    .accessibilityHidden(selectedSection != .environment)
                                displayTab
                                    .opacity(selectedSection == .display ? 1 : 0)
                                    .allowsHitTesting(selectedSection == .display)
                                    .disabled(selectedSection != .display)
                                    .accessibilityHidden(selectedSection != .display)
                                mcpTab(rows)
                                    .opacity(selectedSection == .mcpServers ? 1 : 0)
                                    .allowsHitTesting(selectedSection == .mcpServers)
                                    .disabled(selectedSection != .mcpServers)
                                    .accessibilityHidden(selectedSection != .mcpServers)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                }
                .padding()
            }

            Divider()

            HStack {
                Spacer()
                if model.hasUnsavedName {
                    Button("Discard Name Change") {
                        model.discardNameDraft()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button("Done") {
                        if model.finish() { dismiss() }
                    }
                } else {
                    Button("Done") {
                        if model.finish() { dismiss() }
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding()
        }
        .frame(minWidth: 640, minHeight: 560)
    }

    // MARK: - General

    private var generalTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Name:")
                    let nameField = TextField("", text: $model.nameDraft)
                        .accessibilityLabel("Project name")
                        .onSubmit { model.commitName() }
                        .disabled(model.isGeneralReadOnly)
                    if model.isGeneralReadOnly {
                        nameField.help(Self.generalReadOnlyReason)
                    } else {
                        nameField
                    }
                    let saveButton = Button("Save") { model.commitName() }
                        .disabled(!model.hasUnsavedName || model.isGeneralReadOnly)
                    if model.isGeneralReadOnly {
                        saveButton.help(Self.generalReadOnlyReason)
                    } else {
                        saveButton
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Folder:")
                    Text(model.project?.folderPath ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if model.isFolderMissing {
                        Text("Folder is missing. Choose Change Folder to point this project at a folder that exists.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    let changeFolderButton = Button("Change Folder\u{2026}") {
                        if let path = FolderPicker.chooseFolder() {
                            model.changeFolder(to: path)
                        }
                    }
                    .disabled(model.isGeneralReadOnly)
                    if model.isGeneralReadOnly {
                        changeFolderButton.help(Self.generalReadOnlyReason)
                    } else {
                        changeFolderButton
                    }
                    Text("Existing panes keep their folders; new panes open in the new folder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let message = model.generalMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Environment

    private var environmentTab: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.globalVariablesNote(count: model.globalVariableCount))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding([.horizontal, .top])
            Text("Project variables override global ones with the same name.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
            EnvironmentScopeEditor(
                environment: model.environmentRegistry,
                scope: .project(model.projectID),
                affectedRunningPaneCount: { _, name in model.affectedRunningPaneCount(variableName: name) },
                add: { model.addVariable(name: $0, value: $1, isSecure: $2) }
            )
        }
    }

    /// Hermes Agent Support review round 2, row 21: the global-variables
    /// note for `count` global variables, which must not claim they reach
    /// every pane of the project (Hermes Agent panes receive none).
    static func globalVariablesNote(count: Int) -> String {
        count == 1
            ? "1 global variable also applies to this project's Claude Code, Codex and Terminal panes; Hermes Agent panes do not receive it."
            : "\(count) global variables also apply to this project's Claude Code, Codex and Terminal panes; Hermes Agent panes do not receive them."
    }

    // MARK: - Display

    private var displayTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Display profile:")
                let profilePicker = Picker("", selection: Binding(
                    get: { model.assignedDisplayProfileID },
                    set: { model.setDisplayProfile($0) }
                )) {
                    Text(model.defaultDisplayProfileLabel).tag(DisplayProfileID?.none)
                    ForEach(model.displayProfileChoices) { profile in
                        Text(profile.name).tag(Optional(profile.id))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Display profile")
                .disabled(model.isDisplayReadOnly)
                if model.isDisplayReadOnly {
                    profilePicker.help(Self.displayReadOnlyReason)
                } else {
                    profilePicker
                }
            }
            Text("Applies to this project's open panes now. A window's own profile, chosen from the Aa menu in its header, beats this.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let message = model.displayMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - MCP servers

    private func mcpTab(_ rows: [ProjectMCPServerRow]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.mcpStatusMessages, id: \.self) { line in
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if rows.isEmpty {
                    Text("No MCP servers are defined. Add one in Settings > MCP Servers.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    if row.kind == .projects {
                        Toggle(isOn: Binding(
                            get: { row.isAssigned },
                            set: { model.setMCPServer(row.id, assigned: $0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name)
                                Text(row.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(!row.canToggle)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.kind == .global ? "\(row.name) (Always on)" : row.name)
                            Text(row.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let message = model.mcpMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Open MCP Servers Settings\u{2026}") {
                    storedTab = SettingsTab.mcpServers.rawValue
                    openSettings()
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
