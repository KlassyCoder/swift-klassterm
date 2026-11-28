import Foundation
import Testing
@testable import Flightdeck

/// Source evidence for R34/R35, not native rendering evidence for U1/U2.
/// Exact files and declaration anchors are required before every absence
/// assertion. Existing balanced extractors keep checks inside the row,
/// button and eligibility blocks, with literal positive/negative controls.
@MainActor
@Suite("Codex auto-compaction surfaces (B4 R34-R35)")
struct CodexAutoCompactionSurfaceTests {
    private typealias S = AIProviderSettingsSourceScanTests

    private static func source(_ path: String, declaring type: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Flightdeck").appendingPathComponent(path)
        try #require(FileManager.default.fileExists(atPath: file.path), "scan premise: required production file is missing")
        let text = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: file, encoding: .utf8))
        try #require(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "scan premise: production file is empty after stripping comments")
        try #require(text.contains(type), "scan premise: the expected production declaration is absent")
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

    private static let rowCall = #"CodexAutoCompactionMenuItem\(\s*workspace:\s*workspace\s*,\s*paneID:\s*row\.id\s*,\s*onOpen:\s*onSetCodexAutoCompaction\s*\)"#
    private static let eligibility = #"if\s+case\s+\.terminal\(let\s+([A-Za-z_][A-Za-z0-9_]*)\)\?\s*=\s*workspace\.runtime\(id:\s*paneID\)\s*,\s*\1\.cli\s*==\s*\.codex"#

    /// R34. Compiling falsifiers: remove the rail's menu construction;
    /// pass a different pane ID; replace ConsoleRootView's local @State
    /// editor with shared storage; use commandTargetPane at begin/apply;
    /// capture workspace strongly; or omit the sheet/focus restoration.
    /// Renaming ConsoleRootView and all its construction sites together
    /// compiles but fails the required-declaration source-vacuity guard.
    @Test func rowMenuAndWindowSheetAreWired() throws {
        let good = "CodexAutoCompactionMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetCodexAutoCompaction)"
        try #require(Self.matches(Self.rowCall, good))
        try #require(!Self.matches(Self.rowCall, good.replacingOccurrences(of: "row.id", with: "PaneID()")))
        let sample = "Row().contextMenu { PaneActionMenuItems(); \(good) } Text(\"outside\")"
        let sampleBlock = try #require(S.bracedBody(after: ".contextMenu", in: sample))
        try #require(Self.matches(Self.rowCall, sampleBlock.body) && !sampleBlock.body.contains("outside"))

        let rail = try Self.source("UI/WorkstreamRailView.swift", declaring: "struct WorkstreamRailView")
        let contexts = PaneActionSurfacesScanTests.blocks(after: ".contextMenu", in: rail)
        let context = try #require(contexts.first(where: { $0.contains("PaneActionMenuItems(") }), "scan premise: the shared pane-action row menu exists")
        #expect(Self.matches(Self.rowCall, context), "the actual row context menu must carry row.id to the root callback")
        #expect(Self.matches(#"let\s+onSetCodexAutoCompaction:\s*\(PaneID\)\s*->\s*Void"#, rail))

        let root = try Self.source("UI/ConsoleRootView.swift", declaring: "struct ConsoleRootView")
        let statePattern = #"@State\s+private\s+var\s+([A-Za-z_][A-Za-z0-9_]*):\s*CodexAutoCompactionEditorModel\?"#
        try #require(try Self.firstCapture(statePattern, "@State private var editor: CodexAutoCompactionEditorModel?") == "editor")
        try #require(try Self.firstCapture(statePattern, "private var editor: CodexAutoCompactionEditorModel?") == nil)
        let state = try #require(try Self.firstCapture(statePattern, root), "the originating root must own its optional per-presentation editor")
        #expect(Self.matches(#"\.sheet\(\s*item:\s*\$"# + NSRegularExpression.escapedPattern(for: state), root))
        #expect(Self.matches(#"CodexAutoCompactionEditorSheet\(\s*model:"#, root))
        let opener = try #require(S.bracedBody(after: "onSetCodexAutoCompaction:", in: root), "the rail constructor supplies its opening callback")
        let rowID = try #require(try Self.firstCapture(#"^\s*([A-Za-z_][A-Za-z0-9_]*)\s+in"#, opener.body), "the callback binds the row's actual pane ID")
        #expect(Self.matches(#"workspace\.beginCodexAutoCompactionEdit\(\s*paneID:\s*"# + NSRegularExpression.escapedPattern(for: rowID) + #"\s*,\s*inWindow:\s*windowID\s*\)"#, opener.body))
        let captured = try #require(try Self.firstCapture(#"CodexAutoCompactionEditorModel\(\s*target:\s*([A-Za-z_][A-Za-z0-9_]*)"#, opener.body), "the live callback creates a new model from a captured target")
        #expect(Self.matches(#"workspace\.applyCodexAutoCompaction\(\s*"# + NSRegularExpression.escapedPattern(for: captured) + #"\s*,\s*tokenLimit:"#, opener.body))
        #expect(opener.body.contains("[weak workspace]"))
        let sheetAnchor = #".sheet(item:"#
        let compactRoot = root.components(separatedBy: .whitespacesAndNewlines).joined()
        let dismissal = try #require(S.bracedBody(after: sheetAnchor, in: compactRoot), "a per-presentation sheet has an onDismiss closure")
        #expect(dismissal.body.contains("focusToken+=1"), "dismissing this editor returns focus to this window's terminal")
        for forbidden in ["workspace.selectedPaneID", "workspace.commandTargetPane", "workspace.commandTargetWindowID"] {
            #expect(!root.contains(forbidden))
        }
    }

    /// R33/R34/U2 source half. Compiling falsifiers: replace Tokens with
    /// an unlabeled field, dismiss outside the successful-save branch,
    /// make Cancel call save(), hide the model error, or remove either
    /// immediate-turn/background-owner disclosure. U1 verifies actual UI.
    @Test func sheetLabelsActionsErrorsAndRestartCaveatAreRendered() throws {
        let good = "Button(\"Save & Restart\") { if model.save() { dismiss() } }"
        let goodAction = try #require(S.bracedBody(after: "Button(\"Save & Restart\")", in: good))
        let goodSuccess = try #require(S.bracedBody(after: "if model.save()", in: goodAction.body))
        try #require(goodSuccess.body.contains("dismiss()") && !goodSuccess.remainder.contains("dismiss()"))
        try #require(S.bracedBody(after: "if model.save()", in: "dismiss(); _ = model.save()") == nil)

        let sheet = try Self.source("UI/CodexAutoCompactionEditorSheet.swift", declaring: "struct CodexAutoCompactionEditorSheet")
        let body = try #require(S.bracedBody(after: "var body: some View", in: sheet), "scan premise: the sheet body exists")
        #expect(body.body.contains("Text(\"Tokens\")"), "the field has an adjacent visible label")
        let fields = S.balancedArguments(of: "TextField(", in: body.body)
        try #require(fields.count == 1, "the sheet renders one exact-token input")
        #expect(fields.first?.contains("$model.tokenText") == true)
        #expect(body.body.contains(".accessibilityLabel(\"Tokens\")"))
        for (title, operation) in [("Save & Restart", "save"), ("Use Codex Default", "useCodexDefault")] {
            let action = try #require(S.bracedBody(after: "Button(\"\(title)\")", in: body.body), "the requested apply button exists")
            let success = try #require(S.bracedBody(after: "if model.\(operation)()", in: action.body), "dismissal is conditional on the model's successful apply")
            #expect(success.body.contains("dismiss()"))
            #expect(!success.remainder.contains("dismiss()"), "failure leaves the sheet open")
        }
        let cancel = try #require(S.bracedBody(after: "Button(\"Cancel\")", in: body.body))
        #expect(cancel.body.contains("dismiss()"))
        #expect(!cancel.body.contains("model.save(") && !cancel.body.contains("model.useCodexDefault(") && !cancel.body.contains("apply("))
        let error = try #require(S.bracedBody(after: "if let error = model.error", in: body.body), "typed errors remain visible inside the sheet")
        #expect(error.body.contains("Text(") && error.body.contains("error"))
        #expect(!error.body.contains("String(describing:") && !error.body.contains(#"Text("\(error)")"#), "render friendly error text rather than the raw error")
        #expect(body.body.contains("immediately") && body.body.contains("turn"))
        #expect(body.body.contains("background server") && body.body.contains("owner") && body.body.contains("releases"))
        #expect(body.body.contains("Codex configuration"), "Default must not promise an invented factory threshold")
        #expect(!body.body.contains(".onChange("), "editing the input must not trigger an apply")
    }

    /// R35 source half. Compiling falsifiers: change the guard's .codex
    /// to .claude, replace .terminal(let session) with .apiChat(let session)
    /// and session.cli with session.pane.cli together, or move the
    /// Button outside the guard. Removing the title fails the positive
    /// anchor before any absence assertion can pass on an empty view.
    @Test func onlyCodexTerminalRowsOfferAction() throws {
        let good = "if case .terminal(let session)? = workspace.runtime(id: paneID), session.cli == .codex { Button(\"Set Auto-Compaction Threshold…\") { onOpen(paneID) } }"
        try #require(Self.matches(Self.eligibility, good))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: ".codex", with: ".claude")))
        try #require(!Self.matches(Self.eligibility, good.replacingOccurrences(of: ".terminal", with: ".apiChat")))
        let menu = try Self.source("UI/CodexAutoCompactionMenuItem.swift", declaring: "struct CodexAutoCompactionMenuItem")
        let body = try #require(S.bracedBody(after: "var body: some View", in: menu))
        let guardRange = try #require(body.body.range(of: Self.eligibility, options: .regularExpression), "the current runtime must be a Codex terminal before offering the action")
        let guarded = try #require(S.bracedBody(after: String(body.body[guardRange]), in: body.body))
        #expect(guarded.body.contains("Button(\"Set Auto-Compaction Threshold…\")"))
        #expect(guarded.body.contains("onOpen(paneID)"))
        #expect(!guarded.remainder.contains("Button("), "an unguarded sibling must not offer the action")
        #expect(!menu.contains("selectedPaneID") && !menu.contains("commandTargetPane"))
        #expect(PaneAction.allCases == [.duplicate, .openInFinder, .openTerminalHere, .restart, .close], "the Codex row action does not extend every shared action surface")
    }

    /// R35 behavior half, including a real ready APIChatSession rather
    /// than treating all chat records as unavailable. Compiling falsifier:
    /// remove beginCodexAutoCompactionEdit's runtime-kind/CLI guard or
    /// resolve a vanished row through stale records. The same workspace's
    /// valid Codex target must succeed before each refusal is checked.
    @Test(arguments: ["claude", "shell", "apiChat", "unavailableAPIChat", "vanishedRow"])
    func currentIneligibleRuntimeRefusesEditor(arm: String) throws {
        let owners = FakeWorkstreamStore()
        let workstream = try owners.createWorkstream(name: "B4 mixed runtime")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let codex = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 0)
        let claude = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", claudeSessionId: UUID(), cli: .claude, ordinal: 1)
        let shell = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", cli: .shell, ordinal: 2)
        let chat = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", cli: .codex, kind: .apiChat, ordinal: 3)
        for record in [codex, claude, shell, chat] { _ = try owners.insertPane(record) }
        let settings = CodexAutoCompactionWorkspaceFixture.RecordingStore(owners: owners)
        let chatStore = FakeAPIChatStore(pane: APIChatPaneRecord(paneId: chat.id, providerId: nil, model: "synthetic"))
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: owners,
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(),
            spawnPermittedOverride: false, windowStore: FakeWindowStore(),
            secureValueStore: InMemorySecureValueStore(), providerSecureValueStore: InMemorySecureValueStore(),
            apiChatStore: chatStore, mcpSecureValueStore: InMemorySecureValueStore(),
            codexConfigReader: { _ in nil }, mcpHomeDirectory: TestScratch.root.path,
            codexAutoCompactionStore: settings
        )
        defer { workspace.panes.forEach { $0.close() }; workspace.attention.stop() }
        workspace.loadPersistedState()
        let window = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream.id, in: window)
        guard case .apiChat(let ready)? = workspace.runtime(id: chat.id) else {
            Issue.record("fixture: chat record must materialize a real APIChatSession")
            return
        }
        try #require(ready.state == .ready && ready.pane.cli == .codex && ready.pane.kind == .apiChat)
        let paneID: PaneID
        switch arm {
        case "claude": paneID = claude.id
        case "shell": paneID = shell.id
        case "apiChat": paneID = chat.id
        case "unavailableAPIChat":
            ready.markUnavailable("synthetic unavailable chat")
            guard case .unavailable(let record, _)? = workspace.runtime(id: chat.id) else {
                Issue.record("fixture: marking unavailable must change the current runtime case")
                return
            }
            try #require(record.kind == .apiChat && record.id == chat.id)
            paneID = chat.id
        default:
            paneID = PaneID()
            try #require(workspace.runtime(id: paneID) == nil)
        }
        let permit = workspace.beginCodexAutoCompactionEdit(paneID: codex.id, inWindow: window)
        let succeeded: Bool
        switch permit {
        case .success: succeeded = true
        case .failure: succeeded = false
        }
        try #require(succeeded, "production begin returned \(permit) for the valid positive control")
        let target = try permit.get()
        try #require(target.paneID == codex.id && target.windowID == window)
        let reads = settings.reads.count
        let expected: CodexAutoCompactionError = arm == "vanishedRow" ? .paneGone : .unsupportedPane
        #expect(workspace.beginCodexAutoCompactionEdit(paneID: paneID, inWindow: window) == .failure(expected))
        #expect(settings.reads.count == reads, "unsupported runtimes never read a Codex setting")
        #expect(settings.writes.isEmpty && settings.attempts.isEmpty)
    }
}
