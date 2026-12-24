import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Pane Actions slice 4, the two-store half of the environment-variable
/// matrix (plan section 2.4, rows V5, V6, V10, V12 to V25, V30; fixture
/// 6.4; properties SP-V4 to SP-V7).
///
/// **Both stores are fakes** (`Support/FakeEnvironmentStores.swift`): the
/// GRDB half has its own suite, `EnvironmentVariableMigrationTests`, and the
/// real Keychain is never touched (row V26). Rows are seeded straight into
/// the fakes and `load()` is called, so a fixture never depends on the
/// registry's own `add` working.
///
/// **Every value here is a synthetic literal.** Failure messages print
/// compared values, which is acceptable only because no real secret ever
/// enters a test.
@MainActor
@Suite("EnvironmentRegistry: two stores, compensation, sweep (Pane Actions slice 4)")
struct EnvironmentRegistryTests {

    // MARK: - Fixtures

    private static let projectP = UUID(uuidString: "0000000A-0000-0000-0000-00000000000A") ?? UUID()
    private static let projectQ = UUID(uuidString: "0000000B-0000-0000-0000-00000000000B") ?? UUID()

    private struct Fixture {
        let registry: EnvironmentRegistry
        let store: FakeEnvironmentVariableStore
        let secure: FakeSecureValueStore
        let log: EnvironmentStoreEventLog
    }

    /// Seeds `rows` (and, for each `(row, value)` in `secureValues`, the
    /// secure item under the row's account), builds the registry, and loads.
    private func makeFixture(
        rows: [EnvironmentVariableRecord] = [],
        secureValues: [(EnvironmentVariableRecord, String)] = [],
        isReadOnly: Bool = false,
        sweepPermitted: Bool = true
    ) -> Fixture {
        let log = EnvironmentStoreEventLog()
        let store = FakeEnvironmentVariableStore(eventLog: log)
        let secure = FakeSecureValueStore(eventLog: log)
        for row in rows { store.seed(row) }
        for (row, value) in secureValues { secure.seed(account: row.id.environmentAccount, value: value) }
        let registry = EnvironmentRegistry(store: store, secureStore: secure, isReadOnly: isReadOnly, sweepPermitted: sweepPermitted)
        registry.load()
        return Fixture(registry: registry, store: store, secure: secure, log: log)
    }

    private static func plain(_ name: String, _ value: String, project: UUID? = nil) -> EnvironmentVariableRecord {
        EnvironmentVariableRecord(projectId: project, name: name, value: value, isSecure: false)
    }

    private static func secureRow(_ name: String, project: UUID? = nil) -> EnvironmentVariableRecord {
        EnvironmentVariableRecord(projectId: project, name: name, value: nil, isSecure: true)
    }

    private static func entries(_ result: Result<[EnvironmentEntry], UserEnvironmentFailure>) -> [EnvironmentEntry]? {
        if case .success(let entries) = result { return entries }
        return nil
    }

    private static func failure(_ result: Result<[EnvironmentEntry], UserEnvironmentFailure>) -> (name: String, scope: String, status: String)? {
        if case .failure(.secureValueUnavailable(let name, let scope, let status)) = result { return (name, scope, status) }
        return nil
    }

    private static func isFailure(_ result: Result<Void, SecureValueError>) -> Bool {
        if case .failure = result { return true }
        return false
    }

    // MARK: - V13: secure values are read at spawn, fresh, without a prompt

    /// **Row V13.** A secure variable's value comes from the secure store
    /// at resolve time, every time: changing the item between two resolves
    /// changes the second result. Every read passes
    /// `allowUserInteraction: false` (row V14: the spawn path never blocks
    /// on a prompt). Entries are sorted by name (`PLAIN` < `TOKEN`).
    ///
    /// Production edit that makes this fail: cache the value on the record
    /// or in the registry; read with interaction allowed; or skip secure
    /// rows.
    @Test func aSecureValueIsReadAtSpawnFromTheSecureStore() {
        let token = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [token, Self.plain("PLAIN", "p")], secureValues: [(token, "fixture-secret-1")])

        let first = fixture.registry.resolvedEntries(forProject: nil)
        fixture.secure.seed(account: token.id.environmentAccount, value: "fixture-secret-2")
        let second = fixture.registry.resolvedEntries(forProject: nil)

