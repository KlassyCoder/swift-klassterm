import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

/// B4a and B4b support for Codex network access. The recording store
/// records effects and answers launches from its own literal table; it never
/// substitutes for production begin/apply, runtime lookup, window targeting,
/// restart or the spawn read (which reaches it only through the wire
/// closure). The workspace also carries a Claude pane and a Codex compaction
/// recording store, so the cross-CLI and cross-table rows run in one real
/// workspace.
@MainActor
enum CodexNetworkAccessWorkspaceFixture {
    /// Argv literals written by hand, never built from
    /// `CodexNetworkAccessPolicy` or its `configKey`.
    static let onValue = "sandbox_workspace_write.network_access=true"
    static let offValue = "sandbox_workspace_write.network_access=false"
    static let compactionValue = "model_auto_compact_token_limit=3000"

    @MainActor
    final class RecordingStore: CodexNetworkAccessStore {
        nonisolated struct Write {
            let paneID: PaneID
            let setting: CodexNetworkAccessPaneSetting
            let expected: CodexNetworkAccessPaneSetting
            let sessionID: UUID?
            let signalsBeforeCommit: Int
            let startsBeforeCommit: Int
        }

        nonisolated struct Replacement {
            let paneID: PaneID
            let setting: CodexNetworkAccessPaneSetting
            let expectedStoredLiteral: String
            let sessionID: UUID?
            let signalsBeforeCommit: Int
            let startsBeforeCommit: Int
        }

        let owners: FakeWorkstreamStore
        /// Explicit pane values. No entry (or `.useDefault`) is Default.
        var values: [PaneID: CodexNetworkAccessPaneSetting] = [:]
        /// A pane's invalid cell as its SQLite `quote()` text. It shadows
        /// `values` the way an unreadable row does in the real store.
        var storedInvalid: [PaneID: String] = [:]
        /// The global. `.valid(.codexSettings)` is the NULL initial value.
        var defaultValue: CodexNetworkAccessStoredDefault = .valid(.codexSettings)
        var readFailure: CodexNetworkAccessError?
        var defaultReadFailure: CodexNetworkAccessError?
        var resolveFailure: CodexNetworkAccessError?
        var writeFailure: CodexNetworkAccessError?
        var defaultWriteFailure: CodexNetworkAccessError?
        var effectCounts: (() -> (signals: Int, starts: Int))?
        private(set) var reads: [PaneID] = []
        private(set) var defaultReads = 0
        private(set) var resolves: [PaneID] = []
        private(set) var attempts: [PaneID] = []
        private(set) var writes: [Write] = []
        private(set) var replaceAttempts: [PaneID] = []
        private(set) var replacements: [Replacement] = []
        private(set) var defaultWriteAttempts: [CodexNetworkAccessMode] = []
        private(set) var defaultWrites: [CodexNetworkAccessMode] = []

        init(owners: FakeWorkstreamStore) { self.owners = owners }

        /// The pane's current readable setting; absence is Default.
        func current(_ id: PaneID) -> CodexNetworkAccessPaneSetting { values[id] ?? .useDefault }

