import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// B3-only support. The store records effects but never substitutes for
/// production begin/apply, runtime lookup, window targeting or restart.
@MainActor
enum CodexAutoCompactionWorkspaceFixture {
    @MainActor
    final class RecordingStore: CodexAutoCompactionStore {
        nonisolated struct Write {
            let paneID: PaneID
            let value: Int64?
            let expected: Int64?
            let sessionID: UUID?
            let signalsBeforeCommit: Int
            let startsBeforeCommit: Int
        }

        let owners: FakeWorkstreamStore
        var values: [PaneID: Int64] = [:]
        var readFailure: CodexAutoCompactionError?
        var writeFailure: CodexAutoCompactionError?
        var effectCounts: (() -> (signals: Int, starts: Int))?
        private(set) var reads: [PaneID] = []
        private(set) var attempts: [PaneID] = []
        private(set) var writes: [Write] = []

        init(owners: FakeWorkstreamStore) { self.owners = owners }

        func readOverride(paneID: PaneID) throws -> Int64? {
            reads.append(paneID)
            if let readFailure { throw readFailure }
            _ = try owner(paneID)
            return values[paneID]
        }

        func setOverride(paneID: PaneID, tokenLimit: Int64?, expectedTokenLimit: Int64?, expectedSessionID: UUID?) throws {
            attempts.append(paneID)
            if let writeFailure { throw writeFailure }
            let record = try owner(paneID)
            guard tokenLimit.map({ $0 > 0 }) ?? true else { throw CodexAutoCompactionError.outOfRange }
            guard values[paneID] == expectedTokenLimit,
                  record.claudeSessionId == expectedSessionID else { throw CodexAutoCompactionError.staleTarget }
            let counts = effectCounts?() ?? (signals: 0, starts: 0)
            values[paneID] = tokenLimit
            writes.append(Write(paneID: paneID, value: tokenLimit, expected: expectedTokenLimit,
                                sessionID: expectedSessionID, signalsBeforeCommit: counts.signals,
                                startsBeforeCommit: counts.starts))
        }

        private func owner(_ id: PaneID) throws -> PaneRecord {
            guard let record = owners.panes.first(where: { $0.id == id }) else { throw CodexAutoCompactionError.paneGone }
            guard record.cli == .codex && record.kind == .terminal else { throw CodexAutoCompactionError.unsupportedPane }
            return record
        }
    }

    // Nested types do not inherit an enclosing type's actor isolation in
    // FlightdeckTests. Keep every fixture touching the app explicitly isolated.
    @MainActor
    struct Workspace {
        let workspace: PaneWorkspace
        let owners: FakeWorkstreamStore
        let settings: RecordingStore
        let window: WindowID
        let otherWindow: WindowID
        let workstream: WorkstreamID
        let destination: WorkstreamID
        let a: PaneSession
        let b: PaneSession
        let port: FakeChildProcessPort

        /// Inputs at the editor/apply boundary, derived from real current
        /// fixture state. This intentionally does not call production begin:
        /// each apply test must reach its own inert stub at the red checkpoint.
        /// The dedicated begin tests verify production captures this shape.
        func capture(_ session: PaneSession? = nil) throws -> CodexAutoCompactionEditTarget {
            let session = session ?? a
            let record = try #require(workspace.workstreams.panesByWorkstream[session.workstreamID]?.first(where: { $0.id == session.id }))
            guard case .terminal(let current)? = workspace.runtime(id: session.id) else {
                Issue.record("fixture: captured target must resolve a current terminal runtime")
                throw CancellationError()
            }
            try #require(current === session && record.claudeSessionId == session.claudeSessionID)
            try #require(workspace.windows.openWindowIDs.contains(window))
            try #require(workspace.windows.window(hosting: record.workstreamId) == window)
            return CodexAutoCompactionEditTarget(id: UUID(), paneID: record.id, windowID: window,
                generation: current.generation, sessionID: current.claudeSessionID,
                originalTokenLimit: settings.values[record.id], displayName: record.displayName)
        }

