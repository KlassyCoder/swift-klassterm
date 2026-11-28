import Foundation
@testable import Flightdeck

/// Pane Actions slice 4: scriptable fakes for the two stores
/// `EnvironmentRegistry` spans. The secure-store fake is what keeps every
/// test off the real Keychain (row V26); no test file may construct
/// `KeychainSecureValueStore` (`KeychainCallSiteScanTests`).
///
/// **Values are recorded here, and must never be printed.** A failing
/// `#expect` over one of these fakes prints the compared values; every
/// fixture value in the slice-4 suites is a synthetic literal, never a
/// real secret.

/// One ordered log shared by both fakes, so a test can assert the ORDER of
/// operations across the two stores (row V20: the row is deleted first,
/// then the Keychain item).
@MainActor
final class EnvironmentStoreEventLog {
    private(set) var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

struct FakeEnvironmentStoreError: Error, Equatable {
    let operation: String
}

@MainActor
final class FakeEnvironmentVariableStore: EnvironmentVariableStore {
    private(set) var rows: [EnvironmentVariableRecord] = []
    private(set) var insertCount = 0
    private(set) var updateCount = 0
    private(set) var deleteCount = 0
    private(set) var checkpointCount = 0
    private(set) var loadAllCount = 0

    var loadError: Error?
    /// Each write throws while its counter is above zero, decrementing it.
    var insertFailuresRemaining = 0
    var updateFailuresRemaining = 0
    var deleteFailuresRemaining = 0

    var eventLog: EnvironmentStoreEventLog?

    init(rows: [EnvironmentVariableRecord] = [], eventLog: EnvironmentStoreEventLog? = nil) {
        self.rows = rows
        self.eventLog = eventLog
    }

    /// Setup only: bypasses the counters and the failure scripts.
    func seed(_ record: EnvironmentVariableRecord) {
        rows.append(record)
    }

    /// Setup only: what an FK cascade would do to this project's rows.
    func removeRowsForProject(_ projectID: UUID) {
        rows.removeAll { $0.projectId == projectID }
    }

    func row(id: UUID) -> EnvironmentVariableRecord? {
        rows.first { $0.id == id }
    }

    func loadAll() throws -> [EnvironmentVariableRecord] {
        loadAllCount += 1
        if let loadError { throw loadError }
        return rows
    }

    func insert(_ record: EnvironmentVariableRecord) throws {
        insertCount += 1
        eventLog?.record("store.insert")
        if insertFailuresRemaining > 0 {
            insertFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "insert")
        }
        rows.append(record)
    }

    /// 1-based `update` call numbers (plain `update(_:)` only) that throw,
    /// for scripting "the first update succeeds, the second fails".
    var failingUpdateCalls: Set<Int> = []

