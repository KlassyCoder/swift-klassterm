import Foundation
import Testing
@testable import Flightdeck

/// Project Settings Modal, batch B2: the modal's MCP Servers tab rows,
/// `ProjectMCPServerRow.rows(servers:projectID:workstreamName:isReadOnly:)`,
/// and the record-based `MCPServerRegistry.notAppliedReason(for:)` it reads.
/// Rows P9-P13 (row halves, with Plan Amendment 1's copy), U4's and U12's
/// row halves, plus the plan step 9 ordering, count, "Replaced", "Disabled"
/// and read-only rules those rows depend on.
///
/// Every expected detail is a string literal copied from the plan (step 9 as
/// amended), never computed by the code under test; the separator is
/// `" \u{00B7} "`, written out in each literal.
///
/// Test-first checkpoint: `rows(...)` returns one sentinel row named
/// `"STUB_ROWS"` (id all zeros, which no fixture here uses) and the static
/// `notAppliedReason(for:)` returns `"STUB_REASON"`, so every test is
/// predicted red: the row lookups fail with the sentinel name in the issue
/// text, the order pins compare against `["STUB_ROWS"]`, and the reason
/// test compares against `"STUB_REASON"`.
@MainActor
@Suite("Project MCP server rows (Project Settings Modal B2)")
struct ProjectMCPServerRowTests {
    private typealias X = MCPFixture
    private typealias Row = ProjectMCPServerRow

    private struct IDs {
        let a: UUID, b: UUID, c: UUID, w: UUID
        let x: UUID, y: UUID, z: UUID
        let s1: UUID, s2: UUID, s3: UUID, s4: UUID, s5: UUID, s6: UUID, s7: UUID
        init() throws {
            a = try #require(UUID(uuidString: "20000000-0000-0000-0000-00000000000A"))
            b = try #require(UUID(uuidString: "20000000-0000-0000-0000-00000000000B"))
            c = try #require(UUID(uuidString: "20000000-0000-0000-0000-00000000000C"))
            w = try #require(UUID(uuidString: "20000000-0000-0000-0000-0000000000D1"))
            x = try #require(UUID(uuidString: "20000000-0000-0000-0000-0000000000F1"))
            y = try #require(UUID(uuidString: "20000000-0000-0000-0000-0000000000F2"))
            z = try #require(UUID(uuidString: "20000000-0000-0000-0000-0000000000F3"))
            s1 = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000001"))
            s2 = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000002"))
            s3 = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000003"))
            s4 = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000004"))
            s5 = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000005"))
            s6 = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000006"))
            s7 = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000007"))
        }
    }

    /// The literal reason texts (`MCPServerRegistry.notAppliedReason`),
    /// written out rather than read from the registry.
    private static let newerVersion = "This server was created by a newer version of Flightdeck and cannot be edited here."
    private static let reserved = "reserved name, not applied"
    private static let invalid = "invalid name, not applied"
    private static let lastProject = "Only this project uses it; unchecking leaves it assigned to no project"

    /// Rows for project A, the modal's project in every test.
    private func rows(_ servers: [MCPServerRecord], _ i: IDs, readOnly: Bool = false, names: [WorkstreamID: String] = [:]) -> [Row] {
        Row.rows(servers: servers, projectID: i.a, workstreamName: { names[$0] }, isReadOnly: readOnly)
    }

    private func requireRow(_ rows: [Row], _ id: UUID, _ label: String) throws -> Row {
        let row = rows.first(where: { $0.id == id })
        if row == nil {
            Issue.record("\(label): no row for \(id.uuidString); rows were \(rows.map(\.name))")
        }
        return try #require(row)
    }

    private func unsupported(_ record: MCPServerRecord, _ raw: String) -> MCPServerRecord {
        var copy = record
        copy.transport = .unsupported(raw)
        return copy
    }

    // MARK: - P9, P13: the last project, and an empty set