        /// Only constructor/presentation tests use production begin. Apply
        /// tests use capture above, never a fallback after a stub failure.
        func begin() throws -> CodexAutoCompactionEditTarget {
            let result = workspace.beginCodexAutoCompactionEdit(paneID: a.id, inWindow: window)
            let succeeded: Bool
            switch result {
            case .success: succeeded = true
            case .failure: succeeded = false
            }
            try #require(succeeded, "production begin returned \(result)")
            return try result.get()
        }

        func requireApply(_ target: CodexAutoCompactionEditTarget, value: Int64?, outcome: CodexAutoCompactionApplyOutcome) throws {
            let result = workspace.applyCodexAutoCompaction(target, tokenLimit: value)
            try #require(result == .success(outcome), "production apply must accept this matching permit")
        }

        func finish() {
            for session in workspace.panes + [a, b] {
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
        let source = try owners.createWorkstream(name: "B3 source")
        let destination = try owners.createWorkstream(name: "B3 destination")
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let a = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                           displayName: "Same label", claudeSessionId: hasSessionID ? UUID() : nil, cli: .codex, ordinal: 0)
        let b = PaneRecord(workstreamId: source.id, projectId: nil, folderPath: folder,
                           displayName: "Same label", claudeSessionId: UUID(), cli: .codex, ordinal: 1)
        for record in [a, b] { _ = try owners.insertPane(record) }
        let settings = RecordingStore(owners: owners)
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: owners,
            portFactory: { FakeChildProcessPort() }, locator: CodexAutoCompactionSpawnFixture.locator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("b3-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0,
            windowStore: FakeWindowStore(), secureValueStore: InMemorySecureValueStore(),
            providerSecureValueStore: InMemorySecureValueStore(), mcpSecureValueStore: InMemorySecureValueStore(),
            codexConfigReader: { _ in nil }, mcpHomeDirectory: TestScratch.root.path,
            codexAutoCompactionStore: settings
        )
        workspace.loadPersistedState()
        let session = try #require(workspace.panes.first(where: { $0.id == a.id }))
        let sibling = try #require(workspace.panes.first(where: { $0.id == b.id }))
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
        try #require(session.state == .dormant && port.startedRequests.isEmpty)
        if running {
            session.resume()
            try #require(session.state == .running && port.isRunning && port.startedRequests.count == 1)
        }
        try #require(session.id != sibling.id && session.displayName == sibling.displayName)
        try #require(session.identity.folderPath == sibling.identity.folderPath)
        try #require(workspace.windows.openWindowIDs.contains(window))
        try #require(workspace.windows.window(hosting: source.id) == window)
        return Workspace(workspace: workspace, owners: owners, settings: settings, window: window,
                         otherWindow: other, workstream: source.id, destination: destination.id,
                         a: session, b: sibling, port: port)
    }

    /// A refusal cannot pass because its production method always refuses.
    /// This control uses the SAME real apply entry point before the variant.
    static func requirePermit() throws {
        let f = try make()
        defer { f.finish() }
        let target = try f.capture()
        try f.requireApply(target, value: 3000, outcome: .restarted)
        try #require(f.settings.values[f.a.id] == 3000)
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

    static func resumeRequest(_ f: Workspace, count: Int, value: String?) throws -> ChildSpawnRequest {
        try #require(f.a.state == .running && f.port.isRunning)
        try #require(f.port.startedRequests.count == count)
        let request = try #require(f.port.startedRequests.last)
        let id = try #require(f.a.claudeSessionID)
        try CodexAutoCompactionSpawnFixture.expectResume(request.arguments, sessionID: id)
        if let value {
            try CodexAutoCompactionSpawnFixture.expectOverride(request.arguments, decimal: value)
        } else {
            #expect(CodexAutoCompactionSpawnFixture.thresholdValues(request.arguments).isEmpty)
            #expect(!request.arguments.contains("--no-daemon"))
        }
        return request
    }
}
