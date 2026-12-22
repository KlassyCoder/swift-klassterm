import Foundation
import Testing
@testable import KlassTerm

/// Project Settings Modal, batch B5: the rendering-only halves of rows P26,
/// P28, P29, P31, P32, P33 and P34 (plan section 3; Amendment 1 changes
/// none of them), plus the view halves of plan step 12 that no model test
/// can see. Read as comment-stripped source text
/// (`LaunchWiringSourceScanTests.strippingComments`), because
/// `KlassTermTests` cannot evaluate a SwiftUI `body` and `KlassTermUITests`
/// is skipped on the build host.
///
/// **Observable boundary: the source text.** A green says the tokens are
/// where they must be and absent where they must not be. It does not say
/// the sheet fits, that Esc reaches Done, or that `@AppStorage` switches an
/// already-open Settings window to MCP Servers (manual rows M1-M4).
///
/// **Every scan here cannot scan nothing.** Each one (a) requires its file
/// to exist and its anchor region to be non-empty, and (b) runs its matcher
/// first against a known-good and a known-bad literal fixture, so a matcher
/// that matches nothing, or everything, fails before the real file is read.
///
/// **RED by design at the test-first commit:** `UI/ProjectSettingsView.swift`
/// does not exist (every modal scan fails its file `#require`);
/// `EnvironmentSettingsView` still has the scope picker and adds through
/// `effectiveScope`; `DisplayProfileSettingsView` still renders one picker
/// per project; `SettingsView` has no `@AppStorage` tab selection;
/// `KlassTermApp` builds no `ProjectSettingsServices`. The matcher
/// self-tests are green by construction: they test the scans, not the app.
///
/// Amendment 2, B6 rewrites the footer scan for N4/N7 and SP17. Its red
/// is the absent pending-name conditional/Discard button. The new literal
/// footer matcher self-test is green by construction.
@Suite("Project Settings modal source scans (B5)")
struct ProjectSettingsSourceScanTests {
    private typealias M = AIProviderSettingsSourceScanTests
    private typealias W = ProjectsWindowScanTests

    static let modalPath = "UI/ProjectSettingsView.swift"
    static let projectsWindowPath = "UI/ProjectsWindowView.swift"
    static let settingsPath = "UI/SettingsView.swift"
    static let environmentPath = "UI/EnvironmentSettingsView.swift"
    static let displayPath = "UI/DisplayProfileSettingsView.swift"
    static let appPath = "KlassTermApp.swift"

    static let controlTokens = ["TextField(", "SecureField(", "Toggle(", "Picker(", "Button("]
    static let appStorageAnchor = "@AppStorage(SettingsTab.storageKey)"
    static let openProjects = "openWindow(id: \"projects\")"
    static let displayCaption = "A project's own profile is set in its Project Settings, in the Projects window."

    // MARK: - Source access

