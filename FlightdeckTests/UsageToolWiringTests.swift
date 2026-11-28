import Foundation
import Testing
@testable import Flightdeck

/// Usage MCP Tool and Reset Fix, batch 6: `get_usage` end to end through
/// the PRODUCTION wiring. Every call enters at
/// `workspace.attention.onMCPRequest` (the closure `PaneWorkspace.init`
/// installs), so the token-to-pane attribution, the per-request
/// `MCPToolRouter`, the `usage:` argument it is built with, and
/// `PaneWorkspace`'s own `UsageReporting` conformance are all on the path.
/// Rows R-W2 (SP-U11, rows B3 and B22), R-W3 (SP-U7, rows B6 and B7) and
/// R-W4 (SP-U10, row B14).
///
/// The workspace shape is `StatusLineRoutingTests.aRoutedStatusLineReachesTheRailRows`'s:
/// panes are opened with spawning off (so they are never spawned and a
/// Claude pane's `claudeConfigDir` stays `nil`, the default dir), and the
/// monitor is injected with polling off. The secure store is an injected
/// `InMemorySecureValueStore`, so a secure variable never touches the
/// Keychain.
///
/// Expected values are literals: account ids are spelled out per plan
/// section 4 step 6's id rules, percents are the bodies' own literals.
@MainActor
@Suite("get_usage through the workspace")
struct UsageToolWiringTests {
    private typealias U = UsageMonitorTests
    private static let t0 = UsageMonitorTests.t0

