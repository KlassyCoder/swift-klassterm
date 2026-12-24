import Foundation
import Testing
@testable import KlassTerm

@Suite("API chat source safety")
struct APIChatSourceScanTests {
    private struct SourceFile {
        let relativePath: String
        let source: String
    }

    /// Scan anti-vacuity. Production edit that makes this fail: move the new
    /// provider/chat source outside the target without updating this walk.
    @Test func scanReachesEveryPlannedProviderAndChatSource() throws {
        let files = try Self.scanNewProductionSources()
        try #require(!files.isEmpty, "the scan reached zero files")
        let paths = Set(files.map(\.relativePath))
        let required: Set<String> = [
            "AIProviders/AIProviderEndpoint.swift",
            "AIProviders/AIProviderRecord.swift",
            "AIProviders/AIProviderRegistry.swift",
            "AIProviders/AIProviderStore.swift",
            "APIChat/APIChatClient.swift",
            "APIChat/APIChatCodec.swift",
            "APIChat/APIChatDestinationPolicy.swift",
            "APIChat/APIChatLimits.swift",
            "APIChat/APIChatPaneRecord.swift",
            "APIChat/APIChatSession.swift",
            "APIChat/APIChatStore.swift",
            "APIChat/APIChatTurnRecord.swift",
            "APIChat/BoundedURLSessionChatTransport.swift",
        ]
        #expect(paths.isSuperset(of: required), "missing scan subjects: \(required.subtracting(paths).sorted())")
    }

    /// SP1. Production edit that makes this fail: add API chat, under any
    /// spelling, to the PTY-only CLI kind. Hermes Agent Support (row K3)
    /// added `.hermes`, a fourth terminal-backed CLI; the pin still holds
    /// that API chat is not one of them. **Predicted GREEN before the
    /// Hermes implementation**: the `.hermes` case declaration is the stub.
    @Test func cliKindRemainsExactlyTheFourTerminalBackedCases() {
        #expect(CLIKind.allCases == [.claude, .codex, .hermes, .shell])
        #expect(CLIKind.allCases.map(\.rawValue) == ["claude", "codex", "hermes", "shell"])
        #expect(!CLIKind.allCases.map(\.rawValue).contains { $0.lowercased().contains("chat") }, "an API chat spelling joined the PTY-only CLI kind")
    }

    /// R22 / SP20 and the known-value permits. Production edit that makes
    /// this fail: decode an unknown pane kind as terminal or API chat.
    @Test func paneKindsDecodeTotallyWithoutFallingBackToPTY() throws {
        let decoder = JSONDecoder()
        #expect(try decoder.decode(PaneKind.self, from: Data(#""terminal""#.utf8)) == .terminal)
        #expect(try decoder.decode(PaneKind.self, from: Data(#""apiChat""#.utf8)) == .apiChat)
        #expect(try decoder.decode(PaneKind.self, from: Data(#""future-pane""#.utf8)) == .unsupported("future-pane"))
    }

