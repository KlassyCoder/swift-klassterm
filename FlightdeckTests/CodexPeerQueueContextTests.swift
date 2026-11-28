import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Exercises the actual spawn, token registry and hook-based UUID discovery.
/// There is no context setter and no real child or loopback listener starts.
@MainActor
final class CodexPeerQueueContextFixture {
    final class Settings {
        var executable = "/fixture/original-node/bin/codex"
    }

    let settings: Settings
    let session: PaneSession
    let port: FakeChildProcessPort
    let attention: AttentionCenter
    let threadID: UUID
    private let defaults: UserDefaults
    private let defaultsSuite: String
    var entries = [EnvironmentEntry("CODEX_HOME", "/fixture/original-account"), EnvironmentEntry("OPENAI_API_KEY", "fixture-auth")]
    var addGeneratedSecret = false
    private(set) var mintedTokens: [SpawnToken] = []
    private(set) var retiredTokens: [SpawnToken] = []
    private(set) var persistedIDs: [UUID] = []

    init(cli: CLIKind = .codex, restored: Bool = false) throws {
        let suite = "com.klassconcepts.Flightdeck.tests.native-codex-context.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let threadID = try #require(UUID(uuidString: "33333333-3333-4333-8333-333333333333"))
        let settings = Settings()
        let port = FakeChildProcessPort()
        let attention = AttentionCenter(notifier: FakeAttentionNotifier())
        let session = PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path), port: port,
            spawnPermitted: true, displayName: "Original pane label",
            claudeSessionID: restored ? threadID : nil, cli: cli,
            initialState: restored ? .dormant : .idle,
            locator: CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in [settings.executable] }, isExecutable: { _ in true })
        )
        self.defaultsSuite = suite
        self.defaults = defaults
        self.threadID = threadID
        self.settings = settings
        self.port = port
        self.attention = attention
        self.session = session
        attention.resolvePane = { [weak session] id in session?.id == id ? session : nil }
        session.onNeedsHookListenerPort = { 51_234 }
        session.onTokenMinted = { [weak self] paneID, token in
            guard let self else { return false }
            let registered = attention.register(token: token, paneID: paneID)
            if registered { mintedTokens.append(token) }
            return registered
        }
        session.onTokenRetired = { [weak self] token in
            guard let self else { return }
            retiredTokens.append(token)
            attention.retire(token: token)
        }
        session.onSessionIDMinted = { [weak self] _, id in self?.persistedIDs.append(id) }
        session.onNeedsUserEnvironment = { [weak self] in .success(self?.entries ?? []) }
        session.onNeedsMCPServers = { [weak self] _, _ in
            guard self?.addGeneratedSecret == true else { return .success(.empty) }
            let server = MCPResolvedServer(
                name: "fixture-auth-server", transport: .stdio, command: "/fixture/server", arguments: [], url: nil,
                environment: [MCPResolvedEntry(name: "TOKEN", value: .environmentVariable("FLIGHTDECK_MCP_SECRET_1"))], headers: []
            )
            return .success(MCPSpawnInputs(servers: [server], secretEntries: [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "fixture-generated-secret")]))
        }
    }

    func spawn() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
    }

    func discover(_ id: UUID? = nil) throws {
        let token = try #require(mintedTokens.last, "premise: real spawn registered a token")
        attention.route(token: token, event: HookEvent(hookEventName: "SessionStart", sessionID: id ?? threadID, cwd: session.identity.folderPath, source: "startup"))
        try #require(session.claudeSessionID == (id ?? threadID), "premise: production hook routing discovered the exact UUID")
    }

    func spawnAndDiscover() throws {
        spawn()
        try #require(session.state == .running, "premise: the real fake-port spawn confirmed")
        try #require(port.startedRequests.count == 1, "premise: one child started")
        try discover()
        try #require(persistedIDs == [threadID], "premise: hook discovery persisted the exact UUID")
    }

    /// Independent conversion oracle preserves data by rejoining ALL later
    /// components. SwiftTerm emits USER twice when present, with the same
    /// value each time; retain the first effective value and require later
    /// occurrences to agree. Literal assertions in T7 pin the tricky values.
    func expectedEnvironment(from spawn: ChildSpawnRequest) throws -> [String: String] {
        var result: [String: String] = [:]
        for entry in spawn.environment {
            let components = entry.components(separatedBy: "=")
            let name = try #require(components.first)
            try #require(components.count >= 2, "premise: child environment is NAME=value")
            if name.hasPrefix("FLIGHTDECK_MCP_SECRET_") { continue }
            let value = components.dropFirst().joined(separator: "=")
            if let effectiveValue = result[name] {
                try #require(effectiveValue == value, "premise: repeated child environment names have identical values")
            } else {
                result[name] = value
            }
        }
        return result
    }

    func close() {
        session.close()
        if port.isRunning {
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        }
        attention.stop()
        defaults.removePersistentDomain(forName: defaultsSuite)
    }

    func requireRequest() throws -> CodexPeerQueueRequest {
        try #require(session.codexPeerQueueRequest(), "confirmed running Codex spawn must publish its native request")
    }
}

