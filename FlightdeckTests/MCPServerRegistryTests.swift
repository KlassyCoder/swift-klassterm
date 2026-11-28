import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, `MCPServerRegistry` (plan sections 5.3 and 5.7):
/// the two-store mutations, the tombstone rule, the read-only and
/// load-failure contracts, and per-spawn resolution with its secret
/// numbering and refusals (rows R1, R4 to R6, R9, R18 to R20, R35 to R37,
/// R61, R63, R64, R67 to R69; properties SP-M5 to SP-M7, SP-M11, SP-M13;
/// fixture X6).
///
/// Every store is `FakeMCPServerStore` (a behaving fake) and every secure
/// store is `FakeSecureValueStore`; nothing touches the Keychain. Accounts
/// are written as `MCPFixture.account(_:)` (the plan's "entry id
/// lowercase"), never read back from the registry.
@MainActor
@Suite("MCP server registry (MCP Server Definitions)")
struct MCPServerRegistryTests {
    private typealias X = MCPFixture

    private func makeRegistry(_ rows: [MCPServerRecord] = [], secure suppliedSecure: FakeSecureValueStore? = nil, isReadOnly: Bool = false, log: EnvironmentStoreEventLog? = nil) -> (MCPServerRegistry, FakeMCPServerStore, FakeSecureValueStore) {
        let secure = suppliedSecure ?? FakeSecureValueStore()
        let store = FakeMCPServerStore(rows: rows, eventLog: log)
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: isReadOnly)
        registry.load()
        return (registry, store, secure)
    }

    private func resolve(_ registry: MCPServerRegistry, projectID: UUID? = nil, workstreamID: WorkstreamID? = nil) -> Result<MCPSpawnInputs, MCPServerSpawnFailure> {
        registry.resolveForSpawn(projectID: projectID, workstreamID: workstreamID, describeScope: { scope in
            switch scope {
            case .global: return "global"
            case .projects: return "project Alpha"
            case .workstream: return "workstream Beta"
            }
        })
    }

    private func savedRecord(_ outcome: MCPServerMutationOutcome) -> MCPServerRecord? {
        if case .saved(let record) = outcome { return record }
        return nil
    }

    // MARK: - Names

    /// **Plan 4.1 item 1.** A separate Keychain service
    /// `"<bundle id>.mcp-server"`; the account is the entry id, lowercase.
    ///
    /// Production edit that makes this fail: reuse the environment
    /// service; or use the server id (two entries would share one item).
    @Test func theKeychainServiceAndAccountAreThePlans() throws {
        let id = try #require(UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789"))
        #expect(MCPServerRegistry.keychainService(bundleIdentifier: "com.klassconcepts.Flightdeck") == "com.klassconcepts.Flightdeck.mcp-server")
        #expect(MCPServerRegistry.account(forEntry: id) == "abcdef01-2345-6789-abcd-ef0123456789")
    }

    // MARK: - Add

    /// **Plan 5.7 add.** A draft with one plain and one secure env entry:
    /// the row is stored with the secure value `nil` and its `valueBytes`
    /// recorded; the Keychain holds the value under the entry's account;
    /// `servers` shows the record.
    ///
    /// Production edit that makes this fail: store the secure value on the
    /// row; or never write the Keychain.
    @Test func addStoresTheRowAndTheSecretSeparately() throws {
        let (registry, store, secure) = makeRegistry()
        let draft = X.stdioDraft("gh", command: "/usr/bin/gh-mcp", arguments: ["--flag"], environment: [
            X.entryDraft("PLAIN", "p"),
            X.entryDraft("GITHUB_TOKEN", "tok-\u{00E9}", isSecure: true),
        ])

        let record = try #require(savedRecord(registry.add(draft)), "add did not save")

        let stored = try #require(store.row(id: record.id), "no row was stored")
        let secureEntry = try #require(stored.environment.first { $0.name == "GITHUB_TOKEN" }, "the secure entry row is missing")
        #expect(secureEntry.value == nil)
        #expect(secureEntry.isSecure)
        #expect(secureEntry.valueBytes == 6)
        #expect(stored.environment.first { $0.name == "PLAIN" }?.value == "p")
        #expect(secure.items[X.account(secureEntry.id)] == "tok-\u{00E9}")
        #expect(registry.servers.map(\.name) == ["gh"])
    }

    /// **R61, R62.** A Keychain write failure keeps the committed row and
    /// answers `.savedWithoutSecrets` naming the entry, so the editor can
    /// switch to Edit; a spawn then refuses per R4 until it is re-entered.
    ///
    /// Production edit that makes this fail: roll the row back on a
    /// Keychain failure; or report `.saved`.
    @Test func aFailedSecretWriteKeepsTheRowAndSwitchesToEdit() throws {
        let secure = FakeSecureValueStore()
        secure.writeFailuresRemaining = 1
        let (registry, store, _) = makeRegistry(secure: secure)

        let outcome = registry.add(X.stdioDraft("gh", environment: [X.entryDraft("GITHUB_TOKEN", "tok", isSecure: true)]))

        guard case .savedWithoutSecrets(let record, let names) = outcome else {
            Issue.record("expected .savedWithoutSecrets, got \(outcome)")
            return
        }
        #expect(names == ["GITHUB_TOKEN"])
        #expect(store.row(id: record.id) != nil)
        #expect(registry.servers.map(\.id) == [record.id])
        guard case .failure(.secureValueUnavailable(server: "gh", kind: .environment, entry: "GITHUB_TOKEN", scope: "global", status: "not found")) = resolve(registry) else {
            Issue.record("a spawn did not refuse on the missing secret")
            return
        }
    }

    /// **R37.** At 64 stored definitions a new one is refused before any
    /// write; at 63 it is saved.
    ///
    /// Production edit that makes this fail: skip the limit guard.
    @Test func the65thServerIsRefusedBeforeAnyWrite() {
        let (full, fullStore, _) = makeRegistry((0..<64).map { X.stdio("s\($0)") })
        #expect(full.add(X.stdioDraft("new")) == .refused(.serverLimitReached))
        #expect(fullStore.insertCount == 0)

        let (roomy, roomyStore, _) = makeRegistry((0..<63).map { X.stdio("s\($0)") })
        #expect(savedRecord(roomy.add(X.stdioDraft("new"))) != nil)
        #expect(roomyStore.insertCount == 1)
    }

    // MARK: - R18, SP-M7: read-only

    /// **R18, SP-M7.** A read-only registry refuses every edit without a
    /// store write, and STILL resolves its loaded rows for spawns (the R11
    /// contract).
    ///
    /// Production edit that makes this fail (the plan's falsifier):
    /// `resolveForSpawn` returns empty when read-only; or an edit writes.
    @Test func readOnlyRefusesEditsButStillResolves() throws {
        let existing = X.stdio("x", command: "/x")
        let (registry, store, _) = makeRegistry([existing], isReadOnly: true)

        #expect(savedRecord(registry.add(X.stdioDraft("y"))) == nil)
        #expect(savedRecord(registry.update(id: existing.id, draft: X.stdioDraft("x", command: "/changed"))) == nil)
        #expect(savedRecord(registry.setEnabled(id: existing.id, false)) == nil)
        #expect(savedRecord(registry.remove(id: existing.id)) == nil)
        #expect(store.totalWrites == 0)

        guard case .success(let inputs) = resolve(registry) else {
            Issue.record("a read-only registry refused a spawn")
            return
        }
        #expect(inputs.servers.map(\.command) == ["/x"])
    }

    // MARK: - R19, SP-M6: load failure

    /// **R19, SP-M6.** A failed load leaves no servers, marks the registry
    /// read-only, sets the plan's banner literal (which names no server),
    /// and a spawn proceeds with nothing (never a refusal).
    ///
    /// Production edit that makes this fail (the plan's falsifier): return
    /// a failure from `resolveForSpawn` when `loadFailure != nil`; or
    /// interpolate the load error into the banner.
    @Test func aLoadFailureDegradesAndRaisesTheBanner() {
        let store = FakeMCPServerStore(rows: [X.stdio("gh-secret-name")])
        store.loadError = FakeEnvironmentStoreError(operation: "decode row gh-secret-name")
        let registry = MCPServerRegistry(store: store, secureStore: FakeSecureValueStore(), isReadOnly: false)

        registry.load()

        #expect(registry.loadFailure == "MCP servers could not be loaded, so panes start without them.")
        #expect(registry.servers.isEmpty)
        #expect(registry.isReadOnly)
        #expect(resolve(registry) == .success(.empty))
    }

    // MARK: - R20: unsupported rows

    /// **R20.** A loaded row with an unknown transport cannot be enabled,
    /// has a not-applied reason, and can still be deleted.
    ///
    /// Production edit that makes this fail: allow enabling an unsupported
    /// row; or refuse deleting one.
    @Test func anUnknownTransportCannotBeEnabledButCanBeDeleted() {
        var sse = X.stdio("legacy", isEnabled: false)
        sse.transport = .unsupported("sse")
        let (registry, store, _) = makeRegistry([sse])

        #expect(registry.setEnabled(id: sse.id, true) == .refused(.unsupportedTransport))
        #expect(registry.notAppliedReason(for: sse.id) != nil)
        #expect(savedRecord(registry.remove(id: sse.id)) != nil)
        #expect(store.rows.isEmpty)
    }

    /// **R16's load half.** A hand-edited row whose name fails the rule has
    /// a not-applied reason; a valid enabled row has none.
    ///
    /// Production edit that makes this fail: report no reason for an
    /// invalid name.
    @Test func anInvalidNameRowIsReportedNotApplied() {
        let bad = X.stdio("a.b")
        let good = X.stdio("ok")
        let (registry, _, _) = makeRegistry([bad, good])
        #expect(registry.notAppliedReason(for: bad.id) != nil)
        #expect(registry.notAppliedReason(for: good.id) == nil)
        #expect(registry.servers.count == 2)
    }

    // MARK: - R36, SP-M13: enabling past the cap

    /// **R36, plan 5.8.** Four enabled 32,063-byte servers plus a disabled
    /// fifth: enabling the fifth measures 160,315 and is refused; after
    /// disabling one, enabling the fifth is saved.
    ///
    /// Production edit that makes this fail: skip the total check in
    /// `setEnabled(true)`; or run it on disable.
    @Test func enablingPastTheCapIsRefused() throws {
        let four = (1...4).map { X.stdio("s\($0)", arguments: [X.bigArgument]) }
        let fifth = X.stdio("s5", arguments: [X.bigArgument], isEnabled: false)
        let first = try #require(four.first)
        let (registry, _, _) = makeRegistry(four + [fifth])

        #expect(registry.setEnabled(id: fifth.id, true) == .refused(.totalTooLarge(limit: 131_072, measured: 160_315)))
        #expect(savedRecord(registry.setEnabled(id: first.id, false)) != nil)
        #expect(savedRecord(registry.setEnabled(id: fifth.id, true))?.isEnabled == true)
    }

    /// **R36, SP-M13, falsifier survivor B16: the boundary is inclusive.**
    /// Four enabled `s1`..`s4` (plan 5.8: 32,063 bytes each, 128,252) plus a
    /// DISABLED http `h` with one secure `Authorization` header stored at
    /// `valueBytes` 2,677 (118 for its `-c` pair plus 24 + 2,677 + 1 for
    /// `FLIGHTDECK_MCP_SECRET_1=<v>`): enabling `h` lands EXACTLY on
    /// 131,072 and is allowed. Paired refusal in the same body: at 2,678
    /// bytes the total is 131,073 and enabling is refused with that
    /// measure. The premise sums the plan's literal argv and environment
    /// strings by hand, never through `saveTimeBytes` or `MCPLaunchConfig`.
    ///
    /// Production edit that makes this fail (B16): `setEnabled`'s check
    /// `if measured > MCPServerLimits.maxSpawnBytes` changed to `>=`.
    @Test func enablingExactlyToTheCapIsAllowed() throws {
        func sBytes(_ n: Int) -> Int {
            let value = "mcp_servers.s\(n)={command=\"/bin/echo\",args=[\"" + X.bigArgument + "\"],enabled=true}"
            return ("-c".utf8.count + 1) + (value.utf8.count + 1)
        }
        let hValue = #"mcp_servers.h={url="https://x.test/mcp",env_http_headers={"Authorization"="FLIGHTDECK_MCP_SECRET_1"},enabled=true}"#
        let hBytes = ("-c".utf8.count + 1) + (hValue.utf8.count + 1)
        func secretBytes(_ length: Int) -> Int { "FLIGHTDECK_MCP_SECRET_1=".utf8.count + length + 1 }
        let fourServers = (1...4).map(sBytes).reduce(0, +)
        try #require(fourServers == 128_252, "premise: plan 5.8's four servers measure 128,252, got \(fourServers)")
        try #require(hBytes == 118, "premise: plan 5.8's h pair measures 118, got \(hBytes)")
        try #require(fourServers + hBytes + secretBytes(2_677) == 131_072, "premise: 2,677 bytes lands exactly on the cap")
        try #require(fourServers + hBytes + secretBytes(2_678) == 131_073, "premise: 2,678 bytes is one over")

        let four = (1...4).map { X.stdio("s\($0)", arguments: [X.bigArgument]) }
        let atCap = X.http("h", headers: [X.secure(.header, "Authorization", valueBytes: 2_677)], isEnabled: false)
        let (allowed, allowedStore, _) = makeRegistry(four + [atCap])
        let outcome = allowed.setEnabled(id: atCap.id, true)
        #expect(savedRecord(outcome)?.isEnabled == true, "enabling exactly to the cap was refused: \(outcome)")
        #expect(allowedStore.row(id: atCap.id)?.isEnabled == true)

        let overCap = X.http("h", headers: [X.secure(.header, "Authorization", valueBytes: 2_678)], isEnabled: false)
        let (refused, refusedStore, _) = makeRegistry(four + [overCap])
        #expect(refused.setEnabled(id: overCap.id, true) == .refused(.totalTooLarge(limit: 131_072, measured: 131_073)))
        #expect(refusedStore.row(id: overCap.id)?.isEnabled == false)
    }

    // MARK: - R1, SP-M11, X6: delete tombstones before any Keychain delete

    /// **R1, SP-M11, fixture X6.** Deleting a server with two secure
    /// entries: ONE store delete carries both accounts as tombstones and
    /// precedes both Keychain deletes in the shared log; afterwards both
    /// items and both tombstones are gone.
    ///
    /// Production edit that makes this fail (the plan's falsifier): delete
    /// the Keychain items before the store transaction; or delete the row
    /// without tombstoning.
    @Test func deleteTombstonesThenDeletesEveryItem() throws {
        let log = EnvironmentStoreEventLog()
        let a = X.secure(.environment, "A", valueBytes: 1)
        let b = X.secure(.header, "B", valueBytes: 1)
        var server = X.stdio("x", environment: [a])
        server.headers = [b]
        let secure = FakeSecureValueStore(eventLog: log)
        secure.seed(account: X.account(a.id), value: "1")
        secure.seed(account: X.account(b.id), value: "2")
        let (registry, store, _) = makeRegistry([server], secure: secure, log: log)

        #expect(savedRecord(registry.remove(id: server.id)) != nil)

        #expect(Set(store.tombstonedAccountsPerCall.last ?? []) == [X.account(a.id), X.account(b.id)])
        let events = log.events
        let storeDelete = try #require(events.firstIndex(of: "store.delete"), "the row was never deleted")
        let secureDeletes = events.enumerated().filter { $0.element == "secure.delete" }.map(\.offset)
        #expect(secureDeletes.count == 2)
        #expect(secureDeletes.allSatisfy { $0 > storeDelete })
        #expect(secure.items.isEmpty)
        #expect(store.tombstones.isEmpty)
        #expect(registry.servers.isEmpty)
    }

    /// **R63.** A failed Keychain delete leaves its tombstone for the next
    /// sweep, which then deletes the item and clears the tombstone.
    ///
    /// Production edit that makes this fail: clear the tombstone on a
    /// failed delete; or never sweep.
    @Test func aFailedDeleteLeavesTheTombstone() {
        let entry = X.secure(.environment, "A", valueBytes: 1)
        let server = X.stdio("x", environment: [entry])
        let secure = FakeSecureValueStore()
        secure.seed(account: X.account(entry.id), value: "1")
        secure.deleteFailuresRemaining = 1
        let (registry, store, _) = makeRegistry([server], secure: secure)

        _ = registry.remove(id: server.id)
        #expect(store.tombstones == [X.account(entry.id)])
        #expect(secure.items[X.account(entry.id)] == "1")

        registry.sweepTombstonedSecrets()
        #expect(secure.items[X.account(entry.id)] == nil)
        #expect(store.tombstones.isEmpty)
    }

    /// **R9, SP-M11's second half.** The sweep deletes a tombstoned account
    /// that no row references and NEVER one a row still references (a
    /// failed workstream delete left the rows, R9); the referenced
    /// tombstone lingers harmlessly.
    ///
    /// Production edit that makes this fail: sweep every tombstone without
    /// the reference check.
    @Test func aTombstoneOnAReferencedAccountIsNeverSwept() {
        let referenced = X.secure(.environment, "KEPT", valueBytes: 1)
        let orphan = UUID()
        let secure = FakeSecureValueStore()
        secure.seed(account: X.account(referenced.id), value: "kept")
        secure.seed(account: X.account(orphan), value: "orphan")
        let (registry, store, _) = makeRegistry([X.stdio("x", environment: [referenced])], secure: secure)
        store.seedTombstone(X.account(referenced.id))
        store.seedTombstone(X.account(orphan))

        registry.sweepTombstonedSecrets()

        #expect(secure.items[X.account(referenced.id)] == "kept")
        #expect(secure.items[X.account(orphan)] == nil)
        #expect(store.tombstones == [X.account(referenced.id)])
    }

    /// **R64.** When the sweep's fresh reload fails, nothing is swept;
    /// once it succeeds, the same tombstone is swept.
    ///
    /// Production edit that makes this fail: sweep from the in-memory
    /// `servers` when the reload fails.
    @Test func aFailedReloadSweepsNothing() {
        let orphan = UUID()
        let secure = FakeSecureValueStore()
        secure.seed(account: X.account(orphan), value: "orphan")
        let (registry, store, _) = makeRegistry([], secure: secure)
        store.seedTombstone(X.account(orphan))
        store.loadError = FakeEnvironmentStoreError(operation: "reload")

        registry.sweepTombstonedSecrets()
        #expect(secure.items[X.account(orphan)] == "orphan")
        #expect(secure.deleteCount == 0)

        store.loadError = nil
        registry.sweepTombstonedSecrets()
        #expect(secure.items[X.account(orphan)] == nil)
    }

    /// **R18 for the sweep.** A read-only registry never sweeps.
    ///
    /// Production edit that makes this fail: drop the writable guard.
    @Test func aReadOnlyRegistryNeverSweeps() {
        let orphan = UUID()
        let secure = FakeSecureValueStore()
        secure.seed(account: X.account(orphan), value: "orphan")
        let (readOnly, readOnlyStore, _) = makeRegistry([], secure: secure, isReadOnly: true)
        readOnlyStore.seedTombstone(X.account(orphan))
        readOnly.sweepTombstonedSecrets()
        #expect(secure.items[X.account(orphan)] == "orphan")

        let (writable, writableStore, _) = makeRegistry([], secure: secure)
        writableStore.seedTombstone(X.account(orphan))
        writable.sweepTombstonedSecrets()
        #expect(secure.items[X.account(orphan)] == nil, "control: a writable registry sweeps the same tombstone")
    }

    // MARK: - Update: R67 to R69

    /// **R67.** Toggling a plain entry to secure moves the value to the
    /// Keychain, leaves the row value `nil`, and asks the store for the WAL
    /// checkpoint.
    ///
    /// Production edit that makes this fail: skip the checkpoint request;
    /// or keep the plaintext on the row.
    @Test func plainToSecureMovesTheValueAndCheckpoints() throws {
        let entry = X.plain(.environment, "TOKEN", "was-plain")
        let server = X.stdio("x", environment: [entry])
        let (registry, store, secure) = makeRegistry([server])

        var draft = X.stdioDraft("x", environment: [X.entryDraft("TOKEN", "now-secure", isSecure: true, existing: entry.id)])
        draft.isEnabled = true
        #expect(savedRecord(registry.update(id: server.id, draft: draft)) != nil)

        let stored = try #require(store.row(id: server.id)?.environment.first, "the entry row is gone")
        #expect(stored.value == nil)
        #expect(stored.isSecure)
        #expect(secure.items[X.account(stored.id)] == "now-secure")
        #expect(store.checkpointRequests == [true])
    }

    /// **R68.** Secure to plain needs a typed value (blank is
    /// `.missingValue`, no write); with one, the old account is tombstoned
    /// in the row transaction and then deleted.
    ///
    /// Production edit that makes this fail: accept a blank value (the
    /// plain value would silently become empty); or leave the Keychain
    /// item behind.
    @Test func secureToPlainNeedsAValueAndRemovesTheItem() throws {
        let entry = X.secure(.environment, "TOKEN", valueBytes: 3)
        let server = X.stdio("x", environment: [entry])
        let secure = FakeSecureValueStore()
        secure.seed(account: X.account(entry.id), value: "old")
        let (registry, store, _) = makeRegistry([server], secure: secure)

        let blank = X.stdioDraft("x", environment: [X.entryDraft("TOKEN", "", existing: entry.id)])
        #expect(registry.update(id: server.id, draft: blank) == .refused(.missingValue("TOKEN")))
        #expect(store.updateCount == 0)

        let typed = X.stdioDraft("x", environment: [X.entryDraft("TOKEN", "now-plain", existing: entry.id)])
        #expect(savedRecord(registry.update(id: server.id, draft: typed)) != nil)
        #expect(store.tombstonedAccountsPerCall.last == [X.account(entry.id)])
        #expect(secure.items[X.account(entry.id)] == nil)
        #expect(store.row(id: server.id)?.environment.first?.value == "now-plain")
        #expect(store.tombstones.isEmpty)
    }

    /// **R69, SP-M11 for update.** Removing a secure entry in the editor
    /// deletes its row with a tombstone in the same store update, which
    /// precedes the Keychain delete.
    ///
    /// Production edit that makes this fail: delete the Keychain item
    /// before the store update.
    @Test func removingASecureEntryTombstonesThenDeletes() throws {
        let log = EnvironmentStoreEventLog()
        let kept = X.plain(.environment, "KEEP", "k")
        let removed = X.secure(.environment, "GONE", valueBytes: 1)
        let server = X.stdio("x", environment: [kept, removed])
        let secure = FakeSecureValueStore(eventLog: log)
        secure.seed(account: X.account(removed.id), value: "g")
        let (registry, store, _) = makeRegistry([server], secure: secure, log: log)

        let draft = X.stdioDraft("x", environment: [X.entryDraft("KEEP", "k", existing: kept.id)])
        #expect(savedRecord(registry.update(id: server.id, draft: draft)) != nil)

        #expect(store.tombstonedAccountsPerCall.last == [X.account(removed.id)])
        let update = try #require(log.events.firstIndex(of: "store.update"), "the store was never updated")
        let delete = try #require(log.events.firstIndex(of: "secure.delete"), "the Keychain item was never deleted")
        #expect(update < delete)
        #expect(secure.items[X.account(removed.id)] == nil)
        #expect(store.row(id: server.id)?.environment.map(\.name) == ["KEEP"])
    }

    /// **Plan 5.2: an existing secure entry left blank keeps its stored
    /// value** (no Keychain write, no tombstone).
    ///
    /// Production edit that makes this fail: write the blank value over the
    /// stored one.
    @Test func aBlankExistingSecureEntryKeepsItsValue() throws {
        let entry = X.secure(.environment, "TOKEN", valueBytes: 6)
        let server = X.stdio("x", command: "/old", environment: [entry])
        let secure = FakeSecureValueStore()
        secure.seed(account: X.account(entry.id), value: "stored")
        let (registry, store, _) = makeRegistry([server], secure: secure)

        let draft = X.stdioDraft("x", command: "/new", environment: [X.entryDraft("TOKEN", "", isSecure: true, existing: entry.id)])
        let record = try #require(savedRecord(registry.update(id: server.id, draft: draft)), "update did not save")

        #expect(record.command == "/new")
        #expect(secure.items[X.account(entry.id)] == "stored")
        #expect(secure.writeCount == 0)
        #expect(store.tombstones.isEmpty)
    }

    // MARK: - Scope removal preparation

    /// **R7, R8 registry half.** Preparing a project's or workstream's
    /// removal tombstones every secure account in that scope and nothing
    /// else, and deletes nothing yet (the rows still exist).
    ///
    /// Production edit that makes this fail: never tombstone; or delete
    /// the Keychain items before the cascade.
    /// Project preparation here characterizes non-GRDB compatibility only;
    /// production GRDB project cleanup belongs to the deletion transaction.
    @Test func preparingAScopeRemovalTombstonesOnlyThatScope() {
        let project = UUID()
        let workstream = WorkstreamID()
        let projectEntry = X.secure(.environment, "P", valueBytes: 1)
        let workstreamEntry = X.secure(.header, "W", valueBytes: 1)
        let globalEntry = X.secure(.environment, "G", valueBytes: 1)
        let secure = FakeSecureValueStore()
        for id in [projectEntry.id, workstreamEntry.id, globalEntry.id] {
            secure.seed(account: X.account(id), value: "v")
        }
        let (registry, store, _) = makeRegistry([
            X.stdio("p", scope: .project(project), environment: [projectEntry]),
            X.http("w", scope: .workstream(workstream), headers: [workstreamEntry]),
            X.stdio("g", environment: [globalEntry]),
        ], secure: secure)

        registry.prepareForProjectRemoval(projectID: project)
        #expect(store.tombstones == [X.account(projectEntry.id)])
        registry.prepareForWorkstreamRemoval(workstreamID: workstream)
        #expect(store.tombstones == [X.account(projectEntry.id), X.account(workstreamEntry.id)])
        #expect(secure.items.count == 3)

        store.cascadeProjectDelete(project)
        store.cascadeWorkstreamDelete(workstream)
        registry.load()
        registry.sweepTombstonedSecrets()
        #expect(Set(secure.items.keys) == [X.account(globalEntry.id)])
    }

    // MARK: - Resolution

    /// **Plan 5.3 numbering, under Amendment 1 finding 3.** Effective
    /// servers in NAME order; within a server its used kind (env for stdio,
    /// headers for http) in ORDINAL order; numbered from 1 across the whole
    /// spawn. Fixture, handed over in reverse and with ordinals scrambled:
    /// http `a` with secure headers `A_H1` (ordinal 0), `A_H2` (ordinal 1)
    /// and a plain `X-Plain`; stdio `b` with secure env `B_E1` (0), `B_E2`
    /// (1); stdio `c` with secure env `C_ENV` and a STORED secure header
    /// `C_HDR` (an unused kind, a hand-edited shape). Expected, literally:
    /// `A_H1`=1, `A_H2`=2, `B_E1`=3, `B_E2`=4, `C_ENV`=5, and `C_HDR` is
    /// neither numbered, resolved nor read. Name order and kind order both
    /// matter: numbering every env entry before any header would give `b`
    /// 1 and 2. Every read is non-interactive.
    ///
    /// Production edit that makes this fail: resolve servers in stored
    /// rather than name order; number all env entries across servers before
    /// headers; restart the numbering per server; number by array position
    /// rather than ordinal; or read and number a stdio server's header
    /// entries (finding 3 reverted).
    @Test func secretsAreNumberedInTheDeterministicOrder() throws {
        let aH2 = X.secure(.header, "A_H2", valueBytes: 2, ordinal: 1)
        let aPlain = X.plain(.header, "X-Plain", "p", ordinal: 2)
        let aH1 = X.secure(.header, "A_H1", valueBytes: 2, ordinal: 0)
        let a = X.http("a", headers: [aH2, aPlain, aH1])
        let bE2 = X.secure(.environment, "B_E2", valueBytes: 2, ordinal: 1)
        let bE1 = X.secure(.environment, "B_E1", valueBytes: 2, ordinal: 0)
        let b = X.stdio("b", environment: [bE2, bE1])
        let cEnv = X.secure(.environment, "C_ENV", valueBytes: 2)
        let cHeader = X.secure(.header, "C_HDR", valueBytes: 2)
        var c = X.stdio("c", environment: [cEnv])
        c.headers = [cHeader]
        let secure = FakeSecureValueStore()
        for (entry, value) in [(aH1, "h1"), (aH2, "h2"), (bE1, "e1"), (bE2, "e2"), (cEnv, "ce"), (cHeader, "ch")] {
            secure.seed(account: X.account(entry.id), value: value)
        }
        let (registry, _, _) = makeRegistry([c, b, a], secure: secure)

        guard case .success(let inputs) = resolve(registry) else {
            Issue.record("resolution failed")
            return
        }
        #expect(inputs.secretEntries == [
            EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "h1"),
            EnvironmentEntry("FLIGHTDECK_MCP_SECRET_2", "h2"),
            EnvironmentEntry("FLIGHTDECK_MCP_SECRET_3", "e1"),
            EnvironmentEntry("FLIGHTDECK_MCP_SECRET_4", "e2"),
            EnvironmentEntry("FLIGHTDECK_MCP_SECRET_5", "ce"),
        ])
        try #require(inputs.servers.map(\.name) == ["a", "b", "c"], "servers are not in name order: \(inputs.servers.map(\.name))")
        let resolvedA = try #require(inputs.servers.first { $0.name == "a" }, "a missing")
        let resolvedB = try #require(inputs.servers.first { $0.name == "b" }, "b missing")
        let resolvedC = try #require(inputs.servers.first { $0.name == "c" }, "c missing")
        #expect(resolvedA.headers == [
            MCPResolvedEntry(name: "A_H1", value: .environmentVariable("FLIGHTDECK_MCP_SECRET_1")),
            MCPResolvedEntry(name: "A_H2", value: .environmentVariable("FLIGHTDECK_MCP_SECRET_2")),
            MCPResolvedEntry(name: "X-Plain", value: .literal("p")),
        ])
        #expect(resolvedA.environment == [])
        #expect(resolvedB.environment == [
            MCPResolvedEntry(name: "B_E1", value: .environmentVariable("FLIGHTDECK_MCP_SECRET_3")),
            MCPResolvedEntry(name: "B_E2", value: .environmentVariable("FLIGHTDECK_MCP_SECRET_4")),
        ])
        #expect(resolvedC.environment == [MCPResolvedEntry(name: "C_ENV", value: .environmentVariable("FLIGHTDECK_MCP_SECRET_5"))])
        #expect(resolvedC.headers == [])
        #expect(secure.reads.count == 5)
        #expect(!secure.reads.contains { $0.account == X.account(cHeader.id) })
        #expect(secure.reads.allSatisfy { !$0.allowUserInteraction })
    }

    /// **R4, R5, SP-M5's registry half.** A missing, interaction-requiring,
    /// or denied secure value refuses with the server, kind, entry, scope
    /// text (from `describeScope`) and the environment registry's status
    /// wording.
    ///
    /// Production edit that makes this fail: skip the unreadable entry and
    /// resolve the rest; or word the status differently.
    @Test func anUnreadableSecureValueRefusesNamingIt() {
        let project = UUID()
        let header = X.secure(.header, "Authorization", valueBytes: 1)
        let env = X.secure(.environment, "TOKEN", valueBytes: 1)
        let secure = FakeSecureValueStore()
        let (registry, _, _) = makeRegistry([
            X.http("h", scope: .project(project), headers: [header]),
        ], secure: secure)
        #expect(resolve(registry, projectID: project) == .failure(.secureValueUnavailable(server: "h", kind: .header, entry: "Authorization", scope: "project Alpha", status: "not found")))

        secure.seed(account: X.account(header.id), value: "ok")
        #expect((try? resolve(registry, projectID: project).get())?.secretEntries == [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "ok")])

        let interaction = FakeSecureValueStore()
        interaction.readFailures[X.account(env.id)] = .interactionRequired
        let (locked, _, _) = makeRegistry([X.stdio("t", environment: [env])], secure: interaction)
        #expect(resolve(locked) == .failure(.secureValueUnavailable(server: "t", kind: .environment, entry: "TOKEN", scope: "global", status: "requires unlocking the Keychain")))

        let denied = FakeSecureValueStore()
        denied.readFailures[X.account(env.id)] = .denied(-25_293)
        let (refused, _, _) = makeRegistry([X.stdio("t", environment: [env])], secure: denied)
        #expect(resolve(refused) == .failure(.secureValueUnavailable(server: "t", kind: .environment, entry: "TOKEN", scope: "global", status: "OSStatus -25293")))
    }

    /// **R6.** A secure value on a definition overridden by a narrower one,
    /// or on a disabled definition, is never read and cannot block a spawn.
    /// Paired positive: resolving where the global one IS effective refuses
    /// on that same missing value, so it really is unreadable.
    ///
    /// Production edit that makes this fail: read every definition's
    /// secrets before applying precedence.
    @Test func anOverriddenSecureValueIsNeverRead() {
        let workstream = WorkstreamID()
        let missing = X.secure(.environment, "TOKEN", valueBytes: 1)
        let disabledMissing = X.secure(.environment, "OTHER", valueBytes: 1)
        let secure = FakeSecureValueStore()
        let (registry, _, _) = makeRegistry([
            X.stdio("x", command: "/global", environment: [missing]),
            X.stdio("x", scope: .workstream(workstream), command: "/workstream"),
            X.stdio("y", environment: [disabledMissing], isEnabled: false),
        ], secure: secure)

        guard case .success(let inputs) = resolve(registry, workstreamID: workstream) else {
            Issue.record("an overridden or disabled secure value blocked the spawn")
            return
        }
        #expect(inputs.servers.map(\.command) == ["/workstream"])
        #expect(secure.reads.isEmpty)

        #expect(resolve(registry) == .failure(.secureValueUnavailable(server: "x", kind: .environment, entry: "TOKEN", scope: "global", status: "not found")))
    }

    /// **R35, SP-M13 at spawn, plan 5.8 literals.** Hand-edited rows past
    /// the save-time guard: five enabled 32,063-byte servers refuse with
    /// `.tooLarge(limit: 131_072, measured: 160_315)`; four resolve. With
    /// the four plus `h` whose secure header value is 2,677 bytes the total
    /// is exactly 131,072 (allowed); 2,678 is 131,073 (refused). The
    /// spawn-time measure uses the value's actual bytes (R72), not
    /// `valueBytes`.
    ///
    /// Production edit that makes this fail: skip the spawn-time check; or
    /// measure secure values by their stored `valueBytes` (here set wrong
    /// on purpose).
    @Test func theSpawnTimeCapUsesActualBytes() {
        let five = (1...5).map { X.stdio("s\($0)", arguments: [X.bigArgument]) }
        let (tooMany, _, _) = makeRegistry(five)
        #expect(resolve(tooMany) == .failure(.tooLarge(limit: 131_072, measured: 160_315)))

        let (four, _, _) = makeRegistry(Array(five.prefix(4)))
        #expect((try? resolve(four).get())?.servers.count == 4)

        let header = X.secure(.header, "Authorization", valueBytes: 1)
        let rows = Array(five.prefix(4)) + [X.http("h", headers: [header])]
        let atCap = FakeSecureValueStore()
        atCap.seed(account: X.account(header.id), value: String(repeating: "t", count: 2_677))
        let (allowed, _, _) = makeRegistry(rows, secure: atCap)
        #expect((try? resolve(allowed).get())?.servers.count == 5)

        let overCap = FakeSecureValueStore()
        overCap.seed(account: X.account(header.id), value: String(repeating: "t", count: 2_678))
        let (refused, _, _) = makeRegistry(rows, secure: overCap)
        #expect(resolve(refused) == .failure(.tooLarge(limit: 131_072, measured: 131_073)))
    }
}

