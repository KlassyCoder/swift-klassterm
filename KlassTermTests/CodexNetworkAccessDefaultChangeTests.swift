import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

/// B4b: Corey's decision D4, "pick up the new setting at their next start".
/// Changing the global Codex network access default never signals, restarts
/// or changes any pane; a pane set to Default reads the global live at its
/// next spawn; Settings counts the running Codex panes still on the previous
/// value. Every global change goes through the production Settings model
/// (`workspace.codexNetworkAccessSettings.setDefault`), never by poking the
/// recording store, so each spawn reaches the new value only through the
/// store write and the per-spawn wire read. Expected argv elements and
/// counts are literals written here (the counts with their arithmetic),
/// never read from production. Row N34a (coordinator-added) pins that
/// Settings evaluates read-only live.
@MainActor
@Suite("Codex network access: global default change (B4b)")
struct CodexNetworkAccessDefaultChangeTests {
    private typealias F = CodexNetworkAccessWorkspaceFixture

    private static func launch(_ mode: CodexNetworkAccessMode, followed: Bool) -> CodexNetworkAccessLaunch? {
        CodexNetworkAccessLaunch(mode: mode, followedDefault: followed)
    }

    /// A snapshot of every pane's observable lifecycle, for "unchanged"
    /// comparisons. Ports are read per pane, never through `f.port` alone.
    @MainActor
    private struct PaneSnapshot {
        let state: PaneSessionState
        let generation: Int
        let sessionID: UUID?
        let signals: Int
        let starts: Int

        func matches(_ other: PaneSnapshot) -> Bool {
            state == other.state && generation == other.generation && sessionID == other.sessionID
                && signals == other.signals && starts == other.starts
        }
    }

    private static func unchanged(_ before: [PaneSnapshot], _ after: [PaneSnapshot]) -> Bool {
        before.count == after.count && zip(before, after).allSatisfy { $0.matches($1) }
    }

    private static func snapshot(_ f: F.Workspace, _ sessions: [PaneSession]) throws -> [PaneSnapshot] {
        try sessions.map { session in
            let port = try f.fakePort(session)
            return PaneSnapshot(state: session.state, generation: session.generation,
                                sessionID: session.claudeSessionID,
                                signals: port.signals.count, starts: port.startedRequests.count)
        }
    }

    private static func totalSignals(_ f: F.Workspace, _ sessions: [PaneSession]) throws -> Int {
        try sessions.reduce(0) { total, session in total + (try f.fakePort(session)).signals.count }
    }

    /// Restarts a running Codex pane through production and delivers the
    /// child's exit, then waits for the respawn.
    private static func restartRunning(_ f: F.Workspace, _ session: PaneSession) async throws {
        let port = try f.fakePort(session)
        let starts = port.startedRequests.count
        try #require(session.state == .running && port.isRunning, "premise: restart from running")
        session.restart()
        try #require(session.state == .terminating(intent: .restart), "premise: restart signals first")
        try #require(port.signals.last?.signal == SIGTERM)
        port.simulateTermination(generation: session.generation, rawWaitStatus: 0)
        await F.settle { session.state == .running && port.startedRequests.count == starts + 1 }
    }

    /// The Settings write every test makes, checked at the store: the
    /// production model writes through, reports success, and caches.
    private static func changeDefault(_ f: F.Workspace, to mode: CodexNetworkAccessMode) {
        let writes = f.settings.defaultWrites
        let saved = f.workspace.codexNetworkAccessSettings.setDefault(mode)
        #expect(saved)
        #expect(f.settings.defaultWrites == writes + [mode], "Settings writes the global through the store")
        #expect(f.settings.defaultValue == .valid(mode))
        #expect(f.workspace.codexNetworkAccessSettings.currentDefault == mode)
        #expect(f.workspace.codexNetworkAccessSettings.lastError == nil)
    }

    // MARK: - N34 no signal, no restart, count shown

