import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Slice A: MCP registration at spawn, through a
/// real `PaneSession` and `FakeChildProcessPort` (nothing forks). Rows T3,
/// T4, T12, M11 (the argv order), SP-10 at spawn, and `messagingState` per
/// CLI.
///
/// Every spawn here has a listener port of 4242 handed in by closure
/// unless the row is about there being none; no listener runs, since the
/// assertions are about the `ChildSpawnRequest` and the files written.
@MainActor
@Suite("Messaging at spawn (Slice A)")
struct MessagingSpawnWiringTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture

    private static func locator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.messaging-spawn-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in kind == .shell ? ["/bin/zsh"] : ["/fixture/agent/bin/agent"] },
            isExecutable: { _ in true }
        )
    }

    private func makeSession(cli: CLIKind, port: FakeChildProcessPort, claudeSessionID: UUID? = nil, initialState: PaneSessionState? = nil, listenerPort: UInt16? = 4242) throws -> PaneSession {
        // `nil` default resolved in the body: `PaneSessionState` is
        // main-actor isolated, and a default-argument expression is not.
        let session = PaneSession(
            identity: PaneIdentity(folderPath: W.makeTempDirectory()),
            port: port,
            spawnPermitted: true,
            claudeSessionID: claudeSessionID,
            cli: cli,
            initialState: initialState ?? .idle,
            locator: try Self.locator()
        )
        session.onNeedsHookListenerPort = { listenerPort }
        return session
    }

    private func layOut(_ session: PaneSession) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
    }

    private func argument(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag) else { return nil }
        return F.element(arguments, index + 1)
    }

    // MARK: - Claude: order and state

    /// **The Claude argv.** `--settings` (hooks), then `--mcp-config` naming
    /// `mcp.json` in this spawn's own attempt directory, then the plan's
    /// `--session-id`: `hookArguments + messagingArguments + plan.arguments`.
    /// `messagingState` is `.available` and `messagingPort` is the port.
    ///
    /// Production edit that makes this fail: never call
    /// `MessagingConfigWriter`; append the MCP flags after the plan's; leave
    /// `messagingState` at `.notStarted`.
    @Test func aClaudeSpawnPassesItsMCPConfigBetweenHooksAndThePlan() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        layOut(session)
        #expect(session.state == .running)
        let arguments = try #require(port.startedRequests.first?.arguments, "the pane spawned")
        let settings = try #require(arguments.firstIndex(of: "--settings"), "hooks are wired")
        let mcp = try #require(arguments.firstIndex(of: "--mcp-config"), "the MCP config is on the argv")
        let sessionIDFlag = try #require(arguments.firstIndex(of: "--session-id"), "the plan's flag is present")
        #expect(settings < mcp)
        #expect(mcp < sessionIDFlag)
        let path = try #require(argument(after: "--mcp-config", in: arguments))
        let expected = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1).appendingPathComponent("mcp.json")
        #expect(URL(fileURLWithPath: path).standardizedFileURL.path == expected.standardizedFileURL.path)
        #expect(session.messagingState == .available)
        #expect(session.messagingPort == 4242)
    }

    /// **Row M11 at spawn.** A Codex resume: every `-c` flag, the MCP pair
    /// included, precedes the `resume` subcommand, which stays last before
    /// its id (F12: a global option after `resume` is rejected).
    ///
    /// Production edit that makes this fail: build the argv as
    /// `hookArguments + plan.arguments + messagingArguments`.
    @Test func aCodexResumeKeepsEveryDashCBeforeTheResumeSubcommand() throws {
        let port = FakeChildProcessPort()
        let conversation = UUID()
        let session = try makeSession(cli: .codex, port: port, claudeSessionID: conversation, initialState: .dormant)
        layOut(session)
        session.resume()
        #expect(session.state == .running)
        let arguments = try #require(port.startedRequests.first?.arguments, "the pane spawned")
        #expect(arguments.contains { $0.hasPrefix("mcp_servers.klassterm.url=") }, "the MCP url pair is present")
        #expect(arguments.contains { $0.hasPrefix("mcp_servers.klassterm.http_headers_helper=") }, "the helper pair is present")
        let resume = try #require(arguments.firstIndex(of: "resume"), "the plan's subcommand is present")
        let lastDashC = try #require(arguments.lastIndex(of: "-c"))
        #expect(lastDashC < resume)
        #expect(Array(arguments.suffix(2)) == ["resume", conversation.uuidString])
        #expect(session.messagingState == .available)
    }

    // MARK: - T3, T4: fail open

    /// **Row T3.** No listener port: no hooks, no MCP, the pane still
    /// starts, `messagingState` is `.unavailable` and there is no port.
    /// Paired positive: `aClaudeSpawnPassesItsMCPConfigBetweenHooksAndThePlan`.
    ///
    /// Production edit that makes this fail: refuse to spawn; leave the
    /// state `.notStarted`; write MCP config with no port.
    @Test func aSpawnWithoutAListenerWiresNoMessagingAndStillStarts() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port, listenerPort: nil)
        layOut(session)
        #expect(session.state == .running)
        let arguments = try #require(port.startedRequests.first?.arguments, "the pane spawned")
        #expect(!arguments.contains("--mcp-config"))
        #expect(!arguments.contains("--settings"))
        guard case .unavailable = session.messagingState else {
            Issue.record("expected .unavailable with no listener, got \(session.messagingState)")
            return
        }
        #expect(session.messagingPort == nil)
    }

    /// **Row T4, Claude.** A directory planted where `mcp.json` goes makes
    /// the MCP write throw: the pane still spawns WITH its hooks and
    /// without `--mcp-config`, and `messagingState` is `.unavailable`.
    ///
    /// Production edit that makes this fail: let the MCP failure abort the
    /// hook config (no `--settings`) or the spawn.
    @Test func anMCPConfigFailureStillSpawnsWithHooks() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let blocker = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1).appendingPathComponent("mcp.json", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        layOut(session)
        #expect(session.state == .running)
        let arguments = try #require(port.startedRequests.first?.arguments, "the pane spawned")
        #expect(arguments.contains("--settings"), "hooks survive an MCP failure")
        #expect(!arguments.contains("--mcp-config"))
        if case .unavailable = session.hookChannelState {
            Issue.record("the hook channel must not be marked unavailable by an MCP failure")
        }
        guard case .unavailable = session.messagingState else {
            Issue.record("expected .unavailable after an MCP write failure, got \(session.messagingState)")
            return
        }
    }

    /// **Row T4, Codex.** Directories planted at both helper files: the
    /// Codex hook flags survive, no `mcp_servers.` flag is passed, and
    /// `messagingState` is `.unavailable`.
    ///
    /// Production edit that makes this fail: share one `do/catch` between
    /// hooks and MCP.
    @Test func anMCPConfigFailureStillSpawnsCodexWithHooks() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .codex, port: port)
        let directory = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1)
        for name in ["mcp-headers.json", "mcp-headers.sh"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
        }
        layOut(session)
        #expect(session.state == .running)
        let arguments = try #require(port.startedRequests.first?.arguments, "the pane spawned")
        #expect(arguments.contains("--dangerously-bypass-hook-trust"), "hooks survive an MCP failure")
        #expect(!arguments.contains { $0.hasPrefix("mcp_servers.") })
        guard case .unavailable = session.messagingState else {
            Issue.record("expected .unavailable after an MCP write failure, got \(session.messagingState)")
            return
        }
    }

    // MARK: - messagingState per CLI

    /// A shell pane is `.notApplicable` and gets no MCP flag even with a
    /// listener; a conversation pane that has not spawned is `.notStarted`.
    ///
    /// Production edit that makes this fail: wire MCP for every CLI; report
    /// a shell as `.unavailable`.
    @Test func messagingStateIsNotApplicableForAShellAndNotStartedBeforeASpawn() throws {
        let shellPort = FakeChildProcessPort()
        let shell = try makeSession(cli: .shell, port: shellPort)
        layOut(shell)
        #expect(shell.state == .running)
        let arguments = try #require(shellPort.startedRequests.first?.arguments)
        #expect(!arguments.contains("--mcp-config"))
        #expect(shell.messagingState == .notApplicable)

        let dormant = try makeSession(cli: .claude, port: FakeChildProcessPort(), claudeSessionID: UUID(), initialState: .dormant)
        #expect(dormant.messagingState == .notStarted)
    }

    // MARK: - T12: restart

    /// **Row T12.** After the child exits and the pane restarts, the new
    /// spawn names `mcp.json` in the attempt-2 directory, carrying a token
    /// different from attempt 1's, and the old token was retired.
    ///
    /// Production edit that makes this fail: reuse the first attempt's
    /// config; cache the path across spawns.
    @Test func aRestartWiresFreshMessagingConfig() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        final class Retired { var tokens: [SpawnToken] = [] }
        let retired = Retired()
        session.onTokenRetired = { retired.tokens.append($0) }
        layOut(session)
        let firstArguments = try #require(port.startedRequests.first?.arguments, "attempt 1 spawned")
        let firstPath = try #require(argument(after: "--mcp-config", in: firstArguments), "attempt 1 has an MCP config")
        let firstToken = try F.claudeMCPToken(at: URL(fileURLWithPath: firstPath))

        port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
        session.restart()
        #expect(port.startedRequests.count == 2, "premise: the restart spawned again")
        let secondArguments = try #require(F.element(port.startedRequests, 1)?.arguments)
        let secondPath = try #require(argument(after: "--mcp-config", in: secondArguments), "attempt 2 has an MCP config")
        let expected = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 2).appendingPathComponent("mcp.json")
        #expect(URL(fileURLWithPath: secondPath).standardizedFileURL.path == expected.standardizedFileURL.path)
        let secondToken = try F.claudeMCPToken(at: URL(fileURLWithPath: secondPath))
        #expect(secondToken != firstToken)
        #expect(retired.tokens.map(\.hex).contains(firstToken))
        #expect(session.messagingState == .available)
    }

    // MARK: - SP-10

    /// **SP-10 at spawn, both CLIs.** The token (read back from the spawn's
    /// own headers file) appears in no argv element and no environment
    /// entry; Claude's `mcp.json` is `0600`, Codex's helper `0700` and its
    /// JSON `0600`.
    ///
    /// Production edit that makes this fail: put `http_headers={...}` in a
    /// Codex `-c`; export the token as an environment variable; write the
    /// files with default permissions.
    @Test func theMCPTokenIsOnlyInItsOwnFiles() throws {
        for cli in [CLIKind.claude, .codex] {
            let port = FakeChildProcessPort()
            let session = try makeSession(cli: cli, port: port)
            layOut(session)
            let request = try #require(port.startedRequests.first, "\(cli) spawned")
            let token = try F.tokenFromHeadersFile(paneID: session.id, attempt: 1)
            #expect(!request.arguments.contains { $0.contains(token.hex) }, "\(cli): the token is on the argv")
            #expect(!request.environment.contains { $0.contains(token.hex) }, "\(cli): the token is in the environment")
            let directory = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1)
            switch cli {
            case .claude:
                #expect(try F.mode(of: directory.appendingPathComponent("mcp.json")) == 0o600)
                #expect(try F.claudeMCPToken(at: directory.appendingPathComponent("mcp.json")) == token.hex, "the MCP header carries this spawn's token")
            case .codex:
                #expect(try F.mode(of: directory.appendingPathComponent("mcp-headers.sh")) == 0o700)
                #expect(try F.mode(of: directory.appendingPathComponent("mcp-headers.json")) == 0o600)
            case .hermes:
                // Not iterated: the loop above runs Claude and Codex only.
                break
            case .shell:
                break
            }
        }
    }
}