// MARK: - Amendment 1 (review findings 1, 2, 3, 6)

/// A secure store that fails the NEXT write for each account named in
/// `failNextWrite` once, and records every write and delete, in order, with
/// its account. Amendment 1 finding 1's fixture: a partial secret-write
/// failure, then a retry.
@MainActor
final class ScriptedMCPSecureStore: SecureValueStore {
    enum Operation: Equatable {
        case write(String)
        case delete(String)
    }

    private(set) var items: [String: String] = [:]
    private(set) var log: [Operation] = []
    var failNextWrite: Set<String> = []

    func seed(account: String, value: String) {
        items[account] = value
    }

    func read(account: String, allowUserInteraction: Bool) -> Result<String, SecureValueError> {
        guard let value = items[account] else { return .failure(.notFound) }
        return .success(value)
    }

    func write(account: String, value: String, label: String) throws {
        log.append(.write(account))
        if failNextWrite.remove(account) != nil {
            throw SecureValueError.unexpected(-25_300)
        }
        items[account] = value
    }

    func delete(account: String) throws {
        log.append(.delete(account))
        guard items.removeValue(forKey: account) != nil else { throw SecureValueError.notFound }
    }

    /// Accounts both written and deleted within `log[from...]`, in that
    /// order (a write followed later by a delete of the same account).
    func writtenThenDeleted(since from: Int) -> [String] {
        let slice = log.dropFirst(from)
        var written: Set<String> = []
        var offenders: [String] = []
        for operation in slice {
            switch operation {
            case .write(let account): written.insert(account)
            case .delete(let account): if written.contains(account) { offenders.append(account) }
            }
        }
        return offenders
    }
}

