import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("Claude auto-compaction: workspace lifecycle (B4)")
struct ClaudeAutoCompactionWorkspaceTests {
    private typealias F = ClaudeAutoCompactionWorkspaceFixture
    private typealias D = ClaudeAutoCompactionFixture

    // Notice literals, copied from the plan (Step 5: the Codex strings verbatim).
    private static let inactiveNotice = "Auto-compaction setting saved for the next Resume."
    private static let firstStartNotice = "Auto-compaction setting saved for this pane's first start."
    private static let missingIDNotice = "Auto-compaction setting saved for the next start. This pane has no saved conversation ID, so it was not restarted."

    /// R27, SP8. Fails if PaneWorkspace.beginClaudeAutoCompactionEdit
    /// resolves the selected pane or key window instead of the row and
    /// requesting window, captures a stale generation, drops the
    /// conversation ID, ignores the stored window, takes the display name
    /// from anywhere but the record, reuses a presentation ID, writes, or
    /// signals the pane.
    @Test(arguments: [false, true])
    func beginCapturesCurrentRuntimeAndStoredWindow(hasOverride: Bool) throws {
        let f = try F.make()
        defer { f.finish() }
        if hasOverride { f.settings.values[f.a.id] = 200_000 }
        f.workspace.selectPane(id: f.b.id)
        f.workspace.windows.noteWindowBecameKey(f.otherWindow)
        try #require(f.workspace.selectedPaneID == f.b.id)
        let expected = try f.capture()
        let priorReads = f.settings.reads.count

        let actual = try f.begin()
        let next = try f.begin()

        #expect(actual.paneID == expected.paneID && actual.windowID == expected.windowID)
        #expect(actual.generation == expected.generation)
        #expect(actual.sessionID == expected.sessionID)
        let expectedWindow: Int64? = hasOverride ? 200_000 : nil
        #expect(actual.originalWindowTokens == expectedWindow)
        #expect(actual.displayName == "Same label")
        #expect(actual.id != next.id)
        #expect(f.settings.reads.count == priorReads + 2)
        #expect(f.settings.reads.suffix(2).elementsEqual([f.a.id, f.a.id]))
        #expect(f.settings.attempts.isEmpty && f.settings.writes.isEmpty)
        #expect(f.codexSettings.reads.isEmpty, "a Claude begin never reads the Codex store")
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
    }

