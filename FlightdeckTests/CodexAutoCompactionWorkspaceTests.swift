import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Codex auto-compaction: workspace lifecycle (B3)")
struct CodexAutoCompactionWorkspaceTests {
    private typealias F = CodexAutoCompactionWorkspaceFixture

    /// R30/R32 constructor permit. Replacing the row/window with global
    /// selection, capturing generation zero, dropping the saved UUID, or
    /// treating the stored override as nil changes this captured shape.
    /// Reusing a presentation UUID makes the second constructor equal.
    @Test(arguments: [false, true])
    func beginCapturesCurrentRuntimeAndOverride(hasOverride: Bool) throws {
        let f = try F.make()
        defer { f.finish() }
        if hasOverride { f.settings.values[f.a.id] = 3000 }
        f.workspace.selectPane(id: f.b.id)
        f.workspace.windows.noteWindowBecameKey(f.otherWindow)
        try #require(f.workspace.selectedPaneID == f.b.id)
        let expected = try f.capture()
        let priorReads = f.settings.reads.count

        let actual = try f.begin()
        let next = try f.begin()

        #expect(actual.paneID == expected.paneID && actual.windowID == expected.windowID)
        #expect(actual.generation == expected.generation && actual.sessionID == expected.sessionID)
        #expect(actual.originalTokenLimit == expected.originalTokenLimit)
        #expect(actual.displayName == "Same label")
        #expect(actual.id != next.id)
        #expect(f.settings.reads.count == priorReads + 2)
        #expect(f.settings.reads.suffix(2).elementsEqual([f.a.id, f.a.id]))
        #expect(f.settings.attempts.isEmpty && f.settings.writes.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
    }

    /// R20. Moving restart before setOverride in apply records a signal
    /// before commit. Removing restart or awaiting Stop leaves no SIGTERM;
    /// spawning before actual termination makes the request count two.
    @Test func saveCommitsBeforeImmediateRestart() throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        let generation = f.a.generation
        f.workspace.windows.setPaneActionNotice(inWindow: f.window, to: "old local notice")
        f.workspace.windows.setPaneActionNotice(inWindow: f.otherWindow, to: "other window notice")
        let target = try f.capture()
        #expect(target.paneID == f.a.id && target.windowID == f.window)
        #expect(target.generation == generation && target.sessionID == id)
        #expect(target.originalTokenLimit == nil)

        try f.requireApply(target, value: 3000, outcome: .restarted)

