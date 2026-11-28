import Foundation
import GRDB
import Testing
@testable import Flightdeck

@MainActor
@Suite("Weekly usage prompt workspace wiring")
struct WeeklyUsagePromptWorkspaceTests {
    private typealias F = WeeklyUsagePipelineFixture

    /// Finding 2. Mutant: remove UUID().uuidString from the provenance
    /// discriminator in UsageMonitor.publishClaudeWeek. A's same-token return
    /// after 64 weekly siblings would falsely reuse its old ordering proof.
    /// Literal discriminators: 99 -> 96 at the identical reset keeps cycle 0,
    /// baseline 99 and the original UUID; the later proven 95 permits cycle 1
    /// exactly once (100 - 95 = the saved threshold 5).
    @Test func evictedWeeklySourceRequiresNewOrderingProofBeforeAnotherCycle() async throws {
        let f = try await F.make()
        defer { f.stop() }
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: f.session.id, attempt: 1)
        try #require(f.workspace.attention.authorizedLivePane(token: token, at: f.clock.current)?.id == f.session.id)
        let saved = try saveThroughWorkspace(f)
        let deadline = f.weeklyResetAt
        let initialAt = f.clock.current
        try f.post(week: 99, weeklyReset: deadline, token: token)
        let original = try #require(try f.rows().first)
        let baseline = try #require(f.workspace.usageMonitor.weeklyEvidence(for: f.source))
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(baseline.usedPercent == 99 && baseline.observedAt == initialAt && baseline.resetsAt == deadline)
        try #require(baseline.provenanceID != nil && baseline.after == nil)
        try #require(admitted.lastEvidence == baseline && admitted.cycle == 0 && admitted.firedCycle == 0)
        try #require(admitted.boundMessageID == original.id && original.state == .queued && original.expiresAt == deadline)

        // Five-hour-only A posts refresh its footer source history without
        // refreshing weekly history. 64 newer sibling keys then evict A only
        // from the independent weekly table. Same 99/deadline siblings inherit
        // the old snapshot date and cannot advance the weekly baseline.
        for ordinal in 0..<64 {
            f.clock.current = f.clock.current.addingTimeInterval(1)
            try f.post(week: nil, five: 20, token: token)
            f.clock.current = f.clock.current.addingTimeInterval(1)
            let body = try JSONSerialization.data(withJSONObject: [
                "session_id": "weekly-eviction-sibling-\(ordinal)",
                "rate_limits": ["seven_day": ["used_percentage": 99.0,
                    "resets_at": deadline.timeIntervalSince1970]]
            ])
            f.workspace.attention.routeStatusLine(token: token, body: body, at: f.clock.current)
        }
        try #require(f.workspace.usageMonitor.weeklyEvidence(for: f.source) == baseline)
        try #require(try f.world.store.loadWeeklyUsagePromptTriggers() == [admitted])
        try #require(try f.rows().map(\.id) == [original.id])

