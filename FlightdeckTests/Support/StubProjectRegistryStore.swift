import Foundation
@testable import Flightdeck

/// An in-memory `ProjectRegistryStore` with scriptable load/save failures.
///
/// `ProjectRegistryTests` uses this to exercise `ProjectRegistry`'s reaction
/// to a failing store and to normal mutations without ever touching a real
/// database. P2: `load()`/`save(_:)` match the simplified GRDB-era protocol
/// shape (`ProjectRegistryStoreLoadResult` and `ProjectRegistryStoreError`
/// are both gone - see `ProjectRegistryStore.swift`'s own header comment for
/// why); `loadError`/`saveError` are now plain `Error`, scripted with
/// whatever fixture error a test needs, since this fake no longer needs to
/// reproduce a specific GRDB failure shape to prove `ProjectRegistry` fails
/// closed on ANY thrown error (CLAUDE.md's R11).
///
/// Not `@MainActor`: `ProjectRegistryStore` is a plain, non-isolated
/// protocol - `GRDBProjectRegistryStore` itself IS `@MainActor` (unlike this
/// fake), and `ProjectRegistry`'s own MainActor isolation is what makes
/// every call site safe regardless.
final class StubProjectRegistryStore: ProjectRegistryStore {
    private(set) var snapshot: ProjectRegistrySnapshot
    private(set) var loadCallCount = 0
    private(set) var saveCallCount = 0
    private(set) var savedSnapshots: [ProjectRegistrySnapshot] = []

    /// When set, `load()` throws this instead of returning `snapshot`.
    var loadError: Error?
    /// When set, `save(_:)` throws this instead of recording the snapshot.
    /// The in-memory `snapshot` is left UNCHANGED on a scripted failure,
    /// mirroring `GRDBProjectRegistryStore`'s own contract that a failed
    /// write never partially lands (it is one GRDB transaction).
    var saveError: Error?

    init(
        snapshot: ProjectRegistrySnapshot = ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
            projects: []
        )
    ) {
        self.snapshot = snapshot
    }

    func load() throws -> ProjectRegistrySnapshot {
        loadCallCount += 1
        if let loadError {
            throw loadError
        }
        return snapshot
    }

    func save(_ snapshot: ProjectRegistrySnapshot) throws {
        saveCallCount += 1
        savedSnapshots.append(snapshot)
        if let saveError {
            throw saveError
        }
        self.snapshot = snapshot
    }
}

/// A trivial fixture error for tests that need SOME thrown error but don't
/// care about its shape - `ProjectRegistry.load()`/`.persist()` now fold
/// EVERY thrown error into the same fail-closed path (R11), so a test
/// asserting that behaviour no longer needs a specific `ProjectRegistryStoreError`
/// case to throw.
struct StubStoreError: Error, Equatable {
    let message: String

    init(_ message: String = "stub error") {
        self.message = message
    }
}

/// Amendment 5, findings 1 and 9: a `.saveFailed` reason is the store
/// error's `String(describing:)`, and the window's message is pinned to
/// `"The change could not be saved: <store error>"`. Without this, a stub
/// error describes itself as `StubStoreError(message: "...")`, and no
/// literal the amendment pins could be written by hand. With it, the
/// fixture error's description is exactly its message.
extension StubStoreError: CustomStringConvertible {
    var description: String { message }
}
