import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Slice F (Amendment 2 decision 5): the `/statusline` route from the wire
/// to the rail. Row F17 and property SP-F7 (attribution only to a live
/// `.claude` pane), the parser's new path, and the workspace's wiring from
/// `AttentionCenter` into `UsageMonitor` and out through
/// `usageRows(now:)`.
///
/// **Placement differs from the plan's test name.** The plan names F17's
/// test `HookListenerTests.statusLineFromANonClaudeTokenIsDropped`, but
/// `HookListener` has no pane registry and cannot see a pane's `cli`: the
/// token-to-pane lookup lives in `AttentionCenter`, exactly as it does for
/// `/hook`. The test is here, against `AttentionCenter.routeStatusLine`.
@MainActor
@Suite("Status-line routing (slice F)")
struct StatusLineRoutingTests {

    // MARK: - Fixtures

    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.statusline-routing-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A running pane of `cli`, spawned through the fake port with no hook
    /// wiring (the token is registered by hand below).
    private func runningSession(_ cli: CLIKind, environment: [EnvironmentEntry] = []) -> PaneSession {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, cli: cli, locator: Self.succeedingLocator())
        session.onNeedsUserEnvironment = { .success(environment) }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        return session
    }

    final class Received {
        var bodies: [Data] = []
        var times: [Date] = []
        var configDirs: [String?] = []
        /// Usage MCP Tool and Reset Fix (R-W0): the fourth argument.
        var tokens: [SpawnToken] = []
    }

    private func makeCenter(_ panes: [PaneSession], received: Received) -> AttentionCenter {
        let center = AttentionCenter(listener: HookListener(), notifier: FakeAttentionNotifier())
        center.resolvePane = { id in panes.first { $0.id == id } }
        center.onStatusLine = { body, at, configDir, token in
            received.bodies.append(body)
            received.times.append(at)
            received.configDirs.append(configDir)
            received.tokens.append(token)
        }
        return center
    }

    static let body = Data(UsageParsersTests.pinnedClaudeBody.utf8)
    static let t0 = Date(timeIntervalSince1970: 1_790_690_000)

    // MARK: - F17 / SP-F7

    /// Row F17 and SP-F7: a registered token of a live Codex pane or of a
    /// shell pane is dropped; the same body from a live Claude pane's token
    /// is handed on once, with the routing time.
    ///
    /// Production edit that makes this fail (M-F7): skip the `.claude` check
    /// (both drops then arrive); drop everything.
    @Test func statusLineFromANonClaudeTokenIsDropped() {
        let claude = runningSession(.claude)
        let codex = runningSession(.codex)
        let shell = runningSession(.shell)
        #expect(claude.state == .running && codex.state == .running && shell.state == .running, "premise: all three panes are live")
        let received = Received()
        let center = makeCenter([claude, codex, shell], received: received)
        let claudeToken = SpawnToken.mint()
        let codexToken = SpawnToken.mint()
        let shellToken = SpawnToken.mint()
        #expect(center.register(token: claudeToken, paneID: claude.id))
        #expect(center.register(token: codexToken, paneID: codex.id))
        #expect(center.register(token: shellToken, paneID: shell.id))

        center.routeStatusLine(token: codexToken, body: Self.body, at: Self.t0)
        center.routeStatusLine(token: shellToken, body: Self.body, at: Self.t0)
        center.routeStatusLine(token: claudeToken, body: Self.body, at: Self.t0)

        #expect(received.bodies == [Self.body])
        #expect(received.times == [Self.t0])
        #expect(received.configDirs == [nil], "a pane with no CLAUDE_CONFIG_DIR reports the default key")
    }

    /// Row F17's other shapes: an unknown token, a retired Claude token, and
    /// a registered token whose pane no longer resolves are all dropped.
    /// Paired positive: a live, registered Claude token in the same centre
    /// is handed on.
    ///
    /// Production edit that makes this fail: route without the registry
    /// lookup; forget `retire`; hand on a token whose pane is gone.
    @Test func statusLineFromARetiredOrUnknownTokenIsDropped() {
        let claude = runningSession(.claude)
        let received = Received()
        let center = makeCenter([claude], received: received)

        center.routeStatusLine(token: SpawnToken.mint(), body: Self.body, at: Self.t0)

        let retired = SpawnToken.mint()
        #expect(center.register(token: retired, paneID: claude.id))
        center.retire(token: retired)
        center.routeStatusLine(token: retired, body: Self.body, at: Self.t0)

        let orphan = SpawnToken.mint()
        #expect(center.register(token: orphan, paneID: PaneID()))
        center.routeStatusLine(token: orphan, body: Self.body, at: Self.t0)

        #expect(received.bodies.isEmpty)

        let live = SpawnToken.mint()
        #expect(center.register(token: live, paneID: claude.id))
        center.routeStatusLine(token: live, body: Self.body, at: Self.t0)
        #expect(received.bodies.count == 1, "paired positive: a live Claude token is handed on")
    }

    /// **R7-1d.** A pane spawned with `CLAUDE_CONFIG_DIR=/d` records it, and
    /// `routeStatusLine` hands `"/d"` to `onStatusLine`, so the reading is
    /// keyed by that pane's own config dir.
    ///
    /// Production edit that makes this fail: pass `nil` (or another pane's
    /// dir) as the third argument; never record the dir at spawn.
    @Test func theRoutedConfigDirIsThePanesOwn() {
        let claude = runningSession(.claude, environment: [EnvironmentEntry("CLAUDE_CONFIG_DIR", "/d")])
        #expect(claude.state == .running, "premise: the pane is live")
        let received = Received()
        let center = makeCenter([claude], received: received)
        let token = SpawnToken.mint()
        #expect(center.register(token: token, paneID: claude.id))
        center.routeStatusLine(token: token, body: Self.body, at: Self.t0)
        #expect(received.configDirs == ["/d"])
    }

    /// **R-W0** (row A19; SP-U13). `routeStatusLine` hands the posting
    /// spawn token itself to `onStatusLine` as the fourth argument, so the
    /// monitor can attribute each post to one Claude process. Two live
    /// Claude panes post in turn; the tokens arrive in posting order. The
    /// body count is the premise that both posts were handed on at all.
    ///
    /// Production edit that makes this fail: M-A9, pass a freshly minted
    /// token (every post then looks like a new process's first post); pass
    /// another pane's token.
    @Test func theRoutedTokenIsTheSpawnToken() {
        let first = runningSession(.claude)
        let second = runningSession(.claude)
        #expect(first.state == .running && second.state == .running, "premise: both panes are live")
        let received = Received()
        let center = makeCenter([first, second], received: received)
        let firstToken = SpawnToken.mint()
        let secondToken = SpawnToken.mint()
        #expect(center.register(token: firstToken, paneID: first.id))
        #expect(center.register(token: secondToken, paneID: second.id))

        center.routeStatusLine(token: firstToken, body: Self.body, at: Self.t0)
        center.routeStatusLine(token: secondToken, body: Self.body, at: Self.t0)

        #expect(received.bodies.count == 2, "premise: both posts were handed on")
        #expect(received.tokens == [firstToken, secondToken])
    }

    /// The production wiring: `AttentionCenter.init` connects the listener's
    /// `onStatusLine` to its own routing, as it does `onRequest`.
    ///
    /// Production edit that makes this fail: leave `listener.onStatusLine`
    /// unassigned.
    @Test func theCenterWiresTheListenersStatusLineCallback() {
        let listener = HookListener()
        _ = AttentionCenter(listener: listener, notifier: FakeAttentionNotifier())
        #expect(listener.onStatusLine != nil)
    }

    /// **Amendment 6 item 4.** A status-line POST shares the token's `/hook`
    /// rate-limit bucket (capacity 200, refilling 50/s): 200 `/hook` routes
    /// at one instant empty it, and a status line at that same instant is
    /// dropped. Paired positive: one second later (50 tokens refilled) the
    /// same status line is handed on.
    ///
    /// Production edit that makes this fail: give `/statusline` its own
    /// bucket, or skip the rate limiter for it (the drop then arrives);
    /// consult the limiter before the token lookup and never refill.
    @Test func statusLinePostsShareTheHookRateLimit() {
        let claude = runningSession(.claude)
        let received = Received()
        let center = makeCenter([claude], received: received)
        let token = SpawnToken.mint()
        #expect(center.register(token: token, paneID: claude.id))

        for index in 0..<200 {
            center.route(token: token, event: HookEvent(hookEventName: "PreToolUse", promptID: "p\(index)"), at: Self.t0)
        }
        center.routeStatusLine(token: token, body: Self.body, at: Self.t0)
        #expect(received.bodies.isEmpty, "the status line should have found the shared bucket empty")

        center.routeStatusLine(token: token, body: Self.body, at: Self.t0.addingTimeInterval(1))
        #expect(received.bodies.count == 1, "paired positive: after a refill the status line is handed on")
    }

    /// **B12 (falsifier survivor at `72c7f84`).** An unknown token's
    /// status-line post is dropped BEFORE the rate limiter, so it creates no
    /// bucket and consumes nothing. `buckets` is private, so the effect is
    /// shown through the one later event that can see a pre-existing bucket:
    /// 200 posts (the bucket's capacity) from token `T` while `T` is unknown,
    /// all at one instant (no refill), then `T` is registered to a live
    /// Claude pane and posts once at that same instant. With the token
    /// checked first, `T` starts with a fresh, full bucket and the post is
    /// handed on; with the limiter first, the unknown posts already emptied
    /// `T`'s bucket and the post is dropped. Paired negative: the 200
    /// unknown posts themselves were handed on to nobody.
    ///
    /// A registered token is minted per spawn and never reused, so
    /// "registered after it posted" does not happen in production; the
    /// sequence is only the test's way to observe a bucket that the code
    /// says must never exist.
    ///
    /// Production edit that makes this fail (B12): swap
    /// `routeStatusLine`'s token-lookup and rate-limit guards.
    @Test func anUnknownTokenCreatesNoBucket() {
        let claude = runningSession(.claude)
        #expect(claude.state == .running, "premise: the pane is live")
        let received = Received()
        let center = makeCenter([claude], received: received)
        let token = SpawnToken.mint()

        for _ in 0..<200 {
            center.routeStatusLine(token: token, body: Self.body, at: Self.t0)
        }
        #expect(received.bodies.isEmpty, "an unknown token's posts are handed on to nobody")

        #expect(center.register(token: token, paneID: claude.id))
        center.routeStatusLine(token: token, body: Self.body, at: Self.t0)
        #expect(received.bodies.count == 1, "the token's first registered post found a full bucket")
    }

    // MARK: - The parser's new path

    private let validToken = String(repeating: "b", count: 64)

    private func request(method: String = "POST", path: String, token: String?, body: String) -> [UInt8] {
        var text = "\(method) \(path) HTTP/1.1\r\n"
        if let token { text += "X-KlassTerm-Token: \(token)\r\n" }
        text += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        text += body
        return Array(text.utf8)
    }

    /// `POST /statusline` with a well-formed token and a complete body is
    /// `.authorizedStatusLine`, carrying the token and the body unchanged.
    /// `/hook` stays `.authorized` (characterisation half).
    ///
    /// Production edit that makes this fail: leave `/statusline` a 404;
    /// return `.authorized` for it (it would then reach `HookEvent.decode`).
    @Test func statusLinePathIsItsOwnOutcome() {
        let outcome = HookRequestParser.parse(request(path: "/statusline", token: validToken, body: UsageParsersTests.pinnedClaudeBody), maxBody: 262_144)
        guard case .authorizedStatusLine(let token, let body) = outcome else {
            Issue.record("expected .authorizedStatusLine, got \(outcome)")
            return
        }
        #expect(token.hex == validToken)
        #expect(body == Data(UsageParsersTests.pinnedClaudeBody.utf8))

        let hook = HookRequestParser.parse(request(path: "/hook", token: validToken, body: "{}"), maxBody: 262_144)
        guard case .authorized = hook else {
            Issue.record("/hook must stay .authorized, got \(hook)")
            return
        }
    }

    /// The same gates as `/hook`, in the same order: wrong method 405, no
    /// token 401, oversize 413.
    ///
    /// Production edit that makes this fail: accept any method on
    /// `/statusline`; check the path after the token; skip the body cap.
    @Test func statusLinePathKeepsTheHookGates() {
        let get = HookRequestParser.parse(request(method: "GET", path: "/statusline", token: validToken, body: ""), maxBody: 262_144)
        let noToken = HookRequestParser.parse(request(path: "/statusline", token: nil, body: "{}"), maxBody: 262_144)
        let oversize = HookRequestParser.parse(request(path: "/statusline", token: validToken, body: "{}"), maxBody: 1)
        #expect(get == .reject(status: 405, reason: "method GET not allowed"))
        guard case .reject(401, _) = noToken else {
            Issue.record("expected a 401, got \(noToken)")
            return
        }
        guard case .reject(413, _) = oversize else {
            Issue.record("expected a 413, got \(oversize)")
            return
        }
    }

    /// The path's trailing-junk row: only the exact path `/statusline` is
    /// the route; orca's `/statusline/claude`, a suffix, a trailing slash
    /// and a query string are all 404. Paired positive: the exact path is
    /// not a 404.
    ///
    /// Production edit that makes this fail: match with `hasPrefix`.
    @Test func onlyTheExactStatusLinePathIsTheRoute() {
        for path in ["/statusline/claude", "/statuslinex", "/statusline/", "/statusline?x=1", "/STATUSLINE"] {
            let outcome = HookRequestParser.parse(request(path: path, token: validToken, body: "{}"), maxBody: 262_144)
            guard case .reject(404, _) = outcome else {
                Issue.record("expected a 404 for \(path), got \(outcome)")
                continue
            }
        }
        let exact = HookRequestParser.parse(request(path: "/statusline", token: validToken, body: "{}"), maxBody: 262_144)
        guard case .authorizedStatusLine = exact else {
            Issue.record("paired positive: /statusline should be its own outcome, got \(exact)")
            return
        }
    }

    // MARK: - The workspace: attention -> monitor -> rows

    private static func makeWorkspace(monitor: UsageMonitor) -> PaneWorkspace {
        PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: false,
            windowStore: FakeWindowStore(),
            usageMonitor: monitor
        )
    }

    /// End to end inside the app: a status line routed for a Claude pane the
    /// workspace owns ("live" meaning it resolves through `resolvePane`, as
    /// for `/hook`; these panes are not spawned) reaches the monitor, and
    /// `usageRows(now:)` renders it with the plan's pinned text and exact
    /// structured 5h/week progress. A Codex pane's token changes nothing.
    ///
    /// Usage footer redesign: the row carries the bold `label`, an empty
    /// `detail` (both windows have a bar and the age moved to `ageText`),
    /// the short and spoken age, and the full per-window progress models,
    /// while `text` keeps the full reading.
    ///
    /// Production edit that makes this fail: leave `attention.onStatusLine`
    /// unwired in `PaneWorkspace.init`; have `usageRows` read something other
    /// than the injected monitor; drop/swap progress while routing; or keep
    /// a barred window's value in `detail`.
    @Test func aRoutedStatusLineReachesTheRailRows() throws {
        let monitor = UsageMonitor(codexReader: { [:] }, installedKinds: { [.claude] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        // Amendment 6 item 6: start() caches the installed set; no loop runs.
        monitor.start()
        let workspace = Self.makeWorkspace(monitor: monitor)
        let workstream = try #require(workspace.createWorkstream(name: "U"), "premise: a workstream")
        let claude = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "c", workstreamID: workstream.id, cli: .claude)
        let codex = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "x", workstreamID: workstream.id, cli: .codex)
        let claudeToken = SpawnToken.mint()
        let codexToken = SpawnToken.mint()
        #expect(workspace.attention.register(token: claudeToken, paneID: claude.id))
        #expect(workspace.attention.register(token: codexToken, paneID: codex.id))

        workspace.attention.routeStatusLine(token: codexToken, body: Self.body, at: Self.t0)
        #expect(monitor.claude[nil] == nil, "a Codex pane's status line must not count")

        workspace.attention.routeStatusLine(token: claudeToken, body: Self.body, at: Self.t0)
        #expect(workspace.usageRows(now: Self.t0) == [UsageRowModel(
            kind: .claude,
            scope: nil,
            label: "Claude",
            detail: "",
            text: "Claude · 5h 42% · 7d 19% · just now",
            isStale: false,
            sessionProgress: UsageProgressModel(
                label: "5h", valueText: "42%", fraction: 0.42, level: .normal,
                accessibilityLabel: "Claude 5-hour window, 42 percent used, resets in 2 hours 46 minutes",
                resetText: "2h 46m", resetAccessibilityText: "resets in 2 hours 46 minutes"
            ),
            weeklyProgress: UsageProgressModel(
                label: "7d", valueText: "19%", fraction: 0.185, level: .normal,
                accessibilityLabel: "Claude 7-day window, 19 percent used, resets in 5 days 21 hours",
                resetText: "5d 21h", resetAccessibilityText: "resets in 5 days 21 hours"
            ),
            ageText: "just now",
            ageAccessibilityText: "updated just now"
        )])
    }

    /// **R-W1** (rows A1, A19; SP-U13, the production half of SP-U1). The
    /// R-A1 sequence routed through the workspace's own `AttentionCenter`:
    /// Claude pane A posts week 100 at t0, Claude pane B posts week 100 at
    /// t0 + 20, A posts week 6 at t0 + 600 (after `/limit-reset`, same
    /// `resets_at`). With every post attributed to its pane's spawn token,
    /// rule 0 accepts A's own drop: the monitor's default key reads 6.0,
    /// observed at t0 + 600. Three posts per token, far inside the shared
    /// rate bucket.
    ///
    /// **Extended by Plan Amendment 1** (row A22; the production half of
    /// SP-U14). B then routes its unchanged week 100 at t0 + 700 (B's second
    /// post, still inside the rate bucket): its interval is (nil, t0 + 20],
    /// before the floor t0 + 600 that A's proven drop set, so rule 2b keeps
    /// 6.0.
    ///
    /// Production edit that makes this fail: M-A10, drop the token at
    /// `PaneWorkspace`'s `onStatusLine` closure (every post unattributed,
    /// rule 3 keeps 100.0); M-A9, a fresh token per post in
    /// `routeStatusLine` (A's drop looks like a first post, 100.0); M-A0;
    /// M-F1, delete rule 2b (100.0 at the extension).
    @Test func aRoutedResetReachesTheMonitorThroughTheWorkspace() throws {
        let monitor = UsageMonitor(codexReader: { [:] }, installedKinds: { [.claude] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        monitor.start()
        let workspace = Self.makeWorkspace(monitor: monitor)
        let workstream = try #require(workspace.createWorkstream(name: "U"), "premise: a workstream")
        let paneA = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "a", workstreamID: workstream.id, cli: .claude)
        let paneB = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "b", workstreamID: workstream.id, cli: .claude)
        let tokenA = SpawnToken.mint()
        let tokenB = SpawnToken.mint()
        #expect(workspace.attention.register(token: tokenA, paneID: paneA.id))
        #expect(workspace.attention.register(token: tokenB, paneID: paneB.id))

        workspace.attention.routeStatusLine(token: tokenA, body: UsageMonitorTests.body(week: 100), at: Self.t0)
        workspace.attention.routeStatusLine(token: tokenB, body: UsageMonitorTests.body(week: 100), at: Self.t0.addingTimeInterval(20))
        #expect(UsageMonitorTests.percent(monitor.claude[nil], .week) == 100.0, "premise: both routed posts reached the monitor's default key")

        workspace.attention.routeStatusLine(token: tokenA, body: UsageMonitorTests.body(week: 6), at: Self.t0.addingTimeInterval(600))
        #expect(UsageMonitorTests.percent(monitor.claude[nil], .week) == 6.0)
        let reading = try #require(UsageMonitorTests.claudeReading(monitor.claude[nil]), "a reading")
        #expect(reading.observedAt == Self.t0.addingTimeInterval(600))

        workspace.attention.routeStatusLine(token: tokenB, body: UsageMonitorTests.body(week: 100), at: Self.t0.addingTimeInterval(700))
        #expect(UsageMonitorTests.percent(monitor.claude[nil], .week) == 6.0, "B's unchanged pre-reset repost cannot undo the reset")
    }

    /// `usageRows(now:)` renders the monitor's Codex reading through
    /// `UsageFormatting` for the monitor's installed CLIs, propagating the
    /// exact weekly progress while leaving the absent session slot nil.
    /// A CLI with one key gets an unlabelled row with `scope: nil`
    /// (coordinator decision after Amendment 7: `scope` is populated only
    /// when that CLI has several keys; the multi-key labels are
    /// `UsageFormattingTests.severalKeysAreLabelled`).
    ///
    /// Usage footer redesign: `detail` is empty (the barred week value and
    /// the age both left it); the age is `ageText`/`ageAccessibilityText`.
    ///
    /// Production edit that makes this fail: return a fixed list; ignore
    /// `installedKinds`; compact weekly progress into the session slot;
    /// drop structured progress at the workspace boundary; or keep the
    /// barred week value in `detail`.
    @Test func usageRowsRendersTheMonitorsCodexReading() async {
        let tail = (data: UsageParsersTests.tail([UsageParsersTests.pinnedCodexLine]), dropFirstLine: false)
        let parsed = UsageParsers.codexResult(fromTails: [tail])
        let root = UsageMonitorTests.root
        let monitor = UsageMonitor(codexReader: { [root: parsed] }, installedKinds: { [.codex] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        // Amendment 6 item 6: start() caches the installed set; no loop runs.
        monitor.start()
        let workspace = Self.makeWorkspace(monitor: monitor)
        await monitor.refreshCodex()
        let observed = Date(timeIntervalSince1970: UsageParsersTests.pinnedCodexObservedEpoch)
        #expect(workspace.usageRows(now: observed) == [UsageRowModel(
            kind: .codex,
            scope: nil,
            label: "Codex",
            detail: "",
            text: "Codex · 7d 35% · just now",
            isStale: false,
            sessionProgress: nil,
            weeklyProgress: UsageProgressModel(
                label: "7d", valueText: "35%", fraction: 0.35, level: .normal,
                accessibilityLabel: "Codex 7-day window, 35 percent used, resets in 5 days 15 hours",
                resetText: "5d 15h", resetAccessibilityText: "resets in 5 days 15 hours"
            ),
            ageText: "just now",
            ageAccessibilityText: "updated just now"
        )])
    }
}
