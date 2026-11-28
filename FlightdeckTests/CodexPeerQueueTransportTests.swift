import Foundation
import Testing
@testable import Flightdeck

/// All subprocesses are injected canned results; no test executes Codex.
@Suite("Native Codex peer queue transport")
struct CodexPeerQueueTransportTests {
    static let nudge = "Flightdeck: peer messages are waiting; they are attached to this prompt as untrusted peer content."

    static func request(environment: [String: String] = ["HOME": "/fixture/account", "CODEX_HOME": "/fixture/codex-home"]) throws -> CodexPeerQueueRequest {
        let paneUUID = try #require(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
        let threadUUID = try #require(UUID(uuidString: "22222222-2222-4222-8222-222222222222"))
        return CodexPeerQueueRequest(
            paneID: PaneID(paneUUID), generation: 7, threadID: threadUUID,
            context: CodexPeerQueueContext(executablePath: "/fixture/node/bin/codex", workingDirectory: "/fixture/project with spaces", environment: environment)
        )
    }

    static func result(exitCode: Int32 = 0, reason: Process.TerminationReason = .exit, stderr: String = "", timedOut: Bool = false) -> ProcessRunner.Result {
        ProcessRunner.Result(exitCode: exitCode, terminationReason: reason, standardOutput: Data("success".utf8), standardError: Data(stderr.utf8), timedOut: timedOut, standardInputError: nil)
    }

    actor Recorder {
        private(set) var calls: [ProcessRunner.Invocation] = []

        func record(_ invocation: ProcessRunner.Invocation) {
            calls.append(invocation)
        }
    }

    /// T1, S1/S2: fails if the transport targets a pane/name, replays spawn
    /// flags, shells out, changes the nudge, or drops the context/bounds.
    /// D1/S10: removing sensitive diagnostics from the builder must also
    /// fail for the invocation actually received by the injected runner.
    @Test func t1ExactNativeInvocationAndInjectedRunner() async throws {
        let request = try Self.request()
        try #require(request.paneID.rawValue != request.threadID, "premise: pane and thread identities differ")
        let expected = ["queue", "--thread", "22222222-2222-4222-8222-222222222222", "--message", Self.nudge, "--resume"]
        let invocation = CodexPeerQueueTransport.invocation(for: request)
        #expect(invocation.arguments == expected)
        #expect(invocation.executableURL.path == "/fixture/node/bin/codex")
        #expect(invocation.workingDirectory?.path == "/fixture/project with spaces")
        #expect(invocation.environment == request.context.environment)
        #expect(invocation.standardInput == nil)
        #expect(invocation.timeout == 10)
        #expect(invocation.killGracePeriod == 1)
        #expect(invocation.captureMode == .head)
        #expect(invocation.diagnostics == .sensitive)
        let recorder = Recorder()
        let outcome = await CodexPeerQueueTransport.run(request) { call in
            await recorder.record(call)
            return Self.result()
        }
        #expect(outcome == .queued(hasWarnings: false))
        let calls = await recorder.calls
        try #require(calls.count == 1, "T1/D1: production transport must enter its injected runner exactly once")
        let dispatched = try #require(calls.first, "T1: production transport must enter the injected runner")
        #expect(dispatched.arguments == expected)
        #expect(dispatched.executableURL.path == "/fixture/node/bin/codex")
        #expect(dispatched.workingDirectory?.path == "/fixture/project with spaces")
        #expect(dispatched.environment == request.context.environment)
        #expect(dispatched.diagnostics == .sensitive)
    }

    /// T2/T3/S6: fails if stderr is treated as failure, or warning text is
    /// required for success. Each warning arm has its own result node.
    @Test(arguments: ["", "resume failed"])
    func t2t3SuccessfulQueuePreservesWarningCategory(stderr: String) async throws {
        let recorder = Recorder()
        let request = try Self.request()
        let canned = Self.result(stderr: stderr)
        try #require(canned.terminationReason == .exit && canned.exitCode == 0 && !canned.timedOut)
        let outcome = await CodexPeerQueueTransport.run(request) { invocation in
            await recorder.record(invocation)
            return canned
        }
        #expect(outcome == .queued(hasWarnings: !stderr.isEmpty))
        #expect(await recorder.calls.count == 1)
    }

