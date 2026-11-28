import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Weekly usage prompt editor (U1-U3)")
struct WeeklyUsagePromptEditorTests {
    private typealias F = WeeklyUsagePromptEditorFixture

    /// U1. Falsifier: begin or apply uses the key window's selected pane
    /// instead of the clicked row and its original window/version.
    @Test func clickedRowKeepsOriginalWindowAndVersion() throws {
        let f = try F.make()
        defer { f.finish() }
        try #require(f.clicked.displayName == f.first.displayName)
        let begin = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.clicked.id, inWindow: f.secondWindow)
        #expect(begin.map(\.paneID) == .success(f.clicked.id))
        let target = try #require(try? begin.get())
        #expect(target.windowID == f.secondWindow && target.originalVersion == f.capture().originalVersion)
        #expect(target.source == .claude(configDir: nil))
        let model = f.editor(target)
        model.draft = F.draft(body: "Only the clicked pane receives this")
        #expect(model.save())
        #expect(f.store.rows[f.clicked.id]?.definition.body == "Only the clicked pane receives this")
        #expect(f.store.rows[f.first.id] == nil && f.store.rows[f.selected.id] == nil)
        #expect(f.workspace.commandTargetPane?.id == f.first.id)
        #expect(f.workspace.windows.selectedPane(inWorkstream: f.clicked.workstreamId) == f.selected.id)
        #expect(f.workspace.windows.keyWindowID == f.firstWindow)
    }

    /// U1. Falsifier: apply retargets selection, compares mutable names, or
    /// rebases the captured original revision before writing.
    @Test func renameDoesNotRetargetCapturedSave() throws {
        let f = try F.make()
        defer { f.finish() }
        let target = f.capture()
        let model = f.editor(target)
        try f.workspace.workstreams.renamePanes([f.clicked.id: "Renamed weekly owner"])
        let owner = try #require(f.workspace.workstreams.panesByWorkstream[f.clicked.workstreamId]?.first { $0.id == f.clicked.id })
        try #require(owner.displayName == "Renamed weekly owner" && target.displayName == "Same label")
        model.draft = F.draft(body: "Saved after rename")
        #expect(model.save())
        let definition = WeeklyUsagePromptDefinition(body: "Saved after rename", remainingPercent: 5,
            removeAfterDelivery: false, source: .claude(configDir: nil))
        #expect(f.store.editCommands == [.save(paneID: f.clicked.id, expected: target.originalVersion, definition: definition)])
        #expect(f.store.rows[f.clicked.id]?.revision == 8) // Original revision 7 + one edit.
        #expect(f.workspace.commandTargetPane?.id == f.first.id)
        let reopened = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.clicked.id, inWindow: f.secondWindow)
        #expect(reopened.map(\.displayName) == .success("Renamed weekly owner"))
    }

    /// U1. Falsifier: apply/remove trusts the captured window after its pane
    /// moves or disappears, or refuses the same operation for a current host.
    @Test(arguments: ["movedSave", "movedRemove", "deletedSave", "deletedRemove"])
    func staleOwnerRefusesAndCurrentOwnerPermits(_ arm: String) throws {
        let permit = try F.make()
        defer { permit.finish() }
        let valid = permit.editor()
        #expect(arm.hasSuffix("Remove") ? valid.remove() : valid.save())
        let f = try F.make()
        defer { f.finish() }
        let target = f.capture()
        let model = f.editor(target)
        let old = f.store.rows
        if arm.hasPrefix("moved") {
            f.workspace.windows.host(workstream: f.clicked.workstreamId, in: f.firstWindow)
            try #require(f.workspace.windows.window(hosting: f.clicked.workstreamId) == f.firstWindow)
            try #require(f.firstWindow != target.windowID)
        } else {
            f.workspace.workstreams.removePane(id: f.clicked.id)
            try #require(!f.workspace.workstreams.panesByWorkstream.values.flatMap({ $0 }).contains { $0.id == f.clicked.id })
        }
        let before = f.store.editCommands.count
        #expect(!(arm.hasSuffix("Remove") ? model.remove() : model.save()))
        #expect(model.error == (arm.hasPrefix("moved") ? .staleTarget : .paneGone))
        #expect(f.store.editCommands.count == before && f.store.rows == old)
        if arm.hasPrefix("moved") {
            let fresh = f.editor(f.capture(inWindow: f.firstWindow))
            #expect(arm.hasSuffix("Remove") ? fresh.remove() : fresh.save())
        }
    }

    /// U3. Falsifier: begin accepts shell/API panes, or hides the supported
    /// Claude action by making all pane kinds fail the eligibility check.
    @Test(arguments: ["shell", "api"])
    func unsupportedPaneCannotOpenWeeklyEditor(_ kind: String) throws {
        let f = try F.make()
        defer { f.finish() }
        let unsupported = kind == "shell" ? f.shell : f.chat
        try #require(unsupported.kind == .apiChat || unsupported.cli == .shell)
        try #require(f.workspace.runtime(id: unsupported.id) != nil)
        let permit = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.clicked.id, inWindow: f.secondWindow)
        #expect(permit.map(\.paneID) == .success(f.clicked.id))
        #expect(f.workspace.beginWeeklyUsagePromptEdit(paneID: unsupported.id, inWindow: f.secondWindow) == .failure(.unsupportedPane))
    }

    /// U1/U2. Falsifier: save/remove uses the current revision instead of
    /// the original one, swallows staleRevision, or clears a losing draft.
    @Test(arguments: ["save", "remove"])
    func concurrentEditorKeepsLosingDraft(_ operation: String) throws {
        let f = try F.make()
        defer { f.finish() }
        let winner = f.editor()
        let loser = f.editor()
        try #require(winner.id != loser.id && winner.target.originalVersion == loser.target.originalVersion)
        winner.draft = F.draft(body: "Winning weekly edit")
        loser.draft = F.draft(body: "Losing local draft")
        #expect(winner.save())
        let committed = try #require(f.store.rows[f.clicked.id])
        #expect(committed.revision == 8 && committed.definition.body == "Winning weekly edit")
        #expect(!(operation == "save" ? loser.save() : loser.remove()))
        #expect(loser.error == .staleRevision && loser.draft.body == "Losing local draft")
        #expect(winner.error == nil && f.store.rows[f.clicked.id] == committed)
    }

    /// U2. Falsifier: default threshold differs from 5, default removal is
    /// enabled, or presentations share local draft storage.
    @Test func newDraftDefaultsAreFivePercentAndPersistent() throws {
        let first = WeeklyUsagePromptEditorModel.defaultDraft()
        #expect(first == WeeklyUsagePromptDraft(body: "", remainingPercent: "5", removeAfterDelivery: false))
        let f = try F.make(existing: false)
        defer { f.finish() }
        let a = f.editor()
        let b = f.editor()
        try #require(a.id != b.id && f.store.rows.isEmpty)
        a.draft.body = "Only local A changed"
        #expect(b.draft == F.draft())
        #expect(f.store.editCommands.isEmpty)
        #expect(a.save(), "explicit Save is the paired permitted write")
        #expect(f.store.rows[f.clicked.id]?.definition.body == "Only local A changed")
    }

    /// U2. Falsifier: save never invokes its callback, passes another draft,
    /// returns false after success, or fails to clear a previous error.
    @Test func modelSaveUsesCurrentDraftAndClosesOnlyOnSuccess() throws {
        let pane = PaneID()
        let row = F.record(paneID: pane)
        let target = Self.target(row)
        var calls: [WeeklyUsagePromptDraft] = []
        var fail = true
        let model = WeeklyUsagePromptEditorModel(target: target, draft: F.draft(), status: .none,
            onSave: { draft in calls.append(draft); return fail ? .failure(.persistenceFailed) : .success(row) },
            onRemove: { .failure(.unavailable) })
        model.draft.remainingPercent = "17"
        model.draft.removeAfterDelivery = true
        let draft = model.draft
        try #require(draft.body == "Wrap up the clicked pane" && draft.remainingPercent == "17" && draft.removeAfterDelivery)
        #expect(!model.save())
        #expect(model.error == .persistenceFailed && model.draft == draft && model.status == .none)
        fail = false
        #expect(model.save())
        #expect(calls == [draft, draft] && model.error == nil && model.draft == draft)
        #expect(model.status == .armed(record: row, evidence: nil, blockedReason: nil))
    }

    /// U2. Falsifier: invalid drafts invoke the persistence callback or
    /// valid boundary drafts are refused before it.
    @Test(arguments: ["", "-1", "101", "5.5", "5junk"])
    func invalidThresholdRetainsDraftAndValidSavePermits(_ text: String) throws {
        let row = F.record(paneID: PaneID())
        var calls: [WeeklyUsagePromptDraft] = []
        let model = WeeklyUsagePromptEditorModel(target: Self.target(row), draft: F.draft(), status: .none,
            onSave: { calls.append($0); return .success(row) }, onRemove: { .failure(.unavailable) })
        model.draft.remainingPercent = text
        let draft = model.draft
        try #require(model.draft.remainingPercent == text && calls.isEmpty)
        #expect(!model.save())
        #expect(model.error == .invalidThreshold && model.draft == draft && calls.isEmpty)
        model.draft.remainingPercent = "0"
        #expect(model.save())
        #expect(calls.count == 1 && calls.first?.remainingPercent == "0" && model.error == nil)
    }

    /// U2. Falsifier: read-only models invoke mutation closures, or fail to
    /// report readOnly; the writable model exercises the same operation.
    @Test(arguments: ["save", "remove"])
    func readOnlyRefusesAndWritablePermits(_ operation: String) throws {
        let row = F.record(paneID: PaneID())
        var writes = 0
        func model(writable: Bool) -> WeeklyUsagePromptEditorModel {
            WeeklyUsagePromptEditorModel(target: Self.target(row), draft: F.draft(), status: .armed(record: row, evidence: nil, blockedReason: nil),
                canMutate: writable, onSave: { _ in writes += 1; return .success(row) },
                onRemove: { writes += 1; return .success(PromptScheduleCancellation(dismissedQueuedCount: 0, alreadyOfferedCount: 0)) })
        }
        let locked = model(writable: false)
        let original = locked.draft
        try #require(!locked.canMutate && writes == 0)
        #expect(!(operation == "save" ? locked.save() : locked.remove()))
        #expect(locked.error == .readOnly && locked.draft == original && writes == 0)
        let writable = model(writable: true)
        try #require(writable.canMutate)
        #expect(operation == "save" ? writable.save() : writable.remove())
        #expect(writes == 1 && writable.error == nil)
    }

    /// U2. Falsifier: hide/disable Remove for fired or pending consent,
    /// return success on failure, or keep fired status after successful removal.
    @Test(arguments: ["fired", "queued", "offered"])
    func firedAndPendingRemovalKeepsFailureUntilSuccessfulRetry(_ state: String) throws {
        let row = F.record(paneID: PaneID(), fired: true)
        let waiting: PeerMessageState? = state == "fired" ? nil : (state == "queued" ? .queued : .offered)
        let status = WeeklyUsagePromptStatus.fired(record: row, waitingState: waiting)
        var fail = true
        var removes = 0
        let model = WeeklyUsagePromptEditorModel(target: Self.target(row), draft: F.draft(), status: status,
            onSave: { _ in .failure(.unavailable) }, onRemove: {
                removes += 1
                return fail ? .failure(.persistenceFailed) : .success(PromptScheduleCancellation(dismissedQueuedCount: 0, alreadyOfferedCount: state == "offered" ? 1 : 0))
            })
        try #require(row.firedCycle == 3 && row.boundMessageID != nil && model.target.originalVersion?.revision == 7)
        let draft = model.draft
        #expect(!model.remove())
        #expect(model.error == .persistenceFailed && model.draft == draft && model.status == status)
        fail = false
        #expect(model.remove())
        #expect(removes == 2 && model.status == .none && model.error == nil)
    }

    private static func target(_ row: WeeklyUsagePromptRecord) -> WeeklyUsagePromptEditTarget {
        WeeklyUsagePromptEditTarget(id: UUID(), paneID: row.paneID, windowID: WindowID(), displayName: "Weekly owner",
            source: row.definition.source, originalVersion: PromptScheduleVersion(scheduleID: row.id, revision: row.revision),
            originalDefinition: row.definition)
    }
}