@MainActor
@Suite("Native Codex peer queue confirmed context")
struct CodexPeerQueueContextTests {
    /// C1/S2: fails if the accessor is absent, resolves the executable
    /// anew, or loses the actual child cwd/environment/generation/UUID.
    @Test func c1ConfirmedSpawnUsesExactChildContext() throws {
        let fixture = try CodexPeerQueueContextFixture()
        defer { fixture.close() }
        try fixture.spawnAndDiscover()
        let spawn = try #require(fixture.port.startedRequests.first)
        try #require(spawn.executablePath == "/fixture/original-node/bin/codex")
        let request = try fixture.requireRequest()
        #expect(request.paneID == fixture.session.id)
        #expect(request.threadID == fixture.threadID)
        #expect(request.generation == 1)
        #expect(request.context.executablePath == "/fixture/original-node/bin/codex")
        #expect(request.context.workingDirectory == spawn.workingDirectory)
        #expect(request.context.environment == (try fixture.expectedEnvironment(from: spawn)))
        #expect(fixture.session.codexPeerQueueContext == request.context)
    }

    /// C2: fails if a failed or refused start publishes context or reuses
    /// the previous confirmed generation's snapshot. Same-pane positive
    /// control is required before stopping and attempting the failed spawn.
    @Test(arguments: ["forkFailed", "refusedUnderTestHost", "alreadyRunning"])
    func c2UnconfirmedSpawnCannotReuseOldContext(outcome: String) throws {
        let fixture = try CodexPeerQueueContextFixture()
        defer { fixture.close() }
        try fixture.spawnAndDiscover()
        _ = try fixture.requireRequest()
        fixture.session.stop()
        fixture.port.simulateTermination(generation: 1, rawWaitStatus: 0)
        try #require(fixture.session.state == .dormant, "premise: old generation retired")
        let oldToken = try #require(fixture.mintedTokens.first)
        try #require(fixture.retiredTokens.contains(oldToken))
        switch outcome {
        case "forkFailed": fixture.port.startOutcomes = [.forkFailed]
        case "refusedUnderTestHost": fixture.port.startOutcomes = [.refusedUnderTestHost]
        default: fixture.port.startOutcomes = [.alreadyRunning]
        }
        fixture.session.resume()
        try #require(fixture.port.startedRequests.count == 2, "premise: second start actually attempted")
        #expect(fixture.session.codexPeerQueueContext == nil)
        #expect(fixture.session.codexPeerQueueRequest() == nil)
    }

    /// C3 restored half: fails if a persisted UUID is enough to fabricate
    /// context for a dormant pane. A separate actual spawn permits first.
    @Test func c3RestoredDormantPaneHasNoContext() throws {
        let control = try CodexPeerQueueContextFixture()
        defer { control.close() }
        try control.spawnAndDiscover()
        _ = try control.requireRequest()
        let restored = try CodexPeerQueueContextFixture(restored: true)
        defer { restored.close() }
        try #require(restored.session.state == .dormant)
        try #require(restored.session.claudeSessionID == restored.threadID)
        try #require(restored.port.startedRequests.isEmpty)
        #expect(restored.session.codexPeerQueueContext == nil)
        #expect(restored.session.codexPeerQueueRequest() == nil)
    }

    /// C3 discovery half: fails if a running id-less pane invents a UUID
    /// or refuses to permit after real token-authenticated hook discovery.
    @Test func c3RunningPaneRequiresDiscoveredUUID() throws {
        let control = try CodexPeerQueueContextFixture()
        defer { control.close() }
        try control.spawnAndDiscover()
        _ = try control.requireRequest()
        let fixture = try CodexPeerQueueContextFixture()
        defer { fixture.close() }
        fixture.spawn()
        try #require(fixture.session.state == .running)
        try #require(fixture.session.claudeSessionID == nil, "premise: fresh Codex has no minted UUID")
        #expect(fixture.session.codexPeerQueueRequest() == nil)
        try fixture.discover()
        let request = try fixture.requireRequest()
        #expect(request.threadID == fixture.threadID)
    }