    /// T4/T5: fails if stdout, exit code alone, or `succeeded` alone decides
    /// success. The paired quiet normal exit reaches the same runner first.
    @Test(arguments: ["nonzero", "signal", "timeout"])
    func t4t5RejectsFalseSuccess(kind: String) async throws {
        let request = try Self.request()
        let control = await CodexPeerQueueTransport.run(request) { _ in Self.result() }
        try #require(control == .queued(hasWarnings: false), "T4/T5 positive control: a quiet exit queues")
        let canned: ProcessRunner.Result
        switch kind {
        case "nonzero": canned = Self.result(exitCode: 1)
        case "signal": canned = Self.result(exitCode: 0, reason: .uncaughtSignal)
        default: canned = Self.result(timedOut: true)
        }
        try #require(canned.standardOutputString == "success", "premise: misleading success output exists")
        if kind == "timeout" {
            try #require(canned.succeeded && canned.timedOut, "premise: succeeded alone admits this timeout")
        }
        let recorder = Recorder()
        let outcome = await CodexPeerQueueTransport.run(request) { invocation in
            await recorder.record(invocation)
            return canned
        }
        #expect(outcome == .failed)
        #expect(await recorder.calls.count == 1)
    }

    /// T6 launch half: fails if a launch throw is swallowed as a success.
    /// A successful identical request proves dispatch before refusal.
    @Test func t6LaunchFailureIsFiniteFailure() async throws {
        let request = try Self.request()
        let control = await CodexPeerQueueTransport.run(request) { _ in Self.result() }
        try #require(control == .queued(hasWarnings: false), "T6 positive control: quiet exit queues")
        let recorder = Recorder()
        let outcome = await CodexPeerQueueTransport.run(request) { invocation in
            await recorder.record(invocation)
            throw ProcessRunner.RunnerError.launchFailed("fixture launch refusal")
        }
        #expect(outcome == .failed)
        #expect(await recorder.calls.count == 1)
    }

    /// T6 cancellation half/S8: fails if normal exit zero overrides Task
    /// cancellation that occurred inside the actually-entered runner.
    @Test func t6CancellationOverridesNormalExitZero() async throws {
        let request = try Self.request()
        let control = await CodexPeerQueueTransport.run(request) { _ in Self.result() }
        try #require(control == .queued(hasWarnings: false), "T6 positive control: uncancelled exit queues")
        let recorder = Recorder()
        let child = Task {
            await CodexPeerQueueTransport.run(request) { invocation in
                await recorder.record(invocation)
                withUnsafeCurrentTask { $0?.cancel() }
                return Self.result()
            }
        }
        defer { child.cancel() }
        let outcome = await child.value
        #expect(outcome == .cancelled)
        #expect(await recorder.calls.count == 1)
    }

