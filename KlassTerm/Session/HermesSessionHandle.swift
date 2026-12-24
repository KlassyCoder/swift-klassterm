import Foundation

/// Hermes Agent Support: the Hermes session title KlassTerm uses as a
/// pane's resumable handle, built from the KlassTerm-minted UUID stored in
/// `pane.claudeSessionId`.
///
/// **The title is 62 characters and leaves room for Hermes's lineage
/// suffix.** Hermes resolves `-c T` by preferring the newest session titled
/// `T #...` (`resolve_session_by_title`, a `LIKE 'T #%'` match) over `T`
/// itself. After an unnamed in-pane branch that newest session is normally
/// the branch the pane is on, so a later resume continues it (going back to
/// an older branch with `/resume` is not followed); that only works while
/// `T #N` still fits Hermes's 100-character title cap (`MAX_TITLE_LENGTH`).
/// The title must stay at or under 97 characters (65 for `T #2` at 62).
/// Re-check `MAX_TITLE_LENGTH`, `resolve_session_by_title` and
/// `next_title_in_lineage` on every Hermes upgrade.
///
/// **The handle is a best-effort pointer, not an exact one.** "Newest"
/// means newest by Hermes's `started_at`, which is not always the branch
/// the pane was last on: compression of an older branch can give it a
/// newer `started_at` than a later branch, a failed `/branch` can leave a
/// `T #N` behind, and an imported or repaired store can carry a numbered
/// copy. Any of these can send a resume to a different member of the
/// lineage than the one the user closed.
///
/// Lowercase UUID, ASCII only, single spaces: Hermes's exact match is
/// case-sensitive and its sanitizer collapses whitespace and strips
/// controls, any of which would change the stored title.
nonisolated enum HermesSessionHandle {
    static let titlePrefix = "KlassTerm "

    static let titleSuffix = " - do not rename"

    static func title(for handle: UUID) -> String {
        titlePrefix + handle.uuidString.lowercased() + titleSuffix
    }
}
