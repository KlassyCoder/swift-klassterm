import SwiftUI

/// Settings > Messaging (Auto-Deliver Default Setting, plan step 6): the
/// global "Auto-Deliver Peer Messages When Idle" switch. Takes the
/// `MessageCenter` and a setter closure as plain parameters, never a
/// `PaneWorkspace` (Rule 1, SP-AD8); `FlightdeckApp` resolves both. The
/// setter closure is the one write route (SP-AD7): it runs the workspace's
/// schedule sweep, which a direct `MessageCenter` write would skip.
///
/// The switch reads `messages.autoDeliverWhenIdleDefault`, which reads
/// `revision`, so it re-renders when the default changes. In a read-only
/// database the write would be refused, so the switch is disabled with a
/// visible reason instead of offering a control that cannot move (the M6
/// shape).
struct PeerMessagingSettingsView: View {
    let messages: MessageCenter
    let setAutoDeliverDefault: (Bool) -> Void

    var body: some View {
        Form {
            Toggle("Auto-Deliver Peer Messages When Idle", isOn: Binding(
                get: { messages.autoDeliverWhenIdleDefault },
                set: { setAutoDeliverDefault($0) }
            ))
            .disabled(messages.isReadOnly)

            Text("Applies to every Claude pane that has not set its own choice in the sidebar's context menu, including panes already running. Codex and terminal panes never auto-deliver.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if messages.autoDeliverOverridesUnavailable {
                Text("Some panes' own auto-deliver choices could not be read. Those panes will not auto-deliver until you set their choice again from the sidebar or relaunch Flightdeck.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if messages.isReadOnly {
                Text("Messages cannot be saved right now; this setting cannot be changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
