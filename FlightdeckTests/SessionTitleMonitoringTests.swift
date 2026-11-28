import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// Live sidebar rename matrix R1-R15. All content and metadata are injected;
/// the default metadata probe is exercised only against this suite's files.
@MainActor
@Suite("Session title monitoring")
struct SessionTitleMonitoringTests {
    /// The workspace's fake workstream store uses a table-less placeholder
    /// database, so API providers need their own injected store too.
    final class ProviderStore: AIProviderStore {
        private var rows: [AIProviderRecord] = []
        private var tombstones: Set<String> = []
        func loadAll() throws -> [AIProviderRecord] { rows }
        func insert(_ record: AIProviderRecord) throws { rows.append(record) }
        func update(_ record: AIProviderRecord) throws {
            rows = rows.map { $0.id == record.id ? record : $0 }
        }
        func delete(id: UUID, tombstoningAccount account: String) throws {
            rows.removeAll { $0.id == id }
            tombstones.insert(account)
        }
        func insertTombstone(account: String) throws { tombstones.insert(account) }
        func deleteTombstone(account: String) throws { tombstones.remove(account) }
        func loadTombstones() throws -> [String] { tombstones.sorted() }
    }

    /// One suspended sleep per pass. Teardown resumes every continuation;
    /// the ceiling makes a runaway loop an issue instead of a wedged host.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: CheckedContinuation<Void, Error>?
        private var stopped = false
        private var durations: [Duration] = []
        var sleepCount: Int { lock.withLock { durations.count } }
        var isWaiting: Bool { lock.withLock { pending != nil } }
        var requestedDurations: [Duration] { lock.withLock { durations } }

        func sleep(_ duration: Duration) async throws {
            try await withCheckedThrowingContinuation { continuation in
                let reject = lock.withLock {
                    durations.append(duration)
                    if stopped || durations.count > 64 { return true }
                    pending = continuation
                    return false
                }
                if reject {
                    if sleepCount > 64 { Issue.record("monitor exceeded fixture's 64-sleep ceiling") }
                    continuation.resume(throwing: CancellationError())
                }
            }
        }

        func advance() {
            let continuation = lock.withLock {
                let result = pending
                pending = nil
                return result
            }
            continuation?.resume()
        }

