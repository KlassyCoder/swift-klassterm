import SwiftUI

/// Which variables an `EnvironmentScopeEditor` edits. Project Settings Modal
/// plan step 11: the scope is a value the caller chooses, never one the
/// editor resolves, so a deleted project can never fall back to global
/// (SP1) and Settings never edits a project's variables (SP10).
nonisolated enum EnvironmentEditScope: Equatable, Sendable {
    case global
    case project(UUID)

    /// `nil` is global.
    var projectID: UUID? {
        switch self {
        case .global: return nil
        case .project(let id): return id
        }
    }
}

/// Global environment variables (plan section 4.4). Reachable from
/// `SettingsView`'s Environment tab. Project variables are edited in the
/// Projects window's Project Settings modal (Project Settings Modal plan
/// step 11), through the same `EnvironmentScopeEditor`.
///
/// **No `PaneWorkspace` reference, by design** (matching `SettingsView`'s own
/// header comment): `WindowScopedSelectionSourceScanTests` scans every file
/// under `UI/` for a `workspace.<property>` read outside its reviewed
/// roster, and `environment` is deliberately not on that roster. `SettingsView`
/// resolves `environment`/`affectedRunningPaneCount` from
/// `appDelegate.workspace` in `KlassTermApp` (not scanned) and hands them
/// down as plain parameters, so this file's source never contains the
/// token `workspace.` at all.
///
/// Every `TextField`/`SecureField` here has a visible adjacent label plus
/// an explicit `.accessibilityLabel` (CLAUDE.md's cross-cutting rule) since
/// every field in this editor hides its own label to keep the row compact.
struct EnvironmentSettingsView: View {
    let environment: EnvironmentRegistry
    /// The override-aware running-pane count for a scope and an optional
    /// variable name, resolved by the caller against its own live pane list.
    let affectedRunningPaneCount: (UUID?, String?) -> Int

    @Environment(\.openWindow) private var openWindow

    /// Hermes Agent Support Amendment 2 (D11, step 13): the settings intro,
    /// which must not claim the variables reach every pane (Hermes Agent
    /// panes never receive them). TEST-FIRST STUB (batch B6): a sentinel,
    /// and the view still renders its inline literal until I5.
    static let introText = "STUB"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("These variables apply to every pane. A project's own variables are set in its Project Settings, in the Projects window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Manage Projects\u{2026}") { openWindow(id: "projects") }
            }
            .padding([.horizontal, .top])
            EnvironmentScopeEditor(
                environment: environment,
                scope: .global,
                affectedRunningPaneCount: affectedRunningPaneCount,
                add: { environment.add(name: $0, value: $1, isSecure: $2, projectID: nil) }
            )
        }
    }
}

/// The variable table, add row, Keychain check and footer for ONE scope,
/// shared by Settings (global) and the Project Settings modal (one
/// project). Adds go through the `add` closure the caller supplies, so this
/// view never computes a scope for a write.
struct EnvironmentScopeEditor: View {
    let environment: EnvironmentRegistry
    let scope: EnvironmentEditScope
    let affectedRunningPaneCount: (UUID?, String?) -> Int
    let add: (String, String, Bool) -> UserEnvironment.Refusal?

    @State private var newName = ""
    @State private var newValue = ""
    @State private var newIsSecure = false
    @State private var refusalMessage: String?
    @State private var keychainCheckResults: [(name: String, message: String)] = []

