import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// B3: the Codex network access setting on the production spawn path.
/// Direct sessions script `onNeedsCodexNetworkAccess`; the real-database
/// rows restore a `PaneWorkspace` and keep its wired callback intact. Every
/// expected argv element is a literal written here, never built from
/// `CodexNetworkAccessPolicy` or `CodexNetworkAccessPolicy.configKey`.
@MainActor
@Suite("Codex network access: production spawn (B3)")
struct CodexNetworkAccessSpawnTests {
    private typealias S = CodexAutoCompactionSpawnFixture
    private typealias F = CodexNetworkAccessFixture
    private typealias D = ClaudeAutoCompactionFixture

    // MARK: - Literal oracles

    private static let onValue = "sandbox_workspace_write.network_access=true"
    private static let offValue = "sandbox_workspace_write.network_access=false"
    private static let compactionValue = "model_auto_compact_token_limit=3000"
    /// Copied from PaneSession.attemptSpawn's Codex compaction refusal.
    private static let compactionRefusal = "Could not read or validate this pane's auto-compaction setting. Reopen Set Auto-Compaction Threshold to save a valid limit or use Codex Default, then Restart."

    private static func launch(_ mode: CodexNetworkAccessMode, followed: Bool) -> CodexNetworkAccessLaunch? {
        CodexNetworkAccessLaunch(mode: mode, followedDefault: followed)
    }

    /// Every argv element naming the sandbox network key.
    private static func networkElements(_ args: [String]) -> [String] {
        args.filter { $0.contains("sandbox_workspace_write") }
    }

    private static func isolationCount(_ args: [String]) -> Int {
        args.filter { $0 == "--no-daemon" }.count
    }

    // MARK: - N20 resume with all launch inputs

    /// N20, SP4. Fails if PaneSession.attemptSpawn does not read
    /// onNeedsCodexNetworkAccess for a Codex launch, appends the network
    /// segment after `plan.arguments` (it would follow `resume <id>`), puts
    /// it ahead of the hook, user-MCP or messaging segments, drops
    /// `--no-daemon` for an explicit value, or drops one of the existing
    /// launch segments. The suffix is five literals ending in the fixture UUID.
    @Test func resumeCarriesTheOnPairAfterAllLaunchInputs() throws {
        let id = try S.sessionID()
        let f = try S.make(sessionID: id)
        defer { S.finish(f) }
        S.enableLaunchInputs(f.session)
        var reads = 0
        f.session.onNeedsCodexNetworkAccess = {
            reads += 1
            return CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
        }

        f.session.resume()

        let request = try S.requireRunningRequest(f)
        try S.requireLaunchInputs(f, request: request)
        let args = request.arguments
        #expect(reads == 1)
        #expect(f.session.claudeSessionID == id)
        #expect(Array(args.suffix(5)) == ["--no-daemon", "-c", Self.onValue, "resume", id.uuidString])
        #expect(Self.networkElements(args) == [Self.onValue])
        #expect(Self.isolationCount(args) == 1)
        try S.expectResume(args, sessionID: id)
        let lastHook = try #require(args.lastIndex { $0.hasPrefix("hooks.") })
        let userMCP = try #require(args.firstIndex { $0.hasPrefix("mcp_servers.b2_scope=") })
        let messaging = try #require(args.firstIndex { $0.hasPrefix("mcp_servers.klassterm.url=") })
        let isolation = try #require(args.firstIndex(of: "--no-daemon"))
        #expect(lastHook < userMCP && userMCP < messaging && messaging < isolation)
    }

    // MARK: - N21 fresh launch

