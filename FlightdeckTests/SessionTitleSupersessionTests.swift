import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Repair amendment R1-R5: a superseded periodic request consumes one of
/// two attempts but cannot settle the revision after the winner fails.
@MainActor
@Suite("Session title supersession recovery")
struct SessionTitleSupersessionTests {
    /// Each reader entry owns its own continuation. Tests release A and B
    /// separately, so both completion orders are actual execution orders.
    final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var parked: [Int: CheckedContinuation<Data?, Never>] = [:]
        private var held = false
        private var stopped = false
        private var value: Data?
        private var paths: [String] = []

        var count: Int { lock.withLock { paths.count } }
        var parkedIDs: Set<Int> { lock.withLock { Set(parked.keys) } }

        func serve(_ value: Data?, held: Bool = false) {
            lock.withLock { self.value = value; self.held = held }
        }

        func read(_ path: String) async -> Data? {
            await withCheckedContinuation { continuation in
                let immediate: (Bool, Data?) = lock.withLock {
                    paths.append(path)
                    if held && !stopped {
                        parked[paths.count] = continuation
                        return (false, nil)
                    }
                    return (true, value)
                }
                if immediate.0 { continuation.resume(returning: immediate.1) }
            }
        }

        @discardableResult
        func release(_ id: Int, with value: Data?) -> Bool {
            let continuation = lock.withLock { parked.removeValue(forKey: id) }
            continuation?.resume(returning: value)
            return continuation != nil
        }