    /// P9 row halves (Plan Amendment 1, D1). A server assigned to A alone is
    /// still toggleable and says what unchecking does; once its set is
    /// empty it reads "No projects assigned" and stays toggleable.
    /// Production edit that makes this fail: keep the plan's original
    /// last-project clause `!(isAssigned && otherProjectCount == 0)` in
    /// `canToggle`, keep the old copy "Only this project uses it. Remove it
    /// in Settings > MCP Servers.", or describe an emptied set with any
    /// other words (the plan's superseded "Not assigned to any project").
    @Test func theLastAssignedProjectStaysToggleableAndAnEmptiedSetReadsUnassigned() throws {
        let i = try IDs()
        let before = X.stdio("x", scope: .project(i.a), id: i.x)
        try #require(before.scope == .projects([i.a]) && before.isEnabled, "premise: X is enabled and assigned to A alone")
        let beforeRows = rows([before], i)
        #expect(beforeRows.map(\.name) == ["x"])
        let assigned = try requireRow(beforeRows, i.x, "before the uncheck")
        #expect(assigned.kind == .projects)
        #expect(assigned.isAssigned)
        #expect(assigned.otherProjectCount == 0)
        #expect(assigned.isEnabled)
        #expect(assigned.canToggle)
        #expect(assigned.detail == Self.lastProject)

        var after = before
        after.scope = .projects([])
        let unassigned = try requireRow(rows([after], i), i.x, "after the uncheck")
        #expect(unassigned.kind == .projects)
        #expect(!unassigned.isAssigned)
        #expect(unassigned.otherProjectCount == 0)
        #expect(unassigned.canToggle)
        #expect(unassigned.detail == "No projects assigned")
    }

    /// P13 row half (Amendment 1 D3), with its read-only pair (P15 rows):
    /// a server with no projects is offered to A with exactly "No projects
    /// assigned"; the same server under a read-only registry keeps the
    /// detail and loses the checkbox. Production edit that makes this
    /// fail: treat an empty set as "assigned elsewhere" (detail "Used by 0
    /// other projects"), refuse to toggle an unassigned server, or ignore
    /// `isReadOnly` in `canToggle`.
    @Test func aServerWithNoProjectsIsOfferedHereUnlessReadOnly() throws {
        let i = try IDs()
        let server = X.stdio("x", scope: .projects([]), id: i.x)
        let writable = try requireRow(rows([server], i), i.x, "writable")
        #expect(writable.kind == .projects)
        #expect(!writable.isAssigned)
        #expect(writable.otherProjectCount == 0)
        #expect(writable.canToggle)
        #expect(writable.detail == "No projects assigned")

        let readOnly = try requireRow(rows([server], i, readOnly: true), i.x, "read-only")
        #expect(!readOnly.canToggle)
        #expect(!readOnly.isAssigned)
        #expect(readOnly.detail == "No projects assigned")
    }

    // MARK: - P10, U4: name conflicts

    /// P10 row half, SP4. X "x" (at B) cannot be checked for A while Y "x"
    /// holds A, even though Y is disabled; Y itself stays toggleable and
    /// shows "Disabled" first. Renaming Y to "y" permits X. Production edit
    /// that makes this fail: compute the conflict from enabled servers only,
    /// from anything but the shared `MCPServerValidation.wouldConflict` gate
    /// (it is stubbed `false` at this checkpoint too), apply the conflict
    /// clause to an assigned row, or drop `"Disabled"` from the join.
    @Test func aNameAlreadyAtThisProjectBlocksCheckingEvenWhenItsHolderIsDisabled() throws {
        let i = try IDs()
        let x = X.stdio("x", scope: .project(i.b), id: i.x)
        let y = X.stdio("x", scope: .project(i.a), isEnabled: false, id: i.y)
        try #require(!y.isEnabled && y.scope.conflicts(with: .projects([i.a])), "premise: disabled Y named x holds A")
        try #require(!x.scope.conflicts(with: .projects([i.a])), "premise: X does not hold A")
        let both = rows([y, x], i)
        #expect(both.map(\.id) == [i.x, i.y])
        let blocked = try requireRow(both, i.x, "X beside Y")
        #expect(blocked.kind == .projects)
        #expect(!blocked.isAssigned)
        #expect(blocked.otherProjectCount == 1)
        #expect(!blocked.canToggle)
        #expect(blocked.detail == "Another server named x already applies to this project")
        let holder = try requireRow(both, i.y, "Y")
        #expect(holder.isAssigned)
        #expect(!holder.isEnabled)
        #expect(holder.canToggle)
        #expect(holder.detail == "Disabled \u{00B7} Only this project uses it; unchecking leaves it assigned to no project")

        var renamed = y
        renamed.name = "y"
        let permitted = try requireRow(rows([x, renamed], i), i.x, "X beside y")
        #expect(permitted.canToggle)
        #expect(permitted.otherProjectCount == 1)
        #expect(permitted.detail == "Used by 1 other project")
    }

