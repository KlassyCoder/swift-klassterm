import Foundation
import GRDB
import Testing
@testable import KlassTerm

@MainActor
@Suite("API chat persistence")
struct APIChatStoreTests {
    /// U3 / R22. Production edit that makes this fail: omit the v11
    /// registration, fail to default old panes to terminal, or leave a
    /// foreign-key violation after migrating a genuine v10 database.
    @Test func aV10DatabaseMigratesTerminalPanesToV11WithoutChangingTheirFields() async throws {
        let directory = TestScratch.root.appendingPathComponent("api-chat-v10-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dbURL = directory.appendingPathComponent("klassterm.sqlite")
        try KlassTermSchema.migrateForTesting(fileURL: dbURL, upTo: "v10_workstream_default_project")

        let workstreamID = UUID().uuidString.lowercased()
        let projectID = UUID().uuidString.lowercased()
        let paneID = UUID().uuidString.lowercased()
        let sessionID = "12345678-1234-1234-1234-123456789abc"
        let seed = try await SQLite3CLI.run(dbURL.path, """
            INSERT INTO project (id, folderPath, displayName, addedAt) VALUES ('\(projectID)', '/tmp/api-chat-migration-project', 'Project', '2026-01-01 00:00:00.000');
            INSERT INTO workstream (id, name, ordinal, isCollapsed, createdAt, defaultProjectId) VALUES ('\(workstreamID)', 'V10 Chat Migration', 0, 0, '2026-01-01 00:00:00.000', '\(projectID)');
            INSERT INTO pane (id, workstreamId, projectId, folderPath, displayName, claudeSessionId, ordinal, createdAt, cli, sessionTitle) VALUES ('\(paneID)', '\(workstreamID)', NULL, '/tmp/existing terminal', 'Existing Terminal', '\(sessionID)', 0, '2026-01-01 00:00:00.000', 'codex', 'Existing title');
            """)
        try #require(seed.status == 0, "setup: the v10-era pane was rejected: \(seed.stderr)")
        let kindBefore = try await SQLite3CLI.run(dbURL.path, "SELECT count(*) FROM pragma_table_info('pane') WHERE name = 'kind';")
        try #require(kindBefore.status == 0 && kindBefore.stdout == "0", "premise: the fixture already has a pane kind column")
        let v10Before = try await SQLite3CLI.run(dbURL.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v10_workstream_default_project';")
        try #require(v10Before.status == 0 && v10Before.stdout == "1", "premise: workstream defaults v10 is missing")
        let v11Before = try await SQLite3CLI.run(dbURL.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v11_api_chat';")
        try #require(v11Before.status == 0 && v11Before.stdout == "0", "premise: API chat v11 was already applied")

        let database = try KlassTermDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        #expect(database.openWarning == nil)
        #expect(!database.isReadOnly)
        let row = try await SQLite3CLI.run(dbURL.path, "SELECT kind || '|' || folderPath || '|' || displayName || '|' || cli || '|' || ordinal || '|' || sessionTitle FROM pane WHERE id = '\(paneID)';")
        #expect(row.status == 0)
        #expect(row.stdout == "terminal|/tmp/existing terminal|Existing Terminal|codex|0|Existing title")
        let defaultColumn = try await SQLite3CLI.run(dbURL.path, "SELECT count(*) FROM pragma_table_info('workstream') WHERE name = 'defaultProjectId';")
        #expect(defaultColumn.status == 0)
        #expect(defaultColumn.stdout == "1")
        let defaultID = try await SQLite3CLI.run(dbURL.path, "SELECT defaultProjectId FROM workstream WHERE id = '\(workstreamID)';")
        #expect(defaultID.status == 0)
        #expect(defaultID.stdout == projectID)
        let v11After = try await SQLite3CLI.run(dbURL.path, "SELECT count(*) FROM grdb_migrations WHERE identifier = 'v11_api_chat';")
        #expect(v11After.status == 0)
        #expect(v11After.stdout == "1")
        let foreignKeys = try await SQLite3CLI.run(dbURL.path, "PRAGMA foreign_key_check;")
        #expect(foreignKeys.status == 0)
        #expect(foreignKeys.stdout.isEmpty)
    }

    /// SP3. Production edit that makes this fail: insert the base pane and
    /// child row in separate transactions.
    @Test func childInsertFailureRollsBackTheBasePaneAndOrdinal() throws {
        let fixture = try Self.databaseFixture()
        let before = try fixture.workstreamStore.loadAll()
        let pane = Self.pane(workstreamID: fixture.workstream.id)
        let chat = APIChatPaneRecord(paneId: pane.id, providerId: UUID(), model: "model")

        do {
            try fixture.workstreamStore.insertAPIChatPane(pane: pane, chat: chat)
            Issue.record("expected the missing provider foreign key to refuse the child insert")
        } catch APIChatStoreError.stubNotImplemented {
            Issue.record("insertAPIChatPane reached the test-first stub")
        } catch {
            // Expected production refusal from the child-row foreign key.
        }

        let after = try fixture.workstreamStore.loadAll()
        #expect(after.panes == before.panes)
    }

    /// Merge integration: a v10 default-project snapshot error must roll back
    /// both new v11 chat rows in the same transaction. Production edit that
    /// makes this fail: construct the snapshot only after committing the
    /// base pane and chat child insert.
    @Test func chatInsertSnapshotFailureRollsBackBaseAndChild() async throws {
        let fixture = try Self.databaseFixture()
        let baseline = try Self.insertChatPane(fixture)
        let baselineID = baseline.pane.id.rawValue.uuidString.lowercased()
        let baselineRows = try await SQLite3CLI.run(fixture.dbURL.path, "SELECT count(*) FROM apiChatPane WHERE paneId = '\(baselineID)';")
        try #require(baselineRows.status == 0 && baselineRows.stdout == "1", "premise: baseline chat child did not commit")

        let workstreamID = fixture.workstream.id.rawValue.uuidString.lowercased()
        let corrupt = try await SQLite3CLI.run(
            fixture.dbURL.path,
            "PRAGMA foreign_keys = OFF; UPDATE workstream SET defaultProjectId = 'not-a-uuid' WHERE id = '\(workstreamID)';"
        )
        try #require(corrupt.status == 0, "premise: could not write malformed v10 default: \(corrupt.stderr)")
        let rawDefault = try await SQLite3CLI.run(fixture.dbURL.path, "SELECT defaultProjectId FROM workstream WHERE id = '\(workstreamID)';")
        try #require(rawDefault.status == 0 && rawDefault.stdout == "not-a-uuid", "premise: snapshot would not encounter malformed default")

        let candidate = Self.pane(workstreamID: fixture.workstream.id)
        let candidateID = candidate.id.rawValue.uuidString.lowercased()
        let chat = APIChatPaneRecord(paneId: candidate.id, providerId: nil, model: "model")
        var insertionThrew = false
        do {
            _ = try fixture.workstreamStore.insertAPIChatPane(pane: candidate, chat: chat)
        } catch {
            insertionThrew = true
        }

        #expect(insertionThrew, "chat insert returned before the malformed post-insert snapshot was constructed")
        let rows = try await SQLite3CLI.run(fixture.dbURL.path, "SELECT count(*) FROM pane WHERE id = '\(candidateID)';")
        let childRows = try await SQLite3CLI.run(fixture.dbURL.path, "SELECT count(*) FROM apiChatPane WHERE paneId = '\(candidateID)';")
        #expect(rows.status == 0 && rows.stdout == "0")
        #expect(childRows.status == 0 && childRows.stdout == "0")
        let baselineAfter = try await SQLite3CLI.run(fixture.dbURL.path, "SELECT count(*) FROM apiChatPane WHERE paneId = '\(baselineID)';")
        #expect(baselineAfter.status == 0 && baselineAfter.stdout == "1")
    }

    /// R16. Production edit that makes this fail: leave pending turns as
    /// pending on launch, or make recovery non-idempotent.
    @Test func pendingTurnsRecoverToInterruptedExactlyOnce() throws {
        let fixture = try Self.databaseFixture()
        let pair = try Self.insertChatPane(fixture)
        let store = GRDBAPIChatStore(queue: fixture.database.queue)
        let pending = APIChatTurnRecord(paneId: pair.pane.id, ordinal: 0, userText: "may have been sent", providerNameAtSend: "Provider", modelAtSend: "model")

        do {
            try store.createPendingTurn(pending)
            try store.recoverInterruptedTurns()
            try store.recoverInterruptedTurns()
            let turns = try store.loadTurns(paneID: pair.pane.id)
            let turn = try #require(turns.first)
            #expect(turn.state == .interrupted)
            #expect(turn.userText == "may have been sent")
            #expect(turns.count == 1)
        } catch APIChatStoreError.stubNotImplemented {
            Issue.record("APIChatStore recovery reached the test-first stub")
        }
    }

    /// R22 unknown-turn branch. Production edit that makes this fail: decode
    /// or recover only the known pending literal and leave a newer
    /// pending-like raw state exposed forever.
    @Test func unknownTurnStateRecoversToInterruptedThroughTheStore() async throws {
        let fixture = try Self.databaseFixture()
        let pair = try Self.insertChatPane(fixture)
        let store = GRDBAPIChatStore(queue: fixture.database.queue)
        let turn = APIChatTurnRecord(
            paneId: pair.pane.id,
            ordinal: 0,
            userText: "future state",
            providerNameAtSend: "Provider",
            modelAtSend: "model"
        )

        do {
            try store.createPendingTurn(turn)
            let update = try await SQLite3CLI.run(
                fixture.dbURL.path,
                "UPDATE apiChatTurn SET state = 'future-pending' WHERE id = '\(turn.id.uuidString.lowercased())';"
            )
            try #require(update.status == 0, "premise: the raw future state was rejected: \(update.stderr)")
            try store.recoverInterruptedTurns()
            let loaded = try #require(try store.loadTurns(paneID: pair.pane.id).first)
            #expect(loaded.state == .interrupted)
            #expect(loaded.userText == "future state")
        } catch APIChatStoreError.stubNotImplemented {
            Issue.record("APIChatStore unknown-state recovery reached the test-first stub")
        }
    }

    /// R28 / SP18. Production edit that makes this fail: implement Retry by
    /// inserting a second user turn or incrementing history bytes again.
    @Test func retryReusesTheLatestFailedTurnWithoutChangingCountOrBytes() throws {
        let fixture = try Self.databaseFixture()
        let pair = try Self.insertChatPane(fixture)
        let store = GRDBAPIChatStore(queue: fixture.database.queue)
        let turn = APIChatTurnRecord(paneId: pair.pane.id, ordinal: 0, userText: "retry me", providerNameAtSend: "Old", modelAtSend: "old")
        let snapshot = try Self.snapshot(paneID: pair.pane.id, providerName: "Current", model: "current")

        do {
            try store.createPendingTurn(turn)
            try store.failTurn(id: turn.id, code: .timeout)
            let beforePane = try #require(try store.loadPane(id: pair.pane.id))
            try store.retryTurn(id: turn.id, snapshot: snapshot)
            let after = try store.loadTurns(paneID: pair.pane.id)
            let afterPane = try #require(try store.loadPane(id: pair.pane.id))
            let retried = try #require(after.first)
            #expect(after.count == 1)
            #expect(afterPane.historyBytes == beforePane.historyBytes)
            #expect(retried.state == .pending)
            #expect(retried.providerNameAtSend == "Current")
            #expect(retried.modelAtSend == "current")
        } catch APIChatStoreError.stubNotImplemented {
            Issue.record("APIChatStore retry reached the test-first stub")
        }
    }

    /// SP22. Production edit that makes this fail: render old turns
    /// through the live provider name/model instead of their send snapshot.
    @Test func completedTurnKeepsProviderAndModelSnapshotsAfterSelectionChanges() throws {
        let fixture = try Self.databaseFixture()
        let pair = try Self.insertChatPane(fixture)
        let store = GRDBAPIChatStore(queue: fixture.database.queue)
        let turn = APIChatTurnRecord(
            paneId: pair.pane.id,
            ordinal: 0,
            userText: "hello",
            providerIdAtSend: UUID().uuidString.lowercased(),
            providerNameAtSend: "Provider Before Rename",
            modelAtSend: "model-before"
        )
        do {
            try store.createPendingTurn(turn)
            try store.completeTurn(id: turn.id, assistantText: "answer", completedAt: Date(timeIntervalSince1970: 10))
            try store.updateSelection(paneID: pair.pane.id, providerID: nil, model: "model-after", systemPrompt: nil)
            let loaded = try #require(try store.loadTurns(paneID: pair.pane.id).first)
            #expect(loaded.providerNameAtSend == "Provider Before Rename")
            #expect(loaded.modelAtSend == "model-before")
            #expect(loaded.assistantText == "answer")
        } catch APIChatStoreError.stubNotImplemented {
            Issue.record("APIChatStore snapshot persistence reached the test-first stub")
        }
    }

    /// Amendment 9 A9-R5 / A9-SP2. Production edit that makes this fail:
    /// cascade or refuse provider deletion, explicitly delete chat rows, omit
    /// the tombstone, or rewrite durable turn snapshots during deletion.
    @Test func deletingProviderNullsChatSelectionAndPreservesPaneAndTurns() async throws {
        let fixture = try Self.databaseFixture()
        let providerStore = GRDBAIProviderStore(queue: fixture.database.queue)
        let chatStore = GRDBAPIChatStore(queue: fixture.database.queue)
        let provider = AIProviderRecord(
            name: "Provider to delete",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.openAIBaseURL,
            defaultModel: "provider-model"
        )
        try providerStore.insert(provider)
        let pane = Self.pane(workstreamID: fixture.workstream.id)
        let chat = APIChatPaneRecord(
            paneId: pane.id,
            providerId: provider.id,
            model: "selected-model",
            systemPrompt: "keep this prompt"
        )
        try fixture.workstreamStore.insertAPIChatPane(pane: pane, chat: chat)
        let complete = APIChatTurnRecord(
            paneId: pane.id,
            ordinal: 0,
            userText: "first question",
            providerIdAtSend: provider.id.uuidString.lowercased(),
            providerNameAtSend: "Provider snapshot one",
            modelAtSend: "snapshot-model-one"
        )
        try chatStore.createPendingTurn(complete)
        try chatStore.completeTurn(id: complete.id, assistantText: "first answer", completedAt: Date(timeIntervalSince1970: 10))
        let failed = APIChatTurnRecord(
            paneId: pane.id,
            ordinal: 1,
            userText: "second question",
            providerIdAtSend: provider.id.uuidString.lowercased(),
            providerNameAtSend: "Provider snapshot two",
            modelAtSend: "snapshot-model-two"
        )
        try chatStore.createPendingTurn(failed)
        try chatStore.failTurn(id: failed.id, code: .timeout)

        let beforeSnapshot = try fixture.workstreamStore.loadAll()
        let baseBefore = try #require(beforeSnapshot.panes.first { $0.id == pane.id }, "premise: base pane was not inserted")
        let childBefore = try #require(try chatStore.loadPane(id: pane.id), "premise: chat child was not inserted")
        let turnsBefore = try chatStore.loadTurns(paneID: pane.id)
        try #require(try providerStore.loadAll().contains(where: { $0.id == provider.id }), "premise: provider was not inserted")
        try #require(childBefore.providerId == provider.id, "premise: chat did not reference the provider")
        try #require(turnsBefore.count == 2, "premise: both durable turns were not inserted")

        let account = AIProviderRegistry.account(for: provider.id)
        try providerStore.delete(id: provider.id, tombstoningAccount: account)

        #expect(try providerStore.loadAll().contains(where: { $0.id == provider.id }) == false)
        let afterSnapshot = try fixture.workstreamStore.loadAll()
        let baseAfter = try #require(afterSnapshot.panes.first { $0.id == pane.id })
        #expect(baseAfter == baseBefore)
        let childAfter = try #require(try chatStore.loadPane(id: pane.id))
        #expect(childAfter.paneId == childBefore.paneId)
        #expect(childAfter.providerId == nil)
        #expect(childAfter.model == childBefore.model)
        #expect(childAfter.systemPrompt == childBefore.systemPrompt)
        #expect(childAfter.historyBytes == childBefore.historyBytes)
        let turnsAfter = try chatStore.loadTurns(paneID: pane.id)
        #expect(turnsAfter == turnsBefore)
        #expect(try providerStore.loadTombstones() == [account])
        let foreignKeys = try await SQLite3CLI.run(fixture.dbURL.path, "PRAGMA foreign_key_check;")
        #expect(foreignKeys.status == 0)
        #expect(foreignKeys.stdout.isEmpty)
    }

    /// Review finding 8 (Codex 5; pre-existing). `apiChatPane.providerId` is
    /// a TEXT foreign key to `aiProvider.id`, which provider records write
    /// as a lowercase UUID string. `updateSelection` must store a non-nil
    /// provider id in that same representation, so changing a chat's
    /// provider in Conversation Settings satisfies the foreign key and reads
    /// back. Provenance: the expected stored value is
    /// `provider.id.uuidString.lowercased()` read with raw SQL (`typeof` and
    /// value), independent of the record decoder; the provider row is
    /// inserted through `GRDBAIProviderStore` and the raw read of its id is a
    /// premise. Production edit that makes this fail: bind the bare `UUID`
    /// (GRDB stores a 16-byte blob, which fails the foreign key) (current
    /// code), bind `uuidString` without lowercasing, or drop the `WHERE`
    /// clause of the update (the second chat pane's row would change; the
    /// raw reads are scoped by paneId). Selecting no provider afterwards is
    /// the paired positive.
    @Test func selectionUpdateWithAProviderStoresItsLowercaseIDAndRoundTrips() async throws {
        let fixture = try Self.databaseFixture()
        let providerStore = GRDBAIProviderStore(queue: fixture.database.queue)
        let chatStore = GRDBAPIChatStore(queue: fixture.database.queue)
        let provider = AIProviderRecord(name: "Selected", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "m")
        try providerStore.insert(provider)
        let storedProviderID = try await fixture.database.queue.read {
            try String.fetchOne($0, sql: "SELECT typeof(id) || '|' || id FROM aiProvider")
        }
        try #require(storedProviderID == "text|\(provider.id.uuidString.lowercased())", "premise: provider ids are stored as lowercase text")
        let pair = try Self.insertChatPane(fixture)
        let other = try Self.insertChatPane(fixture, ordinal: 1, model: "other-model")
        try #require(try chatStore.loadPane(id: pair.pane.id)?.providerId == nil, "premise: the chat starts with no provider")
        try #require(try chatStore.loadPane(id: other.pane.id)?.model == "other-model", "premise: a second chat pane exists with its own model")
        let selectedID = pair.pane.id.rawValue.uuidString.lowercased()
        let otherID = other.pane.id.rawValue.uuidString.lowercased()
        try #require(selectedID != otherID, "premise: the two panes have distinct ids")

        var thrown: (any Error)?
        do {
            try chatStore.updateSelection(paneID: pair.pane.id, providerID: provider.id, model: "model-after", systemPrompt: "prompt after")
        } catch {
            thrown = error
        }
        #expect(thrown == nil, "updateSelection with an existing provider threw: \(String(describing: thrown))")

        let stored = try await fixture.database.queue.read {
            try String.fetchOne($0, sql: "SELECT typeof(providerId) || '|' || ifnull(providerId, 'NULL') || '|' || model FROM apiChatPane WHERE paneId = ?", arguments: [selectedID])
        }
        let otherStored = try await fixture.database.queue.read {
            try String.fetchOne($0, sql: "SELECT typeof(providerId) || '|' || ifnull(providerId, 'NULL') || '|' || model FROM apiChatPane WHERE paneId = ?", arguments: [otherID])
        }
        #expect(otherStored == "null|NULL|other-model", "the other chat pane's selection is unchanged")
        #expect(stored == "text|\(provider.id.uuidString.lowercased())|model-after", "the provider id is stored in the foreign key's representation")
        let loaded = try #require(try chatStore.loadPane(id: pair.pane.id), "the chat pane still loads")
        #expect(loaded.providerId == provider.id)
        #expect(loaded.model == "model-after")
        #expect(loaded.systemPrompt == "prompt after")
        let otherLoaded = try #require(try chatStore.loadPane(id: other.pane.id), "the other chat pane still loads")
        #expect(otherLoaded.providerId == nil && otherLoaded.model == "other-model" && otherLoaded.systemPrompt == nil)
        let foreignKeys = try await SQLite3CLI.run(fixture.dbURL.path, "PRAGMA foreign_key_check;")
        #expect(foreignKeys.status == 0)
        #expect(foreignKeys.stdout.isEmpty, "no foreign-key violations")

        try chatStore.updateSelection(paneID: pair.pane.id, providerID: nil, model: "model-none", systemPrompt: nil)
        #expect(try chatStore.loadPane(id: pair.pane.id)?.providerId == nil, "permit: clearing the provider still works")
        #expect(try chatStore.loadPane(id: other.pane.id)?.model == "other-model", "clearing one pane's provider leaves the other alone")
    }

    private struct DatabaseFixture {
        let dbURL: URL
        let database: KlassTermDatabase
        let workstreamStore: GRDBWorkstreamStore
        let workstream: WorkstreamRecord
    }

    private static func databaseFixture() throws -> DatabaseFixture {
        let dir = TestScratch.root.appendingPathComponent("api-chat-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("klassterm.sqlite")
        let database = try KlassTermDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "Chat")
        return DatabaseFixture(dbURL: dbURL, database: database, workstreamStore: workstreamStore, workstream: workstream)
    }

    private static func pane(workstreamID: WorkstreamID, ordinal: Int = 0) -> PaneRecord {
        PaneRecord(workstreamId: workstreamID, projectId: nil, folderPath: "/private/project-folder", displayName: "Chat", cli: .claude, ordinal: ordinal)
    }

    private static func insertChatPane(
        _ fixture: DatabaseFixture,
        ordinal: Int = 0,
        model: String = "model"
    ) throws -> (pane: PaneRecord, chat: APIChatPaneRecord) {
        let pane = pane(workstreamID: fixture.workstream.id, ordinal: ordinal)
        let chat = APIChatPaneRecord(paneId: pane.id, providerId: nil, model: model)
        do {
            try fixture.workstreamStore.insertAPIChatPane(pane: pane, chat: chat)
        } catch APIChatStoreError.stubNotImplemented {
            Issue.record("insertAPIChatPane reached the test-first stub")
        }
        return (pane, chat)
    }

    private static func snapshot(paneID: PaneID, providerName: String, model: String) throws -> APIChatSendSnapshot {
        let url = try #require(URL(string: "https://example.com/v1"))
        return APIChatSendSnapshot(
            paneID: paneID,
            providerID: UUID(),
            providerName: providerName,
            kind: .openAICompatible,
            endpoint: AIProviderEndpoint(baseURL: url),
            credential: nil,
            model: model
        )
    }
}
