import Foundation
import Testing
@testable import KlassTerm

/// Pins `NewPaneSheetModel`, the New Pane sheet's per-presentation state:
/// the project filter and its threshold, the project selection and when it
/// goes stale, the workstream seed and scroll requests, the MCP draft and
/// the context it was built for, the MCP section's disabled messages, the
/// `MCP Servers…` button's state and summary, the MCP picker modal's seed,
/// refusal and commit, and the Open request. The model is a pure value with no workspace, so each
/// test drives it with fixed project arrays exactly as the sheet's body
/// passes them.
///
/// Fixture (`Fixture`, display order, fixed ids 1-8):
///
/// | Name        | Folder                 |
/// |-------------|------------------------|
/// | Alpha       | /tmp/np/alpha          |
/// | Beta        | /tmp/np/beta           |
/// | Café        | /tmp/np/h-folder       |
/// | Docs        | /tmp/np/klassterm-docs |
/// | Émile Tools | /tmp/np/emile-tools    |
/// | Gamma       | /tmp/np/gamma          |
/// | Omega       | /tmp/np/omega          |
/// | Zeta        | /tmp/np/zeta           |
///
/// `all8` is that list; `seven` drops Zeta. The filter `"e"` matches Beta,
/// Café, Docs (folder), Émile Tools, Omega and Zeta, and not Alpha or
/// Gamma, so its first visible match is Beta while the first project
/// overall is Alpha: that is the discriminant for the filter fallback.
///
/// Every expected value is a literal; none is computed by the model.
@Suite("New Pane sheet model")
struct NewPaneSheetModelTests {
    private struct Fixture {
        let alpha: ProjectRecord
        let beta: ProjectRecord
        let cafe: ProjectRecord
        let docs: ProjectRecord
        let emile: ProjectRecord
        let gamma: ProjectRecord
        let omega: ProjectRecord
        let zeta: ProjectRecord
        let w1: WorkstreamID
        let w2: WorkstreamID
        /// A server id for drafts that must differ from the default draft.
        let serverID: UUID

        var all8: [ProjectRecord] { [alpha, beta, cafe, docs, emile, gamma, omega, zeta] }
        var seven: [ProjectRecord] { [alpha, beta, cafe, docs, emile, gamma, omega] }

        init() throws {
            func project(_ n: Int, _ folder: String, _ name: String) throws -> ProjectRecord {
                let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000\(n)"))
                return ProjectRecord(
                    id: id, folderPath: folder, displayName: name, addedAt: Date(timeIntervalSince1970: 0)
                )
            }
            alpha = try project(1, "/tmp/np/alpha", "Alpha")
            beta = try project(2, "/tmp/np/beta", "Beta")
            // Precomposed U+00E9 and U+00C9, written as escapes so an editor
            // cannot silently change the normalisation.
            cafe = try project(3, "/tmp/np/h-folder", "Caf\u{E9}")
            docs = try project(4, "/tmp/np/klassterm-docs", "Docs")
            emile = try project(5, "/tmp/np/emile-tools", "\u{C9}mile Tools")
            gamma = try project(6, "/tmp/np/gamma", "Gamma")
            omega = try project(7, "/tmp/np/omega", "Omega")
            zeta = try project(8, "/tmp/np/zeta", "Zeta")
            let w1Raw = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000101"))
            let w2Raw = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000102"))
            w1 = WorkstreamID(w1Raw)
            w2 = WorkstreamID(w2Raw)
            serverID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000201"))
        }

        func context(_ project: ProjectRecord, _ workstreamID: WorkstreamID) -> NewPaneMCPDraftContext {
            NewPaneMCPDraftContext(projectID: project.id, folderPath: project.folderPath, workstreamID: workstreamID)
        }

        func choice(_ id: UUID) -> SessionMCPServerChoice {
            SessionMCPServerChoice(
                id: id, name: "fixture", scope: .global, scopeLabel: "Global",
                isEligible: true, updatedAt: Date(timeIntervalSince1970: 0)
            )
        }
    }

    private let f: Fixture

