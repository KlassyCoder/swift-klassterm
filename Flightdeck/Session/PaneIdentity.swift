import Foundation

/// A pane's identity: Rule 4, "pane identity pins to (folder, branch), never
/// to a Claude Code session id." Session ids change on resume and after
/// compaction, so a workstream keyed on one falls apart inside a day - the
/// session id is recorded as a *property* of a pane (P2's job), never as
/// its key.
///
/// `branch` stays `nil` throughout this slice (deferred to P4's worktree
/// lifecycle work); `folderPath` alone identifies the one pane P1 creates.
struct PaneIdentity: Hashable, Sendable {
    /// Canonicalised via `URL(fileURLWithPath:).standardizedFileURL.path`,
    /// never a raw string. Comparison (via `Hashable`/`Equatable`, both
    /// synthesized from this canonical form) works on the resulting path,
    /// never on string prefixes or `split(separator:)` - a component-wise
    /// canonical form is what the cross-cutting path-guard rule requires,
    /// and what makes `/a/b` and `/a/b/` and `/a/./b` and `/a/c/../b`
    /// compare equal.
    let folderPath: String
    let branch: String?

    init(folderPath: String, branch: String? = nil) {
        self.folderPath = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        self.branch = branch
    }
}
