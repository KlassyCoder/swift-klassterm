import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Prompt schedule editor (B4 R40-R43)")
struct PromptScheduleEditorTests {
    private typealias F = PromptScheduleEditorFixture

    /// R40. Resolve commandTargetPane/global selection in begin or apply,
    /// use displayName as identity, or select the clicked row while opening.
    @Test func clickedUnselectedRowKeepsItsWindowAndSelections() throws {
        let f = try F.make()
        defer { f.finish() }
        let result = f.workspace.beginPromptScheduleEdit(paneID: f.clicked.id, inWindow: f.secondWindow)
        #expect(result.map(\.paneID) == .success(f.clicked.id))
        let target = try #require(try? result.get(), "the explicit clicked row must open despite another key window")
        #expect(target.windowID == f.secondWindow)
        #expect(target.originalVersion == f.capture().originalVersion)
        let editor = f.editor(target)
        editor.draft = F.draft(body: "Only clicked B receives this")
        #expect(editor.save())
        #expect(f.store.rows[f.clicked.id]?.definition.body == "Only clicked B receives this")
        #expect(f.store.rows[f.first.id] == nil && f.store.rows[f.secondSelected.id] == nil)
        #expect(f.workspace.commandTargetPane?.id == f.first.id)
        #expect(f.workspace.windows.selectedPane(inWorkstream: f.clicked.workstreamId) == f.secondSelected.id)
        #expect(f.workspace.windows.keyWindowID == f.firstWindow)
    }

    /// R40. Bypass the explicit edit target during save, including when
    /// begin is correct; this independent input reaches apply's own seam.
    @Test func editorSaveUsesCapturedRowAndOriginalVersion() throws {
        let f = try F.make()
        defer { f.finish() }
        let captured = f.capture()
        let editor = f.editor(captured)
        let draft = F.draft(body: "B changed while A stays selected")
        editor.draft = draft
        #expect(editor.save())
        let definition = PromptScheduleDefinition(body: draft.body, startAt: draft.startAt,
            endAt: draft.endAt, intervalSeconds: 300) // 5 minutes * 60 seconds.
        #expect(f.store.editCommands == [.save(paneID: f.clicked.id, expected: captured.originalVersion, definition: definition)])
        #expect(f.store.rows[f.clicked.id]?.revision == 8)
        #expect(f.workspace.commandTargetPane?.id == f.first.id)
        #expect(f.workspace.windows.selectedPane(inWorkstream: f.clicked.workstreamId) == f.secondSelected.id)
    }

    /// R41. Rebase the original version before save/cancel, ignore CAS
    /// refusal, clear a stale draft, or share error storage between models.
    /// One pane has one host; two presentations in that host model the
    /// stale revision independently of the separate stale-window tests.
    @Test(arguments: ["save", "cancel"])
    func stalePresentationKeepsNewerCommittedSchedule(operation: String) throws {
        let f = try F.make()
        defer { f.finish() }
        let a = f.editor()
        let b = f.editor()
        try #require(a.target.id != b.target.id && a.target.originalVersion == b.target.originalVersion)
        try #require(a.target.paneID == b.target.paneID && a.target.windowID == b.target.windowID)
        a.draft = F.draft(body: "Winning edit")
        b.draft = F.draft(body: "Losing draft")
        #expect(a.save(), "matching original revision is permitted")
        let committed = try #require(f.store.rows[f.clicked.id])
        #expect(committed.revision == 8 && committed.definition.body == "Winning edit")
        let dismissed = operation == "save" ? b.save() : b.cancelSchedule()
        #expect(!dismissed)
        #expect(b.error == .staleRevision)
        #expect(b.draft.body == "Losing draft")
        #expect(a.error == nil)
        #expect(f.store.rows[f.clicked.id] == committed)
    }

