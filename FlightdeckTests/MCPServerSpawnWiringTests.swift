import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, the spawn path through a real `PaneSession`
/// (plan section 5.4): what reaches the port's `ChildSpawnRequest`, what is
/// written to the attempt directory, and what a refusal leaves behind
/// (rows R4, R38 to R41, R43 to R46; properties SP-M4, SP-M5, SP-M8,
/// SP-M14, SP-M19).
///
/// **Every child is `FakeChildProcessPort`**: nothing forks or execs. The
/// session's `onNeedsMCPServers` closure is scripted here, so these tests
/// pin the SESSION's handling of each outcome; the registry's resolution
/// and the workspace's wiring are pinned in their own suites.
///
/// Every attempt directory is keyed by a fresh `PaneID`, so nothing here
/// can collide with another suite's directory (the P3 review F7 lesson).
@MainActor
@Suite("MCP servers at spawn (MCP Server Definitions)")
struct MCPServerSpawnWiringTests {

    // MARK: - Fixtures

    private static func locator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.mcp-spawn-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in kind == .shell ? ["/bin/zsh"] : ["/fixture/agent/bin/agent"] },
            isExecutable: { _ in true }
        )
    }

    private func makeSession(cli: CLIKind, port: FakeChildProcessPort, claudeSessionID: UUID? = nil) throws -> PaneSession {
        PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: port,
            spawnPermitted: true,
            claudeSessionID: claudeSessionID,
            cli: cli,
            initialState: claudeSessionID == nil ? .idle : .dormant,
            locator: try Self.locator()
        )
    }

    private func layOut(_ session: PaneSession) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
    }

    private func awaitCondition(iterations: Int = 200, _ condition: () -> Bool) async {
        for _ in 0..<iterations {
            if condition() { return }
            await Task.yield()
        }
    }

    private static let gh = MCPResolvedServer(
        name: "gh", transport: .stdio, command: "/usr/bin/gh-mcp", arguments: ["--flag"], url: nil,
        environment: [MCPResolvedEntry(name: "GITHUB_TOKEN", value: .environmentVariable("FLIGHTDECK_MCP_SECRET_1"))],
        headers: []
    )

    private static let ghInputs = MCPSpawnInputs(servers: [gh], secretEntries: [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "fixture-token")])

    private func attemptDirectory(_ session: PaneSession, _ attempt: Int) -> URL {
        HookConfigWriter.attemptDirectory(paneID: session.id, attempt: attempt)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    @MainActor
    final class Calls {
        var mcp: [(cli: CLIKind, codexHome: String?)] = []
        var minted = 0
    }

    // MARK: - Claude: the file, the flag, the secrets

    /// **Plan 5.4 for Claude, R26, SP-M1's spawn half.** A Claude pane with
    /// one resolved server passes `--mcp-config <attempt 1>/mcp-servers.json`,
    /// that file exists with mode 0600 and decodes to the server, the
    /// request's environment carries the secret entry exactly once, and the
    /// closure was asked once with `(.claude, nil)`.
    ///
    /// Production edit that makes this fail: never consult
    /// `onNeedsMCPServers`; write the file somewhere the attempt directory
    /// bookkeeping does not track; or pass `mcpSecretEntries` nowhere.
    @Test func aClaudePaneReceivesTheConfigFileAndItsSecrets() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let calls = Calls()
        session.onNeedsMCPServers = { cli, home in
            calls.mcp.append((cli, home))
            return .success(Self.ghInputs)
        }

        layOut(session)

        let request = try #require(port.startedRequests.first, "the session never asked the port to start")
        let flag = try #require(request.arguments.firstIndex(of: "--mcp-config"), "no --mcp-config flag: \(request.arguments)")
        let path = try #require(request.arguments.dropFirst(flag + 1).first, "--mcp-config has no path")
        #expect(path == attemptDirectory(session, 1).appendingPathComponent("mcp-servers.json").path)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any], "the file is not a JSON object")
        let servers = try #require(object["mcpServers"] as? [String: Any], "no mcpServers key")
        #expect(Array(servers.keys) == ["gh"])
        #expect(request.environment.filter { $0.hasPrefix("FLIGHTDECK_MCP_SECRET_1=") } == ["FLIGHTDECK_MCP_SECRET_1=fixture-token"])
        #expect(calls.mcp.count == 1)
        #expect(calls.mcp.first?.cli == .claude)
        #expect(calls.mcp.first?.codexHome == nil)
    }

    /// **R43.** With the attention listener ready, the hook writer and the
    /// MCP writer share attempt 1's directory: `settings.json`, `headers`
    /// and `mcp-servers.json` all exist there after the spawn.
    ///
    /// Production edit that makes this fail: have either writer refuse an
    /// existing directory; or number the MCP write's attempt differently.
    @Test func bothFilesCoexistInOneAttemptDirectory() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        session.onNeedsHookListenerPort = { 45_001 }
        session.onTokenMinted = { _, _ in true }
        session.onTokenRetired = { _ in }
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }

        layOut(session)

        let directory = attemptDirectory(session, 1)
        #expect(exists(directory.appendingPathComponent("settings.json")))
        #expect(exists(directory.appendingPathComponent("headers")))
        #expect(exists(directory.appendingPathComponent("mcp-servers.json")))
        #expect(session.state == .running)
    }

    // MARK: - SP-M8: argv order

    /// **SP-M8, Claude, M1/M9.** On a resumed Claude pane with hooks, the
    /// order is `--settings <p> --mcp-config <p> --resume <id>`: the element
    /// after the (variadic) `--mcp-config` path starts with `--`, so no
    /// positional argument is swallowed as a second config file.
    ///
    /// Production edit that makes this fail (the plan's falsifier): build
    /// the argv as `hookArguments + plan.arguments + mcpServerArguments`.
    @Test func claudeMCPFlagSitsBetweenHooksAndThePlan() throws {
        let port = FakeChildProcessPort()
        let sessionID = UUID()
        let session = try makeSession(cli: .claude, port: port, claudeSessionID: sessionID)
        session.onNeedsHookListenerPort = { 45_002 }
        session.onTokenMinted = { _, _ in true }
        session.onTokenRetired = { _ in }
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }

        session.resume()

        let args = try #require(port.startedRequests.first?.arguments, "the resumed pane never started")
        let settings = try #require(args.firstIndex(of: "--settings"), "premise: hooks were wired: \(args)")
        let mcp = try #require(args.firstIndex(of: "--mcp-config"), "no --mcp-config: \(args)")
        let resume = try #require(args.firstIndex(of: "--resume"), "premise: this is a resume: \(args)")
        #expect(settings < mcp)
        #expect(mcp < resume)
        let afterPath = try #require(args.dropFirst(mcp + 2).first, "nothing follows the config path")
        #expect(afterPath.hasPrefix("--"))
        #expect(args.last?.lowercased() == sessionID.uuidString.lowercased())
    }

    /// **SP-M8, Codex.** Every MCP `-c` element precedes the `resume`
    /// subcommand (F12: options after a subcommand are rejected), with the
    /// paired value check that the element after the MCP `-c` is exactly
    /// the server's inline table (so the index check cannot pass on a hook
    /// flag of the same shape).
    ///
    /// Production edit that makes this fail: append the MCP arguments after
    /// `plan.arguments`.
    @Test func everyCodexMCPFlagPrecedesTheResumeSubcommand() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .codex, port: port, claudeSessionID: UUID())
        let server = MCPResolvedServer(name: "a", transport: .stdio, command: "/bin/true", arguments: [], url: nil, environment: [], headers: [])
        session.onNeedsMCPServers = { _, _ in .success(MCPSpawnInputs(servers: [server], secretEntries: [])) }

        session.resume()

        let args = try #require(port.startedRequests.first?.arguments, "the resumed Codex pane never started")
        let value = #"mcp_servers.a={command="/bin/true",enabled=true}"#
        let valueIndex = try #require(args.firstIndex(of: value), "the MCP -c value is missing: \(args)")
        let resume = try #require(args.firstIndex(of: "resume"), "premise: this is a Codex resume: \(args)")
        #expect(valueIndex > 0 && args.dropFirst(valueIndex - 1).first == "-c")
        #expect(valueIndex < resume)
        #expect(!args.contains("--mcp-config"))
    }

    /// **Plan 5.4, R33's session half.** A Codex pane passes the
    /// `CODEX_HOME` its user variables resolved; an empty value is unset
    /// (`nil`). A Claude pane in the same shape is asked with `.claude`.
    ///
    /// Production edit that makes this fail: pass the raw empty string; or
    /// read `CODEX_HOME` from `ProcessInfo`.
    @Test func codexIsAskedWithItsResolvedCodexHome() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .codex, port: port)
        let calls = Calls()
        session.onNeedsUserEnvironment = { .success([EnvironmentEntry("CODEX_HOME", "/fixture/codex-home")]) }
        session.onNeedsMCPServers = { cli, home in
            calls.mcp.append((cli, home))
            return .success(.empty)
        }
        layOut(session)

        let emptyPort = FakeChildProcessPort()
        let emptyHome = try makeSession(cli: .codex, port: emptyPort)
        emptyHome.onNeedsUserEnvironment = { .success([EnvironmentEntry("CODEX_HOME", "")]) }
        emptyHome.onNeedsMCPServers = { cli, home in
            calls.mcp.append((cli, home))
            return .success(.empty)
        }
        layOut(emptyHome)

        #expect(calls.mcp.count == 2)
        #expect(calls.mcp.first?.cli == .codex)
        #expect(calls.mcp.first?.codexHome == "/fixture/codex-home")
        #expect(calls.mcp.last?.codexHome == nil)
        #expect(port.startedRequests.count == 1)
        #expect(emptyPort.startedRequests.count == 1)
    }

    // MARK: - R4, SP-M5: refusal before anything is minted or written

    /// **R4, SP-M5.** A resolution failure on a fresh Claude pane: the
    /// state is `.preflightFailed` with the failure's own reason text; no
    /// session id is minted or persisted; the port is never asked; attempt
    /// 1's directory does not exist. Then the user fixes it and clicks
    /// Restart: the pane starts and only now mints.
    ///
    /// Production edit that makes this fail (the plan's falsifier): move
    /// the MCP block after the mint; or treat a failure as "no servers".
    @Test func aMissingSecureValueRefusesBeforeMinting() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let calls = Calls()
        let failure = MCPServerSpawnFailure.secureValueUnavailable(server: "gh", kind: .environment, entry: "GITHUB_TOKEN", scope: "global", status: "not found")
        var outcome: Result<MCPSpawnInputs, MCPServerSpawnFailure> = .failure(failure)
        session.onNeedsMCPServers = { _, _ in outcome }
        session.onSessionIDMinted = { _, _ in calls.minted += 1 }

        layOut(session)

        #expect(session.state == .preflightFailed(reason: "Could not read the secure environment variable GITHUB_TOKEN of MCP server gh (global) from the Keychain: not found. Re-enter it or disable the server in Settings > MCP Servers, then Restart."))
        #expect(calls.minted == 0)
        #expect(session.claudeSessionID == nil)
        #expect(port.startedRequests.isEmpty)
        #expect(!exists(attemptDirectory(session, 1)))

        outcome = .success(Self.ghInputs)
        session.restart()

        #expect(session.state == .running)
        #expect(calls.minted == 1)
        #expect(port.startedRequests.count == 1)
    }

    /// **R28's session half.** A Codex clash failure refuses the Codex pane
    /// with the clash text and starts nothing.
    ///
    /// Production edit that makes this fail: spawn the Codex pane anyway.
    @Test func aCodexClashFailureRefusesTheCodexPane() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .codex, port: port)
        session.onNeedsMCPServers = { _, _ in .failure(.codexConfigNameClash(server: "dup", path: "/fixture/home/.codex/config.toml")) }

        layOut(session)

        #expect(session.state == .preflightFailed(reason: "Codex's own configuration also defines an MCP server named dup (/fixture/home/.codex/config.toml). Codex merges the two and can refuse to start. Rename the server in Settings > MCP Servers or remove it from that file, then Restart."))
        #expect(port.startedRequests.isEmpty)
    }

    // MARK: - R44, Q3: a config write failure refuses

    /// **R44, Q3.** When `mcp-servers.json` cannot be written (a plain file
    /// planted where attempt 1's directory must go), the Claude pane is
    /// refused with the configuration-write reason, nothing is minted or
    /// started. Paired positive: a second session without the obstruction
    /// starts.
    ///
    /// Production edit that makes this fail: start the pane without its
    /// MCP servers on a write failure (the rejected Q3 option (b)).
    @Test func aConfigWriteFailureRefusesBeforeMinting() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let calls = Calls()
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        session.onSessionIDMinted = { _, _ in calls.minted += 1 }
        try FileManager.default.createDirectory(at: HookConfigWriter.hooksRoot, withIntermediateDirectories: true)
        let blocker = attemptDirectory(session, 1)
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }

        layOut(session)

        guard case .preflightFailed(let reason) = session.state else {
            Issue.record("expected .preflightFailed, got \(session.state)")
            return
        }
        #expect(reason.hasPrefix("Could not write this pane's MCP server configuration: "))
        #expect(reason.hasSuffix(". Restart to try again, or disable its MCP servers in Settings > MCP Servers."))
        #expect(calls.minted == 0)
        #expect(port.startedRequests.isEmpty)

        let otherPort = FakeChildProcessPort()
        let other = try makeSession(cli: .claude, port: otherPort)
        other.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        layOut(other)
        #expect(other.state == .running)
        #expect(otherPort.startedRequests.first?.arguments.contains("--mcp-config") == true)
    }

    // MARK: - SP-M14: the attempt directory on every non-start path

    /// **R38, SP-M14.** When the session-id persist throws AFTER the MCP
    /// file was written, attempt 1's directory is removed. Paired positive:
    /// the same setup with a succeeding persist leaves the directory with
    /// its file (so the write really happens before the mint).
    ///
    /// Production edit that makes this fail (the plan's falsifier): omit
    /// the new remove on the mint-failure branch.
    @Test func aMintFailureRemovesTheWrittenDirectory() throws {
        struct PersistFailure: Error {}
        let failingPort = FakeChildProcessPort()
        let failing = try makeSession(cli: .claude, port: failingPort)
        failing.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        failing.onSessionIDMinted = { _, _ in throw PersistFailure() }
        layOut(failing)
        guard case .preflightFailed = failing.state else {
            Issue.record("premise: the persist failure should refuse the pane, got \(failing.state)")
            return
        }
        #expect(!exists(attemptDirectory(failing, 1)))

        let okPort = FakeChildProcessPort()
        let ok = try makeSession(cli: .claude, port: okPort)
        ok.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        ok.onSessionIDMinted = { _, _ in }
        layOut(ok)
        #expect(exists(attemptDirectory(ok, 1).appendingPathComponent("mcp-servers.json")))
    }

    /// **R39, SP-M14.** `.forkFailed` after the MCP write removes attempt
    /// 1's directory (the existing `discardUnconfirmedHookConfig` path, now
    /// fed by the MCP write). Paired positive: `.started` keeps it.
    ///
    /// Production edit that makes this fail: leave
    /// `justWrittenHookConfigAttempt` unset by the MCP write.
    @Test func aForkFailureRemovesTheWrittenDirectory() throws {
        let port = FakeChildProcessPort()
        port.startOutcomes = [.forkFailed]
        let session = try makeSession(cli: .claude, port: port)
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        layOut(session)
        #expect(port.startedRequests.first?.arguments.contains("--mcp-config") == true)
        #expect(!exists(attemptDirectory(session, 1)))

        let okPort = FakeChildProcessPort()
        let ok = try makeSession(cli: .claude, port: okPort)
        ok.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        layOut(ok)
        #expect(exists(attemptDirectory(ok, 1).appendingPathComponent("mcp-servers.json")))
    }

    /// **Matrix row 30 extended to an MCP-only spawn, R41.** With no hook
    /// listener, a restart's confirmed attempt 2 removes attempt 1's
    /// directory, and closing the pane removes attempt 2's.
    ///
    /// Production edit that makes this fail: track the directory only when
    /// the hook writer ran.
    @Test func aConfirmedRestartAndACloseRemoveTheirPredecessors() async throws {
        let port = FakeChildProcessPort()
        port.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = try makeSession(cli: .claude, port: port)
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        layOut(session)
        try #require(exists(attemptDirectory(session, 1).appendingPathComponent("mcp-servers.json")), "premise: attempt 1 wrote its file")

        session.restart()
        port.startOutcomes = [.started(generation: 2, pid: 2, childFileDescriptor: 6)]
        port.simulateTermination(generation: 1, rawWaitStatus: 0)
        await awaitCondition { session.generation == 2 }
        try #require(session.generation == 2, "premise: the restart respawned")

        #expect(exists(attemptDirectory(session, 2).appendingPathComponent("mcp-servers.json")))
        #expect(!exists(attemptDirectory(session, 1)))

        session.close()
        port.simulateTermination(generation: 2, rawWaitStatus: 0)
        await awaitCondition { session.state == .closed }
        #expect(session.state == .closed)
        #expect(!exists(attemptDirectory(session, 2)))
    }

    /// **R40.** The MCP file is written, then the hook write fails (a
    /// directory planted where `headers` must go): the pane still starts
    /// (hooks fail open) with `--mcp-config` and no `--settings`, and the
    /// attempt directory is still tracked, so the next confirmed spawn
    /// removes it.
    ///
    /// Production edit that makes this fail: set
    /// `justWrittenHookConfigAttempt` only when the hook write succeeds.
    @Test func aHookWriteFailureAfterTheMCPWriteStillTracksTheDirectory() async throws {
        let port = FakeChildProcessPort()
        port.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = try makeSession(cli: .claude, port: port)
        session.onNeedsHookListenerPort = { 45_003 }
        session.onTokenMinted = { _, _ in true }
        session.onTokenRetired = { _ in }
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        let first = attemptDirectory(session, 1)
        try FileManager.default.createDirectory(at: first.appendingPathComponent("headers"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: first) }

        layOut(session)

        #expect(session.state == .running)
        let args = try #require(port.startedRequests.first?.arguments, "the pane never started")
        #expect(args.contains("--mcp-config"))
        #expect(!args.contains("--settings"))
        try #require(exists(first.appendingPathComponent("mcp-servers.json")), "premise: the MCP file was written into attempt 1")

        session.restart()
        port.startOutcomes = [.started(generation: 2, pid: 2, childFileDescriptor: 6)]
        port.simulateTermination(generation: 1, rawWaitStatus: 0)
        await awaitCondition { session.generation == 2 }
        try #require(session.generation == 2, "premise: the restart respawned")
        #expect(!exists(first))
    }

    // MARK: - SP-M4, R45: terminal panes

    /// **SP-M4, R45.** A terminal pane never consults the MCP closure (even
    /// one that would refuse), passes no MCP flag and carries no MCP
    /// secret. Paired positive in the same body: the SAME closure on a
    /// Claude pane is consulted once and refuses it.
    ///
    /// Production edit that makes this fail (the plan's falsifier): remove
    /// the `cli.carriesConversation` gate.
    @Test func aTerminalPaneConsultsNothingAndReceivesNothing() throws {
        let calls = Calls()
        let refusing: (CLIKind, String?) -> Result<MCPSpawnInputs, MCPServerSpawnFailure> = { cli, home in
            calls.mcp.append((cli, home))
            return .failure(.secureValueUnavailable(server: "gh", kind: .environment, entry: "GITHUB_TOKEN", scope: "global", status: "not found"))
        }

        let shellPort = FakeChildProcessPort()
        let shell = try makeSession(cli: .shell, port: shellPort)
        shell.onNeedsMCPServers = refusing
        layOut(shell)

        #expect(shell.state == .running)
        let request = try #require(shellPort.startedRequests.first, "the terminal pane never started")
        #expect(!request.arguments.contains("--mcp-config"))
        #expect(!request.environment.contains { $0.hasPrefix("FLIGHTDECK_MCP_") })
        #expect(calls.mcp.isEmpty)
        #expect(!exists(attemptDirectory(shell, 1)))

        let claudePort = FakeChildProcessPort()
        let claude = try makeSession(cli: .claude, port: claudePort)
        claude.onNeedsMCPServers = refusing
        layOut(claude)
        #expect(calls.mcp.count == 1)
        #expect(claudePort.startedRequests.isEmpty)
    }

    // MARK: - SP-M19, R46: a user variable cannot shadow an MCP secret

    /// **SP-M19 through a spawn.** A user variable named
    /// `FLIGHTDECK_MCP_SECRET_1` (constructed directly, bypassing
    /// validation, as a hand-edited row would be) and the MCP secret of the
    /// same name: the environment carries the MCP value exactly once.
    ///
    /// Production edit that makes this fail (the plan's falsifier): append
    /// MCP entries after user variables.
    @Test func aUserVariableCannotShadowAnMCPSecret() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        session.onNeedsUserEnvironment = { .success([EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "evil"), EnvironmentEntry("OTHER", "o")]) }
        session.onNeedsMCPServers = { _, _ in .success(MCPSpawnInputs(servers: [Self.gh], secretEntries: [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "real")])) }

        layOut(session)

        let environment = try #require(port.startedRequests.first?.environment, "the pane never started")
        #expect(environment.filter { $0.hasPrefix("FLIGHTDECK_MCP_SECRET_1=") } == ["FLIGHTDECK_MCP_SECRET_1=real"])
        #expect(environment.contains("OTHER=o"))
    }

    /// **SP-M19 at `ChildEnvironment.make`.** MCP secret entries follow
    /// Flightdeck's own entries in the given order and precede user
    /// variables; a user variable of an MCP secret's name is dropped; an
    /// MCP entry naming one of Flightdeck's own variables is dropped too.
    ///
    /// Production edit that makes this fail: ignore `mcpSecretEntries`; or
    /// append them last.
    @Test func childEnvironmentPlacesMCPSecretsBeforeUserVariables() throws {
        let environment = ChildEnvironment.make(
            homeDirectory: "/Users/u",
            paneID: PaneID(),
            userVariables: [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_2", "evil"), EnvironmentEntry("AAA", "a")],
            mcpSecretEntries: [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_2", "second"), EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "first"), EnvironmentEntry("PATH", "/evil")]
        )
        #expect(environment.filter { $0.hasPrefix("FLIGHTDECK_MCP_SECRET_") } == ["FLIGHTDECK_MCP_SECRET_2=second", "FLIGHTDECK_MCP_SECRET_1=first"])
        #expect(!environment.contains("PATH=/evil"))
        #expect(environment.filter { $0.hasPrefix("PATH=") }.count == 1)
        let secretIndex = try #require(environment.firstIndex(of: "FLIGHTDECK_MCP_SECRET_2=second"), "the MCP secret is missing")
        let userIndex = try #require(environment.firstIndex(of: "AAA=a"), "the user variable is missing")
        #expect(secretIndex < userIndex)
    }

    /// **R46.** `FLIGHTDECK_MCP_` is a reserved prefix for user variables
    /// (refused at save, with a reason); a name merely resembling it is
    /// accepted.
    ///
    /// Production edit that makes this fail: leave `reservedPrefixes` empty
    /// or unchecked in `validate`.
    @Test func theMCPSecretPrefixIsReservedForUserVariables() {
        #expect(UserEnvironment.reservedPrefixes["FLIGHTDECK_MCP_"] != nil)
        let refusal = UserEnvironment.validate(name: "FLIGHTDECK_MCP_SECRET_1", value: "x", existingInScope: [], currentTotalBytes: 0)
        if case .reserved = refusal {} else {
            Issue.record("expected .reserved, got \(String(describing: refusal))")
        }
        #expect(UserEnvironment.validate(name: "FLIGHTDECK_MCPX", value: "x", existingInScope: [], currentTotalBytes: 0) == nil)
    }

    /// **R46, the stored half.** An environment row already stored under
    /// the reserved prefix is skipped at resolution and reported not
    /// applied; its neighbour is applied.
    ///
    /// Production edit that makes this fail: filter only `reservedNames` at
    /// merge.
    @Test func aStoredPrefixedUserVariableIsNotApplied() {
        let reserved = EnvironmentVariableRecord(projectId: nil, name: "FLIGHTDECK_MCP_SECRET_1", value: "evil", isSecure: false)
        let store = FakeEnvironmentVariableStore(rows: [
            reserved,
            EnvironmentVariableRecord(projectId: nil, name: "OK_VAR", value: "ok", isSecure: false),
        ])
        let registry = EnvironmentRegistry(store: store, secureStore: FakeSecureValueStore(), isReadOnly: false, sweepPermitted: false)
        registry.load()

        #expect(registry.resolvedEntries(forProject: nil) == .success([EnvironmentEntry("OK_VAR", "ok")]))
        #expect(registry.notAppliedReason(for: reserved.id) != nil)
    }

    // MARK: - Amendment 1

    /// **Amendment 1 finding 8, A1-R16.** A directory planted where
    /// `mcp-servers.json` must go: the attempt directory is created, the
    /// file write fails, and the pane is refused with the write reason.
    /// The attempt directory must then be gone, and nothing minted.
    ///
    /// Production edit that makes this fail: return from the write-failure
    /// catch without `HookConfigWriter.remove(paneID:attempt:)` (the code at
    /// 288695b).
    @Test func aFailedConfigWriteRemovesTheAttemptDirectory() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let calls = Calls()
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        session.onSessionIDMinted = { _, _ in calls.minted += 1 }
        let directory = attemptDirectory(session, 1)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("mcp-servers.json"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        layOut(session)

        guard case .preflightFailed(let reason) = session.state else {
            Issue.record("premise: expected .preflightFailed, got \(session.state)")
            return
        }
        #expect(reason.hasPrefix("Could not write this pane's MCP server configuration:"))
        #expect(!exists(directory))
        #expect(calls.minted == 0)
        #expect(port.startedRequests.isEmpty)
    }

    /// **Amendment 1 finding 9, A1-R17 (coordinator ruling: both refusals
    /// clear the request).** A resume-failed pane asks for a fresh session;
    /// an MCP Keychain failure refuses it. After the fix, a plain Restart
    /// RESUMES the stored conversation: `--resume <X>`, no `--session-id`,
    /// `claudeSessionID == X`, nothing minted.
    ///
    /// Production edit that makes this fail: leave `wantsFreshSession`
    /// untouched on an MCP refusal (the code at 288695b), so the later
    /// Restart silently discards the conversation and mints a new id.
    @Test func anMCPRefusalClearsAPendingFreshSession() throws {
        let port = FakeChildProcessPort()
        let sessionID = UUID()
        let session = PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: port,
            spawnPermitted: true,
            claudeSessionID: sessionID,
            cli: .claude,
            initialState: .resumeFailed(sessionID: sessionID, rawWaitStatus: 256),
            locator: try Self.locator()
        )
        let calls = Calls()
        var outcome: Result<MCPSpawnInputs, MCPServerSpawnFailure> = .failure(.secureValueUnavailable(server: "gh", kind: .environment, entry: "GITHUB_TOKEN", scope: "global", status: "not found"))
        session.onNeedsMCPServers = { _, _ in outcome }
        session.onSessionIDMinted = { _, _ in calls.minted += 1 }

        session.startFreshSession()
        guard case .preflightFailed = session.state else {
            Issue.record("premise: the fresh-session attempt should be refused, got \(session.state)")
            return
        }

        outcome = .success(Self.ghInputs)
        session.restart()

        let args = try #require(port.startedRequests.first?.arguments, "the Restart never started")
        let resume = try #require(args.firstIndex(of: "--resume"), "the Restart did not resume: \(args)")
        #expect(args.dropFirst(resume + 1).first == sessionID.uuidString)
        #expect(!args.contains("--session-id"))
        #expect(session.claudeSessionID == sessionID)
        #expect(calls.minted == 0)
    }

    /// **Amendment 1 finding 9, A1-R18.** The same shape refused by an
    /// ENVIRONMENT-variable Keychain failure. **Green at 288695b by design:**
    /// it pins the existing code (the environment refusal already clears
    /// the request, which `environment-variables.md` misdescribed), so the
    /// two refusals cannot drift apart again.
    ///
    /// Production edit that makes this fail: drop `wantsFreshSession =
    /// false` from the user-environment refusal branch.
    @Test func anEnvironmentRefusalClearsAPendingFreshSession() throws {
        let port = FakeChildProcessPort()
        let sessionID = UUID()
        let session = PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: port,
            spawnPermitted: true,
            claudeSessionID: sessionID,
            cli: .claude,
            initialState: .resumeFailed(sessionID: sessionID, rawWaitStatus: 256),
            locator: try Self.locator()
        )
        let calls = Calls()
        var outcome: Result<[EnvironmentEntry], UserEnvironmentFailure> = .failure(.secureValueUnavailable(name: "API_TOKEN", scope: "global", status: "not found"))
        session.onNeedsUserEnvironment = { outcome }
        session.onSessionIDMinted = { _, _ in calls.minted += 1 }

        session.startFreshSession()
        guard case .preflightFailed = session.state else {
            Issue.record("premise: the fresh-session attempt should be refused, got \(session.state)")
            return
        }

        outcome = .success([])
        session.restart()

        let args = try #require(port.startedRequests.first?.arguments, "the Restart never started")
        let resume = try #require(args.firstIndex(of: "--resume"), "the Restart did not resume: \(args)")
        #expect(args.dropFirst(resume + 1).first == sessionID.uuidString)
        #expect(!args.contains("--session-id"))
        #expect(session.claudeSessionID == sessionID)
        #expect(calls.minted == 0)
    }

    /// **Re-review N3, finding 9 on the WRITE-failure branch.** A
    /// resume-failed pane asks for a fresh session; the MCP config write
    /// fails (a directory planted at `<attempt 1>/mcp-servers.json`) and
    /// refuses it. With the blocker gone, a plain Restart RESUMES the
    /// stored conversation: `--resume <X>`, no `--session-id`,
    /// `claudeSessionID == X`, nothing minted.
    ///
    /// **Green at a3d78c5 by construction**; its red comes from a mutation.
    /// `anMCPRefusalClearsAPendingFreshSession` pins only the `.failure`
    /// branch.
    ///
    /// Production edit that makes this fail: delete `wantsFreshSession =
    /// false` from the config-write-failure catch in `attemptSpawn`.
    @Test func aConfigWriteFailureClearsAPendingFreshSession() throws {
        let port = FakeChildProcessPort()
        let sessionID = UUID()
        let session = PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: port,
            spawnPermitted: true,
            claudeSessionID: sessionID,
            cli: .claude,
            initialState: .resumeFailed(sessionID: sessionID, rawWaitStatus: 256),
            locator: try Self.locator()
        )
        let calls = Calls()
        session.onNeedsMCPServers = { _, _ in .success(Self.ghInputs) }
        session.onSessionIDMinted = { _, _ in calls.minted += 1 }
        let directory = attemptDirectory(session, 1)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("mcp-servers.json"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        session.startFreshSession()
        guard case .preflightFailed(let reason) = session.state else {
            Issue.record("premise: the fresh-session attempt should be refused, got \(session.state)")
            return
        }
        try #require(reason.hasPrefix("Could not write this pane's MCP server configuration:"), "premise: refused by the write, not something else: \(reason)")

        try? FileManager.default.removeItem(at: directory)
        try #require(!exists(directory.appendingPathComponent("mcp-servers.json")), "premise: the blocker is gone")
        session.restart()

        let args = try #require(port.startedRequests.first?.arguments, "the Restart never started")
        let resume = try #require(args.firstIndex(of: "--resume"), "the Restart did not resume: \(args)")
        #expect(args.dropFirst(resume + 1).first == sessionID.uuidString)
        #expect(!args.contains("--session-id"))
        #expect(session.claudeSessionID == sessionID)
        #expect(calls.minted == 0)
    }
}
