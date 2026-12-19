import Foundation
import SwiftUI

/// Slice F: the usage footer at the bottom of each window's rail, one block
/// per installed CLI. Takes its rows by value and holds no `PaneWorkspace`
/// (decision 8, Rule 1): no selection, key window, or command target is read
/// here - the rail computes `rows` through `workspace.usageRows(now:)` and
/// hands them down.
///
/// Usage Footer Redesign: each block is a header line (CLI glyph, bold
/// label, age), an optional second line (a status message or unbarred
/// windows), then one row per barred window: label, bar, percent, short
/// reset. A window that is absent has no row, so there is no placeholder.
struct UsageStatusBar: View {
    let rows: [UsageRowModel]

    var body: some View {
        if rows.isEmpty {
            EmptyView()
        } else {
            VStack(spacing: 0) {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Divider()
                        }
                        providerBlock(row)
                            .opacity(row.isStale ? 0.55 : 1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)
                // Clears the window's rounded bottom corner.
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial)
        }
    }

    /// One provider's block. The header is a single VoiceOver element that
    /// reads the age too; the second line renders only for a non-empty
    /// `detail` (never an empty `Text`); the session row comes before the
    /// weekly row and each shows only when the reading has that window.
    private func providerBlock(_ row: UsageRowModel) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                // The same glyph and tint as the CLI's rail rows.
                Image(systemName: row.kind.kindSymbol)
                    .foregroundStyle(row.kind.kindTint.color ?? Color.secondary)
                    .frame(width: 12)
                Text(row.label)
                    .bold()
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let age = row.ageText {
                    Text(age)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .layoutPriority(1)
                }
            }
            .font(.caption)
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.headerAccessibilityLabel)

            if !row.detail.isEmpty {
                Text(row.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let session = row.sessionProgress {
                windowRow(session)
            }
            if let weekly = row.weeklyProgress {
                windowRow(weekly)
            }
        }
    }

    /// One window: label, bar, percent, short reset. Spoken as one element
    /// carrying the model's full sentence, so the bar is never its own focus
    /// stop.
    private func windowRow(_ progress: UsageProgressModel) -> some View {
        HStack(spacing: 6) {
            sized(Text(progress.label).foregroundStyle(.secondary), templates: ["5h", "7d"], alignment: .leading)
            UsageBar(fraction: progress.fraction, level: progress.level)
            sized(Text(progress.valueText).monospacedDigit(), templates: ["100%+", "reset"], alignment: .trailing)
            resetCell(progress)
        }
        .font(.caption)
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progress.accessibilityLabel)
    }

    /// The reset column. An empty string keeps the alignment when there is no
    /// reset time. The tooltip is installed only when there is a sentence for
    /// it: an empty `.help` shows an empty tooltip box.
    @ViewBuilder
    private func resetCell(_ progress: UsageProgressModel) -> some View {
        let cell = sized(
            Text(progress.resetText ?? "").foregroundStyle(.secondary).monospacedDigit(),
            templates: ["23h 59m", "6d 23h", "<1m"],
            alignment: .trailing
        )
        if let resetHelp = progress.resetAccessibilityText {
            cell.help(resetHelp)
        } else {
            cell
        }
    }

    /// A fixed-width column cell: the widest of `templates`, laid out hidden
    /// in the same font, sets the width every row shares, so the columns line
    /// up across rows without magic numbers.
    private func sized(_ content: some View, templates: [String], alignment: Alignment) -> some View {
        ZStack(alignment: alignment) {
            ForEach(templates, id: \.self) { template in
                Text(verbatim: template)
                    .monospacedDigit()
                    .hidden()
            }
            content
        }
    }
}

/// The bar: a 4 pt quaternary capsule track with a capsule fill sized from
/// the track's own width. This is the only view in the footer that measures.
private struct UsageBar: View {
    let fraction: Double
    let level: UsageLevel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Capsule().fill(.quaternary)
            .frame(height: 4)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(Self.color(level))
                        .frame(width: proxy.size.width * min(max(fraction, 0), 1))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: fraction)
            .accessibilityHidden(true)
    }

    static func color(_ level: UsageLevel) -> Color {
        switch level {
        case .normal: return Color.accentColor
        case .warning: return .orange
        case .critical: return .red
        }
    }
}

/// Usage Threshold Preferences: the colour a bar at this level is drawn in,
/// shared with the Settings swatches. Test-first stub: one colour for every
/// level; `UsageBar` still draws through `UsageBar.color(_:)`.
extension UsageLevel {
    var barColor: Color {
        Color.purple
    }
}
