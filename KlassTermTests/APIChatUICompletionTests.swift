import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("API chat UI completion")
struct APIChatUICompletionTests {
    /// Amendment 8 F5. The runtime-aware header must show the selected
    /// provider and model while retaining the chat pane's own identity.
    @Test func chatHeaderShowsProviderModelAndNoTerminalProcessFields() {
        let provider = AIProviderRecord(
            name: "Local Models",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.lmStudioBaseURL,
            defaultModel: "provider-default"
        )
        let providers = AIProviderRegistry(
            store: HeaderProviderStore(rows: [provider]),
            secureStore: InMemorySecureValueStore()
        )
        providers.load()
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/chat-header-project",
            displayName: "Conversation",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let chat = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "selected-model")
        let session = APIChatSession(
            pane: pane,
            record: chat,
            turns: [],
            providers: providers,
            store: FakeAPIChatStore(pane: chat),
            client: APIChatClient(transport: BoundedURLSessionChatTransport())
        )

        let model = PaneHeaderModel.make(runtime: .apiChat(session))

        #expect(model.title == "Conversation")
        #expect(model.folderPath == pane.folderPath)
        #expect(model.kindAccessibilityLabel == "API Chat")
        let visibleText = [model.title, model.statusText, model.sizeText, model.pidText].joined(separator: " ")
        #expect(visibleText.contains("Local Models"))
        #expect(visibleText.contains("selected-model"))
        #expect(model.pidText == "-")
    }

    /// The creation cap is a value rule, not merely the presence of a
    /// TextEditor. The rendered Open path below must call this same seam.
    @Test func chooserAcceptsTheExactSystemPromptCapAndRefusesCapPlusOne() {
        let exact = String(repeating: "s", count: APIChatLimits.systemPromptBytes)
        #expect(ProjectChooserSheet.systemPromptIsValid(exact))
        #expect(!ProjectChooserSheet.systemPromptIsValid(exact + "x"))
    }

    /// This scans the actual Open branch, so an unused prompt field or a
    /// validation helper with no UI caller cannot satisfy the test.
    @Test func chooserOpenForwardsTheValidatedPromptToTheChatPane() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(try Self.source("UI/ProjectChooserSheet.swift"))
        let open = try #require(Self.region(from: "private func open(project:", to: "private func addFolder()", in: source))
        #expect(source.contains("@State private var systemPrompt"))
        #expect(open.contains("Self.systemPromptIsValid(systemPrompt)"))
        #expect(open.contains("systemPrompt: systemPrompt"))
    }

    /// Amendment 9 A9-R15 interleaving. Production edit that makes this
    /// fail: replace only the second eligibility guard after picker return
    /// with `_ = isEligible()`, allowing one forbidden registration.
    @Test func addFolderRevalidatesAfterPickerBeforeRegisteringProject() throws {
        let root = TestScratch.root
            .appendingPathComponent("api-chat-picker-\(UUID().uuidString)", isDirectory: true)
        let selectedFolder = root.appendingPathComponent("Selected Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: selectedFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = ProjectRecord(
            folderPath: selectedFolder.path,
            displayName: selectedFolder.lastPathComponent
        )
        var eligible = true
        var eligibilityCalls = 0
        var pickerCalls = 0
        var registerCalls = 0
        var registrationArguments: (path: String, name: String)?

        let outcome = ProjectChooserSheet.prepareAddFolder(
            isEligible: {
                eligibilityCalls += 1
                return eligible
            },
            chooseFolder: {
                pickerCalls += 1
                eligible = false
                return selectedFolder.path
            },
            registerProject: { path, name in
                registerCalls += 1
                registrationArguments = (path, name)
                return .success(expected)
            }
        )

        #expect(outcome == .configurationInvalid)
        #expect(eligibilityCalls == 2)
        #expect(pickerCalls == 1)
        #expect(registerCalls == 0)
        #expect(registrationArguments == nil)
    }

    /// Amendment 9 A9-R15 positive permit. Production edit that makes this
    /// fail: hard-code Configuration Invalid, skip registration after a
    /// valid selection, or derive a different display name from the path.
    @Test func addFolderPreparationRegistersOneEligibleSelection() throws {
        let root = TestScratch.root
            .appendingPathComponent("api-chat-picker-\(UUID().uuidString)", isDirectory: true)
        let selectedFolder = root.appendingPathComponent("Eligible Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: selectedFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = ProjectRecord(
            folderPath: selectedFolder.path,
            displayName: selectedFolder.lastPathComponent
        )
        var eligibilityCalls = 0
        var pickerCalls = 0
        var registerCalls = 0
        var registrationArguments: (path: String, name: String)?

        let outcome = ProjectChooserSheet.prepareAddFolder(
            isEligible: {
                eligibilityCalls += 1
                return true
            },
            chooseFolder: {
                pickerCalls += 1
                return selectedFolder.path
            },
            registerProject: { path, name in
                registerCalls += 1
                registrationArguments = (path, name)
                return .success(expected)
            }
        )

        #expect(outcome == .registered(expected))
        #expect(eligibilityCalls == 2)
        #expect(pickerCalls == 1)
        #expect(registerCalls == 1)
        #expect(registrationArguments?.path == selectedFolder.path)
        #expect(registrationArguments?.name == selectedFolder.lastPathComponent)
    }

    /// Amendment 9 A9-R15 picker cancellation permit. Production edit that
    /// makes this fail: invoke the picker more than once, revalidate or
    /// register after it returns nil, or report cancellation as invalid.
    @Test func addFolderPreparationStopsWhenPickerIsCancelled() {
        var eligibilityCalls = 0
        var pickerCalls = 0
        var registerCalls = 0

        let outcome = ProjectChooserSheet.prepareAddFolder(
            isEligible: {
                eligibilityCalls += 1
                return true
            },
            chooseFolder: {
                pickerCalls += 1
                return nil
            },
            registerProject: { _, _ in
                registerCalls += 1
                return .failure(.notFound)
            }
        )

        #expect(outcome == .cancelled)
        #expect(eligibilityCalls == 1)
        #expect(pickerCalls == 1)
        #expect(registerCalls == 0)
    }

    /// Amendment 9 A9-R15 initial refusal. Production edit that makes this
    /// fail: replace the first eligibility guard with `_ = isEligible()`,
    /// allowing the native picker to open for an invalid configuration.
    @Test func addFolderPreparationRefusesBeforePickerWhenInitiallyInvalid() {
        var eligibilityCalls = 0
        var pickerCalls = 0
        var registerCalls = 0

        let outcome = ProjectChooserSheet.prepareAddFolder(
            isEligible: {
                eligibilityCalls += 1
                return false
            },
            chooseFolder: {
                pickerCalls += 1
                return "/private/must-not-be-selected"
            },
            registerProject: { _, _ in
                registerCalls += 1
                return .failure(.notFound)
            }
        )

        #expect(outcome == .configurationInvalid)
        #expect(eligibilityCalls == 1)
        #expect(pickerCalls == 0)
        #expect(registerCalls == 0)
    }

    /// Amendment 9 A9-R17 A-to-B identity change. Production edit that makes
    /// this fail when paired with the production call-site scan: replace the
    /// identity-pinned eligibility closure with `{ canOpenSelectedPane }`,
    /// allowing registration after the chooser clamps to another workstream.
    @Test func addFolderPreparationRefusesWhenSelectionChangesFromAToB() throws {
        let root = TestScratch.root
            .appendingPathComponent("api-chat-picker-\(UUID().uuidString)", isDirectory: true)
        let selectedFolder = root.appendingPathComponent("Changed Target", isDirectory: true)
        try FileManager.default.createDirectory(at: selectedFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(FileManager.default.fileExists(atPath: selectedFolder.path))
        let targetWorkstreamID = WorkstreamID()
        let replacementWorkstreamID = WorkstreamID()
        try #require(targetWorkstreamID != replacementWorkstreamID)
        var effectiveSelection: WorkstreamID? = targetWorkstreamID
        let canOpenSelectedPane = true
        try #require(canOpenSelectedPane && effectiveSelection == targetWorkstreamID)
        var eligibilityCalls = 0
        var pickerCalls = 0
        var registerCalls = 0
        var registrationArguments: (path: String, name: String)?

        let outcome = ProjectChooserSheet.prepareAddFolder(
            isEligible: {
                eligibilityCalls += 1
                return canOpenSelectedPane && effectiveSelection == targetWorkstreamID
            },
            chooseFolder: {
                pickerCalls += 1
                effectiveSelection = replacementWorkstreamID
                return selectedFolder.path
            },
            registerProject: { path, name in
                registerCalls += 1
                registrationArguments = (path, name)
                return .success(ProjectRecord(folderPath: path, displayName: name))
            }
        )

        #expect(effectiveSelection == replacementWorkstreamID)
        #expect(outcome == .configurationInvalid)
        #expect(eligibilityCalls == 2)
        #expect(pickerCalls == 1)
        #expect(registerCalls == 0)
        #expect(registrationArguments == nil)
    }

    /// Amendment 9 A9-R17 A-to-nil identity change. Production edit that
    /// makes this fail when paired with the production call-site scan:
    /// remove `effectiveSelection == targetWorkstreamID` from eligibility,
    /// allowing registration after the captured target leaves this window.
    @Test func addFolderPreparationRefusesWhenSelectionChangesFromAToNil() throws {
        let root = TestScratch.root
            .appendingPathComponent("api-chat-picker-\(UUID().uuidString)", isDirectory: true)
        let selectedFolder = root.appendingPathComponent("Removed Target", isDirectory: true)
        try FileManager.default.createDirectory(at: selectedFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(FileManager.default.fileExists(atPath: selectedFolder.path))
        let targetWorkstreamID = WorkstreamID()
        var effectiveSelection: WorkstreamID? = targetWorkstreamID
        let canOpenSelectedPane = true
        try #require(canOpenSelectedPane && effectiveSelection == targetWorkstreamID)
        var eligibilityCalls = 0
        var pickerCalls = 0
        var registerCalls = 0
        var registrationArguments: (path: String, name: String)?

        let outcome = ProjectChooserSheet.prepareAddFolder(
            isEligible: {
                eligibilityCalls += 1
                return canOpenSelectedPane && effectiveSelection == targetWorkstreamID
            },
            chooseFolder: {
                pickerCalls += 1
                effectiveSelection = nil
                return selectedFolder.path
            },
            registerProject: { path, name in
                registerCalls += 1
                registrationArguments = (path, name)
                return .success(ProjectRecord(folderPath: path, displayName: name))
            }
        )

        #expect(effectiveSelection == nil)
        #expect(outcome == .configurationInvalid)
        #expect(eligibilityCalls == 2)
        #expect(pickerCalls == 1)
        #expect(registerCalls == 0)
        #expect(registrationArguments == nil)
    }

    /// Amendment 9 A9-R18 failure permit. Production edit that makes this
    /// fail: map the registration failure to `.cancelled`, replace its error,
    /// discard its selected path, or invoke registration a second time.
    @Test func addFolderPreparationPreservesRegistrationFailureAndPath() throws {
        let root = TestScratch.root
            .appendingPathComponent("api-chat-picker-\(UUID().uuidString)", isDirectory: true)
        let selectedFolder = root.appendingPathComponent("Failed Registration", isDirectory: true)
        try FileManager.default.createDirectory(at: selectedFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(FileManager.default.fileExists(atPath: selectedFolder.path))
        let fixtureError = ProjectAddError.saveFailed("fixture-save")
        var eligibilityCalls = 0
        var pickerCalls = 0
        var registerCalls = 0
        var registrationArguments: (path: String, name: String)?

        let outcome = ProjectChooserSheet.prepareAddFolder(
            isEligible: {
                eligibilityCalls += 1
                return true
            },
            chooseFolder: {
                pickerCalls += 1
                return selectedFolder.path
            },
            registerProject: { path, name in
                registerCalls += 1
                registrationArguments = (path, name)
                return .failure(fixtureError)
            }
        )

        #expect(outcome == .addFailed(.saveFailed("fixture-save"), path: selectedFolder.path))
        #expect(eligibilityCalls == 2)
        #expect(pickerCalls == 1)
        #expect(registerCalls == 1)
        #expect(registrationArguments?.path == selectedFolder.path)
        #expect(registrationArguments?.name == selectedFolder.lastPathComponent)
    }

    /// Amendment 9 A9-R15 through R18 production reachability. Production
    /// edit that makes this fail: shadow helper eligibility before its call,
    /// omit target identity from eligibility, or open a pane from the
    /// registered arm (Add Folder selects the new project on both paths and
    /// never opens, Amendment 1 section 4), route failure through
    /// registered work, or bypass the helper entirely.
    @Test func realAddFolderRoutesPickerAndRegistrationThroughPreparationHelper() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(
            try Self.source("UI/ProjectChooserSheet.swift")
        )
        let body = try #require(Self.bracedClosure(after: "private func addFolder()", in: source))
        let helperStart = try #require(body.range(of: "Self.prepareAddFolder("))
        let beforeHelper = String(body[..<helperStart.lowerBound])
        #expect(beforeHelper.contains("guard let targetWorkstreamID = effectiveSelection else { return }"))
        #expect(Self.occurrences(of: "canOpenSelectedPane", in: beforeHelper) == 0)
        try #require(Self.occurrences(of: "Self.prepareAddFolder(", in: body) == 1)
        #expect(Self.occurrences(of: "FolderPicker.chooseFolder()", in: body) == 1)
        #expect(Self.occurrences(of: "workspace.registry.addProject(", in: body) == 1)
        let helperCall = String(body[helperStart.lowerBound...].prefix(800))
        let normalizedHelperCall = Self.normalizingWhitespace(helperCall)
        #expect(normalizedHelperCall.contains(
            "isEligible: { canOpenSelectedPane && effectiveSelection == targetWorkstreamID }"
        ))
        #expect(helperCall.contains("chooseFolder: { FolderPicker.chooseFolder() }"))
        #expect(helperCall.contains("registerProject:"))
        #expect(normalizedHelperCall.contains("workspace.registry.addProject("))
        #expect(normalizedHelperCall.contains("folderPath: path"))
        #expect(normalizedHelperCall.contains("displayName: name"))
        let registered = try #require(Self.region(
            from: "case .registered(let record):",
            to: "case .addFailed",
            in: body
        ))
        #expect(registered.contains("workspace.registry.refreshBranch(for: record.id)"))
        #expect(registered.contains("model.clearFilter()"))
        #expect(registered.contains("selectProject(selectedProjectID: record.id)"))
        #expect(!registered.contains("open(project:"))
        let failureStart = try #require(body.range(of: "case .addFailed(let error, let path):"))
        let failure = String(body[failureStart.lowerBound...])
        #expect(failure.contains("addFolderError = Self.message(for: error, path: path)"))
        #expect(!failure.contains("workspace.registry.refreshBranch"))
        #expect(!failure.contains("open(project:"))
    }

    /// The header consumes the one window-scoped runtime already resolved
    /// for content. A second lookup or terminal-only extraction fails.
    @Test func rootHeaderReceivesTheSameMixedRuntimeAsContent() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(try Self.source("UI/ConsoleRootView.swift"))
        #expect(source.contains("let presented = workspace.presentedRuntime(inWindow: windowID)"))
        #expect(source.contains("compactHeader(presented: presented)"))
        let header = try #require(Self.region(from: "private func compactHeader(", to: "private func ", in: source))
        #expect(header.contains("PaneHeaderModel.make(runtime: runtime)"))
        #expect(header.contains("PaneActionButtons(workspace: workspace, paneID: runtime.id"))
    }

    /// Row A12 and plan 6.2 (rewrite of `composerSendButtonOwnsCommandReturn`,
    /// whose pinned behaviour this change inverts), revised for Amendment 1
    /// (session-owned composer). Cmd+Return belongs to the message field's
    /// text view, which sees the IME state; Send owns no shortcut. Production
    /// edit that makes this fail: put `.keyboardShortcut(.return, modifiers:
    /// .command)` back on Send (SwiftUI can resolve it before the text view's
    /// input context and send during IME composition), bind the text view to
    /// anything but `$session.composer.text`, have the text view's `onSubmit`
    /// or the Send button do anything other than `session.submitComposer()`,
    /// or drop the hint that tells VoiceOver users about the chord.
    @Test func composerTextViewOwnsCommandReturnAndSendHasNoShortcut() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(try Self.source("UI/APIChatPaneView.swift"))
        let send = try #require(
            Self.region(from: "Button(\"Send\") {", to: "Button(\"Retry\") {", in: source),
            "premise: Send is rendered before Retry"
        )
        try #require(send.contains(".disabled("), "anti-vacuity: the Send region includes its modifiers")
        #expect(!send.contains(".keyboardShortcut"))
        #expect(!source.contains(".keyboardShortcut(.return"))
        #expect(source.contains("APIChatComposerTextView(text: $session.composer.text"))
        let onSubmit = try #require(Self.bracedClosure(after: "onSubmit:", in: source), "the composer passes an onSubmit closure")
        #expect(onSubmit.contains("session.submitComposer()"))
        #expect(send.contains("session.submitComposer()"))
        #expect(send.contains("Command-Return in the message field also sends."))
    }

    /// A prompt edit after a completed turn changes future context, so it
    /// must persist only after the matching confirmation and reject replay.
    @Test func promptChangeWithHistoryRequiresOneShotConfirmation() throws {
        let provider = AIProviderRecord(
            name: "Provider",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.openAIBaseURL,
            defaultModel: "model"
        )
        let providers = AIProviderRegistry(
            store: HeaderProviderStore(rows: [provider]),
            secureStore: InMemorySecureValueStore()
        )
        providers.load()
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/prompt-edit",
            displayName: "Prompt edit",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let prior = APIChatTurnRecord(
            paneId: pane.id,
            ordinal: 0,
            userText: "earlier question",
            assistantText: "earlier answer",
            assistantBytes: 14,
            state: .complete,
            providerNameAtSend: provider.name,
            modelAtSend: "model"
        )
        let chat = APIChatPaneRecord(
            paneId: pane.id,
            providerId: provider.id,
            model: "model",
            systemPrompt: "old prompt"
        )
        let store = FakeAPIChatStore(pane: chat, turns: [prior])
        let session = APIChatSession(
            pane: pane,
            record: chat,
            turns: [prior],
            providers: providers,
            store: store,
            client: APIChatClient(transport: BoundedURLSessionChatTransport())
        )
        let proposal = APIChatSelectionUpdate(
            providerID: provider.id,
            model: "new-model",
            systemPrompt: "new prompt"
        )

        guard case .confirmationRequired(let consentID) = session.requestSelectionUpdate(proposal) else {
            Issue.record("a prompt change with durable history did not request confirmation")
            return
        }
        #expect(session.record.systemPrompt == "old prompt")
        #expect(store.calls.isEmpty)
        #expect(session.confirmSystemPromptChange(id: consentID))
        #expect(session.record.systemPrompt == "new prompt")
        #expect(session.record.model == "new-model")
        #expect(store.calls == [.updateSelection(pane.id, provider.id, "new-model", "new prompt")])
        #expect(!session.confirmSystemPromptChange(id: consentID))
        #expect(store.calls.count == 1)
    }

    /// The settings popover must use the tested session action, including
    /// explicit confirm and decline, rather than writing the store directly.
    @Test func conversationSettingsControlsUseTheOneShotSessionAction() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(try Self.source("UI/APIChatPaneView.swift"))
        #expect(source.contains("session.requestSelectionUpdate("))
        #expect(source.contains("session.confirmSystemPromptChange(id:"))
        #expect(source.contains("session.declineSystemPromptChange(id:"))
    }

    /// A response that could not be saved remains visible as selectable
    /// content, with a distinct history-limit explanation.
    @Test func unsavedReplyRendersItsTextAndLimitReason() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(try Self.source("UI/APIChatPaneView.swift"))
        let status = try #require(Self.region(from: "if case .unsavedResponse", to: "if case .sending", in: source))
        #expect(status.contains("Text(text)"))
        #expect(status.contains(".textSelection(.enabled)"))
        #expect(status.contains("historyLimit"))
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("KlassTerm").appendingPathComponent(path), encoding: .utf8)
    }

    private static func region(from start: String, to end: String, in source: String) -> String? {
        guard let first = source.range(of: start) else { return nil }
        let tail = source[first.upperBound...]
        guard let last = tail.range(of: end) else { return nil }
        return String(source[first.lowerBound..<last.lowerBound])
    }

    private static func bracedClosure(after needle: String, in source: String) -> String? {
        guard let needleRange = source.range(of: needle),
              let open = source.range(of: "{", range: needleRange.upperBound..<source.endIndex)
        else { return nil }
        var depth = 0
        var index = open.lowerBound
        while index < source.endIndex {
            if source[index] == "{" {
                depth += 1
            } else if source[index] == "}" {
                depth -= 1
                if depth == 0 { return String(source[open.lowerBound...index]) }
            }
            index = source.index(after: index)
        }
        return nil
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = source.startIndex
        while let range = source.range(of: needle, range: start..<source.endIndex) {
            count += 1
            start = range.upperBound
        }
        return count
    }

    private static func normalizingWhitespace(_ source: String) -> String {
        source
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}

@MainActor
private final class HeaderProviderStore: AIProviderStore {
    var rows: [AIProviderRecord]
    init(rows: [AIProviderRecord]) { self.rows = rows }
    func loadAll() throws -> [AIProviderRecord] { rows }
    func insert(_ record: AIProviderRecord) throws { rows.append(record) }
    func update(_ record: AIProviderRecord) throws {
        if let index = rows.firstIndex(where: { $0.id == record.id }) { rows[index] = record }
    }
    func delete(id: UUID, tombstoningAccount account: String) throws { rows.removeAll { $0.id == id } }
    func insertTombstone(account: String) throws {}
    func deleteTombstone(account: String) throws {}
    func loadTombstones() throws -> [String] { [] }
}
