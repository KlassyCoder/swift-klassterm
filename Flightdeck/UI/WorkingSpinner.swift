import SwiftUI

/// Background Agent Attention (2026-09-25): the rail's purple Working
/// indicator, a rotating arc that respects Reduce Motion and uses no ticker.
///
/// **Q3's rejected default.** `ProgressView().tint(.purple)` was rejected
/// because its tinting on macOS 14 could not be verified from this Mac, and
/// the plan's Q3 decision specifies a custom view instead, with two hard
/// requirements this type is built around: it must actually render purple,
/// and it must never drive its own animation with a `TimelineView`, `Timer`,
/// or `Task` loop (`theSpinnerUsesNoTickerOrProgressView`'s source scan
/// enforces the second one directly; `PeriodicTickerScanTests`' allowlist is
/// unchanged by this file for the same reason).
///
/// **Why this costs no per-frame `body` re-evaluation above it.** The only
/// state that changes once `isRotating` flips from `onAppear` is THIS view's
/// own `@State`; `.rotationEffect` is a geometry effect interpolated by the
/// render tree, and `.animation(_:value:)` scopes the repeating animation to
/// that one state change. No `List` row, rail section, or workspace view
/// above this one is re-evaluated per animation frame - there is nothing in
/// this file for them to observe.
struct WorkingSpinner: View {
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRotating = false

    init(color: Color) {
        self.color = color
    }

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.7)
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            // 10x10: the brief's 16x16 is the KIND GLYPH's slot size; this
            // spinner instead sits on the badge line beside the caption2
            // "Working" text (decision 3), where 10x10 fits without growing
            // the row. [I]: MP2, the manual visual pass, has not run as of
            // this writing - this size has not actually been confirmed on
            // screen.
            .frame(width: 10, height: 10)
            .rotationEffect(.degrees(isRotating ? 360 : 0))
            .animation(
                Self.shouldAnimate(reduceMotion: reduceMotion) ? .linear(duration: 0.9).repeatForever(autoreverses: false) : nil,
                value: isRotating
            )
            .onAppear {
                isRotating = Self.shouldAnimate(reduceMotion: reduceMotion)
            }
            .onDisappear {
                // A row leaving the rail (scrolled off, or the pane closed)
                // stops the animation rather than leaving it running
                // detached - matches the failure state table's "view
                // disappears: animation stops" row.
                //
                // **Corrected (Amendment 2 section 1): a plain assignment
                // here animates the reset itself, and the previous round's
                // fix (`withTransaction(Transaction(animation: nil))`) does
                // NOT actually stop that.** [I doc] `.animation(_:value:)`
                // applies its OWN animation to the transaction whenever the
                // watched value changes, overriding whatever the transaction
                // itself carries - including `animation: nil` - unless the
                // transaction's `disablesAnimations` is `true`. Only setting
                // that flag, not merely passing `nil`, actually suppresses
                // the repeat-forever animation for this one write. MP2 (not
                // yet run) is what confirms the arc stops at once rather
                // than winding back to 0 degrees.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    isRotating = false
                }
            }
            .onChange(of: reduceMotion) { _, reduced in
                // Reduce Motion turning ON needs the SAME disabled-transaction
                // reset as `onDisappear` above, for the identical reason.
                // Reduce Motion turning OFF is deliberately a PLAIN
                // assignment, not disabled: `shouldAnimate(reduceMotion:)`
                // is already `true` by the time this runs, so the modifier's
                // own repeat-forever animation is exactly what should drive
                // this write - disabling it here would leave the arc sitting
                // still instead of spinning up. [I doc]; MP2 (not yet run)
                // confirms both directions visually.
                if reduced {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        isRotating = false
                    }
                } else {
                    isRotating = true
                }
            }
            // **Corrected (Amendment 1 F1): this used to read "PaneRowView
            // combines the two into one accessibility element... rather
            // than hiding this label."** `PaneRowView`'s call site now
            // hides this view from accessibility outright
            // (`.accessibilityHidden(true)`, its own comment) so the
            // badge's `Text(indicator.badgeText)` is the only thing
            // VoiceOver reads for a Working row - this label is inert
            // there. It stays as a defensive default for any FUTURE call
            // site that renders this view without hiding it first.
            .accessibilityLabel("Working")
    }

    /// The testable seam (U6): whether the arc rotates, given the
    /// environment's Reduce Motion setting. With Reduce Motion on, the body
    /// above still renders the same purple 70% arc - just never animated.
    static func shouldAnimate(reduceMotion: Bool) -> Bool {
        !reduceMotion
    }
}
