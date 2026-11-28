import Foundation
import Testing
@testable import Flightdeck

/// Real database coverage for R1/R2/R4-R7/R14-R17/R21/R22.
/// Test-first: v14 is intentionally unregistered. Every new-schema fixture
/// asserts registration before executing any new-column or relation SQL.
@MainActor
@Suite("MCP project memberships: migration and transactions")
struct MCPServerProjectMigrationTests {
    private typealias X = MCPFixture
    private struct Fixture {
        let database: FlightdeckDatabase
        let url: URL
        let a: UUID, b: UUID, c: UUID
        let store: GRDBMCPServerStore
        let registry: MCPServerRegistry
        let secure: FakeSecureValueStore
        let projects: ProjectRegistry
    }

    private func databaseURL() throws -> URL {
        let directory = TestScratch.root.appendingPathComponent("mcp-projects-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }
    private func run(_ url: URL, _ sql: String) async throws -> SQLite3CLI.Run { try await SQLite3CLI.run(url.path, sql) }
    private func query(_ url: URL, _ sql: String) async throws -> String {
        let result = try await run(url, sql)
        try #require(result.status == 0, "SQL query failed: \(result.stderr)")
        return result.stdout
    }
    private func execute(_ url: URL, _ sql: String) async throws {
        let result = try await run(url, "PRAGMA foreign_keys=ON; " + sql)
        try #require(result.status == 0, "SQL fixture write failed: \(result.stderr)")
    }
    private func lower(_ id: UUID) -> String { id.uuidString.lowercased() }
    private func requireV14(_ url: URL) async throws {
        let migration = try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier='v14_mcp_server_projects';")
        try #require(migration == "1", "v14_mcp_server_projects must be registered before new-schema fixture SQL")
    }
    private func insertProject(_ url: URL, _ id: UUID, _ name: String) async throws {
        try await execute(url, "INSERT INTO project(id,folderPath,displayName,addedAt) VALUES('\(lower(id))','/fixture/\(lower(id))','\(name)','2026-01-01 00:00:00.000');")
    }
    private func fixture(readOnly: Bool = false) async throws -> Fixture {
        let url = try databaseURL()
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(database.openWarning == nil && !database.isReadOnly)
        try await requireV14(url)
        let a = try #require(UUID(uuidString: "10000000-0000-0000-0000-000000000001"))
        let b = try #require(UUID(uuidString: "10000000-0000-0000-0000-000000000002"))
        let c = try #require(UUID(uuidString: "10000000-0000-0000-0000-000000000003"))
        for (id, name) in [(a, "Alpha"), (b, "Beta"), (c, "Gamma")] { try await insertProject(url, id, name) }
        try #require(try await query(url, "SELECT count(*) FROM project;") == "3")
        let store = GRDBMCPServerStore(queue: database.queue)
        let secure = FakeSecureValueStore()
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: readOnly)
        registry.load()
        let projects = ProjectRegistry(store: GRDBProjectRegistryStore(queue: database.queue))
        projects.load()
        projects.onWillRemoveProject = { registry.prepareForProjectRemoval(projectID: $0) }
        // Deliberately no post-hook: inspect the committed tombstones before sweep.
        return Fixture(database: database, url: url, a: a, b: b, c: c, store: store, registry: registry, secure: secure, projects: projects)
    }
    private func saved(_ outcome: MCPServerMutationOutcome) throws -> MCPServerRecord {
        let row: MCPServerRecord?
        if case .saved(let value) = outcome { row = value } else { row = nil }
        return try #require(row, "Production mutation must save the multi-project definition")
    }
    private func shared(_ f: Fixture, name: String = "shared") throws -> MCPServerRecord {
        try saved(f.registry.add(X.stdioDraft(name, scope: .projects([f.a, f.b]), environment: [X.entryDraft("TOKEN", "fixture", isSecure: true)])))
    }
    private func account(_ row: MCPServerRecord) throws -> String {
        lower(try #require(row.environment.first(where: { $0.isSecure })?.id))
    }
    /// Capture committed timestamps at GRDB's declared millisecond precision.
    /// Check every non-date field against the saved outcome first; rollback and
    /// relaunch then compare the entire durable value, including both dates.
    private func durableBaseline(_ original: MCPServerRecord, store: GRDBMCPServerStore) throws -> MCPServerRecord {
        let stored = try #require(try store.loadAll().first(where: { $0.id == original.id }))
        try #require(stored.id == original.id && stored.scope == original.scope && stored.name == original.name)
        try #require(stored.transport == original.transport && stored.isEnabled == original.isEnabled && stored.command == original.command)
        try #require(stored.arguments == original.arguments && stored.url == original.url && stored.environment == original.environment && stored.headers == original.headers)
        return stored
    }
    private func resolvedIDs(_ rows: [MCPServerRecord], _ project: UUID?) -> [UUID] {
        MCPServerResolution.effective(rows, projectID: project, workstreamID: nil).map(\.id)
    }

    nonisolated enum CorruptShape: String, CaseIterable, Sendable {
        case globalLegacyProject, globalWorkstream, globalMembership
        case projectsLegacyProject, projectsWorkstream
        case workstreamLegacyProject, workstreamMembership, workstreamMissingID
    }

    /// A3-R8, eight independent rows. Mutations A3-M6a-h: omit only the
    /// corresponding decoder shape predicate. Healthy differently named
    /// neighbors prove the batch and every resolution context still work.
    @Test(arguments: CorruptShape.allCases)
    func eachRecognizedCorruptShapeFailsClosedWithoutLosingHealthyNeighbors(shape: CorruptShape) async throws {
        let f = try await fixture()
        let w = WorkstreamID(try #require(UUID(uuidString: "30000000-0000-0000-0000-000000000001")))
        let ws = lower(w.rawValue)
        try await execute(f.url, "INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt) VALUES('\(ws)','W',0,0,'2026-01-01 00:00:00.000');")
        let scope: MCPServerScope
        let kind: String, projectColumn: String, workstreamColumn: String, membership: String
        let mutation: String, trigger: String
        switch shape {
        case .globalLegacyProject:
            scope = .global; kind = "global"; projectColumn = lower(f.a); workstreamColumn = "NULL"; membership = ""
            mutation = "UPDATE mcpServer SET projectId='\(lower(f.a))'"; trigger = "mcp_scope_shape_update"
        case .globalWorkstream:
            scope = .global; kind = "global"; projectColumn = "NULL"; workstreamColumn = ws; membership = ""
            mutation = "UPDATE mcpServer SET workstreamId='\(ws)'"; trigger = "mcp_scope_shape_update"
        case .globalMembership:
            scope = .global; kind = "global"; projectColumn = "NULL"; workstreamColumn = "NULL"; membership = lower(f.a)
            mutation = "INSERT INTO mcpServerProject(serverId,projectId)"; trigger = "mcp_assignment_insert"
        case .projectsLegacyProject:
            scope = .project(f.b); kind = "projects"; projectColumn = lower(f.a); workstreamColumn = "NULL"; membership = lower(f.b)
            mutation = "UPDATE mcpServer SET projectId='\(lower(f.a))'"; trigger = "mcp_scope_shape_update"
        case .projectsWorkstream:
            scope = .project(f.b); kind = "projects"; projectColumn = "NULL"; workstreamColumn = ws; membership = lower(f.b)
            mutation = "UPDATE mcpServer SET workstreamId='\(ws)'"; trigger = "mcp_scope_shape_update"
        case .workstreamLegacyProject:
            scope = .workstream(w); kind = "workstream"; projectColumn = lower(f.a); workstreamColumn = ws; membership = ""
            mutation = "UPDATE mcpServer SET projectId='\(lower(f.a))'"; trigger = "mcp_scope_shape_update"
        case .workstreamMembership:
            scope = .workstream(w); kind = "workstream"; projectColumn = "NULL"; workstreamColumn = ws; membership = lower(f.a)
            mutation = "INSERT INTO mcpServerProject(serverId,projectId)"; trigger = "mcp_assignment_insert"
        case .workstreamMissingID:
            scope = .workstream(w); kind = "workstream"; projectColumn = "NULL"; workstreamColumn = "NULL"; membership = ""
            mutation = "UPDATE mcpServer SET workstreamId=NULL"; trigger = "mcp_scope_shape_update"
        }
        let bad = X.stdio("bad-shape", scope: scope)
        let global = X.stdio("healthy-global")
        let project = X.stdio("healthy-project", scope: .projects([f.a, f.b]))
        let workstream = X.stdio("healthy-workstream", scope: .workstream(w))
        for row in [bad, global, project, workstream] { try f.store.insert(row) }
        try #require(try f.store.loadAll().count == 4)
        try #require(try await query(f.url, "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name='\(trigger)';") == "1")
        try await execute(f.url, "DROP TRIGGER \(trigger);")
        let sql: String
        if trigger == "mcp_assignment_insert" {
            sql = mutation + " VALUES('\(lower(bad.id))','\(lower(f.a))');"
        } else {
            // Only this row violates the historical scalar-ID CHECK.
            let checkBypass = shape == .workstreamLegacyProject ? "PRAGMA ignore_check_constraints=ON; " : ""
            sql = checkBypass + mutation + " WHERE id='\(lower(bad.id))';"
        }
        try await execute(f.url, sql)
        let raw = try await query(f.url, "SELECT scopeKind||'|'||IFNULL(projectId,'NULL')||'|'||IFNULL(workstreamId,'NULL') FROM mcpServer WHERE id='\(lower(bad.id))';")
        let joined = try await query(f.url, "SELECT projectId FROM mcpServerProject WHERE serverId='\(lower(bad.id))' ORDER BY projectId;")
        try #require(raw == "\(kind)|\(projectColumn)|\(workstreamColumn)" && joined == membership, "premise: exactly this recognized shape was corrupted")
        let rows = try f.store.loadAll()
        try #require(Set(rows.map(\.id)) == [bad.id, global.id, project.id, workstream.id])
        let decoded = try #require(rows.first(where: { $0.id == bad.id }))
        #expect(decoded.scope == .projects([]))
        #expect(decoded.transport == .unsupported("unreadable scope"))
        #expect(rows.first(where: { $0.id == global.id }) == global)
        #expect(rows.first(where: { $0.id == project.id }) == project)
        #expect(rows.first(where: { $0.id == workstream.id }) == workstream)
        for p in [Optional(f.a), Optional(f.b), Optional(f.c), nil] {
            for currentW in [Optional(w), nil] {
                var expected = [global.id]
                if p == f.a || p == f.b { expected.append(project.id) }
                if currentW == w { expected.append(workstream.id) }
                #expect(MCPServerResolution.effective(rows, projectID: p, workstreamID: currentW).map(\.id) == expected)
            }
        }
    }

    /// A3-R11. Mutation A3-M11: remove only the assignment UPDATE owner-kind
    /// guard. Distinct names prevent overlap guards from masking this rule.
    @Test(arguments: [false, true])
    func assignmentUpdateRefusesNonProjectOwnersAndPermitsAnotherProjectOwner(workstreamOwner: Bool) async throws {
        let f = try await fixture()
        let w = WorkstreamID()
        try await execute(f.url, "INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt) VALUES('\(lower(w.rawValue))','W',0,0,'2026-01-01 00:00:00.000');")
        let source = X.stdio("source", scope: .project(f.a))
        let target = X.stdio("target", scope: workstreamOwner ? .workstream(w) : .global)
        let permitted = X.stdio("permitted", scope: .projects([]))
        for row in [source, target, permitted] { try f.store.insert(row) }
        let relationSQL = "SELECT serverId||'|'||projectId FROM mcpServerProject ORDER BY serverId,projectId;"
        try #require(try await query(f.url, relationSQL) == "\(lower(source.id))|\(lower(f.a))")
        let refused = try await run(f.url, "PRAGMA foreign_keys=ON; UPDATE mcpServerProject SET serverId='\(lower(target.id))' WHERE serverId='\(lower(source.id))';")
        #expect(refused.status != 0)
        #expect(try await query(f.url, relationSQL) == "\(lower(source.id))|\(lower(f.a))")
        #expect(try f.store.loadAll().first(where: { $0.id == target.id }) == target)
        let allowed = try await run(f.url, "PRAGMA foreign_keys=ON; UPDATE mcpServerProject SET serverId='\(lower(permitted.id))' WHERE serverId='\(lower(source.id))';")
        #expect(allowed.status == 0)
        #expect(try await query(f.url, relationSQL) == "\(lower(permitted.id))|\(lower(f.a))")
        #expect(try f.store.loadAll().first(where: { $0.id == source.id })?.scope == .projects([]))
        #expect(try f.store.loadAll().first(where: { $0.id == permitted.id })?.scope == .project(f.a))
    }

    /// A3-R12. Mutation A3-M12: omit only the parent shape guard's remaining
    /// membership clause. Removing the assignment first permits the switch.
    @Test func parentScopeUpdateRefusesRemainingMembershipAndPermitsAnEmptyGlobalSwitch() async throws {
        let f = try await fixture()
        let row = X.stdio("shape-owner", scope: .project(f.a))
        try f.store.insert(row)
        let scalarSQL = "SELECT scopeKind||'|'||IFNULL(projectId,'NULL')||'|'||IFNULL(workstreamId,'NULL') FROM mcpServer WHERE id='\(lower(row.id))';"
        let relationSQL = "SELECT projectId FROM mcpServerProject WHERE serverId='\(lower(row.id))';"
        try #require(try await query(f.url, scalarSQL) == "projects|NULL|NULL")
        try #require(try await query(f.url, relationSQL) == lower(f.a))
        let refused = try await run(f.url, "UPDATE mcpServer SET scopeKind='global' WHERE id='\(lower(row.id))';")
        #expect(refused.status != 0)
        #expect(try await query(f.url, scalarSQL) == "projects|NULL|NULL")
        #expect(try await query(f.url, relationSQL) == lower(f.a))
        #expect(try f.store.loadAll() == [row])
        try await execute(f.url, "DELETE FROM mcpServerProject WHERE serverId='\(lower(row.id))';")
        try #require(try await query(f.url, relationSQL).isEmpty)
        let allowed = try await run(f.url, "UPDATE mcpServer SET scopeKind='global' WHERE id='\(lower(row.id))';")
        #expect(allowed.status == 0)
        #expect(try await query(f.url, scalarSQL) == "global|NULL|NULL")
        #expect(try await query(f.url, relationSQL).isEmpty)
        #expect(try f.store.loadAll().first?.scope == .global)
    }

    /// R1. Production mutation: change v12 instead of migrating v13, re-ID entries, or clear the legacy index after backfill.
    @Test func legacyV13RestoresEveryIdentityValueAndScopeWithoutQuarantine() async throws {
        let url = try databaseURL()
        try FlightdeckSchema.migrateForTesting(fileURL: url, upTo: "v13_peer_message")
        let a = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000001"))
        let b = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000002"))
        let w = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000003"))
        try await insertProject(url, a, "Alpha")
        try await insertProject(url, b, "Beta")
        try await execute(url, "INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt) VALUES('\(lower(w))','W',0,0,'2026-01-01 00:00:00.000');")
        let specs = [("00000000-0000-0000-0000-000000000031", "NULL", "NULL", "g", "stdio", 1),
                     ("00000000-0000-0000-0000-000000000032", "'\(lower(a))'", "NULL", "p", "stdio", 1),
                     ("00000000-0000-0000-0000-000000000033", "'\(lower(b))'", "NULL", "p", "stdio", 0),
                     ("00000000-0000-0000-0000-000000000034", "NULL", "'\(lower(w))'", "w", "http", 1),
                     ("00000000-0000-0000-0000-000000000035", "NULL", "NULL", "unknown", "future", 1)]
        for (id, p, ws, name, transport, enabled) in specs {
            try await execute(url, "INSERT INTO mcpServer(id,projectId,workstreamId,name,transport,isEnabled,command,argumentsJSON,url,createdAt,updatedAt) VALUES('\(id)',\(p),\(ws),'\(name)','\(transport)',\(enabled),'/bin/echo','[\"--flag\"]','https://x.test/mcp','2026-01-01 00:00:00.000','2026-01-02 00:00:00.000');")
        }
        try await execute(url, "INSERT INTO mcpServerEntry VALUES('00000000-0000-0000-0000-000000000041','00000000-0000-0000-0000-000000000032','env',0,'PLAIN','literal',0,7); INSERT INTO mcpServerEntry VALUES('00000000-0000-0000-0000-000000000042','00000000-0000-0000-0000-000000000032','env',1,'TOKEN',NULL,1,9); INSERT INTO mcp_secret_tombstone VALUES('old-account','2026-01-01 00:00:00.000');")
        let scalarSQL = "SELECT id||'|'||IFNULL(workstreamId,'')||'|'||name||'|'||transport||'|'||isEnabled||'|'||command||'|'||argumentsJSON||'|'||url||'|'||createdAt||'|'||updatedAt FROM mcpServer ORDER BY id;"
        let entrySQL = "SELECT id||'|'||serverId||'|'||kind||'|'||ordinal||'|'||name||'|'||IFNULL(value,'NULL')||'|'||isSecure||'|'||valueBytes FROM mcpServerEntry ORDER BY id;"
        let before = try await query(url, scalarSQL)
        let entries = try await query(url, entrySQL)
        try #require(before.split(separator: "\n").count == 5 && entries.contains("TOKEN|NULL|1|9"))
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        #expect(database.openWarning == nil)
        try await requireV14(url)
        #expect(try await query(url, scalarSQL) == before)
        #expect(try await query(url, entrySQL) == entries)
        #expect(try await query(url, "SELECT serverId||':'||projectId FROM mcpServerProject ORDER BY serverId;") == "00000000-0000-0000-0000-000000000032:\(lower(a))\n00000000-0000-0000-0000-000000000033:\(lower(b))")
        #expect(try await query(url, "SELECT count(*) FROM mcpServer WHERE projectId IS NOT NULL;") == "0")
        #expect(try await query(url, "SELECT scopeKind FROM mcpServer ORDER BY id;") == "global\nprojects\nprojects\nworkstream\nglobal")
        #expect(try await query(url, "SELECT account FROM mcp_secret_tombstone;") == "old-account")
        let rows = try GRDBMCPServerStore(queue: database.queue).loadAll()
        #expect(rows.count == 5)
        #expect(rows.first(where: { $0.name == "p" && $0.isEnabled })?.scope == .project(a))
        #expect(rows.first(where: { $0.name == "p" && !$0.isEnabled })?.scope == .project(b))
        #expect(rows.first(where: { $0.name == "unknown" })?.transport == .unsupported("future"))
        #expect(MCPServerResolution.effective(rows, projectID: nil, workstreamID: nil).map(\.name) == ["g"])
        #expect(MCPServerResolution.effective(rows, projectID: nil, workstreamID: WorkstreamID(w)).map(\.name) == ["g", "w"])
    }

    /// R2. Production mutation: clone per assignment, lose relation rows on reopen, or decode a missing project as global.
    @Test func creationAndRelaunchKeepOneServerOneEntrySetAndExactMembership() async throws {
        let f = try await fixture()
        let row = try shared(f)
        try #require(row.scope == .projects([f.a, f.b]) && row.environment.count == 1)
        let baseline = try durableBaseline(row, store: f.store)
        let reopened = try FlightdeckDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
        #expect(reopened.openWarning == nil)
        let rows = try GRDBMCPServerStore(queue: reopened.queue).loadAll()
        #expect(rows == [baseline])
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServer;") == "1")
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServerEntry;") == "1")
        #expect(try await query(f.url, "SELECT projectId FROM mcpServerProject ORDER BY projectId;") == "\(lower(f.a))\n\(lower(f.b))")
        #expect(resolvedIDs(rows, f.a) == [row.id] && resolvedIDs(rows, f.b) == [row.id])
        #expect(resolvedIDs(rows, f.c).isEmpty && resolvedIDs(rows, nil).isEmpty)
    }

    /// R4. Production mutation: copy/re-ID the row or churn credentials for a scope-only update.
    @Test func removingAndReaddingOneAssignmentPreservesCredentialAndIdentity() async throws {
        let f = try await fixture()
        let row = try shared(f)
        let entry = try #require(row.environment.first)
        let key = try account(row)
        let writes = f.secure.writeCount
        let edited = try saved(f.registry.update(id: row.id, draft: X.stdioDraft("shared", scope: .project(f.b), environment: [X.entryDraft("TOKEN", "", isSecure: true, existing: entry.id)])))
        #expect(edited.id == row.id && edited.environment.map(\.id) == [entry.id])
        #expect(try await query(f.url, "SELECT projectId FROM mcpServerProject;") == lower(f.b))
        #expect(resolvedIDs(try f.store.loadAll(), f.a).isEmpty)
        #expect(resolvedIDs(try f.store.loadAll(), f.b) == [row.id])
        _ = try saved(f.registry.update(id: row.id, draft: X.stdioDraft("shared", scope: .projects([f.a, f.b]), environment: [X.entryDraft("TOKEN", "", isSecure: true, existing: entry.id)])))
        #expect(resolvedIDs(try f.store.loadAll(), f.a) == [row.id])
        #expect(f.secure.items[key] == "fixture" && f.secure.writeCount == writes && f.secure.deleteCount == 0)
        #expect(try f.store.loadTombstones().isEmpty)
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServer;") == "1")
    }

    /// R5/R6. Production mutation: delete all assigned servers instead of only last-membership owners, or omit trigger tombstones.
    @Test func deletingOneThenLastProjectDetachesSharedButDeletesSingletonSecretsAtomically() async throws {
        let f = try await fixture()
        let shared = try shared(f)
        let single = try saved(f.registry.add(X.stdioDraft("single", scope: .project(f.a), environment: [X.entryDraft("ONLY", "single-secret", isSecure: true)])))
        let global = try saved(f.registry.add(X.stdioDraft("global")))
        let sharedKey = try account(shared), singleKey = try account(single)
        try #require(f.secure.items.count == 2 && f.projects.projects.count == 3)
        #expect(f.projects.remove(id: f.a) == .applied)
        let survivors = try f.store.loadAll()
        #expect(survivors.first(where: { $0.id == shared.id })?.scope == .project(f.b))
        #expect(survivors.first(where: { $0.id == shared.id })?.environment == shared.environment)
        #expect(!survivors.contains(where: { $0.id == single.id }))
        #expect(try f.store.loadTombstones() == [singleKey])
        #expect(f.secure.items[sharedKey] == "fixture" && f.secure.items[singleKey] == "single-secret")
        #expect(resolvedIDs(survivors, nil) == [global.id])
        f.registry.sweepTombstonedSecrets()
        #expect(f.secure.items[singleKey] == nil && f.secure.items[sharedKey] == "fixture")
        #expect(f.projects.remove(id: f.b) == .applied)
        #expect(try f.store.loadAll().map(\.id) == [global.id])
        #expect(try f.store.loadTombstones() == [sharedKey])
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServerProject;") == "0")
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServerEntry;") == "0")
        f.registry.sweepTombstonedSecrets()
        let afterFinalSweep: [String] = try f.store.loadTombstones()
        #expect(f.secure.items.isEmpty && afterFinalSweep.isEmpty)
    }

    /// R6 direct-delete permit. Production mutation: fail to cascade assignments when deleting a definition.
    @Test func directServerDeleteCascadesAllAssignmentsAndOnlyItsEntries() async throws {
        let f = try await fixture()
        let row = try shared(f)
        let global = try saved(f.registry.add(X.stdioDraft("global", environment: [X.entryDraft("KEEP", "kept", isSecure: true)])))
        let key = try account(row), kept = try account(global)
        let globalBaseline = try durableBaseline(global, store: f.store)
        try #require(try await query(f.url, "SELECT count(*) FROM mcpServerProject;") == "2")
        _ = f.registry.remove(id: row.id)
        #expect(try f.store.loadAll() == [globalBaseline])
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServerProject;") == "0")
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServerEntry;") == "1")
        #expect(f.secure.items[key] == nil && f.secure.items[kept] == "kept")
    }

    /// R7 refusal/permit. Production mutation: pre-tombstone outside the project transaction or skip final-delete cleanup.
    @Test func refusedProjectDeleteRollsBackEveryRowAndTombstoneThenCrashRecoverySweeps() async throws {
        let f = try await fixture()
        let row = try saved(f.registry.add(X.stdioDraft("single", scope: .project(f.a), environment: [X.entryDraft("TOKEN", "fixture", isSecure: true)])))
        let key = try account(row)
        let baseline = try durableBaseline(row, store: f.store)
        try await execute(f.url, "CREATE TRIGGER fixture_refuse_project BEFORE DELETE ON project BEGIN SELECT RAISE(ABORT,'fixture delete denied'); END;")
        try #require(try await query(f.url, "SELECT count(*) FROM sqlite_master WHERE name='fixture_refuse_project';") == "1")
        guard case .saveFailed = f.projects.remove(id: f.a) else { Issue.record("Refusal trigger did not refuse deletion"); return }
        #expect(f.projects.projects.contains(where: { $0.id == f.a }))
        #expect(try f.store.loadAll() == [baseline])
        #expect(try f.store.loadTombstones().isEmpty)
        #expect(try await query(f.url, "SELECT projectId FROM mcpServerProject;") == lower(f.a))
        #expect(f.secure.items[key] == "fixture" && f.secure.deleteCount == 0)
        try await execute(f.url, "DROP TRIGGER fixture_refuse_project;")
        #expect(f.projects.remove(id: f.a) == .applied)
        let afterRetryRows: [MCPServerRecord] = try f.store.loadAll()
        let afterRetryTombstones: [String] = try f.store.loadTombstones()
        #expect(afterRetryRows.isEmpty && afterRetryTombstones == [key])
        // No sweep ran. Reopen a fresh registry as a launch after the crash boundary.
        let reopened = try FlightdeckDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
        let store = GRDBMCPServerStore(queue: reopened.queue)
        let registry = MCPServerRegistry(store: store, secureStore: f.secure, isReadOnly: false)
        registry.load()
        f.secure.deleteFailuresRemaining = 1
        registry.sweepTombstonedSecrets()
        let afterDeniedSweep: [String] = try store.loadTombstones()
        #expect(f.secure.items[key] == "fixture" && afterDeniedSweep == [key])
        registry.sweepTombstonedSecrets()
        let afterSuccessfulSweep: [String] = try store.loadTombstones()
        #expect(f.secure.items[key] == nil && afterSuccessfulSweep.isEmpty)
    }

    /// R14 DB backstop. Production mutation: remove assignment insert/update or owner-rename overlap triggers.
    @Test func SQLRefusesOverlappingInsertUpdateAndRenameButPermitsDisjointNames() async throws {
        let f = try await fixture()
        let first = try shared(f, name: "x")
        let disjoint = X.stdio("x", scope: .project(f.c), isEnabled: false)
        try f.store.insert(disjoint)
        let other = X.stdio("other", scope: .projects([f.b, f.c]))
        try f.store.insert(other)
        try #require(try await query(f.url, "SELECT count(*) FROM mcpServerProject;") == "5")
        let insert = try await run(f.url, "PRAGMA foreign_keys=ON; INSERT INTO mcpServerProject(serverId,projectId) VALUES('\(lower(disjoint.id))','\(lower(f.b))');")
        #expect(insert.status != 0)
        let update = try await run(f.url, "UPDATE mcpServerProject SET projectId='\(lower(f.a))' WHERE serverId='\(lower(disjoint.id))';")
        #expect(update.status != 0)
        let rename = try await run(f.url, "UPDATE mcpServer SET name='x' WHERE id='\(lower(other.id))';")
        #expect(rename.status != 0)
        #expect(try await query(f.url, "SELECT name FROM mcpServer WHERE id='\(lower(other.id))';") == "other")
        #expect(try await query(f.url, "SELECT projectId FROM mcpServerProject WHERE serverId='\(lower(disjoint.id))';") == lower(f.c))
        let conflict = X.stdio("x", scope: .projects([f.b, f.c]), isEnabled: false)
        var refused = false
        do { try f.store.insert(conflict) } catch { refused = true }
        #expect(refused)
        #expect(try f.store.loadAll().count == 3)
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServerProject WHERE serverId='\(lower(conflict.id))';") == "0")
        #expect(try f.store.loadAll().first(where: { $0.id == first.id })?.scope == .projects([f.a, f.b]))
        let global = X.stdio("x")
        try f.store.insert(global)
        #expect(try f.store.loadAll().count == 4)
    }

    /// R14 competing snapshots. Production mutation: trust stale registry equality instead of the SQL write transaction.
    @Test func staleRegistrySnapshotCannotCommitAnOverlapAfterAnotherWriterSaves() async throws {
        let f = try await fixture()
        let stale = MCPServerRegistry(store: GRDBMCPServerStore(queue: f.database.queue), secureStore: f.secure, isReadOnly: false)
        stale.load()
        try #require(stale.servers.isEmpty && f.registry.servers.isEmpty)
        let winner = try shared(f, name: "x")
        let winnerBaseline = try durableBaseline(winner, store: f.store)
        try #require(stale.servers.isEmpty && f.registry.servers.count == 1)
        guard case .saveFailed = stale.add(X.stdioDraft("x", scope: .projects([f.b, f.c]))) else { Issue.record("Stale writer did not fail at SQL backstop"); return }
        #expect(try f.store.loadAll() == [winnerBaseline])
        _ = try saved(stale.add(X.stdioDraft("x", scope: .project(f.c))))
        #expect(try f.store.loadAll().count == 2)
    }

    /// R8/R14/R16 schema permits/refusals. Production mutation: omit scope
    /// shape/assignment-owner guards or the live project foreign key.
    @Test func SQLScopeShapesAndMembershipOwnersRefuseInvalidWritesAndPermitLiveProjects() async throws {
        let f = try await fixture()
        let global = X.stdio("global")
        let project = X.stdio("project", scope: .project(f.a))
        try f.store.insert(global)
        try f.store.insert(project)
        try #require(try await query(f.url, "SELECT count(*) FROM mcpServer;") == "2")
        let globalAssignment = try await run(f.url, "PRAGMA foreign_keys=ON; INSERT INTO mcpServerProject(serverId,projectId) VALUES('\(lower(global.id))','\(lower(f.b))');")
        #expect(globalAssignment.status != 0)
        let legacy = try await run(f.url, "UPDATE mcpServer SET projectId='\(lower(f.a))' WHERE id='\(lower(project.id))';")
        #expect(legacy.status != 0)
        let missingWorkstream = try await run(f.url, "UPDATE mcpServer SET scopeKind='workstream',workstreamId=NULL WHERE id='\(lower(global.id))';")
        #expect(missingWorkstream.status != 0)
        let unknown = try await run(f.url, "UPDATE mcpServer SET scopeKind='future' WHERE id='\(lower(global.id))';")
        #expect(unknown.status != 0)
        let absent = "10000000-0000-0000-0000-000000000099"
        try #require(try await query(f.url, "SELECT count(*) FROM project WHERE id='\(absent)';") == "0")
        let missingProject = try await run(f.url, "PRAGMA foreign_keys=ON; INSERT INTO mcpServerProject(serverId,projectId) VALUES('\(lower(project.id))','\(absent)');")
        #expect(missingProject.status != 0)
        let live = try await run(f.url, "PRAGMA foreign_keys=ON; INSERT INTO mcpServerProject(serverId,projectId) VALUES('\(lower(project.id))','\(lower(f.b))');")
        #expect(live.status == 0)
        #expect(try await query(f.url, "SELECT projectId FROM mcpServerProject ORDER BY projectId;") == "\(lower(f.a))\n\(lower(f.b))")
        #expect(try f.store.loadAll().first(where: { $0.id == global.id })?.scope == .global)
        #expect(try f.store.loadAll().first(where: { $0.id == project.id })?.scope == .projects([f.a, f.b]))
    }

    /// R15. Production mutation: leave obsolete memberships on kind switches or churn entry IDs.
    @Test func scopeSwitchesKeepOneIdentityAndRemoveObsoleteMemberships() async throws {
        let f = try await fixture()
        let row = try shared(f)
        let baseline = try durableBaseline(row, store: f.store)
        let entry = try #require(row.environment.first)
        let writes = f.secure.writeCount
        let timestampFormat = DateFormatter()
        timestampFormat.locale = Locale(identifier: "en_US_POSIX")
        timestampFormat.timeZone = TimeZone(secondsFromGMT: 0)
        timestampFormat.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let workstream = WorkstreamID()
        try await execute(f.url, "INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt) VALUES('\(lower(workstream.rawValue))','W',0,0,'2026-01-01 00:00:00.000');")
        for scope in [MCPServerScope.workstream(workstream), .global, .projects([f.b, f.c])] {
            let changed = try saved(f.registry.update(id: row.id, draft: X.stdioDraft("shared", scope: scope, environment: [X.entryDraft("TOKEN", "", isSecure: true, existing: entry.id)])))
            #expect(changed.id == row.id && changed.environment.map(\.id) == [entry.id])
            let committed = try durableBaseline(changed, store: f.store)
            #expect(try f.store.loadAll() == [committed])
            #expect(committed.createdAt == baseline.createdAt)
            #expect(try await query(f.url, "SELECT updatedAt FROM mcpServer WHERE id='\(lower(row.id))';") == timestampFormat.string(from: changed.updatedAt))
            let count = scope == .projects([f.b, f.c]) ? "2" : "0"
            #expect(try await query(f.url, "SELECT count(*) FROM mcpServerProject;") == count)
        }
        #expect(f.secure.writeCount == writes && f.secure.deleteCount == 0)
        #expect(try await query(f.url, "SELECT count(*) FROM mcpServer WHERE projectId IS NOT NULL;") == "0")
        _ = try saved(f.registry.add(X.stdioDraft("shared")))
        #expect(f.registry.update(id: row.id, draft: X.stdioDraft("shared", environment: [X.entryDraft("TOKEN", "", isSecure: true, existing: entry.id)])) == .refused(.duplicateNameInScope))
        #expect(try f.store.loadAll().first(where: { $0.id == row.id })?.scope == .projects([f.b, f.c]))
    }

    /// R16. Production mutation: infer Global from an empty join or default unknown scopeKind to Global.
    @Test(arguments: [false, true]) func corruptOrEmptyProjectScopeFailsClosedAndKeepsNeighbors(corrupt: Bool) async throws {
        let f = try await fixture()
        let row = X.stdio("bad", scope: .project(f.a))
        let good = X.stdio("good")
        try f.store.insert(row)
        try f.store.insert(good)
        try await execute(f.url, "DELETE FROM mcpServerProject WHERE serverId='\(lower(row.id))';")
        if corrupt {
            // Corruption fixture bypasses CHECKs and shape triggers only in its own DB.
            let names = try await query(f.url, "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='mcpServer';").split(separator: "\n")
            for name in names {
                try #require(name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" })
                try await execute(f.url, "DROP TRIGGER \(name);")
            }
            try await execute(f.url, "PRAGMA ignore_check_constraints=ON; UPDATE mcpServer SET scopeKind='future' WHERE id='\(lower(row.id))';")
            try #require(try await query(f.url, "SELECT scopeKind FROM mcpServer WHERE id='\(lower(row.id))';") == "future")
        }
        let rows = try f.store.loadAll()
        try #require(rows.count == 2 && rows.contains(where: { $0.id == good.id }), "nonempty batch with a healthy neighbor")
        let bad = try #require(rows.first(where: { $0.id == row.id }))
        #expect(bad.scope == .projects([]))
        if corrupt { if case .unsupported = bad.transport {} else { Issue.record("Unknown scope shape must be unsupported") } }
        #expect(resolvedIDs(rows, f.c) == [good.id] && resolvedIDs(rows, nil) == [good.id])
        if !corrupt {
            #expect(bad.transport == .stdio, "An empty project assignment is repairable, not an unreadable shape")
            f.registry.load()
            #expect(f.registry.notAppliedReason(for: row.id) == nil)
            let repaired = try saved(f.registry.update(id: row.id, draft: X.stdioDraft("bad", scope: .projects([f.a, f.b]))))
            #expect(repaired.scope == .projects([f.a, f.b]))
            #expect(resolvedIDs(try f.store.loadAll(), f.b).contains(row.id))
        }
    }

    /// R17 refusal/permit. Production mutation: commit membership removal or entry changes before the second insert fails.
    @Test func secondAssignmentInsertFailureRollsBackDiskMemoryEntriesAndSecureWork() async throws {
        let f = try await fixture()
        let row = try saved(f.registry.add(X.stdioDraft("x", scope: .project(f.a), environment: [X.entryDraft("TOKEN", "fixture", isSecure: true)])))
        let baseline = try durableBaseline(row, store: f.store)
        let entry = try #require(row.environment.first)
        let writes = f.secure.writeCount
        try await execute(f.url, "CREATE TRIGGER fixture_second_assignment BEFORE INSERT ON mcpServerProject WHEN NEW.serverId='\(lower(row.id))' AND (SELECT count(*) FROM mcpServerProject WHERE serverId=NEW.serverId)=1 BEGIN SELECT RAISE(ABORT,'fixture second assignment denied'); END;")
        try #require(try await query(f.url, "SELECT count(*) FROM sqlite_master WHERE name='fixture_second_assignment';") == "1")
        let draft = X.stdioDraft("changed", scope: .projects([f.b, f.c]), environment: [X.entryDraft("TOKEN", "replacement", isSecure: true, existing: entry.id)])
        guard case .saveFailed = f.registry.update(id: row.id, draft: draft) else { Issue.record("Second membership insert must fail the save"); return }
        let afterFailedSaveRows: [MCPServerRecord] = try f.store.loadAll()
        #expect(afterFailedSaveRows == [baseline] && f.registry.servers == [row])
        #expect(try await query(f.url, "SELECT projectId FROM mcpServerProject;") == lower(f.a))
        #expect(try await query(f.url, "SELECT id FROM mcpServerEntry;") == lower(entry.id))
        let afterFailedSaveTombstones: [String] = try f.store.loadTombstones()
        #expect(afterFailedSaveTombstones.isEmpty && f.secure.writeCount == writes && f.secure.deleteCount == 0)
        try await execute(f.url, "DROP TRIGGER fixture_second_assignment;")
        let changed = try saved(f.registry.update(id: row.id, draft: draft))
        #expect(changed.scope == .projects([f.b, f.c]) && changed.environment.map(\.id) == [entry.id])
        #expect(try await query(f.url, "SELECT projectId FROM mcpServerProject ORDER BY projectId;") == "\(lower(f.b))\n\(lower(f.c))")
        #expect(f.secure.writeCount == writes + 1)
    }

    /// R21. Production mutation: depend only on read-only MCP registry's pre-hook instead of the project transaction trigger.
    @Test func healthyProjectDeletionRecordsSecretsEvenWhenMCPRegistryIsReadOnly() async throws {
        let f = try await fixture(readOnly: true)
        let row = X.stdio("x", scope: .project(f.a), environment: [X.secure(.environment, "TOKEN", valueBytes: 7)])
        try f.store.insert(row)
        let key = try account(row)
        f.secure.seed(account: key, value: "fixture")
        f.registry.load()
        try #require(f.registry.isReadOnly && !f.projects.isReadOnly)
        guard case .saveFailed = f.registry.add(X.stdioDraft("refused", scope: .projects([f.a, f.b]))) else { Issue.record("Read-only registry permitted mutation"); return }
        #expect(f.projects.remove(id: f.a) == .applied)
        let afterDeleteRows: [MCPServerRecord] = try f.store.loadAll()
        let afterDeleteTombstones: [String] = try f.store.loadTombstones()
        #expect(afterDeleteRows.isEmpty && afterDeleteTombstones == [key])
        f.registry.sweepTombstonedSecrets()
        #expect(f.secure.items[key] == "fixture")
        let healthy = MCPServerRegistry(store: f.store, secureStore: f.secure, isReadOnly: false)
        healthy.load()
        healthy.sweepTombstonedSecrets()
        let afterHealthySweep: [String] = try f.store.loadTombstones()
        #expect(f.secure.items[key] == nil && afterHealthySweep.isEmpty)
    }

    /// R22. Production mutation: permit argumentsJSON trailing junk during relation-based decoding.
    @Test func projectsArgumentsTrailingJunkFailsOnlyItsOwnRow() async throws {
        let f = try await fixture()
        let row = X.stdio("bad", scope: .projects([f.a, f.b]))
        let good = X.stdio("good", scope: .project(f.b), arguments: ["literal"])
        try f.store.insert(row)
        try f.store.insert(good)
        try await execute(f.url, "UPDATE mcpServer SET argumentsJSON='[] trailing' WHERE id='\(lower(row.id))';")
        let rows = try f.store.loadAll()
        try #require(rows.count == 2)
        #expect(rows.first(where: { $0.id == row.id })?.transport == .unsupported("unreadable"))
        #expect(rows.first(where: { $0.id == good.id })?.arguments == ["literal"])
        #expect(resolvedIDs(rows, f.b) == [good.id])
    }
}