        func finish() {
            let continuations = lock.withLock {
                stopped = true
                held = false
                let result = Array(parked.values)
                parked.removeAll()
                return result
            }
            for continuation in continuations { continuation.resume(returning: nil) }
        }
    }

    @MainActor
    struct Fixture {
        let workspace: PaneWorkspace
        let store: FakeWorkstreamStore
        let pane: PaneSession
        let window: WindowID
        let reader: Reader
        let thread: UUID
        var durableTitle: String? { store.panes.first(where: { $0.id == pane.id })?.sessionTitle }
        func bytes(_ title: String) -> Data {
            if pane.cli == .claude {
                return Data("{\"type\":\"ai-title\",\"aiTitle\":\"\(title)\"}\n".utf8)
            }
            return Data("{\"id\":\"\(thread.uuidString.lowercased())\",\"thread_name\":\"\(title)\"}\n".utf8)
        }
    }

    @MainActor
    final class Monitor {
        let clock = SessionTitleMonitoringTests.Clock()
        var finished = false
        var explicit: [Task<SessionTitleRefreshOutcome, Never>] = []

        func startExplicit(_ f: Fixture, presented: Bool = false) -> Task<SessionTitleRefreshOutcome, Never> {
            let task = Task {
                await f.workspace.refreshSessionTitle(for: f.pane.id,
                    whilePresentedIn: presented ? f.window : nil)
            }
            explicit.append(task)
            return task
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(condition(), "fixture reached an explicit reader or monitor completion boundary")
    }

    private func makeFixture(_ cli: CLIKind) async throws -> Fixture {
        let store = FakeWorkstreamStore()
        let reader = Reader()
        let defaults = try #require(UserDefaults(suiteName: "com.klassconcepts.Flightdeck.tests.supersession.\(UUID())"))
        let locator = CLIExecutableLocator(defaults: defaults,
            candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: store,
            portFactory: { FakeChildProcessPort() }, locator: locator,
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false,
                currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("supersession-derived-\(UUID())"),
            spawnPermittedOverride: true, quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            providerSecureValueStore: InMemorySecureValueStore(),
            aiProviderStore: SessionTitleMonitoringTests.ProviderStore(),
            apiChatStore: FakeAPIChatStore(),
            transcriptTailReader: { path, _ in await reader.read(path) },
            codexIndexReader: { path in await reader.read(path) })
        let workstream = try #require(workspace.createWorkstream(name: "Supersession")?.id)
        let window = workspace.windows.openWindowIDs.first ?? workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(window)
        let folder = TestScratch.root.appendingPathComponent("supersession-folder-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pane = workspace.openPane(projectID: nil, folderPath: folder.path,
            displayName: "Supersession pane", workstreamID: workstream, cli: cli, select: false)
        try #require(pane.state == .running)
        let thread: UUID
        if cli == .claude { thread = try #require(pane.claudeSessionID) }
        else { thread = try #require(UUID(uuidString: "19111111-2222-4333-8444-555555555555")) }
        let f = Fixture(workspace: workspace, store: store, pane: pane,
            window: window, reader: reader, thread: thread)
        reader.serve(f.bytes("Old"))
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: pane.id))
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
            sessionID: thread, cwd: try CanonicalPathGuard.canonical(folder.path),
            transcriptPath: folder.appendingPathComponent("\(thread).jsonl").path, source: "startup"))
        workspace.selectPane(id: pane.id)
        // This awaited request reserves its token before either queued
        // trigger can enter. Their stale tokens cannot enter the reader.
        let outcome = await workspace.refreshSessionTitle(for: pane.id)
        try #require(outcome == .settled)
        try #require(reader.count > 0)
        try #require(pane.sessionTitle == "Old" && f.durableTitle == "Old")
        try #require(workspace.presentedPane(inWindow: window) === pane)
        return f
    }

    private func withMonitor(_ f: Fixture,
        probe: SessionTitleMonitoringTests.Probe,
        body: (Monitor) async throws -> Void) async throws {
        let monitor = Monitor()
        let clock = monitor.clock
        let task = Task {
            await f.workspace.monitorSessionTitle(for: f.pane.id, inWindow: f.window,
                fileRevision: { await probe.read($0) },
                sleep: { try await clock.sleep($0) })
            monitor.finished = true
        }
        func release() {
            task.cancel()
            for explicit in monitor.explicit { explicit.cancel() }
            f.reader.finish()
            monitor.clock.finish()
        }
        do {
            try await waitFor { monitor.clock.isWaiting || monitor.finished }
            try #require(monitor.clock.isWaiting)
            try await body(monitor)
            release()
            for explicit in monitor.explicit { _ = await explicit.value }
            await task.value
        } catch {
            release()
            for explicit in monitor.explicit { _ = await explicit.value }
            await task.value
            throw error
        }
    }

    private func tick(_ monitor: Monitor) async throws {
        let sleeps = monitor.clock.sleepCount
        try #require(monitor.clock.isWaiting)
        monitor.clock.advance()
        try await waitFor { monitor.finished || (monitor.clock.isWaiting && monitor.clock.sleepCount > sleeps) }
        try #require(!monitor.finished)
    }

    /// Returns nil after recording a value failure if an exhausted/settled
    /// monitor skips the expected attempt. No timeout is the red evidence.
    private func beginPeriodic(_ f: Fixture, _ monitor: Monitor) async throws -> Int? {
        let id = f.reader.count + 1
        let sleeps = monitor.clock.sleepCount
        try #require(monitor.clock.isWaiting)
        monitor.clock.advance()
        try await waitFor {
            f.reader.parkedIDs.contains(id) || monitor.finished
                || (monitor.clock.isWaiting && monitor.clock.sleepCount > sleeps)
        }
        #expect(f.reader.count == id, "the pending periodic attempt must enter the content reader")
        guard f.reader.parkedIDs.contains(id) else { return nil }
        return id
    }

    private func waitForPeriodicCompletion(_ monitor: Monitor, after sleeps: Int) async throws {
        try await waitFor { monitor.finished || (monitor.clock.isWaiting && monitor.clock.sleepCount > sleeps) }
        try #require(!monitor.finished)
    }

    /// R1-R3 outcome contract, including the nil-read invalidation branch.
    /// Falsifier: return .settled/.retryableFailure for an eligible lost
    /// request token, either after bytes arrive or after a nil read.
    @Test(arguments: [CLIKind.claude, CLIKind.codex], [true, false])
    func eligibleLostRequestReportsSupersededForValidAndMissingBytes(cli: CLIKind, missing: Bool) async throws {
        let f = try await makeFixture(cli)
        let probe = SessionTitleMonitoringTests.Probe(SessionTitleMonitoringTests.revision())
        let before = f.reader.count
        f.reader.serve(nil, held: true)
        try await withMonitor(f, probe: probe) { monitor in
            let a = monitor.startExplicit(f)
            try await waitFor { f.reader.parkedIDs.contains(before + 1) }
            let b = monitor.startExplicit(f)
            try await waitFor { f.reader.parkedIDs.contains(before + 2) }
            try #require(f.reader.parkedIDs == Set([before + 1, before + 2]))
            try #require(f.reader.release(before + 1, with: missing ? nil : f.bytes("Stale")))
            #expect(await a.value == .superseded)
            #expect(f.pane.sessionTitle == "Old" && f.durableTitle == "Old")
            try #require(f.reader.release(before + 2, with: nil))
            #expect(await b.value == .retryableFailure)
            f.reader.serve(f.bytes("New"))
            #expect(await f.workspace.refreshSessionTitle(for: f.pane.id) == .settled)
            #expect(f.pane.sessionTitle == "New" && f.durableTitle == "New")
        }
    }

    /// Amendment R5, green-by-design characterization: a lost request
    /// that also loses eligibility settles instead of requesting retry.
    /// Falsifier: classify token loss as .superseded before checking the
    /// cancellation/live-pane/presentation eligibility of that request.
    @Test(arguments: [CLIKind.claude, CLIKind.codex], ["cancel", "delete", "presentation"])
    func revokedLostRequestSettlesWithoutPublishing(cli: CLIKind, revoke: String) async throws {
        let f = try await makeFixture(cli)
        let probe = SessionTitleMonitoringTests.Probe(SessionTitleMonitoringTests.revision())
        let before = f.reader.count
        let writes = f.store.sessionTitleWrites.count
        f.reader.serve(nil, held: true)
        try await withMonitor(f, probe: probe) { monitor in
            let a = monitor.startExplicit(f, presented: true)
            try await waitFor { f.reader.parkedIDs.contains(before + 1) }
            let b = monitor.startExplicit(f, presented: true)
            try await waitFor { f.reader.parkedIDs.contains(before + 2) }
            try #require(f.reader.parkedIDs == Set([before + 1, before + 2]))
            if revoke == "cancel" {
                a.cancel()
                try #require(a.isCancelled)
            } else if revoke == "delete" {
                f.workspace.closePane(id: f.pane.id)
                try #require(!f.workspace.panes.contains { $0 === f.pane })
            } else {
                let other = f.workspace.openPane(projectID: nil, folderPath: f.pane.identity.folderPath,
                    displayName: "Other", workstreamID: f.pane.workstreamID, cli: .shell, select: true)
                try #require(f.workspace.presentedPane(inWindow: f.window) === other)
            }
            try #require(f.reader.release(before + 1, with: f.bytes("Late")))
            #expect(await a.value == .settled)
            try #require(f.reader.release(before + 2, with: nil))
            let bOutcome = await b.value
            #expect(bOutcome == (revoke == "cancel" ? .retryableFailure : .settled))
            #expect(f.pane.sessionTitle == "Old")
            #expect(f.store.sessionTitleWrites.count == writes)
        }
        let replacement = try await makeFixture(cli)
        replacement.reader.serve(replacement.bytes("Replacement"))
        #expect(await replacement.workspace.refreshSessionTitle(for: replacement.pane.id) == .settled)
        #expect(replacement.pane.sessionTitle == "Replacement" && replacement.durableTitle == "Replacement")
    }

    /// Amendment R1 (old first) and R2 (winner first), both CLIs.
    /// Falsifier: classify lost newest-request ownership as .settled.
    /// Removing the newest-request apply guard separately publishes Stale.
    @Test(arguments: [CLIKind.claude, CLIKind.codex], [true, false])
    func failedWinningReadLeavesOneUnchangedRevisionRetry(cli: CLIKind, oldFirst: Bool) async throws {
        try await exerciseWinningFailure(cli: cli, oldFirst: oldFirst, persistence: false)
    }

    /// Amendment R3, both orders and both CLIs. Falsifier: superseded
    /// settles the revision, or a failed winning store write is settled.
    /// In-memory New plus durable Old prove the write failure was reached.
    @Test(arguments: [CLIKind.claude, CLIKind.codex], [true, false])
    func failedWinningPersistenceLeavesOneUnchangedRevisionRetry(cli: CLIKind, oldFirst: Bool) async throws {
        try await exerciseWinningFailure(cli: cli, oldFirst: oldFirst, persistence: true)
    }

    private func exerciseWinningFailure(cli: CLIKind, oldFirst: Bool, persistence: Bool) async throws {
        let f = try await makeFixture(cli)
        let source = try #require(f.workspace.sessionTitleSource(for: f.pane))
        let probe = SessionTitleMonitoringTests.Probe(SessionTitleMonitoringTests.revision())
        let before = f.reader.count
        let writes = f.store.sessionTitleWrites.count
        f.reader.serve(nil, held: true)
        try await withMonitor(f, probe: probe) { monitor in
            let sleeps = monitor.clock.sleepCount
            guard let a = try await beginPeriodic(f, monitor) else { return }
            let b = monitor.startExplicit(f)
            let bID = a + 1
            try await waitFor { f.reader.parkedIDs.contains(bID) }
            try #require(f.reader.parkedIDs == Set([a, bID]), "A and B own distinct parked reader calls")
            try #require(f.workspace.sessionTitleSource(for: f.pane) == source)
            if persistence { f.store.updatePaneSessionTitleError = CocoaError(.fileWriteNoPermission) }

            if oldFirst {
                try #require(f.reader.release(a, with: f.bytes("Stale")))
                try await waitForPeriodicCompletion(monitor, after: sleeps)
                try #require(f.reader.parkedIDs == Set([bID]), "only B remains suspended")
                #expect(f.pane.sessionTitle == "Old")
                #expect(f.durableTitle == "Old")
                try #require(f.reader.release(bID, with: persistence ? f.bytes("New") : nil))
                #expect(await b.value == .retryableFailure)
            } else {
                try #require(f.reader.release(bID, with: persistence ? f.bytes("New") : nil))
                #expect(await b.value == .retryableFailure)
                try #require(f.reader.parkedIDs == Set([a]), "A remains suspended after B completed")
                try #require(f.reader.release(a, with: f.bytes("Stale")))
                try await waitForPeriodicCompletion(monitor, after: sleeps)
            }
            #expect(f.pane.sessionTitle == (persistence ? "New" : "Old"))
            #expect(f.durableTitle == "Old")
            #expect(f.store.sessionTitleWrites.count == writes)
            #expect(f.reader.count - before == 2, "one periodic read plus the explicit winner")

            f.store.updatePaneSessionTitleError = nil
            f.reader.serve(f.bytes("New"))
            try await tick(monitor)
            #expect(f.reader.count - before == 3, "unchanged source/revision gets exactly one periodic retry")
            #expect(f.pane.sessionTitle == "New")
            #expect(f.durableTitle == "New")
            #expect(f.store.sessionTitleWrites.count == writes + 1)
            #expect(f.workspace.sessionTitleSource(for: f.pane) == source)
            #expect(probe.calls.count == 2)
            for _ in 0..<6 { try await tick(monitor) }
            #expect(f.reader.count - before == 3, "six unchanged opportunities do no further content reads")
            #expect(f.store.sessionTitleWrites.count == writes + 1)
        }
    }

    /// Amendment R4. Falsifiers: refund .superseded attempts (third read
    /// appears during six more ticks), or fail to reset on revision change
    /// or disappearance/reappearance. Literal budget is 1 + 1 = 2 reads;
    /// the two explicit failed winners are counted separately.
    @Test(arguments: [CLIKind.claude, CLIKind.codex], ["revision", "reappearance"])
    func supersededAttemptsStayCappedAndResetOnlyForAChangedObservation(cli: CLIKind, reset: String) async throws {
        let f = try await makeFixture(cli)
        let probe = SessionTitleMonitoringTests.Probe(SessionTitleMonitoringTests.revision())
        let before = f.reader.count
        try await withMonitor(f, probe: probe) { monitor in
            for _ in 0..<2 {
                f.reader.serve(nil, held: true)
                let sleeps = monitor.clock.sleepCount
                guard let a = try await beginPeriodic(f, monitor) else { return }
                let b = monitor.startExplicit(f)
                let bID = a + 1
                try await waitFor { f.reader.parkedIDs.contains(bID) }
                try #require(f.reader.parkedIDs == Set([a, bID]))
                try #require(f.reader.release(bID, with: nil))
                #expect(await b.value == .retryableFailure)
                try #require(f.reader.release(a, with: f.bytes("Stale")))
                try await waitForPeriodicCompletion(monitor, after: sleeps)
            }
            #expect(f.reader.count - before == 4, "two periodic plus two explicit reads")
            f.reader.serve(nil)
            for _ in 0..<6 { try await tick(monitor) }
            #expect(f.reader.count - before == 4, "supersession consumes rather than refunds its attempt")
            #expect(f.pane.sessionTitle == "Old" && f.durableTitle == "Old")

            if reset == "revision" {
                probe.serve(SessionTitleMonitoringTests.revision(changed: 2))
            } else {
                probe.serve(nil)
                try await tick(monitor)
                #expect(f.reader.count - before == 4)
                probe.serve(SessionTitleMonitoringTests.revision())
            }
            try await tick(monitor)
            try await tick(monitor)
            #expect(f.reader.count - before == 6, "replacement observation restores two failing read opportunities")
            for _ in 0..<6 { try await tick(monitor) }
            #expect(f.reader.count - before == 6)

            f.reader.serve(f.bytes("Recovered"))
            probe.serve(SessionTitleMonitoringTests.revision(changed: 3))
            try await tick(monitor)
            #expect(f.reader.count - before == 7)
            #expect(f.pane.sessionTitle == "Recovered" && f.durableTitle == "Recovered")
        }
    }
}
