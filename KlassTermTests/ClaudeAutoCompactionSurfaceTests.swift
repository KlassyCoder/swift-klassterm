import Foundation
import Testing
@testable import KlassTerm

/// Source evidence for R46-R48, not native rendering evidence (M4, M5).
/// Every scan first requires its exact production file, a non-empty
/// comment-stripped text and the declaring type, so a missing file is an
/// assertion failure and an absence check can never pass on nothing. Each
/// pattern is pinned in its combined spelling inside its own block, with a
/// literal positive and negative control.
@MainActor
@Suite("Claude auto-compaction surfaces (B6)")
struct ClaudeAutoCompactionSurfaceTests {
    private typealias S = AIProviderSettingsSourceScanTests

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

    private static func firstCapture(_ pattern: String, _ text: String) throws -> String? {
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func compact(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private static let codexRowCall = #"CodexAutoCompactionMenuItem\(\s*workspace:\s*workspace\s*,\s*paneID:\s*row\.id\s*,\s*onOpen:\s*onSetCodexAutoCompaction\s*\)"#
    private static let claudeRowCall = #"ClaudeAutoCompactionMenuItem\(\s*workspace:\s*workspace\s*,\s*paneID:\s*row\.id\s*,\s*onOpen:\s*onSetClaudeAutoCompaction\s*\)"#
    /// The Claude item directly follows the Codex item (D7).
    private static let adjacentRowCalls = codexRowCall + #"\s*"# + claudeRowCall
    private static let eligibility = #"if\s+case\s+\.terminal\(let\s+([A-Za-z_][A-Za-z0-9_]*)\)\?\s*=\s*workspace\.runtime\(id:\s*paneID\)\s*,\s*\1\.cli\s*==\s*\.claude"#

    private static func sheetPattern(state: String) -> String {
        #"\.sheet\(\s*item:\s*\$"# + NSRegularExpression.escapedPattern(for: state)
            + #"\s*,\s*onDismiss:\s*\{\s*focusToken\s*\+=\s*1\s*\}\s*\)\s*\{\s*([A-Za-z_][A-Za-z0-9_]*)\s+in\s+ClaudeAutoCompactionEditorSheet\(\s*model:\s*\1\s*\)"#
    }

    /// R46, SP8. Fails if WorkstreamRailView's row `.contextMenu` does not
    /// construct ClaudeAutoCompactionMenuItem with `paneID: row.id` and
    /// `onSetClaudeAutoCompaction` directly after the Codex item, or the rail
    /// lacks the callback declaration; if ConsoleRootView's editor is not a
    /// per-window `@State` optional, its `.sheet(item:` lacks the
    /// `onDismiss { focusToken += 1 }` focus return, precedes the Codex sheet
    /// (the Codex surface suite reads the file's first `.sheet(item:`), or the
    /// opener begins from selection or the command target instead of the
    /// bound row ID and `windowID`, captures workspace strongly, applies to
    /// another target, or drops the failure notice.
    @Test func rowMenuAndWindowSheetAreWired() throws {
        let codex = "CodexAutoCompactionMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetCodexAutoCompaction)"
        let good = "ClaudeAutoCompactionMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetClaudeAutoCompaction)"
        try #require(Self.matches(Self.adjacentRowCalls, "\(codex)\n    \(good)"))
        try #require(!Self.matches(Self.adjacentRowCalls, "\(codex)\n    \(good.replacingOccurrences(of: "row.id", with: "PaneID()"))"))
        try #require(!Self.matches(Self.adjacentRowCalls, "\(codex)\n Other()\n \(good)"))
        try #require(!Self.matches(Self.adjacentRowCalls, "\(good)\n    \(codex)"))
        let goodSheet = ".sheet(item: $claudeEditor, onDismiss: {\n focusToken += 1\n }) { model in\n ClaudeAutoCompactionEditorSheet(model: model)\n }"
        try #require(Self.matches(Self.sheetPattern(state: "claudeEditor"), goodSheet))
        try #require(!Self.matches(Self.sheetPattern(state: "claudeEditor"), goodSheet.replacingOccurrences(of: "focusToken += 1", with: "")))

        let rail = try Self.source("UI/WorkstreamRailView.swift", declaring: "struct WorkstreamRailView")
        let contexts = PaneActionSurfacesScanTests.blocks(after: ".contextMenu", in: rail)
        let context = try #require(contexts.first(where: { $0.contains("PaneActionMenuItems(") }), "scan premise: the shared pane-action row menu exists")
        try #require(Self.matches(Self.codexRowCall, context), "scan premise: the Codex item is in the scanned row menu")
        #expect(Self.matches(Self.adjacentRowCalls, context), "the row menu must offer the Claude item, carrying row.id, directly after the Codex item")
        #expect(Self.matches(#"let\s+onSetClaudeAutoCompaction:\s*\(PaneID\)\s*->\s*Void"#, rail))

        let root = try Self.source("UI/ConsoleRootView.swift", declaring: "struct ConsoleRootView")
        let statePattern = #"@State\s+private\s+var\s+([A-Za-z_][A-Za-z0-9_]*):\s*ClaudeAutoCompactionEditorModel\?"#
        try #require(try Self.firstCapture(statePattern, "@State private var editor: ClaudeAutoCompactionEditorModel?") == "editor")
        try #require(try Self.firstCapture(statePattern, "private var editor: ClaudeAutoCompactionEditorModel?") == nil)
        let state = try #require(try Self.firstCapture(statePattern, root), "the originating root must own its optional per-presentation Claude editor")
        let codexState = try #require(try Self.firstCapture(#"@State\s+private\s+var\s+([A-Za-z_][A-Za-z0-9_]*):\s*CodexAutoCompactionEditorModel\?"#, root), "scan premise: the Codex editor state exists")

        let claudeSheet = try #require(root.range(of: Self.sheetPattern(state: state), options: .regularExpression),
                                       "the Claude sheet presents its editor and returns focus on dismissal")
        let codexSheet = try #require(root.range(of: #"\.sheet\(\s*item:\s*\$"# + NSRegularExpression.escapedPattern(for: codexState), options: .regularExpression),
                                      "scan premise: the Codex sheet exists")
        let firstSheet = try #require(root.range(of: ".sheet(item:"), "scan premise: the root has a sheet")
        #expect(codexSheet.lowerBound < claudeSheet.lowerBound, "the Claude sheet follows the Codex sheet")
        #expect(firstSheet.lowerBound == codexSheet.lowerBound, "the Codex sheet stays the file's first .sheet(item:")

        let opener = try #require(S.bracedBody(after: "onSetClaudeAutoCompaction:", in: root), "the rail constructor supplies the Claude opening callback")
        let rowID = try #require(try Self.firstCapture(#"^\s*([A-Za-z_][A-Za-z0-9_]*)\s+in"#, opener.body), "the callback binds the row's actual pane ID")
        #expect(Self.matches(#"workspace\.beginClaudeAutoCompactionEdit\(\s*paneID:\s*"# + NSRegularExpression.escapedPattern(for: rowID) + #"\s*,\s*inWindow:\s*windowID\s*\)"#, opener.body))
        let captured = try #require(try Self.firstCapture(#"ClaudeAutoCompactionEditorModel\(\s*target:\s*([A-Za-z_][A-Za-z0-9_]*)"#, opener.body), "the callback creates a new model from a captured target")
        #expect(Self.matches(NSRegularExpression.escapedPattern(for: state) + #"\s*=\s*ClaudeAutoCompactionEditorModel\(\s*target:"#, opener.body), "the new model is assigned to this window's Claude editor state")
        #expect(Self.matches(#"workspace\.applyClaudeAutoCompaction\(\s*"# + NSRegularExpression.escapedPattern(for: captured) + #"\s*,\s*windowTokens:"#, opener.body))
        #expect(opener.body.contains("[weak workspace]"))
        #expect(Self.matches(#"workspace\.setClaudeAutoCompactionEditorNotice\(\s*inWindow:\s*windowID\s*,\s*to:\s*error\.editorMessage\s*\)"#, opener.body))
        for forbidden in ["selectedPaneID", "commandTargetPane", "commandTargetWindowID", "PaneID()"] {
            #expect(!opener.body.contains(forbidden))
        }
        for forbidden in ["workspace.selectedPaneID", "workspace.commandTargetPane", "workspace.commandTargetWindowID"] {
            #expect(!root.contains(forbidden))
        }
    }

