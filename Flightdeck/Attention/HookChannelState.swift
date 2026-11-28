import Foundation

/// Whether a pane's hook channel is actually delivering anything - P3 plan
/// section 1.3's handshake mechanism. Rule 2 forbids screen-scraping, so a
/// silently-broken hook channel would otherwise be indistinguishable from a
/// quiet session; this state is what makes the difference visible on the
/// row instead.
///
/// `nonisolated`, `Equatable`, `Sendable`: pure data, read by
/// `PaneRowView`/`ConsoleRootView` and written only by `PaneSession`.
nonisolated enum HookChannelState: Equatable, Sendable {
    /// No spawn has happened yet for this session, or the most recent
    /// termination already retired whatever channel existed.
    case unknown
    /// Fail-open (CLAUDE.md item 6): the listener was not `.ready`, the
    /// config write threw, or a minted token collided (matrix row 7) - the
    /// pane still spawned, WITHOUT `--settings`. The associated string is
    /// the reason, shown verbatim in the pane's badge tooltip.
    case unavailable(String)
    /// A `--settings` file was written and registered; waiting for the
    /// handshake deadline (20s) or the first event, whichever comes first.
    case awaitingHandshake
    /// At least one hook event has arrived for the CURRENT spawn attempt -
    /// the handshake's positive outcome, and `.silent`'s own clearer (any
    /// later event flips a `.silent` channel back to this).
    case live
    /// The handshake deadline elapsed with no event ever arriving (matrix
    /// row 27: an untrusted workspace, a missing `curl`, a wedged listener,
    /// or a Claude Code upgrade that renamed an event all look like this).
    case silent

    /// Whether the badge should read "Attention unavailable" - `.unavailable`
    /// and `.silent` both mean the same thing to the user (no attention
    /// signal is coming), even though they are reached differently.
    var isUnavailableToTheUser: Bool {
        switch self {
        case .unavailable, .silent:
            return true
        case .unknown, .awaitingHandshake, .live:
            return false
        }
    }
}
