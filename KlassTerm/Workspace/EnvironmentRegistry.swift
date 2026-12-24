import Foundation
import Observation
import os

/// Global and per-project environment variables, across the two stores
/// that hold them: rows in GRDB, secure values in a `SecureValueStore`.
/// Pane Actions slice 4 (plan sections 2.4, 4.4, 5.4), review round
/// (Keychain tombstones, `valueBytes`, non-interactive queries).
///
/// Owns the two-store operations and their compensation (rows V17 to V20),
/// the orphan sweep (V22, V23, rewritten for the tombstone rule), and the
/// read-only contract (R11, V24). Logs carry names and scopes, never values
/// (SP-V10), and never an error's own text (coordinator decision 1: a GRDB
/// row-decoding error can quote a row, values included).
///
/// **Coordinator decision: KlassTerm never deletes a Keychain item it did
/// not explicitly mark for deletion.** Every removal path (delete, toggle to
/// plain, project removal, and the compensating deletes on a failed insert
/// or a failed toggle to secure) records a tombstone - in the SAME
/// transaction as the row change where one exists - before it ever calls
/// into the Keychain, then deletes the item, then removes the tombstone on
/// success or `.notFound`. The orphan sweep visits only tombstoned accounts,
/// never the Keychain's own list (`SecureValueStore` has no `allAccounts()`
/// at all) - this is the fix for the shipped sweep's data-loss defect,
/// which enumerated the service and deleted every account with no matching
/// row, including secrets whose rows were merely lost (a quarantined
/// database, a fresh empty one after the user deleted the file).
@MainActor
@Observable
final class EnvironmentRegistry {
    private(set) var variables: [EnvironmentVariableRecord] = []

    /// Seeded from the database's read-only flag; a failed `load()` can only
    /// tighten it (R11).
    private(set) var isReadOnly: Bool

    /// Set by a failed `load()` (coordinator decision): exactly "Environment
    /// variables could not be loaded, so panes start without them." Never
    /// carries a variable name or value, nor the load error's description
    /// (a row-decoding error can quote a row). Surfaced in
    /// `PaneWorkspace.registryBanners`, which every window's
    /// `ConsoleRootView` renders.
    private(set) var loadFailure: String?

    /// Review finding 11: one notice per stored variable skipped at merge
    /// because its name is reserved, recorded once per `load()` - never per
    /// spawn, however many times `resolvedEntries(forProject:)` is called
    /// afterwards. Names the variable only, never its value.
    @ObservationIgnored private(set) var skippedReservedNotices: [String] = []

    @ObservationIgnored private let store: any EnvironmentVariableStore
    @ObservationIgnored private let secureStore: any SecureValueStore
    @ObservationIgnored private let sweepPermitted: Bool

    init(store: any EnvironmentVariableStore, secureStore: any SecureValueStore, isReadOnly: Bool, sweepPermitted: Bool) {
        self.store = store
        self.secureStore = secureStore
        self.isReadOnly = isReadOnly
        self.sweepPermitted = sweepPermitted
    }

    /// `"\(bundleIdentifier).environment"` (row V25).
    static func keychainService(bundleIdentifier: String) -> String {
        "\(bundleIdentifier).environment"
    }

    /// Whether the orphan sweep (and every edit) may run against `database`
    /// at all. **Coordinator decision 3 (follow R11): a quarantined database
    /// is fresh and writable** - R11 already makes that so, and the
    /// tombstone-only sweep has nothing to delete against an empty database
    /// anyway, so refusing it bought nothing but a needless extra gate. Only
    /// `database.isReadOnly` refuses: a database written by a newer build,
    /// or the in-memory fallback (which `openOrDegrade` always marks
    /// read-only).
    static func sweepPermitted(for database: KlassTermDatabase) -> Bool {
        !database.isReadOnly
    }

