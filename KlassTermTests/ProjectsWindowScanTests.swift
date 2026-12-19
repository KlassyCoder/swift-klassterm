import Foundation
import Testing
@testable import KlassTerm

/// Workstream Close and Project Manager, slice D: the Projects window's
/// scene and its entry points, read as source text (rows P1, P27's wiring,
/// P28, P29, P30; question 8; safety property SP-14; the deletion of
/// `projectDidRename`).
///
/// **Observable boundary: the source text.** Everything is read from
/// comment-stripped source (`LaunchWiringSourceScanTests.strippingComments`),
/// so prose about the old chooser menu or `projectDidRename` in a doc
/// comment is never read as code. A green says the tokens are where they
/// must be and absent where they must not be; it does not say SwiftUI
/// opens one window, raises it on a second open, or restores it at launch
/// (manual rows MP-D1, MP-D2, MP-D4).
///
/// **What this does NOT pin, deliberately:** where "Manage Projects…" sits
/// in the menu. Slice D places it after "New Pane…"; slice E (Amendment 1
/// section 12.2) moves it to the bottom of the Pane menu and pins the whole
/// tree with `MenuStructureScanTests`. Pinning slice D's position here
/// would only be inverted one slice later.
///
/// **A shared helper would need this file updated.** Each entry point is
/// required to contain the literal `openWindow(id: "projects")`, as row P1
/// names it. Routing all three through one static helper (the way
/// `PaneCommands.openConsoleWindow` routes console windows) is a
/// legitimate design that this scan would report as missing entry points;
/// if that is chosen, replace the per-file literal with the helper's name
/// and pin the helper's id as `ConsoleWindowSceneIDScanTests` does.
///
/// **RED by design at the test-first commit:** no `Window("Projects")`
/// scene, no `UI/ProjectsWindowView.swift`, no "Manage Projects…" item or
/// button, the chooser still renames and removes, `projectDidRename` still
/// exists, and `EnvironmentSettingsView.body` does not call `clampedScope`.
///
/// **Project Settings Modal (2026-11-24, batch B5) rewrote four cases and
/// deleted two.** The row menu becomes Project Settings… plus Delete…, so
/// `theOrdinaryProjectRowHasOneExactOverflowMenuAndStableConfirmation`,
/// `readOnlyDisablesOnlyMutationsInsideTheProjectMenu`,
/// `everyReadOnlyDisabledControlExplainsItself` and
/// `theProjectsWindowActsOnlyThroughTheWorkspaceVerbs` now pin that shape
/// (RED by design until plan step 13 lands). The D5 clamp is retired
/// (plan step 11): `theEnvironmentScopeIsReadOnlyThroughTheClamp` and its
/// matcher test `theRawScopeMatcherHonoursIdentifierBoundaries` are deleted
/// with their helpers, replaced by
/// `ProjectSettingsSourceScanTests.settingsEnvironmentEditsOnlyGlobalVariables`.
@Suite("Projects window scan (slice D)")
struct ProjectsWindowScanTests {
    static let appPath = "KlassTermApp.swift"
    static let viewPath = "UI/ProjectsWindowView.swift"
    static let commandsPath = "App/PaneCommands.swift"
    static let chooserPath = "UI/ProjectChooserSheet.swift"
    static let worktreeSheetPath = "UI/NewWorktreeSheet.swift"
    static let environmentSettingsPath = "UI/EnvironmentSettingsView.swift"

    static let projectsScene = "Window(\"Projects\", id: \"projects\")"
    static let consoleScene = "WindowGroup(id: \"console\""
    static let openProjects = "openWindow(id: \"projects\")"
    /// Both spellings a source file may use for the ellipsis.
    static let manageProjectsLabels = ["Button(\"Manage Projects\u{2026}\")", "Button(\"Manage Projects\\u{2026}\")"]

    // MARK: - Source access