    func update(_ record: EnvironmentVariableRecord) throws {
        updateCount += 1
        eventLog?.record("store.update")
        if updateFailuresRemaining > 0 {
            updateFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "update")
        }
        if failingUpdateCalls.contains(updateCount) {
            throw FakeEnvironmentStoreError(operation: "update #\(updateCount)")
        }
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else {
            throw FakeEnvironmentStoreError(operation: "update: no such row")
        }
        rows[index] = record
    }

    func delete(id: UUID) throws {
        deleteCount += 1
        eventLog?.record("store.delete")
        if deleteFailuresRemaining > 0 {
            deleteFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "delete")
        }
        rows.removeAll { $0.id == id }
    }

    func checkpointAndTruncate() throws {
        checkpointCount += 1
        eventLog?.record("store.checkpoint")
    }

    // MARK: - Tombstones

    /// Accounts marked for deletion. A tombstone and its row change are one
    /// operation here, as they are one transaction in the GRDB store.
    private(set) var tombstones: Set<String> = []
    /// Each tombstone write throws while this is above zero, decrementing it.
    var tombstoneWriteFailuresRemaining = 0
    var tombstoneLoadError: Error?

    /// Setup only: bypasses the counters and the failure scripts.
    func seedTombstone(_ account: String) {
        tombstones.insert(account)
    }

    func delete(id: UUID, tombstoningAccount account: String) throws {
        deleteCount += 1
        eventLog?.record("store.deleteTombstoning")
        if deleteFailuresRemaining > 0 {
            deleteFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "delete")
        }
        rows.removeAll { $0.id == id }
        tombstones.insert(account)
    }

    func update(_ record: EnvironmentVariableRecord, tombstoningAccount account: String) throws {
        updateCount += 1
        eventLog?.record("store.updateTombstoning")
        if updateFailuresRemaining > 0 {
            updateFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "update")
        }
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else {
            throw FakeEnvironmentStoreError(operation: "update: no such row")
        }
        rows[index] = record
        tombstones.insert(account)
    }

    func update(_ record: EnvironmentVariableRecord, clearingTombstoneFor account: String) throws {
        updateCount += 1
        eventLog?.record("store.updateClearingTombstone")
        if updateFailuresRemaining > 0 {
            updateFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "update")
        }
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else {
            throw FakeEnvironmentStoreError(operation: "update: no such row")
        }
        rows[index] = record
        tombstones.remove(account)
    }

    func insertTombstone(account: String) throws {
        eventLog?.record("store.insertTombstone")
        if tombstoneWriteFailuresRemaining > 0 {
            tombstoneWriteFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "insertTombstone")
        }
        tombstones.insert(account)
    }

    func deleteTombstone(account: String) throws {
        eventLog?.record("store.deleteTombstone")
        if tombstoneWriteFailuresRemaining > 0 {
            tombstoneWriteFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "deleteTombstone")
        }
        tombstones.remove(account)
    }

    func loadTombstones() throws -> [String] {
        if let tombstoneLoadError { throw tombstoneLoadError }
        return tombstones.sorted()
    }

    func tombstoneSecureAccounts(projectID: UUID) throws {
        eventLog?.record("store.tombstoneProject")
        if tombstoneWriteFailuresRemaining > 0 {
            tombstoneWriteFailuresRemaining -= 1
            throw FakeEnvironmentStoreError(operation: "tombstoneProject")
        }
        for row in rows where row.projectId == projectID && row.isSecure {
            tombstones.insert(row.id.uuidString.lowercased())
        }
    }
}

@MainActor
final class FakeSecureValueStore: SecureValueStore {
    private(set) var items: [String: String] = [:]
    private(set) var labels: [String: String] = [:]
    private(set) var reads: [(account: String, allowUserInteraction: Bool)] = []
    private(set) var writeCount = 0
    private(set) var deleteCount = 0

    /// A scripted read outcome per account, consulted before `items`.
    var readFailures: [String: SecureValueError] = [:]
    var writeFailuresRemaining = 0
    var deleteFailuresRemaining = 0
    /// When set, deleting an absent item throws `.notFound` (the Keychain's
    /// own answer) instead of succeeding silently.
    var reportsNotFoundOnDelete = false

    /// Called after a successful write, before `write` returns: the seam
    /// fixture 6.4 uses to issue a spawn between the two stores' steps.
    var onWrite: ((String) -> Void)?

    var eventLog: EnvironmentStoreEventLog?

    init(eventLog: EnvironmentStoreEventLog? = nil) {
        self.eventLog = eventLog
    }

    /// Setup only: bypasses the counters and the failure scripts.
    func seed(account: String, value: String) {
        items[account] = value
    }

    func read(account: String, allowUserInteraction: Bool) -> Result<String, SecureValueError> {
        reads.append((account: account, allowUserInteraction: allowUserInteraction))
        eventLog?.record("secure.read")
        if let failure = readFailures[account] { return .failure(failure) }
        guard let value = items[account] else { return .failure(.notFound) }
        return .success(value)
    }

    func write(account: String, value: String, label: String) throws {
        writeCount += 1
        eventLog?.record("secure.write")
        if writeFailuresRemaining > 0 {
            writeFailuresRemaining -= 1
            throw SecureValueError.unexpected(-25_300)
        }
        items[account] = value
        labels[account] = label
        onWrite?(account)
    }

    func delete(account: String) throws {
        deleteCount += 1
        eventLog?.record("secure.delete")
        if deleteFailuresRemaining > 0 {
            deleteFailuresRemaining -= 1
            throw SecureValueError.unexpected(-25_244)
        }
        if reportsNotFoundOnDelete, items[account] == nil {
            throw SecureValueError.notFound
        }
        items.removeValue(forKey: account)
        labels.removeValue(forKey: account)
    }
}

extension UUID {
    /// The secure store's account for a variable row: the row id as a
    /// lowercase UUID string (plan section 4.4).
    var environmentAccount: String { uuidString.lowercased() }
}