        func readPaneSetting(paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting {
            reads.append(paneID)
            if let readFailure { throw readFailure }
            _ = try owner(paneID)
            if let literal = storedInvalid[paneID] { return .invalid(storedLiteral: literal) }
            return .valid(current(paneID))
        }

        func readDefault() throws -> CodexNetworkAccessStoredDefault {
            defaultReads += 1
            if let defaultReadFailure { throw defaultReadFailure }
            return defaultValue
        }

        /// The plan's effective-value table written out independently of
        /// `CodexNetworkAccessPolicy.effective`: an explicit pane wins and
        /// never reads the global; a Default pane follows a valid global.
        func resolveLaunch(paneID: PaneID) throws -> CodexNetworkAccessLaunch {
            resolves.append(paneID)
            if let resolveFailure { throw resolveFailure }
            _ = try owner(paneID)
            if storedInvalid[paneID] != nil { throw CodexNetworkAccessError.invalidStoredValue }
            switch current(paneID) {
            case .on:
                return CodexNetworkAccessLaunch(mode: .on, followedDefault: false)
            case .off:
                return CodexNetworkAccessLaunch(mode: .off, followedDefault: false)
            case .useDefault:
                switch defaultValue {
                case .valid(let mode): return CodexNetworkAccessLaunch(mode: mode, followedDefault: true)
                case .invalid: throw CodexNetworkAccessError.invalidDefaultValue
                }
            }
        }

        func setPaneSetting(paneID: PaneID, _ setting: CodexNetworkAccessPaneSetting,
                            expected: CodexNetworkAccessPaneSetting, expectedSessionID: UUID?) throws {
            attempts.append(paneID)
            if let writeFailure { throw writeFailure }
            let record = try owner(paneID)
            guard record.claudeSessionId == expectedSessionID else { throw CodexNetworkAccessError.staleTarget }
            // The real store cannot compare against a cell it cannot read.
            if storedInvalid[paneID] != nil { throw CodexNetworkAccessError.invalidStoredValue }
            guard current(paneID) == expected else { throw CodexNetworkAccessError.staleTarget }
            let counts = effectCounts?() ?? (signals: 0, starts: 0)
            values[paneID] = setting == .useDefault ? nil : setting
            writes.append(Write(paneID: paneID, setting: setting, expected: expected, sessionID: expectedSessionID,
                                signalsBeforeCommit: counts.signals, startsBeforeCommit: counts.starts))
        }

        func replaceInvalidPaneSetting(paneID: PaneID, _ setting: CodexNetworkAccessPaneSetting,
                                       expectedStoredLiteral: String, expectedSessionID: UUID?) throws {
            replaceAttempts.append(paneID)
            if let writeFailure { throw writeFailure }
            let record = try owner(paneID)
            guard record.claudeSessionId == expectedSessionID,
                  storedInvalid[paneID] == expectedStoredLiteral else { throw CodexNetworkAccessError.staleTarget }
            let counts = effectCounts?() ?? (signals: 0, starts: 0)
            storedInvalid[paneID] = nil
            values[paneID] = setting == .useDefault ? nil : setting
            replacements.append(Replacement(paneID: paneID, setting: setting,
                                            expectedStoredLiteral: expectedStoredLiteral, sessionID: expectedSessionID,
                                            signalsBeforeCommit: counts.signals, startsBeforeCommit: counts.starts))
        }

        func setDefault(_ mode: CodexNetworkAccessMode) throws {
            defaultWriteAttempts.append(mode)
            if let defaultWriteFailure { throw defaultWriteFailure }
            defaultValue = .valid(mode)
            defaultWrites.append(mode)
        }

        private func owner(_ id: PaneID) throws -> PaneRecord {
            guard let record = owners.panes.first(where: { $0.id == id }) else { throw CodexNetworkAccessError.paneGone }
            guard record.cli == .codex && record.kind == .terminal else { throw CodexNetworkAccessError.unsupportedPane }
            return record
        }
    }

    // Nested types do not inherit an enclosing type's actor isolation in
    // KlassTermTests. Keep every fixture touching the app explicitly isolated.
    @MainActor
    struct Workspace {
        let workspace: PaneWorkspace
        let owners: FakeWorkstreamStore
        let settings: RecordingStore
        let compaction: CodexAutoCompactionWorkspaceFixture.RecordingStore
        let window: WindowID
        let otherWindow: WindowID
        let workstream: WorkstreamID
        let destination: WorkstreamID
        /// Codex panes sharing folder and display name.
        let a: PaneSession
        let b: PaneSession
        /// A dormant Claude pane in the same workstream and window.
        let claude: PaneSession
        let port: FakeChildProcessPort
        /// B4b: extra dormant Codex panes (each with a conversation ID) in
        /// the same workstream, in ordinal order. Empty unless `make` is
        /// asked for them.
        var extras: [PaneSession] = []

        func fakePort(_ session: PaneSession) throws -> FakeChildProcessPort {
            try #require(session.port as? FakeChildProcessPort, "fixture: every pane uses the fake port")
        }

        /// Resumes a dormant Codex pane through production and proves it ran.
        func start(_ session: PaneSession) throws {
            let port = try fakePort(session)
            let starts = port.startedRequests.count
            try #require(session.state == .dormant, "fixture: start resumes a dormant pane")
            session.resume()
            try #require(session.state == .running && port.isRunning && port.startedRequests.count == starts + 1)
        }

        /// Inputs at the editor/apply boundary, derived from real current
        /// fixture state, never from production begin, so each apply test
        /// reaches the apply stub on its own. A pane with a `storedInvalid`
        /// cell captures a flagged target (no original setting, the literal).
        func capture(_ session: PaneSession? = nil) throws -> CodexNetworkAccessEditTarget {
            let session = session ?? a
            let record = try #require(workspace.workstreams.panesByWorkstream[session.workstreamID]?.first(where: { $0.id == session.id }))
            guard case .terminal(let current)? = workspace.runtime(id: session.id) else {
                Issue.record("fixture: captured target must resolve a current terminal runtime")
                throw CancellationError()
            }
            try #require(current === session && record.claudeSessionId == session.claudeSessionID)
            try #require(current.cli == .codex && record.cli == .codex)
            try #require(workspace.windows.openWindowIDs.contains(window))
            try #require(workspace.windows.window(hosting: record.workstreamId) == window)
            let literal = settings.storedInvalid[record.id]
            let defaultMode: CodexNetworkAccessMode?
            switch settings.defaultValue {
            case .valid(let mode): defaultMode = mode
            case .invalid: defaultMode = nil
            }
            return CodexNetworkAccessEditTarget(id: UUID(), paneID: record.id, windowID: window,
                generation: current.generation, sessionID: current.claudeSessionID,
                originalSetting: literal == nil ? settings.current(record.id) : nil,
                displayName: record.displayName, invalidStoredLiteral: literal,
                defaultMode: defaultMode, launched: current.launchedCodexNetworkAccess)
        }

