import Foundation

/// Workstream Close slice C (plan section 5.3, row C21): one entry of a
/// window's toolbar "Open Workstream" menu, built by
/// `PaneWorkspace.reopenableWorkstreams(inWindow:)`.
///
/// Its own file rather than inside `PaneWorkspace.swift` (the plan's
/// location): a top-level type's four-space-indented `let`s there would be
/// read as `PaneWorkspace` members by `PaneWorkspaceMemberLivenessScanTests`.
struct ReopenableWorkstream: Identifiable, Equatable {
    enum Placement: Equatable {
        case closed
        case notShown
        case otherWindow(label: String)
    }

    let id: WorkstreamID
    let title: String
    let placement: Placement

    /// Amendment 4 finding 3: the toolbar menu's item text, naming the
    /// placement - "B (closed)", "C (not shown)", "D (move from Window 2)" -
    /// so choosing an item that moves it out of another window is never a
    /// surprise.
    var menuTitle: String {
        switch placement {
        case .closed:
            return "\(title) (closed)"
        case .notShown:
            return "\(title) (not shown)"
        case .otherWindow(let label):
            return "\(title) (move from \(label))"
        }
    }
}
