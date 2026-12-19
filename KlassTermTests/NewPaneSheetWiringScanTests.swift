import Foundation
import Testing

/// Source scans pinning how the New Pane sheet (`UI/ProjectChooserSheet.swift`)
/// is wired: one "New Pane" sheet for both entry points, a fixed-frame
/// sheet with no outer scroller (the project list scrolls on its own, the
/// footer is last), one Type control, a selectable project list that
/// scrolls only on programmatic selection, an MCP row whose button opens
/// the picker modal (`UI/NewPaneMCPServersSheet.swift`, which edits a copy
/// of the draft and persists nothing), and every Open going through the
/// guarded chooser verbs. Rendered behaviour (layout, keyboard, VoiceOver) has no automated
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
    private static let mcpPickerPath = "UI/NewPaneMCPServersSheet.swift"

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

    /// The MCP picker modal's stripped source, with the positive control
    /// that it is the picker.
    private static func picker() throws -> String {
        let source = try strippedSource(mcpPickerPath)
        try #require(source.contains("struct NewPaneMCPServersSheet"), "positive control: the MCP picker source was not read")
        return source
    }

    /// The sheet's `mcpButtonRow` body, with the positive control that it
    /// renders the `MCP Servers…` button.
    private static func mcpRow(_ sheet: String) throws -> String {
        let row = try #require(S.bracedBody(after: "func mcpButtonRow(", in: sheet)?.body, "the mcpButtonRow body could not be isolated")
        try #require(has(row, #"Button("MCP Servers…")"#), "positive control: the mcpButtonRow body renders the MCP Servers… button")
        return row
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

    /// The modifier chain that directly follows the first `needle` in
    /// `text`, both squeezed: consecutive `.name` segments, each with any
    /// balanced `( )` arguments and `{ }` trailing closures, ending at the
    /// first character that does not continue the chain (a `}` closing the
    /// enclosing block, the next view). Empty when nothing is chained; nil
    /// when `needle` does not occur. Parentheses or braces inside string
    /// literals are not special-cased, which is enough for modifier chains.
    static func modifierChain(after needle: String, in text: String) -> String? {
        let squeezedText = squeezed(text)
        guard let start = squeezedText.range(of: squeezed(needle)) else { return nil }
        let characters = Array(squeezedText[start.upperBound...])
        var index = 0
        while index < characters.count, characters[index] == "." {
            var next = index + 1
            while next < characters.count, characters[next].isLetter || characters[next].isNumber || characters[next] == "_" {
                next += 1
            }
            guard next > index + 1 else { break }
            while next < characters.count, characters[next] == "(" || characters[next] == "{" {
                next = skipGroup(characters, from: next)
            }
            index = next
        }
        return String(characters[0..<index])
    }

    /// The index just past the balanced `( )` or `{ }` group opening at
    /// `start`, or the end of `characters` when it never closes.
    private static func skipGroup(_ characters: [Character], from start: Int) -> Int {
        guard start < characters.count else { return characters.count }
        let open = characters[start]
        let close: Character = open == "(" ? ")" : "}"
        var depth = 0
        var index = start
        while index < characters.count {
            if characters[index] == open {
                depth += 1
            } else if characters[index] == close {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return characters.count
    }

    // MARK: - Conditional placement matcher (S19)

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

    // MARK: - S2 no Form, no outer scroller, footer last

    /// **S2 (Amendment 3, finding 13, safety property S13; rows R44,
    /// R45).** The sheet is a fixed-frame stack with no outer scroll
    /// container: no `Form` (a grouped Form on macOS is its own scroll view,
    /// which takes the wheel from the project list nested in it) and no
    /// `ScrollView` in the body, the Project section or the MCP row, so
    /// the project list is the only scroller between the title and the
    /// footer. The sections run workstream, project, MCP row, then the
    /// divider and the footer (MCP modal plan: the row stays below the
    /// project list, Q5).
    ///
    /// The two patterns are checked against samples first, so a pattern
    /// that matches nothing cannot pass the absence clauses vacuously.
    ///
    /// The project list is also the only greedy child (finding 15): the
    /// body holds exactly two `maxHeight: .infinity` frames, the Project
    /// group's and the content stack's, none of them before the Project
    /// section (so no top field competes with the list for height), and
    /// the MCP row holds none (safety property P7, carrying S13). Ownership
    /// is pinned too (finding 18), since a moved frame keeps the count at
    /// two: the Project group, which closes right after its
    /// `projectSection(projects: projects)` call, carries one, and the
    /// `mcpButtonRow(projects: projects, catalog: catalog)` call's own
    /// modifier chain carries none.
    ///
    /// Production edit that makes this fail: wrap the content in a `Form`
    /// or `ScrollView`, move the footer above the sections, give a second
    /// child `maxHeight: .infinity` (the MCP row, a top field, or the
    /// `mcpButtonRow(projects: projects, catalog: catalog)` call), drop one
    /// of the two existing greedy frames, move the Project group's
    /// `.frame(maxHeight: .infinity, alignment: .top)` onto the
    /// `mcpButtonRow(projects: projects, catalog: catalog)` call, or move
    /// the MCP row above the project list.
    @Test func noFormNoOuterScrollFooterLast() throws {
        let sheet = try Self.sheet()
        let body = try Self.sheetBody(sheet)
        let formPattern = #"\bForm\s*\{"#
        let scrollPattern = #"\bScrollView\b(?!Reader)"#
        try #require("Form {".range(of: formPattern, options: .regularExpression) != nil, "matcher premise: the Form pattern matches a Form block")
        try #require("ScrollView {".range(of: scrollPattern, options: .regularExpression) != nil, "matcher premise: the ScrollView pattern matches a ScrollView")
        try #require("ScrollViewReader { proxy in".range(of: scrollPattern, options: .regularExpression) == nil, "matcher premise: the ScrollView pattern skips ScrollViewReader")

        #expect(body.range(of: formPattern, options: .regularExpression) == nil, "the sheet body must not use a Form")
        #expect(!body.contains(".formStyle("))
        let section = try #require(S.bracedBody(after: "func projectSection(", in: sheet)?.body, "the projectSection body could not be isolated")
        try #require(section.contains("projectList("), "positive control: the projectSection body renders the list")
        let mcp = try Self.mcpRow(sheet)
        #expect(body.range(of: scrollPattern, options: .regularExpression) == nil, "the sheet body must not use a ScrollView")
        #expect(section.range(of: scrollPattern, options: .regularExpression) == nil, "the Project section must not use a ScrollView")
        #expect(mcp.range(of: scrollPattern, options: .regularExpression) == nil, "the MCP row must not use a ScrollView")

        let offsets = [
            Self.squeezedOffset(of: "workstreamPicker", in: body),
            Self.squeezedOffset(of: "projectSection(projects: projects)", in: body),
            Self.squeezedOffset(of: "mcpButtonRow(projects: projects, catalog: catalog)", in: body),
            Self.squeezedOffset(of: "Divider()", in: body),
            Self.squeezedOffset(of: #"Button("Cancel")"#, in: body),
        ]
        let found = offsets.compactMap { $0 }
        #expect(found.count == 5, "the body must render the picker, the Project section, the MCP row, the divider and Cancel")
        #expect(zip(found, found.dropFirst()).allSatisfy { $0 < $1 }, "the order must be picker, project, MCP row, divider, footer")

        let greedy = "maxHeight:.infinity"
        #expect(!Self.squeezed(mcp).contains(greedy), "the MCP row must not be greedy")
        let squeezedBody = Self.squeezed(body)
        let projectCall = try #require(squeezedBody.range(of: "projectSection(projects:projects)"), "the body does not call projectSection(projects:)")
        let beforeProject = squeezedBody[..<projectCall.lowerBound]
        try #require(beforeProject.contains("workstreamPicker"), "positive control: the text before the Project section holds the top fields")
        #expect(!beforeProject.contains(greedy), "no field above the Project section may be greedy")
        let greedyCount = squeezedBody.components(separatedBy: greedy).count - 1
        #expect(greedyCount == 2, "the body must hold exactly the Project group's and the content stack's greedy frames")
        #expect(
            squeezedBody.contains("projectSection(projects:projects)}.frame(maxHeight:.infinity"),
            "the Project group, which closes right after projectSection, must own a greedy frame"
        )
        let mcpChain = try #require(
            Self.modifierChain(after: "mcpButtonRow(projects: projects, catalog: catalog)", in: body),
            "the body does not call mcpButtonRow(projects:catalog:)"
        )
        #expect(!mcpChain.contains(greedy), "the mcpButtonRow call's own modifiers must not be greedy")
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
    /// The disclosure pin (Amendment 2, finding 12) covers the whole
    /// condition and the block's first view, so an extra clause such as
    /// `, selection.cli != .codex` cannot hide the disclosure unnoticed.
    ///
    /// Production edit that makes this fail: keep `ForEach(CLIKind.allCases`
    /// in the body, leave `includesAPIChat = false` in `init(paneType:)`,
    /// add any condition to the disclosure `if let`, or render something
    /// other than `Text(disclosure)`.
    @Test func cliChooserOffersOptionsAndDisclosure() throws {
        let chooser = try Self.strippedSource(Self.chooserPath)
        try #require(chooser.contains("struct CLIChooser: View"), "positive control: the CLIChooser source was not read")
        #expect(Self.has(chooser, "ForEach(NewPaneType.options(includingAPIChat: includesAPIChat)"))
        #expect(Self.has(chooser, ".pickerStyle(.segmented)"))
        #expect(Self.has(chooser, ".labelsHidden()"))
        #expect(Self.has(chooser, "if let disclosure = selection.hookTrustDisclosure { Text(disclosure)"))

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
    /// The highlight follows the current project, not the snapshot
    /// (Amendment 2, finding 2, row R15): a repointed project keeps its id,
    /// so a snapshot getter would keep the row highlighted while the sheet
    /// reports it stale, and a click on it would never reach the setter.
    ///
    /// The list takes whatever height the fixed parts leave, with a floor
    /// (Amendment 3, finding 13, rows R44, R45, R45b): the list, the
    /// empty-registry box and the no-match box share one
    /// `.frame(minHeight: Self.projectListMinHeight, maxHeight: .infinity)`,
    /// so switching between them never moves the MCP section, and the old
    /// fixed `projectListHeight` is gone.
    ///
    /// Production edit that makes this fail: bind the list's selection
    /// straight to state without `chooseProject`, bind the selection getter
    /// to the snapshot (`model.selection`) instead of the current project,
    /// key the scroll on the selection (so a click scrolls), drop
    /// `initial: true`, add a `DispatchQueue`/`Task` hop, open from
    /// `primaryAction` without `model.isPrimaryAction(on:)`, keep the fixed
    /// `.frame(height: Self.projectListHeight)`, or give the empty or
    /// no-match box a different frame from the list.
    @Test func projectListSelectionScrollAndDoubleClick() throws {
        let sheet = try Self.sheet()
        #expect(sheet.contains("func projectList("))
        let list = try #require(S.bracedBody(after: "func projectList(", in: sheet)?.body, "the projectList body could not be isolated")
        try #require(!list.isEmpty, "premise: the projectList body is empty")
        #expect(Self.has(list, "ScrollViewReader { proxy in"))
        let listArguments = try #require(S.balancedArguments(of: "List(", in: list).first, "the project list has no List( call")
        let arguments = Self.squeezed(listArguments)
        try #require(arguments.hasPrefix("selection:"), "the List is not selection-driven")
        let getStart = try #require(arguments.range(of: "get:"), "the List selection binding has no getter")
        let setStart = try #require(arguments.range(of: ",set:"), "the List selection binding has no setter")
        try #require(getStart.upperBound <= setStart.lowerBound, "the List selection getter must precede its setter")
        let getter = String(arguments[getStart.upperBound..<setStart.lowerBound])
        let setter = String(arguments[setStart.upperBound...])
        #expect(getter.contains("model.currentProject(in:"))
        #expect(!getter.contains("model.selection"))
        #expect(setter.contains("chooseProject($0)"))
        #expect(Self.has(list, "ForEach(model.visibleProjects(projects))"))
        let contextMenus = S.balancedArguments(of: ".contextMenu(", in: list).map(Self.squeezed)
        #expect(contextMenus.contains { arguments in
            arguments.hasPrefix("forSelectionType:UUID.self")
                && arguments.contains("primaryAction:{idsinifmodel.isPrimaryAction(on:ids){openSelected()}}")
        })
        let flexibleFrame = ".frame(minHeight: Self.projectListMinHeight, maxHeight: .infinity)"
        #expect(Self.has(list, flexibleFrame))
        #expect(!sheet.contains("projectListHeight"))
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
        let sectionFrames = Self.squeezed(section).components(separatedBy: Self.squeezed(flexibleFrame)).count - 1
        #expect(sectionFrames >= 2, "the empty-registry and no-match boxes must use the list's frame")
    }

    // MARK: - S6 filter field

    /// **S6.** The filter field appears only at the model's threshold, has
    /// its own accessible name, and routes edits through `applyFilter`. A
    /// filter that matches nothing shows the no-match line instead of an
    /// empty list (Amendment 2, finding 8).
    ///
    /// Production edit that makes this fail: show the field
    /// unconditionally, drop its `.accessibilityLabel("Filter projects")`,
    /// bind it straight to state so a hidden selection is never moved, or
    /// remove the `else if model.visibleProjects(projects).isEmpty` branch
    /// with its `Text(NewPaneSheetModel.noMatchMessage(filter:))`.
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
        #expect(Self.has(section, "Text(NewPaneSheetModel.noMatchMessage(filter:"))
        #expect(Self.has(section, "model.visibleProjects(projects).isEmpty"))
    }

    // MARK: - Matcher self-tests

    /// Guards the modifier-chain matcher itself, not production: it returns
    /// every chained modifier (arguments and trailing closures included),
    /// stops at the `}` closing the enclosing block so the parent's
    /// modifiers are not counted, is empty when nothing is chained, and nil
    /// when the call is absent. Without this, S2's chain clause could pass
    /// on a matcher that returns nothing. Fails only if
    /// `modifierChain(after:in:)` or `skipGroup` is edited.
    @Test func modifierChainMatcherStopsAtTheChainEnd() {
        #expect(Self.modifierChain(after: "f(x)", in: "a { f(x).g(y: 1).h { z }.k() } .m()") == ".g(y:1).h{z}.k()")
        #expect(Self.modifierChain(after: "f(x)", in: "VStack { f(x) } .frame(maxHeight: .infinity)") == "")
        #expect(Self.modifierChain(after: "f(x)", in: "f(x)\n    .frame(maxHeight: .infinity, alignment: .top)\nText(\"a\")") == ".frame(maxHeight:.infinity,alignment:.top)")
        #expect(Self.modifierChain(after: "label:", in: "label:\n.fixedSize(horizontal: false, vertical: true)") == ".fixedSize(horizontal:false,vertical:true)")
        #expect(Self.modifierChain(after: "g(x)", in: "f(x).h()") == nil)
    }

    /// Guards the conditional-placement matcher itself, not production:
    /// a call inside an `if`, `else` or `switch` block is flagged, a call
    /// in plain container blocks beside an `if` sibling is not, and an
    /// identifier with trailing junk (`mcpButtonRowX(`) is not a call. The
    /// samples use S19's token, `mcpButtonRow(`. Fails only if
    /// `conditionalPlacements(of:in:)` is edited.
    @Test func conditionalPlacementMatcherFlagsOnlyConditionalCalls() {
        let call = "mcpButtonRow("
        #expect(Self.conditionalPlacements(of: call, in: "VStack { if x { mcpButtonRow(projects: projects, catalog: catalog) } }") == [true])
        #expect(Self.conditionalPlacements(of: call, in: "Form { if a { Text(\"a\") } else { mcpButtonRow(projects: projects, catalog: catalog) } }") == [true])
        #expect(Self.conditionalPlacements(of: call, in: "Group { switch s { case .a: mcpButtonRow(projects: projects, catalog: catalog) default: EmptyView() } }") == [true])
        #expect(Self.conditionalPlacements(of: call, in: "VStack { Form { Section { mcpButtonRow(projects: projects, catalog: catalog) } } }") == [false])
        #expect(Self.conditionalPlacements(of: call, in: "Form { Section { if a { Text(\"a\") } } Section { mcpButtonRow(projects: projects, catalog: catalog) } }") == [false])
        #expect(Self.conditionalPlacements(of: call, in: "VStack { if x { mcpButtonRowX(projects: projects, catalog: catalog) } mcpButtonRow(projects: projects, catalog: catalog) }") == [false])
        #expect(Self.conditionalPlacements(of: call, in: "VStack { Text(\"if { mcpButtonRow(\") }").isEmpty)
    }

    // MARK: - S8 Reset to Inherited

    /// **S8 (MCP modal plan row N8, N9).** "Reset to Inherited" lives in
    /// the MCP picker modal, not the New Pane sheet. It replaces the
    /// modal's own copy (`draft`, `choices`) with the inherited draft and
    /// fresh choices for the seed's (project, workstream), the context the
    /// copy was opened for, and it is disabled through the model's static
    /// rule, which also blocks it while a refusal is showing.
    ///
    /// Production edit that makes this fail: build the inherited draft for
    /// any context but `seed.context` (for example the sheet's current
    /// one), write it into the sheet's model instead of the local copy,
    /// commit it through `onDone` from Reset, drop the `isBlocked:` input
    /// (Reset stays enabled after the context changed), or keep a Reset
    /// button in `ProjectChooserSheet.swift`.
    @Test func pickerResetUsesTheSeedContext() throws {
        let picker = try Self.picker()
        let start = try #require(picker.range(of: "Button(\"Reset to Inherited\")"), "the MCP picker has no Reset to Inherited button")
        let tail = String(picker[start.lowerBound...])
        let action = try #require(S.bracedBody(after: "Button(\"Reset to Inherited\")", in: tail)?.body, "the Reset action could not be isolated")
        #expect(Self.has(action, "draft = workspace.chooserMCPInheritedDraft(projectID: seed.context.projectID, workstreamID: seed.context.workstreamID)"))
        #expect(Self.has(action, "choices = workspace.chooserMCPServerChoices(projectID: seed.context.projectID, workstreamID: seed.context.workstreamID)"))
        #expect(!action.contains("onDone("))
        #expect(!action.contains("model."))
        let chain = try #require(Self.modifiers(after: "Button(\"Reset to Inherited\")", in: picker), "the Reset button has no modifiers")
        #expect(chain.contains(".disabled(!NewPaneSheetModel.canResetToInherited(draft:draft,catalogUnavailable:catalogUnavailable,isBlocked:blockingMessage!=nil))"))

        let sheet = try Self.sheet()
        #expect(!sheet.contains("Button(\"Reset to Inherited\")"), "the New Pane sheet must not keep its own Reset button")
    }

    // MARK: - S9 footer

    /// **S9.** One Open button, wired to `openSelected()`, is the default
    /// action and is disabled through `canOpen(projects:)`; Cancel dismisses
    /// on Esc; Close is gone; the sheet is 560x600. `canOpen(projects:)`
    /// refuses whenever `contextError(projects:)` reports a reason
    /// (Amendment 2, finding 8).
    ///
    /// Production edit that makes this fail: keep a second Open (per row or
    /// targeted-only), drop `.keyboardShortcut(.defaultAction)` or
    /// `.cancelAction`, keep `Button("Close")`, or drop
    /// `contextError(projects: projects) == nil` from `canOpen(projects:)`.
    @Test func footerShortcutsAndSingleOpen() throws {
        let sheet = try Self.sheet()
        #expect(S.tokenOffsets("Button(\"Open\")", in: sheet).count == 1)
        #expect(Self.has(sheet, "Button(\"Open\") { openSelected() }"))
        let open = try #require(Self.modifiers(after: "Button(\"Open\")", in: sheet), "the Open button has no action block")
        #expect(open.contains(".keyboardShortcut(.defaultAction)"))
        #expect(open.contains(".disabled(!canOpen(projects:projects))"))
        let canOpen = try #require(S.bracedBody(after: "func canOpen(projects:", in: sheet)?.body, "the sheet has no canOpen(projects:)")
        try #require(canOpen.contains("model.openRequest("), "positive control: the canOpen body was isolated")
        #expect(Self.has(canOpen, "contextError(projects: projects) == nil"))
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
    /// Safety property S12 (Amendment 2, finding 1, rows R47, R47b, R27):
    /// a presentation inserts at most one pane. `open` and `openSelected()`
    /// both start with `guard !hasOpened else { return }`; the one write of
    /// `hasOpened = true` is the statement right before `dismiss()`, after
    /// the failure block, which never touches the flag, so a failed open
    /// can be retried.
    ///
    /// Production edit that makes this fail: call
    /// `workspace.openPane(record:` again on the plain path, pass
    /// `model.mcpDraft` instead of `request.draft`, drop the
    /// `request.project.id == project.id` check, make `openSelected()`
    /// call a workspace verb directly, drop the `hasOpened` guard from
    /// `open` or `openSelected()`, set it before the failure check, or set
    /// it anywhere else in the sheet.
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

        // S12: at most one pane per presentation.
        #expect(Self.has(sheet, "@State private var hasOpened = false"))
        #expect(Self.squeezed(open).hasPrefix("guard!hasOpenedelse{return}"), "open must start with the hasOpened guard")
        #expect(Self.squeezed(selected).hasPrefix("guard!hasOpenedelse{return}"), "openSelected() must start with the hasOpened guard")
        #expect(Self.squeezed(open).contains("hasOpened=truedismiss()"), "hasOpened = true must be the statement right before dismiss()")
        let trueAssignments = Self.squeezed(sheet).components(separatedBy: "hasOpened=true").count - 1
        #expect(trueAssignments == 1, "exactly one hasOpened = true in the sheet")
        let writePattern = try NSRegularExpression(pattern: #"\bhasOpened\s*=(?!=)"#)
        let writes = writePattern.numberOfMatches(in: sheet, range: NSRange(sheet.startIndex..., in: sheet))
        #expect(writes == 2, "hasOpened is written only by its declaration and the one success assignment")
        let failureCheck = Self.squeezedOffset(of: "if case .failure(let error) = result", in: open)
        let success = Self.squeezedOffset(of: "hasOpened = true", in: open)
        #expect(failureCheck != nil)
        #expect(success != nil)
        if let failureCheck, let success {
            #expect(failureCheck < success, "hasOpened = true must follow the failure check")
        }
        let failure = try #require(S.bracedBody(after: "if case .failure(let error) = result", in: open)?.body, "the open body has no failure block")
        try #require(failure.contains("openError = error.message"), "positive control: the failure block was isolated")
        #expect(!failure.contains("hasOpened"))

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

    // MARK: - S15 Reload only while the button is enabled

    /// **S15 (Amendment 2, finding 6, row R48; MCP modal plan P6, N25).**
    /// "Reload MCP Servers" stays in the New Pane sheet, beside the
    /// `MCP Servers…` button, and is shown only while that button is
    /// enabled, so after a stale-draft refusal a switch to Terminal or API
    /// Chat hides it instead of leaving a button that discards the kept
    /// draft. The condition is the header of the brace block that directly
    /// encloses the button: the text between the previous `{` or `}` and
    /// that block's `{`, after its `if`. The modal offers no Reload (Q2).
    /// Reload calls `reloadMCPServers()`, which rebuilds the draft and then
    /// carries the chosen servers that are still available back into it
    /// silently, so the next Open succeeds without losing them (Amendment
    /// 1 Q4, C30).
    ///
    /// Production edit that makes this fail: show Reload on
    /// `canReloadMCPServers` alone (`if canReloadMCPServers {`), make it do
    /// anything but `reloadMCPServers()` (for example the old
    /// `resetMCPDraft()` alone, which discards the chosen servers), make
    /// `reloadMCPServers()` skip the settle, settle before the rebuild, or
    /// prompt from it, move it out of `mcpButtonRow`, or add a Reload to
    /// the picker modal.
    @Test func reloadShownOnlyWhileTheButtonIsEnabled() throws {
        let sheet = try Self.sheet()
        let row = try Self.mcpRow(sheet)
        let reload = try #require(row.range(of: "Button(\"Reload MCP Servers\")"), "the MCP row has no Reload MCP Servers button")
        let before = row[..<reload.lowerBound]
        let brace = try #require(before.lastIndex(of: "{"), "the Reload button is not inside a brace block")
        let header = before[..<brace]
        let headerStart = header.lastIndex { $0 == "{" || $0 == "}" }.map { header.index(after: $0) } ?? header.startIndex
        let segment = String(header[headerStart...])
        let keyword = try #require(segment.range(of: #"\bif\b"#, options: .regularExpression), "the Reload button's enclosing block is not an if")
        let condition = Self.squeezed(String(segment[keyword.upperBound...]))
        #expect(condition.contains("canReloadMCPServers"), "positive control: the isolated condition is the Reload condition")
        #expect(condition.contains("state.isEnabled"), "Reload must also require the MCP Servers… button to be enabled")
        #expect(Self.has(row, #"Button("Reload MCP Servers") { reloadMCPServers() }"#))
        let reloadBody = try #require(
            S.bracedBody(after: "func reloadMCPServers()", in: sheet)?.body,
            "the sheet has no reloadMCPServers()"
        )
        #expect(Self.squeezed(reloadBody) == "resetMCPDraft()settleChosenServers(prompting:false)")

        let picker = try Self.picker()
        #expect(!picker.contains("Reload MCP Servers"), "the MCP picker must not offer Reload")
    }

    // MARK: - S16 a catalog change rebuilds the draft

    /// **S16 (Amendment 3, rows R50, R51, R52; MCP modal plan N14, N15,
    /// N39).** The body reads the catalog once as a
    /// `NewPaneMCPCatalogStatus` (`let catalog = currentCatalogStatus`),
    /// built from both the has-choices and the unavailable reads, and when
    /// it changes (crossing empty, or into or out of failure) the body's
    /// `.onChange(of: catalog)` rebuilds the draft. The empty-catalog
    /// reason names Settings' "MCP Servers" tab, which must exist.
    ///
    /// Production edit that makes this fail: key the `.onChange` on
    /// anything but `catalog`, drop its `resetMCPDraft()`, build the status
    /// without `workspace.sessionMCPCatalogIsUnavailable()` (a catalog
    /// failure no longer rebuilds the draft) or without
    /// `workspace.chooserMCPCatalogHasChoices()`, or keep the old
    /// `catalogHasChoices` key.
    @Test func catalogChangeRebuildsTheDraft() throws {
        let settings = try Self.strippedSource("UI/SettingsView.swift")
        try #require(settings.contains("struct SettingsView"), "positive control: the Settings source was not read")
        #expect(Self.has(settings, #"Label("MCP Servers""#))

        let sheet = try Self.sheet()
        let body = try Self.sheetBody(sheet)
        let onChangeArguments = S.balancedArguments(of: ".onChange(", in: body)
        try #require(onChangeArguments.contains { Self.squeezed($0) == "of:effectiveSelection" }, "positive control: the body's .onChange calls were found")
        #expect(Self.has(body, "let catalog = currentCatalogStatus"))
        let closure = try #require(
            Self.trailingClosure(of: ".onChange(", arguments: "of: catalog", in: body),
            "the body has no .onChange(of: catalog) handler"
        )
        #expect(closure.contains("resetMCPDraft()"), "the catalog .onChange must rebuild the draft")
        #expect(!body.contains("catalogHasChoices"))

        let status = try #require(S.bracedBody(after: "var currentCatalogStatus", in: sheet)?.body, "the sheet has no currentCatalogStatus")
        #expect(Self.has(
            status,
            "NewPaneMCPCatalogStatus(hasChoices: workspace.chooserMCPCatalogHasChoices(), isUnavailable: workspace.sessionMCPCatalogIsUnavailable())"
        ))
    }

    // MARK: - S19 the MCP row

    /// **S19 (MCP modal plan N2, P4 wiring; carries S7's always-rendered
    /// clause).** The MCP Servers section is replaced by one row,
    /// `mcpButtonRow`, called once from the body outside any
    /// `if`/`else`/`switch`. The row takes its state from
    /// `model.mcpButtonState` for the body's projects, the effective
    /// workstream and the body's catalog status; the `MCP Servers…` button
    /// opens the picker and is disabled exactly when that state is not
    /// enabled, with the state's text as its accessibility value; the row
    /// draws the state's text (summary or reason) limited to two lines,
    /// red exactly when `state.isFailure` (review finding 2), with the
    /// full text as its tooltip so a truncated list of server names can
    /// be read (review finding 10). Nothing of the inline section survives
    /// in the sheet.
    ///
    /// Production edit that makes this fail: wrap the row's call in an
    /// `if`, keep the inline checklist or the `DisclosureGroup`, enable the
    /// button regardless of the state, compute the state from anything but
    /// the body's `projects`, `effectiveSelection` and `catalog`, draw the
    /// text without `.lineLimit(2)`, colour it from anything but
    /// `state.isFailure` (for example the old
    /// `state == .failed(reason: state.text)`), drop `.help(state.text)`
    /// from the drawn text, or open the picker from anything but
    /// `presentMCPEditor()`.
    @Test func mcpButtonRowAlwaysRenderedWithStateDrivenButton() throws {
        let sheet = try Self.sheet()
        let row = try Self.mcpRow(sheet)
        let body = try Self.sheetBody(sheet)
        #expect(Self.has(body, "mcpButtonRow(projects: projects, catalog: catalog)"))
        #expect(
            Self.conditionalPlacements(of: "mcpButtonRow(", in: body) == [false],
            "the body must call mcpButtonRow exactly once, outside any if/else/switch block"
        )

        #expect(Self.has(row, "let state = model.mcpButtonState(projects: projects, workstreamID: effectiveSelection, catalog: catalog)"))
        #expect(Self.has(row, #"Button("MCP Servers…") { presentMCPEditor() }"#))
        let chain = try #require(Self.modifiers(after: #"Button("MCP Servers…")"#, in: row), "the MCP Servers… button has no action block")
        #expect(chain.contains(".disabled(!state.isEnabled)"))
        #expect(chain.contains(".accessibilityValue(Text(state.text))"))
        let drawn = Self.squeezed(row).replacingOccurrences(of: ".accessibilityValue(Text(state.text))", with: "")
        let textChain = try #require(Self.modifierChain(after: "Text(state.text)", in: drawn), "the row does not draw Text(state.text)")
        #expect(textChain.contains(".lineLimit(2)"))
        #expect(
            textChain.contains(".foregroundStyle(state.isFailure?Color.red:Color.secondary)"),
            "the drawn text must be red exactly when state.isFailure"
        )
        #expect(textChain.contains(".help(state.text)"), "the drawn text must carry its full text as a tooltip")

        for token in [
            "SessionMCPServerChecklist(", "DisclosureGroup(", "isMCPExpanded", "mcpContentHeight", "mcpLayout",
            "Button(\"Reset to Inherited\")", "showsSessionMCPServers", "\"Use Inherited Servers\"",
        ] {
            #expect(!sheet.contains(token), "the New Pane sheet must not contain \(token)")
        }
    }

    // MARK: - S20 the picker's presentation and commit

    /// **S20 (MCP modal plan N1, N7, N20, N21, N22; P1, P5, P9).** The New
    /// Pane sheet presents the picker with its one `.sheet(item:
    /// $mcpEditor)`, passing the route's seed, the model's refusal for the
    /// seed's context, and an `onDone` that commits for the seed's
    /// context. `presentMCPEditor()` opens at most one picker and none
    /// after a successful Open, reading the registry and catalog fresh;
    /// each route has a fresh `id`, so a reopened picker rebuilds its copy.
    /// `commitMCPEdit` re-validates with fresh reads and clears the Open
    /// error only when the commit was accepted.
    ///
    /// Production edit that makes this fail: present the picker from
    /// `ConsoleRootView` or a second `.sheet`, commit for the sheet's
    /// current context instead of `route.seed.context`, commit with the
    /// body pass's captured values instead of fresh reads, drop the
    /// `hasOpened`/`mcpEditor` guard, reuse one route id, or clear
    /// `openError` on a refused commit.
    @Test func mcpPickerPresentedFromTheSheetAndCommittedThroughTheModel() throws {
        let sheet = try Self.sheet()
        let body = try Self.sheetBody(sheet)
        #expect(S.tokenOffsets(".sheet(", in: sheet).count == 1, "the New Pane sheet must present exactly one sheet")
        #expect(Self.has(sheet, "@State private var mcpEditor: MCPEditorRoute?"))
        let presentation = try #require(
            Self.trailingClosure(of: ".sheet(", arguments: "item: $mcpEditor", in: body),
            "the body does not present .sheet(item: $mcpEditor)"
        )
        #expect(presentation.contains("NewPaneMCPServersSheet("))
        #expect(Self.has(presentation, "seed: route.seed"))
        #expect(Self.has(presentation, "blockingMessage: model.mcpEditRefusal(for: route.seed.context,"))
        #expect(Self.has(presentation, "commitMCPEdit(draft, choices: choices, for: route.seed.context)"))

        let present = try #require(S.bracedBody(after: "func presentMCPEditor()", in: sheet)?.body, "the sheet has no presentMCPEditor()")
        #expect(Self.squeezed(present).hasPrefix("guard!hasOpened,mcpEditor==nilelse{return}"), "presentMCPEditor must start with the hasOpened and mcpEditor guard")
        #expect(Self.has(present, "workspace.registry.projectsInDisplayOrder"))
        #expect(Self.has(present, "model.mcpEditorSeed("))
        #expect(Self.has(present, "catalog: currentCatalogStatus"))
        #expect(Self.has(present, "mcpEditor = MCPEditorRoute("))

        let commit = try #require(S.bracedBody(after: "func commitMCPEdit(", in: sheet)?.body, "the sheet has no commitMCPEdit(_:choices:for:)")
        #expect(Self.has(commit, "model.commitMCPEdit("))
        #expect(Self.has(commit, "workspace.registry.projectsInDisplayOrder"))
        #expect(Self.has(commit, "workstreamID: effectiveSelection"))
        #expect(Self.has(commit, "catalog: currentCatalogStatus"))
        #expect(Self.squeezed(commit).contains("ifrefusal==nil{openError=nil}"), "openError must be cleared only for an accepted commit")
        #expect(Self.squeezed(commit).components(separatedBy: "openError=nil").count - 1 == 1, "commitMCPEdit clears openError in one place only")

        let route = try #require(S.bracedBody(after: "struct MCPEditorRoute", in: sheet)?.body, "the sheet has no MCPEditorRoute")
        #expect(Self.has(route, "let id = UUID()"))
    }

    // MARK: - S21 the picker edits a copy and persists nothing

    /// **S21 (MCP modal plan N4-N8, N20; P2, P3, P5, P8).** The picker in
    /// `UI/NewPaneMCPServersSheet.swift` edits its own `@State` copy seeded
    /// from the route's seed, and binds the shared checklist to that copy.
    /// Cancel only dismisses (Esc); Done (Return) hands the copy to
    /// `onDone` and dismisses only when it was accepted, else shows the
    /// refusal and stays open (the refusal branch has no `dismiss()`,
    /// review finding 9); Done is disabled while a refusal is showing, and
    /// the refusal is drawn through `NewPaneSheetModel.pickerRefusalLine`,
    /// which skips the catalog message the checklist already draws (review
    /// finding 3). The picker persists nothing, opens no pane, presents no
    /// sheet, offers no Reload, and uses no `List(selection:)`.
    ///
    /// Production edit that makes this fail: bind the checklist to the
    /// parent's draft, seed the copy from anything but the seed, save on
    /// Cancel, dismiss before or regardless of `onDone`'s answer (for
    /// example `doneRefusal = refusal; dismiss()` in the refusal branch),
    /// drop `.disabled(blockingMessage != nil)` from Done, stop drawing the
    /// refusal or draw `blockingMessage ?? doneRefusal` directly (the
    /// catalog message shows twice), persist or open a pane from the
    /// picker, or present a sheet from it.
    @Test func mcpPickerEditsACopyAndPersistsNothing() throws {
        let picker = try Self.picker()
        #expect(Self.has(picker, "@State private var draft: SessionMCPSelectionDraft"))
        #expect(Self.has(picker, "_draft = State(initialValue: seed.draft)"))
        #expect(Self.has(picker, "_choices = State(initialValue: seed.choices)"))
        let pickerBody = try #require(S.bracedBody(after: "var body: some View", in: picker)?.body, "the picker body could not be isolated")
        let checklist = try #require(
            S.balancedArguments(of: "SessionMCPServerChecklist(", in: pickerBody).first,
            "the picker body does not render SessionMCPServerChecklist"
        )
        #expect(Self.squeezed(checklist).hasPrefix("choices:choices,draft:$draft,catalogUnavailable:"))

        let cancel = try #require(S.bracedBody(after: "Button(\"Cancel\")", in: pickerBody)?.body, "the picker has no Cancel button")
        #expect(Self.squeezed(cancel) == "dismiss()")
        let cancelChain = try #require(Self.modifiers(after: "Button(\"Cancel\")", in: pickerBody))
        #expect(cancelChain.contains(".keyboardShortcut(.cancelAction)"))

        let done = try #require(S.bracedBody(after: "Button(\"Done\")", in: pickerBody)?.body, "the picker has no Done button")
        let call = Self.squeezedOffset(of: "onDone(draft, choices)", in: done)
        let dismissal = Self.squeezedOffset(of: "dismiss()", in: done)
        #expect(call != nil)
        #expect(dismissal != nil)
        if let call, let dismissal {
            #expect(call < dismissal, "Done must dismiss only after onDone has answered")
        }
        #expect(Self.squeezed(done).contains("else{dismiss()}"), "Done must dismiss only when onDone accepted the copy")
        #expect(Self.has(done, "doneRefusal = refusal"))
        let refusalBranch = try #require(
            S.bracedBody(after: "if let refusal = onDone(draft, choices)", in: done)?.body,
            "Done has no `if let refusal = onDone(draft, choices)` branch"
        )
        try #require(Self.has(refusalBranch, "doneRefusal = refusal"), "positive control: the isolated branch is the refusal branch")
        #expect(!Self.has(refusalBranch, "dismiss()"), "Done must not dismiss when onDone refused the copy")
        let doneChain = try #require(Self.modifiers(after: "Button(\"Done\")", in: pickerBody))
        #expect(doneChain.contains(".keyboardShortcut(.defaultAction)"))
        #expect(doneChain.contains(".disabled(blockingMessage!=nil)"))
        #expect(
            Self.has(
                pickerBody,
                "if let message = NewPaneSheetModel.pickerRefusalLine(blockingMessage: blockingMessage, doneRefusal: doneRefusal, catalogUnavailable: catalogUnavailable) { Text(message)"
            ),
            "the picker must draw the refusal through pickerRefusalLine"
        )
        #expect(!Self.has(pickerBody, "blockingMessage ?? doneRefusal"), "the picker must not draw blockingMessage ?? doneRefusal directly")

        for token in [
            "applySessionMCPSelection", "openPaneFromWorkstreamChooser", "openAPIChatFromWorkstreamChooser",
            "openPane(", ".sheet(", "Reload MCP Servers", "List(selection:",
        ] {
            #expect(!picker.contains(token), "the MCP picker must not contain \(token)")
        }
    }

    // MARK: - S22 and S23 carrying the chosen servers over (Amendment 1)

    /// Whether every needle occurs in `text` (both squeezed) and their
    /// first occurrences are in the given order.
    private static func inOrder(_ needles: [String], in text: String) -> Bool {
        let offsets = needles.map { squeezedOffset(of: $0, in: text) }
        let found = offsets.compactMap { $0 }
        guard found.count == needles.count else { return false }
        return zip(found, found.dropFirst()).allSatisfy { $0 < $1 }
    }

    /// Self-test for `inOrder`: it rejects a missing needle and a reversed
    /// pair, so the S23 order clauses cannot pass on text they did not
    /// find. Fails only if `inOrder` is broken.
    @Test func inOrderMatcherRejectsMissingAndReversedNeedles() {
        let sample = "model.select(projectID: id)\nresetMCPDraft()\nsettleChosenServers(prompting: true)"
        #expect(Self.inOrder(["model.select(", "resetMCPDraft()", "settleChosenServers(prompting: true)"], in: sample))
        #expect(!Self.inOrder(["settleChosenServers(prompting: true)", "resetMCPDraft()"], in: sample))
        #expect(!Self.inOrder(["resetMCPDraft()", "settleChosenServers(prompting: false)"], in: sample))
    }

    /// **S22 `carryPromptPresentedFromTheSheetRoot` (Amendment 1 C1-C6,
    /// C34, C35, A10).** The New Pane sheet asks with one
    /// `.confirmationDialog` at its root, driven by
    /// `@State private var carryPrompt: MCPCarryPrompt?` (a fresh `id`, the
    /// target context, and the text computed when raised) with
    /// `presenting: carryPrompt` and a visible title. Its actions answer
    /// the closure's `prompt`: Keep Servers is the default (Return), Start
    /// with None is destructive, Cancel has the cancel role (Esc); the old
    /// "Carry Over" and "Discard" labels are gone (review finding 14). An
    /// answer clears
    /// only its own prompt and resolves with fresh reads (registry,
    /// workstream, catalog, the target's choices and inherited draft),
    /// never the body pass's captured `projects` or `catalog`. The notice
    /// is drawn in the body as a secondary caption limited to two lines
    /// with its full text as the tooltip.
    ///
    /// Production edit that makes this fail: present with `.alert` or a
    /// second `.sheet`, hide the title, drop the default shortcut or a
    /// role, keep the `Button("Carry Over")` or `Button("Discard", ...)`
    /// labels, act on `carryPrompt` instead of the closure's `prompt`, clear
    /// a newer prompt (`carryPrompt = nil` unconditionally), answer with
    /// the body's `projects` or `catalog`, or draw the notice without
    /// `.lineLimit(2)` or `.help(notice)`.
    @Test func carryPromptPresentedFromTheSheetRoot() throws {
        let sheet = try Self.sheet()
        let body = try Self.sheetBody(sheet)
        #expect(Self.has(sheet, "@State private var carryPrompt: MCPCarryPrompt?"))
        let promptType = try #require(S.bracedBody(after: "struct MCPCarryPrompt", in: sheet)?.body, "the sheet has no MCPCarryPrompt")
        #expect(Self.has(promptType, "let id = UUID()"))
        #expect(Self.has(promptType, "let target: NewPaneMCPDraftContext"))
        #expect(Self.has(promptType, "let title: String"))
        #expect(Self.has(promptType, "let message: String"))

        #expect(S.tokenOffsets(".confirmationDialog(", in: sheet).count == 1, "the New Pane sheet must present exactly one dialog")
        #expect(!sheet.contains(".alert("), "the New Pane sheet must not present an alert")
        #expect(S.tokenOffsets(".sheet(", in: sheet).count == 1, "the New Pane sheet must still present exactly one sheet")

        let dialogArguments = try #require(
            S.balancedArguments(of: ".confirmationDialog(", in: body).first,
            "the body does not present a .confirmationDialog"
        )
        let arguments = Self.squeezed(dialogArguments)
        #expect(arguments.hasPrefix("carryPrompt?.title??\"\""))
        #expect(arguments.contains("isPresented:Binding(get:{carryPrompt!=nil},set:{if!$0{carryPrompt=nil}})"))
        #expect(arguments.contains("titleVisibility:.visible"))
        #expect(arguments.contains("presenting:carryPrompt"))
        let actions = try #require(
            S.bracedBody(after: ".confirmationDialog(" + dialogArguments + ")", in: body)?.body,
            "the dialog has no actions closure"
        )
        try #require(Self.has(actions, "prompt in"), "positive control: the actions closure takes the presented prompt")
        #expect(Self.has(actions, #"Button("Keep Servers") { answerCarryPrompt(prompt, .carryOver) }"#))
        let keepChain = try #require(Self.modifiers(after: #"Button("Keep Servers")"#, in: actions), "the dialog has no Keep Servers action")
        #expect(keepChain.contains(".keyboardShortcut(.defaultAction)"))
        #expect(Self.has(actions, #"Button("Start with None", role: .destructive) { answerCarryPrompt(prompt, .discard) }"#))
        #expect(!sheet.contains("\"Carry Over\""), "the old Carry Over label must be gone")
        #expect(!sheet.contains("\"Discard\""), "the old Discard label must be gone")
        #expect(Self.has(actions, #"Button("Cancel", role: .cancel) { answerCarryPrompt(prompt, .cancel) }"#))
        #expect(S.tokenOffsets("carryPrompt", in: actions).isEmpty, "the actions must answer the closure's prompt, not read carryPrompt")
        #expect(Self.has(body, "message: { prompt in Text(prompt.message) }"))

        let answer = try #require(S.bracedBody(after: "func answerCarryPrompt(", in: sheet)?.body, "the sheet has no answerCarryPrompt(_:_:)")
        #expect(Self.squeezed(answer).hasPrefix("ifcarryPrompt?.id==prompt.id{carryPrompt=nil}"), "an answer must clear only its own prompt")
        #expect(Self.has(answer, "resolveChosenServers(answer, into: prompt.target)"))

        let resolve = try #require(S.bracedBody(after: "func resolveChosenServers(", in: sheet)?.body, "the sheet has no resolveChosenServers(_:into:)")
        try #require(Self.has(resolve, "model.answerCarryPrompt("), "positive control: resolveChosenServers answers through the model")
        #expect(Self.has(resolve, "workspace.chooserMCPServerChoices(projectID: target.projectID, workstreamID: target.workstreamID)"))
        #expect(Self.has(resolve, "workspace.chooserMCPInheritedDraft(projectID: target.projectID, workstreamID: target.workstreamID)"))
        #expect(Self.has(resolve, "projects: workspace.registry.projectsInDisplayOrder"))
        #expect(Self.has(resolve, "workstreamID: effectiveSelection"))
        #expect(Self.has(resolve, "catalog: currentCatalogStatus"))
        #expect(!Self.has(resolve, "projects: projects"))
        #expect(!Self.has(resolve, "catalog: catalog"))

        #expect(Self.has(body, "if let notice = model.carryNotice"))
        let noticeChain = try #require(Self.modifierChain(after: "Text(notice)", in: body), "the body does not draw Text(notice)")
        #expect(noticeChain.contains(".font(.caption)"))
        #expect(noticeChain.contains(".foregroundStyle(.secondary)"))
        #expect(noticeChain.contains(".lineLimit(2)"))
        #expect(noticeChain.contains(".help(notice)"))
    }

    /// **S23 `everyMoveSettlesTheChosenServers` (Amendment 1 C1, C7, C8,
    /// C11, C14, C16, C20-C24, C30, C31, C33, A7, A8, A9, A11).** Every
    /// move rebuilds the draft first and then settles the chosen servers
    /// through `settleChosenServers(prompting:)`: a row click or arrow key
    /// (`chooseProject`), the sheet's workstream picker
    /// (`userSelectWorkstream`) and Add Folder prompt; a filter edit that
    /// moves the selection, the programmatic reseed (which first withdraws
    /// a pending prompt) and a catalog status change never prompt. Settling
    /// never replaces a pending prompt unless prompting, reads fresh
    /// state, never asks while the picker is up, and does not raise a
    /// prompt that would keep nothing. `selectProject`, `selectWorkstream`
    /// and `resetMCPDraft` never settle (their callers do), nothing in the
    /// sheet discards directly, and no pane opens and no picker presents
    /// while a prompt is pending.
    ///
    /// Production edit that makes this fail: settle before the rebuild,
    /// prompt from a programmatic path (`prompting: true` in `applyFilter`,
    /// the reseed, the catalog handler or `reloadMCPServers()`), settle in
    /// the reseed closure outside `needsReseed`, keep a pending prompt on
    /// reseed, drop the `prompting || carryPrompt == nil` guard, the
    /// `mcpEditor == nil` guard or the `keepsNothing` check, let
    /// `selectProject` settle (Add Folder and the reseed would settle
    /// twice), or drop the `carryPrompt == nil` guard from `openSelected()`,
    /// `canOpen(projects:)` or `presentMCPEditor()`.
    @Test func everyMoveSettlesTheChosenServers() throws {
        let sheet = try Self.sheet()
        let body = try Self.sheetBody(sheet)

        let chooseProject = try #require(S.bracedBody(after: "func chooseProject(", in: sheet)?.body, "the sheet has no chooseProject(_:)")
        try #require(chooseProject.contains("model.select("), "positive control: chooseProject was isolated")
        #expect(Self.inOrder(["model.select(", "resetMCPDraft()", "settleChosenServers(prompting: true)"], in: chooseProject))

        let applyFilter = try #require(S.bracedBody(after: "func applyFilter(", in: sheet)?.body, "the sheet has no applyFilter(_:)")
        let moved = try #require(S.bracedBody(after: "if model.setFilterText(", in: applyFilter)?.body, "applyFilter has no if model.setFilterText( block")
        #expect(Self.inOrder(["resetMCPDraft()", "settleChosenServers(prompting: false)"], in: moved))
        #expect(S.tokenOffsets("settleChosenServers(", in: applyFilter).count == 1, "applyFilter settles only when the selection moved")

        let addFolder = try #require(S.bracedBody(after: "func addFolder()", in: sheet)?.body, "the addFolder body could not be isolated")
        let registeredStart = try #require(addFolder.range(of: "case .registered(let record):"))
        let afterRegistered = addFolder[registeredStart.upperBound...]
        let registeredEnd = try #require(afterRegistered.range(of: "case .addFailed"))
        let registered = String(afterRegistered[..<registeredEnd.lowerBound])
        try #require(registered.contains("workspace.registry.refreshBranch(for: record.id)"), "positive control: the registered arm was isolated")
        #expect(Self.inOrder(["selectProject(selectedProjectID: record.id)", "settleChosenServers(prompting: true)"], in: registered))

        let picker = try #require(S.bracedBody(after: "var workstreamPicker", in: sheet)?.body, "the sheet has no workstreamPicker")
        try #require(picker.contains("WorkstreamPicker("), "positive control: the workstream picker was isolated")
        #expect(Self.has(picker, "set: { userSelectWorkstream($0) }"))
        let userSelect = try #require(S.bracedBody(after: "func userSelectWorkstream(", in: sheet)?.body, "the sheet has no userSelectWorkstream(_:)")
        #expect(Self.squeezed(userSelect) == "selectWorkstream(workstreamID)settleChosenServers(prompting:true)")

        let reseed = try #require(
            Self.trailingClosure(of: ".onChange(", arguments: "of: effectiveSelection", in: body),
            "the body has no .onChange(of: effectiveSelection) handler"
        )
        let gated = try #require(S.bracedBody(after: "if model.needsReseed(for: selection)", in: reseed)?.body, "the reseed closure has no needsReseed block")
        #expect(Self.squeezed(gated) == "carryPrompt=nilselectWorkstream(selection)settleChosenServers(prompting:false)")
        #expect(S.tokenOffsets("settleChosenServers(", in: reseed).count == 1, "the reseed settles only inside the needsReseed block")

        let catalogClosure = try #require(
            Self.trailingClosure(of: ".onChange(", arguments: "of: catalog", in: body),
            "the body has no .onChange(of: catalog) handler"
        )
        #expect(Self.inOrder(["resetMCPDraft()", "settleChosenServers(prompting: false)"], in: catalogClosure))

        let settle = try #require(S.bracedBody(after: "func settleChosenServers(", in: sheet)?.body, "the sheet has no settleChosenServers(prompting:)")
        let squeezedSettle = Self.squeezed(settle)
        #expect(squeezedSettle.hasPrefix("guardprompting||carryPrompt==nilelse{return}"), "settling must not replace a pending prompt unless prompting")
        #expect(squeezedSettle.contains("letprojects=workspace.registry.projectsInDisplayOrder"))
        #expect(squeezedSettle.contains("model.carryDecision(projects:projects,workstreamID:effectiveSelection,prompting:prompting)"))
        #expect(squeezedSettle.contains("guardmcpEditor==nil"))
        #expect(squeezedSettle.contains("preview.keepsNothing"))
        #expect(squeezedSettle.contains("model.restorableProjectName("))
        #expect(squeezedSettle.contains("carryPrompt=MCPCarryPrompt("))

        for name in ["func selectProject(", "func selectWorkstream(", "func resetMCPDraft()"] {
            let function = try #require(S.bracedBody(after: name, in: sheet)?.body, "the sheet has no \(name)")
            try #require(function.contains("model.") || function.contains("selectProject("), "positive control: the function body was isolated")
            #expect(!function.contains("settleChosenServers"), "\(name) must not settle")
        }
        #expect(!sheet.contains("discardChosenServers"))
        #expect(Self.squeezed(sheet).components(separatedBy: "prompting:true").count - 1 == 3, "only the three user moves prompt")

        let selected = try #require(S.bracedBody(after: "func openSelected()", in: sheet)?.body, "the sheet has no openSelected()")
        #expect(Self.squeezed(selected).hasPrefix("guard!hasOpenedelse{return}guardcarryPrompt==nilelse{return}"))
        let canOpen = try #require(S.bracedBody(after: "func canOpen(projects:", in: sheet)?.body, "the sheet has no canOpen(projects:)")
        #expect(Self.has(canOpen, "carryPrompt == nil"))
        let present = try #require(S.bracedBody(after: "func presentMCPEditor()", in: sheet)?.body, "the sheet has no presentMCPEditor()")
        #expect(Self.squeezed(present).hasPrefix("guard!hasOpened,mcpEditor==nilelse{return}guardcarryPrompt==nilelse{return}"))
    }
}