    /// C4/S2: fails if a live request reads edited settings or a new label
    /// rather than the confirmed snapshot, or restart retains old context.
    @Test func c4RenameAndConfigEditTakeEffectOnlyAtConfirmedRestart() async throws {
        let fixture = try CodexPeerQueueContextFixture()
        defer { fixture.close() }
        try fixture.spawnAndDiscover()
        let original = try fixture.requireRequest()
        fixture.session.displayName = "Renamed pane label"
        fixture.entries = [EnvironmentEntry("CODEX_HOME", "/fixture/replacement-account"), EnvironmentEntry("OPENAI_API_KEY", "replacement-auth")]
        fixture.settings.executable = "/fixture/replacement-node/bin/codex"
        try #require(fixture.session.displayName == "Renamed pane label")
        #expect(fixture.session.codexPeerQueueRequest() == original)
        fixture.session.restart()
        fixture.port.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(fixture.session.codexPeerQueueContext == nil)
        for _ in 0..<2_000 {
            if fixture.port.startedRequests.count == 2 { break }
            await Task.yield()
        }
        try #require(fixture.port.startedRequests.count == 2, "premise: restart completed its production main-actor hop")
        try #require(fixture.session.state == .running)
        let restarted = try fixture.requireRequest()
        #expect(restarted.paneID == original.paneID)
        #expect(restarted.threadID == original.threadID)
        #expect(restarted.generation == 2)
        #expect(restarted.context.executablePath == "/fixture/replacement-node/bin/codex")
        #expect(restarted.context.environment["CODEX_HOME"] == "/fixture/replacement-account")
        #expect(restarted.context.environment["OPENAI_API_KEY"] == "replacement-auth")
        let spawn = try #require(fixture.port.startedRequests.last)
        #expect(restarted.context.environment == (try fixture.expectedEnvironment(from: spawn)))
    }

    /// C5/S2: fails if stop/retirement leaves context usable, or a fresh
    /// confirmed generation targets the retired conversation's UUID/account.
    @Test func c5RetirementClearsContextAndFreshGenerationUsesNewUUID() throws {
        let fixture = try CodexPeerQueueContextFixture()
        defer { fixture.close() }
        try fixture.spawnAndDiscover()
        let original = try fixture.requireRequest()
        fixture.session.stop()
        #expect(fixture.session.codexPeerQueueRequest() == nil)
        fixture.port.simulateTermination(generation: 1, rawWaitStatus: 0)
        try #require(fixture.session.state == .dormant)
        #expect(fixture.session.codexPeerQueueContext == nil)
        #expect(fixture.session.codexPeerQueueRequest() == nil)
        fixture.entries = [EnvironmentEntry("CODEX_HOME", "/fixture/next-generation")]
        fixture.session.startFreshSession()
        try #require(fixture.port.startedRequests.count == 2)
        try #require(fixture.session.state == .running)
        try #require(fixture.session.claudeSessionID == nil, "premise: new fresh Codex generation waits for discovery")
        #expect(fixture.session.codexPeerQueueRequest() == nil)
        let nextID = try #require(UUID(uuidString: "44444444-4444-4444-8444-444444444444"))
        try #require(nextID != original.threadID)
        try fixture.discover(nextID)
        let request = try fixture.requireRequest()
        #expect(request.generation == 2)
        #expect(request.threadID == nextID)
        #expect(request.paneID == original.paneID)
        #expect(request.context.environment["CODEX_HOME"] == "/fixture/next-generation")
    }

    /// C1 CLI boundary: fails if a non-Codex child publishes a native
    /// queue context. The paired Codex confirmed spawn must permit first.
    @Test(arguments: [CLIKind.claude, .shell])
    func c1OtherCLIsNeverPublishNativeContext(cli: CLIKind) throws {
        let control = try CodexPeerQueueContextFixture()
        defer { control.close() }
        try control.spawnAndDiscover()
        _ = try control.requireRequest()
        let fixture = try CodexPeerQueueContextFixture(cli: cli)
        defer { fixture.close() }
        fixture.spawn()
        try #require(fixture.session.state == .running)
        #expect(fixture.session.codexPeerQueueContext == nil)
        #expect(fixture.session.codexPeerQueueRequest() == nil)
    }
}