extension MCPServerRegistryTests {
    private func scriptedRegistry(_ rows: [MCPServerRecord] = []) -> (MCPServerRegistry, FakeMCPServerStore, ScriptedMCPSecureStore) {
        let store = FakeMCPServerStore(rows: rows)
        let secure = ScriptedMCPSecureStore()
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()
        return (registry, store, secure)
    }

    /// **Amendment 1 finding 1, A1-R1.** `add` with secure `A` and `B`,
    /// where `A`'s write fails: `.savedWithoutSecrets(names: ["A"])`. Then
    /// the retry `update` with the SAME entry drafts (`existingEntryID ==
    /// nil`, same ids: the exact shape the editor produced): `.saved`, both
    /// items readable with their typed values, no tombstone left, both
    /// stored entries still secure.
    ///
    /// Production edit that makes this fail (the amendment's falsifier):
    /// look up `oldEntry` only through `existingEntryID` in `diffEntries`
    /// (the stored entries are then tombstoned and deleted after the write).
    @Test func retryAfterPartialSecretFailureKeepsEveryItem() throws {
        let (registry, store, secure) = scriptedRegistry()
        let a = X.entryDraft("A", "tok-a", isSecure: true)
        let b = X.entryDraft("B", "tok-b", isSecure: true)
        secure.failNextWrite = [X.account(a.id)]
        let draft = X.stdioDraft("s", command: "/bin/echo", environment: [a, b])

        let first = registry.add(draft)
        guard case .savedWithoutSecrets(let record, let names) = first else {
            Issue.record("premise: expected .savedWithoutSecrets, got \(first)")
            return
        }
        try #require(names == ["A"], "premise: only A failed")

        let retry = registry.update(id: record.id, draft: draft)

        #expect(savedRecord(retry) != nil, "retry outcome: \(retry)")
        #expect(secure.read(account: X.account(a.id), allowUserInteraction: false) == .success("tok-a"))
        #expect(secure.read(account: X.account(b.id), allowUserInteraction: false) == .success("tok-b"))
        #expect(store.tombstones.isEmpty)
        #expect(store.row(id: record.id)?.environment.map(\.isSecure) == [true, true])
    }

