import SwiftUI

/// One sidebar row, rendered entirely from a `RailRowModel`
/// (`PaneWorkspace.railModel(inWindow:)`, Pane Actions slice 6): the kind
/// glyph, the session title (the display name beneath it when a title is
/// known), the state and attention badges, the branch, a grey "⌘N" for the
/// window's Cmd-1...Cmd-9 ordinal, and a hover close button. Never a
/// selection-driven `List` row - design note 5.7: a selection-driven `List`
/// captures arrow keys the TUI needs; the sidebar `List` that hosts these
/// rows has no `selection:` (row R9's scan). Selection is a tap gesture, no
/// longer a `Button` (2026-11-24): the outer `Button` took the mouse-down, so
/// the `List`'s `.onMove` (WorkstreamRailView) never began a row drag (Corey's
/// report: "no drag starts"). A tap-only row loses Tab focus under Keyboard
/// navigation (accepted by Corey 2026-11-24, see macos-ui-gotchas.md); the
/// `isButton` trait plus `accessibilityAction` restore VoiceOver activation. The
/// selection highlight is DRAWN (user answer Q17): a rounded accent fill
/// inset from the sidebar's edges.
///
/// The static badge functions below stay here because the old row's tests
/// pin them and `railModel` builds its literals from them.
struct PaneRowView: View {
    let row: RailRowModel
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            // Background Agent Attention, decision 3 (2026-09-25):
            // REVERSES 2026-09-24's choice above. The leading slot
            // always shows the kind glyph, working or not - U5 accepts
            // the row-width consequence this decision brings back, in
            // exchange for the kind glyph never disappearing out from
            // under a row the user is tracking by icon. The purple
            // Working spinner now lives in the badge slot below,
            // instead.
            // Sidebar Polish: an agent pane's glyph is drawn in its
            // provider's colour, selected or not, so the provider reads
            // at a glance; a neutral glyph keeps the old styling.
            Image(systemName: row.kindSymbol)
                .foregroundStyle(row.kindTint.color ?? (row.isSelected ? Color.primary : Color.secondary))
                .frame(width: 16)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if row.isMissing {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .help("Project folder is missing")
                    }
                }
                if let subtitle = row.subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 4) {
                    Text(row.stateBadge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    // P3, extended by Background Agent Attention
                    // decision 3: an ADDITIONAL badge alongside the
                    // state one, never replacing it - the one indicator
                    // in precedence order needs-you > working > done.
                    // `.working` draws `WorkingSpinner` here (in the
                    // badge slot, not the kind glyph's - 2026-09-25
                    // reverses 2026-09-24's placement, see the leading
                    // slot's own comment above); every other case draws
                    // its SF Symbol.
                    if let indicator = row.attentionIndicator {
                        HStack(spacing: 2) {
                            if indicator == .working {
                                // Amendment 1 F1: hidden here, not left
                                // for `.accessibilityElement(children:
                                // .combine)` below to merge - the
                                // spinner's own `.accessibilityLabel
                                // ("Working")` would otherwise combine
                                // WITH `Text(indicator.badgeText)`
                                // below, and VoiceOver reads "Working,
                                // Working" (U4).
                                WorkingSpinner(color: Self.attentionColor(for: .working))
                                    .accessibilityHidden(true)
                            } else if let symbol = indicator.symbolName {
                                Image(systemName: symbol)
                                    .accessibilityHidden(true)
                            }
                            Text(indicator.badgeText)
                        }
                        .font(.caption2.bold())
                        .foregroundStyle(Self.attentionColor(for: indicator))
                        .lineLimit(1)
                        // With both the spinner and the SF Symbol
                        // already hidden above, this only ever combines
                        // the (invisible) glyph slot with the badge
                        // text into one VoiceOver element (U4/MP2).
                        .accessibilityElement(children: .combine)
                        .help(indicator.badgeText)
                    }
                    // P3 review F1: the dead hook channel, red, rendered
                    // whenever the model carries it.
                    if let hookChannelBadge = row.hookChannelBadge {
                        Text(hookChannelBadge)
                            .font(.caption2.bold())
                            .foregroundStyle(.red)
                            .lineLimit(1)
                            .help(row.hookChannelTooltip ?? "")
                    }
                    // Plan section 4.6 (Codex slice): a separate, grey
                    // axis from the channel badge; the model already gates
                    // it on `.running`.
                    if let availability = row.needsYouAvailabilityBadge {
                        Text(availability)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let branch = row.branch {
                        Text("· " + branch)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Spacer(minLength: 4)

            if isHovering {
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close pane")
                .help("Close pane")
            } else if let shortcut = Self.shortcutLabel(forOrdinal: row.ordinal) {
                // User answer Q18: the Cmd-N shortcut as a trailing grey
                // label, the way a native menu shows a key equivalent.
                Text(shortcut)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        // Selection is a tap gesture, not a `Button`: the outer `Button`
        // took the mouse-down, so the sidebar `List`'s `.onMove`
        // (WorkstreamRailView) never began a row drag. The explicit
        // `.isButton` trait and `.accessibilityAction` restore what the
        // `Button` gave VoiceOver for free.
        .onTapGesture(perform: onSelect)
        // Inference: `.combine` keeps the old behaviour (the `Button`
        // combined its label implicitly, with the close button nested
        // inside it too).
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(row.isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onSelect() }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(row.isSelected ? Color.accentColor.opacity(0.25) : Color.clear)
        )
        .onHover { isHovering = $0 }
    }

    /// "⌘1" through "⌘9" for the window's first nine visible panes; nothing
    /// for a pane with no ordinal (0, a collapsed workstream) or past nine
    /// (no key equivalent reaches it).
    static func shortcutLabel(forOrdinal ordinal: Int) -> String? {
        (1...9).contains(ordinal) ? "⌘\(ordinal)" : nil
    }

    /// Exhaustive, NO `default:` - CLAUDE.md's cross-cutting rule (and the
    /// P1 plan's falsifiability property "every pane state is visible to
    /// the user"): adding a new `PaneSessionState` case with no rail
    /// rendering must fail to COMPILE, not silently fall through to a
    /// generic badge. Deliberately a separate switch from
    /// `PaneSessionState.displayText` rather than reusing it - the point is
    /// that forgetting to update THIS switch specifically breaks the build,
    /// independent of whether `displayText` was updated.
    static func badge(for state: PaneSessionState) -> String {
        switch state {
        case .idle:
            return "Idle"
        case .awaitingGeometry:
            return "Starting…"
        case .running:
            return "Running"
        case .terminating(let intent):
            switch intent {
            case .close: return "Closing…"
            case .restart: return "Restarting…"
            case .stop: return "Stopping…"
            }
        case .exited(let rawWaitStatus):
            return "Exited (\(WaitStatus.describe(rawWaitStatus)))"
        case .ioError:
            return "IO error"
        case .preflightFailed:
            return "Failed to start"
        case .closed:
            return "Closed"
        case .dormant:
            return "Not resumed"
        case .resumeFailed:
            return "Conversation not found"
        }
    }

    /// P3: exhaustive, NO `default:` - the same discipline `badge(for:)`
    /// above already documents, applied to `PaneAttention` instead of
    /// `PaneSessionState`. `nil` for `.idle`/`.exited`: they add no
    /// information the state badge above does not already convey (a
    /// `.running` pane with no second badge already reads as ordinary), so
    /// showing a SECOND badge for them would just be noise.
    ///
    /// Background Agent Attention, U2/SP15: the one colour per rail
    /// indicator - orange for needs-you (unchanged from before this badge
    /// had a name of its own), the Q3-decided purple for Working, and green
    /// for the new Done. Exhaustive, no `default:`, matching every other
    /// switch in this file: a future `RailAttentionIndicator` case must fail
    /// to compile here rather than silently rendering `.clear`.
    static func attentionColor(for indicator: RailAttentionIndicator) -> Color {
        switch indicator {
        case .needsYou: return .orange
        case .working: return .purple
        case .done: return .green
        }
    }

    /// F1 (P3 review, the BLOCKER it exists to close): `HookChannelState
    /// .isUnavailableToTheUser` had ZERO call sites anywhere in the app -
    /// computed by `PaneSession` and never rendered. Exhaustive, NO
    /// `default:`, same discipline as `badge(for:)` above. Deliberately a
    /// SEPARATE badge from the row's attention indicator (rendered inline
    /// in `body` from `row.attentionIndicator`, Amendment 1 F4 - this
    /// method's own former sibling, `attentionBadge(for:)`, was deleted once
    /// `railModel` moved to `RailAttentionIndicator` and left it with no
    /// caller) rather than folded into `PaneAttention`: whether the hook
    /// channel is silently dead is orthogonal to whether the pane is
    /// working/idle/needs-you - a `.running` pane reading `.idle` because no
    /// hook has ever raised anything is indistinguishable, from
    /// `PaneAttention` alone, from a `.running` pane whose hook channel is
    /// entirely dead and will NEVER raise anything, which is exactly the
    /// failure this badge exists to make visible.
    ///
    /// Safety property S3: a Codex pane with no hook channel loses more
    /// than attention. `SessionStart` is the only way a Codex pane ever
    /// learns its own session id (F11: there is no `--session-id`), so a
    /// dead hook channel on a `.codex` pane means this session can never be
    /// resumed, not merely that it cannot report needs-you. The badge says
    /// so rather than reusing the Claude wording.
    ///
    /// The five `.claude` values are unchanged byte for byte: `nil` for
    /// `.unknown` / `.awaitingHandshake` / `.live`, "Attention unavailable"
    /// for `.unavailable(_)` / `.silent`. S3 holds only if the Codex text
    /// is new AND the Claude text is untouched.
    static func hookChannelBadge(for state: HookChannelState, cli: CLIKind) -> String? {
        // Pane Actions slice 3, rows T3/T4: a terminal pane never registers
        // a hook token, so it shows no badge in ANY channel state - checked
        // before the state guard below, since `.shell` must never be
        // badged "Attention unavailable" either.
        guard cli != .shell else { return nil }
        guard state.isUnavailableToTheUser else { return nil }
        switch cli {
        case .claude:
            return "Attention unavailable"
        case .codex:
            return "Attention unavailable - session will not resume"
        case .shell:
            // Unreachable: the guard above returns first.
            return nil
        }
    }

    /// The tooltip for `hookChannelBadge(for:cli:)` above - `HookChannelState
    /// .unavailable(reason)`'s own doc comment promises its associated
    /// string is "shown verbatim in the pane's badge tooltip"; this is that
    /// promise kept. `.silent` carries no per-instance reason (the
    /// handshake deadline simply elapsed with nothing ever arriving), so a
    /// fixed, still-informative fallback is used instead. The `""` cases are
    /// unreachable in practice - this is only ever called from behind
    /// `hookChannelBadge(for:cli:)`'s own `isUnavailableToTheUser` guard, which
    /// is `true` for exactly `.unavailable`/`.silent` - but the switch stays
    /// exhaustive, no `default:`, matching every other switch in this file.
    static func attentionUnavailableTooltip(for state: HookChannelState) -> String {
        switch state {
        case .unavailable(let reason):
            return reason
        case .silent:
            return "No hook events have arrived since this pane started - the folder may be untrusted, or curl may be missing."
        case .unknown, .awaitingHandshake, .live:
            return ""
        }
    }

    /// The visible text IS `NeedsYouAvailability.unavailable`'s associated
    /// reason string, not a fixed label - that type's own doc comment
    /// requires the reason to be non-empty for exactly this reason: an
    /// empty string here would render as a blank badge, which reads as a
    /// rendering bug rather than as "nothing to show". Exhaustive, no
    /// `default:`, same discipline as every other switch in this file.
    static func needsYouAvailabilityBadge(for availability: NeedsYouAvailability) -> String? {
        switch availability {
        case .available:
            return nil
        case .unavailable(let reason):
            return reason
        case .notApplicable:
            // A terminal pane has no hooks at all, so there is nothing to
            // badge.
            return nil
        }
    }
}

extension PaneKindTint {
    /// Sidebar Polish (2026-10-14): Claude's brand orange and OpenAI's
    /// brand green, the colours each provider's own mark is drawn in.
    /// `nil` for `.neutral`, so each call site keeps its own default
    /// styling. Exhaustive, no `default:`.
    var color: Color? {
        switch self {
        case .claude:
            return Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255)
        case .codex:
            return Color(red: 0x10 / 255, green: 0xA3 / 255, blue: 0x7F / 255)
        case .neutral:
            return nil
        }
    }
}
