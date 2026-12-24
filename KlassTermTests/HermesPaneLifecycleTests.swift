import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

/// Hermes Agent Support, test batch 3: spawn and session lifecycle (rows
/// S1-S7, S9, S12, S14, E1-E3 and the K6 proxy; safety properties SP-H2's
/// session half, SP-H3, SP-H5's same-pane half and SP-H9). Rows S8 and S8b
/// live in `ClaudeAutoCompactionSpawnTests` and
/// `CodexNetworkAccessSpawnTests`.
///
/// Every spawn goes to `FakeChildProcessPort` through the real
/// `PaneSession.attemptSpawn()`; nothing forks, execs or signals a real
/// process, and no listener or MCP server starts. The fixture is
/// `CodexAutoCompactionSpawnFixture` (scripted locator resolving every
/// agent kind to `/fixture/agent/bin/agent`).
///
/// **Provenance of every expected value.** Titles are literals copied from
/// Amendment 2 section 5.1 (the 62-character handle, batch B6), or, for a UUID minted during the test, built by
/// hand here from the literal prefix and suffix (`handBuiltTitle(for:)`),
/// never by calling `HermesSessionHandle.title(for:)`. Refusal texts are
/// copied from `PaneSession.attemptSpawn` as literals.
///
/// **Every Hermes negative has a Claude or Codex positive in the same
/// body**, built with the same fixture and wiring, so a zero count is
/// about Hermes and not about a callback the fixture never wires.
@MainActor
@Suite("Hermes Agent panes: spawn and session lifecycle (batch 3)")
struct HermesPaneLifecycleTests {
    private typealias S = CodexAutoCompactionSpawnFixture
    private typealias D = ClaudeAutoCompactionFixture

    // MARK: - Literals with independent provenance

    static let titlePrefixLiteral = "KlassTerm "
    static let titleSuffixLiteral = " - do not rename"

    static let fixtureUUIDString = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
    /// Amendment 2 section 5.1, written out by hand (10 + 36 + 16 = 62
    /// characters).
    static let fixtureTitle = "KlassTerm e621e1f8-c36c-495a-93fc-0c247a3e6e5f - do not rename"

    /// K6 proxy: an id this build never minted for a Hermes pane (shaped
    /// like a Claude id an older build could write), and its title written
    /// out by hand (62 characters, Amendment 2 section 5.1).
    static let foreignUUIDString = "0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9"
    static let foreignTitle = "KlassTerm 0f1e2d3c-4b5a-4978-8695-a4b3c2d1e0f9 - do not rename"

    /// The resolved executable's directory under the fixture locator.
    static let agentDirectory = "/fixture/agent/bin"

    /// Copied from `PaneSession.attemptSpawn`'s persist-failure arm.
    static let persistRefusalPrefix = "could not record this pane's session id; not starting: "

    /// Copied from `PaneSession.attemptSpawn`'s user-environment failure
    /// arm, for the E2 fixture's failure value.
    static let keychainRefusal = "Could not read the secure environment variable OPENAI_API_KEY (global) from the Keychain: -25300. Re-enter or remove it in Settings > Environment, then Restart."

    static let secretName = "KLASSTERM_MCP_SECRET_1"

    static func handBuiltTitle(for id: UUID) -> String {
        titlePrefixLiteral + id.uuidString.lowercased() + titleSuffixLiteral
    }

    static func freshArgv(_ id: UUID) -> [String] {
        ["chat", "-c", handBuiltTitle(for: id), "--create-if-missing"]
    }

    private static func uuid(_ literal: String) throws -> UUID {
        let id = try #require(UUID(uuidString: literal), "premise: the UUID literal parses")
        try #require(id.uuidString == literal, "premise: the UUID literal is its own uppercase uuidString")
        return id
    }

    private static func fixtureUUID() throws -> UUID {
        let id = try uuid(fixtureUUIDString)
        try #require(titleSuffixLiteral.count == 16, "premise: the suffix literal is 16 characters")
        try #require(fixtureTitle.count == 62, "premise: the fixture title literal is 62 characters")
        try #require(handBuiltTitle(for: id) == fixtureTitle, "premise: the hand-built title equals the literal title")
        return id
    }

    private struct PersistRefused: Error {}

    // MARK: - Probes

    /// Counts every per-spawn callback a session makes.
    @MainActor
    final class Probe {
        var tokens = 0
        var resolverCalls = 0
        var environmentCalls = 0
        var mints: [UUID] = []
        var startsAtMint: [Int] = []
    }