        func finish() {
            let continuation = lock.withLock {
                stopped = true
                let result = pending
                pending = nil
                return result
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var revision: SessionTitleFileRevision?
        private var paths: [String] = []
        init(_ revision: SessionTitleFileRevision?) { self.revision = revision }
        var calls: [String] { lock.withLock { paths } }
        func serve(_ revision: SessionTitleFileRevision?) { lock.withLock { self.revision = revision } }
        func read(_ path: String) async -> SessionTitleFileRevision? {
            lock.withLock { paths.append(path); return revision }
        }
    }

    @MainActor
    struct Fixture {
        let workspace: PaneWorkspace
        let store: FakeWorkstreamStore
        let tail: SessionTitleRefreshTests.TailReader
        let index: SessionTitleRefreshTests.IndexReader
        let pane: PaneSession
        let window: WindowID
        let path: String
        let thread: UUID
        var contentReads: Int { pane.cli == .claude ? tail.calls.count : index.callCount }
        var durableTitle: String? { store.panes.first(where: { $0.id == pane.id })?.sessionTitle }
        func serve(_ title: String) {
            if pane.cli == .claude {
                tail.serve(SessionTitleRefreshTests.customTitleTail(title), for: path)
            } else {
                index.serve(SessionTitleRefreshTests.codexIndex([(thread.uuidString, title)]))
            }
        }
        func serveFailure() {
            if pane.cli == .claude { tail.serve(nil, for: path) }
            else { index.serve(nil) }
        }
    }

    static func revision(inode: UInt64 = 10, size: UInt64 = 100, modified: Int64 = 1, changed: Int64 = 1) -> SessionTitleFileRevision {
        SessionTitleFileRevision(device: 7, inode: inode, byteCount: size,
            modifiedSeconds: 100, modifiedNanoseconds: modified,
            changedSeconds: 100, changedNanoseconds: changed)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(condition(), "fixture reached the requested async boundary")
    }

    /// Hook and selection triggers reserve their request tokens synchronously.
    /// This awaited refresh supersedes them before their queued tasks can read.
    /// Its observed content read and visible/durable Old establish completion
    /// before a test changes bytes or records its exact polling read delta.
    private func settle(_ fixture: Fixture) async throws {
        let source = try #require(fixture.workspace.sessionTitleSource(for: fixture.pane))
        try #require(source.cli == fixture.pane.cli)
        try #require(source.sessionID == fixture.thread)
        if fixture.pane.cli == .claude {
            try #require(source.path == fixture.path)
        } else {
            try #require(source.path.hasSuffix("/.codex/session_index.jsonl"))
        }
        let reads = fixture.contentReads
        let outcome = await fixture.workspace.refreshSessionTitle(for: fixture.pane.id)
        try #require(outcome == .settled)
        try #require(fixture.contentReads > reads, "the awaited startup refresh read the learned source")
        try #require(fixture.workspace.sessionTitleSource(for: fixture.pane) == source)
        try #require(fixture.pane.sessionTitle == "Old")
        try #require(fixture.durableTitle == "Old")
    }

    private func makeFixture(cli: CLIKind = .claude, learnSource: Bool = true) async throws -> Fixture {
        let store = FakeWorkstreamStore()
        let tail = SessionTitleRefreshTests.TailReader()
        let index = SessionTitleRefreshTests.IndexReader()
        let suite = "com.klassconcepts.Flightdeck.tests.title-monitor.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let locator = CLIExecutableLocator(defaults: defaults,
            candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(), workstreamStore: store,
            portFactory: { FakeChildProcessPort() }, locator: locator,
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false,
                currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: TestScratch.root.appendingPathComponent("monitor-derived-\(UUID().uuidString)"),
            spawnPermittedOverride: true, quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            providerSecureValueStore: InMemorySecureValueStore(),
            aiProviderStore: ProviderStore(),
            apiChatStore: FakeAPIChatStore(),
            transcriptTailReader: { path, bound in await tail.read(path, bound) },
            codexIndexReader: { _ in await index.read() })
        let workstream = try #require(workspace.createWorkstream(name: "Monitor")?.id)
        let window = workspace.windows.openWindowIDs.first ?? workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstream, in: window)
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(window)
        let folder = TestScratch.root.appendingPathComponent("monitor-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pane = workspace.openPane(projectID: nil, folderPath: folder.path,
            displayName: "Monitor pane", workstreamID: workstream, cli: cli, select: false)
        try #require(pane.state == .running)
        let thread: UUID
        if cli == .claude { thread = try #require(pane.claudeSessionID) }
        else { thread = try #require(UUID(uuidString: SessionTitleRefreshTests.threadA)) }
        let path = folder.appendingPathComponent("\(thread.uuidString).jsonl").path
        let fixture = Fixture(workspace: workspace, store: store, tail: tail,
            index: index, pane: pane, window: window, path: path, thread: thread)
        fixture.serve("Old")
        if !learnSource { return fixture }
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: pane.id))
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
            sessionID: thread, cwd: try CanonicalPathGuard.canonical(folder.path),
            transcriptPath: path, source: "startup"))
        workspace.selectPane(id: pane.id)
        try await settle(fixture)
        try #require(workspace.presentedPane(inWindow: window)?.id == pane.id)
        return fixture
    }

    private func withMonitor(_ fixture: Fixture, probe: Probe,
        body: (Clock) async throws -> Void) async throws {
        let clock = Clock()
        let task = Task {
            await fixture.workspace.monitorSessionTitle(for: fixture.pane.id, inWindow: fixture.window,
                fileRevision: { path in await probe.read(path) },
                sleep: { duration in try await clock.sleep(duration) })
        }
        do {
            try await waitFor { clock.isWaiting }
            try await body(clock)
            task.cancel()
            clock.finish()
            await task.value
        } catch {
            task.cancel()
            clock.finish()
            await task.value
            throw error
        }
    }

    private func tick(_ clock: Clock) async throws {
        let before = clock.sleepCount
        try #require(clock.isWaiting, "premise: pass begins at a parked sleep")
        clock.advance()
        try await waitFor { clock.isWaiting && clock.sleepCount > before }
        #expect(clock.requestedDurations.allSatisfy { $0 == .seconds(2) })
    }

    private func expectSurfaces(_ fixture: Fixture, title: String) throws {
        #expect(fixture.pane.sessionTitle == title)
        let row = try #require(fixture.workspace.railModel(inWindow: fixture.window)
            .sections.flatMap(\.rows).first(where: { $0.id == fixture.pane.id }))
        #expect(row.title == title)
        #expect(PaneHeaderModel.make(runtime: fixture.workspace.presentedRuntime(inWindow: fixture.window)).title == title)
        #expect(fixture.durableTitle == title)
    }

    /// R1: skipping the changed-source refresh leaves Old at every surface.
    /// Recovery via the existing explicit refresh proves New bytes were valid.
    @Test func selectedClaudeRenamesWithoutReselection() async throws {
        let f = try await makeFixture()
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        f.pane.attach(to: container)
        let attachedView = try #require(container.subviews.first)
        try #require(f.pane.isTerminalViewAttachedForTesting)
        let port = try #require(f.pane.port as? FakeChildProcessPort)
        let starts = port.startedRequests.count
        let pid = port.processIdentifier
        let selected = f.workspace.selectedPaneID
        let identity = f.pane.id
        let probe = Probe(Self.revision())
        try await withMonitor(f, probe: probe) { clock in
            try await tick(clock)
            f.tail.serve(SessionTitleRefreshTests.customTitleTail("New")
                + SessionTitleRefreshTests.aiTitleTail("Stale automatic title"), for: f.path)
            probe.serve(Self.revision(modified: 2, changed: 2))
            try await tick(clock)
            #expect(probe.calls == [f.path, f.path])
            try expectSurfaces(f, title: "New")
            #expect(f.workspace.selectedPaneID == selected)
            #expect(f.workspace.presentedPane(inWindow: f.window) === f.pane)
            #expect(f.pane.id == identity)
            #expect(f.pane.claudeSessionID == f.thread)
            #expect(f.pane.port === port)
            #expect(attachedView.superview === container)
            #expect(f.pane.isTerminalViewAttachedForTesting)
            #expect(port.startedRequests.count == starts)
            #expect(port.processIdentifier == pid)
            await f.workspace.refreshSessionTitle(for: f.pane.id)
            try expectSurfaces(f, title: "New")
        }
    }

    /// R2: skipping periodic ingestion or taking the first index occurrence
    /// leaves Old. A second rename and unrelated thread distinguish both bugs.
    @Test func selectedCodexRenamesTwiceWithoutReselection() async throws {
        let f = try await makeFixture(cli: .codex)
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        f.pane.attach(to: container)
        let attachedView = try #require(container.subviews.first)
        try #require(f.pane.isTerminalViewAttachedForTesting)
        let port = f.pane.port
        let selected = f.workspace.selectedPaneID
        let probe = Probe(Self.revision())
        try await withMonitor(f, probe: probe) { clock in
            try await tick(clock)
            f.index.serve(SessionTitleRefreshTests.codexIndex([
                (f.thread.uuidString, "Old"), (f.thread.uuidString, "New"),
                (SessionTitleRefreshTests.threadB, "Unrelated")]))
            probe.serve(Self.revision(modified: 2, changed: 2))
            try await tick(clock)
            try expectSurfaces(f, title: "New")
            await f.workspace.refreshSessionTitle(for: f.pane.id)
            try expectSurfaces(f, title: "New")
            f.index.serve(SessionTitleRefreshTests.codexIndex([
                (f.thread.uuidString, "Old"), (f.thread.uuidString, "New"),
                (f.thread.uuidString, "Newer"), (SessionTitleRefreshTests.threadB, "Unrelated")]))
            probe.serve(Self.revision(modified: 3, changed: 3))
            try await tick(clock)
            #expect(probe.calls.count == 3)
            #expect(probe.calls.allSatisfy { $0.hasSuffix("/.codex/session_index.jsonl") })
            try expectSurfaces(f, title: "Newer")
            #expect(f.workspace.selectedPaneID == selected)
            #expect(f.pane.claudeSessionID == f.thread)
            #expect(f.pane.port === port)
            #expect(attachedView.superview === container)
            #expect(f.pane.isTerminalViewAttachedForTesting)
            await f.workspace.refreshSessionTitle(for: f.pane.id)
            try expectSurfaces(f, title: "Newer")
        }
    }

    /// R3: resolving through global selection/keyness updates B instead of A.
    /// Both windows must update while attention and selection remain unchanged.
    @Test func nonKeyWindowMonitorsItsOwnPresentedPane() async throws {
        let f = try await makeFixture()
        let workspace = f.workspace
        let workstreamB = try #require(workspace.createWorkstream(name: "Second")?.id)
        let windowB = workspace.windows.claimWindow()
        workspace.windows.host(workstream: workstreamB, in: windowB)
        workspace.contentSizeDidChange(windowID: windowB, size: CGSize(width: 800, height: 600))
        let paneB = workspace.openPane(projectID: nil, folderPath: f.pane.identity.folderPath,
            displayName: "B", workstreamID: workstreamB, select: false)
        try #require(paneB.state == .running)
        let idB = try #require(paneB.claudeSessionID)
        let pathB = f.path + ".B"
        f.tail.serve(SessionTitleRefreshTests.customTitleTail("Old"), for: pathB)
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: paneB.id))
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
            sessionID: idB, cwd: try CanonicalPathGuard.canonical(f.pane.identity.folderPath),
            transcriptPath: pathB, source: "startup"))
        workspace.windows.noteWindowBecameKey(windowB)
        workspace.selectPane(id: paneB.id)
        let b = Fixture(workspace: workspace, store: f.store, tail: f.tail, index: f.index,
            pane: paneB, window: windowB, path: pathB, thread: idB)
        try await settle(b)
        try #require(workspace.selectedPaneID == paneB.id)
        try #require(workspace.windows.isKeyWindow(windowB))
        try #require(workspace.presentedPane(inWindow: f.window)?.id == f.pane.id)
        f.pane.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "monitor-A"))
        try #require(f.pane.attention == .needsYou)
        let aProbe = Probe(Self.revision())
        let bProbe = Probe(Self.revision())
        try await withMonitor(f, probe: aProbe) { aClock in
            try await withMonitor(b, probe: bProbe) { bClock in
                f.serve("Window A")
                b.serve("Window B")
                try await tick(aClock)
                try await tick(bClock)
                try expectSurfaces(f, title: "Window A")
                try expectSurfaces(b, title: "Window B")
                #expect(workspace.selectedPaneID == paneB.id)
                #expect(workspace.windows.isKeyWindow(windowB))
                #expect(f.pane.attention == .needsYou)
            }
        }
    }

    /// R4: reading every tick or retrying a valid absence breaks the exact
    /// count; preserving Old for unnamed/malformed data is characterization.
    @Test(arguments: ["named", "unnamed", "malformed"])
    func unchangedRevisionIsReadExactlyOnce(shape: String) async throws {
        let f = try await makeFixture(cli: shape == "unnamed" ? .codex : .claude)
        if shape == "unnamed" {
            f.index.serve(SessionTitleRefreshTests.codexIndex([(SessionTitleRefreshTests.threadB, "Other")]))
        } else if shape == "malformed" {
            f.tail.serve(Data("not JSON\n{\"type\":\"custom-title\",\"customTitle\":\"Unterminated\"}".utf8), for: f.path)
        }
        let before = f.contentReads
        let probe = Probe(Self.revision())
        try await withMonitor(f, probe: probe) { clock in
            for _ in 0..<9 { try await tick(clock) }
            #expect(f.contentReads - before == 1)
            #expect(probe.calls.count == 9)
            #expect(f.pane.sessionTitle == "Old")
            f.serve("Next revision")
            probe.serve(Self.revision(modified: 2, changed: 2))
            try await tick(clock)
            #expect(f.contentReads - before == 2)
            try expectSurfaces(f, title: "Next revision")
        }
    }

    /// R5: retaining the cache across a missing probe hides a recreated file
    /// even when the original complete revision tuple is reused.
    @Test func disappearanceForgetsRevisionAndAppearanceRetries() async throws {
        let f = try await makeFixture()
        let probe = Probe(nil)
        let before = f.contentReads
        try await withMonitor(f, probe: probe) { clock in
            try await tick(clock)
            #expect(f.contentReads == before)
            f.serve("Appeared")
            probe.serve(Self.revision())
            try await tick(clock)
            #expect(f.contentReads - before == 1)
            try expectSurfaces(f, title: "Appeared")
            probe.serve(nil)
            try await tick(clock)
            #expect(f.contentReads - before == 1)
            f.serve("Reappeared")
            probe.serve(Self.revision())
            try await tick(clock)
            #expect(f.contentReads - before == 2)
            try expectSurfaces(f, title: "Reappeared")
        }
    }

    /// R6: zero retry, unlimited retry, or failing to reset the two-attempt
    /// budget breaks these literal read counts and the visible recovery.
    @Test(arguments: [CLIKind.claude, CLIKind.codex])
    func readerFailureRetriesOnceThenWaitsForNewRevision(cli: CLIKind) async throws {
        let f = try await makeFixture(cli: cli)
        f.serveFailure()
        let before = f.contentReads
        let probe = Probe(Self.revision())
        try await withMonitor(f, probe: probe) { clock in
            try await tick(clock)
            #expect(f.contentReads - before == 1)
            #expect(f.pane.sessionTitle == "Old")
            f.serve("Recovered")
            try await tick(clock)
            #expect(f.contentReads - before == 2)
            try expectSurfaces(f, title: "Recovered")
            f.serveFailure()
            probe.serve(Self.revision(modified: 2, changed: 2))
            for _ in 0..<8 { try await tick(clock) }
            #expect(f.contentReads - before == 4)
            #expect(f.pane.sessionTitle == "Recovered")
            f.serve("New revision recovery")
            probe.serve(Self.revision(modified: 3, changed: 3))
            try await tick(clock)
            #expect(f.contentReads - before == 5)
            try expectSurfaces(f, title: "New revision recovery")
        }
    }

    /// R7: caching by size/mtime alone misses both inode replacement and
    /// same-inode ctime changes. All other fields are independently literal.
    @Test(arguments: ["inode", "ctime"])
    func fullRevisionTupleDetectsSameSizedRewrite(field: String) async throws {
        let f = try await makeFixture()
        let initial = Self.revision()
        let replacement = field == "inode"
            ? Self.revision(inode: 11) : Self.revision(changed: 2)
        try #require(initial != replacement)
        try #require(initial.byteCount == replacement.byteCount)
        try #require(initial.modifiedSeconds == replacement.modifiedSeconds)
        try #require(initial.modifiedNanoseconds == replacement.modifiedNanoseconds)
        let probe = Probe(initial)
        let before = f.contentReads
        try await withMonitor(f, probe: probe) { clock in
            try await tick(clock)
            #expect(f.contentReads - before == 1)
            f.serve("Rewrite")
            probe.serve(replacement)
            try await tick(clock)
            #expect(f.contentReads - before == 2)
            try expectSurfaces(f, title: "Rewrite")
        }
    }

    /// R7 real probe: omitting inode from the stat revision hides an atomic
    /// replacement whose length and nanosecond mtime are both unchanged.
    @Test func defaultProbeDistinguishesAtomicSameSizeSameMtimeReplacement() async throws {
        let directory = TestScratch.root.appendingPathComponent("monitor-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source")
        let replacement = directory.appendingPathComponent("replacement")
        try Data("Old".utf8).write(to: source)
        try Data("New".utf8).write(to: replacement)
        let times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789),
                     timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789)]
        let originalTimes = source.path.withCString { path in
            times.withUnsafeBufferPointer { utimensat(AT_FDCWD, path, $0.baseAddress, 0) }
        }
        let replacementTimes = replacement.path.withCString { path in
            times.withUnsafeBufferPointer { utimensat(AT_FDCWD, path, $0.baseAddress, 0) }
        }
        try #require(originalTimes == 0 && replacementTimes == 0)
        var beforeStat = stat()
        try #require(lstat(source.path, &beforeStat) == 0)
        let before = await PaneWorkspace.readSessionTitleFileRevision(path: source.path)
        let replaced = replacement.path.withCString { replacementPath in
            source.path.withCString { sourcePath in Darwin.rename(replacementPath, sourcePath) }
        }
        try #require(replaced == 0)
        var afterStat = stat()
        try #require(lstat(source.path, &afterStat) == 0)
        try #require(beforeStat.st_size == 3 && afterStat.st_size == 3)
        try #require(beforeStat.st_mtimespec.tv_sec == afterStat.st_mtimespec.tv_sec)
        try #require(beforeStat.st_mtimespec.tv_nsec == afterStat.st_mtimespec.tv_nsec)
        try #require(beforeStat.st_ino != afterStat.st_ino)
        let after = await PaneWorkspace.readSessionTitleFileRevision(path: source.path)
        #expect(before != nil)
        #expect(after != nil)
        #expect(before?.byteCount == 3)
        #expect(after?.byteCount == 3)
        #expect(before?.modifiedNanoseconds == 123_456_789)
        #expect(before != after)
    }

    /// R8: treating failed persistence as settled prevents the same-revision
    /// retry; unbounded retry exceeds two content attempts. Memory stays visible.
    @Test(arguments: [CLIKind.claude, CLIKind.codex])
    func persistenceFailureRetriesOnceAndKeepsVisibleTitle(cli: CLIKind) async throws {
        let f = try await makeFixture(cli: cli)
        let probe = Probe(Self.revision())
        let before = f.contentReads
        f.serve("Visible")
        f.store.updatePaneSessionTitleError = CocoaError(.fileWriteNoPermission)
        try await withMonitor(f, probe: probe) { clock in
            try await tick(clock)
            #expect(f.pane.sessionTitle == "Visible")
            #expect(f.durableTitle == "Old")
            #expect(f.contentReads - before == 1)
            f.store.updatePaneSessionTitleError = nil
            try await tick(clock)
            #expect(f.contentReads - before == 2)
            try expectSurfaces(f, title: "Visible")
            f.store.updatePaneSessionTitleError = CocoaError(.fileWriteNoPermission)
            f.serve("Still visible")
            probe.serve(Self.revision(modified: 2, changed: 2))
            for _ in 0..<8 { try await tick(clock) }
            #expect(f.contentReads - before == 4)
            #expect(f.pane.sessionTitle == "Still visible")
            #expect(f.durableTitle == "Visible")
            f.store.updatePaneSessionTitleError = nil
            f.serve("Durable again")
            probe.serve(Self.revision(modified: 3, changed: 3))
            try await tick(clock)
            #expect(f.contentReads - before == 5)
            try expectSurfaces(f, title: "Durable again")
        }
    }
}