    /// R41. Trust a captured runtime or window without rechecking live
    /// ownership at either mutation; removal and moves must not write.
    @Test(arguments: ["deletedSave", "deletedCancel", "movedSave", "movedCancel"])
    func staleOwnerRefusesMutation(arm: String) throws {
        let permit = try F.make()
        defer { permit.finish() }
        let permitted = permit.editor()
        #expect(arm.hasSuffix("Cancel") ? permitted.cancelSchedule() : permitted.save(), "same operation is permitted before its owner changes")
        let f = try F.make()
        defer { f.finish() }
        let model = f.editor()
        let old = f.store.rows[f.clicked.id]
        let before = f.store.editCommands.count
        let error: PromptScheduleError
        if arm.hasPrefix("deleted") {
            f.workspace.workstreams.removePane(id: f.clicked.id)
            try #require(!f.workspace.workstreams.panesByWorkstream.values.flatMap({ $0 }).contains { $0.id == f.clicked.id })
            error = .paneGone
        } else {
            f.workspace.windows.host(workstream: f.clicked.workstreamId, in: f.firstWindow)
            try #require(f.workspace.windows.window(hosting: f.clicked.workstreamId) == f.firstWindow)
            try #require(f.workspace.windows.window(hosting: f.clicked.workstreamId) != model.target.windowID)
            error = .staleTarget
        }
        #expect(!(arm.hasSuffix("Cancel") ? model.cancelSchedule() : model.save()))
        #expect(model.error == error)
        #expect(f.store.editCommands.count == before)
        #expect(f.store.rows[f.clicked.id] == old)
        if arm.hasPrefix("moved") {
            let fresh = f.editor(f.capture(inWindow: f.firstWindow))
            #expect(arm.hasSuffix("Cancel") ? fresh.cancelSchedule() : fresh.save(), "a fresh target from the new host permits the same operation")
        }
    }

    /// R42. Change default start, interval, end, or retain a previous
    /// presentation's draft instead of constructing a local default.
    @Test func noScheduleDefaultsUseInjectedNow() throws {
        let f = try F.make(existing: false)
        defer { f.finish() }
        let defaults = PromptScheduleEditorModel.defaultDraft(at: F.now)
        #expect(defaults.startAt == F.now.addingTimeInterval(60))
        #expect(defaults.intervalValue == "5" && defaults.intervalUnit == .minutes)
        #expect(defaults.endAt == nil && defaults.body.isEmpty)
        let result = f.workspace.beginPromptScheduleEdit(paneID: f.clicked.id, inWindow: f.secondWindow)
        #expect(result.map(\.originalDefinition) == .success(nil))
        #expect(result.map(\.originalVersion) == .success(nil))
    }

    /// R42. Skip persisted save/cancel, fail to reload saved fields or
    /// publish an Active/None status before its store operation succeeds.
    @Test func saveReopenAndCancelFollowCommittedState() throws {
        let f = try F.make(existing: false)
        defer { f.finish() }
        let editor = f.editor()
        let draft = F.draft(body: "Exact saved prompt")
        editor.draft = draft
        #expect(editor.save())
        let row = try #require(f.store.rows[f.clicked.id], "successful save persists a schedule")
        #expect(row.definition == PromptScheduleDefinition(body: draft.body, startAt: draft.startAt, endAt: draft.endAt, intervalSeconds: 300))
        guard case .active(let shown, _, _, _) = editor.status else {
            Issue.record("successful save must publish Active status"); return
        }
        #expect(shown == row)
        let reopened = f.workspace.beginPromptScheduleEdit(paneID: f.clicked.id, inWindow: f.secondWindow)
        #expect(reopened.map(\.originalDefinition) == .success(row.definition))
        #expect(reopened.map(\.originalVersion) == .success(PromptScheduleVersion(scheduleID: row.id, revision: 1)))
        let cancel = f.editor(f.capture())
        #expect(cancel.cancelSchedule())
        #expect(cancel.status == .none && cancel.error == nil)
        #expect(f.store.rows[f.clicked.id] == nil)
    }

