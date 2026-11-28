import Foundation
import Observation
import os

/// Pane Actions slice 7: the display profiles, the global choice, and the
/// per-project and per-window assignments, over a `DisplayProfileStore`.
/// Read-only follows the database (R11 / row P13): a registry over a
/// read-only database refuses every edit, and a failed load tightens it.
@Observable
@MainActor
final class DisplayProfileRegistry {
    enum Refusal: Error, Equatable {
        case readOnly
        case emptyName
        case saveFailed(String)
    }

    private(set) var snapshot = DisplayProfileSnapshot.empty
    private(set) var isReadOnly: Bool

    @ObservationIgnored private let store: any DisplayProfileStore

    init(store: any DisplayProfileStore, isReadOnly: Bool) {
        self.store = store
        self.isReadOnly = isReadOnly
    }

    var profiles: [DisplayProfileRecord] { snapshot.profiles }

    func profile(id: DisplayProfileID?) -> DisplayProfileRecord? {
        guard let id else { return nil }
        return snapshot.profiles.first { $0.id == id }
    }

    /// Called after every successful change, so the workspace re-applies
    /// fonts (plan section 4.7: "called after every profile, assignment or
    /// hosting mutation").
    @ObservationIgnored var onDidChange: (() -> Void)?

    /// A failed load leaves the registry empty and read-only (R11: a failed
    /// load can only tighten).
    func load() {
        do {
            snapshot = try store.loadAll()
        } catch {
            Log.store.error("DisplayProfileRegistry: could not load display profiles; editing is disabled for this session")
            snapshot = .empty
            isReadOnly = true
        }
    }

    /// Creates a profile; the size is clamped to 8...32.
    @discardableResult
    func create(name: String, fontName: String?, fontSize: Double) -> Result<DisplayProfileRecord, Refusal> {
        guard !isReadOnly else { return .failure(.readOnly) }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyName) }
        let record = DisplayProfileRecord(name: trimmed, fontName: fontName, fontSize: DisplayProfileResolver.clampedSize(fontSize))
        if let refusal = write({ try store.upsert(record) }) {
            return .failure(refusal)
        }
        return .success(record)
    }

    @discardableResult
    func update(_ profile: DisplayProfileRecord) -> Refusal? {
        guard !isReadOnly else { return .readOnly }
        var clamped = profile
        clamped.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clamped.name.isEmpty else { return .emptyName }
        clamped.fontSize = DisplayProfileResolver.clampedSize(profile.fontSize)
        return write { try store.upsert(clamped) }
    }

    @discardableResult
    func delete(id: DisplayProfileID) -> Refusal? {
        guard !isReadOnly else { return .readOnly }
        return write { try store.delete(id: id) }
    }

    @discardableResult
    func setGlobal(_ id: DisplayProfileID?) -> Refusal? {
        guard !isReadOnly else { return .readOnly }
        return write { try store.setGlobal(id) }
    }

    @discardableResult
    func setProject(_ projectID: UUID, to id: DisplayProfileID?) -> Refusal? {
        guard !isReadOnly else { return .readOnly }
        return write { try store.setProject(projectID, to: id) }
    }

    @discardableResult
    func setWindow(_ windowID: WindowID, to id: DisplayProfileID?) -> Refusal? {
        guard !isReadOnly else { return .readOnly }
        return write { try store.setWindow(windowID, to: id) }
    }

    /// One write, then a reload from the store, so the snapshot is always
    /// what the store holds (including cascades), then the change hook.
    private func write(_ body: () throws -> Void) -> Refusal? {
        do {
            try body()
        } catch {
            Log.store.error("DisplayProfileRegistry: a display profile change could not be saved: \(String(describing: error), privacy: .public)")
            return .saveFailed("The display profile change could not be saved.")
        }
        do {
            snapshot = try store.loadAll()
        } catch {
            Log.store.error("DisplayProfileRegistry: could not reload display profiles after a change")
        }
        onDidChange?()
        return nil
    }
}
