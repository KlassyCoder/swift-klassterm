import Foundation
import Testing
@testable import KlassTerm

/// MCP Server Definitions, source scans for the rendering-only properties
/// of Settings > MCP Servers (property SP-M17, SP-M18; the coordinator's
/// `.help` addendum). Used only where no behavioural test can see a
/// SwiftUI body; every behavioural property lives in
/// `MCPServerSettingsModelTests`.
///
/// Reuses `AIProviderSettingsSourceScanTests`' matchers (their own
/// anti-vacuity self-tests live in that suite) over
/// `LaunchWiringSourceScanTests.strippingComments`' output, and every scan
/// here first requires that its anchor exists, so a missing or empty file
/// cannot pass.
@Suite("MCP server settings source scans (MCP Server Definitions)")
struct MCPServerSettingsSourceScanTests {
    private typealias M = AIProviderSettingsSourceScanTests

    private static func stripped(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
        try #require(raw.utf8.count > 500, "premise: \(relativePath) was read, not an empty file")
        return LaunchWiringSourceScanTests.strippingComments(raw)
    }

    private static func settingsSource() throws -> String {
        let source = try stripped("KlassTerm/UI/MCPServerSettingsView.swift")
        try #require(source.contains("struct MCPServerSettingsView"), "anti-vacuity: the view is declared in the scanned file")
        return source
    }

    private static func invokes(_ helper: String, in branch: String, of body: String) -> Bool {
        guard let span = M.bracedBody(after: branch, in: body) else { return false }
        return M.tokenOffsets(helper, in: span.body).count == 1
    }

    private static func hasModeSetter(in binding: String) -> Bool {
        guard let setter = M.bracedBody(after: "set:", in: binding)?.body else { return false }
        return setter.filter { !$0.isWhitespace }.contains("model.selectScopeKind($0,defaultWorkstreamID:defaultWorkstreamID)")
    }

    /// R23/S10. Production mutation: bind checkboxes to singleton replacement,
    /// omit folder detail, or wire the mode picker directly to draft.scope.
    /// The scan's own permit/refusal fixtures reject an empty/unbound control.
    @Test func projectCheckboxAndScopeModeBindingsReachTheSetModel() throws {
        func hasSelectionBinding(_ text: String) -> Bool {
            M.balancedArguments(of: "Toggle(", in: text).contains {
                $0.contains("selectedProjectIDs.contains(") && $0.contains("setProjectSelected(")
            }
        }
        try #require(hasSelectionBinding("Toggle(\"A\", isOn: Binding(get: { model.selectedProjectIDs.contains(project.id) }, set: { model.setProjectSelected(project.id, $0) }))"))
        try #require(!hasSelectionBinding("Toggle(\"A\", isOn: Binding(get: { true }, set: { model.draft.scope = .project(project.id) }))"))
        try #require(!hasSelectionBinding(""))
        let source = try Self.settingsSource()
        let sheet = try Self.body(of: "struct MCPServerEditorSheet", in: source)
        let body = try Self.body(of: "var body: some View", in: sheet)
        let checkboxes = try Self.body(of: "private var projectCheckboxes: some View", in: sheet)
        try #require(body.contains("Picker(") && checkboxes.contains("Toggle("), "The scanned sheet renders controls")
        #expect(Self.invokes("projectCheckboxes", in: "if model.scopeKind == .projects", of: body), "The actual projects branch must invoke its checkbox helper")
        #expect(hasSelectionBinding(checkboxes), "No project Toggle has both membership getter and setProjectSelected setter")
        #expect(checkboxes.contains("projectChoices(including:"), "Checkboxes must use live project choices")
        #expect(checkboxes.contains("folderPath"), "Duplicate project names need folder detail")
        #expect(checkboxes.contains("isMissing"), "Deleted selected projects need a removable rendered row")
        let modeBindings = M.balancedArguments(of: "Picker(", in: body).flatMap { M.balancedArguments(of: "Binding(", in: $0) }.filter {
            M.bracedBody(after: "get:", in: $0)?.body.contains("model.scopeKind") == true
        }
        try #require(modeBindings.count == 1, "Exactly one rendered mode Picker reads scopeKind")
        let modeBinding = try #require(modeBindings.first)
        _ = try Self.body(of: "set:", in: modeBinding)
        #expect(Self.hasModeSetter(in: modeBinding), "The actual mode binding setter must call the tested selector with the live default")
        let liveDefault = try Self.body(of: "private var defaultWorkstreamID: WorkstreamID?", in: sheet)
        #expect(liveDefault.contains("settings.workstreamScopeChoices.first?.scope"))
    }