    /// R47, SP10. Fails if ClaudeAutoCompactionMenuItem's guard names `.codex`
    /// instead of `.claude`, matches a non-terminal runtime, reads selection
    /// or the command target, or offers the Button outside the guard.
    /// The Codex item's own `.codex` guard is checked alongside (R49), so
    /// a merged or swapped guard fails here too.
    @Test func onlyClaudeTerminalRowsOfferAction() throws {
        let good = "if case .terminal(let session)? = workspace.runtime(id: paneID), session.cli == .claude { Button(\"Set Auto-Compaction Threshold…\") { onOpen(paneID) } }"
        try #require(Self.matches(Self.eligibility, good))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: ".claude", with: ".codex")))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: ".terminal", with: ".apiChat")))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: "session.cli", with: "other.cli")))

        let menu = try Self.source("UI/ClaudeAutoCompactionMenuItem.swift", declaring: "struct ClaudeAutoCompactionMenuItem")
        let body = try #require(S.bracedBody(after: "var body: some View", in: menu), "scan premise: the menu item body exists")
        let guardRange = try #require(body.body.range(of: Self.eligibility, options: .regularExpression), "the current runtime must be a Claude terminal before offering the action")
        let guarded = try #require(S.bracedBody(after: String(body.body[guardRange]), in: body.body))
        #expect(guarded.body.contains("Button(\"Set Auto-Compaction Threshold…\")"))
        #expect(guarded.body.contains("onOpen(paneID)"))
        #expect(!guarded.remainder.contains("Button("), "an unguarded sibling must not offer the action")
        #expect(!menu.contains("selectedPaneID") && !menu.contains("commandTargetPane"))
        #expect(Self.matches(#"let\s+onOpen:\s*\(PaneID\)\s*->\s*Void"#, menu))

        let codexMenu = try Self.source("UI/CodexAutoCompactionMenuItem.swift", declaring: "struct CodexAutoCompactionMenuItem")
        #expect(Self.matches(#"\.terminal\(let\s+([A-Za-z_][A-Za-z0-9_]*)\)\?\s*=\s*workspace\.runtime\(id:\s*paneID\)\s*,\s*\1\.cli\s*==\s*\.codex"#, codexMenu))
        #expect(!codexMenu.contains(".claude"))
    }