    /// R28, SP8, SP10. Fails if begin or apply drops the runtime CLI check
    /// (Codex), the terminal-runtime check (shell is a terminal, API chat is
    /// not), the open-window or hosting-window check, the registry
    /// read-only check, or swallows a store read failure or invalid stored
    /// value. Unsupported and stale targets must never read the store. The
    /// production permit runs first.
    @Test(arguments: ["missingPane", "codex", "shell", "apiChat", "closedWindow", "wrongWindow",
                      "registryReadOnly", "readFailure", "invalidStoredValue"])
    func beginAndApplyRefuseIneligibleTargets(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let valid = try f.capture()
        var paneID = f.a.id
        var windowID = f.window
        let expected: ClaudeAutoCompactionError
        switch arm {
        case "missingPane":
            paneID = PaneID()
            try #require(f.workspace.runtime(id: paneID) == nil)
            expected = .paneGone
        case "codex":
            paneID = f.codex.id
            guard case .terminal(let current)? = f.workspace.runtime(id: paneID) else {
                Issue.record("fixture: the Codex pane must resolve a terminal runtime")
                return
            }
            try #require(current.cli == .codex)
            expected = .unsupportedPane
        case "shell":
            let session = f.workspace.openPane(projectID: nil, folderPath: f.a.identity.folderPath,
                displayName: "Shell runtime", workstreamID: f.workstream, cli: .shell, select: false)
            paneID = session.id
            try #require(session.state == .running && f.workspace.runtime(id: paneID)?.id == paneID)
            expected = .unsupportedPane
        case "apiChat":
            let record = PaneRecord(workstreamId: f.workstream, projectId: nil,
                folderPath: f.a.identity.folderPath, displayName: "API chat runtime",
                cli: .claude, kind: .apiChat, ordinal: 3)
            _ = try f.owners.insertPane(record)
            f.workspace.workstreams.load()
            paneID = record.id
            guard let runtime = f.workspace.runtime(id: paneID) else {
                Issue.record("fixture: the API-chat row must resolve a runtime")
                return
            }
            if case .terminal = runtime {
                Issue.record("fixture: an API-chat row must not resolve a terminal runtime")
                return
            }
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
            f.owners.nextLoadAllError = ClaudeAutoCompactionError.persistenceFailed
            f.workspace.workstreams.load()
            try #require(f.workspace.workstreams.isReadOnly)
            expected = .readOnly
        case "readFailure":
            f.settings.readFailure = .persistenceFailed
            expected = .persistenceFailed
        default:
            f.settings.readFailure = .invalidStoredValue
            expected = .invalidStoredValue
        }
        let reads = f.settings.reads.count
        let target = ClaudeAutoCompactionEditTarget(id: UUID(), paneID: paneID, windowID: windowID,
            generation: valid.generation, sessionID: valid.sessionID,
            originalWindowTokens: valid.originalWindowTokens, displayName: valid.displayName)

        #expect(f.workspace.beginClaudeAutoCompactionEdit(paneID: paneID, inWindow: windowID) == .failure(expected))
        // A failed read at begin is also supplied at apply's persistence
        // boundary, so a captured editor fails closed there too.
        if arm == "readFailure" || arm == "invalidStoredValue" { f.settings.writeFailure = expected }
        #expect(f.workspace.applyClaudeAutoCompaction(target, windowTokens: 200_000) == .failure(expected))

        #expect(f.settings.writes.isEmpty && f.settings.values[f.a.id] == nil)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(f.codexSettings.reads.isEmpty && f.codexSettings.attempts.isEmpty)
        if arm != "readFailure" && arm != "invalidStoredValue" {
            #expect(f.settings.reads.count == reads && f.settings.attempts.isEmpty)
        }
    }

    /// R29, SP4. Fails if PaneWorkspace.applyClaudeAutoCompaction calls
    /// `pane.restart()` before `setOverride` (a signal is recorded before
    /// commit), omits the restart, spawns before the child terminates, posts
    /// a notice on the restarted path, writes another window's notice, or if
    /// the respawn does not resume the same ID with `--autocompact 200000`.
    @Test func saveCommitsBeforeRestartAndRespawnCarriesWindow() async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        let generation = f.a.generation
        f.workspace.windows.setPaneActionNotice(inWindow: f.window, to: "old local notice")
        f.workspace.windows.setPaneActionNotice(inWindow: f.otherWindow, to: "other window notice")
        let target = try f.capture()
        try #require(target.originalWindowTokens == nil && target.sessionID == id)

        try f.requireApply(target, value: 200_000, outcome: .restarted)