        f.clock.current = f.clock.current.addingTimeInterval(1)
        let ambiguousAt = f.clock.current
        try f.post(week: 96, weeklyReset: deadline, token: token)
        // The separate footer still recognizes A and accepts its lower value;
        // weekly history must independently refuse the now-unproven receipt.
        guard case .reading(let footer)? = f.workspace.usageMonitor.claude[nil] else {
            Issue.record("authenticated churn must retain the real Claude footer reading")
            throw CancellationError()
        }
        try #require(footer.windows.contains { $0.kind == .week && $0.usedPercent == 96 && $0.resetsAt == deadline })
        #expect(f.workspace.usageMonitor.weeklyEvidence(for: f.source) == baseline)
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [admitted])
        #expect(try f.disk(original.id) == original && f.center.record(original.id) == original)
        #expect(try f.rows().map(\.id) == [original.id])

        // A changed second weekly post now proves it is newer than baseline:
        // after = ambiguousAt = initialAt + 129, exceeding the 10-second bound.
        f.clock.current = f.clock.current.addingTimeInterval(20)
        try f.post(week: 95, weeklyReset: deadline, token: token)
        let proven = try #require(f.workspace.usageMonitor.weeklyEvidence(for: f.source))
        #expect(proven.usedPercent == 95 && proven.resetsAt == deadline && proven.observedAt == f.clock.current)
        #expect(proven.provenanceID != baseline.provenanceID && proven.after == ambiguousAt)
        let current = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        #expect(current.cycle == 1 && current.firedCycle == 1 && current.lastEvidence == proven)
        let nextID = try #require(current.boundMessageID)
        #expect(nextID != original.id)
        let next = try f.disk(nextID)
        #expect(next.state == .queued && next.occurrenceIndex == 1 && next.scheduleID == saved.id)
        #expect(next.expiresAt == deadline && f.center.record(nextID) == next)
        #expect(try f.disk(original.id).state == .dismissed)
        #expect(try f.rows().count == 2)
        f.clock.current = f.clock.current.addingTimeInterval(20)
        try f.post(week: 95, weeklyReset: deadline, token: token)
        f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [current])
        #expect(Set(try f.rows().map(\.id)) == Set([original.id, nextID]))
    }

    private func saveThroughWorkspace(_ f: F) throws -> WeeklyUsagePromptRecord {
        let result = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.session.id, inWindow: f.base.window)
        #expect(result.map(\.source) == .success(f.source), "confirmed public child source must permit the real editor entry")
        let target = try result.get()
        try #require(target.paneID == f.session.id && target.windowID == f.base.window)
        let saved = f.workspace.applyWeeklyUsagePrompt(target, draft: F.draft())
        #expect(saved.map(\.revision) == .success(1), "workspace save must reach the owned store before event assertions")
        return try saved.get()
    }

    private func permit() async throws {
        let f = try await F.make()
        defer { f.stop() }
        try f.post(week: 95)
        let saved = try saveThroughWorkspace(f)
        let message = try #require(try f.rows().first)
        try #require(message.scheduleID == saved.id && message.state == .queued && message.occurrenceIndex == 0)
        try #require(f.center.record(message.id) == message)
    }

    /// E4. Falsifier: use current settings as proof of the confirmed child,
    /// admit from a secure or no-longer-polled root, guess a default launch,
    /// or deny reopening/removing the original consent after source drift.
    @Test(arguments: ["public-confirmed", "secure", "unpolled", "dormant-unconfirmed"])
    func codexRequiresConfirmedPublicCurrentlyPolledSource(shape: String) async throws {
        let f = try await F.make(cli: .codex)
        defer { f.stop() }
        let good = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.session.id, inWindow: f.base.window)
        #expect(good.map(\.source) == .success(f.source))
        let target = try good.get()
        try #require(target.source == f.source)
        let saved = try f.workspace.applyWeeklyUsagePrompt(target, draft: F.draft()).get()
        try #require(try f.world.store.loadWeeklyUsagePromptTriggers().contains(saved))
        if shape == "secure" {
            let variable = try #require(f.workspace.environment.variables.first { $0.name == "CODEX_HOME" })
            _ = try f.workspace.environment.setSecure(id: variable.id, true).get()
            try #require(f.workspace.environment.variables.contains { $0.id == variable.id && $0.isSecure && $0.value == nil })
        } else if shape == "unpolled" {
            try f.driftSource()
            let roots = CodexSessionTails.sessionsRoots(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path, variables: f.workspace.environment.variables)
            try #require(roots.allSatisfy { $0.path != f.tails.root })
            try #require(f.session.codexSessionIndexPath == (f.tails.root as NSString).deletingLastPathComponent + "/session_index.jsonl")
        } else if shape == "dormant-unconfirmed" {
            guard case .terminal(let dormant)? = f.workspace.runtime(id: f.world.codex.id) else { throw CancellationError() }
            try #require(dormant.state == .dormant && dormant.codexSessionIndexPath == nil)
            let ownerWindow = PerWindowWorkspaceFixture.openWindow(f.workspace, hosting: [f.world.codex.workstreamId])
            let result = f.workspace.beginWeeklyUsagePromptEdit(paneID: dormant.id, inWindow: ownerWindow)
            #expect(result.map(\.source) == .success(f.source), "a known public scope may be edited before its child is confirmed")
            let dormantTarget = try result.get()
            _ = try f.workspace.applyWeeklyUsagePrompt(dormantTarget, draft: F.draft()).get()
            f.tails.data = f.codexTail()
            await f.workspace.usageMonitor.refreshCodex()
            try #require(f.workspace.usageMonitor.codex[f.tails.root] != nil)
            #expect(try f.rows(paneID: dormant.id).isEmpty)
            #expect(try PerWindowWorkspaceFixture.port(for: dormant).startedRequests.isEmpty)
            #expect(try f.rows().count == 1, "the same fresh source permits the confirmed live recipient")
            return
        }
        if shape == "public-confirmed" {
            let message = try f.admit(saved)
            #expect(message.recipientPaneID == f.session.id)
        } else {
            let result = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.session.id, inWindow: f.base.window)
            let reopened = try result.get()
            #expect(reopened.source == f.source && reopened.originalVersion == WeeklyUsagePromptFixture.version(saved))
            #expect(reopened.originalDefinition == saved.definition)
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [saved])
            f.tails.data = f.codexTail()
            await f.workspace.usageMonitor.refreshCodex()
            try #require(f.workspace.usageMonitor.codex[f.tails.root] != nil)
            f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
            #expect(try f.rows().isEmpty)
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [saved])
            #expect(try f.base.bytes(f.session).isEmpty && f.runner.requests.isEmpty)
            _ = try f.workspace.removeWeeklyUsagePrompt(reopened).get()
            #expect(try f.world.store.loadWeeklyUsagePromptTriggers().isEmpty)
            let fresh = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.session.id, inWindow: f.base.window)
            if shape == "secure" {
                #expect(fresh.map { _ in true } == .failure(.sourceUnknown))
            } else {
                let currentHome = try #require(f.workspace.environment.variables.first { $0.name == "CODEX_HOME" }?.value)
                let prospectiveSource = UsageSourceKey.codex(sessionsRoot: currentHome + "/sessions")
                try #require(prospectiveSource != f.source)
                let prospective = try fresh.get()
                #expect(prospective.source == prospectiveSource && prospective.originalVersion == nil && prospective.originalDefinition == nil)
                let replacement = try f.workspace.applyWeeklyUsagePrompt(prospective, draft: F.draft()).get()
                #expect(replacement.definition.source == prospectiveSource && replacement.id != saved.id)
                #expect(!f.workspace.weeklyUsagePromptSourceIsCurrent(paneID: f.session.id, source: prospectiveSource))
                let observation = f.center.evaluateWeeklyUsagePrompt(paneID: f.session.id,
                    evidence: f.evidence(source: prospectiveSource), directory: f.workspace,
                    admissionAllowed: true, at: f.clock.current)
                #expect(try observation.get() == nil)
                #expect(try f.rows().isEmpty)
                #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [replacement])
                #expect(try f.base.bytes(f.session).isEmpty && f.runner.requests.isEmpty)
            }
        }
    }

    /// E4 Claude gate. Falsifier: ignore the current secure-setting guard
    /// merely because this running child latched a public/default config dir,
    /// or deny removing that original saved consent.
    @Test func claudeSecureSettingWithdrawsSourceAuthority() async throws {
        try await permit()
        let f = try await F.make()
        defer { f.stop() }
        let (saved, message) = try f.arm()
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(f.session.claudeConfigDir == nil)
        try #require(f.workspace.environment.add(name: "CLAUDE_CONFIG_DIR", value: "/private-weekly-source", isSecure: true, projectID: nil) == nil)
        try #require(f.workspace.environment.isSecure(name: "CLAUDE_CONFIG_DIR", forProject: nil))
        let result = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.session.id, inWindow: f.base.window)
        let reopened = try result.get()
        #expect(reopened.source == f.source && reopened.originalVersion == WeeklyUsagePromptFixture.version(saved))
        #expect(reopened.originalDefinition == saved.definition)
        f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
        #expect(try f.disk(message.id).state == .dismissed)
        #expect(try f.rows().map(\.id) == [message.id])
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers() == [admitted])
        #expect(f.center.automaticWakeReason(paneID: f.session.id, at: f.clock.current) == nil)
        #expect(try f.base.bytes(f.session).isEmpty && f.runner.requests.isEmpty)
        _ = try f.workspace.removeWeeklyUsagePrompt(reopened).get()
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers().isEmpty)
        let fresh = f.workspace.beginWeeklyUsagePromptEdit(paneID: f.session.id, inWindow: f.base.window)
        #expect(fresh.map { _ in true } == .failure(.sourceUnknown))
        #expect(try f.disk(message.id).state == .dismissed)
    }

    /// W1. Falsifier: turn trigger loading into a resume/spawn, or omit
    /// trigger restoration from the MessageCenter load path.
    @Test func restoredConsentKeepsDormantPaneDormant() async throws {
        let f = try await F.make()
        defer { f.stop() }
        let saved = try f.saved(paneID: f.world.claude.id)
        let restored = try PaneWorkspace(registryStore: StubProjectRegistryStore(), workstreamStore: f.world.panes,
            portFactory: { FakeChildProcessPort() }, locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(), spawnPermittedOverride: true,
            quitDrainDuration: 0, windowStore: FakeWindowStore(), apiChatStore: FakeAPIChatStore(),
            attentionNotifier: FakeAttentionNotifier(), peerMessageStore: f.world.store)
        defer { restored.attention.stop(); restored.usageMonitor.stop() }
        restored.promptScheduleNowForTesting = { f.clock.read() }
        restored.loadPersistedState()
        try #require(restored.messages.usagePromptPaneIDs(for: f.source).contains(saved.paneID), "load must restore the saved trigger rather than skip weekly work")
        guard case .terminal(let pane)? = restored.runtime(id: saved.paneID) else { throw CancellationError() }
        try #require(pane.state == .dormant)
        restored.reconcileWeeklyUsagePrompt(paneID: pane.id)
        #expect(pane.state == .dormant)
        #expect(try PerWindowWorkspaceFixture.port(for: pane).startedRequests.isEmpty)
        #expect(try f.rows(paneID: pane.id).isEmpty)
        try await permit()
    }

    /// W1R. Falsifier: use live readiness or missing confirmed launch metadata
    /// as revocation during restore, losing the already committed queued UUID.
    @Test(arguments: ["claude-default", "claude-public", "codex-public"])
    func committedQueueSurvivesDormantRestoreAndExplicitResume(scope: String) async throws {
        let environment = FakeEnvironmentVariableStore()
        let configDir = scope == "claude-public" ? PerWindowWorkspaceFixture.makeTempDirectory() : nil
        let f = try await F.make(cli: scope == "codex-public" ? .codex : .claude,
            environmentStore: environment, claudeConfigDir: configDir)
        defer { f.stop() }
        f.clock.current = Date(timeIntervalSince1970: floor(f.clock.current.timeIntervalSince1970))
        let (saved, message) = try f.arm()
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(admitted.cycle == 0 && admitted.firedCycle == 0 && admitted.boundMessageID == message.id)
        try #require(try f.rows().map(\.id) == [message.id] && f.disk(message.id).state == .queued)
        let reason = PeerWakeReason.scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: saved.revision)
        try #require(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        f.stop()

        let database = try FlightdeckDatabase.open(fileURL: f.world.url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)
        let store = GRDBPeerMessageStore(queue: database.queue)
        let monitor = UsageMonitor(codexReader: nil, installedKinds: { [.claude, .codex] }, pollingPermitted: false)
        let restored = try PaneWorkspace(registryStore: StubProjectRegistryStore(),
            workstreamStore: GRDBWorkstreamStore(queue: database.queue),
            portFactory: { FakeChildProcessPort() }, locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: PerWindowWorkspaceFixture.makeDerivedDataRootOverride(), spawnPermittedOverride: true,
            quitDrainDuration: 0, windowStore: FakeWindowStore(), environmentStore: environment,
            secureValueStore: InMemorySecureValueStore(), apiChatStore: FakeAPIChatStore(),
            attentionNotifier: FakeAttentionNotifier(), peerMessageStore: store, usageMonitor: monitor)
        defer {
            for wake in restored.scheduledAutoDelivers.values { wake.task.cancel() }
            for pending in restored.pendingReleaseReturns.values { pending.task.cancel() }
            restored.attention.stop(); restored.usageMonitor.stop()
            for session in restored.panes {
                session.close()
                if let port = session.port as? FakeChildProcessPort, port.isRunning {
                    port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                }
            }
        }
        restored.promptScheduleNowForTesting = { f.clock.read() }
        restored.attention.now = { f.clock.read() }
        restored.loadPersistedState()
        guard case .terminal(let pane)? = restored.runtime(id: saved.paneID) else { throw CancellationError() }
        try #require(pane.id == f.session.id && pane.state == .dormant)
        try #require(pane.claudeConfigDir == nil && pane.codexSessionIndexPath == nil)
        try #require(restored.environment.loadFailure == nil && restored.environment.variables == environment.rows)
        restored.reconcileWeeklyUsagePrompts(for: f.source)
        restored.reconcileWeeklyUsagePrompt(paneID: pane.id)
        #expect(try store.loadAll().first { $0.id == message.id }?.state == .queued,
            "temporary dormant restore must retain the committed UUID")
        #expect(try store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id } == admitted)
        #expect(restored.messages.record(message.id)?.state == .queued)
        #expect(pane.state == .dormant && !restored.peerChannelIsCurrent(pane))
        #expect(try PerWindowWorkspaceFixture.port(for: pane).startedRequests.isEmpty)
        #expect(restored.messages.automaticWakeReason(paneID: pane.id, at: f.clock.current) == nil)
        #expect(!restored.messages.wakeIsAuthorized(reason, paneID: pane.id, at: f.clock.current))
        let dormantTarget = try #require(restored.peerDeliveryTarget(for: pane.id))
        let dormantOffer = restored.messages.receiveTrackingOffers(token: .mint(), pane: dormantTarget,
            toolUseID: "dormant-weekly", at: f.clock.current)
        #expect(dormantOffer.offered.isEmpty && dormantOffer.text == nil)

        restored.attention.start()
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = restored.attention.listenerState { return true }; return false
        }
        try #require(ready)
        pane.resume()
        try #require(pane.state == .running && pane.messagingState == .available && restored.peerChannelIsCurrent(pane))
        try #require(try PerWindowWorkspaceFixture.port(for: pane).startedRequests.count == 1)
        if case .claude(let configured) = f.source { try #require(pane.claudeConfigDir == configured) }
        if case .codex(let root) = f.source {
            try #require(pane.codexSessionIndexPath == (root as NSString).deletingLastPathComponent + "/session_index.jsonl")
        }
        restored.reconcileWeeklyUsagePrompt(paneID: pane.id)
        #expect(restored.messages.wakeIsAuthorized(reason, paneID: pane.id, at: f.clock.current))
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: pane.id, attempt: 1)
        try #require(restored.attention.authorizedLivePane(token: token, at: f.clock.current)?.id == pane.id)
        let sessionID = try #require(pane.claudeSessionID)
        let body = try JSONEncoder().encode(["hook_event_name": "UserPromptSubmit", "session_id": sessionID.uuidString,
            "cwd": pane.identity.folderPath, "prompt": PromptScheduleDeliveryFixture.nudge(message.id)])
        let handler = try #require(restored.attention.onDeliveryRequest)
        let answer = handler(token, HookEvent(hookEventName: "UserPromptSubmit", sessionID: sessionID,
            cwd: pane.identity.folderPath), body, f.clock.current)
        #expect(answer.offered == [message.id])
        #expect(try PromptScheduleDeliveryFixture.context(answer).contains(saved.definition.body))
        #expect(try store.loadAll().filter { $0.recipientPaneID == pane.id && $0.origin == .scheduledPrompt }.map(\.id) == [message.id])
        #expect(try store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id } == admitted)
    }

    /// W1T. Falsifier: classify listener closure as source revocation, or
    /// retain a queued UUID after proven public-scope drift or a secure setting.
    @Test(arguments: [CLIKind.claude, .codex], ["channel-unavailable", "source-drift", "secure"])
    func committedQueueDistinguishesChannelClosureFromSourceRevocation(cli: CLIKind, change: String) async throws {
        let f = try await F.make(cli: cli)
        defer { f.stop() }
        f.clock.current = Date(timeIntervalSince1970: floor(f.clock.current.timeIntervalSince1970))
        let (saved, message) = try f.arm()
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(admitted.cycle == 0 && admitted.firedCycle == 0 && admitted.boundMessageID == message.id)
        let reason = PeerWakeReason.scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: saved.revision)
        try #require(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        f.workspace.attention.stop()
        try #require(!f.workspace.peerChannelIsCurrent(f.session) && f.session.state == .running)
        if change == "source-drift" { try f.driftSource() }
        if change == "secure" {
            let name = cli == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"
            if let variable = f.workspace.environment.variables.first(where: { $0.name == name }) {
                _ = try f.workspace.environment.setSecure(id: variable.id, true).get()
            } else {
                try #require(f.workspace.environment.add(name: name, value: "/weekly-private-source", isSecure: true, projectID: nil) == nil)
            }
            try #require(f.workspace.environment.isSecure(name: name, forProject: nil))
        }
        f.workspace.reconcileWeeklyUsagePrompts(for: f.source)
        f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
        let after = try f.disk(message.id)
        #expect(after.state == (change == "channel-unavailable" ? .queued : .dismissed))
        #expect(f.center.record(message.id) == after)
        #expect(try f.rows().map(\.id) == [message.id])
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id } == admitted)
        #expect(!f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        #expect(f.center.automaticWakeReason(paneID: f.session.id, at: f.clock.current) == nil)
        let target = try #require(f.workspace.peerDeliveryTarget(for: f.session.id))
        let offer = f.center.receiveTrackingOffers(token: .mint(), pane: target, toolUseID: "closed-channel", at: f.clock.current)
        #expect(offer.offered.isEmpty && offer.text == nil)
        f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
        #expect(try f.base.bytes(f.session).isEmpty && f.runner.requests.isEmpty)
    }

    /// W1U. Falsifier: infer the default source or revocation from a failed
    /// environment read; omit revocation after a recovered, explicitly different scope.
    @Test(arguments: ["compatible", "different-public-source"])
    func unavailableSourceReadPreservesCommittedQueueUntilConfigurationIsKnown(recovery: String) async throws {
        let environment = FakeEnvironmentVariableStore()
        let f = try await F.make(environmentStore: environment, claudeConfigDir: PerWindowWorkspaceFixture.makeTempDirectory())
        defer { f.stop() }
        f.clock.current = Date(timeIntervalSince1970: floor(f.clock.current.timeIntervalSince1970))
        let (saved, message) = try f.arm()
        let admitted = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(admitted.cycle == 0 && admitted.firedCycle == 0 && admitted.boundMessageID == message.id)
        let reason = PeerWakeReason.scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: saved.revision)
        try #require(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        let configured = try #require(environment.rows.first { $0.name == "CLAUDE_CONFIG_DIR" })
        environment.loadError = FakeEnvironmentStoreError(operation: "weekly source read")
        f.workspace.environment.load()
        try #require(f.workspace.environment.loadFailure != nil && f.workspace.environment.variables.isEmpty)
        try #require(environment.row(id: configured.id) == configured)
        f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
        #expect(try f.disk(message.id).state == .queued)
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id } == admitted)
        #expect(!f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        let target = try #require(f.workspace.peerDeliveryTarget(for: f.session.id))
        let unknownOffer = f.center.receiveTrackingOffers(token: .mint(), pane: target, toolUseID: "unknown-source", at: f.clock.current)
        #expect(unknownOffer.offered.isEmpty && unknownOffer.text == nil)
        #expect(f.center.automaticWakeReason(paneID: f.session.id, at: f.clock.current) == nil)
        f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
        #expect(try f.base.bytes(f.session).isEmpty && f.runner.requests.isEmpty)

        environment.loadError = nil
        if recovery == "different-public-source" {
            var different = configured
            different.value = PerWindowWorkspaceFixture.makeTempDirectory()
            try environment.update(different)
        }
        f.workspace.environment.load()
        try #require(f.workspace.environment.loadFailure == nil && !f.workspace.environment.variables.isEmpty)
        f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
        let after = try f.disk(message.id)
        #expect(after.state == (recovery == "compatible" ? .queued : .dismissed))
        #expect(f.center.record(message.id) == after)
        #expect(try f.rows().map(\.id) == [message.id])
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id } == admitted)
        let retry = f.center.receiveTrackingOffers(token: .mint(), pane: target, toolUseID: "known-source", at: f.clock.current)
        #expect(retry.offered == (recovery == "compatible" ? [message.id] : []))
        if recovery == "compatible" { #expect(retry.text?.contains(saved.definition.body) == true) }
    }

    /// S10 workspace composition. Falsifier: duplicate the parent's weekly
    /// consent along with its pane or key saved consent by folder/workstream.
    @Test func actualPaneDuplicateDoesNotCopyWeeklyConsent() async throws {
        let f = try await F.make()
        defer { f.stop() }
        let (saved, originalMessage) = try f.arm()
        let result = f.workspace.performPaneAction(.duplicate, paneID: f.session.id, inWindow: f.base.window)
        guard case .duplicated(let duplicateID) = result else {
            Issue.record("actual pane action must create a duplicate before checking consent isolation")
            throw CancellationError()
        }
        try #require(duplicateID != saved.paneID)
        guard case .terminal(let duplicate)? = f.workspace.runtime(id: duplicateID) else { throw CancellationError() }
        try #require(duplicate.identity.folderPath == f.session.identity.folderPath && duplicate.workstreamID == f.session.workstreamID)
        try #require(duplicate.cli == .claude)
        let owners = f.workspace.workstreams.panesByWorkstream.values.flatMap { $0 }
        try #require(owners.contains { $0.id == duplicateID }, "the duplicate is a persisted real pane")
        #expect(try f.world.store.loadWeeklyUsagePromptTriggers().map(\.id) == [saved.id])
        #expect(!f.center.usagePromptPaneIDs(for: f.source).contains(duplicateID))
        #expect(f.center.weeklyUsagePromptStatus(paneID: duplicateID, at: f.clock.current) == .none)
        #expect(try f.rows(paneID: duplicateID).isEmpty)
        #expect(try f.disk(originalMessage.id).scheduleID == saved.id)
        #expect(f.center.usagePromptPaneIDs(for: f.source).contains(saved.paneID))
    }

    /// W1. Falsifier: admit for a stale channel, stopped child, unknown
    /// source or quitting workspace; refuse all running busy panes instead.
    @Test(arguments: ["running-busy", "channel-unready", "stopped", "source-unknown", "quitting"])
    func admissionUsesActualRuntimeEligibility(shape: String) async throws {
        try await permit()
        let f = try await F.make()
        defer { f.stop() }
        try f.post(week: 95)
        let saved = try f.saved()
        try #require(try f.rows().isEmpty, "center-only consent save leaves runtime evaluation to the workspace")
        let token = try PeerMessagingFixtures.tokenFromHeadersFile(paneID: f.session.id, attempt: 1)
        try #require(f.workspace.attention.authorizedLivePane(token: token, at: f.clock.current)?.id == f.session.id)
        if shape == "running-busy" {
            f.session.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", sessionID: f.session.claudeSessionID,
                promptID: "weekly-busy", cwd: f.session.identity.folderPath), at: f.clock.current)
            try #require(f.session.attention(at: f.clock.current) == .working)
        } else if shape == "channel-unready" {
            f.workspace.attention.stop()
            try #require(!f.workspace.peerChannelIsCurrent(f.session))
        } else if shape == "stopped" {
            f.session.stop()
            let port = try f.base.port(f.session)
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            try #require(f.session.state == .dormant)
        } else if shape == "source-unknown" {
            try f.driftSource()
        } else {
            f.workspace.terminateAllForApplicationQuit()
            try #require(f.workspace.codexPeerQueueIsQuitting)
        }
        try f.post(week: 95, token: token)
        f.workspace.reconcileWeeklyUsagePrompt(paneID: f.session.id)
        let messages = try f.rows()
        #expect(messages.count == (shape == "running-busy" ? 1 : 0))
        if shape == "running-busy" {
            let message = try #require(messages.first)
            try #require(message.scheduleID == saved.id && message.state == .queued)
            f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
            #expect(try f.base.bytes(f.session).isEmpty)
            f.session.applyHookEvent(HookEvent(hookEventName: "Stop", sessionID: f.session.claudeSessionID, cwd: f.session.identity.folderPath), at: f.clock.current)
            try f.base.deliver("Stop", from: f.session, acceptedAt: f.clock.current)
            try #require(f.workspace.peerReleaseGate(paneID: f.session.id) == .open)
            f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
            #expect(try f.base.bytes(f.session) == Array(PromptScheduleDeliveryFixture.nudge(message.id).utf8))
        }
    }

    /// W2. Falsifier: let interval timer absence/edit/cancel/expiry cancel
    /// a usage wake, held Return or native flight by matching origin alone.
    @Test(arguments: ["wake", "return", "native"], ["absent", "edit", "cancel", "expire"])
    func intervalLifecyclePreservesUsageDelivery(span: String, operation: String) async throws {
        let f = try await F.make(cli: span == "native" ? .codex : .claude)
        defer { f.stop() }
        let (saved, message) = try f.arm()
        let wake = try #require(f.workspace.scheduledAutoDelivers[f.session.id])
        try #require(wake.wakeReason == .scheduledPrompt(messageID: message.id, scheduleID: saved.id, revision: 1))
        var pending: PaneWorkspace.PeerReleasePendingReturn?
        var task: Task<Void, Never>?
        var entry: HeldPromptScheduleSleeper.Entry?
        var flightID: UUID?
        if span == "return" {
            f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
            let owned = try #require(f.workspace.pendingReleaseReturns[f.session.id])
            pending = owned
            entry = try #require(await f.sleeper.entered(after: 0, task: owned.task, purpose: .returnKey))
        } else if span == "native" {
            let reserved = try f.reserveNative()
            task = reserved
            _ = try #require(await f.runner.entered(task: reserved))
            flightID = try #require(f.workspace.codexPeerQueueFlights[f.session.id]?.id)
        }
        if operation != "absent" {
            let interval = try f.center.savePromptSchedule(paneID: f.session.id, expected: nil,
                draft: PromptScheduleStoreFixture.draft(start: f.clock.current.addingTimeInterval(500), end: f.clock.current.addingTimeInterval(600)), at: f.clock.current).get()
            try #require(interval.id != saved.id)
            let target = PromptScheduleEditTarget(id: UUID(), paneID: f.session.id, windowID: f.base.window,
                displayName: f.session.displayName, originalVersion: PromptScheduleStoreFixture.version(interval), originalDefinition: interval.definition)
            if operation == "cancel" { _ = try f.workspace.cancelPromptSchedule(target).get() }
            if operation == "edit" {
                _ = try f.workspace.applyPromptSchedule(target, draft: PromptScheduleStoreFixture.draft(body: "edited interval", start: f.clock.current.addingTimeInterval(500))).get()
            }
            if operation == "expire" { f.clock.current = f.clock.current.addingTimeInterval(600) }
        }
        f.workspace.reconcilePromptScheduleTimers()
        if span == "wake" {
            #expect(f.workspace.scheduledAutoDelivers[f.session.id]?.id == wake.id)
            #expect(!wake.task.isCancelled)
            f.workspace.performScheduledAutoDeliverForTesting(paneID: f.session.id)
            #expect(try f.base.bytes(f.session) == Array(PromptScheduleDeliveryFixture.nudge(message.id).utf8))
        } else if let pending, let entry {
            #expect(f.workspace.pendingReleaseReturns[f.session.id]?.id == pending.id)
            #expect(!pending.task.isCancelled)
            f.sleeper.release(entry); await pending.task.value
            #expect(try f.base.bytes(f.session) == Array(PromptScheduleDeliveryFixture.nudge(message.id).utf8) + [13])
        } else if let task {
            #expect(f.workspace.codexPeerQueueFlights[f.session.id]?.id == flightID)
            #expect(!task.isCancelled && f.runner.held.cancellationCount == 0)
            f.runner.finish(.queued(hasWarnings: false)); await task.value
            #expect(try f.runner.requests.count == 1 && f.base.bytes(f.session).isEmpty)
        } else { Issue.record("the selected delivery span must own its real continuation") }
    }

    /// W2 converse. Falsifier: usage removal broadly invalidates the
    /// separate active interval consent/timer or dismisses its queued UUID.
    @Test func usageRemovalPreservesIntervalAuthority() async throws {
        let f = try await F.make()
        defer { f.stop() }
        let usage = try f.saved()
        let interval = try f.center.savePromptSchedule(paneID: f.session.id, expected: nil,
            draft: PromptScheduleStoreFixture.draft(start: f.clock.current), at: f.clock.current).get()
        let intervalID = try #require(try f.center.admitScheduledPrompt(paneID: f.session.id,
            expected: PromptScheduleStoreFixture.version(interval), directory: f.workspace, at: f.clock.current).get())
        f.workspace.reconcilePromptScheduleTimers()
        let timer = try #require(f.workspace.promptScheduleTimersForTesting[f.session.id])
        try #require(interval.id != usage.id)
        let admittedInterval = try #require(f.center.schedule(paneID: f.session.id))
        try #require(admittedInterval.id == interval.id && admittedInterval.revision == interval.revision
            && admittedInterval.definition == interval.definition && admittedInterval.lastAdmittedOrdinal == 0)
        try f.remove(usage)
        #expect(f.center.schedule(paneID: f.session.id) == admittedInterval)
        #expect(f.workspace.promptScheduleTimersForTesting[f.session.id]?.id == timer.id && !timer.task.isCancelled)
        #expect(try f.disk(intervalID).state == .queued)
        let reason = PeerWakeReason.scheduledPrompt(messageID: intervalID, scheduleID: interval.id, revision: 1)
        #expect(f.center.wakeIsAuthorized(reason, paneID: f.session.id, at: f.clock.current))
        let answer = try f.base.deliver("UserPromptSubmit", from: f.session, prompt: PromptScheduleDeliveryFixture.nudge(intervalID), acceptedAt: f.clock.current)
        #expect(answer.offered == [intervalID])
    }

    /// W3 save/ingest. Falsifier: omit immediate save evaluation, monitor
    /// callback installation, or indexing of the consent's actual source.
    @Test(arguments: ["save-already-low", "ingest-after-save"])
    func actualMonitorAndWorkspaceSaveAdmitOnce(event: String) async throws {
        let f = try await F.make()
        defer { f.stop() }
        if event == "save-already-low" { try f.post(week: 95) }
        try #require(try f.rows().isEmpty)
        let saved = try saveThroughWorkspace(f)
        if event == "ingest-after-save" {
            try #require(try f.rows().isEmpty, "a missing week has not already admitted")
            try f.post(week: 95)
        }
        let message = try #require(try f.rows().first, "real event callback must insert a UUID through the workspace-owned store")
        #expect(message.scheduleID == saved.id && message.state == .queued && message.occurrenceIndex == 0)
        #expect(f.center.record(message.id) == message)
        try f.post(week: 95)
        #expect(try f.rows().map(\.id) == [message.id])
    }

    /// W3/E1 composition. Falsifier: freshen a week from a newer five-hour
    /// receipt, or ignore the authentic later week when the condition becomes fresh.
    @Test(arguments: ["five-only", "same-week-five-change"])
    func workspaceUsesWeeklyWindowOwnAge(shape: String) async throws {
        let f = try await F.make()
        defer { f.stop() }
        try f.post(week: 95, five: 10)
        let initialWeek = try #require(f.workspace.usageMonitor.weeklyEvidence(for: f.source))
        let old = f.clock.current
        f.clock.current = old.addingTimeInterval(4_000)
        try f.post(week: shape == "five-only" ? nil : 95, five: 20)
        guard case .reading(let display)? = f.workspace.usageMonitor.claude[nil] else { throw CancellationError() }
        try #require(display.observedAt == f.clock.current && display.windows.contains { $0.kind == .fiveHour && $0.usedPercent == 20 })
        let weekly = try #require(f.workspace.usageMonitor.weeklyEvidence(for: f.source))
        try #require(weekly.observedAt == old && weekly.usedPercent == initialWeek.usedPercent
                     && weekly.resetsAt == initialWeek.resetsAt && weekly.usedPercent == 95)
        let saved = try saveThroughWorkspace(f)
        #expect(try f.rows().isEmpty, "fresh five-hour display must not authorize stale weekly evidence")
        f.clock.current = f.clock.current.addingTimeInterval(20)
        try f.post(week: 96, five: 20)
        let freshWeek = try #require(f.workspace.usageMonitor.weeklyEvidence(for: f.source))
        try #require(freshWeek.observedAt == f.clock.current && freshWeek.usedPercent == 96
                     && freshWeek.resetsAt == initialWeek.resetsAt)
        let message = try #require(try f.rows().first, "paired fresh week must reach the actual callback/store path")
        #expect(message.scheduleID == saved.id && message.occurrenceIndex == 0)
    }

    /// W3 Codex refresh. Falsifier: discard an older week when the newest
    /// raw record has only five-hour usage; fail to invoke the workspace callback.
    @Test func rawCodexRefreshCarriesIndependentWeeklyEvidenceIntoWorkspace() async throws {
        let f = try await F.make(cli: .codex)
        defer { f.stop() }
        let saved = try saveThroughWorkspace(f)
        try #require(try f.rows().isEmpty)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let weekAt = f.clock.current.addingTimeInterval(-100)
        let reset = f.clock.current.addingTimeInterval(1_000).timeIntervalSince1970
        func line(at date: Date, minutes: Int, used: Int) -> String {
            "{\"timestamp\":\"\(iso.string(from: date))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"primary\":{\"used_percent\":\(used),\"window_minutes\":\(minutes),\"resets_at\":\(reset)}}}}\n"
        }
        f.tails.data = Data((line(at: weekAt, minutes: 10_080, used: 95) + line(at: f.clock.current, minutes: 300, used: 10)).utf8)
        let parsed = UsageParsers.codexResult(fromTails: [(data: f.tails.data, dropFirstLine: false)])
        guard case .reading(let display) = parsed else { throw CancellationError() }
        try #require(abs(display.observedAt.timeIntervalSince(f.clock.current)) < 0.001)
        try #require(display.windows == [UsageWindow(kind: .fiveHour, usedPercent: 10, resetsAt: Date(timeIntervalSince1970: reset))])
        await f.workspace.usageMonitor.refreshCodex()
        try #require(f.tails.calls == 1, "one refresh consumes one bounded read result")
        let message = try #require(try f.rows().first, "older weekly record must survive the production display parse and reach admission")
        #expect(message.scheduleID == saved.id && message.occurrenceIndex == 0)
        let stored = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        #expect(stored.lastEvidence?.usedPercent == 95)
        let observed = try #require(stored.lastEvidence?.observedAt)
        #expect(abs(observed.timeIntervalSince(weekAt)) < 0.001)
        await f.workspace.usageMonitor.refreshCodex()
        #expect(try f.rows().map(\.id) == [message.id])
    }

    /// W3 backlog. Falsifier: evaluate only on changed telemetry or let a
    /// full mixed queue mark the cycle fired; terminal transition must retry it.
    @Test(arguments: ["repeated-receipt", "terminal-event", "readiness-hook"])
    func sameSampleRetriesThroughActualEvents(event: String) async throws {
        let f = try await F.make(completedTurn: event != "readiness-hook")
        defer { f.stop() }
        var peers: [PeerMessageID] = []
        // Real shared cap: 50 ordinary queued rows block a weekly admission.
        for ordinal in 0..<50 {
            let record = PeerMessagingFixtures.record(from: f.base.alice.id, to: f.session.id,
                body: "cap neighbor \(ordinal)", createdAt: f.clock.current)
            peers.append(try f.world.store.insert(record).id)
        }
        f.center.load(now: f.clock.current)
        try #require(try f.world.store.loadAll().filter { $0.recipientPaneID == f.session.id && $0.state == .queued }.count == 50)
        let saved = try saveThroughWorkspace(f)
        try f.post(week: 95)
        try #require(try f.rows().isEmpty)
        let before = try #require(try f.world.store.loadWeeklyUsagePromptTriggers().first { $0.id == saved.id })
        try #require(before.firedCycle == nil && before.lastEvidence?.usedPercent == 95)
        let oldest = try #require(peers.first)
        if event == "terminal-event" {
            // Dismiss through MessageCenter, so the real backlog transition
            // itself must reach evaluation without a synthetic reconcile call.
            try #require(f.center.dismiss(oldest))
        } else {
            var row = try f.disk(oldest)
            row.state = .dismissed; row.terminalAt = f.clock.current
            try f.world.store.update([row])
            if event == "readiness-hook" {
                try f.base.deliver("Stop", from: f.session, acceptedAt: f.clock.current)
            } else {
                try f.post(week: 95)
            }
        }
        let message = try #require(try f.rows().first, "the actual event must retry persisted unfired evidence after one shared slot becomes free")
        #expect(message.scheduleID == saved.id && message.occurrenceIndex == 0)
        #expect(try f.world.store.loadAll().filter { $0.recipientPaneID == f.session.id && ($0.state == .queued || $0.state == .offered) }.count == 50)
        #expect(try f.rows().count == 1)
    }
}
