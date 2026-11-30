import Foundation
import Testing
@testable import KlassTerm

/// Project Settings Modal, batch B1 (plan rows P7-P18, P20, P22, P23, P25,
/// as amended by Plan Amendment 1: P9 now saves an empty set, P13's detail
/// copy moves to B2). Every test drives
/// `MCPServerRegistry.setProjectAssignment(serverID:projectID:assigned:)`,
/// the modal's membership verb, through the real registry over either the
/// behaving `FakeMCPServerStore` or a real GRDB file.
///
/// Test-first checkpoint: the verb returns
/// `.saveFailed("STUB_PROJECT_ASSIGNMENT")` and
/// `MCPServerValidation.wouldConflict` returns `false`, so every test here
/// is predicted red on an assertion naming one of those values.
@MainActor
@Suite("MCP project assignment verb (Project Settings Modal B1)")
struct MCPServerProjectAssignmentTests {
    private typealias X = MCPFixture
    private typealias F = PerWindowWorkspaceFixture

    private struct IDs {
        let a: UUID, b: UUID, c: UUID, x: UUID, y: UUID, z: UUID, secureEntry: UUID, plainEntry: UUID
        init() throws {
            a = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000A"))
            b = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000B"))
            c = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000C"))
            x = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000F1"))
            y = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000F2"))
            z = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000F3"))
            secureEntry = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000E1"))
            plainEntry = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000E2"))
        }
    }

    private struct Rig {
        let registry: MCPServerRegistry
        let store: FakeMCPServerStore
        let secure: FakeSecureValueStore
        let log: EnvironmentStoreEventLog
    }