extension WeeklyUsagePromptEditorTests {
    private typealias Scan = AIProviderSettingsSourceScanTests

    private static func productionSource(_ path: String, declaration: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Flightdeck").appendingPathComponent(path)
        try #require(FileManager.default.fileExists(atPath: file.path), "U3 required production surface file must exist")
        let text = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: file, encoding: .utf8))
        try #require(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.contains(declaration),
            "U3 source scan must inspect its nonempty declared production view")
        return text
    }

    private static func compact(_ text: String) -> String {
        var result = ""
        var quoted = false
        var escaped = false
        for character in text {
            if quoted {
                result.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "\"" {
                quoted = true
                result.append(character)
            } else if !character.isWhitespace { result.append(character) }
        }
        return result
    }

    private static func containsCode(_ code: String, in text: String) -> Bool {
        compact(text).contains(compact(code))
    }

    /// Do not let the shared scanner treat truncated source as a complete body.
    private static func block(after anchor: String, in text: String) -> (body: String, remainder: String)? {
        var depth = 0
        var quoted = false
        var escaped = false
        for character in text {
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "\"" { quoted = true }
            else if character == "{" { depth += 1 }
            else if character == "}" {
                depth -= 1
                if depth < 0 { return nil }
            }
        }
        guard !quoted && depth == 0 else { return nil }
        return Scan.bracedBody(after: anchor, in: text)
    }

    private static func railHasBothPromptMenus(_ text: String) -> Bool {
        guard let menu = block(after: ".contextMenu", in: text),
              let cli = block(after: "private func weeklyUsagePromptCLI(for paneID: PaneID) -> CLIKind?", in: text) else { return false }
        let expectedCLI = """
            guard case .terminal(let session)? = workspace.runtime(id: paneID) else { return nil }
            return session.cli
            """
        return containsCode("PromptScheduleMenuItem(workspace: workspace, paneID: row.id, onOpen: onEditPromptSchedule)", in: menu.body)
            && compact(cli.body) == compact(expectedCLI)
            && Scan.balancedArguments(of: "WeeklyUsagePromptMenuItem(", in: menu.body).contains {
                containsCode("paneID: row.id", in: $0) && containsCode("onOpen: onEditWeeklyUsagePrompt", in: $0)
                    && containsCode("cli: weeklyUsagePromptCLI(for: row.id)", in: $0) && containsCode("status:", in: $0)
            }
    }

    /// U3. Falsifier: omit either actual rail menu call or connect the weekly
    /// action to another pane or to the interval callback.
    @Test func actualRailRendersSeparateWeeklyAndIntervalActions() throws {
        let control = """
            .contextMenu {
                PromptScheduleMenuItem(workspace: workspace, paneID: row.id, onOpen: onEditPromptSchedule)
                WeeklyUsagePromptMenuItem(paneID: row.id, cli: weeklyUsagePromptCLI(for: row.id), status: status, onOpen: onEditWeeklyUsagePrompt)
            }
            private func weeklyUsagePromptCLI(for paneID: PaneID) -> CLIKind? {
                guard case .terminal(let session)? = workspace.runtime(id: paneID) else { return nil }
                return session.cli
            }
            """
        try #require(Self.railHasBothPromptMenus(control))
        for (before, after) in [("WeeklyUsagePromptMenuItem(", "UnusedMenu("), ("PromptScheduleMenuItem(", "UnusedInterval("),
                                ("paneID: row.id", "paneID: selected.id"), ("onOpen: onEditWeeklyUsagePrompt", "onOpen: onEditPromptSchedule"),
                                ("cli: weeklyUsagePromptCLI(for: row.id)", "cli: .claude"), ("return nil", "return .claude"),
                                ("return session.cli", "return .claude"), ("workspace.runtime(id: paneID)", "workspace.runtime(id: selectedID)")] {
            #expect(!Self.railHasBothPromptMenus(control.replacingOccurrences(of: before, with: after)))
        }
        #expect(!Self.railHasBothPromptMenus(""))
        #expect(!Self.railHasBothPromptMenus(String(control.dropLast())))
        #expect(!Self.railHasBothPromptMenus(control.replacingOccurrences(of: ".contextMenu", with: ".unused")))
        let source = try Self.productionSource("UI/WorkstreamRailView.swift", declaration: "struct WorkstreamRailView")
        #expect(Self.railHasBothPromptMenus(source))
    }

    private static func weeklyMenuIsValueScopedAndGuarded(_ text: String) -> Bool {
        guard !text.contains("PaneWorkspace"), let body = block(after: "var body: some View", in: text),
              let eligible = block(after: "if cli == .claude || cli == .codex", in: body.body) else { return false }
        return containsCode("let cli: CLIKind?", in: text)
            && compact(body.body).hasPrefix("ifcli==.claude||cli==.codex{")
            && compact(eligible.body).hasPrefix("Button(")
            && containsCode("onOpen(paneID)", in: eligible.body)
            && eligible.body.contains("Button(")
            && text.contains("Weekly Usage Prompt")
    }

    /// U3. Falsifier: render the weekly Button for shell/API panes, bypass
    /// its callback, or give this value/closure menu a workspace reference.
    @Test func actualWeeklyMenuGuardsSupportedCLIsAndUsesItsCallback() throws {
        let control = """
            struct WeeklyUsagePromptMenuItem: View {
                let cli: CLIKind?
                var body: some View {
                    if cli == .claude || cli == .codex { Button("Weekly Usage Prompt…") { onOpen(paneID) } }
                }
            }
            """
        try #require(Self.weeklyMenuIsValueScopedAndGuarded(control))
        for (before, after) in [("if cli == .claude || cli == .codex", "if true"),
                                ("if cli == .claude || cli == .codex", "if false"),
                                ("onOpen(paneID)", "onOpen(selectedID)"), ("let cli: CLIKind?", "let workspace: PaneWorkspace")] {
            #expect(!Self.weeklyMenuIsValueScopedAndGuarded(control.replacingOccurrences(of: before, with: after)))
        }
        #expect(!Self.weeklyMenuIsValueScopedAndGuarded(""))
        #expect(!Self.weeklyMenuIsValueScopedAndGuarded(String(control.dropLast())))
        let source = try Self.productionSource("UI/WeeklyUsagePromptMenuItem.swift", declaration: "struct WeeklyUsagePromptMenuItem")
        #expect(Self.weeklyMenuIsValueScopedAndGuarded(source))
    }

    private static func rootCapturesWeeklyTarget(_ text: String) -> Bool {
        guard let arguments = Scan.balancedArguments(of: "WorkstreamRailView(", in: text).first,
              let callback = block(after: "onEditWeeklyUsagePrompt:", in: arguments) else { return false }
        return containsCode("workspace.beginWeeklyUsagePromptEdit(paneID: paneID, inWindow: windowID)", in: callback.body)
            && containsCode("case .success(let target):", in: callback.body)
            && containsCode("WeeklyUsagePromptEditorModel(target: target", in: callback.body)
            && containsCode("workspace.applyWeeklyUsagePrompt(target, draft: draft)", in: callback.body)
            && containsCode("workspace.removeWeeklyUsagePrompt(target)", in: callback.body)
    }

    static func singlePromptSheetHostsBoth(_ text: String) -> Bool {
        let pattern = #"\.sheet\(item:\s*\$\w+,\s*onDismiss:\s*\{\s*focusToken\s*\+=\s*1\s*\}\s*\)\s*\{\s*\w+\s+in"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let sheets = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> String? in
            guard let range = Range(match.range, in: text) else { return nil }
            return block(after: String(text[range]), in: text)?.body
        }
        let promptSheets = sheets.filter { $0.contains("PromptScheduleEditorSheet(") || $0.contains("WeeklyUsagePromptEditorSheet(") }
        return promptSheets.count == 1 && promptSheets.first?.contains("PromptScheduleEditorSheet(model: model)") == true
            && promptSheets.first?.contains("WeeklyUsagePromptEditorSheet(model: model)") == true
    }

    /// U1/U3. Falsifier: root opens against global selection, captures a
    /// different target in either closure, drops the sheet, splits prompt
    /// editors across separate sheets, or loses terminal focus restoration.
    @Test func actualRootCapturesWindowTargetAndHostsOnePromptRoute() throws {
        let callback = """
            WorkstreamRailView(onEditWeeklyUsagePrompt: { paneID in
                switch workspace.beginWeeklyUsagePromptEdit(paneID: paneID, inWindow: windowID) {
                case .success(let target): route = WeeklyUsagePromptEditorModel(target: target, draft: draft,
                    onSave: { draft in workspace.applyWeeklyUsagePrompt(target, draft: draft) },
                    onRemove: { workspace.removeWeeklyUsagePrompt(target) })
                }
            })
            """
        try #require(Self.rootCapturesWeeklyTarget(callback))
        for (before, after) in [("inWindow: windowID", "inWindow: keyWindowID"), ("paneID: paneID", "paneID: selectedID"),
                                ("applyWeeklyUsagePrompt(target,", "applyWeeklyUsagePrompt(other,"),
                                ("removeWeeklyUsagePrompt(target)", "removeWeeklyUsagePrompt(other)"),
                                ("onEditWeeklyUsagePrompt:", "onUnused:")] {
            #expect(!Self.rootCapturesWeeklyTarget(callback.replacingOccurrences(of: before, with: after)))
        }
        #expect(!Self.rootCapturesWeeklyTarget(""))
        #expect(!Self.rootCapturesWeeklyTarget(callback.replacingOccurrences(of: "})", with: ")")))
        let sheet = """
            .sheet(item: $promptEditor, onDismiss: { focusToken += 1 }) { route in
                switch route {
                case .interval(let model): PromptScheduleEditorSheet(model: model)
                case .weekly(let model): WeeklyUsagePromptEditorSheet(model: model)
                }
            }
            """
        try #require(Self.singlePromptSheetHostsBoth(sheet))
        for (before, after) in [("WeeklyUsagePromptEditorSheet(", "UnusedSheet("), ("PromptScheduleEditorSheet(", "UnusedInterval("),
                                ("focusToken += 1", "unrelated += 1"), (".sheet(item:", ".sheet(isPresented:")] {
            #expect(!Self.singlePromptSheetHostsBoth(sheet.replacingOccurrences(of: before, with: after)))
        }
        #expect(!Self.singlePromptSheetHostsBoth(""))
        #expect(!Self.singlePromptSheetHostsBoth(String(sheet.dropLast())))
        #expect(!Self.singlePromptSheetHostsBoth(sheet + sheet))
        let source = try Self.productionSource("UI/ConsoleRootView.swift", declaration: "struct ConsoleRootView")
        #expect(Self.rootCapturesWeeklyTarget(source))
        #expect(Self.singlePromptSheetHostsBoth(source))
    }

    private static func successButton(_ title: String, operation: String, in text: String) -> Bool {
        guard let button = block(after: "Button(\"\(title)\")", in: text) else { return false }
        return compact(button.body) == compact("if model.\(operation)() { dismiss() }")
    }

    /// U2/U3. Falsifier: disconnect a draft field, remove visible labels or
    /// status, dismiss on a failed operation, hide Remove for fired consent,
    /// mutate on Close, or omit read-only/keyboard/error treatment.
    @Test func actualWeeklySheetBindsFieldsStatusAndSuccessOnlyDismissal() throws {
        for (title, operation) in [("Save Weekly Usage Prompt", "save"), ("Remove", "remove")] {
            let control = "Button(\"\(title)\") { if model.\(operation)() { dismiss() } }"
            try #require(Self.successButton(title, operation: operation, in: control))
            for action in ["dismiss()", "if !model.\(operation)() { dismiss() }", "_ = model.\(operation)(); dismiss()", ""] {
                #expect(!Self.successButton(title, operation: operation, in: "Button(\"\(title)\") { \(action) }"))
            }
            #expect(!Self.successButton(title, operation: operation, in: ""))
            #expect(!Self.successButton(title, operation: operation, in: String(control.dropLast())))
        }
        let source = try Self.productionSource("UI/WeeklyUsagePromptEditorSheet.swift", declaration: "struct WeeklyUsagePromptEditorSheet")
        let body = try #require(Self.block(after: "var body: some View", in: source))
        for code in ["TextEditor(text: $model.draft.body)", "TextField(\"\", text: $model.draft.remainingPercent)",
                     "Toggle(\"Remove after delivery\", isOn: $model.draft.removeAfterDelivery)",
                     "Text(\"Prompt\")", "Text(\"Weekly usage remaining at or below\")",
                     ".accessibilityLabel(\"Prompt\")", ".accessibilityLabel(\"Weekly usage remaining at or below\")",
                     ".disabled(!model.canMutate)", "switch model.status", "if let error = model.error",
                     "Text(error.editorMessage)", "if model.target.originalVersion != nil",
                     ".keyboardShortcut(.cancelAction)", ".keyboardShortcut(.defaultAction)"] {
            try #require(Self.containsCode(code, in: code))
            #expect(!Self.containsCode(code, in: ""))
            #expect(Self.containsCode(code, in: body.body))
        }
        #expect(Self.successButton("Save Weekly Usage Prompt", operation: "save", in: body.body))
        #expect(Self.successButton("Remove", operation: "remove", in: body.body))
        let status = try #require(Self.block(after: "switch model.status", in: body.body))
        for statusCase in ["case .none", "case .armed", "case .fired", "case .unavailable"] {
            #expect(status.body.contains(statusCase))
        }
        for statusText in ["Armed", "Waiting for current weekly usage", "Fired", "Pending", "Offered"] {
            #expect(body.body.contains(statusText))
        }
        #expect(Self.containsCode("Text(failure.editorMessage)", in: status.body))
        let removable = try #require(Self.block(after: "if model.target.originalVersion != nil", in: body.body))
        #expect(Self.compact(removable.body).hasPrefix("Button(\"Remove\")"))
        #expect(Self.successButton("Remove", operation: "remove", in: removable.body))
        #expect(!removable.body.contains("switch model.status") && !removable.body.contains("if case"))
        let close = try #require(Self.block(after: "Button(\"Close\")", in: body.body))
        #expect(Self.compact(close.body) == "dismiss()")
        #expect(!body.body.contains(".onChange("))
        for words in [["already", "offered", "cannot", "recalled"], ["Codex", "empty"],
                      ["delivery", "context", "execution"], ["source"], ["provider"], ["next", "reset"]] {
            #expect(words.allSatisfy { body.body.localizedCaseInsensitiveContains($0) })
        }
    }
}