        #expect(Self.entries(first) == [EnvironmentEntry("PLAIN", "p"), EnvironmentEntry("TOKEN", "fixture-secret-1")])
        #expect(Self.entries(second) == [EnvironmentEntry("PLAIN", "p"), EnvironmentEntry("TOKEN", "fixture-secret-2")])
        #expect(fixture.secure.reads.count == 2)
        #expect(fixture.secure.reads.allSatisfy { !$0.allowUserInteraction })
        #expect(fixture.secure.reads.allSatisfy { $0.account == token.id.environmentAccount })
    }

    // MARK: - V14, V15: a read failure refuses, naming the variable

    /// **Rows V14 and V15, property SP-V5.** A secure read that is denied,
    /// or whose item was deleted outside KlassTerm, fails the whole
    /// resolve with `.secureValueUnavailable` naming the variable, never a
    /// success missing it. The status carries the error: the OSStatus for a
    /// denial, "not found" for a missing item.
    ///
    /// Production edit that makes this fail: treat a read failure as "skip
    /// this variable"; or report a different variable's name.
    @Test func aSecureReadFailureRefusesTheSpawnNamingTheVariable() throws {
        let denied = Self.secureRow("API_TOKEN")
        let deniedFixture = makeFixture(rows: [denied, Self.plain("OTHER", "o")], secureValues: [(denied, "fixture-secret")])
        deniedFixture.secure.readFailures[denied.id.environmentAccount] = .denied(-25_293)

        let deniedFailure = try #require(Self.failure(deniedFixture.registry.resolvedEntries(forProject: nil)), "a denied read must fail the resolve")
        #expect(deniedFailure.name == "API_TOKEN")
        #expect(deniedFailure.status.contains("-25293"), "status was \(deniedFailure.status)")

        // Row V15: the row exists, the item does not.
        let missing = Self.secureRow("API_TOKEN")
        let missingFixture = makeFixture(rows: [missing])
        let missingFailure = try #require(Self.failure(missingFixture.registry.resolvedEntries(forProject: nil)), "a missing item must fail the resolve")
        #expect(missingFailure.name == "API_TOKEN")
        #expect(missingFailure.status.lowercased().contains("not found"), "status was \(missingFailure.status)")
    }

    // MARK: - V16: only the effective variable is read

    /// **Row V16.** A project value overrides a global SECURE variable whose
    /// read would fail. Only the effective variable is read, so the project's
    /// pane resolves, and the global item is never touched. Control in the
    /// same body: a pane with no project does get the failure, which proves
    /// the global really is unreadable.
    ///
    /// Production edit that makes this fail: read every secure row before
    /// applying precedence.
    @Test func anOverriddenSecureGlobalIsNeverRead() {
        let global = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [global, Self.plain("TOKEN", "project-value", project: Self.projectP)])
        fixture.secure.readFailures[global.id.environmentAccount] = .denied(-25_293)

        #expect(Self.entries(fixture.registry.resolvedEntries(forProject: Self.projectP)) == [EnvironmentEntry("TOKEN", "project-value")])
        #expect(fixture.secure.reads.isEmpty, "the overridden global was read: \(fixture.secure.reads.map(\.account))")

        #expect(Self.failure(fixture.registry.resolvedEntries(forProject: nil))?.name == "TOKEN")
    }

    // MARK: - V2, V3 at the registry

    /// **Rows V2 and V3 through the registry.** Project P's pane gets P's
    /// `FOO`; a pane with no project, and a pane of an unrelated project Q,
    /// get the global `FOO`. P's rows never leak into Q.
    ///
    /// Production edit that makes this fail: select project rows by
    /// `projectId != nil` instead of `== projectID`; or let global win.
    @Test func resolvedEntriesApplyProjectOverGlobal() {
        let fixture = makeFixture(rows: [
            Self.plain("FOO", "g"),
            Self.plain("BAR", "b"),
            Self.plain("FOO", "p", project: Self.projectP),
            Self.plain("ONLY_P", "1", project: Self.projectP),
        ])

        #expect(Self.entries(fixture.registry.resolvedEntries(forProject: Self.projectP)) == [
            EnvironmentEntry("BAR", "b"), EnvironmentEntry("FOO", "p"), EnvironmentEntry("ONLY_P", "1"),
        ])
        #expect(Self.entries(fixture.registry.resolvedEntries(forProject: nil)) == [EnvironmentEntry("BAR", "b"), EnvironmentEntry("FOO", "g")])
        #expect(Self.entries(fixture.registry.resolvedEntries(forProject: Self.projectQ)) == [EnvironmentEntry("BAR", "b"), EnvironmentEntry("FOO", "g")])
    }

    // MARK: - V6: a stored reserved name is skipped and reported

    /// **Row V6.** A stored row with a reserved name (hand-edited, or
    /// reserved by a later build) is never applied, and Settings can say
    /// why: "reserved in this version, not applied". A reserved SECURE row
    /// is not even read. Its valid neighbour applies and has no reason.
    ///
    /// Production edit that makes this fail: apply stored rows without the
    /// merge-time filter; read secure rows before filtering; or drop the
    /// reason.
    @Test func aStoredReservedNameIsSkippedAtMergeAndReported() {
        let path = Self.plain("PATH", "/evil")
        let ok = Self.plain("OK", "1")
        let marker = Self.secureRow("CLAUDECODE")
        let fixture = makeFixture(rows: [path, ok, marker], secureValues: [(marker, "1")])

        #expect(Self.entries(fixture.registry.resolvedEntries(forProject: nil)) == [EnvironmentEntry("OK", "1")])
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.registry.notAppliedReason(for: path.id) == "reserved in this version, not applied")
        #expect(fixture.registry.notAppliedReason(for: marker.id) == "reserved in this version, not applied")
        #expect(fixture.registry.notAppliedReason(for: ok.id) == nil)
    }

    // MARK: - V5, V10: refusals at save store nothing

    /// **Row V5 ("nothing is stored") and its permit.** A reserved name is
    /// refused with its reason and neither store is written; an ordinary
    /// name in the same registry is stored.
    ///
    /// Production edit that makes this fail: write before validating; or
    /// skip validation in `add`.
    @Test func aReservedNameIsRefusedAndNothingIsStored() {
        let fixture = makeFixture()

        let refusal = fixture.registry.add(name: "PATH", value: "/evil", isSecure: true, projectID: nil)
        if case .reserved = refusal {} else {
            Issue.record("expected .reserved, got \(String(describing: refusal))")
        }
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.secure.writeCount == 0)

        #expect(fixture.registry.add(name: "FOO", value: "1", isSecure: false, projectID: nil) == nil)
        #expect(fixture.store.rows.map(\.name) == ["FOO"])
    }

    /// **Row V10 at the registry.** The same name twice in one scope is
    /// refused; the same name in another scope is not. The global scope is
    /// one scope (the unique index's `IFNULL(projectId, '')`).
    ///
    /// Production edit that makes this fail: compute `existingInScope`
    /// across every scope, or not at all.
    @Test func aDuplicateNameInOneScopeIsRefusedByTheRegistry() {
        let fixture = makeFixture()

        #expect(fixture.registry.add(name: "FOO", value: "1", isSecure: false, projectID: nil) == nil)
        #expect(fixture.registry.add(name: "FOO", value: "2", isSecure: false, projectID: nil) == .duplicateInScope)
        #expect(fixture.registry.add(name: "FOO", value: "3", isSecure: false, projectID: Self.projectP) == nil)
        #expect(fixture.store.rows.count == 2)
    }

    // MARK: - V17: a new secure variable

    /// **Row V17, the success path.** Keychain first, then the row: the row
    /// is `isSecure` with a `nil` value; the item holds the value under the
    /// row id as a lowercase UUID string; the label names the variable and
    /// carries no value. A plain variable in the same body goes to the
    /// database only.
    ///
    /// Production edit that makes this fail: store the value on the secure
    /// row; key the item by name or by an uppercase id; write the row first;
    /// put the value in the label.
    @Test func aNewSecureVariableGoesToTheKeychainAndARowWithNoValue() throws {
        let fixture = makeFixture()

        #expect(fixture.registry.add(name: "API_TOKEN", value: "fixture-secret", isSecure: true, projectID: nil) == nil)
        let row = try #require(fixture.store.rows.first, "no row was inserted")
        #expect(row.isSecure)
        #expect(row.value == nil)
        #expect(fixture.secure.items == [row.id.environmentAccount: "fixture-secret"])
        let label = try #require(fixture.secure.labels[row.id.environmentAccount])
        #expect(label.contains("API_TOKEN"))
        #expect(!label.contains("fixture-secret"))
        #expect(fixture.log.events == ["secure.write", "store.insert"])

        #expect(fixture.registry.add(name: "PLAIN", value: "p", isSecure: false, projectID: nil) == nil)
        #expect(fixture.store.rows.last?.value == "p")
        #expect(fixture.secure.writeCount == 1)
    }

    /// **Row V17, compensation, under the tombstone rule** (coordinator
    /// decision: KlassTerm never deletes a Keychain item it did not
    /// explicitly mark for deletion). The Keychain write succeeds and the
    /// row insert throws: with no row to share a transaction with, a
    /// tombstone is recorded on its own, then the item is deleted, then the
    /// tombstone is removed. `add` reports the failure. Second arm: the
    /// compensating delete fails, so the tombstone stays and the next sweep
    /// deletes the item.
    ///
    /// Production edit that makes this fail: delete the item without a
    /// tombstone; drop the tombstone before the delete succeeds; or return
    /// `nil` on a failed insert.
    @Test func aFailedRowInsertRemovesTheKeychainItem() throws {
        let fixture = makeFixture()
        fixture.store.insertFailuresRemaining = 1

        let refusal = fixture.registry.add(name: "API_TOKEN", value: "fixture-secret", isSecure: true, projectID: nil)

        if case .saveFailed = refusal {} else {
            Issue.record("expected .saveFailed, got \(String(describing: refusal))")
        }
        #expect(fixture.secure.writeCount == 1, "premise: the Keychain write happened first")
        #expect(fixture.secure.items.isEmpty)
        #expect(fixture.store.rows.isEmpty)
        #expect(fixture.store.tombstones.isEmpty)
        #expect(fixture.log.events == ["secure.write", "store.insert", "store.insertTombstone", "secure.delete", "store.deleteTombstone"])

        let failing = makeFixture()
        failing.store.insertFailuresRemaining = 1
        failing.secure.deleteFailuresRemaining = 1
        _ = failing.registry.add(name: "API_TOKEN", value: "fixture-secret", isSecure: true, projectID: nil)
        let account = try #require(failing.secure.items.keys.first, "premise: the failed compensating delete left the item")
        #expect(failing.store.tombstones == [account])
        failing.registry.sweepOrphanedSecureValues()
        #expect(failing.secure.items.isEmpty)
        #expect(failing.store.tombstones.isEmpty)
    }

    // MARK: - V18: toggle plain to secure

    /// **Row V18, the success path (the fake half; the byte scan is in
    /// `EnvironmentVariableMigrationTests`).** Keychain write, then one row
    /// update to `value = NULL, isSecure = 1` that also clears any pending
    /// tombstone for the account (re-review finding E, pinned as ALWAYS
    /// the clearing update, so no separate tombstone read is needed), then
    /// the WAL checkpoint, in that order.
    ///
    /// Production edit that makes this fail: update the row before writing
    /// the item; leave the value on the row; update without clearing the
    /// tombstone; skip the checkpoint.
    @Test func togglingToSecureMovesTheValueAndCheckpoints() throws {
        let row = Self.plain("TOKEN", "fixture-secret")
        let fixture = makeFixture(rows: [row])

        let result = fixture.registry.setSecure(id: row.id, true)

        #expect(!Self.isFailure(result))
        let stored = try #require(fixture.store.row(id: row.id))
        #expect(stored.isSecure)
        #expect(stored.value == nil)
        #expect(fixture.secure.items == [row.id.environmentAccount: "fixture-secret"])
        #expect(fixture.log.events == ["secure.write", "store.updateClearingTombstone", "store.checkpoint"])
    }

    /// **Re-review finding E.** An account with a tombstone still pending
    /// (an earlier toggle to plain whose Keychain delete failed) is toggled
    /// secure again. The row update clears that tombstone in the same store
    /// operation, so after success no tombstone marks the now-live item,
    /// and a sweep (here, one from a second registry instance over the same
    /// stores) leaves it alone.
    ///
    /// Production edit that makes this fail: toggle to secure with the plain
    /// `update(_:)`, leaving the stale tombstone in place.
    @Test func togglingToSecureClearsAPendingTombstone() {
        let row = Self.plain("TOKEN", "fixture-secret")
        let fixture = makeFixture(rows: [row])
        fixture.store.seedTombstone(row.id.environmentAccount)

        #expect(!Self.isFailure(fixture.registry.setSecure(id: row.id, true)))

        #expect(fixture.store.tombstones.isEmpty)
        let other = EnvironmentRegistry(store: fixture.store, secureStore: fixture.secure, isReadOnly: false, sweepPermitted: true)
        other.load()
        other.sweepOrphanedSecureValues()
        #expect(fixture.secure.items == [row.id.environmentAccount: "fixture-secret"])
    }

    /// **Row V18, compensation (fixture 6.4, "failing row").** The item is
    /// written, the row update throws: the item is deleted, the row is still
    /// plain with its value, and the result is a failure.
    ///
    /// Second arm (coordinator decision 4): if that compensating delete
    /// fails, a tombstone is recorded and the next sweep deletes the item.
    /// End states are pinned, not the event order: tombstone-then-delete
    /// and delete-then-tombstone-on-failure both satisfy the decision.
    ///
    /// Production edit that makes this fail: skip the compensating delete;
    /// report success; or drop the item on the floor when the compensating
    /// delete fails.
    @Test func aFailedSecureToggleRemovesTheKeychainItem() throws {
        let row = Self.plain("TOKEN", "fixture-secret")
        let fixture = makeFixture(rows: [row])
        fixture.store.updateFailuresRemaining = 1

        let result = fixture.registry.setSecure(id: row.id, true)

        #expect(Self.isFailure(result))
        #expect(fixture.secure.writeCount == 1, "premise: the Keychain write happened first")
        #expect(fixture.secure.items.isEmpty)
        let stored = try #require(fixture.store.row(id: row.id))
        #expect(!stored.isSecure)
        #expect(stored.value == "fixture-secret")
        #expect(fixture.store.tombstones.isEmpty)

        // Coordinator decision 4: the compensating delete itself fails. A
        // tombstone is recorded, so the sweep finishes it (the row is plain,
        // so no stored SECURE row references the account).
        let failing = makeFixture(rows: [row])
        failing.store.updateFailuresRemaining = 1
        failing.secure.deleteFailuresRemaining = 1
        #expect(Self.isFailure(failing.registry.setSecure(id: row.id, true)))
        try #require(failing.secure.items[row.id.environmentAccount] != nil, "premise: the failed compensating delete left the item")
        #expect(failing.store.tombstones == [row.id.environmentAccount])
        failing.registry.sweepOrphanedSecureValues()
        #expect(failing.secure.items.isEmpty)
        #expect(failing.store.tombstones.isEmpty)
    }

    // MARK: - V19: toggle secure to plain

    /// **Row V19, the success path, under the tombstone rule.** Read the
    /// item (never with interaction allowed), then one row update to the
    /// value with `isSecure = 0` that records a tombstone for the account in
    /// the same transaction, then delete the item, then remove the
    /// tombstone.
    ///
    /// Production edit that makes this fail: skip the Keychain delete;
    /// delete before the row carries the value; update without the
    /// tombstone; or read with interaction allowed.
    @Test func togglingToPlainRemovesTheKeychainItem() throws {
        let row = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [row], secureValues: [(row, "fixture-secret")])

        let result = fixture.registry.setSecure(id: row.id, false)

        #expect(!Self.isFailure(result))
        let stored = try #require(fixture.store.row(id: row.id))
        #expect(!stored.isSecure)
        #expect(stored.value == "fixture-secret")
        #expect(fixture.secure.items.isEmpty)
        #expect(fixture.store.tombstones.isEmpty)
        #expect(fixture.log.events == ["secure.read", "store.updateTombstoning", "secure.delete", "store.deleteTombstone"])
        #expect(fixture.secure.reads.allSatisfy { !$0.allowUserInteraction })
    }

    /// **Row V19, step 1 aborts.** The Keychain read fails: nothing changes,
    /// the row stays secure, the item stays, the result is a failure, and no
    /// tombstone is written.
    ///
    /// Production edit that makes this fail: write an empty value to the
    /// row when the read fails.
    @Test func aFailedKeychainReadAbortsTheToggleToPlain() throws {
        let row = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [row], secureValues: [(row, "fixture-secret")])
        fixture.secure.readFailures[row.id.environmentAccount] = .interactionRequired

        let result = fixture.registry.setSecure(id: row.id, false)

        #expect(Self.isFailure(result))
        #expect(fixture.store.updateCount == 0)
        let stored = try #require(fixture.store.row(id: row.id))
        #expect(stored.isSecure)
        #expect(stored.value == nil)
        #expect(fixture.secure.items[row.id.environmentAccount] == "fixture-secret")
        #expect(fixture.store.tombstones.isEmpty)
    }

    /// **Row V19, step 3 fails, under the tombstone rule.** The row is plain
    /// with its value; the item survives the failed delete and its tombstone
    /// stays; the next sweep deletes the item (the account is tombstoned and
    /// no stored secure row references it) and removes the tombstone,
    /// without ever listing the Keychain.
    ///
    /// Production edit that makes this fail: remove the tombstone when the
    /// delete fails; or sweep by enumerating the Keychain.
    @Test func aFailedKeychainDeleteIsSweptLater() throws {
        let row = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [row], secureValues: [(row, "fixture-secret")])
        fixture.secure.deleteFailuresRemaining = 1

        _ = fixture.registry.setSecure(id: row.id, false)

        let stored = try #require(fixture.store.row(id: row.id))
        #expect(!stored.isSecure)
        #expect(stored.value == "fixture-secret")
        try #require(fixture.secure.items[row.id.environmentAccount] != nil, "premise: the failed delete left the item behind")
        #expect(fixture.store.tombstones == [row.id.environmentAccount])

        fixture.registry.sweepOrphanedSecureValues()

        #expect(fixture.secure.items.isEmpty)
        #expect(fixture.store.tombstones.isEmpty)
    }

    // MARK: - V20: delete

    /// **Row V20, under the tombstone rule.** The row delete and the
    /// tombstone are one transaction; then the item is deleted; then the
    /// tombstone is removed. Second arm: a failed item delete leaves the
    /// tombstone, and the sweep deletes the item.
    ///
    /// Production edit that makes this fail: delete the item first; delete
    /// the row without a tombstone; skip the item delete.
    @Test func deletingASecureVariableRemovesItsItem() {
        let row = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [row], secureValues: [(row, "fixture-secret")])

        fixture.registry.delete(id: row.id)

        #expect(fixture.store.rows.isEmpty)
        #expect(fixture.secure.items.isEmpty)
        #expect(fixture.store.tombstones.isEmpty)
        #expect(fixture.log.events == ["store.deleteTombstoning", "secure.delete", "store.deleteTombstone"])

        let second = Self.secureRow("OTHER")
        let failing = makeFixture(rows: [second], secureValues: [(second, "fixture-secret")])
        failing.secure.deleteFailuresRemaining = 1
        failing.registry.delete(id: second.id)
        #expect(failing.store.rows.isEmpty)
        #expect(failing.secure.items.count == 1, "premise: the failed delete left the item behind")
        #expect(failing.store.tombstones == [second.id.environmentAccount])
        failing.registry.sweepOrphanedSecureValues()
        #expect(failing.secure.items.isEmpty)
        #expect(failing.store.tombstones.isEmpty)
    }

    /// **The tombstone is removed on `.notFound` too.** An item already gone
    /// (deleted in Keychain Access) makes the delete report `.notFound`; the
    /// deletion is complete, so no tombstone is left for the sweep.
    ///
    /// Production edit that makes this fail: keep the tombstone unless the
    /// delete returned success.
    @Test func aDeleteOfAnAlreadyMissingItemLeavesNoTombstone() {
        let row = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [row])
        fixture.secure.reportsNotFoundOnDelete = true

        fixture.registry.delete(id: row.id)

        #expect(fixture.store.rows.isEmpty)
        #expect(fixture.secure.deleteCount == 1, "premise: the delete was attempted")
        #expect(fixture.store.tombstones.isEmpty)
        #expect(fixture.log.events == ["store.deleteTombstoning", "secure.delete", "store.deleteTombstone"])
    }

    // MARK: - V22, V23: the sweep (tombstones only)

    /// **Row V22, rewritten for the tombstone rule (replaces SP-V6's "the
    /// sweep deletes every orphan").** Items:
    /// - A: a stored secure row, not tombstoned: kept.
    /// - B: tombstoned, no row: deleted, tombstone removed.
    /// - C: no row and NOT tombstoned (an item this build never marked, for
    ///   example one whose rows were lost with a quarantined database):
    ///   kept. This is the data-loss regression.
    /// - D: tombstoned but a stored secure row still references it: kept.
    /// - E: tombstoned, item already gone: tombstone removed.
    /// The sweep never lists the Keychain and never reads a value.
    ///
    /// Production edit that makes this fail: enumerate the Keychain
    /// (`allAccounts()`) and delete every unreferenced account; or delete a
    /// tombstoned account a row still references.
    @Test func theSweepDeletesOnlyTombstonedUnreferencedItems() {
        let rowA = Self.secureRow("A_SECURE")
        let rowD = Self.secureRow("D_REFERENCED")
        let accountB = UUID().environmentAccount
        let accountC = UUID().environmentAccount
        let accountE = UUID().environmentAccount
        let fixture = makeFixture(rows: [rowA, rowD], secureValues: [(rowA, "a"), (rowD, "d")])
        fixture.secure.seed(account: accountB, value: "b")
        fixture.secure.seed(account: accountC, value: "c")
        fixture.store.seedTombstone(accountB)
        fixture.store.seedTombstone(rowD.id.environmentAccount)
        fixture.store.seedTombstone(accountE)

        fixture.registry.sweepOrphanedSecureValues()

        #expect(fixture.secure.items == [rowA.id.environmentAccount: "a", accountC: "c", rowD.id.environmentAccount: "d"])
        #expect(!fixture.store.tombstones.contains(accountB))
        #expect(!fixture.store.tombstones.contains(accountE))
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.secure.writeCount == 0)
    }

    /// **A project removal that failed to persist deletes nothing.**
    /// `prepareForProjectRemoval` tombstones P's secure accounts (read from
    /// the store); the removal then fails, so P's rows are still stored; the
    /// sweep finds every tombstoned account still referenced and deletes
    /// nothing. An untracked item beside it (no row, no tombstone) survives
    /// too.
    ///
    /// Production edit that makes this fail: skip the re-read and trust the
    /// tombstones alone; or tombstone from the in-memory list without
    /// reading the store; or never tombstone at all (the tombstone
    /// assertion).
    @Test func aTombstoneForAStillReferencedAccountDeletesNothing() {
        let projectRow = Self.secureRow("P_TOKEN", project: Self.projectP)
        let untracked = UUID().environmentAccount
        let fixture = makeFixture(rows: [projectRow], secureValues: [(projectRow, "p")])
        fixture.secure.seed(account: untracked, value: "u")

        fixture.registry.prepareForProjectRemoval(projectID: Self.projectP)
        #expect(fixture.store.tombstones == [projectRow.id.environmentAccount])
        fixture.registry.sweepOrphanedSecureValues()

        #expect(fixture.secure.items == [projectRow.id.environmentAccount: "p", untracked: "u"])
    }

    /// **Re-review finding D.** A read-only registry writes nothing when a
    /// project is about to be removed: no tombstone, and no store call at
    /// all. Control in the same body: a writable registry over the same kind
    /// of fixture does tombstone the project's secure account.
    ///
    /// Production edit that makes this fail: drop the `isReadOnly` guard
    /// from `prepareForProjectRemoval(projectID:)`.
    @Test func aReadOnlyRegistryRecordsNoTombstoneOnProjectRemoval() {
        let projectRow = Self.secureRow("P_TOKEN", project: Self.projectP)
        let readOnly = makeFixture(rows: [projectRow], secureValues: [(projectRow, "p")], isReadOnly: true)

        readOnly.registry.prepareForProjectRemoval(projectID: Self.projectP)

        #expect(!readOnly.log.events.contains("store.tombstoneProject"))
        #expect(readOnly.store.tombstones.isEmpty)

        let writable = makeFixture(rows: [projectRow], secureValues: [(projectRow, "p")])
        writable.registry.prepareForProjectRemoval(projectID: Self.projectP)
        #expect(writable.store.tombstones == [projectRow.id.environmentAccount])
    }

    /// **A failed store re-read sweeps nothing.** Two arms: the rows cannot
    /// be re-read, or the tombstones cannot. In both, a tombstoned,
    /// unreferenced item survives, and so does an untracked one.
    ///
    /// Production edit that makes this fail: treat a failed read as "no
    /// rows" or "no tombstones and enumerate instead".
    @Test func aFailedStoreReReadSweepsNothing() {
        let account = UUID().environmentAccount
        let untracked = UUID().environmentAccount

        let rowsFail = makeFixture()
        rowsFail.secure.seed(account: account, value: "t")
        rowsFail.secure.seed(account: untracked, value: "u")
        rowsFail.store.seedTombstone(account)
        rowsFail.store.loadError = FakeEnvironmentStoreError(operation: "re-read")
        rowsFail.registry.sweepOrphanedSecureValues()
        #expect(rowsFail.secure.items.count == 2)

        let tombstonesFail = makeFixture()
        tombstonesFail.secure.seed(account: account, value: "t")
        tombstonesFail.secure.seed(account: untracked, value: "u")
        tombstonesFail.store.seedTombstone(account)
        tombstonesFail.store.tombstoneLoadError = FakeEnvironmentStoreError(operation: "tombstones")
        tombstonesFail.registry.sweepOrphanedSecureValues()
        #expect(tombstonesFail.secure.items.count == 2)
        #expect(tombstonesFail.secure.deleteCount == 0)
    }

    /// **Coordinator test 1, second half: another registry instance.**
    /// Registry B loaded before registry A added a secure variable over the
    /// same stores. B's sweep must not delete A's new item: it was never
    /// tombstoned, and B re-reads the rows rather than trusting its stale
    /// list. B never lists the Keychain.
    ///
    /// Production edit that makes this fail: sweep by enumerating the
    /// Keychain against B's in-memory `variables`.
    @Test func aStaleRegistrysSweepNeverDeletesANewItem() throws {
        let store = FakeEnvironmentVariableStore()
        let secure = FakeSecureValueStore()
        let registryA = EnvironmentRegistry(store: store, secureStore: secure, isReadOnly: false, sweepPermitted: true)
        let registryB = EnvironmentRegistry(store: store, secureStore: secure, isReadOnly: false, sweepPermitted: true)
        registryA.load()
        registryB.load()

        #expect(registryA.add(name: "NEW_TOKEN", value: "fixture-secret", isSecure: true, projectID: nil) == nil)
        let row = try #require(store.rows.first, "premise: A stored the row")
        registryB.sweepOrphanedSecureValues()

        #expect(secure.items[row.id.environmentAccount] == "fixture-secret")
    }

    /// **Row V23, property SP-V7, as amended by coordinator decision 3
    /// (follow R11).** The sweep's permission, decided from the database: a
    /// read-only database and the in-memory fallback are refused; a clean
    /// database is permitted, and so is a QUARANTINED one (a real corrupt
    /// file, opened through `KlassTermDatabase.open`), which R11 makes
    /// fresh and writable and whose tombstone-only sweep has nothing to
    /// delete. Then the registry honours it: built with
    /// `sweepPermitted: false`, it leaves a TOMBSTONED, unreferenced item
    /// untouched, while the same fixture with `true` deletes it.
    ///
    /// Production edit that makes this fail: drop the read-only guard; keep
    /// refusing on `openWarning` (the quarantine arm); or ignore
    /// `sweepPermitted` in the registry.
    @Test func theSweepRunsOnlyAgainstAWritableDatabase() throws {
        let dir = TestScratch.root.appendingPathComponent("klassterm-env-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let corruptURL = dir.appendingPathComponent("corrupt/klassterm.sqlite")
        try FileManager.default.createDirectory(at: corruptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 8_192).write(to: corruptURL)
        let quarantined = try KlassTermDatabase.open(fileURL: corruptURL, legacyRegistryURL: nil)
        try #require(quarantined.openWarning != nil, "premise: a corrupt file is quarantined with a warning")

        let clean = try KlassTermDatabase.open(fileURL: dir.appendingPathComponent("clean/klassterm.sqlite"), legacyRegistryURL: nil)
        try #require(clean.openWarning == nil && !clean.isReadOnly, "premise: a fresh database opens clean")

        let placeholder = KlassTermDatabase.inMemoryPlaceholder()
        let readOnly = KlassTermDatabase(queue: placeholder.queue, isReadOnly: true, openWarning: nil)
        let inMemoryFallback = KlassTermDatabase(queue: placeholder.queue, isReadOnly: true, openWarning: "Working in-memory for this session only")

        #expect(EnvironmentRegistry.sweepPermitted(for: quarantined) == true)
        #expect(!quarantined.isReadOnly, "premise: R11 makes a quarantined database writable")
        #expect(EnvironmentRegistry.sweepPermitted(for: readOnly) == false)
        #expect(EnvironmentRegistry.sweepPermitted(for: inMemoryFallback) == false)
        #expect(EnvironmentRegistry.sweepPermitted(for: clean) == true)

        let orphan = UUID().environmentAccount
        let refused = makeFixture(sweepPermitted: false)
        refused.secure.seed(account: orphan, value: "kept")
        refused.store.seedTombstone(orphan)
        refused.registry.sweepOrphanedSecureValues()
        #expect(refused.secure.items == [orphan: "kept"])
        #expect(refused.secure.deleteCount == 0)

        let permitted = makeFixture(sweepPermitted: true)
        permitted.secure.seed(account: orphan, value: "gone")
        permitted.store.seedTombstone(orphan)
        permitted.registry.sweepOrphanedSecureValues()
        #expect(permitted.secure.items.isEmpty)
    }

    /// **R11, mirrored.** A registry whose `load()` failed is read-only and
    /// never sweeps, even a tombstoned, unreferenced item. Control: the same
    /// tombstoned item in a registry that loaded is swept.
    ///
    /// Production edit that makes this fail: leave `isReadOnly` false after
    /// a failed load; or sweep after a failed load.
    @Test func aRegistryWhoseLoadFailedNeverSweeps() {
        let store = FakeEnvironmentVariableStore()
        store.loadError = FakeEnvironmentStoreError(operation: "load")
        let secure = FakeSecureValueStore()
        let account = UUID().environmentAccount
        secure.seed(account: account, value: "kept")
        store.seedTombstone(account)
        let registry = EnvironmentRegistry(store: store, secureStore: secure, isReadOnly: false, sweepPermitted: true)

        registry.load()
        registry.sweepOrphanedSecureValues()

        #expect(registry.isReadOnly)
        #expect(secure.items.count == 1)
        #expect(registry.add(name: "FOO", value: "1", isSecure: false, projectID: nil) == .readOnly)

        let loaded = makeFixture()
        loaded.secure.seed(account: account, value: "gone")
        loaded.store.seedTombstone(account)
        loaded.registry.sweepOrphanedSecureValues()
        #expect(loaded.secure.items.isEmpty)
    }

    // MARK: - Review finding 4: secure values count by valueBytes

    /// **Review finding 4.** The pane-effective total counts a secure
    /// variable by its stored `valueBytes`, not as an empty value.
    ///
    /// Fixture (2-byte names; a 32,000-byte value contributes
    /// 2 + 1 + 32,000 = 32,003):
    /// - Global plain `G1`...`G7`: 7 x 32,003 = 224,021.
    /// - Global secure `S1`, `valueBytes` 32,000: 32,003.
    /// - Total 256,024. Counting the secure value as empty (2 + 1 + 0 = 3)
    ///   would make it 224,024.
    ///
    /// Steps:
    /// 1. Add plain `PX` with 6,118 bytes (2 + 1 + 6,118 = 6,121):
    ///    256,024 + 6,121 = 262,145, refused `.totalTooLarge(6_120)`
    ///    (262,144 - 256,024). Plain bytes alone (224,024 + 6,121 =
    ///    230,145) would pass.
    /// 2. Add `PX` with 6,117 bytes (6,120): exactly 262,144, permitted.
    ///
    /// Production edit that makes this fail: count a secure row as
    /// `value ?? ""`.
    @Test func theTotalCapCountsSecureValuesByTheirStoredLength() {
        var rows = (1...7).map { Self.plain("G\($0)", String(repeating: "g", count: 32_000)) }
        rows.append(EnvironmentVariableRecord(projectId: nil, name: "S1", value: nil, isSecure: true, valueBytes: 32_000))
        let fixture = makeFixture(rows: rows)

        #expect(fixture.registry.add(name: "PX", value: String(repeating: "x", count: 6_118), isSecure: false, projectID: nil) == .totalTooLarge(6_120))
        #expect(fixture.registry.add(name: "PX", value: String(repeating: "x", count: 6_117), isSecure: false, projectID: nil) == nil)
    }

    /// **Review finding 4, the recording side.** Every path that puts a
    /// value in the Keychain records its UTF-8 length on the row: a secure
    /// add, a toggle to secure, and a secure value update. The values are
    /// multi-byte (`é`, 2 bytes in UTF-8), so a character count is caught.
    ///
    /// Production edit that makes this fail: leave `valueBytes` nil; or
    /// record `value.count`.
    @Test func aSecureRowRecordsItsValueBytes() throws {
        let fixture = makeFixture(rows: [Self.plain("PLAIN", "\u{00E9}\u{00E9}\u{00E9}")])

        #expect(fixture.registry.add(name: "ADDED", value: String(repeating: "\u{00E9}", count: 5), isSecure: true, projectID: nil) == nil)
        let added = try #require(fixture.store.rows.first { $0.name == "ADDED" })
        #expect(added.valueBytes == 10)

        let plain = try #require(fixture.store.rows.first { $0.name == "PLAIN" })
        _ = fixture.registry.setSecure(id: plain.id, true)
        #expect(fixture.store.row(id: plain.id)?.valueBytes == 6)

        #expect(fixture.registry.update(id: added.id, name: nil, value: String(repeating: "\u{00E9}", count: 7)) == nil)
        #expect(fixture.store.row(id: added.id)?.valueBytes == 14)
    }

    // MARK: - Coordinator decision: no Keychain call may show a prompt

    /// **Coordinator decision (review finding 7): `allowUserInteraction` is
    /// false everywhere.** Every read the registry makes (spawn resolve,
    /// toggle to plain, Settings' "Check Keychain Access") passes `false`.
    ///
    /// Production edit that makes this fail: pass `true` from
    /// `setSecure(id:false)` or `checkKeychainAccess(scope:)`.
    @Test func noRegistryReadAllowsUserInteraction() {
        let token = Self.secureRow("TOKEN")
        let other = Self.secureRow("OTHER")
        let fixture = makeFixture(rows: [token, other], secureValues: [(token, "t"), (other, "o")])

        _ = fixture.registry.resolvedEntries(forProject: nil)
        _ = fixture.registry.checkKeychainAccess(scope: nil)
        _ = fixture.registry.setSecure(id: token.id, false)

        #expect(fixture.secure.reads.count >= 5, "premise: every path read (2 + 2 + 1), got \(fixture.secure.reads.count)")
        #expect(fixture.secure.reads.allSatisfy { !$0.allowUserInteraction })
    }

    // MARK: - Review finding 11: one notice per skipped reserved name

    /// **Review finding 11 (row V6's ".notice").** A stored reserved name
    /// skipped at merge emits exactly one notice per `load()`, however many
    /// spawns resolve afterwards; it names the variable and never its value.
    /// The valid neighbour emits none.
    ///
    /// Production edit that makes this fail: log per spawn; log the value;
    /// or never log.
    @Test func aStoredReservedNameEmitsOneNoticeNamingOnlyTheName() throws {
        let fixture = makeFixture(rows: [Self.plain("PATH", "/fixture-evil-path"), Self.plain("OK", "fixture-ok")])

        _ = fixture.registry.resolvedEntries(forProject: nil)
        _ = fixture.registry.resolvedEntries(forProject: Self.projectP)

        #expect(fixture.registry.skippedReservedNotices.count == 1)
        let notice = try #require(fixture.registry.skippedReservedNotices.first)
        #expect(notice.contains("PATH"))
        #expect(!notice.contains("fixture-evil-path"))
        #expect(!notice.contains("OK"))
    }

    // MARK: - Coordinator decision 1: a failed load

    /// The exact banner text, the coordinator's literal.
    static let loadFailureBanner = "Environment variables could not be loaded, so panes start without them."

    /// **Coordinator decision 1.** When `load()` fails, spawns still
    /// proceed with no user variables (`.success([])`, never a failure),
    /// every edit is refused `.readOnly`, and `loadFailure` is exactly the
    /// coordinator's sentence. The load error deliberately quotes a variable
    /// name and value (a GRDB row-decoding error can quote a row), and
    /// neither may reach the banner. Control in the same body: a registry
    /// that loads cleanly has no `loadFailure` and applies its rows.
    ///
    /// Production edit that makes this fail: refuse spawns after a failed
    /// load; leave edits open; interpolate the error into the banner; or
    /// word it differently.
    @Test func aFailedLoadStartsPanesWithoutVariablesAndSaysSo() {
        let store = FakeEnvironmentVariableStore()
        store.loadError = FakeEnvironmentStoreError(operation: "decode row API_TOKEN=fixture-secret")
        let secure = FakeSecureValueStore()
        let registry = EnvironmentRegistry(store: store, secureStore: secure, isReadOnly: false, sweepPermitted: true)

        registry.load()

        #expect(registry.resolvedEntries(forProject: nil) == .success([]))
        #expect(registry.resolvedEntries(forProject: UUID()) == .success([]))
        #expect(registry.isReadOnly)
        #expect(registry.add(name: "FOO", value: "1", isSecure: false, projectID: nil) == .readOnly)
        #expect(registry.loadFailure == Self.loadFailureBanner)
        #expect(!(registry.loadFailure ?? "").contains("API_TOKEN"))
        #expect(!(registry.loadFailure ?? "").contains("fixture-secret"))
        #expect(store.insertCount == 0)

        let clean = makeFixture(rows: [Self.plain("FOO", "1")])
        #expect(clean.registry.loadFailure == nil)
        #expect(Self.entries(clean.registry.resolvedEntries(forProject: nil)) == [EnvironmentEntry("FOO", "1")])
    }

    // MARK: - Coordinator decision 2: the total cap is pane-effective

    /// A string of exactly `bytes` ASCII bytes.
    private static func bytes(_ count: Int, _ character: Character = "a") -> String {
        String(repeating: character, count: count)
    }

    /// **Coordinator decision 2, project scope.** An edit in project P is
    /// checked against P's pane-effective total: global variables P does
    /// not override, plus P's variables after the edit. A variable
    /// contributes the UTF-8 bytes of `NAME=value` (name + 1 + value); the
    /// cap is 262,144.
    ///
    /// Fixture (every name is 2 bytes, so a 32,000-byte value contributes
    /// 2 + 1 + 32,000 = 32,003):
    /// - Global `G1`...`G7`, 32,000 bytes each: 7 x 32,003 = 224,021.
    /// - Project P: `G1` = `"x"` (2 + 1 + 1 = 4, overriding the global
    ///   `G1`), and `P1`, 32,000 bytes (32,003).
    /// - P's effective total: 6 x 32,003 (`G2`...`G7`) + 4 + 32,003
    ///   = 192,018 + 32,007 = 224,025.
    ///
    /// Steps, with the running total:
    /// 1. Add `PV` (32,000 bytes, 32,003): 224,025 + 32,003 = 256,028,
    ///    permitted. A total that ignored P's override of `G1` would be
    ///    224,021 + 4 + 32,003 + 32,003 = 288,031 and refuse it.
    /// 2. Add `PW` (6,114 bytes, 2 + 1 + 6,114 = 6,117): 262,145, one byte
    ///    over, refused `.totalTooLarge(6_116)` (262,144 - 256,028). A
    ///    total counting only P's own rows (4 + 3 x 32,003 = 96,013) would
    ///    permit it.
    /// 3. Add `PW` (6,113 bytes, 6,116): exactly 262,144, permitted.
    /// 4. Update `P1` to a different 32,000-byte value: the total is
    ///    unchanged, permitted (an update never counts old and new).
    /// 5. Update `P1` to 32,001 bytes (32,004): 262,145, refused
    ///    `.totalTooLarge(32_003)`, the budget left to `P1` itself
    ///    (262,144 - (262,144 - 32,003)).
    ///
    /// Production edit that makes this fail: check the scope's own rows
    /// only; count overridden globals; or count an updated variable's old
    /// and new value together.
    @Test func aProjectEditIsCheckedAgainstThatProjectsPaneTotal() throws {
        let projectP = Self.projectP
        var rows = (1...7).map { Self.plain("G\($0)", Self.bytes(32_000, "g")) }
        rows.append(Self.plain("G1", "x", project: projectP))
        let p1 = Self.plain("P1", Self.bytes(32_000, "p"), project: projectP)
        rows.append(p1)
        // Premise on the fixture's arithmetic.
        #expect(rows.reduce(0) { $0 + $1.name.utf8.count + 1 + ($1.value ?? "").utf8.count } == 224_021 + 4 + 32_003)
        let fixture = makeFixture(rows: rows)

        #expect(fixture.registry.add(name: "PV", value: Self.bytes(32_000), isSecure: false, projectID: projectP) == nil)
        #expect(fixture.registry.add(name: "PW", value: Self.bytes(6_114), isSecure: false, projectID: projectP) == .totalTooLarge(6_116))
        #expect(fixture.registry.add(name: "PW", value: Self.bytes(6_113), isSecure: false, projectID: projectP) == nil)
        #expect(fixture.registry.update(id: p1.id, name: nil, value: Self.bytes(32_000, "z")) == nil)
        #expect(fixture.registry.update(id: p1.id, name: nil, value: Self.bytes(32_001, "z")) == .totalTooLarge(32_003))
        #expect(fixture.store.rows.filter { $0.projectId == projectP }.map(\.name).sorted() == ["G1", "P1", "PV", "PW"])
    }

    /// **Coordinator decision 2, global scope.** A global edit is checked
    /// against the LARGEST pane-effective total over every project and the
    /// no-project case, each computed with that project's overrides.
    ///
    /// Fixture (2-byte names; 32,000 bytes contributes 32,003, 10,000
    /// contributes 10,003):
    /// - Global `G1`...`G6`, 32,000 each: 6 x 32,003 = 192,018. That is the
    ///   no-project total.
    /// - Project A: `A1` 32,000 (32,003) and `A2` 10,000 (10,003). A's total
    ///   = 192,018 + 32,003 + 10,003 = 234,024.
    /// - Project B: `G1` = `"x"` (4, overriding) and `B1` 32,000 (32,003).
    ///   B's total = 5 x 32,003 + 4 + 32,003 = 192,022.
    ///
    /// Steps:
    /// 1. Add global `A1` (32,000, 32,003). A overrides `A1`, so A stays
    ///    234,024; B becomes 224,025, no-project 224,021: permitted. A check
    ///    that added it to every project regardless of overrides would put A
    ///    at 266,027 and refuse.
    /// 2. Add global `GN` (28,118 bytes, 28,121). A (not overriding `GN`)
    ///    would reach 262,145: refused `.totalTooLarge(28_120)`, the
    ///    smallest remaining budget (262,144 - 234,024). A check against the
    ///    no-project total alone (224,021 + 28,121 = 252,142) would permit
    ///    it.
    /// 3. Add global `GN` (28,117 bytes, 28,120): A reaches exactly 262,144,
    ///    permitted.
    ///
    /// Production edit that makes this fail: check a global edit against
    /// the global rows alone, against one project, or without overrides.
    @Test func aGlobalEditIsCheckedAgainstTheLargestPaneTotal() {
        let projectA = Self.projectP
        let projectB = Self.projectQ
        var rows = (1...6).map { Self.plain("G\($0)", Self.bytes(32_000, "g")) }
        rows.append(Self.plain("A1", Self.bytes(32_000, "a"), project: projectA))
        rows.append(Self.plain("A2", Self.bytes(10_000, "a"), project: projectA))
        rows.append(Self.plain("G1", "x", project: projectB))
        rows.append(Self.plain("B1", Self.bytes(32_000, "b"), project: projectB))
        let fixture = makeFixture(rows: rows)

        #expect(fixture.registry.add(name: "A1", value: Self.bytes(32_000), isSecure: false, projectID: nil) == nil)
        #expect(fixture.registry.add(name: "GN", value: Self.bytes(28_118), isSecure: false, projectID: nil) == .totalTooLarge(28_120))
        #expect(fixture.registry.add(name: "GN", value: Self.bytes(28_117), isSecure: false, projectID: nil) == nil)
        #expect(fixture.store.rows.filter { $0.projectId == nil }.map(\.name).sorted() == ["A1", "G1", "G2", "G3", "G4", "G5", "G6", "GN"])
    }

    // MARK: - V24: read-only

    /// **Row V24 (R11).** A read-only registry refuses every edit, touching
    /// neither store, and still applies the stored rows at spawn, secure
    /// ones included.
    ///
    /// Production edit that makes this fail: let any edit through when
    /// read-only; or return no entries when read-only.
    @Test func aReadOnlyEnvironmentRegistryRefusesEditsButStillApplies() {
        let plainRow = Self.plain("FOO", "1")
        let secureRow = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [plainRow, secureRow], secureValues: [(secureRow, "fixture-secret")], isReadOnly: true)

        #expect(fixture.registry.add(name: "NEW", value: "1", isSecure: false, projectID: nil) == .readOnly)
        #expect(fixture.registry.update(id: plainRow.id, name: nil, value: "2") == .readOnly)
        #expect(Self.isFailure(fixture.registry.setSecure(id: plainRow.id, true)))
        fixture.registry.delete(id: plainRow.id)

        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.store.deleteCount == 0)
        #expect(fixture.secure.writeCount == 0)
        #expect(fixture.secure.deleteCount == 0)
        #expect(Self.entries(fixture.registry.resolvedEntries(forProject: nil)) == [EnvironmentEntry("FOO", "1"), EnvironmentEntry("TOKEN", "fixture-secret")])
    }

    // MARK: - Updating a secure value

    /// **Property SP-V4 on the edit path.** Typing a new value for a secure
    /// variable replaces the item and leaves the row's value `nil`.
    ///
    /// Production edit that makes this fail: write the new value to the row
    /// regardless of `isSecure`.
    @Test func updatingASecureValueWritesOnlyTheKeychain() throws {
        let row = Self.secureRow("TOKEN")
        let fixture = makeFixture(rows: [row], secureValues: [(row, "old-secret")])

        #expect(fixture.registry.update(id: row.id, name: nil, value: "new-secret") == nil)

        #expect(fixture.secure.items == [row.id.environmentAccount: "new-secret"])
        let stored = try #require(fixture.store.row(id: row.id))
        #expect(stored.value == nil)
        #expect(stored.isSecure)
    }

    /// **Review finding 9.** Replacing a secure value without renaming it,
    /// when its UTF-8 length is unchanged (so `valueBytes` is unchanged
    /// too), writes only the Keychain: no store write at all. So a store
    /// that would have failed cannot turn a value that DID change into a
    /// reported failure. `old-secret` and `new-secret` are both 10 bytes.
    ///
    /// Production edit that makes this fail: write the row on every secure
    /// update (the store failure scripted below then reports `.saveFailed`
    /// after the Keychain already holds the new value).
    ///
    /// The length-changing case is `updatingASecureValueToANewLengthWritesTheStoreFirst`.
    @Test func updatingASecureValueWithoutRenamingNeverWritesTheStore() {
        let row = EnvironmentVariableRecord(projectId: nil, name: "TOKEN", value: nil, isSecure: true, valueBytes: 10)
        let fixture = makeFixture(rows: [row], secureValues: [(row, "old-secret")])
        fixture.store.updateFailuresRemaining = 1

        #expect(fixture.registry.update(id: row.id, name: nil, value: "new-secret") == nil)

        #expect(fixture.store.updateCount == 0)
        #expect(fixture.secure.items == [row.id.environmentAccount: "new-secret"])
        #expect(fixture.log.events == ["secure.write"])
    }

    /// **Coordinator decision 2: a secure update that CHANGES the value's
    /// length.** The store is written first (the new `valueBytes`, the value
    /// still `nil`), then the Keychain. If the Keychain write fails, a
    /// second store update restores the old `valueBytes` and the result is
    /// `.saveFailed`, so the stored length always describes the value the
    /// Keychain actually holds. `old-secret` is 10 bytes, `longer-secret`
    /// 13.
    ///
    /// Production edit that makes this fail: write the Keychain first; skip
    /// the restoring update; or report success after a failed write.
    @Test func updatingASecureValueToANewLengthWritesTheStoreFirst() throws {
        let row = EnvironmentVariableRecord(projectId: nil, name: "TOKEN", value: nil, isSecure: true, valueBytes: 10)

        let fixture = makeFixture(rows: [row], secureValues: [(row, "old-secret")])
        #expect(fixture.registry.update(id: row.id, name: nil, value: "longer-secret") == nil)
        #expect(fixture.log.events == ["store.update", "secure.write"])
        let stored = try #require(fixture.store.row(id: row.id))
        #expect(stored.valueBytes == 13)
        #expect(stored.value == nil)
        #expect(fixture.secure.items == [row.id.environmentAccount: "longer-secret"])

        let failing = makeFixture(rows: [row], secureValues: [(row, "old-secret")])
        failing.secure.writeFailuresRemaining = 1
        let refusal = failing.registry.update(id: row.id, name: nil, value: "longer-secret")
        if case .saveFailed = refusal {} else {
            Issue.record("expected .saveFailed, got \(String(describing: refusal))")
        }
        #expect(failing.log.events == ["store.update", "secure.write", "store.update"])
        #expect(failing.store.row(id: row.id)?.valueBytes == 10)
        #expect(failing.store.row(id: row.id)?.value == nil)
        #expect(failing.secure.items == [row.id.environmentAccount: "old-secret"])
    }

    /// **Re-review finding F.** A length-changing secure update whose
    /// Keychain write fails AND whose restoring store update also fails:
    /// the store still holds the new `valueBytes` (13), so the in-memory
    /// `variables` must hold 13 too, never the restored 10 the store did not
    /// accept. `old-secret` is 10 bytes, `longer-secret` 13.
    ///
    /// Production edit that makes this fail: assign the restored record to
    /// `variables` whether or not the restoring update succeeded.
    @Test func aFailedRestoreKeepsWhatTheStoreActuallyHolds() throws {
        let row = EnvironmentVariableRecord(projectId: nil, name: "TOKEN", value: nil, isSecure: true, valueBytes: 10)
        let fixture = makeFixture(rows: [row], secureValues: [(row, "old-secret")])
        fixture.secure.writeFailuresRemaining = 1
        fixture.store.failingUpdateCalls = [2]

        let refusal = fixture.registry.update(id: row.id, name: nil, value: "longer-secret")

        if case .saveFailed = refusal {} else {
            Issue.record("expected .saveFailed, got \(String(describing: refusal))")
        }
        #expect(fixture.log.events == ["store.update", "secure.write", "store.update"])
        let stored = try #require(fixture.store.row(id: row.id))
        try #require(stored.valueBytes == 13, "premise: the restoring update was refused, so the store holds the new length")
        let inMemoryBytes = fixture.registry.variables.first { $0.id == row.id }?.valueBytes
        #expect(inMemoryBytes == 13)
    }

    // MARK: - V30: a spawn mid-toggle

    /// **Row V30 (fixture 6.4, "spawn mid-toggle").** A resolve issued
    /// between the Keychain write and the row update (the fake secure
    /// store's `onWrite` seam) sees the variable's correct value, and so
    /// does one after the toggle completes.
    ///
    /// Production edit that makes this fail: mark the in-memory record
    /// secure before the item is written (a resolve then reads an item that
    /// does not exist yet).
    @Test func aSpawnDuringASecureToggleSeesTheCorrectValue() {
        let row = Self.plain("TOKEN", "fixture-secret")
        let fixture = makeFixture(rows: [row])
        var midToggle: Result<[EnvironmentEntry], UserEnvironmentFailure>?
        fixture.secure.onWrite = { [registry = fixture.registry] _ in
            midToggle = registry.resolvedEntries(forProject: nil)
        }

        _ = fixture.registry.setSecure(id: row.id, true)

        #expect(midToggle.flatMap(Self.entries) == [EnvironmentEntry("TOKEN", "fixture-secret")])
        #expect(Self.entries(fixture.registry.resolvedEntries(forProject: nil)) == [EnvironmentEntry("TOKEN", "fixture-secret")])
    }

    // MARK: - V12: the affected running panes

    private static func locator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.env-affected-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func session(project: UUID?, running: Bool, cli: CLIKind = .claude) throws -> PaneSession {
        let session = PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            projectID: project,
            cli: cli,
            locator: try Self.locator()
        )
        if running {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            session.attach(to: container)
            session.containerDidLayout(size: container.bounds.size)
            try #require(session.state == .running, "fixture premise: the session did not reach .running, got \(session.state)")
        }
        return session
    }

    /// **Row V12.** The footer's count: running panes in the edited scope
    /// only. A project scope counts that project's running panes; the
    /// global scope counts every running pane (a global edit reaches every
    /// pane). A pane that is not running is never counted.
    ///
    /// Fixture: P running, P idle, Q running, no-project running.
    /// Expected: P = 1, Q = 1, global = 3, an unknown project = 0.
    ///
    /// Production edit that makes this fail: count non-running panes; count
    /// every pane for a project scope; count only no-project panes for the
    /// global scope.
    @Test func affectedRunningPaneCountCountsOnlyTheScope() throws {
        let panes = [
            try session(project: Self.projectP, running: true),
            try session(project: Self.projectP, running: false),
            try session(project: Self.projectQ, running: true),
            try session(project: nil, running: true),
        ]
        let registry = makeFixture().registry

        #expect(registry.affectedRunningPaneCount(scope: Self.projectP, livePanes: panes) == 1)
        #expect(registry.affectedRunningPaneCount(scope: Self.projectQ, livePanes: panes) == 1)
        #expect(registry.affectedRunningPaneCount(scope: nil, livePanes: panes) == 3)
        #expect(registry.affectedRunningPaneCount(scope: UUID(), livePanes: panes) == 0)
    }

    // MARK: - E7, E8: Hermes Agent panes never receive KlassTerm variables (Amendment 2, D11)

    /// **Row E7 (Hermes Agent Support Amendment 2, SP-H9b).** The footer's
    /// "running panes use the previous values" count excludes panes that
    /// never receive KlassTerm variables (Hermes Agent), in both overloads.
    ///
    /// Fixture (premises checked below): (1) Claude, P, running; (2)
    /// Hermes, P, running; (3) Hermes, no project, running; (4) Codex, Q,
    /// running; (5) Terminal, no project, running; (6) Claude, P, idle. The
    /// registry holds one Q-scoped variable `X`.
    ///
    /// Expected (Amendment 2 section 3.5, derived by hand from the
    /// fixture): scope P = 1 (pane 1; today 2), scope Q = 1 (pane 4; today
    /// 1), global = 3 (panes 1, 4, 5; today 5), global for `X` = 2 (panes 1
    /// and 5: 4 is excluded by Q's own `X`, 2 and 3 as Hermes; today 4),
    /// scope P for `X` = 1 (falls through to the plain overload). The
    /// Claude, Codex and Terminal panes counted in the same body are the
    /// positives for every Hermes exclusion.
    ///
    /// Production edit that makes this fail: drop the
    /// `receivesKlassTermEnvironment` filter from the plain overload (P
    /// reads 2, global 5, P for `X` 2) or from the override-aware overload
    /// (global for `X` reads 4); filter on `cli != .shell` or another kind.
    ///
    /// **Predicted RED at the B6 stub** (no filter yet): `2 == 1` at scope
    /// P, `5 == 3` global, `4 == 2` global for `X`, `2 == 1` at P for `X`;
    /// scope Q passes (1).
    @Test func affectedRunningPaneCountLeavesOutHermesAgentPanes() throws {
        let claudeP = try session(project: Self.projectP, running: true, cli: .claude)
        let hermesP = try session(project: Self.projectP, running: true, cli: .hermes)
        let hermesNoProject = try session(project: nil, running: true, cli: .hermes)
        let codexQ = try session(project: Self.projectQ, running: true, cli: .codex)
        let terminal = try session(project: nil, running: true, cli: .shell)
        let idleClaudeP = try session(project: Self.projectP, running: false, cli: .claude)
        let panes = [claudeP, hermesP, hermesNoProject, codexQ, terminal, idleClaudeP]

        let expectedKinds: [CLIKind] = [.claude, .hermes, .hermes, .codex, .shell, .claude]
        try #require(panes.map(\.cli) == expectedKinds, "fixture premise: each pane runs the CLI the row lists")
        try #require(panes.map { $0.state == .running } == [true, true, true, true, true, false], "fixture premise: panes 1-5 run and pane 6 is idle")
        try #require(panes.map(\.projectID) == [Self.projectP, Self.projectP, nil, Self.projectQ, nil, Self.projectP], "fixture premise: each pane's project is the row's")

        let registry = makeFixture(rows: [Self.plain("X", "q-value", project: Self.projectQ)]).registry
        try #require(registry.variables.contains { $0.name == "X" && $0.projectId == Self.projectQ }, "fixture premise: the registry holds Q's own X")

        #expect(registry.affectedRunningPaneCount(scope: Self.projectP, livePanes: panes) == 1, "a running Hermes pane in P counted as using the previous values")
        #expect(registry.affectedRunningPaneCount(scope: Self.projectQ, livePanes: panes) == 1, "control: Q's running Codex pane")
        #expect(registry.affectedRunningPaneCount(scope: nil, livePanes: panes) == 3, "running Hermes panes counted for a global edit")
        #expect(registry.affectedRunningPaneCount(scope: nil, variableName: "X", livePanes: panes) == 2, "the override-aware count includes Hermes panes")
        #expect(registry.affectedRunningPaneCount(scope: Self.projectP, variableName: "X", livePanes: panes) == 1, "a project-scoped override-aware count did not fall through to the filtered plain count")
    }

    /// **Row E8 (Hermes Agent Support Amendment 2, D11).** The Environment
    /// settings intro is the pinned literal (it no longer says the
    /// variables apply to every pane), and the view renders exactly
    /// `Text(Self.introText)`; the old "These variables apply to every
    /// pane." sentence is gone from the file. Vacuity guard: the scanned
    /// source is `EnvironmentSettingsView`'s.
    ///
    /// Production edit that makes this fail: keep "apply to every pane" in
    /// the intro; define `introText` but leave the inline literal in the
    /// view's `Text(...)`.
    ///
    /// **Predicted RED at the B6 stub**: the literal (`"STUB"`), the
    /// `Text(Self.introText)` scan (absent), and the old sentence (still
    /// present).
    @Test func theEnvironmentSettingsIntroNoLongerClaimsEveryPane() throws {
        let expected = "These variables apply to Claude Code, Codex and Terminal panes; Hermes Agent panes do not receive them. A project's own variables are set in its Project Settings, in the Projects window."
        #expect(EnvironmentSettingsView.introText == expected)

        let source = try NewWorktreeTargetTests.strippedSource("UI/EnvironmentSettingsView.swift")
        try #require(source.contains("struct EnvironmentSettingsView"), "scan premise: this is the settings view's source")
        #expect(NewWorktreeTargetTests.occurrences(of: "Text(Self.introText)", in: source) == 1, "the view does not render Text(Self.introText)")
        #expect(!source.contains("These variables apply to every pane."), "the settings view still says the variables apply to every pane")
    }

    /// **Review round 2, row 21 (Hermes Agent Support).** Project Settings'
    /// global-variables note no longer says global variables apply to every
    /// pane of the project: it names the three pane kinds that receive them
    /// and says Hermes Agent panes do not, mirroring row E8's intro wording
    /// ("apply to Claude Code, Codex and Terminal panes; Hermes Agent panes
    /// do not receive them"). Exact literals (independent provenance: the
    /// row's specification, written here, not built by the production
    /// function):
    /// - 1: "1 global variable also applies to this project's Claude Code,
    ///   Codex and Terminal panes; Hermes Agent panes do not receive it."
    /// - 3 (and 0, which keeps today's plural): "3 global variables also
    ///   apply to this project's Claude Code, Codex and Terminal panes;
    ///   Hermes Agent panes do not receive them."
    ///
    /// The view renders exactly
    /// `Text(Self.globalVariablesNote(count: model.globalVariableCount))`,
    /// and the old ending "to this project's panes." is gone from the file.
    /// Vacuity guard: the scanned source is `ProjectSettingsView`'s.
    ///
    /// Production edit that makes this fail: keep "to this project's
    /// panes." (no Hermes exception); use "them" for one variable; implement
    /// the function but leave the view's `Text(globalVariablesNote)` on the
    /// old private property.
    ///
    /// **Predicted RED at the B7 stub**: all three literals (`"STUB"`), the
    /// `Text(Self.globalVariablesNote(count: model.globalVariableCount))`
    /// count (0), and the old ending (still present).
    @Test func theProjectSettingsGlobalVariablesNoteExcludesHermesAgentPanes() throws {
        #expect(ProjectSettingsView.globalVariablesNote(count: 1) == "1 global variable also applies to this project's Claude Code, Codex and Terminal panes; Hermes Agent panes do not receive it.")
        #expect(ProjectSettingsView.globalVariablesNote(count: 3) == "3 global variables also apply to this project's Claude Code, Codex and Terminal panes; Hermes Agent panes do not receive them.")
        #expect(ProjectSettingsView.globalVariablesNote(count: 0) == "0 global variables also apply to this project's Claude Code, Codex and Terminal panes; Hermes Agent panes do not receive them.")

        let source = try NewWorktreeTargetTests.strippedSource("UI/ProjectSettingsView.swift")
        try #require(source.contains("struct ProjectSettingsView"), "scan premise: this is the Project Settings view's source")
        #expect(NewWorktreeTargetTests.occurrences(of: "Text(Self.globalVariablesNote(count: model.globalVariableCount))", in: source) == 1, "the environment tab does not render Text(Self.globalVariablesNote(count: model.globalVariableCount))")
        #expect(!source.contains("to this project's panes."), "Project Settings still says global variables apply to every pane of the project")
    }

    // MARK: - V25: the Keychain service

    /// **Row V25.** `<bundle id>.environment`, so Release and Debug never
    /// share items.
    ///
    /// Production edit that makes this fail: a fixed service string; or a
    /// different suffix.
    @Test func theKeychainServiceIsDerivedFromTheBundleIdentifier() {
        #expect(EnvironmentRegistry.keychainService(bundleIdentifier: "com.klassconcepts.KlassTerm") == "com.klassconcepts.KlassTerm.environment")
        #expect(EnvironmentRegistry.keychainService(bundleIdentifier: "com.klassconcepts.KlassTerm.debug") == "com.klassconcepts.KlassTerm.debug.environment")
    }

    // MARK: - V26: the in-memory secure store

    /// **Row V26's test-host store actually stores.** Write, read (with and
    /// without interaction), delete; a missing item is `.notFound`. (No
    /// longer lists accounts: under the tombstone rule nothing enumerates
    /// the store, so `allAccounts()` may be removed from the protocol.)
    ///
    /// Production edit that makes this fail: any no-op body in
    /// `InMemorySecureValueStore`.
    @Test func theInMemorySecureValueStoreRoundTrips() throws {
        let store = InMemorySecureValueStore()
        let account = UUID().environmentAccount

        try store.write(account: account, value: "fixture-secret", label: "KlassTerm: TOKEN (global)")
        #expect(store.read(account: account, allowUserInteraction: false) == .success("fixture-secret"))
        #expect(store.read(account: account, allowUserInteraction: true) == .success("fixture-secret"))

        try store.delete(account: account)
        #expect(store.read(account: account, allowUserInteraction: false) == .failure(.notFound))
    }
}