    /// Wires every per-spawn channel the way `PaneWorkspace.wire` does:
    /// a ready attention listener, a token registry that accepts, a user
    /// environment with one secret-looking and one plain variable, and an
    /// MCP resolver that returns one server with one secret entry. The MCP
    /// server is synthetic; nothing starts it.
    private static func wireAllChannels(_ f: S.Spawn, _ probe: Probe) {
        f.session.onNeedsHookListenerPort = { 51_235 }
        f.session.onTokenMinted = { _, _ in
            probe.tokens += 1
            return true
        }
        f.session.onTokenRetired = { _ in }
        f.session.onNeedsUserEnvironment = {
            probe.environmentCalls += 1
            return .success([EnvironmentEntry("OPENAI_API_KEY", "sk-fixture"), EnvironmentEntry("PLAIN_VAR", "v")])
        }
        f.session.onNeedsMCPServers = { _, _ in
            probe.resolverCalls += 1
            let server = MCPResolvedServer(
                name: "hermes_b3", transport: .stdio, command: "/bin/true",
                arguments: [], url: nil, environment: [], headers: []
            )
            return .success(MCPSpawnInputs(
                servers: [server],
                secretEntries: [EnvironmentEntry(Self.secretName, "fixture-secret")]
            ))
        }
        f.session.onSessionIDMinted = { [port = f.port] _, id in
            probe.mints.append(id)
            probe.startsAtMint.append(port.startedRequests.count)
        }
    }

    private static func names(_ environment: [String]) -> [String] {
        environment.map { entry in
            entry.firstIndex(of: "=").map { String(entry[..<$0]) } ?? entry
        }
    }

    private static func secretEntries(_ environment: [String]) -> [String] {
        environment.filter { $0.hasPrefix("KLASSTERM_MCP_SECRET_") }
    }

    private static func pathDirectories(_ environment: [String]) -> [String] {
        guard let entry = environment.first(where: { $0.hasPrefix("PATH=") }) else { return [] }
        return entry.dropFirst("PATH=".count).split(separator: ":").map(String.init)
    }

