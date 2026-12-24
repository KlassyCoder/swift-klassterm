import Foundation
import GRDB
import Testing
@testable import KlassTerm

/// Store, migration, and binding tests for standing conversation approvals
/// (batch B4 of the API Chat Composer plan, with Amendment 1). Every test
/// runs against a real `KlassTermDatabase` in `TestScratch`.
///
/// Provenance: approval rows that a void rule or an atomicity test acts on
/// are seeded and counted with raw SQL bound to the lowercase provider id,
/// so those tests do not depend on `saveConversationApproval` or
/// `loadConversationApprovals`. The round-trip tests (D36, D31, D51) use
/// the store API on purpose and check it against raw SQL. Expected origins
/// are literals derived by hand from RFC 3986 defaults (https 443, http 80).
///
/// Each test first requires the v22 table, so before the migration exists
/// every test fails on that assertion rather than on a thrown "no such
/// table" error.
@MainActor
@Suite("AI provider conversation approval store (B4)", .serialized)
struct AIProviderConversationApprovalStoreTests {
    private static let table = "aiProviderConversationApproval"
    private static let v22 = "v22_ai_provider_conversation_approval"
    private static let customURL = "https://custom.example/v1"
    private static let customOrigin = APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443)
    private static let approvedAt = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15 08:00:00 UTC
    private static let approvedAtText = "2027-01-15 08:00:00.000"

    /// Every shipped migration identifier at base 7827235, in registration
    /// order, transcribed from `KlassTermSchema.migrator`.
    private static let shippedMigrations = [
        "v1", "v1_import_legacy_json", "v2_worktree", "v3_worktree_disk_cleanup", "v4_window",
        "v5_pane_cli", "v6_environment_variable", "v7_pane_session_title", "v8_display_profile",
        "v9_workstream_closed", "v10_workstream_default_project", "v11_api_chat", "v12_mcp_server",
        "v13_peer_message", "v14_peer_auto_deliver_default", "v14_mcp_server_projects",
        "v15_codex_auto_compaction", "v16_session_prompt_schedule", "v17_weekly_usage_prompt_trigger",
        "v18_pane_mcp_selection", "v19_default_session_mcp_selection_empty", "v20_claude_auto_compaction",
        "v21_codex_network_access",
    ]

    // MARK: - D25: migration

    /// Row D25 (fresh database). Production edit that makes this fail: skip
    /// registering v22, register it before v21, rename or reorder a shipped
    /// identifier, misspell the table or a column, drop the primary key, or
    /// drop `ON DELETE CASCADE`.
    @Test func v22RegistersOnceAfterV21WithTheApprovalTable() throws {
        let f = try Self.fixture()
        let applied = try f.database.queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") }
        #expect(applied == Self.shippedMigrations + [Self.v22], "v22 is applied once, after every shipped identifier")
        try Self.requireTable(f)
        let columns = try f.database.queue.read {
            try String.fetchAll($0, sql: "SELECT name FROM pragma_table_info('aiProviderConversationApproval') ORDER BY cid")
        }
        #expect(columns == ["providerId", "kind", "scheme", "host", "effectivePort", "approvedAt"])
        let primaryKey = try f.database.queue.read {
            try String.fetchAll($0, sql: "SELECT name FROM pragma_table_info('aiProviderConversationApproval') WHERE pk > 0")
        }
        #expect(primaryKey == ["providerId"], "one approval per provider")
        let foreignKeys = try f.database.queue.read {
            try String.fetchAll($0, sql: """
                SELECT "table" || '|' || "from" || '|' || "to" || '|' || on_delete
                FROM pragma_foreign_key_list('aiProviderConversationApproval')
                """)
        }
        #expect(foreignKeys == ["aiProvider|providerId|id|CASCADE"])
    }

    /// Row D25 (upgraded database). Production edit that makes this fail:
    /// create the table only on a fresh database, apply v22 twice on
    /// reopen, or drop or rewrite existing provider rows during v22.
    @Test func v21DatabaseUpgradesToTheApprovalTableAndKeepsItsProviders() throws {
        let url = try Self.scratchFile()
        try KlassTermSchema.migrateForTesting(fileURL: url, upTo: "v21_codex_network_access")
        let providerID = UUID()
        do {
            let queue = try DatabaseQueue(path: url.path, configuration: KlassTermDatabase.makeConfiguration())
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO aiProvider (id, name, kind, baseURL, defaultModel, isEnabled, createdAt)
                    VALUES (?, 'Old', 'openAICompatible', 'https://custom.example/v1', 'model', 1, ?)
                    """, arguments: [providerID.uuidString.lowercased(), Self.approvedAtText])
            }
            let before = try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'aiProviderConversationApproval'") }
            try #require(before == 0, "premise: a v21 database has no approval table")
        }

        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly, "premise: the upgraded database is writable")
        let migrated = Fixture(url: url, database: database, store: GRDBAIProviderStore(queue: database.queue))
        try Self.requireTable(migrated)
        #expect(try migrated.store.loadAll().map(\.id) == [providerID], "v22 keeps the v21 provider row")
        #expect(try Self.migrationCount(migrated) == 1)

        let reopened = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(try reopened.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v22_ai_provider_conversation_approval'") } == 1)
    }

    // MARK: - Binding

    /// Amendment 1, 3.5 (the binding holds kind and origin). Production edit
    /// that makes this fail: drop the kind from the binding, skip host
    /// lowercasing or the effective-port default, classify the raw URL
    /// instead of the parsed endpoint, or return a binding for an
    /// unparseable URL or an unsupported kind.
    @Test func bindingHoldsTheKindAndTheNormalizedOrigin() {
        #expect(AIProviderConversationBinding.make(kind: .openAICompatible, baseURL: "https://Custom.Example:443/api")
            == AIProviderConversationBinding(kind: .openAICompatible, origin: Self.customOrigin))
        #expect(AIProviderConversationBinding.make(kind: .anthropic, baseURL: "http://localhost:1234")
            == AIProviderConversationBinding(kind: .anthropic, origin: APIChatOrigin(scheme: "http", host: "localhost", effectivePort: 1234)))
        #expect(AIProviderConversationBinding.make(kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL)
            == AIProviderConversationBinding(kind: .openAICompatible, origin: APIChatOrigin(scheme: "https", host: "api.openai.com", effectivePort: 443)))
        #expect(AIProviderConversationBinding.make(kind: .openAICompatible, baseURL: Self.customURL)
            != AIProviderConversationBinding.make(kind: .anthropic, baseURL: Self.customURL), "a kind change at one origin is a different binding")
        #expect(AIProviderConversationBinding.make(kind: .openAICompatible, baseURL: "https://custom.example/v1#frag") == nil)
        #expect(AIProviderConversationBinding.make(kind: .unsupported("future"), baseURL: Self.customURL) == nil)
    }

    // MARK: - D36: lowercase round trip

    /// Row D36 (Amendment 1 item 1). Production edit that makes this fail:
    /// omit `databaseUUIDEncodingStrategy(for:)` `.lowercaseString` (the
    /// record writes an uppercase id that a lowercase raw-SQL revoke cannot
    /// match), bind the store's delete to the uppercase string, map a
    /// column wrongly, or make `origin` anything but the stored fields.
    @Test func recordWrittenApprovalHasALowercaseIDAndARawRevokeRemovesIt() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f)
        let approval = AIProviderConversationApproval(providerId: p.id, kind: .openAICompatible, origin: Self.customOrigin, approvedAt: Self.approvedAt)

        try #require(Self.trySave(f, approval), "the store saved the approval")
        let raw = try f.database.queue.read {
            try String.fetchOne($0, sql: "SELECT providerId || '|' || typeof(providerId) || '|' || kind || '|' || scheme || '|' || host || '|' || effectivePort FROM aiProviderConversationApproval")
        }
        #expect(raw == "\(p.id.uuidString.lowercased())|text|openAICompatible|https|custom.example|443")
        #expect(try f.store.loadConversationApprovals() == [approval])
        #expect(try f.store.loadConversationApprovals().first?.origin == Self.customOrigin)

        try f.database.queue.write {
            try $0.execute(sql: "DELETE FROM aiProviderConversationApproval WHERE providerId = ?", arguments: [p.id.uuidString.lowercased()])
        }
        #expect(try Self.count(f, p.id) == 0, "a lowercase raw revoke removes the record-written row")
        #expect(try f.store.loadConversationApprovals().isEmpty)

        try Self.insertApproval(f, providerID: p.id)
        try #require(try Self.count(f, p.id) == 1, "premise: the raw approval row exists")
        try #require(Self.tryDelete(f, p.id), "the store deleted the approval")
        #expect(try Self.count(f, p.id) == 0, "the store's revoke removes a lowercase raw row")
    }

    // MARK: - D5, D6, D37, D8, D12: void rules and their permits

    /// Row D5 (SP2). Production edit that makes this fail: remove the
    /// delete-on-binding-change from `GRDBAIProviderStore.update`, or delete
    /// without `WHERE providerId = ?` (another provider's approval goes too).
    @Test func originEditVoidsOnlyThatProvidersApproval() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f, name: "P")
        let q = try Self.insertProvider(f, name: "Q")
        try Self.insertApproval(f, providerID: p.id)
        try Self.insertApproval(f, providerID: q.id)

        var moved = p
        moved.baseURL = "https://other.example/v1"
        try f.store.update(moved)

        #expect(try Self.count(f, p.id) == 0, "the origin change voided P's approval")
        #expect(try Self.count(f, q.id) == 1, "Q's approval is untouched")
        #expect(try f.store.loadAll().first { $0.id == p.id }?.baseURL == "https://other.example/v1")
    }

    /// Row D6 (SP2). Production edit that makes this fail: keep the
    /// approval row through an origin change and rely on compare-at-use, so
    /// changing the origin back silently revives it.
    @Test func originChangedAwayAndBackDoesNotReviveTheApproval() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        var p = try Self.insertProvider(f)
        try Self.insertApproval(f, providerID: p.id)

        p.baseURL = "https://other.example/v1"
        try f.store.update(p)
        p.baseURL = Self.customURL
        try f.store.update(p)

        #expect(try Self.count(f, p.id) == 0, "no approval at A after A to B to A")
    }

    /// Rows D7/D37 (Amendment 1 item 2). Production edit that makes this
    /// fail: compare only the origin in the void rule, so a kind change at
    /// one custom origin keeps the approval; or keep the row and rely on
    /// compare-at-use, so changing the kind back revives it.
    @Test func kindChangeAtTheSameOriginVoidsAndChangingBackDoesNotRevive() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        var p = try Self.insertProvider(f)
        try Self.insertApproval(f, providerID: p.id)

        p.kind = .anthropic
        try f.store.update(p)
        #expect(try Self.count(f, p.id) == 0, "the kind change voided the approval")

        p.kind = .openAICompatible
        try f.store.update(p)
        #expect(try Self.count(f, p.id) == 0, "changing the kind back does not revive it")
    }

    /// Rows D8 and D12 (store permits) paired with a final void. Production
    /// edit that makes this fail: compare raw base URLs, paths, unnormalized
    /// hosts, or explicit ports instead of the normalized binding; or void
    /// on any update (a rename or a toggle drops the approval). The last arm
    /// proves the same setup does void on a real origin change.
    @Test func pathHostCasePortRenameAndToggleKeepTheApproval() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        var p = try Self.insertProvider(f)
        try Self.insertApproval(f, providerID: p.id)

        for (label, edit) in Self.keepingEdits {
            edit(&p)
            try f.store.update(p)
            #expect(try Self.count(f, p.id) == 1, "\(label) kept the approval")
        }

        p.baseURL = "https://other.example/v1"
        try f.store.update(p)
        #expect(try Self.count(f, p.id) == 0, "permit check: an origin change voids in this setup")
    }

    private static let keepingEdits: [(String, (inout AIProviderRecord) -> Void)] = [
        ("a path-only edit", { $0.baseURL = "https://custom.example/api/v1" }),
        ("a host case change", { $0.baseURL = "https://CUSTOM.example/api/v1" }),
        ("an explicit :443", { $0.baseURL = "https://custom.example:443/api/v1" }),
        ("a rename", { $0.name = "Renamed provider" }),
        ("disabling", { $0.isEnabled = false }),
        ("re-enabling", { $0.isEnabled = true }),
        ("a model change", { $0.defaultModel = "other-model" }),
    ]

    /// Row D9. Production edit that makes this fail: strip a trailing dot
    /// from the host before comparing (a different DNS name keeps the
    /// approval), or treat an unparseable new URL (binding `nil`) as
    /// unchanged instead of changed.
    @Test func trailingDotHostAndFragmentVoidTheApproval() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        try #require(URLComponents(string: "https://custom.example./v1")?.host == "custom.example.",
            "premise: URLComponents keeps the trailing dot, so the origin string differs")
        var p = try Self.insertProvider(f)
        try Self.insertApproval(f, providerID: p.id)

        p.baseURL = "https://custom.example./v1"
        try f.store.update(p)
        #expect(try Self.count(f, p.id) == 0, "a trailing-dot host is a different origin")

        p.baseURL = Self.customURL
        try f.store.update(p)
        try Self.insertApproval(f, providerID: p.id)
        p.baseURL = "https://custom.example/v1#frag"
        try f.store.update(p)
        #expect(try Self.count(f, p.id) == 0, "an unparseable URL counts as a changed binding")
    }

    // MARK: - D10, D31: stored-value validity

    /// Row D10. Production edit that makes this fail: drop the scheme
    /// CHECK, or decode an unknown stored kind as a known one (trimmed), so
    /// a junk row could equal the live kind.
    @Test func junkKindDecodesAsUnsupportedAndJunkSchemeIsRefused() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f, name: "P")
        let q = try Self.insertProvider(f, name: "Q")

        try Self.insertApproval(f, providerID: p.id, kind: "openAICompatible ")
        let loaded = try f.store.loadConversationApprovals()
        #expect(loaded.map(\.kind) == [.unsupported("openAICompatible ")], "junk kind decodes as unsupported")

        #expect(throws: DatabaseError.self, "a scheme with trailing junk is refused") {
            try Self.insertApproval(f, providerID: q.id, scheme: "https ")
        }
        #expect(try Self.count(f, q.id) == 0)
    }

    /// Row D31. Production edit that makes this fail: drop or widen the
    /// `effectivePort BETWEEN 1 AND 65535` or `typeof` CHECK, or have the
    /// store clamp or rewrite an out-of-range port instead of refusing it.
    @Test func portOutsideOneTo65535IsRefusedAndTheBoundsAreAccepted() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        try #require(URLComponents(string: "http://host:0/v1")?.port == 0, "premise: URLComponents yields port 0")
        let zero = try Self.insertProvider(f, name: "Zero", baseURL: "http://host:0/v1")
        let origin = try #require(AIProviderConversationBinding.make(kind: .openAICompatible, baseURL: zero.baseURL)?.origin)
        try #require(origin.effectivePort == 0, "premise: the binding carries port 0")
        let valid = try Self.insertProvider(f, name: "Valid")
        try #require(Self.trySave(f, AIProviderConversationApproval(providerId: valid.id, kind: .openAICompatible, origin: Self.customOrigin, approvedAt: Self.approvedAt)),
            "permit: the store saves an in-range approval, so the refusal below is the port CHECK")

        #expect(throws: DatabaseError.self, "the store refuses a port-0 approval") {
            try f.store.saveConversationApproval(AIProviderConversationApproval(providerId: zero.id, kind: .openAICompatible, origin: origin, approvedAt: Self.approvedAt))
        }
        #expect(try Self.count(f, zero.id) == 0)

        let high = try Self.insertProvider(f, name: "High")
        #expect(throws: DatabaseError.self, "port 65536 is refused") { try Self.insertApproval(f, providerID: high.id, port: 65_536) }
        let text = try Self.insertProvider(f, name: "Text")
        #expect(throws: DatabaseError.self, "a text port is refused") { try Self.insertApproval(f, providerID: text.id, port: "x") }
        for (name, port) in [("Low", 1), ("Top", 65_535)] {
            let p = try Self.insertProvider(f, name: name)
            try Self.insertApproval(f, providerID: p.id, port: port)
            #expect(try Self.count(f, p.id) == 1, "permit: port \(port) is accepted")
        }
    }

    /// Review finding 13 (Codex 28). A fractional port inside 1...65535
    /// passes `BETWEEN` and fails only the storage-class check, so it
    /// discriminates `typeof(effectivePort) = 'integer'`, which "x" (failing
    /// both) cannot. The premise shows the value is in range by SQLite's own
    /// comparison; port 443 through the same helper is the paired permit.
    /// Production edit that makes this fail: drop `typeof(effectivePort) =
    /// 'integer'` from the CHECK and keep the range.
    @Test func fractionalInRangePortIsRefusedByTheStorageClassCheck() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let inRange = try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT 443.5 BETWEEN 1 AND 65535") }
        try #require(inRange == 1, "premise: 443.5 is inside the range check, so only the storage-class check can refuse it")

        let fractional = try Self.insertProvider(f, name: "Fractional")
        #expect(throws: DatabaseError.self, "a fractional port is refused") { try Self.insertApproval(f, providerID: fractional.id, port: 443.5) }
        #expect(try Self.count(f, fractional.id) == 0)

        let whole = try Self.insertProvider(f, name: "Whole")
        try Self.insertApproval(f, providerID: whole.id, port: 443)
        #expect(try Self.count(f, whole.id) == 1, "permit: the integer port is accepted")
    }

    /// Review finding 11 (blind mutation 20) and Amendment 1, 3.5 ("`nil` on
    /// either side counts as changed"). Three arms, each with its own
    /// provider and a raw-SQL approval: a parseable endpoint edited to an
    /// unparseable one, an unparseable stored endpoint edited to a parseable
    /// one (the store does not validate URLs, so such a row is reachable by
    /// raw insert or an older build), and an unparseable endpoint kept
    /// unparseable through a rename. The premises prove each "unparseable"
    /// URL has no binding. Production edit that makes this fail: compare
    /// only when both bindings exist (`if let old, let new, old != new`;
    /// all three arms keep the approval), or drop the explicit nil checks
    /// (`oldBinding != newBinding` alone; the third arm keeps it). The
    /// rename of a parseable provider is the paired permit.
    @Test func editsWithAnUnparseableEndpointOnEitherSideVoidTheApproval() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let unparseable = "https://custom.example/v1#frag"
        try #require(AIProviderConversationBinding.make(kind: .openAICompatible, baseURL: unparseable) == nil, "premise: the fragment URL has no binding")
        try #require(AIProviderConversationBinding.make(kind: .openAICompatible, baseURL: Self.customURL) != nil, "premise: the custom URL has a binding")

        var toBad = try Self.insertProvider(f, name: "To bad")
        try Self.insertApproval(f, providerID: toBad.id)
        toBad.baseURL = unparseable
        try f.store.update(toBad)
        #expect(try Self.count(f, toBad.id) == 0, "parseable to unparseable voids the approval")

        var fromBad = try Self.insertProvider(f, name: "From bad", baseURL: unparseable)
        try Self.insertApproval(f, providerID: fromBad.id)
        fromBad.baseURL = Self.customURL
        try f.store.update(fromBad)
        #expect(try Self.count(f, fromBad.id) == 0, "unparseable to parseable voids the approval")

        var staysBad = try Self.insertProvider(f, name: "Stays bad", baseURL: unparseable)
        try Self.insertApproval(f, providerID: staysBad.id)
        staysBad.name = "Still bad"
        try f.store.update(staysBad)
        #expect(try Self.count(f, staysBad.id) == 0, "unparseable on both sides voids the approval")

        var good = try Self.insertProvider(f, name: "Good")
        try Self.insertApproval(f, providerID: good.id)
        good.name = "Good renamed"
        try f.store.update(good)
        #expect(try Self.count(f, good.id) == 1, "permit: a rename with a parseable, unchanged binding keeps the approval")
    }

    // MARK: - D11, D33, D34: delete, stale baselines, stale rows

    /// Row D11 (SP3). Production edit that makes this fail: remove both the
    /// explicit approval delete and `ON DELETE CASCADE`, or reuse a deleted
    /// provider's id for a new provider with the same name.
    @Test func providerDeleteRemovesItsApprovalAndANewSameNamedProviderHasNone() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f, name: "Same")
        let q = try Self.insertProvider(f, name: "Other")
        try Self.insertApproval(f, providerID: p.id)
        try Self.insertApproval(f, providerID: q.id)

        try f.store.delete(id: p.id, tombstoningAccount: AIProviderRegistry.account(for: p.id))
        #expect(try Self.count(f, p.id) == 0)
        #expect(try Self.count(f, q.id) == 1, "another provider's approval is untouched")

        let replacement = try Self.insertProvider(f, name: "Same")
        #expect(replacement.id != p.id)
        #expect(try Self.count(f, replacement.id) == 0, "a new provider with the same name has no approval")
    }

    /// Row D33. A second writer (raw SQL standing in for another editor or
    /// instance) moves the provider to B and B is approved; this store then
    /// saves a stale editor copy that points back at A. Production edit that
    /// makes this fail: compare the new record against a cached or
    /// caller-supplied old copy instead of the row read inside the write.
    /// The rename arm is the permit at B.
    @Test func staleEditorSaveIsComparedWithTheStoredRow() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let editorCopy = try Self.insertProvider(f)
        try f.database.queue.write {
            try $0.execute(sql: "UPDATE aiProvider SET baseURL = 'https://other.example/v1' WHERE id = ?", arguments: [editorCopy.id.uuidString.lowercased()])
        }
        try Self.insertApproval(f, providerID: editorCopy.id, host: "other.example")

        var renamedAtB = editorCopy
        renamedAtB.baseURL = "https://other.example/v1"
        renamedAtB.name = "Renamed at B"
        try f.store.update(renamedAtB)
        #expect(try Self.count(f, editorCopy.id) == 1, "permit: a rename at the stored origin keeps the approval")

        try f.store.update(editorCopy)
        #expect(try Self.count(f, editorCopy.id) == 0, "the stale copy moved the stored origin from B to A")
    }

    /// Row D34 (store half; the session half is B5). Production edit that
    /// makes this fail: have `loadConversationApprovals` rewrite, repair,
    /// or drop a stored row whose origin no longer matches the provider
    /// (the registry must see the stored origin and refuse it), or map
    /// `host` from the wrong column.
    @Test func aStaleApprovalRowLoadsExactlyAsStored() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f)
        try Self.insertApproval(f, providerID: p.id, host: "stale.example")

        let loaded = try f.store.loadConversationApprovals()

        #expect(loaded.map(\.providerId) == [p.id])
        #expect(loaded.first?.origin == APIChatOrigin(scheme: "https", host: "stale.example", effectivePort: 443))
        #expect(loaded.first?.origin != Self.customOrigin, "the stored origin differs from the live one")
        #expect(try Self.count(f, p.id) == 1, "loading does not delete the stale row")
    }

    // MARK: - D38, D39: atomicity

    /// Row D38 (SP2 atomicity, Amendment 1 item 22). A `BEFORE UPDATE`
    /// trigger aborts the provider update after the approval delete has run
    /// in the same write. Production edit that makes this fail: run the
    /// approval delete in its own write before the provider update. The
    /// final arm, without the trigger, proves the update does void.
    @Test func providerUpdateAbortedByATriggerKeepsTheApprovalAndTheProvider() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f)
        try Self.insertApproval(f, providerID: p.id)
        try f.database.queue.write {
            try $0.execute(sql: "CREATE TRIGGER abortProviderUpdate BEFORE UPDATE ON aiProvider BEGIN SELECT RAISE(ABORT, 'test abort'); END")
        }
        var moved = p
        moved.baseURL = "https://other.example/v1"

        #expect(throws: (any Error).self, "the trigger aborts the update") { try f.store.update(moved) }
        #expect(try Self.count(f, p.id) == 1, "the aborted write kept the approval")
        #expect(try f.store.loadAll().first { $0.id == p.id }?.baseURL == Self.customURL, "the provider is unchanged")

        try f.database.queue.write { try $0.execute(sql: "DROP TRIGGER abortProviderUpdate") }
        try f.store.update(moved)
        #expect(try Self.count(f, p.id) == 0, "permit check: the same update without the trigger voids")
    }

    /// Row D39 (SP3 atomicity). A `BEFORE INSERT` trigger on the tombstone
    /// table aborts the provider delete at its last statement. Production
    /// edit that makes this fail: delete the approval in its own write
    /// before the provider delete and tombstone write. The final arm,
    /// without the trigger, proves the delete removes all of it.
    @Test func providerDeleteAbortedAtTheTombstoneKeepsTheApprovalAndTheProvider() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f)
        try Self.insertApproval(f, providerID: p.id)
        let account = AIProviderRegistry.account(for: p.id)
        try f.database.queue.write {
            try $0.execute(sql: "CREATE TRIGGER abortTombstone BEFORE INSERT ON ai_provider_secret_tombstone BEGIN SELECT RAISE(ABORT, 'test abort'); END")
        }
        try #require(throws: DatabaseError.self, "premise: the trigger fires under INSERT OR IGNORE") {
            try f.store.insertTombstone(account: "premise-account")
        }

        #expect(throws: (any Error).self, "the trigger aborts the delete") {
            try f.store.delete(id: p.id, tombstoningAccount: account)
        }
        #expect(try Self.count(f, p.id) == 1, "the aborted write kept the approval")
        #expect(try f.store.loadAll().map(\.id) == [p.id], "the provider is still present")

        try f.database.queue.write { try $0.execute(sql: "DROP TRIGGER abortTombstone") }
        try f.store.delete(id: p.id, tombstoningAccount: account)
        #expect(try Self.count(f, p.id) == 0)
        #expect(try f.store.loadAll().isEmpty)
        #expect(try f.store.loadTombstones() == [account])
    }

    // MARK: - D51: undecodable rows

    /// Row D51 (store half; the session half is B5). Production edit that
    /// makes this fail: skip undecodable rows (`try?` per row, or a
    /// `compactMap`), or swallow the error and return the decodable rows, so
    /// a corrupt table reads as a partial approval list. The first arm is
    /// the paired positive.
    @Test func undecodableApprovalRowsFailTheWholeLoad() throws {
        let f = try Self.fixture()
        try Self.requireTable(f)
        let p = try Self.insertProvider(f, name: "P")
        let q = try Self.insertProvider(f, name: "Q")
        try Self.insertApproval(f, providerID: p.id)
        #expect(try f.store.loadConversationApprovals().map(\.providerId) == [p.id], "permit: a valid row loads")

        try Self.insertApproval(f, providerID: q.id, approvedAt: "junk")
        #expect(throws: (any Error).self, "an undecodable approvedAt fails the whole load") {
            _ = try f.store.loadConversationApprovals()
        }
        try f.database.queue.write {
            try $0.execute(sql: "DELETE FROM aiProviderConversationApproval WHERE providerId = ?", arguments: [q.id.uuidString.lowercased()])
        }

        try f.database.queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            defer { try? db.execute(sql: "PRAGMA foreign_keys = ON") }
            try db.execute(sql: """
                INSERT INTO aiProviderConversationApproval (providerId, kind, scheme, host, effectivePort, approvedAt)
                VALUES ('not-a-uuid', 'openAICompatible', 'https', 'custom.example', 443, ?)
                """, arguments: [Self.approvedAtText])
        }
        let junkRows = try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM aiProviderConversationApproval WHERE providerId = 'not-a-uuid'") }
        try #require(junkRows == 1, "premise: the undecodable id row was inserted")
        #expect(throws: (any Error).self, "an undecodable provider id fails the whole load") {
            _ = try f.store.loadConversationApprovals()
        }
    }

    // MARK: - Fixtures

    private struct Fixture {
        let url: URL
        let database: KlassTermDatabase
        let store: GRDBAIProviderStore
    }

    private static func scratchFile() throws -> URL {
        let dir = TestScratch.root.appendingPathComponent("ai-provider-approval-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("klassterm.sqlite")
    }

    private static func fixture() throws -> Fixture {
        let url = try scratchFile()
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        return Fixture(url: url, database: database, store: GRDBAIProviderStore(queue: database.queue))
    }

    private static func requireTable(_ f: Fixture) throws {
        let exists = try f.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'aiProviderConversationApproval'")
        }
        try #require(exists == 1, "v22 creates aiProviderConversationApproval (row D25)")
    }

    private static func migrationCount(_ f: Fixture) throws -> Int? {
        try f.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v22_ai_provider_conversation_approval'")
        }
    }

    @discardableResult
    private static func insertProvider(
        _ f: Fixture,
        name: String = "Custom",
        baseURL: String = customURL
    ) throws -> AIProviderRecord {
        let provider = AIProviderRecord(name: name, kind: .openAICompatible, baseURL: baseURL, defaultModel: "model")
        try f.store.insert(provider)
        return provider
    }

    private static func insertApproval(
        _ f: Fixture,
        providerID: UUID,
        kind: String = "openAICompatible",
        scheme: String = "https",
        host: String = "custom.example",
        port: any DatabaseValueConvertible = 443,
        approvedAt: String = approvedAtText
    ) throws {
        try f.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO aiProviderConversationApproval (providerId, kind, scheme, host, effectivePort, approvedAt)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [providerID.uuidString.lowercased(), kind, scheme, host, port, approvedAt])
        }
    }

    private static func count(_ f: Fixture, _ providerID: UUID) throws -> Int? {
        try f.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM aiProviderConversationApproval WHERE providerId = ?",
                arguments: [providerID.uuidString.lowercased()])
        }
    }

    /// `false` (with the error recorded) when the save throws, so a stub
    /// throw or a database refusal (for example a foreign-key failure from
    /// an id written in the wrong encoding) fails on an assertion.
    private static func trySave(_ f: Fixture, _ approval: AIProviderConversationApproval) -> Bool {
        do {
            try f.store.saveConversationApproval(approval)
            return true
        } catch {
            Issue.record("saveConversationApproval threw: \(error)")
            return false
        }
    }

    private static func tryDelete(_ f: Fixture, _ providerID: UUID) -> Bool {
        do {
            try f.store.deleteConversationApproval(providerID: providerID)
            return true
        } catch {
            Issue.record("deleteConversationApproval threw: \(error)")
            return false
        }
    }
}