    private static var klasstermDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KlassTermTests/
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("KlassTerm", isDirectory: true)
    }

    /// The comment-stripped source. A missing file is a named `#require`
    /// failure (the test-first red for the modal), and an empty one is a
    /// vacuity failure.
    private static func requiredSource(_ relativePath: String) throws -> String {
        let url = klasstermDirectory.appendingPathComponent(relativePath)
        try #require(FileManager.default.fileExists(atPath: url.path), "scan premise: the file does not exist under KlassTerm/")
        let stripped = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        try #require(!stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "scan premise: the scanned source file is empty")
        return stripped
    }

    /// Every `.swift` under `KlassTerm/UI/`, comment-stripped, keyed by
    /// its path relative to `KlassTerm/`.
    private static func uiSources() throws -> [String: String] {
        let ui = klasstermDirectory.appendingPathComponent("UI", isDirectory: true)
        let enumerator = try #require(
            FileManager.default.enumerator(at: ui, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not enumerate KlassTerm/UI/"
        )
        var scanned: [String: String] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = "UI/" + String(url.path.dropFirst(ui.path.count + 1))
            scanned[relative] = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        }
        try #require(scanned.count >= 20, "scan premise: the UI/ walk read only a few files")
        try #require(scanned[projectsWindowPath] != nil, "scan premise: the walk did not read ProjectsWindowView.swift")
        return scanned
    }

    // MARK: - Matchers (String.Index based; each is fixture-tested below)

    static func ranges(of needle: String, in source: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        var start = source.startIndex
        while let range = source.range(of: needle, range: start..<source.endIndex) {
            found.append(range)
            start = range.upperBound
        }
        return found
    }

    /// The text inside the parentheses opening at `open` (which must be a
    /// `(`), skipping string literals, or `nil` when unbalanced.
    static func parenthesised(at open: String.Index, in source: String) -> String? {
        guard open < source.endIndex, source[open] == "(" else { return nil }
        var depth = 0
        var index = open
        var inString = false
        while index < source.endIndex {
            let character = source[index]
            if inString {
                if character == "\\" {
                    index = source.index(after: index)
                    if index == source.endIndex { return nil }
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                depth -= 1
                if depth == 0 {
                    return String(source[source.index(after: open)..<index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// The argument text of every occurrence of `call` (which ends in `(`),
    /// with no identifier-boundary filter, so `button.disabled(` counts.
    static func arguments(ofEvery call: String, in source: String) -> [String] {
        ranges(of: call, in: source).compactMap { range in
            parenthesised(at: source.index(before: range.upperBound), in: source)
        }
    }

    /// The text from `start` to the start of the next control token after
    /// it: a control's own arguments, content and modifier chain.
    static func span(from start: String.Index, in source: String) -> String {
        let searchFrom = source.index(start, offsetBy: 1, limitedBy: source.endIndex) ?? source.endIndex
        let next = controlTokens
            .compactMap { source.range(of: $0, range: searchFrom..<source.endIndex)?.lowerBound }
            .min() ?? source.endIndex
        return String(source[start..<next])
    }

    /// The span of the control `control` (e.g. `TextField(`) that is the
    /// FIRST control after the visible label `label`, with no other `Text(`
    /// between them - a label adjacent to its own field. `nil` otherwise.
    static func controlAdjacent(toLabel label: String, control: String, in source: String) -> String? {
        guard let labelRange = source.range(of: label) else { return nil }
        let tail = labelRange.upperBound..<source.endIndex
        let next = controlTokens
            .compactMap { token in source.range(of: token, range: tail).map { (token, $0) } }
            .min { $0.1.lowerBound < $1.1.lowerBound }
        guard let next, next.0 == control else { return nil }
        let controlStart = next.1.lowerBound
        let between = source[labelRange.upperBound..<controlStart]
        guard !between.contains("Text(") else { return nil }
        return span(from: controlStart, in: source)
    }

    /// The name of the `var` declared by `@AppStorage(SettingsTab.storageKey)`
    /// (only access modifiers may sit between the attribute and `var`).
    static func appStorageVariable(in source: String) -> String? {
        guard let anchor = source.range(of: appStorageAnchor),
              let varRange = source.range(of: "var ", range: anchor.upperBound..<source.endIndex) else { return nil }
        let between = source[anchor.upperBound..<varRange.lowerBound]
        guard between.allSatisfy({ $0.isLetter || $0.isWhitespace }) else { return nil }
        let name = source[varRange.upperBound...].prefix { $0 == "_" || $0.isLetter || $0.isNumber }
        return name.isEmpty ? nil : String(name)
    }

    /// Whether `action` writes the MCP Servers tab to `variable` BEFORE it
    /// calls `openSettings()` (the write must precede the open, or Settings
    /// opens on its previous tab).
    static func writesTabThenOpensSettings(action: String, variable: String) -> Bool {
        guard let write = action.range(of: "\(variable) = SettingsTab.mcpServers.rawValue"),
              let open = action.range(of: "openSettings()") else { return false }
        return write.upperBound <= open.lowerBound
    }

    /// The action block of a `Button("<title>…")` in either ellipsis
    /// spelling, and the text after it.
    static func ellipsisButton(_ title: String, in source: String) -> (body: String, rest: String)? {
        for label in ["Button(\"\(title)\u{2026}\")", "Button(\"\(title)\\u{2026}\")"] {
            if let found = W.block(after: label, in: source) { return found }
        }
        return nil
    }

    static func ellipsisButtonRange(_ title: String, in source: String) -> Range<String.Index>? {
        source.range(of: "Button(\"\(title)\u{2026}\")") ?? source.range(of: "Button(\"\(title)\\u{2026}\")")
    }

    /// Whether `source` contains `workspace` in any letter case: catches
    /// `workspace`, `Workspace`, `PaneWorkspace`, `WORKSPACE`.
    static func containsWorkspaceInAnyCase(_ source: String) -> Bool {
        source.lowercased().contains("workspace")
    }

    /// Whether `index` lies inside the brace block of an exact
    /// `condition` (`if <flag> {`) that opens before it.
    static func isInside(_ index: String.Index, condition: String, in source: String) -> Bool {
        var searchEnd = index
        while let found = source.range(of: condition, options: .backwards, range: source.startIndex..<searchEnd) {
            var depth = 1
            var cursor = found.upperBound
            while cursor < index, depth > 0 {
                if source[cursor] == "{" { depth += 1 } else if source[cursor] == "}" { depth -= 1 }
                cursor = source.index(after: cursor)
            }
            if depth > 0 { return true }
            searchEnd = found.lowerBound
        }
        return false
    }

    /// The read-only flag expressions (`model.isGeneralReadOnly`, ...) a
    /// `.disabled(` argument reads.
    static func readOnlyFlags(in argument: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "[A-Za-z_][A-Za-z0-9_.]*ReadOnly\\b") else { return [] }
        let range = NSRange(argument.startIndex..<argument.endIndex, in: argument)
        return regex.matches(in: argument, range: range).compactMap { match in
            Range(match.range, in: argument).map { String(argument[$0]) }
        }
    }

    /// Row P31's rule: for every read-only flag F, the number of
    /// `.disabled(` arguments reading F equals the number of `.help(` calls
    /// inside an exact `if F {` block; and no `.help("")`. Returns one line
    /// per violation, and the per-flag disabled counts for premises.
    static func readOnlyHelpViolations(in source: String) -> (violations: [String], disabledByFlag: [String: Int]) {
        var disabledByFlag: [String: Int] = [:]
        for argument in arguments(ofEvery: ".disabled(", in: source) {
            for flag in Set(readOnlyFlags(in: argument)) {
                disabledByFlag[flag, default: 0] += 1
            }
        }
        var violations: [String] = []
        let helps = ranges(of: ".help(", in: source).map(\.lowerBound)
        for (flag, disabledCount) in disabledByFlag.sorted(by: { $0.key < $1.key }) {
            let condition = "if \(flag) {"
            let helpCount = helps.filter { isInside($0, condition: condition, in: source) }.count
            if helpCount != disabledCount {
                violations.append("\(flag): \(disabledCount) disabled, \(helpCount) conditional help")
            }
        }
        if source.contains(".help(\"\")") {
            violations.append("an empty .help(\"\") tooltip")
        }
        return (violations, disabledByFlag)
    }

    /// Row P28's rule on `EnvironmentSettingsView.swift`: Settings edits
    /// only global variables. One line per violation.
    static func environmentSettingsViolations(in source: String) -> [String] {
        var violations: [String] = []
        for removed in ["Picker(\"Scope\"", "clampedScope", "selectedProjectID", "effectiveScope", "scopePicker"] where source.contains(removed) {
            violations.append("still contains \(removed)")
        }
        let adds = arguments(ofEvery: "environment.add(", in: source)
        if adds.isEmpty { violations.append("no environment.add( call") }
        for add in adds where !add.contains("projectID: nil") {
            violations.append("an environment.add( does not pass projectID: nil")
        }
        guard let view = M.bracedBody(after: "struct EnvironmentSettingsView", in: source)?.body,
              !view.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            violations.append("no EnvironmentSettingsView body")
            return violations
        }
        let editors = arguments(ofEvery: "EnvironmentScopeEditor(", in: view)
        if editors.count != 1 || !(editors.first?.contains("scope: .global") ?? false) {
            violations.append("the view does not render exactly one EnvironmentScopeEditor(scope: .global)")
        }
        if view.contains("let projects: ProjectRegistry") {
            violations.append("the view still takes the project list")
        }
        if let button = W.manageProjectsButton(in: view) {
            if !button.action.contains(openProjects) { violations.append("Manage Projects does not open the Projects window") }
        } else {
            violations.append("no Manage Projects button")
        }
        if !view.contains("@Environment(\\.openWindow)") {
            violations.append("no openWindow environment value")
        }
        return violations
    }

    /// Row P29's rule on `DisplayProfileSettingsView.swift`: no per-project
    /// picker; the global "Every pane" picker remains; the caption and
    /// Manage Projects point at the Projects window. One line per violation.
    static func displaySettingsViolations(in source: String) -> [String] {
        var violations: [String] = []
        for removed in ["Picker(project.displayName", ".setProject(", "ForEach(projects.projects)", "projectAssignments["] where source.contains(removed) {
            violations.append("still contains \(removed)")
        }
        if !source.contains("Picker(\"Every pane\"") { violations.append("the global picker is gone") }
        if !source.contains("profiles.setGlobal(") { violations.append("the global picker does not set the global profile") }
        if !source.contains("Text(\"\(displayCaption)\")") { violations.append("no caption pointing at Project Settings") }
        if let button = W.manageProjectsButton(in: source) {
            if !button.action.contains(openProjects) { violations.append("Manage Projects does not open the Projects window") }
        } else {
            violations.append("no Manage Projects button")
        }
        return violations
    }

    /// Row P34's matcher: whether the Change Folder button's own span
    /// disables it on a missing folder (it must not: it is the repair
    /// path). `nil` when there is no Change Folder button.
    static func changeFolderDisablesOnMissingFolder(in source: String) -> Bool? {
        guard let range = ellipsisButtonRange("Change Folder", in: source) else { return nil }
        let own = span(from: range.lowerBound, in: source)
        return arguments(ofEvery: ".disabled(", in: own).contains { $0.contains("isFolderMissing") }
    }

    /// The text from the last `if ` before `index` to `index`: the
    /// condition guarding a literal.
    static func guardingCondition(before index: String.Index, in source: String) -> String? {
        guard let found = source.range(of: "if ", options: .backwards, range: source.startIndex..<index) else { return nil }
        return String(source[found.lowerBound..<index])
    }

    /// SP1's view half, one line per violation: the source holds exactly one
    /// `EnvironmentScopeEditor(`; its arguments carry
    /// `scope: .project(model.projectID)`; its `add:` closure (the text after
    /// the `add:` label) calls `model.addVariable(`; and nothing in the
    /// source reaches `environmentRegistry.add(` in any spacing.
    static func environmentEditorViolations(in source: String) -> [String] {
        var violations: [String] = []
        let editors = arguments(ofEvery: "EnvironmentScopeEditor(", in: source)
        if editors.count != 1 {
            violations.append("\(editors.count) EnvironmentScopeEditor( calls, expected exactly one")
        }
        if let editor = editors.first, editors.count == 1 {
            if !editor.contains("scope: .project(model.projectID)") {
                violations.append("the editor's scope is not .project(model.projectID)")
            }
            let label = editor.range(of: "\\badd\\s*:", options: .regularExpression)
            if let label {
                if !editor[label.upperBound...].contains("model.addVariable(") {
                    violations.append("the editor's add: closure does not call model.addVariable(")
                }
            } else {
                violations.append("the editor has no add: closure")
            }
        }
        if source.range(of: "environmentRegistry\\s*\\.\\s*add\\s*\\(", options: .regularExpression) != nil {
            violations.append("the source calls environmentRegistry.add( directly")
        }
        return violations
    }

    /// Amendment 2, N4/N7: split the paired footer branches and inspect
    /// each action and its own modifiers. The source must contain both
    /// buttons and both shortcuts, so an absent footer cannot pass.
    static func footerViolations(in source: String) -> [String] {
        var violations: [String] = []
        let anchor = "if model.hasUnsavedName"
        guard let pending = W.block(after: anchor, in: source)?.body,
              let unchanged = W.elseBlock(afterIf: anchor, in: source) else {
            return ["no paired pending-name footer branches"]
        }
        for (branch, needsShortcut) in [(pending, false), (unchanged, true)] {
            guard let done = W.block(after: "Button(\"Done\")", in: branch) else {
                violations.append("a footer branch has no Done button")
                continue
            }
            if let finish = done.body.range(of: "model.finish()"),
               let dismiss = done.body.range(of: "dismiss()") {
                if !done.body.contains("if model.finish()") || finish.upperBound > dismiss.lowerBound {
                    violations.append("Done dismisses without a successful finish")
                }
            } else {
                violations.append("Done does not finish and dismiss")
            }
            let modifiers = done.rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if needsShortcut {
                if !modifiers.hasPrefix(".keyboardShortcut(.cancelAction)") {
                    violations.append("the unchanged-name Done is not the cancel action")
                }
            } else if modifiers.contains(".keyboardShortcut(") {
                violations.append("the pending-name Done has a keyboard shortcut")
            }
        }
        if let discard = W.block(after: "Button(\"Discard Name Change\")", in: pending) {
            if let reset = discard.body.range(of: "model.discardNameDraft()"),
               let dismiss = discard.body.range(of: "dismiss()") {
                if reset.upperBound > dismiss.lowerBound { violations.append("Discard dismisses before resetting the name") }
            } else {
                violations.append("Discard does not reset and dismiss")
            }
            if discard.body.contains("finish()") || discard.body.contains("commitName") {
                violations.append("Discard can commit a name")
            }
            if !discard.rest.drop(while: { $0.isWhitespace }).hasPrefix(".keyboardShortcut(.cancelAction)") {
                violations.append("Discard is not directly the cancel action")
            }
        } else {
            violations.append("no pending-name Discard button")
        }
        if ranges(of: ".keyboardShortcut(.cancelAction)", in: source).count != 2 {
            violations.append("expected exactly two cancel shortcuts")
        }
        if source.contains(".defaultAction") { violations.append("a default action competes with field submit") }
        if ranges(of: "Button(\"Done\")", in: source).count != 2
            || ranges(of: "Button(\"Discard Name Change\")", in: source).count != 1 {
            violations.append("unexpected footer button count")
        }
        return violations
    }

    /// N4/N7's matcher accepts a literal footer and rejects the old
    /// single-Done footer and each misplaced/missing shortcut or write.
    /// Falsifying edit: a matcher that ignores either footer branch.
    /// Green by construction; the app scan below supplies B6's red.
    @Test func theFooterMatcherDiscriminatesOnLiteralFixtures() {
        let good = """
        if model.hasUnsavedName {
            Button("Discard Name Change") { model.discardNameDraft(); dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Done") { if model.finish() { dismiss() } }
        } else {
            Button("Done") { if model.finish() { dismiss() } }
                .keyboardShortcut(.cancelAction)
        }
        """
        #expect(Self.footerViolations(in: good).isEmpty)
        #expect(!Self.footerViolations(in: "Button(\"Done\") { if model.finish() { dismiss() } }.keyboardShortcut(.cancelAction)").isEmpty)
        #expect(!Self.footerViolations(in: "").isEmpty)
        let moved = good.replacingOccurrences(of: "model.discardNameDraft(); dismiss() }\n        .keyboardShortcut(.cancelAction)", with: "model.discardNameDraft(); dismiss() }")
            .replacingOccurrences(of: "} else {", with: ".keyboardShortcut(.cancelAction)\n} else {")
        #expect(!Self.footerViolations(in: moved).isEmpty, "Esc on pending Done was accepted")
        let missingElseShortcut = good.replacingOccurrences(of: ".keyboardShortcut(.cancelAction)\n}", with: "\n}")
        #expect(!Self.footerViolations(in: missingElseShortcut).isEmpty, "the missing else shortcut was accepted")
        #expect(!Self.footerViolations(in: good.replacingOccurrences(of: "model.discardNameDraft(); dismiss()", with: "if model.finish() { dismiss() }")).isEmpty)
        #expect(!Self.footerViolations(in: good.replacingOccurrences(of: "model.discardNameDraft(); dismiss()", with: "dismiss(); model.discardNameDraft()")).isEmpty)
        #expect(!Self.footerViolations(in: good.replacingOccurrences(of: "if model.finish() { dismiss() }", with: "dismiss(); model.finish()")).isEmpty)
        #expect(!Self.footerViolations(in: good + ".keyboardShortcut(.defaultAction)").isEmpty)
    }

    // MARK: - Project section selector and mounted-panel policy

    /// Structural coverage only: source wiring cannot establish rendered
    /// VoiceOver visibility. Keep each panel's policies tied to its own tag.
    static func sectionWiringViolations(in body: String) -> [String] {
        func compact(_ source: String) -> String {
            String(source.filter { !$0.isWhitespace })
        }
        let pickerAnchor = "Picker(\"Project settings section\", selection: $selectedSection)"
        guard let picker = M.bracedBody(after: pickerAnchor, in: body),
              let panels = M.bracedBody(after: "ZStack(alignment: .topLeading)", in: body) else {
            return ["missing selector or mounted panel region"]
        }
        let tags = compact(picker.body)
        let panelSource = compact(panels.body)
        // bracedBody removes the closure but retains everything before it.
        // Start after this picker, and consume only its modifier calls so an
        // enclosing brace or another expression cannot supply the label.
        var modifierTail = picker.remainder.range(of: pickerAnchor).map {
            picker.remainder[$0.upperBound...]
        } ?? Substring()
        var selectorModifierSource = ""
        while true {
            modifierTail = modifierTail.drop(while: { $0.isWhitespace })
            guard modifierTail.first == "." else { break }
            let name = modifierTail.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            let call = String(modifierTail.dropFirst(name.count + 1))
            guard !name.isEmpty, call.first == "(",
                  let arguments = parenthesised(at: call.startIndex, in: call) else { break }
            let length = name.count + 1 + arguments.count + 2
            selectorModifierSource += modifierTail.prefix(length)
            modifierTail = modifierTail.dropFirst(length)
        }
        let selectorModifiers = compact(selectorModifierSource)
        var violations: [String] = []
        if !selectorModifiers.contains(".accessibilityLabel(\"Projectsettingssection\")") {
            violations.append("selector accessibility name")
        }
        let sections = [
            ("General", "general", "generalTab"),
            ("Environment", "environment", "environmentTab"),
            ("Display", "display", "displayTab"),
            ("MCP Servers", "mcpServers", "mcpTab(rows)")
        ]
        for (label, section, panel) in sections {
            let tag = compact("Text(\"\(label)\").tag(ProjectSettingsSection.\(section))")
            if ranges(of: tag, in: tags).count != 1 {
                violations.append("\(section) selector tag")
            }
            let chain = "\(panel).opacity(selectedSection==.\(section)?1:0)"
                + ".allowsHitTesting(selectedSection==.\(section))"
                + ".disabled(selectedSection!=.\(section))"
                + ".accessibilityHidden(selectedSection!=.\(section))"
            if ranges(of: chain, in: panelSource).count != 1 {
                violations.append("\(section) panel selection policies")
            }
        }
        return violations
    }

    @Test func sectionWiringMatcherRejectsIncorrectTagsPoliciesAndMissingName() {
        let good = """
        Picker("Project settings section", selection: $selectedSection) {
            Text("General").tag(ProjectSettingsSection.general)
            Text("Environment").tag(ProjectSettingsSection.environment)
            Text("Display").tag(ProjectSettingsSection.display)
            Text("MCP Servers").tag(ProjectSettingsSection.mcpServers)
        }
        .accessibilityLabel("Project settings section")
        ZStack(alignment: .topLeading) {
            generalTab
                .opacity(selectedSection == .general ? 1 : 0)
                .allowsHitTesting(selectedSection == .general)
                .disabled(selectedSection != .general)
                .accessibilityHidden(selectedSection != .general)
            environmentTab
                .opacity(selectedSection == .environment ? 1 : 0)
                .allowsHitTesting(selectedSection == .environment)
                .disabled(selectedSection != .environment)
                .accessibilityHidden(selectedSection != .environment)
            displayTab
                .opacity(selectedSection == .display ? 1 : 0)
                .allowsHitTesting(selectedSection == .display)
                .disabled(selectedSection != .display)
                .accessibilityHidden(selectedSection != .display)
            mcpTab(rows)
                .opacity(selectedSection == .mcpServers ? 1 : 0)
                .allowsHitTesting(selectedSection == .mcpServers)
                .disabled(selectedSection != .mcpServers)
                .accessibilityHidden(selectedSection != .mcpServers)
        }
        """
        #expect(Self.sectionWiringViolations(in: good).isEmpty)
        // An earlier opening brace must not hide the picker's own label.
        let wrapped = "VStack { HStack {\n" + good + "\n} }"
        #expect(Self.sectionWiringViolations(in: wrapped).isEmpty)
        let missingName = good.replacingOccurrences(
            of: ".accessibilityLabel(\"Project settings section\")", with: ""
        )
        // Labels on preceding, following, or enclosing views cannot name the picker.
        for unrelated in [
            "Text(\"Other\").accessibilityLabel(\"Project settings section\")\n" + missingName,
            missingName.replacingOccurrences(of: "ZStack(alignment:", with:
                "Text(\"Other\").accessibilityLabel(\"Project settings section\")\nZStack(alignment:"),
            "HStack {\n" + missingName + "\n}.accessibilityLabel(\"Project settings section\")"
        ] {
            #expect(Self.sectionWiringViolations(in: unrelated).contains("selector accessibility name"))
        }
        #expect(!Self.sectionWiringViolations(in: "").isEmpty)
        for section in ["general", "environment", "display", "mcpServers"] {
            let wrongTag = good.replacingOccurrences(of: ".tag(ProjectSettingsSection.\(section))", with: ".tag(ProjectSettingsSection.unknown)")
            #expect(!Self.sectionWiringViolations(in: wrongTag).isEmpty)
            for policy in [
                ".opacity(selectedSection == .\(section) ? 1 : 0)",
                ".allowsHitTesting(selectedSection == .\(section))",
                ".disabled(selectedSection != .\(section))",
                ".accessibilityHidden(selectedSection != .\(section))"
            ] {
                #expect(!Self.sectionWiringViolations(in: good.replacingOccurrences(of: policy, with: "")).isEmpty)
                let inverted = policy.replacingOccurrences(of: "==", with: "INVERT")
                    .replacingOccurrences(of: "!=", with: "==")
                    .replacingOccurrences(of: "INVERT", with: "!=")
                #expect(!Self.sectionWiringViolations(in: good.replacingOccurrences(of: policy, with: inverted)).isEmpty)
            }
        }
        // M7: swapping Display and MCP panels preserves tag counts but breaks ownership.
        let swapped = good.replacingOccurrences(of: "displayTab", with: "SWAP")
            .replacingOccurrences(of: "mcpTab(rows)", with: "displayTab")
            .replacingOccurrences(of: "SWAP", with: "mcpTab(rows)")
        #expect(!Self.sectionWiringViolations(in: swapped).isEmpty)
        // M8: the picker title alone must not satisfy its explicit accessibility name.
        #expect(!Self.sectionWiringViolations(in: good.replacingOccurrences(
            of: ".accessibilityLabel(\"Project settings section\")", with: ""
        )).isEmpty)
    }

    @Test func projectSectionsKeepTheirTagsPanelPoliciesAndSelectorName() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        let body = try #require(M.bracedBody(after: "var body: some View", in: modal)?.body,
                                "scan premise: ProjectSettingsView body is missing")
        try #require(!body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                     "scan premise: ProjectSettingsView body is empty")
        #expect(Self.sectionWiringViolations(in: body).isEmpty,
                "project section tag/panel wiring or inactive-panel policy changed: \(Self.sectionWiringViolations(in: body))")
    }

    // MARK: - Matcher self-tests (green by construction)

    /// The matchers above, on literal fixtures: each accepts its good shape
    /// and rejects each bad shape, so no scan below can pass vacuously.
    /// Green before implementation by construction.
    ///
    /// Production edit that makes this fail: none (it tests the scans); a
    /// matcher edit that stops discriminating does.
    @Test func theMatchersDiscriminateOnLiteralFixtures() throws {
        // Workspace in any case, after comment stripping.
        #expect(Self.containsWorkspaceInAnyCase("let w: PaneWorkspace"))
        #expect(Self.containsWorkspaceInAnyCase("let workspace = x"))
        #expect(!Self.containsWorkspaceInAnyCase("let model: ProjectSettingsModel"))
        #expect(!Self.containsWorkspaceInAnyCase(LaunchWiringSourceScanTests.strippingComments("// the workspace builds this\nlet x = 1\n")), "a comment was read as code")

        // @AppStorage variable and write-before-open.
        let storage = "    @AppStorage(SettingsTab.storageKey) private var storedTab = SettingsTab.environment.rawValue\n"
        #expect(Self.appStorageVariable(in: storage) == "storedTab")
        #expect(Self.appStorageVariable(in: "@AppStorage(\"settings.selectedTab\") private var storedTab = \"\"") == nil, "a raw-key AppStorage was accepted")
        #expect(Self.writesTabThenOpensSettings(action: " storedTab = SettingsTab.mcpServers.rawValue\n openSettings() ", variable: "storedTab"))
        #expect(!Self.writesTabThenOpensSettings(action: " openSettings()\n storedTab = SettingsTab.mcpServers.rawValue ", variable: "storedTab"), "an open before the write was accepted")
        #expect(!Self.writesTabThenOpensSettings(action: " storedTab = SettingsTab.environment.rawValue\n openSettings() ", variable: "storedTab"), "the wrong tab was accepted")

        // Adjacent labels.
        let goodName = "HStack {\n Text(\"Name:\")\n TextField(\"\", text: $model.nameDraft)\n .accessibilityLabel(\"Project name\")\n Button(\"Save\") { }\n}"
        let nameSpan = try #require(Self.controlAdjacent(toLabel: "Text(\"Name:\")", control: "TextField(", in: goodName), "the matcher missed an adjacent field")
        #expect(nameSpan.contains(".accessibilityLabel(\"Project name\")"))
        #expect(!nameSpan.contains("Button("), "the span ran past the next control")
        #expect(Self.controlAdjacent(toLabel: "Text(\"Name:\")", control: "TextField(", in: "Text(\"Name:\")\nText(\"Other\")\nTextField(\"\", text: $x)") == nil, "a field with another Text between was read as adjacent")
        #expect(Self.controlAdjacent(toLabel: "Text(\"Name:\")", control: "TextField(", in: "Text(\"Name:\")\nButton(\"x\") { }\nTextField(\"\", text: $x)") == nil, "a field after another control was read as adjacent")

        // Read-only help rule.
        let goodHelp = "let b = Button(\"Save\") { }.disabled(!model.hasUnsavedName || model.isGeneralReadOnly)\nif model.isGeneralReadOnly { b.help(reason) } else { b }\n"
        let good = Self.readOnlyHelpViolations(in: goodHelp)
        #expect(good.violations.isEmpty)
        #expect(good.disabledByFlag == ["model.isGeneralReadOnly": 1])
        #expect(!Self.readOnlyHelpViolations(in: "let b = Button(\"Save\") { }.disabled(model.isGeneralReadOnly)\nb\n").violations.isEmpty, "a missing help was accepted")
        #expect(!Self.readOnlyHelpViolations(in: "let b = Button(\"Save\") { }.disabled(model.isGeneralReadOnly)\nb.help(reason)\n").violations.isEmpty, "an unconditional help was accepted")
        #expect(!Self.readOnlyHelpViolations(in: "let b = Button(\"Save\") { }.disabled(model.isGeneralReadOnly)\nif !model.isGeneralReadOnly { b.help(reason) } else { b }\n").violations.isEmpty, "an inverted condition was accepted")
        #expect(!Self.readOnlyHelpViolations(in: "let b = Button(\"Save\") { }.disabled(model.isGeneralReadOnly)\nif model.isGeneralReadOnly { b.help(\"\") } else { b }\n").violations.isEmpty, "an empty tooltip was accepted")
        #expect(Self.readOnlyHelpViolations(in: "Toggle(isOn: x) { }.disabled(!row.canToggle)").disabledByFlag.isEmpty, "a non-read-only disable was read as read-only")

        // Environment rule.
        let goodEnvironment = """
        struct EnvironmentSettingsView: View {
            let environment: EnvironmentRegistry
            @Environment(\\.openWindow) private var openWindow
            var body: some View {
                EnvironmentScopeEditor(environment: environment, scope: .global, add: { environment.add(name: $0, value: $1, isSecure: $2, projectID: nil) })
                Button("Manage Projects\u{2026}") { openWindow(id: "projects") }
            }
        }
        struct EnvironmentScopeEditor: View { var body: some View { Text("x") } }
        """
        #expect(Self.environmentSettingsViolations(in: goodEnvironment).isEmpty)
        let badEnvironment = """
        struct EnvironmentSettingsView: View {
            let projects: ProjectRegistry
            var body: some View { Picker("Scope", selection: $s) { } }
            func addVariable() { environment.add(name: n, value: v, isSecure: s, projectID: effectiveScope) }
        }
        """
        #expect(Self.environmentSettingsViolations(in: badEnvironment).count >= 5, "the environment rule did not flag the old shape")
        let editorComputesScope = goodEnvironment.replacingOccurrences(of: "struct EnvironmentScopeEditor: View { var body: some View { Text(\"x\") } }", with: "struct EnvironmentScopeEditor: View { func a() { environment.add(name: n, value: v, isSecure: s, projectID: scope.projectID) } }")
        #expect(!Self.environmentSettingsViolations(in: editorComputesScope).isEmpty, "an editor computing its own scope was accepted")

        // Display rule.
        let goodDisplay = "Picker(\"Every pane\", selection: Binding(get: { a }, set: { report(profiles.setGlobal($0)) })) { }\nText(\"\(Self.displayCaption)\")\nButton(\"Manage Projects\u{2026}\") { openWindow(id: \"projects\") }\n"
        #expect(Self.displaySettingsViolations(in: goodDisplay).isEmpty)
        let badDisplay = goodDisplay + "ForEach(projects.projects) { project in Picker(project.displayName, selection: Binding(get: { profiles.snapshot.projectAssignments[project.id] }, set: { report(profiles.setProject(project.id, to: $0)) })) { } }\n"
        #expect(Self.displaySettingsViolations(in: badDisplay).count == 4, "the display rule did not flag the per-project picker")

        // Change Folder repair path and the guarding condition.
        let repairable = "Button(\"Change Folder\u{2026}\") { pick() }\n.disabled(model.isGeneralReadOnly)\nButton(\"Done\") { }.disabled(model.isFolderMissing)"
        #expect(Self.changeFolderDisablesOnMissingFolder(in: repairable) == false, "another control's disable was attributed to Change Folder")
        #expect(Self.changeFolderDisablesOnMissingFolder(in: "Button(\"Change Folder\\u{2026}\") { pick() }\n.disabled(model.isFolderMissing || model.isGeneralReadOnly)") == true)
        #expect(Self.changeFolderDisablesOnMissingFolder(in: "Button(\"Save\") { }") == nil)
        let warning = "if model.isFolderMissing {\n Text(\"Folder is missing\")\n}"
        let literal = try #require(warning.range(of: "\"Folder is missing"), "fixture premise")
        #expect(Self.guardingCondition(before: literal.lowerBound, in: warning)?.contains("model.isFolderMissing") == true)
    }

    // MARK: - SP1: the Environment tab's add path

    /// The SP1 matcher on literal fixtures: accepts the good editor call and
    /// rejects scope `.global`, an add closure bypassing the model, a model
    /// call only outside the `add:` closure, two editors, and none.
    /// Green before and after implementation by construction.
    ///
    /// Production edit that makes this fail: none (it tests the scan); a
    /// matcher edit that stops discriminating does.
    @Test func theEnvironmentEditorMatcherDiscriminatesOnLiteralFixtures() {
        func editor(scope: String = ".project(model.projectID)", add: String = "{ model.addVariable(name: $0, value: $1, isSecure: $2) }") -> String {
            "EnvironmentScopeEditor(environment: model.environmentRegistry, scope: \(scope), affectedRunningPaneCount: { _, n in model.affectedRunningPaneCount(variableName: n) }, add: \(add))\n"
        }
        #expect(Self.environmentEditorViolations(in: editor()).isEmpty, "the good shape was rejected")
        #expect(!Self.environmentEditorViolations(in: editor(scope: ".global")).isEmpty, "scope .global was accepted")
        #expect(!Self.environmentEditorViolations(in: editor(scope: ".project(other)")).isEmpty, "a foreign project scope was accepted")
        let bypass = editor(add: "{ model.environmentRegistry.add(name: $0, value: $1, isSecure: $2, projectID: nil) }")
        #expect(Self.environmentEditorViolations(in: bypass).count == 2, "a registry add closure was not flagged by both rules")
        #expect(!Self.environmentEditorViolations(in: editor(add: "{ _, _, _ in nil }").replacingOccurrences(of: "affectedRunningPaneCount: {", with: "affectedRunningPaneCount: { model.addVariable(name: \"\", value: \"\", isSecure: false); return 0 } //")).isEmpty, "an addVariable call outside the add: closure was accepted")
        #expect(!Self.environmentEditorViolations(in: editor() + "let r = model.environmentRegistry .add(name: n, value: v, isSecure: s, projectID: nil)\n").isEmpty, "a spaced registry add elsewhere was accepted")
        #expect(!Self.environmentEditorViolations(in: editor() + editor()).isEmpty, "two editors were accepted")
        #expect(!Self.environmentEditorViolations(in: "Text(\"no editor\")").isEmpty, "zero editors were accepted")
    }

    /// **Safety property SP1, the view half (review finding 1).** A project
    /// add never widens to global and a deleted project refuses: the model's
    /// `addVariable` is one enforcement point (tested in the model suite);
    /// this is the other. The modal holds exactly one
    /// `EnvironmentScopeEditor(` inside `environmentTab`, with
    /// `scope: .project(model.projectID)` and an `add:` closure calling
    /// `model.addVariable(`, and no `environmentRegistry.add(` anywhere.
    ///
    /// Production edit that makes this fail: pass `scope: .global` to the
    /// editor; or replace the add closure with
    /// `model.environmentRegistry.add(..., projectID: nil)` (a project add
    /// widening to global, bypassing the deleted-project refusal); or render
    /// a second editor.
    @Test func theProjectEnvironmentTabAddsOnlyThroughTheModalsProjectScope() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        try #require(modal.contains("struct ProjectSettingsView"), "scan premise: ProjectSettingsView is declared in this file")
        let tab = try #require(M.bracedBody(after: "private var environmentTab", in: modal)?.body, "scan premise: environmentTab was not found")
        try #require(!tab.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "scan premise: environmentTab is empty")
        try #require(tab.contains("EnvironmentScopeEditor("), "scan premise: environmentTab renders no EnvironmentScopeEditor")
        let violations = Self.environmentEditorViolations(in: modal)
        #expect(violations.isEmpty, "the Environment tab can add outside the project scope (SP1): \(violations)")
    }

    // MARK: - P33, SP9: Rule 1

    /// **Row P33, safety property SP9 (Rule 1).** `UI/ProjectSettingsView.swift`
    /// declares `ProjectSettingsView` taking `let model: ProjectSettingsModel`
    /// and contains no `workspace` token in ANY letter case (so neither a
    /// `workspace.` read nor a `PaneWorkspace` type); its only environment
    /// reads are `dismiss`, `openSettings` and `openWindow`, and it has no
    /// `@EnvironmentObject`. The services value is built in
    /// `KlassTermApp.swift` (inside the Projects scene) and no file under
    /// `UI/` constructs one; `ProjectsWindowView` takes it as
    /// `let services: ProjectSettingsServices`.
    ///
    /// Production edit that makes this fail (falsifier SP9): give
    /// `ProjectSettingsView` a `let workspace: PaneWorkspace`; build
    /// `ProjectSettingsServices(` inside `ProjectsWindowView` from
    /// `workspace.environment` and friends; or read an `@EnvironmentObject`.
    @Test func theModalHoldsNoWorkspaceAndItsServicesAreBuiltInTheApp() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        try #require(modal.contains("struct ProjectSettingsView: View"), "scan premise: ProjectSettingsView is declared in this file")
        #expect(modal.contains("model: ProjectSettingsModel"), "the modal does not take its model as a parameter")
        #expect(!Self.containsWorkspaceInAnyCase(modal), "the modal names a workspace (Rule 1, SP9)")

        let allowed = ["@Environment(\\.dismiss)", "@Environment(\\.openSettings)", "@Environment(\\.openWindow)"]
        let allowedCount = allowed.reduce(0) { $0 + Self.ranges(of: $1, in: modal).count }
        #expect(Self.ranges(of: "@Environment(", in: modal).count == allowedCount, "the modal reads an @Environment value other than dismiss/openSettings/openWindow")
        #expect(!modal.contains("@EnvironmentObject"))

        let window = try Self.requiredSource(Self.projectsWindowPath)
        #expect(window.contains("let services: ProjectSettingsServices"), "ProjectsWindowView does not take the services as a parameter")

        let app = try Self.requiredSource(Self.appPath)
        let projectsScene = try #require(W.block(after: W.projectsScene, in: app), "scan premise: the Projects scene block was not found")
        #expect(projectsScene.body.contains("ProjectsWindowView("), "scan premise: the Projects scene does not render ProjectsWindowView")
        #expect(projectsScene.body.contains("ProjectSettingsServices("), "the Projects scene does not build ProjectSettingsServices")
        #expect(projectsScene.body.contains("services:"), "the Projects scene does not hand the services to ProjectsWindowView")

        let builders = try Self.uiSources().filter { $0.value.contains("ProjectSettingsServices(") }.keys.sorted()
        #expect(builders.isEmpty, "a file under UI/ builds ProjectSettingsServices from a workspace")
    }

    /// C6. Coalescing the workspace estimate in the Projects scene erases the
    /// unavailable result before Project Settings can show restart guidance.
    @Test func projectMCPRestartEstimateForwardsAnUnavailableResult() throws {
        let app = try Self.requiredSource(Self.appPath)
        let projects = try #require(W.block(after: W.projectsScene, in: app), "scan premise: the Projects scene was not found")
        let view = try #require(Self.arguments(ofEvery: "ProjectsWindowView(", in: projects.body).first,
                                "scan premise: the Projects scene does not render ProjectsWindowView")
        let services = try #require(Self.arguments(ofEvery: "ProjectSettingsServices(", in: view).first,
                                    "scan premise: ProjectsWindowView does not receive ProjectSettingsServices")
        let estimate = try #require(M.bracedBody(after: "affectedRunningMCPPaneIDs:", in: services)?.body,
                                    "scan premise: ProjectSettingsServices does not receive the MCP estimate")
        try #require(estimate.contains("appDelegate.workspace.affectedRunningMCPPaneIDs("),
                     "scan premise: the MCP estimate does not call the live workspace")
        #expect(estimate.split(whereSeparator: \.isWhitespace).joined() ==
                "scopeinappDelegate.workspace.affectedRunningMCPPaneIDs(scope:scope,serverID:nil)")
    }

    // MARK: - P26: Open MCP Servers Settings

    /// **Row P26, the modal half.** The modal declares the tab through
    /// `@AppStorage(SettingsTab.storageKey)` (never the raw key literal),
    /// and its "Open MCP Servers Settings…" button writes
    /// `SettingsTab.mcpServers.rawValue` to that variable BEFORE calling
    /// `openSettings()`.
    ///
    /// Production edit that makes this fail: call `openSettings()` first;
    /// write a different tab; spell the key as `"settings.selectedTab"`; or
    /// replace the button with a bare `SettingsLink` (opens on the last tab).
    @Test func openMCPServersSettingsWritesTheTabThenOpensSettings() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        try #require(modal.contains("struct ProjectSettingsView"), "scan premise: ProjectSettingsView is declared in this file")
        let variable = try #require(Self.appStorageVariable(in: modal), "the modal has no @AppStorage(SettingsTab.storageKey) variable")
        #expect(modal.contains("@Environment(\\.openSettings)"), "the modal has no openSettings action")
        #expect(!modal.contains("\"settings.selectedTab\""), "the modal spells the storage key as a literal")

        let button = try #require(Self.ellipsisButton("Open MCP Servers Settings", in: modal), "no Open MCP Servers Settings button with an action block")
        #expect(Self.writesTabThenOpensSettings(action: button.body, variable: variable), "the button does not select MCP Servers before opening Settings")
    }

    /// **Row P26, the Settings half (plan step 15).** `SettingsView` reads
    /// the same `@AppStorage(SettingsTab.storageKey)`, binds
    /// `TabView(selection:` through `SettingsTab(storedValue:` (so an
    /// unknown stored value falls back, SP11), and tags each of the seven
    /// tabs `.tag(SettingsTab.<case>)` exactly once (Usage Threshold
    /// Preferences R45 added `.usage`; Codex Network Access N65 adds
    /// `.codex`, so the count premise is red until I5).
    ///
    /// Production edit that makes this fail: leave `TabView` without a
    /// selection (the modal's write selects nothing); bind
    /// `SettingsTab(rawValue:` with a force-unwrap or `??` (bypassing the
    /// fallback); drop a tab's tag (including leaving the Usage or Codex
    /// tab out of `SettingsView`); or leave `SettingsTab.codex` undeclared.
    @Test func settingsSelectsItsTabFromTheSharedKey() throws {
        let settings = try Self.requiredSource(Self.settingsPath)
        let view = try #require(M.bracedBody(after: "struct SettingsView", in: settings)?.body, "scan premise: SettingsView's body was not found")
        try #require(view.contains("MCPServerSettingsView("), "scan premise: this is the Settings root that hosts the MCP Servers tab")
        #expect(Self.appStorageVariable(in: view) != nil, "SettingsView has no @AppStorage(SettingsTab.storageKey) variable")
        #expect(view.contains("TabView(selection:"), "the Settings TabView has no selection binding")
        #expect(view.contains("SettingsTab(storedValue:"), "the selection does not decode through SettingsTab(storedValue:)")
        #expect(!view.contains("SettingsTab(rawValue:"), "the selection decodes through rawValue, bypassing the fallback")
        #expect(!settings.contains("\"settings.selectedTab\""), "SettingsView spells the storage key as a literal")
        try #require(SettingsTab.allCases.count == 7, "scan premise: seven Settings tabs")
        for tab in SettingsTab.allCases {
            #expect(Self.ranges(of: ".tag(SettingsTab.\(tab.rawValue))", in: view).count == 1, "the \(tab.rawValue) tab is not tagged exactly once")
        }
    }

    // MARK: - P28, SP10: Settings > Environment is global-only

    /// **Row P28, SP10, replacing
    /// `ProjectsWindowScanTests.theEnvironmentScopeIsReadOnlyThroughTheClamp`
    /// (the D5 clamp is retired, plan step 11).** `EnvironmentSettingsView`
    /// has no scope picker, no clamp, no raw or effective scope; every
    /// `environment.add(` in the file passes `projectID: nil` (so the shared
    /// `EnvironmentScopeEditor` never calls `add` with a scope it computed);
    /// the view renders exactly one `EnvironmentScopeEditor(scope: .global`,
    /// no longer takes the project list, and carries a "Manage Projects…"
    /// button opening the Projects window. `SettingsView`'s call no longer
    /// passes `projects:`.
    ///
    /// Production edit that makes this fail: keep `Picker("Scope"`; add
    /// through `projectID: effectiveScope` or `scope.projectID` (a Settings
    /// add widening to a project, or a deleted project falling back to
    /// global, SP1); drop the Manage Projects button.
    @Test func settingsEnvironmentEditsOnlyGlobalVariables() throws {
        let source = try Self.requiredSource(Self.environmentPath)
        try #require(source.contains("struct EnvironmentSettingsView"), "scan premise: EnvironmentSettingsView is declared in this file")
        try #require(source.contains("environment.add("), "scan premise: the file still adds variables")
        let violations = Self.environmentSettingsViolations(in: source)
        #expect(violations.isEmpty, "Settings > Environment is not global-only: \(violations)")
        #expect(source.contains("struct EnvironmentScopeEditor"), "the shared scope editor is not declared")

        let settings = try Self.requiredSource(Self.settingsPath)
        let calls = Self.arguments(ofEvery: "EnvironmentSettingsView(", in: settings)
        try #require(calls.count == 1, "scan premise: SettingsView renders EnvironmentSettingsView once")
        #expect(!(calls.first?.contains("projects:") ?? true), "SettingsView still hands the project list to the Environment tab")
    }

    // MARK: - P29, SP10: Settings > Display Profiles

    /// **Row P29, SP10.** `DisplayProfileSettingsView` has no per-project
    /// `Picker(project.displayName`, no `.setProject(`, no
    /// `ForEach(projects.projects)` and no `projectAssignments[` read; its
    /// global "Every pane" picker remains and sets the global profile; it
    /// shows the plan's caption and a "Manage Projects…" button. And no
    /// file under `UI/` calls `.setProject(` at all: the modal assigns a
    /// project's profile through its model, so the project scope has one
    /// owner.
    ///
    /// Production edit that makes this fail (falsifier SP10): keep the
    /// per-project picker in `DisplayProfileSettingsView`; or have
    /// `ProjectSettingsView` call `displayProfiles.setProject(` directly.
    @Test func settingsDisplayProfilesHasNoPerProjectPicker() throws {
        let source = try Self.requiredSource(Self.displayPath)
        try #require(source.contains("struct DisplayProfileSettingsView"), "scan premise: DisplayProfileSettingsView is declared in this file")
        let defaults = try #require(M.bracedBody(after: "Section(\"Defaults\")", in: source), "scan premise: the Defaults section was not found")
        try #require(!defaults.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "scan premise: the Defaults section is empty")
        let violations = Self.displaySettingsViolations(in: source)
        #expect(violations.isEmpty, "Settings > Display Profiles still edits a project's profile: \(violations)")

        let setters = try Self.uiSources().filter { $0.value.contains(".setProject(") }.keys.sorted()
        #expect(setters.isEmpty, "a UI/ file assigns a project's display profile directly: \(setters)")
    }

    // MARK: - P31: read-only controls explain themselves

    /// **Row P31.** In `UI/ProjectSettingsView.swift`, for every read-only
    /// flag a `.disabled(` reads, there is one `.help(` inside an exact
    /// `if <flag> {` block per disabled control (the conditional-help
    /// pattern `ProjectsWindowView` uses; `.help("")` installs an empty
    /// tooltip, so none is allowed). Premise: at least three read-only
    /// disables (Save, Change Folder, the display picker), reading both
    /// `model.isGeneralReadOnly` and `model.isDisplayReadOnly`.
    ///
    /// Production edit that makes this fail: drop the help from one
    /// disabled control; apply it unconditionally; or install `.help("")`.
    @Test func everyReadOnlyDisabledControlInTheModalExplainsItself() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        let result = Self.readOnlyHelpViolations(in: modal)
        let total = result.disabledByFlag.values.reduce(0, +)
        try #require(total >= 3, "scan premise: fewer than three read-only-disabled controls in the modal")
        try #require(result.disabledByFlag["model.isGeneralReadOnly"] != nil, "scan premise: no control is disabled by the General section's read-only flag")
        try #require(result.disabledByFlag["model.isDisplayReadOnly"] != nil, "scan premise: no control is disabled by the Display section's read-only flag")
        #expect(result.violations.isEmpty, "a read-only-disabled control in the modal does not explain itself: \(result.violations)")
    }

    // MARK: - P32: labels

    /// **Row P32 (CLAUDE.md's label rule).** The name field is the first
    /// control after a visible `Text("Name:")`, has an empty placeholder
    /// (`TextField("",`) and `.accessibilityLabel("Project name")`; the
    /// display picker is the first control after a visible
    /// `Text("Display profile:")` and carries
    /// `.accessibilityLabel("Display profile")`. Every `TextField`/
    /// `SecureField` in the file passes the shared empty-placeholder-plus-
    /// label matcher.
    ///
    /// Production edit that makes this fail: a placeholder-only name field
    /// (`TextField("Name", ...)`); dropping either visible label or either
    /// accessibility label.
    @Test func theModalLabelsItsNameFieldAndDisplayPicker() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        try #require(modal.contains("struct ProjectSettingsView"), "scan premise: ProjectSettingsView is declared in this file")

        let name = try #require(Self.controlAdjacent(toLabel: "Text(\"Name:\")", control: "TextField(", in: modal), "the name field is not the first control after a visible Name: label")
        #expect(name.hasPrefix("TextField(\"\","), "the name field has a placeholder instead of an empty one")
        #expect(name.contains(".accessibilityLabel(\"Project name\")"), "the name field has no accessibility label")

        let picker = try #require(Self.controlAdjacent(toLabel: "Text(\"Display profile:\")", control: "Picker(", in: modal), "the display picker is not the first control after a visible Display profile: label")
        #expect(picker.contains(".accessibilityLabel(\"Display profile\")"), "the display picker has no accessibility label")

        let fieldCount = M.tokenOffsets("TextField(", in: modal).count + M.tokenOffsets("SecureField(", in: modal).count
        try #require(fieldCount >= 1, "scan premise: the modal has no text field")
        let violations = M.fieldViolations(in: modal)
        #expect(violations.isEmpty, "a modal field is placeholder-only or unlabelled: \(violations)")
    }

    // MARK: - P34: a missing folder

    /// **Row P34, the view half.** The modal shows the existing
    /// "Folder is missing" warning text, guarded by `model.isFolderMissing`;
    /// its Change Folder… button picks with `FolderPicker.chooseFolder()`,
    /// calls `model.changeFolder(to:`, and is never disabled by
    /// `isFolderMissing` (it is the repair path).
    ///
    /// Production edit that makes this fail: add `model.isFolderMissing`
    /// to Change Folder's `.disabled(`; show the warning unconditionally or
    /// not at all; change the folder through anything but the model.
    @Test func aMissingFolderWarnsAndLeavesChangeFolderEnabled() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        let literal = try #require(modal.range(of: "\"Folder is missing"), "the modal does not show the Folder is missing warning")
        #expect(Self.guardingCondition(before: literal.lowerBound, in: modal)?.contains("model.isFolderMissing") == true, "the warning is not guarded by model.isFolderMissing")

        let action = try #require(Self.ellipsisButton("Change Folder", in: modal), "no Change Folder button with an action block")
        #expect(action.body.contains("FolderPicker.chooseFolder()"), "Change Folder does not pick with FolderPicker")
        #expect(action.body.contains("model.changeFolder(to:"), "Change Folder does not act through the model")
        #expect(Self.changeFolderDisablesOnMissingFolder(in: modal) == false, "Change Folder is disabled when the folder is missing")
    }

    // MARK: - Plan step 12's view halves (beyond B5's assigned rows)

    /// **Plan step 12, the MCP checkbox (view half of P9-P13's `canToggle`
    /// rows).** Each server row is a `Toggle` with `.toggleStyle(.checkbox)`
    /// whose setter calls `model.setMCPServer(` and which is
    /// `.disabled(!row.canToggle)`; the body reads `model.mcpRows` exactly
    /// once (into a local, never per row).
    ///
    /// Production edit that makes this fail: drop the `canToggle` disable
    /// (a refused server looks clickable); call the registry directly; read
    /// `model.mcpRows` inside the `ForEach` row.
    @Test func theMCPCheckboxHonoursTheRowGate() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        let toggles = Self.ranges(of: "Toggle(", in: modal).map { Self.span(from: $0.lowerBound, in: modal) }
        let checkbox = try #require(toggles.first { $0.contains(".toggleStyle(.checkbox)") }, "no checkbox Toggle in the modal")
        #expect(checkbox.contains("model.setMCPServer("), "the checkbox does not act through model.setMCPServer")
        #expect(checkbox.contains(".disabled(!row.canToggle)"), "the checkbox is not gated on the row's canToggle")
        #expect(Self.ranges(of: "model.mcpRows", in: modal).count == 1, "the body does not read model.mcpRows exactly once")
    }

    /// Amendment 2, N4/N7, SP17 (rewritten M2's code half, P24's view
    /// half). Both Done actions finish before dismissing. Pending edits
    /// give Esc to Discard Name Change; otherwise Esc belongs to Done.
    /// Neither footer control sits in a ScrollView; deletion still shows
    /// ProjectMutationOutcome.refusedNotFound.message.
    ///
    /// Falsifying edits: pending Done receives cancelAction, Discard
    /// commits or omits its shortcut, unchanged Done loses its shortcut,
    /// Done closes on refusal, a footer button moves inside ScrollView,
    /// or the deleted-state branch disappears.
    @Test func theFooterCommitsOnDoneDiscardsOnEscapeAndShowsTheDeletedState() throws {
        let modal = try Self.requiredSource(Self.modalPath)
        try #require(modal.contains("Button(\"Done\")"), "scan premise: the modal has no footer Done button")
        #expect(Self.footerViolations(in: modal).isEmpty, "the footer does not commit on Done and discard on Esc: \(Self.footerViolations(in: modal))")

        var cursor = modal.startIndex
        while let scroll = modal.range(of: "ScrollView", range: cursor..<modal.endIndex) {
            if let block = W.block(after: "ScrollView", in: String(modal[scroll.lowerBound...])) {
                #expect(!block.body.contains("Button(\"Done\")"), "Done sits inside a ScrollView")
                #expect(!block.body.contains("Button(\"Discard Name Change\")"), "Discard sits inside a ScrollView")
            }
            cursor = scroll.upperBound
        }

        #expect(modal.contains("model.isProjectDeleted"), "the modal has no deleted-project branch")
        #expect(modal.contains("ProjectMutationOutcome.refusedNotFound.message"), "the deleted state does not show the not-found text")
    }
}