    /// The Keychain account for a variable row: its id as a lowercase UUID
    /// string (plan section 4.4). Kept private here rather than shared with
    /// the test target's identical `UUID.environmentAccount` convenience -
    /// that extension lives in `KlassTermTests/Support/FakeEnvironmentStores.swift`
    /// and is not visible from the app target.
    private func account(for id: UUID) -> String {
        id.uuidString.lowercased()
    }

    private func label(name: String, projectID: UUID?) -> String {
        "KlassTerm: \(name) (\(projectID == nil ? "global" : "project"))"
    }

    private func scopeName(_ projectID: UUID?) -> String {
        projectID == nil ? "global" : "project"
    }

    /// Attempts to delete `account`'s Keychain item, treating `.notFound` as
    /// resolved (the item is already gone) - the coordinator's "then removes
    /// the tombstone on success or not-found." Returns whether the caller
    /// may now remove the tombstone protecting `account`.
    private func deleteSecureItem(account: String) -> Bool {
        do {
            try secureStore.delete(account: account)
            return true
        } catch SecureValueError.notFound {
            return true
        } catch {
            return false
        }
    }

    // MARK: - Load

    func load() {
        do {
            variables = try store.loadAll()
            loadFailure = nil
            // Re-review finding G2: the write to `skippedReservedNotices`
            // and the `.notice` log sit in the SAME loop body, both
            // interpolating `record.name` directly - never a pre-built
            // message string - so the observable a test reads and the line
            // a user sees cannot silently drift apart.
            skippedReservedNotices = []
            for record in variables where UserEnvironment.reservedReason(for: record.name) != nil {
                skippedReservedNotices.append("\(record.name) is reserved in this version and was not applied.")
                Log.store.notice("EnvironmentRegistry: \(record.name, privacy: .public) is reserved in this version and was not applied.")
            }
        } catch {
            variables = []
            isReadOnly = true
            loadFailure = "Environment variables could not be loaded, so panes start without them."
            // Never interpolate `error` here (coordinator decision 1): a
            // GRDB row-decoding error can quote the row it failed on, values
            // included.
            Log.store.error("EnvironmentRegistry: load failed; panes will start without user variables")
        }
    }

    // MARK: - Edits

    func add(name: String, value: String, isSecure: Bool, projectID: UUID?) -> UserEnvironment.Refusal? {
        guard !isReadOnly else { return .readOnly }

        let existingNames = variables.filter { $0.projectId == projectID }.map(\.name)
        // The total cap is checked separately below, against the
        // pane-effective total (coordinator decision 2) rather than
        // `UserEnvironment.validate`'s simple additive formula, which only
        // holds for a single, non-overridden scope - `currentTotalBytes: 0`
        // guarantees this call's own total check never fires (an entry's
        // bytes alone can never approach the 256 KiB cap).
        if let refusal = UserEnvironment.validate(name: name, value: value, existingInScope: existingNames, currentTotalBytes: 0) {
            return refusal
        }
        let totals = worstCaseTotals(projectID: projectID, excludedID: nil, candidateName: name, candidateValueBytes: value.utf8.count)
        if totals.after > UserEnvironment.maxTotalBytes {
            return .totalTooLarge(UserEnvironment.maxTotalBytes - totals.before)
        }

        var record = EnvironmentVariableRecord(projectId: projectID, name: name, value: isSecure ? nil : value, isSecure: isSecure)
        let accountKey = account(for: record.id)

        if isSecure {
            // Review finding 4: the only record of the value's size once it
            // lives only in the Keychain.
            record.valueBytes = value.utf8.count
            do {
                try secureStore.write(account: accountKey, value: value, label: label(name: name, projectID: projectID))
            } catch {
                return .saveFailed("could not write the secure value to the Keychain")
            }
            do {
                try store.insert(record)
            } catch {
                // Coordinator decision (tombstones): no row to share a
                // transaction with - the row never committed - so the
                // tombstone is recorded standalone, before the compensating
                // delete.
                try? store.insertTombstone(account: accountKey)
                if deleteSecureItem(account: accountKey) {
                    try? store.deleteTombstone(account: accountKey)
                }
                return .saveFailed("could not save the variable")
            }
        } else {
            do {
                try store.insert(record)
            } catch {
                return .saveFailed("could not save the variable")
            }
        }

        variables.append(record)
        return nil
    }

