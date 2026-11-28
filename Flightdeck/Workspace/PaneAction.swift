import Foundation

/// Pane Actions slice 2: the one action model both pane surfaces (the
/// compact header's buttons and the rail row's context menu) render, and
/// the Pane menu performs through `commandTargetPane`. Slice 3 inserts
/// `openTerminalHere` after `openInFinder`.
///
/// (Pane menu, not "Panes": Workstream Close and Project Manager slice E,
/// 2026-09-23/24, split the old single "Panes" `CommandMenu` into three -
/// `Go`, `Pane`, and `Workstream`.)
///
/// Section 5.2's literals: title and SF Symbol name per action.
nonisolated enum PaneAction: String, CaseIterable, Identifiable, Sendable {
    /// Slice 3: `openTerminalHere` sits directly after `openInFinder`,
    /// section 5.2's decided menu order.
    case duplicate, openInFinder, openTerminalHere, restart, close

    var id: String { rawValue }

    var title: String {
        switch self {
        case .duplicate: return "Duplicate"
        case .openInFinder: return "Open in Finder"
        case .openTerminalHere: return "Open in Terminal"
        case .restart: return "Restart"
        case .close: return "Close"
        }
    }

    /// Falsifier M10: the context menu's groups, in order, with a divider
    /// between consecutive groups. Section 4.2: Duplicate and Open in
    /// Finder, then Restart and Close. Partitions by this FIXED order, not
    /// by `items`' own order, and each item's `isEnabled`/`disabledReason`
    /// travels with it unchanged, since a group is built by looking the
    /// action up in `items`, never by reconstructing a fresh
    /// `PaneActionItem`. An empty group (an action `items` does not
    /// contain) is omitted, so a menu missing a whole group draws no
    /// stray leading/trailing divider. `PaneActionMenuItems` renders
    /// through this and holds no partition of its own.
    static func menuGroups(_ items: [PaneActionItem]) -> [[PaneActionItem]] {
        let partition: [[PaneAction]] = [[.duplicate, .openInFinder, .openTerminalHere], [.restart, .close]]
        return partition.compactMap { actions in
            let group = actions.compactMap { action in items.first(where: { $0.action == action }) }
            return group.isEmpty ? nil : group
        }
    }

    var systemImage: String {
        switch self {
        case .duplicate: return "plus.square.on.square"
        case .openInFinder: return "folder"
        case .openTerminalHere: return "terminal"
        case .restart: return "arrow.clockwise"
        case .close: return "xmark"
        }
    }
}

/// One entry a pane surface renders for `PaneWorkspace.paneActions(for:)`.
nonisolated struct PaneActionItem: Equatable, Sendable {
    let action: PaneAction
    let isEnabled: Bool
    let disabledReason: String?
}

/// What `PaneWorkspace.performPaneAction(_:paneID:inWindow:)` did.
nonisolated enum PaneActionOutcome: Equatable, Sendable {
    case duplicated(PaneID), revealedInFinder, openedTerminal(PaneID), restarted, closeRequested
    case refusedPaneGone, refusedFolderMissing(String), revealFailed(String)
    case refusedUnsupportedForPaneKind
    /// Review finding 1: a duplicate whose new pane could not be saved
    /// (`openPane`'s F2 guard tore it down), naming the reason.
    case duplicateFailed(String)
    /// Slice 3: a terminal pane whose new row could not be saved (the same
    /// `openPane` F2 guard `duplicateFailed` above covers), naming the
    /// reason.
    case openTerminalFailed(String)
}
