import Foundation

/// Hermes Agent Support: the Hermes session title KlassTerm uses as a
/// pane's resumable handle, built from the KlassTerm-minted UUID stored in
/// `pane.claudeSessionId`.
///
/// **The title is 62 characters and leaves room for Hermes's lineage
/// suffix.** Hermes resolves `-c T` by preferring the newest session titled
/// `T #...` (`resolve_session_by_title`, a `LIKE 'T #%'` match) over `T`
/// itself. After an in-pane branch that newest session is the branch the
/// pane was on, so a later resume continues it; that only works while
/// `T #N` still fits Hermes's 100-character title cap (`MAX_TITLE_LENGTH`).
/// The title must stay at or under 97 characters (65 for `T #2` at 62).
/// Re-check `MAX_TITLE_LENGTH`, `resolve_session_by_title` and
/// `next_title_in_lineage` on every Hermes upgrade.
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