    /// A3-R7. Matcher characterization is green by construction: a helper
    /// declaration alone cannot satisfy an invocation in the actual body.
    /// Production mutation A3-M2/M10 removes the body invocation only.
    @Test func editorHelperReachabilityRejectsDefinedButUninvokedHelpers() throws {
        let invoked = "var body: some View { if model.scopeKind == .projects { projectCheckboxes } else if model.scopeKind == .workstream { workstreamPicker } } private var projectCheckboxes: some View { Toggle(\"A\") } private var workstreamPicker: some View { WorkstreamPicker(choices: choices) }"
        let omitted = "var body: some View { if model.scopeKind == .projects { EmptyView() } else if model.scopeKind == .workstream { EmptyView() } } private var projectCheckboxes: some View { Toggle(\"A\") } private var workstreamPicker: some View { WorkstreamPicker(choices: choices) }"
        let positiveBody = try Self.body(of: "var body: some View", in: invoked)
        let negativeBody = try Self.body(of: "var body: some View", in: omitted)
        try #require(omitted.contains("private var projectCheckboxes") && omitted.contains("private var workstreamPicker"))
        for (branch, helper) in [("if model.scopeKind == .projects", "projectCheckboxes"), ("else if model.scopeKind == .workstream", "workstreamPicker")] {
            #expect(Self.invokes(helper, in: branch, of: positiveBody))
            #expect(!Self.invokes(helper, in: branch, of: negativeBody))
            #expect(!Self.invokes(helper, in: branch, of: ""))
        }
    }

    /// A3-R7, matcher characterization (initially green). Mutation A3-M13
    /// removes only the actual mode setter; a dead selector elsewhere must
    /// never satisfy the binding's setter span.
    @Test func modeSetterMatcherRejectsADeadSelectorOutsideTheBinding() throws {
        let positive = "Picker(\"\", selection: Binding(get: { model.scopeKind }, set: { model.selectScopeKind($0, defaultWorkstreamID: defaultWorkstreamID) }))"
        let negative = "Picker(\"\", selection: Binding(get: { model.scopeKind }, set: { _ in })) func unused() { model.selectScopeKind(.global, defaultWorkstreamID: defaultWorkstreamID) }"
        try #require(negative.contains("model.selectScopeKind("))
        let positivePicker = try #require(M.balancedArguments(of: "Picker(", in: positive).first)
        let negativePicker = try #require(M.balancedArguments(of: "Picker(", in: negative).first)
        let positiveBinding = try #require(M.balancedArguments(of: "Binding(", in: positivePicker).first)
        let negativeBinding = try #require(M.balancedArguments(of: "Binding(", in: negativePicker).first)
        #expect(Self.hasModeSetter(in: positiveBinding))
        #expect(!Self.hasModeSetter(in: negativeBinding))
        #expect(!Self.hasModeSetter(in: ""))
    }

