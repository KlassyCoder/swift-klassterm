import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 3, terminal panes: the session and workspace half of
/// the plan's recovery matrix (section 2.3) - what a terminal pane spawns,
/// what it never writes, which signal it gets on close, restart and quit,
/// and how it is opened, duplicated and restored. The pure half is
/// `TerminalPaneModelTests`.
///
/// **Every signal here goes to `FakeChildProcessPort`, never a real
/// process.** The fake records `(signal, generation)` and, by default,
/// ignores every signal (`isRunning` stays `true`), which is what lets a
/// test see the watchdog's and quit phase 2's SIGKILL follow. No test in
/// this file forks, execs or signals anything.
///
/// **Every shell assertion has an agent control in the same body**, built
/// the same way and differing only in `cli`, so a red on the shell arm is
/// about the shell and not about the fixture.
@MainActor
@Suite("Terminal panes: lifecycle (Pane Actions slice 3)")
struct TerminalPaneLifecycleTests {
    private typealias F = PerWindowWorkspaceFixture

    // MARK: - Fixtures

    /// The resolved agent executable for every non-shell kind. Its
    /// directory is prepended to the child `PATH`, which only matters to
    /// the environment test, which uses a shell in `/bin` instead.
    static let agentExecutable = "/fixture/agent/bin/agent"