    /// **Amendment 1 finding 1, A1-R2.** An Edit-mode save adds secure `K`
    /// beside a stored plain `P`, and `K`'s write fails
    /// (`.savedWithoutSecrets(names: ["K"])`); the retry with the same
    /// drafts leaves `K` readable and no tombstone.
    ///
    /// Production edit that makes this fail: the same `diffEntries` lookup
    /// through `existingEntryID` alone.
    @Test func editModeAddedSecureEntryRetry() throws {
        let plain = X.plain(.environment, "P", "p")
        let server = X.stdio("s", environment: [plain])
        let (registry, store, secure) = scriptedRegistry([server])
        let k = X.entryDraft("K", "k-1", isSecure: true)
        secure.failNextWrite = [X.account(k.id)]
        let draft = X.stdioDraft("s", environment: [X.entryDraft("P", "p", existing: plain.id), k])

        let first = registry.update(id: server.id, draft: draft)
        guard case .savedWithoutSecrets(_, let names) = first else {
            Issue.record("premise: expected .savedWithoutSecrets, got \(first)")
            return
        }
        try #require(names == ["K"], "premise: only K failed")

        let retry = registry.update(id: server.id, draft: draft)

        #expect(savedRecord(retry) != nil, "retry outcome: \(retry)")
        #expect(secure.read(account: X.account(k.id), allowUserInteraction: false) == .success("k-1"))
        #expect(store.tombstones.isEmpty)
    }

