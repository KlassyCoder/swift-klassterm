import Foundation
import Testing
@testable import KlassTerm

/// Multi-project recovery rows R3, R8-R14, R18-R20 and the model part of R23.
/// Test-first checkpoint: STUB_MCP_MULTI_PROJECT and inert selectors are unfinished.
@MainActor
@Suite("MCP multi-project assignments")
struct MCPServerMultiProjectTests {
    private typealias X = MCPFixture

    private struct IDs {
        let a: UUID, b: UUID, c: UUID, d: UUID, server: UUID, global: UUID, entry: UUID
        init() throws {
            a = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
            b = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
            c = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
            d = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000004"))
            server = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000010"))
            global = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000011"))
            entry = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000020"))
        }
        var live: Set<UUID> { [a, b, c, d] }
    }

    private func registry(_ rows: [MCPServerRecord], secure suppliedSecure: FakeSecureValueStore? = nil) -> (MCPServerRegistry, FakeMCPServerStore) {
        let secure = suppliedSecure ?? FakeSecureValueStore()
        let store = FakeMCPServerStore(rows: rows)
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()
        return (registry, store)
    }
    private func saved(_ outcome: MCPServerMutationOutcome) -> MCPServerRecord? {
        if case .saved(let row) = outcome { return row }
        return nil
    }
    private func inputs(_ registry: MCPServerRegistry, _ project: UUID?) -> Result<MCPSpawnInputs, MCPServerSpawnFailure> {
        registry.resolveForSpawn(projectID: project, workstreamID: nil, describeScope: { _ in "projects Alpha, Beta" })
    }
    private func success(_ result: Result<MCPSpawnInputs, MCPServerSpawnFailure>) throws -> MCPSpawnInputs {
        if case .success(let value) = result { return value }
        Issue.record("Expected successful spawn inputs")
        return try #require(nil as MCPSpawnInputs?)
    }
    private func validate(_ draft: MCPServerDraft, ids: IDs, existing: [MCPServerRecord] = [], editing: UUID? = nil) -> MCPServerValidationError? {
        MCPServerValidation.validate(draft, editingID: editing, existing: existing, liveProjectIDs: ids.live, liveWorkstreamIDs: [])
    }

