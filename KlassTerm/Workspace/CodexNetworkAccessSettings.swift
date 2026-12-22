import Foundation
import Observation

/// The Settings model for the app-wide Codex network access default. It
/// never touches panes (SP8).
///
/// Read-only is evaluated live at every call (row N34a): the workstream
/// registry can fail closed after this model is built, and Settings must
/// then refuse exactly as the per-pane editors do.
///
/// STUB (I1): `currentDefault` is `.off` and `storedDefaultIsInvalid` is
/// `true` (a pair no correct reload produces together), `reload()` reads
/// nothing, and `setDefault` returns `true` without writing or consulting
/// `isReadOnly`. I4 replaces them.
@MainActor
@Observable
final class CodexNetworkAccessSettings {
    private(set) var currentDefault: CodexNetworkAccessMode?
    private(set) var storedDefaultIsInvalid: Bool
    /// The database or the workstream registry is read-only right now.
    var isReadOnly: Bool { readOnlyNow() }
    private(set) var lastError: CodexNetworkAccessError?
    @ObservationIgnored private let store: any CodexNetworkAccessStore
    @ObservationIgnored private let readOnlyNow: @MainActor () -> Bool

    init(store: any CodexNetworkAccessStore, isReadOnly: @escaping @MainActor () -> Bool) {
        self.store = store
        self.readOnlyNow = isReadOnly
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
