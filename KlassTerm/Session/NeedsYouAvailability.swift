import Foundation

/// Whether a pane is able to tell you it is blocked, as a SEPARATE axis
/// from whether its hook channel is working.
///
/// **These two must never collapse into one**, which is why this type
/// exists rather than reusing `HookChannelState.unavailable`.
/// `.unavailable` there means no hook channel at all: nothing is arriving,
/// attention is broken, and `PaneWorkspace.attentionUnavailableCount`
/// counts exactly that to drive a banner about it. A Codex pane in Slice A
/// has a LIVE, WORKING hook channel that simply cannot answer one question.
/// Reusing `.unavailable` would tell the user hooks are broken when they
/// are not, and would make `PaneRowView.hookChannelBadge(for:cli:)` lie.
///
/// Why Slice A has nothing better for Codex, stated so the marker is not
/// mistaken for a temporary gap: Codex's `PermissionRequest` fires on a
/// code path where no human is blocked (measured), there is no
/// `Notification` event at all, and V-CX7 established that Codex asks
/// blocking questions as plain assistant text rather than through a tool
/// call. At the hook level a Codex pane waiting on the human is
/// indistinguishable from one that finished its turn, because both end
/// with `Stop`.
nonisolated enum NeedsYouAvailability: Equatable, Sendable {
    case available
    /// The reason, shown to the user. Never empty.
    case unavailable(String)
    /// Pane Actions slice 3: a terminal pane, which has no hooks at all.
    case notApplicable
}