    /// A3-R3. Mutation A3-M9/M10: cache labels, drop an unhosted registry
    /// workstream, discard the missing selection, or auto-replace its scope.
    @Test func sharedWorkstreamChoicesStayLiveAndKeepDeletedSelectionRepairable() throws {
        let w = WorkstreamRegistry(store: FakeWorkstreamStore())
        w.load()
        let first = try #require(w.createWorkstream(name: "Alpha"))
        let second = try #require(w.createWorkstream(name: "Alpha"))
        try #require(w.workstreams.map(\.id) == [first.id, second.id])
        let initial = X.stdio("x", scope: .workstream(second.id))
        let (r, store) = registry([initial])
        let projects = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [])))
        projects.load()
        let settings = MCPServerSettingsModel(registry: r, projects: projects, workstreams: w, affectedRunningPaneIDs: { _, _ in [] })
        settings.presentEdit(id: initial.id)
        let editor = try #require(settings.editor)
        try #require(!editor.isClosed && editor.draft.scope == .workstream(second.id))
        #expect(settings.workstreamPickerChoices(including: second.id).map(\.id) == [first.id, second.id])
        #expect(settings.workstreamPickerChoices(including: second.id).map(\.label) == ["Alpha #1", "Alpha #2"])
        w.rename(id: second.id, to: "Beta")
        try #require(w.workstreams.map(\.name) == ["Alpha", "Beta"])
        #expect(settings.workstreamPickerChoices(including: second.id).map(\.label) == ["Alpha", "Beta"])
        w.deleteWorkstream(id: second.id)
        try #require(w.workstreams.map(\.id) == [first.id])
        #expect(settings.workstreamPickerChoices(including: second.id) == [
            WorkstreamPickerChoice(id: first.id, label: "Alpha"),
            WorkstreamPickerChoice(id: second.id, label: "Deleted workstream")
        ])
        #expect(editor.draft.scope == .workstream(second.id))
        guard case .stayOpen = editor.save() else { Issue.record("A deleted workstream selection must refuse save"); return }
        #expect(store.rows == [initial])
        editor.selectWorkstream(first.id)
        guard case .saved(let repaired) = editor.save() else { Issue.record("A live replacement must save"); return }
        #expect(repaired.scope == .workstream(first.id))
        #expect(store.rows.first?.scope == .workstream(first.id))
        w.deleteWorkstream(id: first.id)
        try #require(w.workstreams.isEmpty)
        #expect(settings.workstreamPickerChoices(including: nil).isEmpty)
        #expect(settings.workstreamPickerChoices(including: second.id) == [WorkstreamPickerChoice(id: second.id, label: "Deleted workstream")])
    }

    /// A3-R4. Mutation A3-M3: make selectWorkstream inert. The open
    /// workstream editor must select W2 and save through the real registry.
    @Test func anOpenWorkstreamSelectorSavesTheChosenLiveIdentity() throws {
        let w1 = WorkstreamID(), w2 = WorkstreamID()
        let (r, store) = registry([])
        let editor = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("chosen", scope: .workstream(w1)), registry: r, liveProjectIDs: { [] }, liveWorkstreamIDs: { [w1, w2] })
        try #require(w1 != w2 && !editor.isClosed && editor.scopeKind == .workstream)
        editor.selectWorkstream(w2)
        #expect(editor.draft.scope == .workstream(w2))
        guard case .saved(let row) = editor.save() else { Issue.record("Selected live workstream did not save"); return }
        #expect(row.scope == .workstream(w2))
        #expect(store.rows.map(\.scope) == [.workstream(w2)])
    }

    /// A3-R5. Mutation A3-M4: remove only !isClosed from selectWorkstream.
    /// The closed editor remains in workstream mode, isolating that guard;
    /// the paired open editor proves selection is not unconditionally inert.
    @Test func aClosedWorkstreamSelectorPreservesTheEntireDraft() throws {
        let w1 = WorkstreamID(), w2 = WorkstreamID()
        let (r, _) = registry([])
        let draft = X.stdioDraft("closed", scope: .workstream(w1), arguments: ["kept"])
        let closed = MCPServerEditorModel(existingServerID: nil, draft: draft, registry: r, liveProjectIDs: { [] })
        closed.close()
        try #require(closed.isClosed && closed.scopeKind == .workstream && w1 != w2)
        closed.selectWorkstream(w2)
        #expect(closed.draft == draft)
        let open = MCPServerEditorModel(existingServerID: nil, draft: draft, registry: r, liveProjectIDs: { [] })
        try #require(!open.isClosed && open.scopeKind == .workstream)
        open.selectWorkstream(w2)
        #expect(open.draft.scope == .workstream(w2))
    }

    /// A3-R6. Mutation A3-M5: remove only the workstream-mode guard.
    /// This editor is open in projects mode; its full draft must survive.
    @Test func aWorkstreamSelectionCannotReplaceAnOpenProjectDraft() throws {
        let i = try IDs(), w1 = WorkstreamID(), w2 = WorkstreamID()
        let (r, _) = registry([])
        let draft = X.stdioDraft("projects", scope: .projects([i.a, i.b]), arguments: ["kept"])
        let editor = MCPServerEditorModel(existingServerID: nil, draft: draft, registry: r, liveProjectIDs: { i.live })
        try #require(!editor.isClosed && editor.scopeKind == .projects)
        editor.selectWorkstream(w2)
        #expect(editor.draft == draft)
        let open = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("live", scope: .workstream(w1)), registry: r, liveProjectIDs: { i.live })
        try #require(!open.isClosed && open.scopeKind == .workstream && w1 != w2)
        open.selectWorkstream(w2)
        #expect(open.draft.scope == .workstream(w2))
    }

    /// R14. Production mutation: compare project scopes for equality instead of intersection.
    @Test func overlappingSetsRefuseButDisjointDisabledAndSelfEditsPermit() throws {
        let i = try IDs()
        let existing = X.stdio("x", scope: .projects([i.a, i.b]), isEnabled: false, id: i.server)
        try #require(existing.scope == .projects([i.a, i.b]) && !existing.isEnabled)
        #expect(validate(X.stdioDraft("x", scope: .projects([i.b, i.c])), ids: i, existing: [existing]) == .duplicateNameInScope)
        #expect(validate(X.stdioDraft("x", scope: .project(i.b)), ids: i, existing: [existing]) == .duplicateNameInScope)
        #expect(validate(X.stdioDraft("x", scope: .projects([i.c, i.d])), ids: i, existing: [existing]) == nil)
        #expect(validate(X.stdioDraft("x", scope: .projects([i.a, i.b])), ids: i, existing: [existing], editing: i.server) == nil)
        #expect(validate(X.stdioDraft("x"), ids: i, existing: [existing]) == nil)
        #expect(MCPServerScope.projects([i.a, i.b]).conflicts(with: .projects([i.b, i.c])))
        #expect(!MCPServerScope.projects([i.a, i.b]).conflicts(with: .projects([i.c, i.d])))
    }

    /// R8, inverted by Project Settings Modal Amendment 1 (D2, row U5's
    /// shape): an empty project set is a saved, unassigned state, while a
    /// deleted selection still refuses until it is unchecked. Production
    /// mutation: refuse an empty set (restore the `validate` or the editor
    /// guard), or accept a deleted selection (check only the first selected
    /// UUID, or drop the `isSubset` guard).
    @Test func emptySelectionsSaveUnassignedAndDeletedSelectionsRefuse() throws {
        let i = try IDs()
        #expect(validate(X.stdioDraft("x", scope: .projects([])), ids: i) == nil)
        let absent = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000099"))
        try #require(!i.live.contains(absent))
        #expect(validate(X.stdioDraft("x", scope: .projects([i.a, absent])), ids: i) == .scopeNoLongerExists)
        #expect(validate(X.stdioDraft("x", scope: .projects([i.a, i.b])), ids: i) == nil)
        let (r, _) = registry([])
        var live: Set<UUID> = [i.a, i.b]
        let editor = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("x", scope: .projects([])), registry: r, liveProjectIDs: { live })
        let emptyOutcome = editor.save()
        if case .saved(let empty) = emptyOutcome {
            #expect(empty.scope == .projects([]))
            #expect(r.servers.map(\.id) == [empty.id])
        } else {
            Issue.record("An empty project selection must save unassigned, got \(String(describing: emptyOutcome))")
        }
        // The first editor closed on save; the deleted-selection half runs
        // on a fresh registry and a fresh editor.
        let (fresh, _) = registry([])
        let second = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("x", scope: .projects([i.a, i.b])), registry: fresh, liveProjectIDs: { live })
        live.remove(i.b)
        try #require(live == [i.a] && second.selectedProjectIDs == [i.a, i.b] && fresh.servers.isEmpty)
        guard case .stayOpen = second.save() else { Issue.record("Deleted selection was accepted"); return }
        #expect(fresh.servers.isEmpty)
        second.setProjectSelected(i.b, false)
        #expect(second.selectedProjectIDs == [i.a])
        guard case .saved(let row) = second.save() else { Issue.record("Corrected selection did not save"); return }
        #expect(row.scope == .project(i.a))
    }

    /// R10/R19. Production mutation: use only one assignment, ignore enabled, or lower workstream precedence.
    @Test func sharedOverridesApplyAtBothProjectsWithDisabledFallbackAndWorkstreamPrecedence() throws {
        let i = try IDs()
        let w = WorkstreamID()
        let shared = X.stdio("x", scope: .projects([i.a, i.b]), id: i.server)
        let global = X.stdio("x", id: i.global)
        let scoped = X.stdio("x", scope: .workstream(w))
        try #require(shared.id != global.id && shared.scope == .projects([i.a, i.b]))
        for p in [i.a, i.b] {
            let applied = MCPServerResolution.effective([global, shared], projectID: p, workstreamID: nil)
            #expect(applied.map(\.id) == [i.server])
            #expect(applied.map(\.name) == ["x"])
            #expect(MCPServerResolution.effective([global, shared, scoped], projectID: p, workstreamID: w).map(\.id) == [scoped.id])
        }
        #expect(MCPServerResolution.effective([global, shared], projectID: i.c, workstreamID: nil).map(\.id) == [i.global])
        #expect(MCPServerResolution.effective([shared], projectID: nil, workstreamID: nil).isEmpty)
        var disabled = shared
        disabled.isEnabled = false
        for p in [i.a, i.b] {
            #expect(MCPServerResolution.effective([global, disabled], projectID: p, workstreamID: nil).map(\.id) == [i.global])
        }
        let (r, _) = registry([disabled])
        #expect(saved(r.setEnabled(id: i.server, true))?.id == i.server)
        #expect(try success(inputs(r, i.b)).servers.map(\.name) == ["x"])
    }

    /// R11. Production mutation: include foreign project credentials or skip secure reads for the second assignment.
    @Test(arguments: [false, true]) func missingAndLockedSharedCredentialsRefuseThenRecover(locked: Bool) throws {
        let i = try IDs()
        let entry = X.secure(.environment, "TOKEN", valueBytes: 7, id: i.entry)
        let secure = FakeSecureValueStore()
        if locked { secure.readFailures["00000000-0000-0000-0000-000000000020"] = .interactionRequired }
        let (r, store) = registry([X.stdio("x", scope: .projects([i.a, i.b]), environment: [entry], id: i.server)], secure: secure)
        try #require(store.rows.count == 1 && store.rows.first?.environment.first?.id == i.entry)
        for p in [i.a, i.b] {
            #expect(inputs(r, p) == .failure(.secureValueUnavailable(server: "x", kind: .environment, entry: "TOKEN", scope: "projects Alpha, Beta", status: locked ? "requires unlocking the Keychain" : "not found")))
        }
        let reads = secure.reads.count
        #expect(try success(inputs(r, i.c)) == .empty)
        #expect(secure.reads.count == reads)
        secure.readFailures = [:]
        secure.seed(account: "00000000-0000-0000-0000-000000000020", value: "fixture")
        try #require(secure.items.count == 1)
        for p in [i.a, i.b] {
            let resolved = try success(inputs(r, p))
            #expect(resolved.servers.map(\.name) == ["x"])
            #expect(resolved.secretEntries == [EnvironmentEntry("KLASSTERM_MCP_SECRET_1", "fixture")])
        }
        #expect(store.rows.first?.id == i.server)
        #expect(store.rows.first?.environment.first?.id == i.entry)
    }

    /// R9. Production mutation: replace a removed assignment with Global or change entry identities when restoring it.
    @Test func revokingAndRestoringAssignmentsKeepOneDefinitionAndCredential() throws {
        let i = try IDs()
        let secure = FakeSecureValueStore()
        secure.seed(account: "00000000-0000-0000-0000-000000000020", value: "fixture")
        let entry = X.secure(.environment, "TOKEN", valueBytes: 7, id: i.entry)
        let (r, store) = registry([X.stdio("x", scope: .projects([i.a, i.b]), environment: [entry], id: i.server)], secure: secure)
        let draftEntry = X.entryDraft("TOKEN", "", isSecure: true, existing: i.entry)
        let one = try #require(saved(r.update(id: i.server, draft: X.stdioDraft("x", scope: .project(i.b), environment: [draftEntry]))), "revocation must save")
        #expect(one.id == i.server && one.environment.map(\.id) == [i.entry])
        #expect(try success(inputs(r, i.a)) == .empty)
        #expect(try success(inputs(r, i.b)).servers.map(\.name) == ["x"])
        let restored = try #require(saved(r.update(id: i.server, draft: X.stdioDraft("x", scope: .projects([i.a, i.b]), environment: [draftEntry]))), "restoration must save")
        #expect(restored.scope == .projects([i.a, i.b]) && restored.id == i.server)
        #expect(store.rows.count == 1 && store.tombstones.isEmpty)
        #expect(secure.writeCount == 0 && secure.deleteCount == 0)
        #expect(try success(inputs(r, i.a)).servers.map(\.name) == ["x"])
        #expect(try success(inputs(r, i.c)) == .empty)
        let global = try #require(saved(r.update(id: i.server, draft: X.stdioDraft("x", environment: [draftEntry]))))
        #expect(global.scope == .global)
        #expect(try success(inputs(r, i.c)).servers.map(\.name) == ["x"])
    }

    /// R12. Production mutation: omit the presentation baseline check and allow a stale editor to replace B with C.
    @Test func concurrentEditorsMustReopenBeforeReplacingAssignments() throws {
        let i = try IDs()
        let initial = X.stdio("x", scope: .project(i.a), id: i.server)
        let (r, store) = registry([initial])
        let first = MCPServerEditorModel(existingServerID: i.server, draft: X.stdioDraft("x", scope: .projects([i.a, i.b])), registry: r, liveProjectIDs: { i.live }, baseline: initial)
        let second = MCPServerEditorModel(existingServerID: i.server, draft: X.stdioDraft("x", scope: .projects([i.a, i.c])), registry: r, liveProjectIDs: { i.live }, baseline: initial)
        try #require(store.rows.first == initial && !first.isClosed && !second.isClosed)
        guard case .saved(let current) = first.save() else { Issue.record("First multi-project editor did not save"); return }
        try #require(current.scope == .projects([i.a, i.b]), "span: first save landed while second retains singleton baseline")
        #expect(second.save() == .stayOpen(message: "This server was changed while the editor was open. Cancel and reopen it to edit the current settings."))
        #expect(store.rows.first?.scope == .projects([i.a, i.b]) && !second.isClosed)
        let reopened = MCPServerEditorModel(existingServerID: i.server, draft: second.draft, registry: r, liveProjectIDs: { i.live }, baseline: current)
        guard case .saved(let replacement) = reopened.save() else { Issue.record("Reopened editor did not save"); return }
        #expect(replacement.scope == .projects([i.a, i.c]))
    }

    /// R13/R23. Production mutation: singleton checkbox replacement, implicit select-all, or permit writes after close.
    @Test func modeAndCheckboxActionsKeepASetAndRespectClosedPresentations() throws {
        let i = try IDs()
        let w = WorkstreamID()
        let (r, _) = registry([])
        let editor = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("x"), registry: r, liveProjectIDs: { i.live })
        editor.selectScopeKind(.projects, defaultWorkstreamID: nil)
        #expect(editor.scopeKind == .projects && editor.selectedProjectIDs.isEmpty)
        editor.setProjectSelected(i.a, true)
        editor.setProjectSelected(i.b, true)
        #expect(editor.draft.scope == .projects([i.a, i.b]))
        editor.setProjectSelected(i.a, false)
        #expect(editor.draft.scope == .project(i.b))
        editor.selectScopeKind(.workstream, defaultWorkstreamID: nil)
        #expect(editor.draft.scope == .project(i.b))
        editor.selectScopeKind(.workstream, defaultWorkstreamID: w)
        #expect(editor.draft.scope == .workstream(w))
        editor.selectScopeKind(.global, defaultWorkstreamID: nil)
        #expect(editor.draft.scope == .global)
        editor.selectScopeKind(.projects, defaultWorkstreamID: nil)
        #expect(editor.draft.scope == .projects([]))
        editor.close()
        let closed = editor.draft
        editor.setProjectSelected(i.a, true)
        editor.selectScopeKind(.global, defaultWorkstreamID: nil)
        editor.selectWorkstream(w)
        #expect(editor.draft == closed)
    }

    /// R3/R13/R23. Production mutation: snapshot project labels or silently drop deleted selections.
    @Test func choicesUseLiveUUIDNamesFoldersAndRetainRemovableDeletedSelections() throws {
        let i = try IDs()
        let a = ProjectRecord(id: i.a, folderPath: "/missing/alpha", displayName: "Same")
        let b = ProjectRecord(id: i.b, folderPath: "/missing/beta", displayName: "Same")
        let projects = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [b, a])))
        projects.load()
        let (r, _) = registry([X.stdio("x", scope: .projects([i.a, i.b]), id: i.server)])
        let workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
        workstreams.load()
        let settings = MCPServerSettingsModel(registry: r, projects: projects, workstreams: workstreams, affectedRunningPaneIDs: { _, _ in [] })
        settings.presentEdit(id: i.server)
        let editor = try #require(settings.editor)
        try #require(projects.projects.count == 2 && editor.selectedProjectIDs == [i.a, i.b])
        let choices = settings.projectChoices(including: editor.selectedProjectIDs)
        #expect(choices.map(\.id) == [i.a, i.b])
        #expect(choices.map(\.folderPath) == ["/missing/alpha", "/missing/beta"])
        _ = projects.rename(id: i.a, to: "Alpha")
        projects.rescanAvailability()
        try #require(projects.projects.first(where: { $0.id == i.a })?.displayName == "Alpha")
        try #require(projects.availability(for: i.a) == .missing && projects.availability(for: i.b) == .missing)
        #expect(settings.projectChoices(including: editor.selectedProjectIDs).map(\.name) == ["Alpha", "Same"])
        #expect(editor.selectedProjectIDs == [i.a, i.b])
        _ = projects.remove(id: i.b)
        try #require(!projects.projects.contains(where: { $0.id == i.b }))
        let missing = try #require(settings.projectChoices(including: editor.selectedProjectIDs).first(where: { $0.id == i.b }), "deleted selection needs a removable row")
        #expect(missing.name == "Deleted project" && missing.isMissing)
        #expect(editor.selectedProjectIDs == [i.a, i.b])
        #expect(settings.rows.first?.tags == ["stdio", "Projects: Alpha, ?"])
    }

    /// R16/R3. Production mutation: label an empty project set Global or cache old display names.
    @Test func rowTagsDescribeSortedSharedNamesAndEmptyScopeWithoutGlobalExposure() throws {
        let i = try IDs()
        let names: [UUID: String] = [i.a: "Zulu", i.b: "Alpha"]
        let shared = X.stdio("x", scope: .projects([i.a, i.b]), id: i.server)
        let tag = MCPServerRowSummary.make(record: shared, projectName: { names[$0] }, workstreamName: { _ in nil }, isReadOnly: false, notAppliedReason: nil)
        #expect(tag.tags == ["stdio", "Projects: Alpha, Zulu"])
        let empty = X.stdio("empty", scope: .projects([]))
        let (r, _) = registry([empty])
        #expect(r.notAppliedReason(for: empty.id) == nil)
        #expect(MCPServerRowSummary.make(record: empty, projectName: { names[$0] }, workstreamName: { _ in nil }, isReadOnly: false, notAppliedReason: nil).tags == ["stdio", "No projects assigned"])
        #expect(MCPServerResolution.effective([empty], projectID: i.c, workstreamID: nil).isEmpty)
    }

    /// R18. Production mutation: count or encode each assignment as a server/secure entry.
    @Test func oneHundredAssignmentsCountOnceAndDoNotChangeSaveTimeBytes() throws {
        let i = try IDs()
        var projects: Set<UUID> = [i.a, i.b]
        for n in 100...197 { projects.insert(UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(n)))) }
        try #require(projects.count == 100)
        let singleton = X.http("h", scope: .project(i.a), headers: [X.secure(.header, "Authorization", valueBytes: 7, id: i.entry)], id: i.server)
        var shared = singleton
        shared.scope = .projects(projects)
        // Independent existing encoding arithmetic: argv 117 + secret name/terminator 24 + value 7 = 148.
        #expect(MCPServerValidation.saveTimeBytes([shared]) == 148)
        #expect(MCPServerValidation.saveTimeBytes([singleton]) == 148)
        let secure = FakeSecureValueStore()
        secure.seed(account: "00000000-0000-0000-0000-000000000020", value: "fixture")
        let (r, store) = registry([shared], secure: secure)
        let resolved = try success(inputs(r, i.b))
        #expect(resolved.servers.map(\.name) == ["h"])
        #expect(resolved.secretEntries.count == 1 && secure.reads.count == 1)
        #expect(store.rows.count == 1 && store.rows.first?.headers.count == 1)
        let sixtyFour = (1...64).map { X.stdio("s\($0)", isEnabled: false) }
        try #require(sixtyFour.count == 64)
        let draft = X.stdioDraft("new", scope: .projects(projects))
        #expect(MCPServerValidation.validate(draft, editingID: nil, existing: sixtyFour, liveProjectIDs: projects, liveWorkstreamIDs: []) == .serverLimitReached)
        let edited = try #require(sixtyFour.first)
        #expect(MCPServerValidation.validate(X.stdioDraft(edited.name, scope: .projects(projects), isEnabled: false), editingID: edited.id, existing: sixtyFour, liveProjectIDs: projects, liveWorkstreamIDs: []) == nil)
    }

    /// R18 combined guard. Production mutation: check each server's byte size
    /// separately, count memberships in the byte budget, or refuse exactly cap.
    @Test(arguments: [false, true]) func twoIndividuallyValidContributionsMeetOrExceedTheCombinedCap(over: Bool) throws {
        let i = try IDs()
        let firstArgument = String(repeating: "a", count: 32_768)
        let secondArgument = String(repeating: "b", count: 32_702)
        try #require(firstArgument.utf8.count == 32_768 && secondArgument.utf8.count == 32_702)
        let first = X.stdio("s1", scope: .projects([i.a, i.b]), arguments: [firstArgument, secondArgument])
        // Each two-argument inline table contributes 66 framing bytes:
        // 32768 + 32702 + 66 = 65536; twice = 131072. One byte gives 131073.
        #expect(MCPServerValidation.saveTimeBytes([first]) == 65_536)
        let second = X.stdioDraft("s2", scope: .projects([i.a, i.b]), arguments: [firstArgument, secondArgument + (over ? "b" : "")])
        #expect(validate(second, ids: i) == nil)
        let expected: MCPServerValidationError? = over ? .totalTooLarge(limit: 131_072, measured: 131_073) : nil
        #expect(validate(second, ids: i, existing: [first]) == expected)
    }

    /// R18 secure cap. Production mutation: multiply secure-entry counts by
    /// membership cardinality or permit 65 distinct entries.
    @Test func sharedAssignmentsPermit64SecureEntriesButRefuseThe65th() throws {
        let i = try IDs()
        let a = X.stdio("a", scope: .projects([i.a, i.b]), environment: (0..<32).map { X.secure(.environment, "A\($0)", valueBytes: 1, ordinal: $0) })
        let b = X.stdio("b", scope: .projects([i.a, i.b]), environment: (0..<32).map { X.secure(.environment, "B\($0)", valueBytes: 1, ordinal: $0) })
        try #require(a.environment.count + b.environment.count == 64)
        #expect(validate(X.stdioDraft("c", scope: .projects([i.a, i.b]), environment: [X.entryDraft("T", "t", isSecure: true)]), ids: i, existing: [a, b]) == .tooManySecureEntries)
        #expect(validate(X.stdioDraft("c", scope: .projects([i.a, i.b]), environment: [X.entryDraft("T", "t")]), ids: i, existing: [a, b]) == nil)
        let entries = a.environment.map { X.entryDraft($0.name, "", isSecure: true, existing: $0.id) }
        #expect(validate(X.stdioDraft("a", scope: .projects([i.b, i.c]), environment: entries), ids: i, existing: [a, b], editing: a.id) == nil)
    }

    /// R20. Production mutation: use only the new scope, sum instead of union,
    /// or omit the restart warning from a retryable partial-secret save.
    @Test func settingsWarnOnOldAndNewPaneUnionAndPartialSecretsStayOpen() throws {
        let i = try IDs()
        let a = ProjectRecord(id: i.a, folderPath: "/fixture/a", displayName: "Alpha")
        let b = ProjectRecord(id: i.b, folderPath: "/fixture/b", displayName: "Beta")
        let c = ProjectRecord(id: i.c, folderPath: "/fixture/c", displayName: "Gamma")
        let projects = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [a, b, c])))
        projects.load()
        let secure = FakeSecureValueStore()
        let (r, store) = registry([X.stdio("x", scope: .projects([i.a, i.b]), id: i.server)], secure: secure)
        let w = WorkstreamRegistry(store: FakeWorkstreamStore())
        w.load()
        let pa = PaneID(), pb = PaneID(), pc = PaneID()
        let settings = MCPServerSettingsModel(registry: r, projects: projects, workstreams: w, affectedRunningPaneIDs: { scope, _ in
            guard case .projects(let ids) = scope else { return [] }
            var panes: Set<PaneID> = []
            if ids.contains(i.a) { panes.insert(pa) }
            if ids.contains(i.b) { panes.insert(pb) }
            if ids.contains(i.c) { panes.insert(pc) }
            return panes
        })
        settings.presentEdit(id: i.server)
        let editor = try #require(settings.editor)
        editor.draft.scope = .projects([i.b, i.c])
        settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(settings.message == "Saved x. Restart 3 running panes to apply.")
        #expect(settings.editor == nil && store.rows.first?.scope == .projects([i.b, i.c]))
        let partial = MCPServerEditorModel(existingServerID: nil, draft: X.stdioDraft("partial", scope: .projects([i.a, i.b]), environment: [X.entryDraft("TOKEN", "fixture", isSecure: true)]), registry: r, liveProjectIDs: { i.live })
        secure.writeFailuresRemaining = 1
        guard case .stayOpen(let message) = partial.save() else { Issue.record("Partial secret save must keep editor open"); return }
        #expect(message.contains("Running panes keep their current settings until restarted."))
        #expect(!partial.isClosed && partial.existingServerID != nil)
        #expect(r.servers.contains(where: { $0.name == "partial" }))
    }
}
