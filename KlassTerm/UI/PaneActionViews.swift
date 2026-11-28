import SwiftUI

/// Pane Actions slice 2, property SP-H4 ("one action model, two surfaces"):
/// `PaneActionButtons` (the compact header's icon row) and
/// `PaneActionMenuItems` (the rail row's context menu) both render
/// `workspace.paneActions(for:)` and act through
/// `workspace.performPaneAction(_:paneID:inWindow:)`. Neither hand-writes a
/// `Button("Duplicate")`/`Button("Open in Finder")` of its own -
/// `PaneActionSurfacesScanTests` guards that as source text.

/// The compact header's icon buttons: borderless, one per
/// `PaneAction`, each with an `.accessibilityLabel` and `.help` (CLAUDE.md's
/// cross-cutting rule for icon-only controls).
struct PaneActionButtons: View {
    let workspace: PaneWorkspace
    let paneID: PaneID
    let windowID: WindowID

    var body: some View {
        ForEach(workspace.paneActions(for: paneID), id: \.action) { item in
            Button {
                workspace.performPaneAction(item.action, paneID: paneID, inWindow: windowID)
            } label: {
                Image(systemName: item.action.systemImage)
            }
            .buttonStyle(.borderless)
            .disabled(!item.isEnabled)
            .accessibilityLabel(item.action.title)
            .help(item.disabledReason ?? item.action.title)
        }
    }
}

/// The rail row's context menu: section 4.2's order - Duplicate, Open in
/// Finder, a divider, then Restart, Close (slice 3 inserts Open in Terminal
/// after Open in Finder, before the divider). Falsifier M10: the grouping
/// itself lives in `PaneAction.menuGroups(_:)`, a pure function pinned by
/// its own tests - this view renders through it and names no action case
/// itself, so the order cannot be silently redefined here.
struct PaneActionMenuItems: View {
    let workspace: PaneWorkspace
    let paneID: PaneID
    let windowID: WindowID

    var body: some View {
        let groups = PaneAction.menuGroups(workspace.paneActions(for: paneID))
        // Identified by its first item's action, not a positional offset -
        // a group's identity should not depend on where it sits.
        ForEach(Array(groups.enumerated()), id: \.element.first?.action) { index, group in
            if index > 0 {
                Divider()
            }
            ForEach(group, id: \.action) { item in
                menuButton(item)
            }
        }
    }

    @ViewBuilder
    private func menuButton(_ item: PaneActionItem) -> some View {
        Button(item.action.title, systemImage: item.action.systemImage) {
            workspace.performPaneAction(item.action, paneID: paneID, inWindow: windowID)
        }
        .disabled(!item.isEnabled)
    }
}
