import Foundation
import SwiftUI

/// P5.1 (plan section 4.5-4.6): the status bar's needs-you control opens
/// this popover. Rows oldest first (`PaneWorkspace.attentionQueue`'s own
/// ordering, never re-sorted here), each row showing the pane's display
/// name, its workstream name, and the reason it raised, plus a live
/// elapsed time; clicking a row reveals that pane (`revealPane(id:)`,
/// never `selectPane(id:)` - section 4.2) and dismisses. A footer names how
/// many panes cannot report attention at all, or nothing at zero (the
/// `WorktreesSheet.diskCleanupLine(for:)` zero-renders-nothing precedent).
///
/// **Testability (plan section 4.6):** `FlightdeckUITests` cannot run on
/// the build server, so every string and every ordering decision lives in
/// a `static`, non-private, pure function over value types
/// (`AttentionQueuePopoverTests`) - the view body itself contains no
/// string literal and no comparator.
///
/// **The 1 Hz ticker wraps only the elapsed `Text` inside each row, never
/// this view's body.** Wrapping the body would re-derive
/// `PaneWorkspace.attentionQueue` (O(P²), plan section 8.2) once a second
/// for as long as the popover is open; wrapping the leaf touches only N
/// small `Text` views. Uses the `TimelineViewDefaultContext` initializer
/// (the non-deprecated overload - passing an untyped `context in` closure
/// resolves to it because the `Context`-typed overload is
/// `@_disfavoredOverload` and, separately, carries
/// `@available(macOS, deprecated, introduced: 12.0, ...)` - both below the
/// 14.0 floor either way, so only the deprecation, not availability,
/// distinguishes them).
struct AttentionQueuePopover: View {
    let workspace: PaneWorkspace
    @Binding var isPresented: Bool

    static let tickInterval: TimeInterval = 1
    /// The popover's rendered height, a layout affordance only - bounds
    /// nothing about the queue itself (no row is dropped, truncated, or
    /// coalesced; row A7 has no cap at all).
    static let maxRenderedHeight: CGFloat = 320

