import SwiftUI

/// The rail row's auto-deliver context-menu items (Inter-Session Messaging
/// Slice C, plus "Use Default" from the Auto-Deliver Default Setting): the
/// effective-value `Toggle`, and a "Use Default (On/Off)" button that
/// appears only while the pane holds its own choice (D3).
///
/// A separate view, not inline in `WorkstreamRailView`'s `.contextMenu`,
/// because `PaneActionSurfacesScanTests` forbids a hand-written `Button(`
/// in the block that renders `PaneActionMenuItems`. Takes no `windowID`
/// and reads no selection or per-window state (Rule 1): every call is a
/// method taking the pane id.
struct PeerAutoDeliverMenuItems: View {
    let workspace: PaneWorkspace
    let paneID: PaneID

    var body: some View {
        if workspace.autoDeliverPeerMessagesIsOffered(paneID: paneID) {
            Divider()
            Toggle("Auto-Deliver Peer Messages When Idle", isOn: Binding(
                get: { workspace.autoDeliverPeerMessages(paneID: paneID) },
                set: { workspace.setAutoDeliverPeerMessages(paneID: paneID, enabled: $0) }
            ))
            // "Use Default" exists only while the pane holds its own choice;
            // it clears it so the pane follows the global default.
            if !workspace.autoDeliverPeerMessagesFollowsDefault(paneID: paneID) {
                Button(workspace.autoDeliverPeerMessagesDefaultIsOn() ? "Use Default (On)" : "Use Default (Off)") {
                    workspace.followAutoDeliverDefault(paneID: paneID)
                }
            }
        }
    }
}
