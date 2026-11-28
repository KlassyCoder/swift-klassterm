import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 5, the workspace half of session names (plan section
/// 2.5 and fixture 6.3, as amended by Amendment 1): the refresh triggers,
/// the tail-read bound, the keep-the-last-known rules, the stale-read
/// discard, Codex names, restore, persistence of titles, and shells.
///
/// **Every reader is injected** through `PaneWorkspace.init`'s
/// `transcriptTailReader` and `codexIndexReader`, except in the two tests
/// that exist to exercise the production default Claude reader against a
/// fixture file in a temp directory. No test reads the user's real
/// `~/.claude` or `~/.codex`: every transcript path either names a temp
/// file this suite wrote or is served by a fake.
///
/// Workspaces follow the `AttentionQueueTests.makeWorkspace()` recipe (a
/// scripted locator, `FakeWorkstreamStore`, a fixed branch probe,
/// `spawnPermittedOverride: true`, a scratch DerivedData root). Hooks reach
/// panes through `workspace.attention.route` with a manually registered
/// token, the production path. Hook `cwd`s are the CANONICAL form of the
/// pane folder, as Claude Code reports it.
@MainActor
@Suite("Session title refresh (Pane Actions slice 5)")
struct SessionTitleRefreshTests {

    // MARK: - Literals

    static let c1 = "00000002-abcd-4000-8000-000000000002"
    static let c2 = "00000003-abcd-4000-8000-000000000003"
    static let d = "00000001-abcd-4000-8000-000000000001"
    static let e = "4a1f0c2e-9b7d-4e55-8c21-3f6a0d9e7b10"
    static let s = #","sessionId":"00000002-abcd-4000-8000-000000000002"}"#
    static let hClear = #"{"session_id":"00000001-abcd-4000-8000-000000000001","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000001-abcd-4000-8000-000000000001.jsonl","cwd":"/private/tmp/fd-vn1/proj","scratchpad_dir":"/private/tmp/x","hook_event_name":"SessionStart","source":"clear"}"#
    static let hResume = #"{"session_id":"00000002-abcd-4000-8000-000000000002","prompt_id":"00000005-abcd-4000-8000-000000000005","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000002-abcd-4000-8000-000000000002.jsonl","cwd":"/private/tmp/fd-vn1/proj","hook_event_name":"SessionStart","source":"resume","model":"claude-haiku-4-5-20251001","seconds_since_last_response":20,"context_tokens":46103,"prompt_cache_likely_expired":false,"estimated_cache_write_usd":0.0922}"#

    static let threadA = "0199a5c2-7b1e-7f30-9d4a-2c6e8f1a3b57"
    static let threadB = "0199a5c2-7b1e-7f30-9d4a-2c6e8f1a3b58"

    static func uuid(_ string: String) throws -> UUID {
        try #require(UUID(uuidString: string), "fixture: \(string) is a UUID")
    }

    static func transcriptPath(_ id: UUID) -> String {
        "/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/\(id.uuidString.lowercased()).jsonl"
    }

    static func aiTitleTail(_ title: String) -> Data {
        Data((#"{"type":"ai-title","aiTitle":""# + title + #"""# + s + "\n").utf8)
    }

    static func customTitleTail(_ title: String) -> Data {
        Data((#"{"type":"custom-title","customTitle":""# + title + #"""# + s + "\n").utf8)
    }

    static func codexIndex(_ lines: [(id: String, name: String)]) -> Data {
        Data(lines.map { #"{"id":""# + $0.id + #"","thread_name":""# + $0.name + #"","updated_at":"2026-09-19T13:08:17.000Z"}"# + "\n" }.joined().utf8)
    }

    // MARK: - Readers

    /// A thread-safe fake for `transcriptTailReader`: records every call
    /// and serves canned bytes per path. With `parking` on, a call suspends
    /// until the test resumes it (fixture 6.3).
    final class TailReader: @unchecked Sendable {
        struct Call: Sendable {
            let path: String
            let maxBytes: Int
        }

        private let lock = NSLock()
        private var recorded: [Call] = []
        private var responses: [String: Data] = [:]
        private var parkingEnabled = false
        private var parked: [(path: String, continuation: CheckedContinuation<Data?, Never>)] = []

        var calls: [Call] { lock.withLock { recorded } }
        var parkedPaths: [String] { lock.withLock { parked.map { $0.path } } }

        func serve(_ data: Data?, for path: String) {
            lock.withLock { responses[path] = data }
        }

        func setParking(_ enabled: Bool) {
            lock.withLock { parkingEnabled = enabled }
        }

        func read(_ path: String, _ maxBytes: Int) async -> Data? {
            let shouldPark: Bool = lock.withLock {
                recorded.append(Call(path: path, maxBytes: maxBytes))
                return parkingEnabled
            }
            guard shouldPark else {
                return lock.withLock { responses[path] }
            }
            return await withCheckedContinuation { continuation in
                lock.withLock { parked.append((path: path, continuation: continuation)) }
            }
        }

        /// Resumes EVERY parked call with `data`. Parking is switched off
        /// before a test resumes, so nothing can park after this returns and
        /// no awaited refresh is left suspended.
        func resumeAllParked(with data: Data? = nil) {
            let all: [CheckedContinuation<Data?, Never>] = lock.withLock {
                let continuations = parked.map { $0.continuation }
                parked.removeAll()
                return continuations
            }
            all.forEach { $0.resume(returning: data) }
        }
    }

    /// A thread-safe fake for `codexIndexReader`.
    final class IndexReader: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var index: Data?
        private var parking = false
        private var parked: [CheckedContinuation<Data?, Never>] = []

        var callCount: Int { lock.withLock { count } }
        var parkedCount: Int { lock.withLock { parked.count } }

        func setParking(_ enabled: Bool) { lock.withLock { parking = enabled } }

        func resumeAllParked(with data: Data? = nil) {
            let continuations = lock.withLock {
                let result = parked
                parked.removeAll()
                return result
            }
            continuations.forEach { $0.resume(returning: data) }
        }

        func serve(_ data: Data?) {
            lock.withLock { index = data }
        }

        func read() async -> Data? {
            let shouldPark = lock.withLock {
                count += 1
                return parking
            }
            guard shouldPark else { return lock.withLock { index } }
            return await withCheckedContinuation { continuation in
                lock.withLock { parked.append(continuation) }
            }
        }
    }

    // MARK: - Workspace fixtures

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.title-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A real folder (name with a space) and its canonical form, which is
    /// what a hook reports as `cwd`.
    private func makeFolder() throws -> (paneFolder: String, cwd: String) {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck titles \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return (url.path, try CanonicalPathGuard.canonical(url.path))
    }

    private func makeWorkspace(
        store: FakeWorkstreamStore,
        tailReader: TailReader?,
        indexReader: IndexReader? = nil
    ) throws -> PaneWorkspace {
        let transcriptTailReader: ((String, Int) async -> Data?)? = tailReader.map { reader in
            { path, maxBytes in await reader.read(path, maxBytes) }
        }
        let codexIndexReader: ((String) async -> Data?)? = indexReader.map { reader in
            { _ in await reader.read() }
        }
        return try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: store,
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            derivedDataRootOverride: TestScratch.root
                .appendingPathComponent("flightdeck-title-tests-derived-\(UUID().uuidString)", isDirectory: true),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            transcriptTailReader: transcriptTailReader,
            codexIndexReader: codexIndexReader
        )
    }

    /// Hosts every workstream in one laid-out key window, so `openPane`
    /// and `resumeWorkstream` spawn.
    private func layOut(_ workspace: PaneWorkspace) {
        let window = workspace.windows.openWindowIDs.first ?? workspace.windows.claimWindow()
        for workstream in workspace.workstreams.workstreams where workspace.windows.window(hosting: workstream.id) == nil {
            workspace.windows.host(workstream: workstream.id, in: window)
        }
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(window)
    }

    /// A running pane opened fresh (so its id is minted), not selected.
    private func openRunningPane(_ workspace: PaneWorkspace, folder: String, cli: CLIKind = .claude) throws -> PaneSession {
        let workstream = try #require(workspace.createWorkstream(name: "Titles \(UUID().uuidString)")?.id, "setup: a workstream")
        layOut(workspace)
        let pane = workspace.openPane(projectID: nil, folderPath: folder, displayName: "Pane", workstreamID: workstream, cli: cli, select: false)
        try #require(pane.state == .running, "premise: the pane spawned; got \(pane.state)")
        return pane
    }

    /// A running pane restored from `store` with `stored` as its id, then
    /// resumed, so its id is a literal rather than a minted one.
    private func restoreRunningPane(_ workspace: PaneWorkspace, store: FakeWorkstreamStore, folder: String, stored: UUID) throws -> PaneSession {
        let workstream = try store.createWorkstream(name: "Restored")
        try store.insertPane(PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder, displayName: "Restored", claudeSessionId: stored, ordinal: 0))
        workspace.bootstrap()
        layOut(workspace)
        workspace.resumeWorkstream(id: workstream.id)
        let pane = try #require(workspace.panes.first(where: { $0.displayName == "Restored" }), "premise: the pane was restored")
        try #require(pane.state == .running, "premise: the restored pane resumed; got \(pane.state)")
        try #require(pane.claudeSessionID == stored, "premise: the pane holds the restored id")
        return pane
    }

    private func register(_ pane: PaneSession, in workspace: PaneWorkspace) -> SpawnToken {
        let token = SpawnToken.mint()
        _ = workspace.attention.register(token: token, paneID: pane.id)
        return token
    }

    private func mainEvent(_ name: String, _ id: UUID?, cwd: String, path: String, source: String? = nil, promptID: String? = nil) -> HookEvent {
        HookEvent(hookEventName: name, sessionID: id, promptID: promptID, cwd: cwd, transcriptPath: path, source: source)
    }

    private func verbatim(_ json: String, cwd: String, id: UUID? = nil) throws -> HookEvent {
        let recorded = try #require(HookEvent.decode(Data(json.utf8)), "the V-N1 record decodes")
        return HookEvent(
            hookEventName: recorded.hookEventName,
            sessionID: id ?? recorded.sessionID,
            promptID: recorded.promptID,
            agentID: recorded.agentID,
            cwd: cwd,
            transcriptPath: id.map(Self.transcriptPath) ?? recorded.transcriptPath,
            source: recorded.source
        )
    }

    /// `"<pane uuid>|<title>"` per write, so a test compares plain strings
    /// rather than projecting tuples inside `#expect`.
    private func titleWrites(_ store: FakeWorkstreamStore) -> [String] {
        store.sessionTitleWrites.map { "\($0.paneID.rawValue.uuidString)|\($0.title ?? "nil")" }
    }

    private func waitUntil(seconds: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Row N5 / SP-N5: the bound

    /// **Row N5, SP-N5, the request.** Every transcript read the workspace
    /// makes asks for at most 1,048,576 bytes, of the source path, and the
    /// title it finds is applied (the positive half).
    ///
    /// Production edit that makes this fail: request more than one
    /// mebibyte; or read a path other than the main session's.
    @Test func theReaderRequestsAtMostOneMebibyte() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID, "premise: the pane minted an id")
        let path = Self.transcriptPath(id)
        reader.serve(Self.aiTitleTail("Reply with ok"), for: path)
        let token = register(pane, in: workspace)

        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: path, source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)

        let calls = reader.calls
        #expect(!calls.isEmpty)
        #expect(calls.allSatisfy { $0.maxBytes <= 1_048_576 })
        #expect(calls.allSatisfy { $0.path == path })
        #expect(ClaudeTranscriptTitles.tailWindowBytes == 1_048_576)
        #expect(pane.sessionTitle == "Reply with ok")
    }

    /// **SP-N5 on the production reader.** A 1.2 MB transcript whose FIRST
    /// line is a `custom-title` and whose last is an `ai-title`: reading
    /// only the last mebibyte never sees the custom title, so the name is
    /// the AI one. Reading the whole file would find the custom title and
    /// it would win on tier. Control: a small file with the same first line
    /// (the whole file fits, so the first line is not a fragment) names the
    /// pane by it.
    ///
    /// Production edit that makes this fail: read the whole file in the
    /// default reader; or drop the first line even when the window starts at
    /// byte 0.
    @Test func theDefaultReaderReadsOnlyTheLastMebibyte() async throws {
        let folder = try makeFolder()
        let directory = TestScratch.root.appendingPathComponent("flightdeck-transcripts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let big = directory.appendingPathComponent("big.jsonl")
        let small = directory.appendingPathComponent("small.jsonl")
        let first = #"{"type":"custom-title","customTitle":"Outside the window""# + Self.s + "\n"
        let padding = #"{"type":"user","message":{"content":""# + String(repeating: "x", count: 1_000) + #""}}"# + "\n"
        let last = #"{"type":"ai-title","aiTitle":"Inside the window""# + Self.s + "\n"
        let bigText = first + String(repeating: padding, count: 1_200) + last
        try Data(bigText.utf8).write(to: big)
        try Data((first + last).utf8).write(to: small)
        let bigSize = try #require(try FileManager.default.attributesOfItem(atPath: big.path)[.size] as? Int)
        #expect(bigSize > 1_048_576 + first.utf8.count, "premise: the first line lies outside the last mebibyte")

        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(store: store, tailReader: nil)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let token = register(pane, in: workspace)

        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: big.path, source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Inside the window")
        #expect(pane.sessionTitleTier == .aiTitle)

        let controlStore = FakeWorkstreamStore()
        let controlWorkspace = try makeWorkspace(store: controlStore, tailReader: nil)
        let controlPane = try openRunningPane(controlWorkspace, folder: folder.paneFolder)
        let controlID = try #require(controlPane.claudeSessionID)
        let controlToken = register(controlPane, in: controlWorkspace)
        controlWorkspace.attention.route(token: controlToken, event: mainEvent("SessionStart", controlID, cwd: folder.cwd, path: small.path, source: "startup"))
        await controlWorkspace.refreshSessionTitle(for: controlPane.id)
        #expect(controlPane.sessionTitle == "Outside the window")
    }

    /// **Coordinator decision, slice 5 review (reader safety).** A hook's
    /// `transcript_path` is another program's value; a directory there must
    /// yield no title, and a regular file in the same folder is read (the
    /// permit).
    ///
    /// **Declared characterisation, not a guard.** Observed at `fdc9cbd`,
    /// before the regular-file check existed: this passed, so reading a
    /// directory already yields nothing and does NOT raise. The coordinator's
    /// earlier claim that it would crash the app was wrong. Dropping the
    /// regular-file check therefore does not fail this test. The check exists
    /// for the FIFO case (a read that would block the reader task forever),
    /// which has no test.
    @Test func theDefaultReaderOpensOnlyARegularFile() async throws {
        let folder = try makeFolder()
        let directory = TestScratch.root.appendingPathComponent("flightdeck-transcripts-\(UUID().uuidString)", isDirectory: true)
        let notAFile = directory.appendingPathComponent("looks-like.jsonl", isDirectory: true)
        try FileManager.default.createDirectory(at: notAFile, withIntermediateDirectories: true)
        let regular = directory.appendingPathComponent("real.jsonl")
        try Data((#"{"type":"ai-title","aiTitle":"Regular file""# + Self.s + "\n").utf8).write(to: regular)

        let workspace = try makeWorkspace(store: FakeWorkstreamStore(), tailReader: nil)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let token = register(pane, in: workspace)
        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: notAFile.path, source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == nil)

        let controlWorkspace = try makeWorkspace(store: FakeWorkstreamStore(), tailReader: nil)
        let controlPane = try openRunningPane(controlWorkspace, folder: folder.paneFolder)
        let controlID = try #require(controlPane.claudeSessionID)
        let controlToken = register(controlPane, in: controlWorkspace)
        controlWorkspace.attention.route(token: controlToken, event: mainEvent("SessionStart", controlID, cwd: folder.cwd, path: regular.path, source: "startup"))
        await controlWorkspace.refreshSessionTitle(for: controlPane.id)
        #expect(controlPane.sessionTitle == "Regular file")
    }

    // MARK: - Rows N6/N7: keep the last known title

    /// **Row N7, fact 4.** At `SessionStart startup` for a freshly minted
    /// id, the transcript does not exist yet (V-N1 record 5). The production
    /// reader returns nothing, the title stays `nil`, the source is kept and
    /// the pane is unharmed. Once the first turn writes the file, the next
    /// refresh finds its title (the positive half).
    ///
    /// Production edit that makes this fail: clear the source (or badge the
    /// pane) when the transcript is missing, so the next refresh has nothing
    /// to read.
    @Test func aMintedIDWithNoTranscriptYetIsNotAnError() async throws {
        let folder = try makeFolder()
        let directory = TestScratch.root.appendingPathComponent("flightdeck-transcripts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = FakeWorkstreamStore()
        let workspace = try makeWorkspace(store: store, tailReader: nil)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let missing = directory.appendingPathComponent("\(id.uuidString).jsonl")
        #expect(!FileManager.default.fileExists(atPath: missing.path), "premise: the transcript does not exist yet")
        let token = register(pane, in: workspace)

        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: missing.path, source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)

        #expect(pane.sessionTitle == nil)
        #expect(pane.mainSessionTranscriptPath == missing.path)
        #expect(pane.state == .running)

        try Self.aiTitleTail("Reply with ok").write(to: missing)
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Reply with ok")
    }

    /// **Row N7, SP-N4.** A known title survives a read that fails: the
    /// reader returns nothing and the title, its tier and the persisted
    /// record are unchanged.
    ///
    /// Production edit that makes this fail: assign `nil` on a failed read.
    @Test func anUnreadableTranscriptKeepsTheLastKnownTitle() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let path = Self.transcriptPath(id)
        reader.serve(Self.customTitleTail("Known title"), for: path)
        let token = register(pane, in: workspace)
        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: path, source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Known title", "positive control: the first read names the pane")

        reader.serve(nil, for: path)
        await workspace.refreshSessionTitle(for: pane.id)

        #expect(pane.sessionTitle == "Known title")
        #expect(pane.sessionTitleTier == .customTitle)
        #expect(!titleWrites(store).contains("\(pane.id.rawValue.uuidString)|nil"))
    }

    /// **Row N6.** A window with no title record keeps the last known title.
    ///
    /// Production edit that makes this fail: assign `scan(...).best`
    /// unconditionally, `nil` included.
    @Test func aWindowWithNoTitleKeepsTheLastKnownTitle() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let path = Self.transcriptPath(id)
        reader.serve(Self.aiTitleTail("Known title"), for: path)
        let token = register(pane, in: workspace)
        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: path, source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Known title", "positive control: the first read names the pane")

        reader.serve(Data((#"{"type":"user","message":{"content":"hi"}}"# + "\n").utf8), for: path)
        await workspace.refreshSessionTitle(for: pane.id)

        #expect(pane.sessionTitle == "Known title")
    }

    // MARK: - Row N4: triggers

    /// **Row N4.** `SessionStart` and `Stop` refresh the title; `PreToolUse`,
    /// `UserPromptSubmit` and `PermissionRequest` never do; selecting the
    /// pane does. Observed as reads of the source path. The negative window
    /// is bounded (300 ms after the three non-triggers), then a `Stop` must
    /// produce a read.
    ///
    /// Production edit that makes this fail: refresh on every hook event
    /// (a `PreToolUse` read per tool call); or never refresh on hooks.
    @Test func titleRefreshRunsOnStopAndSessionStartOnly() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let path = Self.transcriptPath(id)
        reader.serve(Self.aiTitleTail("Reply with ok"), for: path)
        let token = register(pane, in: workspace)

        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: path, source: "startup"))
        try await waitUntil { !reader.calls.isEmpty && pane.sessionTitle == "Reply with ok" }
        #expect(reader.calls.count >= 1, "SessionStart did not refresh the title")
        let afterSessionStart = reader.calls.count

        workspace.attention.route(token: token, event: mainEvent("PreToolUse", id, cwd: folder.cwd, path: path, promptID: "p1"))
        workspace.attention.route(token: token, event: mainEvent("UserPromptSubmit", id, cwd: folder.cwd, path: path, promptID: "p2"))
        workspace.attention.route(token: token, event: mainEvent("PermissionRequest", id, cwd: folder.cwd, path: path, promptID: "p2"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(reader.calls.count == afterSessionStart, "a non-trigger event read the transcript")

        workspace.attention.route(token: token, event: mainEvent("Stop", id, cwd: folder.cwd, path: path, promptID: "p2"))
        try await waitUntil { reader.calls.count > afterSessionStart }
        #expect(reader.calls.count > afterSessionStart, "Stop did not refresh the title")
        let afterStop = reader.calls.count

        workspace.selectPane(id: pane.id)
        try await waitUntil { reader.calls.count > afterStop }
        #expect(reader.calls.count > afterStop, "selecting the pane did not refresh the title")
    }

    /// **Row N4, the activation trigger.** Returning to the app refreshes
    /// the title of the pane the user is looking at (the selected pane of
    /// the key window). Posted the way
    /// `AttentionQueueTests.returningToTheAppWithARaisedPaneSelectedRecordsAppBecameActive`
    /// posts it, through the observer `bootstrap()` installs.
    ///
    /// Production edit that makes this fail: leave the `didBecomeActive`
    /// observer without a title refresh.
    @Test func activatingTheAppRefreshesTheTitle() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        workspace.bootstrap()
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let path = Self.transcriptPath(id)
        reader.serve(Self.aiTitleTail("Reply with ok"), for: path)
        let token = register(pane, in: workspace)
        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: path, source: "startup"))
        workspace.selectPane(id: pane.id)
        try await waitUntil { pane.sessionTitle == "Reply with ok" }
        try await Task.sleep(for: .milliseconds(100))
        let beforeActivation = reader.calls.count

        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await waitUntil { reader.calls.count > beforeActivation }

        #expect(reader.calls.count > beforeActivation, "app activation did not refresh the selected pane's title")
    }

    // MARK: - Row N10 / SP-N6: a stale read

    /// **Row N10, SP-N6, fixture 6.3.** A read for source X is suspended;
    /// the source changes to Y (an adopted resume into E); the X read then
    /// returns "Old". It is discarded: the title stays `nil` and nothing is
    /// persisted. Control: a refresh for Y applies and persists "New". Second
    /// arm: a pane closed during a suspended read persists nothing.
    ///
    /// Production edit that makes this fail: skip the source-unchanged (or
    /// pane-still-live) check after the read returns.
    @Test func aStaleTitleReadIsDiscarded() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder)
        let id = try #require(pane.claudeSessionID)
        let e = try Self.uuid(Self.e)
        let pathX = Self.transcriptPath(id)
        let pathY = Self.transcriptPath(e)
        let token = register(pane, in: workspace)
        defer { reader.resumeAllParked() }

        workspace.attention.route(token: token, event: mainEvent("SessionStart", id, cwd: folder.cwd, path: pathX, source: "startup"))
        try await waitUntil { !reader.calls.isEmpty }
        reader.setParking(true)
        let stale = Task { await workspace.refreshSessionTitle(for: pane.id) }
        try await waitUntil { reader.parkedPaths.contains(pathX) }
        reader.setParking(false)
        #expect(reader.parkedPaths.contains(pathX), "setup: the X read is suspended")

        workspace.attention.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd, id: e))
        #expect(pane.mainSessionTranscriptPath == pathY, "setup: the source changed to Y")
        reader.resumeAllParked(with: Self.aiTitleTail("Old"))
        await stale.value

        #expect(pane.sessionTitle == nil)
        #expect(!titleWrites(store).contains("\(pane.id.rawValue.uuidString)|Old"))

        reader.serve(Self.aiTitleTail("New"), for: pathY)
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "New")
        #expect(titleWrites(store).last == "\(pane.id.rawValue.uuidString)|New")

        // Second arm: the pane closes while its read is suspended.
        let closing = try openRunningPane(workspace, folder: folder.paneFolder)
        let closingID = try #require(closing.claudeSessionID)
        let closingPath = Self.transcriptPath(closingID)
        let closingToken = register(closing, in: workspace)
        workspace.attention.route(token: closingToken, event: mainEvent("SessionStart", closingID, cwd: folder.cwd, path: closingPath, source: "startup"))
        try await waitUntil { reader.calls.contains { $0.path == closingPath } }
        reader.setParking(true)
        let closingRead = Task { await workspace.refreshSessionTitle(for: closing.id) }
        try await waitUntil { reader.parkedPaths.contains(closingPath) }
        reader.setParking(false)
        workspace.closePane(id: closing.id)
        reader.resumeAllParked(with: Self.aiTitleTail("After close"))
        await closingRead.value

        #expect(!titleWrites(store).contains { $0.hasPrefix(closing.id.rawValue.uuidString) })
    }

    // MARK: - Rows N16/N39: adoption meets titles

    /// **Row N16, Amendment 1 section 7's integration literal.** A pane
    /// launched with the minted C2 (whose transcript does not exist, so the
    /// reader returns `nil` for it) receives the fixture `/resume` record:
    /// the store records C1, the pane holds C1, the source is C1's
    /// transcript, and after refresh the pane is named "Reply with ok",
    /// which is persisted for this pane.
    ///
    /// Production edit that makes this fail: require the stored id's
    /// transcript to exist before adopting; or refresh from the old source
    /// after adoption.
    @Test func anInPaneResumeFromANeverPromptedMintedIDIsAdopted() async throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let c2 = try Self.uuid(Self.c2)
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        let pane = try restoreRunningPane(workspace, store: store, folder: folder.paneFolder, stored: c2)
        let c1Path = "/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000002-abcd-4000-8000-000000000002.jsonl"
        reader.serve(Data((#"{"type":"ai-title","aiTitle":"Reply with ok""# + Self.s + "\n").utf8), for: c1Path)
        let token = register(pane, in: workspace)

        workspace.attention.route(token: token, event: mainEvent("SessionStart", c2, cwd: folder.cwd, path: Self.transcriptPath(c2), source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == nil, "premise: C2's transcript names nothing")

        workspace.attention.route(token: token, event: try verbatim(Self.hResume, cwd: folder.cwd))

        #expect(store.sessionIDWrites == [c1])
        #expect(pane.claudeSessionID == c1)
        #expect(pane.mainSessionTranscriptPath?.hasSuffix("00000002-abcd-4000-8000-000000000002.jsonl") == true)

        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Reply with ok")
        let writes = titleWrites(store)
        #expect(!writes.isEmpty)
        #expect(writes.allSatisfy { $0 == "\(pane.id.rawValue.uuidString)|Reply with ok" })
    }

    /// **Row N39, SP-N10.** While a `/clear` is pending, its transcript's
    /// title is SHOWN but NOT persisted, so a relaunch before adoption shows
    /// the name of the conversation it will actually resume. Once the first
    /// main-session `Stop` adopts the clear, the same title is persisted
    /// (the positive half). Before the clear, the pre-clear title was
    /// persisted as usual.
    ///
    /// Production edit that makes this fail: persist every read, whatever
    /// its source's session id.
    @Test func aTitleReadForAPendingClearIsShownButNotPersisted() async throws {
        let folder = try makeFolder()
        let c1 = try Self.uuid(Self.c1)
        let d = try Self.uuid(Self.d)
        let store = FakeWorkstreamStore()
        let reader = TailReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader)
        let pane = try restoreRunningPane(workspace, store: store, folder: folder.paneFolder, stored: c1)
        let dPath = "/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000001-abcd-4000-8000-000000000001.jsonl"
        reader.serve(Self.customTitleTail("Pre-clear name"), for: Self.transcriptPath(c1))
        reader.serve(Self.aiTitleTail("Fresh chat"), for: dPath)
        let token = register(pane, in: workspace)
        let paneKey = pane.id.rawValue.uuidString

        workspace.attention.route(token: token, event: mainEvent("SessionStart", c1, cwd: folder.cwd, path: Self.transcriptPath(c1), source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Pre-clear name")
        #expect(titleWrites(store).contains("\(paneKey)|Pre-clear name"))

        workspace.attention.route(token: token, event: try verbatim(Self.hClear, cwd: folder.cwd))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Fresh chat")
        #expect(!titleWrites(store).contains("\(paneKey)|Fresh chat"))
        #expect(store.sessionIDWrites.isEmpty)

        workspace.attention.route(token: token, event: mainEvent("Stop", d, cwd: folder.cwd, path: dPath, promptID: "three"))
        #expect(store.sessionIDWrites == [d])
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(titleWrites(store).last == "\(paneKey)|Fresh chat")
    }

    // MARK: - Rows N11-N13: Codex

    /// **Rows N11 and N12.** A Codex pane that has not learned its thread id
    /// reads nothing; once `SessionStart` teaches it the id, a refresh reads
    /// the index and names the pane by the latest line for that thread.
    ///
    /// Production edit that makes this fail: read the index for a Codex pane
    /// with no id; or never read it.
    @Test func aCodexPaneWithNoThreadIDReadsNothing() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let index = IndexReader()
        let threadA = try Self.uuid(Self.threadA)
        index.serve(Self.codexIndex([(Self.threadA, "First name"), (Self.threadB, "Other thread"), (Self.threadA, "Renamed thread")]))
        let workspace = try makeWorkspace(store: store, tailReader: TailReader(), indexReader: index)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder, cli: .codex)
        try #require(pane.claudeSessionID == nil, "premise: a fresh Codex pane knows no id")

        await workspace.refreshSessionTitle(for: pane.id)
        #expect(index.callCount == 0)
        #expect(pane.sessionTitle == nil)

        let token = register(pane, in: workspace)
        workspace.attention.route(token: token, event: mainEvent("SessionStart", threadA, cwd: folder.cwd, path: "/Users/test/.codex/sessions/rollout-\(Self.threadA).jsonl", source: "startup"))
        try #require(pane.claudeSessionID == threadA, "premise: SessionStart taught the Codex pane its id")
        await workspace.refreshSessionTitle(for: pane.id)

        #expect(index.callCount >= 1)
        #expect(pane.sessionTitle == "Renamed thread")
    }

    /// **Row N13.** A missing index (the reader returns `nil`) or a malformed
    /// one keeps the last known Codex name.
    ///
    /// Production edit that makes this fail: assign `latestName(...)`'s
    /// `nil` unconditionally.
    @Test func aMissingCodexIndexKeepsTheLastKnownTitle() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let index = IndexReader()
        let threadA = try Self.uuid(Self.threadA)
        index.serve(Self.codexIndex([(Self.threadA, "Known thread")]))
        let workspace = try makeWorkspace(store: store, tailReader: TailReader(), indexReader: index)
        let pane = try openRunningPane(workspace, folder: folder.paneFolder, cli: .codex)
        let token = register(pane, in: workspace)
        workspace.attention.route(token: token, event: mainEvent("SessionStart", threadA, cwd: folder.cwd, path: "/Users/test/.codex/sessions/rollout-\(Self.threadA).jsonl", source: "startup"))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Known thread", "positive control: the index names the pane")

        index.serve(nil)
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Known thread")

        index.serve(Data("not json\n".utf8))
        await workspace.refreshSessionTitle(for: pane.id)
        #expect(pane.sessionTitle == "Known thread")
    }

    // MARK: - Rows N14/N15: restore and display

    /// **Row N14.** A dormant pane restored after relaunch shows its
    /// persisted `pane.sessionTitle`, in the pane and in the header model.
    ///
    /// Production edit that makes this fail: restore panes without their
    /// `sessionTitle`; or have the header ignore it.
    @Test func aRestoredPaneShowsItsPersistedTitle() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Restored")
        var record = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: try makeFolder().paneFolder, displayName: "Project name", claudeSessionId: try Self.uuid(Self.c1), ordinal: 0)
        record.sessionTitle = "Flight Deck Worker"
        try store.insertPane(record)
        let workspace = try makeWorkspace(store: store, tailReader: TailReader())

        workspace.bootstrap()
        let pane = try #require(workspace.panes.first, "premise: one pane restored")
        #expect(pane.state == .dormant)

        #expect(pane.sessionTitle == "Flight Deck Worker")
        #expect(PaneHeaderModel.make(session: pane, title: pane.sessionTitle).title == "Flight Deck Worker")
    }

    /// **Row N15.** With no title ever known, the header shows the
    /// `displayName`, as before slice 5. The titled pane restored beside it
    /// is the positive half.
    ///
    /// Production edit that makes this fail: show an empty string (or a
    /// placeholder) when no title is known.
    @Test func withNoTitleTheRailShowsTheDisplayName() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Restored")
        let folder = try makeFolder().paneFolder
        try store.insertPane(PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder, displayName: "Untitled pane", claudeSessionId: try Self.uuid(Self.c1), ordinal: 0))
        var titled = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder, displayName: "Titled pane", claudeSessionId: try Self.uuid(Self.c2), ordinal: 1)
        titled.sessionTitle = "Named conversation"
        try store.insertPane(titled)
        let workspace = try makeWorkspace(store: store, tailReader: TailReader())

        workspace.bootstrap()
        let untitledPane = try #require(workspace.panes.first(where: { $0.displayName == "Untitled pane" }))
        let titledPane = try #require(workspace.panes.first(where: { $0.displayName == "Titled pane" }))

        #expect(untitledPane.sessionTitle == nil)
        #expect(PaneHeaderModel.make(session: untitledPane, title: untitledPane.sessionTitle).title == "Untitled pane")
        #expect(PaneHeaderModel.make(session: titledPane, title: titledPane.sessionTitle).title == "Named conversation")
    }

    // MARK: - Shells

    /// **Shells never show a session title** (the brief). A terminal pane
    /// with a main-session-shaped hook reads no transcript and no index and
    /// has no title; a terminal row restored with a stale `sessionTitle`
    /// (a downgrade residue, the same shape as slice 3's stale-id row) shows
    /// none. Control: a Claude row restored beside it shows its title.
    ///
    /// Production edit that makes this fail: let `.shell` through the Claude
    /// arm of the refresh, or restore `sessionTitle` for every row.
    @Test func aShellPaneReadsNoTitleAndRestoresNone() async throws {
        let folder = try makeFolder()
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Restored")
        var shellRecord = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder.paneFolder, displayName: "Shell row", cli: .shell, ordinal: 0)
        shellRecord.sessionTitle = "Stale"
        try store.insertPane(shellRecord)
        var claudeRecord = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: folder.paneFolder, displayName: "Claude row", claudeSessionId: try Self.uuid(Self.c1), ordinal: 1)
        claudeRecord.sessionTitle = "Kept"
        try store.insertPane(claudeRecord)
        let reader = TailReader()
        let index = IndexReader()
        let workspace = try makeWorkspace(store: store, tailReader: reader, indexReader: index)

        workspace.bootstrap()
        let restoredShell = try #require(workspace.panes.first(where: { $0.displayName == "Shell row" }))
        let restoredClaude = try #require(workspace.panes.first(where: { $0.displayName == "Claude row" }))
        #expect(restoredShell.sessionTitle == nil)
        #expect(restoredClaude.sessionTitle == "Kept", "positive control: a Claude row restores its title")

        let shell = try openRunningPane(workspace, folder: folder.paneFolder, cli: .shell)
        let token = register(shell, in: workspace)
        let path = Self.transcriptPath(try Self.uuid(Self.d))
        reader.serve(Self.aiTitleTail("Never shown"), for: path)
        workspace.attention.route(token: token, event: mainEvent("SessionStart", try Self.uuid(Self.d), cwd: folder.cwd, path: path, source: "startup"))
        await workspace.refreshSessionTitle(for: shell.id)

        #expect(shell.sessionTitle == nil)
        #expect(!reader.calls.contains { $0.path == path })
        #expect(index.callCount == 0)
    }
}