    func update(id: UUID, name: String?, value: String?) -> UserEnvironment.Refusal? {
        guard !isReadOnly else { return .readOnly }
        guard let index = variables.firstIndex(where: { $0.id == id }) else {
            return .saveFailed("could not find the variable to update")
        }
        var record = variables[index]
        let newName = name ?? record.name
        let existingNames = variables.filter { $0.projectId == record.projectId && $0.id != id }.map(\.name)

        // A secure row's stored `value` is always `nil`. Renaming alone
        // (`value == nil`) never re-validates the old value - it was already
        // valid when it was written, and re-validating it would need a
        // Keychain read this method has no reason to make.
        let validationValue = record.isSecure ? (value ?? "") : (value ?? record.value ?? "")
        if let refusal = UserEnvironment.validate(name: newName, value: validationValue, existingInScope: existingNames, currentTotalBytes: 0) {
            return refusal
        }

        let candidateValueBytes: Int
        if record.isSecure {
            candidateValueBytes = value?.utf8.count ?? record.valueBytes ?? 0
        } else {
            candidateValueBytes = validationValue.utf8.count
        }
        let totals = worstCaseTotals(projectID: record.projectId, excludedID: id, candidateName: newName, candidateValueBytes: candidateValueBytes)
        if totals.after > UserEnvironment.maxTotalBytes {
            return .totalTooLarge(UserEnvironment.maxTotalBytes - totals.before)
        }

        if record.isSecure {
            guard let value else {
                // Rename only: no Keychain call at all.
                record.name = newName
                do {
                    try store.update(record)
                } catch {
                    return .saveFailed("could not save the variable")
                }
                variables[index] = record
                return nil
            }

            let newBytes = value.utf8.count
            let nameChanged = newName != record.name
            let accountKey = account(for: id)

            if newBytes == (record.valueBytes ?? -1), !nameChanged {
                // Review finding 9: the length (and the name) are unchanged,
                // so only the Keychain needs writing - no store write at
                // all, and so no way for a store failure to turn an
                // otherwise-successful update into a reported failure.
                do {
                    try secureStore.write(account: accountKey, value: value, label: label(name: newName, projectID: record.projectId))
                } catch {
                    return .saveFailed("could not write the secure value to the Keychain")
                }
                return nil
            }

            // Coordinator decision 2: a length (or name) change writes the
            // store FIRST (the new `valueBytes`, the value still `nil`),
            // then the Keychain - if the Keychain write fails, a second
            // store update restores the old `valueBytes`, so the stored
            // length always describes the value the Keychain actually
            // holds.
            let oldBytes = record.valueBytes
            var updated = record
            updated.name = newName
            updated.valueBytes = newBytes
            do {
                try store.update(updated)
            } catch {
                return .saveFailed("could not save the variable")
            }
            do {
                try secureStore.write(account: accountKey, value: value, label: label(name: newName, projectID: record.projectId))
            } catch {
                // Re-review finding F: `variables` must always describe
                // what the STORE actually holds. If this restoring update
                // itself fails, the store still holds `updated` (the new
                // `valueBytes`), so `variables` must too - assigning the
                // restored record regardless of whether the store accepted
                // it would let the two silently disagree.
                var restored = updated
                restored.valueBytes = oldBytes
                do {
                    try store.update(restored)
                    variables[index] = restored
                } catch {
                    variables[index] = updated
                }
                return .saveFailed("could not write the secure value to the Keychain")
            }
            variables[index] = updated
            return nil
        } else {
            record.name = newName
            record.value = validationValue
            do {
                try store.update(record)
            } catch {
                return .saveFailed("could not save the variable")
            }
            variables[index] = record
            return nil
        }
    }