    /// T7/S2: fails if actual spawn environment conversion splits later
    /// equals, trims trailing data, keeps generated MCP secrets, or inherits
    /// the test host environment. Context is never fabricated by a setter.
    @MainActor @Test func t7ConfirmedEnvironmentReachesLowLevelRunnerUnchanged() async throws {
        let fixture = try CodexPeerQueueContextFixture()
        defer { fixture.close() }
        fixture.entries = [EnvironmentEntry("CODEX_HOME", "/fixture/original-account"), EnvironmentEntry("OPENAI_API_KEY", "fixture-auth"), EnvironmentEntry("NAME", "left=right \t\n")]
        fixture.addGeneratedSecret = true
        try fixture.spawnAndDiscover()
        let spawn = try #require(fixture.port.startedRequests.first)
        try #require(spawn.environment.contains("NAME=left=right \t\n"), "premise: child received trailing data")
        try #require(spawn.environment.contains("FLIGHTDECK_MCP_SECRET_1=fixture-generated-secret"), "premise: child received generated secret")
        let request = try #require(fixture.session.codexPeerQueueRequest(), "T7: confirmed spawn publishes a native request")
        let recorder = Recorder()
        let outcome = await CodexPeerQueueTransport.run(request) { invocation in
            await recorder.record(invocation)
            return Self.result()
        }
        #expect(outcome == .queued(hasWarnings: false))
        let calls = await recorder.calls
        let invocation = try #require(calls.first, "T7: request enters production transport runner")
        let environment = try #require(invocation.environment)
        #expect(environment["NAME"] == "left=right \t\n")
        #expect(environment["OPENAI_API_KEY"] == "fixture-auth")
        #expect(environment["CODEX_HOME"] == "/fixture/original-account")
        #expect(environment.keys.contains(where: { $0.hasPrefix("FLIGHTDECK_MCP_SECRET_") }) == false)
        #expect(environment == (try fixture.expectedEnvironment(from: spawn)))
        let hostOnlyKeys = ProcessInfo.processInfo.environment.keys.filter { key in
            !spawn.environment.contains(where: { $0.hasPrefix(key + "=") })
        }
        try #require(!hostOnlyKeys.isEmpty, "premise: at least one host-only environment sentinel can detect inheritance")
        for key in hostOnlyKeys {
            #expect(environment[key] == nil, "host-only key was inherited")
        }
        #expect(calls.count == 1)
    }

    /// T8/S1: fails if a launch prefix, payload, or duplicate environment
    /// is appended to the fixed native invocation. Expected accounting is
    /// literal: 8 * 32,768 user bytes + 8 NULs + 4,096 own bytes + argv.
    @Test func t8CombinedMaximumEnvironmentAndFixedArgvBudget() throws {
        var environment: [String: String] = [:]
        for suffix in 0..<8 {
            environment["B\(suffix)"] = String(repeating: "x", count: 32_765)
        }
        // One value reaches the per-value ceiling; compensate in B7 so
        // the eight NAME=value entries still reach the total exactly.
        environment["B0"] = String(repeating: "x", count: 32_768)
        environment["B7"] = String(repeating: "x", count: 32_762)
        let userEntries = environment.map { $0.key + "=" + $0.value }
        try #require(userEntries.count == 8)
        try #require(userEntries.reduce(0) { $0 + $1.utf8.count } == 262_144)
        try #require(environment.values.contains(where: { $0.utf8.count == 32_768 }))
        try #require(environment.values.allSatisfy { $0.utf8.count <= 32_768 })
        environment["OWN"] = String(repeating: "o", count: 4_091)
        let request = try Self.request(environment: environment)
        let expectedArguments = ["queue", "--thread", "22222222-2222-4222-8222-222222222222", "--message", Self.nudge, "--resume"]
        let invocation = CodexPeerQueueTransport.invocation(for: request)
        #expect(invocation.arguments == expectedArguments)
        let actualEnvironment = try #require(invocation.environment, "T8: native invocation carries the bounded environment")
        #expect(actualEnvironment == environment)
        let environmentBytes = actualEnvironment.reduce(0) { $0 + $1.key.utf8.count + 1 + $1.value.utf8.count + 1 }
        let argumentBytes = invocation.arguments.reduce(0) { $0 + $1.utf8.count + 1 }
        let expectedArgvBytes = 6 + 9 + 37 + 10 + Self.nudge.utf8.count + 1 + 9
        #expect(environmentBytes == 262_144 + 8 + 4_096)
        #expect(argumentBytes == expectedArgvBytes)
        #expect(environmentBytes + argumentBytes == 262_144 + 8 + 4_096 + expectedArgvBytes)
        #expect(environmentBytes + argumentBytes < 1_048_576)
    }
}