        /// Production begin; a failure is a `#require` failure naming it.
        func begin(_ session: PaneSession? = nil, inWindow windowID: WindowID? = nil) throws -> CodexNetworkAccessEditTarget {
            let session = session ?? a
            let result = workspace.beginCodexNetworkAccessEdit(paneID: session.id, inWindow: windowID ?? window)
            let succeeded: Bool
            switch result {
            case .success: succeeded = true
            case .failure: succeeded = false
            }
            try #require(succeeded, "production begin returned \(result)")
            return try result.get()
        }

        func requireApply(_ target: CodexNetworkAccessEditTarget, setting: CodexNetworkAccessPaneSetting,
                          outcome: CodexNetworkAccessApplyOutcome) throws {
            let result = workspace.applyCodexNetworkAccess(target, setting: setting)
            try #require(result == .success(outcome), "production apply must accept this matching permit; got \(result)")
        }

        func notice(_ window: WindowID) -> String? {
            workspace.presentation(inWindow: window).paneActionNotice
        }

        func finish() {
            for session in workspace.panes + [a, b, claude] + extras {
                session.close()
                if let fake = session.port as? FakeChildProcessPort, fake.isRunning {
                    fake.simulateTermination(generation: fake.currentGeneration, rawWaitStatus: 0)
                }
                for attempt in 1...4 { HookConfigWriter.remove(paneID: session.id, attempt: attempt) }
            }
            workspace.attention.stop()
        }
    }

