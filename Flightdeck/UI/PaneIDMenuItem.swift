import AppKit
import SwiftUI

/// The rail row's context menu shows the tail of the addressable pane's
/// ID. Clicking it copies the full UUID used by `list_sessions`.
/// Kept separate from the shared pane menu items so the rail can render
/// the copy action alongside them.
struct PaneIDMenuItem: View {
    let workspace: PaneWorkspace
    let paneID: PaneID

    var body: some View {
        if workspace.peerEndpoint(for: paneID)?.isAddressable == true {
            Divider()
            Button(Self.menuTitle(for: paneID)) {
                Self.copyPaneID(paneID, to: .general)
            }
        }
    }

    static func copyPaneID(_ id: PaneID, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.writeObjects([id.rawValue.uuidString as NSString])
    }

    /// "Pane ID " + U+2026 + the id's final UUID group (the last 12
    /// characters of `uuidString`).
    nonisolated static func menuTitle(for id: PaneID) -> String {
        "Pane ID \u{2026}" + String(id.rawValue.uuidString.suffix(12))
    }
}
