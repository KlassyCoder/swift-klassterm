import Foundation
import Observation

/// The Settings model for the app-wide Codex network access default. It
/// never touches panes (SP8).
///
/// STUB (I1): `currentDefault` is `.off` and `storedDefaultIsInvalid` is
/// `true` (a pair no correct reload produces together), `reload()` reads
/// nothing, and `setDefault` returns `true` without writing. I4 replaces them.
@MainActor
@Observable
final class CodexNetworkAccessSettings {
    private(set) var currentDefault: CodexNetworkAccessMode?
    private(set) var storedDefaultIsInvalid: Bool
    let isReadOnly: Bool
    private(set) var lastError: CodexNetworkAccessError?
    @ObservationIgnored private let store: any CodexNetworkAccessStore

    init(store: any CodexNetworkAccessStore, isReadOnly: Bool) {
        self.store = store
        self.isReadOnly = isReadOnly
        self.currentDefault = .off
        self.storedDefaultIsInvalid = true
        self.lastError = nil
    }

    /// STUB: reads nothing.
    func reload() {
    }

    /// STUB: returns `true` without writing.
    func setDefault(_ mode: CodexNetworkAccessMode) -> Bool {
        true
    }
}