    /// N34, SP8, D4. Two running Default Codex panes launched under Use
    /// Codex Settings, one running On pane, one running Claude pane; the
    /// global changes to On. Fails if CodexNetworkAccessSettings.setDefault
    /// (or anything it calls) signals, restarts, resumes or otherwise changes
    /// any pane (for example a loop over panes calling `restart()`), or if
    /// codexPanesUsingPreviousNetworkDefault counts panes that are explicit,
    /// non-Codex, or already on the current value, or does not count the
    /// Default panes launched under the previous value. The closing
    /// `restart()` on a Default pane is the positive: these panes were live
    /// and a restart would have signalled them.
    @Test func changingTheGlobalSignalsNothingAndCountsThePreviousDefaultPanes() async throws {
        let f = try F.make(extraCodexPanes: 1)
        defer { f.finish() }
        let onPane = try #require(f.extras.first)
        f.settings.values[onPane.id] = .on
        try f.start(f.b)
        try f.start(onPane)
        let claudePort = try f.fakePort(f.claude)
        try #require(f.claude.state == .dormant)
        f.claude.resume()
        try #require(f.claude.state == .running && claudePort.isRunning, "premise: the Claude pane is running")
        let all = [f.a, f.b, onPane, f.claude]
        let aID = try #require(f.a.claudeSessionID)
        let bID = try #require(f.b.claudeSessionID)
        let onID = try #require(onPane.claudeSessionID)
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: nil, resumeID: aID)
        _ = try F.codexRequest(f.b, port: try f.fakePort(f.b), count: 1, network: nil, resumeID: bID)
        _ = try F.codexRequest(onPane, port: try f.fakePort(onPane), count: 1, network: "true", resumeID: onID)
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.codexSettings, followed: true))
        #expect(f.b.launchedCodexNetworkAccess == Self.launch(.codexSettings, followed: true))
        #expect(onPane.launchedCodexNetworkAccess == Self.launch(.on, followed: false))
        #expect(f.workspace.codexNetworkAccessSettings.currentDefault == .codexSettings,
                "the global starts at Use Codex Settings")
        // Before: a and b launched Use Codex Settings, the current value; the
        // On pane is explicit; Claude is not Codex. 0 + 0 + 0 + 0 = 0.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 0)
        let before = try Self.snapshot(f, all)
        let signalsBefore = try Self.totalSignals(f, all)
        try #require(signalsBefore == 0, "premise: nothing has been signalled yet")

        Self.changeDefault(f, to: .on)

        #expect(try Self.totalSignals(f, all) == 0, "a global change signals no pane")
        let after = try Self.snapshot(f, all)
        #expect(after.count == 4)
        #expect(Self.unchanged(before, after), "every state, generation, ID and start count is unchanged")
        #expect(f.settings.writes.isEmpty && f.settings.replacements.isEmpty, "no pane value is written")
        // After: a (Use Codex Settings, followed) 1 + b (same) 1 + On pane
        // (explicit, never counted) 0 + Claude (not Codex) 0 = 2.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 2)

        f.a.restart()
        #expect(f.port.signals.map(\.signal) == [SIGTERM], "positive: a restart does signal the running Default pane")
        #expect(f.a.state == .terminating(intent: .restart))
    }

    /// Amendment 1 row A10 (finding 2, E5), SP17. Two running Default Codex
    /// panes launched under Use Codex Settings and one running On pane; the
    /// stored global becomes On and Settings reloads. Fails if
    /// PaneWorkspace.codexPanesUsingPreviousNetworkDefault() counts while the
    /// default cannot be read (with the read failing it must show 0, not the
    /// 2 that a kept cache or a nil current default would give), if a
    /// recovered read does not count again, or if the guard is widened to
    /// "zero whenever the current default is nil" (an invalid but readable
    /// global must keep counting every running Default pane, 2). Reloads
    /// never signal any pane.
    @Test func unreadableDefaultCountsNoRunningPanes() throws {
        let f = try F.make(extraCodexPanes: 1)
        defer { f.finish() }
        let onPane = try #require(f.extras.first)
        f.settings.values[onPane.id] = .on
        try f.start(f.b)
        try f.start(onPane)
        let all = [f.a, f.b, onPane]
        try #require(f.a.launchedCodexNetworkAccess == Self.launch(.codexSettings, followed: true))
        try #require(f.b.launchedCodexNetworkAccess == Self.launch(.codexSettings, followed: true))
        try #require(onPane.launchedCodexNetworkAccess == Self.launch(.on, followed: false))
        let settings = f.workspace.codexNetworkAccessSettings

        f.settings.defaultValue = .valid(.on)
        settings.reload()
        try #require(settings.currentDefault == .on, "fixture premise: the reload read On")
        // a (Use Codex Settings, followed) 1 + b (same) 1 + On pane (explicit) 0 = 2.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 2)

        f.settings.defaultReadFailure = .persistenceFailed
        settings.reload()
        // The default is unread, so no pane is known to differ from it: 0.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 0, "an unreadable default counts no running pane")

        f.settings.defaultReadFailure = nil
        settings.reload()
        try #require(settings.currentDefault == .on, "fixture premise: the recovered reload read On")
        // Same arithmetic as before the failure: 1 + 1 + 0 = 2.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 2)

        f.settings.defaultValue = .invalid(storedLiteral: "'1x'")
        settings.reload()
        try #require(settings.currentDefault == nil && settings.storedDefaultIsInvalid,
                     "fixture premise: the reload read an invalid global")
        // An invalid global still counts each running Default pane (plan Step
        // 4, E5): 1 + 1 + 0 = 2.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 2)
        #expect(try Self.totalSignals(f, all) == 0, "reloading the default signals no pane")
    }

    // MARK: - N35 next spawn after the change

    /// N35, SP9. A Default pane idle before its first layout, then laid out
    /// after the global changes to On. Fails if the first spawn does not read
    /// the global live (a resolution cached at pane creation, or the spawn
    /// read not wired), or if launchedCodexNetworkAccess is not recorded at
    /// the start, or if the count includes a pane already on the current
    /// value.
    @Test func firstSpawnAfterTheChangeCarriesTheNewGlobal() throws {
        let f = try F.make(running: false, geometry: false)
        defer { f.finish() }
        let fresh = f.workspace.openPane(projectID: nil, folderPath: f.a.identity.folderPath,
            displayName: "Fresh", workstreamID: f.workstream, cli: .codex, select: false)
        let port = try f.fakePort(fresh)
        try #require(fresh.state == .idle && port.startedRequests.isEmpty && fresh.claudeSessionID == nil,
                     "premise: the new pane has not had its first layout")
        try #require(f.settings.current(fresh.id) == .useDefault, "premise: the new pane is Default")

        Self.changeDefault(f, to: .on)
        #expect(port.startedRequests.isEmpty && port.signals.isEmpty, "the change does not start the idle pane")

        f.workspace.contentSizeDidChange(windowID: f.window, size: CGSize(width: 1200, height: 720))
        _ = try F.codexRequest(fresh, port: port, count: 1, network: "true", resumeID: nil)
        #expect(fresh.launchedCodexNetworkAccess == Self.launch(.on, followed: true))
        // The only running Codex pane launched On, the current value: 0.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 0)
    }

    /// N35, SP9. A Default pane that exited after launching under Use Codex
    /// Settings; the global changes to On; Restart. Fails if the synchronous
    /// respawn reuses the launch-time value instead of reading the global,
    /// drops the resume ID, or if the count includes a pane that is not
    /// running.
    @Test func exitedDefaultPaneRestartedAfterTheChangeCarriesTheNewGlobal() throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: nil, resumeID: id)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        try #require(f.a.state == .exited(rawWaitStatus: 0), "premise: the pane exited")

        Self.changeDefault(f, to: .on)
        #expect(f.a.state == .exited(rawWaitStatus: 0) && f.port.startedRequests.count == 1,
                "the change does not restart the exited pane")
        // a is exited, not running; b is dormant; Claude is not Codex: 0.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 0)

        f.a.restart()
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: id)
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.on, followed: true))
    }

    // MARK: - N36 restart, resume, Start Fresh after the change

    /// N36, SP9. Two running Default panes and one running Off pane; the
    /// global changes to On; each pane is restarted. Fails if the respawn
    /// caches the first resolution on the session, drops `resume <same id>`,
    /// lets the global override an explicit Off pane, or if the count does
    /// not fall as each Default pane picks up the new value.
    @Test func restartedPanesPickUpTheNewGlobalAndTheCountFalls() async throws {
        let f = try F.make(extraCodexPanes: 1)
        defer { f.finish() }
        let offPane = try #require(f.extras.first)
        f.settings.values[offPane.id] = .off
        try f.start(f.b)
        try f.start(offPane)
        let bPort = try f.fakePort(f.b)
        let offPort = try f.fakePort(offPane)
        let aID = try #require(f.a.claudeSessionID)
        let bID = try #require(f.b.claudeSessionID)
        let offID = try #require(offPane.claudeSessionID)
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: nil, resumeID: aID)
        _ = try F.codexRequest(f.b, port: bPort, count: 1, network: nil, resumeID: bID)
        _ = try F.codexRequest(offPane, port: offPort, count: 1, network: "false", resumeID: offID)

        Self.changeDefault(f, to: .on)
        // a 1 + b 1 (Default, launched Use Codex Settings) + Off pane 0 = 2.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 2)

        try await Self.restartRunning(f, f.a)
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: aID)
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.on, followed: true))
        // a now launched On (current) 0 + b 1 + Off pane 0 = 1.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 1)

        try await Self.restartRunning(f, f.b)
        _ = try F.codexRequest(f.b, port: bPort, count: 2, network: "true", resumeID: bID)
        // a 0 + b 0 + Off pane 0 = 0.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 0)

        try await Self.restartRunning(f, offPane)
        _ = try F.codexRequest(offPane, port: offPort, count: 2, network: "false", resumeID: offID)
        #expect(offPane.launchedCodexNetworkAccess == Self.launch(.off, followed: false))
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 0)
    }

    /// N36, SP9. A dormant Default pane after the global changes to On,
    /// started by Resume or by Start Fresh (the only path that changes a
    /// Codex pane's conversation ID, per batch 4a). Fails if Resume or the
    /// fresh launch does not read the global live, if the fresh launch
    /// resumes the old ID, or if the global's read happens after the fresh
    /// clear in a way that drops the pair.
    @Test(arguments: ["resume", "startFresh"])
    func dormantDefaultPaneStartedAfterTheChangeCarriesTheNewGlobal(arm: String) throws {
        let f = try F.make(running: false)
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        try #require(f.a.state == .dormant && f.port.startedRequests.isEmpty, "premise: the pane is dormant")

        Self.changeDefault(f, to: .on)
        #expect(f.a.state == .dormant && f.port.startedRequests.isEmpty, "the change does not resume the pane")

        if arm == "resume" {
            f.a.resume()
            _ = try F.codexRequest(f.a, port: f.port, count: 1, network: "true", resumeID: id)
            #expect(f.a.claudeSessionID == id)
        } else {
            try #require(arm == "startFresh", "fixture: unknown N36 arm \(arm)")
            f.a.startFreshSession()
            try #require(f.a.claudeSessionID == nil, "premise: a Codex Start Fresh clears the conversation ID")
            let request = try F.codexRequest(f.a, port: f.port, count: 1, network: "true", resumeID: nil)
            #expect(!request.arguments.contains(id.uuidString))
        }
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.on, followed: true))
    }

    // MARK: - N37 change in the restart gap

    /// N37, SP9 (fixture derivation "global change in the restart gap"). A
    /// save of Default on a running Default pane signals it; the global
    /// changes to On before the child exits. Fails if the respawn uses a
    /// value resolved before the SIGTERM (cached at the apply, or at the
    /// first launch), or if the Settings change sends a second signal.
    @Test func globalChangedBetweenSaveSignalAndRespawnIsRead() async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: nil, resumeID: id)
        let target = try f.capture()
        try #require(target.originalSetting == .useDefault)

        try f.requireApply(target, setting: .useDefault, outcome: .restarted)
        try #require(f.a.state == .terminating(intent: .restart) && f.port.signals.map(\.signal) == [SIGTERM],
                     "premise: the save signalled once and the respawn is pending")
        try #require(f.settings.writes.count == 1 && f.port.startedRequests.count == 1)

        Self.changeDefault(f, to: .on)
        #expect(f.port.signals.map(\.signal) == [SIGTERM], "the Settings change adds no signal")
        #expect(f.a.state == .terminating(intent: .restart))

        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running && f.port.startedRequests.count == 2 }
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: id)
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.on, followed: true))
    }

    // MARK: - N38 back to Use Codex Settings

    /// N38, SP1, SP9. The global goes to On (the next spawn carries the
    /// pair), then back to Use Codex Settings. Fails if the second respawn
    /// keeps the On pair, emits `=false` or a bare `--no-daemon` for Use
    /// Codex Settings, or does not record the new launch; or if the count
    /// treats a pane launched under the current Use Codex Settings as stale.
    @Test func globalSetBackToCodexSettingsDropsThePair() async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: nil, resumeID: id)

        Self.changeDefault(f, to: .on)
        try await Self.restartRunning(f, f.a)
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: id)

        Self.changeDefault(f, to: .codexSettings)
        // a launched On, the current value is Use Codex Settings: 1.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 1)
        try await Self.restartRunning(f, f.a)
        _ = try F.codexRequest(f.a, port: f.port, count: 3, network: nil, resumeID: id)
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.codexSettings, followed: true))
        #expect(f.settings.defaultWrites == [.on, .codexSettings])
        // a launched Use Codex Settings, the current value: 0.
        #expect(f.workspace.codexPanesUsingPreviousNetworkDefault() == 0)
    }

    // MARK: - N34a read-only evaluated live

    /// N34a (coordinator-added). The workstream registry fails closed after
    /// the Settings model was built. Fails if CodexNetworkAccessSettings
    /// captures read-only at construction (a stored `Bool`), checks only
    /// `database.isReadOnly`, or PaneWorkspace passes a closure that omits
    /// `workstreams.isReadOnly`: the second `setDefault` would then write
    /// while the per-pane editors refuse. The first `setDefault`, made while
    /// the registry is writable, is the permit that the same call writes.
    @Test func settingsRefusesOnceTheRegistryBecomesReadOnly() throws {
        let f = try F.make(running: false)
        defer { f.finish() }
        let settings = f.workspace.codexNetworkAccessSettings
        try #require(!f.workspace.database.isReadOnly && !f.workspace.workstreams.isReadOnly,
                     "premise: both start writable")
        #expect(!settings.isReadOnly)

        Self.changeDefault(f, to: .on)

        f.owners.nextLoadAllError = CodexNetworkAccessError.persistenceFailed
        f.workspace.workstreams.load()
        try #require(f.workspace.workstreams.isReadOnly, "premise: the registry failed closed after construction")
        try #require(!f.workspace.database.isReadOnly, "premise: the registry is the only read-only source")
        #expect(settings.isReadOnly)

        let saved = settings.setDefault(.off)

        #expect(!saved)
        #expect(settings.lastError == .readOnly)
        #expect(f.settings.defaultWriteAttempts == [.on], "the refused call never reaches the store")
        #expect(f.settings.defaultValue == .valid(.on))
        #expect(settings.currentDefault == .on)
    }
}
