import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Review repair A1-A4. Only fixture indices are served, even when a
/// regression asks the reader for the developer's default account path.
@MainActor
@Suite("Codex session titles use the confirmed account")
struct SessionTitleAccountTests {
    private final class Files: @unchecked Sendable {
        private let lock = NSLock()
        private var indices: [String: Data] = [:]
        private var reads: [String] = []
        private var probes: [String] = []
        private var parkNext = false
        private var parked: CheckedContinuation<Data?, Never>?
        var paths: [String] { lock.withLock { reads } }
        var metadataPaths: [String] { lock.withLock { probes } }
        var isParked: Bool { lock.withLock { parked != nil } }

        func serve(_ path: String, data: Data) {
            lock.withLock { indices[path] = data }
        }

        func holdNextRead() { lock.withLock { parkNext = true } }

        func read(_ path: String) async -> Data? {
            await withCheckedContinuation { continuation in
                let response: (Bool, Data?) = lock.withLock {
                    reads.append(path)
                    if parkNext {
                        parkNext = false
                        parked = continuation
                        return (true, nil)
                    }
                    return (false, indices[path])
                }
                if !response.0 { continuation.resume(returning: response.1) }
            }
        }

        func release(with data: Data? = nil) {
            let continuation = lock.withLock {
                let result = parked
                parked = nil
                parkNext = false
                return result
            }
            continuation?.resume(returning: data)
        }

        func revision(_ path: String) async -> SessionTitleFileRevision? {
            lock.withLock { probes.append(path) }
            return SessionTitleFileRevision(device: 1, inode: 2, byteCount: 100,
                modifiedSeconds: 3, modifiedNanoseconds: 4,
                changedSeconds: 5, changedNanoseconds: 6)
        }
    }

    @MainActor
    private struct Fixture {
        let workspace: PaneWorkspace
        let store: FakeWorkstreamStore
        let files: Files
        let pane: PaneSession
        let port: FakeChildProcessPort
        let window: WindowID
        let thread: UUID
        let accountA: String
        let accountB: String
        let defaultIndex: String
        let globalID: UUID?
        let projectOverrideID: UUID?
        var indexA: String { accountA + "/session_index.jsonl" }
        var indexB: String { accountB + "/session_index.jsonl" }

        func stop() {
            files.release()
            pane.close()
            if port.isRunning {
                port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            }
        }
    }

    private func awaitBoundary(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(condition(), "fixture reached its explicit read, sleep, or spawn boundary")
    }