    private static func attemptDirectoryExists(_ session: PaneSession) -> Bool {
        FileManager.default.fileExists(atPath: HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1).path)
    }

    private static func signals(_ port: FakeChildProcessPort) -> [Int32] {
        port.signals.map { $0.signal }
    }

    // MARK: - S1: fresh spawn gets no per-spawn channel (SP-H3, E3)

    /// **Row S1, SP-H3 (fresh), E3, SP-H2's session half.** A fresh Hermes
    /// spawn with every channel wired: argv is exactly
    /// `["chat", "-c", <title for u>, "--create-if-missing"]` with `u` the
    /// handle persisted through `onSessionIDMinted` exactly once while the
    /// port had started nothing; no token is registered; the MCP resolver
    /// is never called and no `KLASSTERM_MCP_SECRET_` entry reaches the
    /// environment; no attempt directory is written; the hook channel stays
    /// `.unknown` and messaging is `.notApplicable`. Paired positive in the
    /// same body: a Codex pane with the identical wiring registers one
    /// token, calls the resolver once and carries `KLASSTERM_MCP_SECRET_1`.
    ///
    /// Production edit that makes this fail: let the MCP outer gate in
    /// `attemptSpawn` admit Hermes (resolver count 1, secret entry present);
    /// let the hook outer gate admit Hermes (token count 1, messaging
    /// `.available`); make `plan(.hermes, nil)` return `.fresh(nil)` (no
    /// mint); persist after `port.start` (start count at mint 1).
    ///
    /// **Predicted RED at the stub**: `tokens == 1`, `resolverCalls == 1`,
    /// the secret entry present, `messagingState == .available`,
    /// `mints.count == 0`, argv `["STUB"]`; the closing `#require` on the
    /// minted handle then halts. Attempt directory and `.unknown` pass.
    /// **Predicted RED at the B6 stub** (Amendment 2): only the argv
    /// equality with the fresh form of the hand-built 62-character title
    /// (the stub still builds Amendment 1's 100-character title).
    @Test func aFreshHermesSpawnGetsNoHookTokenMCPOrMessagingChannel() throws {
        let codex = try S.make(cli: .codex)
        defer { S.finish(codex) }
        let codexProbe = Probe()
        Self.wireAllChannels(codex, codexProbe)
        S.layOut(codex.session)
        let codexRequest = try S.requireRunningRequest(codex)
        #expect(codexProbe.tokens == 1, "control: the same wiring registers a Codex token")
        #expect(codexProbe.resolverCalls == 1, "control: the same wiring resolves Codex MCP servers")
        #expect(Self.secretEntries(codexRequest.environment) == ["KLASSTERM_MCP_SECRET_1=fixture-secret"], "control: the Codex child carries the MCP secret")
        #expect(codex.session.messagingState == .available, "control")

        let f = try S.make(cli: .hermes)
        defer { S.finish(f) }
        let probe = Probe()
        Self.wireAllChannels(f, probe)
        S.layOut(f.session)
        let request = try S.requireRunningRequest(f)
        let args = request.arguments

        #expect(probe.tokens == 0, "a Hermes spawn registered a hook token")
        #expect(probe.resolverCalls == 0, "a Hermes spawn resolved MCP servers")
        #expect(Self.secretEntries(request.environment).isEmpty, "an MCP secret reached a Hermes child: \(Self.secretEntries(request.environment))")
        #expect(!Self.attemptDirectoryExists(f.session), "a hook or MCP config directory was written for a Hermes pane")
        #expect(f.session.hookChannelState == .unknown)
        #expect(f.session.messagingState == .notApplicable)
        #expect(probe.mints.count == 1, "the Hermes handle was not persisted exactly once before spawn")
        #expect(probe.startsAtMint == [0], "the Hermes handle was persisted after port.start")
        #expect(Array(args.prefix(2)) == ["chat", "-c"], "fresh Hermes argv: \(args)")
        #expect(args.last == "--create-if-missing", "fresh Hermes argv: \(args)")

        let u = try #require(probe.mints.first, "no Hermes handle was minted")
        #expect(args == Self.freshArgv(u))
        #expect(f.session.claudeSessionID == u)
    }

    // MARK: - S2: a refused persist starts nothing

    /// **Row S2, SP-H2's fail-closed half.** A fresh Hermes spawn whose
    /// `onSessionIDMinted` throws ends `.preflightFailed` with the
    /// record-failure reason, starts nothing, and holds no handle in memory.
    /// Permit in the same body: once the persist succeeds, Restart starts
    /// the pane with the fresh form of a newly minted handle.
    ///
    /// Production edit that makes this fail: make `plan(.hermes, nil)`
    /// return `.fresh(nil)` (nothing to persist, so it starts); swallow the
    /// persist error and spawn anyway.
    ///
    /// **Predicted RED at the stub**: the reason is `nil` (the pane is
    /// `.running`), `startedRequests.count == 1`, `attempts.count == 0`.
    /// **Predicted RED at the B6 stub** (Amendment 2): only the argv
    /// equality with the fresh form of the hand-built 62-character title
    /// (the stub still builds Amendment 1's 100-character title).
    @Test func aRefusedHandlePersistStartsNothing() throws {
        let f = try S.make(cli: .hermes)
        defer { S.finish(f) }
        var attempts: [UUID] = []
        var refuse = true
        f.session.onSessionIDMinted = { _, id in
            attempts.append(id)
            if refuse { throw PersistRefused() }
        }

        S.layOut(f.session)

        let reason = D.preflightReason(f.session)
        #expect(reason?.hasPrefix(Self.persistRefusalPrefix) == true, "state: \(f.session.state)")
        #expect(f.port.startedRequests.isEmpty, "a Hermes pane started although its handle was not recorded")
        #expect(attempts.count == 1)
        #expect(f.session.claudeSessionID == nil)

        refuse = false
        f.session.restart()
        let request = try S.requireRunningRequest(f)
        let u = try #require(attempts.last, "permit: the retry minted no handle")
        #expect(attempts.count == 2)
        #expect(request.arguments == Self.freshArgv(u))
    }

    // MARK: - S3: resume gets no per-spawn channel either

    /// **Row S3, SP-H3 (resume), E3.** A Hermes pane with stored handle
    /// `u` resumes with argv exactly `["chat", "-c", <literal title>]`
    /// and persists nothing, with the same channel observables as S1:
    /// token 0, resolver 0, no secret entry, no attempt directory,
    /// `.unknown`, `.notApplicable`. Paired positive: a Codex pane resumed
    /// with the identical wiring registers a token, resolves once and
    /// carries the secret.
    ///
    /// Production edit that makes this fail: a mode-dependent gate that
    /// registers hooks or resolves MCP only on resume; the MCP or hook
    /// outer gate admitting Hermes; `--create-if-missing` on the resume
    /// arm; the uppercase UUID in the resume title.
    ///
    /// **Predicted RED at the stub**: argv `["STUB"]`, `tokens == 1`,
    /// `resolverCalls == 1`, secret entry present, `messagingState ==
    /// .available`. Mint count, attempt directory and `.unknown` pass.
    /// **Predicted RED at the B6 stub** (Amendment 2): only the argv
    /// equality with the 62-character literal title (the stub still builds
    /// Amendment 1's 100-character title).
    @Test func aResumedHermesSpawnGetsNoChannelAndAsksForItsTitle() throws {
        let u = try Self.fixtureUUID()

        let codex = try S.make(cli: .codex, sessionID: u)
        defer { S.finish(codex) }
        let codexProbe = Probe()
        Self.wireAllChannels(codex, codexProbe)
        codex.session.resume()
        let codexRequest = try S.requireRunningRequest(codex)
        #expect(codexProbe.tokens == 1, "control")
        #expect(codexProbe.resolverCalls == 1, "control")
        #expect(Self.secretEntries(codexRequest.environment) == ["KLASSTERM_MCP_SECRET_1=fixture-secret"], "control")

        let f = try S.make(cli: .hermes, sessionID: u)
        defer { S.finish(f) }
        let probe = Probe()
        Self.wireAllChannels(f, probe)
        f.session.resume()
        let request = try S.requireRunningRequest(f)

        #expect(request.arguments == ["chat", "-c", Self.fixtureTitle])
        #expect(probe.mints.isEmpty, "a resumed Hermes pane persisted a handle")
        #expect(f.session.claudeSessionID == u)
        #expect(probe.tokens == 0, "a resumed Hermes spawn registered a hook token")
        #expect(probe.resolverCalls == 0, "a resumed Hermes spawn resolved MCP servers")
        #expect(Self.secretEntries(request.environment).isEmpty, "an MCP secret reached a resumed Hermes child")
        #expect(!Self.attemptDirectoryExists(f.session))
        #expect(f.session.hookChannelState == .unknown)
        #expect(f.session.messagingState == .notApplicable)
    }

    // MARK: - S4, S5: resume-failure classification

    /// **Row S4.** A Hermes resume that exits non-zero within the 3 s
    /// window is `.resumeFailed(sessionID: u, ...)`. Paired: the same
    /// resume exiting 0 is `.exited`.
    ///
    /// **Declared green before implementation** (Amendment 1 section 7):
    /// the classification is CLI-agnostic, and the stub's plan already
    /// resumes for any non-shell kind. Mutation that must turn it red:
    /// classify `.resumeFailed` only when `cli == .claude || cli == .codex`
    /// in `PaneSession.handleTermination`.
    @Test func aFastFailedHermesResumeIsResumeFailed() throws {
        let u = try Self.fixtureUUID()
        let f = try S.make(cli: .hermes, sessionID: u)
        defer { S.finish(f) }
        f.session.resume()
        _ = try S.requireRunningRequest(f)
        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 256)
        #expect(f.session.state == .resumeFailed(sessionID: u, rawWaitStatus: 256))

        let clean = try S.make(cli: .hermes, sessionID: u)
        defer { S.finish(clean) }
        clean.session.resume()
        _ = try S.requireRunningRequest(clean)
        clean.port.simulateTermination(generation: clean.session.generation, rawWaitStatus: 0)
        #expect(clean.session.state == .exited(rawWaitStatus: 0))
    }

    /// **Row S5.** A fresh Hermes spawn that exits non-zero within the
    /// window is `.exited`, never `.resumeFailed`, although it now holds a
    /// persisted handle (the premise that lets this row discriminate).
    ///
    /// **Declared green before implementation** (Amendment 1 section 7) for
    /// the classification assertion. Mutation that must turn it red after
    /// implementation: classify every fast non-zero exit as
    /// `.resumeFailed`. The `claudeSessionID != nil` premise is recorded
    /// with `#expect` and is **predicted RED at the stub** (the stub mints
    /// nothing, so the fixture cannot yet discriminate that mutation).
    @Test func aFastFailedFreshHermesSpawnIsExitedNotResumeFailed() throws {
        let f = try S.make(cli: .hermes)
        defer { S.finish(f) }
        var minted: [UUID] = []
        f.session.onSessionIDMinted = { _, id in minted.append(id) }
        S.layOut(f.session)
        _ = try S.requireRunningRequest(f)
        #expect(f.session.claudeSessionID != nil, "fixture premise: a fresh Hermes pane holds its minted handle, so a resume misclassification could fire")
        #expect(minted.count == 1, "fixture premise: the handle was persisted")

        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 256)
        #expect(f.session.state == .exited(rawWaitStatus: 256))
    }

    // MARK: - S6: close, quit phase 1, restart

    /// **Row S6.** Close, quit phase 1 and Restart each send a running
    /// Hermes pane's process group SIGTERM, and the restart respawns with
    /// the resume argv for its stored handle. Control: a Codex pane closes
    /// with SIGTERM in the same body.
    ///
    /// Production edit that makes this fail: give `.hermes` any other
    /// `closeSignal` (SIGHUP, SIGKILL); let the restart mint a new handle
    /// or use the fresh form.
    ///
    /// **Predicted RED at the stub**: every Hermes signal record is
    /// `[SIGKILL]`, and the respawn's argv is `["STUB"]`. SOLO for a
    /// falsifier: awaits the restart hop.
    /// **Predicted RED at the B6 stub** (Amendment 2): only the respawn's
    /// argv equality with the 62-character literal title.
    @Test func closeQuitAndRestartSendSIGTERMAndRestartResumesTheTitle() async throws {
        let u = try Self.fixtureUUID()

        let codex = try S.make(cli: .codex, sessionID: u)
        defer { S.finish(codex) }
        codex.session.resume()
        _ = try S.requireRunningRequest(codex)
        codex.session.close()
        #expect(Self.signals(codex.port) == [SIGTERM], "control")

        let closing = try S.make(cli: .hermes, sessionID: u)
        defer { S.finish(closing) }
        closing.session.resume()
        _ = try S.requireRunningRequest(closing)
        closing.session.close()
        #expect(Self.signals(closing.port) == [SIGTERM])

        let quitting = try S.make(cli: .hermes, sessionID: u)
        defer { S.finish(quitting) }
        quitting.session.resume()
        _ = try S.requireRunningRequest(quitting)
        quitting.session.beginApplicationQuitTermination()
        #expect(Self.signals(quitting.port) == [SIGTERM])
        quitting.session.finishApplicationQuitTermination()

        let restarting = try S.make(cli: .hermes, sessionID: u)
        defer { S.finish(restarting) }
        var minted: [UUID] = []
        restarting.session.onSessionIDMinted = { _, id in minted.append(id) }
        restarting.session.resume()
        _ = try S.requireRunningRequest(restarting)
        restarting.session.restart()
        #expect(Self.signals(restarting.port) == [SIGTERM])
        restarting.port.simulateTermination(generation: restarting.session.generation, rawWaitStatus: 15)
        let hop = try #require(restarting.session.restartTaskForTesting, "premise: the restart exposes its respawn task")
        await hop.value
        let respawn = try S.requireRunningRequest(restarting, count: 2)
        #expect(respawn.arguments == ["chat", "-c", Self.fixtureTitle])
        #expect(minted.isEmpty)
        #expect(restarting.session.claudeSessionID == u)
    }

    // MARK: - S7: Start fresh mints a new handle every time (SP-H5)

    /// **Row S7, SP-H5's same-pane half.** One pane: a fresh spawn and two
    /// Start fresh session actions produce three handles `u1`, `u2`, `u3`,
    /// pairwise different, each persisted before its spawn, none equal to
    /// the pane's own id, and each spawn's argv is the fresh form of its
    /// own hand-built title.
    ///
    /// Production edit that makes this fail: derive the handle from
    /// `PaneID` (all three equal, and equal to the pane id); reuse the
    /// stored handle on Start fresh (u2 == u1); use the resume form after
    /// Start fresh.
    ///
    /// **Predicted RED at the stub**: `minted.count == 0`; the `#require`
    /// on three handles halts.
    /// **Predicted RED at the B6 stub** (Amendment 2): the three per-spawn
    /// argv equalities with the fresh form of each hand-built 62-character
    /// title; the mint assertions pass.
    @Test func startFreshTwiceMintsThreeDistinctHandlesNoneFromThePaneID() throws {
        let f = try S.make(cli: .hermes)
        defer { S.finish(f) }
        var minted: [UUID] = []
        f.session.onSessionIDMinted = { _, id in minted.append(id) }

        S.layOut(f.session)
        _ = try S.requireRunningRequest(f, count: 1)
        for round in 2...3 {
            f.session.stop()
            f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 15)
            try #require(f.session.state == .dormant, "premise: stop left the pane dormant before round \(round)")
            f.session.startFreshSession()
            _ = try S.requireRunningRequest(f, count: round)
        }

        #expect(minted.count == 3, "minted: \(minted)")
        try #require(minted.count == 3)
        #expect(Set(minted).count == 3, "Start fresh reused a handle: \(minted)")
        #expect(!minted.contains(f.session.id.rawValue), "a handle equals the pane id")
        #expect(f.session.claudeSessionID == minted.last)
        for (request, handle) in zip(f.port.startedRequests, minted) {
            #expect(request.arguments == Self.freshArgv(handle))
        }
    }

    // MARK: - S9: discovered ids never reach a Hermes pane

    /// **Row S9.** `noteDiscoveredSessionID(_:)` on a Hermes pane, with no
    /// stored handle and with one, returns `false`, persists nothing and
    /// leaves `claudeSessionID` unchanged. Permit in the same body: a
    /// Codex pane persists its first discovered id.
    ///
    /// Production edit that makes this fail: gate the discovered-id path on
    /// `carriesConversation` (true for Hermes) instead of
    /// `supportsPerSpawnChannels`.
    ///
    /// **Predicted RED at the stub**: the no-handle half returns `true`,
    /// persists once and sets `claudeSessionID`. The with-handle half
    /// passes at the stub.
    @Test func aHermesPaneNeverAdoptsADiscoveredSessionID() throws {
        let codex = try S.make(cli: .codex)
        defer { S.finish(codex) }
        var codexPersisted: [UUID] = []
        codex.session.onSessionIDMinted = { _, id in codexPersisted.append(id) }
        let codexDiscovered = UUID()
        #expect(codex.session.noteDiscoveredSessionID(codexDiscovered) == true, "permit")
        #expect(codexPersisted == [codexDiscovered], "permit")

        let bare = try S.make(cli: .hermes)
        defer { S.finish(bare) }
        var barePersisted: [UUID] = []
        bare.session.onSessionIDMinted = { _, id in barePersisted.append(id) }
        #expect(bare.session.noteDiscoveredSessionID(UUID()) == false)
        #expect(barePersisted.isEmpty)
        #expect(bare.session.claudeSessionID == nil)

        let u = try Self.fixtureUUID()
        let held = try S.make(cli: .hermes, sessionID: u)
        defer { S.finish(held) }
        var heldPersisted: [UUID] = []
        held.session.onSessionIDMinted = { _, id in heldPersisted.append(id) }
        #expect(held.session.noteDiscoveredSessionID(UUID()) == false)
        #expect(heldPersisted.isEmpty)
        #expect(held.session.claudeSessionID == u)
    }

    // MARK: - S12: preflight failure keeps the handle (F7)

    /// **Row S12.** A Hermes pane with stored handle `u` whose folder is
    /// missing: Start fresh session ends `.preflightFailed`, `u` stays in
    /// memory, nothing is minted or started; once the folder is back, the
    /// ordinary retry keeps `u` and mints nothing (the pending fresh
    /// request was dropped).
    ///
    /// **Declared green before implementation** (Amendment 1 section 7):
    /// the F7 preflight path is CLI-agnostic. Mutation that must turn it
    /// red: clear `claudeSessionID` on preflight failure (or drop the
    /// `wantsFreshSession = false` reset in the preflight-failure arm,
    /// which makes the retry clear `u`).
    @Test func aPreflightFailureKeepsTheHandleAndDropsThePendingFreshRequest() throws {
        let u = try Self.fixtureUUID()
        let folder = TestScratch.root.appendingPathComponent("hermes-s12-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let port = FakeChildProcessPort()
        let session = PaneSession(
            identity: PaneIdentity(folderPath: folder.path),
            port: port,
            spawnPermitted: true,
            claudeSessionID: u,
            cli: .hermes,
            initialState: .resumeFailed(sessionID: u, rawWaitStatus: 256),
            locator: try S.locator()
        )
        let f = S.Spawn(session: session, port: port)
        defer { S.finish(f) }
        var minted: [UUID] = []
        session.onSessionIDMinted = { _, id in minted.append(id) }
        try FileManager.default.removeItem(at: folder)
        try #require(!FileManager.default.fileExists(atPath: folder.path), "premise: the pane's folder is gone")

        session.startFreshSession()

        #expect(D.preflightReason(session) != nil, "state: \(session.state)")
        #expect(session.claudeSessionID == u)
        #expect(minted.isEmpty)
        #expect(port.startedRequests.isEmpty)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        session.restart()
        _ = try S.requireRunningRequest(f)
        #expect(session.claudeSessionID == u, "the retry acted on a dropped Start fresh request")
        #expect(minted.isEmpty, "the retry minted a new handle")
    }

    // MARK: - S14: a refused persist on Start fresh never resumes the old handle

    /// **Row S14.** A pane with stored handle `u` chooses Start fresh,
    /// preflight passes, and the persist throws: `.preflightFailed` with
    /// the record-failure reason, nothing started, the store still holds
    /// `u`, and memory holds no handle. The next successful spawn mints
    /// `u2 != u`, persists it, and uses the fresh form; it never resumes
    /// `u`.
    ///
    /// Production edit that makes this fail: make `plan(.hermes, nil)`
    /// return `.fresh(nil)` (nothing throws, so it starts); restore `u` in
    /// memory when the persist fails (the retry would resume the
    /// conversation the user chose to leave).
    ///
    /// **Predicted RED at the stub**: the reason is `nil` and
    /// `startedRequests.count == 1` after Start fresh; then the retry's
    /// running premise fails (the stub's restart leaves `.terminating`).
    /// **Predicted RED at the B6 stub** (Amendment 2): only
    /// `request.arguments == freshArgv(u2)` (100-character title in argv);
    /// the `!contains(fixtureTitle)` negative passes.
    @Test func aRefusedPersistOnStartFreshNeverResumesTheOldHandle() throws {
        let u = try Self.fixtureUUID()
        let f = try S.make(cli: .hermes, sessionID: u, initialState: .resumeFailed(sessionID: u, rawWaitStatus: 256))
        defer { S.finish(f) }
        var stored: UUID? = u
        var attempts: [UUID] = []
        var refuse = true
        f.session.onSessionIDMinted = { _, id in
            attempts.append(id)
            if refuse { throw PersistRefused() }
            stored = id
        }

        f.session.startFreshSession()

        #expect(D.preflightReason(f.session)?.hasPrefix(Self.persistRefusalPrefix) == true, "state: \(f.session.state)")
        #expect(f.port.startedRequests.isEmpty)
        #expect(stored == u)
        #expect(f.session.claudeSessionID == nil)
        #expect(attempts.count == 1)

        refuse = false
        f.session.restart()
        let request = try S.requireRunningRequest(f)
        let u2 = try #require(attempts.last, "the retry minted no handle")
        #expect(attempts.count == 2)
        #expect(u2 != u)
        #expect(stored == u2)
        #expect(f.session.claudeSessionID == u2)
        #expect(request.arguments == Self.freshArgv(u2))
        #expect(!request.arguments.contains(Self.fixtureTitle), "the retry resumed the abandoned handle")
    }

    // MARK: - E1, E2: no KlassTerm environment for Hermes (SP-H9)

    /// **Row E1, SP-H9.** Fresh and resume Hermes spawns with a wired user
    /// environment returning `OPENAI_API_KEY` and `PLAIN_VAR`: the callback
    /// is never called, and the child environment has no `OPENAI_API_KEY`,
    /// `PLAIN_VAR` or `KLASSTERM_PANE_ID`, while its `PATH` still starts
    /// with the resolved executable's directory. Paired positive per arm: a
    /// Codex pane wired the same way calls the callback once and carries
    /// both variables and its own `KLASSTERM_PANE_ID`.
    ///
    /// Production edit that makes this fail: consult
    /// `onNeedsUserEnvironment` for every kind (today's code); pass
    /// `paneID: id` to `ChildEnvironment.make` for Hermes; drop the
    /// executable directory for Hermes.
    ///
    /// **Predicted RED at the stub** (both arms): `environmentCalls == 1`;
    /// the environment contains `OPENAI_API_KEY`, `PLAIN_VAR` and
    /// `KLASSTERM_PANE_ID`. The `PATH` assertion passes.
    @Test(arguments: [false, true])
    func aHermesChildGetsNoKlassTermEnvironment(resume: Bool) throws {
        let u = try Self.fixtureUUID()

        let codex = try S.make(cli: .codex, sessionID: resume ? u : nil)
        defer { S.finish(codex) }
        let codexProbe = Probe()
        Self.wireAllChannels(codex, codexProbe)
        if resume { codex.session.resume() } else { S.layOut(codex.session) }
        let codexEnvironment = try S.requireRunningRequest(codex).environment
        #expect(codexProbe.environmentCalls == 1, "control")
        #expect(codexEnvironment.contains("OPENAI_API_KEY=sk-fixture"), "control")
        #expect(codexEnvironment.contains("PLAIN_VAR=v"), "control")
        #expect(codexEnvironment.contains("KLASSTERM_PANE_ID=\(codex.session.id.rawValue.uuidString)"), "control")
        #expect(Self.pathDirectories(codexEnvironment).first == Self.agentDirectory, "control")

        let f = try S.make(cli: .hermes, sessionID: resume ? u : nil)
        defer { S.finish(f) }
        let probe = Probe()
        Self.wireAllChannels(f, probe)
        if resume { f.session.resume() } else { S.layOut(f.session) }
        let environment = try S.requireRunningRequest(f).environment
        let present = Self.names(environment)

        #expect(probe.environmentCalls == 0, "a Hermes spawn read the KlassTerm user environment")
        #expect(!present.contains("OPENAI_API_KEY"), "a KlassTerm secret reached a Hermes child")
        #expect(!present.contains("PLAIN_VAR"), "a KlassTerm user variable reached a Hermes child")
        #expect(!present.contains("KLASSTERM_PANE_ID"), "KLASSTERM_PANE_ID reached a Hermes child")
        #expect(Self.pathDirectories(environment).first == Self.agentDirectory, "PATH: \(Self.pathDirectories(environment))")
    }

    /// **Row E2, SP-H9.** A user environment that fails with a Keychain
    /// error does not block a Hermes spawn: the pane is `.running` with one
    /// started request. Control in the same body: a Codex pane with the
    /// identical failure is refused with the Keychain reason naming the
    /// variable.
    ///
    /// Production edit that makes this fail: consult
    /// `onNeedsUserEnvironment` for Hermes (today's code), so a Keychain
    /// failure refuses the launch.
    ///
    /// **Predicted RED at the stub** (both arms): the Hermes pane is
    /// `.preflightFailed` with the Keychain reason, `startedRequests` empty.
    @Test(arguments: [false, true])
    func aKeychainFailureNeverBlocksAHermesSpawn(resume: Bool) throws {
        let u = try Self.fixtureUUID()
        let failure: Result<[EnvironmentEntry], UserEnvironmentFailure> =
            .failure(.secureValueUnavailable(name: "OPENAI_API_KEY", scope: "global", status: "-25300"))

        let codex = try S.make(cli: .codex, sessionID: resume ? u : nil)
        defer { S.finish(codex) }
        codex.session.onNeedsUserEnvironment = { failure }
        if resume { codex.session.resume() } else { S.layOut(codex.session) }
        #expect(D.preflightReason(codex.session) == Self.keychainRefusal, "control")
        #expect(codex.port.startedRequests.isEmpty, "control")

        let f = try S.make(cli: .hermes, sessionID: resume ? u : nil)
        defer { S.finish(f) }
        var calls = 0
        f.session.onNeedsUserEnvironment = {
            calls += 1
            return failure
        }
        if resume { f.session.resume() } else { S.layOut(f.session) }

        #expect(D.preflightReason(f.session) == nil, "a Keychain failure refused a Hermes spawn")
        #expect(f.session.state == .running)
        #expect(f.port.startedRequests.count == 1)
        #expect(calls == 0)
    }

    // MARK: - K6 proxy: a foreign stored id is resumed as-is

    /// **Row K6 (proxy).** A Hermes pane whose stored id was written by
    /// another mint (an older build's Claude id) resumes with exactly that
    /// id's title and persists nothing: no reinterpretation, no
    /// replacement. The title names no Hermes session, so the real launch
    /// takes row X1's path.
    ///
    /// Production edit that makes this fail: mint a new handle when the
    /// stored one was not minted for Hermes; resume a different title.
    ///
    /// **Predicted RED at the stub**: argv `["STUB"]`.
    /// **Predicted RED at the B6 stub** (Amendment 2): only the argv
    /// equality with the 62-character literal title (the stub still builds
    /// Amendment 1's 100-character title).
    @Test func aForeignStoredIDResumesWithExactlyItsOwnTitle() throws {
        let foreign = try Self.uuid(Self.foreignUUIDString)
        try #require(Self.foreignTitle.count == 62, "premise: the foreign title literal is 62 characters")
        try #require(Self.handBuiltTitle(for: foreign) == Self.foreignTitle, "premise: the hand-built title equals the literal")
        let f = try S.make(cli: .hermes, sessionID: foreign)
        defer { S.finish(f) }
        var minted: [UUID] = []
        f.session.onSessionIDMinted = { _, id in minted.append(id) }

        f.session.resume()

        let request = try S.requireRunningRequest(f)
        #expect(request.arguments == ["chat", "-c", Self.foreignTitle])
        #expect(minted.isEmpty)
        #expect(f.session.claudeSessionID == foreign)
    }
}