    /// A3-R1/R7. Mutation A3-M1/M10: inline a Picker or retain a defined
    /// shared-picker helper while omitting its invocation in the real body.
    @Test func theActualWorkstreamBranchReachesTheSharedValuePickerBinding() throws {
        let sheet = try Self.body(of: "struct MCPServerEditorSheet", in: Self.settingsSource())
        let body = try Self.body(of: "var body: some View", in: sheet)
        let helper = try Self.body(of: "private var workstreamPicker: some View", in: sheet)
        #expect(Self.invokes("workstreamPicker", in: "else if model.scopeKind == .workstream", of: body))
        let calls = M.balancedArguments(of: "WorkstreamPicker(", in: helper)
        #expect(calls.count == 1, "The invoked helper must construct exactly one shared picker")
        guard let call = calls.first else { return }
        #expect(call.contains("choices:") && call.contains("emptyMessage: \"No workstreams available.\""))
        #expect(helper.contains("settings.workstreamPickerChoices(including:"))
        let bindings = M.balancedArguments(of: "Binding(", in: call)
        try #require(bindings.count == 1)
        let binding = try #require(bindings.first)
        let getter = try Self.body(of: "get:", in: binding)
        let setter = try Self.body(of: "set:", in: binding)
        #expect(getter.contains("model.draft.scope") && getter.contains(".workstream(let id)") && getter.contains("return id") && getter.contains("nil"))
        #expect(setter.contains("model.selectWorkstream(id)") && (setter.contains("if let id") || setter.contains("guard let id")))
        #expect(!setter.contains("selectScopeKind(") && !setter.contains("save("))
    }

    /// **SP-M17, cross-cutting label rule.** Every `TextField`/`SecureField`
    /// has an empty placeholder and its own `.accessibilityLabel`. At least
    /// the Name, Command, URL, argument, entry-name and entry-value fields
    /// exist.
    ///
    /// Production edit that makes this fail: a placeholder-only field; or
    /// an emptied placeholder with no `.accessibilityLabel`.
    @Test func everyFieldHasAnEmptyPlaceholderAndItsOwnLabel() throws {
        let source = try Self.settingsSource()
        let fieldCount = M.tokenOffsets("TextField(", in: source).count + M.tokenOffsets("SecureField(", in: source).count
        try #require(fieldCount >= 6, "anti-vacuity: expected the Name, Command, URL, argument, entry name and entry value fields, found \(fieldCount)")
        let violations = M.fieldViolations(in: source)
        #expect(violations.isEmpty, "fields without an empty placeholder and their own .accessibilityLabel: \(violations)")
    }

    /// **SP-M17.** The row switch writes only through
    /// `settings.setEnabled(id:`; `registry.update(` is called only inside
    /// the editor's `save()`; the list model calls `registry.setEnabled(id:`.
    ///
    /// Production edit that makes this fail: bind the switch to a full
    /// `registry.update`; or call `registry.update(` outside the editor.
    @Test func theSwitchWritesThroughSetEnabledAndUpdateOnlyFromSave() throws {
        let source = try Self.settingsSource()
        let save = try #require(M.bracedBody(after: "func save() -> MCPServerEditorSaveResult", in: source), "anti-vacuity: MCPServerEditorModel.save() is declared")
        let toggles = M.balancedArguments(of: "Toggle(", in: source)
        try #require(!toggles.isEmpty, "anti-vacuity: at least one Toggle is rendered")

        #expect(toggles.contains { $0.contains("settings.setEnabled(id:") }, "no Toggle writes through settings.setEnabled(id:)")
        #expect(save.body.contains("registry.update("), "the editor's save() never updates")
        #expect(!save.remainder.contains("registry.update("), "registry.update( is called outside MCPServerEditorModel.save")
        #expect(source.contains("registry.setEnabled(id:"), "the list model never calls registry.setEnabled(id:)")
    }

    /// **SP-M17, the Menu-content rule.** The delete confirmation and the
    /// editor sheet are attached outside the row's ellipsis `Menu`; the
    /// editor is presented per presentation with `.sheet(item:`.
    ///
    /// Production edit that makes this fail: attach `.confirmationDialog(`
    /// inside the `Menu { }`; or present with `.sheet(isPresented:`.
    @Test func dialogAndSheetAreAttachedOutsideTheRowMenu() throws {
        let source = try Self.settingsSource()
        let menus = M.menuContentClosures(in: source)
        try #require(!menus.isEmpty, "anti-vacuity: the row ellipsis Menu is rendered")
        for menu in menus {
            for forbidden in [".confirmationDialog(", ".sheet(", ".alert("] {
                #expect(!menu.contains(forbidden), "a Menu content closure contains \(forbidden)")
            }
        }
        #expect(source.contains(".confirmationDialog("))
        #expect(source.contains(".sheet(item:"))
        #expect(!source.contains(".sheet(isPresented:"))
    }