    func setSecure(id: UUID, _ isSecure: Bool) -> Result<Void, SecureValueError> {
        guard !self.isReadOnly else { return .failure(.unexpected(-1)) }
        guard let index = variables.firstIndex(where: { $0.id == id }) else { return .failure(.unexpected(-1)) }
        let record = variables[index]
        guard record.isSecure != isSecure else { return .success(()) }
        let accountKey = account(for: id)

        if isSecure {
            // V18: (1) Keychain write, (2) one row update to
            // `value = NULL, isSecure = 1, valueBytes = <length>` that ALSO
            // clears any pending tombstone for the account (re-review
            // finding E) - an account can carry one from an earlier toggle
            // to plain whose Keychain delete failed, and becoming secure
            // again must take it off the sweep's list, unconditionally,
            // rather than reading whether one exists first - (3) WAL
            // checkpoint. A failed (2) compensates with a standalone
            // tombstone, then the delete, then the tombstone removed only if
            // the delete resolved.
            let plaintext = record.value ?? ""
            do {
                try secureStore.write(account: accountKey, value: plaintext, label: label(name: record.name, projectID: record.projectId))
            } catch let error as SecureValueError {
                return .failure(error)
            } catch {
                return .failure(.unexpected(-1))
            }
            var updated = record
            updated.value = nil
            updated.isSecure = true
            updated.valueBytes = plaintext.utf8.count
            do {
                try store.update(updated, clearingTombstoneFor: accountKey)
            } catch {
                try? store.insertTombstone(account: accountKey)
                if deleteSecureItem(account: accountKey) {
                    try? store.deleteTombstone(account: accountKey)
                }
                return .failure(.unexpected(-1))
            }
            // Not load-bearing to the row's own correctness - a failed
            // checkpoint still leaves the row committed correctly, only the
            // WAL's copy behind. No compensation on failure.
            try? store.checkpointAndTruncate()
            variables[index] = updated
            return .success(())
        } else {
            // V19: (1) Keychain read, never with interaction allowed (abort
            // on failure), (2) one row update to the value (with
            // `isSecure = 0`) that records a tombstone for the account IN
            // THE SAME TRANSACTION, (3) Keychain delete, (4) tombstone
            // removed only if the delete resolved - left for the sweep
            // otherwise.
            switch secureStore.read(account: accountKey, allowUserInteraction: false) {
            case .failure(let error):
                return .failure(error)
            case .success(let value):
                var updated = record
                updated.value = value
                updated.isSecure = false
                do {
                    try store.update(updated, tombstoningAccount: accountKey)
                } catch {
                    return .failure(.unexpected(-1))
                }
                variables[index] = updated
                if deleteSecureItem(account: accountKey) {
                    try? store.deleteTombstone(account: accountKey)
                }
                return .success(())
            }
        }
    }

    /// Row-then-item, matching row V20: the row delete and its tombstone are
    /// one transaction; the item is deleted and the tombstone removed only
    /// on success or `.notFound`; a failed item delete is left for the
    /// sweep.
    func delete(id: UUID) {
        guard !isReadOnly else { return }
        guard let index = variables.firstIndex(where: { $0.id == id }) else { return }
        let record = variables[index]
        if record.isSecure {
            let accountKey = account(for: id)
            do {
                try store.delete(id: id, tombstoningAccount: accountKey)
            } catch {
                return
            }
            variables.remove(at: index)
            if deleteSecureItem(account: accountKey) {
                try? store.deleteTombstone(account: accountKey)
            }
        } else {
            do {
                try store.delete(id: id)
            } catch {
                return
            }
            variables.remove(at: index)
        }
    }