    private static let getUsageBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_usage","arguments":{}}}"#.utf8)

    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.usage-tool-wiring-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private static func makeWorkspace(monitor: UsageMonitor) -> PaneWorkspace {
        PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: false,
            windowStore: FakeWindowStore(),
            secureValueStore: InMemorySecureValueStore(),
            usageMonitor: monitor
        )
    }

    private static func claudeMonitor() -> UsageMonitor {
        let monitor = UsageMonitor(codexReader: { [:] }, installedKinds: { [.claude] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        // start() caches the installed set; no loop runs with polling off.
        monitor.start()
        return monitor
    }

    // MARK: - The call and its answer

    private struct RPCEnvelope: Decodable {
        struct Failure: Decodable { let code: Int; let message: String }
        struct Content: Decodable { let type: String; let text: String }
        struct Payload: Decodable {
            let content: [Content]?
            let isError: Bool?
        }
        let result: Payload?
        let error: Failure?
    }

    /// The text of a successful `get_usage` answer, decoded. Requires HTTP
    /// 200, a JSON-RPC result (not an error) and `isError` false.
    private func callGetUsage(_ workspace: PaneWorkspace, token: SpawnToken) throws -> (text: String, value: JSONValue) {
        let handler = try #require(workspace.attention.onMCPRequest, "PaneWorkspace.init installs onMCPRequest")
        let response = handler(token, Self.getUsageBody)
        try #require(response.status == 200, "get_usage answers HTTP 200, got \(response.status)")
        let body = try #require(response.body, "get_usage has a body")
        let envelope = try JSONDecoder().decode(RPCEnvelope.self, from: body)
        let payload = try #require(envelope.result, "get_usage answers a JSON-RPC result, not an error: \(String(decoding: body, as: UTF8.self))")
        let text = try #require(payload.content?.first?.text, "a tool result carries one text content item")
        try #require(payload.isError == false, "get_usage is not a tool error: \(text)")
        return (text, try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))
    }

    private func accounts(_ value: JSONValue) throws -> [JSONValue] {
        guard case .array(let accounts)? = value["accounts"] else {
            Issue.record("the report carries an accounts array")
            throw CancellationError()
        }
        return accounts
    }

    private func account(_ value: JSONValue, id: String) throws -> JSONValue {
        let all = try accounts(value)
        let ids = all.compactMap { $0["id"]?.stringValue }
        return try #require(all.first { $0["id"]?.stringValue == id }, "the report lists account \(id); ids: \(ids)")
    }

    private func usedPercent(_ account: JSONValue, window: String) -> JSONValue? {
        guard case .array(let windows)? = account["windows"] else { return nil }
        return windows.first { $0["window"]?.stringValue == window }?["usedPercent"]
    }

    // MARK: - R-W2

    /// **Row R-W2 (SP-U11, rows B3 and B22).** A Claude pane's own status
    /// line, routed through the workspace's `AttentionCenter` at t0 (week
    /// 18.5), is what `get_usage` answers through `onMCPRequest`: account
    /// `claude:default`, `isYou` true, week 18.5. The same token then posts
    /// week 6 at t0 + 600 (same `resets_at`, so only rule 0 accepts it); a
    /// second call reads 6.0, so the report is built per call from the live
    /// monitor.
    ///
    /// Production edit that makes this fail: leave `PaneWorkspace.swift`'s
    /// router built without `usage: self` (M-R3, "usage is not available");
    /// return `nil` from `usageReport` (stub S6); build the report once and
    /// reuse it (M-R4, 18.5 on the second call); M-A0 (18.5 on the second
    /// call).
    @Test func getUsageReadsTheMonitorLiveThroughTheWorkspace() throws {
        let monitor = Self.claudeMonitor()
        let workspace = Self.makeWorkspace(monitor: monitor)
        let workstream = try #require(workspace.createWorkstream(name: "U"), "premise: a workstream")
        let claude = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "c", workstreamID: workstream.id, cli: .claude)
        try #require(claude.claudeConfigDir == nil, "premise: an unspawned pane reads the default config dir")
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: claude.id), "premise: the token is registered")

        workspace.attention.routeStatusLine(token: token, body: U.body(week: 18.5), at: Self.t0)
        try #require(U.percent(monitor.claude[nil], .week) == 18.5, "premise: the routed post reached the monitor's default key")

        let first = try callGetUsage(workspace, token: token)
        let firstAccount = try account(first.value, id: "claude:default")
        #expect(firstAccount["isYou"] == .bool(true))
        #expect(usedPercent(firstAccount, window: "seven_day") == .number(18.5))
        #expect(first.value["you"]?["paneId"]?.stringValue == claude.id.rawValue.uuidString.lowercased())
        #expect(first.value["you"]?["accountId"]?.stringValue == "claude:default")

        workspace.attention.routeStatusLine(token: token, body: U.body(week: 6), at: Self.t0.addingTimeInterval(600))
        try #require(U.percent(monitor.claude[nil], .week) == 6.0, "premise: rule 0 accepted the same source's drop")

        let second = try callGetUsage(workspace, token: token)
        #expect(usedPercent(try account(second.value, id: "claude:default"), window: "seven_day") == .number(6.0))
    }

    // MARK: - R-W3

    /// **Row R-W3 (SP-U7, rows B6 and B7).** The workspace computes the
    /// public config-dir set from the live environment: a non-secure global
    /// `CLAUDE_CONFIG_DIR=/cfg/pub` is public, a secure project-scoped
    /// `CLAUDE_CONFIG_DIR=/cfg/secret-dir` is not. With readings under both
    /// keys, the report lists `claude:/cfg/pub` and `claude:private-1` (the
    /// only redacted key), and the answer text contains no `secret-dir` at
    /// all. Premises: both keys hold readings in the monitor, so the
    /// redaction is discriminating. Paired positive: `/cfg/pub` does
    /// appear, as that account's `configDir`.
    ///
    /// Production edit that makes this fail: build `publicClaudeConfigDirs`
    /// from every record regardless of `isSecure`, or from the monitor's
    /// keys (M-B2 at the wiring site); omit the public set (every key
    /// redacted, no `claude:/cfg/pub`).
    @Test func theWorkspaceRedactsASecureConfigDir() throws {
        let monitor = Self.claudeMonitor()
        let workspace = Self.makeWorkspace(monitor: monitor)
        let project = UUID()
        try #require(workspace.environment.add(name: "CLAUDE_CONFIG_DIR", value: "/cfg/pub", isSecure: false, projectID: nil) == nil, "premise: the public variable was added")
        try #require(workspace.environment.add(name: "CLAUDE_CONFIG_DIR", value: "/cfg/secret-dir", isSecure: true, projectID: project) == nil, "premise: the secure variable was added")
        try #require(!workspace.environment.variables.contains { $0.value == "/cfg/secret-dir" }, "premise: a secure record holds no value")

        monitor.ingestClaudeStatusLine(U.body(week: 30), receivedAt: Self.t0, configDir: "/cfg/pub")
        monitor.ingestClaudeStatusLine(U.body(week: 70), receivedAt: Self.t0, configDir: "/cfg/secret-dir")
        try #require(U.percent(monitor.claude["/cfg/pub"], .week) == 30.0, "premise: the public key holds a reading")
        try #require(U.percent(monitor.claude["/cfg/secret-dir"], .week) == 70.0, "premise: the secret key holds a reading")

        let workstream = try #require(workspace.createWorkstream(name: "U"), "premise: a workstream")
        let claude = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "c", workstreamID: workstream.id, cli: .claude)
        try #require(claude.claudeConfigDir == nil, "premise: the caller reads the default config dir")
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: claude.id), "premise: the token is registered")

        let answer = try callGetUsage(workspace, token: token)
        let ids = try accounts(answer.value).compactMap { $0["id"]?.stringValue }
        // Footer sort ("" < "/cfg/pub" < "/cfg/secret-dir"): the caller's
        // default key first, then the public key, then the redacted one.
        #expect(ids == ["claude:default", "claude:/cfg/pub", "claude:private-1"])
        let publicAccount = try account(answer.value, id: "claude:/cfg/pub")
        #expect(publicAccount["configDir"]?.stringValue == "/cfg/pub")
        #expect(publicAccount["configDirRedacted"] == .bool(false))
        let privateAccount = try account(answer.value, id: "claude:private-1")
        #expect(privateAccount["configDir"] == .null)
        #expect(privateAccount["configDirRedacted"] == .bool(true))
        #expect(usedPercent(privateAccount, window: "seven_day") == .number(70.0), "the redacted account still reports its figures")
        #expect(!answer.text.contains("secret-dir"))
        #expect(answer.text.contains("/cfg/pub"), "paired positive: the public path is shown")
    }

    // MARK: - R-W4

    /// **Row R-W4 (SP-U10, row B14).** A Codex caller's own root follows
    /// its project's effective `CODEX_HOME`: project P sets
    /// `CODEX_HOME=/p/codex` over a global `CODEX_HOME=/x/codex`, the pane
    /// is in P, and the monitor holds a reading for `/p/codex/sessions`.
    /// The report marks `codex:/p/codex/sessions` as `isYou` and names it
    /// as `you.accountId`. A wrong root would be listed as its own
    /// synthetic account and marked instead, so the fixture discriminates
    /// project scope from global scope and from the default root.
    ///
    /// Production edit that makes this fail: pass `projectID: nil` to
    /// `CodexSessionTails.sessionsRoot(forProject:...)` (the global root,
    /// `/x/codex/sessions`, is marked); use the default root; leave the
    /// Codex root unset for a Codex caller (`accountUnknownReason`).
    @Test func aCodexCallersOwnRootFollowsItsProject() async throws {
        let tail = (data: UsageParsersTests.tail([UsageParsersTests.pinnedCodexLine]), dropFirstLine: false)
        let parsed = UsageParsers.codexResult(fromTails: [tail])
        let ownRoot = "/p/codex/sessions"
        let monitor = UsageMonitor(codexReader: { [ownRoot: parsed] }, installedKinds: { [.claude, .codex] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        monitor.start()
        let workspace = Self.makeWorkspace(monitor: monitor)
        await monitor.refreshCodex()
        guard case .reading? = monitor.codex[ownRoot] else {
            Issue.record("premise: the monitor holds a Codex reading for \(ownRoot)")
            return
        }

        let project = UUID()
        try #require(workspace.environment.add(name: "CODEX_HOME", value: "/x/codex", isSecure: false, projectID: nil) == nil, "premise: the global CODEX_HOME was added")
        try #require(workspace.environment.add(name: "CODEX_HOME", value: "/p/codex", isSecure: false, projectID: project) == nil, "premise: the project CODEX_HOME was added")
        let workstream = try #require(workspace.createWorkstream(name: "U"), "premise: a workstream")
        let codex = workspace.openPane(projectID: project, folderPath: TestScratch.root.path, displayName: "x", workstreamID: workstream.id, cli: .codex)
        try #require(codex.projectID == project, "premise: the pane is in project P")
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: codex.id), "premise: the token is registered")

        let answer = try callGetUsage(workspace, token: token)
        let own = try account(answer.value, id: "codex:/p/codex/sessions")
        #expect(own["isYou"] == .bool(true))
        #expect(own["state"]?.stringValue == "reading")
        #expect(answer.value["you"]?["accountId"]?.stringValue == "codex:/p/codex/sessions")
        #expect(answer.value["you"]?["cli"]?.stringValue == "codex")
        let marked = try accounts(answer.value).filter { $0["isYou"] == .bool(true) }.compactMap { $0["id"]?.stringValue }
        #expect(marked == ["codex:/p/codex/sessions"], "exactly one account is the caller's")
    }

    // MARK: - R-W5 (Plan Amendment 1, finding 3)

    /// **Row R-W5 (SP-U16's production half, row A38).** A global
    /// non-secure `CODEX_HOME=/x/codex` makes `/x/codex/sessions` a polled
    /// root, and the monitor holds R-W4's pinned reading for it. Call 1
    /// lists `codex:/x/codex/sessions` (paired positive). The variable is
    /// then made secure: `setSecure` succeeds and the monitor still holds
    /// the frozen reading (premises, so the omission is the report's doing,
    /// not an emptied monitor). Call 2 names no `/x/codex` anywhere: no
    /// account id, no `sessionsRoot`, and not in the answer text (slashes
    /// are unescaped there since `5184be1`, so the needle can match).
    ///
    /// Production edit that makes this fail: M-C2, compute
    /// `publicCodexRoots` from `usageMonitor.codex.keys` (stub S9's
    /// placeholder) rather than from `CodexSessionTails.sessionsRoots`;
    /// M-C1, `make` ignores `publicCodexRoots`; read the variables once at
    /// workspace start rather than per call.
    @Test func aCodexRootMadeSecureIsNoLongerReported() async throws {
        let tail = (data: UsageParsersTests.tail([UsageParsersTests.pinnedCodexLine]), dropFirstLine: false)
        let parsed = UsageParsers.codexResult(fromTails: [tail])
        let root = "/x/codex/sessions"
        let monitor = UsageMonitor(codexReader: { [root: parsed] }, installedKinds: { [.claude, .codex] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        monitor.start()
        let workspace = Self.makeWorkspace(monitor: monitor)
        try #require(workspace.environment.add(name: "CODEX_HOME", value: "/x/codex", isSecure: false, projectID: nil) == nil, "premise: the global CODEX_HOME was added")
        await monitor.refreshCodex()
        guard case .reading? = monitor.codex[root] else {
            Issue.record("premise: the monitor holds a Codex reading for /x/codex/sessions")
            return
        }

        let workstream = try #require(workspace.createWorkstream(name: "U"), "premise: a workstream")
        let claude = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "c", workstreamID: workstream.id, cli: .claude)
        try #require(claude.claudeConfigDir == nil, "premise: the caller reads the default config dir")
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: claude.id), "premise: the token is registered")

        let before = try callGetUsage(workspace, token: token)
        let polled = try account(before.value, id: "codex:/x/codex/sessions")
        #expect(polled["sessionsRoot"]?.stringValue == root, "paired positive: a polled root is reported")
        #expect(before.text.contains("/x/codex"), "paired positive: the needle matches the answer text")

        let record = try #require(workspace.environment.variables.first { $0.name == "CODEX_HOME" }, "premise: the CODEX_HOME record")
        let toggled = workspace.environment.setSecure(id: record.id, true)
        guard case .success = toggled else {
            Issue.record("premise: setSecure succeeded")
            return
        }
        try #require(workspace.environment.variables.contains { $0.name == "CODEX_HOME" && $0.isSecure }, "premise: the record is now secure")
        try #require(monitor.codex[root] != nil, "premise: the monitor still holds the frozen reading")

        let after = try callGetUsage(workspace, token: token)
        let all = try accounts(after.value)
        #expect(!all.contains { ($0["id"]?.stringValue ?? "").contains("/x/codex") }, "no account id names the now-secure root")
        #expect(!all.contains { ($0["sessionsRoot"]?.stringValue ?? "").contains("/x/codex") }, "no sessionsRoot names the now-secure root")
        #expect(!after.text.contains("/x/codex"))
    }
}