    private static var klasstermDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KlassTermTests/
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("KlassTerm", isDirectory: true)
    }

    /// The comment-stripped source, or `nil` when the file does not exist
    /// (so a missing file is a named `#require` failure, not a thrown read
    /// error).
    private static func strippedSource(_ relativePath: String) throws -> String? {
        let url = klasstermDirectory.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let stripped = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        try #require(!stripped.isEmpty, "scan premise: the scanned source file is empty")
        return stripped
    }

    private static func requiredSource(_ relativePath: String) throws -> String {
        let source = try strippedSource(relativePath)
        return try #require(source, "the file does not exist under KlassTerm/")
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// The brace-matched block after the selected occurrence of `label`,
    /// and the text after its closing brace. `nil` when it is absent.
    static func block(after label: String, occurrence: Int = 1, in source: String) -> (body: String, rest: String)? {
        guard occurrence > 0 else { return nil }
        var searchStart = source.startIndex
        var labelRange: Range<String.Index>?
        for _ in 1...occurrence {
            guard let found = source.range(of: label, range: searchStart..<source.endIndex) else { return nil }
            labelRange = found
            searchStart = found.upperBound
        }
        guard let labelRange else { return nil }
        guard let open = source[labelRange.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return (String(source[source.index(after: open)..<index]), String(source[source.index(after: index)...]))
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// The `else` body paired with the selected brace-matched `if`. The
    /// project row has two conditionals with the same spelling; callers
    /// select the second to isolate the action branch from Save/Cancel.
    static func elseBlock(afterIf label: String, occurrence: Int = 1, in source: String) -> String? {
        guard let conditional = block(after: label, occurrence: occurrence, in: source) else { return nil }
        let following = conditional.rest.drop(while: { $0.isWhitespace })
        guard following.hasPrefix("else") else { return nil }
        let tail = String(following)
        return block(after: "else", in: tail)?.body
    }

    /// The "Manage Projects…" button's action block and whether a
    /// `.keyboardShortcut` modifier follows it directly. `nil` when the
    /// source has no such button in code.
    static func manageProjectsButton(in source: String) -> (action: String, hasShortcut: Bool)? {
        for label in manageProjectsLabels {
            guard let found = block(after: label, in: source) else { continue }
            let following = found.rest.drop(while: { $0 == " " || $0 == "\n" || $0 == "\t" })
            return (found.body, following.hasPrefix(".keyboardShortcut"))
        }
        return nil
    }

    // MARK: - The matcher, on literal text

    /// The two helpers above, on literal snippets: a commented-out button
    /// is not found (after stripping), a shortcut directly after the
    /// action is seen and one on a later button is not, and both ellipsis
    /// spellings are found. Green before implementation by construction:
    /// it tests the scan, not the app.
    @Test func theManageProjectsMatcherReadsOnlyRealButtons() throws {
        let commented = LaunchWiringSourceScanTests.strippingComments("// Button(\"Manage Projects\u{2026}\") { openWindow(id: \"projects\") }\nlet x = 1\n")
        let commentedIsIgnored = Self.manageProjectsButton(in: commented) == nil
        #expect(commentedIsIgnored, "a commented-out button was read as code")

        let plain = "Button(\"Manage Projects\u{2026}\") {\n    openWindow(id: \"projects\")\n}\nButton(\"Other\") { }\n.keyboardShortcut(\"p\")\n"
        let found = try #require(Self.manageProjectsButton(in: plain), "the matcher missed a literal-ellipsis button")
        #expect(found.action.contains(Self.openProjects))
        #expect(!found.hasShortcut, "a shortcut on a LATER button was attributed to Manage Projects")

        let shortcut = "Button(\"Manage Projects\\u{2026}\") { openWindow(id: \"projects\") }\n    .keyboardShortcut(\"p\", modifiers: .command)\n"
        let escaped = try #require(Self.manageProjectsButton(in: shortcut), "the matcher missed an escaped-ellipsis button")
        #expect(escaped.hasShortcut, "a shortcut directly on the button was not seen")

        let repeated = "if marker { firstName } else { firstDisplay }\nif marker { save } else { actions }"
        #expect(Self.elseBlock(afterIf: "if marker", occurrence: 2, in: repeated)?.trimmingCharacters(in: .whitespacesAndNewlines) == "actions", "the matcher did not isolate the selected repeated conditional")

        let menuSnippet = "Menu { action() } label: { Image(systemName: \"ellipsis.circle\") }.accessibilityLabel(\"Project actions\")"
        let menu = try #require(Self.block(after: "Menu", in: menuSnippet), "the matcher missed Menu content")
        let label = try #require(Self.block(after: "label:", in: menu.rest), "the matcher missed the Menu label closure")
        #expect(label.body.contains("Image(systemName: \"ellipsis.circle\")"))
        #expect(label.rest.contains(".accessibilityLabel(\"Project actions\")"))
    }

    // MARK: - P1, SP-14: the scene

    /// **Row P1, property SP-14.** `KlassTermApp` declares the
    /// single-instance `Window("Projects", id: "projects")` scene rendering
    /// `ProjectsWindowView`, which never goes through the console adoption
    /// path: neither the scene block nor the view mentions
    /// `ConsoleWindowRootView`, `adoptWindow`, `claimWindow`, `WindowID(` or
    /// a `windowID` (row P29). Positive control in the same body: the
    /// console `WindowGroup`'s block does render `ConsoleWindowRootView`.
    /// The console scene is declared first, the basis of U-3's inference
    /// that a Dock click at zero windows opens a console window (MP-D2
    /// checks the real behaviour).
    ///
    /// Production edit that makes this fail: a `WindowGroup` instead of a
    /// `Window` (multiple Projects windows); the view adopting a
    /// `WindowID`; or declaring the Projects scene first.
    @Test func theProjectsSceneIsNeverAdoptedAndMintsNoWindowID() throws {
        let app = try Self.requiredSource(Self.appPath)
        let console = try #require(Self.block(after: Self.consoleScene, in: app), "positive control: the console WindowGroup was not found")
        #expect(console.body.contains("ConsoleWindowRootView("), "positive control: the console scene no longer renders ConsoleWindowRootView")

        #expect(Self.occurrences(of: Self.projectsScene, in: app) == 1, "KlassTermApp does not declare exactly one Window(\"Projects\", id: \"projects\") scene")
        let projects = try #require(Self.block(after: Self.projectsScene, in: app), "no Projects scene block in KlassTermApp")
        #expect(projects.body.contains("ProjectsWindowView("), "the Projects scene does not render ProjectsWindowView")
        for forbidden in ["ConsoleWindowRootView", "adoptWindow", "WindowID("] {
            #expect(!projects.body.contains(forbidden), "the Projects scene block goes through the console adoption path")
        }
        if let consoleIndex = app.range(of: Self.consoleScene)?.lowerBound, let projectsIndex = app.range(of: Self.projectsScene)?.lowerBound {
            #expect(consoleIndex < projectsIndex, "the Projects scene is declared before the console WindowGroup")
        }

        let view = try Self.requiredSource(Self.viewPath)
        for forbidden in ["adoptWindow", "windows.adopt", "claimWindow", "WindowID(", "windowID"] {
            #expect(!view.contains(forbidden), "ProjectsWindowView reaches for a console window identity")
        }
    }

    /// **Row P30.** A secondary scene inherits nothing from the main
    /// scene's environment, so parameters are the whole contract: the only
    /// `@Environment` reads allowed are `dismiss`, `openWindow` and
    /// `openSettings`, there is no `@EnvironmentObject`, and the view takes
    /// the workspace as a parameter.
    ///
    /// Production edit that makes this fail: reading a model from
    /// `@Environment(SomeType.self)` or `@EnvironmentObject`.
    @Test func theProjectsWindowReadsNoEnvironmentObject() throws {
        let view = try Self.requiredSource(Self.viewPath)
        let allowed = ["@Environment(\\.dismiss)", "@Environment(\\.openWindow)", "@Environment(\\.openSettings)"]
        let allowedCount = allowed.reduce(0) { $0 + Self.occurrences(of: $1, in: view) }
        #expect(Self.occurrences(of: "@Environment(", in: view) == allowedCount, "ProjectsWindowView reads an @Environment value other than dismiss/openWindow/openSettings")
        #expect(!view.contains("@EnvironmentObject"))
        #expect(view.contains("let workspace: PaneWorkspace"), "ProjectsWindowView does not take the workspace as a parameter")
    }

    /// **Section 4.4's layout, as the verbs it acts through; rewritten by
    /// Project Settings Modal (rows P30, P33; plan step 13).** The window
    /// still mutates only through the five workspace verbs (so rollback,
    /// pane-name propagation and live-pane detach always run): it creates
    /// and deletes itself, and hands rename and change-folder to the modal's
    /// model as `rename:`/`changeFolder:` arguments reaching
    /// `workspace.renameProject(`/`workspace.changeProjectFolder(`, built
    /// inside `projectSettingsButton` with `services: services` and the live
    /// `workspace.registry`. It confirms a delete with `confirmationMessage`,
    /// shows `.message` outcome text, and Add Folder still picks with
    /// `FolderPicker`. The name label, the field's accessibility label and
    /// the Settings link moved to the modal (`ProjectSettingsSourceScanTests`
    /// P26, P32), so no `SettingsLink` remains here.
    ///
    /// Production edit that makes this fail: the modal's model renaming
    /// through `registry.rename` (the pane names are never propagated); a
    /// `rename:`/`changeFolder:` argument that does not reach the workspace
    /// verb; keeping the "Environment & Display…" `SettingsLink`; or a
    /// delete with no confirmation.
    @Test func theProjectsWindowActsOnlyThroughTheWorkspaceVerbs() throws {
        let view = try Self.requiredSource(Self.viewPath)
        for verb in ["workspace.createProject(", "workspace.renameProject(", "workspace.changeProjectFolder(", "workspace.deleteProject(", "workspace.projectDeletionImpact("] {
            #expect(view.contains(verb), "ProjectsWindowView does not call one of the five workspace verbs")
        }
        for bypass in ["registry.rename(", "registry.remove(", "registry.addProject(", "registry.changeFolder("] {
            #expect(!view.contains(bypass), "ProjectsWindowView mutates the registry directly, bypassing the workspace verb")
        }
        #expect(view.contains(".confirmationDialog("), "no delete confirmation")
        #expect(view.contains("confirmationMessage"), "the confirmation does not show the deletion impact")
        #expect(view.contains(".message"), "outcome text does not come from ProjectMutationOutcome.message")
        #expect(view.contains("FolderPicker.chooseFolder()"), "Add Folder does not pick with FolderPicker")
        #expect(!view.contains("SettingsLink"), "the row still links to Settings for per-project environment and display")

        let button = try #require(Self.block(after: "func projectSettingsButton(", in: view), "no projectSettingsButton helper")
        let model = try #require(button.body.range(of: "ProjectSettingsModel("), "projectSettingsButton does not build a ProjectSettingsModel")
        let arguments = String(button.body[model.upperBound...])
        #expect(arguments.contains("services: services"), "the modal's model is not given the app-built services")
        #expect(arguments.contains("projects: workspace.registry"), "the modal's model does not read the live project registry")
        let renameLabel = try #require(arguments.range(of: "rename:"), "the modal's model has no rename argument")
        let changeLabel = try #require(arguments.range(of: "changeFolder:"), "the modal's model has no changeFolder argument")
        try #require(renameLabel.upperBound <= changeLabel.lowerBound, "scan premise: rename: precedes changeFolder: (the init's parameter order)")
        #expect(arguments[renameLabel.upperBound..<changeLabel.lowerBound].contains("workspace.renameProject("), "the modal renames without the workspace verb")
        #expect(arguments[changeLabel.upperBound...].contains("workspace.changeProjectFolder("), "the modal changes folders without the workspace verb")
    }

    // MARK: - P1: the entry points

    /// **Row P1, the three entry points.** The Pane(s) menu, the chooser
    /// sheet and the worktree sheet's empty-registry state each carry a
    /// "Manage Projects…" button, and each file opens the Projects scene by
    /// its id; the menu item has no key equivalent (a key equivalent would
    /// take the keystroke from the terminal). The id each opens is the id
    /// the scene declares.
    ///
    /// Production edit that makes this fail: an entry point missing; an id
    /// drifting from the scene's (the item opens nothing); or a
    /// `.keyboardShortcut` on the menu item.
    @Test func manageProjectsIsReachableFromEveryEntryPoint() throws {
        let app = try Self.requiredSource(Self.appPath)
        #expect(ConsoleWindowSceneIDScanTests.quotedLiteral(after: "Window(\"Projects\", id:", in: app) == "projects", "the Projects scene's id is not \"projects\"")

        for path in [Self.commandsPath, Self.chooserPath, Self.worktreeSheetPath] {
            let source = try Self.requiredSource(path)
            let hasButton = Self.manageProjectsButton(in: source) != nil
            #expect(hasButton, "an entry point has no Manage Projects button")
            #expect(source.contains(Self.openProjects), "an entry point does not open the Projects scene by its id")
        }
        let commands = try Self.requiredSource(Self.commandsPath)
        let menuItem = try #require(Self.manageProjectsButton(in: commands), "PaneCommands has no Manage Projects item")
        #expect(menuItem.action.contains(Self.openProjects), "the menu item's action does not open the Projects scene")
        #expect(!menuItem.hasShortcut, "the Manage Projects menu item carries a key equivalent")
    }

    // MARK: - Question 8, P28

    /// **Question 8 (a), row P28.** The chooser loses its per-row Rename
    /// and Remove (Remove deleted with no confirmation), so the Projects
    /// window's confirmed delete is the one delete path. Positive control
    /// in the same body: the chooser still registers folders ("Add
    /// Folder…" stays) and opens panes through the chooser verb, so the
    /// scan is reading the right file.
    ///
    /// Production edit that makes this fail: leaving either menu item, or
    /// any direct `registry.rename`/`registry.remove` call, in the chooser.
    @Test func theChooserNoLongerRenamesOrRemovesProjects() throws {
        let chooser = try Self.requiredSource(Self.chooserPath)
        #expect(chooser.contains("registry.addProject("), "positive control: the chooser no longer adds folders; is this the right file?")
        #expect(chooser.contains("workspace.openPaneFromWorkstreamChooser("), "positive control: the chooser no longer opens panes")
        for removed in ["registry.rename(", "registry.remove(", "projectDidRename", "Button(\"Rename\u{2026}\")", "Button(\"Rename\\u{2026}\")", "Button(\"Remove\"", "renamingProjectID"] {
            #expect(!chooser.contains(removed), "the chooser still renames or removes projects")
        }
    }

    // MARK: - Plan section 7: projectDidRename is deleted

    /// **Plan section 4.4 and 7.** `projectDidRename(id:)` is deleted, not
    /// kept beside `renameProject`: it renamed every live pane of the
    /// project (erasing " Terminal") and wrote no row (D3). No code under
    /// `KlassTerm/` names it. Positive control: some file other than
    /// `PaneWorkspace.swift` calls `renameProject(`, so the scan reads code
    /// and the replacement has a caller.
    ///
    /// Production edit that makes this fail: keeping `projectDidRename`
    /// (a second, divergent rename path).
    @Test func projectDidRenameIsGoneFromTheApp() throws {
        let enumerator = try #require(
            FileManager.default.enumerator(at: Self.klasstermDirectory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not enumerate KlassTerm/"
        )
        var scanned: [String: String] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(Self.klasstermDirectory.path.count + 1))
            scanned[relative] = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        }
        try #require(scanned.count >= 30, "scan premise: the walk read only a few files")
        try #require(scanned["Workspace/PaneWorkspace.swift"] != nil, "scan premise: PaneWorkspace.swift was not read")

        let naming = scanned.filter { $0.value.contains("projectDidRename") }.keys.sorted()
        #expect(naming.isEmpty, "code still names projectDidRename")
        let callers = scanned.filter { $0.key != "Workspace/PaneWorkspace.swift" && $0.value.contains(".renameProject(") }.keys.sorted()
        #expect(!callers.isEmpty, "no file outside PaneWorkspace calls renameProject")
    }

    // MARK: - Identifier matcher (still used by WorkstreamRailViewTests)

    /// Byte offsets of every whole-identifier occurrence of `token`: the
    /// characters on both sides are not identifier characters, so
    /// `selectedProjectIDs` and `xselectedProjectID` are not occurrences.
    static func identifierOccurrences(of token: String, in source: String) -> [String.Index] {
        func isIdentifierCharacter(_ character: Character) -> Bool {
            character == "_" || character.isLetter || character.isNumber
        }
        var found: [String.Index] = []
        var searchStart = source.startIndex
        while let range = source.range(of: token, range: searchStart..<source.endIndex) {
            let leftOK = range.lowerBound == source.startIndex || !isIdentifierCharacter(source[source.index(before: range.lowerBound)])
            let rightOK = range.upperBound == source.endIndex || !isIdentifierCharacter(source[range.upperBound])
            if leftOK && rightOK {
                found.append(range.lowerBound)
            }
            searchStart = range.upperBound
        }
        return found
    }

    // MARK: - Project row overflow menu

    /// **R20/R22, SP12/SP13, rewritten by Project Settings Modal (row P30,
    /// plan step 13).** Rename mode is gone (no `renamingProjectID`,
    /// `renameText`, `renameButton`, `changeFolderButton`, `commitRename`),
    /// so the row is `row(for:)`'s whole body. It has exactly one ellipsis
    /// Menu whose body is exactly `projectSettingsButton(for: project)`,
    /// `Divider()`, `deleteButton(for: project)`. Delete's confirmation stays
    /// on the stable List, never inside transient Menu content, and the
    /// Project Settings sheet is attached once, as
    /// `.sheet(item:` rendering `ProjectSettingsView(model:`, in the window's
    /// `body` and outside the row, the Menu and the List content.
    ///
    /// Production edit that makes this fail: keep Rename/Change Folder or
    /// the SettingsLink in the menu; reorder, omit, or add an action; a
    /// second row menu; `.confirmationDialog` or `.sheet` inside the menu
    /// closure or the row (the sheet would be torn down with the menu).
    @Test func theOrdinaryProjectRowHasOneExactOverflowMenuAndStableConfirmation() throws {
        let source = try Self.requiredSource(Self.viewPath)
        for removed in ["renamingProjectID", "renameText", "func renameButton", "func changeFolderButton", "func commitRename"] {
            #expect(!source.contains(removed), "rename mode or a per-field row action is still in the Projects window")
        }
        let row = try #require(Self.block(after: "func row(for project: ProjectRecord)", in: source), "the project row could not be isolated")
        try #require(!row.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "scan premise: the project row body is empty")
        #expect(Self.occurrences(of: "Menu {", in: row.body) == 1, "the project row does not have exactly one Menu")
        let menu = try #require(Self.block(after: "Menu", in: row.body), "the project row has no brace-matched Menu")

        let actions = [
            "projectSettingsButton(for: project)",
            "Divider()",
            "deleteButton(for: project)",
        ]
        var previous = menu.body.startIndex
        for action in actions {
            let range = try #require(menu.body.range(of: action, range: previous..<menu.body.endIndex), "the menu is missing or misorders \(action)")
            previous = range.upperBound
            #expect(Self.occurrences(of: action, in: menu.body) == 1, "the menu repeats \(action)")
        }
        let compactMenu = menu.body.components(separatedBy: .whitespacesAndNewlines).joined()
        #expect(
            compactMenu == "projectSettingsButton(for:project)Divider()deleteButton(for:project)",
            "the project row menu has an action outside the exact decided set"
        )
        let label = try #require(Self.block(after: "label:", in: menu.rest), "the project Menu has no label closure")
        #expect(label.body.contains("Image(systemName: \"ellipsis.circle\")"), "the menu does not use the decided ellipsis label")
        #expect(label.rest.contains(".accessibilityLabel(\"Project actions for \\(project.displayName)\")"), "the menu trigger lacks the project-specific accessible label")

        for action in ["projectSettingsButton(for: project)", "deleteButton(for: project)"] {
            #expect(Self.occurrences(of: action, in: row.body) == 1, "\(action) still exists outside the one menu")
        }
        #expect(!menu.body.contains(".confirmationDialog("), "delete confirmation is attached inside transient Menu content")
        let list = try #require(Self.block(after: "List", in: source), "the Projects List was not found")
        #expect(list.rest.contains(".confirmationDialog("), "the stable List does not own the delete confirmation")

        #expect(Self.occurrences(of: ".sheet(item:", in: source) == 1, "the Projects window does not attach exactly one item sheet")
        #expect(!row.body.contains(".sheet("), "the Project Settings sheet is attached inside the row")
        #expect(!list.body.contains(".sheet("), "the Project Settings sheet is attached inside the List content")
        let body = try #require(Self.block(after: "var body: some View", in: source), "the window body was not found")
        let sheet = try #require(Self.block(after: ".sheet(item:", in: body.body), "the window body has no item sheet")
        #expect(sheet.body.contains("ProjectSettingsView(model:"), "the item sheet does not render ProjectSettingsView")
    }

    /// **R24, SP14, rewritten by Project Settings Modal (row P30).** The
    /// Menu trigger has no read-only disable. Project Settings is NOT
    /// read-only-disabled (the modal opens read-only and explains each
    /// section, P31): its helper builds a `ProjectSettingsModel` behind a
    /// `Button("Project Settings…")` and reads no `isReadOnly` at all.
    /// Delete keeps `.disabled(workspace.registry.isReadOnly)` plus the
    /// conditional read-only help.
    ///
    /// Production edit that makes this fail: apply `.disabled` to the Menu
    /// or to Project Settings; remove Delete's guard or its explanation.
    @Test func readOnlyDisablesOnlyMutationsInsideTheProjectMenu() throws {
        let source = try Self.requiredSource(Self.viewPath)
        let row = try #require(Self.block(after: "func row(for project: ProjectRecord)", in: source), "the project row could not be isolated")
        let menu = try #require(Self.block(after: "Menu", in: row.body), "the project row has no Menu")
        #expect(!menu.rest.contains(".disabled(workspace.registry.isReadOnly)"), "the whole project Menu is disabled in read-only mode")

        let settings = try #require(Self.block(after: "func projectSettingsButton(", in: source), "missing projectSettingsButton")
        let hasTitle = settings.body.contains("Button(\"Project Settings\u{2026}\")") || settings.body.contains("Button(\"Project Settings\\u{2026}\")")
        #expect(hasTitle, "projectSettingsButton is not a Project Settings… button")
        #expect(settings.body.contains("ProjectSettingsModel("), "projectSettingsButton does not open the modal's model")
        #expect(!settings.body.contains(".disabled("), "Project Settings is disabled")
        #expect(!settings.body.contains("isReadOnly"), "Project Settings is gated on read-only")

        let declaration = try #require(Self.block(after: "private func deleteButton", in: source), "missing deleteButton")
        #expect(declaration.body.contains(Self.readOnlyDisabled), "deleteButton is not individually disabled")
        #expect(declaration.body.contains(Self.readOnlyCondition), "deleteButton has no conditional read-only explanation")
        #expect(declaration.body.contains(Self.readOnlyHelp), "deleteButton has no read-only help")
    }

    // MARK: - Amendment 5, finding 7: disabled controls explain themselves

    static let readOnlyDisabled = ".disabled(workspace.registry.isReadOnly)"
    static let readOnlyHelp = ".help(ProjectMutationOutcome.refusedReadOnly.message"
    static let readOnlyCondition = "if workspace.registry.isReadOnly {"

    /// Whether `index` lies inside the brace block of some
    /// `if workspace.registry.isReadOnly {` that opens before it.
    static func isInsideReadOnlyCondition(_ index: String.Index, in source: String) -> Bool {
        var searchEnd = index
        while let condition = source.range(of: readOnlyCondition, options: .backwards, range: source.startIndex..<searchEnd) {
            var depth = 1
            var cursor = condition.upperBound
            while cursor < index, depth > 0 {
                if source[cursor] == "{" { depth += 1 } else if source[cursor] == "}" { depth -= 1 }
                cursor = source.index(after: cursor)
            }
            if depth > 0 { return true }
            searchEnd = condition.lowerBound
        }
        return false
    }

    /// **Row R5-7 (Amendment 5, finding 7).** Every read-only-disabled
    /// control in the Projects window says why: there is one
    /// `.help(ProjectMutationOutcome.refusedReadOnly.message…` per
    /// `.disabled(workspace.registry.isReadOnly)`, each inside an
    /// `if workspace.registry.isReadOnly {` (the conditional-help pattern
    /// `NewWorktreeSheet` uses; `.help("")` installs an empty tooltip).
    /// At least two disabled controls (Add Folder and Delete), as the
    /// anti-vacuity premise. **Project Settings Modal lowered the premise
    /// from four to two** (Rename and Change Folder left the window for the
    /// modal, whose own rule is `ProjectSettingsSourceScanTests` P31); the
    /// rule itself is unchanged, so this is a CHARACTERIZATION row, green
    /// before and after plan step 13, proven load-bearing by M-R5-7.
    ///
    /// A shared modifier applying the help once would read as one help for
    /// two controls here; if that design is chosen, count its uses
    /// instead.
    ///
    /// Production edit that makes this fail (mutation M-R5-7): dropping one
    /// `.help`; or applying it unconditionally.
    @Test func everyReadOnlyDisabledControlExplainsItself() throws {
        let view = try Self.requiredSource(Self.viewPath)
        let disabledCount = Self.occurrences(of: Self.readOnlyDisabled, in: view)
        try #require(disabledCount >= 2, "scan premise: fewer than two read-only-disabled controls, so the count below proves little")

        var helpIndices: [String.Index] = []
        var searchStart = view.startIndex
        while let range = view.range(of: Self.readOnlyHelp, range: searchStart..<view.endIndex) {
            helpIndices.append(range.lowerBound)
            searchStart = range.upperBound
        }
        #expect(helpIndices.count == disabledCount, "not every read-only-disabled control carries the read-only help")
        let outside = helpIndices.filter { !Self.isInsideReadOnlyCondition($0, in: view) }.count
        #expect(outside == 0, "a read-only help is applied outside an if workspace.registry.isReadOnly block")
        #expect(!view.contains(".help(\"\")"), "an empty tooltip is installed")
    }

    /// **R5-7's matcher on literal text.** A help inside the condition's
    /// block is inside; one after the block closes is not. Green before the
    /// fix by construction.
    @Test func theReadOnlyConditionMatcherTracksItsBlock() throws {
        let inside = "if workspace.registry.isReadOnly {\n    button.help(ProjectMutationOutcome.refusedReadOnly.message ?? \"\")\n} else { button }\n"
        let insideIndex = try #require(inside.range(of: Self.readOnlyHelp)?.lowerBound, "matcher premise: the snippet holds the help")
        #expect(Self.isInsideReadOnlyCondition(insideIndex, in: inside))

        let after = "if workspace.registry.isReadOnly {\n    Text(\"banner\")\n}\nbutton.help(ProjectMutationOutcome.refusedReadOnly.message ?? \"\")\n"
        let afterIndex = try #require(after.range(of: Self.readOnlyHelp)?.lowerBound, "matcher premise: the snippet holds the help")
        #expect(!Self.isInsideReadOnlyCondition(afterIndex, in: after), "a help after the condition's block closed was read as inside it")
    }
}
