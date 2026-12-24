import Foundation

/// Hermes Agent Support: the Hermes session title KlassTerm uses as a
/// pane's resumable handle, built from the KlassTerm-minted UUID stored in
/// `pane.claudeSessionId`.
///
/// **The title is exactly 100 characters on purpose.** Hermes resolves
/// `-c T` by preferring the newest session titled `T #...` over `T` itself
/// (`resolve_session_by_title`, a `LIKE 'T #%'` match), and refuses to store
/// any title longer than 100 characters after sanitizing
/// (`MAX_TITLE_LENGTH`). A 100-character title leaves no room for a
/// `T #...` sibling, so a resume can attach only to the session titled
/// exactly `T`. Shortening the suffix re-opens the wrong-session path;
/// lengthening it past 100 makes every fresh create fail. Re-check
/// `MAX_TITLE_LENGTH` and `resolve_session_by_title` on every Hermes
/// upgrade.
///
/// Lowercase UUID, ASCII only, single spaces: Hermes's exact match is
/// case-sensitive and its sanitizer collapses whitespace and strips
/// controls, any of which would change the stored title.
nonisolated enum HermesSessionHandle {
    static let titlePrefix = "KlassTerm "

    static let titleSuffix = " - resume handle of a KlassTerm pane; do not rename it"

    static func title(for handle: UUID) -> String {
        titlePrefix + handle.uuidString.lowercased() + titleSuffix
    }
}
