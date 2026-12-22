import Foundation
import Observation

/// The Settings model for the app-wide Codex network access default. It
/// never touches panes (SP8).
///
/// Read-only is evaluated live at every call (row N34a): the workstream
/// registry can fail closed after this model is built, and Settings must
/// then refuse exactly as the per-pane editors do.
@MainActor
@Observable
final class CodexNetworkAccessSettings {
    private(set) var currentDefault: CodexNetworkAccessMode?
    private(set) var storedDefaultIsInvalid: Bool
    /// The stored global could not be read. Shown as no selection; it is not
    /// a save failure, so `lastError` is untouched. Cleared by a good read
    /// or a committed save.
    private(set) var storedDefaultIsUnreadable: Bool
    /// The database or the workstream registry is read-only right now.
    var isReadOnly: Bool { readOnlyNow() }
    private(set) var lastError: CodexNetworkAccessError?
    @ObservationIgnored private let store: any CodexNetworkAccessStore
    @ObservationIgnored private let readOnlyNow: @MainActor () -> Bool

    init(store: any CodexNetworkAccessStore, isReadOnly: @escaping @MainActor () -> Bool) {
        self.store = store
        self.readOnlyNow = isReadOnly
        self.currentDefault = nil
        self.storedDefaultIsInvalid = false
        self.storedDefaultIsUnreadable = false
        self.lastError = nil
        reload()
    }

    /// Re-reads the stored global. An invalid value shows as no selection
    /// with `storedDefaultIsInvalid`; an unreadable one discards the cache and
    /// sets `storedDefaultIsUnreadable`. It never writes `lastError`, which
    /// is for saves only.
    func reload() {
        do {
            switch try store.readDefault() {
            case .valid(let mode):
                currentDefault = mode
                storedDefaultIsInvalid = false
            case .invalid:
                currentDefault = nil
                storedDefaultIsInvalid = true
            }
            storedDefaultIsUnreadable = false
        } catch {
            currentDefault = nil
            storedDefaultIsInvalid = false
            storedDefaultIsUnreadable = true
        }
    }

    /// Writes through the store only; it never touches panes (SP8). The cache
    /// changes only after the write commits, and an invalid stored value is
    /// overwritten without being read first.
    func setDefault(_ mode: CodexNetworkAccessMode) -> Bool {
        guard !isReadOnly else {
            lastError = .readOnly
            return false
        }
        do {
            try store.setDefault(mode)
        } catch let error as CodexNetworkAccessError {
            lastError = error
            return false
        } catch {
            lastError = .persistenceFailed
            return false
        }
        currentDefault = mode
        storedDefaultIsInvalid = false
        storedDefaultIsUnreadable = false
        lastError = nil
        return true
    }
}
