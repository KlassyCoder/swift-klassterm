import Foundation

/// The derived, never-stored attention state a pane shows the user. P3 plan
/// section 1.2: computed fresh, on every read, from `PaneSessionState` plus
/// `PaneAttentionSignal` - see `PaneSession.attention`'s own doc comment for
/// the exhaustive switch that produces this. There is deliberately no way to
/// construct a `.needsYou` case that a hook alone can clear: CLAUDE.md's
/// "hooks only ever RAISE attention" rule (measured fact C - pressing Esc at
/// a permission prompt fires no hook at all) means the ONLY clearers are the
/// user visiting the pane while the app is active
/// (`PaneSession.dischargeAttention()`) or the pane leaving `.running`
/// entirely, both of which act on `PaneSessionState`/`PaneAttentionSignal`
/// directly rather than on this enum.
///
/// `nonisolated`, `Equatable`, `Sendable`: pure data. A hook delivery starts
/// on `HookListener`'s `NWConnection` receive queue, off-main, well before it
/// ever reaches `PaneSession` (a `@MainActor` hop happens before any mutation
/// - see `HookListener`'s own doc comment) - nothing about this TYPE needs
/// isolation, and marking it `nonisolated` keeps it usable as a plain value
/// on either side of that hop without a warning under this project's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default.
nonisolated enum PaneAttention: Equatable, Sendable {
    /// `.running`, `activePromptID != nil` (an in-flight prompt/tool turn),
    /// and nothing has raised needs-you.
    case working
    /// A hook raised needs-you (`PermissionRequest`, or a raising
    /// `Notification`) and nothing has discharged it since.
    case needsYou
    /// Background Agent Attention (2026-09-25): the pane's work ended and
    /// nobody has looked since - `PaneAttentionSignal.doneSince != nil`,
    /// checked in `PaneSession.attention(at:)` after `.needsYou` and
    /// `.working` (SP1: needs-you always outranks it, and a working pane is
    /// never simultaneously Done). Hook-set, but deliberately NOT attention
    /// in the sense the other cases are: it never raises, never posts a
    /// notification, and never appears in `PaneWorkspace.panesNeedingAttention`/
    /// `attentionQueue`/a section's `needsYouCount` - it is informational
    /// only, cleared by a visit or by the pane working again.
    case done
    /// `.running` with neither of the above, or any pre-spawn/dormant/
    /// closing state that is not itself an exit.
    case idle
    /// Derived from `PaneSessionState` alone, NEVER from a hook - measured
    /// fact I: `SessionEnd` does not fire on `SIGTERM`, so a hook can never
    /// be the source of "this pane exited."
    case exited

    /// Short, human-readable badge text - `PaneRowView`'s attention badge
    /// and `ConsoleRootView`'s status bar both read this rather than
    /// switching on the case themselves, so the WORDING lives in exactly one
    /// place. Deliberately does not attempt to replace `PaneSessionState
    /// .displayText`/`PaneRowView.badge(for:)` - this is an ADDITIONAL badge
    /// shown alongside the existing state badge, not a replacement for it.
    var badgeText: String {
        switch self {
        case .working: return "Working"
        case .needsYou: return "Needs you"
        case .done: return "Done"
        case .idle: return "Idle"
        case .exited: return "Exited"
        }
    }

    /// SF Symbol name for the same badge, used where space does not allow
    /// the full `badgeText`. `.done` uses a filled checkmark circle - the
    /// same family as `.needsYou`'s filled exclamation circle, holding its
    /// visual weight at `caption2` beside it (U2).
    var symbolName: String {
        switch self {
        case .working: return "ellipsis.circle"
        case .needsYou: return "exclamationmark.circle.fill"
        case .done: return "checkmark.circle.fill"
        case .idle: return "circle"
        case .exited: return "xmark.circle"
        }
    }
}
