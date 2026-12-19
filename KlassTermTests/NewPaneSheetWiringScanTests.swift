import Foundation
import Testing

/// Source scans pinning how the New Pane sheet (`UI/ProjectChooserSheet.swift`)
/// is wired: one "New Pane" sheet for both entry points, a fixed-frame
/// sheet with no outer scroller (the project list scrolls on its own, the
/// footer is last), one Type control, a selectable project list that
/// scrolls only on programmatic selection, an always-present MCP section
/// that is fixed-height only while the catalog has servers to offer, and
/// every Open going through the guarded chooser verbs. Rendered behaviour (layout, keyboard, VoiceOver) has no automated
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

    /// The two arms of the MCP content's `switch layout`: the text after
    /// `case .compact(` and after `case .fixedHeight:`, each up to the other
    /// label or the end of the switch, in whichever order they appear. Nil
    /// when there is no such switch or either label is missing.
    static func layoutCases(in content: String) -> (compact: String, fixed: String)? {
        guard let cases = S.bracedBody(after: "switch layout", in: content)?.body,
              let compact = cases.range(of: "case .compact("),
              let fixed = cases.range(of: "case .fixedHeight:")
        else { return nil }
        if compact.lowerBound < fixed.lowerBound {
            return (String(cases[compact.upperBound..<fixed.lowerBound]), String(cases[fixed.upperBound...]))
        }
        return (String(cases[compact.upperBound...]), String(cases[fixed.upperBound..<compact.lowerBound]))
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

    // MARK: - S2 no Form, no outer scroller, footer last

    /// **S2 (Amendment 3, finding 13, safety property S13; rows R44,
    /// R45).** The sheet is a fixed-frame stack with no outer scroll
    /// container: no `Form` (a grouped Form on macOS is its own scroll view,
    /// which takes the wheel from the project list nested in it) and no
    /// `ScrollView` in the body, the Project section or the MCP section, so
    /// the project list is the only scroller between the title and the
    /// footer. The sections run workstream, project, MCP, then the divider
    /// and the footer.
    ///
    /// The two patterns are checked against samples first, so a pattern
    /// that matches nothing cannot pass the absence clauses vacuously.
    ///
    /// The project list is also the only greedy child (finding 15): the
    /// body holds exactly two `maxHeight: .infinity` frames, the Project
    /// group's and the content stack's, none of them before the Project
    /// section (so no top field competes with the list for height), and
    /// the MCP section holds none. Ownership is pinned too (finding 18),
    /// since a moved frame keeps the count at two: the Project group, which
    /// closes right after its `projectSection(projects: projects)` call,
    /// carries one, and the `mcpSection(projects: projects)` call's own
    /// modifier chain carries none.
    ///
    /// Production edit that makes this fail: wrap the content in a `Form`
    /// or `ScrollView`, move the footer above the sections, give a second
    /// child `maxHeight: .infinity` (the MCP section, a top field, or the
    /// `mcpSection(projects: projects)` call), drop one of the two existing
    /// greedy frames, or move the Project group's
    /// `.frame(maxHeight: .infinity, alignment: .top)` onto the
    /// `mcpSection(projects: projects)` call.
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
        let mcp = try #require(S.bracedBody(after: "func mcpSection(", in: sheet)?.body, "the mcpSection body could not be isolated")
        try #require(mcp.contains("DisclosureGroup("), "positive control: the mcpSection body renders the disclosure")
        #expect(body.range(of: scrollPattern, options: .regularExpression) == nil, "the sheet body must not use a ScrollView")
        #expect(section.range(of: scrollPattern, options: .regularExpression) == nil, "the Project section must not use a ScrollView")
        #expect(mcp.range(of: scrollPattern, options: .regularExpression) == nil, "the MCP section must not use a ScrollView")

        let offsets = [
            Self.squeezedOffset(of: "workstreamPicker", in: body),
            Self.squeezedOffset(of: "projectSection(projects: projects)", in: body),
            Self.squeezedOffset(of: "mcpSection(projects: projects)", in: body),
            Self.squeezedOffset(of: "Divider()", in: body),
            Self.squeezedOffset(of: #"Button("Cancel")"#, in: body),
        ]
        let found = offsets.compactMap { $0 }
        #expect(found.count == 5, "the body must render the picker, both sections, the divider and Cancel")
        #expect(zip(found, found.dropFirst()).allSatisfy { $0 < $1 }, "the order must be picker, project, MCP, divider, footer")

        let greedy = "maxHeight:.infinity"
        #expect(!Self.squeezed(mcp).contains(greedy), "the MCP section must not be greedy")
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
        let mcpChain = try #require(Self.modifierChain(after: "mcpSection(projects: projects)", in: body), "the body does not call mcpSection(projects:)")
        #expect(!mcpChain.contains(greedy), "the mcpSection call's own modifiers must not be greedy")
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

    // MARK: - S7 MCP section

    /// Guards the modifier-chain matcher itself, not production: it returns
    /// every chained modifier (arguments and trailing closures included),
    /// stops at the `}` closing the enclosing block so the parent's
    /// modifiers are not counted, is empty when nothing is chained, and nil
    /// when the call is absent. Without this, S2's and S18's chain clauses
    /// could pass on a matcher that returns nothing. Fails only if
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

    /// **S7 (safety properties S8 as rewritten by Amendment 3, and S10).**
    /// The MCP section is always in the layout, and its disclosure label
    /// holds no button or toggle; its only action is the disclosure toggle
    /// itself (finding 17, pinned by S17). Its content switches on `layout`
    /// (Amendment 3, finding 14, rows R19, R54): the `.fixedHeight` case
    /// holds the checklist, the Reset row and the fixed frame, which wraps
    /// the whole `mcpSectionState` switch, not one branch; the `.compact`
    /// case shows only its message, with no button, no checklist and no
    /// fixed height. The section starts expanded (Amendment 2, finding 8).
    ///
    /// Production edit that makes this fail: wrap `mcpSection(projects:)`
    /// in an `if`, put the `.frame(height: Self.mcpContentHeight, ...)` on
    /// one state branch only, move "Reset to Inherited" into `label:`, start
    /// the section collapsed (`@State private var isMCPExpanded = false`),
    /// keep one fixed-height layout with no `switch layout`, or render the
    /// checklist, a button or the fixed height in the compact case.
    @Test func mcpSectionAlwaysRenderedFixedHeightNothingActionableInLabel() throws {
        let sheet = try Self.sheet()
        #expect(sheet.contains("func mcpSection("))
        let squeezedSheet = Self.squeezed(sheet)
        #expect(
            squeezedSheet.contains("@StateprivatevarisMCPExpanded=true")
                || squeezedSheet.contains("@StateprivatevarisMCPExpanded:Bool=true"),
            "the MCP section must start expanded"
        )
        let section = try #require(S.bracedBody(after: "func mcpSection(", in: sheet)?.body, "the mcpSection body could not be isolated")
        #expect(Self.has(section, "DisclosureGroup(isExpanded: $isMCPExpanded)"))
        let content = try #require(S.bracedBody(after: "DisclosureGroup(", in: section), "the disclosure content could not be isolated")
        try #require(content.body.contains("SessionMCPServerChecklist("), "positive control: the content block renders the checklist")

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

        let cases = try #require(Self.layoutCases(in: content.body), "the MCP content does not switch on layout with .compact and .fixedHeight cases")
        #expect(Self.has(cases.fixed, "SessionMCPServerChecklist("))
        #expect(Self.has(cases.fixed, "Button(\"Reset to Inherited\")"))
        #expect(Self.has(cases.fixed, ".frame(height: Self.mcpContentHeight, alignment: .topLeading)"))
        let states = try #require(S.bracedBody(after: "switch model.mcpSectionState(", in: cases.fixed)?.body, "the fixed case does not switch on mcpSectionState")
        try #require(states.contains("SessionMCPServerChecklist("), "positive control: the state switch holds the checklist")
        #expect(!states.contains("mcpContentHeight"), "the fixed height must wrap the whole state switch, not one branch")
        #expect(cases.compact.contains("Text(message)"), "positive control: the compact case shows its message")
        #expect(!cases.compact.contains("Button("))
        #expect(!cases.compact.contains("SessionMCPServerChecklist("))
        #expect(!cases.compact.contains("mcpContentHeight"))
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

    // MARK: - S15 Reload only while the section is enabled

    /// **S15 (Amendment 2, finding 6, row R48).** "Reload MCP Servers" is
    /// shown only while the MCP section is enabled, so after a stale-draft
    /// refusal a switch to Terminal or API Chat hides it instead of leaving
    /// a button that discards the kept draft. The condition is the header
    /// of the brace block that directly encloses the button: the text
    /// between the previous `{` or `}` and that block's `{`, after its `if`.
    /// Reload sits in the `.fixedHeight` layout case only (Amendment 3,
    /// finding 14): the compact layout offers no action.
    ///
    /// Production edit that makes this fail: show Reload on
    /// `canReloadMCPServers` alone (`if canReloadMCPServers {`), or render
    /// Reload in the compact layout.
    @Test func reloadShownOnlyWhileTheSectionIsEnabled() throws {
        let sheet = try Self.sheet()
        let section = try #require(S.bracedBody(after: "func mcpSection(", in: sheet)?.body, "the mcpSection body could not be isolated")
        let content = try #require(S.bracedBody(after: "DisclosureGroup(", in: section), "the disclosure content could not be isolated")
        try #require(content.body.contains("SessionMCPServerChecklist("), "positive control: the content block renders the checklist")

        let reload = try #require(content.body.range(of: "Button(\"Reload MCP Servers\")"), "the MCP section has no Reload MCP Servers button")
        let before = content.body[..<reload.lowerBound]
        let brace = try #require(before.lastIndex(of: "{"), "the Reload button is not inside a brace block")
        let header = before[..<brace]
        let headerStart = header.lastIndex { $0 == "{" || $0 == "}" }.map { header.index(after: $0) } ?? header.startIndex
        let segment = String(header[headerStart...])
        let keyword = try #require(segment.range(of: #"\bif\b"#, options: .regularExpression), "the Reload button's enclosing block is not an if")
        let condition = Self.squeezed(String(segment[keyword.upperBound...]))
        #expect(condition.contains("canReloadMCPServers"), "positive control: the isolated condition is the Reload condition")
        #expect(
            condition.contains("mcpSectionState(") && condition.contains("==.enabled"),
            "Reload must also require the MCP section to be enabled"
        )

        let cases = try #require(Self.layoutCases(in: content.body), "the MCP content does not switch on layout with .compact and .fixedHeight cases")
        #expect(cases.fixed.contains("Button(\"Reload MCP Servers\")"), "Reload must sit in the fixed-height case")
        #expect(!cases.compact.contains("Reload MCP Servers"), "the compact case must not offer Reload")
    }

    // MARK: - S16 MCP layout follows the catalog

    /// **S16 (Amendment 3, finding 14, rows R50, R51, R52, R54; safety
    /// property S8 as rewritten).** The MCP layout is chosen from the pane
    /// type and the catalog only: `mcpSection` builds it with
    /// `NewPaneSheetModel.mcpLayout(` fed by
    /// `workspace.chooserMCPCatalogHasChoices()`, and nothing selection-
    /// dependent (`model.mcpChoices`, `model.selection`, `currentProject`)
    /// reaches that call, so no project click changes the section's height.
    /// When the catalog crosses between empty and non-empty, or into or out
    /// of failure, the body's `.onChange` rebuilds the draft. The empty
    /// message names Settings' "MCP Servers" tab, which must exist.
    ///
    /// Production edit that makes this fail: base the layout on
    /// `model.mcpChoices.isEmpty` or any selection input, keep one fixed
    /// layout with no `mcpLayout` call, or delete the
    /// `.onChange(of: catalogHasChoices) { _, _ in resetMCPDraft() }`.
    @Test func mcpLayoutFollowsTheCatalogNotTheSelection() throws {
        let settings = try Self.strippedSource("UI/SettingsView.swift")
        try #require(settings.contains("struct SettingsView"), "positive control: the Settings source was not read")
        #expect(Self.has(settings, #"Label("MCP Servers""#))

        let sheet = try Self.sheet()
        let body = try Self.sheetBody(sheet)
        let onChangeArguments = S.balancedArguments(of: ".onChange(", in: body)
        try #require(onChangeArguments.contains { Self.squeezed($0) == "of:effectiveSelection" }, "positive control: the body's .onChange calls were found")
        let catalogArgument = onChangeArguments.first { arguments in
            let squeezedArguments = Self.squeezed(arguments)
            return squeezedArguments.contains("catalogHasChoices") || squeezedArguments.contains("chooserMCPCatalogHasChoices")
        }
        #expect(catalogArgument != nil, "the body has no .onChange keyed on the catalog having choices")
        if let catalogArgument {
            if !Self.squeezed(catalogArgument).contains("chooserMCPCatalogHasChoices") {
                #expect(Self.has(body, "let catalogHasChoices = workspace.chooserMCPCatalogHasChoices()"))
            }
            let closure = Self.trailingClosure(of: ".onChange(", arguments: catalogArgument, in: body)
            #expect(closure?.contains("resetMCPDraft()") == true, "the catalog .onChange must rebuild the draft")
        }

        let section = try #require(S.bracedBody(after: "func mcpSection(", in: sheet)?.body, "the mcpSection body could not be isolated")
        try #require(section.contains("DisclosureGroup("), "positive control: the mcpSection body renders the disclosure")
        #expect(Self.has(section, "let layout = NewPaneSheetModel.mcpLayout("))
        let layoutCalls = S.balancedArguments(of: "NewPaneSheetModel.mcpLayout(", in: section).map(Self.squeezed)
        #expect(layoutCalls.count == 1, "mcpSection must call NewPaneSheetModel.mcpLayout exactly once")
        let layoutArguments = try #require(layoutCalls.first, "mcpSection does not call NewPaneSheetModel.mcpLayout")
        #expect(layoutArguments.contains("catalogHasChoices:workspace.chooserMCPCatalogHasChoices()"))
        #expect(!layoutArguments.contains("model.mcpChoices"))
        #expect(!layoutArguments.contains("model.selection"))
        #expect(!layoutArguments.contains("currentProject"))
    }

    // MARK: - S17 the whole disclosure label toggles the MCP section

    /// **S17 (finding 17).** Clicking anywhere on the "MCP Servers" label
    /// row, not only the chevron, opens and closes the section. The label
    /// widens to the full row, takes that row as its hit area, then toggles
    /// `isMCPExpanded` on tap, in that order (a `contentShape` before the
    /// widening frame, or a tap gesture before either, leaves the hit area
    /// the text's own width). It stays a plain gesture, not a `Button` or
    /// `Toggle`, which S7 forbids in the label. Expected spelling:
    ///
    ///     } label: {
    ///         Text("MCP Servers")
    ///             .font(.headline)
    ///             .frame(maxWidth: .infinity, alignment: .leading)
    ///             .contentShape(Rectangle())
    ///             .onTapGesture { isMCPExpanded.toggle() }
    ///     }
    ///
    /// Production edit that makes this fail: leave the label as
    /// `Text("MCP Servers").font(.headline)`, drop the `.onTapGesture` or
    /// its `isMCPExpanded.toggle()`, drop `.contentShape(` or the
    /// `maxWidth: .infinity` frame, or put them in the wrong order.
    @Test func mcpDisclosureLabelTogglesOnTap() throws {
        let sheet = try Self.sheet()
        let section = try #require(S.bracedBody(after: "func mcpSection(", in: sheet)?.body, "the mcpSection body could not be isolated")
        let content = try #require(S.bracedBody(after: "DisclosureGroup(", in: section), "the disclosure content could not be isolated")
        try #require(content.body.contains("SessionMCPServerChecklist("), "positive control: the content block renders the checklist")
        let label = try #require(S.bracedBody(after: "label:", in: content.remainder)?.body, "the disclosure label could not be isolated")
        try #require(Self.has(label, #"Text("MCP Servers")"#), "positive control: the label block shows the section title")

        let tap = S.bracedBody(after: ".onTapGesture", in: label)?.body
        #expect(tap != nil, "the label has no .onTapGesture")
        #expect(tap.map { Self.has($0, "isMCPExpanded.toggle()") } == true, "the label's tap must toggle isMCPExpanded")
        #expect(Self.has(label, ".contentShape("))
        #expect(Self.has(label, "maxWidth: .infinity"))
        let width = Self.squeezedOffset(of: "maxWidth: .infinity", in: label)
        let shape = Self.squeezedOffset(of: ".contentShape(", in: label)
        let gesture = Self.squeezedOffset(of: ".onTapGesture", in: label)
        if let width, let shape, let gesture {
            #expect(width < shape && shape < gesture, "the order must be the full-width frame, the content shape, then the tap gesture")
        }
        #expect(!label.contains("Button("))
        #expect(!label.contains("Toggle("))
    }

    // MARK: - S18 the MCP section takes only its ideal height

    /// **S18 (finding 13 reopened, safety property S13).** The
    /// `DisclosureGroup` that `mcpSection` returns is fixed to its ideal
    /// height, so it never takes flexible height from the content stack
    /// (empty space above and below "MCP Servers") and the project list
    /// stays the only child that grows. The modifier goes on the
    /// disclosure itself, right after its `label:` block, so every caller
    /// gets it. Expected spelling:
    ///
    ///     } label: {
    ///         ...
    ///     }
    ///     .fixedSize(horizontal: false, vertical: true)
    ///
    /// Production edit that makes this fail: leave the disclosure without
    /// `.fixedSize(horizontal: false, vertical: true)`, fix it horizontally
    /// too (`.fixedSize()`), or move the modifier into the label block.
    @Test func mcpSectionTakesOnlyItsIdealHeight() throws {
        let sheet = try Self.sheet()
        let section = try #require(S.bracedBody(after: "func mcpSection(", in: sheet)?.body, "the mcpSection body could not be isolated")
        let content = try #require(S.bracedBody(after: "DisclosureGroup(", in: section), "the disclosure content could not be isolated")
        try #require(content.body.contains("SessionMCPServerChecklist("), "positive control: the content block renders the checklist")
        let label = try #require(S.bracedBody(after: "label:", in: content.remainder), "the disclosure label could not be isolated")
        try #require(Self.has(label.body, #"Text("MCP Servers")"#), "positive control: the label block shows the section title")

        let chain = try #require(Self.modifierChain(after: "label:", in: label.remainder), "the label: keyword was not found after removing the label block")
        #expect(chain.contains(".fixedSize(horizontal:false,vertical:true)"), "the disclosure must carry .fixedSize(horizontal: false, vertical: true)")
    }
}