    /// Premise checks shared by every test: `ProjectRecord.init` standardizes
    /// its folder path, so the literal paths below are confirmed to survive
    /// it, and the fixture really is in the display order the sheet passes.
    init() throws {
        f = try Fixture()
        try #require(
            f.all8.map(\.folderPath) == [
                "/tmp/np/alpha", "/tmp/np/beta", "/tmp/np/h-folder", "/tmp/np/klassterm-docs",
                "/tmp/np/emile-tools", "/tmp/np/gamma", "/tmp/np/omega", "/tmp/np/zeta",
            ],
            "premise: ProjectRecord keeps the fixture's literal folder paths"
        )
        try #require(Set(f.all8.map(\.id)).count == 8, "premise: the eight fixture ids are distinct")
        try #require(f.w1 != f.w2, "premise: the two workstream ids differ")
        try #require(
            ProjectRecord.displayOrdered(f.all8, locale: Locale(identifier: "en_US")).map(\.id) == f.all8.map(\.id),
            "premise: the fixture is already in display order"
        )
    }

    // MARK: - Filter threshold and matcher

    /// Row M1 (R8). Production edit that makes this fail: compare with `>`
    /// instead of `>=` (the field appears at 9, not 8), or change
    /// `filterThreshold` from 8.
    @Test func filterAppearsAtEightNotSeven() {
        #expect([0, 7, 8, 9].map { NewPaneSheetModel.showsFilter(projectCount: $0) } == [false, false, true, true])
        #expect(NewPaneSheetModel.filterThreshold == 8)
    }

    /// Row M2 (Q7). Each filter is run over all eight projects, so a match
    /// on the wrong project fails as surely as a missing one. "klassterm"
    /// appears only in Docs's folder name; "cafe" only in Café's display
    /// name (its folder is "h-folder"); "np" only in the parent folder.
    ///
    /// Production edit that makes this fail: drop `.diacriticInsensitive`
    /// or `.caseInsensitive`, stop testing the folder's last path
    /// component, or test the whole `folderPath` instead (then "np"
    /// matches all eight).
    @Test func matchesNameOrFolderNameIgnoringCaseAndDiacritics() {
        func matching(_ filter: String) -> [UUID] {
            f.all8.filter { NewPaneSheetModel.matches($0, filter: filter) }.map(\.id)
        }
        #expect(matching("zeta") == [f.zeta.id])
        #expect(matching("cafe") == [f.cafe.id])
        #expect(matching("CAF\u{C9}") == [f.cafe.id])
        #expect(matching("klassterm") == [f.docs.id])
        #expect(matching("tools") == [f.emile.id])
        #expect(matching("np") == [])
    }

    /// Row M3 (R7, the matcher's trailing-junk row). Production edit that
    /// makes this fail: match the untrimmed text (then "  emile  " matches
    /// nothing and "   " hides every row), or split the text into words
    /// and match any of them (then "emile x" matches Émile Tools).
    @Test func matcherTrimsAndTreatsBlankAsNoFilter() {
        #expect(NewPaneSheetModel.matches(f.emile, filter: "  emile  "))
        #expect(NewPaneSheetModel.matches(f.alpha, filter: ""))
        #expect(NewPaneSheetModel.matches(f.alpha, filter: "   "))
        #expect(!NewPaneSheetModel.matches(f.emile, filter: "emile x"))

        var model = NewPaneSheetModel()
        model.setFilterText("   ", projects: f.all8)
        #expect(model.filterText == "   ")
        #expect(model.visibleProjects(f.all8).map(\.id) == f.all8.map(\.id))
    }

    /// Row M4 (R9, safety property S3). The count drops from 8 to 7 while
    /// "alpha" is stored: rows are unfiltered even before
    /// `projectCountDidChange` clears the text.
    ///
    /// Production edit that makes this fail: apply `filterText` in
    /// `visibleProjects` regardless of `showsFilter(projects.count)`, or
    /// make `projectCountDidChange` keep the text below the threshold.
    @Test func hiddenFilterNeverHidesRows() throws {
        var model = NewPaneSheetModel()
        model.setFilterText("alpha", projects: f.all8)
        try #require(
            model.visibleProjects(f.all8).map(\.id) == [f.alpha.id],
            "positive control: at eight projects the filter applies"
        )

        #expect(model.filterText == "alpha")
        #expect(model.visibleProjects(f.seven).map(\.id) == f.seven.map(\.id))

        model.projectCountDidChange(7)
        #expect(model.filterText == "")
    }

    // MARK: - Filter and selection (amendment 1, Q2)

    /// Row M5 (R5, R5c; safety properties S1, S2). Alpha is selected with a
    /// draft built for it; "e" hides Alpha, so the selection moves to Beta,
    /// the first visible match, not Alpha's neighbour or the first project
    /// overall. Until the sheet reinstalls the draft, Open refuses: the
    /// draft is still Alpha's. Clearing the filter keeps Beta.
    ///
    /// Production edit that makes this fail: skip the fallback in
    /// `setFilterText` (the selection becomes nil), fall back to
    /// `projects.first` instead of `visibleProjects(projects).first` (it
    /// stays Alpha), drop the `draftContext` comparison in `openRequest`,
    /// or restore the pre-filter selection when the filter is cleared.
    @Test func filterHidingTheSelectionSelectsTheFirstVisibleMatch() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        let draft = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        model.installDraft(draft, choices: [], for: f.context(f.alpha, f.w1))
        try #require(model.currentProject(in: f.all8)?.id == f.alpha.id, "positive control: Alpha is selected")
        try #require(
            model.openRequest(projects: f.all8, workstreamID: f.w1)?.project.id == f.alpha.id,
            "positive control: Alpha's draft opens Alpha"
        )

        #expect(model.setFilterText("e", projects: f.all8) == true)
        #expect(model.selection == NewPaneProjectSelection(projectID: f.beta.id, folderPath: "/tmp/np/beta"))
        #expect(model.requiredDraftContext(projects: f.all8, workstreamID: f.w1) == f.context(f.beta, f.w1))
        #expect(model.draftContext == f.context(f.alpha, f.w1))
        #expect(model.openRequest(projects: f.all8, workstreamID: f.w1) == nil)

        #expect(model.setFilterText("", projects: f.all8) == false)
        #expect(model.selection?.projectID == f.beta.id)
    }

    /// Row M5b (R25). Add Folder clears the filter before seeding the new
    /// project, so a project the filter hid is selected.
    ///
    /// Production edit that makes this fail: make `clearFilter` a no-op,
    /// or have `seed` snapshot from a list still filtered by stale text.
    @Test func clearFilterThenSeedSelectsAProjectTheFilterHid() throws {
        var model = NewPaneSheetModel()
        model.setFilterText("beta", projects: f.all8)
        try #require(model.visibleProjects(f.all8).map(\.id) == [f.beta.id], "positive control: the filter hides Alpha")

        model.clearFilter()
        #expect(model.filterText == "")
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        #expect(model.currentProject(in: f.all8)?.id == f.alpha.id)
    }

    /// Row M5c (R5b, R5c). Text matching nothing clears the selection and
    /// leaves no draft context; clearing the text does not bring the old
    /// selection back.
    ///
    /// Production edit that makes this fail: keep a hidden selection when
    /// nothing matches, or restore the pre-filter selection on clear.
    @Test func filterMatchingNothingClearsTheSelectionAndClearingDoesNotRestore() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        try #require(model.selection?.projectID == f.alpha.id, "positive control: Alpha is selected")

        #expect(model.setFilterText("zzz", projects: f.all8) == true)
        #expect(model.selection == nil)
        #expect(model.requiredDraftContext(projects: f.all8, workstreamID: f.w1) == nil)

        #expect(model.setFilterText("", projects: f.all8) == false)
        #expect(model.selection == nil)
    }

    /// Row M6 (R5d). A filter that still shows the selection changes
    /// nothing: no selection change is reported, so the sheet keeps the
    /// draft.
    ///
    /// Production edit that makes this fail: always reselect the first
    /// visible match on a filter edit, or always return true.
    @Test func filterKeepingTheSelectionKeepsIt() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        let draft = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        model.installDraft(draft, choices: [], for: f.context(f.alpha, f.w1))
        try #require(model.selection?.projectID == f.alpha.id, "positive control: Alpha is selected")

        #expect(model.setFilterText("alp", projects: f.all8) == false)
        #expect(model.filterText == "alp")
        #expect(model.selection == NewPaneProjectSelection(projectID: f.alpha.id, folderPath: "/tmp/np/alpha"))
        #expect(model.mcpDraft == draft)
        #expect(model.openRequest(projects: f.all8, workstreamID: f.w1)?.draft == draft)
    }

    /// Row M7 (R5b). Production edit that makes this fail: show the
    /// untrimmed text in the message, use straight quotes, or let a filter
    /// with no match fall back to showing every row.
    @Test func filterMatchingNothing() throws {
        var model = NewPaneSheetModel()
        try #require(model.visibleProjects(f.all8).count == 8, "positive control: no filter shows every row")

        model.setFilterText("zzz", projects: f.all8)
        #expect(model.filterText == "zzz")
        #expect(model.visibleProjects(f.all8).isEmpty)
        #expect(NewPaneSheetModel.noMatchMessage(filter: " zzz ") == "No projects match \u{201C}zzz\u{201D}.")
    }

    /// Row M8 (R1, R41). Seeds and real filter edits request a scroll; a
    /// user click and a repeated identical text do not.
    ///
    /// Production edit that makes this fail: increment `scrollRequest` in
    /// `select` (a click would scroll the list), skip it in `seed` or
    /// `setFilterText`, or touch `seededWorkstreamID` in `select`.
    @Test func seedAndFilterRequestScrollButClickDoesNot() throws {
        var model = NewPaneSheetModel()
        try #require(model.scrollRequest == 0, "premise: a fresh model has requested no scroll")

        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        #expect(model.scrollRequest == 1)

        model.select(projectID: f.beta.id, in: f.all8)
        #expect(model.selection == NewPaneProjectSelection(projectID: f.beta.id, folderPath: "/tmp/np/beta"))
        #expect(model.scrollRequest == 1)
        #expect(model.seededWorkstreamID == f.w1)

        model.setFilterText("b", projects: f.all8)
        #expect(model.scrollRequest == 2)
        #expect(model.selection?.projectID == f.beta.id)

        model.setFilterText("b", projects: f.all8)
        #expect(model.scrollRequest == 2)
    }

    /// Row M9 (R1, R36 as rewritten). A workstream change whose default the
    /// active filter hides, or with no default, selects the first visible
    /// match; with nothing matching it selects nothing. The filter is never
    /// cleared by a seed.
    ///
    /// Production edit that makes this fail: skip the fallback in `seed`
    /// (the selection becomes nil), let `seed` keep the previous selection
    /// when the default is hidden or nil (it stays Omega), clear the filter
    /// in `seed`, or skip the scroll request.
    @Test func seedOfAProjectTheFilterHidesSelectsTheFirstMatch() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        try #require(model.selection?.projectID == f.alpha.id, "positive control: with no filter the default is selected")

        model.setFilterText("e", projects: f.all8)
        try #require(model.selection?.projectID == f.beta.id, "premise: the filter moved the selection to Beta")

        let before = model.scrollRequest
        model.seed(projectID: f.alpha.id, workstreamID: f.w2, in: f.all8)
        #expect(model.selection == NewPaneProjectSelection(projectID: f.beta.id, folderPath: "/tmp/np/beta"))
        #expect(model.seededWorkstreamID == f.w2)
        #expect(model.scrollRequest == before + 1)
        #expect(model.filterText == "e")

        // A nil default under the filter: the first match, not the
        // previous (still visible) selection.
        model.select(projectID: f.omega.id, in: f.all8)
        try #require(model.selection?.projectID == f.omega.id, "premise: Omega is visible under \"e\" and selected")
        model.seed(projectID: nil, workstreamID: f.w1, in: f.all8)
        #expect(model.selection?.projectID == f.beta.id)

        model.setFilterText("zzz", projects: f.all8)
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        #expect(model.selection == nil)
        #expect(model.seededWorkstreamID == f.w1)
    }

    // MARK: - Seed tracking and staleness

    /// Row M10 (R1, R2; safety property S9). Production edit that makes
    /// this fail: `needsReseed` returns false whenever a selection exists
    /// (a workstream change would carry the previous seed), or `seed`
    /// does not record its workstream.
    @Test func needsReseedTracksTheSeededWorkstream() throws {
        var model = NewPaneSheetModel()
        #expect(model.needsReseed(for: f.w1) == true)

        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        try #require(model.seededWorkstreamID == f.w1, "premise: the seed recorded its workstream")
        #expect(model.needsReseed(for: f.w2) == true)
        #expect(model.needsReseed(for: nil) == true)
        #expect(model.needsReseed(for: f.w1) == false)

        model.seed(projectID: nil, workstreamID: nil, in: f.all8)
        #expect(model.selection == nil)
        #expect(model.needsReseed(for: f.w1) == true)
        #expect(model.needsReseed(for: nil) == false)
    }

    /// Row M11 (R14, R15, R16; safety property S2). The model holds only
    /// the id and the folder path, so a rename keeps the selection current,
    /// while a repointed or deleted project makes it stale.
    ///
    /// Production edit that makes this fail: compare the display name in
    /// `currentProject` (a rename goes stale), compare only the id (a
    /// repointed folder stays current), or return the snapshot instead of
    /// the record from `projects` (the renamed label is lost).
    @Test func staleSelectionIsNotCurrent() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        try #require(model.currentProject(in: f.all8)?.id == f.alpha.id, "positive control: Alpha is current")
        #expect(model.selectionIsStale(in: f.all8) == false)

        let renamed = [ProjectRecord(id: f.alpha.id, folderPath: "/tmp/np/alpha", displayName: "Alpha Two")]
            + f.all8.dropFirst()
        #expect(model.currentProject(in: renamed)?.displayName == "Alpha Two")
        #expect(model.selectionIsStale(in: renamed) == false)

        let repointed = [ProjectRecord(id: f.alpha.id, folderPath: "/tmp/np/alpha-moved", displayName: "Alpha")]
            + f.all8.dropFirst()
        #expect(model.currentProject(in: repointed) == nil)
        #expect(model.selectionIsStale(in: repointed) == true)

        let deleted = Array(f.all8.dropFirst())
        #expect(model.currentProject(in: deleted) == nil)
        #expect(model.selectionIsStale(in: deleted) == true)
        #expect(model.currentProject(in: []) == nil)
        #expect(model.selectionIsStale(in: []) == true)

        #expect(model.selection == NewPaneProjectSelection(projectID: f.alpha.id, folderPath: "/tmp/np/alpha"))
    }

    // MARK: - Draft context and Open

    /// Row M12. Production edit that makes this fail: return a context for
    /// the selection alone when the workstream is nil, or for a workstream
    /// with no selection, or take the folder path from somewhere other than
    /// the current project.
    @Test func draftContextNeedsWorkstreamAndProject() {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        #expect(
            model.requiredDraftContext(projects: f.all8, workstreamID: f.w1)
                == NewPaneMCPDraftContext(projectID: f.alpha.id, folderPath: "/tmp/np/alpha", workstreamID: f.w1)
        )
        #expect(model.requiredDraftContext(projects: f.all8, workstreamID: nil) == nil)

        let unselected = NewPaneSheetModel()
        #expect(unselected.requiredDraftContext(projects: f.all8, workstreamID: f.w1) == nil)
    }

    /// Row M13 (safety property S1). A draft built for (Alpha, w1) is never
    /// sent to w2 for a conversational pane; a Terminal pane ignores the
    /// draft, so it may open into w2.
    ///
    /// Production edit that makes this fail: drop the `draftContext`
    /// comparison from `openRequest` (w2 gets Alpha/w1's draft), apply it
    /// to Terminal panes too, or return a default draft instead of
    /// `mcpDraft`.
    @Test func openRequestRefusesADraftBuiltForAnotherContext() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        let draft = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        model.installDraft(draft, choices: [], for: f.context(f.alpha, f.w1))

        #expect(
            model.openRequest(projects: f.all8, workstreamID: f.w1)
                == NewPaneOpenRequest(project: f.alpha, workstreamID: f.w1, paneType: .cli(.claude), draft: draft)
        )
        #expect(model.openRequest(projects: f.all8, workstreamID: f.w2) == nil)

        model.paneType = .cli(.shell)
        let shellRequest = try #require(model.openRequest(projects: f.all8, workstreamID: f.w2))
        #expect(shellRequest.workstreamID == f.w2)
        #expect(shellRequest.paneType == .cli(.shell))
        #expect(shellRequest.draft == draft)

        model.paneType = .apiChat
        #expect(model.openRequest(projects: f.all8, workstreamID: f.w2)?.workstreamID == f.w2)
    }

    /// Row M14 (R11, R12, R13). The draft survives a round trip through
    /// every pane type.
    ///
    /// Production edit that makes this fail: reset `mcpDraft` or
    /// `draftContext` when `paneType` changes (for example in a `didSet`).
    @Test func typeSwitchKeepsTheDraft() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        let draft = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        model.installDraft(draft, choices: [f.choice(f.serverID)], for: f.context(f.alpha, f.w1))
        try #require(model.mcpDraft == draft, "positive control: the draft is installed")

        let round: [NewPaneType] = [.cli(.codex), .cli(.shell), .apiChat, .cli(.claude)]
        for type in round {
            model.paneType = type
            #expect(model.mcpDraft == draft)
            #expect(model.draftContext == f.context(f.alpha, f.w1))
            #expect(model.openRequest(projects: f.all8, workstreamID: f.w1)?.draft == draft)
            #expect(model.openRequest(projects: f.all8, workstreamID: f.w1)?.paneType == type)
        }
    }

    // MARK: - MCP section

    /// Row M15 (R3, R4, R12, R14, R20). Precedence: pane type, then
    /// workstream, then a current project. The messages are literals here,
    /// not the model's statics.
    ///
    /// Production edit that makes this fail: check the project before the
    /// pane type, treat Codex as conversation-less, accept a stale
    /// selection as a project, or change any message text.
    @Test func sectionStatePrecedence() throws {
        #expect(NewPaneSheetModel.noWorkstreamMessage == "Choose a workstream to set MCP servers.")
        #expect(NewPaneSheetModel.noProjectMessage == "Select a project to choose its MCP servers.")
        #expect(
            NewPaneSheetModel.noConversationMessage(for: .cli(.shell))
                == "Terminal panes do not use session MCP servers."
        )

        var model = NewPaneSheetModel()
        model.paneType = .cli(.shell)
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: nil)
            == .disabled("Terminal panes do not use session MCP servers."))
        model.paneType = .cli(.claude)
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: nil)
            == .disabled("Choose a workstream to set MCP servers."))
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: f.w1)
            == .disabled("Select a project to choose its MCP servers."))

        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: f.w1) == .enabled)
        model.paneType = .cli(.codex)
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: f.w1) == .enabled)
        model.paneType = .apiChat
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: f.w1)
            == .disabled("API Chat panes do not use session MCP servers."))
        model.paneType = .cli(.shell)
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: f.w1)
            == .disabled("Terminal panes do not use session MCP servers."))

        model.paneType = .cli(.claude)
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: nil)
            == .disabled("Choose a workstream to set MCP servers."))
        let repointed = [ProjectRecord(id: f.alpha.id, folderPath: "/tmp/np/alpha-moved", displayName: "Alpha")]
            + f.all8.dropFirst()
        #expect(model.mcpSectionState(projects: repointed, workstreamID: f.w1)
            == .disabled("Select a project to choose its MCP servers."))
    }

    /// Row M16, rewritten for the MCP picker modal (N8, R19). The picker's
    /// Reset to Inherited is enabled only when it would change the copy (it
    /// is not already inherited), the catalog can supply the inherited set,
    /// and no refusal is showing. The context and Terminal clauses of the
    /// old instance check moved: the context to `mcpEditRefusal` (M28) and
    /// `isBlocked`, the Terminal clause to `mcpButtonState` (M25: the modal
    /// cannot open for Terminal).
    ///
    /// Production edit that makes this fail: ignore `isBlocked` (Reset
    /// rewrites a copy whose context is gone), ignore `catalogUnavailable`,
    /// enable it for an inherited draft, or disable it for an explicit
    /// selection.
    @Test func resetEnablementInTheEditor() throws {
        typealias M = NewPaneSheetModel
        try #require(
            SessionMCPSelectionDraft().selection == .explicit([]),
            "premise: the default draft is the explicit empty selection, not inherited"
        )
        try #require(
            M.canResetToInherited(draft: SessionMCPSelectionDraft(), catalogUnavailable: false, isBlocked: false) == true,
            "positive control: an explicit empty copy can be reset"
        )

        let checked = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        #expect(M.canResetToInherited(draft: checked, catalogUnavailable: false, isBlocked: false) == true)
        #expect(M.canResetToInherited(draft: SessionMCPSelectionDraft(), catalogUnavailable: true, isBlocked: false) == false)
        #expect(M.canResetToInherited(draft: SessionMCPSelectionDraft(), catalogUnavailable: false, isBlocked: true) == false)
        #expect(
            M.canResetToInherited(
                draft: SessionMCPSelectionDraft(selection: .inherited), catalogUnavailable: false, isBlocked: false
            ) == false
        )
    }

    /// Row M17 (R4). Installing with no context empties the draft, the
    /// choices and the context together.
    ///
    /// Production edit that makes this fail: leave `mcpChoices` or
    /// `draftContext` in place when the context is nil.
    @Test func installingNoContextClearsDraftAndChoices() throws {
        var model = NewPaneSheetModel()
        let draft = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        model.installDraft(draft, choices: [f.choice(f.serverID)], for: f.context(f.alpha, f.w1))
        try #require(model.mcpDraft == draft, "positive control: the draft is installed")
        try #require(model.mcpChoices.map(\.id) == [f.serverID], "positive control: the choice is installed")
        try #require(model.draftContext == f.context(f.alpha, f.w1), "positive control: the context is installed")

        model.installDraft(SessionMCPSelectionDraft(), choices: [], for: nil)
        #expect(model.mcpDraft == SessionMCPSelectionDraft())
        #expect(model.mcpChoices.isEmpty)
        #expect(model.draftContext == nil)
    }

    // MARK: - Double-click and project count

    /// Row M18 (R28, R4). Only a double-click on the one selected row opens.
    ///
    /// Production edit that makes this fail: accept any id set containing
    /// the selection (a multi-row double-click opens), or accept a set
    /// whose single id is not the selection.
    @Test func primaryActionOnlyOnTheSingleSelectedRow() {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        #expect(model.isPrimaryAction(on: [f.alpha.id]) == true)
        #expect(model.isPrimaryAction(on: [f.beta.id]) == false)
        #expect(model.isPrimaryAction(on: []) == false)
        #expect(model.isPrimaryAction(on: [f.alpha.id, f.beta.id]) == false)

        model.select(projectID: nil, in: f.all8)
        #expect(model.selection == nil)
        #expect(model.isPrimaryAction(on: [f.alpha.id]) == false)
    }

    /// Row M19 (R9, R10). Production edit that makes this fail: clear the
    /// text at the threshold itself (8), keep it below it, or leave the
    /// filter field's old text to reappear when the count returns to 8.
    @Test func projectCountAtThresholdKeepsFilter() throws {
        var model = NewPaneSheetModel()
        model.setFilterText("a", projects: f.all8)
        try #require(model.filterText == "a", "positive control: the text is stored")

        model.projectCountDidChange(9)
        #expect(model.filterText == "a")
        model.projectCountDidChange(8)
        #expect(model.filterText == "a")
        model.projectCountDidChange(7)
        #expect(model.filterText == "")

        #expect(model.visibleProjects(f.all8).map(\.id) == f.all8.map(\.id))
    }

    // MARK: - Amendment 1 rows

    /// Row M20 (R5e). With nothing selected, an active filter selects its
    /// first match; whitespace-only text is not active, and below the
    /// threshold the text is ignored.
    ///
    /// Production edit that makes this fail: gate the fallback on an
    /// existing selection (nothing is selected), treat untrimmed
    /// whitespace as an active filter, or apply the fallback below the
    /// threshold.
    @Test func blankSelectionTakesTheFirstMatchOnlyUnderAnActiveFilter() {
        var active = NewPaneSheetModel()
        #expect(active.setFilterText("omega", projects: f.all8) == true)
        #expect(active.selection?.projectID == f.omega.id)

        var blank = NewPaneSheetModel()
        #expect(blank.setFilterText("   ", projects: f.all8) == false)
        #expect(blank.filterText == "   ")
        #expect(blank.selection == nil)

        var belowThreshold = NewPaneSheetModel()
        #expect(belowThreshold.setFilterText("omega", projects: f.seven) == false)
        #expect(belowThreshold.filterText == "omega")
        #expect(belowThreshold.selection == nil)
        #expect(belowThreshold.visibleProjects(f.seven).map(\.id) == f.seven.map(\.id))
    }

    /// Row M21 (R5f). A user deselect under the filter stays empty until
    /// the text really changes; a user click cannot select a hidden row.
    ///
    /// Production edit that makes this fail: apply the fallback in
    /// `select`, drop the same-text early return in `setFilterText` (the
    /// binding re-setting "e" would reselect Beta and scroll), or let
    /// `select` snapshot from `projects` instead of the visible rows.
    @Test func userDeselectUnderAFilterStaysDeselected() throws {
        var model = NewPaneSheetModel()
        model.setFilterText("e", projects: f.all8)
        try #require(model.selection?.projectID == f.beta.id, "positive control: the filter selected Beta")

        model.select(projectID: nil, in: f.all8)
        #expect(model.selection == nil)
        model.select(projectID: f.alpha.id, in: f.all8)
        #expect(model.selection == nil)

        let before = model.scrollRequest
        #expect(model.setFilterText("e", projects: f.all8) == false)
        #expect(model.selection == nil)
        #expect(model.scrollRequest == before)

        model.setFilterText("ez", projects: f.all8)
        #expect(model.selection == nil)
        #expect(model.setFilterText("et", projects: f.all8) == true)
        #expect(model.selection?.projectID == f.beta.id)
    }

    /// Row M22 (R14b). A stale selection counts as hidden on the next
    /// filter edit, so it moves to the first visible match and stops being
    /// stale.
    ///
    /// Amendment 1 used Alpha repointed to "/tmp/np/alpha-moved" here, but
    /// that folder name contains "e", so the moved Alpha is itself the
    /// first match. The first arm uses "/tmp/np/alpha-2", which does not;
    /// the second arm keeps "alpha-moved" and pins that the same project
    /// is recaptured at its new path.
    ///
    /// Production edit that makes this fail: gate the fallback on a hidden
    /// selection only (`selection` is still in `visibleProjects` by id)
    /// rather than on `currentProject == nil`, so a stale selection is
    /// kept; or fall back to `projects.first`.
    @Test func staleSelectionMovesToTheFirstMatchOnAFilterEdit() throws {
        let movedOut = ProjectRecord(id: f.alpha.id, folderPath: "/tmp/np/alpha-2", displayName: "Alpha")
        try #require(
            !movedOut.folderPath.contains("e") && !movedOut.displayName.lowercased().contains("e"),
            "premise: the repointed Alpha does not match \"e\""
        )
        let repointed = [movedOut] + f.all8.dropFirst()

        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        try #require(model.selectionIsStale(in: repointed), "positive control: the selection is stale")

        #expect(model.setFilterText("e", projects: repointed) == true)
        #expect(model.selection == NewPaneProjectSelection(projectID: f.beta.id, folderPath: "/tmp/np/beta"))
        #expect(model.selectionIsStale(in: repointed) == false)

        let movedIn = ProjectRecord(id: f.alpha.id, folderPath: "/tmp/np/alpha-moved", displayName: "Alpha")
        let repointedMatching = [movedIn] + f.all8.dropFirst()
        var recapture = NewPaneSheetModel()
        recapture.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        try #require(recapture.selectionIsStale(in: repointedMatching), "positive control: the selection is stale")

        #expect(recapture.setFilterText("e", projects: repointedMatching) == true)
        #expect(recapture.selection == NewPaneProjectSelection(projectID: f.alpha.id, folderPath: "/tmp/np/alpha-moved"))
        #expect(recapture.selectionIsStale(in: repointedMatching) == false)
    }

    // MARK: - Amendment 2 rows

    /// Row M23 (R49, R14; Amendment 2, finding 11). The filter "caf"
    /// matches only Café, so the fallback selects it. Renaming Café to
    /// "Hotel" at the same id and folder hides it from the filter without
    /// making it stale: no project is current (no highlight, MCP shows the
    /// no-project message), but the selection is still valid, so the sheet
    /// shows no `.staleProject` error.
    ///
    /// Production edit that makes this fail: have `selectionIsStale` check
    /// only visible rows (`return !visibleProjects(projects).contains {`).
    @Test func filterHidingAValidSelectionIsNotStale() throws {
        var model = NewPaneSheetModel()
        #expect(model.setFilterText("caf", projects: f.all8) == true)
        try #require(model.currentProject(in: f.all8)?.id == f.cafe.id, "positive control: the filter selected Café")

        let hotel = ProjectRecord(
            id: f.cafe.id, folderPath: "/tmp/np/h-folder", displayName: "Hotel", addedAt: Date(timeIntervalSince1970: 0)
        )
        let renamed = [f.alpha, f.beta, hotel, f.docs, f.emile, f.gamma, f.omega, f.zeta]
        try #require(hotel.folderPath == "/tmp/np/h-folder", "premise: the renamed project keeps Café's folder")
        try #require(renamed.count == 8, "premise: eight projects, so the filter is active")
        try #require(model.visibleProjects(renamed).isEmpty, "premise: the filter hides the renamed project")

        #expect(model.currentProject(in: renamed) == nil)
        #expect(model.selectionIsStale(in: renamed) == false)
        #expect(
            model.mcpSectionState(projects: renamed, workstreamID: f.w1)
                == .disabled("Select a project to choose its MCP servers.")
        )
    }

    // MARK: - MCP picker modal rows

    // Literals used below, each with its provenance outside the function
    // under test:
    // - "Terminal panes do not use session MCP servers." and "API Chat
    //   panes do not use session MCP servers.": `noConversationMessage`,
    //   pinned by M15.
    // - "Could not load the KlassTerm MCP servers.":
    //   `PaneMCPSelectionError.catalogUnavailable.message`
    //   (`SessionMCPSelection.swift`).
    // - "No KlassTerm MCP servers are available. Add or enable one in
    //   Settings > MCP Servers.": Amendment 3's empty-catalog text,
    //   formerly pinned by M24.
    // - "Choose a workstream to set MCP servers." and "Select a project to
    //   choose its MCP servers.": pinned by M15.
    // - "The project or workstream changed. Choose MCP servers again." and
    //   the summaries "Inherited" and "None": this run's plan (decisions 3
    //   and 6, section 5.2), approved by Corey (Q3).
    // - A named summary (review finding 10, Corey 2026-12-19, replacing
    //   Q3's "1 selected" / "N selected"): the selected choices' names in
    //   catalog order joined with ", ", each followed by its definition-ID
    //   label in parentheses when it has one; "N selected" (the count of
    //   selected ids) only when a selected id has no choice to name it.
    //   The label text "Definition ID <uuid>" is
    //   `MCPServerRegistry.duplicateDefinitionLabels`'s format.

    private static let terminalMessage = "Terminal panes do not use session MCP servers."
    private static let apiChatMessage = "API Chat panes do not use session MCP servers."
    private static let unavailableMessage = "Could not load the KlassTerm MCP servers."
    private static let emptyMessage =
        "No KlassTerm MCP servers are available. Add or enable one in Settings > MCP Servers."
    private static let noWorkstream = "Choose a workstream to set MCP servers."
    private static let noProject = "Select a project to choose its MCP servers."
    private static let contextChanged = "The project or workstream changed. Choose MCP servers again."
    private static let github201 = "github (Definition ID 00000000-0000-0000-0000-000000000201)"
    private static let github203 = "github (Definition ID 00000000-0000-0000-0000-000000000203)"

    /// The named catalog for the summary rows, in the catalog's order
    /// (production sorts choices by name, scope label, then id): two
    /// servers named "github" told apart by their definition-ID labels,
    /// then "linear" (no label). `missingID` names no choice.
    private struct NamedCatalog {
        let github201: SessionMCPServerChoice
        let github203: SessionMCPServerChoice
        let linear202: SessionMCPServerChoice
        let missingID: UUID

        var choices: [SessionMCPServerChoice] { [github201, github203, linear202] }
    }

    /// Builds `NamedCatalog` after premise checks: the four ids are
    /// distinct, the first id is the fixture's `serverID`, and the catalog
    /// order differs from id order (201, 203, 202 against 201, 202, 203),
    /// so a summary in id order cannot pass for catalog order.
    private func namedCatalog() throws -> NamedCatalog {
        func choice(_ id: UUID, _ name: String, label: String?) -> SessionMCPServerChoice {
            SessionMCPServerChoice(
                id: id, name: name, scope: .global, scopeLabel: "Global",
                isEligible: true, updatedAt: Date(timeIntervalSince1970: 0), definitionIDLabel: label
            )
        }
        let id201 = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000201"))
        let id202 = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000202"))
        let id203 = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000203"))
        let id204 = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000204"))
        try #require(Set([id201, id202, id203, id204]).count == 4, "premise: the four server ids are distinct")
        try #require(id201 == f.serverID, "premise: the first catalog id is the fixture's serverID")
        let catalog = NamedCatalog(
            github201: choice(id201, "github", label: "Definition ID 00000000-0000-0000-0000-000000000201"),
            github203: choice(id203, "github", label: "Definition ID 00000000-0000-0000-0000-000000000203"),
            linear202: choice(id202, "linear", label: nil),
            missingID: id204
        )
        try #require(
            catalog.choices.map(\.id) == [id201, id203, id202],
            "premise: the catalog order is 201, 203, 202, not id order"
        )
        return catalog
    }

    /// A second server id, distinct from the fixture's `serverID`.
    private func secondServerID() throws -> UUID {
        let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000202"))
        try #require(id != f.serverID, "premise: the two server ids differ")
        return id
    }

    /// Alpha repointed to another folder at the same id (Change Folder):
    /// no longer the same selection.
    private func repointedProjects() -> [ProjectRecord] {
        [ProjectRecord(
            id: f.alpha.id, folderPath: "/tmp/np/alpha-moved", displayName: "Alpha",
            addedAt: Date(timeIntervalSince1970: 0)
        )] + f.all8.dropFirst()
    }

    /// Alpha renamed at the same id and folder: still the same selection.
    private func renamedProjects() -> [ProjectRecord] {
        [ProjectRecord(
            id: f.alpha.id, folderPath: "/tmp/np/alpha", displayName: "Alpha Two",
            addedAt: Date(timeIntervalSince1970: 0)
        )] + f.all8.dropFirst()
    }

    /// A model with Alpha seeded for w1 and `draft` installed for
    /// (Alpha, w1) with one choice, after premise checks that the fixture
    /// really is in that state.
    private func alphaModel(draft: SessionMCPSelectionDraft, choices: [SessionMCPServerChoice]) throws -> NewPaneSheetModel {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        model.installDraft(draft, choices: choices, for: f.context(f.alpha, f.w1))
        try #require(model.draftContext == f.context(f.alpha, f.w1), "premise: the draft is built for (Alpha, w1)")
        try #require(model.mcpDraft == draft, "premise: the draft is installed")
        try #require(
            model.mcpSectionState(projects: f.all8, workstreamID: f.w1) == .enabled,
            "premise: Alpha is current and Claude Code carries a conversation"
        )
        return model
    }

    /// Row M25 (N2, N3, N30, P4). The button's state, in decision 6's
    /// order: a pane type without a conversation (Terminal, API Chat), then
    /// an unavailable catalog (the only `.failed`, drawn red), then an
    /// empty catalog, then no workstream, then no current project, then a
    /// draft built for another context, else enabled with the summary. The
    /// draft is the default explicit empty selection, so the enabled
    /// summary is "None" (N30). Only the unavailable catalog's state is
    /// `isFailure` (review finding 2: the row's red colour reads it). With
    /// no workstream and no project, Terminal and API Chat still give their
    /// own reasons and a conversational type gives the no-workstream reason
    /// (review finding 1: the button's order is `mcpSectionState`'s).
    ///
    /// Production edit that makes this fail: check the catalog before the
    /// type (rows 4 and 5 become the unavailable message, and API Chat goes
    /// red), check the workstream or project before the catalog (row 8
    /// becomes the no-workstream message), check the workstream before the
    /// type (the bare Terminal and API Chat rows become the no-workstream
    /// message), check the project before the workstream (the bare Claude
    /// Code row becomes the no-project message), drop the draft-context
    /// step (row 11 is enabled), return `.disabled` for the unavailable
    /// catalog (row 6), make `isFailure` true for anything but `.failed`
    /// (or false for it), treat Codex as conversation-less (row 2), or
    /// change any message.
    @Test func mcpButtonStatePrecedence() throws {
        typealias M = NewPaneSheetModel
        var model = try alphaModel(draft: SessionMCPSelectionDraft(), choices: [f.choice(f.serverID)])

        let row1 = model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        try #require(row1 == .enabled(summary: "None"), "positive control: Claude Code with Alpha and w1 is enabled")
        #expect(row1.isEnabled == true)
        #expect(row1.text == "None")

        model.paneType = .cli(.codex)
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == .enabled(summary: "None"))

        model.paneType = .cli(.shell)
        let row3 = model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        #expect(row3 == .disabled(reason: Self.terminalMessage))
        #expect(row3.isEnabled == false)
        #expect(row3.text == Self.terminalMessage)
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .unavailable)
            == .disabled(reason: Self.terminalMessage))

        model.paneType = .apiChat
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .unavailable)
            == .disabled(reason: Self.apiChatMessage))

        model.paneType = .cli(.claude)
        let row6 = model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .unavailable)
        #expect(row6 == .failed(reason: Self.unavailableMessage))
        #expect(row6.isEnabled == false)
        #expect(row6.text == Self.unavailableMessage)

        let row7 = model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .empty)
        #expect(row7 == .disabled(reason: Self.emptyMessage))
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: nil, catalog: .empty)
            == .disabled(reason: Self.emptyMessage))
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: nil, catalog: .hasChoices)
            == .disabled(reason: Self.noWorkstream))

        // Finding 2: the positive (the failed state) before the negatives.
        #expect(row6.isFailure == true, "the unavailable catalog's state must be drawn red")
        #expect(row1.isFailure == false)
        #expect(row3.isFailure == false)
        #expect(row7.isFailure == false)

        var fresh = NewPaneSheetModel()
        try #require(fresh.currentProject(in: f.all8) == nil, "premise: a fresh model has no current project")
        #expect(fresh.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == .disabled(reason: Self.noProject))

        // Finding 1: no workstream and no project at once.
        try #require(fresh.paneType == .cli(.claude), "premise: a fresh model is Claude Code")
        #expect(fresh.mcpButtonState(projects: f.all8, workstreamID: nil, catalog: .hasChoices)
            == .disabled(reason: Self.noWorkstream))
        fresh.paneType = .cli(.shell)
        #expect(fresh.mcpButtonState(projects: f.all8, workstreamID: nil, catalog: .hasChoices)
            == .disabled(reason: Self.terminalMessage))
        fresh.paneType = .apiChat
        #expect(fresh.mcpButtonState(projects: f.all8, workstreamID: nil, catalog: .hasChoices)
            == .disabled(reason: Self.apiChatMessage))

        try #require(
            model.requiredDraftContext(projects: f.all8, workstreamID: f.w2) == f.context(f.alpha, f.w2),
            "premise: w2 requires a draft built for (Alpha, w2), not the installed one"
        )
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: f.w2, catalog: .hasChoices)
            == .disabled(reason: Self.contextChanged))

        #expect(M.contextChangedMessage == Self.contextChanged)
        #expect(M.emptyCatalogMessage == Self.emptyMessage)
    }

    /// Row M26 (Q3, decision 3; review finding 10). The summary strings:
    /// "Inherited" (never the names, even with choices), "None", else the
    /// selected choices' names in catalog order joined with ", ", each
    /// with its definition-ID label in parentheses when it has one, and
    /// "N selected" only when a selected id has no choice to name it. Then
    /// the named summary reaching the button through the model (the
    /// production path, from `mcpChoices`, whose snapshot keeps a server
    /// removed from Settings since the last rebuild, Q4), and the
    /// inherited summary likewise.
    ///
    /// Production edit that makes this fail: keep the "N selected" count
    /// for a fully named selection (every named row), list the names in
    /// selection or id order rather than the choices' order (the
    /// three-server row gives "..., linear, github (...203)" or a
    /// per-process order), drop the definition-ID label or format it
    /// another way (the github rows), list unselected choices (the
    /// two-github row gains "linear"), list only the names found when an
    /// id has no choice (the fallback rows give "github (...201)" or ""),
    /// list names for an inherited selection, summarise `.explicit([])`
    /// as "0 selected", or build the button's summary from anything but
    /// `mcpDraft.selection` and `mcpChoices` (for example the draft's
    /// `selectedDefinitions`, empty in this fixture).
    @Test func selectionSummaryLiterals() throws {
        typealias M = NewPaneSheetModel
        let c = try namedCatalog()
        try #require(
            M.selectionSummary(.inherited, choices: c.choices) == "Inherited",
            "positive control: inherited stays Inherited with choices present"
        )
        #expect(M.selectionSummary(.explicit([]), choices: c.choices) == "None")
        #expect(M.selectionSummary(.explicit([c.linear202.id]), choices: c.choices) == "linear")
        #expect(
            M.selectionSummary(.explicit([c.linear202.id, c.github203.id, c.github201.id]), choices: c.choices)
                == "\(Self.github201), \(Self.github203), linear"
        )
        #expect(
            M.selectionSummary(.explicit([c.github203.id, c.github201.id]), choices: c.choices)
                == "\(Self.github201), \(Self.github203)"
        )
        #expect(
            M.selectionSummary(.explicit([c.github203.id, c.linear202.id]), choices: c.choices)
                == "\(Self.github203), linear"
        )

        // Fallback: a selected id that no choice names.
        #expect(M.selectionSummary(.explicit([c.github201.id, c.missingID]), choices: c.choices) == "2 selected")
        #expect(M.selectionSummary(.explicit([c.missingID]), choices: c.choices) == "1 selected")
        #expect(M.selectionSummary(.explicit([c.linear202.id]), choices: []) == "1 selected")

        let named = try alphaModel(
            draft: SessionMCPSelectionDraft(selection: .explicit([c.linear202.id, c.github201.id])),
            choices: c.choices
        )
        try #require(named.mcpDraft.selectedDefinitions.isEmpty, "premise: the draft carries no definition previews")
        #expect(named.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == .enabled(summary: "\(Self.github201), linear"))

        let inherited = try alphaModel(draft: SessionMCPSelectionDraft(selection: .inherited), choices: c.choices)
        #expect(inherited.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == .enabled(summary: "Inherited"))
    }

    /// Row M27 (N1, P4). The picker gets a seed (the draft's context, the
    /// draft and the choices from the last rebuild) exactly when the button
    /// is enabled, and nil in every disabled state.
    ///
    /// Production edit that makes this fail: return a seed whenever
    /// `draftContext` is set (ignoring the button state), seed with
    /// `requiredDraftContext` instead of `draftContext`, seed with fresh
    /// choices rather than `mcpChoices`, or ignore the catalog.
    @Test func editorSeedOnlyWhileTheButtonIsEnabled() throws {
        let d = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        var model = try alphaModel(draft: d, choices: [f.choice(f.serverID)])
        let expected = NewPaneMCPEditorSeed(
            context: NewPaneMCPDraftContext(projectID: f.alpha.id, folderPath: "/tmp/np/alpha", workstreamID: f.w1),
            draft: d,
            choices: [f.choice(f.serverID)]
        )
        try #require(
            model.mcpEditorSeed(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices) == expected,
            "positive control: the enabled button seeds the picker with the installed draft"
        )

        #expect(model.mcpEditorSeed(projects: f.all8, workstreamID: f.w2, catalog: .hasChoices) == nil)
        #expect(model.mcpEditorSeed(projects: f.all8, workstreamID: f.w1, catalog: .empty) == nil)
        #expect(model.mcpEditorSeed(projects: f.all8, workstreamID: f.w1, catalog: .unavailable) == nil)
        let repointed = repointedProjects()
        try #require(model.selectionIsStale(in: repointed), "premise: the repointed array makes the selection stale")
        #expect(model.mcpEditorSeed(projects: repointed, workstreamID: f.w1, catalog: .hasChoices) == nil)

        model.paneType = .cli(.shell)
        #expect(model.mcpEditorSeed(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices) == nil)
        model.paneType = .apiChat
        #expect(model.mcpEditorSeed(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices) == nil)

        model.paneType = .cli(.claude)
        #expect(model.mcpEditorSeed(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices) == expected)
    }

    /// Row M28 (N9-N15, N19). The picker's refusal for a copy opened for
    /// (Alpha, w1): none while that is still the current context and the
    /// catalog has choices (a rename keeps it); the context-changed message
    /// when the workstream moves or the sheet has rebuilt for Beta; the
    /// catalog's message when it empties or fails; the no-project message
    /// when Alpha is deleted or repointed. A -> B -> A clears it (N10),
    /// and a refilled catalog clears it (N19).
    ///
    /// Production edit that makes this fail: compare the seed context with
    /// `draftContext` only (the Beta row passes after the sheet reseeds
    /// Beta, since the model's own draft then matches), compare by project
    /// id only (the repointed row passes), ignore the catalog, or compare
    /// the display name (the rename row refuses).
    @Test func editRefusalFollowsTheContextAndTheCatalog() throws {
        var model = try alphaModel(
            draft: SessionMCPSelectionDraft(selection: .explicit([f.serverID])), choices: [f.choice(f.serverID)]
        )
        let c = f.context(f.alpha, f.w1)
        try #require(
            model.mcpEditRefusal(for: c, projects: f.all8, workstreamID: f.w1, catalog: .hasChoices) == nil,
            "positive control: no refusal while (Alpha, w1) is current"
        )

        let renamed = renamedProjects()
        try #require(
            model.currentProject(in: renamed)?.displayName == "Alpha Two",
            "premise: the renamed Alpha is still the current project"
        )
        #expect(model.mcpEditRefusal(for: c, projects: renamed, workstreamID: f.w1, catalog: .hasChoices) == nil)

        #expect(model.mcpEditRefusal(for: c, projects: f.all8, workstreamID: f.w2, catalog: .hasChoices)
            == Self.contextChanged)
        #expect(model.mcpEditRefusal(for: c, projects: f.all8, workstreamID: f.w1, catalog: .empty)
            == Self.emptyMessage)
        #expect(model.mcpEditRefusal(for: c, projects: f.all8, workstreamID: f.w1, catalog: .unavailable)
            == Self.unavailableMessage)
        #expect(model.mcpEditRefusal(for: c, projects: f.all8, workstreamID: f.w1, catalog: .hasChoices) == nil)

        let repointed = repointedProjects()
        let deleted = Array(f.all8.dropFirst())
        try #require(model.currentProject(in: repointed) == nil, "premise: the repointed Alpha is not current")
        try #require(model.currentProject(in: deleted) == nil, "premise: the deleted Alpha is not current")
        #expect(model.mcpEditRefusal(for: c, projects: repointed, workstreamID: f.w1, catalog: .hasChoices)
            == Self.noProject)
        #expect(model.mcpEditRefusal(for: c, projects: deleted, workstreamID: f.w1, catalog: .hasChoices)
            == Self.noProject)

        model.seed(projectID: f.beta.id, workstreamID: f.w1, in: f.all8)
        model.installDraft(SessionMCPSelectionDraft(), choices: [], for: f.context(f.beta, f.w1))
        try #require(
            model.draftContext == f.context(f.beta, f.w1)
                && model.requiredDraftContext(projects: f.all8, workstreamID: f.w1) == f.context(f.beta, f.w1),
            "premise: after the Beta reseed the sheet's own draft is current for (Beta, w1)"
        )
        #expect(model.mcpEditRefusal(for: c, projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == Self.contextChanged)

        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        model.installDraft(SessionMCPSelectionDraft(), choices: [], for: c)
        #expect(model.mcpEditRefusal(for: c, projects: f.all8, workstreamID: f.w1, catalog: .hasChoices) == nil)
    }

    /// Row M29 (N4, N5, N20, N23; safety property P1). Done installs the
    /// picker's copy and its choices only while the copy's context is the
    /// current one, re-validating with the inputs given (fresh reads in the
    /// sheet); a refused commit changes nothing, and after the sheet has
    /// rebuilt for Beta a copy made for Alpha is refused rather than
    /// relabelled. Open then carries the committed draft.
    ///
    /// Production edit that makes this fail: install without checking (the
    /// w2 and empty-catalog rows overwrite `mcpDraft`), install under
    /// `requiredDraftContext` instead of the seed's context (the Beta row
    /// accepts and relabels Alpha's edits as Beta's), or install the draft
    /// without the choices.
    @Test func commitInstallsOnlyForTheCurrentContext() throws {
        let s2 = try secondServerID()
        var model = try alphaModel(draft: SessionMCPSelectionDraft(), choices: [f.choice(f.serverID)])
        let c = f.context(f.alpha, f.w1)
        let edited = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        let refreshed = [f.choice(f.serverID), f.choice(s2)]

        let accepted = model.commitMCPEdit(
            edited, choices: refreshed, for: c, projects: f.all8, workstreamID: f.w1, catalog: .hasChoices
        )
        try #require(accepted == nil, "positive control: a commit for the current context is accepted")
        #expect(model.mcpDraft == edited)
        #expect(model.mcpChoices.map(\.id) == [f.serverID, s2])
        #expect(model.draftContext == c)
        #expect(model.openRequest(projects: f.all8, workstreamID: f.w1)?.draft == edited)

        // N4: Done with no further edits installs the same draft again.
        #expect(model.commitMCPEdit(
            edited, choices: refreshed, for: c, projects: f.all8, workstreamID: f.w1, catalog: .hasChoices
        ) == nil)
        #expect(model.mcpDraft == edited)

        let other = SessionMCPSelectionDraft(selection: .explicit([s2]))
        #expect(model.commitMCPEdit(
            other, choices: [], for: c, projects: f.all8, workstreamID: f.w2, catalog: .hasChoices
        ) == Self.contextChanged)
        #expect(model.mcpDraft == edited)
        #expect(model.mcpChoices.map(\.id) == [f.serverID, s2])
        #expect(model.draftContext == c)

        #expect(model.commitMCPEdit(
            other, choices: [], for: c, projects: f.all8, workstreamID: f.w1, catalog: .empty
        ) == Self.emptyMessage)
        #expect(model.mcpDraft == edited)
        #expect(model.commitMCPEdit(
            other, choices: [], for: c, projects: f.all8, workstreamID: f.w1, catalog: .unavailable
        ) == Self.unavailableMessage)
        #expect(model.mcpDraft == edited)

        model.seed(projectID: f.beta.id, workstreamID: f.w1, in: f.all8)
        model.installDraft(SessionMCPSelectionDraft(), choices: [], for: f.context(f.beta, f.w1))
        try #require(model.draftContext == f.context(f.beta, f.w1), "premise: the sheet rebuilt for (Beta, w1)")
        #expect(model.commitMCPEdit(
            other, choices: [f.choice(s2)], for: c, projects: f.all8, workstreamID: f.w1, catalog: .hasChoices
        ) == Self.contextChanged)
        #expect(model.mcpDraft == SessionMCPSelectionDraft())
        #expect(model.mcpChoices.isEmpty)
        #expect(model.draftContext == f.context(f.beta, f.w1))
    }

    /// Row M30 (N39). The catalog status: unavailable wins over a stale
    /// `hasChoices`, then choices, else empty.
    ///
    /// Production edit that makes this fail: let `hasChoices` win over
    /// `isUnavailable` (the last row becomes `.hasChoices`), or map
    /// "no choices, loaded" to anything but `.empty`.
    @Test func catalogStatusPrecedence() throws {
        try #require(
            NewPaneMCPCatalogStatus(hasChoices: false, isUnavailable: false) == .empty,
            "positive control: a loaded catalog with no choices is empty"
        )
        #expect(NewPaneMCPCatalogStatus(hasChoices: true, isUnavailable: false) == .hasChoices)
        #expect(NewPaneMCPCatalogStatus(hasChoices: false, isUnavailable: true) == .unavailable)
        #expect(NewPaneMCPCatalogStatus(hasChoices: true, isUnavailable: true) == .unavailable)
    }

    /// Row M31 (N29). A type round trip with two servers checked: Terminal
    /// and API Chat disable the button with their messages and keep the
    /// draft and its choices, so Codex lists the same two names again
    /// (review finding 10 replaced "2 selected" with the names).
    ///
    /// Production edit that makes this fail: reset `mcpDraft`,
    /// `mcpChoices` or `draftContext` when `paneType` changes, summarise
    /// from anything but the kept draft and choices, or keep the "N
    /// selected" count summary.
    @Test func typeRoundTripKeepsTheSummary() throws {
        let c = try namedCatalog()
        var model = try alphaModel(
            draft: SessionMCPSelectionDraft(selection: .explicit([c.github201.id, c.linear202.id])),
            choices: c.choices
        )
        try #require(
            model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
                == .enabled(summary: "\(Self.github201), linear"),
            "positive control: two checked servers summarise as their names"
        )

        model.paneType = .cli(.shell)
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == .disabled(reason: Self.terminalMessage))
        model.paneType = .apiChat
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == .disabled(reason: Self.apiChatMessage))
        model.paneType = .cli(.codex)
        #expect(model.mcpButtonState(projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
            == .enabled(summary: "\(Self.github201), linear"))
    }

    /// Row M32 (review finding 3). The picker's refusal line: the blocking
    /// message, else Done's refusal, except that while the catalog is
    /// unavailable a line equal to the catalog's own message
    /// ("Could not load the KlassTerm MCP servers.", which the checklist
    /// already draws) is skipped, so it appears once, not twice. Any other
    /// line still shows while the catalog is unavailable, and the catalog
    /// message still shows when the picker's catalog read is available
    /// (the checklist then does not draw it).
    ///
    /// Production edit that makes this fail: keep
    /// `blockingMessage ?? doneRefusal` (the two skipped rows show the
    /// message), skip it regardless of `catalogUnavailable` (the
    /// catalog-available row becomes nil), skip every line while the
    /// catalog is unavailable (the context-changed row becomes nil), skip
    /// only a blocking message and not Done's refusal (the Done row shows
    /// it), or put Done's refusal before the blocking message.
    @Test func pickerRefusalLineSkipsTheChecklistsOwnCatalogMessage() {
        typealias M = NewPaneSheetModel
        #expect(
            M.pickerRefusalLine(blockingMessage: Self.contextChanged, doneRefusal: nil, catalogUnavailable: false)
                == Self.contextChanged,
            "positive control: a blocking message is drawn"
        )
        #expect(M.pickerRefusalLine(blockingMessage: nil, doneRefusal: Self.emptyMessage, catalogUnavailable: false)
            == Self.emptyMessage)
        #expect(M.pickerRefusalLine(blockingMessage: Self.contextChanged, doneRefusal: Self.emptyMessage, catalogUnavailable: false)
            == Self.contextChanged)
        #expect(M.pickerRefusalLine(blockingMessage: Self.unavailableMessage, doneRefusal: nil, catalogUnavailable: false)
            == Self.unavailableMessage)
        #expect(M.pickerRefusalLine(blockingMessage: Self.contextChanged, doneRefusal: nil, catalogUnavailable: true)
            == Self.contextChanged)

        #expect(M.pickerRefusalLine(blockingMessage: Self.unavailableMessage, doneRefusal: nil, catalogUnavailable: true) == nil)
        #expect(M.pickerRefusalLine(blockingMessage: nil, doneRefusal: Self.unavailableMessage, catalogUnavailable: true) == nil)
        #expect(M.pickerRefusalLine(blockingMessage: nil, doneRefusal: nil, catalogUnavailable: false) == nil)
        #expect(PaneMCPSelectionError.catalogUnavailable.message == Self.unavailableMessage)
    }

    // MARK: - Carrying the chosen servers over (Amendment 1, finding 11)

    // Literals below come from Amendment 1 sections 2.3, 2.5 and 2.6,
    // approved by Corey with its recommendations (Q1-Q6, 2026-12-19). The
    // labels reuse the named summary's format (`Self.github201`,
    // `Self.github203`, review finding 10).

    private static let carryRefused =
        "The project or workstream changed before the MCP servers could be carried over. They are kept until you choose a project."
    private static let noneCarried = "None of the chosen MCP servers are still available, so none were carried over."

    /// `d` of Amendment 1 section 8: github (201) and linear (202),
    /// explicit, with their catalog choices as definitions.
    private func chosenDraft(_ c: NamedCatalog) -> SessionMCPSelectionDraft {
        SessionMCPSelectionDraft(
            selection: .explicit([c.github201.id, c.linear202.id]),
            selectedDefinitions: [c.github201, c.linear202]
        )
    }

    /// "Chosen at Alpha": Alpha seeded for w1 with the default draft, then
    /// `chosenDraft` accepted with Done for (Alpha, w1).
    private func chosenAtAlpha(_ c: NamedCatalog) throws -> NewPaneSheetModel {
        var m = try alphaModel(draft: SessionMCPSelectionDraft(), choices: c.choices)
        try #require(
            m.commitMCPEdit(
                chosenDraft(c), choices: c.choices, for: f.context(f.alpha, f.w1),
                projects: f.all8, workstreamID: f.w1, catalog: .hasChoices
            ) == nil,
            "premise: the Done at Alpha is accepted"
        )
        try #require(m.mcpDraft == chosenDraft(c), "premise: the Done installed the chosen draft")
        return m
    }

    /// "Moved to Beta": a user selection of Beta followed by what
    /// `resetMCPDraft()` does (the default draft for (Beta, w1)).
    private func moveToBeta(_ m: inout NewPaneSheetModel, _ c: NamedCatalog) throws {
        m.select(projectID: f.beta.id, in: f.all8)
        m.installDraft(SessionMCPSelectionDraft(), choices: c.choices, for: f.context(f.beta, f.w1))
        try #require(
            m.requiredDraftContext(projects: f.all8, workstreamID: f.w1) == f.context(f.beta, f.w1),
            "premise: Beta is the current project for w1"
        )
        try #require(m.mcpDraft == SessionMCPSelectionDraft(), "premise: the move rebuilt the draft to None")
    }

    /// Row M33 (C26, C27, A5). The chosen servers are what an accepted
    /// Done installed, unless it was None (then nothing is chosen); a
    /// refused Done and any draft install, including a reset to no
    /// context, leave them alone; `discardChosenServers()` forgets them.
    ///
    /// Production edit that makes this fail: never record the chosen
    /// servers in `commitMCPEdit` (row 1), keep them after a Done with
    /// None (row 3), record a refused Done (row 4), clear them in
    /// `installDraft` (row 5), or make `discardChosenServers()` a no-op
    /// (row 6).
    @Test func chosenServersFollowDone() throws {
        let c = try namedCatalog()
        let alphaSource = NewPaneMCPCarrySource(context: f.context(f.alpha, f.w1), draft: chosenDraft(c), choices: c.choices)

        var m = try chosenAtAlpha(c)
        try #require(m.chosenServers == alphaSource, "positive control: the accepted Done is the chosen servers")

        var inherited = try alphaModel(draft: SessionMCPSelectionDraft(), choices: c.choices)
        try #require(inherited.commitMCPEdit(
            SessionMCPSelectionDraft(selection: .inherited), choices: c.choices, for: f.context(f.alpha, f.w1),
            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices
        ) == nil, "premise: the Inherited Done is accepted")
        #expect(inherited.chosenServers?.draft.selection == .inherited)
        try #require(inherited.commitMCPEdit(
            SessionMCPSelectionDraft(), choices: c.choices, for: f.context(f.alpha, f.w1),
            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices
        ) == nil, "premise: the None Done is accepted")
        #expect(inherited.chosenServers == nil)

        #expect(m.commitMCPEdit(
            SessionMCPSelectionDraft(selection: .explicit([c.github203.id])), choices: c.choices,
            for: f.context(f.alpha, f.w1), projects: f.all8, workstreamID: f.w2, catalog: .hasChoices
        ) == Self.contextChanged)
        #expect(m.chosenServers == alphaSource)

        try moveToBeta(&m, c)
        m.installDraft(SessionMCPSelectionDraft(), choices: [], for: nil)
        #expect(m.chosenServers == alphaSource)

        m.discardChosenServers()
        #expect(m.chosenServers == nil)
    }

    /// Row M34 (C1, C18-C21, C25, A6). The decision after a move: nothing
    /// chosen; hold with no current project or no workstream; carry
    /// silently when not prompting, when the type carries no
    /// conversation, or when the project id is the chosen one (same
    /// project, another workstream, or a repointed project's recapture);
    /// else ask. The context in `.carry` and `.ask` is the required one.
    ///
    /// Production edit that makes this fail: ignore `prompting` (row 3
    /// asks), ignore the type (rows 4 and 5 ask), ask for the same project
    /// id (rows 8 and 9), compare the folder path too (row 9 asks), carry
    /// with no current project or workstream (rows 7 and 10), or keep
    /// deciding after a discard (row 11).
    @Test func carryDecisionRules() throws {
        let c = try namedCatalog()
        var m = try chosenAtAlpha(c)
        let beta1 = f.context(f.beta, f.w1)
        m.select(projectID: f.beta.id, in: f.all8)
        try #require(
            m.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: true) == .ask(beta1),
            "positive control: a user move from Alpha to Beta asks"
        )
        #expect(m.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: false) == .carry(beta1))
        m.paneType = .cli(.shell)
        #expect(m.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: true) == .carry(beta1))
        m.paneType = .apiChat
        #expect(m.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: true) == .carry(beta1))
        m.paneType = .cli(.codex)
        #expect(m.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: true) == .ask(beta1))
        m.paneType = .cli(.claude)
        #expect(m.carryDecision(projects: f.all8, workstreamID: nil, prompting: true) == .hold)

        m.select(projectID: nil, in: f.all8)
        try #require(m.currentProject(in: f.all8) == nil, "premise: the deselect leaves no current project")
        #expect(m.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: true) == .hold)

        m.select(projectID: f.alpha.id, in: f.all8)
        #expect(m.carryDecision(projects: f.all8, workstreamID: f.w2, prompting: true)
            == .carry(NewPaneMCPDraftContext(projectID: f.alpha.id, folderPath: "/tmp/np/alpha", workstreamID: f.w2)))

        let repointed = repointedProjects()
        m.select(projectID: f.alpha.id, in: repointed)
        try #require(m.currentProject(in: repointed)?.folderPath == "/tmp/np/alpha-moved", "premise: Alpha is recaptured at its new folder")
        #expect(m.carryDecision(projects: repointed, workstreamID: f.w1, prompting: true)
            == .carry(NewPaneMCPDraftContext(projectID: f.alpha.id, folderPath: "/tmp/np/alpha-moved", workstreamID: f.w1)))

        m.select(projectID: f.beta.id, in: f.all8)
        m.discardChosenServers()
        #expect(m.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: true) == .nothingChosen)

        let untouched = try alphaModel(draft: SessionMCPSelectionDraft(), choices: c.choices)
        #expect(untouched.carryDecision(projects: f.all8, workstreamID: f.w1, prompting: true) == .nothingChosen)
    }

    /// Row M35 (B2, C16, C28, A2, A3). Carrying an explicit selection
    /// builds a new draft: the chosen ids that are among the target's
    /// fresh eligible choices, in the fresh choices' order, with those
    /// fresh choices as definitions and no inherited baseline or preview.
    /// The rest are dropped and named from the chosen draft's
    /// definitions, then the chosen choices, then "an unnamed server".
    ///
    /// Production edit that makes this fail: change only the source
    /// draft's selection (row 1 keeps the baseline and preview), keep the
    /// source's definitions or ids (row 2), keep the source's order (row
    /// 3), keep an ineligible fresh choice (row 4), drop names silently or
    /// name them in another order (rows 5 and 6).
    @Test func carryOverExplicitKeepsOnlyAvailableServersRebuilt() throws {
        typealias M = NewPaneSheetModel
        let c = try namedCatalog()
        let ctx = f.context(f.alpha, f.w1)
        let inherited = SessionMCPSelectionDraft(selection: .inherited)

        var fromInherited = SessionMCPSelectionDraft(
            selection: .inherited, inheritedBaseline: [c.github201.id, c.linear202.id],
            selectedDefinitions: [c.github201, c.linear202]
        )
        fromInherited.setSelected(false, choice: c.github201)
        try #require(fromInherited.selection == .explicit([c.linear202.id]), "premise: unchecking github leaves linear")
        try #require(fromInherited.inheritedBaseline == [c.github201.id, c.linear202.id], "premise: the edit kept the inherited baseline")
        let row1 = M.carryOver(
            NewPaneMCPCarrySource(context: ctx, draft: fromInherited, choices: c.choices),
            choices: c.choices, inherited: inherited
        )
        try #require(
            row1 == NewPaneMCPCarryOver(
                draft: SessionMCPSelectionDraft(selection: .explicit([c.linear202.id]), selectedDefinitions: [c.linear202]),
                droppedNames: []
            ),
            "positive control: the carried draft is rebuilt with no baseline or preview"
        )
        #expect(row1.draft.inheritedBaseline == nil)
        #expect(row1.draft.inheritedDefinitions == nil)
        #expect(row1.keepsNothing == false)

        let freshLinear = SessionMCPServerChoice(
            id: c.linear202.id, name: "linear", scope: .global, scopeLabel: "Global",
            isEligible: true, updatedAt: Date(timeIntervalSince1970: 100)
        )
        try #require(freshLinear != c.linear202, "premise: the fresh linear differs from the chosen one")
        let source = NewPaneMCPCarrySource(context: ctx, draft: chosenDraft(c), choices: c.choices)
        let row2 = M.carryOver(source, choices: [c.github203, freshLinear], inherited: inherited)
        #expect(row2.draft == SessionMCPSelectionDraft(selection: .explicit([c.linear202.id]), selectedDefinitions: [freshLinear]))
        #expect(row2.droppedNames == [Self.github201])
        #expect(row2.keepsNothing == false)

        let reversed = NewPaneMCPCarrySource(
            context: ctx,
            draft: SessionMCPSelectionDraft(
                selection: .explicit([c.linear202.id, c.github201.id]), selectedDefinitions: [c.linear202, c.github201]
            ),
            choices: c.choices
        )
        #expect(M.carryOver(reversed, choices: c.choices, inherited: inherited).draft.selectedDefinitions
            == [c.github201, c.linear202])

        let disabled201 = SessionMCPServerChoice(
            id: c.github201.id, name: "github", scope: .global, scopeLabel: "Global",
            isEligible: false, updatedAt: Date(timeIntervalSince1970: 0),
            definitionIDLabel: "Definition ID 00000000-0000-0000-0000-000000000201"
        )
        let row4 = M.carryOver(source, choices: [disabled201, c.linear202], inherited: inherited)
        #expect(row4.draft == SessionMCPSelectionDraft(selection: .explicit([c.linear202.id]), selectedDefinitions: [c.linear202]))
        #expect(row4.droppedNames == [Self.github201])

        let none = M.carryOver(source, choices: [], inherited: inherited)
        #expect(none.draft == SessionMCPSelectionDraft())
        #expect(none.droppedNames == [Self.github201, "linear"])
        #expect(none.keepsNothing == true)

        let partlyDefined = NewPaneMCPCarrySource(
            context: ctx,
            draft: SessionMCPSelectionDraft(
                selection: .explicit([c.github201.id, c.linear202.id]), selectedDefinitions: [c.linear202]
            ),
            choices: c.choices
        )
        #expect(M.carryOver(partlyDefined, choices: [], inherited: inherited).droppedNames == ["linear", Self.github201])
        let unnamed = NewPaneMCPCarrySource(
            context: ctx, draft: SessionMCPSelectionDraft(selection: .explicit([c.missingID])), choices: []
        )
        #expect(M.carryOver(unnamed, choices: [], inherited: inherited).droppedNames == ["an unnamed server"])
    }

    /// Row M36 (C27, A4). Carrying Inherited gives the target's own
    /// inherited draft, whatever the source's baseline was, and keeps
    /// something even when the target inherits no servers.
    ///
    /// Production edit that makes this fail: return the source draft for
    /// Inherited (the baseline stays [201]), or treat an empty inherited
    /// set as keeping nothing.
    @Test func carryOverInheritedUsesTheTargetsInheritedDraft() throws {
        typealias M = NewPaneSheetModel
        let c = try namedCatalog()
        let source = NewPaneMCPCarrySource(
            context: f.context(f.alpha, f.w1),
            draft: SessionMCPSelectionDraft(
                selection: .inherited, inheritedBaseline: [c.github201.id], selectedDefinitions: [c.github201]
            ),
            choices: c.choices
        )
        let target = SessionMCPSelectionDraft(
            selection: .inherited, inheritedBaseline: [c.github203.id], selectedDefinitions: [c.github203]
        )
        let carry = M.carryOver(source, choices: c.choices, inherited: target)
        try #require(carry.draft.inheritedBaseline == [c.github203.id], "positive control: the target's baseline is carried")
        #expect(carry == NewPaneMCPCarryOver(draft: target, droppedNames: []))
        #expect(carry.keepsNothing == false)

        let emptyTarget = SessionMCPSelectionDraft(selection: .inherited, inheritedBaseline: [], selectedDefinitions: [])
        let empty = M.carryOver(source, choices: c.choices, inherited: emptyTarget)
        #expect(empty == NewPaneMCPCarryOver(draft: emptyTarget, droppedNames: []))
        #expect(empty.keepsNothing == false)
    }

    /// Row M37 (Q6, rewritten for review finding 14, Corey 2026-12-19). The
    /// prompt's title is `Keep MCP servers for "<target>"?` with curly
    /// quotes. The message is the kept servers' labels (from the carried
    /// draft's definitions, `name` or `name (definitionIDLabel)`, joined
    /// with ", ") or `Inherited servers` for an Inherited carry, then,
    /// only when something is dropped, a second line `Not available:
    /// <dropped labels joined with ", ">`; lines joined with "\n". The
    /// message has no sentence about the buttons and never names the
    /// target or the project Cancel returns to, so `targetName` and
    /// `returnName` do not change it. A carry that keeps nothing has no
    /// row: the sheet never raises a prompt for it (S23 pins
    /// `preview.keepsNothing` in `settleChosenServers`).
    ///
    /// Production edit that makes this fail: keep the old
    /// `Carry over your MCP servers to ...` title or straight quotes, join
    /// the lines with " " instead of "\n", keep a button sentence
    /// ("Discard starts with none.") or append `Cancel returns to ...`
    /// when `returnName` is set, write the dropped line when nothing is
    /// dropped or with another prefix, say "Inherited" instead of
    /// "Inherited servers", or drop the definition-ID label.
    @Test func carryPromptLiterals() throws {
        typealias M = NewPaneSheetModel
        let c = try namedCatalog()
        try #require(
            M.carryPromptTitle(targetName: "Beta") == "Keep MCP servers for \u{201C}Beta\u{201D}?",
            "positive control: the title"
        )
        #expect(M.carryPromptTitle(targetName: "Caf\u{E9}") == "Keep MCP servers for \u{201C}Caf\u{E9}\u{201D}?")

        let kept = NewPaneMCPCarryOver(draft: chosenDraft(c), droppedNames: [])
        #expect(M.carryPromptMessage(carry: kept, targetName: "Beta", returnName: "Alpha") == "\(Self.github201), linear")
        #expect(M.carryPromptMessage(carry: kept, targetName: "Beta", returnName: nil) == "\(Self.github201), linear")

        let keptLinear = SessionMCPSelectionDraft(selection: .explicit([c.linear202.id]), selectedDefinitions: [c.linear202])
        #expect(
            M.carryPromptMessage(
                carry: NewPaneMCPCarryOver(draft: keptLinear, droppedNames: [Self.github203]), targetName: "Beta", returnName: nil
            ) == "linear\nNot available: \(Self.github203)"
        )
        #expect(
            M.carryPromptMessage(
                carry: NewPaneMCPCarryOver(draft: keptLinear, droppedNames: [Self.github201, Self.github203]),
                targetName: "Beta", returnName: "Alpha"
            ) == "linear\nNot available: \(Self.github201), \(Self.github203)"
        )
        #expect(
            M.carryPromptMessage(
                carry: NewPaneMCPCarryOver(draft: SessionMCPSelectionDraft(selection: .inherited), droppedNames: []),
                targetName: "Beta", returnName: "Alpha"
            ) == "Inherited servers"
        )
    }

    /// Row M38 (section 2.6). The notice after a carry over: the dropped
    /// labels joined with ", " when some were kept, the none-kept line
    /// when nothing was, nil when nothing was dropped; and the refusal
    /// literal.
    ///
    /// Production edit that makes this fail: return a notice with nothing
    /// dropped, list the drops when nothing was kept, join with another
    /// separator, or change any literal.
    @Test func carryOverNoticeLiterals() throws {
        typealias M = NewPaneSheetModel
        let c = try namedCatalog()
        let keptLinear = SessionMCPSelectionDraft(selection: .explicit([c.linear202.id]), selectedDefinitions: [c.linear202])
        try #require(
            M.carryOverNotice(NewPaneMCPCarryOver(draft: keptLinear, droppedNames: [Self.github201]))
                == "Not carried over (no longer available): \(Self.github201).",
            "positive control: one dropped server is named"
        )
        #expect(M.carryOverNotice(NewPaneMCPCarryOver(draft: keptLinear, droppedNames: [Self.github201, Self.github203]))
            == "Not carried over (no longer available): \(Self.github201), \(Self.github203).")
        #expect(M.carryOverNotice(NewPaneMCPCarryOver(draft: SessionMCPSelectionDraft(), droppedNames: [Self.github201, "linear"]))
            == Self.noneCarried)
        #expect(M.carryOverNotice(NewPaneMCPCarryOver(draft: chosenDraft(c), droppedNames: [])) == nil)
        #expect(M.carryOverNotice(NewPaneMCPCarryOver(draft: SessionMCPSelectionDraft(selection: .inherited), droppedNames: [])) == nil)
        #expect(M.carryOverRefusedMessage == Self.carryRefused)
    }

    /// Row M39 (C2-C5, C9-C13, C17, C36, C37, A1). Answers for a prompt
    /// raised for (Beta, w1) after servers were chosen at Alpha. Carry
    /// Over installs the carried draft for the target only while the
    /// target is the fresh required context and the catalog has choices;
    /// Discard forgets the servers; Cancel restores Alpha's draft and
    /// choices (and scrolls) when Alpha can be restored, else carries.
    ///
    /// Production edit that makes this fail: skip the context check (row
    /// 4 installs into Gamma or relabels), carry while the catalog is not
    /// ready (row 5), keep the chosen servers after Discard (row 6), not
    /// scroll or restore other choices on Cancel (row 7), restore without
    /// checking the folder path (row 8 repointed), restore across
    /// workstreams (row 9), leave the notice after an install (row 3), or
    /// keep the chosen servers when nothing was carried (row 3).
    @Test func answerCarryPromptActs() throws {
        let c = try namedCatalog()
        let d = chosenDraft(c)
        let target = f.context(f.beta, f.w1)
        let inherited = SessionMCPSelectionDraft(selection: .inherited)
        let alphaSource = NewPaneMCPCarrySource(context: f.context(f.alpha, f.w1), draft: d, choices: c.choices)

        // 1. Carry Over with the same catalog.
        var m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        m.answerCarryPrompt(.carryOver, target: target, choices: c.choices, inherited: inherited,
                            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        try #require(m.mcpDraft == d, "positive control: Carry Over installs the carried draft")
        #expect(m.mcpChoices == c.choices)
        #expect(m.draftContext == target)
        #expect(m.chosenServers == NewPaneMCPCarrySource(context: target, draft: d, choices: c.choices))
        #expect(m.carryNotice == nil)
        #expect(m.openRequest(projects: f.all8, workstreamID: f.w1)?.draft == d)

        // 2. github disabled since the prompt was raised.
        m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        m.answerCarryPrompt(.carryOver, target: target, choices: [c.linear202], inherited: inherited,
                            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        #expect(m.mcpDraft == SessionMCPSelectionDraft(selection: .explicit([c.linear202.id]), selectedDefinitions: [c.linear202]))
        #expect(m.carryNotice == "Not carried over (no longer available): \(Self.github201).")

        // 3. Nothing left to carry.
        m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        m.answerCarryPrompt(.carryOver, target: target, choices: [], inherited: inherited,
                            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        #expect(m.mcpDraft == SessionMCPSelectionDraft())
        #expect(m.chosenServers == nil)
        #expect(m.carryNotice == Self.noneCarried)
        m.installDraft(SessionMCPSelectionDraft(), choices: [], for: target)
        #expect(m.carryNotice == nil)

        // 4. Superseded by a move to Gamma (C9), then back to Beta (C37).
        m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        m.select(projectID: f.gamma.id, in: f.all8)
        m.installDraft(SessionMCPSelectionDraft(), choices: c.choices, for: f.context(f.gamma, f.w1))
        m.answerCarryPrompt(.carryOver, target: target, choices: c.choices, inherited: inherited,
                            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        #expect(m.draftContext == f.context(f.gamma, f.w1))
        #expect(m.mcpDraft == SessionMCPSelectionDraft())
        #expect(m.chosenServers == alphaSource)
        #expect(m.carryNotice == Self.carryRefused)
        m.select(projectID: f.beta.id, in: f.all8)
        m.installDraft(SessionMCPSelectionDraft(), choices: c.choices, for: target)
        m.answerCarryPrompt(.carryOver, target: target, choices: c.choices, inherited: inherited,
                            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        #expect(m.draftContext == target)
        #expect(m.mcpDraft == d)
        #expect(m.carryNotice == nil)

        // 5. Catalog not ready: nothing changes.
        for catalog in [NewPaneMCPCatalogStatus.unavailable, .empty] {
            var n = try chosenAtAlpha(c)
            try moveToBeta(&n, c)
            n.answerCarryPrompt(.carryOver, target: target, choices: c.choices, inherited: inherited,
                                projects: f.all8, workstreamID: f.w1, catalog: catalog)
            #expect(n.mcpDraft == SessionMCPSelectionDraft())
            #expect(n.draftContext == target)
            #expect(n.chosenServers == alphaSource)
            #expect(n.carryNotice == nil)
        }

        // 6. Discard.
        m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        try #require(m.chosenServers == alphaSource, "premise: servers are chosen before Discard")
        m.answerCarryPrompt(.discard, target: target, choices: c.choices, inherited: inherited,
                            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        #expect(m.chosenServers == nil)
        #expect(m.mcpDraft == SessionMCPSelectionDraft())
        #expect(m.draftContext == target)

        // 7. Cancel restores Alpha.
        m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        m.installDraft(SessionMCPSelectionDraft(), choices: [c.linear202], for: target)
        let before = m.scrollRequest
        m.answerCarryPrompt(.cancel, target: target, choices: c.choices, inherited: inherited,
                            projects: f.all8, workstreamID: f.w1, catalog: .hasChoices)
        #expect(m.currentProject(in: f.all8)?.id == f.alpha.id)
        #expect(m.mcpDraft == d)
        #expect(m.mcpChoices == c.choices)
        #expect(m.draftContext == f.context(f.alpha, f.w1))
        #expect(m.scrollRequest == before + 1)
        #expect(m.chosenServers == alphaSource)

        // 8. Cancel when Alpha is deleted, then repointed: carries instead.
        for projects in [Array(f.all8.dropFirst()), repointedProjects()] {
            var n = try chosenAtAlpha(c)
            try moveToBeta(&n, c)
            try #require(
                n.requiredDraftContext(projects: projects, workstreamID: f.w1) == target,
                "premise: Beta is still current without the original Alpha"
            )
            n.answerCarryPrompt(.cancel, target: target, choices: c.choices, inherited: inherited,
                                projects: projects, workstreamID: f.w1, catalog: .hasChoices)
            #expect(n.currentProject(in: projects)?.id == f.beta.id)
            #expect(n.draftContext == target)
            #expect(n.mcpDraft == d)
        }

        // 9. Cancel after the workstream changed: neither restore nor carry.
        m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        m.answerCarryPrompt(.cancel, target: target, choices: c.choices, inherited: inherited,
                            projects: f.all8, workstreamID: f.w2, catalog: .hasChoices)
        #expect(m.carryNotice == Self.carryRefused)
        #expect(m.draftContext == target)
        #expect(m.currentProject(in: f.all8)?.id == f.beta.id)
    }

    /// Row M40 (C5, C13). Cancel can return to the chosen servers'
    /// project only when it is visible at the same id and folder in the
    /// same workstream; the name is its current display name.
    ///
    /// Production edit that makes this fail: ignore the workstream (the w2
    /// row), match by id only (the repointed row), ignore the filter (the
    /// filtered row), return the chosen-time name (the renamed row), or
    /// answer with no chosen servers (the last row).
    @Test func restorableProjectNameRules() throws {
        let c = try namedCatalog()
        var m = try chosenAtAlpha(c)
        try moveToBeta(&m, c)
        try #require(
            m.restorableProjectName(projects: f.all8, workstreamID: f.w1) == "Alpha",
            "positive control: Alpha can be restored"
        )
        #expect(m.restorableProjectName(projects: f.all8, workstreamID: f.w2) == nil)
        #expect(m.restorableProjectName(projects: Array(f.all8.dropFirst()), workstreamID: f.w1) == nil)
        #expect(m.restorableProjectName(projects: repointedProjects(), workstreamID: f.w1) == nil)
        #expect(m.restorableProjectName(projects: renamedProjects(), workstreamID: f.w1) == "Alpha Two")
        m.setFilterText("e", projects: f.all8)
        try #require(!m.visibleProjects(f.all8).contains { $0.id == f.alpha.id }, "premise: the filter hides Alpha")
        #expect(m.restorableProjectName(projects: f.all8, workstreamID: f.w1) == nil)

        let untouched = try alphaModel(draft: SessionMCPSelectionDraft(), choices: c.choices)
        #expect(untouched.restorableProjectName(projects: f.all8, workstreamID: f.w1) == nil)
    }

    // MARK: - Hermes Agent Support (batch 4): row D4 (e)

    /// **Hermes row D4 (e), the section.** With a workstream and a current
    /// project in place (so neither of the later precedence rules can be
    /// what disables it), the MCP section for `.cli(.hermes)` is
    /// `.disabled("Hermes Agent panes do not use session MCP servers.")`.
    /// Paired positive in the same model: `.cli(.codex)` is `.enabled`.
    /// The message is a literal, not the model's static.
    ///
    /// Production edit that makes this fail: gate `mcpSectionState` on
    /// `carriesConversation` again (Hermes is `true` there), or make
    /// `NewPaneType.usesSessionMCPServers` true for Hermes.
    ///
    /// **Predicted RED at the stub**: `usesSessionMCPServers` is stubbed
    /// `true` for Hermes, so the section reads `.enabled`.
    @Test func hermesPanesHaveNoSessionMCPSection() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        model.paneType = .cli(.codex)
        try #require(model.mcpSectionState(projects: f.all8, workstreamID: f.w1) == .enabled,
                     "paired positive: a Codex pane with a workstream and project has an enabled section")

        model.paneType = .cli(.hermes)
        #expect(model.mcpSectionState(projects: f.all8, workstreamID: f.w1)
            == .disabled("Hermes Agent panes do not use session MCP servers."))
    }

    /// **Hermes row D4 (e), the Open request.** A Hermes pane ignores the
    /// MCP draft, so a draft built for (Alpha, w1) does not hold its Open to
    /// that context: `openRequest` for w2 opens into w2 with the Hermes type.
    /// Paired positive in the same model: the same request for `.cli(.codex)`
    /// is held (`nil`), because Codex reads the draft.
    ///
    /// Production edit that makes this fail: hold `openRequest` to the
    /// draft context on `carriesConversation` again, or make
    /// `usesSessionMCPServers` true for Hermes.
    ///
    /// **Predicted RED at the stub**: `usesSessionMCPServers` is stubbed
    /// `true` for Hermes, so the w2 request is `nil`.
    @Test func aHermesOpenIsNotHeldToTheDraftContext() throws {
        var model = NewPaneSheetModel()
        model.seed(projectID: f.alpha.id, workstreamID: f.w1, in: f.all8)
        let draft = SessionMCPSelectionDraft(selection: .explicit([f.serverID]))
        model.installDraft(draft, choices: [], for: f.context(f.alpha, f.w1))

        model.paneType = .cli(.codex)
        try #require(model.openRequest(projects: f.all8, workstreamID: f.w2) == nil,
                     "paired positive: a Codex Open is held to the draft's context")

        model.paneType = .cli(.hermes)
        let request = model.openRequest(projects: f.all8, workstreamID: f.w2)
        #expect(request?.workstreamID == f.w2, "a Hermes Open was held to an MCP draft it never reads")
        #expect(request?.paneType == .cli(.hermes))
    }
}