    /// R42. Write through draft bindings or make Close/escape save.
    /// Root/sheet tests verify the rendered dismiss action; here local
    /// edits and dropping the model must leave persistence untouched.
    @Test func discardingDraftDoesNotWrite() throws {
        let f = try F.make()
        defer { f.finish() }
        let old = f.store.rows[f.clicked.id]
        var editor: PromptScheduleEditorModel? = f.editor()
        editor?.draft = F.draft(body: "Discarded local draft")
        #expect(editor?.draft.body == "Discarded local draft")
        #expect(f.store.editCommands.isEmpty)
        editor = nil
        #expect(f.store.rows[f.clicked.id] == old)
        #expect(f.store.editCommands.isEmpty)
        let permit = f.editor()
        #expect(permit.save(), "explicit Save reaches persistence after a discarded edit")
        #expect(f.store.editCommands.count == 1)
    }

    /// R43. Apply invalid fields, swallow a write failure or dismiss on
    /// false; draft and typed inline error must survive each refusal.
    @Test(arguments: ["body", "interval", "dates", "writeSave", "writeCancel", "retry"])
    func invalidAndFailedWritesKeepDraft(arm: String) throws {
        let permit = try F.make()
        defer { permit.finish() }
        #expect(permit.editor().save(), "matching valid inputs must reach the supplied save path")
        let f = try F.make()
        defer { f.finish() }
        let model = f.editor()
        var draft = F.draft()
        let expected: PromptScheduleError
        switch arm {
        case "body": draft.body = " \n\t"; expected = .emptyPrompt
        case "interval": draft.intervalValue = "5minutes"; expected = .invalidInterval
        case "dates": draft.endAt = draft.startAt; expected = .invalidDates
        default: f.store.writeError = .persistenceFailed; expected = .persistenceFailed
        }
        model.draft = draft
        let old = f.store.rows[f.clicked.id]
        #expect(arm == "writeCancel" ? !model.cancelSchedule() : !model.save())
        #expect(model.error == expected)
        #expect(model.draft == draft)
        #expect(f.store.rows[f.clicked.id] == old)
        if ["body", "interval", "dates"].contains(arm) { #expect(f.store.editCommands.isEmpty) }
        if arm == "retry" {
            f.store.writeError = nil
            #expect(model.save())
            #expect(model.error == nil)
            #expect(f.store.rows[f.clicked.id]?.revision == 8)
        }
    }

    /// R43. Treat unreadable persisted schedules as None, or permit a
    /// read-only editor's mutations. Known read-only state remains visible.
    @Test(arguments: ["unreadable", "readOnlySave", "readOnlyCancel"])
    func unavailableAndReadOnlyAreHonest(arm: String) throws {
        let f = try F.make(unreadable: arm == "unreadable")
        defer { f.finish() }
        let known = try #require(f.store.rows[f.clicked.id], "the boundary has a known schedule even when its read fails")
        if arm == "unreadable" {
            #expect(f.workspace.messages.promptScheduleStatus(paneID: f.clicked.id, at: F.now) == .unavailable(.unavailable))
            #expect(f.workspace.beginPromptScheduleEdit(paneID: f.clicked.id, inWindow: f.secondWindow) == .failure(.unavailable))
        } else {
            let center = MessageCenter(store: f.store, isReadOnly: true)
            center.load(now: F.now)
            let target = f.capture()
            let status = center.promptScheduleStatus(paneID: f.clicked.id, at: F.now)
            guard case .active(let row, _, _, _) = status else { Issue.record("read-only known state must remain viewable"); return }
            #expect(row == known)
            let model = PromptScheduleEditorModel(target: target, draft: F.draft(known), status: status,
                onSave: { center.savePromptSchedule(paneID: target.paneID, expected: target.originalVersion, draft: $0, at: F.now) },
                onCancelSchedule: { center.cancelPromptSchedule(paneID: target.paneID,
                    expected: PromptScheduleVersion(scheduleID: known.id, revision: known.revision), at: F.now) })
            #expect(arm == "readOnlyCancel" ? !model.cancelSchedule() : !model.save())
            #expect(model.error == .readOnly && model.draft == F.draft(known))
        }
        #expect(f.store.rows[f.clicked.id] == known && f.store.editCommands.isEmpty)
        let permit = try F.make()
        defer { permit.finish() }
        #expect(permit.editor().save(), "writable/readable matching schedule is permitted")
    }
}
