import AppKit
import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("Claude auto-compaction: production spawn (B3)")
struct ClaudeAutoCompactionSpawnTests {
    private typealias S = CodexAutoCompactionSpawnFixture
    private typealias F = ClaudeAutoCompactionFixture

    /// R18, SP2. Fails if PaneSession.attemptSpawn does not read
    /// onNeedsClaudeAutoCompactionWindowTokens for a Claude launch, appends
    /// the pair after `plan.arguments`, places it before the hook or MCP
    /// segments, duplicates it, or drops one of hookArguments,
    /// mcpServerArguments or messagingArguments. The literal suffix is
    /// `--autocompact 200000 --resume <fixture UUID>`.
    @Test func resumeCarriesExactPairAfterAllLaunchInputs() throws {
        let id = try S.sessionID()
        let f = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(f) }
        S.enableLaunchInputs(f.session)
        var reads = 0
        f.session.onNeedsClaudeAutoCompactionWindowTokens = { reads += 1; return 200_000 }

        f.session.resume()

        let request = try S.requireRunningRequest(f)
        try F.requireClaudeLaunchInputs(f, request: request)
        let args = request.arguments
        #expect(reads == 1)
        #expect(f.session.claudeSessionID == id)
        #expect(Array(args.suffix(4)) == ["--autocompact", "200000", "--resume", id.uuidString])
        #expect(F.windowValues(args) == ["200000"])
        let settings = try #require(args.firstIndex(of: "--settings"))
        let firstMCP = try #require(args.firstIndex(of: "--mcp-config"))
        let lastMCP = try #require(args.lastIndex(of: "--mcp-config"))
        let window = try #require(args.firstIndex(of: "--autocompact"))
        let resume = try #require(args.firstIndex(of: "--resume"))
        #expect(settings < firstMCP && firstMCP < lastMCP && lastMCP < window && window < resume)
        try F.expectMCPConfigNotSwallowing(args)
    }

    /// R19, SP2. Fails if PaneSession.attemptSpawn applies the window only
    /// to resume plans, or places it after `--session-id`. The mint callback
    /// records that the minted ID was persisted before any start, and the
    /// argv ends with exactly that minted ID.
    @Test func freshLaunchCarriesPairBeforeMintedSessionID() throws {
        let f = try S.make(cli: .claude)
        defer { S.finish(f) }
        var minted: [UUID] = []
        var startsAtMint: [Int] = []
        var reads = 0
        f.session.onSessionIDMinted = { [port = f.port] _, id in
            minted.append(id)
            startsAtMint.append(port.startedRequests.count)
        }
        f.session.onNeedsClaudeAutoCompactionWindowTokens = { reads += 1; return 200_000 }
        S.layOut(f.session)

        let request = try S.requireRunningRequest(f)
        try #require(minted.count == 1, "premise: a fresh Claude launch mints once")
        let mintedID = try #require(minted.first)
        #expect(startsAtMint == [0])
        #expect(f.session.claudeSessionID == mintedID)
        #expect(reads == 1)
        #expect(Array(request.arguments.suffix(4)) == ["--autocompact", "200000", "--session-id", mintedID.uuidString])
        #expect(F.windowValues(request.arguments) == ["200000"])
    }

    /// R20. The nil arm fails if PaneSession.attemptSpawn serializes a nil
    /// window as a flag (`--autocompact auto` or `0`) or skips the read;
    /// the unwired arm proves a directly constructed session launches
    /// exactly today's `--resume <id>`. Each arm's 200000 permit proves the
    /// fixture observes the pair, so neither arm passes on an implementation
    /// that never emits it.
    @Test(arguments: [false, true])
    func launchWithoutOverrideMatchesToday(wired: Bool) throws {
        let id = try S.sessionID()
        let permit = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(permit) }
        permit.session.onNeedsClaudeAutoCompactionWindowTokens = { 200_000 }
        permit.session.resume()
        let permitRequest = try S.requireRunningRequest(permit)
        #expect(permitRequest.arguments == ["--autocompact", "200000", "--resume", id.uuidString])

        let f = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(f) }
        var reads = 0
        if wired { f.session.onNeedsClaudeAutoCompactionWindowTokens = { reads += 1; return nil } }
        f.session.resume()
        let request = try S.requireRunningRequest(f)
        #expect(reads == (wired ? 1 : 0))
        #expect(request.arguments == ["--resume", id.uuidString])
        #expect(!request.arguments.contains("--autocompact"))
    }

    nonisolated enum BadRead: String, CaseIterable, Sendable {
        case throwsError, throwsInvalidStoredValue, belowRange, aboveRange

        /// Amendment 1, A15: a read failure names Restart Pane; an invalid
        /// stored window (thrown, or returned out of range) names the editor.
        var isReadFailure: Bool { self == .throwsError }
    }

    /// R21 (amended by A15), SP3, SP14. Fails if PaneSession.attemptSpawn
    /// swallows the callback error (`try?`), passes 99999 or 1000001
    /// without ClaudeAutoCompactionPolicy.arguments' range check, reads
    /// after the fresh-session clear or the mint (Start Fresh would lose the
    /// old ID), omits the `wantsFreshSession = false` reset (the retry would
    /// go fresh), or keeps one fixed refusal text instead of
    /// `ClaudeAutoCompactionPolicy.spawnRefusalReason(for: error)`: a thrown
    /// `.persistenceFailed` must give the read-failure text, and a thrown
    /// `.invalidStoredValue` or an out-of-range value the invalid-setting
    /// text.
    @Test(arguments: BadRead.allCases, [false, true])
    func badReadRefusesBeforeMintAndKeepsConversation(bad: BadRead, startFresh: Bool) throws {
        let id = try S.sessionID()
        let permit = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(permit) }
        permit.session.onNeedsClaudeAutoCompactionWindowTokens = { 200_000 }
        permit.session.resume()
        #expect(try S.requireRunningRequest(permit).arguments == ["--autocompact", "200000", "--resume", id.uuidString])

        let f = try S.make(cli: .claude, sessionID: id,
                           initialState: startFresh ? .resumeFailed(sessionID: id, rawWaitStatus: 256) : .dormant)
        defer { S.finish(f) }
        var reads = 0
        var healthy = false
        var minted: [UUID] = []
        f.session.onSessionIDMinted = { _, newID in minted.append(newID) }
        f.session.onNeedsClaudeAutoCompactionWindowTokens = {
            reads += 1
            if healthy { return 200_000 }
            switch bad {
            case .throwsError: throw ClaudeAutoCompactionError.persistenceFailed
            case .throwsInvalidStoredValue: throw ClaudeAutoCompactionError.invalidStoredValue
            case .belowRange: return 99_999
            case .aboveRange: return 1_000_001
            }
        }
        if startFresh { f.session.startFreshSession() } else { f.session.resume() }

        #expect(reads == 1)
        #expect(f.port.startedRequests.isEmpty)
        #expect(f.session.claudeSessionID == id)
        #expect(minted.isEmpty)
        #expect(F.preflightReason(f.session) == (bad.isReadFailure ? F.readFailureRefusal : F.invalidSettingRefusal))

        healthy = true
        f.session.restart()
        let retry = try S.requireRunningRequest(f)
        #expect(reads == 2)
        #expect(f.session.claudeSessionID == id)
        #expect(minted.isEmpty)
        #expect(retry.arguments == ["--autocompact", "200000", "--resume", id.uuidString])
    }

    /// R22, SP2. Fails if PaneSession.attemptSpawn reads the Claude callback
    /// outside `cli == .claude` (a throwing callback would refuse a Codex or
    /// shell launch, or its value would reach their argv), or if the Claude
    /// block reads the Codex callback. Every arm includes a Claude permit
    /// that must read once and carry the pair.
    ///
    /// Hermes Agent Support, row S8: the `.hermes` arm fails if
    /// PaneSession.attemptSpawn reads either auto-compaction callback for a
    /// Hermes launch (the throwing callbacks would refuse it), or if the
    /// Hermes resume argv is not exactly `["chat", "-c", <title>]` with the
    /// title written out by hand below for the fixture UUID. **Predicted RED
    /// at the stub** on the argv only (`["STUB"]`); both zero-read
    /// assertions pass at the stub (the reads are `cli ==` gated in base).
    @Test(arguments: [CLIKind.codex, CLIKind.shell, CLIKind.claude, CLIKind.hermes])
    func otherCLICallbacksAreNeverRead(cli: CLIKind) throws {
        let id = try S.sessionID()
        let claudePermit = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(claudePermit) }
        var permitReads = 0
        claudePermit.session.onNeedsClaudeAutoCompactionWindowTokens = { permitReads += 1; return 200_000 }
        claudePermit.session.resume()
        #expect(try S.requireRunningRequest(claudePermit).arguments == ["--autocompact", "200000", "--resume", id.uuidString])
        #expect(permitReads == 1)

        let f = try S.make(cli: cli, sessionID: cli == .shell ? nil : id)
        defer { S.finish(f) }
        var claudeReads = 0
        var codexReads = 0
        f.session.onNeedsCodexAutoCompactionTokenLimit = {
            codexReads += 1
            throw CodexAutoCompactionError.persistenceFailed
        }
        if cli == .claude {
            f.session.onNeedsClaudeAutoCompactionWindowTokens = { claudeReads += 1; return 200_000 }
        } else {
            f.session.onNeedsClaudeAutoCompactionWindowTokens = {
                claudeReads += 1
                throw ClaudeAutoCompactionError.persistenceFailed
            }
            // The Codex launch's own read must succeed for it to proceed.
            if cli == .codex { f.session.onNeedsCodexAutoCompactionTokenLimit = { codexReads += 1; return nil } }
        }
        if cli == .shell { S.layOut(f.session) } else { f.session.resume() }
        let request = try S.requireRunningRequest(f)
        switch cli {
        case .claude:
            #expect(codexReads == 0)
            #expect(claudeReads == 1)
            #expect(request.arguments == ["--autocompact", "200000", "--resume", id.uuidString])
        case .codex:
            #expect(claudeReads == 0)
            #expect(codexReads == 1)
            #expect(request.arguments == ["resume", id.uuidString])
        case .shell:
            #expect(claudeReads == 0)
            #expect(codexReads == 0)
            #expect(request.arguments == ["-l"])
        case .hermes:
            // Row S8. The title is the fixture UUID
            // 12345678-1234-4234-8234-123456789ABC lowercased between the
            // literal prefix and suffix (Amendment 2 section 5.1), written
            // out by hand: 10 + 36 + 16 = 62 characters. Predicted RED at
            // the B6 stub (this arm only): the argv line, because the stub
            // still builds Amendment 1's 100-character title.
            let title = "KlassTerm 12345678-1234-4234-8234-123456789abc - do not rename"
            #expect(title.count == 62, "premise: the hand-written Hermes title is 62 characters")
            #expect(claudeReads == 0)
            #expect(codexReads == 0)
            #expect(request.arguments == ["chat", "-c", title])
        }
        #expect(cli == .claude || !request.arguments.contains("--autocompact"))
    }

    /// R23. Fails if PaneSession.attemptSpawn (or a caller) caches the first
    /// value instead of reading on each attempt: the second argv would still
    /// say 200000 and the third would keep a flag after the value cleared.
    @Test func eachAttemptReadsTheCurrentValue() throws {
        let id = try S.sessionID()
        let f = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(f) }
        var value: Int64? = 200_000
        var reads = 0
        f.session.onNeedsClaudeAutoCompactionWindowTokens = { reads += 1; return value }
        f.session.resume()
        let first = try S.requireRunningRequest(f)
        #expect(first.arguments == ["--autocompact", "200000", "--resume", id.uuidString])

        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        value = 300_000
        f.session.restart()
        let second = try S.requireRunningRequest(f, count: 2)
        #expect(second.arguments == ["--autocompact", "300000", "--resume", id.uuidString])

        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        value = nil
        f.session.restart()
        let third = try S.requireRunningRequest(f, count: 3)
        #expect(third.arguments == ["--resume", id.uuidString])
        #expect(reads == 3)
    }

    /// R24, SP7. With an override, fails if the call site in
    /// PaneSession.attemptSpawn does not pass the filtered list to
    /// ChildEnvironment.make (the window variable reaches the child), filters
    /// by prefix (PCT would vanish), or derives `claudeConfigDir` from the
    /// filtered list after a broader filter. Without an override, fails if
    /// the filter runs unconditionally. Each arm asserts one live read.
    @Test(arguments: [true, false])
    func childEnvironmentDropsOnlyTheWindowVariable(withOverride: Bool) throws {
        let id = try S.sessionID()
        let f = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(f) }
        let configDir = TestScratch.root.appendingPathComponent("claude-config-\(UUID().uuidString)").path
        f.session.onNeedsUserEnvironment = {
            .success([
                EnvironmentEntry("CLAUDE_CODE_AUTO_COMPACT_WINDOW", "300000"),
                EnvironmentEntry("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "50"),
                EnvironmentEntry("CLAUDE_CONFIG_DIR", configDir),
            ])
        }
        var reads = 0
        f.session.onNeedsClaudeAutoCompactionWindowTokens = { reads += 1; return withOverride ? 200_000 : nil }
        f.session.resume()
        let request = try S.requireRunningRequest(f)
        let environment = request.environment
        #expect(reads == 1)
        #expect(environment.contains("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=50"))
        #expect(environment.contains("CLAUDE_CONFIG_DIR=\(configDir)"))
        #expect(f.session.claudeConfigDir == configDir)
        #expect(!environment.contains { $0.hasPrefix("STUB=") })
        if withOverride {
            #expect(!environment.contains { $0.hasPrefix("CLAUDE_CODE_AUTO_COMPACT_WINDOW=") })
            #expect(F.windowValues(request.arguments) == ["200000"])
        } else {
            #expect(environment.filter { $0.hasPrefix("CLAUDE_CODE_AUTO_COMPACT_WINDOW=") } == ["CLAUDE_CODE_AUTO_COMPACT_WINDOW=300000"])
            #expect(F.windowValues(request.arguments).isEmpty)
        }
    }

    /// R25. Fails if PaneWorkspace.wire(_:) never sets
    /// onNeedsClaudeAutoCompactionWindowTokens, reads the Codex store, or
    /// uses the in-memory placeholder store for a real database; or if
    /// restore or layout auto-resumes. The 200000 row is seeded by raw SQL.
    @Test func restoredPaneResumesWithSavedWindow() async throws {
        let restored = try await F.makeRestored()
        let workspace = restored.workspace
        let id = try S.sessionID()
        let f = restored.spawn
        defer {
            S.finish(f)
            withExtendedLifetime(workspace) {}
        }
        #expect(f.session.state == .dormant)
        #expect(f.port.startedRequests.isEmpty)
        #expect(f.session.claudeSessionID == id)
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [restored.workstreamID])
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 900, height: 700))
        S.layOut(f.session)
        #expect(f.session.state == .dormant)
        #expect(f.port.startedRequests.isEmpty)

        f.session.resume()
        let request = try S.requireRunningRequest(f)
        #expect(f.session.claudeSessionID == id)
        #expect(Array(request.arguments.suffix(4)) == ["--autocompact", "200000", "--resume", id.uuidString])
        #expect(F.windowValues(request.arguments) == ["200000"])
    }

    /// R26 (amended by A15), SP3, SP14. Fails if PaneWorkspace.wire(_:) reads
    /// with `try?` (or returns nil on error), so a real settings-table
    /// failure would start a second child instead of refusing Restart; or if
    /// the refusal for this read failure (GRDB's error mapped to
    /// `.persistenceFailed`) is the invalid-setting text, which would send
    /// the user to an editor that cannot open. The first launch proves the
    /// real callback delivered 200000.
    @Test func droppedSettingsTableRefusesRestart() async throws {
        let restored = try await F.makeRestored()
        let id = try S.sessionID()
        let f = restored.spawn
        defer {
            S.finish(f)
            withExtendedLifetime(restored.workspace) {}
        }
        f.session.resume()
        let first = try S.requireRunningRequest(f)
        try #require(Array(first.arguments.suffix(4)) == ["--autocompact", "200000", "--resume", id.uuidString])
        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        try #require(!f.port.isRunning)

        try await F.execute(restored.url, "DROP TABLE paneClaudeAutoCompaction;")
        try #require(try await F.query(restored.url,
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='paneClaudeAutoCompaction';") == "0")
        try #require(try await F.query(restored.url,
            "SELECT claudeSessionId FROM pane WHERE id='\(F.lower(restored.record.id))';") == F.lower(id))

        f.session.restart()

        #expect(f.session.claudeSessionID == id)
        #expect(!f.port.isRunning)
        #expect(f.port.startedRequests.count == 1)
        #expect(F.preflightReason(f.session) == F.readFailureRefusal)
    }

    /// A5, A6, SP11 (real database). The restored pane's raw `cli` is
    /// `'CODEX'`, which the record decoder loads as Claude, so it launches
    /// `claude --resume`. Fails if GRDBClaudeAutoCompactionStore's owner
    /// check keeps the raw `cli == 'claude'` test: the spawn-time read would
    /// throw unsupportedPane and every launch of this pane would be refused.
    /// With no row the argv carries no `--autocompact`; with 200000 seeded by
    /// raw SQL it ends exactly `--autocompact 200000 --resume <id>`.
    @Test(arguments: [false, true])
    func degradedCLIPaneResumesAndHonoursItsWindow(seeded: Bool) async throws {
        let restored = try await F.makeRestored(seed: seeded ? 200_000 : nil, rawCLI: "CODEX")
        let id = try S.sessionID()
        let f = restored.spawn
        defer {
            S.finish(f)
            withExtendedLifetime(restored.workspace) {}
        }
        try #require(f.session.state == .dormant && f.port.startedRequests.isEmpty)
        try #require(f.session.claudeSessionID == id)

        f.session.resume()

        #expect(F.preflightReason(f.session) == nil, "a pane that launches as Claude must not be refused by its owner check")
        let request = try S.requireRunningRequest(f)
        #expect(f.session.claudeSessionID == id)
        if seeded {
            #expect(Array(request.arguments.suffix(4)) == ["--autocompact", "200000", "--resume", id.uuidString])
            #expect(F.windowValues(request.arguments) == ["200000"])
        } else {
            #expect(Array(request.arguments.suffix(2)) == ["--resume", id.uuidString])
            #expect(F.windowValues(request.arguments).isEmpty)
        }
    }
}
