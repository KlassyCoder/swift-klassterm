import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

/// B4 support. The recording store records effects but never substitutes for
/// production begin/apply, runtime lookup, window targeting or restart. The
/// workspace also carries a Codex pane with its own recording store, so the
/// cross-CLI rows (R28, R42) run in one real workspace.
@MainActor
enum ClaudeAutoCompactionWorkspaceFixture {
    @MainActor
    final class RecordingStore: ClaudeAutoCompactionStore {
        nonisolated struct Write {
            let paneID: PaneID
            let value: Int64?
            let expected: Int64?
            let sessionID: UUID?
            let signalsBeforeCommit: Int
            let startsBeforeCommit: Int
        }

        /// Amendment 1: one recorded `replaceInvalidOverride` commit.
        nonisolated struct Replacement {
            let paneID: PaneID
            let value: Int64?
            let expectedStoredLiteral: String
            let sessionID: UUID?
            let signalsBeforeCommit: Int
            let startsBeforeCommit: Int
        }

        let owners: FakeWorkstreamStore
        var values: [PaneID: Int64] = [:]
        /// Amendment 1: a pane's invalid cell, as its SQLite `quote()` text.
        /// It shadows `values` the way an unreadable row does in the real
        /// store: reads and the plain compare-and-set refuse it.
        var storedInvalid: [PaneID: String] = [:]
        var readFailure: ClaudeAutoCompactionError?
        var writeFailure: ClaudeAutoCompactionError?
        var effectCounts: (() -> (signals: Int, starts: Int))?
        private(set) var reads: [PaneID] = []
        private(set) var attempts: [PaneID] = []
        private(set) var writes: [Write] = []
        /// Amendment 1: `readStoredSetting` calls only (each is also in `reads`).
        private(set) var storedSettingReads: [PaneID] = []
        private(set) var replaceAttempts: [PaneID] = []
        private(set) var replacements: [Replacement] = []

        init(owners: FakeWorkstreamStore) { self.owners = owners }

        func readOverride(paneID: PaneID) throws -> Int64? {
            reads.append(paneID)
            if let readFailure { throw readFailure }
            _ = try owner(paneID)
            if storedInvalid[paneID] != nil { throw ClaudeAutoCompactionError.invalidStoredValue }
            return values[paneID]
        }

        func readStoredSetting(paneID: PaneID) throws -> ClaudeAutoCompactionStoredSetting {
            reads.append(paneID)
            storedSettingReads.append(paneID)
            if let readFailure { throw readFailure }
            _ = try owner(paneID)
            if let literal = storedInvalid[paneID] { return .invalid(storedLiteral: literal) }
            if let value = values[paneID] { return .valid(value) }
            return .none
        }

        func replaceInvalidOverride(paneID: PaneID, windowTokens: Int64?, expectedStoredLiteral: String, expectedSessionID: UUID?) throws {
            replaceAttempts.append(paneID)
            if let writeFailure { throw writeFailure }
            // Literal plan range, independent of ClaudeAutoCompactionPolicy.
            guard windowTokens.map({ $0 >= 100_000 && $0 <= 1_000_000 }) ?? true else {
                throw ClaudeAutoCompactionError.outOfRange
            }
            let record = try owner(paneID)
            guard record.claudeSessionId == expectedSessionID,
                  storedInvalid[paneID] == expectedStoredLiteral else { throw ClaudeAutoCompactionError.staleTarget }
            let counts = effectCounts?() ?? (signals: 0, starts: 0)
            storedInvalid[paneID] = nil
            values[paneID] = windowTokens
            replacements.append(Replacement(paneID: paneID, value: windowTokens,
                                            expectedStoredLiteral: expectedStoredLiteral, sessionID: expectedSessionID,
                                            signalsBeforeCommit: counts.signals, startsBeforeCommit: counts.starts))
        }