    /// A locator that resolves `.shell` to `shellPath` and every agent to
    /// `agentExecutable`, both "executable", against a throwaway defaults
    /// suite (never `.standard`).
    private static func locator(shellPath: String) throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.terminal-pane-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let agent = agentExecutable
        return CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in kind == .shell ? [shellPath] : [agent] },
            isExecutable: { _ in true }
        )
    }

    private func makeSession(
        cli: CLIKind,
        port: FakeChildProcessPort,
        claudeSessionID: UUID? = nil,
        initialState: PaneSessionState = .idle,
        graceInterval: Duration = .seconds(2),
        shellPath: String = "/bin/zsh"
    ) throws -> PaneSession {
        PaneSession(
            identity: PaneIdentity(folderPath: F.makeTempDirectory()),
            port: port,
            spawnPermitted: true,
            claudeSessionID: claudeSessionID,
            cli: cli,
            initialState: initialState,
            graceInterval: graceInterval,
            locator: try Self.locator(shellPath: shellPath)
        )
    }

    /// A real layout pass into a windowless container, which is what
    /// spawns an `.idle` session.
    private func spawn(_ session: PaneSession) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
    }

    private func runningSession(cli: CLIKind, graceInterval: Duration = .seconds(2), shellPath: String = "/bin/zsh") throws -> (PaneSession, FakeChildProcessPort) {
        let port = FakeChildProcessPort()
        port.startOutcomes = [.started(generation: 1, pid: 4242, childFileDescriptor: 5)]
        let session = try makeSession(cli: cli, port: port, graceInterval: graceInterval, shellPath: shellPath)
        spawn(session)
        try #require(session.state == .running, "fixture premise: the \(cli) session did not reach .running, got \(session.state)")
        try #require(port.startedRequests.count == 1, "fixture premise: the \(cli) session spawned exactly once")
        return (session, port)
    }

    private static func signals(_ port: FakeChildProcessPort) -> [Int32] {
        port.signals.map { $0.signal }
    }

    private static func mentions(_ id: UUID, in arguments: [String]) -> Bool {
        let needle = id.uuidString.lowercased()
        return arguments.contains { $0.lowercased().contains(needle) }
    }

    /// Polls `condition` on the main actor, yielding between checks, for at
    /// most about `seconds`. Bounded, so a regression reads as a failed
    /// expectation rather than a hang.
    private func waitUntil(seconds: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Records every `onSessionIDMinted` call a session makes.
    @MainActor
    final class PersistLog {
        private(set) var calls: [UUID] = []
        func record(_ id: UUID) { calls.append(id) }
    }

    /// Records every token a session asks to register.
    @MainActor
    final class TokenLog {
        private(set) var minted: [SpawnToken] = []
        func mint(_ token: SpawnToken) -> Bool {
            minted.append(token)
            return true
        }
    }

    private func wireHooks(_ session: PaneSession, listenerPort: UInt16?, tokens: TokenLog) {
        session.onNeedsHookListenerPort = { listenerPort }
        session.onTokenMinted = { _, token in tokens.mint(token) }
        session.onTokenRetired = { _ in }
    }

    // MARK: - Row T2: the argv

    /// **Row T2.** A terminal pane execs what the locator resolved for
    /// `.shell`, as a login shell: `arguments == ["-l"]` exactly, in the
    /// pane's folder. Control: a Claude pane with the same locator execs
    /// the agent executable and never passes `-l`.
    ///
    /// Production edit that makes it fail: build the shell argv from the
    /// Claude arm (`--session-id <uuid>`), or pass `-i` or nothing.
    /// **RED at the stub (predicted)**: `arguments` is `[]`, not `["-l"]`.
    @Test func aShellPaneSpawnsItsLoginShellWithDashL() throws {
        let (shell, shellPort) = try runningSession(cli: .shell, shellPath: "/fixture/login/fish")
        let request = try #require(shellPort.startedRequests.first, "the shell never spawned")

        #expect(request.executablePath == "/fixture/login/fish")
        #expect(request.arguments == ["-l"])
        #expect(request.workingDirectory == shell.identity.folderPath)

        let (_, agentPort) = try runningSession(cli: .claude)
        let agentRequest = try #require(agentPort.startedRequests.first, "control: the Claude pane never spawned")
        #expect(agentRequest.executablePath == Self.agentExecutable)
        #expect(!agentRequest.arguments.contains("-l"), "control: a Claude pane passed -l: \(agentRequest.arguments)")
    }

    // MARK: - Rows T3, T4, T17: no hooks, no token, no badge

    /// **Rows T3, T4 and T17; property SP-T2.** With the attention listener
    /// ready, a terminal pane writes no hook config, registers no token,
    /// passes no hook flag, and its channel stays `.unknown`, so a hook for
    /// it cannot even be attributed (T17). With the listener NOT ready it
    /// is the same: no "Attention unavailable" badge. Its needs-you
    /// availability is `.notApplicable`, which badges nothing. Controls: a
    /// Claude pane under each wiring registers a token and passes
    /// `--settings` (ready), and is badged "Attention unavailable" (not
    /// ready).
    ///
    /// Production edit that makes it fail: leave `.shell` inside
    /// `attemptSpawn`'s hook block (any arm of it). **RED at the stub
    /// (predicted)**: the ready arm registers one token (`minted.count ==
    /// 1`, not 0) and `needsYouAvailability` is `.available`; the not-ready
    /// arm's channel is `.unavailable("attention listener not ready")`,
    /// not `.unknown`.
    @Test func aShellPaneWritesNoHookConfigAndShowsNoAttentionBadge() throws {
        // Listener ready (T3).
        let shellPort = FakeChildProcessPort()
        let shell = try makeSession(cli: .shell, port: shellPort)
        let shellTokens = TokenLog()
        wireHooks(shell, listenerPort: 55_301, tokens: shellTokens)
        spawn(shell)
        try #require(shell.state == .running, "premise: the shell spawned")
        let request = try #require(shellPort.startedRequests.first)

        #expect(shellTokens.minted.isEmpty, "a terminal pane registered a hook token")
        #expect(!request.arguments.contains("--settings") && !request.arguments.contains("-c"), "a terminal pane was passed hook flags: \(request.arguments)")
        #expect(shell.hookSettingsURL == nil)
        #expect(!FileManager.default.fileExists(atPath: HookConfigWriter.attemptDirectory(paneID: shell.id, attempt: 1).path), "a hook config directory was written for a terminal pane")
        #expect(shell.hookChannelState == .unknown)
        #expect(shell.needsYouAvailability == .notApplicable)
        #expect(PaneRowView.hookChannelBadge(for: shell.hookChannelState, cli: shell.cli) == nil)
        #expect(PaneRowView.needsYouAvailabilityBadge(for: shell.needsYouAvailability) == nil)

        let agentPort = FakeChildProcessPort()
        agentPort.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let agent = try makeSession(cli: .claude, port: agentPort)
        let agentTokens = TokenLog()
        wireHooks(agent, listenerPort: 55_302, tokens: agentTokens)
        spawn(agent)
        defer {
            // Removes the control's real hook config via `markClosed()`.
            agent.close()
            agentPort.simulateTermination(generation: 1, rawWaitStatus: 0)
        }
        let agentRequest = try #require(agentPort.startedRequests.first, "control: the Claude pane never spawned")
        #expect(agentTokens.minted.count == 1, "control: the same wiring registers a Claude token")
        #expect(agentRequest.arguments.contains("--settings"), "control: the same wiring passes --settings to Claude")
        #expect(agent.hookChannelState == .awaitingHandshake)

        // Listener not ready (T4).
        let quietPort = FakeChildProcessPort()
        let quietShell = try makeSession(cli: .shell, port: quietPort)
        let quietTokens = TokenLog()
        wireHooks(quietShell, listenerPort: nil, tokens: quietTokens)
        spawn(quietShell)
        try #require(quietShell.state == .running, "premise: the shell spawned with no listener")
        #expect(quietShell.hookChannelState == .unknown, "a terminal pane was badged for a listener it never needs: \(quietShell.hookChannelState)")
        #expect(PaneRowView.hookChannelBadge(for: quietShell.hookChannelState, cli: quietShell.cli) == nil)

        let quietAgent = try makeSession(cli: .claude, port: FakeChildProcessPort())
        wireHooks(quietAgent, listenerPort: nil, tokens: TokenLog())
        spawn(quietAgent)
        #expect(quietAgent.hookChannelState == .unavailable("attention listener not ready"), "control")
        #expect(PaneRowView.hookChannelBadge(for: quietAgent.hookChannelState, cli: .claude) == "Attention unavailable", "control")
    }

    // MARK: - Rows T5 and T6: never an id, never a resume

    /// **Row T5 at the session; property SP-T1.** A terminal pane holding a
    /// stored id (row T12's downgrade-then-upgrade path, see
    /// `TerminalPaneModelTests.aShellPlanIsAlwaysFreshAndNeverCarriesAnID`)
    /// resumes from `.dormant` as a fresh login shell: argv exactly
    /// `["-l"]`, never naming the stored id, and nothing is persisted.
    /// Control: the identical Claude pane resumes its id.
    ///
    /// Production edit that makes it fail: let `.shell` take `plan`'s
    /// shared resume guard. **RED at the stub (predicted)**: the stub
    /// resumes, and the `(.shell, _)` argv arm is `[]`, not `["-l"]`.
    @Test func aShellWithAStoredIDNeverResumesAndNeverPersists() throws {
        let stale = UUID()
        let shellPort = FakeChildProcessPort()
        let shell = try makeSession(cli: .shell, port: shellPort, claudeSessionID: stale, initialState: .dormant)
        let persisted = PersistLog()
        shell.onSessionIDMinted = { _, id in persisted.record(id) }

        shell.resume()

        try #require(shell.state == .running, "premise: Start Shell spawned, got \(shell.state)")
        let request = try #require(shellPort.startedRequests.first)
        #expect(request.arguments == ["-l"])
        #expect(!Self.mentions(stale, in: request.arguments), "a terminal pane's argv names a stored id: \(request.arguments)")
        #expect(persisted.calls.isEmpty, "a terminal pane persisted an id")

        let agentPort = FakeChildProcessPort()
        let agent = try makeSession(cli: .claude, port: agentPort, claudeSessionID: stale, initialState: .dormant)
        agent.resume()
        let agentRequest = try #require(agentPort.startedRequests.first, "control: the Claude pane never spawned")
        #expect(agentRequest.arguments == ["--resume", stale.uuidString], "control: the same stored id resumes a Claude pane")
    }

    /// **Row T6; property SP-T5.** A terminal pane that exits non-zero
    /// within the 3 s resume-failure window is `.exited`, never
    /// `.resumeFailed`, even when it carries a stored id (the case where
    /// the classification could otherwise fire). Controls in the same
    /// body: the identical Claude fixture IS classified `.resumeFailed`,
    /// and a shell with no id is `.exited`.
    ///
    /// Production edit that makes it fail: set `lastLaunchWasResume` for
    /// shells, or let a shell plan be `.resume`. **RED at the stub
    /// (predicted)**: the stub resumes the shell, so its state is
    /// `.resumeFailed(sessionID: stale, rawWaitStatus: 256)`, not
    /// `.exited(rawWaitStatus: 256)`.
    @Test func aShellThatExitsNonZeroFastIsExitedNotResumeFailed() throws {
        let stale = UUID()
        let shellPort = FakeChildProcessPort()
        shellPort.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let shell = try makeSession(cli: .shell, port: shellPort, claudeSessionID: stale, initialState: .dormant)
        shell.resume()
        try #require(shell.state == .running, "premise: the shell spawned")

        shellPort.simulateTermination(generation: 1, rawWaitStatus: 256)

        #expect(shell.state == .exited(rawWaitStatus: 256))

        let agentPort = FakeChildProcessPort()
        agentPort.startOutcomes = [.started(generation: 1, pid: 2, childFileDescriptor: 6)]
        let agent = try makeSession(cli: .claude, port: agentPort, claudeSessionID: stale, initialState: .dormant)
        agent.resume()
        try #require(agent.state == .running, "control premise: the Claude pane spawned")
        agentPort.simulateTermination(generation: 1, rawWaitStatus: 256)
        #expect(agent.state == .resumeFailed(sessionID: stale, rawWaitStatus: 256), "control: the same fixture is a resume failure for Claude")

        let (plain, plainPort) = try runningSession(cli: .shell)
        plainPort.simulateTermination(generation: 1, rawWaitStatus: 256)
        #expect(plain.state == .exited(rawWaitStatus: 256))
    }

    /// **Property SP-T1, the discovery half.** A terminal pane never
    /// persists or adopts a session id handed to
    /// `noteDiscoveredSessionID(_:)`, however one might arrive. Permit: the
    /// same call on a Codex pane (its only way to learn an id) persists it.
    ///
    /// Production edit that makes it fail: leave the first-sight persist
    /// path open for `.shell`. **RED at the stub (predicted)**: the call
    /// returns `true`, persists once, and sets `claudeSessionID`.
    @Test func aShellNeverPersistsADiscoveredSessionID() throws {
        let shell = try makeSession(cli: .shell, port: FakeChildProcessPort())
        let shellPersisted = PersistLog()
        shell.onSessionIDMinted = { _, id in shellPersisted.record(id) }

        #expect(shell.noteDiscoveredSessionID(UUID()) == false)
        #expect(shellPersisted.calls.isEmpty)
        #expect(shell.claudeSessionID == nil)

        let codex = try makeSession(cli: .codex, port: FakeChildProcessPort())
        let codexPersisted = PersistLog()
        codex.onSessionIDMinted = { _, id in codexPersisted.record(id) }
        let discovered = UUID()
        #expect(codex.noteDiscoveredSessionID(discovered) == true, "permit: a Codex pane adopts its first discovered id")
        #expect(codexPersisted.calls == [discovered])
    }

    // MARK: - Rows T15 and T16: the environment at spawn

    /// **Rows T15 and T16 at the spawn.** A terminal pane whose shell the
    /// locator resolved to `/fixture/login/fish` (a path no environment
    /// variable or literal default could supply) gets exactly one
    /// `SHELL=/fixture/login/fish`, Flightdeck's standard `PATH` with that
    /// shell's directory prepended (it is not already a member, per
    /// `ChildEnvironment`'s rule), and never `CLAUDE_CODE_CHILD_SESSION`.
    /// Control: a Claude pane's environment has no `SHELL=` at all.
    ///
    /// Production edit that makes it fail: omit `shellPath:` from
    /// `attemptSpawn`'s `ChildEnvironment.make` call, pass it for every
    /// kind, seed `SHELL` from `ProcessInfo`, or write a literal
    /// `/bin/zsh`. **RED at the stub (predicted)**: no `SHELL=` entry in
    /// the shell's environment. **At 77943dc (predicted green)**: the
    /// implementation passes the resolved executable path.
    @Test func aShellPaneEnvironmentCarriesShellAndTheStandardPath() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fishPath = "PATH=/fixture/login:\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        let (_, shellPort) = try runningSession(cli: .shell, shellPath: "/fixture/login/fish")
        let request = try #require(shellPort.startedRequests.first)
        try #require(request.executablePath == "/fixture/login/fish", "premise: the locator seam resolved the fixture shell")
        let environment = request.environment
        #expect(environment.filter { $0.hasPrefix("SHELL=") } == ["SHELL=/fixture/login/fish"])
        #expect(environment.filter { $0.hasPrefix("PATH=") } == [fishPath])
        #expect(!environment.contains { $0.hasPrefix("CLAUDE_CODE_CHILD_SESSION=") })

        let (_, agentPort) = try runningSession(cli: .claude)
        let agentEnvironment = try #require(agentPort.startedRequests.first).environment
        #expect(agentEnvironment.filter { $0.hasPrefix("SHELL=") }.isEmpty, "control: a Claude pane carries SHELL: \(agentEnvironment)")
    }

    // MARK: - Rows T7, T8, T10: close and restart signals

    /// **Row T7 (fixture 6.2); property SP-T3.** Closing a running terminal
    /// pane sends SIGHUP to its process group, on its own generation; the
    /// watchdog's escalation then adds SIGKILL, giving exactly `[SIGHUP,
    /// SIGKILL]`. Control (row T10): closing a Claude pane still sends
    /// exactly `[SIGTERM]`.
    ///
    /// Production edit that makes it fail: hard-code SIGTERM in `close()`,
    /// or send `cli.closeSignal` to agents too with a wrong table. **RED
    /// at the stub (predicted)**: the shell records `[SIGTERM]`, not
    /// `[SIGHUP]`.
    @Test func closingAShellPaneSendsSIGHUP() throws {
        let (shell, port) = try runningSession(cli: .shell)

        shell.close()

        #expect(Self.signals(port) == [SIGHUP])
        #expect(port.signals.map { $0.generation } == [1])
        #expect(shell.state == .terminating(intent: .close))

        shell.escalateIfStillTerminating(generation: 1)
        #expect(Self.signals(port) == [SIGHUP, SIGKILL])

        let (agent, agentPort) = try runningSession(cli: .claude)
        agent.close()
        #expect(Self.signals(agentPort) == [SIGTERM], "control: an agent's close signal is unchanged")
    }

    /// **Row T7's second half and row T8; property SP-T4, the bound.** A
    /// terminal pane that ignores SIGHUP (the fake never exits) is still
    /// bounded by the grace interval, because `close()` and `restart()`
    /// ARM the termination watchdog for shells exactly as for agents, and
    /// the watchdog's body then escalates to SIGKILL on the same
    /// generation. Asserted in the suite's own convention: the armed flag
    /// is read immediately, and the watchdog body
    /// (`escalateIfStillTerminating(generation:)`) is called directly
    /// rather than slept through; the real timer does not fire under the
    /// test host (observed at 2ca0c58: no SIGKILL within 3 s at a 20 ms
    /// grace, for the agent control too). Agent control: a Claude close
    /// arms the watchdog and records `[SIGTERM]`, then `[SIGTERM,
    /// SIGKILL]`. Negative: a shell closed from `.idle` or `.dormant` has
    /// no child and arms nothing.
    ///
    /// Production edit that makes it fail: skip `armTerminationWatchdog`
    /// for shells in `close()` or `restart()` (the armed assertions red),
    /// or arm it on a close with no live child (the negative reds).
    /// **RED at the stub (predicted)**: `isTerminationWatchdogArmed` is
    /// always `false`, so every `== true` assertion reds (shell close,
    /// shell restart, agent close); the signal, generation, state and
    /// negative assertions pass at 2ca0c58.
    @Test func aShellIgnoringSIGHUPIsSIGKILLedByTheWatchdog() throws {
        // Close.
        let (shell, port) = try runningSession(cli: .shell)
        try #require(!shell.isTerminationWatchdogArmed, "premise: nothing is armed before the close")
        shell.close()
        #expect(Self.signals(port) == [SIGHUP])
        #expect(shell.isTerminationWatchdogArmed == true, "closing a shell did not arm the SIGKILL watchdog")
        shell.escalateIfStillTerminating(generation: 1)
        #expect(Self.signals(port) == [SIGHUP, SIGKILL])
        #expect(port.signals.map { $0.generation } == [1, 1])
        #expect(shell.state == .terminating(intent: .close))

        // Restart.
        let (restarting, restartPort) = try runningSession(cli: .shell)
        restarting.restart()
        #expect(Self.signals(restartPort) == [SIGHUP])
        #expect(restarting.isTerminationWatchdogArmed == true, "restarting a shell did not arm the SIGKILL watchdog")
        restarting.escalateIfStillTerminating(generation: 1)
        #expect(Self.signals(restartPort) == [SIGHUP, SIGKILL])
        #expect(restartPort.signals.map { $0.generation } == [1, 1])
        #expect(restarting.state == .terminating(intent: .restart))

        // Agent control.
        let (agent, agentPort) = try runningSession(cli: .claude)
        agent.close()
        #expect(Self.signals(agentPort) == [SIGTERM], "control: an agent's close signal is unchanged")
        #expect(agent.isTerminationWatchdogArmed == true, "control: closing an agent did not arm the watchdog")
        agent.escalateIfStillTerminating(generation: 1)
        #expect(Self.signals(agentPort) == [SIGTERM, SIGKILL])

        // Negative: no live child, nothing armed, nothing signalled.
        let idlePort = FakeChildProcessPort()
        let idle = try makeSession(cli: .shell, port: idlePort)
        try #require(idle.state == .idle, "premise: never spawned")
        idle.close()
        #expect(idle.isTerminationWatchdogArmed == false, "a shell closed from .idle armed a watchdog")
        #expect(idlePort.signals.isEmpty)
        #expect(idle.state == .closed)

        let dormantPort = FakeChildProcessPort()
        let dormant = try makeSession(cli: .shell, port: dormantPort, initialState: .dormant)
        dormant.close()
        #expect(dormant.isTerminationWatchdogArmed == false, "a shell closed from .dormant armed a watchdog")
        #expect(dormantPort.signals.isEmpty)
        #expect(dormant.state == .closed)
    }

    /// **Row T8 (fixture 6.2); property SP-T3.** Restarting a running
    /// terminal pane sends SIGHUP, and once the termination lands it
    /// respawns a fresh login shell (`["-l"]`, generation 2). Control: a
    /// Claude restart still sends exactly `[SIGTERM]`.
    ///
    /// Production edit that makes it fail: hard-code SIGTERM in
    /// `restart()`. **RED at the stub (predicted)**: the shell records
    /// `[SIGTERM]`, and the respawn's argv is `[]`.
    @Test func restartingAShellPaneSendsSIGHUP() async throws {
        let (shell, port) = try runningSession(cli: .shell)

        shell.restart()

        #expect(Self.signals(port) == [SIGHUP])
        #expect(shell.state == .terminating(intent: .restart))

        port.startOutcomes = [.started(generation: 2, pid: 4243, childFileDescriptor: 6)]
        // Raw wait status 1: killed by signal 1, as the plan measured bash
        // ending on SIGHUP (section 1.3).
        port.simulateTermination(generation: 1, rawWaitStatus: 1)
        try await waitUntil { port.startedRequests.count >= 2 }

        #expect(port.startedRequests.count == 2)
        #expect(shell.state == .running)
        #expect(shell.generation == 2)
        #expect(port.startedRequests.last?.arguments == ["-l"])

        let (agent, agentPort) = try runningSession(cli: .claude)
        agent.restart()
        #expect(Self.signals(agentPort) == [SIGTERM], "control: an agent's restart signal is unchanged")
    }

    // MARK: - Row T9: application quit

    /// **Row T9; property SP-T3.** Quit phase 1 sends SIGHUP to a terminal
    /// pane and SIGTERM to Claude and Codex panes; phase 2 then SIGKILLs
    /// every pane still running (the fake never exits), and phase 3 tears
    /// each port down once. Driven through the workspace's own quit sweep.
    ///
    /// Production edit that makes it fail: hard-code SIGTERM in
    /// `beginApplicationQuitTermination()`. **RED at the stub
    /// (predicted)**: the shell's record is `[SIGTERM, SIGKILL]`, not
    /// `[SIGHUP, SIGKILL]`. SOLO for a falsifier: the quit sweep pumps the
    /// run loop for its drain.
    @Test func quitPhaseOneSendsSIGHUPToShellsAndSIGTERMToAgents() throws {
        let workspace = try F.makeWorkspace()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])
        let claude = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Claude", workstreamID: workstream, cli: .claude, select: false)
        let codex = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Codex", workstreamID: workstream, cli: .codex, select: false)
        let shell = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Terminal", workstreamID: workstream, cli: .shell, select: false)
        for session in [claude, codex, shell] {
            try #require(session.state == .running, "premise: \(session.displayName) is running")
        }
        let claudePort = try F.port(for: claude)
        let codexPort = try F.port(for: codex)
        let shellPort = try F.port(for: shell)

        workspace.terminateAllForApplicationQuit()

        #expect(Self.signals(claudePort) == [SIGTERM, SIGKILL])
        #expect(Self.signals(codexPort) == [SIGTERM, SIGKILL])
        #expect(Self.signals(shellPort) == [SIGHUP, SIGKILL])
        #expect([claudePort, codexPort, shellPort].map { $0.terminateForQuitCount } == [1, 1, 1])
    }

    // MARK: - Row T1: Open in Terminal

    /// **Row T1.** Open in Terminal on a Claude pane opens a `.shell` pane
    /// in the source's folder and workstream, named `"<source display
    /// name> Terminal"` and carrying the source's project (coordinator
    /// decisions), selected (so the window
    /// the action ran in presents it), running a fresh login shell with no
    /// session id, and persists its row as `.shell` with no id. The
    /// source is untouched. `openTerminalPane(from:)` does the same for a
    /// Codex source. Refusal with its permit: a closed source is refused
    /// by both entry points and opens nothing.
    ///
    /// Production edit that makes it fail: open the terminal with the
    /// source's `cli`, in another workstream, or `select: false`; name it
    /// exactly like the source, or after the folder; give it a `nil`
    /// project; or resolve the source from `closingPanes`. **RED at the
    /// stub (predicted)**: the outcome is `.revealFailed("")`, not
    /// `.openedTerminal`. **RED at 77943dc (predicted)**: the terminal's
    /// display name is `"swift-flightdeck"`, not `"swift-flightdeck
    /// Terminal"`, live and in its row.
    @Test func openInTerminalOpensAShellPaneAtTheSourceFolder() throws {
        let workspace = try F.makeWorkspace()
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let folder = F.makeTempDirectory()
        let projectID = UUID()
        let source = workspace.openPane(projectID: projectID, folderPath: folder, displayName: "swift-flightdeck", workstreamID: workstream, cli: .claude, select: true)
        try #require(URL(fileURLWithPath: folder).lastPathComponent != "swift-flightdeck", "premise: the display name is not derivable from the folder, so copying it is observable")
        try #require(source.state == .running, "premise: the source is running")
        try #require(source.identity.folderPath == folder, "premise: the source's canonical folder is the path this test created")
        let sourcePort = try F.port(for: source)
        let sourceSessionID = try #require(source.claudeSessionID, "premise: the Claude source minted an id")

        let outcome = workspace.performPaneAction(.openTerminalHere, paneID: source.id, inWindow: window)

        guard case .openedTerminal(let terminalID) = outcome else {
            Issue.record("expected .openedTerminal, got \(outcome)")
            return
        }
        let terminal = try #require(workspace.panes.first(where: { $0.id == terminalID }), "the terminal pane is not live")
        #expect(terminalID != source.id)
        #expect(terminal.cli == .shell)
        #expect(terminal.identity.folderPath == folder)
        #expect(terminal.workstreamID == workstream)
        #expect(terminal.state == .running)
        #expect(terminal.claudeSessionID == nil)
        #expect(terminal.displayName == "swift-flightdeck Terminal")
        #expect(terminal.projectID == projectID)
        let request = try #require(try F.port(for: terminal).startedRequests.first, "the terminal pane never spawned")
        #expect(request.arguments == ["-l"])
        #expect(!Self.mentions(sourceSessionID, in: request.arguments))
        let row = try #require(workspace.workstreams.panesByWorkstream[workstream]?.first(where: { $0.id == terminalID }), "the terminal pane has no row")
        #expect(row.cli == .shell)
        #expect(row.claudeSessionId == nil)
        #expect(row.folderPath == folder)
        #expect(row.displayName == "swift-flightdeck Terminal")
        #expect(row.projectId == projectID)
        #expect(workspace.presentedPane(inWindow: window)?.id == terminalID, "the terminal pane is not selected in the window the action ran in")
        #expect(sourcePort.startedRequests.count == 1, "opening a terminal respawned the source")
        #expect(source.state == .running)

        let codexSource = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Codex", workstreamID: workstream, cli: .codex, select: false)
        let fromCodex = try #require(workspace.openTerminalPane(from: codexSource.id), "openTerminalPane returned nil for a live Codex source")
        #expect(fromCodex.cli == .shell)
        #expect(fromCodex.identity.folderPath == codexSource.identity.folderPath)

        let closing = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Closing", workstreamID: workstream, cli: .claude, select: false)
        workspace.closePane(id: closing.id)
        try #require(!workspace.panes.contains(where: { $0.id == closing.id }), "premise: the closed source left panes")
        let panesBefore = workspace.panes.map(\.id)
        #expect(workspace.openTerminalPane(from: closing.id) == nil)
        #expect(workspace.performPaneAction(.openTerminalHere, paneID: closing.id, inWindow: window) == .refusedPaneGone)
        #expect(workspace.panes.map(\.id) == panesBefore, "a terminal pane opened for a closed source")
    }

    /// Every persisted pane row, workstream by workstream, as ids.
    private static func rowIDs(_ workspace: PaneWorkspace) -> [PaneID] {
        workspace.workstreams.workstreams.flatMap { workstream in
            (workspace.workstreams.panesByWorkstream[workstream.id] ?? []).map(\.id)
        }
    }

    /// **Coordinator decision (row T1's missing-folder case, mirroring
    /// slice 2's Duplicate and Open in Finder).** Open in Terminal on a pane
    /// whose folder no longer exists is refused before anything spawns or
    /// persists: `.refusedFolderMissing(<folder>)`, the notice `"Cannot
    /// open a terminal: the folder no longer exists at <folder>."` in the
    /// window the action ran in, no new live pane and no new row. Permit in
    /// the same body (and `openInTerminalOpensAShellPaneAtTheSourceFolder`):
    /// before the folder is deleted, the same call opens a terminal.
    ///
    /// Production edit that makes it fail: open the terminal without
    /// checking the folder (the pane opens, fails preflight, and its row
    /// persists), or reuse Finder's notice text. **RED at the stub
    /// (predicted)**: the permit gets `.revealFailed("")`, not
    /// `.openedTerminal` (`Issue.record`, then return).
    @Test func openInTerminalOnAMissingFolderIsRefusedAndOpensNothing() throws {
        let workspace = try F.makeWorkspace()
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let folder = F.makeTempDirectory()
        let source = workspace.openPane(projectID: nil, folderPath: folder, displayName: "Source", workstreamID: workstream, cli: .claude, select: true)
        try #require(source.state == .running, "premise: the source is running")
        try #require(source.identity.folderPath == folder, "premise: the source's canonical folder is the path this test created")

        guard case .openedTerminal = workspace.performPaneAction(.openTerminalHere, paneID: source.id, inWindow: window) else {
            Issue.record("permit: Open in Terminal on an existing folder did not open a terminal")
            return
        }

        try FileManager.default.removeItem(atPath: folder)
        try #require(!FileManager.default.fileExists(atPath: folder), "premise: the folder is gone")
        let panesBefore = workspace.panes.map(\.id)
        let rowsBefore = Self.rowIDs(workspace)

        let outcome = workspace.performPaneAction(.openTerminalHere, paneID: source.id, inWindow: window)

        #expect(outcome == .refusedFolderMissing(folder))
        #expect(workspace.presentation(inWindow: window).paneActionNotice == "Cannot open a terminal: the folder no longer exists at \(folder).")
        #expect(workspace.panes.map(\.id) == panesBefore, "a terminal pane opened on a missing folder")
        #expect(Self.rowIDs(workspace) == rowsBefore, "a pane row was written for a missing folder")
    }

    /// **Coordinator decision (slice 2's review finding 3, extended).** A
    /// successful Open in Terminal clears the stale notice of the window it
    /// ran in; another window's notice survives it. The stale notices come
    /// from Open in Finder failing, which it always does under the test
    /// host with no revealer injected (premise-checked, not assumed).
    ///
    /// Production edit that makes it fail: leave the notice alone on
    /// success (A's survives), or clear every window's notice (B's is
    /// lost). **RED at the stub (predicted)**: the outcome is
    /// `.revealFailed("")`, not `.openedTerminal` (`Issue.record`, then
    /// return); were it opened, A's notice would still be
    /// `"Finder could not open <A's folder>."`.
    @Test func aSuccessfulOpenInTerminalClearsOnlyItsWindowsStaleNotice() throws {
        let workspace = try F.makeWorkspace()
        let workstreamA = try F.createWorkstream(workspace, "A")
        let workstreamB = try F.createWorkstream(workspace, "B")
        let windowA = F.openWindow(workspace, hosting: [workstreamA])
        let windowB = F.openWindow(workspace, hosting: [workstreamB])
        let folderA = F.makeTempDirectory()
        let folderB = F.makeTempDirectory()
        let paneA = workspace.openPane(projectID: nil, folderPath: folderA, displayName: "PA", workstreamID: workstreamA, cli: .claude, select: false)
        let paneB = workspace.openPane(projectID: nil, folderPath: folderB, displayName: "PB", workstreamID: workstreamB, cli: .claude, select: false)
        try #require(paneA.identity.folderPath == folderA && paneB.identity.folderPath == folderB, "premise: canonical folders are the paths this test created")
        let staleA = "Finder could not open \(folderA)."
        let staleB = "Finder could not open \(folderB)."

        try #require(workspace.performPaneAction(.openInFinder, paneID: paneB.id, inWindow: windowB) == .revealFailed(folderB), "premise: Open in Finder fails under the test host with no revealer")
        try #require(workspace.presentation(inWindow: windowB).paneActionNotice == staleB, "premise: B's stale notice is posted")
        try #require(workspace.performPaneAction(.openInFinder, paneID: paneA.id, inWindow: windowA) == .revealFailed(folderA), "premise: A's failure")
        try #require(workspace.presentation(inWindow: windowA).paneActionNotice == staleA, "premise: A's stale notice is posted")

        guard case .openedTerminal = workspace.performPaneAction(.openTerminalHere, paneID: paneA.id, inWindow: windowA) else {
            Issue.record("Open in Terminal did not succeed")
            return
        }

        #expect(workspace.presentation(inWindow: windowA).paneActionNotice == nil, "a successful Open in Terminal left A's stale notice")
        #expect(workspace.presentation(inWindow: windowB).paneActionNotice == staleB, "A's success cleared B's notice")
    }

    /// **Review finding (slice 3): a failed Open in Terminal reports
    /// itself.** Slice 2's failed-duplicate fixture: the new pane's row
    /// write fails (`FakeWorkstreamStore.insertPaneError`), so `openPane`'s
    /// F2 guard tears the new pane down and sets `lastPaneOpenFailure`. The
    /// action returns `.openTerminalFailed(<reason>)`, `reason` being
    /// `lastPaneOpenFailure` verbatim, and posts `"Open in Terminal failed.
    /// " + reason` in the window it ran in (coordinator decision, mirroring
    /// `"Duplicate failed. "`); no new live pane and no new row remain.
    /// Permit in the same body: with the store accepting writes, the same
    /// call opens a terminal and posts no notice.
    ///
    /// Production edit that makes it fail: report the failure as
    /// `.revealFailed(...)` or `.openedTerminal`, post no notice, word the
    /// notice differently, or open the terminal by appending a session
    /// directly (bypassing the F2 guard, so a live pane with no row
    /// remains). **At 77943dc (predicted green)**: `performOpenTerminal`
    /// already returns `.openTerminalFailed(lastPaneOpenFailure)` with the
    /// `"Open in Terminal failed. "` prefix; this pins it.
    @Test func aFailedOpenInTerminalReportsItselfAndPostsANotice() throws {
        let store = FakeWorkstreamStore()
        let workspace = try F.makeWorkspace(workstreamStore: store)
        let workstream = try F.createWorkstream(workspace, "W")
        let window = F.openWindow(workspace, hosting: [workstream])
        let source = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Source", workstreamID: workstream, cli: .claude, select: true)
        try #require(source.state == .running, "premise: the source is running")

        guard case .openedTerminal = workspace.performPaneAction(.openTerminalHere, paneID: source.id, inWindow: window) else {
            Issue.record("permit: Open in Terminal did not open a terminal while the store accepts writes")
            return
        }
        #expect(workspace.presentation(inWindow: window).paneActionNotice == nil, "permit: a successful Open in Terminal posts no notice")
        try #require(workspace.lastPaneOpenFailure == nil, "premise: no open failure before the failing write")
        let panesBefore = workspace.panes.map(\.id)
        let rowsBefore = Self.rowIDs(workspace)

        struct InsertFailure: Error {}
        store.insertPaneError = InsertFailure()
        let outcome = workspace.performPaneAction(.openTerminalHere, paneID: source.id, inWindow: window)

        let reason = try #require(workspace.lastPaneOpenFailure, "premise: the failed open set lastPaneOpenFailure")
        #expect(outcome == .openTerminalFailed(reason))
        #expect(workspace.presentation(inWindow: window).paneActionNotice == "Open in Terminal failed. " + reason)
        #expect(workspace.panes.map(\.id) == panesBefore, "a terminal pane with no row is still live")
        #expect(Self.rowIDs(workspace) == rowsBefore)
        #expect(source.state == .running)
    }

    // MARK: - Row T19: Duplicate a terminal pane

    /// **Row T19.** Duplicating a terminal pane gives another terminal
    /// pane, live and persisted as `.shell`, spawning its own login shell
    /// with no session id.
    ///
    /// Production edit that makes it fail: duplicate with a fixed `cli`
    /// (`.claude`), or give the duplicate the Claude argv. **RED at the
    /// stub (predicted)**: the duplicate is `.shell`, but its argv is `[]`,
    /// not `["-l"]`.
    @Test func duplicateOfAShellPaneIsAShellPane() throws {
        let workspace = try F.makeWorkspace()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])
        let source = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Terminal", workstreamID: workstream, cli: .shell, select: false)
        try #require(source.state == .running, "premise: the terminal source is running")

        let duplicate = try #require(workspace.duplicatePane(id: source.id), "duplicatePane returned nil for a live terminal pane")

        #expect(duplicate.id != source.id)
        #expect(duplicate.cli == .shell)
        #expect(duplicate.claudeSessionID == nil)
        #expect(duplicate.identity.folderPath == source.identity.folderPath)
        let request = try #require(try F.port(for: duplicate).startedRequests.first, "the duplicate never spawned")
        #expect(request.arguments == ["-l"])
        let row = try #require(workspace.workstreams.panesByWorkstream[workstream]?.first(where: { $0.id == duplicate.id }), "the duplicate has no row")
        #expect(row.cli == .shell)
        #expect(row.claudeSessionId == nil)
    }

    // MARK: - Row T11: relaunch

    /// **Review finding (slice 3, row T12's residue): a terminal pane never
    /// holds a session id, not even one restored from its row.** A
    /// downgraded build can resume a terminal row as a Claude pane and
    /// write a Claude id into it; when this build restores that row, the
    /// id is cleared in memory AND persisted as `nil`, and the dormant
    /// view's session line reads "Terminal panes start a new shell", never
    /// `"Session: <uuid>"`. Permit in the same body: a restored Claude row
    /// keeps its id in memory and on disk.
    ///
    /// Production edit that makes it fail: restore every row's
    /// `claudeSessionId` unchanged (the shape at 77943dc), or clear it in
    /// memory without persisting `nil`. **RED at 77943dc plus the stub
    /// (predicted)**: `restored.claudeSessionID` is the stale id, not
    /// `nil`; the store's row still holds it; and the session line reads
    /// `"Session: <stale uuid>"`.
    @Test func aRestoredShellRowCarryingAStaleSessionIDIsCleared() throws {
        let stale = UUID()
        let claudeID = UUID()
        let store = FakeWorkstreamStore()
        let restoredWorkstream = try store.createWorkstream(name: "Restored")
        let shellRow = PaneRecord(workstreamId: restoredWorkstream.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "Terminal", claudeSessionId: stale, cli: .shell, ordinal: 0)
        let claudeRow = PaneRecord(workstreamId: restoredWorkstream.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "Claude", claudeSessionId: claudeID, cli: .claude, ordinal: 1)
        try store.insertPane(shellRow)
        try store.insertPane(claudeRow)
        try #require(store.panes.first(where: { $0.id == shellRow.id })?.claudeSessionId == stale, "premise: the shell row carries a stale id before restore")

        let workspace = try F.makeWorkspace(workstreamStore: store)
        F.adoptWindow(workspace)

        let shell = try #require(workspace.panes.first(where: { $0.id == shellRow.id }), "premise: the terminal row was restored")
        try #require(shell.cli == .shell && shell.state == .dormant, "premise: a dormant terminal pane")
        #expect(shell.claudeSessionID == nil, "a restored terminal pane holds a session id")
        #expect(store.panes.first(where: { $0.id == shellRow.id })?.claudeSessionId == nil, "the stale id was not cleared in the persisted row")
        #expect(workspace.workstreams.panesByWorkstream[restoredWorkstream.id]?.first(where: { $0.id == shellRow.id })?.claudeSessionId == nil)
        #expect(DormantPaneView.sessionLineText(cli: shell.cli, sessionID: shell.claudeSessionID) == "Terminal panes start a new shell")

        let claude = try #require(workspace.panes.first(where: { $0.id == claudeRow.id }), "premise: the Claude row was restored")
        #expect(claude.claudeSessionID == claudeID, "permit: a Claude pane keeps its id")
        #expect(store.panes.first(where: { $0.id == claudeRow.id })?.claudeSessionId == claudeID, "permit: the Claude row keeps its id")
    }

    /// **Row T11 (section 11 answer 2).** A persisted terminal row restores
    /// as a `.dormant` terminal pane with no session id, and nothing spawns
    /// at restore (D3). Its dormant view says "Terminal panes start a new
    /// shell" and offers "Start Shell"; that action (`resume()`, what the
    /// dormant button calls) starts a fresh login shell and persists no id.
    ///
    /// Production edit that makes it fail: spawn terminal panes at restore,
    /// drop them, or route Start Shell through a resume of a stored id.
    /// **RED at the stub (predicted)**: the restore half passes (the case
    /// declaration decodes), but `noSessionText` and `dormantActionTitle`
    /// are `""`, and the started shell's argv is `[]`, not `["-l"]`.
    @Test func aRestoredShellPaneIsDormantWithNoSessionID() throws {
        let store = FakeWorkstreamStore()
        let restoredWorkstream = try store.createWorkstream(name: "Restored")
        try store.insertPane(PaneRecord(workstreamId: restoredWorkstream.id, projectId: nil, folderPath: F.makeTempDirectory(), displayName: "Terminal", cli: .shell, ordinal: 0))
        let workspace = try F.makeWorkspace(workstreamStore: store)
        F.adoptWindow(workspace)

        let restored = try #require(workspace.panes.first(where: { $0.displayName == "Terminal" }), "premise: adoption restored the persisted terminal pane")
        #expect(restored.cli == .shell)
        #expect(restored.state == .dormant)
        #expect(restored.claudeSessionID == nil)
        let port = try F.port(for: restored)
        #expect(port.startedRequests.isEmpty, "a terminal pane spawned at restore")
        #expect(DormantPaneView.noSessionText(cli: restored.cli) == "Terminal panes start a new shell")
        #expect(DormantPaneView.dormantActionTitle(cli: restored.cli) == "Start Shell")

        let persistCallsBefore = store.updatePaneSessionIDCallCount
        restored.resume()

        #expect(restored.state == .running)
        #expect(port.startedRequests.count == 1)
        #expect(port.startedRequests.first?.arguments == ["-l"])
        #expect(restored.claudeSessionID == nil)
        #expect(store.updatePaneSessionIDCallCount == persistCallsBefore, "starting a restored terminal pane persisted a session id")
    }
}
