import Foundation
import Testing

/// Source scans pinning how the New Pane sheet (`UI/ProjectChooserSheet.swift`)
/// is wired: one "New Pane" sheet for both entry points, a grouped `Form`
/// with the footer outside it, one Type control, a selectable project list
/// that scrolls only on programmatic selection, an always-present MCP
/// section of one height, and every Open going through the guarded chooser
/// verbs. Rendered behaviour (layout, keyboard, VoiceOver) has no automated
/// observer on the headless build host; it is covered by the plan's manual
/// checks.
///
/// Every test strips comments first (`LaunchWiringSourceScanTests
/// .strippingComments`), opens with a positive control that the file it
/// claims to scan was read, and compares spellings with all whitespace
/// removed, so layout changes do not matter and trailing junk does.
@Suite("New Pane sheet wiring")
struct NewPaneSheetWiringScanTests {
    private typealias S = AIProviderSettingsSourceScanTests

    private static let sheetPath = "UI/ProjectChooserSheet.swift"
    private static let chooserPath = "UI/CLIChooser.swift"
    private static let worktreeSheetPath = "UI/NewWorktreeSheet.swift"
    private static let editorPath = "UI/SessionMCPServersEditorSheet.swift"

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KlassTermTests/
            .deletingLastPathComponent() // repo root
    }

    private static var klasstermDirectory: URL {
        repoRoot.appendingPathComponent("KlassTerm", isDirectory: true)
    }

    /// The comment-stripped text of a file under `KlassTerm/`.
    private static func strippedSource(_ relativePath: String) throws -> String {
        let url = klasstermDirectory.appendingPathComponent(relativePath)
        try #require(FileManager.default.fileExists(atPath: url.path), "the file does not exist under KlassTerm/")
        let stripped = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        try #require(!stripped.isEmpty, "scan premise: the scanned source file is empty")
        return stripped
    }

    /// The sheet's stripped source, with the positive control that it is
    /// the sheet.
    private static func sheet() throws -> String {
        let source = try strippedSource(sheetPath)
        try #require(source.contains("struct ProjectChooserSheet"), "positive control: the sheet source was not read")
        return source
    }

    /// The sheet's `var body: some View` block, with the positive control
    /// that it is the real body (it renders the workstream picker).
    private static func sheetBody(_ sheet: String) throws -> String {
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet)?.body, "the sheet body could not be isolated")
        try #require(body.contains("workstreamPicker"), "positive control: the isolated body does not render the workstream picker")
        return body
    }

    /// Every `.swift` file under `KlassTerm/`, comment-stripped, keyed by
    /// path relative to `KlassTerm/`.
    private static func scanKlassTermTree() throws -> [(path: String, stripped: String)] {
        let root = klasstermDirectory
        let enumerator = try #require(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not enumerate KlassTerm/"
        )
        var files: [(path: String, stripped: String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            files.append((path: relative, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return files.sorted { $0.path < $1.path }
    }

    /// All whitespace removed.
    static func squeezed(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    /// `needle` occurs in `haystack`, both compared with whitespace removed.
    static func has(_ haystack: String, _ needle: String) -> Bool {
        squeezed(haystack).contains(squeezed(needle))
    }

    /// The offset of `needle` in `haystack`, both squeezed, or nil.
    static func squeezedOffset(of needle: String, in haystack: String) -> Int? {
        let squeezedHaystack = squeezed(haystack)
        guard let range = squeezedHaystack.range(of: squeezed(needle)) else { return nil }
        return squeezedHaystack.distance(from: squeezedHaystack.startIndex, to: range.lowerBound)
    }

    /// The trailing closure of the first `call` (a token ending in `(`)
    /// whose squeezed argument text equals `arguments`, so
    /// `.onChange(of: model.scrollRequest, initial: true) { ... }` is found
    /// by its arguments rather than by its position in the file.
    static func trailingClosure(of call: String, arguments: String, in source: String) -> String? {
        guard let raw = S.balancedArguments(of: call, in: source).first(where: { squeezed($0) == squeezed(arguments) }) else {
            return nil
        }
        return S.bracedBody(after: call + raw + ")", in: source)?.body
    }

    /// The modifier chain after the first `anchor` block: the squeezed text
    /// from the block's closing brace to the next `}` or `Button(`.
    static func modifiers(after anchor: String, in source: String) -> String? {
        guard let start = source.range(of: anchor) else { return nil }
        let tail = String(source[start.lowerBound...])
        guard let action = S.bracedBody(after: anchor, in: tail) else { return nil }
        let afterAction = squeezed(String(action.remainder.dropFirst(anchor.count)))
        let stops = ["}", "Button("].compactMap { afterAction.range(of: $0)?.lowerBound }
        return String(afterAction[..<(stops.min() ?? afterAction.endIndex)])
    }

    // MARK: - Conditional placement matcher (S7)

    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let newline = UInt8(ascii: "\n")
    private static let openBrace = UInt8(ascii: "{")
    private static let closeBrace = UInt8(ascii: "}")

    /// For every identifier-bounded `call` in `source`, whether any brace
    /// block enclosing it is opened by `if`, `else` or `switch` (the text
    /// between that `{` and the previous brace names one of them). A call
    /// inside such a block can drop out of the layout; one that is not
    /// inside any is always rendered.
    static func conditionalPlacements(of call: String, in source: String) -> [Bool] {
        let bytes = Array(source.utf8)
        let offsets = Set(S.tokenOffsets(call, in: source))
        var stack: [Int] = []
        var placements: [Bool] = []
        var index = 0
        while index < bytes.count {
            let current = bytes[index]
            if current == quote {
                index += 1
                while index < bytes.count {
                    if bytes[index] == backslash { index += 2; continue }
                    let closing = bytes[index]
                    index += 1
                    if closing == quote || closing == newline { break }
                }
                continue
            }
            if offsets.contains(index) {
                placements.append(stack.contains { opensConditional(bytes, at: $0) })
            }
            if current == openBrace {
                stack.append(index)
            } else if current == closeBrace {
                _ = stack.popLast()
            }
            index += 1
        }
        return placements
    }

    private static func opensConditional(_ bytes: [UInt8], at brace: Int) -> Bool {
        var start = brace
        while start > 0, bytes[start - 1] != openBrace, bytes[start - 1] != closeBrace { start -= 1 }
        let segment = String(decoding: bytes[start..<brace], as: UTF8.self)
        return segment.range(of: #"\b(if|else|switch)\b"#, options: .regularExpression) != nil
    }

    // MARK: - S1 title

    /// **S1.** The sheet is titled "New Pane", not "Projects".
    ///
    /// Production edit that makes this fail: keep `Text("Projects")` as the
    /// sheet title.
    @Test func titleIsNewPane() throws {
        let body = try Self.sheetBody(try Self.sheet())
        #expect(Self.has(body, #"Text("New Pane")"#))
        #expect(!Self.has(body, #"Text("Projects")"#))
    }

    // MARK: - S2 grouped Form, footer outside

    /// **S2.** The controls sit in a grouped `Form`; the footer buttons sit
    /// below it, outside the scrolling form.
    ///
    /// Production edit that makes this fail: drop `.formStyle(.grouped)`,
    /// or move the Cancel/Open footer inside the `Form`.
    @Test func groupedFormWithFooterOutsideIt() throws {
        let body = try Self.sheetBody(try Self.sheet())
        let formStyle = Self.squeezedOffset(of: ".formStyle(.grouped)", in: body)
        let cancel = Self.squeezedOffset(of: #"Button("Cancel")"#, in: body)
        #expect(formStyle != nil)
        #expect(cancel != nil)
        if let formStyle, let cancel {
            #expect(formStyle < cancel, "the footer must follow the grouped Form")
        }
        let form = try #require(S.bracedBody(after: "Form", in: body), "the body has no Form block")
        try #require(form.body.contains("workstreamPicker"), "positive control: the Form block holds the workstream picker")
        #expect(!Self.has(form.body, #"Button("Cancel")"#))
        #expect(!Self.has(form.body, #"Button("Open")"#))
    }

    // MARK: - S3 one Type control

    /// **S3.** The sheet has one Type control, `CLIChooser(paneType:)`, and
    /// no separate "Pane type" menu or CLI-only chooser. The worktree sheet
    /// keeps the CLI-only chooser, and those are the only two files that
    /// construct a `CLIChooser`.
    ///
    /// Production edit that makes this fail: keep the `Picker("Pane type"`
    /// menu, or keep `CLIChooser(selection: $selectedCLI)` in the sheet.
    @Test func oneTypeControl() throws {
        let sheet = try Self.sheet()
        #expect(Self.has(sheet, "CLIChooser(paneType: $model.paneType)"))
        #expect(!Self.has(sheet, #"Picker("Pane type""#))
        #expect(!Self.has(sheet, "CLIChooser(selection:"))
        #expect(!sheet.contains("opensAPIChat"))

        let worktree = try Self.strippedSource(Self.worktreeSheetPath)
        try #require(worktree.contains("struct NewWorktreeSheet"), "positive control: the worktree sheet source was not read")
        #expect(Self.has(worktree, "CLIChooser(selection: $selectedCLI)"))

        let files = try Self.scanKlassTermTree()
        try #require(files.count > 30, "premise: the whole KlassTerm/ tree was scanned")
        let constructing = files.filter { !S.tokenOffsets("CLIChooser(", in: $0.stripped).isEmpty }.map { $0.path }
        #expect(constructing == [Self.worktreeSheetPath, Self.sheetPath])
    }

    // MARK: - S4 CLIChooser options and disclosure

    /// **S4.** `CLIChooser` renders `NewPaneType.options(includingAPIChat:)`
    /// as a segmented picker with a hidden built-in label, keeps the Codex
    /// disclosure, and its two initialisers choose whether API Chat is
    /// offered.
    ///
    /// Production edit that makes this fail: keep `ForEach(CLIKind.allCases`
    /// in the body, or leave `includesAPIChat = false` in `init(paneType:)`.
    @Test func cliChooserOffersOptionsAndDisclosure() throws {
        let chooser = try Self.strippedSource(Self.chooserPath)
        try #require(chooser.contains("struct CLIChooser: View"), "positive control: the CLIChooser source was not read")
        #expect(Self.has(chooser, "ForEach(NewPaneType.options(includingAPIChat: includesAPIChat)"))
        #expect(Self.has(chooser, ".pickerStyle(.segmented)"))
        #expect(Self.has(chooser, ".labelsHidden()"))
        #expect(Self.has(chooser, "if let disclosure = selection.hookTrustDisclosure"))

        try #require(Self.has(chooser, "init(selection: Binding<CLIKind>)"), "the CLI-only initialiser is missing")
        let cliOnly = try #require(S.bracedBody(after: "init(selection:", in: chooser)?.body)
        #expect(Self.has(cliOnly, "includesAPIChat = false"))
        let paneType = try #require(S.bracedBody(after: "init(paneType:", in: chooser)?.body, "the pane-type initialiser is missing")
        #expect(Self.has(paneType, "includesAPIChat = true"))
    }

    // MARK: - S5 project list

    /// **S5.** The project list is a `List(selection:)` over the model's
    /// visible projects. A click goes through `chooseProject`, a double-click
    /// through `openSelected()` (only on the single selected row), and the
    /// list scrolls only when `model.scrollRequest` changes, synchronously.
    /// The empty-registry state offers Add Folder.
    ///
    /// Production edit that makes this fail: bind the list's selection
    /// straight to state without `chooseProject`, key the scroll on the
    /// selection (so a click scrolls), drop `initial: true`, add a
    /// `DispatchQueue`/`Task` hop, or open from `primaryAction` without
    /// `model.isPrimaryAction(on:)`.
    @Test func projectListSelectionScrollAndDoubleClick() throws {
        let sheet = try Self.sheet()
        #expect(sheet.contains("func projectList("))
        let list = try #require(S.bracedBody(after: "func projectList(", in: sheet)?.body, "the projectList body could not be isolated")
        try #require(!list.isEmpty, "premise: the projectList body is empty")
        #expect(Self.has(list, "ScrollViewReader { proxy in"))
        #expect(Self.has(list, "List(selection: Binding(get: { model.selection?.projectID }, set: { chooseProject($0) }))"))
        #expect(Self.has(list, "ForEach(model.visibleProjects(projects))"))
        let contextMenus = S.balancedArguments(of: ".contextMenu(", in: list).map(Self.squeezed)
        #expect(contextMenus.contains { arguments in
            arguments.hasPrefix("forSelectionType:UUID.self")
                && arguments.contains("primaryAction:{idsinifmodel.isPrimaryAction(on:ids){openSelected()}}")
        })
        #expect(Self.has(list, ".frame(height: Self.projectListHeight)"))
        let scroll = try #require(
            Self.trailingClosure(of: ".onChange(", arguments: "of: model.scrollRequest, initial: true", in: list),
            "the list has no .onChange(of: model.scrollRequest, initial: true) handler"
        )
        #expect(Self.has(scroll, "guard let projectID = model.selection?.projectID else { return }"))
        #expect(Self.has(scroll, "proxy.scrollTo(projectID, anchor: .center)"))
        #expect(!list.contains("DispatchQueue"))
        #expect(!list.contains("Task"))

        let section = try #require(S.bracedBody(after: "func projectSection(", in: sheet)?.body, "the projectSection body could not be isolated")
        #expect(Self.has(section, "Button(\"Add Folder…\", action: addFolder)"))
    }

    // MARK: - S6 filter field

    /// **S6.** The filter field appears only at the model's threshold, has
    /// its own accessible name, and routes edits through `applyFilter`.
    ///
    /// Production edit that makes this fail: show the field
    /// unconditionally, drop its `.accessibilityLabel("Filter projects")`,
    /// or bind it straight to state so a hidden selection is never moved.
    @Test func filterFieldAtThresholdWithAccessibleName() throws {
        let sheet = try Self.sheet()
        let section = try #require(S.bracedBody(after: "func projectSection(", in: sheet)?.body, "the projectSection body could not be isolated")
        try #require(!section.isEmpty, "premise: the projectSection body is empty")
        #expect(Self.has(section, "if NewPaneSheetModel.showsFilter(projectCount: projects.count) {"))
        let gated = try #require(S.bracedBody(after: "NewPaneSheetModel.showsFilter(", in: section)?.body, "the filter is not gated on showsFilter")
        #expect(Self.has(gated, #"TextField("Filter""#))
        #expect(Self.has(gated, #".accessibilityLabel("Filter projects")"#))
        #expect(Self.has(gated, "get: { model.filterText }"))
        #expect(Self.has(gated, "set: { applyFilter($0) }"))
    }

    // MARK: - S7 MCP section

    /// Guards the conditional-placement matcher itself, not production:
    /// a call inside an `if`, `else` or `switch` block is flagged, a call
    /// in plain container blocks beside an `if` sibling is not, and an
    /// identifier with trailing junk (`mcpSectionX(`) is not a call.
    /// Fails only if `conditionalPlacements(of:in:)` is edited.
    @Test func conditionalPlacementMatcherFlagsOnlyConditionalCalls() {
        let call = "mcpSection("
        #expect(Self.conditionalPlacements(of: call, in: "VStack { if x { mcpSection(projects: projects) } }") == [true])
        #expect(Self.conditionalPlacements(of: call, in: "Form { if a { Text(\"a\") } else { mcpSection(projects: projects) } }") == [true])
        #expect(Self.conditionalPlacements(of: call, in: "Group { switch s { case .a: mcpSection(projects: projects) default: EmptyView() } }") == [true])
        #expect(Self.conditionalPlacements(of: call, in: "VStack { Form { Section { mcpSection(projects: projects) } } }") == [false])
        #expect(Self.conditionalPlacements(of: call, in: "Form { Section { if a { Text(\"a\") } } Section { mcpSection(projects: projects) } }") == [false])
        #expect(Self.conditionalPlacements(of: call, in: "VStack { if x { mcpSectionX(projects: projects) } mcpSection(projects: projects) }") == [false])
        #expect(Self.conditionalPlacements(of: call, in: "VStack { Text(\"if { mcpSection(\") }").isEmpty)
    }

    /// **S7 (safety properties S8 and S10).** The MCP section is always in
    /// the layout, its content box keeps one height in every state (the
    /// frame wraps the whole state switch, not one branch), and its
    /// disclosure label holds nothing actionable.
    ///
    /// Production edit that makes this fail: wrap `mcpSection(projects:)`
    /// in an `if`, put the `.frame(height: Self.mcpContentHeight, ...)` on
    /// one branch only, or move "Reset to Inherited" into `label:`.
    @Test func mcpSectionAlwaysRenderedFixedHeightNothingActionableInLabel() throws {
        let sheet = try Self.sheet()
        #expect(sheet.contains("func mcpSection("))
        let section = try #require(S.bracedBody(after: "func mcpSection(", in: sheet)?.body, "the mcpSection body could not be isolated")
        #expect(Self.has(section, "DisclosureGroup(isExpanded: $isMCPExpanded)"))
        let content = try #require(S.bracedBody(after: "DisclosureGroup(", in: section), "the disclosure content could not be isolated")
        try #require(content.body.contains("SessionMCPServerChecklist("), "positive control: the content block renders the checklist")
        #expect(Self.has(content.body, "Button(\"Reset to Inherited\")"))
        #expect(Self.has(content.body, ".frame(height: Self.mcpContentHeight, alignment: .topLeading)"))
        let states = try #require(S.bracedBody(after: "switch model.mcpSectionState(", in: content.body)?.body, "the content does not switch on mcpSectionState")
        try #require(states.contains("SessionMCPServerChecklist("), "positive control: the switch holds the checklist")
        #expect(!states.contains("mcpContentHeight"), "the fixed height must wrap the whole switch, not one branch")

        try #require(Self.has(section, "} label: {"), "the disclosure has no label block")
        let label = try #require(S.bracedBody(after: "label:", in: content.remainder)?.body, "the disclosure label could not be isolated")
        try #require(Self.has(label, #"Text("MCP Servers")"#), "positive control: the label block shows the section title")
        #expect(!label.contains("Button("))
        #expect(!label.contains("Toggle("))

        let body = try Self.sheetBody(sheet)
        #expect(Self.has(body, "mcpSection(projects: projects)"))
        let placements = Self.conditionalPlacements(of: "mcpSection(", in: body)
        #expect(placements == [false], "the body must call mcpSection exactly once, outside any if/else/switch block")
        #expect(!sheet.contains("showsSessionMCPServers"))
        #expect(!sheet.contains("\"Use Inherited Servers\""))
    }

    // MARK: - S8 Reset to Inherited

    /// **S8.** "Reset to Inherited" installs the inherited draft for the
    /// model's current (project, workstream) context, tagged with that
    /// context, and is disabled through the model's rule.
    ///
    /// Production edit that makes this fail: build the inherited draft from
    /// a stale project or workstream, install it under another context, or
    /// replace `.disabled(!model.canResetToInherited(...))` with today's
    /// catalog-and-selection check.
    @Test func resetUsesTheCurrentContext() throws {
        let sheet = try Self.sheet()
        let start = try #require(sheet.range(of: "Button(\"Reset to Inherited\")"), "the sheet has no Reset to Inherited button")
        let tail = String(sheet[start.lowerBound...])
        let action = try #require(S.bracedBody(after: "Button(\"Reset to Inherited\")", in: tail)?.body)
        #expect(Self.has(action, "guard let context = model.requiredDraftContext("))
        #expect(Self.has(action, "workspace.chooserMCPInheritedDraft(projectID: context.projectID, workstreamID: context.workstreamID)"))
        #expect(Self.has(action, "workspace.chooserMCPServerChoices(projectID: context.projectID, workstreamID: context.workstreamID)"))
        let install = S.balancedArguments(of: "model.installDraft(", in: action).map(Self.squeezed)
        #expect(install.count == 1)
        #expect(install.allSatisfy { $0.hasSuffix(",for:context") })
        let chain = try #require(Self.modifiers(after: "Button(\"Reset to Inherited\")", in: sheet))
        #expect(chain.contains(".disabled(!model.canResetToInherited(projects:projects,workstreamID:effectiveSelection,catalogUnavailable:mcpCatalogUnavailable))"))
    }

    // MARK: - S9 footer

    /// **S9.** One Open button, wired to `openSelected()`, is the default
    /// action and is disabled through `canOpen(projects:)`; Cancel dismisses
    /// on Esc; Close is gone; the sheet is 560x600.
    ///
    /// Production edit that makes this fail: keep a second Open (per row or
    /// targeted-only), drop `.keyboardShortcut(.defaultAction)` or
    /// `.cancelAction`, or keep `Button("Close")`.
    @Test func footerShortcutsAndSingleOpen() throws {
        let sheet = try Self.sheet()
        #expect(S.tokenOffsets("Button(\"Open\")", in: sheet).count == 1)
        #expect(Self.has(sheet, "Button(\"Open\") { openSelected() }"))
        let open = try #require(Self.modifiers(after: "Button(\"Open\")", in: sheet), "the Open button has no action block")
        #expect(open.contains(".keyboardShortcut(.defaultAction)"))
        #expect(open.contains(".disabled(!canOpen(projects:projects))"))
        #expect(Self.has(sheet, "Button(\"Cancel\") { dismiss() }"))
        let cancel = try #require(Self.modifiers(after: "Button(\"Cancel\")", in: sheet), "the sheet has no Cancel button")
        #expect(cancel.contains(".keyboardShortcut(.cancelAction)"))
        #expect(!sheet.contains("Button(\"Close\")"))
        let body = try Self.sheetBody(sheet)
        #expect(Self.has(body, ".frame(width: 560, height: 600)"))
    }

    // MARK: - S10 Open goes through the chooser verbs

    /// **S10 (safety properties S1, S6, S7).** Open has one path with no
    /// targeted/plain split: the model's request (refused if its project is
    /// not the one being opened), then the guarded chooser verbs with the
    /// request's draft. The direct workspace verbs are gone from the sheet,
    /// and only the targeted sheet reports a stale workstream.
    ///
    /// Production edit that makes this fail: call
    /// `workspace.openPane(record:` again on the plain path, pass
    /// `model.mcpDraft` instead of `request.draft`, drop the
    /// `request.project.id == project.id` check, or make `openSelected()`
    /// call a workspace verb directly.
    @Test func openGoesThroughTheChooserVerbsOnBothPaths() throws {
        let sheet = try Self.sheet()
        let open = try #require(S.bracedBody(after: "func open(project: ProjectRecord,", in: sheet)?.body, "the open body could not be isolated")
        try #require(open.contains("dismiss()"), "positive control: the open body dismisses on success")
        #expect(Self.has(open, "model.openRequest("))
        #expect(Self.has(open, "request.project.id == project.id"))
        #expect(Self.has(open, "workspace.openPaneFromWorkstreamChooser(projectID: project.id,"))
        #expect(Self.has(open, "cli: cli, draft: request.draft, inWindow: windowID"))
        #expect(Self.has(open, "workspace.openAPIChatFromWorkstreamChooser("))
        #expect(Self.has(open, "Self.systemPromptIsValid(systemPrompt)"))
        #expect(Self.has(open, "guard canOpenSelectedPane"))
        #expect(!open.contains("isTargetedWorkstreamChooser"))
        #expect(!sheet.contains("workspace.openPane(record:"))
        #expect(!sheet.contains("workspace.openAPIChatPane("))

        let selected = try #require(S.bracedBody(after: "func openSelected()", in: sheet)?.body, "the sheet has no openSelected()")
        #expect(Self.has(selected, "model.currentProject(in:"))
        #expect(Self.has(selected, "open(project: project, workstreamID: workstreamID)"))
        #expect(!selected.contains("workspace.open"))

        let contextError = try #require(S.bracedBody(after: "func contextError(projects:", in: sheet)?.body, "the sheet has no contextError(projects:)")
        #expect(Self.has(contextError, "isTargetedWorkstreamChooser ? .staleWorkstream : nil"))
    }

    // MARK: - S11 selection and draft wiring

    /// **S11 (safety property S9).** A workstream change always reseeds on
    /// both paths; a programmatic selection seeds (and scrolls), a click
    /// only selects; every selection change rebuilds the draft for the
    /// model's required context; a filter edit rebuilds it only when the
    /// selection moved; a type switch never resets it.
    ///
    /// Production edit that makes this fail: keep
    /// `guard isTargetedWorkstreamChooser else { return }` in
    /// `selectWorkstream`, call `model.seed` from `chooseProject`, drop the
    /// `needsReseed` gate, or reset the draft on a pane-type change.
    @Test func selectionAndDraftWiring() throws {
        let sheet = try Self.sheet()
        let selectWorkstream = try #require(S.bracedBody(after: "func selectWorkstream(", in: sheet)?.body)
        try #require(selectWorkstream.contains("workspace.defaultProjectForWorkstreamChooser("), "positive control: selectWorkstream reads the default project")
        #expect(selectWorkstream.contains("selectProject("))
        #expect(!Self.has(selectWorkstream, "guard isTargetedWorkstreamChooser else { return }"))

        let selectProject = try #require(S.bracedBody(after: "func selectProject(", in: sheet)?.body)
        #expect(selectProject.contains("model.seed("))
        #expect(selectProject.contains("resetMCPDraft()"))

        let chooseProject = try #require(S.bracedBody(after: "func chooseProject(", in: sheet)?.body, "the sheet has no chooseProject(_:)")
        #expect(chooseProject.contains("model.select("))
        #expect(chooseProject.contains("resetMCPDraft()"))
        #expect(!chooseProject.contains("model.seed("))

        let applyFilter = try #require(S.bracedBody(after: "func applyFilter(", in: sheet)?.body, "the sheet has no applyFilter(_:)")
        #expect(Self.has(applyFilter, "if model.setFilterText("))
        #expect(applyFilter.contains("resetMCPDraft()"))

        let reset = try #require(S.bracedBody(after: "func resetMCPDraft()", in: sheet)?.body)
        #expect(reset.contains("model.requiredDraftContext("))
        #expect(Self.has(reset, "workspace.chooserMCPSelectionDraft(projectID: context.projectID, workstreamID: context.workstreamID)"))
        let installs = S.balancedArguments(of: "model.installDraft(", in: reset).map(Self.squeezed)
        #expect(installs.contains { $0.hasSuffix(",for:context") })
        #expect(installs.contains { $0.hasSuffix(",for:nil") })

        let body = try Self.sheetBody(sheet)
        let reseed = try #require(
            Self.trailingClosure(of: ".onChange(", arguments: "of: effectiveSelection", in: body),
            "the body has no .onChange(of: effectiveSelection) handler"
        )
        #expect(Self.has(reseed, "model.needsReseed(for: selection)"))
        let count = try #require(
            Self.trailingClosure(of: ".onChange(", arguments: "of: workspace.registry.projects.count", in: body),
            "the body has no .onChange(of: workspace.registry.projects.count) handler"
        )
        #expect(count.contains("model.projectCountDidChange("))
        let typeChange = try #require(
            Self.trailingClosure(of: ".onChange(", arguments: "of: model.paneType", in: body),
            "the body has no .onChange(of: model.paneType) handler"
        )
        #expect(Self.has(typeChange, "openError = nil"))
        #expect(!typeChange.contains("resetMCPDraft"))
    }

    // MARK: - S12 Add Folder

    /// **S12 (Amendment 1 section 4, safety property S11).** When Add
    /// Folder registers a folder, both paths clear the filter and then
    /// select the new project; neither opens a pane. The configuration
    /// arm keeps its targeted branch (characterisation, so the branch
    /// removal stays scoped to the registered arm).
    ///
    /// Production edit that makes this fail: re-add
    /// `open(project: record, workstreamID: targetWorkstreamID)` to either
    /// path, or select before clearing the filter.
    @Test func addFolderClearsFilterThenSelectsOnBothPaths() throws {
        let sheet = try Self.sheet()
        let addFolder = try #require(S.bracedBody(after: "func addFolder()", in: sheet)?.body, "the addFolder body could not be isolated")
        try #require(addFolder.contains("Self.prepareAddFolder("), "positive control: addFolder routes through the preparation helper")
        let registeredStart = try #require(addFolder.range(of: "case .registered(let record):"))
        let afterRegistered = addFolder[registeredStart.upperBound...]
        let registeredEnd = try #require(afterRegistered.range(of: "case .addFailed"))
        let registered = String(afterRegistered[..<registeredEnd.lowerBound])
        try #require(registered.contains("workspace.registry.refreshBranch(for: record.id)"), "positive control: the registered arm was isolated")
        let clear = Self.squeezedOffset(of: "model.clearFilter()", in: registered)
        let select = Self.squeezedOffset(of: "selectProject(selectedProjectID: record.id)", in: registered)
        #expect(clear != nil)
        #expect(select != nil)
        if let clear, let select {
            #expect(clear < select, "the filter must be cleared before the new project is selected")
        }
        #expect(!registered.contains("open("))
        #expect(!registered.contains("isTargetedWorkstreamChooser"))

        let invalidStart = try #require(addFolder.range(of: "case .configurationInvalid:"))
        let invalid = String(addFolder[invalidStart.upperBound..<registeredStart.lowerBound])
        #expect(invalid.contains("if isTargetedWorkstreamChooser"))
    }

    // MARK: - S13 one name for the inherited reset

    /// **S13 (Amendment 1 section 5).** The inherited reset is called
    /// "Reset to Inherited" in the editor sheet and the README, and
    /// "Use Inherited Servers" appears in no source file.
    ///
    /// Production edit that makes this fail: revert
    /// `SessionMCPServersEditorSheet.swift`'s button to
    /// `Button("Use Inherited Servers")`, or leave the old name in
    /// `README.md`.
    @Test func inheritedResetIsNamedConsistently() throws {
        let editor = try Self.strippedSource(Self.editorPath)
        try #require(editor.contains("struct SessionMCPServersEditorSheet"), "positive control: the editor source was not read")
        #expect(editor.contains("Button(\"Reset to Inherited\")"))

        let files = try Self.scanKlassTermTree()
        try #require(files.count > 5, "premise: the KlassTerm/ tree was scanned")
        try #require(files.contains { $0.path == Self.editorPath }, "premise: the walk reached the editor sheet")
        let offenders = files.filter { $0.stripped.contains("\"Use Inherited Servers\"") }.map { $0.path }
        #expect(offenders == [])

        let readmeURL = Self.repoRoot.appendingPathComponent("README.md")
        try #require(FileManager.default.fileExists(atPath: readmeURL.path), "README.md is not at the repo root")
        let readme = try String(contentsOf: readmeURL, encoding: .utf8)
        try #require(readme.contains("Session MCP servers"), "positive control: the README's MCP paragraph was read")
        #expect(readme.contains("Reset to Inherited"))
        #expect(!readme.contains("Use Inherited Servers"))
    }
}