    /// U4 row half (Amendment 1). Two unassigned servers sharing a name are
    /// both offered to A; once X holds A, Y is blocked with the conflict
    /// detail, which wins over "No projects assigned". Production edit that
    /// makes this fail: treat an empty set as overlapping every set (both
    /// blocked before), or check "No projects assigned" before the conflict
    /// (Y reads unassigned and stays toggleable after).
    @Test func unassignedServersSharingANameAreOfferedUntilOneTakesThisProject() throws {
        let i = try IDs()
        let x = X.stdio("x", scope: .projects([]), id: i.x)
        let y = X.stdio("x", scope: .projects([]), id: i.y)
        let before = rows([y, x], i)
        #expect(before.map(\.id) == [i.x, i.y])
        for (id, label) in [(i.x, "X before"), (i.y, "Y before")] {
            let row = try requireRow(before, id, label)
            #expect(!row.isAssigned)
            #expect(row.canToggle)
            #expect(row.detail == "No projects assigned")
        }

        var xAtA = x
        xAtA.scope = .project(i.a)
        let after = rows([xAtA, y], i)
        let holder = try requireRow(after, i.x, "X at A")
        #expect(holder.isAssigned)
        #expect(holder.canToggle)
        #expect(holder.detail == Self.lastProject)
        let blocked = try requireRow(after, i.y, "Y after X takes A")
        #expect(!blocked.isAssigned)
        #expect(blocked.otherProjectCount == 0)
        #expect(!blocked.canToggle)
        #expect(blocked.detail == "Another server named x already applies to this project")
    }

    // MARK: - P11: global and workstream servers

    /// P11 row half. A global server is "Always on" and a workstream server
    /// names its workstream (or "?"); neither is toggleable, while a
    /// project server in the same list is. Production edit that makes this
    /// fail: let `canToggle` ignore `kind`, report a global or workstream
    /// row as assigned, or drop the workstream-name fallback.
    @Test func globalAndWorkstreamServersAreShownButNeverToggleable() throws {
        let i = try IDs()
        let w = WorkstreamID(i.w)
        let global = X.stdio("g", id: i.x)
        let workstream = X.stdio("w", scope: .workstream(w), id: i.y)
        let project = X.stdio("p", scope: .project(i.b), id: i.z)
        try #require(global.scope == .global, "premise: the fixture default scope is global")
        let list = rows([workstream, project, global], i, names: [w: "W"])
        #expect(list.map(\.id) == [i.x, i.z, i.y])

        let g = try requireRow(list, i.x, "global")
        #expect(g.kind == .global)
        #expect(!g.isAssigned)
        #expect(g.otherProjectCount == 0)
        #expect(!g.canToggle)
        #expect(g.detail == "Always on for every project")

        let ws = try requireRow(list, i.y, "workstream")
        #expect(ws.kind == .workstream)
        #expect(!ws.isAssigned)
        #expect(ws.otherProjectCount == 0)
        #expect(!ws.canToggle)
        #expect(ws.detail == "Workstream: W. Edit it in Settings > MCP Servers.")

        let p = try requireRow(list, i.z, "project")
        #expect(p.kind == .projects)
        #expect(p.canToggle)

        let unnamed = try requireRow(rows([workstream], i), i.y, "workstream with no name")
        #expect(unnamed.detail == "Workstream: ?. Edit it in Settings > MCP Servers.")
    }