    /// Coordinator decision (tombstones): called with a project's id BEFORE
    /// its row is deleted, so every secure account of that project - read
    /// fresh from the store, never from the in-memory list, which could be
    /// stale relative to it - is tombstoned while the rows still exist.
    /// `PaneWorkspace` wires this to `ProjectRegistry.onWillRemoveProject`.
    /// Best-effort: a failure here means the sweep afterward simply has
    /// nothing to act on for this project, which is the same fail-safe
    /// direction every tombstone gate in this file takes.
    func prepareForProjectRemoval(projectID: UUID) {
        // Re-review finding D: a read-only registry writes nothing, ever -
        // matching every other edit path's `isReadOnly` guard (R11).
        guard !isReadOnly else { return }
        try? store.tombstoneSecureAccounts(projectID: projectID)
    }

    // MARK: - Orphan sweep (V22, V23, rewritten for the tombstone rule)

    /// Visits only tombstoned accounts - never the Keychain's own list, which
    /// no longer exists as a capability at all (`SecureValueStore` has no
    /// `allAccounts()`). Re-reads the rows from `store` first, rather than
    /// trusting the in-memory `variables`: a project removal deletes that
    /// project's rows by `ON DELETE CASCADE` at the DATABASE level, which
    /// this registry's own cache does not learn about on its own, and a
    /// stale cache could make a still-referenced account look orphaned.
    ///
    /// A failed reload - of the tombstones, or of the rows - refuses to
    /// sweep at all: treating "could not read" as "nothing to protect" would
    /// delete every secret behind an account this build once wrote to, the
    /// same fail-closed reasoning as `sweepPermitted`/`isReadOnly` above.
    func sweepOrphanedSecureValues() {
        guard sweepPermitted, !isReadOnly else { return }
        guard let tombstones = try? store.loadTombstones() else { return }
        guard let freshRows = try? store.loadAll() else { return }
        variables = freshRows
        let referencedAccounts = Set(freshRows.filter(\.isSecure).map { account(for: $0.id) })
        for tombstonedAccount in tombstones where !referencedAccounts.contains(tombstonedAccount) {
            if deleteSecureItem(account: tombstonedAccount) {
                try? store.deleteTombstone(account: tombstonedAccount)
            }
        }
    }

    // MARK: - Resolve at spawn (V13-V16)

    func resolvedEntries(forProject projectID: UUID?) -> Result<[EnvironmentEntry], UserEnvironmentFailure> {
        // Coordinator decision 1: a failed load never refuses a spawn - it
        // starts the pane with no user variables at all.
        guard loadFailure == nil else { return .success([]) }

        let global = variables.filter { $0.projectId == nil }
        let project = projectID.map { pid in variables.filter { $0.projectId == pid } } ?? []
        let effective = UserEnvironment.effective(global: global, project: project)

        var entries: [EnvironmentEntry] = []
        entries.reserveCapacity(effective.count)
        for record in effective {
            if record.isSecure {
                switch secureStore.read(account: account(for: record.id), allowUserInteraction: false) {
                case .success(let value):
                    entries.append(EnvironmentEntry(record.name, value))
                case .failure(let error):
                    return .failure(.secureValueUnavailable(name: record.name, scope: scopeName(record.projectId), status: describe(error)))
                }
            } else {
                entries.append(EnvironmentEntry(record.name, record.value ?? ""))
            }
        }
        return .success(entries)
    }

    /// Amendment 7 finding 1: whether `name`'s EFFECTIVE record for
    /// `projectID` (global overridden by that project, the same precedence
    /// `resolvedEntries(forProject:)` uses) is secure - without ever calling
    /// into `secureStore`. Used only to decide whether a value already in
    /// hand (from a spawn's own resolved entries) may be read for a
    /// file-existence check; the Keychain itself is never touched here.
    func isSecure(name: String, forProject projectID: UUID?) -> Bool {
        let global = variables.filter { $0.projectId == nil }
        let project = projectID.map { pid in variables.filter { $0.projectId == pid } } ?? []
        let effective = UserEnvironment.effective(global: global, project: project)
        return effective.first(where: { $0.name == name })?.isSecure ?? false
    }

    private func describe(_ error: SecureValueError) -> String {
        switch error {
        case .notFound:
            return "not found"
        case .interactionRequired:
            return "requires unlocking the Keychain"
        case .denied(let status):
            return "OSStatus \(status)"
        case .unexpected(let status):
            return "OSStatus \(status)"
        }
    }

