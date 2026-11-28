import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// A child that can be abandoned safely even by a broken termination scope.
/// Cleanup asks this exact fixture to exit through a private file. It never
/// discovers or signals a PID. The independent 12-second deadline bounds the
/// child even if an assertion prevents ordinary cleanup from running.
private final class DisposableQuitChild: @unchecked Sendable {
    enum Completion {
        case result(ProcessRunner.Result)
        case failure(String, isCancellation: Bool)
    }

    let directory: URL
    let executable: URL
    private let lock = NSLock()
    private var storedCompletion: Completion?
    private var sentDrainRelease = false

    init(root: URL, ignoresTerm: Bool = true, drainGatedCleanup: Bool = false) throws {
        directory = root.appendingPathComponent("native-quit-child-\(UUID().uuidString)", isDirectory: true)
        executable = directory.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let waitPath = directory.appendingPathComponent("wait").path
        guard mkfifo(waitPath, 0o600) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let termHandler = drainGatedCleanup ? "trap 'received_term=1' TERM HUP"
            : (ignoresTerm ? "trap '' TERM HUP" : "trap 'exit 0' TERM HUP")
        let beforeRead = drainGatedCleanup ? """
            if [[ $received_term -eq 1 && -e "$directory/drain-release" ]]; then
                printf 'term-cleanup\\n' > "$directory/cleanup"
                exit 23
            fi
        """ : ":"
        let script = """
        #!/bin/bash
        received_term=0
        \(termHandler)
        directory="${0%/*}"
        exec 3<> "$directory/wait"
        printf ready > "$directory/ready"
        deadline=$((SECONDS + 12))
        while [[ ! -e "$directory/stop" && $SECONDS -lt $deadline ]]; do
            \(beforeRead)
            read -r -t 1 -u 3 ignored || :
        done
        exit 0
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    var isReady: Bool {
        (try? Data(contentsOf: directory.appendingPathComponent("ready"))) == Data("ready".utf8)
    }

    var completion: Completion? { lock.withLock { storedCompletion } }
    var drainReleaseSent: Bool { lock.withLock { sentDrainRelease } }
    var gracefulCleanup: Data? { try? Data(contentsOf: directory.appendingPathComponent("cleanup")) }

    /// RDWR keeps this private FIFO open without waiting for a reader,
    /// including when a broken quit path has already killed the child.
    func releaseGracefulCleanup() {
        let descriptor = open(directory.appendingPathComponent("wait").path, O_RDWR | O_NONBLOCK)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        do {
            try Data().write(to: directory.appendingPathComponent("drain-release"))
        } catch { return }
        // The durable release marker survives a second TERM interrupting
        // read; the FIFO token only wakes the child without a polling delay.
        let token = Data("finish\n".utf8)
        let count = token.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        lock.withLock { sentDrainRelease = count == token.count }
    }

    func requestCleanup() {
        try? Data().write(to: directory.appendingPathComponent("stop"))
    }

    func run(scope: ProcessRunner.TerminationScope) async -> CodexPeerQueueOutcome {
        var invocation = ProcessRunner.Invocation(executableURL: executable)
        invocation.terminationScope = scope
        // Cancellation's ordinary delayed KILL must not rescue missing quit
        // escalation. This exceeds both the test wait and child self-expiry.
        invocation.killGracePeriod = 60
        invocation.diagnostics = .sensitive
        do {
            let result = try await ProcessRunner.run(invocation)
            lock.withLock { storedCompletion = .result(result) }
        } catch {
            lock.withLock { storedCompletion = .failure(String(describing: error), isCancellation: error is CancellationError) }
        }
        return .cancelled
    }
}

private actor QuitScopeObservations {
    private var values: [Bool] = []
    func record(_ value: Bool) { values.append(value) }
    func snapshot() -> [Bool] { values }
}

@MainActor
@Suite("Native Codex peer bounded quit termination")
struct CodexPeerQuitTerminationTests {
    /// Q1: removing synchronous native escalation leaves this ready,
    /// TERM-resistant child alive despite the existing fake PTY ladder.
    @Test func rr1QuitKillsActualTermIgnoringNativeChildWithPTY() async throws {
        try await requireQuitKillsActualNativeChild(zeroPanes: false)
    }

    /// Q2: returning from the zero-session shortcut before native teardown
    /// leaves the already-retired pane's TERM-resistant child alive.
    @Test func rr1QuitKillsActualTermIgnoringNativeChildWithZeroPTYs() async throws {
        try await requireQuitKillsActualNativeChild(zeroPanes: true)
    }

    /// RR1a/RR1b: removing the scope's synchronous quit escalation, failing
    /// to track ProcessRunner launches, or returning early at zero PTYs
    /// leaves a TERM-resistant native child alive. Cancellation alone takes
    /// 60 seconds to escalate; this child must instead report real SIGKILL
    /// within the bounded wait following the workspace's 50ms quit drain.
    private func requireQuitKillsActualNativeChild(zeroPanes: Bool) async throws {
        let fixture = try await CodexPeerAutoDeliverFixture.make()
        let child = try DisposableQuitChild(root: TestScratch.root)
        defer { child.requestCleanup(); fixture.stop() }
        let scope = fixture.workspace.codexPeerQueueTerminationScope
        fixture.recorder.handler = { _ in await child.run(scope: scope) }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue("start disposable native child")
        _ = try #require(fixture.scheduleID(), "premise: real queue path scheduled native delivery")
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        let ready = await StatusLineScriptTests.awaitCondition { child.isReady }
        try #require(ready, "premise: child installed TERM ignore before publishing readiness")
        try #require(child.completion == nil, "premise: native child is still running")
        let nativePort = try fixture.base.port(fixture.codex)
        try #require(nativePort.isRunning, "premise: the native recipient also owns a live fake PTY")
        #expect(scope.hasRunningProcesses, "a real ProcessRunner launch belongs to the workspace termination scope")
        _ = try fixture.queue("pending wake across quit")

        if zeroPanes {
            for session in fixture.workspace.panes {
                let port = try fixture.base.port(session)
                fixture.workspace.closePane(id: session.id)
                if port.isRunning {
                    port.simulateTermination(generation: port.currentGeneration, rawWaitStatus: 0)
                }
            }
            try #require(fixture.workspace.panes.isEmpty)
            try #require(fixture.workspace.closingPaneIDsForTesting.isEmpty)
            try #require(child.completion == nil, "premise: retirement cancellation has not settled the TERM-resistant child")
        } else {
            try #require(!fixture.workspace.panes.isEmpty)
            try #require(fixture.recorder.requests.count == 1)
        }

        let start = Date()
        fixture.workspace.prepareForApplicationQuit()
        fixture.workspace.terminateAllForApplicationQuit()
        #expect(Date().timeIntervalSince(start) < 5, "quit must remain bounded by its short grace drain")
        if !zeroPanes {
            #expect(nativePort.signals.map(\.signal).contains(SIGTERM))
            #expect(nativePort.signals.map(\.signal).contains(SIGKILL))
            #expect(nativePort.terminateForQuitCount == 1)
        }
        let completed = await StatusLineScriptTests.awaitCondition(timeout: .seconds(3)) { child.completion != nil }
        #expect(completed, "quit escalation must settle the actual child before ordinary cancellation's 60-second KILL")
        guard case .result(let result)? = child.completion else {
            Issue.record("native runner did not return an actual termination result within the bounded wait")
            return
        }
        #expect(result.terminationReason == .uncaughtSignal)
        #expect(result.exitCode == SIGKILL)
        #expect(!result.timedOut)
        #expect(!scope.hasRunningProcesses)
        #expect(fixture.scheduleID() == nil)
        let settled = await StatusLineScriptTests.awaitCondition {
            !fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id)
        }
        #expect(settled)
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        #expect(fixture.recorder.requests.count == 1)
    }

    /// RR1c: removing the scope seal, or checking it after Process.run,
    /// launches a new child after quit. The first launch is an independent
    /// permit proving this exact scope accepts real work before it seals.
    @Test func rr1SealedScopeRejectsLaunchBeforeProcessStarts() async throws {
        let scope = ProcessRunner.TerminationScope()
        let permitted = try DisposableQuitChild(root: TestScratch.root)
        let refused = try DisposableQuitChild(root: TestScratch.root)
        defer { permitted.requestCleanup(); refused.requestCleanup() }
        let failed = Process()
        failed.executableURL = permitted.directory.appendingPathComponent("does-not-exist")
        var launchFailed = false
        do {
            try scope.launch(failed)
        } catch {
            launchFailed = true
        }
        #expect(launchFailed)
        #expect(!scope.hasRunningProcesses)
        let first = Process()
        first.executableURL = permitted.executable
        first.standardOutput = FileHandle.nullDevice
        try scope.launch(first)
        let ready = await StatusLineScriptTests.awaitCondition { permitted.isReady }
        try #require(ready, "premise: unsealed scope launched the exact ready-marker child")
        #expect(scope.hasRunningProcesses)
        permitted.requestCleanup()
        let exited = await StatusLineScriptTests.awaitCondition { !first.isRunning }
        try #require(exited, "premise: scope permitted and completed a real child before sealing")
        #expect(first.terminationReason == .exit)
        #expect(first.terminationStatus == 0)
        scope.remove(first)
        scope.remove(first)
        #expect(!scope.hasRunningProcesses)
        scope.beginApplicationQuitTermination()

        let later = Process()
        later.executableURL = refused.executable
        later.standardOutput = FileHandle.nullDevice
        var cancelled = false
        do {
            try scope.launch(later)
        } catch is CancellationError {
            cancelled = true
        } catch {
            Issue.record("sealed launch threw an error other than CancellationError")
        }
        #expect(cancelled)
        #expect(later.processIdentifier == 0, "seal must refuse before Foundation starts any process")
        #expect(!refused.isReady)
        #expect(!scope.hasRunningProcesses)
        // A seal regression still launches only this finite disposable child.
        scope.remove(later)
    }

    /// Q3: ignoring Invocation.terminationScope launches after the seal;
    /// wrapping the scope's CancellationError as launchFailed also fails.
    /// Unsealed runner acceptance is paired in the ordinary-completion row.
    @Test func rr1SealedScopeRunnerPreservesCancellationWithoutLaunching() async throws {
        let scope = ProcessRunner.TerminationScope()
        scope.beginApplicationQuitTermination()
        let child = try DisposableQuitChild(root: TestScratch.root)
        let task = Task { await child.run(scope: scope) }
        defer { child.requestCleanup(); task.cancel() }
        let observed = await StatusLineScriptTests.awaitCondition(timeout: .seconds(3)) {
            child.completion != nil || child.isReady
        }
        try #require(observed, "sealed invocation must finish with cancellation within the bounded wait")
        #expect(!child.isReady, "scope refusal must happen before the runner launches the private ready-marker child")
        child.requestCleanup()
        let completed = await StatusLineScriptTests.awaitCondition(timeout: .seconds(3)) { child.completion != nil }
        try #require(completed)
        guard case .failure(_, let isCancellation)? = child.completion else {
            Issue.record("sealed ProcessRunner invocation returned a process result instead of CancellationError")
            return
        }
        #expect(isCancellation)
        #expect(!scope.hasRunningProcesses)
    }

    /// RR1d: extending a sealed native scope to ordinary ProcessRunner
    /// invocations would refuse this unrelated nil-scope child. A scoped
    /// invocation's normal completion must also remove its registration:
    /// omitting run's deferred removal retains the exited Process even
    /// though hasRunningProcesses correctly becomes false.
    @Test func rr1OrdinaryCompletionUntracksAndNilScopeStillRunsAfterSeal() async throws {
        let scope = ProcessRunner.TerminationScope()
        let child = try DisposableQuitChild(root: TestScratch.root)
        let task = Task { await child.run(scope: scope) }
        defer { child.requestCleanup(); task.cancel() }
        let ready = await StatusLineScriptTests.awaitCondition { child.isReady }
        try #require(ready, "premise: real scoped process is ready before normal exit")
        try #require(child.completion == nil)
        #expect(scope.hasRunningProcesses)
        #expect(scope.registeredProcessCount == 1, "ready child must be registered with its scope")
        child.requestCleanup()
        let completed = await StatusLineScriptTests.awaitCondition { child.completion != nil }
        try #require(completed, "fixture's cleanup request must let the child exit normally")
        guard case .result(let result)? = child.completion else {
            Issue.record("ordinary scoped child failed instead of returning a termination result")
            return
        }
        #expect(result.terminationReason == .exit)
        #expect(result.exitCode == 0)
        #expect(!scope.hasRunningProcesses)
        #expect(scope.registeredProcessCount == 0, "normal runner completion must remove the exited child's registration")
        scope.beginApplicationQuitTermination()
        var ordinary = ProcessRunner.Invocation(executableURL: URL(fileURLWithPath: "/bin/echo"), arguments: ["ordinary"])
        ordinary.timeout = 5
        let unscoped = try await ProcessRunner.run(ordinary)
        #expect(unscoped.succeeded)
        #expect(unscoped.standardOutputString == "ordinary\n")
    }

    /// Q5: dropping the scope's initial TERM or ignoring its real owned
    /// Process list leaves this cooperative child running. Escalation after
    /// observed exit must remain harmless; no PID is discovered or reused.
    @Test func rr1CooperativeChildExitsBeforeFinalEscalation() async throws {
        let scope = ProcessRunner.TerminationScope()
        let child = try DisposableQuitChild(root: TestScratch.root, ignoresTerm: false)
        let task = Task { await child.run(scope: scope) }
        defer { child.requestCleanup(); task.cancel() }
        let ready = await StatusLineScriptTests.awaitCondition { child.isReady }
        try #require(ready, "premise: cooperative child installed its TERM handler")
        try #require(child.completion == nil)
        #expect(scope.hasRunningProcesses)
        scope.beginApplicationQuitTermination()
        let completed = await StatusLineScriptTests.awaitCondition(timeout: .seconds(3)) { child.completion != nil }
        #expect(completed, "scope's first TERM must settle the cooperative child")
        guard case .result(let result)? = child.completion else {
            Issue.record("cooperative child did not return an actual termination result")
            return
        }
        #expect(result.terminationReason == .exit)
        #expect(result.exitCode == 0)
        #expect(!scope.hasRunningProcesses)
        scope.escalateApplicationQuitTermination()
        #expect(!scope.hasRunningProcesses)
    }

    /// RB4: removing the native-process condition skips the workspace's
    /// drain when every PTY is stopped. This child's TERM cleanup requires
    /// a token sent by that drain's run loop, so normal exit cannot race
    /// ahead of quit and hide the missing native grace interval.
    @Test func rr2NativeOnlyWorkspaceQuitDrainsCooperativeCleanup() async throws {
        let fixture = try await CodexPeerAutoDeliverFixture.make(quitDrainDuration: 1.5)
        let child = try DisposableQuitChild(root: TestScratch.root, drainGatedCleanup: true)
        defer { child.requestCleanup(); fixture.stop() }
        let scope = fixture.workspace.codexPeerQueueTerminationScope
        fixture.recorder.handler = { _ in await child.run(scope: scope) }
        fixture.workspace.setAutoDeliverPeerMessagesDefault(true)
        _ = try fixture.queue("start cooperative native child")
        _ = try #require(fixture.scheduleID())
        fixture.workspace.performScheduledAutoDeliverForTesting(paneID: fixture.codex.id)
        let ready = await StatusLineScriptTests.awaitCondition { child.isReady }
        try #require(ready, "premise: real queue child installed its TERM handler")
        try #require(child.completion == nil)
        try #require(scope.hasRunningProcesses)
        try #require(scope.registeredProcessCount == 1, "premise: workspace owns this exact queue child")
        try #require(fixture.recorder.requests.count == 1)
        try #require(fixture.workspace.isCodexPeerQueueInFlightForTesting(paneID: fixture.codex.id))

        // Mark the fake PTYs stopped to isolate the native-only drain
        // while the workspace still owns the native flight.
        for session in fixture.workspace.panes {
            let port = try fixture.base.port(session)
            port.isRunning = false
        }
        try #require(!fixture.workspace.panes.isEmpty)
        try #require(!fixture.workspace.panes.contains { $0.port.isRunning })
        try #require(fixture.workspace.closingPaneIDsForTesting.isEmpty)
        try #require(child.gracefulCleanup == nil)

        fixture.workspace.prepareForApplicationQuit()
        let timer = Timer(timeInterval: 0.01, repeats: false) { _ in
            child.releaseGracefulCleanup()
        }
        RunLoop.main.add(timer, forMode: .default)
        defer { timer.invalidate() }
        let start = Date()
        fixture.workspace.terminateAllForApplicationQuit()
        #expect(Date().timeIntervalSince(start) < 5, "workspace quit remains bounded")
        // Read before yielding: a callback after synchronous quit cannot
        // satisfy the native-only drain's obligation to permit cleanup.
        #expect(child.drainReleaseSent, "native-only quit must pump the default run loop before escalation")
        #expect(child.gracefulCleanup == Data("term-cleanup\n".utf8))
        timer.invalidate()

        let completed = await StatusLineScriptTests.awaitCondition(timeout: .seconds(3)) { child.completion != nil }
        try #require(completed, "workspace quit must settle its cooperative native child")
        guard case .result(let result)? = child.completion else {
            Issue.record("workspace quit did not return an actual process termination result")
            return
        }
        #expect(result.terminationReason == .exit)
        #expect(result.exitCode == 23, "literal status proves the TERM cleanup branch completed before escalation")
        #expect(!result.timedOut)
        #expect(!scope.hasRunningProcesses)
        #expect(scope.registeredProcessCount == 0)
    }

    /// RR1e: dropping transport's invocation scope loses the workspace's
    /// synchronous quit owner. The nil-scope call is the matching control
    /// proving existing callers remain unscoped and both reach the runner.
    @Test func rr1TransportAttachesExactScopeAndKeepsNilDefault() async throws {
        let scope = ProcessRunner.TerminationScope()
        let observations = QuitScopeObservations()
        let request = CodexPeerQueueRequest(
            paneID: PaneID(), generation: 1, threadID: UUID(),
            context: CodexPeerQueueContext(executablePath: "/fixture/codex", workingDirectory: "/fixture", environment: [:])
        )
        let result = ProcessRunner.Result(exitCode: 0, terminationReason: .exit, standardOutput: Data(), standardError: Data(), timedOut: false, standardInputError: nil)
        let scoped = await CodexPeerQueueTransport.run(request, terminationScope: scope, runner: { invocation in
            await observations.record(invocation.terminationScope === scope)
            return result
        })
        let ordinary = await CodexPeerQueueTransport.run(request, runner: { invocation in
            await observations.record(invocation.terminationScope == nil)
            return result
        })
        let values = await observations.snapshot()
        try #require(values.count == 2, "premise: both transport calls reached the recording runner")
        let attached = try #require(values.first)
        let retainedNil = try #require(values.last)
        #expect(attached)
        #expect(retainedNil)
        #expect(scoped == .queued(hasWarnings: false))
        #expect(ordinary == .queued(hasWarnings: false))
    }

    /// RR1f: omitting the workspace's scope argument from its real default
    /// runner fails this source tripwire. The default refuses to launch
    /// under TEST_HOST, so runtime tests cannot enter that wiring branch.
    /// Comment stripping and unique nonempty region anchors prevent a
    /// quoted comment or an empty scan from satisfying the call assertion.
    @Test func rr1DefaultNativeRunnerPassesWorkspaceOwnedScope() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(contentsOf: root.appendingPathComponent("Flightdeck/Workspace/PaneWorkspace.swift"), encoding: .utf8)
        let source = LaunchWiringSourceScanTests.strippingComments(raw)
        try #require(!source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        try #require(source.components(separatedBy: "let codexPeerQueueTerminationScope: ProcessRunner.TerminationScope").count == 2, "premise: actual workspace declares exactly one native termination owner")
        let region = try ProcessRunnerSensitiveDiagnosticsScanTests.region(
            in: source,
            from: "self.codexPeerQueueRunner = codexPeerQueueRunner ?? { request in",
            to: "self.quitDrainDuration = quitDrainDuration"
        )
        let compact = region.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        try #require(compact.contains("CodexPeerQueueTransport.run("), "premise: scan found the actual default transport call")
        #expect(source.contains("self.codexPeerQueueTerminationScope = codexPeerQueueTerminationScope"))
        #expect(compact.contains("CodexPeerQueueTransport.run(request, terminationScope: codexPeerQueueTerminationScope, runner:"))
    }
}
