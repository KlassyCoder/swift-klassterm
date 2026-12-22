import Foundation
import Testing
@testable import KlassTerm

/// Source evidence for N61-N64 and the SP16 scan of the Codex Network
/// Access plan, not native rendering evidence (M4, M5). Every scan first
/// requires its exact production file, a non-empty comment-stripped text and
/// the declaring type, so a missing file or declaration is an assertion
/// failure and an absence check can never pass on nothing. Each pattern is
/// pinned in its combined spelling inside its own block, with literal
/// positive and negative controls run before the real source is read. UI
/// literals are copied from the plan's Step 7 text, not from production.
@MainActor
@Suite("Codex network access surfaces (B6)")
struct CodexNetworkAccessSurfaceTests {
    private typealias S = AIProviderSettingsSourceScanTests

    // MARK: - Plan literals (Step 7, D10)

    private static let menuTitle = "Codex Network Access\u{2026}"
    private static let sheetHeadline = "Codex Network Access"
    private static let sheetPickerTitle = "Network Access"
    private static let settingsPickerTitle = "Sandbox Network Access"
    private static let applicabilityText = "Applies only while Codex runs in its workspace-write sandbox. It has no effect in read-only mode, which Codex uses for folders you have not trusted, or in full-access mode, and Codex ignores it when your Codex configuration uses default_permissions."
    private static let sheetDisclosures = [
        applicabilityText,
        "On and Off override sandbox_workspace_write.network_access from your Codex config.toml and from a project's .codex/config.toml. Default follows the KlassTerm default in Settings > Codex.",
        "On and Off start Codex with --no-daemon, so this pane does not use Codex's shared background server. If that server still owns this conversation, the first resume can be blocked until it releases it.",
        "Saving restarts this session immediately, including during a turn. Inactive panes save for their next Resume; panes without a saved conversation ID save for their next start.",
    ]
    private static let settingsDefaultCaption = "Default for Codex panes set to Default. Use Codex Settings passes nothing, so Codex's own configuration decides. On and Off also start those panes with --no-daemon."
    /// Amendment 1 (A6): the invalid caption no longer promises a choice a
    /// read-only picker cannot take.
    private static let settingsInvalidCaption = "The saved default is not valid. Codex panes set to Default will not start until it is replaced."
    /// Amendment 1 (A11): the read-failure caption, its own state.
    private static let settingsUnreadCaption = "The saved default could not be read. Reopen this tab to try again."
    /// Amendment 1 (A16): the daemon caption, unconditional.
    private static let settingsDaemonCaption = "If Codex's shared background server still owns a pane's conversation, that pane's first resume can be blocked until it releases it."
    /// Amendment 1 (A11): the tab re-reads the stored default when it appears.
    private static let reloadOnAppear = #"\.onAppear\s*\{\s*settings\.reload\(\)\s*\}"#
    private static let settingsReadOnlyCaption = "Settings cannot be saved right now; this setting cannot be changed."
    private static let settingsPersistenceCaption = "The default could not be saved. Try again."
    /// The running-pane caption, the Environment precedent's wording with
    /// "value" singular: the literal's interpolated count name is captured
    /// and must be the same name in the plural test.
    private static let runningPaneCaption = #""Applies to panes started or restarted after a change\. \\\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\) running \\\(\s*\1\s*==\s*1\s*\?\s*"pane uses"\s*:\s*"panes use"\s*\) the previous value\.""#

    // MARK: - Scan helpers