    // MARK: - V12: affected running panes

    func affectedRunningPaneCount(scope projectID: UUID?, livePanes: [PaneSession]) -> Int {
        livePanes.filter { session in
            guard session.state == .running else { return false }
            // Hermes Agent Support (D11): a CLI that receives no KlassTerm
            // environment is never affected by an edit.
            guard session.cli.receivesKlassTermEnvironment else { return false }
            guard let projectID else { return true }
            return session.projectID == projectID
        }.count
    }

    /// Review UI finding: the override-aware sibling of the method above. A
    /// GLOBAL edit (`projectID == nil`) does not reach a running pane whose
    /// OWN project already defines `variableName` - that pane's effective
    /// value never changes, since the project's own row keeps winning
    /// (row V2). `variableName == nil` (nothing yet to check an override
    /// against, e.g. the add row before a name is typed) falls back to the
    /// plain scope count above; so does any project-scoped edit, since a
    /// project's own row always wins in its own scope regardless of what is
    /// global.
    func affectedRunningPaneCount(scope projectID: UUID?, variableName: String?, livePanes: [PaneSession]) -> Int {
        guard projectID == nil, let variableName else {
            return affectedRunningPaneCount(scope: projectID, livePanes: livePanes)
        }
        let overridingProjects = Set(variables.filter { $0.projectId != nil && $0.name == variableName }.compactMap(\.projectId))
        return livePanes.filter { session in
            guard session.state == .running else { return false }
            guard session.cli.receivesKlassTermEnvironment else { return false }
            if let sessionProject = session.projectID, overridingProjects.contains(sessionProject) { return false }
            return true
        }.count
    }

    /// Why a stored variable is not applied to new panes, or `nil` when it
    /// is (row V6: "reserved in this version, not applied").
    func notAppliedReason(for id: UUID) -> String? {
        guard let record = variables.first(where: { $0.id == id }) else { return nil }
        if UserEnvironment.reservedReason(for: record.name) != nil {
            return "reserved in this version, not applied"
        }
        if !UserEnvironment.isValidName(record.name) {
            return "invalid name, not applied"
        }
        return nil
    }

    /// `"keychain"` or `"in-memory"` (row V26).
    var secureStoreKindForTesting: String {
        secureStore is KeychainSecureValueStore ? "keychain" : "in-memory"
    }

    /// Settings' "Check Keychain Access" button (plan section 4.4): reads
    /// every secure variable currently in `projectID`'s scope and reports
    /// per name, never a value. Coordinator decision (review finding 7):
    /// `allowUserInteraction: false`, the same as every other read this
    /// registry makes - no Keychain call in this app may show a prompt. A
    /// denial's message tells the user to grant access in Keychain Access,
    /// since KlassTerm itself can never prompt for it.
    func checkKeychainAccess(scope projectID: UUID?) -> [(name: String, message: String)] {
        variables
            .filter { $0.projectId == projectID && $0.isSecure }
            .sorted { $0.name < $1.name }
            .map { record in
                let result = secureStore.read(account: account(for: record.id), allowUserInteraction: false)
                switch result {
                case .success:
                    return (record.name, "OK")
                case .failure(let error):
                    return (record.name, keychainAccessDenialMessage(for: error))
                }
            }
    }

    /// The "Check Keychain Access" message for a read failure: tells the
    /// user to grant access in Keychain Access itself for anything that
    /// looks like a denial, since KlassTerm can never prompt for it.
    private func keychainAccessDenialMessage(for error: SecureValueError) -> String {
        switch error {
        case .notFound:
            return "Not found - the item was deleted outside KlassTerm."
        case .interactionRequired, .denied:
            return "Needs access - open Keychain Access and grant KlassTerm access to this item, then try again."
        case .unexpected(let status):
            return "OSStatus \(status)"
        }
    }

