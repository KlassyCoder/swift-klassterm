import Foundation

nonisolated enum PeerSessionNameResolution: Equatable, Sendable {
    case matched(PeerSessionSummary)
    case notFound
    case ambiguous([PeerSessionSummary])
    case invalidName
}

nonisolated enum PeerSessionNameLookup {
    /// Resolve the current roster's effective label, preserving roster
    /// order and every duplicate so ambiguity cannot select a recipient.
    static func resolve(name: String, sessions: [PeerSessionSummary]) -> PeerSessionNameResolution {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalidName
        }
        let matches = sessions.filter { $0.name == name }
        guard let match = matches.first else { return .notFound }
        return matches.count == 1 ? .matched(match) : .ambiguous(matches)
    }
}