    private static func source(_ path: String, declaring type: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("KlassTerm").appendingPathComponent(path)
        try #require(FileManager.default.fileExists(atPath: file.path), "scan premise: required production file \(path) is missing")
        let text = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: file, encoding: .utf8))
        try #require(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "scan premise: \(path) is empty after stripping comments")
        try #require(text.contains(type), "scan premise: \(type) is absent from \(path)")
        return text
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func count(_ pattern: String, _ text: String) throws -> Int {
        try NSRegularExpression(pattern: pattern).numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func firstCapture(_ pattern: String, _ text: String) throws -> String? {
        try capture(pattern, group: 1, in: text)
    }

    private static func capture(_ pattern: String, group: Int, in text: String) throws -> String? {
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > group, let range = Range(match.range(at: group), in: text) else { return nil }
        return String(text[range])
    }

    private static func compact(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private static func escaped(_ text: String) -> String {
        NSRegularExpression.escapedPattern(for: text)
    }

    /// The braced body of every `if settings.` block in `text`, in source
    /// order (Amendment 1, A16: a caption inside none of them is unconditional).
    private static func settingsConditionalBodies(in text: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])if\s+settings\."#)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return S.bracedBody(after: "if", in: String(text[range.lowerBound...]))?.body
        }
    }

    /// The leading run of `.name(...)` modifiers in whitespace-free text.
    private static func modifierChain(_ compactTail: String) -> String {
        let chars = Array(compactTail)
        var index = 0
        while index < chars.count, chars[index] == "." {
            var cursor = index + 1
            while cursor < chars.count, chars[cursor].isLetter || chars[cursor].isNumber || chars[cursor] == "_" { cursor += 1 }
            guard cursor > index + 1, cursor < chars.count, chars[cursor] == "(" else { break }
            var depth = 0
            repeat {
                if chars[cursor] == "(" { depth += 1 } else if chars[cursor] == ")" { depth -= 1 }
                cursor += 1
            } while cursor < chars.count && depth > 0
            guard depth == 0 else { break }
            index = cursor
        }
        return String(chars[0..<index])
    }

    private static let blockMarker = "CNASURFACEBLOCKMARK"

    /// The argument text, content closure and (whitespace-free) modifier
    /// chain of the first `Picker(` whose title is `title`. The content is
    /// found after the balanced argument list, so a `Binding(get: { })`
    /// selection cannot be mistaken for the content closure.
    private static func picker(titled title: String, in text: String) -> (arguments: String, content: String, chain: String)? {
        guard let start = text.range(of: "Picker(\"\(title)\"") else { return nil }
        let fromPicker = String(text[start.lowerBound...])
        guard let arguments = S.balancedArguments(of: "Picker(", in: fromPicker).first else { return nil }
        let skipped = "Picker(".utf8.count + arguments.utf8.count + 1
        let afterArguments = String(decoding: Array(fromPicker.utf8).dropFirst(skipped), as: UTF8.self)
        let trimmed = afterArguments.drop(while: { $0.isWhitespace })
        guard trimmed.hasPrefix("{"),
              let content = S.bracedBody(after: blockMarker, in: blockMarker + String(trimmed)) else { return nil }
        let tail = String(content.remainder.dropFirst(blockMarker.count))
        return (arguments, content.body, modifierChain(compact(tail)))
    }

    /// The argument of the `.tag(` directly chained to `label` (both in
    /// whitespace-free form).
    private static func tagArgument(after label: String, in compactContent: String) -> String? {
        guard let range = compactContent.range(of: label + ".tag(") else { return nil }
        let suffix = String(compactContent[compactContent.index(range.upperBound, offsetBy: -".tag(".count)...])
        return S.balancedArguments(of: ".tag(", in: suffix).first
    }

    /// The literal title of the one `Button(` in a menu item, verbatim.
    private static func buttonTitle(in text: String) throws -> String? {
        try firstCapture(#"Button\(\s*"([^"]*)"\s*\)"#, text)
    }

    // MARK: - N61: rail and root wiring

    private static let claudeRowCall = #"ClaudeAutoCompactionMenuItem\(\s*workspace:\s*workspace\s*,\s*paneID:\s*row\.id\s*,\s*onOpen:\s*onSetClaudeAutoCompaction\s*\)"#
    private static let networkRowCall = #"CodexNetworkAccessMenuItem\(\s*workspace:\s*workspace\s*,\s*paneID:\s*row\.id\s*,\s*onOpen:\s*onSetCodexNetworkAccess\s*\)"#
    /// The network item directly follows the Claude item (D10), which in
    /// turn directly follows the Codex compaction item
    /// (`ClaudeAutoCompactionSurfaceTests.rowMenuAndWindowSheetAreWired`).
    private static let adjacentRowCalls = claudeRowCall + #"\s*"# + networkRowCall

    /// N61 (rail half), SP14. Fails if WorkstreamRailView's row
    /// `.contextMenu` does not construct
    /// `CodexNetworkAccessMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetCodexNetworkAccess)`
    /// exactly once and directly after the Claude compaction item; passes a
    /// pane other than `row.id` or another callback; puts it after
    /// `PaneIDMenuItem(` (which must stay the block's last call); adds a
    /// hand-written `Button(` to the block; or drops the rail's
    /// `let onSetCodexNetworkAccess: (PaneID) -> Void` declaration.
    @Test func railRowMenuOffersTheNetworkItemDirectlyAfterClaude() throws {
        let claude = "ClaudeAutoCompactionMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetClaudeAutoCompaction)"
        let good = "CodexNetworkAccessMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetCodexNetworkAccess)"
        try #require(Self.matches(Self.adjacentRowCalls, "\(claude)\n    \(good)"))
        try #require(!Self.matches(Self.adjacentRowCalls, "\(claude)\n    \(good.replacingOccurrences(of: "row.id", with: "PaneID()"))"))
        try #require(!Self.matches(Self.adjacentRowCalls, "\(claude)\n    \(good.replacingOccurrences(of: "onSetCodexNetworkAccess", with: "onSetCodexAutoCompaction"))"))
        try #require(!Self.matches(Self.adjacentRowCalls, "\(claude)\n Other()\n \(good)"))
        try #require(!Self.matches(Self.adjacentRowCalls, "\(good)\n    \(claude)"))

        let rail = try Self.source("UI/WorkstreamRailView.swift", declaring: "struct WorkstreamRailView")
        let contexts = PaneActionSurfacesScanTests.blocks(after: ".contextMenu", in: rail).filter { $0.contains("PaneActionMenuItems(") }
        let context = try #require(contexts.first, "scan premise: the shared pane-action row menu exists")
        try #require(contexts.count == 1, "scan premise: exactly one row context menu")
        try #require(Self.matches(Self.claudeRowCall, context), "scan premise: the Claude item is in the scanned row menu")

        #expect(Self.matches(Self.adjacentRowCalls, context), "the row menu must offer the network item, carrying row.id, directly after the Claude item")
        #expect(try Self.count(Self.networkRowCall, context) == 1, "the network item is constructed exactly once")
        if let item = context.range(of: Self.networkRowCall, options: .regularExpression),
           let paneIDItem = context.range(of: "PaneIDMenuItem(") {
            #expect(item.lowerBound < paneIDItem.lowerBound, "the network item precedes PaneIDMenuItem(")
        } else {
            Issue.record("the row menu must render both the network item and PaneIDMenuItem(")
        }
        let lastLine = try #require(context.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last(where: { !$0.isEmpty }), "scan premise: the block is not empty")
        #expect(lastLine.hasPrefix("PaneIDMenuItem("), "PaneIDMenuItem( stays the block's last statement")
        #expect(!context.contains("Button("), "the row menu hand-writes no Button")
        #expect(Self.matches(#"let\s+onSetCodexNetworkAccess:\s*\(PaneID\)\s*->\s*Void"#, rail))
    }

    private static let networkStatePattern = #"@State\s+private\s+var\s+([A-Za-z_][A-Za-z0-9_]*):\s*CodexNetworkAccessEditorModel\?"#

    /// Every way the `onSetCodexNetworkAccess:` callback body departs from
    /// the plan's opener shape, assigning into the root's editor `state`.
    private static func openerViolations(_ body: String, state: String) throws -> [String] {
        var violations: [String] = []
        guard let rowID = try firstCapture(#"^\s*([A-Za-z_][A-Za-z0-9_]*)\s+in"#, body) else {
            return ["the callback binds no row pane ID"]
        }
        if !matches(#"workspace\.beginCodexNetworkAccessEdit\(\s*paneID:\s*"# + escaped(rowID) + #"\s*,\s*inWindow:\s*windowID\s*\)"#, body) {
            violations.append("begin does not use the bound row ID and windowID")
        }
        guard let target = try firstCapture(#"case\s+\.success\(let\s+([A-Za-z_][A-Za-z0-9_]*)\)\s*:"#, body) else {
            return violations + ["the success case binds no target"]
        }
        if !matches(#"(?<![A-Za-z0-9_])"# + escaped(state) + #"\s*=\s*CodexNetworkAccessEditorModel\(\s*target:\s*"# + escaped(target) + #"\b"#, body) {
            violations.append("the model is not built from the begun target into this window's editor state")
        }
        let weakClosure = #"CodexNetworkAccessEditorModel\(\s*target:\s*"# + escaped(target)
            + #"\s*(\)\s*\{|,\s*apply:\s*\{)\s*\[weak\s+workspace\]\s*([A-Za-z_][A-Za-z0-9_]*)\s+in"#
        guard let chosen = try capture(weakClosure, group: 2, in: body) else {
            return violations + ["the apply closure does not capture workspace weakly and name the chosen setting"]
        }
        if !matches(#"guard\s+let\s+workspace\s+else\s*\{\s*return\s+\.failure\(\s*\.paneGone\s*\)\s*\}"#, body) {
            violations.append("a gone workspace does not fail with .paneGone")
        }
        if !matches(#"return\s+workspace\.applyCodexNetworkAccess\(\s*"# + escaped(target) + #"\s*,\s*setting:\s*"# + escaped(chosen) + #"\s*\)"#, body) {
            violations.append("the closure does not apply the chosen setting to the begun target")
        }
        if !matches(#"case\s+\.failure\(let\s+error\)\s*:\s*workspace\.setCodexNetworkAccessEditorNotice\(\s*inWindow:\s*windowID\s*,\s*to:\s*error\.editorMessage\s*\)"#, body) {
            violations.append("a failed begin posts no window notice")
        }
        for forbidden in ["selectedPaneID", "commandTargetPane", "commandTargetWindowID", "PaneID()", "frontmostWindowID"] where body.contains(forbidden) {
            violations.append("the opener reads \(forbidden)")
        }
        return violations
    }

    /// N61 (opener half), SP14. Fails if ConsoleRootView does not own a
    /// per-window `@State private var <x>: CodexNetworkAccessEditorModel?`;
    /// or its `onSetCodexNetworkAccess:` callback begins from selection or
    /// the command target instead of the bound row ID and `windowID`; builds
    /// the model from anything but the begun target or assigns it elsewhere;
    /// captures workspace strongly; applies to another target or a constant
    /// instead of the editor's chosen setting; drops the gone-workspace
    /// `.paneGone`; drops the failure notice; or precedes the Claude opener.
    @Test func rootOpensTheNetworkEditorForTheBoundRowInThisWindow() throws {
        try #require(try Self.firstCapture(Self.networkStatePattern, "@State private var editor: CodexNetworkAccessEditorModel?") == "editor")
        try #require(try Self.firstCapture(Self.networkStatePattern, "private var editor: CodexNetworkAccessEditorModel?") == nil)
        try #require(try Self.firstCapture(Self.networkStatePattern, "@State private var editor: CodexNetworkAccessEditorModel") == nil)
        let good = """
             paneID in
                switch workspace.beginCodexNetworkAccessEdit(paneID: paneID, inWindow: windowID) {
                case .success(let target):
                    editor = CodexNetworkAccessEditorModel(target: target) { [weak workspace] setting in
                        guard let workspace else { return .failure(.paneGone) }
                        return workspace.applyCodexNetworkAccess(target, setting: setting)
                    }
                case .failure(let error):
                    workspace.setCodexNetworkAccessEditorNotice(inWindow: windowID, to: error.editorMessage)
                }
            """
        try #require(try Self.openerViolations(good, state: "editor").isEmpty, "control: the plan's opener shape passes")
        for (before, after) in [
            ("paneID: paneID, inWindow", "paneID: workspace.selectedPaneID, inWindow"),
            ("inWindow: windowID)", "inWindow: keyWindowID)"),
            ("editor = Codex", "otherEditor = Codex"),
            ("[weak workspace] setting in", "setting in"),
            ("setting: setting)", "setting: .on)"),
            ("applyCodexNetworkAccess(target,", "applyCodexNetworkAccess(other,"),
            ("return .failure(.paneGone)", "return .failure(.staleTarget)"),
            ("workspace.setCodexNetworkAccessEditorNotice(inWindow: windowID, to: error.editorMessage)", "_ = error"),
        ] {
            let mutated = good.replacingOccurrences(of: before, with: after)
            try #require(mutated != good, "control premise: the mutation applies")
            try #require(!(try Self.openerViolations(mutated, state: "editor").isEmpty), "control: the opener check rejects a mutated opener")
        }

        let root = try Self.source("UI/ConsoleRootView.swift", declaring: "struct ConsoleRootView")
        try #require(S.bracedBody(after: "onSetClaudeAutoCompaction:", in: root) != nil, "scan premise: the Claude opener exists in the scanned root")

        let state = try #require(try Self.firstCapture(Self.networkStatePattern, root), "the originating root must own its optional per-presentation network editor")
        let opener = try #require(S.bracedBody(after: "onSetCodexNetworkAccess:", in: root), "the rail constructor supplies the network opening callback")
        let violations = try Self.openerViolations(opener.body, state: state)
        #expect(violations.isEmpty, "the network opener departs from the plan's shape: \(violations)")
        if let claudeOpener = root.range(of: "onSetClaudeAutoCompaction:"), let networkOpener = root.range(of: "onSetCodexNetworkAccess:") {
            #expect(claudeOpener.lowerBound < networkOpener.lowerBound, "the network opener follows the Claude opener")
        }
    }

    private static func networkSheetPattern(state: String) -> String {
        #"\.sheet\(\s*item:\s*\$"# + escaped(state)
            + #"\s*,\s*onDismiss:\s*\{\s*focusToken\s*\+=\s*1\s*\}\s*\)\s*\{\s*([A-Za-z_][A-Za-z0-9_]*)\s+in\s+CodexNetworkAccessEditorSheet\(\s*model:\s*\1\s*\)"#
    }

    /// N61 (sheet half). Fails if ConsoleRootView does not present
    /// `CodexNetworkAccessEditorSheet(model:)` from its own network editor
    /// state through `.sheet(item:` with `onDismiss: { focusToken += 1 }`;
    /// presents it more than once; places it anywhere but directly after
    /// the Claude sheet; or moves it ahead of the Codex compaction sheet,
    /// which must stay the file's first `.sheet(item:`.
    @Test func rootPresentsTheNetworkSheetDirectlyAfterTheClaudeSheet() throws {
        let goodSheet = ".sheet(item: $networkEditor, onDismiss: {\n focusToken += 1\n }) { model in\n CodexNetworkAccessEditorSheet(model: model)\n }"
        try #require(Self.matches(Self.networkSheetPattern(state: "networkEditor"), goodSheet))
        try #require(!Self.matches(Self.networkSheetPattern(state: "networkEditor"), goodSheet.replacingOccurrences(of: "focusToken += 1", with: "")))
        try #require(!Self.matches(Self.networkSheetPattern(state: "networkEditor"), goodSheet.replacingOccurrences(of: "$networkEditor", with: "$claudeEditor")))
        try #require(!Self.matches(Self.networkSheetPattern(state: "networkEditor"), goodSheet.replacingOccurrences(of: "(model: model)", with: "(model: other)")))

        let root = try Self.source("UI/ConsoleRootView.swift", declaring: "struct ConsoleRootView")
        let codexState = try #require(try Self.firstCapture(#"@State\s+private\s+var\s+([A-Za-z_][A-Za-z0-9_]*):\s*CodexAutoCompactionEditorModel\?"#, root), "scan premise: the Codex compaction editor state exists")
        let claudeState = try #require(try Self.firstCapture(#"@State\s+private\s+var\s+([A-Za-z_][A-Za-z0-9_]*):\s*ClaudeAutoCompactionEditorModel\?"#, root), "scan premise: the Claude editor state exists")
        let codexSheet = try #require(root.range(of: #"\.sheet\(\s*item:\s*\$"# + Self.escaped(codexState) + #"\b"#, options: .regularExpression), "scan premise: the Codex compaction sheet exists")
        let claudeSheet = try #require(root.range(of: #"\.sheet\(\s*item:\s*\$"# + Self.escaped(claudeState) + #"\b"#, options: .regularExpression), "scan premise: the Claude sheet exists")
        let firstSheet = try #require(root.range(of: ".sheet(item:"), "scan premise: the root has a sheet")

        let state = try #require(try Self.firstCapture(Self.networkStatePattern, root), "the root must own its optional network editor state")
        let networkSheet = try #require(root.range(of: Self.networkSheetPattern(state: state), options: .regularExpression),
                                        "the network sheet presents its editor and returns focus on dismissal")
        #expect(try Self.count(#"\.sheet\(\s*item:\s*\$"# + Self.escaped(state) + #"\b"#, root) == 1, "the network editor is presented by exactly one sheet")
        #expect(firstSheet.lowerBound == codexSheet.lowerBound, "the Codex compaction sheet stays the file's first .sheet(item:")
        #expect(claudeSheet.lowerBound < networkSheet.lowerBound, "the network sheet follows the Claude sheet")
        let nextAfterClaude = root.range(of: ".sheet(item:", range: claudeSheet.upperBound..<root.endIndex)
        #expect(nextAfterClaude?.lowerBound == networkSheet.lowerBound, "the network sheet is the next sheet after the Claude sheet")
    }

    // MARK: - N62: menu eligibility

    private static let eligibility = #"if\s+case\s+\.terminal\(let\s+([A-Za-z_][A-Za-z0-9_]*)\)\?\s*=\s*workspace\.runtime\(id:\s*paneID\)\s*,\s*\1\.cli\s*==\s*\.codex(?![A-Za-z0-9_])"#

    /// N62, D9. Fails if CodexNetworkAccessMenuItem's guard is not
    /// `if case .terminal(let s)? = workspace.runtime(id: paneID), s.cli == .codex`
    /// (names `.claude`, matches a non-terminal runtime, or tests another
    /// binding); offers its Button outside the guard or a second Button;
    /// renames the item away from the title the invalid-pane refusal tells
    /// the user to choose; calls anything but `onOpen(paneID)`; or reads
    /// selection or the command target.
    @Test func onlyCodexTerminalRowsOfferTheNetworkItem() throws {
        let good = "if case .terminal(let session)? = workspace.runtime(id: paneID), session.cli == .codex { Button(\"\(Self.menuTitle)\") { onOpen(paneID) } }"
        try #require(Self.matches(Self.eligibility, good))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: ".codex", with: ".claude")))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: ".codex", with: ".codexLike")))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: ".terminal", with: ".apiChat")))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: "session.cli", with: "other.cli")))
        try #require(try Self.buttonTitle(in: good) == Self.menuTitle)
        // Premise: the refusal constant (Signatures, real in the stub) names
        // the plan's menu title, so the cross-check below is meaningful.
        try #require(CodexNetworkAccessPolicy.invalidPaneSettingRefusal.contains("Choose \(Self.menuTitle) in this pane's sidebar menu"),
                     "premise: the invalid-pane refusal names the menu item")

        let menu = try Self.source("UI/CodexNetworkAccessMenuItem.swift", declaring: "struct CodexNetworkAccessMenuItem")
        let body = try #require(S.bracedBody(after: "var body: some View", in: menu), "scan premise: the menu item body exists")
        let guardRange = try #require(body.body.range(of: Self.eligibility, options: .regularExpression), "the current runtime must be a Codex terminal before offering the action")
        let guarded = try #require(S.bracedBody(after: String(body.body[guardRange]), in: body.body))
        let title = try #require(try Self.buttonTitle(in: guarded.body), "the guarded block offers a titled Button")
        #expect(title == Self.menuTitle || title == "Codex Network Access\\u{2026}", "the item is titled Codex Network Access\u{2026}")
        #expect(Self.compact(guarded.body).hasPrefix("Button(\"") && Self.compact(guarded.body).hasSuffix("){onOpen(paneID)}"),
                "the guarded Button only opens the editor for this row")
        #expect(!guarded.remainder.contains("Button("), "an unguarded sibling must not offer the action")
        #expect(S.balancedArguments(of: "Button(", in: menu).count == 1, "the file offers exactly one Button")
        #expect(!menu.contains("selectedPaneID") && !menu.contains("commandTargetPane") && !menu.contains("commandTargetWindowID"))
        #expect(!menu.contains(".claude"), "the network item never names Claude")
        #expect(Self.matches(#"let\s+onOpen:\s*\(PaneID\)\s*->\s*Void"#, menu))
        #expect(Self.matches(#"let\s+paneID:\s*PaneID\b"#, menu))
    }

    // MARK: - N63: the sheet

    /// N63 (layout and labels), Step 7. Fails if CodexNetworkAccessEditorSheet
    /// drops the "Codex Network Access" headline; loses the display name's
    /// secondary style, one-line middle truncation or help; renders the
    /// picker without the visible title "Network Access", without
    /// `.accessibilityLabel("Network Access")`, with hidden labels, bound to
    /// anything but `$model.selection`, or not as a radio group; offers
    /// other than the three tags (`.useDefault` labelled by
    /// `CodexNetworkAccessPolicy.defaultChoiceLabel(model.target.defaultMode)`,
    /// `.on` "On", `.off` "Off"); drops the launched-session line or renders
    /// it unwrapped; changes, drops or reorders any Step 7 disclosure;
    /// moves the error ahead of the disclosures; adds a text field; or
    /// carries Claude compaction wording.
    @Test func sheetRendersTheLabelledPickerAndDisclosuresInOrder() throws {
        let goodPicker = "Picker(\"Network Access\", selection: $model.selection) {\n Text(\"On\").tag(CodexNetworkAccessPaneSetting.on)\n }\n .pickerStyle(.radioGroup)\n .accessibilityLabel(\"Network Access\")\n Text(\"after\")"
        let parsed = try #require(Self.picker(titled: Self.sheetPickerTitle, in: goodPicker))
        try #require(Self.compact(parsed.arguments) == #""NetworkAccess",selection:$model.selection"#)
        try #require(parsed.chain == #".pickerStyle(.radioGroup).accessibilityLabel("NetworkAccess")"#)
        try #require(Self.tagArgument(after: Self.compact("Text(\"On\")"), in: Self.compact(parsed.content)) == "CodexNetworkAccessPaneSetting.on")
        try #require(Self.picker(titled: Self.sheetPickerTitle, in: goodPicker.replacingOccurrences(of: "Picker(\"Network Access\"", with: "Picker(\"Sandbox Network Access\"")) == nil)
        let bindingPicker = "Picker(\"Network Access\", selection: Binding(get: { a }, set: { b })) { Text(\"Off\") }"
        try #require(Self.picker(titled: Self.sheetPickerTitle, in: bindingPicker)?.content.contains("Text(\"Off\")") == true,
                     "premise: a closure in the selection argument is not taken for the content")
        let session = #"let\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*model\.currentSessionLine\s*\{\s*Text\(\s*\1\s*\)"#
        try #require(Self.matches(session, "if let line = model.currentSessionLine { Text(line) }"))
        try #require(!Self.matches(session, "if let line = model.currentSessionLine { Text(other) }"))

        let sheet = try Self.source("UI/CodexNetworkAccessEditorSheet.swift", declaring: "struct CodexNetworkAccessEditorSheet")
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet), "scan premise: the sheet body exists")
        let compactBody = Self.compact(body.body)
        try #require(!compactBody.isEmpty, "scan premise: the sheet body is not empty")

        let headline = body.body.range(of: "Text(\"\(Self.sheetHeadline)\")")
        #expect(headline != nil, "the sheet shows the Codex Network Access headline")

        let name = body.body.range(of: "Text(model.target.displayName)")
        #expect(name != nil, "the sheet shows the pane's display name")
        if let nameRange = compactBody.range(of: "Text(model.target.displayName)") {
            let chain = Self.modifierChain(String(compactBody[nameRange.upperBound...]))
            #expect(chain.contains(".secondary)") && chain.contains(".lineLimit(1)") && chain.contains(".truncationMode(.middle)")
                    && chain.contains(".help(model.target.displayName)"), "the name is secondary, one line, middle-truncated, with its full text as help")
        }

        let parsedPicker = Self.picker(titled: Self.sheetPickerTitle, in: body.body)
        #expect(parsedPicker != nil, "the sheet renders Picker(\"Network Access\", ...) with a content closure")
        if let picker = parsedPicker {
            #expect(Self.compact(picker.arguments) == #""NetworkAccess",selection:$model.selection"#, "the picker binds the model's selection")
            #expect(picker.chain.contains(#".accessibilityLabel("NetworkAccess")"#), "the picker carries the Network Access accessible name")
            #expect(picker.chain.contains(".pickerStyle(.radioGroup)"))
            let content = Self.compact(picker.content)
            #expect(S.balancedArguments(of: ".tag(", in: content).count == 3, "the picker offers exactly three choices")
            let defaultLabel = "Text(CodexNetworkAccessPolicy.defaultChoiceLabel(model.target.defaultMode))"
            #expect(Self.tagArgument(after: defaultLabel, in: content).map { Self.matches(#"^(CodexNetworkAccessPaneSetting)?\.useDefault$"#, $0) } == true,
                    "Default is labelled by defaultChoiceLabel and tagged .useDefault")
            #expect(Self.tagArgument(after: Self.compact("Text(\"On\")"), in: content).map { Self.matches(#"^(CodexNetworkAccessPaneSetting)?\.on$"#, $0) } == true,
                    "On is tagged .on")
            #expect(Self.tagArgument(after: Self.compact("Text(\"Off\")"), in: content).map { Self.matches(#"^(CodexNetworkAccessPaneSetting)?\.off$"#, $0) } == true,
                    "Off is tagged .off")
        }
        #expect(S.balancedArguments(of: "Picker(", in: body.body).count == 1, "the sheet renders exactly one picker")
        #expect(S.balancedArguments(of: "TextField(", in: body.body).isEmpty && S.balancedArguments(of: "SecureField(", in: body.body).isEmpty)
        #expect(!sheet.contains(".labelsHidden()"), "the picker keeps its visible label")

        let sessionLine = body.body.range(of: session, options: .regularExpression)
        #expect(sessionLine != nil, "the launched-session line renders the unwrapped currentSessionLine")

        var anchors: [(String, Range<String.Index>?)] = [
            ("headline", headline),
            ("display name", name),
            ("picker", body.body.range(of: "Picker(\"\(Self.sheetPickerTitle)\"")),
            ("session line", sessionLine),
        ]
        for (index, text) in Self.sheetDisclosures.enumerated() {
            let range = body.body.range(of: "Text(\"\(text)\")")
            #expect(range != nil, "Step 7 disclosure \(index + 5) must be rendered verbatim")
            anchors.append(("disclosure \(index + 5)", range))
        }
        anchors.append(("error", body.body.range(of: "if let error = model.error")))
        anchors.append(("Cancel", body.body.range(of: "Button(\"Cancel\")")))
        anchors.append(("Save & Restart", body.body.range(of: "Button(\"Save & Restart\")")))
        var previous: (String, Range<String.Index>)?
        for (label, range) in anchors {
            guard let range else { continue }
            if let previous {
                #expect(previous.1.upperBound <= range.lowerBound, "\(label) must follow \(previous.0) (Step 7 order)")
            }
            previous = (label, range)
        }

        for claudeOnly in ["Tokens", "Use Claude Default", "CLAUDE_", "Auto-Compaction", "useClaudeDefault"] {
            #expect(!sheet.contains(claudeOnly), "the network sheet must not carry Claude compaction wording")
        }
    }

    /// N63 (actions), Step 7. Fails if Save & Restart dismisses outside a
    /// successful `model.save()` or loses `.defaultAction`; Cancel applies,
    /// saves or changes the selection, or loses `.cancelAction`; the error
    /// renders the raw error instead of `error.editorMessage`; or an
    /// `.onChange(` could apply on edit.
    @Test func sheetDismissesOnlyOnSuccessAndShowsTypedErrors() throws {
        let good = "Button(\"Save & Restart\") { if model.save() { dismiss() } }"
        let goodAction = try #require(S.bracedBody(after: "Button(\"Save & Restart\")", in: good))
        let goodSuccess = try #require(S.bracedBody(after: "if model.save()", in: goodAction.body))
        try #require(goodSuccess.body.contains("dismiss()") && !goodSuccess.remainder.contains("dismiss()"))
        try #require(S.bracedBody(after: "if model.save()", in: "dismiss(); _ = model.save()") == nil)

        let sheet = try Self.source("UI/CodexNetworkAccessEditorSheet.swift", declaring: "struct CodexNetworkAccessEditorSheet")
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet), "scan premise: the sheet body exists")
        let compactBody = Self.compact(body.body)
        try #require(!compactBody.isEmpty, "scan premise: the sheet body is not empty")

        let save = try #require(S.bracedBody(after: "Button(\"Save & Restart\")", in: body.body), "the Save & Restart button exists")
        let success = try #require(S.bracedBody(after: "if model.save()", in: save.body), "dismissal is conditional on a successful save")
        #expect(success.body.contains("dismiss()"), "a successful save dismisses")
        #expect(!success.remainder.contains("dismiss()"), "a failed save leaves the sheet open")
        let cancel = try #require(S.bracedBody(after: "Button(\"Cancel\")", in: body.body), "the Cancel button exists")
        #expect(cancel.body.contains("dismiss()"), "Cancel dismisses")
        #expect(!cancel.body.contains("model.save(") && !cancel.body.contains("apply(") && !cancel.body.contains("model.selection"), "Cancel applies nothing")
        #expect(compactBody.contains(#"Button("Cancel"){dismiss()}.keyboardShortcut(.cancelAction)"#))
        #expect(compactBody.contains(#"Button("Save&Restart"){ifmodel.save(){dismiss()}}.keyboardShortcut(.defaultAction)"#))
        #expect(S.balancedArguments(of: "Button(", in: body.body).count == 2, "the sheet offers only Cancel and Save & Restart")

        let error = try #require(S.bracedBody(after: "if let error = model.error", in: body.body), "typed errors remain visible inside the sheet")
        #expect(Self.compact(error.body).hasPrefix("Text(error.editorMessage)"), "render the friendly message")
        #expect(!error.body.contains("String(describing:") && !error.body.contains(#"Text("\(error)")"#))
        #expect(!body.body.contains(".onChange("), "changing the selection must not trigger an apply")
    }

    // MARK: - N64: Settings

    /// N64 (SettingsView half), D10. Fails if SettingsView does not hold
    /// `let codexNetworkAccess: CodexNetworkAccessSettings` and
    /// `let codexPanesUsingPreviousNetworkDefault: () -> Int`; leaves the
    /// Codex tab out; renders it before Usage or with another argument;
    /// labels it other than `Label("Codex", systemImage: "hexagon")`; tags
    /// it other than `.tag(SettingsTab.codex)`; adds a tab after it; or
    /// reads `workspace.` itself.
    @Test func settingsHostsTheCodexTabAfterUsage() throws {
        let raw = try Self.source("UI/SettingsView.swift", declaring: "struct SettingsView")
        let squeezed = Self.compact(raw)
        try #require(squeezed.contains("letusageThresholds:UsageThresholdSettings"), "scan premise: SettingsView holds the usage store")
        let usage = try #require(squeezed.range(of: ".tag(SettingsTab.usage)"), "scan premise: the Usage tab is tagged")

        #expect(squeezed.contains("letcodexNetworkAccess:CodexNetworkAccessSettings"), "SettingsView holds the Codex settings model as a value")
        #expect(squeezed.contains("letcodexPanesUsingPreviousNetworkDefault:()->Int"), "SettingsView holds the running-pane count as a closure")
        let tab = "CodexSettingsView(settings:codexNetworkAccess,affectedRunningPaneCount:codexPanesUsingPreviousNetworkDefault)"
            + ".tabItem{Label(\"Codex\",systemImage:\"hexagon\")}.tag(SettingsTab.codex)"
        let codex = squeezed.range(of: tab)
        #expect(codex != nil, "SettingsView renders the Codex tab with its label, symbol and tag")
        if let codex {
            #expect(usage.upperBound <= codex.lowerBound, "the Codex tab follows the Usage tab")
            #expect(squeezed.range(of: ".tag(SettingsTab.", range: codex.upperBound..<squeezed.endIndex) == nil, "the Codex tab is the last tab")
        }
        #expect(!raw.contains("workspace."), "SettingsView reads workspace.")
    }

    /// N64 (KlassTermApp half). Fails if the one `SettingsView(` call in
    /// KlassTermApp passes anything but
    /// `appDelegate.workspace.codexNetworkAccessSettings` (the store the
    /// workspace's launches read) or a closure other than
    /// `{ appDelegate.workspace.codexPanesUsingPreviousNetworkDefault() }`.
    @Test func appPassesTheWorkspaceCodexSettingsToSettings() throws {
        let app = try Self.source("KlassTermApp.swift", declaring: "struct KlassTermApp")
        let calls = S.balancedArguments(of: "SettingsView(", in: app).filter { $0.contains("setAutoDeliverDefault:") }
        let call = try #require(calls.first, "scan premise: KlassTermApp builds SettingsView(")
        try #require(calls.count == 1, "scan premise: exactly one SettingsView( call")
        let squeezed = Self.compact(call)
        try #require(squeezed.contains("usageThresholds:appDelegate.workspace.usageThresholds"), "scan premise: the call passes the usage store")
        #expect(squeezed.contains("codexNetworkAccess:appDelegate.workspace.codexNetworkAccessSettings"))
        #expect(squeezed.contains("codexPanesUsingPreviousNetworkDefault:{appDelegate.workspace.codexPanesUsingPreviousNetworkDefault()}"))
    }

    /// N64 (CodexSettingsView), D4, SP8. Fails if CodexSettingsView drops
    /// the visible "Sandbox Network Access" picker title or hides it; reads
    /// or writes the default other than through `settings.currentDefault`
    /// and `settings.setDefault(`; offers other than the three options
    /// "Use Codex Settings", "On", "Off" tagged with their modes; is not
    /// `.disabled(settings.isReadOnly)` (or disables unconditionally);
    /// stops reading `affectedRunningPaneCount()`; changes any Step 7
    /// caption, including the singular "previous value" and the
    /// `count == 1` plural switch; shows the invalid, read-only or
    /// persistence caption outside its condition; drops the workspace-write
    /// applicability text; or reaches `workspace.`.
    ///
    /// Amendment 1. A6 (finding 1): fails if the invalid caption still says
    /// "until you choose a value" (a remedy the read-only picker cannot take)
    /// or is not the replacement literal. A11 (finding 2): fails if
    /// CodexSettingsView has no `if settings.storedDefaultIsUnreadable` block
    /// holding exactly the read-failure caption, spells it more than once,
    /// places it after the invalid block, drops `.onAppear { settings.reload() }`
    /// (the tab would never retry), or moves the save-failure caption off its
    /// `lastError` anchor. A16 (finding 5): fails if the daemon caption is
    /// missing, spelled twice, placed outside the span between the default
    /// caption and the running-pane caption, or shown only under an
    /// `if settings.` condition.
    @Test func codexSettingsViewRendersALabelledPickerAndGatedCaptions() throws {
        let goodCaption = #""Applies to panes started or restarted after a change. \(count) running \(count == 1 ? "pane uses" : "panes use") the previous value.""#
        try #require(try Self.firstCapture(Self.runningPaneCaption, goodCaption) == "count")
        try #require(try Self.firstCapture(Self.runningPaneCaption, goodCaption.replacingOccurrences(of: "previous value.", with: "previous values.")) == nil)
        try #require(try Self.firstCapture(Self.runningPaneCaption, goodCaption.replacingOccurrences(of: "count == 1 ?", with: "other == 1 ?")) == nil)
        let goodPicker = "Picker(\"Sandbox Network Access\", selection: Binding(get: { settings.currentDefault }, set: { m in if let m { _ = settings.setDefault(m) } })) {\n Text(\"Use Codex Settings\").tag(Optional(CodexNetworkAccessMode.codexSettings))\n }\n .disabled(settings.isReadOnly)"
        let parsed = try #require(Self.picker(titled: Self.settingsPickerTitle, in: goodPicker))
        try #require(parsed.chain == ".disabled(settings.isReadOnly)")
        try #require(Self.tagArgument(after: Self.compact("Text(\"Use Codex Settings\")"), in: Self.compact(parsed.content)) == "Optional(CodexNetworkAccessMode.codexSettings)")
        // Amendment 1 controls: the reload pattern and the conditional-body
        // finder, each with a positive and a negative literal.
        try #require(Self.matches(Self.reloadOnAppear, "Form { }\n .padding()\n .onAppear { settings.reload() }"))
        try #require(!Self.matches(Self.reloadOnAppear, ".onAppear { }"))
        try #require(!Self.matches(Self.reloadOnAppear, ".onAppear { settings.reloadAll() }"))
        let gatedControl = "Form { if settings.isReadOnly {\n Text(\"X\") }\n Text(\"Y\") }"
        let gatedBodies = try Self.settingsConditionalBodies(in: gatedControl)
        try #require(gatedBodies.count == 1 && gatedBodies.contains { $0.contains("\"X\"") })
        try #require(!gatedBodies.contains { $0.contains("\"Y\"") })

        let view = try Self.source("UI/CodexSettingsView.swift", declaring: "struct CodexSettingsView")
        let body = try #require(S.bracedBody(after: "var body: some View", in: view), "scan premise: the view body exists")
        try #require(!Self.compact(body.body).isEmpty, "scan premise: the view body is not empty")

        #expect(Self.matches(#"let\s+settings:\s*CodexNetworkAccessSettings\b"#, view))
        #expect(Self.matches(#"let\s+affectedRunningPaneCount:\s*\(\)\s*->\s*Int\b"#, view))
        #expect(Self.matches(#"(?<![A-Za-z0-9_])Form\s*\{"#, body.body), "the settings render in a Form")

        let picker = Self.picker(titled: Self.settingsPickerTitle, in: body.body)
        #expect(picker != nil, "the view renders Picker(\"Sandbox Network Access\", ...) with a content closure")
        if let picker {
            #expect(picker.chain.contains(".disabled(settings.isReadOnly)"), "the picker is disabled exactly when settings are read-only")
            let content = Self.compact(picker.content)
            #expect(S.balancedArguments(of: ".tag(", in: content).count == 3, "the picker offers exactly three options")
            #expect(Self.tagArgument(after: Self.compact("Text(\"Use Codex Settings\")"), in: content).map { Self.matches(#"\.codexSettings(?![A-Za-z0-9_])"#, $0) } == true,
                    "Use Codex Settings is tagged with .codexSettings")
            #expect(Self.tagArgument(after: Self.compact("Text(\"On\")"), in: content).map { Self.matches(#"\.on(?![A-Za-z0-9_])"#, $0) } == true,
                    "On is tagged with .on")
            #expect(Self.tagArgument(after: Self.compact("Text(\"Off\")"), in: content).map { Self.matches(#"\.off(?![A-Za-z0-9_])"#, $0) } == true,
                    "Off is tagged with .off")
        }
        #expect(S.balancedArguments(of: "Picker(", in: view).count == 1, "the view renders exactly one picker")
        #expect(!view.contains(".labelsHidden()"), "the picker keeps its visible label, which is also its accessible name")
        #expect(view.contains("settings.currentDefault"), "the selection reads the settings model")
        #expect(view.contains("settings.setDefault("), "a choice writes through the settings model")
        #expect(view.contains("affectedRunningPaneCount()"), "the caption reads the live running-pane count")

        #expect(view.contains("\"\(Self.settingsDefaultCaption)\""), "the Use Codex Settings caption is verbatim")
        #expect(try Self.firstCapture(Self.runningPaneCaption, view) != nil, "the running-pane caption is verbatim, with the count == 1 plural switch")
        #expect(view.contains("\"\(Self.applicabilityText)\""), "the workspace-write applicability text is verbatim")

        let invalid = S.bracedBody(after: "if settings.storedDefaultIsInvalid", in: body.body)
        #expect(invalid?.body.contains("\"\(Self.settingsInvalidCaption)\"") == true, "the invalid caption shows only when the stored default is invalid")
        #expect(!view.contains("until you choose a value"), "the invalid caption no longer promises a choice the read-only picker cannot take")
        let unread = S.bracedBody(after: "if settings.storedDefaultIsUnreadable", in: body.body)
        #expect(unread?.body.contains("\"\(Self.settingsUnreadCaption)\"") == true, "the read-failure caption shows only when the stored default is unreadable")
        if let unreadAt = body.body.range(of: "if settings.storedDefaultIsUnreadable"),
           let invalidAt = body.body.range(of: "if settings.storedDefaultIsInvalid") {
            #expect(unreadAt.lowerBound < invalidAt.lowerBound, "the read-failure caption precedes the invalid caption")
        } else {
            Issue.record("the view has both an unreadable block and an invalid block")
        }
        #expect(Self.matches(Self.reloadOnAppear, view), "the tab re-reads the stored default when it appears")
        #expect(view.components(separatedBy: "\"\(Self.settingsDaemonCaption)\"").count == 2, "the daemon caption is spelled exactly once")
        if let defaultAt = body.body.range(of: "\"\(Self.settingsDefaultCaption)\""),
           let daemonAt = body.body.range(of: "\"\(Self.settingsDaemonCaption)\""),
           let runningAt = body.body.range(of: "\"Applies to panes started or restarted after a change.") {
            #expect(defaultAt.upperBound <= daemonAt.lowerBound, "the daemon caption follows the default caption")
            #expect(daemonAt.upperBound <= runningAt.lowerBound, "the daemon caption precedes the running-pane caption")
            if defaultAt.upperBound <= daemonAt.lowerBound {
                #expect(!body.body[defaultAt.upperBound..<daemonAt.lowerBound].contains("if "), "no condition opens between the default caption and the daemon caption")
            }
        } else {
            Issue.record("the view body holds the default caption, the daemon caption and the running-pane caption")
        }
        let conditionalBodies = try Self.settingsConditionalBodies(in: body.body)
        #expect(conditionalBodies.count >= 4, "scan premise: the unreadable, invalid, read-only and persistence blocks were found")
        #expect(!conditionalBodies.contains { $0.contains(Self.settingsDaemonCaption) }, "the daemon caption is unconditional")
        let readOnly = S.bracedBody(after: "if settings.isReadOnly", in: body.body)
        #expect(readOnly?.body.contains("\"\(Self.settingsReadOnlyCaption)\"") == true, "the read-only caption shows only when settings are read-only")
        let persistenceAnchors = [
            "if settings.lastError == .persistenceFailed",
            "if settings.lastError == CodexNetworkAccessError.persistenceFailed",
            "if case .persistenceFailed? = settings.lastError",
        ]
        let persistence = persistenceAnchors.lazy.compactMap { S.bracedBody(after: $0, in: body.body) }.first
        #expect(persistence?.body.contains("\"\(Self.settingsPersistenceCaption)\"") == true, "the save-failure caption shows only after a persistence failure")
        for caption in [Self.settingsInvalidCaption, Self.settingsReadOnlyCaption, Self.settingsPersistenceCaption, Self.settingsUnreadCaption] {
            #expect(view.components(separatedBy: "\"\(caption)\"").count == 2, "each conditional caption is spelled exactly once")
        }
        if let invalidAt = body.body.range(of: "if settings.storedDefaultIsInvalid"),
           let readOnlyAt = body.body.range(of: "if settings.isReadOnly") {
            #expect(invalidAt.lowerBound < readOnlyAt.lowerBound, "the invalid caption precedes the read-only caption")
        }
        #expect(!view.contains("workspace."), "CodexSettingsView reaches the workspace")
    }

    // MARK: - SP16

    /// SP16. Fails if the network-access store, the Settings model, the
    /// workspace extension or the Settings view keeps this state anywhere
    /// but the app's GRDB database: a `UserDefaults` or `@AppStorage`
    /// default, a `FileManager` write, or a `config.toml`, `~/.codex` or
    /// `CODEX_HOME` write. The paired positives fail if the store never
    /// names the v21 table and `appState` column (D6), the Settings model
    /// stops reading and writing through its store, or the view stops
    /// writing through the Settings model.
    @Test func networkAccessStateStaysInsideTheAppDatabase() throws {
        let forbiddenEverywhere = ["UserDefaults", "@AppStorage", "FileManager"]
        let forbiddenOutsideTheView = forbiddenEverywhere + ["config.toml", "~/.codex", "CODEX_HOME"]

        let store = try Self.source("Store/CodexNetworkAccessStore.swift", declaring: "struct GRDBCodexNetworkAccessStore")
        let settings = try Self.source("Workspace/CodexNetworkAccessSettings.swift", declaring: "final class CodexNetworkAccessSettings")
        let workspace = try Self.source("Workspace/PaneWorkspace+CodexNetworkAccess.swift", declaring: "extension PaneWorkspace")
        for (path, text) in [("store", store), ("settings model", settings), ("workspace extension", workspace)] {
            for token in forbiddenOutsideTheView {
                #expect(!text.contains(token), "the \(path) file must not use \(token)")
            }
        }
        #expect(store.contains("paneCodexNetworkAccess"), "the store reads and writes the v21 pane table")
        #expect(store.contains("codexNetworkAccessDefault"), "the store reads and writes the appState default column")
        #expect(settings.contains("store.readDefault("), "the Settings model reads the default through its store")
        #expect(settings.contains("store.setDefault("), "the Settings model writes the default through its store")

        let view = try Self.source("UI/CodexSettingsView.swift", declaring: "struct CodexSettingsView")
        for token in forbiddenEverywhere {
            #expect(!view.contains(token), "the Settings view must not use \(token)")
        }
        #expect(view.contains("settings.setDefault("), "the Settings view writes only through the Settings model")
    }
}