    /// The argument text of every `needle` (which starts with `.` and ends
    /// with `(`), including after an identifier (`button.help(`): the same
    /// space-insertion `helpArguments` uses, for any dotted modifier.
    static func dottedArguments(of needle: String, in source: String) -> [String] {
        M.balancedArguments(of: needle, in: source.replacingOccurrences(of: needle, with: " " + needle))
    }

    /// Every `.help(` argument in `source`, including the production shape
    /// `button.help(reason)`. The shared `tokenOffsets` skips a match whose
    /// previous byte is an identifier byte, which is right for `workspace.`
    /// but blind to `button.help(` (the `n` before the `.`): for a needle
    /// that starts with `.`, the `.` is itself the boundary. So each
    /// `.help(` is given a space in front before the shared paren matcher
    /// runs; arguments are unchanged. The trailing `(` keeps `.helpText(`
    /// out.
    static func helpArguments(in source: String) -> [String] {
        M.balancedArguments(of: ".help(", in: source.replacingOccurrences(of: ".help(", with: " .help("))
    }

    /// Whether a `.help(` argument is one the coordinator's addendum
    /// forbids: the empty literal, or a ternary (which installs a tooltip,
    /// possibly `""`, on the enabled branch too).
    static func isForbiddenHelp(_ argument: String) -> Bool {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "\"\"" { return true }
        return trimmed.range(of: #"\?[^:]*:"#, options: .regularExpression) != nil && !trimmed.hasPrefix("\"")
    }

    /// **The coordinator's `.help` addendum, SP-M17.** A `.help(` is
    /// attached only on a disabled branch: never with an empty literal and
    /// never with a ternary argument. Self-test first, in both the
    /// `{}.help(` and the production `button.help(` shapes: the matcher
    /// finds and flags `.help("")` and `.help(x ? "a" : "")`, finds and
    /// accepts `button.help(reason)`, and ignores `.helpText(`. The file must carry
    /// at least one `.help(` (the read-only and limit reasons).
    ///
    /// Production edit that makes this fail: copy
    /// `AIProviderSettingsView`'s `.help("")` on the writable branch; or
    /// `.help(isReadOnly ? reason : "")`.
    @Test func helpIsNeverEmptyOrATernary() throws {
        // Exact counts, never `allSatisfy` alone (true on an empty match).
        for sample in [#"Button("Add") {}.help("")"#, #"button.help("")"#] {
            let found = Self.helpArguments(in: sample)
            try #require(found.count == 1 && found.allSatisfy(Self.isForbiddenHelp), "anti-vacuity: .help(\"\") must be found and flagged in \(sample)")
        }
        for sample in [#"Button("Add") {}.help(ro ? "a" : "")"#, #"toggle.help(ro ? "a" : "")"#] {
            let found = Self.helpArguments(in: sample)
            try #require(found.count == 1 && found.allSatisfy(Self.isForbiddenHelp), "anti-vacuity: a ternary must be found and flagged in \(sample)")
        }
        for sample in [#"button.help(reason)"#, #"button.help("MCP server settings are read-only.")"#] {
            let found = Self.helpArguments(in: sample)
            try #require(found.count == 1 && !found.contains(where: Self.isForbiddenHelp), "anti-vacuity: a plain reason must be found and accepted in \(sample)")
        }
        try #require(Self.helpArguments(in: #"label.helpText("x")"#).isEmpty, "anti-vacuity: .helpText( is not .help(")

        let source = try Self.settingsSource()
        let helps = Self.helpArguments(in: source)
        try #require(!helps.isEmpty, "anti-vacuity: the disabled Add button and switches explain themselves with .help(")
        #expect(helps.filter(Self.isForbiddenHelp).isEmpty, "forbidden .help( arguments: \(helps.filter(Self.isForbiddenHelp))")
    }

    /// **SP-M18, Rule 1.** The MCP settings file never reaches a
    /// `PaneWorkspace` through `workspace.`. **Green before implementation
    /// by design** once the stub file exists (an absence); load-bearing when
    /// the view is written.
    ///
    /// Production edit that makes this fail: read any `workspace.` member
    /// from the MCP settings file.
    @Test func mcpSettingsNeverReachesAPaneWorkspace() throws {
        let source = try Self.settingsSource()
        #expect(M.tokenOffsets("workspace.", in: source).isEmpty, "the MCP settings file reaches a PaneWorkspace through workspace.")
    }

    /// **Plan 5.11.** `SettingsView` renders the fourth tab with the plan's
    /// label and symbol, passing its registries as parameters.
    ///
    /// Production edit that makes this fail: never add the tab.
    @Test func settingsHostsTheMCPServersTab() throws {
        let source = try Self.stripped("KlassTerm/UI/SettingsView.swift")
        try #require(source.contains("struct SettingsView"), "anti-vacuity: SettingsView is declared")
        #expect(source.contains("MCPServerSettingsView("))
        #expect(source.contains(#"Label("MCP Servers", systemImage: "server.rack")"#))
        #expect(M.tokenOffsets("workspace.", in: source).isEmpty)
    }

    // MARK: - Amendment 1

    /// **Amendment 1 finding 4, A1-R9.** The URL field's caption is the
    /// amendment's literal, disclosing that a URL is not secret.
    ///
    /// Production edit that makes this fail: keep the old caption
    /// `An http or https URL.` alone.
    @Test func theURLCaptionDisclosesThatURLsAreNotSecret() throws {
        let source = try Self.settingsSource()
        #expect(source.contains("An http or https URL. Not secret: Codex panes receive it on their command line, where other processes on this Mac can read it. Put tokens in a Secure header, not in the URL."))
    }

    /// The text from the last `if ` before `offset` up to `offset`: the
    /// condition (and anything between it and the literal) guarding it.
    static func guardingCondition(before offset: Int, in source: String) -> String? {
        let bytes = Array(source.utf8)
        guard offset <= bytes.count else { return nil }
        let prefix = String(decoding: bytes[0..<offset], as: UTF8.self)
        guard let range = prefix.range(of: "if ", options: .backwards) else { return nil }
        return String(prefix[range.lowerBound...])
    }

    /// **Amendment 1 finding 2, the caption.** `Leave blank to keep the
    /// currently stored value.` renders only inside a condition that calls
    /// `keepsStoredSecureValue(`. Self-test: the matcher sees the guarding
    /// condition of a sample.
    ///
    /// Production edit that makes this fail: guard the caption with the
    /// draft's own `entry.isSecure, entry.existingEntryID != nil` (the code
    /// at 288695b).
    @Test func theKeepCaptionIsGuardedByTheStorageQuery() throws {
        let sample = "if a { x }\nif model.keepsStoredSecureValue(kind: k, id: i) {\n    Text(\"c\")"
        let sampleOffset = try #require(M.tokenOffsets("Text(\"c\")", in: sample).first, "anti-vacuity: the sample literal is found")
        try #require(Self.guardingCondition(before: sampleOffset, in: sample)?.contains("keepsStoredSecureValue(") == true, "anti-vacuity: the matcher reads the nearest guarding if")

        let source = try Self.settingsSource()
        let captions = M.tokenOffsets("Text(\"Leave blank to keep the currently stored value.\")", in: source)
        try #require(!captions.isEmpty, "anti-vacuity: the keep caption is rendered")
        for caption in captions {
            let condition = Self.guardingCondition(before: caption, in: source) ?? ""
            #expect(condition.contains("keepsStoredSecureValue("), "the keep caption is guarded by: \(condition.prefix(120))")
        }
    }

    /// The braced body of `anchor` (a declaration head) in `source`.
    private static func body(of anchor: String, in source: String) throws -> String {
        try #require(M.bracedBody(after: anchor, in: source), "anti-vacuity: \(anchor) is declared").body
    }

    private static func editorFooter(in body: String) -> String? {
        guard M.tokenOffsets("Divider()", in: body).count == 1 else { return nil }
        return M.bracedBody(after: "Divider()", in: body)?.body
    }

    /// Include inline controls and view helpers invoked as footer expressions.
    private static func renderedFooterSpans(footer: String, sheet: String) throws -> [String] {
        let declarations = try NSRegularExpression(pattern: #"\bvar\s+([a-zA-Z_][a-zA-Z_0-9]*)\s*:\s*some\s+View"#)
        var rendered = [footer]
        for declaration in declarations.matches(in: sheet, range: NSRange(sheet.startIndex..., in: sheet)) {
            guard let nameRange = Range(declaration.range(at: 1), in: sheet),
                  let headRange = Range(declaration.range, in: sheet)
            else { continue }
            let name = String(sheet[nameRange])
            let expression = "(?m)^\\s*" + name + "(?=\\s*(?:$|[.}]))"
            guard footer.range(of: expression, options: .regularExpression) != nil else { continue }
            rendered.append(try Self.body(of: String(sheet[headRange]), in: sheet))
        }
        return rendered
    }

    private static func footerButton(_ label: String, calls action: String, in spans: [String]) -> Bool {
        let head = "Button(" + label.filter { !$0.isWhitespace } + ")"
        return spans.contains { span in
            let compact = span.filter { !$0.isWhitespace }
            guard compact.contains(head + "{"),
                  let handler = M.bracedBody(after: head, in: compact)?.body
            else { return false }
            return M.tokenOffsets(action, in: handler).count == 1
        }
    }

    private static func hasRenderedTestFeedback(in spans: [String]) -> Bool {
        spans.contains { span in
            let binding = #"\bif\s+let\s+[a-zA-Z_][a-zA-Z_0-9]*\s*=\s*model\.connectionTestStatus\.message\s*\{"#
            guard let headRange = span.range(of: binding, options: .regularExpression),
                  let assignment = span[headRange].firstIndex(of: "="),
                  let name = span[headRange.lowerBound..<assignment].split(whereSeparator: { $0.isWhitespace }).last
            else { return false }
            let head = String(span[headRange].dropLast())
            guard let feedbackText = M.bracedBody(after: head, in: span)?.body else { return false }
            return M.balancedArguments(of: "Text(", in: feedbackText).contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == name }
        }
    }

    private static func hasLabeledProgress(in spans: [String]) -> Bool {
        spans.contains { span in
            let condition = #"\bif\s+model\.(?:connectionTestStatus\s*==\s*\.testing|isConnectionTestInFlight)\s*\{"#
            guard let head = span.range(of: condition, options: .regularExpression),
                  let testing = M.bracedBody(after: String(span[head].dropLast()), in: span)?.body
            else { return false }
            let compact = testing.filter { !$0.isWhitespace }
            guard compact.hasPrefix("ProgressView("),
                  let title = M.balancedArguments(of: "ProgressView(", in: compact).first
            else { return false }
            return title.range(of: #"^"[^"]+"(?:,|$)"#, options: .regularExpression) != nil
                || compact.range(of: #"^ProgressView\(\)\.accessibilityLabel\("[^"]+"\)"#, options: .regularExpression) != nil
        }
    }

    /// V1. Removing the actual footer Test action, moving feedback to a
    /// dead helper, unlabeling the testing branch's ProgressView while
    /// retaining its status message, or disabling Save on a probe result breaks this scan.
    @Test func connectionTestAndFeedbackAreReachableFromTheSettingsFooter() throws {
        let label = "\"Test Connection\""
        let action = "model.testConnection()"
        let sampleFooter = """
            HStack {
                testButton
            }
            """
        let sampleSheet = """
            var testButton: some View {
                Button("Test Connection") { model.testConnection() }
            }
            """
        let sampleGood = try Self.renderedFooterSpans(footer: sampleFooter, sheet: sampleSheet)
        let sampleDeadHelper = try Self.renderedFooterSpans(footer: "HStack { EmptyView() }", sheet: sampleSheet)
        try #require(Self.footerButton(label, calls: action, in: sampleGood))
        try #require(!Self.footerButton(label, calls: action, in: sampleDeadHelper))
        try #require(!Self.footerButton(label, calls: action, in: ["Button(\"Test Connection\") {} Button(\"Unrelated\") { model.testConnection() }"]))
        try #require(Self.editorFooter(in: "ScrollView { Text(\"Form\") }") == nil)
        let sampleFeedback = """
            if model.connectionTestStatus == .testing { ProgressView("Testing connection") }
            else if let message = model.connectionTestStatus.message { Text(message) }
            """
        try #require(Self.hasRenderedTestFeedback(in: [sampleFeedback]))
        try #require(Self.hasLabeledProgress(in: [sampleFeedback]))
        try #require(!Self.hasRenderedTestFeedback(in: ["Text(\"Failure\")", "let message = model.connectionTestStatus.message"]))
        let unlabeledTesting = """
            if model.connectionTestStatus == .testing { ProgressView() }
            else { ProgressView("Testing connection") }
            """
        try #require(!Self.hasLabeledProgress(in: [unlabeledTesting, "case .testing: return \"Testing connection\""]))
        try #require(Self.hasLabeledProgress(in: [#"if model.isConnectionTestInFlight { ProgressView().accessibilityLabel("Testing connection") }"#]))
        try #require(!Self.hasLabeledProgress(in: [#"if model.isConnectionTestInFlight { let unused = ProgressView("Testing connection"); ProgressView() }"#]))
        try #require(!Self.hasLabeledProgress(in: [#"if model.isConnectionTestInFlight { ProgressView("", value: 0.5) }"#]))

        let sheet = try Self.body(of: "struct MCPServerEditorSheet", in: Self.settingsSource())
        let body = try Self.body(of: "var body: some View", in: sheet)
        try #require(body.contains("ScrollView") && body.contains("Divider()") && body.contains("settings.dismissEditor(ifCurrentIs:"), "The scan reached the editor's rendered form and footer")
        let footer = try #require(Self.editorFooter(in: body))
        let rendered = try Self.renderedFooterSpans(footer: footer, sheet: sheet)
        let save = try #require(rendered.first { Self.footerButton("model.saveButtonTitle", calls: "settings.saveEditor(ifCurrentIs:model.presentationID)", in: [$0]) }, "The footer reaches the existing Add/Save action")
        #expect(Self.footerButton(label, calls: action, in: rendered), "The rendered Test Connection button must call the current editor action")
        #expect(Self.hasRenderedTestFeedback(in: rendered), "The footer renders bound status copy")
        #expect(Self.hasLabeledProgress(in: rendered), "The footer's testing branch renders progress with an accessible label")
        #expect(save.contains(".keyboardShortcut(.defaultAction)"))
        #expect(!M.balancedArguments(of: ".disabled(", in: save).contains { $0.contains("connectionTestStatus") || $0.contains("isConnectionTestInFlight") })
        #expect(footer.contains(".keyboardShortcut(.cancelAction)"))
        let dismiss = M.bracedBody(after: ".onDisappear", in: body)?.body.filter { !$0.isWhitespace }
        #expect(dismiss?.contains("settings.dismissEditor(ifCurrentIs:model.presentationID)") == true)
    }

    /// Fields in `span` whose nearest preceding `HStack` (up to the field)
    /// holds no `Text(` call: a field with no visible, adjacent label.
    static func unlabeledFields(in span: String) -> [String] {
        var offenders: [String] = []
        let bytes = Array(span.utf8)
        for token in ["TextField(", "SecureField("] {
            for offset in M.tokenOffsets(token, in: span) {
                let before = String(decoding: bytes[0..<offset], as: UTF8.self)
                guard let stack = before.range(of: "HStack", options: .backwards) else {
                    offenders.append(String(decoding: bytes[offset..<min(bytes.count, offset + 40)], as: UTF8.self))
                    continue
                }
                let run = String(before[stack.lowerBound...])
                if M.tokenOffsets("Text(", in: run).isEmpty {
                    offenders.append(String(decoding: bytes[offset..<min(bytes.count, offset + 40)], as: UTF8.self))
                }
            }
        }
        return offenders
    }

    /// **Amendment 1 finding 10 (a).** In the entry row and the arguments
    /// section, every `TextField`/`SecureField` has a visible `Text(` label
    /// in its own `HStack`. Self-test: a bare field in an `HStack` is
    /// flagged; one after `Text("Name")` is not.
    ///
    /// Production edit that makes this fail: a field with only an
    /// `.accessibilityLabel` (the rows at 288695b).
    @Test func entryAndArgumentFieldsHaveVisibleLabels() throws {
        try #require(Self.unlabeledFields(in: "HStack {\n TextField(\"\", text: $a)").count == 1, "anti-vacuity: a bare field is flagged")
        try #require(Self.unlabeledFields(in: "HStack {\n Text(\"Name\")\n TextField(\"\", text: $a)").isEmpty, "anti-vacuity: a labelled field is accepted")

        let source = try Self.settingsSource()
        let row = try Self.body(of: "private struct MCPServerEntryRowView", in: source)
        let arguments = try Self.body(of: "private var argumentsSection: some View", in: source)
        let fieldCount = [row, arguments].reduce(0) { $0 + M.tokenOffsets("TextField(", in: $1).count + M.tokenOffsets("SecureField(", in: $1).count }
        try #require(fieldCount >= 4, "anti-vacuity: expected the name, value (plain and secure) and argument fields, found \(fieldCount)")

        #expect(Self.unlabeledFields(in: row).isEmpty, "entry row fields without a visible label: \(Self.unlabeledFields(in: row))")
        #expect(Self.unlabeledFields(in: arguments).isEmpty, "argument fields without a visible label: \(Self.unlabeledFields(in: arguments))")
    }

    /// **Amendment 1 finding 10 (b) and the row-index rule.** Every
    /// `.accessibilityLabel(` in the entry row interpolates (carries the row
    /// index), and every `.accessibilityLabel(` naming a `"Remove` literal
    /// anywhere in the file interpolates, so two rows never share a label.
    ///
    /// Production edit that makes this fail: a fixed
    /// `"Remove environment variable"` / `"Environment variable name"`
    /// label (the code at 288695b).
    @Test func rowAccessibilityLabelsCarryTheRowIndex() throws {
        let source = try Self.settingsSource()
        let row = try Self.body(of: "private struct MCPServerEntryRowView", in: source)
        let rowLabels = Self.dottedArguments(of: ".accessibilityLabel(", in: row)
        try #require(rowLabels.count >= 4, "anti-vacuity: the entry row labels its fields, toggle and remove button")
        #expect(rowLabels.filter { !$0.contains("\\(") }.isEmpty, "entry-row labels without an interpolated index: \(rowLabels.filter { !$0.contains("\\(") })")

        let removeLabels = Self.dottedArguments(of: ".accessibilityLabel(", in: source).filter { $0.contains("\"Remove") }
        try #require(removeLabels.count >= 2, "anti-vacuity: the argument and entry remove buttons are labelled")
        #expect(removeLabels.filter { !$0.contains("\\(") }.isEmpty, "remove labels without an index: \(removeLabels.filter { !$0.contains("\\(") })")
    }

    /// **Amendment 1 finding 10 (c).** The entry row's Secure toggle keeps
    /// its visible label: no `.labelsHidden()` in its modifier chain.
    ///
    /// Production edit that makes this fail: `.labelsHidden()` on the
    /// Secure toggle (the code at 288695b).
    @Test func theSecureToggleLabelIsVisible() throws {
        let source = try Self.settingsSource()
        let row = try Self.body(of: "private struct MCPServerEntryRowView", in: source)
        let bytes = Array(row.utf8)
        let toggle = try #require(M.tokenOffsets("Toggle(\"Secure\"", in: row).first, "anti-vacuity: the Secure toggle is in the entry row")
        let next = M.tokenOffsets("Button", in: row).first { $0 > toggle } ?? bytes.count
        let chain = String(decoding: bytes[toggle..<next], as: UTF8.self)
        #expect(!chain.contains(".labelsHidden()"))
    }
}