    /// Plan step 9's "Replaced" rule, which P11's global row depends on. A
    /// global is "Replaced" only while an enabled project server with its
    /// name applies to A; the same server at B, or disabled at A, leaves it
    /// "Always on", and a global's name never blocks checking the project
    /// server. Production edit that makes this fail: decide "Replaced" by
    /// name equality alone (ignoring assignment or `isEnabled`) instead of
    /// absence from `MCPServerResolution.effective(servers, projectID: A,
    /// workstreamID: nil)`, or count a global as a project name conflict.
    @Test func aGlobalIsReplacedOnlyWhileAnEnabledProjectServerWithItsNameAppliesHere() throws {
        let i = try IDs()
        let global = X.stdio("x", id: i.x)
        let local = X.stdio("x", scope: .project(i.a), id: i.y)
        try #require(MCPServerResolution.effective([global, local], projectID: i.a, workstreamID: nil).map(\.id) == [i.y], "premise: the project server wins at A")
        let replaced = rows([global, local], i)
        #expect(replaced.map(\.id) == [i.x, i.y])
        let g = try requireRow(replaced, i.x, "global beside an applying project x")
        #expect(!g.canToggle)
        #expect(g.detail == "Replaced in this project by the project server with the same name")
        let l = try requireRow(replaced, i.y, "project x at A")
        #expect(l.canToggle)
        #expect(l.detail == Self.lastProject)

        var elsewhere = local
        elsewhere.scope = .project(i.b)
        try #require(MCPServerResolution.effective([global, elsewhere], projectID: i.a, workstreamID: nil).map(\.id) == [i.x], "premise: the global applies at A")
        let atB = rows([global, elsewhere], i)
        #expect(try requireRow(atB, i.x, "global, project x at B").detail == "Always on for every project")
        let offered = try requireRow(atB, i.y, "project x at B")
        #expect(offered.canToggle)
        #expect(offered.detail == "Used by 1 other project")

        var disabled = local
        disabled.isEnabled = false
        let withDisabled = rows([global, disabled], i)
        #expect(try requireRow(withDisabled, i.x, "global, disabled project x at A").detail == "Always on for every project")
        #expect(try requireRow(withDisabled, i.y, "disabled project x at A").detail == "Disabled \u{00B7} " + Self.lastProject)
    }

    // MARK: - P12: rows the registry does not apply

    /// P12 row half. An unsupported-transport, a reserved-name and an
    /// invalid-name server are never toggleable and their detail starts
    /// with the registry's reason, then (for a disabled one) "Disabled",
    /// then the kind part; a valid server in the same shape is toggleable.
    /// Production edit that makes this fail: drop `notAppliedReason == nil`
    /// from `canToggle`, read the reason from anything but the static
    /// `MCPServerRegistry.notAppliedReason(for:)`, or join the parts in
    /// another order.
    @Test func serversTheRegistryDoesNotApplyAreNeverToggleableAndSayWhy() throws {
        let i = try IDs()
        let u = unsupported(X.stdio("u", scope: .project(i.b), id: i.s1), "sse")
        let r = X.stdio("FlightDeck", scope: .project(i.b), id: i.s2)
        let n = X.stdio("bad name", scope: .project(i.b), id: i.s3)
        let ok = X.stdio("ok", scope: .project(i.b), id: i.s4)
        let disabledInvalid = X.stdio("also bad", scope: .projects([i.a, i.b, i.c]), isEnabled: false, id: i.s5)
        try #require(MCPServerValidation.isReservedServerName(r.name) && MCPServerValidation.isValidServerName(r.name), "premise: FlightDeck is reserved, not invalid")
        try #require(!MCPServerValidation.isValidServerName(n.name) && !MCPServerValidation.isValidServerName(disabledInvalid.name), "premise: the spaced names are invalid")
        let list = rows([u, r, n, ok, disabledInvalid], i)

        let expectations: [(UUID, String, String)] = [
            (i.s1, "unsupported", Self.newerVersion + " \u{00B7} Used by 1 other project"),
            (i.s2, "reserved", Self.reserved + " \u{00B7} Used by 1 other project"),
            (i.s3, "invalid", Self.invalid + " \u{00B7} Used by 1 other project"),
        ]
        for (id, label, detail) in expectations {
            let row = try requireRow(list, id, label)
            #expect(!row.canToggle)
            #expect(!row.isAssigned)
            #expect(row.detail == detail)
        }

        let both = try requireRow(list, i.s5, "disabled and invalid")
        #expect(both.isAssigned)
        #expect(both.otherProjectCount == 2)
        #expect(!both.canToggle)
        #expect(both.detail == "invalid name, not applied \u{00B7} Disabled \u{00B7} Also used by 2 other projects")

        let valid = try requireRow(list, i.s4, "valid")
        #expect(valid.canToggle)
        #expect(valid.detail == "Used by 1 other project")
    }

