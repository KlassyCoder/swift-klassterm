import Foundation

/// Hermes Agent Support: the Hermes session title KlassTerm uses as a
/// pane's resumable handle, built from the KlassTerm-minted UUID stored in
/// `pane.claudeSessionId`.
///
/// STUB (ship batches 1 and 1a): every member returns a sentinel until
/// implementation.
nonisolated enum HermesSessionHandle {
    static let titlePrefix = "STUB"

    static let titleSuffix = "STUB"

    static func title(for handle: UUID) -> String {
        "STUB"
    }
}