        try #require(f.settings.writes.count == 1)
        let write = try #require(f.settings.writes.first)
        #expect(write.paneID == f.a.id && write.value == 200_000 && write.expected == nil)
        #expect(write.sessionID == id)
        #expect(write.signalsBeforeCommit == 0 && write.startsBeforeCommit == 1)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        #expect(f.port.signals.map(\.generation) == [generation])
        #expect(f.a.state == .terminating(intent: .restart))
        #expect(f.port.startedRequests.count == 1)
        #expect(f.notice(f.window) == nil)
        #expect(f.notice(f.otherWindow) == "other window notice")

        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        try #require(f.port.startedRequests.count == 1, "termination callback must defer respawn")
        await F.settle { f.a.state == .running }
        _ = try F.resumeRequest(f, count: 2, value: "200000")
        #expect(f.a.claudeSessionID == id)
    }

    /// R30. Fails if apply gates the restart on the attention state (an
    /// active turn) or on the hook channel being available.
    @Test(arguments: ["activeTurn", "unavailableHooks"])
    func busyAndUnavailableHooksStillRestartImmediately(arm: String) throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        if arm == "activeTurn" {
            f.a.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", sessionID: id, promptID: "b4-active"))
            try #require(f.a.attentionSignal.activePromptID == "b4-active")
            try #require(f.a.attention == .working)
        } else {
            guard case .unavailable = f.a.hookChannelState else {
                Issue.record("fixture: no listener must produce an unavailable hook channel")
                return
            }
        }
        let target = try f.capture()

        try f.requireApply(target, value: 200_000, outcome: .restarted)

        let write = try #require(f.settings.writes.first)
        #expect(write.signalsBeforeCommit == 0 && write.value == 200_000)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        #expect(f.a.state == .terminating(intent: .restart))
        #expect(f.a.claudeSessionID == id)
    }

    /// R31. Fails if apply restarts or resumes dormant and resume-failed
    /// panes, posts a different notice (or posts it in the key window), or
    /// if the next explicit Resume does not carry the saved window.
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

        try f.requireApply(target, value: 200_000, outcome: .savedForNextStart(.inactivePane))

        #expect(f.a.state == previousState && f.a.claudeSessionID == id)
        #expect(f.settings.values[f.a.id] == 200_000)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == starts)
        #expect(f.notice(f.window) == Self.inactiveNotice)
        #expect(f.notice(f.otherWindow) == nil)
        f.a.resume()
        _ = try F.resumeRequest(f, count: starts + 1, value: "200000")
        #expect(f.a.claudeSessionID == id)
    }

    /// R32. Fails if apply starts a pane that has not had its first layout
    /// (calling attemptSpawn or restart), posts a different notice, or if
    /// the natural first spawn does not carry `--autocompact 200000` before
    /// its minted `--session-id`.
    @Test(arguments: ["idle", "awaitingGeometry"])
    func prestartSaveWaitsForNaturalFirstSpawn(arm: String) throws {
        try F.requirePermit()
        let f = try F.make(running: false, geometry: false)
        defer { f.finish() }
        let fresh = f.workspace.openPane(projectID: nil, folderPath: f.a.identity.folderPath,
            displayName: "Fresh", workstreamID: f.workstream, cli: .claude, select: false)
        let port = try #require(fresh.port as? FakeChildProcessPort)
        let container = NSView(frame: .zero)
        if arm == "awaitingGeometry" { fresh.attach(to: container) }
        try #require(fresh.state == (arm == "idle" ? .idle : .awaitingGeometry))
        try #require(port.startedRequests.isEmpty && fresh.claudeSessionID == nil)
        let target = try f.capture(fresh)

        try f.requireApply(target, value: 200_000, outcome: .savedForNextStart(.beforeFirstStart))

        #expect(port.startedRequests.isEmpty && port.signals.isEmpty)
        #expect(f.notice(f.window) == Self.firstStartNotice)
        f.workspace.contentSizeDidChange(windowID: f.window, size: CGSize(width: 1200, height: 720))
        _ = try F.freshRequest(fresh, port: port, count: 1, value: "200000")
    }

    /// R33 (with an ID). Fails if apply's restart dispatch drops exited,
    /// ioError or preflightFailed, or clears the value or the conversation
    /// ID when a restart fails preflight again (the retry would go fresh or
    /// lose the window).
    @Test(arguments: ["exited", "ioError", "preflightFailed", "preflightFailsAgain"])
    func exitedPanesRestartWithSavedID(arm: String) throws {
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

        try f.requireApply(target, value: 200_000, outcome: .restarted)

        #expect(f.a.claudeSessionID == id && f.settings.values[f.a.id] == 200_000)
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
        _ = try F.resumeRequest(f, count: 2, value: "200000")
        #expect(f.a.claudeSessionID == id)
    }

    /// R33 (without an ID). Fails if apply restarts a preflight-failed pane
    /// that has no conversation ID (it would mint a fresh session), posts a
    /// different notice, or loses the value: the later Restart must launch
    /// fresh with `--autocompact 200000` before its minted `--session-id`.
    @Test func preflightFailedWithoutIDSavesForNextStart() throws {
        try F.requirePermit()
        let f = try F.make(hasSessionID: false, running: false)
        defer { f.finish() }
        try #require(f.a.claudeSessionID == nil && f.a.state == .dormant)
        try FileManager.default.removeItem(atPath: f.a.identity.folderPath)
        f.a.resume()
        guard case .preflightFailed = f.a.state else {
            Issue.record("fixture: removed folder must fail production preflight before any mint")
            return
        }
        let failedState = f.a.state
        try #require(f.a.claudeSessionID == nil && f.port.startedRequests.isEmpty)
        let target = try f.capture()
        try #require(target.sessionID == nil)

        try f.requireApply(target, value: 200_000, outcome: .savedForNextStart(.missingConversationID))

        #expect(f.settings.values[f.a.id] == 200_000)
        #expect(f.port.startedRequests.isEmpty && f.port.signals.isEmpty)
        #expect(f.a.state == failedState && f.a.claudeSessionID == nil)
        #expect(f.notice(f.window) == Self.missingIDNotice)
        #expect(f.notice(f.otherWindow) == nil)
        try FileManager.default.createDirectory(atPath: f.a.identity.folderPath, withIntermediateDirectories: true)
        f.a.restart()
        _ = try F.freshRequest(f.a, port: f.port, count: 1, value: "200000")
    }

    /// R34. Fails if Use Claude Default restarts before deleting the row,
    /// deletes every pane's row (B's 500000 must survive), or the respawn
    /// keeps a cached `--autocompact`.
    @Test func useClaudeDefaultCommitsRemovalThenRestarts() async throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        f.settings.values[f.a.id] = 200_000
        f.settings.values[f.b.id] = 500_000
        let target = try f.capture()
        try #require(target.originalWindowTokens == 200_000)

        try f.requireApply(target, value: nil, outcome: .restarted)

        let write = try #require(f.settings.writes.last)
        #expect(write.value == nil && write.expected == 200_000)
        #expect(write.signalsBeforeCommit == 0)
        #expect(f.settings.values[f.a.id] == nil && f.settings.values[f.b.id] == 500_000)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }
        _ = try F.resumeRequest(f, count: 2, value: nil)
    }

    /// R35. Fails if apply restarts in a defer or catch, swallows the
    /// store's typed error, ignores WorkstreamRegistry.isReadOnly, or posts
    /// a notice on failure.
    @Test(arguments: ["writeFailure", "storeReadOnly", "registryReadOnly"])
    func failedSaveNeverSignals(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        f.settings.values[f.a.id] = 200_000
        f.workspace.windows.setPaneActionNotice(inWindow: f.window, to: "prior notice")
        let target = try f.capture()
        let id = f.a.claudeSessionID
        let expected: ClaudeAutoCompactionError
        if arm == "registryReadOnly" {
            f.owners.nextLoadAllError = ClaudeAutoCompactionError.persistenceFailed
            f.workspace.workstreams.load()
            try #require(f.workspace.workstreams.isReadOnly)
            expected = .readOnly
        } else {
            expected = arm == "storeReadOnly" ? .readOnly : .persistenceFailed
            f.settings.writeFailure = expected
        }

        #expect(f.workspace.applyClaudeAutoCompaction(target, windowTokens: 300_000) == .failure(expected))

        #expect(f.settings.values[f.a.id] == 200_000 && f.settings.writes.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(f.a.state == .running && f.a.claudeSessionID == id)
        #expect(f.notice(f.window) == "prior notice")
        if arm == "registryReadOnly" { #expect(f.settings.attempts.isEmpty) }
        else { #expect(f.settings.attempts == [f.a.id]) }
    }

    /// R36, SP1. Fails if apply omits its own window-range check (the Codex
    /// `> 0` rule would pass 99999 and 1000001 to the store). The recording
    /// store's independent guard would also refuse, so zero store attempts
    /// is the discriminating assertion.
    @Test(arguments: [Int64(99_999), Int64(1_000_001)])
    func directApplyRefusesOutOfRangeBeforePersistence(value: Int64) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let target = try f.capture()

        #expect(f.workspace.applyClaudeAutoCompaction(target, windowTokens: value) == .failure(.outOfRange))

        #expect(f.settings.attempts.isEmpty && f.settings.writes.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
    }

    /// R37, R38, SP4. Fails if apply drops its generation, runtime
    /// conversation or durable conversation compare (the durable arm changes
    /// only the store's owner, so only `expectedSessionID` at the store
    /// catches it), its open-window or hosting-window checks, its
    /// active-runtime lookup, its record lookup or CLI check, or upgrades a
    /// stop or close intent to a restart.
    @Test(arguments: ["generation", "runtimeConversation", "durableConversation", "movedWorkstream", "movedPane",
                      "closedWindow", "removedPane", "closedRuntime", "stopping", "restarting",
                      "missingOwner", "changedOwnerKind"])
    func staleTargetsRefuseWithoutEffects(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        f.settings.values[f.a.id] = 200_000
        let target = try f.capture()
        let expected: ClaudeAutoCompactionError
        var reachesStore = false
        switch arm {
        case "generation":
            f.a.stop()
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
            try #require(f.a.state == .dormant)
            f.a.resume()
            try #require(f.a.state == .running && f.a.generation != target.generation)
            try #require(f.a.claudeSessionID == target.sessionID)
            expected = .staleTarget
        case "runtimeConversation":
            let replacement = UUID()
            try #require(f.a.adoptLiveConversationID(replacement))
            try #require(f.a.claudeSessionID == replacement && f.a.generation == target.generation)
            expected = .staleTarget
        case "durableConversation":
            try f.owners.updatePaneSessionID(id: f.a.id, to: UUID())
            try #require(f.owners.panes.first(where: { $0.id == f.a.id })?.claudeSessionId != target.sessionID)
            try #require(f.a.claudeSessionID == target.sessionID)
            expected = .staleTarget
            reachesStore = true
        case "movedWorkstream":
            f.workspace.windows.host(workstream: f.workstream, in: f.otherWindow)
            try #require(f.workspace.windows.window(hosting: f.workstream) == f.otherWindow)
            expected = .staleTarget
        case "movedPane":
            f.workspace.movePane(id: f.a.id, toWorkstream: f.destination)
            try #require(f.a.workstreamID == f.destination)
            try #require(f.workspace.windows.window(hosting: f.destination) == f.otherWindow)
            expected = .staleTarget
        case "closedWindow":
            f.workspace.windows.closeWindow(f.window)
            try #require(!f.workspace.windows.openWindowIDs.contains(f.window))
            expected = .staleTarget
        case "removedPane":
            f.workspace.closePane(id: f.a.id)
            try #require(f.workspace.runtime(id: f.a.id) == nil)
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
        case "missingOwner":
            try f.owners.removePane(id: f.a.id)
            f.workspace.workstreams.load()
            try #require(f.workspace.runtime(id: f.a.id)?.id == f.a.id)
            try #require(f.workspace.workstreams.panesByWorkstream[f.workstream]?.contains(where: { $0.id == f.a.id }) == false)
            expected = .paneGone
        default:
            let old = try #require(f.owners.panes.first(where: { $0.id == f.a.id }))
            try f.owners.removePane(id: old.id)
            let replacement = PaneRecord(id: old.id, workstreamId: old.workstreamId,
                projectId: old.projectId, folderPath: old.folderPath, displayName: old.displayName,
                claudeSessionId: old.claudeSessionId, cli: .codex, ordinal: old.ordinal)
            _ = try f.owners.insertPane(replacement)
            f.workspace.workstreams.load()
            try #require(f.a.cli == .claude && f.owners.panes.first(where: { $0.id == f.a.id })?.cli == .codex)
            expected = .unsupportedPane
        }
        let signals = f.port.signals.count
        let state = f.a.state
        let starts = f.port.startedRequests.count

        #expect(f.workspace.applyClaudeAutoCompaction(target, windowTokens: 300_000) == .failure(expected))

        #expect(f.settings.writes.isEmpty && f.settings.values[f.a.id] == 200_000)
        #expect(f.settings.attempts.count == (reachesStore ? 1 : 0))
        #expect(f.port.signals.count == signals && f.port.startedRequests.count == starts)
        #expect(f.a.state == state)
    }

    /// R39, SP5 (real database). Fails if duplicatePane copies the override
    /// (the duplicate's row count would be 1 and its first argv would carry
    /// the flag), or if Start Fresh deletes or ignores the row (its fresh
    /// argv must carry `--autocompact 200000` before the new minted ID).
    /// The sibling's 500000 row is a surviving control.
    @Test(arguments: ["duplicate", "samePaneFresh"])
    func duplicateDefaultsButStartFreshKeepsOverride(arm: String) async throws {
        let r = try await F.makeRealDatabase()
        defer { r.finish() }
        let window = PerWindowWorkspaceFixture.openWindow(r.workspace, hosting: [r.workstreamID], key: true)
        let session = try #require(r.workspace.panes.first(where: { $0.id == r.record.id }))
        try #require(session.state == .dormant)
        let begin = r.workspace.beginClaudeAutoCompactionEdit(paneID: r.record.id, inWindow: window)
        guard case .success(let target) = begin else {
            Issue.record("real-database begin must accept the restored Claude pane; got \(begin)")
            return
        }
        try #require(r.workspace.applyClaudeAutoCompaction(target, windowTokens: 200_000) == .success(.savedForNextStart(.inactivePane)))
        let sql = "SELECT windowTokens FROM paneClaudeAutoCompaction WHERE paneId='\(D.lower(r.record.id))';"
        try #require(try await D.query(r.url, sql) == "200000")

        if arm == "duplicate" {
            let duplicate = try #require(r.workspace.duplicatePane(id: session.id))
            let port = try #require(duplicate.port as? FakeChildProcessPort)
            try #require(duplicate.id != r.record.id && duplicate.state == .running)
            let request = try #require(port.startedRequests.first)
            #expect(D.windowValues(request.arguments).isEmpty)
            #expect(try await D.query(r.url,
                "SELECT count(*) FROM paneClaudeAutoCompaction WHERE paneId='\(D.lower(duplicate.id))';") == "0")
        } else {
            let oldID = try #require(session.claudeSessionID)
            session.startFreshSession()
            let port = try #require(session.port as? FakeChildProcessPort)
            let request = try F.freshRequest(session, port: port, count: 1, value: "200000")
            #expect(session.id == r.record.id && session.claudeSessionID != oldID)
            #expect(!request.arguments.contains(oldID.uuidString))
        }
        #expect(try await D.query(r.url, sql) == "200000")
        #expect(try await D.query(r.url,
            "SELECT windowTokens FROM paneClaudeAutoCompaction WHERE paneId='\(D.lower(r.sibling.id))';") == "500000")
        #expect(try await D.query(r.url, "SELECT count(*) FROM paneClaudeAutoCompaction;") == "2")
    }

    /// R40, SP9. Fails if the feature adds its own respawn task that ignores
    /// the current intent, or if handleTermination's deferred intent switch
    /// is bypassed: a close, stop or quit after the save-triggered
    /// termination must win, with exactly one start and the value kept. The
    /// control proves the same steps without the later action respawn with
    /// the value.
    @Test(arguments: ["close", "stop", "quit"])
    func laterIntentWinsInSaveRestartGap(arm: String) async throws {
        let control = try F.make()
        defer { control.finish() }
        try control.requireApply(try control.capture(), value: 200_000, outcome: .restarted)
        control.port.simulateTermination(generation: control.a.generation, rawWaitStatus: 0)
        await F.settle { control.a.state == .running }
        _ = try F.resumeRequest(control, count: 2, value: "200000")

        let f = try F.make()
        defer { f.finish() }
        try f.requireApply(try f.capture(), value: 200_000, outcome: .restarted)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        try #require(f.a.state == .terminating(intent: .restart))
        try #require(!f.port.isRunning && f.port.startedRequests.count == 1)
        switch arm {
        case "close": f.workspace.closePane(id: f.a.id)
        case "stop": f.a.stop()
        default: f.workspace.terminateAllForApplicationQuit()
        }
        let finalState: PaneSessionState = arm == "stop" ? .dormant : .closed
        await F.settle { f.a.state == finalState }
        try #require(f.a.state == finalState, "the deferred production task must resolve the newer intent")
        for _ in 0..<20 { await Task.yield() }
        #expect(f.port.startedRequests.count == 1 && !f.port.isRunning)
        #expect(f.settings.values[f.a.id] == 200_000)
        if arm == "close" { #expect(f.workspace.sessionForTesting(id: f.a.id) == nil) }
    }

    /// R41. Fails if begin reuses a presentation ID or caches one target,
    /// or if apply writes without the `expectedWindowTokens` compare (the
    /// second presentation's stale 300000 would replace 500000), or writes
    /// during begin.
    @Test func twoPresentationsFirstSaveWins() throws {
        try F.requirePermit()
        let f = try F.make(running: false)
        defer { f.finish() }
        f.settings.values[f.a.id] = 200_000
        let first = try f.begin()
        let second = try f.begin()
        #expect(first.id != second.id && first.paneID == second.paneID)
        #expect(first.originalWindowTokens == 200_000 && second.originalWindowTokens == 200_000)
        try #require(f.settings.writes.isEmpty && f.settings.attempts.isEmpty)
        try f.requireApply(first, value: 500_000, outcome: .savedForNextStart(.inactivePane))

        #expect(f.workspace.applyClaudeAutoCompaction(second, windowTokens: 300_000) == .failure(.staleTarget))

        #expect(f.settings.values[f.a.id] == 500_000 && f.settings.writes.count == 1)
        let reopened = try f.begin()
        #expect(reopened.id != first.id && reopened.id != second.id)
        #expect(reopened.originalWindowTokens == 500_000)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.isEmpty)
    }

    /// R42, SP10. Fails if the Claude apply writes through the Codex store,
    /// the Codex apply writes through the Claude store, or either restarts
    /// the other CLI's pane. The Codex path is existing production code.
    @Test func codexAndClaudeEditorsWriteOnlyTheirOwnStores() throws {
        let f = try F.make()
        defer { f.finish() }
        let codexPort = try #require(f.codex.port as? FakeChildProcessPort)
        try #require(f.codex.state == .dormant && codexPort.startedRequests.isEmpty)
        let codexBegin = f.workspace.beginCodexAutoCompactionEdit(paneID: f.codex.id, inWindow: f.window)
        guard case .success(let codexTarget) = codexBegin else {
            Issue.record("the existing Codex begin must accept the Codex pane; got \(codexBegin)")
            return
        }
        try #require(f.workspace.applyCodexAutoCompaction(codexTarget, tokenLimit: 3000) == .success(.savedForNextStart(.inactivePane)))
        try #require(f.codexSettings.values[f.codex.id] == 3000)

        try f.requireApply(try f.capture(), value: 200_000, outcome: .restarted)

        #expect(f.settings.values == [f.a.id: 200_000])
        #expect(f.settings.writes.count == 1 && f.settings.attempts == [f.a.id])
        #expect(f.codexSettings.values == [f.codex.id: 3000])
        #expect(f.codexSettings.writes.count == 1)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        #expect(codexPort.signals.isEmpty && codexPort.startedRequests.isEmpty)
        #expect(f.codex.state == .dormant)
    }

    /// R43. Fails if a conversation-ID change (the `/clear` adoption path,
    /// `adoptLiveConversationID`, which persists through the workspace)
    /// deletes or re-keys the override, or if the next restart resumes the
    /// old ID or drops the flag.
    @Test func clearAdoptionKeepsWindowForNewConversation() async throws {
        let f = try F.make()
        defer { f.finish() }
        let oldID = try #require(f.a.claudeSessionID)
        try f.requireApply(try f.capture(), value: 200_000, outcome: .restarted)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }
        _ = try F.resumeRequest(f, count: 2, value: "200000")

        let newID = UUID()
        try #require(newID != oldID)
        try #require(f.a.adoptLiveConversationID(newID), "premise: the adoption persisted")
        try #require(f.a.claudeSessionID == newID)
        try #require(f.owners.panes.first(where: { $0.id == f.a.id })?.claudeSessionId == newID)
        #expect(f.settings.values[f.a.id] == 200_000)

        f.a.restart()
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }
        let request = try F.resumeRequest(f, count: 3, value: "200000")
        #expect(!request.arguments.contains(oldID.uuidString))
    }

    /// R56 (real database, superseded). Fails if begin omits its
    /// `database.isReadOnly` check, or if spawn-time reads stop applying the
    /// existing table on a read-only database: the restored pane must still
    /// resume with the seeded `--autocompact 200000`.
    @Test func supersededDatabaseRefusesEditsButSpawnsApplyStoredWindow() async throws {
        let r = try await F.makeRealDatabase(seed: 200_000, supersede: true)
        defer { r.finish() }
        let window = PerWindowWorkspaceFixture.openWindow(r.workspace, hosting: [r.workstreamID], key: true)
        let session = try #require(r.workspace.panes.first(where: { $0.id == r.record.id }))
        let port = try #require(session.port as? FakeChildProcessPort)
        try #require(session.state == .dormant)

        // The read-only check precedes every window check, so this window
        // (whose hosting a read-only registry refuses) cannot mask it.
        #expect(r.workspace.beginClaudeAutoCompactionEdit(paneID: r.record.id, inWindow: window) == .failure(.readOnly))

        CodexAutoCompactionSpawnFixture.layOut(session)
        try #require(session.state == .dormant && port.startedRequests.isEmpty, "premise: layout never auto-resumes")
        session.resume()
        _ = try F.resumeRequest(session, port: port, count: 1, value: "200000")
        #expect(try await D.query(r.url,
            "SELECT windowTokens FROM paneClaudeAutoCompaction WHERE paneId='\(D.lower(r.record.id))';") == "200000")
    }

    /// R60. Fails if begin or spawn keys the value by display name or
    /// workstream rather than PaneID: after a rename and a move into a
    /// workstream hosted by the other window, begin there must read 200000
    /// and the next Resume must carry it.
    @Test func valueFollowsPaneIDAcrossRenameAndMove() throws {
        try F.requirePermit()
        let f = try F.make(running: false)
        defer { f.finish() }
        try f.requireApply(try f.capture(), value: 200_000, outcome: .savedForNextStart(.inactivePane))
        try f.workspace.workstreams.renamePanes([f.a.id: "Renamed pane"])
        f.workspace.movePane(id: f.a.id, toWorkstream: f.destination)
        try #require(f.a.workstreamID == f.destination)
        try #require(f.workspace.windows.window(hosting: f.destination) == f.otherWindow)

        let moved = f.workspace.beginClaudeAutoCompactionEdit(paneID: f.a.id, inWindow: f.otherWindow)
        guard case .success(let target) = moved else {
            Issue.record("begin in the pane's new hosting window must succeed; got \(moved)")
            return
        }
        #expect(target.paneID == f.a.id && target.windowID == f.otherWindow)
        #expect(target.originalWindowTokens == 200_000)
        #expect(target.displayName == "Renamed pane")
        #expect(f.workspace.beginClaudeAutoCompactionEdit(paneID: f.a.id, inWindow: f.window) == .failure(.staleTarget))
        f.workspace.contentSizeDidChange(windowID: f.otherWindow, size: CGSize(width: 800, height: 600))
        f.a.resume()
        _ = try F.resumeRequest(f, count: 1, value: "200000")
    }
}