        func setOverride(paneID: PaneID, windowTokens: Int64?, expectedWindowTokens: Int64?, expectedSessionID: UUID?) throws {
            attempts.append(paneID)
            if let writeFailure { throw writeFailure }
            let record = try owner(paneID)
            // Literal plan range, independent of ClaudeAutoCompactionPolicy.
            guard windowTokens.map({ $0 >= 100_000 && $0 <= 1_000_000 }) ?? true else {
                throw ClaudeAutoCompactionError.outOfRange
            }
            guard record.claudeSessionId == expectedSessionID else { throw ClaudeAutoCompactionError.staleTarget }
            // The real store cannot compare against a cell it cannot read.
            if storedInvalid[paneID] != nil { throw ClaudeAutoCompactionError.invalidStoredValue }
            guard values[paneID] == expectedWindowTokens else { throw ClaudeAutoCompactionError.staleTarget }
            let counts = effectCounts?() ?? (signals: 0, starts: 0)
            values[paneID] = windowTokens
            writes.append(Write(paneID: paneID, value: windowTokens, expected: expectedWindowTokens,
                                sessionID: expectedSessionID, signalsBeforeCommit: counts.signals,
                                startsBeforeCommit: counts.starts))
        }

        private func owner(_ id: PaneID) throws -> PaneRecord {
            guard let record = owners.panes.first(where: { $0.id == id }) else { throw ClaudeAutoCompactionError.paneGone }
            guard record.cli == .claude && record.kind == .terminal else { throw ClaudeAutoCompactionError.unsupportedPane }
            return record
        }
    }

    @MainActor
    struct Workspace {
        let workspace: PaneWorkspace
        let owners: FakeWorkstreamStore
        let settings: RecordingStore
        let codexSettings: CodexAutoCompactionWorkspaceFixture.RecordingStore
        let window: WindowID
        let otherWindow: WindowID
        let workstream: WorkstreamID
        let destination: WorkstreamID
        /// Claude panes sharing folder and display name.
        let a: PaneSession
        let b: PaneSession
        /// A dormant Codex pane in the same workstream and window.
        let codex: PaneSession
        let port: FakeChildProcessPort

        /// Inputs at the editor/apply boundary, derived from real current
        /// fixture state, never from production begin, so each apply test
        /// reaches the apply stub on its own. Amendment 1: a pane with a
        /// `storedInvalid` cell captures a flagged target (no original
        /// window, the cell's literal).
        func capture(_ session: PaneSession? = nil) throws -> ClaudeAutoCompactionEditTarget {
            let session = session ?? a
            let record = try #require(workspace.workstreams.panesByWorkstream[session.workstreamID]?.first(where: { $0.id == session.id }))
            guard case .terminal(let current)? = workspace.runtime(id: session.id) else {
                Issue.record("fixture: captured target must resolve a current terminal runtime")
                throw CancellationError()
            }
            try #require(current === session && record.claudeSessionId == session.claudeSessionID)
            try #require(current.cli == .claude && record.cli == .claude)
            try #require(workspace.windows.openWindowIDs.contains(window))
            try #require(workspace.windows.window(hosting: record.workstreamId) == window)
            let literal = settings.storedInvalid[record.id]
            return ClaudeAutoCompactionEditTarget(id: UUID(), paneID: record.id, windowID: window,
                generation: current.generation, sessionID: current.claudeSessionID,
                originalWindowTokens: literal == nil ? settings.values[record.id] : nil,
                displayName: record.displayName, invalidStoredLiteral: literal)
        }

        /// Production begin; a failure is a `#require` failure naming it.
        func begin(_ session: PaneSession? = nil) throws -> ClaudeAutoCompactionEditTarget {
            let session = session ?? a
            let result = workspace.beginClaudeAutoCompactionEdit(paneID: session.id, inWindow: window)
            let succeeded: Bool
            switch result {
            case .success: succeeded = true
            case .failure: succeeded = false
            }
            try #require(succeeded, "production begin returned \(result)")
            return try result.get()
        }

        func requireApply(_ target: ClaudeAutoCompactionEditTarget, value: Int64?, outcome: ClaudeAutoCompactionApplyOutcome) throws {
            let result = workspace.applyClaudeAutoCompaction(target, windowTokens: value)
            try #require(result == .success(outcome), "production apply must accept this matching permit; got \(result)")
        }

        func notice(_ window: WindowID) -> String? {
            workspace.presentation(inWindow: window).paneActionNotice
        }

        func finish() {
            for session in workspace.panes + [a, b, codex] {
                session.close()
                if let fake = session.port as? FakeChildProcessPort, fake.isRunning {
                    fake.simulateTermination(generation: fake.currentGeneration, rawWaitStatus: 0)
                }
                for attempt in 1...4 { HookConfigWriter.remove(paneID: session.id, attempt: attempt) }
            }
            workspace.attention.stop()
        }
    }