    /// P12, plan step 8 (a). The record-based static is the registry's one
    /// answer: the literal reason for each shape, unsupported before
    /// reserved, and `nil` for a valid record, equal to the instance method
    /// (checked first, as a premise, against the same literals). Production
    /// edit that makes this fail: copy the body instead of delegating and
    /// let the copies drift, check reserved before unsupported, or return a
    /// reason for a valid record.
    @Test func theStaticNotAppliedReasonIsTheRegistrysAnswerForEveryShape() throws {
        let i = try IDs()
        let u = unsupported(X.stdio("u", id: i.s1), "sse")
        let reservedAndUnsupported = unsupported(X.stdio("flightdeck", id: i.s2), "sse")
        let r = X.stdio("FlightDeck", id: i.s3)
        let n = X.stdio("bad name", id: i.s4)
        let ok = X.stdio("ok", id: i.s5)
        let cases: [(MCPServerRecord, String?)] = [
            (u, Self.newerVersion),
            (reservedAndUnsupported, Self.newerVersion),
            (r, Self.reserved),
            (n, Self.invalid),
            (ok, nil),
        ]
        let registry = MCPServerRegistry(store: FakeMCPServerStore(rows: cases.map { $0.0 }), secureStore: FakeSecureValueStore(), isReadOnly: false)
        registry.load()
        try #require(registry.servers.count == cases.count, "premise: every fixture shape loaded")
        for (record, expected) in cases {
            try #require(registry.notAppliedReason(for: record.id) == expected, "premise: the instance method gives the literal")
            #expect(MCPServerRegistry.notAppliedReason(for: record) == expected)
        }
    }

    // MARK: - U12: a corrupt row that decodes as unassigned

    /// U12 row half, pure (Amendment 1 section 1). The corrupt decode shape,
    /// `.projects([])` with `.unsupported("unreadable scope")`, is never
    /// toggleable and says why, while a valid unassigned server beside it
    /// is. Production edit that makes this fail: decide `canToggle` from the
    /// scope alone (the empty set reads as an ordinary unassigned server),
    /// or test transport after the "No projects assigned" branch and skip
    /// the reason.
    @Test func aCorruptUnassignedShapeIsNeverToggleable() throws {
        let i = try IDs()
        let corrupt = unsupported(X.stdio("bad", scope: .projects([]), id: i.x), "unreadable scope")
        let fine = X.stdio("fine", scope: .projects([]), id: i.y)
        let list = rows([fine, corrupt], i)
        #expect(list.map(\.id) == [i.x, i.y])
        let row = try requireRow(list, i.x, "corrupt")
        #expect(!row.canToggle)
        #expect(!row.isAssigned)
        #expect(row.detail.hasPrefix("This server was created by a newer version of Flightdeck"))
        #expect(row.detail == Self.newerVersion + " \u{00B7} No projects assigned")
        let ok = try requireRow(list, i.y, "valid unassigned")
        #expect(ok.canToggle)
        #expect(ok.detail == "No projects assigned")
    }