    /// N21. Fails if PaneSession.attemptSpawn applies the setting only to a
    /// resume plan (this fresh argv would be empty), emits the On value for
    /// Off, or manufactures and persists an ID through onSessionIDMinted for
    /// a Codex fresh launch. The Claude control proves the mint seam is
    /// observable in this fixture.
    @Test func freshLaunchCarriesTheOffPairWithoutMinting() throws {
        let control = try S.make(cli: .claude)
        defer { S.finish(control) }
        var controlMints: [UUID] = []
        control.session.onSessionIDMinted = { _, id in controlMints.append(id) }
        S.layOut(control.session)
        _ = try S.requireRunningRequest(control)
        try #require(controlMints.count == 1, "premise: the mint callback is observable")

        let f = try S.make()
        defer { S.finish(f) }
        var minted: [UUID] = []
        var reads = 0
        f.session.onSessionIDMinted = { _, id in minted.append(id) }
        f.session.onNeedsCodexNetworkAccess = {
            reads += 1
            return CodexNetworkAccessLaunch(mode: .off, followedDefault: false)
        }
        S.layOut(f.session)

        let request = try S.requireRunningRequest(f)
        #expect(reads == 1)
        #expect(minted.isEmpty)
        #expect(f.session.claudeSessionID == nil)
        #expect(request.arguments == ["--no-daemon", "-c", Self.offValue])
        #expect(!request.arguments.contains("resume"))
    }

    // MARK: - N22 Use Codex Settings

    /// N22, SP1. The unwired arm fails if PaneSession.attemptSpawn treats a
    /// missing callback as Off or On, or records a launch for it; the wired
    /// arm fails if it skips the read, maps `.codexSettings` to a value, adds
    /// `--no-daemon` without an explicit value, or does not record the
    /// returned launch. Both arms compare against today's literal
    /// `["resume", <id>]` (the argv ClaudeAutoCompactionSpawnTests pins for an
    /// unwired Codex resume). Each arm's On permit must carry the pair, so
    /// neither passes on an implementation that never emits it.
    @Test(arguments: [false, true])
    func useCodexSettingsLaunchesTodaysArgv(wired: Bool) throws {
        let id = try S.sessionID()
        let permit = try S.make(sessionID: id)
        defer { S.finish(permit) }
        permit.session.onNeedsCodexNetworkAccess = { CodexNetworkAccessLaunch(mode: .on, followedDefault: false) }
        permit.session.resume()
        let permitRequest = try S.requireRunningRequest(permit)
        #expect(permitRequest.arguments == ["--no-daemon", "-c", Self.onValue, "resume", id.uuidString])

        let f = try S.make(sessionID: id)
        defer { S.finish(f) }
        var reads = 0
        if wired {
            f.session.onNeedsCodexNetworkAccess = {
                reads += 1
                return CodexNetworkAccessLaunch(mode: .codexSettings, followedDefault: true)
            }
        }
        f.session.resume()

        let request = try S.requireRunningRequest(f)
        #expect(reads == (wired ? 1 : 0))
        #expect(request.arguments == ["resume", id.uuidString])
        #expect(Self.networkElements(request.arguments).isEmpty)
        #expect(!request.arguments.contains("--no-daemon"))
        let expected = wired ? Self.launch(.codexSettings, followed: true) : nil
        #expect(f.session.launchedCodexNetworkAccess == expected)
    }

    // MARK: - N3 (spawn arm), N23 combined with compaction

    nonisolated enum CombinedMode: String, CaseIterable, Sendable {
        case on, off, codexSettings
    }

