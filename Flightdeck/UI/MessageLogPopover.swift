import SwiftUI

/// Inter-Session Messaging, Slice C: a workstream's peer message log.
/// Values in, closures out: no `PaneWorkspace` reference (Rule 1, SP-16).
/// Rendering is manual-pass row MP-12 (Amendment 2).
struct MessageLogPopover: View {
    let rows: [PeerMessageLogRow]
    let onRelease: (PaneID) -> PeerReleaseOutcome
    let onDismiss: (PeerMessageID) -> Void
    /// Amendment 2 (F14): the recipient name selects that pane -
    /// `WorkstreamRailView` wires it to `workspace.revealPeerMessageRecipient(_:)`.
    var onSelectRecipient: (PaneID) -> Void = { _ in }
    /// Amendment 2 (F14): the store banner, from
    /// `PaneWorkspace.peerMessageLogFooter(inWindow:)`.
    var footer: String? = nil

    /// The last release outcome per row, shown inline until the next click.
    @State private var lastOutcome: [PeerMessageID: PeerReleaseOutcome] = [:]
    @State private var expandedBodies: Set<PeerMessageID> = []

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            if rows.isEmpty {
                Text("No peer messages in the last 24 hours.")
                    .foregroundStyle(.secondary)
                    .padding()
            } else {
                List(rows) { entry in
                    rowView(for: entry)
                }
            }
            if let footer {
                Divider()
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
        }
        .frame(minWidth: 340, minHeight: 220)
    }

    @ViewBuilder
    private func rowView(for row: PeerMessageLogRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(Self.timeFormatter.string(from: row.createdAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(row.senderName)
                    .font(.headline)
                Text("→")
                    .foregroundStyle(.secondary)
                Button(row.recipientName) {
                    if let recipientPaneID = row.recipientPaneID {
                        onSelectRecipient(recipientPaneID)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(row.recipientPaneID == nil ? Color.secondary : Color.accentColor)
                .disabled(row.recipientPaneID == nil)
                Text("Hop \(row.hop)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(row.stateLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if expandedBodies.contains(row.id) {
                Text(row.body)
                    .font(.body)
                Button("Show less") { expandedBodies.remove(row.id) }
                    .buttonStyle(.plain)
                    .font(.caption)
            } else {
                Text(row.preview)
                    .font(.body)
                    .lineLimit(1)
                if row.body != row.preview {
                    Button("Show more") { expandedBodies.insert(row.id) }
                        .buttonStyle(.plain)
                        .font(.caption)
                }
            }
            if let refusalText = row.refusalText {
                Text(refusalText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let outcome = lastOutcome[row.id] {
                Text(outcome.userFacingText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                if row.canRelease, let recipientPaneID = row.recipientPaneID {
                    Button("Deliver Now") { lastOutcome[row.id] = onRelease(recipientPaneID) }
                } else if let reason = row.releaseBlockedReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(reason)
                }
                if row.canDismiss {
                    Button("Dismiss") { onDismiss(row.id) }
                }
            }
        }
        .padding(.vertical, 2)
    }
}