    /// Amendment 1 / SP2 and Amendment 4. Production edit that makes this
    /// fail: render from global selection, read the window runtime more than
    /// once, perform a second direct legacy-pane read, or omit an exhaustive
    /// runtime branch from the root view.
    @Test func consoleRootReadsOneWindowScopedRuntimeAndSwitchesEveryKind() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(try Self.productionSource("UI/ConsoleRootView.swift"))
        let readNeedle = "workspace.presentedRuntime(inWindow: windowID)"
        #expect(Self.occurrences(of: readNeedle, in: source) == 1)
        #expect(!source.contains("workspace.presentedPane(inWindow: windowID)"))
        #expect(!source.contains("workspace.selectedPaneID"))
        #expect(source.contains("case .terminal"))
        #expect(source.contains("case .apiChat"))
        #expect(source.contains("case .unavailable"))
    }

    /// SP8. Production edit that makes this fail: interpolate a credential,
    /// request body, user message, assistant response, or raw Data in a log.
    @Test func providerAndChatLogsCarryNoSecretOrConversationText() throws {
        #expect(Self.hasSensitiveLogInterpolation(#"Log.store.error("key: \(apiKey)")"#), "matcher premise: a credential interpolation is detected")
        #expect(Self.hasSensitiveLogInterpolation(#"print("message: \(userText)")"#), "matcher premise: a message interpolation is detected")
        #expect(!Self.hasSensitiveLogInterpolation("let apiKey = credential"), "matcher permit: identifiers outside a log are ignored")
        let files = try Self.scanNewProductionSources()
        try #require(files.count >= 12, "premise: all provider/chat files are scanned")
        let offenders = files.filter { Self.hasSensitiveLogInterpolation($0.source) }.map(\.relativePath)
        #expect(offenders.isEmpty, "sensitive log interpolation in \(offenders)")
    }

    /// SP15 and its positive premise. Production edit that makes this fail:
    /// add provider-specific Keychain enumeration or a Security call outside
    /// the existing Keychain store.
    @Test func providerCodeUsesTheSecureStoreWithoutEnumeration() throws {
        let providerFiles = try Self.scanDirectory("KlassTerm/AIProviders")
        try #require(providerFiles.contains { $0.source.contains("SecureValueStore") }, "premise: provider code reaches the secure-store abstraction")
        #expect(!providerFiles.contains { $0.source.contains("allAccounts") })
        #expect(!providerFiles.contains { $0.source.range(of: #"SecItem[A-Za-z]*\s*\("#, options: .regularExpression) != nil })
    }

    /// SP16. Production edit that makes this fail: unconditionally construct
    /// provider Keychain storage under the test host, or use the environment
    /// credential service instead of the provider registry's service.
    @Test func workspaceSelectsInMemoryProviderCredentialsUnderTheTestHost() throws {
        let source = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("Workspace/PaneWorkspace.swift")
        )
        let providerCredentials = try #require(Self.region(
            from: "let resolvedProviderSecureStore: any SecureValueStore",
            to: "self.aiProviders = AIProviderRegistry",
            in: source
        ), "premise: the provider credential-store selection branch exists")

        // Keep the test from becoming a Keychain construction call-site
        // match itself: KeychainCallSiteScanTests deliberately rejects the
        // contiguous constructor token anywhere under KlassTermTests/.
        let keychainStoreType = ["Keychain", "SecureValueStore"].joined()
        let providerService = ["AIProviderRegistry", ".keychainService"].joined()
        let productionKeychainSelection = "\(keychainStoreType)(service: \(providerService)(bundleIdentifier: bundleIdentifier))"
        #expect(providerCredentials.contains("AppRuntimeConfig.isRunningUnderTestHost"))
        #expect(providerCredentials.contains("resolvedProviderSecureStore = InMemorySecureValueStore()"))
        #expect(providerCredentials.contains(productionKeychainSelection))
    }

    /// SP10 and its positive premise. Production edit that makes this fail:
    /// buffer via `URLSession.data(for:)`, or remove the data-delegate receive
    /// path that enforces the cap before append.
    @Test func boundedTransportUsesADataDelegateRatherThanWholeResponseBuffering() throws {
        let source = try Self.productionSource("APIChat/BoundedURLSessionChatTransport.swift")
        #expect(source.contains("URLSessionDataDelegate"))
        #expect(source.contains("didReceive"))
        #expect(source.contains("CheckedByteBudget"))
        #expect(!source.contains("data(for:"))
    }

    /// Amendment 5 DC-SP4. Production edit that makes this fail: expose the
    /// old authorized send/retry operations through a view, command, or
    /// workspace call site instead of the request/consent seam.
    @Test func noProductionCallerBypassesDestinationConsentForSendOrRetry() throws {
        let session = LaunchWiringSourceScanTests.strippingComments(
            try Self.productionSource("APIChat/APIChatSession.swift")
        )
        #expect(session.contains("func requestSend(text: String) async -> APIChatActionResult"), "premise: requestSend is declared")
        #expect(session.contains("func requestRetry(turnID: UUID) async -> APIChatActionResult"), "premise: requestRetry is declared")

        let callers = try Self.scanDirectory("KlassTerm")
            .filter { $0.relativePath != "APIChat/APIChatSession.swift" }
        try #require(!callers.isEmpty, "anti-vacuity: no production callers were scanned")
        let bypasses = callers.compactMap { file -> String? in
            let directSend = file.source.range(of: #"\.send\s*\(\s*text\s*:"#, options: .regularExpression) != nil
            let directRetry = file.source.range(of: #"\.retry\s*\(\s*turnID\s*:"#, options: .regularExpression) != nil
            return directSend || directRetry ? file.relativePath : nil
        }
        #expect(bypasses.isEmpty, "production destination-consent bypasses: \(bypasses)")
    }

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func productionSource(_ relativePath: String) throws -> String {
        try String(contentsOf: repoRoot().appendingPathComponent("KlassTerm/\(relativePath)"), encoding: .utf8)
    }

    private static func scanNewProductionSources() throws -> [SourceFile] {
        try scanDirectory("KlassTerm/AIProviders") + scanDirectory("KlassTerm/APIChat")
    }

    private static func scanDirectory(_ relativePath: String) throws -> [SourceFile] {
        let directory = repoRoot().appendingPathComponent(relativePath, isDirectory: true)
        var isDirectory: ObjCBool = false
        try #require(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        let enumerator = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]))
        var files: [SourceFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            files.append(SourceFile(
                relativePath: String(url.path.dropFirst(repoRoot().appendingPathComponent("KlassTerm").path.count + 1)),
                source: LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
            ))
        }
        return files.sorted { $0.relativePath < $1.relativePath }
    }

    private static func hasSensitiveLogInterpolation(_ source: String) -> Bool {
        let pattern = #"(?s)(Log\.[A-Za-z]+\.[A-Za-z]+|print|debugPrint|NSLog|os_log)\s*\([^\)]*\\\([^\)]*(apiKey|credential|userText|assistantText|request|data)[^\)]*\)"#
        return source.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func region(from startNeedle: String, to endNeedle: String, in source: String) -> String? {
        guard let start = source.range(of: startNeedle),
              let end = source.range(of: endNeedle, range: start.upperBound..<source.endIndex)
        else { return nil }
        return String(source[start.lowerBound..<end.lowerBound])
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = haystack.startIndex
        while let range = haystack.range(of: needle, range: start..<haystack.endIndex) {
            count += 1
            start = range.upperBound
        }
        return count
    }
}
