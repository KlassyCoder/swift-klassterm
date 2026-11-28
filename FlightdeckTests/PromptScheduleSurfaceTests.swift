import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flightdeck

/// Actual native hosted inputs and binding, plus scoped production-source
/// wiring. SwiftUI virtual menu/button rendering, activation, visible errors,
/// keyboard/focus and VoiceOver behavior require the separate M1 GUI check.
@MainActor
@Suite("Prompt schedule surfaces (B4 R44)", .serialized)
struct PromptScheduleSurfaceTests {
    private typealias F = PromptScheduleEditorFixture
    private typealias S = AIProviderSettingsSourceScanTests

    @MainActor
    private final class Host {
        let window: NSWindow
        let view: NSHostingView<AnyView>

        init<V: View>(_ content: V) {
            view = NSHostingView(rootView: AnyView(content))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            view.frame = NSRect(x: 0, y: 0, width: 720, height: 900)
        }

        func settle() async throws {
            for _ in 0..<3 {
                view.needsLayout = true
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            view.layoutSubtreeIfNeeded()
        }

        var views: [NSView] {
            func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
            return descendants(view)
        }

        func requireOccupancy(_ input: NSView) throws {
            let bounds = view.bounds
            let rect = input.convert(input.bounds, to: view)
            for value in [bounds.minX, bounds.minY, bounds.width, bounds.height,
                          rect.minX, rect.minY, rect.width, rect.height] {
                try #require(value.isFinite, "host and input geometry must be finite")
            }
            try #require(bounds.width > 0 && bounds.height > 0 && rect.width > 0 && rect.height > 0)
            #expect(!input.isHiddenOrHasHiddenAncestor)
            #expect(bounds.insetBy(dx: -1, dy: -1).contains(rect), "native input must occupy the actual host")
        }
    }

