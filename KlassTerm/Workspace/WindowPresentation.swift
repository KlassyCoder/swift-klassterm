import Foundation

/// P5.3 Amendment 2 (A2-1): the presentation state ONE window owns - which
/// sheets it is showing and which workstream its project chooser targets.
/// A plain `Equatable` value with every field defaulted, no methods and no
/// reference identity: the map `WindowRegistry.presentationByWindow` holds
/// one of these per open window, and `PaneWorkspace.presentation(inWindow:)`
/// hands back a default-constructed value for an id that never adopted or
/// has closed (row A2-R18), never an Optional and never a crash.
///
/// **Why a value in a map, not an `@Observable` box per window**: N
/// reference objects would have to be kept in step with `openWindowIDs`,
/// which is the bug class this slice has already produced twice (A2-1
/// point 1).
///
/// **Every stored property here is the LEFT side of the A2-P3 twin scan**
/// (`WindowPresentationTwinScanTests`): `PaneWorkspace` must declare no
/// type-level `var` of any of these names, because a global twin is exactly
/// the "one flag, N windows" shape defects D1/D3 and the two latent
/// instances all had. Adding a field here is what makes the scan guard it.
///
/// `nonisolated`, like `WindowID`: under `SWIFT_DEFAULT_ACTOR_ISOLATION =
/// MainActor` a plain struct would otherwise be pulled onto the main actor
/// and become unusable as a default argument or a `Sendable` value.
nonisolated struct WindowPresentation: Equatable, Sendable {
    /// Drives this window's `ProjectChooserSheet` presentation.
    var isProjectChooserPresented = false

    /// Which workstream this window's `ProjectChooserSheet` should
    /// pre-select. Set by the rail's "New Pane in Workstream..." immediately
    /// before the flag above; every OTHER presenting path ("New Pane...",
    /// the empty-state button) clears it to `nil` first, so a stale target
    /// never survives into an unrelated open.
    var projectChooserTargetWorkstreamID: WorkstreamID? = nil

    /// Drives this window's `NewWorktreeSheet` presentation.
    var isNewWorktreeSheetPresented = false

    /// Workstream Close and Project Manager, slice B (SP-8, rows B1-B4):
    /// which workstream this window's `NewWorktreeSheet` should pre-select.
    /// Set by a workstream header's "New Worktree Pane…" immediately before
    /// the flag above; the Pane-menu path (formerly Panes, split at slice E,
    /// 2026-09-23/24) clears it to `nil` first, so a stale target never
    /// survives into an unrelated open.
    var newWorktreeSheetTargetWorkstreamID: WorkstreamID? = nil

    /// Drives this window's `WorktreesSheet` presentation.
    var isWorktreesSheetPresented = false

    /// Pane Actions slice 2: the dismissible notice a failed pane action
    /// (Open in Finder on a missing folder, a Finder refusal, an action on
    /// a pane that has closed) posts in the window it was performed in.
    var paneActionNotice: String? = nil
}