    /// N3 (spawn arm), N23, SP2. Fails if PaneSession.attemptSpawn passes
    /// `isolationAlreadyPresent: false` (a second `--no-daemon`, which Codex
    /// rejects with exit 2), places the network pair ahead of the compaction
    /// triple or after `resume`, or lets `.codexSettings` emit anything. The
    /// compaction fixture's own `expectOverride` must still pass, so the
    /// network segment cannot split the compaction triple.
    @Test(arguments: CombinedMode.allCases)
    func compactionAndNetworkShareOneIsolationFlag(mode: CombinedMode) throws {
        let id = try S.sessionID()
        let f = try S.make(sessionID: id)
        defer { S.finish(f) }
        S.enableLaunchInputs(f.session)
        var compactionReads = 0
        var networkReads = 0
        f.session.onNeedsCodexAutoCompactionTokenLimit = { compactionReads += 1; return 3000 }
        let returned: CodexNetworkAccessLaunch
        switch mode {
        case .on: returned = CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
        case .off: returned = CodexNetworkAccessLaunch(mode: .off, followedDefault: true)
        case .codexSettings: returned = CodexNetworkAccessLaunch(mode: .codexSettings, followedDefault: true)
        }
        f.session.onNeedsCodexNetworkAccess = { networkReads += 1; return returned }

        f.session.resume()

        let request = try S.requireRunningRequest(f)
        try S.requireLaunchInputs(f, request: request)
        let args = request.arguments
        #expect(compactionReads == 1)
        #expect(networkReads == 1)
        #expect(Self.isolationCount(args) == 1)
        try S.expectOverride(args, decimal: "3000")
        try S.expectResume(args, sessionID: id)
        switch mode {
        case .on:
            #expect(Array(args.suffix(7)) == [
                "--no-daemon", "-c", Self.compactionValue, "-c", Self.onValue, "resume", id.uuidString
            ])
            #expect(Self.networkElements(args) == [Self.onValue])
        case .off:
            #expect(Array(args.suffix(7)) == [
                "--no-daemon", "-c", Self.compactionValue, "-c", Self.offValue, "resume", id.uuidString
            ])
            #expect(Self.networkElements(args) == [Self.offValue])
        case .codexSettings:
            #expect(Array(args.suffix(5)) == ["--no-daemon", "-c", Self.compactionValue, "resume", id.uuidString])
            #expect(Self.networkElements(args).isEmpty)
        }
    }

    // MARK: - N24 read order

    /// N24, SP5. Fails if PaneSession.attemptSpawn reads the network setting
    /// before the compaction setting (the first refusal would be the network
    /// text, breaking CodexAutoCompactionSpawnTests'
    /// realOwnerMissingSettingsTableRefusesRestart), swallows the network
    /// error once compaction succeeds (`try?` starts a child), or never reads
    /// it. Phase 1 pins the order; phase 2 is the permit that the network
    /// read happens and refuses; phase 3 proves the launch then proceeds.
    @Test func compactionRefusalWinsOverANetworkFailure() throws {
        let id = try S.sessionID()
        let f = try S.make(sessionID: id)
        defer { S.finish(f) }
        var compactionFails = true
        var networkFails = true
        var networkReads = 0
        f.session.onNeedsCodexAutoCompactionTokenLimit = {
            if compactionFails { throw CodexAutoCompactionError.persistenceFailed }
            return nil
        }
        f.session.onNeedsCodexNetworkAccess = {
            networkReads += 1
            if networkFails { throw CodexNetworkAccessError.persistenceFailed }
            return CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
        }

        f.session.resume()
        #expect(D.preflightReason(f.session) == Self.compactionRefusal)
        #expect(networkReads == 0)
        #expect(f.port.startedRequests.isEmpty)

        compactionFails = false
        f.session.restart()
        #expect(D.preflightReason(f.session) == F.readFailureRefusal)
        #expect(networkReads == 1)
        #expect(f.port.startedRequests.isEmpty)
        #expect(f.session.claudeSessionID == id)

        networkFails = false
        f.session.restart()
        let request = try S.requireRunningRequest(f)
        #expect(networkReads == 2)
        #expect(request.arguments == ["--no-daemon", "-c", Self.onValue, "resume", id.uuidString])
    }

    // MARK: - N25 refusals

    nonisolated enum Thrown: String, CaseIterable, Sendable {
        case invalidStoredValue, invalidDefaultValue, readOnly, persistenceFailed
        /// Amendment 1 row A4: the read-only invalid-global refusal.
        case readOnlyInvalidDefault

        var error: CodexNetworkAccessError {
            switch self {
            case .invalidStoredValue: return .invalidStoredValue
            case .invalidDefaultValue: return .invalidDefaultValue
            case .readOnly: return .readOnly
            case .persistenceFailed: return .persistenceFailed
            case .readOnlyInvalidDefault: return .readOnlyInvalidDefault
            }
        }
    }

    private static func expectedRefusal(_ thrown: Thrown) -> String {
        switch thrown {
        case .invalidStoredValue: return F.invalidPaneSettingRefusal
        case .invalidDefaultValue: return F.invalidDefaultRefusal
        case .readOnly: return F.readOnlyInvalidRefusal
        case .persistenceFailed: return F.readFailureRefusal
        case .readOnlyInvalidDefault: return F.readOnlyInvalidDefaultRefusal
        }
    }

    /// N25, SP5, SP6. Fails if PaneSession.attemptSpawn swallows the
    /// callback error (`try?` starts a child), uses one fixed text instead of
    /// `CodexNetworkAccessPolicy.spawnRefusalReason(for: error)`, reads after
    /// the Start Fresh clear (the old ID would be lost), omits the
    /// `wantsFreshSession = false` reset (the ordinary retry would go fresh,
    /// with no `resume`), or records the refused launch. The retry is the
    /// permit: once the read succeeds the same pane resumes its old ID with
    /// the pair. Amendment 1 row A4: the `.readOnlyInvalidDefault` arms fail
    /// if `spawnRefusalReason(for:)` has no case for it (the reason would be
    /// `readFailureRefusal`).
    @Test(arguments: Thrown.allCases, [false, true])
    func failedReadRefusesBeforeTheFreshClearAndKeepsTheConversation(thrown: Thrown, startFresh: Bool) throws {
        let id = try S.sessionID()
        let f = try S.make(sessionID: id,
                           initialState: startFresh ? .resumeFailed(sessionID: id, rawWaitStatus: 256) : .dormant)
        defer { S.finish(f) }
        var reads = 0
        var healthy = false
        var minted: [UUID] = []
        f.session.onSessionIDMinted = { _, newID in minted.append(newID) }
        f.session.onNeedsCodexNetworkAccess = {
            reads += 1
            if healthy { return CodexNetworkAccessLaunch(mode: .on, followedDefault: false) }
            throw thrown.error
        }

        if startFresh { f.session.startFreshSession() } else { f.session.resume() }

        #expect(reads == 1)
        #expect(f.port.startedRequests.isEmpty)
        #expect(f.session.claudeSessionID == id)
        #expect(minted.isEmpty)
        #expect(D.preflightReason(f.session) == Self.expectedRefusal(thrown))
        #expect(f.session.launchedCodexNetworkAccess == nil)

        healthy = true
        f.session.restart()
        let retry = try S.requireRunningRequest(f)
        #expect(reads == 2)
        #expect(f.session.claudeSessionID == id)
        #expect(minted.isEmpty)
        #expect(retry.arguments == ["--no-daemon", "-c", Self.onValue, "resume", id.uuidString])
    }

    // MARK: - N26 other CLIs

    /// N26, SP4. Fails if PaneSession.attemptSpawn reads
    /// onNeedsCodexNetworkAccess outside `cli == .codex`: the throwing
    /// callback would refuse a legitimate Claude or shell launch, or a value
    /// would reach their argv. The Codex permit must read once and carry the
    /// pair, so the zero-read assertion cannot pass on a path that never reads.
    ///
    /// Hermes Agent Support, row S8b: the `.hermes` arm resumes a Hermes
    /// pane with the same stored id and expects argv exactly
    /// `["chat", "-c", <title>]` (title written out by hand below), no
    /// network element and no `--no-daemon`. **Predicted RED at the stub**
    /// on the argv (`["STUB"]`). The zero-read half is **declared green
    /// before implementation** (Amendment 1 section 7: the read is
    /// `cli == .codex` gated in base); the mutation that must turn it red is
    /// gating the read on `cli != .claude`.
    @Test(arguments: [CLIKind.claude, CLIKind.shell, CLIKind.hermes])
    func otherCLIsNeverReadTheNetworkSetting(cli: CLIKind) throws {
        let id = try S.sessionID()
        let codex = try S.make(sessionID: id)
        defer { S.finish(codex) }
        var codexReads = 0
        codex.session.onNeedsCodexNetworkAccess = {
            codexReads += 1
            return CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
        }
        codex.session.resume()
        #expect(try S.requireRunningRequest(codex).arguments == ["--no-daemon", "-c", Self.onValue, "resume", id.uuidString])
        #expect(codexReads == 1)

        let f = try S.make(cli: cli, sessionID: cli == .shell ? nil : id)
        defer { S.finish(f) }
        var otherReads = 0
        f.session.onNeedsCodexNetworkAccess = {
            otherReads += 1
            throw CodexNetworkAccessError.persistenceFailed
        }
        if cli == .shell { S.layOut(f.session) } else { f.session.resume() }

        let request = try S.requireRunningRequest(f)
        #expect(otherReads == 0)
        let expected: [String]
        switch cli {
        case .shell:
            expected = ["-l"]
        case .hermes:
            // The fixture UUID 12345678-1234-4234-8234-123456789ABC
            // lowercased between Amendment 2's literal prefix and suffix
            // (section 5.1): 10 + 36 + 16 = 62 characters. Predicted RED at
            // the B6 stub (this arm only): `request.arguments == expected`,
            // because the stub still builds Amendment 1's 100-character
            // title.
            let title = "KlassTerm 12345678-1234-4234-8234-123456789abc - do not rename"
            #expect(title.count == 62, "premise: the hand-written Hermes title is 62 characters")
            expected = ["chat", "-c", title]
        case .claude, .codex:
            expected = ["--resume", id.uuidString]
        }
        #expect(request.arguments == expected)
        #expect(Self.networkElements(request.arguments).isEmpty)
        #expect(!request.arguments.contains("--no-daemon"))
        #expect(f.session.launchedCodexNetworkAccess == nil)
    }

    // MARK: - N27 live per attempt

    /// N27, SP9. Fails if PaneSession.attemptSpawn (or a caller) caches the
    /// first resolution: the second argv would still say `=true` and the
    /// third would keep a pair after the value moved to Use Codex Settings.
    /// Three real requests through exit and Restart prove the retry path.
    @Test func eachAttemptReadsTheCurrentValue() throws {
        let id = try S.sessionID()
        let f = try S.make(sessionID: id)
        defer { S.finish(f) }
        var current = CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
        var reads = 0
        f.session.onNeedsCodexNetworkAccess = { reads += 1; return current }

        f.session.resume()
        let first = try S.requireRunningRequest(f)
        #expect(first.arguments == ["--no-daemon", "-c", Self.onValue, "resume", id.uuidString])

        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        current = CodexNetworkAccessLaunch(mode: .off, followedDefault: true)
        f.session.restart()
        let second = try S.requireRunningRequest(f, count: 2)
        #expect(second.arguments == ["--no-daemon", "-c", Self.offValue, "resume", id.uuidString])

        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        current = CodexNetworkAccessLaunch(mode: .codexSettings, followedDefault: true)
        f.session.restart()
        let third = try S.requireRunningRequest(f, count: 3)
        #expect(third.arguments == ["resume", id.uuidString])
        #expect(reads == 3)
    }

    // MARK: - N28 launched record

    /// N28, D11. Fails if PaneSession never assigns
    /// launchedCodexNetworkAccess, assigns it before `port.start` returns
    /// `.started` (the fork-failure arm would then overwrite it), assigns it
    /// on a refused attempt, clears it on a refusal, or records a launch for
    /// a Claude session. The second successful start proves the record
    /// follows each start rather than the first.
    @Test func launchedRecordFollowsOnlyStartedSpawns() throws {
        let id = try S.sessionID()
        let f = try S.make(sessionID: id)
        defer { S.finish(f) }
        #expect(f.session.launchedCodexNetworkAccess == nil)
        var next: Result<CodexNetworkAccessLaunch, CodexNetworkAccessError> =
            .success(CodexNetworkAccessLaunch(mode: .off, followedDefault: true))
        f.session.onNeedsCodexNetworkAccess = { try next.get() }

        f.session.resume()
        _ = try S.requireRunningRequest(f)
        let first = Self.launch(.off, followed: true)
        #expect(f.session.launchedCodexNetworkAccess == first)

        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        next = .failure(.persistenceFailed)
        f.session.restart()
        #expect(D.preflightReason(f.session) == F.readFailureRefusal)
        #expect(f.session.state != .running)
        #expect(f.session.launchedCodexNetworkAccess == first)

        next = .success(CodexNetworkAccessLaunch(mode: .on, followedDefault: false))
        f.port.startOutcomes = [.forkFailed]
        f.session.restart()
        try #require(f.port.startedRequests.count == 2, "premise: the fork-failure attempt reached port.start")
        #expect(f.session.state != .running)
        #expect(f.session.launchedCodexNetworkAccess == first)

        f.session.restart()
        _ = try S.requireRunningRequest(f, count: 3)
        let second = Self.launch(.on, followed: false)
        #expect(f.session.launchedCodexNetworkAccess == second)

        let claude = try S.make(cli: .claude, sessionID: id)
        defer { S.finish(claude) }
        var claudeReads = 0
        claude.session.onNeedsCodexNetworkAccess = {
            claudeReads += 1
            return CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
        }
        claude.session.resume()
        _ = try S.requireRunningRequest(claude)
        #expect(claudeReads == 0)
        #expect(claude.session.launchedCodexNetworkAccess == nil)
    }

    // MARK: - N29-N32 real database

    /// N29, D3, D11. Fails if PaneWorkspace.wire(_:) does not install
    /// onNeedsCodexNetworkAccess (both argvs would lack the pair), installs
    /// a closure that captures the first resolution or another pane's ID, or
    /// reads the global for an explicit pane. A (row 1) must resume with
    /// `=true` and `followedDefault == false`; B (no row, global 0) with
    /// `=false` and `followedDefault == true`.
    @Test func restoredPanesResumeWithTheirStoredValueOrTheGlobal() async throws {
        let r = try await F.makeRestoredWorkspace(
            panes: [F.RestoredPane(cell: .seeded(1)), F.RestoredPane(cell: .none)], global: .seeded(0)
        )
        let a = try r.record(0), b = try r.record(1)
        let fa = try r.spawn(a), fb = try r.spawn(b)
        defer {
            S.finish(fa)
            S.finish(fb)
            withExtendedLifetime(r.workspace) {}
        }
        let idA = try #require(a.claudeSessionId), idB = try #require(b.claudeSessionId)

        fa.session.resume()
        fb.session.resume()

        let requestA = try S.requireRunningRequest(fa)
        #expect(Array(requestA.arguments.suffix(5)) == ["--no-daemon", "-c", Self.onValue, "resume", idA.uuidString])
        #expect(Self.networkElements(requestA.arguments) == [Self.onValue])
        #expect(fa.session.launchedCodexNetworkAccess == Self.launch(.on, followed: false))
        let requestB = try S.requireRunningRequest(fb)
        #expect(Array(requestB.arguments.suffix(5)) == ["--no-daemon", "-c", Self.offValue, "resume", idB.uuidString])
        #expect(Self.networkElements(requestB.arguments) == [Self.offValue])
        #expect(fb.session.launchedCodexNetworkAccess == Self.launch(.off, followed: true))
        #expect(try await F.cell(r.url, pane: a.id) == "integer|1")
        #expect(try await F.cell(r.url, pane: b.id) == "")
    }

    /// N30, D7, SP5; Amendment 1 row A1 (finding 1), SP6. An invalid global
    /// in each database mode, with a Default, an On and an Off pane. Fails if
    /// the wired spawn read maps an invalid global to Use Codex Settings (the
    /// Default pane would start with no pair), reads the global for an On or
    /// Off pane (they would be refused too), or names the pane editor instead
    /// of Settings. The superseded arm is the A1 discriminator: it fails if
    /// PaneWorkspace.wire(_:) maps the global to `.readOnly` (the reason would
    /// be `readOnlyInvalidRefusal`, naming this pane's own setting), drops the
    /// read-only global clause (`invalidDefaultRefusal`, a remedy the
    /// read-only Settings cannot take), or drops the `database.isReadOnly`
    /// gate from that clause (the writable arm would name the newer build).
    /// The On and Off panes starting with `=true` and `=false` are the permits.
    @Test(arguments: [false, true])
    func invalidGlobalRefusesOnlyTheDefaultPane(superseded: Bool) async throws {
        let r = try await F.makeRestoredWorkspace(
            panes: [F.RestoredPane(cell: .none), F.RestoredPane(cell: .seeded(1)), F.RestoredPane(cell: .seeded(0))],
            global: .forced(literal: "'1x'", raw: "text|'1x'"),
            supersede: superseded
        )
        let a = try r.record(0), b = try r.record(1), c = try r.record(2)
        let fa = try r.spawn(a), fb = try r.spawn(b), fc = try r.spawn(c)
        defer {
            S.finish(fa)
            S.finish(fb)
            S.finish(fc)
            withExtendedLifetime(r.workspace) {}
        }
        let idA = try #require(a.claudeSessionId), idB = try #require(b.claudeSessionId)
        let idC = try #require(c.claudeSessionId)

        fa.session.resume()
        #expect(D.preflightReason(fa.session) == (superseded ? F.readOnlyInvalidDefaultRefusal : F.invalidDefaultRefusal))
        #expect(fa.port.startedRequests.isEmpty)
        #expect(fa.session.claudeSessionID == idA)

        fb.session.resume()
        let requestB = try S.requireRunningRequest(fb)
        #expect(Array(requestB.arguments.suffix(5)) == ["--no-daemon", "-c", Self.onValue, "resume", idB.uuidString])

        fc.session.resume()
        let requestC = try S.requireRunningRequest(fc)
        #expect(Array(requestC.arguments.suffix(5)) == ["--no-daemon", "-c", Self.offValue, "resume", idC.uuidString])
        #expect(try await F.globalCell(r.url) == "text|'1x'")
    }

    /// N31, D8, SP6. Fails if PaneWorkspace.wire(_:) drops the read-only
    /// mapping (the superseded arm would name an editor that cannot save),
    /// maps every invalid cell to `.readOnly` regardless of the database
    /// (the writable arm would name the newer build), or stops applying
    /// stored values on a read-only database (B would start with no pair).
    @Test(arguments: [false, true])
    func invalidPaneCellRefusalMatchesTheDatabaseMode(superseded: Bool) async throws {
        let r = try await F.makeRestoredWorkspace(
            panes: [F.RestoredPane(cell: .forced(literal: "2", raw: "integer|2")), F.RestoredPane(cell: .seeded(1))],
            supersede: superseded
        )
        let a = try r.record(0), b = try r.record(1)
        let fa = try r.spawn(a), fb = try r.spawn(b)
        defer {
            S.finish(fa)
            S.finish(fb)
            withExtendedLifetime(r.workspace) {}
        }
        let idA = try #require(a.claudeSessionId), idB = try #require(b.claudeSessionId)

        fa.session.resume()
        #expect(D.preflightReason(fa.session) == (superseded ? F.readOnlyInvalidRefusal : F.invalidPaneSettingRefusal))
        #expect(fa.port.startedRequests.isEmpty)
        #expect(fa.session.claudeSessionID == idA)

        fb.session.resume()
        let requestB = try S.requireRunningRequest(fb)
        #expect(Array(requestB.arguments.suffix(5)) == ["--no-daemon", "-c", Self.onValue, "resume", idB.uuidString])
        #expect(try await F.cell(r.url, pane: a.id) == "integer|2")
    }

    /// N32, SP10. A raw `cli='CODEX'` pane loads and launches as Claude.
    /// Fails if PaneSession reads the network setting for a Claude launch
    /// (the store's owner check refuses `'CODEX'`, so the pane would show a
    /// refusal), or if its leftover row reaches the Claude argv. The genuine
    /// Codex pane with the same row value is the permit that the wired
    /// callback applies `=true` in this workspace.
    @Test func degradedCodexPaneLaunchesClaudeWithoutReadingTheSetting() async throws {
        let r = try await F.makeRestoredWorkspace(
            panes: [F.RestoredPane(cell: .seeded(1), rawCLI: "CODEX"), F.RestoredPane(cell: .seeded(1))]
        )
        let degraded = try r.record(0), codex = try r.record(1)
        let fd = try r.spawn(degraded), fc = try r.spawn(codex)
        defer {
            S.finish(fd)
            S.finish(fc)
            withExtendedLifetime(r.workspace) {}
        }
        try #require(fd.session.cli == .claude, "premise: raw 'CODEX' degrades to a Claude pane")
        let idD = try #require(degraded.claudeSessionId), idC = try #require(codex.claudeSessionId)

        fc.session.resume()
        let codexRequest = try S.requireRunningRequest(fc)
        #expect(Array(codexRequest.arguments.suffix(5)) == ["--no-daemon", "-c", Self.onValue, "resume", idC.uuidString])

        fd.session.resume()
        #expect(D.preflightReason(fd.session) == nil, "a pane that launches as Claude must not be refused by the network owner check")
        let request = try S.requireRunningRequest(fd)
        #expect(Array(request.arguments.suffix(2)) == ["--resume", idD.uuidString])
        #expect(Self.networkElements(request.arguments).isEmpty)
        #expect(!request.arguments.contains("--no-daemon"))
        #expect(fd.session.launchedCodexNetworkAccess == nil)
        #expect(try await F.cell(r.url, pane: degraded.id) == "integer|1")
    }
}