    private static func source(_ path: String, declaration: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Flightdeck").appendingPathComponent(path)
        try #require(FileManager.default.fileExists(atPath: file.path), "required production source must exist")
        let source = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: file, encoding: .utf8))
        try #require(source.contains(declaration) && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "source scan must inspect its declared production surface")
        return source
    }

    private static func matches(_ pattern: String, _ source: String) -> Bool {
        source.range(of: pattern, options: .regularExpression) != nil
    }

    private static func capture(_ pattern: String, _ source: String) throws -> String? {
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[range])
    }

    /// R44-H1/H2. Remove/duplicate an input, move it outside the host, or
    /// replace the interval binding with a constant or another draft property.
    @Test(arguments: [false, true])
    func hostedFormNativeInputsAreBoundAndInsideHost(existing: Bool) async throws {
        let f = try F.make(existing: existing)
        defer { f.finish() }
        let model = f.editor()
        model.draft = F.draft(body: "Distinct native prompt sentinel")
        model.draft.intervalValue = "17"
        let initialDraft = model.draft
        let persisted = f.store.rows
        let host = Host(PromptScheduleEditorSheet(model: model))
        defer { host.window.close() }
        try await host.settle()
        let fields = host.views.compactMap { $0 as? NSTextField }.filter {
            $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "17"
        }
        try #require(fields.count == 1, "exactly one actual editable interval input must carry its initial draft")
        let field = try #require(fields.first)
        let editors = host.views.compactMap { $0 as? NSTextView }.filter {
            !$0.isHiddenOrHasHiddenAncestor && $0.string == "Distinct native prompt sentinel"
        }
        try #require(editors.count == 1, "exactly one actual prompt editor must carry its initial draft")
        let editor = try #require(editors.first)
        try #require(field.isEnabled && editor.isEditable && editor.isSelectable)
        try host.requireOccupancy(field)
        try host.requireOccupancy(editor)
        #expect(model.draft == initialDraft && f.store.rows == persisted)
        try #require(f.store.editCommands.isEmpty)
        let delegate = try #require(field.delegate, "the production native field needs its real editing delegate")
        try #require(delegate.responds(to: #selector(NSTextFieldDelegate.controlTextDidChange(_:))),
            "the native editing delegate must implement text-change delivery")
        field.stringValue = "23"
        delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await host.settle()
        #expect(field.stringValue == "23")
        #expect(model.draft.intervalValue == "23", "native edit must reach the production SwiftUI binding")
        var expectedDraft = initialDraft
        expectedDraft.intervalValue = "23"
        #expect(model.draft == expectedDraft, "an interval edit must preserve every other local field")
        #expect(editor.string == "Distinct native prompt sentinel")
        #expect(field.isEnabled && editor.isEditable && editor.isSelectable)
        try host.requireOccupancy(field)
        try host.requireOccupancy(editor)
        #expect(f.store.rows == persisted)
        #expect(f.store.editCommands.isEmpty, "a native draft edit is not persisted consent")
    }

    // Remove formatting whitespace only outside string literals: label text
    // remains exact, including its spaces and ellipsis.
    private static func normalized(_ source: String) -> String {
        var result = ""
        var quoted = false
        var escaped = false
        for character in source {
            if quoted {
                result.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "\"" {
                quoted = true
                result.append(character)
            } else if !character.isWhitespace {
                result.append(character)
            }
        }
        return result
    }

    /// Reject incomplete snippets before using the shared balanced-body scanner.
    private static func block(_ anchor: String, in source: String) -> (body: String, remainder: String)? {
        guard source.components(separatedBy: anchor).count == 2 else { return nil }
        var depth = 0
        var quoted = false
        var escaped = false
        for character in source {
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
        return S.bracedBody(after: anchor, in: source)
    }

    private static func directBlock(_ anchor: String, in source: String) -> (body: String, remainder: String)? {
        guard let range = source.range(of: anchor), let result = block(anchor, in: source) else { return nil }
        var depth = 0
        var quoted = false
        var escaped = false
        for character in source[..<range.lowerBound] {
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "\"" { quoted = true }
            else if character == "{" { depth += 1 }
            else if character == "}" { depth -= 1 }
        }
        return depth == 0 && !quoted ? result : nil
    }

    private static let supportGuard = """
        if case .terminal(let session)? = workspace.runtime(id: paneID),
           session.cli == .claude || session.cli == .codex
        """
    private static let menuAction = """
        let status = workspace.promptScheduleEditorStatus(paneID: paneID)
        Button(title(for: status)) { onOpen(paneID) }
        """
    private static let titleFunction = """
        private func title(for status: PromptScheduleStatus) -> String {
            switch status {
            case .none: return "Prompt Schedule: None…"
            case .active: return "Prompt Schedule: Active…"
            case .ended: return "Prompt Schedule: Ended…"
            case .unavailable: return "Prompt Schedule: Unavailable…"
            }
        }
        """
    private static let menuControl = """
        var body: some View {
            \(supportGuard) { \(menuAction) }
        }
        \(titleFunction)
        """

    private static func menuWiring(_ source: String) -> Bool {
        guard let body = block("var body: some View", in: source),
              let supported = block(normalized(supportGuard), in: normalized(body.body)),
              let title = block("private func title(for status: PromptScheduleStatus) -> String", in: source),
              let expectedTitle = block("private func title(for status: PromptScheduleStatus) -> String", in: titleFunction)
        else { return false }
        return normalized(supported.body) == normalized(menuAction)
            && normalized(title.body) == normalized(expectedTitle.body)
    }

    private static func supportedMenu(_ source: String) -> Bool {
        guard let body = block("var body: some View", in: source),
              let supported = block(normalized(supportGuard), in: normalized(body.body)) else { return false }
        return normalized(body.body) == normalized(supportGuard + " { " + supported.body + " }")
            && S.balancedArguments(of: "Button(", in: supported.body).count == 1
            && supported.body.contains("Button(title(for:status))")
    }

    /// R44-S1. Change any case/label, disconnect snapshot or callback, use
    /// another pane, or put the expected strings in unrelated dead code.
    @Test func menuSourceUsesFullSnapshotMappingAndClickedRow() throws {
        try #require(Self.menuWiring(Self.menuControl))
        for state in ["none", "active", "ended", "unavailable"] {
            #expect(!Self.menuWiring(Self.menuControl.replacingOccurrences(of: "case .\(state):", with: "case .wrong:")))
            let label = state.prefix(1).uppercased() + String(state.dropFirst())
            #expect(!Self.menuWiring(Self.menuControl.replacingOccurrences(of: "Prompt Schedule: \(label)…", with: "Wrong label")))
            #expect(!Self.menuWiring(Self.menuControl.replacingOccurrences(of: "case .\(state): return \"Prompt Schedule: \(label)…\"", with: "")))
        }
        for (before, after) in [
            ("switch status", "switch otherStatus"),
            ("Button(title(for: status))", "Button(\"Prompt Schedule: None…\")"),
            ("onOpen(paneID)", ""),
            ("onOpen(paneID)", "onOpen(PaneID())"),
            ("onOpen(paneID)", "onOpen(workspace.commandTargetPane.id)"),
            ("onOpen(paneID)", "onOpen(workspace.selectedPaneID)"),
            ("promptScheduleEditorStatus(paneID: paneID)", "promptScheduleEditorStatus(paneID: PaneID())")
        ] {
            #expect(!Self.menuWiring(Self.menuControl.replacingOccurrences(of: before, with: after)))
        }
        #expect(!Self.menuWiring(Self.menuControl.replacingOccurrences(of: "switch status", with: "switch otherStatus") + Self.titleFunction))
        #expect(!Self.menuWiring("var body: some View {} " + Self.titleFunction))
        #expect(!Self.menuWiring(String(Self.menuControl.dropLast())))
        let source = try Self.source("UI/PromptScheduleMenuItem.swift", declaration: "struct PromptScheduleMenuItem")
        #expect(Self.menuWiring(source))
    }

    /// R44-S2. Remove terminal/CLI eligibility, exclude either supported CLI,
    /// substitute shell, or place the schedule Button outside the guard.
    @Test func menuSourceRestrictsSupportedRows() throws {
        try #require(Self.supportedMenu(Self.menuControl))
        for (before, after) in [
            ("if case .terminal(let session)? = workspace.runtime(id: paneID),", "if true,"),
            ("session.cli == .claude || session.cli == .codex", "true"),
            ("session.cli == .claude || ", ""),
            (" || session.cli == .codex", ""),
            (".claude ||", ".shell ||"),
            (".codex {", ".shell {")
        ] {
            #expect(!Self.supportedMenu(Self.menuControl.replacingOccurrences(of: before, with: after)))
        }
        let outside = "var body: some View { \(Self.supportGuard) {} \(Self.menuAction) }"
        #expect(!Self.supportedMenu(outside))
        #expect(!Self.supportedMenu("var body: some View {}"))
        let source = try Self.source("UI/PromptScheduleMenuItem.swift", declaration: "struct PromptScheduleMenuItem")
        #expect(Self.supportedMenu(source))
    }

    /// R44-S2 workspace evidence. Bypass the actual unsupported-pane gate
    /// for a shell or ready API session; the clicked Codex is a paired permit.
    @Test(arguments: ["shell", "apiChat"])
    func unsupportedWorkspaceRowsRefuseEditing(kind: String) throws {
        let f = try F.make(existing: false)
        defer { f.finish() }
        let paneID = kind == "shell" ? f.shell.id : f.chat.id
        if kind == "apiChat" {
            guard case .apiChat(let session)? = f.workspace.runtime(id: paneID) else {
                Issue.record("API control must be a real ready APIChatSession"); return
            }
            try #require(session.state == .ready)
        } else {
            guard case .terminal(let session)? = f.workspace.runtime(id: paneID) else {
                Issue.record("shell control must be an actual terminal"); return
            }
            try #require(session.cli == .shell)
        }
        guard case .success(let target) = f.workspace.beginPromptScheduleEdit(paneID: f.clicked.id, inWindow: f.secondWindow) else {
            Issue.record("the same workspace must permit the supported clicked row"); return
        }
        #expect(target.paneID == f.clicked.id)
        #expect(f.workspace.beginPromptScheduleEdit(paneID: paneID, inWindow: f.secondWindow) == .failure(.unsupportedPane))
        #expect(f.store.editCommands.isEmpty)
    }

    private static let footerControl = """
        HStack {
            if model.target.originalVersion != nil {
                Button("Cancel Schedule") { if model.cancelSchedule() { dismiss() } }
                .disabled(!model.canMutate)
            }
            Spacer()
            Button("Close") { dismiss() }
            .keyboardShortcut(.cancelAction)
            Button("Save Schedule") { if model.save() { dismiss() } }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canMutate)
        }
        """

    private static func cancelAffordance(_ source: String) -> Bool {
        let footers = PaneActionSurfacesScanTests.blocks(after: "HStack", in: source)
            .filter { $0.contains("Button(\"Save Schedule\")") }
        guard source.components(separatedBy: "Button(\"Cancel Schedule\")").count == 2,
              footers.count == 1, let footer = footers.first,
              let conditional = directBlock("if model.target.originalVersion != nil", in: footer),
              let cancel = directBlock("Button(\"Cancel Schedule\")", in: conditional.body) else { return false }
        return normalized(conditional.body) == normalized("""
            Button("Cancel Schedule") { \(cancel.body) }
            .disabled(!model.canMutate)
            """)
            && !conditional.remainder.contains("Button(\"Cancel Schedule\")")
            && directBlock("Button(\"Save Schedule\")", in: footer) != nil
            && directBlock("Button(\"Close\")", in: footer) != nil
    }

    /// R44-S3. Make Cancel unconditional, compare with nil, guard another
    /// property, omit it, or leave originalVersion only in unrelated code.
    @Test func cancelAffordanceRequiresAnExistingSchedule() throws {
        try #require(Self.cancelAffordance(Self.footerControl))
        for (before, after) in [
            ("originalVersion != nil", "originalVersion == nil"),
            ("if model.target.originalVersion != nil", "if model.canMutate"),
            ("Button(\"Cancel Schedule\")", "Button(\"Wrong\")"),
            ("Button(\"Save Schedule\")", "Button(\"Wrong\")"),
            ("Button(\"Close\")", "Button(\"Wrong\")")
        ] {
            #expect(!Self.cancelAffordance(Self.footerControl.replacingOccurrences(of: before, with: after)))
        }
        let unconditional = """
            HStack {
                Button("Cancel Schedule") { if model.cancelSchedule() { dismiss() } }
                Button("Save Schedule") { if model.save() { dismiss() } }
                Button("Close") { dismiss() }
            }
            if model.target.originalVersion != nil { Text("unrelated") }
            """
        #expect(!Self.cancelAffordance(unconditional))
        #expect(!Self.cancelAffordance(Self.footerControl.replacingOccurrences(
            of: "if model.target.originalVersion != nil {",
            with: "if false { if model.target.originalVersion != nil {} } if model.canMutate {")))
        #expect(!Self.cancelAffordance("HStack {}"))
        let source = try Self.source("UI/PromptScheduleEditorSheet.swift", declaration: "struct PromptScheduleEditorSheet")
        let body = try #require(Self.block("var body: some View", in: source))
        #expect(Self.cancelAffordance(body.body))
    }

    /// R44/SP11. Remove root wiring; capture a selected/global pane;
    /// create a new target at save; attach sheet inside Menu/contextMenu;
    /// split the shared prompt route into independent sheets, or omit this
    /// window's terminal focus restoration. The missing shared route is an
    /// intentional assertion-red checkpoint for Weekly Usage batch 4.
    @Test func rowCallbackAndRootSheetCarryExactTarget() throws {
        let pattern = #"PromptScheduleMenuItem\(\s*workspace:\s*workspace\s*,\s*paneID:\s*row\.id\s*,\s*onOpen:\s*onEditPromptSchedule\s*\)"#
        let good = "PromptScheduleMenuItem(workspace: workspace, paneID: row.id, onOpen: onEditPromptSchedule)"
        try #require(Self.matches(pattern, good))
        try #require(!Self.matches(pattern, good.replacingOccurrences(of: "row.id", with: "PaneID()")))
        let rail = try Self.source("UI/WorkstreamRailView.swift", declaration: "struct WorkstreamRailView")
        let contexts = PaneActionSurfacesScanTests.blocks(after: ".contextMenu", in: rail)
        let row = try #require(contexts.first { $0.contains("PaneActionMenuItems(") }, "scan premise: actual row context menu exists")
        #expect(Self.matches(pattern, row))
        let root = try Self.source("UI/ConsoleRootView.swift", declaration: "struct ConsoleRootView")
        let statePattern = #"@State\s+private\s+var\s+([A-Za-z_][A-Za-z0-9_]*):\s*[A-Za-z_][A-Za-z0-9_]*Route\?"#
        try #require(try Self.capture(statePattern, "@State private var editor: PromptEditorRoute?") == "editor")
        try #require(try Self.capture(statePattern, "private var editor: PromptEditorRoute?") == nil)
        try #require(try Self.capture(statePattern, "@State private var editor: PromptScheduleEditorModel?") == nil)
        let state = try #require(try Self.capture(statePattern, root), "each real console root owns its shared prompt editor route")
        let opener = try #require(S.bracedBody(after: "onEditPromptSchedule:", in: root), "root must pass the row's opening callback")
        let paneID = try #require(try Self.capture(#"^\s*([A-Za-z_][A-Za-z0-9_]*)\s+in"#, opener.body))
        #expect(Self.matches(#"workspace\.beginPromptScheduleEdit\(\s*paneID:\s*"# + NSRegularExpression.escapedPattern(for: paneID) + #"\s*,\s*inWindow:\s*windowID\s*\)"#, opener.body))
        let captured = try #require(try Self.capture(#"PromptScheduleEditorModel\(\s*target:\s*([A-Za-z_][A-Za-z0-9_]*)"#, opener.body))
        #expect(Self.matches(#"workspace\.applyPromptSchedule\(\s*"# + NSRegularExpression.escapedPattern(for: captured) + #"\s*,\s*draft:"#, opener.body))
        #expect(Self.matches(#"workspace\.cancelPromptSchedule\(\s*"# + NSRegularExpression.escapedPattern(for: captured) + #"\s*\)"#, opener.body))
        #expect(opener.body.contains("[weak workspace]"))
        #expect(root.contains("PromptScheduleEditorModel.defaultDraft(at:"), "the production opener must use the default seam exercised by R42")
        let sheetCall = ".sheet(item: $" + state
        let sheet = try #require(S.bracedBody(after: sheetCall, in: root), "the root attaches the schedule sheet")
        #expect(sheet.body.contains("focusToken += 1"))
        let suffix = sheet.remainder
        #expect(suffix.contains("PromptScheduleEditorSheet(model:"))
        #expect(WeeklyUsagePromptEditorTests.singlePromptSheetHostsBoth(root), "the one prompt sheet host renders both interval and weekly editors")
        let menuBodies = PaneActionSurfacesScanTests.blocks(after: "Menu(", in: root)
            + PaneActionSurfacesScanTests.blocks(after: ".contextMenu", in: root)
        #expect(menuBodies.allSatisfy { !$0.contains(sheetCall) })
        for forbidden in ["workspace.selectedPaneID", "workspace.commandTargetPane", "workspace.commandTargetWindowID"] {
            #expect(!opener.body.contains(forbidden))
        }
    }

    private static func successAction(_ title: String, operation: String, in source: String) -> Bool {
        guard let action = block("Button(\"\(title)\")", in: source) else { return false }
        return normalized(action.body) == normalized("if model.\(operation)() { dismiss() }")
    }

    private static func closeAction(_ source: String) -> Bool {
        guard let action = block("Button(\"Close\")", in: source) else { return false }
        return normalized(action.body) == "dismiss()"
    }

    private static let errorControl = """
        if let error = model.error {
            Text(error.editorMessage)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        """

    private static func inlineError(_ source: String) -> Bool {
        guard let error = directBlock("if let error = model.error", in: source),
              let expected = block("if let error = model.error", in: errorControl) else { return false }
        return normalized(error.body) == normalized(expected.body)
    }

    private static let boundInputControls = [
        """
        TextEditor(text: $model.draft.body)
            .accessibilityLabel("Prompt")
        """,
        """
        DatePicker("Start", selection: $model.draft.startAt, displayedComponents: [.date, .hourAndMinute])
            .accessibilityLabel("Start")
        """,
        """
        Toggle("End date", isOn: Binding(
            get: { model.draft.endAt != nil },
            set: { model.draft.endAt = $0 ? model.draft.startAt.addingTimeInterval(3600) : nil }
        ))
        .accessibilityLabel("End date")
        """,
        """
        DatePicker("End", selection: Binding(
            get: { model.draft.endAt ?? model.draft.startAt.addingTimeInterval(3600) },
            set: { model.draft.endAt = $0 }
        ), displayedComponents: [.date, .hourAndMinute])
        .accessibilityLabel("End")
        """,
        """
        TextField("", text: $model.draft.intervalValue)
            .accessibilityLabel("Interval")
        """
    ]

    private static func boundInput(_ control: String, in source: String) -> Bool {
        normalized(source).contains(normalized(control))
    }

    private static func statusRenderer(_ source: String) -> Bool {
        guard let status = block("switch model.status", in: source) else { return false }
        return [#"case .none: Text("No saved schedule.")"#,
                #"case .active(_, let nextDueAt, let waitingState, let blockedReason): Text("Active schedule")"#,
                #"case .ended: Text("Ended schedule. Save new dates to schedule future prompts.")"#,
                #"case .unavailable(let failure): Text(failure.editorMessage)"#]
            .allSatisfy { normalized(status.body).contains(normalized($0)) }
    }

    /// R44-S4. Dismiss before/after a failed operation, omit the operation,
    /// run the wrong operation, mutate on Close, or disconnect inline error.
    @Test func formLabelsAndDismissalAreConnectedToModel() throws {
        let source = try Self.source("UI/PromptScheduleEditorSheet.swift", declaration: "struct PromptScheduleEditorSheet")
        let body = try #require(Self.block("var body: some View", in: source))
        let content = try #require(Self.directBlock("VStack(alignment: .leading, spacing: 14)", in: body.body))
        for (title, operation) in [("Save Schedule", "save"), ("Cancel Schedule", "cancelSchedule")] {
            let valid = "Button(\"\(title)\") { if model.\(operation)() { dismiss() } }"
            try #require(Self.successAction(title, operation: operation, in: valid))
            for invalidAction in [
                "dismiss(); _ = model.\(operation)()",
                "if model.\(operation)() {} ; dismiss()",
                "dismiss(); if model.\(operation)() { dismiss() }",
                "if !model.\(operation)() { dismiss() }",
                "if model.wrongOperation() { dismiss() }",
                "if model.\(operation)() {}",
                "dismiss()",
                ""
            ] {
                #expect(!Self.successAction(title, operation: operation,
                    in: "Button(\"\(title)\") { \(invalidAction) }"))
            }
            #expect(!Self.successAction(title, operation: operation, in: ""))
            #expect(!Self.successAction(title, operation: operation, in: String(valid.dropLast())))
            #expect(Self.successAction(title, operation: operation, in: body.body))
        }
        try #require(Self.closeAction("Button(\"Close\") { dismiss() }"))
        for action in ["model.save(); dismiss()", "model.cancelSchedule(); dismiss()", "", "if model.save() { dismiss() }"] {
            #expect(!Self.closeAction("Button(\"Close\") { \(action) }"))
        }
        #expect(Self.closeAction(body.body))
        try #require(Self.inlineError(Self.errorControl))
        for (before, after) in [
            ("if let error = model.error", "if let error = unrelated.error"),
            ("Text(error.editorMessage)", "Text(String(describing: error))"),
            ("Text(error.editorMessage)", "Text(\"Static error\")"),
            ("Text(error.editorMessage)", "Text(model.target.displayName)"),
            ("Text(error.editorMessage)", "")
        ] {
            #expect(!Self.inlineError(Self.errorControl.replacingOccurrences(of: before, with: after)))
        }
        #expect(!Self.inlineError("Text(error.editorMessage)"))
        #expect(!Self.inlineError("if let error = model.error {} Text(error.editorMessage)"))
        #expect(!Self.inlineError("if false { \(Self.errorControl) }"))
        #expect(Self.inlineError(content.body))
        for control in Self.boundInputControls {
            try #require(Self.boundInput(control, in: control))
            #expect(!Self.boundInput(control, in: control.replacingOccurrences(of: ".accessibilityLabel", with: ".help")))
            #expect(!Self.boundInput(control, in: control.replacingOccurrences(of: "model.draft", with: "other.draft")))
            #expect(Self.boundInput(control, in: body.body))
        }
        let unitControl = """
            Picker("Unit", selection: $model.draft.intervalUnit) {
                Text("Seconds").tag(PromptIntervalUnit.seconds)
                Text("Minutes").tag(PromptIntervalUnit.minutes)
                Text("Hours").tag(PromptIntervalUnit.hours)
            }
            .accessibilityLabel("Unit")
            """
        try #require(Self.boundInput(unitControl, in: unitControl))
        #expect(!Self.boundInput(unitControl, in: unitControl.replacingOccurrences(of: "intervalUnit", with: "wrongUnit")))
        #expect(!Self.boundInput(unitControl, in: unitControl.replacingOccurrences(of: ".accessibilityLabel", with: ".help")))
        #expect(Self.boundInput(unitControl, in: body.body))
        for label in ["Prompt", "Interval"] {
            #expect(body.body.contains("Text(\"\(label)\")"))
        }
        #expect(S.balancedArguments(of: "DatePicker(", in: body.body).count == 2)
        #expect(Self.matches(#"Button\("Close"\)\s*\{[^{}]*\}\s*\.keyboardShortcut\(\.cancelAction\)"#, body.body))
        #expect(Self.matches(#"Button\("Save Schedule"\)\s*\{\s*if model.save\(\)\s*\{\s*dismiss\(\)\s*\}\s*\}\s*\.keyboardShortcut\(\.defaultAction\)"#, body.body))
        let statusControl = """
            switch model.status {
            case .none: Text("No saved schedule.")
            case .active(_, let nextDueAt, let waitingState, let blockedReason): Text("Active schedule")
            case .ended: Text("Ended schedule. Save new dates to schedule future prompts.")
            case .unavailable(let failure): Text(failure.editorMessage)
            }
            """
        try #require(Self.statusRenderer(statusControl))
        #expect(!Self.statusRenderer(statusControl.replacingOccurrences(of: "switch model.status", with: "switch unrelated.status")))
        for state in ["none", "active", "ended", "unavailable"] {
            #expect(!Self.statusRenderer(statusControl.replacingOccurrences(of: "case .\(state)", with: "case .wrong")))
        }
        #expect(Self.statusRenderer(body.body))
        #expect(body.body.localizedCaseInsensitiveContains("authoriz"))
        #expect(body.body.localizedCaseInsensitiveContains("already") && body.body.localizedCaseInsensitiveContains("offered"))
        #expect(!body.body.contains(".onChange("), "editing a draft is not an automatic write")
        #expect(Self.cancelAffordance(body.body))
    }
}