    /// One shared event log for the store and the secure store, so a test
    /// can assert that a membership change logged exactly one store write
    /// and no Keychain operation at all.
    private func rig(_ rows: [MCPServerRecord], readOnly: Bool = false) -> Rig {
        let log = EnvironmentStoreEventLog()
        let secure = FakeSecureValueStore(eventLog: log)
        let store = FakeMCPServerStore(rows: rows, eventLog: log)
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: readOnly)
        registry.load()
        return Rig(registry: registry, store: store, secure: secure, log: log)
    }

    /// A stdio server carrying one secure and one plain entry with fixed
    /// ids, so any rewrite of entries or secrets is visible.
    private func server(_ i: IDs, name: String = "x", scope: MCPServerScope, id: UUID? = nil, isEnabled: Bool = true) -> MCPServerRecord {
        X.stdio(
            name,
            scope: scope,
            environment: [
                X.secure(.environment, "TOKEN", valueBytes: 7, ordinal: 0, id: i.secureEntry),
                X.plain(.environment, "PLAIN", "literal", ordinal: 1, id: i.plainEntry)
            ],
            isEnabled: isEnabled,
            id: id ?? i.x
        )
    }

    private func requireSaved(_ outcome: MCPServerMutationOutcome, _ label: String) throws -> MCPServerRecord {
        if case .saved(let record) = outcome { return record }
        Issue.record("\(label): expected .saved, got \(String(describing: outcome))")
        return try #require(nil as MCPServerRecord?)
    }

    /// Everything but `scope` and `updatedAt` equals the fixture record,
    /// and the entry ids are the fixture's literal ids.
    private func expectOnlyScopeChanged(_ after: MCPServerRecord, from before: MCPServerRecord, to scope: MCPServerScope, _ i: IDs) {
        var expected = before
        expected.scope = scope
        expected.updatedAt = after.updatedAt
        #expect(after == expected)
        #expect(after.scope == scope)
        #expect(after.id == before.id)
        #expect(after.environment.map(\.id) == [i.secureEntry, i.plainEntry])
    }

    // MARK: - P7, P8, P9: membership only

    /// P7, SP2, SP5. Production edit that makes this fail: route the verb
    /// through `update(id:draft:)` (rewrites the secure entry or tombstones
    /// it), rebuild entries with fresh UUIDs, or replace the set with `{A}`
    /// instead of inserting A.
    @Test func checkingAProjectAddsItAndTouchesNothingElse() throws {
        let i = try IDs()
        var before = server(i, scope: .project(i.b))
        // An old fixed timestamp proves a change advances updatedAt without
        // relying on clock resolution or comparing against the current time.
        before.updatedAt = Date(timeIntervalSince1970: 1)
        let r = rig([before])
        try #require(r.registry.servers == [before] && r.store.updateCount == 0 && r.log.events.isEmpty)
        let after = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true), "check A")
        expectOnlyScopeChanged(after, from: before, to: .projects([i.a, i.b]), i)
        #expect(after.updatedAt > before.updatedAt)
        #expect(r.store.updateCount == 1)
        #expect(r.store.tombstonedAccountsPerCall == [[]])
        #expect(r.store.checkpointRequests == [false])
        #expect(r.log.events == ["store.update"])
        #expect(r.secure.writeCount == 0 && r.secure.deleteCount == 0 && r.secure.reads.isEmpty)
        #expect(r.store.row(id: i.x) == after)
        #expect(r.registry.servers == [after])
    }

    /// P8, SP2, SP5. Production edit that makes this fail: remove every
    /// project instead of A, write secrets, or re-ID the entries.
    @Test func uncheckingOneOfTwoProjectsLeavesTheOther() throws {
        let i = try IDs()
        let before = server(i, scope: .projects([i.a, i.b]))
        let r = rig([before])
        try #require(r.registry.servers == [before])
        let after = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: false), "uncheck A")
        expectOnlyScopeChanged(after, from: before, to: .projects([i.b]), i)
        #expect(r.store.updateCount == 1 && r.store.deleteCount == 0)
        #expect(r.store.tombstonedAccountsPerCall == [[]])
        #expect(r.log.events == ["store.update"])
        #expect(r.secure.writeCount == 0 && r.secure.deleteCount == 0)
        #expect(r.registry.servers == [after])
    }

    /// P9 as amended (Amendment 1 D1, SP12): unchecking the last project
    /// saves `.projects([])` (an unassigned server), never deletes and never
    /// tombstones. Production edit that makes this fail: refuse an empty
    /// result (an empty set must save, not be rejected), or call
    /// `remove(id:)` when the result is empty.
    @Test func uncheckingTheLastProjectSavesAnUnassignedServer() throws {
        let i = try IDs()
        let before = server(i, scope: .project(i.a))
        let r = rig([before])
        try #require(r.registry.servers == [before] && r.store.deleteCount == 0)
        let after = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: false), "uncheck last")
        expectOnlyScopeChanged(after, from: before, to: .projects([]), i)
        #expect(after.name == "x" && after.isEnabled)
        #expect(r.store.updateCount == 1)
        #expect(r.store.deleteCount == 0)
        #expect(r.store.tombstonedAccountsPerCall == [[]])
        #expect(r.log.events == ["store.update"])
        #expect(r.secure.writeCount == 0 && r.secure.deleteCount == 0)
        #expect(r.registry.servers.map(\.id) == [i.x])
        #expect(r.store.row(id: i.x)?.scope == .projects([]))
    }

    // MARK: - P10: one name per project (SP4, Swift layer)

    /// P10, SP4 Swift layer. Production edit that makes this fail: drop
    /// the `wouldConflict` call from the verb (X is stored with A, giving A
    /// two servers named x), or skip disabled servers in the gate. The
    /// permits prove the refusal is name-and-project specific.
    @Test func checkingANameAlreadyAtThatProjectRefusesAndOtherChecksPermit() throws {
        let i = try IDs()
        let x = server(i, scope: .project(i.b))
        let y = X.stdio("x", scope: .project(i.a), isEnabled: false, id: i.y)
        let other = X.stdio("other", scope: .project(i.b), id: i.z)
        let r = rig([x, y, other])
        try #require(r.registry.servers.count == 3 && !y.isEnabled && y.scope == .project(i.a))
        #expect(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true) == .refused(.duplicateNameInScope))
        #expect(r.registry.servers.first(where: { $0.id == i.x }) == x)
        #expect(r.store.row(id: i.x) == x)
        #expect(r.store.updateCount == 0)
        let widened = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.c, assigned: true), "same name, free project")
        #expect(widened.scope == .projects([i.b, i.c]))
        let differentName = try requireSaved(r.registry.setProjectAssignment(serverID: i.z, projectID: i.a, assigned: true), "different name at A")
        #expect(differentName.scope == .projects([i.a, i.b]))
        #expect(r.store.updateCount == 2)
    }

    /// SP4's shared gate, which the verb and the modal's row model both
    /// call. Production edit that makes this fail: compare scopes for
    /// equality instead of overlap, skip disabled records, or forget to
    /// exclude the server itself.
    @Test func wouldConflictIsTrueOnlyForAnotherSameNamedServerAtThatProject() throws {
        let i = try IDs()
        let atA = X.stdio("x", scope: .projects([i.a, i.c]), id: i.y)
        var disabledAtA = atA
        disabledAtA.isEnabled = false
        try #require(atA.scope.conflicts(with: .project(i.a)) && !disabledAtA.isEnabled)
        #expect(MCPServerValidation.wouldConflict(serverID: i.x, name: "x", addingProject: i.a, in: [atA]))
        #expect(MCPServerValidation.wouldConflict(serverID: i.x, name: "x", addingProject: i.a, in: [disabledAtA]))
        #expect(!MCPServerValidation.wouldConflict(serverID: i.y, name: "x", addingProject: i.a, in: [atA]), "a server never conflicts with itself")
        #expect(!MCPServerValidation.wouldConflict(serverID: i.x, name: "z", addingProject: i.a, in: [atA]))
        #expect(!MCPServerValidation.wouldConflict(serverID: i.x, name: "x", addingProject: i.b, in: [atA]))
        #expect(!MCPServerValidation.wouldConflict(serverID: i.x, name: "x", addingProject: i.a, in: [X.stdio("x", id: i.y)]), "global is a different scope")
        #expect(!MCPServerValidation.wouldConflict(serverID: i.x, name: "x", addingProject: i.a, in: [X.stdio("x", scope: .workstream(WorkstreamID()), id: i.y)]))
        #expect(!MCPServerValidation.wouldConflict(serverID: i.x, name: "x", addingProject: i.a, in: [X.stdio("x", scope: .projects([]), id: i.y)]), "an unassigned server applies nowhere")
        #expect(!MCPServerValidation.wouldConflict(serverID: i.x, name: "x", addingProject: i.a, in: []))
    }

    // MARK: - P11, P12: refusals before any scope arithmetic

    /// P11. Production edit that makes this fail: let the verb turn a
    /// global or workstream server into a project set (or write it), or
    /// return any other refusal for it. The permit proves the verb is not
    /// inert for a project-scoped server.
    @Test func globalAndWorkstreamServersAreNotProjectScoped() throws {
        let i = try IDs()
        let global = X.stdio("g", id: i.x)
        let workstream = X.stdio("w", scope: .workstream(WorkstreamID()), id: i.y)
        let project = X.stdio("p", scope: .project(i.b), id: i.z)
        let r = rig([global, workstream, project])
        try #require(r.registry.servers == [global, workstream, project])
        for id in [i.x, i.y] {
            for assigned in [true, false] {
                #expect(r.registry.setProjectAssignment(serverID: id, projectID: i.a, assigned: assigned) == .refused(.notProjectScoped))
            }
        }
        #expect(r.store.updateCount == 0)
        #expect(Array(r.registry.servers.prefix(2)) == [global, workstream])
        let permitted = try requireSaved(r.registry.setProjectAssignment(serverID: i.z, projectID: i.a, assigned: true), "project-scoped permit")
        #expect(permitted.scope == .projects([i.a, i.b]))
    }

    /// P12 and the plan step 8 order (transport, then reserved name, then
    /// invalid name, then scope kind). Production edit that makes this
    /// fail: drop any one guard (the row is written), or check scope kind
    /// first (the global variants answer `.notProjectScoped`).
    @Test func notAppliedRowsRefuseInTheVerbsOrderAndAValidRowPermits() throws {
        let i = try IDs()
        func record(_ name: String, _ transport: MCPTransport, _ scope: MCPServerScope) -> MCPServerRecord {
            MCPServerRecord(
                id: UUID(), scope: scope, name: name, transport: transport, isEnabled: true,
                command: "/bin/echo", arguments: [], url: nil, environment: [], headers: [],
                createdAt: X.date, updatedAt: X.date
            )
        }
        let cases: [(MCPServerRecord, MCPServerValidationError)] = [
            (record("u", .unsupported("future"), .project(i.b)), .unsupportedTransport),
            (record("KlassTerm", .stdio, .project(i.b)), .reservedName),
            (record("bad name", .stdio, .project(i.b)), .invalidName),
            (record("klassterm", .unsupported("future"), .global), .unsupportedTransport),
            (record("klassterm", .stdio, .global), .reservedName),
            (record("bad name", .stdio, .global), .invalidName)
        ]
        let valid = record("ok", .stdio, .project(i.b))
        let r = rig(cases.map { $0.0 } + [valid])
        try #require(r.registry.servers.count == 7)
        for (row, expected) in cases {
            for assigned in [true, false] {
                let projectID = assigned ? i.a : i.b
                #expect(r.registry.setProjectAssignment(serverID: row.id, projectID: projectID, assigned: assigned) == .refused(expected), "\(row.name)")
            }
            #expect(r.store.row(id: row.id) == row)
        }
        #expect(r.store.updateCount == 0)
        let permitted = try requireSaved(r.registry.setProjectAssignment(serverID: valid.id, projectID: i.a, assigned: true), "valid row")
        #expect(permitted.scope == .projects([i.a, i.b]))
    }

    // MARK: - P13, P14

    /// P13 verb half. Production edit that makes this fail: treat an
    /// unassigned server as not project-scoped, or restore some earlier set.
    @Test func checkingAnUnassignedServerAssignsExactlyThatProject() throws {
        let i = try IDs()
        let before = server(i, scope: .projects([]))
        let r = rig([before])
        try #require(r.registry.servers == [before])
        let after = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true), "check A")
        expectOnlyScopeChanged(after, from: before, to: .projects([i.a]), i)
        #expect(r.store.updateCount == 1 && r.log.events == ["store.update"])
    }

    /// P14. Production edit that makes this fail: write even when the set
    /// is unchanged (a double click, or Settings already assigned it), or
    /// refuse a no-op. The last call proves the same registry still writes
    /// a real change.
    @Test func aNoOpChangeSavesTheCurrentRecordWithoutWriting() throws {
        let i = try IDs()
        let before = server(i, scope: .projects([i.a, i.b]))
        let r = rig([before])
        try #require(r.registry.servers == [before])
        #expect(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true) == .saved(before))
        #expect(r.registry.setProjectAssignment(serverID: i.x, projectID: i.c, assigned: false) == .saved(before))
        #expect(r.store.updateCount == 0 && r.log.events.isEmpty)
        #expect(r.registry.servers == [before])
        let changed = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.c, assigned: true), "real change")
        #expect(changed.scope == .projects([i.a, i.b, i.c]))
        #expect(r.store.updateCount == 1)
    }

    // MARK: - P15, P16: failures that write nothing

    /// P15 verb half, SP6. Production edit that makes this fail: remove the
    /// verb's read-only guard, or check existence first (the load-failed
    /// registry holds no servers, so it would answer "no longer exists").
    @Test func readOnlyAndLoadFailedRegistriesRefuseWithTheReadOnlyMessage() throws {
        let i = try IDs()
        let before = server(i, scope: .project(i.a))
        let readOnly = rig([before], readOnly: true)
        try #require(readOnly.registry.isReadOnly && readOnly.registry.servers == [before])
        for assigned in [true, false] {
            let projectID = assigned ? i.b : i.a
            #expect(readOnly.registry.setProjectAssignment(serverID: i.x, projectID: projectID, assigned: assigned) == .saveFailed("MCP server settings are read-only."))
        }
        #expect(readOnly.store.updateCount == 0 && readOnly.registry.servers == [before])

        let failingStore = FakeMCPServerStore(rows: [before])
        failingStore.loadError = FakeEnvironmentStoreError(operation: "loadAll")
        let failed = MCPServerRegistry(store: failingStore, secureStore: FakeSecureValueStore(), isReadOnly: false)
        failed.load()
        try #require(failed.isReadOnly && failed.loadFailure != nil && failed.servers.isEmpty)
        #expect(failed.setProjectAssignment(serverID: i.x, projectID: i.b, assigned: true) == .saveFailed("MCP server settings are read-only."))
        #expect(failingStore.updateCount == 0)

        let writable = rig([before])
        let permitted = try requireSaved(writable.registry.setProjectAssignment(serverID: i.x, projectID: i.b, assigned: true), "writable twin")
        #expect(permitted.scope == .projects([i.a, i.b]))
    }

    /// P16. Production edit that makes this fail: act on a cached record
    /// after Settings deleted it (re-inserting or updating a gone row), or
    /// answer any other message. The neighbour proves the verb still works.
    @Test func aServerDeletedInSettingsRefusesAsNoLongerExisting() throws {
        let i = try IDs()
        let doomed = server(i, scope: .project(i.a))
        let neighbour = X.stdio("n", scope: .project(i.a), id: i.y)
        let r = rig([doomed, neighbour])
        #expect(r.registry.remove(id: i.x) == .saved(doomed))
        try #require(r.registry.servers == [neighbour] && r.store.deleteCount == 1)
        #expect(r.registry.setProjectAssignment(serverID: i.x, projectID: i.b, assigned: true) == .saveFailed("this server no longer exists"))
        #expect(r.store.updateCount == 0 && r.registry.servers == [neighbour])
        let permitted = try requireSaved(r.registry.setProjectAssignment(serverID: i.y, projectID: i.b, assigned: true), "neighbour")
        #expect(permitted.scope == .projects([i.a, i.b]))
    }

    // MARK: - P18, P25: the Settings editor alongside the modal

    private func projectRegistry(_ i: IDs) -> ProjectRegistry {
        let records = [
            ProjectRecord(id: i.a, folderPath: "/fixture/a", displayName: "Alpha"),
            ProjectRecord(id: i.b, folderPath: "/fixture/b", displayName: "Beta"),
            ProjectRecord(id: i.c, folderPath: "/fixture/c", displayName: "Gamma")
        ]
        let projects = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: records)))
        projects.load()
        return projects
    }

    private func settingsModel(_ r: Rig, _ projects: ProjectRegistry) -> MCPServerSettingsModel {
        let workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
        workstreams.load()
        return MCPServerSettingsModel(registry: r.registry, projects: projects, workstreams: workstreams, affectedRunningPaneIDs: { _, _ in [] })
    }

    /// P18, SP8 (fixture 6.1). The Settings editor opened on X `{B}`; the
    /// modal adds A; the editor's save must stay open and leave `{A,B}`;
    /// a reopened editor saves `{A,B,C}`. Production edit that makes this
    /// fail: remove the editor's `current == baseline` guard (the stale
    /// `{B}` overwrites the modal's A), or have the verb bypass the
    /// registry's in-memory record.
    @Test func aSettingsEditorOpenAcrossAModalCheckMustReopen() throws {
        let i = try IDs()
        let r = rig([X.stdio("x", scope: .project(i.b), id: i.x)])
        let settings = settingsModel(r, projectRegistry(i))
        settings.presentEdit(id: i.x)
        let editor = try #require(settings.editor)
        try #require(editor.draft.scope == .projects([i.b]) && editor.selectedProjectIDs == [i.b])
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true), "modal check A")
        try #require(r.registry.servers.first?.scope == .projects([i.a, i.b]))
        settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(settings.editor === editor)
        #expect(editor.saveMessage == "This server was changed while the editor was open. Cancel and reopen it to edit the current settings.")
        #expect(r.registry.servers.first?.scope == .projects([i.a, i.b]))
        #expect(r.store.row(id: i.x)?.scope == .projects([i.a, i.b]))
        settings.dismissEditor(ifCurrentIs: editor.presentationID)
        settings.presentEdit(id: i.x)
        let reopened = try #require(settings.editor)
        try #require(reopened !== editor && reopened.selectedProjectIDs == [i.a, i.b])
        reopened.setProjectSelected(i.c, true)
        settings.saveEditor(ifCurrentIs: reopened.presentationID)
        #expect(settings.editor == nil)
        #expect(r.registry.servers.first?.scope == .projects([i.a, i.b, i.c]))
    }

    /// P25 (branch R3 through the new writer). Renaming A while the
    /// Settings editor lists it keeps membership keyed by UUID, and a
    /// modal check afterwards still targets the renamed project. Production
    /// edit that makes this fail: key membership or the verb by project
    /// name, or snapshot project labels in the Settings model.
    @Test func renamingAProjectKeepsMembershipKeyedByIDAcrossBothEditors() throws {
        let i = try IDs()
        let projects = projectRegistry(i)
        let r = rig([X.stdio("x", scope: .project(i.a), id: i.x)])
        let settings = settingsModel(r, projects)
        settings.presentEdit(id: i.x)
        let editor = try #require(settings.editor)
        try #require(editor.selectedProjectIDs == [i.a])
        try #require(settings.projectChoices(including: editor.selectedProjectIDs).map(\.name) == ["Alpha", "Beta", "Gamma"])
        _ = projects.rename(id: i.a, to: "Core")
        try #require(projects.projects.first(where: { $0.id == i.a })?.displayName == "Core")
        #expect(settings.projectChoices(including: editor.selectedProjectIDs).map(\.name) == ["Beta", "Core", "Gamma"])
        #expect(editor.selectedProjectIDs == [i.a])
        #expect(r.registry.servers.first?.scope == .project(i.a))
        let after = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.b, assigned: true), "modal check B after rename")
        #expect(after.scope == .projects([i.a, i.b]))
        #expect(settings.rows.first?.tags == ["stdio", "Projects: Beta, Core"])
    }

    // MARK: - P23: the combined byte cap

    /// P23 (two guarded values combining to exactly the cap). Each server's
    /// two arguments contribute 32768 + 32702 + 66 framing bytes = 65536
    /// (the arithmetic `MCPServerMultiProjectTests` pins for names `s1` and
    /// `s2`); two make 131072. Assigning both to A is permitted, the
    /// save-time measure does not move, and A's spawn fits. The neighbour,
    /// one byte more, is refused at Settings save time (characterization of
    /// the existing guard). Production edit that makes this fail: count
    /// project memberships in the byte budget, or re-measure with the
    /// assigned project's servers doubled.
    @Test func assigningTwoServersThatMeetTheCapExactlyIsPermitted() throws {
        let i = try IDs()
        let first = String(repeating: "a", count: 32_768)
        let second = String(repeating: "b", count: 32_702)
        try #require(first.utf8.count == 32_768 && second.utf8.count == 32_702)
        let s1 = X.stdio("s1", scope: .project(i.b), arguments: [first, second], id: i.x)
        let s2 = X.stdio("s2", scope: .project(i.b), arguments: [first, second], id: i.y)
        try #require(MCPServerValidation.saveTimeBytes([s1]) == 65_536)
        let r = rig([s1, s2])
        try #require(MCPServerValidation.saveTimeBytes(r.registry.servers) == 131_072)
        let empty = r.registry.resolveForSpawn(projectID: i.a, workstreamID: nil, describeScope: { _ in "Alpha" })
        try #require(empty == .success(.empty), "premise: A has no servers before the checks")
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.x, projectID: i.a, assigned: true), "check s1")
        _ = try requireSaved(r.registry.setProjectAssignment(serverID: i.y, projectID: i.a, assigned: true), "check s2")
        #expect(MCPServerValidation.saveTimeBytes(r.registry.servers) == 131_072)
        let spawn = r.registry.resolveForSpawn(projectID: i.a, workstreamID: nil, describeScope: { _ in "Alpha" })
        guard case .success(let inputs) = spawn else {
            Issue.record("A spawn at exactly the cap must succeed, got \(String(describing: spawn))")
            return
        }
        #expect(inputs.servers.map(\.name) == ["s1", "s2"])
        let measured = MCPLaunchConfig.spawnBytes(codexArguments: MCPLaunchConfig.codexArguments(inputs.servers), secretEntries: inputs.secretEntries)
        #expect(measured <= 131_072)

        let neighbour = rig([s1])
        #expect(neighbour.registry.add(X.stdioDraft("s2", scope: .project(i.a), arguments: [first, second + "b"])) == .refused(.totalTooLarge(limit: 131_072, measured: 131_073)))
    }

    // MARK: - P22: the next pane in the project

    private func makeWorkspace(projects: [ProjectRecord], mcpStore: FakeMCPServerStore) throws -> PaneWorkspace {
        try PaneWorkspace(
            registryStore: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects)),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            environmentStore: FakeEnvironmentVariableStore(),
            secureValueStore: FakeSecureValueStore(),
            mcpServerStore: mcpStore,
            mcpSecureValueStore: FakeSecureValueStore(),
            codexConfigReader: { _ in nil },
            mcpHomeDirectory: nil
        )
    }

    /// Name to command from the `--mcp-config` file, as
    /// `MCPServerWorkspaceWiringTests.mcpCommands` decodes it; `nil` when
    /// the request has no such flag.
    private func mcpCommands(_ request: ChildSpawnRequest) throws -> [String: String]? {
        guard let flag = request.arguments.firstIndex(of: "--mcp-config") else { return nil }
        let path = try #require(request.arguments.dropFirst(flag + 1).first, "--mcp-config has no path")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
        let servers = try #require((object as? [String: Any])?["mcpServers"] as? [String: Any], "no mcpServers object")
        var result: [String: String] = [:]
        for (name, value) in servers {
            result[name] = (value as? [String: Any])?["command"] as? String ?? "?"
        }
        return result
    }

    private func carriesX(_ request: ChildSpawnRequest, cli: CLIKind) throws -> Bool {
        if cli == .claude { return try mcpCommands(request)?["x"] == "/x" }
        return request.arguments.contains(#"mcp_servers.x={command="/x",enabled=true}"#)
    }

    /// P22. A pane opened in A after the modal checks X for A carries X in
    /// both CLIs' argv; a pane opened in A before the check did not, and
    /// B keeps it. Production edit that makes this fail: have the verb
    /// write the store but not the registry's in-memory `servers` (the
    /// spawn resolves from memory), or replace B with A.
    @Test(arguments: [CLIKind.claude, CLIKind.codex]) func aCheckedServerReachesTheNextPaneInThatProject(cli: CLIKind) throws {
        let a = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Alpha")
        let b = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Beta")
        let serverID = try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000F1"))
        let store = FakeMCPServerStore(rows: [X.stdio("x", scope: .project(b.id), command: "/x", id: serverID)])
        let workspace = try makeWorkspace(projects: [a, b], mcpStore: store)
        workspace.loadPersistedState()
        let w = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [w])
        func spawnRequest(in project: ProjectRecord) throws -> ChildSpawnRequest {
            let pane = workspace.openPane(projectID: project.id, folderPath: project.folderPath, displayName: "P",
                                          workstreamID: w, cli: cli, select: false, mcpSelection: .inherited)
            try #require(pane.projectID == project.id && pane.cli == cli)
            return try #require(try F.port(for: pane).startedRequests.first, "the pane must spawn")
        }
        try #require(try !carriesX(spawnRequest(in: a), cli: cli), "premise: A has no x before the check")
        try #require(try carriesX(spawnRequest(in: b), cli: cli), "premise: the fixture's x reaches a spawn")
        _ = try requireSaved(workspace.mcpServers.setProjectAssignment(serverID: serverID, projectID: a.id, assigned: true), "check A")
        #expect(try carriesX(spawnRequest(in: a), cli: cli))
        #expect(try carriesX(spawnRequest(in: b), cli: cli))
    }

    // MARK: - P17, P20: real database

    private struct DB {
        let database: KlassTermDatabase
        let url: URL
        let store: GRDBMCPServerStore
        let registry: MCPServerRegistry
        let secure: FakeSecureValueStore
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

    /// A fresh, fully migrated database file (never a branch-shaped fixture
    /// migrated `upTo:`, plan 1.2) with `projects` inserted as rows.
    private func database(projects: [UUID]) async throws -> DB {
        let directory = TestScratch.root.appendingPathComponent("mcp-assignment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("klassterm.sqlite")
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(database.openWarning == nil && !database.isReadOnly)
        try #require(try await query(url, "SELECT count(*) FROM grdb_migrations WHERE identifier='v14_mcp_server_projects';") == "1")
        for (index, id) in projects.enumerated() {
            try await execute(url, "INSERT INTO project(id,folderPath,displayName,addedAt) VALUES('\(lower(id))','/fixture/\(lower(id))','P\(index)','2026-01-01 00:00:00.000');")
        }
        try #require(try await query(url, "SELECT count(*) FROM project;") == "\(projects.count)")
        let store = GRDBMCPServerStore(queue: database.queue)
        let secure = FakeSecureValueStore()
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()
        return DB(database: database, url: url, store: store, registry: registry, secure: secure)
    }

    /// P17. A membership insert that fails rolls back the whole update:
    /// memory, disk, and the old membership survive; the retry saves.
    /// Production edit that makes this fail: assign `servers[index]` before
    /// (or regardless of) the store write, or swallow the store error.
    @Test func aFailedMembershipInsertLeavesMemoryAndDiskUnchangedThenRetrySaves() async throws {
        let i = try IDs()
        let d = try await database(projects: [i.a, i.b])
        let before = try requireSaved(d.registry.add(X.stdioDraft("x", scope: .project(i.b))), "setup")
        let durable = try #require(try d.store.loadAll().first(where: { $0.id == before.id }))
        try await execute(d.url, "CREATE TRIGGER fixture_refuse_membership BEFORE INSERT ON mcpServerProject BEGIN SELECT RAISE(ABORT,'fixture membership denied'); END;")
        try #require(try await query(d.url, "SELECT count(*) FROM sqlite_master WHERE name='fixture_refuse_membership';") == "1")
        #expect(d.registry.setProjectAssignment(serverID: before.id, projectID: i.a, assigned: true) == .saveFailed("could not save the server"))
        #expect(d.registry.servers == [before])
        #expect(try d.store.loadAll() == [durable])
        #expect(try await query(d.url, "SELECT projectId FROM mcpServerProject;") == lower(i.b))
        try await execute(d.url, "DROP TRIGGER fixture_refuse_membership;")
        let after = try requireSaved(d.registry.setProjectAssignment(serverID: before.id, projectID: i.a, assigned: true), "retry")
        #expect(after.scope == .projects([i.a, i.b]))
        #expect(try await query(d.url, "SELECT projectId FROM mcpServerProject ORDER BY projectId;") == "\(lower(i.a))\n\(lower(i.b))")
    }

    /// P20, SP4 SQL layer (fixture 6.3). A stale registry's Swift gate
    /// passes, the SQL trigger refuses the overlap, nothing changes; the
    /// same stale writer may still add a project with no same-named server.
    /// Production edit that makes this fail: drop the overlap `SELECT` from
    /// `mcp_assignment_insert` (solo), or assign memory before the write.
    @Test func aStaleRegistryCannotCommitAnOverlapAnotherWriterAlreadySaved() async throws {
        let i = try IDs()
        let d = try await database(projects: [i.a, i.b, i.c])
        let x = try requireSaved(d.registry.add(X.stdioDraft("x", scope: .project(i.b))), "setup X")
        let stale = MCPServerRegistry(store: GRDBMCPServerStore(queue: d.database.queue), secureStore: d.secure, isReadOnly: false)
        stale.load()
        try #require(stale.servers.map(\.id) == [x.id])
        let staleX = try #require(stale.servers.first)
        let y = try requireSaved(d.registry.add(X.stdioDraft("x", scope: .project(i.a))), "winner Y")
        try #require(!stale.servers.contains(where: { $0.id == y.id }))
        try #require(try await query(d.url, "SELECT count(*) FROM mcpServerProject WHERE projectId='\(lower(i.a))';") == "1")
        #expect(stale.setProjectAssignment(serverID: x.id, projectID: i.a, assigned: true) == .saveFailed("could not save the server"))
        #expect(stale.servers == [staleX])
        #expect(try await query(d.url, "SELECT count(*) FROM mcpServerProject WHERE projectId='\(lower(i.a))';") == "1")
        let fresh = try d.store.loadAll()
        #expect(fresh.filter { $0.name == "x" && $0.scope.conflicts(with: .project(i.a)) }.map(\.id) == [y.id])
        let widened = try requireSaved(stale.setProjectAssignment(serverID: x.id, projectID: i.c, assigned: true), "stale writer, free project")
        #expect(widened.scope == .projects([i.b, i.c]))
    }
}
