import Foundation
import SwiftUI

/// Slice F: the usage footer at the bottom of each window's rail, one row
/// per installed CLI. Takes its rows by value and holds no `PaneWorkspace`
/// (decision 8, Rule 1): no selection, key window, or command target is read
/// here - the rail computes `rows` through `workspace.usageRows(now:)` and
/// hands them down.
struct UsageStatusBar: View {
    let rows: [UsageRowModel]

    private let slotSpacing: CGFloat = 8
    /// Sidebar Polish: tall enough for the reset countdown line beneath
    /// each bar, as well as the label line above it.
    private let progressRowHeight: CGFloat = 54

    var body: some View {
        if rows.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.summary(label: row.label, detail: row.detail))
                            .font(.caption)
                            .foregroundStyle(row.isStale ? .tertiary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .accessibilityLabel(row.text)

                        if row.sessionProgress != nil || row.weeklyProgress != nil {
                            GeometryReader { geometry in
                                let slotWidth = max(0, (geometry.size.width - slotSpacing) / 2)
                                HStack(spacing: slotSpacing) {
                                    progressSlot(row.sessionProgress, width: slotWidth)
                                        .opacity(row.isStale ? 0.55 : 1)
                                    progressSlot(row.weeklyProgress, width: slotWidth)
                                        .opacity(row.isStale ? 0.55 : 1)
                                }
                            }
                            .frame(height: progressRowHeight)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial)
        }
    }

    /// Rail Header and Usage Text Polish: the visible summary, `label` bold
    /// then " · " and `detail` plain. Not `Text + Text` (deprecated on this
    /// SDK in favour of string interpolation on `Text`); `nonisolated`
    /// because the app target defaults to `MainActor` and the test suite
    /// calling this is not.
    nonisolated static func summary(label: String, detail: String) -> AttributedString {
        var result = AttributedString(label)
        result.inlinePresentationIntent = .stronglyEmphasized
        result += AttributedString(" · \(detail)")
        return result
    }

    @ViewBuilder
    private func progressSlot(_ progress: UsageProgressModel?, width: CGFloat) -> some View {
        Group {
            if let progress {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(progress.label)
                        Text(progress.valueText)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                    if let resetText = progress.resetText {
                        Text(resetText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } else {
                Color.clear
                    .accessibilityHidden(true)
            }
        }
        .frame(width: width)
    }
}