    // MARK: - Coordinator decision 2: the pane-effective total cap

    private func entryByteCount(name: String, valueBytes: Int) -> Int {
        name.utf8.count + 1 + valueBytes
    }

    /// Review finding 4: a plain row's own value is authoritative; a stored
    /// secure row (`value == nil`) falls back to its recorded `valueBytes`,
    /// and to 0 only for a legacy row that predates that column.
    private func storedByteCount(_ record: EnvironmentVariableRecord) -> Int {
        record.value?.utf8.count ?? record.valueBytes ?? 0
    }

    /// The pane-effective total, before and after a candidate add/update, at
    /// whichever scope the edit affects most. `candidateValueBytes` is the
    /// byte length the caller has already resolved for the candidate value -
    /// its literal length for a plain edit or a secure edit that supplies a
    /// new value, or the row's existing `valueBytes` for a secure rename
    /// that does not touch the value.
    ///
    /// A project-scoped edit affects only that project's own effective set -
    /// `UserEnvironment.effective(global:project:)` for a DIFFERENT project
    /// never includes this project's rows at all. A global edit can affect
    /// every scope, but only a scope that does NOT already override the
    /// candidate's name actually grows by the candidate's bytes; a scope
    /// that does override it is unaffected (its `before` and `after` are
    /// equal), so the naive "add the candidate's bytes to every scope's
    /// total" check both projects wrongly and this file's own review found
    /// exactly that failure mode against the fixture in
    /// `EnvironmentRegistryTests.aGlobalEditIsCheckedAgainstTheLargestPaneTotal`.
    /// `excludedID` is the record being edited (`nil` for an add), removed
    /// from consideration before the candidate is substituted in, so an
    /// update never counts its own old and new value together.
    private func worstCaseTotals(projectID: UUID?, excludedID: UUID?, candidateName: String, candidateValueBytes: Int) -> (after: Int, before: Int) {
        let currentGlobal = variables.filter { $0.projectId == nil && $0.id != excludedID }

        func totals(project: [EnvironmentVariableRecord], global: [EnvironmentVariableRecord], projectScoped: Bool) -> (before: Int, after: Int) {
            let beforeEffective = UserEnvironment.effective(global: global, project: project)
            let before = beforeEffective.reduce(0) { $0 + entryByteCount(name: $1.name, valueBytes: storedByteCount($1)) }

            var afterProject = project
            var afterGlobal = global
            // A synthetic, never-persisted placeholder purely for byte
            // counting - `storedByteCount` reads `valueBytes` back off it
            // exactly as it would a real stored secure row.
            let candidate = EnvironmentVariableRecord(projectId: projectScoped ? projectID : nil, name: candidateName, value: nil, isSecure: false, valueBytes: candidateValueBytes)
            if projectScoped {
                afterProject = project.filter { $0.name != candidateName }
                afterProject.append(candidate)
            } else {
                afterGlobal = global.filter { $0.name != candidateName }
                afterGlobal.append(candidate)
            }
            let afterEffective = UserEnvironment.effective(global: afterGlobal, project: afterProject)
            let after = afterEffective.reduce(0) { $0 + entryByteCount(name: $1.name, valueBytes: storedByteCount($1)) }
            return (before, after)
        }

        if let projectID {
            let project = variables.filter { $0.projectId == projectID && $0.id != excludedID }
            let result = totals(project: project, global: currentGlobal, projectScoped: true)
            return (after: result.after, before: result.before)
        }

        var scopes: Set<UUID?> = [nil]
        for record in variables where record.id != excludedID {
            scopes.insert(record.projectId)
        }
        var worst: (before: Int, after: Int) = (0, 0)
        for scope in scopes {
            let project = scope.map { pid in variables.filter { $0.projectId == pid && $0.id != excludedID } } ?? []
            let result = totals(project: project, global: currentGlobal, projectScoped: false)
            if result.after > worst.after {
                worst = result
            }
        }
        return (after: worst.after, before: worst.before)
    }
}