    /// A running fixture resumes `a` under the store's initial values (every
    /// pane Default, global Use Codex Settings). A test that needs a first
    /// launch under other values passes `running: false`, sets the store,
    /// then calls `start(_:)`. `b` and `claude` stay dormant.
    static func make(hasSessionID: Bool = true, running: Bool = true, geometry: Bool = true,
                     extraCodexPanes: Int = 0) throws -> Workspace {
        let owners = FakeWorkstreamStore()
        let source = try owners.createWorkstream(name: "Network source")
        let destination = try owners.createWorkstream(name: "Network destination")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let a = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                           displayName: "Same label", claudeSessionId: hasSessionID ? UUID() : nil, cli: .codex, ordinal: 0)
        let b = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 1)
        let claude = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                                displayName: "Claude label", claudeSessionId: UUID(), cli: .claude, ordinal: 2)
        let extraRecords = (0..<extraCodexPanes).map { index in
            PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                       displayName: "Extra \(index)", claudeSessionId: UUID(), cli: .codex, ordinal: 3 + index)
        }
        for record in [a, b, claude] + extraRecords { _ = try owners.insertPane(record) }
        let settings = RecordingStore(owners: owners)
        let compaction = CodexAutoCompactionWorkspaceFixture.RecordingStore(owners: owners)
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: owners,
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("network-b4-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0,
            windowStore: FakeWindowStore(), secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), mcpSecureValueStore: InMemorySecureValueStore(),
            codexConfigReader: { _ in nil }, mcpHomeDirectory: TestScratch.root.path,
            codexAutoCompactionStore: compaction,
            codexNetworkAccessStore: settings
        )
        workspace.loadPersistedState()
        try #require((workspace.codexNetworkAccessStore as? RecordingStore) === settings,
                     "premise: the injected network store is the workspace's store")
        try #require((workspace.codexAutoCompactionStore as? CodexAutoCompactionWorkspaceFixture.RecordingStore) === compaction,
                     "premise: the injected compaction store is the workspace's store")
        let session = try #require(workspace.panes.first(where: { $0.id == a.id }))
        let sibling = try #require(workspace.panes.first(where: { $0.id == b.id }))
        let claudeSession = try #require(workspace.panes.first(where: { $0.id == claude.id }))
        var extraSessions: [PaneSession] = []
        for record in extraRecords {
            let extra = try #require(workspace.panes.first(where: { $0.id == record.id }))
            try #require(extra.cli == .codex && extra.state == .dormant, "fixture: an extra Codex pane restores dormant")
            extraSessions.append(extra)
        }
        let port = try #require(session.port as? FakeChildProcessPort)
        let window = workspace.windows.claimWindow()
        let other = workspace.windows.claimWindow()
        workspace.windows.host(workstream: source.id, in: window)
        workspace.windows.host(workstream: destination.id, in: other)
        workspace.windows.noteWindowBecameKey(window)
        if geometry { workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600)) }
        settings.effectCounts = { [weak port] in
            (signals: port?.signals.count ?? 0, starts: port?.startedRequests.count ?? 0)
        }
        try #require(session.cli == .codex && sibling.cli == .codex && claudeSession.cli == .claude)
        try #require(session.state == .dormant && port.startedRequests.isEmpty)
        if running {
            session.resume()
            try #require(session.state == .running && port.isRunning && port.startedRequests.count == 1)
        }
        try #require(session.id != sibling.id && session.displayName == sibling.displayName)
        try #require(session.identity.folderPath == sibling.identity.folderPath)
        try #require(workspace.windows.openWindowIDs.contains(window))
        try #require(workspace.windows.window(hosting: source.id) == window)
        return Workspace(workspace: workspace, owners: owners, settings: settings, compaction: compaction,
                         window: window, otherWindow: other, workstream: source.id, destination: destination.id,
                         a: session, b: sibling, claude: claudeSession, port: port, extras: extraSessions)
    }

    /// The production apply permit that runs before every refusal: a running
    /// Default Codex pane saves On and is signalled once, after the commit.
    static func requirePermit() throws {
        let f = try make()
        defer { f.finish() }
        let target = try f.capture()
        try f.requireApply(target, setting: .on, outcome: .restarted)
        try #require(f.settings.current(f.a.id) == .on && f.settings.writes.count == 1)
        try #require(f.port.signals.map(\.signal) == [SIGTERM])
    }

    /// The flagged permit: a running pane whose cell is `2` is repaired to
    /// Off through the replace and signalled once; the compare-and-set is
    /// never called.
    static func requireFlaggedPermit() throws {
        let f = try make()
        defer { f.finish() }
        f.settings.storedInvalid[f.a.id] = "2"
        let target = try f.capture()
        try #require(target.invalidStoredLiteral == "2" && target.originalSetting == nil)
        try f.requireApply(target, setting: .off, outcome: .restarted)
        try #require(f.settings.current(f.a.id) == .off && f.settings.storedInvalid[f.a.id] == nil)
        try #require(f.settings.replacements.count == 1 && f.settings.attempts.isEmpty)
        try #require(f.port.signals.map(\.signal) == [SIGTERM])
    }

    /// Existing bounded MainActor-yield join from the lifecycle suites.
    /// Callers always require the positive terminal state after it returns.
    static func settle(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
    }

    /// Every argv element naming the sandbox network key.
    static func networkElements(_ args: [String]) -> [String] {
        args.filter { $0.contains("sandbox_workspace_write") }
    }

    static func isolationCount(_ args: [String]) -> Int {
        args.filter { $0 == "--no-daemon" }.count
    }

    /// The latest request of a running Codex `session`. `network` is the
    /// literal `"true"`, `"false"`, or nil for no network element at all
    /// (and, with no compaction override, no `--no-daemon`). `resumeID`
    /// non-nil requires `resume <id>` last; nil requires a fresh launch.
    static func codexRequest(_ session: PaneSession, port: FakeChildProcessPort, count: Int,
                             network: String?, resumeID: UUID?) throws -> ChildSpawnRequest {
        try #require(session.state == .running && port.isRunning, "premise: the spawn reached running")
        try #require(port.startedRequests.count == count, "premise: exact request count")
        let request = try #require(port.startedRequests.last)
        let args = request.arguments
        if let network {
            let pair = ["--no-daemon", "-c", "sandbox_workspace_write.network_access=\(network)"]
            if let resumeID {
                #expect(Array(args.suffix(5)) == pair + ["resume", resumeID.uuidString])
            } else {
                #expect(Array(args.suffix(3)) == pair)
            }
            #expect(networkElements(args) == ["sandbox_workspace_write.network_access=\(network)"])
            #expect(isolationCount(args) == 1)
        } else {
            if let resumeID { #expect(Array(args.suffix(2)) == ["resume", resumeID.uuidString]) }
            #expect(networkElements(args).isEmpty)
            #expect(!args.contains("--no-daemon"))
        }
        if resumeID == nil { #expect(!args.contains("resume")) }
        return request
    }

    // MARK: - Real database

    static func openWindow(_ r: CodexNetworkAccessFixture.RestoredWorkspace) -> WindowID {
        PerWindowWorkspaceFixture.openWindow(r.workspace, hosting: [r.workstreamID], key: true)
    }

    static func finish(_ r: CodexNetworkAccessFixture.RestoredWorkspace) {
        for session in r.workspace.panes {
            session.close()
            if let port = session.port as? FakeChildProcessPort, port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
            for attempt in 1...4 { HookConfigWriter.remove(paneID: session.id, attempt: attempt) }
        }
        r.workspace.attention.stop()
    }
}
