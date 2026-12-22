import SwiftUI

/// The Codex tab of Settings: the app-wide network access default that Codex
/// panes set to Default follow. Changing it restarts nothing (D4); the count
/// shows how many running panes still use the previous value.
struct CodexSettingsView: View {
    let settings: CodexNetworkAccessSettings
    let affectedRunningPaneCount: () -> Int

    var body: some View {
        let count = affectedRunningPaneCount()
        Form {
            Picker("Sandbox Network Access", selection: Binding(
                get: { settings.currentDefault },
                set: { mode in
                    if let mode { _ = settings.setDefault(mode) }
                }
            )) {
                Text("Use Codex Settings").tag(Optional(CodexNetworkAccessMode.codexSettings))
                Text("On").tag(Optional(CodexNetworkAccessMode.on))
                Text("Off").tag(Optional(CodexNetworkAccessMode.off))
            }
            .disabled(settings.isReadOnly)
            Text("Default for Codex panes set to Default. Use Codex Settings passes nothing, so Codex's own configuration decides. On and Off also start those panes with --no-daemon.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("If Codex's shared background server still owns a pane's conversation, that pane's first resume can be blocked until it releases it.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("Applies to panes started or restarted after a change. \(count) running \(count == 1 ? "pane uses" : "panes use") the previous value.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("Applies only while Codex runs in its workspace-write sandbox. It has no effect in read-only mode, which Codex uses for folders you have not trusted, or in full-access mode, and Codex ignores it when your Codex configuration uses default_permissions.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if settings.storedDefaultIsUnreadable {
                Text("The saved default could not be read. Reopen this tab to try again.")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if settings.storedDefaultIsInvalid {
                Text("The saved default is not valid. Codex panes set to Default will not start until it is replaced.")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if settings.isReadOnly {
                Text("Settings cannot be saved right now; this setting cannot be changed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if settings.lastError == .persistenceFailed {
                Text("The default could not be saved. Try again.")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .padding()
        .onAppear { settings.reload() }
    }
}