    private var scopedVariables: [EnvironmentVariableRecord] {
        environment.variables
            .filter { $0.projectId == scope.projectID }
            .sorted { $0.name < $1.name }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let loadFailure = environment.loadFailure {
                Text(loadFailure)
                    .foregroundStyle(.red)
            }
            if environment.isReadOnly {
                Text("Environment variables are read-only right now; edits are refused.")
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            List {
                ForEach(scopedVariables) { record in
                    EnvironmentVariableRowView(
                        record: record,
                        environment: environment,
                        affectedRunningPaneCount: affectedRunningPaneCount,
                        onRefusal: { refusalMessage = $0 }
                    )
                }
            }
            .frame(minHeight: 160)

            addRow

            if let refusalMessage {
                Text(refusalMessage)
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            HStack {
                // Review UI finding: Check Keychain Access is a READ, not an
                // edit - it must stay enabled when the registry is
                // read-only, the same way `resolvedEntries` still applies
                // stored rows read-only (row V24).
                Button("Check Keychain Access") {
                    keychainCheckResults = environment.checkKeychainAccess(scope: scope.projectID)
                }
                Spacer()
            }
            ForEach(keychainCheckResults, id: \.name) { result in
                Text("\(result.name): \(result.message)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(footerText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        // Review UI finding: a previous scope's Keychain check results
        // must not linger and read as if they described another scope.
        .onChange(of: scope) {
            keychainCheckResults = []
        }
    }

    private var footerText: String {
        let name = newName.isEmpty ? nil : newName
        let count = affectedRunningPaneCount(scope.projectID, name)
        return "Applies to panes started or restarted after a change. \(count) running \(count == 1 ? "pane uses" : "panes use") the previous values."
    }

    private var addRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Name").font(.caption).foregroundStyle(.secondary)
                    TextField("Name", text: $newName)
                        .accessibilityLabel("New variable name")
                }
                VStack(alignment: .leading) {
                    Text("Value").font(.caption).foregroundStyle(.secondary)
                    // Review UI finding: a secure add must never be typed
                    // into a plain, visible `TextField`.
                    if newIsSecure {
                        SecureField("Value", text: $newValue)
                            .accessibilityLabel("New variable value")
                    } else {
                        TextField("Value", text: $newValue)
                            .accessibilityLabel("New variable value")
                    }
                }
                Toggle("Secure", isOn: $newIsSecure)
                Button("Add") { addVariable() }
                    .disabled(newName.isEmpty || environment.isReadOnly)
            }
            if newIsSecure {
                Text("Secure keeps the value out of KlassTerm's database. Panes still receive it in their environment, where the CLI and its tools can read it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let warning = UserEnvironment.warning(for: newName) {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func addVariable() {
        let refusal = add(newName, newValue, newIsSecure)
        refusalMessage = refusal.map(describeRefusal)
        if refusal == nil {
            newName = ""
            newValue = ""
            newIsSecure = false
        } else if newIsSecure {
            // Review UI finding: a failed secure add must not leave the
            // typed secret sitting in the field any longer than it has to.
            newValue = ""
        }
    }
}

/// One editable row: name, value, secure toggle, and delete - a dedicated
/// `View` struct (not a closure built inline in a `ForEach`) so its
/// `@State` scratch text actually persists across re-renders the way a
/// closure-local `@State` cannot.
private struct EnvironmentVariableRowView: View {
    let record: EnvironmentVariableRecord
    let environment: EnvironmentRegistry
    let affectedRunningPaneCount: (UUID?, String?) -> Int
    let onRefusal: (String?) -> Void

    /// Never seeded from `record.value` for a secure row (the plan's
    /// "the value is never displayed back; typing replaces it") - starts
    /// empty and is cleared again after every commit.
    @State private var editingValue: String = ""

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text("Name").font(.caption).foregroundStyle(.secondary)
                Text(record.name)
            }
            VStack(alignment: .leading) {
                Text("Value").font(.caption).foregroundStyle(.secondary)
                valueField
            }
            Toggle("Secure", isOn: Binding(
                get: { record.isSecure },
                set: { setSecure($0) }
            ))
            .accessibilityLabel("Secure")

            Text("\(affectedRunningPaneCount(record.projectId, record.name)) running")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let warning = UserEnvironment.warning(for: record.name) {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            if let reason = environment.notAppliedReason(for: record.id) {
                Text(reason).font(.caption).foregroundStyle(.red)
            }

            Button(role: .destructive) {
                deleteVariable()
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("Delete \(record.name)")
            .disabled(environment.isReadOnly)
        }
        .onAppear {
            if !record.isSecure {
                editingValue = record.value ?? ""
            }
        }
        // Review UI finding: toggling Secure must reset the scratch field -
        // otherwise a `SecureField` can start holding a stored secret it
        // never should have shown, and a `TextField` that just became plain
        // could commit an empty value it never actually displayed.
        .onChange(of: record.isSecure) { _, isSecure in
            editingValue = isSecure ? "" : (record.value ?? "")
        }
    }

    @ViewBuilder
    private var valueField: some View {
        if record.isSecure {
            SecureField("Value", text: $editingValue, prompt: Text("Stored in Keychain"))
                .accessibilityLabel("Value")
                .onSubmit { commitValue() }
        } else {
            TextField("Value", text: $editingValue)
                .accessibilityLabel("Value")
                .onSubmit { commitValue() }
        }
    }

    private func commitValue() {
        guard !editingValue.isEmpty || !record.isSecure else { return }
        let refusal = environment.update(id: record.id, name: nil, value: editingValue)
        onRefusal(refusal.map(describeRefusal))
        if record.isSecure, refusal == nil {
            editingValue = ""
        }
    }

    private func setSecure(_ isSecure: Bool) {
        let result = environment.setSecure(id: record.id, isSecure)
        if case .failure = result {
            onRefusal("Could not change \"Secure\" for \(record.name).")
        } else {
            onRefusal(nil)
        }
    }

    /// Review UI finding: `delete(id:)` is fire-and-forget (a failed item
    /// delete is left for the sweep, row V20), so the only way this view can
    /// tell a delete did not go through is to check whether the row still
    /// exists afterward.
    private func deleteVariable() {
        environment.delete(id: record.id)
        if environment.variables.contains(where: { $0.id == record.id }) {
            onRefusal("Could not delete \(record.name).")
        } else {
            onRefusal(nil)
        }
    }
}

/// The plan's section 4.4 inline text for a refusal, shared by the add row
/// and every edit row.
private func describeRefusal(_ refusal: UserEnvironment.Refusal) -> String {
    switch refusal {
    case .invalidName:
        return "Names must start with a letter or underscore and contain only letters, digits and underscores."
    case .reserved(let reason):
        return "That name is reserved: \(reason)"
    case .valueContainsNUL:
        return "Values cannot contain a NUL byte."
    case .valueTooLarge(let cap):
        return "That value is over the \(cap)-byte limit."
    case .totalTooLarge(let remaining):
        return "That would put this scope's panes over the total limit; \(remaining) bytes remain."
    case .duplicateInScope:
        return "That name is already used in this scope."
    case .readOnly:
        return "Environment variables are read-only right now."
    case .saveFailed(let reason):
        return "Could not save: \(reason)."
    }
}