// Batch B uses the same production fixtures as batch A. No virtual clock
// owns a workspace, and every parked reader is released before task teardown.
extension SessionTitleMonitoringTests {
    private final class MonitorProgress {
        var finished = false
    }

    private final class ParkedProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<SessionTitleFileRevision?, Never>?
        private var stopped = false
        var isParked: Bool { lock.withLock { continuation != nil } }

        func read(_ path: String) async -> SessionTitleFileRevision? {
            await withCheckedContinuation { pending in
                let finish = lock.withLock {
                    if stopped { return true }
                    continuation = pending
                    return false
                }
                if finish { pending.resume(returning: nil) }
            }
        }

        func release(_ revision: SessionTitleFileRevision?) {
            let pending = lock.withLock {
                stopped = true
                let result = continuation
                continuation = nil
                return result
            }
            pending?.resume(returning: revision)
        }
    }

    private func withControlledMonitor(
        _ f: Fixture,
        paneID: PaneID? = nil,
        fileRevision: @escaping @Sendable (String) async -> SessionTitleFileRevision?,
        releaseMetadata: () -> Void = {},
        body: (Clock, MonitorProgress, Task<Void, Never>) async throws -> Void
    ) async throws {
        let clock = Clock()
        let progress = MonitorProgress()
        let task = Task {
            await f.workspace.monitorSessionTitle(for: paneID ?? f.pane.id, inWindow: f.window,
                fileRevision: fileRevision, sleep: { try await clock.sleep($0) })
            progress.finished = true
        }
        func release() {
            task.cancel()
            releaseMetadata()
            f.tail.setParking(false)
            f.tail.resumeAllParked()
            f.index.setParking(false)
            f.index.resumeAllParked()
            clock.finish()
        }
        do {
            try await waitFor { clock.isWaiting || progress.finished }
            try await body(clock, progress, task)
            release()
            await task.value
        } catch {
            release()
            await task.value
            throw error
        }
    }

    private func setContentParking(_ f: Fixture, _ enabled: Bool) {
        if f.pane.cli == .claude { f.tail.setParking(enabled) }
        else { f.index.setParking(enabled) }
    }

    private func contentIsParked(_ f: Fixture) -> Bool {
        f.pane.cli == .claude ? f.tail.parkedPaths.contains(f.path) : f.index.parkedCount > 0
    }

    private func releaseContent(_ f: Fixture, title: String) {
        setContentParking(f, false)
        if f.pane.cli == .claude {
            f.tail.resumeAllParked(with: SessionTitleRefreshTests.customTitleTail(title))
        } else {
            f.index.resumeAllParked(with: SessionTitleRefreshTests.codexIndex([(f.thread.uuidString, title)]))
        }
    }

    /// R9: removing the newest-request guard lets a same-source, same-tier
    /// Old completion replace a newer completed New in memory and storage.
    @Test(arguments: [CLIKind.claude, CLIKind.codex])
    func newestSameSourceRefreshWinsEvenWhenOldReadCompletesLast(cli: CLIKind) async throws {
        let f = try await makeFixture(cli: cli)
        setContentParking(f, true)
        let old = Task { await f.workspace.refreshSessionTitle(for: f.pane.id) }
        do {
            try await waitFor { contentIsParked(f) }
            try #require(contentIsParked(f), "premise: old same-source request is suspended")
            setContentParking(f, false)
            f.serve("New")
            await f.workspace.refreshSessionTitle(for: f.pane.id)
            try #require(f.pane.sessionTitle == "New")
            try #require(f.durableTitle == "New")
            releaseContent(f, title: "Old")
            await old.value
            try expectSurfaces(f, title: "New")
            #expect(f.store.sessionTitleWrites.last?.title == "New")
        } catch {
            releaseContent(f, title: "Old")
            await old.value
            throw error
        }
    }

    /// R10: removing the source/live-pane guard permits Old from a parked
    /// monitor read after routed /resume or close. The new source is allowed.
    @Test(arguments: ["resume", "close"])
    func monitorDiscardsReadAfterSourceReplacementOrPaneClose(event: String) async throws {
        let f = try await makeFixture()
        let probe = Probe(Self.revision())
        setContentParking(f, true)
        try await withControlledMonitor(f, fileRevision: { await probe.read($0) }) { clock, progress, _ in
            let sleeps = clock.sleepCount
            clock.advance()
            try await waitFor { contentIsParked(f) || clock.sleepCount > sleeps || progress.finished }
            #expect(contentIsParked(f), "periodic path must enter the injected content reader")
            guard contentIsParked(f) else { return }
            setContentParking(f, false)
            let writes = f.store.sessionTitleWrites.count
            let newID = UUID()
            let newPath = f.path + ".resumed"
            if event == "resume" {
                let token = SpawnToken.mint()
                try #require(f.workspace.attention.register(token: token, paneID: f.pane.id))
                f.tail.serve(SessionTitleRefreshTests.customTitleTail("New source"), for: newPath)
                f.workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
                    sessionID: newID, cwd: try CanonicalPathGuard.canonical(f.pane.identity.folderPath),
                    transcriptPath: newPath, source: "resume"))
                try #require(f.pane.claudeSessionID == newID)
                try #require(f.pane.mainSessionTranscriptPath == newPath)
            } else {
                f.workspace.closePane(id: f.pane.id)
                try #require(!f.workspace.panes.contains { $0.id == f.pane.id })
            }
            releaseContent(f, title: "Late old source")
            try await waitFor { clock.isWaiting || progress.finished }
            #expect(!f.store.sessionTitleWrites.dropFirst(writes).contains { $0.title == "Late old source" })
            #expect(f.pane.sessionTitle != "Late old source")
            if event == "resume" {
                await f.workspace.refreshSessionTitle(for: f.pane.id)
                try expectSurfaces(f, title: "New source")
                probe.serve(Self.revision(modified: 2, changed: 2))
                try #require(clock.isWaiting)
                let before = f.tail.calls.count
                try await tick(clock)
                #expect(f.tail.calls.count == before + 1)
                #expect(f.tail.calls.last?.path == newPath)
            }
        }
        if event == "close" {
            let replacement = try await makeFixture()
            replacement.serve("Replacement")
            try await withMonitor(replacement, probe: Probe(Self.revision())) { clock in
                try await tick(clock)
                try expectSurfaces(replacement, title: "Replacement")
            }
        }
    }

    /// R11: omitting presentation validation after metadata suspension
    /// permits a content read for a pane no longer presented by that window;
    /// deleting cancellation validation also reads after a cancelled probe.
    @Test(arguments: ["select", "window-close", "cancel"])
    func metadataCompletionCannotReadAfterPresentationChanges(event: String) async throws {
        let f = try await makeFixture()
        let probe = ParkedProbe()
        let reads = f.contentReads
        try await withControlledMonitor(f, fileRevision: { await probe.read($0) },
            releaseMetadata: { probe.release(nil) }) { clock, progress, task in
            let sleeps = clock.sleepCount
            clock.advance()
            try await waitFor { probe.isParked || clock.sleepCount > sleeps || progress.finished }
            #expect(probe.isParked, "periodic path must enter the injected metadata probe")
            guard probe.isParked else { return }
            if event == "select" {
                let other = f.workspace.openPane(projectID: nil, folderPath: f.pane.identity.folderPath,
                    displayName: "Other", workstreamID: f.pane.workstreamID, cli: .shell, select: true)
                try #require(f.workspace.presentedPane(inWindow: f.window)?.id == other.id)
            } else if event == "window-close" {
                f.workspace.windows.closeWindow(f.window)
                try #require(!f.workspace.windows.openWindowIDs.contains(f.window))
            } else {
                task.cancel()
                try #require(task.isCancelled)
            }
            probe.release(Self.revision())
            try await waitFor { clock.isWaiting || progress.finished }
            #expect(f.contentReads == reads)
            #expect(f.pane.sessionTitle == "Old")
            #expect(f.durableTitle == "Old")
        }
        let replacement = try await makeFixture()
        replacement.serve("Replacement monitor")
        try await withMonitor(replacement, probe: Probe(Self.revision())) { clock in
            try await tick(clock)
            try expectSurfaces(replacement, title: "Replacement monitor")
        }
    }

    /// R11: deleting the post-content cancellation check allows the actual
    /// cancelled monitor task to publish and persist bytes released later.
    @Test(arguments: [CLIKind.claude, CLIKind.codex])
    func cancelledMonitorCannotPublishParkedContent(cli: CLIKind) async throws {
        let f = try await makeFixture(cli: cli)
        let probe = Probe(Self.revision())
        setContentParking(f, true)
        try await withControlledMonitor(f, fileRevision: { await probe.read($0) }) { clock, progress, task in
            let sleeps = clock.sleepCount
            clock.advance()
            try await waitFor { contentIsParked(f) || clock.sleepCount > sleeps || progress.finished }
            #expect(contentIsParked(f), "periodic path must suspend inside the content reader")
            guard contentIsParked(f) else { return }
            let writes = f.store.sessionTitleWrites.count
            task.cancel()
            try #require(task.isCancelled)
            releaseContent(f, title: "Cancelled late title")
            await task.value
            #expect(f.pane.sessionTitle == "Old")
            #expect(f.durableTitle == "Old")
            #expect(f.store.sessionTitleWrites.count == writes)
        }
        f.serve("Replacement succeeds")
        try await withMonitor(f, probe: Probe(Self.revision())) { clock in
            try await tick(clock)
            try expectSurfaces(f, title: "Replacement succeeds")
        }
    }

    /// R12: removing runtime/state/source eligibility reads an excluded
    /// pane. Known-source running control proves the reader/probe are live.
    @Test(arguments: ["dormant", "shell", "api-chat", "claude-no-source", "codex-no-id"])
    func excludedPaneShapesAcquireNoPeriodicReads(shape: String) async throws {
        let cli: CLIKind = shape == "shell" ? .shell : shape == "codex-no-id" ? .codex : .claude
        let f = try await makeFixture(cli: cli, learnSource: shape == "dormant" || shape == "api-chat")
        var monitoredID = f.pane.id
        if shape == "dormant" {
            let port = try #require(f.pane.port as? FakeChildProcessPort)
            f.pane.stop()
            port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
            try #require(f.pane.state == .dormant)
        } else if shape == "api-chat" {
            f.workspace.aiProviders.load()
            try #require(!f.workspace.aiProviders.isReadOnly,
                "premise: injected provider store is writable")
            try #require(f.workspace.aiProviders.loadFailure == nil,
                "premise: injected provider store loaded successfully")
            let saved = f.workspace.aiProviders.add(AIProviderDraft(name: "Monitor fixture",
                kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "model"))
            guard case .saved(let provider) = saved else {
                Issue.record("premise: fixture provider was not saved")
                return
            }
            try #require(f.workspace.aiProviders.providers.contains { $0.id == provider.id },
                "premise: saved provider is available to chat creation")
            let chat = try #require(f.workspace.openAPIChatPane(projectID: nil,
                folderPath: f.pane.identity.folderPath, displayName: "API chat",
                workstreamID: f.pane.workstreamID, providerID: provider.id, model: "model"))
            monitoredID = chat.id
            let persisted = try #require(f.store.panes.first { $0.id == chat.id })
            try #require(persisted.kind == .apiChat,
                "premise: chat base pane was persisted as API chat")
            try #require(f.store.apiChatPanes[chat.id]?.providerId == provider.id,
                "premise: chat provider selection was persisted")
            let runtime = try #require(f.workspace.presentedRuntime(inWindow: f.window))
            guard case .apiChat(let presentedChat) = runtime else {
                Issue.record("premise: the window must present the created API chat runtime")
                return
            }
            try #require(presentedChat === chat,
                "premise: monitoring targets the created API chat session")
        } else {
            f.workspace.selectPane(id: f.pane.id)
            if cli == .codex { try #require(f.pane.claudeSessionID == nil) }
            if cli == .claude { try #require(f.pane.mainSessionTranscriptPath == nil) }
            await f.workspace.refreshSessionTitle(for: f.pane.id)
        }
        try #require(f.workspace.presentedRuntime(inWindow: f.window)?.id == monitoredID)
        let probe = Probe(Self.revision())
        let before = f.tail.calls.count + f.index.callCount
        try await withControlledMonitor(f, paneID: monitoredID, fileRevision: { await probe.read($0) }) { clock, progress, _ in
            for _ in 0..<3 where !progress.finished {
                let sleeps = clock.sleepCount
                clock.advance()
                try await waitFor { clock.sleepCount > sleeps || progress.finished }
            }
            #expect(f.tail.calls.count + f.index.callCount == before)
            #expect(probe.calls.isEmpty)
        }
        // Where eligibility can change, permit the same pane after its
        // source is learned or its stopped process is resumed.
        let known: Fixture
        if shape == "claude-no-source" || shape == "codex-no-id" || shape == "dormant" {
            if shape == "dormant" {
                f.workspace.resumeWorkstream(id: f.pane.workstreamID)
                try #require(f.pane.state == .running)
            }
            let token = SpawnToken.mint()
            try #require(f.workspace.attention.register(token: token, paneID: f.pane.id))
            f.workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
                sessionID: f.thread, cwd: try CanonicalPathGuard.canonical(f.pane.identity.folderPath),
                transcriptPath: f.path, source: "startup"))
            try await settle(f)
            known = f
        } else {
            known = try await makeFixture()
        }
        known.serve("Eligible")
        let knownProbe = Probe(Self.revision())
        let knownReads = known.contentReads
        try await withMonitor(known, probe: knownProbe) { clock in
            try await tick(clock)
            #expect(known.contentReads == knownReads + 1)
            #expect(knownProbe.calls.count == 1)
            try expectSurfaces(known, title: "Eligible")
        }
    }

    /// R13 characterization: bypassing noteSessionTitle demotes a manual
    /// name when a periodic read sees only a lower automatic title.
    @Test func periodicLowerTierCannotDemoteManualTitle() async throws {
        let f = try await makeFixture()
        try #require(f.pane.sessionTitleTier == .customTitle)
        f.tail.serve(SessionTitleRefreshTests.aiTitleTail("Lower automatic"), for: f.path)
        let reads = f.contentReads
        try await withMonitor(f, probe: Probe(Self.revision())) { clock in
            try await tick(clock)
            #expect(f.contentReads == reads + 1)
            try expectSurfaces(f, title: "Old")
            #expect(f.pane.sessionTitleTier == .customTitle)
            f.serve("Second manual name")
            await f.workspace.refreshSessionTitle(for: f.pane.id)
            try expectSurfaces(f, title: "Second manual name")
        }
    }

    /// R13 characterization: persisting a pending-clear source overwrites
    /// the durable conversation name before Stop adopts that conversation.
    @Test func periodicPendingClearTitleIsVisibleButDurableOnlyAfterAdoption() async throws {
        let f = try await makeFixture()
        let cleared = UUID()
        let clearedPath = f.path + ".clear"
        let token = SpawnToken.mint()
        try #require(f.workspace.attention.register(token: token, paneID: f.pane.id))
        let cwd = try CanonicalPathGuard.canonical(f.pane.identity.folderPath)
        f.tail.serve(SessionTitleRefreshTests.aiTitleTail("Pending initial"), for: clearedPath)
        f.workspace.attention.route(token: token, event: HookEvent(hookEventName: "SessionStart",
            sessionID: cleared, cwd: cwd, transcriptPath: clearedPath, source: "clear"))
        // Supersede the queued clear-hook refresh and observe this read's
        // completion before serving bytes available only to the monitor.
        let beforeClearRefresh = f.contentReads
        let outcome = await f.workspace.refreshSessionTitle(for: f.pane.id)
        try #require(outcome == .settled)
        try #require(f.contentReads > beforeClearRefresh, "the awaited pending-clear refresh read its source")
        try #require(f.pane.sessionTitle == "Pending initial")
        try #require(f.pane.pendingClearSessionID == cleared)
        try #require(f.pane.claudeSessionID == f.thread)
        try #require(f.durableTitle == "Old")
        f.tail.serve(SessionTitleRefreshTests.aiTitleTail("Pending renamed"), for: clearedPath)
        let reads = f.contentReads
        try await withMonitor(f, probe: Probe(Self.revision())) { clock in
            try await tick(clock)
            #expect(f.contentReads == reads + 1)
            #expect(f.pane.sessionTitle == "Pending renamed")
            #expect(f.durableTitle == "Old")
            #expect(!f.store.sessionTitleWrites.contains { $0.title == "Pending renamed" })
            f.workspace.attention.route(token: token, event: HookEvent(hookEventName: "Stop",
                sessionID: cleared, promptID: "adopt-clear", cwd: cwd, transcriptPath: clearedPath))
            try #require(f.pane.claudeSessionID == cleared)
            try #require(f.pane.pendingClearSessionID == nil)
            await f.workspace.refreshSessionTitle(for: f.pane.id)
            try expectSurfaces(f, title: "Pending renamed")
        }
    }

    /// R15: removing lstat's regular-file guard probes directories, FIFOs,
    /// or symlinks. Literal file bytes and stat establish the positive case.
    @Test func defaultProbeAcceptsOnlyRegularFiles() async throws {
        let directory = TestScratch.root.appendingPathComponent("monitor-file-types-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("regular")
        let link = directory.appendingPathComponent("symlink")
        let fifo = directory.appendingPathComponent("fifo")
        let missing = directory.appendingPathComponent("missing")
        try Data("regular bytes".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try #require(mkfifo(fifo.path, S_IRUSR | S_IWUSR) == 0)
        var regularStat = stat()
        try #require(lstat(file.path, &regularStat) == 0)
        try #require(regularStat.st_size == 13)
        try #require(!FileManager.default.fileExists(atPath: missing.path))
        let valid = await PaneWorkspace.readSessionTitleFileRevision(path: file.path)
        #expect(valid != nil)
        #expect(valid?.byteCount == 13)
        #expect(valid?.inode == UInt64(regularStat.st_ino))
        for refused in [directory, fifo, link, missing] {
            let revision = await PaneWorkspace.readSessionTitleFileRevision(path: refused.path)
            #expect(revision == nil)
        }
    }

    /// R15 characterization: accepting a JSON prefix instead of the whole
    /// record publishes Junk. A later valid revision is a permitted repair.
    @Test(arguments: [CLIKind.claude, CLIKind.codex])
    func periodicReaderRejectsTrailingJunkThenAcceptsValidRevision(cli: CLIKind) async throws {
        let f = try await makeFixture(cli: cli)
        let probe = Probe(Self.revision())
        let valid = cli == .claude ? SessionTitleRefreshTests.customTitleTail("Junk")
            : SessionTitleRefreshTests.codexIndex([(f.thread.uuidString, "Junk")])
        let junk = Data((String(decoding: valid, as: UTF8.self).trimmingCharacters(in: .newlines) + " trailing-junk\n").utf8)
        if cli == .claude { f.tail.serve(junk, for: f.path) } else { f.index.serve(junk) }
        let reads = f.contentReads
        try await withMonitor(f, probe: probe) { clock in
            try await tick(clock)
            #expect(f.contentReads == reads + 1)
            try expectSurfaces(f, title: "Old")
            f.serve("Repaired")
            probe.serve(Self.revision(modified: 2, changed: 2))
            try await tick(clock)
            #expect(f.contentReads == reads + 2)
            try expectSurfaces(f, title: "Repaired")
        }
    }
}