    private struct DB {
        let database: FlightdeckDatabase
        let url: URL
        let store: GRDBMCPServerStore
        let registry: MCPServerRegistry
    }

    private func lower(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func query(_ url: URL, _ sql: String) async throws -> String {
        let result = try await SQLite3CLI.run(url.path, sql)
        try #require(result.status == 0, "SQL query failed: \(result.stderr)")
        return result.stdout
    }

    private func execute(_ url: URL, _ sql: String) async throws {
        let result = try await SQLite3CLI.run(url.path, "PRAGMA foreign_keys=ON; " + sql)
        try #require(result.status == 0, "SQL fixture write failed: \(result.stderr)")
    }

    /// A fresh, fully migrated file (never migrated `upTo:` from a
    /// branch-shaped fixture, plan 1.2) with `projects` inserted as rows.
    /// Copied from `MCPServerUnassignedTests`, whose helpers are private.
    private func database(projects: [UUID]) async throws -> DB {
        let directory = TestScratch.root.appendingPathComponent("mcp-row-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("flightdeck.sqlite")
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(database.openWarning == nil && !database.isReadOnly)
        for (index, id) in projects.enumerated() {
            try await execute(url, "INSERT INTO project(id,folderPath,displayName,addedAt) VALUES('\(lower(id))','/fixture/\(lower(id))','P\(index)','2026-01-01 00:00:00.000');")
        }
        try #require(try await query(url, "SELECT count(*) FROM project;") == "\(projects.count)")
        let store = GRDBMCPServerStore(queue: database.queue)
        let registry = MCPServerRegistry(store: store, secureStore: FakeSecureValueStore(), isReadOnly: false)
        registry.load()
        return DB(database: database, url: url, store: store, registry: registry)
    }

    /// U12 row half, through the real decode (the shape `MCPServerUnassigned
    /// Tests.aCorruptRowThatDecodesAsUnassignedIsNeverWritten` builds): a
    /// global row hand-edited to carry a workstream id loads as an
    /// unreadable unassigned server, and its modal row is not toggleable,
    /// while a genuinely unassigned row from the same file is. Production
    /// edit that makes this fail: the same as the pure U12 test, reached
    /// through what `GRDBMCPServerStore` actually decodes.
    @Test func aCorruptRowDecodedFromTheDatabaseIsNeverToggleable() async throws {
        let i = try IDs()
        let d = try await database(projects: [i.a, i.b])
        let w = try #require(UUID(uuidString: "30000000-0000-0000-0000-000000000002"))
        try await execute(d.url, "INSERT INTO workstream(id,name,ordinal,isCollapsed,createdAt) VALUES('\(lower(w))','W',0,0,'2026-01-01 00:00:00.000');")
        try d.store.insert(X.stdio("bad", id: i.x))
        try d.store.insert(X.stdio("fine", scope: .projects([]), id: i.y))
        try #require(try await query(d.url, "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name='mcp_scope_shape_update';") == "1")
        try await execute(d.url, "DROP TRIGGER mcp_scope_shape_update;")
        try await execute(d.url, "UPDATE mcpServer SET workstreamId='\(lower(w))' WHERE id='\(lower(i.x))';")
        let raw = try await query(d.url, "SELECT scopeKind||'|'||transport||'|'||IFNULL(workstreamId,'NULL') FROM mcpServer WHERE id='\(lower(i.x))';")
        try #require(raw == "global|stdio|\(lower(w))", "premise: exactly the global-with-workstream corruption")
        d.registry.load()
        let decoded = try #require(d.registry.servers.first(where: { $0.id == i.x }))
        try #require(decoded.scope == .projects([]) && decoded.transport == .unsupported("unreadable scope"), "premise: the row decodes as an unreadable unassigned server")
        let valid = try #require(d.registry.servers.first(where: { $0.id == i.y }))
        try #require(valid.scope == .projects([]) && valid.transport == .stdio, "premise: the second row decodes as a valid unassigned server")

        let list = rows(d.registry.servers, i)
        let row = try requireRow(list, i.x, "decoded corrupt")
        #expect(!row.canToggle)
        #expect(!row.isAssigned)
        #expect(row.detail.hasPrefix("This server was created by a newer version of Flightdeck"))
        let ok = try requireRow(list, i.y, "decoded valid unassigned")
        #expect(ok.canToggle)
        #expect(ok.detail == "No projects assigned")
    }

    // MARK: - Ordering, counts, read-only

    /// Plan step 9's order (kind: global, projects, workstream; then name;
    /// then `id.uuidString`) and its count phrases. The global is named "z"
    /// and the workstream "a" so a name-first sort fails; the two "dup"
    /// servers are passed higher id first so an input-order sort fails.
    /// Production edit that makes this fail: sort by name before kind, drop
    /// the id tie-break, count A itself among the "other" projects, or
    /// confuse "Also used by" (assigned) with "Used by" (unassigned).
    @Test func rowsSortByKindThenNameThenIDAndCountOtherProjects() throws {
        let i = try IDs()
        let w = WorkstreamID(i.w)
        let servers = [
            X.stdio("a", scope: .workstream(w), id: i.s1),
            X.stdio("m", scope: .projects([i.a, i.b, i.c]), id: i.s3),
            X.stdio("dup", scope: .project(i.b), id: i.s6),
            X.stdio("z", id: i.s2),
            X.stdio("e", scope: .projects([i.a, i.b]), id: i.s7),
            X.stdio("b", scope: .projects([i.b, i.c]), id: i.s4),
            X.stdio("dup", scope: .project(i.c), id: i.s5),
        ]
        try #require(i.s5.uuidString < i.s6.uuidString, "premise: the lower dup id sorts first")
        let list = rows(servers, i, names: [w: "W"])
        #expect(list.map(\.name) == ["z", "b", "dup", "dup", "e", "m", "a"])
        #expect(list.map(\.id) == [i.s2, i.s4, i.s5, i.s6, i.s7, i.s3, i.s1])
        #expect(list.map(\.isAssigned) == [false, false, false, false, true, true, false])
        #expect(list.map(\.otherProjectCount) == [0, 2, 1, 1, 1, 2, 0])
        #expect(list.map(\.canToggle) == [false, true, true, true, true, true, false])
        #expect(list.map(\.detail) == [
            "Always on for every project",
            "Used by 2 other projects",
            "Used by 1 other project",
            "Used by 1 other project",
            "Also used by 1 other project",
            "Also used by 2 other projects",
            "Workstream: W. Edit it in Settings > MCP Servers.",
        ])
    }

    /// P15 row half. A read-only registry turns every checkbox off and
    /// changes no detail. The writable run of the same list is the permit
    /// (its project rows toggle). Production edit that makes this fail:
    /// ignore `isReadOnly` for any row kind, or let it rewrite a detail.
    @Test func readOnlyDisablesEveryCheckboxAndChangesNoDetail() throws {
        let i = try IDs()
        let servers = [
            X.stdio("g", id: i.s1),
            X.stdio("p", scope: .project(i.a), id: i.s2),
            X.stdio("q", scope: .projects([]), id: i.s3),
            X.stdio("r", scope: .project(i.b), id: i.s4),
        ]
        let writable = rows(servers, i)
        #expect(writable.map(\.canToggle) == [false, true, true, true])
        let readOnly = rows(servers, i, readOnly: true)
        #expect(readOnly.map(\.id) == [i.s1, i.s2, i.s3, i.s4])
        #expect(readOnly.map(\.canToggle) == [false, false, false, false])
        #expect(readOnly.map(\.detail) == [
            "Always on for every project",
            Self.lastProject,
            "No projects assigned",
            "Used by 1 other project",
        ])
    }
}
