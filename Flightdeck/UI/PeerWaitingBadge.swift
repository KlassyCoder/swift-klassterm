import SwiftUI

/// Inter-Session Messaging, Slice C: the rail row's waiting badge (an
/// envelope and a count). Values in only: no `PaneWorkspace` reference
/// (Rule 1, SP-16).
struct PeerWaitingBadge: View {
    let count: Int
    var blockedReason: String?

    var body: some View {
        if count > 0 {
            HStack(spacing: 2) {
                Image(systemName: "envelope.fill")
                Text("\(count)")
            }
            .font(.caption2)
            .foregroundStyle(blockedReason == nil ? Color.accentColor : Color.secondary)
            .help(Self.helpText(count: count, blockedReason: blockedReason) ?? "")
        }
    }

    /// "N peer message(s) waiting", with the release gate's reason
    /// appended when it is blocked; `nil` for a count of 0.
    static func helpText(count: Int, blockedReason: String?) -> String? {
        guard count > 0 else { return nil }
        let base = "\(count) peer message(s) waiting"
        guard let blockedReason else { return base }
        return "\(base) - \(blockedReason)"
    }
}