    /// **Amendment 1 finding 1, the invariant.** Across both retry shapes,
    /// no single `update` call writes an account and then deletes it.
    /// A1-R3's normal edit (a fresh draft id with `existingEntryID` naming
    /// the stored entry) is included as the third call and must also hold.
    ///
    /// Production edit that makes this fail: drop the post-diff filter AND
    /// the `oldByID` fix (either alone keeps this green; the first finding-1
    /// test catches the lookup).
    @Test func aSaveNeverWritesAndTombstonesOneAccount() throws {
        let (registry, _, secure) = scriptedRegistry()
        let a = X.entryDraft("A", "tok-a", isSecure: true)
        secure.failNextWrite = [X.account(a.id)]
        let draft = X.stdioDraft("s", environment: [a])
        guard case .savedWithoutSecrets(let record, _) = registry.add(draft) else {
            Issue.record("premise: the first add should save without its secret")
            return
        }

        let beforeRetry = secure.log.count
        _ = registry.update(id: record.id, draft: draft)
        #expect(secure.writtenThenDeleted(since: beforeRetry).isEmpty, "one update wrote then deleted: \(secure.writtenThenDeleted(since: beforeRetry))")

        let stored = try #require(registry.servers.first?.environment.first, "premise: the entry is stored")
        let beforeEdit = secure.log.count
        _ = registry.update(id: record.id, draft: X.stdioDraft("s", environment: [X.entryDraft("A", "tok-a2", isSecure: true, existing: stored.id)]))
        #expect(secure.writtenThenDeleted(since: beforeEdit).isEmpty)
        #expect(secure.read(account: X.account(stored.id), allowUserInteraction: false) == .success("tok-a2"))
    }

