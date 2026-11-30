import Darwin
import Foundation
import Testing
@testable import KlassTerm

@Suite("MCP connection probe over stdio")
struct MCPServerConnectionStdioTests {
    enum ExecutableSource: CaseIterable, Sendable {
        case absolute, relativeToWorkingDirectory, configuredPath
    }

    /// D1. Shell interpolation, inherited PATH, a different working directory or waiting for stdout EOF breaks this handshake.
    @Test(arguments: ExecutableSource.allCases)
    func launchesWithLiteralArgumentsAndExactEnvironment(_ source: ExecutableSource) async throws {
        let fixture = try MCPStdioFixture(mode: "healthy")
        defer { fixture.release() }
        let canaryPath = fixture.directory.appendingPathComponent("shell-canary").path
        let quotedCanary = "'" + canaryPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let arguments = [
            "space inside argument", "", "$(/usr/bin/touch \(quotedCanary)); * > /dev/null", "quote ' and \"", "café",
        ]
        let command: String
        switch source {
        case .absolute: command = fixture.executable.path
        case .relativeToWorkingDirectory: command = "./\(fixture.executable.lastPathComponent)"
        case .configuredPath: command = fixture.executable.lastPathComponent
        }

        let attempt = fixture.probe(command: command, arguments: arguments)
        defer { attempt.cancel() }
        try await attempt.requireOutcome(.success)
        let read = try fixture.requireInitialize()
        #expect(read.arguments == arguments)
        #expect(read.marker == (source == .configuredPath ? "first-in-path" : "explicit-executable"))
        #expect(read.path == fixture.path)
        #expect(read.home == fixture.directory.path)
        #expect(read.draftValue == MCPStdioFixture.draftValue)
        #expect(read.workingDirectoryMatches)
        #expect(!read.unrelatedEnvironmentPresent)
        #expect(!fixture.hasFile("shell-canary"))
        #expect(!fixture.hasFile("competing-executable"))
        try fixture.assertInitializedAndEOF()
    }

    enum WireReply: String, CaseIterable, Sendable {
        case noisy, trailingJunk, truncated, noNewline, matchingError, prematureExit, closedInput
    }

