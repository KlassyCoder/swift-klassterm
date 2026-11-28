import AppKit
import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Codex auto-compaction: production spawn (B2)")
struct CodexAutoCompactionSpawnTests {
    private typealias F = CodexAutoCompactionSpawnFixture

    /// R12. A compiling falsifier in PaneSession.attemptSpawn appends the
    /// threshold after plan.arguments, duplicates its pair, or drops one of
    /// hookArguments/mcpServerArguments/messagingArguments. The literal UUID
    /// suffix and independently named launch segments discriminate each edit.
    @Test func resumeIncludesExactOverrideAndAllLaunchInputs() throws {
        let id = try F.sessionID()
        let f = try F.make(sessionID: id)
        defer { F.finish(f) }
        F.enableLaunchInputs(f.session)
        var reads = 0
        f.session.onNeedsCodexAutoCompactionTokenLimit = { reads += 1; return 3000 }

        f.session.resume()

        let request = try F.requireRunningRequest(f)
        try F.requireLaunchInputs(f, request: request)
        #expect(reads == 1)
        #expect(f.session.claudeSessionID == id)
        try F.expectResume(request.arguments, sessionID: id)
        try F.expectOverride(request.arguments, decimal: "3000")
        #expect(Array(request.arguments.suffix(5)) == [
            "--no-daemon", "-c", "model_auto_compact_token_limit=3000", "resume", id.uuidString
        ])
        let lastHook = try #require(request.arguments.lastIndex { $0.hasPrefix("hooks.") })
        let userMCP = try #require(request.arguments.firstIndex { $0.hasPrefix("mcp_servers.b2_scope=") })
        let messaging = try #require(request.arguments.firstIndex { $0.hasPrefix("mcp_servers.flightdeck.url=") })
        let isolation = try #require(request.arguments.firstIndex(of: "--no-daemon"))
        #expect(lastHook < userMCP && userMCP < messaging && messaging < isolation)
    }

    /// R13. In PaneSession.attemptSpawn, applying the setting only for a
    /// resume plan removes this fresh pair; manufacturing an ID and calling
    /// onSessionIDMinted instead of respecting the Codex plan trips the
    /// zero-call assertion. A Claude positive control proves the mint seam.
    @Test func freshLaunchAddsOverrideWithoutMintingID() throws {
        let control = try F.make(cli: .claude)
        defer { F.finish(control) }
        var controlMints: [UUID] = []
        control.session.onSessionIDMinted = { _, id in controlMints.append(id) }
        F.layOut(control.session)
        _ = try F.requireRunningRequest(control)
        try #require(controlMints.count == 1, "premise: the mint callback is observable")

        let f = try F.make()
        defer { F.finish(f) }
        var minted: [UUID] = []
        var reads = 0
        f.session.onSessionIDMinted = { _, id in minted.append(id) }
        f.session.onNeedsCodexAutoCompactionTokenLimit = { reads += 1; return 3000 }
        F.layOut(f.session)

        let request = try F.requireRunningRequest(f)
        #expect(minted.isEmpty)
        #expect(f.session.claudeSessionID == nil)
        #expect(!request.arguments.contains("resume"))
        #expect(reads == 1)
        try F.expectOverride(request.arguments, decimal: "3000")
    }

    /// R14, absent and cleared callback values. Serializing nil as zero,
    /// caching the previous override, leaving --no-daemon on default, or
    /// suppressing every -c in PaneSession.attemptSpawn makes this fail.
    /// The override permit proves this fixture observes the positive pair.
    @Test(arguments: [false, true])
    func defaultOmitsOnlyTheThresholdPair(cleared: Bool) throws {
        let id = try F.sessionID()
        let permit = try F.make(sessionID: id)
        defer { F.finish(permit) }
        permit.session.onNeedsCodexAutoCompactionTokenLimit = { 3000 }
        permit.session.resume()
        let permitRequest = try F.requireRunningRequest(permit)
        #expect(F.thresholdValues(permitRequest.arguments) == ["model_auto_compact_token_limit=3000"])
        #expect(permitRequest.arguments.contains("--no-daemon"))

        let f = try F.make(sessionID: id)
        defer { F.finish(f) }
        F.enableLaunchInputs(f.session)
        var value: Int64? = cleared ? 3000 : nil
        var reads = 0
        f.session.onNeedsCodexAutoCompactionTokenLimit = { reads += 1; return value }
        f.session.resume()
        _ = try F.requireRunningRequest(f)
        if cleared {
            f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
            try #require(f.session.state == .exited(rawWaitStatus: 0))
            value = nil
            f.session.restart()
        }
        let request = try F.requireRunningRequest(f, count: cleared ? 2 : 1)
        try F.requireLaunchInputs(f, request: request, attempt: cleared ? 2 : 1)
        #expect(reads == (cleared ? 2 : 1))
        #expect(F.thresholdValues(request.arguments).isEmpty)
        #expect(!request.arguments.contains("--no-daemon"))
        try F.expectResume(request.arguments, sessionID: id)
    }

    /// R15, Claude and shell. Moving the Codex read outside its CLI guard in
    /// PaneSession.attemptSpawn calls this throwing callback and refuses a
    /// legitimate other-CLI launch. The matching Codex permit proves calls
    /// are observable and prevents a pre-feature green omission from hiding.
    @Test(arguments: [CLIKind.claude, CLIKind.shell])
    func otherCLIsNeverReadOrReceiveCodexSetting(cli: CLIKind) throws {
        let id = try F.sessionID()
        let f = try F.make(cli: cli, sessionID: cli == .shell ? nil : id)
        defer { F.finish(f) }
        var otherReads = 0
        f.session.onNeedsCodexAutoCompactionTokenLimit = {
            otherReads += 1
            throw CodexAutoCompactionError.persistenceFailed
        }
        if cli == .shell { F.layOut(f.session) } else { f.session.resume() }
        let request = try F.requireRunningRequest(f)
        #expect(otherReads == 0)
        #expect(request.arguments == (cli == .shell ? ["-l"] : ["--resume", id.uuidString]))
        #expect(F.thresholdValues(request.arguments).isEmpty)
        #expect(!request.arguments.contains("--no-daemon"))

        let codex = try F.make(sessionID: id)
        defer { F.finish(codex) }
        var codexReads = 0
        codex.session.onNeedsCodexAutoCompactionTokenLimit = { codexReads += 1; return 3000 }
        codex.session.resume()
        let codexRequest = try F.requireRunningRequest(codex)
        #expect(codexReads == 1)
        try F.expectOverride(codexRequest.arguments, decimal: "3000")
    }

    /// R16, ordinary Resume and failed Start Fresh followed by Restart.
    /// Swallowing the callback error in PaneSession.attemptSpawn starts a
    /// child; reading after the fresh clear loses this UUID; omitting the
    /// wantsFreshSession reset makes the later ordinary retry go fresh.
    @Test(arguments: [false, true])
    func readFailurePreservesConversationAndRefusesSpawn(startFresh: Bool) throws {
        let id = try F.sessionID()
        let permit = try F.make(sessionID: id)
        defer { F.finish(permit) }
        permit.session.onNeedsCodexAutoCompactionTokenLimit = { 3000 }
        permit.session.resume()
        try F.expectResume(try F.requireRunningRequest(permit).arguments, sessionID: id)

        let f = try F.make(sessionID: id, initialState: startFresh ? .resumeFailed(sessionID: id, rawWaitStatus: 256) : .dormant)
        defer { F.finish(f) }
        var reads = 0
        var shouldFail = true
        var minted: [UUID] = []
        f.session.onSessionIDMinted = { _, id in minted.append(id) }
        f.session.onNeedsCodexAutoCompactionTokenLimit = {
            reads += 1
            if shouldFail { throw CodexAutoCompactionError.persistenceFailed }
            return 3000
        }
        if startFresh { f.session.startFreshSession() } else { f.session.resume() }
        #expect(reads == 1)
        #expect(f.port.startedRequests.isEmpty)
        #expect(f.session.claudeSessionID == id)
        #expect(minted.isEmpty)
        let reason: String?
        if case .preflightFailed(let text) = f.session.state { reason = text } else { reason = nil }
        let visibleReason = try #require(reason, "a failed settings read must be visible as preflightFailed")
        #expect(visibleReason.localizedCaseInsensitiveContains("compaction"))
        #expect(visibleReason.localizedCaseInsensitiveContains("restart"))

        shouldFail = false
        f.session.restart()
        let retry = try F.requireRunningRequest(f)
        #expect(reads == 2)
        #expect(f.session.claudeSessionID == id)
        #expect(minted.isEmpty)
        try F.expectResume(retry.arguments, sessionID: id)
        try F.expectOverride(retry.arguments, decimal: "3000")
    }

    /// R17. Omitting v15 fails the explicit prerequisite assertion. Once
    /// migrated, omitting the shared PaneWorkspace.wire read callback or
    /// using the placeholder in-memory store loses the real saved value.
    /// Auto-resuming inside restorePanes or its geometry path starts early.
    @Test func restoreWaitsForResumeAndReadsCurrentOverride() async throws {
        let restored = try await F.makeRestored()
        let workspace = restored.workspace
        let id = try F.sessionID()
        let f = restored.spawn
        let session = f.session
        let port = f.port
        defer { F.finish(f) }
        #expect(session.state == .dormant)
        #expect(port.startedRequests.isEmpty)
        #expect(session.claudeSessionID == id)
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [restored.workstreamID])
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 900, height: 700))
        F.layOut(session)
        #expect(session.state == .dormant)
        #expect(port.startedRequests.isEmpty)

        session.resume()
        let request = try F.requireRunningRequest(f)
        #expect(session.claudeSessionID == id)
        try F.expectResume(request.arguments, sessionID: id)
        try F.expectOverride(request.arguments, decimal: "3000")
    }

    /// R18. Capturing the first value in PaneWorkspace.wire rather than
    /// reading the store on each attempt makes the second exact value 3000.
    /// Two real requests and a delivered natural exit prove the retry path.
    /// The real v15 prerequisite is the checkpoint's initial expected red.
    @Test func eachAttemptReadsLiveOverride() async throws {
        let restored = try await F.makeRestored()
        let id = try F.sessionID()
        let f = restored.spawn
        defer { F.finish(f) }
        // Keep the production wire callback intact: replacing it with a
        // scripted closure would hide a stale capture inside that callback.
        f.session.resume()
        let first = try F.requireRunningRequest(f)
        #expect(F.thresholdValues(first.arguments) == ["model_auto_compact_token_limit=3000"])
        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        try restored.settings.setOverride(paneID: restored.record.id, tokenLimit: 95000,
                                          expectedTokenLimit: 3000, expectedSessionID: id)
        try #require(try await CodexAutoCompactionFixture.query(restored.url,
            "SELECT tokenLimit FROM paneCodexAutoCompaction WHERE paneId='\(restored.record.id.rawValue.uuidString.lowercased())';") == "95000")
        f.session.restart()
        let second = try F.requireRunningRequest(f, count: 2)
        try F.expectOverride(second.arguments, decimal: "95000")
        try F.expectResume(second.arguments, sessionID: id)
        #expect(f.session.claudeSessionID == id)
    }

    /// SPROV-2. In PaneWorkspace.wire(_:), replacing `return try
    /// self.codexAutoCompactionStore.readOverride(paneID: paneID)` with
    /// `return try? self.codexAutoCompactionStore.readOverride(paneID: paneID)`,
    /// retaining the lost-workspace guard, starts a second child instead of
    /// visibly refusing Restart after the real settings table disappears.
    @Test func realOwnerMissingSettingsTableRefusesRestart() async throws {
        let restored = try await F.makeRestored()
        let id = try F.sessionID()
        let f = restored.spawn
        defer {
            F.finish(f)
            withExtendedLifetime(restored.workspace) {}
        }

        // Preserve the real workspace read callback and prove its durable
        // value reaches a running child before damaging only this fixture DB.
        f.session.resume()
        let first = try F.requireRunningRequest(f)
        try #require(F.thresholdValues(first.arguments) == ["model_auto_compact_token_limit=3000"])
        try #require(Array(first.arguments.suffix(5)) == [
            "--no-daemon", "-c", "model_auto_compact_token_limit=3000", "resume", id.uuidString
        ])
        try #require(f.session.claudeSessionID == id)
        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        try #require(!f.port.isRunning)

        try await CodexAutoCompactionFixture.execute(restored.url, "DROP TABLE paneCodexAutoCompaction;")
        try #require(try await CodexAutoCompactionFixture.query(restored.url,
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='paneCodexAutoCompaction';") == "0")
        try #require(try await CodexAutoCompactionFixture.query(restored.url,
            "SELECT claudeSessionId FROM pane WHERE id='\(restored.record.id.rawValue.uuidString.lowercased())';") == id.uuidString.lowercased())

        f.session.restart()

        #expect(f.session.claudeSessionID == id)
        #expect(!f.port.isRunning)
        #expect(f.port.startedRequests.count == 1)
        let reason: String?
        if case .preflightFailed(let text) = f.session.state { reason = text } else { reason = nil }
        let visibleReason = try #require(reason, "a real settings read failure must visibly refuse Restart")
        #expect(visibleReason.localizedCaseInsensitiveContains("auto-compaction"))
    }

    /// R19. Formatting through Double, quoting the integer, or adding more
    /// configuration in PaneSession.attemptSpawn fails the exact decimal and
    /// byte delta. Independent arithmetic: 12 (--no-daemon plus NUL), 3
    /// (-c plus NUL), and 51 (30-byte key, '=', 19 digits, NUL) total 66.
    @Test func maximumValueIsIntegerAndBounded() throws {
        let id = try F.sessionID()
        let f = try F.make(sessionID: id)
        defer { F.finish(f) }
        F.enableLaunchInputs(f.session)
        var value: Int64? = nil
        var reads = 0
        f.session.onNeedsCodexAutoCompactionTokenLimit = { reads += 1; return value }
        f.session.resume()
        let baseline = try F.requireRunningRequest(f)
        try F.requireLaunchInputs(f, request: baseline)
        try #require(F.thresholdValues(baseline.arguments).isEmpty)
        try #require(!baseline.arguments.contains("--no-daemon"))
        f.port.simulateTermination(generation: f.session.generation, rawWaitStatus: 0)
        try #require(f.session.state == .exited(rawWaitStatus: 0))
        value = Int64.max
        f.session.restart()
        let maximum = try F.requireRunningRequest(f, count: 2)
        try F.requireLaunchInputs(f, request: maximum, attempt: 2)
        #expect(reads == 2)
        #expect(F.thresholdValues(maximum.arguments) == ["model_auto_compact_token_limit=9223372036854775807"])
        let baselineBytes = baseline.arguments.reduce(0) { $0 + $1.utf8.count + 1 }
        let maximumBytes = maximum.arguments.reduce(0) { $0 + $1.utf8.count + 1 }
        #expect(maximumBytes - baselineBytes == 66)
        // Attempt 1 and 2 paths have equal UTF-8 lengths; normalization also
        // proves every non-feature argv element, including hook commands,
        // is retained byte for byte apart from that expected path change.
        let firstDirectory = HookConfigWriter.attemptDirectory(paneID: f.session.id, attempt: 1).path
        let secondDirectory = HookConfigWriter.attemptDirectory(paneID: f.session.id, attempt: 2).path
        try #require(firstDirectory.utf8.count == secondDirectory.utf8.count)
        let withoutOverride = maximum.arguments.filter {
            $0 != "--no-daemon" && !$0.hasPrefix("model_auto_compact_token_limit=")
        }
        // Remove the one -c immediately paired with the threshold, without
        // erasing the unrelated hook/MCP -c elements whose survival matters.
        let thresholdIndex = maximum.arguments.firstIndex(of: "model_auto_compact_token_limit=9223372036854775807")
        let stripped = maximum.arguments.enumerated().compactMap { index, arg -> String? in
            if arg == "--no-daemon" || arg.hasPrefix("model_auto_compact_token_limit=") { return nil }
            if let thresholdIndex, index == thresholdIndex - 1 { return nil }
            return arg.replacingOccurrences(of: secondDirectory, with: "<attempt>")
        }
        #expect(withoutOverride.count == baseline.arguments.count + 1)
        #expect(stripped == baseline.arguments.map { $0.replacingOccurrences(of: firstDirectory, with: "<attempt>") })
        try F.expectOverride(maximum.arguments, decimal: "9223372036854775807")
        try F.expectResume(maximum.arguments, sessionID: id)
    }
}