    /// **Amendment 1 finding 2, A1-R4 and A1-R5.** A stored plain `FOO`
    /// switched to Secure with its value cleared is refused
    /// `.missingValue("FOO")` and the stored entry stays plain `"bar"`.
    /// Positive twin: with the value `"bar2"` it saves, the Keychain holds
    /// it, and the store is asked for the WAL checkpoint.
    ///
    /// Production edit that makes this fail: allow a blank secure value
    /// whenever `existingEntryID != nil` (the code at 288695b), without
    /// checking that the stored entry is secure.
    @Test func plainToSecureWithBlankValueIsRefused() throws {
        let foo = X.plain(.environment, "FOO", "bar")
        let server = X.stdio("s", environment: [foo])
        let (registry, store, secure) = scriptedRegistry([server])

        let blank = X.stdioDraft("s", environment: [X.entryDraft("FOO", "", isSecure: true, existing: foo.id)])
        #expect(registry.update(id: server.id, draft: blank) == .refused(.missingValue("FOO")))
        let stored = try #require(store.row(id: server.id)?.environment.first, "the entry row is gone")
        #expect(!stored.isSecure)
        #expect(stored.value == "bar")

        let typed = X.stdioDraft("s", environment: [X.entryDraft("FOO", "bar2", isSecure: true, existing: foo.id)])
        #expect(savedRecord(registry.update(id: server.id, draft: typed)) != nil)
        #expect(secure.read(account: X.account(foo.id), allowUserInteraction: false) == .success("bar2"))
        #expect(store.checkpointRequests.last == true)
    }