    /// R48 (amended by A6). Fails if ClaudeAutoCompactionEditorSheet drops
    /// the PCT disclosure or places it anywhere but directly after the
    /// window-variable text and before the error (finding 3: D3 passes
    /// `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` from KlassTerm's own Environment
    /// settings, and it can move compaction below 100000). Also fails if it
    /// drops the visible
    /// Tokens label or its accessibility label, binds a second field or
    /// another property, dismisses outside a successful save or default,
    /// makes Cancel apply anything, renders the raw error instead of
    /// `error.editorMessage`, changes any Step 7 text, reuses the Codex
    /// wording, loses the display name's truncation and help, swaps the
    /// keyboard shortcuts, or adds an `.onChange(` that could apply on edit.
    @Test func sheetLabelsActionsErrorsAndDisclosuresAreRendered() throws {
        let good = "Button(\"Save & Restart\") { if model.save() { dismiss() } }"
        let goodAction = try #require(S.bracedBody(after: "Button(\"Save & Restart\")", in: good))
        let goodSuccess = try #require(S.bracedBody(after: "if model.save()", in: goodAction.body))
        try #require(goodSuccess.body.contains("dismiss()") && !goodSuccess.remainder.contains("dismiss()"))
        try #require(S.bracedBody(after: "if model.save()", in: "dismiss(); _ = model.save()") == nil)

        let sheet = try Self.source("UI/ClaudeAutoCompactionEditorSheet.swift", declaring: "struct ClaudeAutoCompactionEditorSheet")
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet), "scan premise: the sheet body exists")
        let compactBody = Self.compact(body.body)
        try #require(!compactBody.isEmpty)

        #expect(body.body.contains("Text(\"Set Auto-Compaction Threshold\")"))
        #expect(compactBody.contains(#"Text("Tokens")TextField("",text:$model.tokenText).accessibilityLabel("Tokens")"#),
                "the single field sits beside its visible label and carries the same accessible name")
        let fields = S.balancedArguments(of: "TextField(", in: body.body)
        try #require(fields.count == 1, "the sheet renders exactly one token input")
        #expect(S.balancedArguments(of: "SecureField(", in: body.body).isEmpty)

        let nameRange = try #require(compactBody.range(of: "Text(model.target.displayName)"), "the sheet shows the pane's display name")
        let afterName = String(compactBody[nameRange.upperBound...])
        let nameChain = afterName.components(separatedBy: "HStack").first ?? ""
        #expect(nameChain.contains(".lineLimit(1)") && nameChain.contains(".truncationMode(.middle)")
                && nameChain.contains(".help(model.target.displayName)"), "the name is one line, middle-truncated, with its full text as help")

        let disclosures = [
            "Claude Code auto-compact window, from 100000 through 1000000 tokens. Claude Code compacts shortly before the window fills: a 400000-token window compacts at about 367000 tokens. The window is capped at the model's context window.",
            "Use Claude Default follows Claude Code's own settings, such as /autocompact and autoCompactWindow, without a KlassTerm override.",
            "Saving restarts this session immediately, including during a turn. Inactive panes save for their next Resume; panes without a saved conversation ID save for their next start.",
            "While this override is set, a CLAUDE_CODE_AUTO_COMPACT_WINDOW variable from KlassTerm's Environment settings is not passed to this pane. The same variable set in Claude Code's own settings still takes precedence, and the window has no effect when Claude Code's auto-compact is turned off. Requires Claude Code 2.1.221 or later.",
            "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, set in KlassTerm's Environment settings or in Claude Code's own settings, still applies and can make Claude Code compact earlier inside this window, even below 100000 tokens.",
        ]
        var lastOffset = body.body.startIndex
        for text in disclosures {
            let range = body.body.range(of: "Text(\"\(text)\")")
            #expect(range != nil, "Step 7 disclosure text must be rendered verbatim")
            if let range {
                #expect(range.lowerBound >= lastOffset, "Step 7 disclosures appear in plan order")
                lastOffset = range.upperBound
            }
        }
        // A6: the PCT text is the last disclosure, directly after the
        // window-variable text, with only its `.font(.callout)` between
        // them, and before the error.
        let pctText = "Text(\"CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, set in KlassTerm's Environment settings or in Claude Code's own settings, still applies and can make Claude Code compact earlier inside this window, even below 100000 tokens.\")"
        let windowText = "Text(\"While this override is set, a CLAUDE_CODE_AUTO_COMPACT_WINDOW variable from KlassTerm's Environment settings is not passed to this pane. The same variable set in Claude Code's own settings still takes precedence, and the window has no effect when Claude Code's auto-compact is turned off. Requires Claude Code 2.1.221 or later.\")"
        #expect(compactBody.contains(Self.compact(windowText + ".font(.callout)" + pctText + ".font(.callout)")),
                "the PCT disclosure directly follows the window-variable disclosure, both as callout text")
        if let pct = body.body.range(of: pctText), let errorBlock = body.body.range(of: "if let error = model.error") {
            #expect(pct.upperBound <= errorBlock.lowerBound, "the PCT disclosure precedes the error text")
        } else {
            Issue.record("the PCT disclosure and the error block must both be rendered in the sheet body")
        }

        for codexOnly in ["Use Codex Default", "Codex configuration", "background server", "useCodexDefault"] {
            #expect(!sheet.contains(codexOnly), "the Claude sheet must not carry Codex wording")
        }

        for (title, operation) in [("Save & Restart", "save"), ("Use Claude Default", "useClaudeDefault")] {
            let action = try #require(S.bracedBody(after: "Button(\"\(title)\")", in: body.body), "the \(title) button exists")
            let success = try #require(S.bracedBody(after: "if model.\(operation)()", in: action.body), "dismissal is conditional on a successful \(operation)")
            #expect(success.body.contains("dismiss()"))
            #expect(!success.remainder.contains("dismiss()"), "failure leaves the sheet open")
        }
        let cancel = try #require(S.bracedBody(after: "Button(\"Cancel\")", in: body.body), "the Cancel button exists")
        #expect(cancel.body.contains("dismiss()"))
        #expect(!cancel.body.contains("model.save(") && !cancel.body.contains("model.useClaudeDefault(") && !cancel.body.contains("apply("))
        #expect(compactBody.contains(#"Button("Cancel"){dismiss()}.keyboardShortcut(.cancelAction)"#))
        #expect(compactBody.contains(#"Button("Save&Restart"){ifmodel.save(){dismiss()}}.keyboardShortcut(.defaultAction)"#))

        let error = try #require(S.bracedBody(after: "if let error = model.error", in: body.body), "typed errors remain visible inside the sheet")
        #expect(Self.compact(error.body).hasPrefix("Text(error.editorMessage)"), "render the friendly message")
        #expect(!error.body.contains("String(describing:") && !error.body.contains(#"Text("\(error)")"#))
        #expect(!body.body.contains(".onChange("), "editing the input must not trigger an apply")
    }
}