    var body: some View {
        let entries = workspace.attentionQueue
        let unavailableCount = workspace.attentionUnavailablePaneCount

        VStack(alignment: .leading, spacing: 0) {
            if entries.isEmpty {
                Text(Self.emptyStateText(unavailablePaneCount: unavailableCount))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            row(for: entry)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: Self.maxRenderedHeight)

                if let footer = Self.footerText(unavailablePaneCount: unavailableCount) {
                    Divider()
                    Text(footer)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(minWidth: 280)
    }

    private func row(for entry: PaneWorkspace.AttentionQueueEntry) -> some View {
        Button {
            workspace.revealPane(id: entry.id)
            isPresented = false
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(Self.rowTitle(for: entry))
                        .font(.body)
                    // A marker for a pane hidden inside a collapsed
                    // workstream (`AttentionQueueEntry.isInCollapsedWorkstream`'s
                    // own doc comment) - `revealPane(id:)` expands the
                    // workstream to reach it, so this is worth knowing
                    // before clicking, not only after.
                    if entry.isInCollapsedWorkstream {
                        Image(systemName: "chevron.right.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("In a collapsed workstream")
                    }
                }
                HStack {
                    Text(Self.rowSubtitle(for: entry))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    TimelineView(.periodic(from: entry.needsYouSince, by: Self.tickInterval)) { context in
                        Text(Self.elapsedText(since: entry.needsYouSince, now: context.date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                // Review item 3: the discharge ledger's row, ticking on the
                // same 1 Hz schedule as the elapsed `Text` above so "how
                // long ago" stays live - `rowLedgerLine` itself decides
                // whether there is anything to show, this leaf only renders
                // whatever it returns.
                TimelineView(.periodic(from: entry.needsYouSince, by: Self.tickInterval)) { context in
                    if let ledgerLine = Self.rowLedgerLine(for: entry, now: context.date) {
                        Text(ledgerLine)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
    }

    // MARK: - Pure functions (plan section 4.6)

    /// Row A24-A27: one non-negative integer second count, computed ONCE by
    /// truncation (never rounding, never decomposed first), then decomposed
    /// into the largest unit that applies. "0m 60s"/"0h 60m" are
    /// unreachable BY CONSTRUCTION, not by a second check on the formatted
    /// string. No day component (row A26): 36 hours renders "36h 12m", not
    /// "1d 12h 12m", and hours never wrap modulo 24.
    static func elapsedText(since: Date, now: Date) -> String {
        // Row A25: a future `needsYouSince` (a clock step) must clamp to
        // zero, never go negative and never crash - `Int(_:)` on a
        // `Double` truncates TOWARD zero (so `59.6` -> `59`, not `60`),
        // which is also row A24's own rule.
        let totalSeconds = max(0, Int(now.timeIntervalSince(since)))

        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        } else if totalSeconds < 3600 {
            let minutes = totalSeconds / 60
            let seconds = totalSeconds % 60
            return String(format: "%dm %02ds", minutes, seconds)
        } else {
            let hours = totalSeconds / 3600
            let minutes = (totalSeconds % 3600) / 60
            return String(format: "%dh %02dm", hours, minutes)
        }
    }

    static func rowTitle(for entry: PaneWorkspace.AttentionQueueEntry) -> String {
        entry.paneDisplayName
    }

    /// P5.3 (C-H): `"<workstream> - <label> - <reason>"` when the entry
    /// carries a window label; unchanged from the P5.1 form
    /// (`"<workstream> - <reason>"`) when it is `nil` - never a dangling
    /// separator or a rendered `"nil"`.
    static func rowSubtitle(for entry: PaneWorkspace.AttentionQueueEntry) -> String {
        if let windowLabel = entry.windowLabel {
            return "\(entry.workstreamName) - \(windowLabel) - \(entry.reason)"
        }
        return "\(entry.workstreamName) - \(entry.reason)"
    }

    /// One line per row naming what last cleared this pane's badge and how
    /// long ago, or `nil` when the ledger is `nil` - the `footerText`
    /// zero-renders-nil precedent, and the same reason: a pane no human
    /// action has ever cleared has nothing to say here. Also `nil` on the
    /// half-set case (a reason with no timestamp, which should not happen
    /// per `PaneSession.dischargeAttention(reason:)`'s own guard, but this
    /// function does not assume it) - a line naming a clearer with no
    /// elapsed time would have a hole in it.
    ///
    /// **Review item 3.** The send split made the ledger's original
    /// instrument job (settling amendment rows A31/A32 empirically) moot -
    /// no emulator report can discharge any more, so neither event can
    /// occur. It gets a reader anyway because it still answers "why did
    /// this badge clear" for the three legitimate clearers (`.selected`,
    /// `.appBecameActive`, `.keystroke`; `.windowBecameKey` has no caller
    /// until P5.3), a question worth answering on the row rather than only
    /// by reading logs.
    ///
    /// **Reuses `elapsedText` rather than a second formatter** - A24
    /// through A27 already pin its truncation/clamping rules, and a second
    /// formatter would drift from them. This file is a RENDERER: it is pure
    /// over an entry it was handed and can only affect presentation, never
    /// discharge, queue membership, or order, which is why
    /// `DischargeLedgerScanTests` exempts it from the control-flow rule BY
    /// LOCATION rather than by requiring any particular `guard` shape here
    /// (a shape exemption was considered and rejected - see that suite's
    /// own header comment for why). Ordinary formatting is fine below.
    static func rowLedgerLine(for entry: PaneWorkspace.AttentionQueueEntry, now: Date) -> String? {
        guard let reason = entry.lastDischargeReason, let clearedAt = entry.lastDischargedAt else { return nil }
        let elapsed = elapsedText(since: clearedAt, now: now)
        return "Cleared \(elapsed) ago by \(clearerPhrase(for: reason))"
    }

    /// The four phrasings `AttentionQueuePopoverTests` pins - decisions,
    /// not suggestions. Exhaustive, no `default:`: a fifth `DischargeReason`
    /// case fails to compile here rather than silently rendering nothing.
    private static func clearerPhrase(for reason: DischargeReason) -> String {
        switch reason {
        case .selected:
            return "selecting it"
        case .appBecameActive:
            return "returning to the app"
        case .keystroke:
            return "typing into it"
        case .windowBecameKey:
            return "its window becoming key"
        }
    }

    /// Row A3 / S1.8: `nil` at zero (the `WorktreesSheet.diskCleanupLine(for:)`
    /// zero-renders-nothing precedent), never the wording "Idle" - a pane
    /// that cannot report attention is not known to be idle, it is unknown.
    static func footerText(unavailablePaneCount: Int) -> String? {
        guard unavailablePaneCount > 0 else { return nil }
        let noun = unavailablePaneCount == 1 ? "pane" : "panes"
        return "\(unavailablePaneCount) \(noun) cannot report attention"
    }

    /// Row A28: the control is no longer `.disabled` at zero, precisely so
    /// this sentence is reachable at the moment the queue looks
    /// reassuringly empty. Carries the A3 footer inline when any pane
    /// cannot report attention at all.
    static func emptyStateText(unavailablePaneCount: Int) -> String {
        let base = "Nothing needs you right now"
        guard let footer = footerText(unavailablePaneCount: unavailablePaneCount) else { return base }
        return "\(base). \(footer)."
    }
}