    /// **Amendment 1 finding 3, A1-R6.** A stored stdio server with secure
    /// `TOKEN` (item `"t"`) saved as HTTP with its env drafts unchanged:
    /// `.saved`, `environment == []`, the item is deleted, and no tombstone
    /// is left.
    ///
    /// Production edit that makes this fail: store both kinds regardless of
    /// transport (`recordFromDraft` at 288695b).
    @Test func switchingTransportDropsTheOtherKind() throws {
        let token = X.secure(.environment, "TOKEN", valueBytes: 1)
        let server = X.stdio("s", environment: [token])
        let (registry, store, secure) = scriptedRegistry([server])
        secure.seed(account: X.account(token.id), value: "t")

        var draft = X.httpDraft("s", url: "https://x.test/mcp")
        draft.environment = [X.entryDraft("TOKEN", "", isSecure: true, existing: token.id)]
        let record = try #require(savedRecord(registry.update(id: server.id, draft: draft)), "the switch did not save")

        #expect(record.environment == [])
        #expect(store.row(id: server.id)?.environment == [])
        #expect(secure.read(account: X.account(token.id), allowUserInteraction: false) == .failure(.notFound))
        #expect(store.tombstones.isEmpty)
    }

    /// **Amendment 1 finding 3, A1-R7.** A hand-edited HTTP row carrying a
    /// secure env entry with no Keychain item spawns normally: one server
    /// with only its header, no environment, and no secret entry.
    ///
    /// Production edit that makes this fail: resolve both kinds for every
    /// transport (the missing env item then refuses the spawn).
    @Test func resolutionIgnoresTheUnusedKind() {
        var record = X.http("h", headers: [X.plain(.header, "X-A", "1")])
        record.environment = [X.secure(.environment, "E", valueBytes: 3)]
        let (registry, _, _) = scriptedRegistry([record])

        let result = resolve(registry)
        guard case .success(let inputs) = result else {
            Issue.record("the unused kind blocked the spawn: \(result)")
            return
        }
        #expect(inputs.servers.map(\.name) == ["h"])
        #expect(inputs.servers.first?.headers == [MCPResolvedEntry(name: "X-A", value: .literal("1"))])
        #expect(inputs.servers.first?.environment == [])
        #expect(inputs.secretEntries == [])
    }

    /// **Amendment 1 finding 6, A1-R14, the registry half.** A hand-edited
    /// enabled row named `FlightDeck` is reported
    /// `"reserved name, not applied"` and never reaches a spawn.
    ///
    /// Production edit that makes this fail: check only
    /// `isValidServerName` in `notAppliedReason` and `effective`.
    @Test func aReservedNameIsNeverApplied() {
        let reserved = X.stdio("FlightDeck", command: "/bin/true")
        let (registry, _, _) = scriptedRegistry([reserved])
        #expect(registry.notAppliedReason(for: reserved.id) == "reserved name, not applied")
        #expect((try? resolve(registry).get())?.servers.isEmpty == true)
    }
}
