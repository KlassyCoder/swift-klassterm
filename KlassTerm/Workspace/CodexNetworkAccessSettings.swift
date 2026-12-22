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
    /// STUB (B7): declared only and never assigned. I6 sets it when the
    /// stored global cannot be read and clears it on a good read or save.
    private(set) var storedDefaultIsUnreadable = false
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
        self.lastError = nil
        reload()
    }

    /// Re-reads the stored global. An invalid value shows as no selection
    /// with `storedDefaultIsInvalid`; an unreadable one keeps the cache and
    /// records `persistenceFailed`.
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
        } catch let error as CodexNetworkAccessError {
            lastError = error
        } catch {
            lastError = .persistenceFailed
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
        lastError = nil
        return true
    }
}