    /// D2. Leaving stderr undrained, accepting partial/malformed frames or succeeding before the initialized write breaks this matrix.
    @Test(arguments: WireReply.allCases)
    func requiresACompleteResponseAndInitializedWrite(_ reply: WireReply) async throws {
        let fixture = try MCPStdioFixture(mode: reply.rawValue)
        defer { fixture.release() }
        let attempt = fixture.probe()
        defer { attempt.cancel() }

        switch reply {
        case .noisy:
            try await attempt.requireOutcome(.success)
        case .closedInput, .prematureExit:
            try await attempt.requireOutcome(oneOf: [.failure(.protocolError), .failure(.unreachable)])
        default:
            try await attempt.requireOutcome(.failure(.protocolError))
        }
        let read = try fixture.requireInitialize()
        if reply == .noisy {
            let delivered = try #require(fixture.integer("stderr-bytes"))
            #expect(delivered == 196_608, "the server finished its oversized stderr write before writing stdout")
            try fixture.assertInitializedAndEOF()
        } else {
            #expect(fixture.read("initialized.json", as: MCPStdioFixture.Notification.self) == nil)
            #expect(!String(describing: attempt.outcome.value).contains(MCPStdioFixture.draftValue))
            #expect(!String(describing: attempt.outcome.value).contains("synthetic-stdio-canary"))
        }
        if reply == .closedInput { #expect(fixture.hasFile("closed-input")) }
        #expect(fixture.childState(read.identity) == .reaped)
    }

    enum BlockedReply: String, CaseIterable, Sendable {
        case cancelSilent, cancelPartial, deadlineSilent, deadlinePartial

        var cancels: Bool { self == .cancelSilent || self == .cancelPartial }
        var partial: Bool { self == .cancelPartial || self == .deadlinePartial }
    }

    /// D3. Dropping cancel wakeup, monotonic deadline or exact-child reaping leaves a witnessed probe in flight.
    @Test(arguments: BlockedReply.allCases)
    func interruptsBlockedBootAndReapsOnlyItsDirectChild(_ reply: BlockedReply) async throws {
        let fixture = try MCPStdioFixture(mode: reply.partial ? "blocked-partial" : "blocked-silent")
        defer { fixture.release() }
        let tester = MCPServerConnectionTester(timeout: reply.cancels ? .seconds(8) : .milliseconds(1800), terminationGrace: .milliseconds(150))
        let attempt = fixture.probe(tester: tester)
        defer { attempt.cancel() }
        try await attempt.requireEntry("the live helper read initialize and entered its response gate") { fixture.hasFile("blocked") }
        let read = try fixture.requireInitialize()
        try #require(fixture.childState(read.identity) == .owned, "the exact direct child is still waitable while held")
        if reply.cancels { attempt.cancel() }
        let expected: MCPProbeOutcome = reply.cancels ? .failure(.cancelled) : .failure(.timedOut)
        try await attempt.requireOutcome(expected, within: .seconds(3))
        #expect(fixture.childState(read.identity) == .reaped)
        fixture.release()

        let replacement = try MCPStdioFixture(mode: "healthy")
        defer { replacement.release() }
        let retry = replacement.probe(tester: tester)
        defer { retry.cancel() }
        try await retry.requireOutcome(.success)
        let retryRead = try replacement.requireInitialize()
        #expect(retryRead.id != read.id)
        try replacement.assertInitializedAndEOF()
        #expect(replacement.childState(retryRead.identity) == .reaped)
    }

    enum GroupLifetime: String, CaseIterable, Sendable {
        case leaderAndDescendantIgnoreTERM, leaderExitsBeforeDescendant
    }

    /// D4. Reaping before group drain, relying on EOF or TERM alone, or signaling a different group breaks these ownership checks.
    @Test(arguments: GroupLifetime.allCases)
    func drainsEscalationGroupWithoutAffectingIndependentSibling(_ lifetime: GroupLifetime) async throws {
        let fixture = try MCPStdioFixture(mode: lifetime.rawValue)
        defer { fixture.release() }
        let tester = MCPServerConnectionTester(timeout: .seconds(8), terminationGrace: .milliseconds(300))
        let attempt = fixture.probe(tester: tester)
        defer { attempt.cancel() }
        try await attempt.requireEntry("the group leader and a TERM-resistant same-group member reached the response gate") {
            fixture.hasFile("descendant.json")
        }
        let leader = try fixture.requireInitialize().identity
        let descendant = try #require(fixture.read("descendant.json", as: MCPStdioFixture.Identity.self))
        try #require(descendant.pid != leader.pid && descendant.parent == leader.pid)
        try #require(descendant.group == leader.group)
        try #require(fixture.childState(leader) == .owned)
        try #require(fixture.lockState("descendant.lock") == .held)

        let sibling = try MCPStdioFixture(mode: "independent-sibling")
        defer { sibling.release() }
        let siblingProcess = try sibling.startIndependentSibling()
        let siblingStarted = await probeEventually { sibling.hasFile("sibling.json") }
        try #require(siblingStarted)
        let siblingIdentity = try #require(sibling.read("sibling.json", as: MCPStdioFixture.Identity.self))
        #expect(siblingIdentity.pid == siblingProcess.processIdentifier)
        try #require(siblingIdentity.group != leader.group)
        try #require(sibling.lockState("sibling.lock") == .held)

        try fixture.allowReply()
        try await attempt.requireOutcome(.success, within: .seconds(3))
        try fixture.assertNotification()
        if lifetime == .leaderAndDescendantIgnoreTERM {
            #expect(fixture.hasFile("eof"), "the leader saw EOF before escalation")
            #expect(fixture.hasFile("leader-term"))
        } else {
            #expect(fixture.hasFile("leader-exiting-before-eof"))
            #expect(!fixture.hasFile("eof"))
            #expect(!fixture.hasFile("leader-term"), "the leader exited before the group needed TERM")
        }
        #expect(fixture.hasFile("descendant-term"), "TERM arrived while the descendant held its lock and stdout")
        #expect(fixture.lockState("descendant.lock") == .available, "the locked fixture descendant survived TERM and requires group escalation")
        #expect(fixture.childState(leader) == .reaped, "the direct child is no longer waitable by this test host")
        #expect(siblingProcess.isRunning)
        #expect(sibling.lockState("sibling.lock") == .held)
        #expect(!sibling.hasFile("sibling-term"))

        sibling.release()
        let siblingStopped = await probeEventually { !siblingProcess.isRunning }
        #expect(siblingStopped, "the independent sibling exited on its own fixture release")
    }

    enum Budget: String, CaseIterable, Sendable { case atLimit, overLimit }

    /// C6 stdio. Budgeting by frame or checking only at newline admits an over-limit prefix. Comparing with >= rejects the exact control.
    @Test(arguments: Budget.allCases)
    func countsSkippedAndIncompleteStdoutTowardOneLimit(_ budget: Budget) async throws {
        let limit = 512
        let fixture = try MCPStdioFixture(mode: budget.rawValue)
        defer { fixture.release() }
        let tester = MCPServerConnectionTester(timeout: .seconds(3), responseByteLimit: limit)
        let attempt = fixture.probe(tester: tester)
        defer { attempt.cancel() }
        let expected: MCPProbeOutcome = budget == .atLimit ? .success : .failure(.responseTooLarge)
        try await attempt.requireOutcome(expected)
        let initialize = try fixture.requireInitialize()
        #expect(fixture.integer("response-bytes") == limit + (budget == .atLimit ? 0 : 1))
        if budget == .atLimit {
            try fixture.assertInitializedAndEOF()
        } else {
            #expect(!fixture.hasFile("initialized.json"))
        }
        #expect(fixture.childState(initialize.identity) == .reaped)
    }
}

private nonisolated struct MCPStdioFixture: Sendable {
    static let draftValue = "synthetic-draft-env-canary"
    let directory: URL
    let executable: URL
    let path: String
    let mode: String

    struct Identity: Decodable {
        let pid: pid_t
        let parent: pid_t
        let group: pid_t
    }

    struct Initialize: Decodable {
        let identity: Identity
        let arguments: [String]
        let marker: String
        let path: String?
        let home: String?
        let draftValue: String?
        let workingDirectoryMatches: Bool
        let unrelatedEnvironmentPresent: Bool
        let id: String
        let jsonrpc: String
        let method: String
        let protocolVersion: String
        let emptyCapabilities: Bool
        let clientIdentified: Bool
    }

    struct Notification: Decodable {
        let jsonrpc: String
        let method: String
        let hasID: Bool
    }

    enum LockState { case held, available, unavailable }
    enum ChildState { case owned, reaped, unknown }

    init(mode: String) throws {
        self.mode = mode
        directory = TestScratch.root.appendingPathComponent("mcp-stdio-\(UUID().uuidString)", isDirectory: true)
        let first = directory.appendingPathComponent("draft-bin", isDirectory: true)
        let later = directory.appendingPathComponent("competitor-bin", isDirectory: true)
        let name = "probe-fixture-\(UUID().uuidString)"
        executable = directory.appendingPathComponent(name)
        path = "\(first.path):\(later.path)"
        for folder in [first, later] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Self.writeExecutable(Self.script(marker: "explicit-executable"), at: executable)
        try Self.writeExecutable(Self.script(marker: "first-in-path"), at: first.appendingPathComponent(name))
        let decoy = """
            #!/bin/sh
            : > "$MCP_FIXTURE_DIR/competing-executable"
            exit 91
            """
        try Self.writeExecutable(decoy, at: later.appendingPathComponent(name))
    }

    func probe(
        command: String? = nil,
        arguments: [String] = [],
        tester: MCPServerConnectionTester = MCPServerConnectionTester(timeout: .seconds(3))
    ) -> MCPProbeAttempt {
        MCPProbeAttempt(tester, .stdio(
            command: command ?? executable.path,
            arguments: arguments,
            environment: environment,
            workingDirectory: directory
        ))
    }

    private var environment: [String: String] {
        ["PATH": path, "HOME": directory.path, "MCP_FIXTURE_DIR": directory.path,
         "MCP_FIXTURE_MODE": mode, "MCP_DRAFT_VALUE": Self.draftValue]
    }

    func startIndependentSibling() throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    func release() { try? Data().write(to: directory.appendingPathComponent("release"), options: .atomic) }

    func allowReply() throws { try Data().write(to: directory.appendingPathComponent("allow-reply"), options: .atomic) }

    func hasFile(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }

    func read<Value: Decodable>(_ name: String, as type: Value.Type) -> Value? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func integer(_ name: String) -> Int? { read(name, as: Int.self) }

    func requireInitialize() throws -> Initialize {
        let seen = try #require(read("initialize.json", as: Initialize.self))
        #expect(seen.jsonrpc == "2.0")
        #expect(seen.method == "initialize")
        #expect(!seen.id.isEmpty)
        #expect(["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"].contains(seen.protocolVersion))
        #expect(seen.emptyCapabilities)
        #expect(seen.clientIdentified)
        try #require(seen.identity.parent == getpid(), "the receipt identifies this test host's direct child")
        try #require(seen.identity.group == seen.identity.pid && seen.identity.group != getpgrp())
        return seen
    }

    func assertNotification() throws {
        let notification = try #require(read("initialized.json", as: Notification.self))
        #expect(notification.jsonrpc == "2.0")
        #expect(notification.method == "notifications/initialized")
        #expect(!notification.hasID)
    }

    func assertInitializedAndEOF() throws {
        try assertNotification()
        #expect(hasFile("eof"), "the healthy helper held stdout open until initialized and then read EOF on stdin")
    }

    /// WNOWAIT observes membership in this host's own waitable children without reaping or signaling a numeric PID.
    func childState(_ identity: Identity) -> ChildState {
        guard identity.parent == getpid(), identity.pid > 1 else { return .unknown }
        var information = siginfo_t()
        let result = waitid(P_PID, id_t(identity.pid), &information, WEXITED | WNOHANG | WNOWAIT)
        if result == 0 { return .owned }
        return errno == ECHILD ? .reaped : .unknown
    }

    /// The helper owns this unique inode while it is runnable. The test observes the lock instead of probing its old PID.
    func lockState(_ name: String) -> LockState {
        let file = open(directory.appendingPathComponent(name).path, O_RDWR | O_CLOEXEC)
        guard file >= 0 else { return .unavailable }
        defer { close(file) }
        if flock(file, LOCK_EX | LOCK_NB) == 0 { return .available }
        return errno == EWOULDBLOCK ? .held : .unavailable
    }

    private static func writeExecutable(_ script: String, at url: URL) throws {
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func script(marker: String) -> String {
        // The Xcode test host supplies /usr/bin/python3. Isolated mode makes these fixtures independent of user site packages.
        #"""
        #!/usr/bin/python3 -I
        import fcntl
        import json
        import os
        import pathlib
        import select
        import signal
        import sys
        import time

        root = pathlib.Path(os.environ["MCP_FIXTURE_DIR"])
        mode = os.environ["MCP_FIXTURE_MODE"]
        release = root / "release"
        watchdog = time.monotonic() + 12
        pending = b""

        def record(name, value=True):
            target = root / name
            temporary = root / ("record-" + name)
            temporary.write_text(json.dumps(value), encoding="utf-8")
            temporary.replace(target)

        def identity():
            return {"pid": os.getpid(), "parent": os.getppid(), "group": os.getpgrp()}

        def holding():
            return not release.exists() and time.monotonic() < watchdog

        def wait_for(name):
            while holding() and not (root / name).exists():
                time.sleep(.01)
            return (root / name).exists()

        def read_line():
            global pending
            while holding():
                line, newline, rest = pending.partition(b"\n")
                if newline:
                    pending = rest
                    return line + newline
                readable, _, _ = select.select([0], [], [], .02)
                if readable:
                    chunk = os.read(0, 8192)
                    if not chunk:
                        return pending
                    pending += chunk
                    if len(pending) > 32768:
                        return pending
            return pending

        def write_all(fd, payload):
            while payload:
                written = os.write(fd, payload)
                payload = payload[written:]

        def line(value):
            return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\r\n"

        def hold_lock(role):
            signal.signal(signal.SIGTERM, lambda *_: record(role + "-term"))
            with (root / (role + ".lock")).open("w") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX)
                record(role + ".json", identity())
                while holding():
                    time.sleep(.01)

        if mode == "independent-sibling":
            if os.getpgrp() != os.getpid():
                os.setpgid(0, 0)
            hold_lock("sibling")
            sys.exit(0)

        request_bytes = read_line()
        if not request_bytes.endswith(b"\n"):
            sys.exit(91)
        request = json.loads(request_bytes)
        request_id = request.get("id")
        if not isinstance(request_id, str) or not request_id:
            sys.exit(92)
        params = request.get("params", {})
        client = params.get("clientInfo", {})
        record("initialize.json", {
            "identity": identity(), "arguments": sys.argv[1:], "marker": "\#(marker)",
            "path": os.getenv("PATH"), "home": os.getenv("HOME"), "draftValue": os.getenv("MCP_DRAFT_VALUE"),
            "workingDirectoryMatches": os.path.samefile(os.getcwd(), root),
            "unrelatedEnvironmentPresent": any(name in os.environ for name in (
                "KLASSTERM_PANE_ID", "XCTestConfigurationFilePath", "SHELL", "__XCODE_BUILT_PRODUCTS_DIR_PATHS"
            )),
            "id": request_id, "jsonrpc": request.get("jsonrpc"), "method": request.get("method"),
            "protocolVersion": params.get("protocolVersion"), "emptyCapabilities": params.get("capabilities") == {},
            "clientIdentified": all(isinstance(client.get(k), str) and client[k] for k in ("name", "version")),
        })

        result = {"protocolVersion":"2024-11-05", "capabilities":{}, "serverInfo":{"name":"Café fixture", "version":"1"}}
        matching = {"jsonrpc":"2.0", "id":request_id, "result":result}
        response = line(matching)

        if mode == "prematureExit":
            sys.exit(93)
        if mode == "trailingJunk":
            write_all(1, response.rstrip() + b" synthetic-stdio-canary\n")
            sys.exit(0)
        if mode == "truncated":
            write_all(1, response[:-5] + b"\n")
            sys.exit(0)
        if mode == "noNewline":
            write_all(1, response.rstrip())
            sys.exit(0)
        if mode == "matchingError":
            write_all(1, line({"jsonrpc":"2.0", "id":request_id,
                "error":{"code":-32603, "message":"synthetic-stdio-canary"}}))
            sys.exit(0)
        if mode == "closedInput":
            os.close(0)
            record("closed-input")
            write_all(1, response)
            while holding():
                time.sleep(.01)
            sys.exit(0)
        if mode in ("blocked-silent", "blocked-partial"):
            if mode == "blocked-partial":
                write_all(1, response[:19])
            record("blocked")
            while holding():
                time.sleep(.01)
            late = response[19:] if mode == "blocked-partial" else response
            try:
                write_all(1, late)
            except BrokenPipeError:
                pass
            sys.exit(0)

        group_case = mode in ("leaderAndDescendantIgnoreTERM", "leaderExitsBeforeDescendant")
        if group_case:
            if os.fork() == 0:
                hold_lock("descendant")
                os._exit(0)
            signal.signal(signal.SIGTERM, lambda *_: record("leader-term"))
            if not wait_for("allow-reply"):
                sys.exit(94)

        if mode == "noisy":
            noise = (b"synthetic-stdio-canary\n" * 10000)[:196608]
            write_all(2, noise)
            record("stderr-bytes", len(noise))
            write_all(1, line(dict(matching, id="unrelated-attempt")))
            split = response.index(b"\xc3") + 1
            for part in (response[:split], response[split:-1], response[-1:]):
                write_all(1, part)
                time.sleep(.01)
        elif mode in ("atLimit", "overLimit"):
            # Use two frames smaller than the complete 512-byte budget, or a frame plus an unfinished prefix.
            skipped = line({"jsonrpc":"2.0", "method":"notifications/message", "params":{"level":"info","data":"prior"}})
            if mode == "atLimit":
                rest = b" " * (512 - len(skipped) - len(response)) + response
            else:
                rest = b" " * (513 - len(skipped))
            record("response-bytes", len(skipped) + len(rest))
            write_all(1, skipped)
            write_all(1, rest)
            if mode == "overLimit":
                while holding():
                    time.sleep(.01)
                try:
                    write_all(1, response)
                except BrokenPipeError:
                    pass
                sys.exit(0)
        else:
            write_all(1, response)

        notice_bytes = read_line()
        if not notice_bytes.endswith(b"\n"):
            sys.exit(95)
        notice = json.loads(notice_bytes)
        record("initialized.json", {"jsonrpc":notice.get("jsonrpc"), "method":notice.get("method"), "hasID":"id" in notice})
        if mode == "leaderExitsBeforeDescendant":
            record("leader-exiting-before-eof")
            os._exit(0)
        if not read_line() and holding():
            record("eof")
        if group_case:
            while holding():
                time.sleep(.01)
        """#
    }
}
