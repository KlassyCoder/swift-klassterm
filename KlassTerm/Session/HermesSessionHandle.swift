import Foundation

/// Hermes Agent Support: the Hermes session title KlassTerm uses as a
/// pane's resumable handle, built from the KlassTerm-minted UUID stored in
/// `pane.claudeSessionId`.
///
/// STUB (ship batch 1): both members return a sentinel until
/// implementation.
nonisolated enum HermesSessionHandle {
    static let titlePrefix = "STUB"

    static func title(for handle: UUID) -> String {
        "STUB"
    }
}