    static func make(hasSessionID: Bool = true, running: Bool = true, geometry: Bool = true) throws -> Workspace {
        let owners = FakeWorkstreamStore()
        let source = try owners.createWorkstream(name: "B4 source")
        let destination = try owners.createWorkstream(name: "B4 destination")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let a = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                           displayName: "Same label", claudeSessionId: hasSessionID ? UUID() : nil, cli: .claude, ordinal: 0)
        let b = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .claude, ordinal: 1)
        let codex = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                               displayName: "Codex label", claudeSessionId: UUID(), cli: .codex, ordinal: 2)
        for record in [a, b, codex] { _ = try owners.insertPane(record) }
        let settings = RecordingStore(owners: owners)
        let codexSettings = CodexAutoCompactionWorkspaceFixture.RecordingStore(owners: owners)
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: owners,
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("claude-b4-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0,
            windowStore: FakeWindowStore(), secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), mcpSecureValueStore: InMemorySecureValueStore(),
            codexConfigReader: { _ in nil }, mcpHomeDirectory: TestScratch.root.path,
            codexAutoCompactionStore: codexSettings,
            claudeAutoCompactionStore: settings
        )
        workspace.loadPersistedState()
        try #require((workspace.claudeAutoCompactionStore as? RecordingStore) === settings,"premise: the injected Claude store is the workspace's store")
        let session = try #require(workspace.panes.first(where: { $0.id == a.id }))
        let sibling = try #require(workspace.panes.first(where: { $0.id == b.id }))
        let codexSession = try #require(workspace.panes.first(where: { $0.id == codex.id }))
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
        try #require(session.cli == .claude && codexSession.cli == .codex)
        try #require(session.state == .dormant && port.startedRequests.isEmpty)
        if running {
            session.resume()
            try #require(session.state == .running && port.isRunning && port.startedRequests.count == 1)
            try #require(session.claudeSessionID != nil, "premise: a running Claude pane has a conversation ID")
        }
        try #require(session.id != sibling.id && session.displayName == sibling.displayName)
        try #require(session.identity.folderPath == sibling.identity.folderPath)
        try #require(workspace.windows.openWindowIDs.contains(window))
        try #require(workspace.windows.window(hosting: source.id) == window)
        return Workspace(workspace: workspace, owners: owners, settings: settings, codexSettings: codexSettings,
                         window: window, otherWindow: other, workstream: source.id, destination: destination.id,
                         a: session, b: sibling, codex: codexSession, port: port)
    }

    /// The production apply permit that runs before every refusal: a running
    /// Claude pane saves 200000 and is signalled once.
    static func requirePermit() throws {
        let f = try make()
        defer { f.finish() }
        let target = try f.capture()
        try f.requireApply(target, value: 200_000, outcome: .restarted)
        try #require(f.settings.values[f.a.id] == 200_000)
        try #require(f.port.signals.map(\.signal) == [SIGTERM])
    }

    /// Amendment 1 (A17-A19 permit): a running Claude pane with an invalid
    /// cell `"99999"` repairs it to 200000 through the flagged target's
    /// replace and is signalled once; the plain compare-and-set is untouched.
    static func requireFlaggedPermit() throws {
        let f = try make()
        defer { f.finish() }
        f.settings.storedInvalid[f.a.id] = "99999"
        let target = try f.capture()
        try #require(target.invalidStoredLiteral == "99999" && target.originalWindowTokens == nil)
        try f.requireApply(target, value: 200_000, outcome: .restarted)
        try #require(f.settings.values[f.a.id] == 200_000 && f.settings.storedInvalid[f.a.id] == nil)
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

    /// The latest request of `session` must be a Claude resume of its current
    /// ID carrying exactly `value` (or no `--autocompact` at all).
    static func resumeRequest(_ session: PaneSession, port: FakeChildProcessPort, count: Int, value: String?) throws -> ChildSpawnRequest {
        try #require(session.state == .running && port.isRunning)
        try #require(port.startedRequests.count == count)
        let request = try #require(port.startedRequests.last)
        let id = try #require(session.claudeSessionID)
        if let value {
            #expect(Array(request.arguments.suffix(4)) == ["--autocompact", value, "--resume", id.uuidString])
            #expect(ClaudeAutoCompactionFixture.windowValues(request.arguments) == [value])
        } else {
            #expect(Array(request.arguments.suffix(2)) == ["--resume", id.uuidString])
            #expect(ClaudeAutoCompactionFixture.windowValues(request.arguments).isEmpty)
        }
        return request
    }

    static func resumeRequest(_ f: Workspace, count: Int, value: String?) throws -> ChildSpawnRequest {
        try resumeRequest(f.a, port: f.port, count: count, value: value)
    }

    /// The latest request must be a fresh Claude launch with the session's
    /// current (minted) ID, carrying exactly `value` or no `--autocompact`.
    static func freshRequest(_ session: PaneSession, port: FakeChildProcessPort, count: Int, value: String?) throws -> ChildSpawnRequest {
        try #require(session.state == .running && port.isRunning)
        try #require(port.startedRequests.count == count)
        let request = try #require(port.startedRequests.last)
        let id = try #require(session.claudeSessionID)
        #expect(!request.arguments.contains("--resume"))
        if let value {
            #expect(Array(request.arguments.suffix(4)) == ["--autocompact", value, "--session-id", id.uuidString])
            #expect(ClaudeAutoCompactionFixture.windowValues(request.arguments) == [value])
        } else {
            #expect(Array(request.arguments.suffix(2)) == ["--session-id", id.uuidString])
            #expect(ClaudeAutoCompactionFixture.windowValues(request.arguments).isEmpty)
        }
        return request
    }

    // MARK: - Real database (R39, R56)

    @MainActor
    struct RealDatabase {
        let workspace: PaneWorkspace
        let url: URL
        let record: PaneRecord
        let sibling: PaneRecord
        let workstreamID: WorkstreamID

        func finish() {
            for session in workspace.panes {
                session.close()
                if let port = session.port as? FakeChildProcessPort, port.isRunning {
                    port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                }
                for attempt in 1...4 { HookConfigWriter.remove(paneID: session.id, attempt: attempt) }
            }
            workspace.attention.stop()
        }
    }

    /// Two Claude panes on a real database. The sibling's 500000 row is a
    /// surviving control seeded by raw SQL; `seed` optionally seeds the
    /// record's own row the same way. `supersede` marks the database as
    /// written by a newer build before the workspace opens it.
    /// Amendment 1: `rawCLI` rewrites the record's raw `cli` column before
    /// the workspace loads it (A7).
    static func makeRealDatabase(seed: Int64? = nil, supersede: Bool = false, rawCLI: String? = nil) async throws -> RealDatabase {
        typealias D = ClaudeAutoCompactionFixture
        let url = try CodexAutoCompactionFixture.databaseURL()
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        try #require(try await D.migrationCount(url, D.v20) == "1", "B4 real-database rows require the real v20 migration before seeding")
        let owners = GRDBWorkstreamStore(queue: database.queue)
        let stream = try owners.createWorkstream(name: "B4 SQL")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let record = PaneRecord(workstreamId: stream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", claudeSessionId: UUID(), cli: .claude, ordinal: 0)
        let sibling = PaneRecord(workstreamId: stream.id, projectId: nil, folderPath: folder,
            displayName: "Same label", claudeSessionId: UUID(), cli: .claude, ordinal: 1)
        for pane in [record, sibling] { _ = try owners.insertPane(pane) }
        try await D.execute(url, "INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(D.lower(sibling.id))',500000);")
        if let seed {
            try await D.execute(url, "INSERT INTO paneClaudeAutoCompaction(paneId,windowTokens) VALUES('\(D.lower(record.id))',\(seed));")
        }
        if let rawCLI {
            try await D.setRawColumn(url, pane: record.id, column: "cli", to: rawCLI)
        }
        if supersede {
            try await D.execute(url, "INSERT INTO grdb_migrations(identifier) VALUES('v999_claude_auto_compaction_readonly_fixture');")
        }
        let workspace = try PaneWorkspace(
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("claude-b4-sql-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), databaseFileURL: url,
            mcpSecureValueStore: InMemorySecureValueStore(), codexConfigReader: { _ in nil },
            mcpHomeDirectory: TestScratch.root.path
        )
        try #require(workspace.database.isReadOnly == supersede, "premise: database read-only exactly when superseded")
        try #require(workspace.claudeAutoCompactionStore is GRDBClaudeAutoCompactionStore,
                     "premise: a real-database workspace selects the GRDB Claude store")
        workspace.loadPersistedState()
        return RealDatabase(workspace: workspace, url: url, record: record, sibling: sibling, workstreamID: stream.id)
    }
}
