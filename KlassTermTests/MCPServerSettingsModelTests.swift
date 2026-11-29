import Foundation
import Testing
@testable import KlassTerm

/// MCP Server Definitions, Settings > MCP Servers' models (plan sections
/// 5.6 and 5.11): the row summary, the list model's messages (user
/// decision Q5), the editor's titles, save conflicts and presentation
/// scoping (rows R12, R20, R57 to R61; fixtures X2 to X4).
///
/// The SwiftUI rendering itself is manual pass MP-M11 (plan section 7's
/// test-first opt-out); what the view's source must look like is pinned by
/// `MCPServerSettingsSourceScanTests`.
@MainActor
@Suite("MCP server settings models (MCP Server Definitions)")
struct MCPServerSettingsModelTests {
    private typealias F = PerWindowWorkspaceFixture
    private typealias X = MCPFixture

    private struct Fixture {
        let settings: MCPServerSettingsModel
        let registry: MCPServerRegistry
        let store: FakeMCPServerStore
        let projects: ProjectRegistry
        let workstreams: WorkstreamRegistry
    }

    private func makeFixture(rows: [MCPServerRecord] = [], projects: [ProjectRecord] = [], isReadOnly: Bool = false, affected: Set<PaneID> = []) -> Fixture {
        let store = FakeMCPServerStore(rows: rows)
        let registry = MCPServerRegistry(store: store, secureStore: FakeSecureValueStore(), isReadOnly: isReadOnly)
        registry.load()
        let projectRegistry = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects)))
        projectRegistry.load()
        let workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
        workstreams.load()
        let settings = MCPServerSettingsModel(registry: registry, projects: projectRegistry, workstreams: workstreams, affectedRunningPaneIDs: { _, _ in affected })
        return Fixture(settings: settings, registry: registry, store: store, projects: projectRegistry, workstreams: workstreams)
    }

    // MARK: - Row summary (R12, R20)

    /// **Plan 4 and R12.** Tags are transport then scope: `stdio` /
    /// `HTTP`, and `Global` / `Project: <name>` / `Workstream: <name>`, the
    /// name looked up by id at render (so a rename shows at once). The
    /// detail starts with the command line or the URL and ends with the
    /// secure count only when there is one.
    ///
    /// Production edit that makes this fail: cache the scope name on the
    /// row; or print `· 0 secure`.
    @Test func rowSummariesTagTransportAndScopeByLiveName() {
        let project = UUID()
        let workstream = WorkstreamID()
        let stdio = X.stdio("gh", scope: .project(project), command: "/usr/bin/gh-mcp", arguments: ["--flag"], environment: [X.secure(.environment, "T", valueBytes: 1)])
        let http = X.http("h", scope: .workstream(workstream), url: "https://x.test/mcp")
        let global = X.stdio("g", command: "/bin/true")

        let a = MCPServerRowSummary.make(record: stdio, projectName: { $0 == project ? "Renamed" : nil }, workstreamName: { _ in nil }, isReadOnly: false, notAppliedReason: nil)
        #expect(a.name == "gh")
        #expect(a.tags == ["stdio", "Project: Renamed"])
        #expect(a.detail.hasPrefix("/usr/bin/gh-mcp --flag"))
        #expect(a.detail.hasSuffix("\u{00B7} 1 secure"))
        #expect(a.canEdit && a.canDelete && a.canToggleEnabled && a.isEnabled)

        let b = MCPServerRowSummary.make(record: http, projectName: { _ in nil }, workstreamName: { $0 == workstream ? "Beta" : nil }, isReadOnly: false, notAppliedReason: nil)
        #expect(b.tags == ["HTTP", "Workstream: Beta"])
        #expect(b.detail == "https://x.test/mcp")

        let c = MCPServerRowSummary.make(record: global, projectName: { _ in nil }, workstreamName: { _ in nil }, isReadOnly: false, notAppliedReason: nil)
        #expect(c.tags == ["stdio", "Global"])
        #expect(!c.detail.contains("secure"))
    }

    /// **R20, R18.** An unsupported row is tagged `Unsupported`, cannot be
    /// edited or enabled, and can be deleted. A read-only registry disables
    /// every row control. Paired positive: a normal writable row allows all
    /// three (the previous test).
    ///
    /// Production edit that makes this fail: allow editing an unsupported
    /// row; or leave controls enabled when read-only.
    @Test func unsupportedAndReadOnlyRowsDisableTheirControls() {
        var sse = X.stdio("legacy", isEnabled: false)
        sse.transport = .unsupported("sse")
        let unsupported = MCPServerRowSummary.make(record: sse, projectName: { _ in nil }, workstreamName: { _ in nil }, isReadOnly: false, notAppliedReason: "unsupported")
        #expect(unsupported.tags.first == "Unsupported")
        #expect(!unsupported.canEdit)
        #expect(!unsupported.canToggleEnabled)
        #expect(unsupported.canDelete)
        #expect(unsupported.name == "legacy")

        let readOnly = MCPServerRowSummary.make(record: X.stdio("x"), projectName: { _ in nil }, workstreamName: { _ in nil }, isReadOnly: true, notAppliedReason: nil)
        #expect(!readOnly.canEdit && !readOnly.canDelete && !readOnly.canToggleEnabled)
        #expect(readOnly.isEnabled)
    }

    // MARK: - List model

    /// **Plan 4 sort.** Global rows first, then projects by display name,
    /// then workstreams in registry order; by name within a scope.
    ///
    /// Production edit that makes this fail: sort by name alone or place a
    /// shared scope after known projects instead of its earliest live member.
    @Test func rowsAreSortedByScopeThenName() throws {
        let alpha = ProjectRecord(folderPath: "/tmp/mcp-sort-a", displayName: "Alpha")
        let zulu = ProjectRecord(folderPath: "/tmp/mcp-sort-z", displayName: "Zulu")
        let fixture = makeFixture(rows: [
            X.stdio("p-z", scope: .project(zulu.id)),
            X.stdio("zz"),
            X.stdio("p-a", scope: .project(alpha.id)),
            X.stdio("p-shared", scope: .projects([alpha.id, zulu.id])),
            X.stdio("p-empty", scope: .projects([])),
            X.stdio("aa"),
        ], projects: [zulu, alpha])
        #expect(fixture.settings.rows.map(\.name) == ["aa", "zz", "p-a", "p-shared", "p-z", "p-empty"])
    }

    /// **Q5, plan 5.6 messages.** Disabling names the server and the
    /// running-pane count in the plan's singular or plural sentence, or no
    /// sentence at zero; the switch writes through `setEnabled` only.
    ///
    /// Production edit that makes this fail: word the restart sentence
    /// differently; or show it at zero.
    @Test func toggleMessagesNameTheRestartCount() throws {
        let one = PaneID()
        let two = PaneID()
        let x = X.stdio("x")
        let single = makeFixture(rows: [x], affected: [one])
        single.settings.setEnabled(id: x.id, false)
        #expect(single.settings.message == "Disabled x. Restart 1 running pane to apply.")
        #expect(single.store.row(id: x.id)?.isEnabled == false)

        let plural = makeFixture(rows: [x], affected: [one, two])
        plural.settings.setEnabled(id: x.id, false)
        #expect(plural.settings.message == "Disabled x. Restart 2 running panes to apply.")

        let none = makeFixture(rows: [X.stdio("x", isEnabled: false, id: x.id)])
        none.settings.setEnabled(id: x.id, true)
        #expect(none.settings.message == "Enabled x.")
    }

    /// **R3, plan 5.7.** Saving an edit that moves a server from project P
    /// to workstream W names the running panes of BOTH scopes (the model
    /// unions the old and new scope), here one in each.
    ///
    /// Production edit that makes this fail: count only the new scope (a
    /// pane that just lost the server would not be told to restart).
    @Test func anEditNamesThePanesOfTheOldAndNewScope() throws {
        let project = ProjectRecord(folderPath: "/tmp/mcp-edit-scope-p", displayName: "P")
        let inProject = PaneID()
        let inWorkstream = PaneID()
        let store = FakeMCPServerStore()
        let registry = MCPServerRegistry(store: store, secureStore: FakeSecureValueStore(), isReadOnly: false)
        let projects = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project])))
        projects.load()
        let workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
        workstreams.load()
        let workstream = try #require(workstreams.createWorkstream(name: "W"), "setup: workstream").id
        let x = X.stdio("x", scope: .project(project.id))
        store.seed(x)
        registry.load()
        let settings = MCPServerSettingsModel(registry: registry, projects: projects, workstreams: workstreams, affectedRunningPaneIDs: { scope, _ in
            switch scope {
            case .projects(let ids) where ids == [project.id]: return [inProject]
            case .workstream(let id) where id == workstream: return [inWorkstream]
            default: return []
            }
        })

        settings.presentEdit(id: x.id)
        let editor = try #require(settings.editor, "presentEdit presented nothing")
        editor.draft.scope = .workstream(workstream)
        settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(settings.editor == nil)
        #expect(settings.message == "Saved x. Restart 2 running panes to apply.")
        #expect(store.row(id: x.id)?.scope == .workstream(workstream))
    }

    /// **R1, plan 5.6.** Delete is armed, named, and only then performed;
    /// cancel leaves the row. The message names the server and the restart
    /// count.
    ///
    /// Production edit that makes this fail: delete on `requestDelete`; or
    /// drop the restart sentence.
    @Test func deleteIsConfirmedThenReported() {
        let x = X.stdio("x")
        let fixture = makeFixture(rows: [x], affected: [PaneID()])

        fixture.settings.requestDelete(id: x.id)
        #expect(fixture.settings.pendingDeletionName == "x")
        #expect(fixture.store.deleteCount == 0)
        fixture.settings.cancelDelete()
        #expect(fixture.settings.pendingDeletionID == nil)
        #expect(fixture.registry.servers.count == 1)

        fixture.settings.requestDelete(id: x.id)
        fixture.settings.confirmDelete()
        #expect(fixture.registry.servers.isEmpty)
        #expect(fixture.settings.message == "Deleted x. Restart 1 running pane to apply.")
    }

    /// **R18, R37, plan 5.6.** A read-only registry reports the read-only
    /// line and disables Add with the same reason; at 64 servers Add is
    /// disabled with the limit reason; otherwise Add is enabled with no
    /// reason.
    ///
    /// Production edit that makes this fail: leave Add enabled at the
    /// limit; or show a reason when enabled.
    @Test func addIsDisabledWithAReasonWhenReadOnlyOrFull() {
        let readOnly = makeFixture(isReadOnly: true)
        #expect(readOnly.settings.statusMessages.contains("MCP server settings are read-only."))
        #expect(!readOnly.settings.canAddServer)
        #expect(readOnly.settings.addServerDisabledReason == "MCP server settings are read-only.")

        let full = makeFixture(rows: (0..<64).map { X.stdio("s\($0)") })
        #expect(!full.settings.canAddServer)
        #expect(full.settings.addServerDisabledReason == "KlassTerm supports at most 64 MCP servers.")

        let open = makeFixture()
        #expect(open.settings.canAddServer)
        #expect(open.settings.addServerDisabledReason == nil)
        #expect(open.settings.statusMessages.isEmpty)
    }

    /// **Plan 4, the Scope picker.** Global first, then projects by display
    /// name, then workstreams in registry order.
    ///
    /// Production edit that makes this fail: omit Global; or list
    /// workstreams before projects.
    /// Production edit that makes this fail: snapshot project choices or
    /// replace the two live choice lists with the old flat singleton picker.
    @Test func projectAndWorkstreamChoicesUseTheNewSeparatePickers() throws {
        let alpha = ProjectRecord(folderPath: "/tmp/mcp-scope-a", displayName: "Alpha")
        let zulu = ProjectRecord(folderPath: "/tmp/mcp-scope-z", displayName: "Zulu")
        let fixture = makeFixture(projects: [zulu, alpha])
        let w1 = try #require(fixture.workstreams.createWorkstream(name: "One"), "setup: workstream").id
        let w2 = try #require(fixture.workstreams.createWorkstream(name: "Two"), "setup: workstream").id

        #expect(fixture.settings.projectChoices(including: []).map(\.id) == [alpha.id, zulu.id])
        #expect(fixture.settings.workstreamScopeChoices.map(\.scope) == [.workstream(w1), .workstream(w2)])
    }

    // MARK: - Editor

    /// **Plan 5.6 titles, save.** Add presents `Add MCP Server` / `Add`;
    /// saving a valid draft closes the editor, stores the row, and reports
    /// `Saved <NAME>.`. Edit presents `Edit MCP Server` / `Save`.
    ///
    /// Production edit that makes this fail: keep the editor open after a
    /// successful save; or reuse the Add titles for Edit.
    @Test func addThenEditPresentTheirTitlesAndSave() throws {
        let fixture = makeFixture()
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "presentAdd presented nothing")
        #expect(editor.title == "Add MCP Server")
        #expect(editor.saveButtonTitle == "Add")
        editor.draft = X.stdioDraft("new", command: "/bin/true")

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor == nil)
        #expect(fixture.settings.message == "Saved new.")
        let saved = try #require(fixture.registry.servers.first, "nothing was saved")
        #expect(saved.name == "new")

        fixture.settings.presentEdit(id: saved.id)
        let edit = try #require(fixture.settings.editor, "presentEdit presented nothing")
        #expect(edit.title == "Edit MCP Server")
        #expect(edit.saveButtonTitle == "Save")
        #expect(edit.existingServerID == saved.id)
        #expect(edit.draft.name == "new")
    }

    /// **Fixture X2, R57 and R58.** Between presenting Edit and saving, the
    /// row is toggled elsewhere: save stays open with the changed literal
    /// and the stored row keeps its toggled state and its name. Delete
    /// variant: the no-longer-exists literal.
    ///
    /// Production edit that makes this fail: save without comparing against
    /// the baseline (the stale draft would re-enable the row).
    @Test func aRowChangedOrDeletedWhileEditingRefusesTheSave() throws {
        let x = X.stdio("x")
        let fixture = makeFixture(rows: [x])
        fixture.settings.presentEdit(id: x.id)
        let editor = try #require(fixture.settings.editor, "presentEdit presented nothing")
        editor.draft.name = "renamed"
        #expect(savedRecord(fixture.registry.setEnabled(id: x.id, false)) != nil)

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor?.presentationID == editor.presentationID)
        #expect(editor.saveMessage == "This server was changed while the editor was open. Cancel and reopen it to edit the current settings.")
        #expect(fixture.store.row(id: x.id)?.isEnabled == false)
        #expect(fixture.store.row(id: x.id)?.name == "x")

        let y = X.stdio("y")
        let deleted = makeFixture(rows: [y])
        deleted.settings.presentEdit(id: y.id)
        let deletedEditor = try #require(deleted.settings.editor, "presentEdit presented nothing")
        #expect(savedRecord(deleted.registry.remove(id: y.id)) != nil)
        deleted.settings.saveEditor(ifCurrentIs: deletedEditor.presentationID)
        #expect(deletedEditor.saveMessage == "This server no longer exists. Cancel to close the editor.")
        #expect(deleted.store.rows.isEmpty)
    }

    /// **Fixture X3, R59.** An Add editor scoped to project P; P is removed
    /// through the workspace (which fires the removal hooks); saving stays
    /// open with a message, and no row named `n` exists in any scope.
    ///
    /// Production edit that makes this fail: save into a scope that no
    /// longer exists (the row would reference a deleted project, or turn
    /// global).
    @Test func anEditorWhoseScopeWasDeletedRefusesTheSave() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "Doomed")
        let store = FakeMCPServerStore()
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project])),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            mcpServerStore: store,
            mcpSecureValueStore: FakeSecureValueStore()
        )
        workspace.loadPersistedState()
        let settings = MCPServerSettingsModel(registry: workspace.mcpServers, projects: workspace.registry, workstreams: workspace.workstreams, affectedRunningPaneIDs: { _, _ in [] })
        try #require(settings.scopeChoices.contains { $0.scope == .project(project.id) }, "premise: the project is offered as a scope")

        settings.presentAdd()
        let editor = try #require(settings.editor, "presentAdd presented nothing")
        editor.draft = X.stdioDraft("n", scope: .project(project.id), command: "/c")
        try #require(workspace.deleteProject(id: project.id) == .applied, "premise: the project was deleted")

        settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(settings.editor?.presentationID == editor.presentationID)
        #expect(editor.saveMessage != nil)
        #expect(!store.rows.contains { $0.name == "n" })
    }

    /// **Fixture X4, R60.** A late save and dismiss for an earlier
    /// presentation are no-ops: the current editor stays, and no store
    /// write happens.
    ///
    /// Production edit that makes this fail: act on whatever editor is
    /// current, ignoring the presentation id.
    @Test func aLateCallForAnEarlierPresentationIsANoOp() throws {
        let x = X.stdio("x")
        let fixture = makeFixture(rows: [x])
        fixture.settings.presentAdd()
        let first = try #require(fixture.settings.editor, "presentAdd presented nothing")
        first.draft = X.stdioDraft("late", command: "/c")
        fixture.settings.presentEdit(id: x.id)
        let second = try #require(fixture.settings.editor, "presentEdit presented nothing")
        try #require(first.presentationID != second.presentationID, "premise: two distinct presentations")

        fixture.settings.saveEditor(ifCurrentIs: first.presentationID)
        fixture.settings.dismissEditor(ifCurrentIs: first.presentationID)

        #expect(fixture.settings.editor?.presentationID == second.presentationID)
        #expect(fixture.store.totalWrites == 0)
    }

    /// **R61 in the editor.** When the Keychain write fails on Add, the
    /// editor stays open, switches to Edit on the saved row (so a retry
    /// updates rather than duplicating), and names the entry.
    ///
    /// Production edit that makes this fail: close the editor on
    /// `.savedWithoutSecrets`; or leave it in Add mode (a retry would add a
    /// second row, refused as a duplicate).
    @Test func aFailedSecretWriteSwitchesTheEditorToEdit() throws {
        let store = FakeMCPServerStore()
        let secure = FakeSecureValueStore()
        secure.writeFailuresRemaining = 1
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()
        let projects = ProjectRegistry(store: StubProjectRegistryStore())
        let workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
        let settings = MCPServerSettingsModel(registry: registry, projects: projects, workstreams: workstreams, affectedRunningPaneIDs: { _, _ in [] })

        settings.presentAdd()
        let editor = try #require(settings.editor, "presentAdd presented nothing")
        editor.draft = X.stdioDraft("gh", environment: [X.entryDraft("GITHUB_TOKEN", "tok", isSecure: true)])
        settings.saveEditor(ifCurrentIs: editor.presentationID)

        let saved = try #require(store.rows.first, "the row was not kept")
        #expect(settings.editor?.presentationID == editor.presentationID)
        #expect(editor.existingServerID == saved.id)
        #expect(editor.title == "Edit MCP Server")
        #expect(editor.saveMessage?.contains("GITHUB_TOKEN") == true)
    }

    /// **The A1-P2 precedent for secure fields.** `setEntryValue` writes a
    /// typed secure value into the draft while open; `close()` clears every
    /// typed secure value; after close, `setEntryValue` changes nothing.
    ///
    /// Production edit that makes this fail: leave typed secrets in the
    /// closed editor's draft; or accept a write after close.
    @Test func closingTheEditorClearsTypedSecretsAndRefusesLateWrites() throws {
        let fixture = makeFixture()
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "presentAdd presented nothing")
        let secret = X.entryDraft("TOKEN", "", isSecure: true)
        let plain = X.entryDraft("PLAIN", "p")
        editor.draft = X.stdioDraft("s", environment: [secret, plain])

        editor.setEntryValue(kind: .environment, id: secret.id, "typed-secret")
        #expect(editor.draft.environment.first { $0.id == secret.id }?.value == "typed-secret")

        editor.close()
        #expect(editor.isClosed)
        #expect(editor.draft.environment.first { $0.id == secret.id }?.value == "")
        editor.setEntryValue(kind: .environment, id: secret.id, "late")
        #expect(editor.draft.environment.first { $0.id == secret.id }?.value == "")
    }

    private func savedRecord(_ outcome: MCPServerMutationOutcome) -> MCPServerRecord? {
        if case .saved(let record) = outcome { return record }
        return nil
    }

    // MARK: - Amendment 1

    /// **Amendment 1 finding 1, the editor half.** Add `s` with secure
    /// `A="tok-a"` whose first write fails: the editor stays presented,
    /// switches to Edit, and its entry draft is rebased onto the stored
    /// entry's id. A second Save closes it with `Saved s.` and the item
    /// reads `"tok-a"`.
    ///
    /// Production edit that makes this fail: leave the entry drafts'
    /// `existingEntryID` nil after `.savedWithoutSecrets` together with the
    /// registry's `existingEntryID`-only lookup (the retry then deletes the
    /// item it just wrote).
    @Test func partialSaveThenRetrySavesTheSecret() throws {
        let store = FakeMCPServerStore()
        let secure = ScriptedMCPSecureStore()
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()
        let settings = MCPServerSettingsModel(registry: registry, projects: ProjectRegistry(store: StubProjectRegistryStore()), workstreams: WorkstreamRegistry(store: FakeWorkstreamStore()), affectedRunningPaneIDs: { _, _ in [] })

        settings.presentAdd()
        let editor = try #require(settings.editor, "presentAdd presented nothing")
        let entry = X.entryDraft("A", "tok-a", isSecure: true)
        secure.failNextWrite = [X.account(entry.id)]
        editor.draft = X.stdioDraft("s", command: "/bin/echo", environment: [entry])

        settings.saveEditor(ifCurrentIs: editor.presentationID)

        try #require(settings.editor?.presentationID == editor.presentationID, "premise: the partial save keeps the editor open")
        #expect(editor.title == "Edit MCP Server")
        let storedID = try #require(registry.servers.first?.environment.first?.id, "premise: the row was kept")
        #expect(editor.draft.environment.first?.existingEntryID == storedID)

        settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(settings.editor == nil)
        #expect(settings.message == "Saved s.")
        #expect(secure.read(account: X.account(storedID), allowUserInteraction: false) == .success("tok-a"))
    }

    /// **Amendment 1 finding 2, the editor query.** For a record with plain
    /// `FOO` and secure `BAR`: `keepsStoredSecureValue` is false for `FOO`
    /// switched to Secure in the draft, true for `BAR`, and false for a new
    /// secure entry. Only the true case gets the "Leave blank" caption.
    ///
    /// Production edit that makes this fail: answer from the draft's own
    /// `isSecure` and `existingEntryID` (the caption condition at 288695b)
    /// instead of the stored entry.
    @Test func keepsStoredSecureValueFollowsStorageNotTheDraft() throws {
        let foo = X.plain(.environment, "FOO", "bar")
        let bar = X.secure(.environment, "BAR", valueBytes: 3)
        let server = X.stdio("s", environment: [foo, bar])
        let fixture = makeFixture(rows: [server])
        fixture.settings.presentEdit(id: server.id)
        let editor = try #require(fixture.settings.editor, "presentEdit presented nothing")
        let fooDraft = try #require(editor.draft.environment.first { $0.existingEntryID == foo.id }, "premise: FOO's draft")
        let barDraft = try #require(editor.draft.environment.first { $0.existingEntryID == bar.id }, "premise: BAR's draft")
        editor.draft.environment = editor.draft.environment.map { entry in
            var switched = entry
            if entry.id == fooDraft.id { switched.isSecure = true }
            return switched
        }
        let fresh = X.entryDraft("NEW", "", isSecure: true)
        editor.draft.environment.append(fresh)

        #expect(!editor.keepsStoredSecureValue(kind: .environment, id: fooDraft.id))
        #expect(editor.keepsStoredSecureValue(kind: .environment, id: barDraft.id))
        #expect(!editor.keepsStoredSecureValue(kind: .environment, id: fresh.id))
        #expect(!editor.keepsStoredSecureValue(kind: .header, id: barDraft.id))
    }

    /// **Amendment 1 finding 6, A1-R14, the row.** A hand-edited enabled row
    /// named `KlassTerm` cannot be edited or toggled but can be deleted.
    ///
    /// Production edit that makes this fail: report no not-applied reason
    /// for a reserved name, so the row's controls stay enabled.
    @Test func aReservedRowCannotBeEditedOrToggled() throws {
        let fixture = makeFixture(rows: [X.stdio("KlassTerm", command: "/bin/true")])
        let row = try #require(fixture.settings.rows.first, "premise: the row is listed")
        #expect(!row.canEdit)
        #expect(!row.canToggleEnabled)
        #expect(row.canDelete)
    }

    /// **Re-review N2.** After a partial save, entry `A` is stored secure
    /// with NO Keychain item (its write failed) while its sibling `B` was
    /// written. The editor must not offer to "keep" A's stored value:
    /// `keepsStoredSecureValue` is false for A and true for B (the positive
    /// twin), and saving with A blanked stays open with the missing-value
    /// message instead of committing a secure row that every spawn would
    /// then refuse as "not found".
    ///
    /// Production edit that makes this fail: answer
    /// `keepsStoredSecureValue` and the blank-value rule from the stored
    /// row's `isSecure` alone, ignoring the names the last
    /// `.savedWithoutSecrets` reported (the code at a3d78c5).
    @Test func aSecretThatFailedToSaveCannotBeKeptBlank() throws {
        let store = FakeMCPServerStore()
        let secure = ScriptedMCPSecureStore()
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()
        let settings = MCPServerSettingsModel(registry: registry, projects: ProjectRegistry(store: StubProjectRegistryStore()), workstreams: WorkstreamRegistry(store: FakeWorkstreamStore()), affectedRunningPaneIDs: { _, _ in [] })

        settings.presentAdd()
        let editor = try #require(settings.editor, "presentAdd presented nothing")
        let a = X.entryDraft("A", "tok-a", isSecure: true)
        let b = X.entryDraft("B", "tok-b", isSecure: true)
        secure.failNextWrite = [X.account(a.id)]
        editor.draft = X.stdioDraft("s", command: "/bin/echo", environment: [a, b])
        settings.saveEditor(ifCurrentIs: editor.presentationID)
        try #require(settings.editor?.presentationID == editor.presentationID, "premise: the partial save keeps the editor open")
        try #require(secure.read(account: X.account(b.id), allowUserInteraction: false) == .success("tok-b"), "premise: B was written")
        try #require(secure.read(account: X.account(a.id), allowUserInteraction: false) == .failure(.notFound), "premise: A has no Keychain item")
        try #require(registry.servers.first?.environment.first { $0.name == "A" }?.isSecure == true, "premise: A is stored secure")

        #expect(!editor.keepsStoredSecureValue(kind: .environment, id: a.id))
        #expect(editor.keepsStoredSecureValue(kind: .environment, id: b.id))

        editor.setEntryValue(kind: .environment, id: a.id, "")
        editor.setEntryValue(kind: .environment, id: b.id, "")
        settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(settings.editor?.presentationID == editor.presentationID)
        #expect(editor.saveMessage == "Enter a value for A.")
    }
}
