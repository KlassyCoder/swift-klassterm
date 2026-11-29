import SwiftUI

struct SessionMCPServersEditorSheet: View {
    private struct PendingRestart {
        let target: SessionMCPEditTarget
        let draft: SessionMCPSelectionDraft
    }

    let workspace: PaneWorkspace
    let target: SessionMCPEditTarget
    let displayName: String

    @Environment(\.dismiss) private var dismiss
    @State private var draft: SessionMCPSelectionDraft
    @State private var choices: [SessionMCPServerChoice]
    @State private var catalogUnavailable: Bool
    @State private var pendingRestart: PendingRestart?
    @State private var hideRestartWarning = false
    @State private var error: PaneMCPSelectionError?

    init(workspace: PaneWorkspace, target: SessionMCPEditTarget, displayName: String) {
        self.workspace = workspace
        self.target = target
        self.displayName = displayName
        _draft = State(initialValue: workspace.sessionMCPSelectionDraft(for: target))
        _choices = State(initialValue: workspace.sessionMCPServerChoices(for: target))
        _catalogUnavailable = State(initialValue: workspace.sessionMCPCatalogIsUnavailable())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("MCP Servers").font(.headline)
            Text(displayName)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(displayName)

            if let pendingRestart {
                restartConfirmation(pendingRestart)
            } else {
                editor
            }
        }
        .padding(24)
        .frame(width: 500)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            SessionMCPServerChecklist(choices: choices, draft: $draft, catalogUnavailable: catalogUnavailable)

            if let error {
                Text(error.message)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                if error == .staleDraft || error == .catalogUnavailable {
                    Button("Reload MCP Servers") {
                        draft = workspace.sessionMCPSelectionDraft(for: target)
                        refreshChoices()
                    }
                }
            }

            HStack {
                Button("Use Inherited Servers") {
                    draft = workspace.sessionMCPInheritedDraft(for: target)
                    refreshChoices()
                }
                .disabled(draft.selection == .inherited)
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    let requestTarget = workspace.sessionMCPSaveTarget(forRequest: target)
                    save(target: requestTarget, draft: draft, authorization: .request)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func restartConfirmation(_ pending: PendingRestart) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Restart this session?").font(.headline)
            Text("Saving will restart the session to apply its MCP servers.")
            Toggle("Hide this message", isOn: $hideRestartWarning)
                .toggleStyle(.checkbox)

            HStack {
                Spacer()
                Button("Cancel") {
                    pendingRestart = nil
                    hideRestartWarning = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Save and Restart") {
                    save(target: pending.target, draft: pending.draft, authorization: .confirmed(hideWarning: hideRestartWarning))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func refreshChoices() {
        choices = workspace.sessionMCPServerChoices(for: target)
        catalogUnavailable = workspace.sessionMCPCatalogIsUnavailable()
        error = nil
    }

    private func save(
        target: SessionMCPEditTarget, draft: SessionMCPSelectionDraft, authorization: SessionMCPRestartAuthorization
    ) {
        switch workspace.applySessionMCPSelection(target, draft: draft, authorization: authorization) {
        case .success(.confirmationRequired):
            pendingRestart = PendingRestart(target: target, draft: draft)
            hideRestartWarning = false
            error = nil
        case .success(.savedForNextStart):
            workspace.setSessionMCPEditorNotice(inWindow: target.windowID, to: "MCP servers saved for the next session start.")
            dismiss()
        case .success(.unchanged), .success(.restartRequested):
            dismiss()
        case .failure(let failure):
            pendingRestart = nil
            hideRestartWarning = false
            error = failure
        }
    }
}

struct SessionMCPServerChecklist: View {
    let choices: [SessionMCPServerChoice]
    @Binding var draft: SessionMCPSelectionDraft
    let catalogUnavailable: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if catalogUnavailable {
                Text(PaneMCPSelectionError.catalogUnavailable.message).foregroundStyle(.red)
            } else if choices.isEmpty {
                Text("No KlassTerm MCP servers are available.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(choices) { choice in
                            choiceToggle(choice)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 144)
            }

            if draft.selection == .inherited {
                Text("Uses inherited KlassTerm servers.").foregroundStyle(.secondary)
            } else {
                Text("This pane uses only the KlassTerm servers checked here.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func choiceToggle(_ choice: SessionMCPServerChoice) -> some View {
        let isChecked = draft.checkedIDs.contains(choice.id)
        return Toggle(isOn: Binding(
            get: { draft.checkedIDs.contains(choice.id) },
            set: { draft.setSelected($0, choice: choice) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(choice.name)
                HStack(spacing: 6) {
                    Text(choice.scopeLabel)
                    if !choice.isEligible {
                        Text("Disabled")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let definitionIDLabel = choice.definitionIDLabel {
                    Text(verbatim: definitionIDLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!choice.isEligible && !isChecked)
        .accessibilityLabel(Text(verbatim: choice.accessibilityName))
    }
}