        try #require(f.settings.writes.count == 1)
        let write = try #require(f.settings.writes.first)
        #expect(write.paneID == f.a.id && write.value == 3000 && write.expected == nil)
        #expect(write.sessionID == id)
        #expect(write.signalsBeforeCommit == 0 && write.startsBeforeCommit == 1)
        #expect(f.settings.values[f.a.id] == 3000)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        #expect(f.port.signals.map(\.generation) == [generation])
        #expect(f.a.state == .terminating(intent: .restart))
        #expect(f.a.isTerminationWatchdogArmed)
        #expect(f.port.isRunning && f.port.startedRequests.count == 1)
        #expect(f.a.claudeSessionID == id)
        #expect(f.workspace.presentation(inWindow: f.window).paneActionNotice == nil)
        #expect(f.workspace.presentation(inWindow: f.otherWindow).paneActionNotice == "other window notice")
    }

    /// R21, independent active-turn and unavailable-hook arms. Adding a
    /// working/Stop/hook-channel gate in apply suppresses synchronous SIGTERM.
    /// No Stop is sent. Both controls enter real begin/apply and persist.
    @Test(arguments: ["activeTurn", "unavailableHooks"])
    func busyAndUnavailableHooksStillRestartImmediately(arm: String) throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        if arm == "activeTurn" {
            f.a.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", sessionID: id, promptID: "b3-active"))
            try #require(f.a.attentionSignal.activePromptID == "b3-active")
            try #require(f.a.attention == .working)
        } else {
            guard case .unavailable = f.a.hookChannelState else {
                Issue.record("fixture: no listener must produce an unavailable hook channel")
                return
            }
        }
        let target = try f.capture()

        try f.requireApply(target, value: 3000, outcome: .restarted)

        let write = try #require(f.settings.writes.first)
        #expect(write.signalsBeforeCommit == 0 && write.value == 3000)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        #expect(f.a.claudeSessionID == id)
        #expect(f.a.state == .terminating(intent: .restart))
        #expect(f.port.startedRequests.count == 1)
    }

    /// R22. In apply or attemptSpawn, clearing the saved UUID, starting before
    /// termination, removing the override on failed resume, or automatically
    /// falling back to a fresh session changes the request, identity, setting
    /// or post-join count. Retained identity/setting and no fresh fallback
    /// after resumed-child failure do not depend on the existing banner heuristic.
    @Test func restartReusesUUIDAndResumeFailureNeverFallsBack() async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        let target = try f.capture()
        try f.requireApply(target, value: 3000, outcome: .restarted)
        try #require(f.port.startedRequests.count == 1)

        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        try #require(f.port.startedRequests.count == 1, "termination callback must defer respawn")
        await F.settle { f.a.state == .running }
        _ = try F.resumeRequest(f, count: 2, value: "3000")
        #expect(f.a.claudeSessionID == id)

        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 256)
        try #require(f.a.state == .resumeFailed(sessionID: id, rawWaitStatus: 256)
            || f.a.state == .exited(rawWaitStatus: 256))
        for _ in 0..<20 { await Task.yield() }
        #expect(f.port.startedRequests.count == 2)
        #expect(f.a.claudeSessionID == id)
        #expect(f.settings.values[f.a.id] == 3000)
        #expect(f.owners.panes.first(where: { $0.id == f.a.id })?.claudeSessionId == id)
    }

    /// R23. Calling restart in a defer/catch, swallowing setOverride's typed
    /// error, or ignoring WorkstreamRegistry.isReadOnly causes effects here.
    /// The production permit runs before EACH refusal parameter. The input
    /// value remains caller-owned; B4 covers the editor's textual draft.
    @Test(arguments: ["writeFailure", "storeReadOnly", "registryReadOnly"])
    func failedSaveNeverSignalsOrChangesDraft(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        f.settings.values[f.a.id] = 3000
        let target = try f.capture()
        let id = f.a.claudeSessionID
        let input: Int64 = 95000
        let expected: CodexAutoCompactionError
        if arm == "registryReadOnly" {
            f.owners.nextLoadAllError = CodexAutoCompactionError.persistenceFailed
            f.workspace.workstreams.load()
            try #require(f.workspace.workstreams.isReadOnly)
            expected = .readOnly
        } else {
            expected = arm == "storeReadOnly" ? .readOnly : .persistenceFailed
            f.settings.writeFailure = expected
        }

        let result = f.workspace.applyCodexAutoCompaction(target, tokenLimit: input)

        #expect(result == .failure(expected))
        #expect(f.settings.values[f.a.id] == 3000 && f.settings.writes.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(f.a.state == .running && f.a.claudeSessionID == id)
        #expect(input == 95000 && target.originalTokenLimit == 3000)
        if arm == "registryReadOnly" { #expect(f.settings.attempts.isEmpty) }
    }

    /// R24. Caching argv or deleting every pane's setting in apply leaves a
    /// threshold/isolation flag on A or removes B's 95000. Restart-before-
    /// removal is detected at the recording store's commit boundary.
    @Test func useDefaultCommitsRemovalThenRestarts() async throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        f.settings.values[f.a.id] = 3000
        f.settings.values[f.b.id] = 95000
        // The first resumed attempt must really contain the old override,
        // so removing it later discriminates a cached setting.
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        f.a.restart()
        _ = try F.resumeRequest(f, count: 2, value: "3000")
        let target = try f.capture()
        try #require(target.originalTokenLimit == 3000)

        try f.requireApply(target, value: nil, outcome: .restarted)

        let write = try #require(f.settings.writes.last)
        #expect(write.value == nil && write.expected == 3000)
        #expect(write.signalsBeforeCommit == 0)
        #expect(f.settings.values[f.a.id] == nil && f.settings.values[f.b.id] == 95000)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }
        _ = try F.resumeRequest(f, count: 3, value: nil)
    }

    /// R25. Unconditionally delegating every saved pane to restart wakes
    /// dormant/resumeFailed panes. Explicit Resume is the paired permit
    /// proving the new saved value reaches the same UUID's actual request.
    @Test(arguments: ["dormant", "resumeFailed"])
    func inactivePanesSaveForNextResume(arm: String) throws {
        try F.requirePermit()
        let f = try F.make(running: arm == "resumeFailed")
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        if arm == "resumeFailed" {
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 256)
            try #require(f.a.state == .resumeFailed(sessionID: id, rawWaitStatus: 256))
        } else { try #require(f.a.state == .dormant) }
        let previousState = f.a.state
        let starts = f.port.startedRequests.count
        let target = try f.capture()
        f.workspace.windows.noteWindowBecameKey(f.otherWindow)

        try f.requireApply(target, value: 3000, outcome: .savedForNextStart(.inactivePane))

        #expect(f.a.state == previousState && f.a.claudeSessionID == id)
        #expect(f.settings.values[f.a.id] == 3000)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == starts)
        #expect(f.workspace.presentation(inWindow: f.window).paneActionNotice != nil)
        #expect(f.workspace.presentation(inWindow: f.otherWindow).paneActionNotice == nil)
        f.a.resume()
        _ = try F.resumeRequest(f, count: starts + 1, value: "3000")
        #expect(f.a.claudeSessionID == id)
    }

    /// R26, no discovery and failed discovery persistence. Removing the
    /// nil-UUID guard in apply sends SIGTERM and replaces an undiscovered
    /// conversation; manufacturing a UUID changes both runtime and store.
    @Test(arguments: [false, true])
    func missingUUIDSavesWithoutReplacingConversation(persistenceFailed: Bool) throws {
        try F.requirePermit()
        let f = try F.make(hasSessionID: false)
        defer { f.finish() }
        if persistenceFailed {
            f.owners.updatePaneSessionIDError = CodexAutoCompactionError.persistenceFailed
            try #require(!f.a.noteDiscoveredSessionID(UUID()))
            try #require(f.owners.updatePaneSessionIDCallCount == 1)
        }
        try #require(f.a.claudeSessionID == nil && f.a.state == .running)
        let target = try f.capture()

        try f.requireApply(target, value: 3000, outcome: .savedForNextStart(.missingConversationID))

        #expect(f.settings.values[f.a.id] == 3000)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(f.a.state == .running && f.a.claudeSessionID == nil)
        #expect(f.owners.panes.first(where: { $0.id == f.a.id })?.claudeSessionId == nil)
        let notice = try #require(f.workspace.presentation(inWindow: f.window).paneActionNotice)
        #expect(notice.lowercased().contains("conversation"))
        #expect(f.workspace.presentation(inWindow: f.otherWindow).paneActionNotice == nil)
    }

    /// R27. Calling attemptSpawn from apply, or treating fresh/no-UUID as
    /// a reason to fabricate 80x25 geometry, starts before natural layout.
    /// Both states are produced by openPane/attach, never by state assignment.
    @Test(arguments: ["idle", "awaitingGeometry"])
    func prestartSaveWaitsForNaturalSpawn(arm: String) throws {
        try F.requirePermit()
        let f = try F.make(running: false, geometry: false)
        defer { f.finish() }
        let fresh = f.workspace.openPane(projectID: nil, folderPath: f.a.identity.folderPath,
            displayName: "Fresh", workstreamID: f.workstream, cli: .codex, select: false)
        let port = try #require(fresh.port as? FakeChildProcessPort)
        let container = NSView(frame: .zero)
        if arm == "awaitingGeometry" { fresh.attach(to: container) }
        try #require(fresh.state == (arm == "idle" ? .idle : .awaitingGeometry))
        try #require(port.startedRequests.isEmpty && fresh.claudeSessionID == nil)
        let target = try f.capture(fresh)

        try f.requireApply(target, value: 3000, outcome: .savedForNextStart(.beforeFirstStart))

        #expect(port.startedRequests.isEmpty && port.signals.isEmpty)
        f.workspace.contentSizeDidChange(windowID: f.window, size: CGSize(width: 1200, height: 720))
        try #require(fresh.state == .running && port.startedRequests.count == 1)
        let request = try #require(port.startedRequests.first)
        try CodexAutoCompactionSpawnFixture.expectOverride(request.arguments, decimal: "3000")
        #expect(!request.arguments.contains("resume"))
        let size = try #require(port.windowSizes.first)
        #expect(size.ws_col != 80 || size.ws_row != 25)
    }

    /// R28. Dropping exited/ioError/preflightFailed from apply's restart
    /// dispatch leaves these idle. Clearing the value/UUID on preflight
    /// failure loses the successful save and makes the later retry fresh.
    @Test(arguments: ["exited", "ioError", "preflightFailed", "preflightFailsAgain"])
    func inactiveExitedPanesRestartWithSavedUUID(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: arm == "ioError" ? nil : 0)
        try #require(f.a.state == (arm == "ioError" ? .ioError : .exited(rawWaitStatus: 0)))
        if arm == "preflightFailed" || arm == "preflightFailsAgain" {
            try FileManager.default.removeItem(atPath: f.a.identity.folderPath)
            f.a.restart()
            guard case .preflightFailed = f.a.state else {
                Issue.record("fixture: removed folder must fail production preflight")
                return
            }
            if arm == "preflightFailed" {
                try FileManager.default.createDirectory(atPath: f.a.identity.folderPath, withIntermediateDirectories: true)
            }
        }
        let target = try f.capture()

        try f.requireApply(target, value: 3000, outcome: .restarted)

        #expect(f.a.claudeSessionID == id && f.settings.values[f.a.id] == 3000)
        #expect(f.port.signals.isEmpty)
        if arm == "preflightFailsAgain" {
            guard case .preflightFailed(let reason) = f.a.state else {
                Issue.record("saved restart must retain the visible preflight failure")
                return
            }
            #expect(!reason.isEmpty && f.port.startedRequests.count == 1)
            try FileManager.default.createDirectory(atPath: f.a.identity.folderPath, withIntermediateDirectories: true)
            f.a.restart()
        }
        _ = try F.resumeRequest(f, count: 2, value: "3000")
    }

    /// R29. Removing apply's active-pane/window/state checks, looking in
    /// closingPanes, or upgrading stop/close intent to restart permits a
    /// stale editor. Each parameter first proves the production save permit.
    @Test(arguments: ["removedPane", "closedRuntime", "stopping", "restarting", "closedWindow", "movedWorkstream", "movedPane", "missingOwner", "changedOwnerKind"])
    func closedTerminatingAndMovedTargetsRefuse(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let target = try f.capture()
        let expected: CodexAutoCompactionError
        switch arm {
        case "removedPane":
            f.workspace.closePane(id: f.a.id)
            try #require(f.workspace.runtime(id: f.a.id) == nil)
            try #require(f.a.state == .terminating(intent: .close) && f.port.isRunning)
            expected = .paneGone
        case "closedRuntime":
            f.a.close()
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
            try #require(f.a.state == .closed)
            expected = .paneGone
        case "stopping":
            f.a.stop()
            try #require(f.a.state == .terminating(intent: .stop))
            expected = .staleTarget
        case "restarting":
            f.a.restart()
            try #require(f.a.state == .terminating(intent: .restart))
            expected = .staleTarget
        case "closedWindow":
            f.workspace.windows.closeWindow(f.window)
            try #require(!f.workspace.windows.openWindowIDs.contains(f.window))
            expected = .staleTarget
        case "movedWorkstream":
            f.workspace.windows.host(workstream: f.workstream, in: f.otherWindow)
            try #require(f.workspace.windows.window(hosting: f.workstream) == f.otherWindow)
            expected = .staleTarget
        case "missingOwner":
            try f.owners.removePane(id: f.a.id)
            f.workspace.workstreams.load()
            try #require(f.workspace.runtime(id: f.a.id)?.id == f.a.id)
            try #require(f.workspace.workstreams.panesByWorkstream[f.workstream]?.contains(where: { $0.id == f.a.id }) == false)
            expected = .paneGone
        case "changedOwnerKind":
            let old = try #require(f.owners.panes.first(where: { $0.id == f.a.id }))
            try f.owners.removePane(id: old.id)
            let replacement = PaneRecord(id: old.id, workstreamId: old.workstreamId,
                projectId: old.projectId, folderPath: old.folderPath, displayName: old.displayName,
                claudeSessionId: old.claudeSessionId, cli: .claude, ordinal: old.ordinal)
            _ = try f.owners.insertPane(replacement)
            f.workspace.workstreams.load()
            try #require(f.a.cli == .codex && f.owners.panes.first(where: { $0.id == f.a.id })?.cli == .claude)
            expected = .unsupportedPane
        default:
            f.workspace.movePane(id: f.a.id, toWorkstream: f.destination)
            try #require(f.a.workstreamID == f.destination)
            try #require(f.workspace.windows.window(hosting: f.destination) == f.otherWindow)
            expected = .staleTarget
        }
        let signals = f.port.signals.count
        let state = f.a.state
        let starts = f.port.startedRequests.count

        #expect(f.workspace.applyCodexAutoCompaction(target, tokenLimit: 3000) == .failure(expected))

        #expect(f.settings.attempts.isEmpty && f.settings.writes.isEmpty)
        #expect(f.port.signals.count == signals && f.port.startedRequests.count == starts)
        #expect(f.a.state == state)
    }

    /// R29/R30 and the R35 workspace gate. Removing begin's kind/window/
    /// readonly/read-error checks returns a target for these real current
    /// runtimes. Removing apply's same checks reaches the store. The valid
    /// same-window Codex permit runs before every negative parameter.
    @Test(arguments: ["missingPane", "claude", "shell", "apiChat", "unsupported", "closedWindow", "wrongWindow", "registryReadOnly", "readFailure"])
    func beginAndApplyRefuseIneligibleCurrentRuntime(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let valid = try f.capture()
        var paneID = f.a.id
        var windowID = f.window
        let expected: CodexAutoCompactionError
        switch arm {
        case "missingPane":
            paneID = PaneID()
            try #require(f.workspace.runtime(id: paneID) == nil)
            expected = .paneGone
        case "claude", "shell":
            let cli: CLIKind = arm == "claude" ? .claude : .shell
            let session = f.workspace.openPane(projectID: nil, folderPath: f.a.identity.folderPath,
                displayName: "Other runtime", workstreamID: f.workstream, cli: cli, select: false)
            paneID = session.id
            try #require(session.state == .running && f.workspace.runtime(id: paneID)?.id == paneID)
            expected = .unsupportedPane
        case "apiChat", "unsupported":
            let record = PaneRecord(workstreamId: f.workstream, projectId: nil,
                folderPath: f.a.identity.folderPath, displayName: "Unsupported runtime",
                cli: .codex, kind: arm == "apiChat" ? .apiChat : .unsupported("future-kind"), ordinal: 2)
            _ = try f.owners.insertPane(record)
            f.workspace.workstreams.load()
            paneID = record.id
            guard case .unavailable(let current, _)? = f.workspace.runtime(id: paneID) else {
                Issue.record("fixture: the persisted nonterminal row must resolve unavailable")
                return
            }
            try #require(current.kind != .terminal && current.cli == .codex)
            expected = .unsupportedPane
        case "closedWindow":
            f.workspace.windows.closeWindow(f.window)
            try #require(!f.workspace.windows.openWindowIDs.contains(f.window))
            expected = .staleTarget
        case "wrongWindow":
            windowID = f.otherWindow
            try #require(f.workspace.windows.openWindowIDs.contains(windowID))
            try #require(f.workspace.windows.window(hosting: f.workstream) != windowID)
            expected = .staleTarget
        case "registryReadOnly":
            f.owners.nextLoadAllError = CodexAutoCompactionError.persistenceFailed
            f.workspace.workstreams.load()
            try #require(f.workspace.workstreams.isReadOnly)
            expected = .readOnly
        default:
            f.settings.readFailure = .invalidStoredValue
            expected = .invalidStoredValue
        }
        let reads = f.settings.reads.count
        let target = CodexAutoCompactionEditTarget(id: UUID(), paneID: paneID, windowID: windowID,
            generation: valid.generation, sessionID: valid.sessionID,
            originalTokenLimit: valid.originalTokenLimit, displayName: valid.displayName)

        #expect(f.workspace.beginCodexAutoCompactionEdit(paneID: paneID, inWindow: windowID) == .failure(expected))
        // A failed setting read at begin is also supplied at apply's real
        // persistence boundary; a captured editor must fail closed there.
        if arm == "readFailure" { f.settings.writeFailure = .invalidStoredValue }
        #expect(f.workspace.applyCodexAutoCompaction(target, tokenLimit: 3000) == .failure(expected))

        #expect(f.settings.writes.isEmpty && f.settings.values[f.a.id] == nil)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        if arm != "readFailure" { #expect(f.settings.reads.count == reads && f.settings.attempts.isEmpty) }
    }

    /// R4's positive domain is revalidated at the production apply boundary.
    /// Removing its tokenLimit > 0 guard calls the store for an invalid
    /// direct caller. The recording store's independent guard would still
    /// reject, so zero store attempts is the discriminating assertion.
    @Test(arguments: [Int64(0), Int64(-1)])
    func directApplyRefusesNonpositiveValuesBeforePersistence(value: Int64) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let target = try f.capture()

        #expect(f.workspace.applyCodexAutoCompaction(target, tokenLimit: value) == .failure(.outOfRange))

        #expect(f.settings.attempts.isEmpty && f.settings.writes.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
    }

    /// R30. Resolving selectedPaneID changes B; omitting generation or UUID
    /// revalidation writes through a captured target. Discovery changes UUID
    /// with the SAME generation, so the generation guard cannot mask a
    /// missing UUID guard. Start Fresh is a separate lifecycle arm; the
    /// durable-ID arm changes only the persisted record.
    @Test(arguments: ["selection", "generation", "conversation", "freshConversation", "durableConversation"])
    func targetIsCapturedPaneButRevalidatedAtSave(arm: String) async throws {
        try F.requirePermit()
        let f = try F.make(hasSessionID: arm != "conversation")
        defer { f.finish() }
        f.settings.values[f.a.id] = 3000
        f.settings.values[f.b.id] = 95000
        let target = try f.capture()
        if arm == "selection" {
            f.workspace.selectPane(id: f.b.id)
            try #require(f.workspace.selectedPaneID == f.b.id)
            try f.requireApply(target, value: 4000, outcome: .restarted)
            #expect(f.settings.writes.last?.paneID == f.a.id)
            #expect(f.settings.values[f.a.id] == 4000 && f.settings.values[f.b.id] == 95000)
            #expect(f.b.state == .dormant)
            return
        }
        if arm == "conversation" {
            try #require(target.sessionID == nil)
            try #require(f.a.noteDiscoveredSessionID(UUID()))
            try #require(f.a.claudeSessionID != nil && f.a.generation == target.generation)
        } else if arm == "durableConversation" {
            try f.owners.updatePaneSessionID(id: f.a.id, to: UUID())
            f.workspace.workstreams.load()
            try #require(f.owners.panes.first(where: { $0.id == f.a.id })?.claudeSessionId != target.sessionID)
        } else {
            f.a.stop()
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
            try #require(f.a.state == .dormant)
            if arm == "freshConversation" {
                f.a.startFreshSession()
                try #require(f.a.state == .running && f.a.claudeSessionID == nil)
                try #require(f.a.noteDiscoveredSessionID(UUID()))
                try #require(f.a.claudeSessionID != target.sessionID)
            } else { f.a.resume() }
            try #require(f.a.generation != target.generation && f.a.state == .running)
        }
        let signals = f.port.signals.count
        let starts = f.port.startedRequests.count

        #expect(f.workspace.applyCodexAutoCompaction(target, tokenLimit: 4000) == .failure(.staleTarget))

        #expect(f.settings.values[f.a.id] == 3000 && f.settings.values[f.b.id] == 95000)
        #expect(f.settings.writes.isEmpty)
        if arm != "durableConversation" { #expect(f.settings.attempts.isEmpty) }
        #expect(f.port.signals.count == signals && f.port.startedRequests.count == starts)
    }

    /// R31, actual side-table rows. Copying an override in duplicatePane
    /// creates a third SQL row; clearing it at Start Fresh removes A's row
    /// and its actual fresh request loses the pair. B's SQL row is a
    /// surviving control, independent of the setting reader under test.
    @Test(arguments: ["duplicate", "samePaneFresh"])
    func newPaneDefaultsButSamePaneFreshKeepsOverride(arm: String) async throws {
        try F.requirePermit()
        let url = try CodexAutoCompactionFixture.databaseURL()
        let database = try FlightdeckDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        try #require(try await CodexAutoCompactionFixture.query(url,
            "SELECT count(*) FROM grdb_migrations WHERE identifier='v15_codex_auto_compaction';") == "1")
        let owners = GRDBWorkstreamStore(queue: database.queue)
        let stream = try owners.createWorkstream(name: "B3 SQL")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let record = PaneRecord(workstreamId: stream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 0)
        let sibling = PaneRecord(workstreamId: stream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 1)
        for pane in [record, sibling] { _ = try owners.insertPane(pane) }
        let settings = GRDBCodexAutoCompactionStore(queue: database.queue, isReadOnly: false)
        try settings.setOverride(paneID: sibling.id, tokenLimit: 95000,
            expectedTokenLimit: nil, expectedSessionID: sibling.claudeSessionId)
        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("b3-sql-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), databaseFileURL: url,
            mcpSecureValueStore: InMemorySecureValueStore(), codexConfigReader: { _ in nil },
            mcpHomeDirectory: TestScratch.root.path, codexAutoCompactionStore: settings
        )
        defer {
            for session in workspace.panes {
                session.close()
                if let port = session.port as? FakeChildProcessPort, port.isRunning {
                    port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                }
            }
        }
        workspace.loadPersistedState()
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [stream.id], key: true)
        let session = try #require(workspace.panes.first(where: { $0.id == record.id }))
        try #require(session.state == .dormant)
        let begin = workspace.beginCodexAutoCompactionEdit(paneID: record.id, inWindow: window)
        guard case .success(let target) = begin else {
            Issue.record("real-database begin must accept the restored Codex pane")
            return
        }
        try #require(workspace.applyCodexAutoCompaction(target, tokenLimit: 3000) == .success(.savedForNextStart(.inactivePane)))
        let sql = "SELECT tokenLimit FROM paneCodexAutoCompaction WHERE paneId='\(CodexAutoCompactionFixture.lower(record.id))';"
        try #require(try await CodexAutoCompactionFixture.query(url, sql) == "3000")

        if arm == "duplicate" {
            let duplicate = try #require(workspace.duplicatePane(id: session.id))
            let port = try #require(duplicate.port as? FakeChildProcessPort)
            try #require(duplicate.id != record.id && duplicate.state == .running)
            let request = try #require(port.startedRequests.first)
            #expect(CodexAutoCompactionSpawnFixture.thresholdValues(request.arguments).isEmpty)
            #expect(!request.arguments.contains("--no-daemon"))
            #expect(try await CodexAutoCompactionFixture.query(url,
                "SELECT count(*) FROM paneCodexAutoCompaction WHERE paneId='\(CodexAutoCompactionFixture.lower(duplicate.id))';") == "0")
        } else {
            session.startFreshSession()
            let port = try #require(session.port as? FakeChildProcessPort)
            try #require(session.state == .running && port.startedRequests.count == 1)
            let request = try #require(port.startedRequests.first)
            #expect(session.id == record.id && session.claudeSessionID == nil)
            #expect(!request.arguments.contains("resume"))
            try CodexAutoCompactionSpawnFixture.expectOverride(request.arguments, decimal: "3000")
        }
        #expect(try await CodexAutoCompactionFixture.query(url, sql) == "3000")
        #expect(try await CodexAutoCompactionFixture.query(url,
            "SELECT tokenLimit FROM paneCodexAutoCompaction WHERE paneId='\(CodexAutoCompactionFixture.lower(sibling.id))';") == "95000")
        #expect(try await CodexAutoCompactionFixture.query(url,
            "SELECT count(*) FROM paneCodexAutoCompaction;") == "2")
    }

    /// R22/R29 and SP5. A feature-owned respawn that ignores current intent,
    /// or removing handleTermination's deferred current-intent switch, makes
    /// close/stop resurrect the child. Removing markClosed() from
    /// finishApplicationQuitTermination leaves the quit arm pending and
    /// lets the queued restart resurrect it. Each arm first waits for a
    /// real production save/restart/termination/respawn positive control.
    @Test(arguments: ["close", "stop", "quit"])
    func laterIntentWinsInSaveRestartGap(arm: String) async throws {
        let control = try F.make()
        defer { control.finish() }
        try control.requireApply(try control.capture(), value: 3000, outcome: .restarted)
        control.port.simulateTermination(generation: control.a.generation, rawWaitStatus: 0)
        await F.settle { control.a.state == .running }
        _ = try F.resumeRequest(control, count: 2, value: "3000")

        let f = try F.make()
        defer { f.finish() }
        try f.requireApply(try f.capture(), value: 3000, outcome: .restarted)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        try #require(f.a.state == .terminating(intent: .restart))
        try #require(!f.port.isRunning && !f.a.isTerminationWatchdogArmed)
        try #require(f.port.startedRequests.count == 1)
        switch arm {
        case "close": f.workspace.closePane(id: f.a.id)
        case "stop": f.a.stop()
        default: f.workspace.terminateAllForApplicationQuit()
        }
        let finalState: PaneSessionState = arm == "stop" ? .dormant : .closed
        await F.settle { f.a.state == finalState }
        try #require(f.a.state == finalState, "the deferred production task must resolve the newer intent")
        // Match the existing gap regression's bounded yield drive after the
        // positive final-state join, so this never assumes an unrun task won.
        for _ in 0..<20 { await Task.yield() }
        #expect(f.port.startedRequests.count == 1 && !f.port.isRunning)
        if arm == "quit" {
            // Quit phase one attempts SIGTERM after exit; the fake records
            // that attempt even though there is no second live child.
            #expect(f.port.signals.map(\.signal) == [SIGTERM, SIGTERM])
        } else {
            #expect(f.port.signals.map(\.signal) == [SIGTERM])
        }
        #expect(f.settings.values[f.a.id] == 3000)
        if arm == "close" { #expect(f.workspace.sessionForTesting(id: f.a.id) == nil) }
    }

    /// R32. Reusing a presentation ID, caching one global target, writing
    /// without expectedTokenLimit CAS, or saving during begin makes these
    /// distinct presentations conflict or replaces 95000 with stale 4000.
    @Test func presentationAndConcurrentSaveAreIsolated() throws {
        try F.requirePermit()
        let f = try F.make(running: false)
        defer { f.finish() }
        f.settings.values[f.a.id] = 3000
        let first = try f.begin()
        let second = try f.begin()
        #expect(first.id != second.id && first.paneID == second.paneID)
        #expect(first.originalTokenLimit == 3000 && second.originalTokenLimit == 3000)
        try #require(f.settings.writes.isEmpty && f.settings.attempts.isEmpty)
        try f.requireApply(first, value: 95000, outcome: .savedForNextStart(.inactivePane))

        #expect(f.workspace.applyCodexAutoCompaction(second, tokenLimit: 4000) == .failure(.staleTarget))

        #expect(f.settings.values[f.a.id] == 95000 && f.settings.writes.count == 1)
        let reopened = try f.begin()
        #expect(reopened.id != first.id && reopened.id != second.id)
        #expect(reopened.originalTokenLimit == 95000)
        // Dropping an unused target is Cancel at this boundary. B4 verifies
        // the actual view/model dismissal path; begin itself never writes.
        _ = try f.begin()
        #expect(f.settings.writes.count == 1)
        try f.requireApply(reopened, value: 4000, outcome: .savedForNextStart(.inactivePane))
        #expect(f.settings.values[f.a.id] == 4000 && f.settings.writes.count == 2)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.isEmpty)
    }
}