    private func make(_ account: String = "custom", projectOverride: Bool = false) async throws -> Fixture {
        let folder = TestScratch.root.appendingPathComponent("title-account-\(UUID().uuidString)")
        let a = folder.appendingPathComponent("Account A", isDirectory: true)
        let b = folder.appendingPathComponent("Account B", isDirectory: true)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let thread = try #require(UUID(uuidString: "0199a5c2-7b1e-7f30-9d4a-2c6e8f1a3b57"))
        let defaultIndex = FileManager.default.homeDirectoryForCurrentUser.path + "/.codex/session_index.jsonl"
        let files = Files()
        files.serve(defaultIndex, data: SessionTitleRefreshTests.codexIndex([(thread.uuidString, "Default")]))
        files.serve(a.path + "/session_index.jsonl", data: SessionTitleRefreshTests.codexIndex([(thread.uuidString, "Account A")]))
        files.serve(b.path + "/session_index.jsonl", data: SessionTitleRefreshTests.codexIndex([(thread.uuidString, "Account B")]))
        // Real, distinct custom-account files are also present. The injected
        // reader never opens an unexpected path outside this fixture.
        try SessionTitleRefreshTests.codexIndex([(thread.uuidString, "Account A")])
            .write(to: a.appendingPathComponent("session_index.jsonl"))
        try SessionTitleRefreshTests.codexIndex([(thread.uuidString, "Account B")])
            .write(to: b.appendingPathComponent("session_index.jsonl"))
        let project = ProjectRecord(folderPath: folder.path, displayName: "Account project")
        let secure = FakeSecureValueStore()
        var rows: [EnvironmentVariableRecord] = []
        var globalID: UUID?
        var projectID: UUID?
        if account != "unset" {
            let value = account == "empty" ? "" : (projectOverride ? b.path : a.path)
            let row = EnvironmentVariableRecord(projectId: nil, name: "CODEX_HOME",
                value: account == "secure" ? nil : value, isSecure: account == "secure",
                valueBytes: account == "secure" ? a.path.utf8.count : nil)
            rows.append(row)
            globalID = row.id
            if account == "secure" { secure.seed(account: row.id.environmentAccount, value: a.path) }
        }
        if projectOverride {
            let row = EnvironmentVariableRecord(projectId: project.id, name: "CODEX_HOME", value: a.path, isSecure: false)
            rows.append(row)
            projectID = row.id
        }
        let store = FakeWorkstreamStore()
        let port = FakeChildProcessPort()
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(
                schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [project])),
            workstreamStore: store, portFactory: { port }, locator: PerWindowWorkspaceFixture.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: folder.appendingPathComponent("DerivedData"),
            spawnPermittedOverride: true, quitDrainDuration: 0.05, windowStore: FakeWindowStore(),
            environmentStore: FakeEnvironmentVariableStore(rows: rows), secureValueStore: secure,
            providerSecureValueStore: InMemorySecureValueStore(), aiProviderStore: SessionTitleMonitoringTests.ProviderStore(),
            apiChatStore: FakeAPIChatStore(), codexIndexReader: { await files.read($0) })
        workspace.loadPersistedState()
        let workstream = try #require(workspace.createWorkstream(name: "Account titles")?.id)
        let window = PerWindowWorkspaceFixture.openWindow(workspace, hosting: [workstream], key: true)
        let pane = workspace.openPane(projectID: projectOverride ? project.id : nil, folderPath: folder.path,
            displayName: "Account pane", workstreamID: workstream, cli: .codex, select: false)
        try #require(pane.state == .running)
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: pane.id))
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart", sessionID: thread,
            cwd: try CanonicalPathGuard.canonical(folder.path), source: "startup"))
        try #require(pane.claudeSessionID == thread)
        workspace.selectPane(id: pane.id)
        // Supersede queued startup reads through the actual production path.
        await workspace.refreshSessionTitle(for: pane.id)
        return Fixture(workspace: workspace, store: store, files: files, pane: pane, port: port,
            window: window, thread: thread, accountA: a.path, accountB: b.path,
            defaultIndex: defaultIndex, globalID: globalID, projectOverrideID: projectID)
    }

    private func expectTitle(_ f: Fixture, _ title: String) throws {
        #expect(f.pane.sessionTitle == title)
        #expect(f.store.panes.first(where: { $0.id == f.pane.id })?.sessionTitle == title)
        let row = try #require(f.workspace.railModel(inWindow: f.window).sections
            .flatMap(\.rows).first(where: { $0.id == f.pane.id }))
        #expect(row.title == title)
        #expect(PaneHeaderModel.make(runtime: f.workspace.presentedRuntime(inWindow: f.window)).title == title)
        let peers = try #require(f.workspace.peerSessions(inWorkstream: f.pane.workstreamID, caller: f.pane.id))
        let peer = try #require(peers.first(where: { $0.paneId == f.pane.id.rawValue.uuidString }))
        #expect(peer.name == title)
        #expect(PeerSessionNameLookup.resolve(name: title, sessions: peers) == .matched(peer))
    }

    private func onePeriodicPass(_ f: Fixture) async throws {
        let clock = SessionTitleMonitoringTests.Clock()
        let files = f.files
        let monitor = Task {
            await f.workspace.monitorSessionTitle(for: f.pane.id, inWindow: f.window,
                fileRevision: { await files.revision($0) }, sleep: { try await clock.sleep($0) })
        }
        do {
            try await awaitBoundary { clock.isWaiting }
            let sleeps = clock.sleepCount
            clock.advance()
            try await awaitBoundary { clock.isWaiting && clock.sleepCount > sleeps }
            monitor.cancel()
            clock.finish()
            await monitor.value
        } catch {
            monitor.cancel()
            clock.finish()
            await monitor.value
            throw error
        }
    }

    private func restart(_ f: Fixture, succeeds: Bool = true) async throws {
        let generation = f.pane.generation
        if !succeeds { f.port.startOutcomes = [.forkFailed] }
        f.pane.restart()
        try #require(f.pane.state == .terminating(intent: .restart))
        f.port.simulateTermination(generation: generation, rawWaitStatus: 0)
        try await awaitBoundary {
            if succeeds { return f.pane.state == .running && f.pane.generation != generation }
            if case .preflightFailed = f.pane.state { return true }
            return false
        }
        try #require(f.pane.claudeSessionID == f.thread, "premise: account changed with the same thread UUID")
    }

    /// A1: hardcoding the default metadata or content path, or ignoring
    /// the path supplied to the reader, returns literal Default instead.
    @Test func customAccountDrivesMetadataContentAndEveryNameSurface() async throws {
        let f = try await make()
        defer { f.stop() }
        let request = try #require(f.port.startedRequests.first)
        try #require(request.environment.contains("CODEX_HOME=" + f.accountA))
        #expect(f.workspace.sessionTitleSource(for: f.pane)?.path == f.indexA)
        try await onePeriodicPass(f)
        #expect(f.files.metadataPaths == [f.indexA])
        #expect(f.files.paths.last == f.indexA)
        try expectTitle(f, "Account A")
    }

    /// A1 default-reader boundary: its test-host guard intentionally
    /// prevents runtime access, so scan the exact production byte-reader.
    /// Re-deriving ~/.codex inside this body instead of using its captured
    /// path fails even when the injected-reader integration still passes.
    @Test func defaultProductionReaderConsumesTheCapturedAccountPath() throws {
        let source = try SessionTitleScanSupport.strippedSource("Workspace/PaneWorkspace.swift")
        let declaration = "private static func readDefaultCodexIndex("
        try #require(source.components(separatedBy: declaration).count == 2,
            "premise: precisely one qualified default reader declaration is scanned")
        let body = try #require(SessionTitleScanSupport.functionBody(declarationStartingWith: declaration, in: source))
        try #require(body.contains("guard !AppRuntimeConfig.isRunningUnderTestHost else { return nil }"))
        try #require(body.contains("FileManager.default.contents(atPath:"),
            "premise: the scanned body actually opens the index bytes")
        #expect(!body.contains("sessionTitleCodexIndexPath("), "the default reader must not select a second account")
        #expect(!body.contains("homeDirectoryForCurrentUser"))
        #expect(!body.contains("session_index.jsonl"))
        #expect(body.range(of: #"contents\s*\(\s*atPath\s*:\s*path\s*\)"#, options: .regularExpression) != nil)
        #expect(source.range(of: #"readDefaultCodexIndex\(path:\s*String\)"#, options: .regularExpression) != nil)
    }

    /// A1 controls, green by design: unset and empty public CODEX_HOME
    /// select the default account. Removing either fallback breaks this.
    @Test(arguments: ["unset", "empty"])
    func unsetAndEmptyAccountsKeepTheDefault(account: String) async throws {
        let f = try await make(account)
        defer { f.stop() }
        #expect(f.workspace.sessionTitleSource(for: f.pane)?.path == f.defaultIndex)
        try await onePeriodicPass(f)
        #expect(f.files.metadataPaths == [f.defaultIndex])
        #expect(f.files.paths.last == f.defaultIndex)
        try expectTitle(f, "Default")
    }

    /// A2: resolving settings live retargets the first refresh to B;
    /// retaining the previous snapshot at the next confirmed spawn keeps A.
    @Test(arguments: [false, true])
    func settingsEditsWaitForConfirmedRestart(projectOverride: Bool) async throws {
        let f = try await make(projectOverride: projectOverride)
        defer { f.stop() }
        let initial = try #require(f.port.startedRequests.first)
        try #require(initial.environment.contains("CODEX_HOME=" + f.accountA))
        if projectOverride {
            f.workspace.environment.delete(id: try #require(f.projectOverrideID))
            try #require(!f.workspace.environment.variables.contains { $0.id == f.projectOverrideID })
        } else {
            let refusal = f.workspace.environment.update(id: try #require(f.globalID), name: nil, value: f.accountB)
            try #require(refusal == nil)
        }
        await f.workspace.refreshSessionTitle(for: f.pane.id)
        #expect(f.workspace.sessionTitleSource(for: f.pane)?.path == f.indexA)
        #expect(f.files.paths.last == f.indexA)
        try expectTitle(f, "Account A")
        try await restart(f)
        let restarted = try #require(f.port.startedRequests.last)
        try #require(f.port.startedRequests.count == 2)
        try #require(restarted.environment.contains("CODEX_HOME=" + f.accountB))
        await f.workspace.refreshSessionTitle(for: f.pane.id)
        #expect(f.workspace.sessionTitleSource(for: f.pane)?.path == f.indexB)
        try await onePeriodicPass(f)
        #expect(f.files.metadataPaths.last == f.indexB)
        #expect(f.files.paths.last == f.indexB)
        try expectTitle(f, "Account B")
    }

    /// A3: using a secure CODEX_HOME plaintext path, or replacing a nil
    /// secure snapshot with the default, leaks a metadata/content probe.
    /// A real public account spawn is the matching permitted control.
    @Test func secureAccountNeverProbesAFileOrFallsBackToDefault() async throws {
        let permit = try await make()
        defer { permit.stop() }
        try await onePeriodicPass(permit)
        #expect(permit.files.metadataPaths == [permit.indexA])
        #expect(permit.files.paths.last == permit.indexA)
        try expectTitle(permit, "Account A")
        let f = try await make("secure")
        defer { f.stop() }
        let request = try #require(f.port.startedRequests.first)
        try #require(request.environment.contains("CODEX_HOME=" + f.accountA))
        try #require(f.workspace.environment.variables.contains { $0.name == "CODEX_HOME" && $0.isSecure })
        #expect(f.workspace.sessionTitleSource(for: f.pane) == nil)
        try await onePeriodicPass(f)
        #expect(f.files.metadataPaths.isEmpty)
        #expect(f.files.paths.isEmpty)
        #expect(f.pane.sessionTitle == nil)
    }

    /// A3: a failed spawn must not publish prospective B as a confirmed
    /// snapshot. Keeping nil forever also fails the confirmed A premise.
    @Test func failedRestartDoesNotClaimANewConfirmedAccount() async throws {
        let f = try await make()
        defer { f.stop() }
        #expect(f.pane.codexSessionIndexPath == f.indexA)
        let id = try #require(f.globalID)
        try #require(f.workspace.environment.update(id: id, name: nil, value: f.accountB) == nil)
        try await restart(f, succeeds: false)
        #expect(f.pane.codexSessionIndexPath == f.indexA)
        #expect(f.workspace.sessionTitleSource(for: f.pane)?.path == f.indexA)
        try #require(f.pane.generation == 1)
        f.pane.restart()
        try #require(f.pane.state == .running)
        #expect(f.pane.codexSessionIndexPath == f.indexB)
        await f.workspace.refreshSessionTitle(for: f.pane.id)
        try expectTitle(f, "Account B")
    }

    /// A3: freezing the first account policy ignores public/secure changes
    /// after confirmation. Live edits must retain the old policy until then.
    @Test(arguments: [false, true])
    func securePolicyChangesOnlyAfterConfirmedRestart(startsSecure: Bool) async throws {
        let f = try await make(startsSecure ? "secure" : "custom")
        defer { f.stop() }
        let id = try #require(f.globalID)
        let result = f.workspace.environment.setSecure(id: id, !startsSecure)
        if case .failure(let error) = result { Issue.record(error); return }
        try #require(f.workspace.environment.variables.first(where: { $0.id == id })?.isSecure == !startsSecure)
        #expect(f.workspace.sessionTitleSource(for: f.pane)?.path == (startsSecure ? nil : f.indexA))
        try await restart(f)
        #expect(f.workspace.sessionTitleSource(for: f.pane)?.path == (startsSecure ? f.indexA : nil))
        let reads = f.files.paths.count
        await f.workspace.refreshSessionTitle(for: f.pane.id)
        try await onePeriodicPass(f)
        if startsSecure {
            #expect(f.files.paths.last == f.indexA)
            try expectTitle(f, "Account A")
        } else {
            #expect(f.files.paths.count == reads)
            #expect(f.files.metadataPaths.isEmpty)
        }
    }

    /// Finding 9: delete `sessionTitleSource(for: pane) == source` from
    /// `PaneWorkspace.refreshSessionTitle`'s `isEligible` guard. A held A
    /// read then publishes Stale Account A and adds a durable write after
    /// B is confirmed, before any B refresh can reserve a newer token.
    @Test func oldAccountCompletionIsRejectedBeforeTheRestartedAccountRefreshes() async throws {
        let f = try await make()
        defer { f.stop() }
        try #require(f.pane.sessionTitle == "Account A")
        try #require(f.store.panes.first(where: { $0.id == f.pane.id })?.sessionTitle == "Account A")
        let writes = f.store.sessionTitleWrites.count
        try #require(writes > 0)
        let staleA = SessionTitleRefreshTests.codexIndex([(f.thread.uuidString, "Stale Account A")])
        try staleA.write(to: URL(fileURLWithPath: f.indexA))
        f.files.serve(f.indexA, data: staleA)
        f.files.holdNextRead()
        let old = Task { await f.workspace.refreshSessionTitle(for: f.pane.id) }
        do {
            try await awaitBoundary { f.files.isParked }
            let readsWhileHeld = f.files.paths
            try #require(readsWhileHeld.last == f.indexA)
            try #require(!readsWhileHeld.contains(f.indexB))
            let id = try #require(f.globalID)
            try #require(f.workspace.environment.update(id: id, name: nil, value: f.accountB) == nil)
            try await restart(f)
            let restarted = try #require(f.port.startedRequests.last)
            try #require(f.port.startedRequests.count == 2)
            try #require(restarted.environment.contains("CODEX_HOME=" + f.accountB))
            try #require(f.pane.codexSessionIndexPath == f.indexB)
            try #require(f.workspace.sessionTitleSource(for: f.pane)?.path == f.indexB)
            try #require(f.files.isParked)
            try #require(f.files.paths == readsWhileHeld,
                "premise: B is confirmed while A is held, with no intervening index read")
            try expectTitle(f, "Account A")
            #expect(f.store.sessionTitleWrites.count == writes)

            // No B hook, selection, or explicit refresh is issued until A
            // finishes, so request supersession cannot mask source equality.
            f.files.release(with: staleA)
            #expect(await old.value == .settled)
            #expect(f.files.paths == readsWhileHeld)
            #expect(f.store.sessionTitleWrites.count == writes)
            try expectTitle(f, "Account A")

            #expect(await f.workspace.refreshSessionTitle(for: f.pane.id) == .settled)
            #expect(f.files.paths == readsWhileHeld + [f.indexB])
            #expect(f.store.sessionTitleWrites.count == writes + 1)
            try expectTitle(f, "Account B")
        } catch {
            f.files.release()
            await old.value
            throw error
        }
    }

    /// A4: accepting a held old-account read after B is confirmed can
    /// overwrite B for the same UUID. Both completions are explicitly joined.
    @Test func oldAccountCompletionCannotOverwriteTheRestartedAccount() async throws {
        let f = try await make()
        defer { f.stop() }
        f.files.holdNextRead()
        let old = Task { await f.workspace.refreshSessionTitle(for: f.pane.id) }
        do {
            try await awaitBoundary { f.files.isParked }
            #expect(f.files.paths.last == f.indexA)
            let id = try #require(f.globalID)
            try #require(f.workspace.environment.update(id: id, name: nil, value: f.accountB) == nil)
            try await restart(f)
            await f.workspace.refreshSessionTitle(for: f.pane.id)
            #expect(f.files.paths.last == f.indexB)
            try expectTitle(f, "Account B")
            let writes = f.store.sessionTitleWrites.count
            f.files.release(with: SessionTitleRefreshTests.codexIndex([(f.thread.uuidString, "Account A")]))
            await old.value
            #expect(f.store.sessionTitleWrites.count == writes)
            try expectTitle(f, "Account B")
        } catch {
            f.files.release()
            await old.value
            throw error
        }
    }
}
