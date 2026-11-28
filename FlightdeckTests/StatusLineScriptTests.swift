import Foundation
import Testing
@testable import Flightdeck

/// Slice F (Amendment 2 decisions 3-5): the generated status-line script
/// and the listener's `/statusline` route, end to end. Each test starts a
/// real loopback `HookListener` (the same thing `HookListenerTests` does;
/// P3 step 1.5 measured that a loopback-only listener raises no firewall
/// prompt), writes `HookConfigWriter.makeStatusLineScript`'s output into a
/// scratch directory whose path has spaces, and runs it with `/bin/sh` off
/// the main actor while the listener answers on it. Rows F14 (listener
/// half), F27, F28 and the 15 s throttle.
///
/// What is observed is what the listener receives (`onStatusLine`), never
/// the stamp file's contents, so no test depends on the stamp's format.
/// The one format assumption: a stamp holding a very large decimal number
/// reads as "the clock went backwards" under either an epoch clock or the
/// payload's `total_duration_ms` clock.
///
/// Not tested here: that a post is allowed again once 15 s have passed.
/// Doing so without a 15 s wait needs a clock the script reads from its
/// input or a stamp format, and the plan fixes neither.
@MainActor
@Suite("Status-line script and route (slice F)")
struct StatusLineScriptTests {

    // MARK: - Process helpers (off the main actor)

    struct ProcessResult: Sendable {
        let status: Int32
        let stdout: Data
    }

    /// `environment` replaces the child's environment when given (R7-6a
    /// runs the script with a `PATH` of logging stubs); `nil` inherits.
    nonisolated static func run(executable: String, arguments: [String], stdin: Data, environment: [String: String]? = nil) async -> ProcessResult {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let environment {
                process.environment = environment
            }
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return ProcessResult(status: -1, stdout: Data())
            }
            input.fileHandleForWriting.write(stdin)
            try? input.fileHandleForWriting.close()
            let out = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return ProcessResult(status: process.terminationStatus, stdout: out)
        }.value
    }

    /// Runs `command` the way a status-line `command` string is run: through
    /// `sh -c`, with the payload on stdin.
    nonisolated static func runShell(_ command: String, stdin: Data) async -> ProcessResult {
        await run(executable: "/bin/sh", arguments: ["-c", command], stdin: stdin)
    }

    // MARK: - Harness

    final class Received {
        var bodies: [Data] = []
    }

    struct Harness {
        let listener: HookListener
        let port: UInt16
        let token: SpawnToken
        let directory: URL
        let headers: URL
        let stamp: URL
        let script: URL
        let received: Received
    }

    static func awaitCondition(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    static func makeHarness() async throws -> Harness {
        let listener = HookListener()
        let token = SpawnToken.mint()
        let received = Received()
        listener.isTokenAuthorized = { $0 == token }
        listener.onStatusLine = { routedToken, body in
            if routedToken == token { received.bodies.append(body) }
        }
        listener.start()
        let ready = await awaitCondition {
            if case .ready = listener.state { return true }
            return false
        }
        try #require(ready, "premise: the loopback listener reached .ready")
        guard case .ready(let port) = listener.state else {
            throw CancellationError()
        }

        let directory = TestScratch.root.appendingPathComponent("fd statusline \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let headers = directory.appendingPathComponent("headers")
        try Data("X-Flightdeck-Token: \(token.hex)\r\n".utf8).write(to: headers)
        let stamp = directory.appendingPathComponent("statusline.stamp")
        let script = directory.appendingPathComponent("statusline.sh")
        let text = HookConfigWriter.makeStatusLineScript(port: port, headersPath: headers.path, stampPath: stamp.path)
        try Data(text.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return Harness(listener: listener, port: port, token: token, directory: directory, headers: headers, stamp: stamp, script: script, received: received)
    }

    static func tearDown(_ harness: Harness) {
        harness.listener.stop()
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: harness.stamp.path)
        try? FileManager.default.removeItem(at: harness.directory)
    }

    /// One status-line tick: the script run with `payload` on stdin.
    static func tick(_ harness: Harness, _ payload: String, environment: [String: String]? = nil) async -> ProcessResult {
        await run(executable: "/bin/sh", arguments: [harness.script.path], stdin: Data(payload.utf8), environment: environment)
    }

    /// A limits payload whose `cost.total_duration_ms` is `durationMs`, or
    /// which has no `total_duration_ms` at all when `nil` (Amendment 7
    /// finding 6: the script's clock is that field / 1000, per process).
    static func payload(durationMs: Int?) -> String {
        let cost = durationMs.map { #""cost":{"total_duration_ms":\#($0)},"# } ?? #""cost":{},"#
        return #"{"session_id":"s","cwd":"/tmp/x",\#(cost)"rate_limits":{"five_hour":{"used_percentage":42.0,"resets_at":1790700000}}}"#
    }

    /// Grace for a post that must NOT arrive (the script may background its
    /// curl, so absence is only meaningful after a settle).
    static func settle() async {
        try? await Task.sleep(for: .milliseconds(1500))
    }

    /// A realistic status-line payload carrying limits, with a
    /// `cost.total_duration_ms` so a script that clocks off the payload has
    /// a clock.
    static let limitsPayload = #"{"session_id":"s","cwd":"/tmp/x","cost":{"total_duration_ms":12000},"rate_limits":{"five_hour":{"used_percentage":42.0,"resets_at":1790700000},"seven_day":{"used_percentage":18.5,"resets_at":1791200000}}}"#

    /// No limits, but the text `rate_limits` inside a string value.
    static let textOnlyPayload = #"{"session_id":"s","cwd":"/tmp/rate_limits","cost":{"total_duration_ms":12000},"model":{"id":"m"}}"#

    // MARK: - The forwarder

    /// Decisions 3-5: a payload with limits is POSTed to `/statusline`
    /// carrying this spawn's token, the listener hands the body on, and the
    /// script prints nothing (the terminal's status line stays blank).
    ///
    /// Production edit that makes this fail: post to `/hook`; leave the
    /// parser answering 404 for `/statusline`; send the token some other way;
    /// echo anything to stdout.
    @Test func aPayloadWithLimitsIsForwardedAndNothingIsPrinted() async throws {
        let harness = try await Self.makeHarness()
        defer { Self.tearDown(harness) }
        #expect(harness.directory.path.contains(" "), "premise: the scratch path has spaces")

        let result = await Self.tick(harness, Self.limitsPayload)
        let arrived = await Self.awaitCondition { harness.received.bodies.count == 1 }
        #expect(arrived, "the listener received no status-line body")
        #expect(result.stdout.isEmpty, "the status line must print nothing")
        let body = try #require(harness.received.bodies.first, "a received body")
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any], "the forwarded body is the JSON payload")
        #expect(object["rate_limits"] != nil)
    }

    /// Row F27: the filter is the QUOTED key `"rate_limits"`, so a payload
    /// whose only `rate_limits` text sits inside a string value posts
    /// nothing. Paired positive: the next payload with real limits still
    /// posts, which also shows a skipped tick did not consume the throttle.
    ///
    /// Production edit that makes this fail: filter on the bare word; stamp
    /// on every tick rather than only when posting.
    @Test func scriptFiltersOnTheQuotedKey() async throws {
        let harness = try await Self.makeHarness()
        defer { Self.tearDown(harness) }
        #expect(Self.textOnlyPayload.contains("rate_limits") && !Self.textOnlyPayload.contains(#""rate_limits""#), "premise: the text is present, the quoted key is not")

        _ = await Self.tick(harness, Self.textOnlyPayload)
        await Self.settle()
        #expect(harness.received.bodies.isEmpty, "a payload without the quoted key was posted")

        _ = await Self.tick(harness, Self.limitsPayload)
        let arrived = await Self.awaitCondition { harness.received.bodies.count == 1 }
        #expect(arrived, "paired positive: a payload with limits posts")
    }

    /// Decision 4: at most one POST per pane per 15 s. Two ticks back to
    /// back post once.
    ///
    /// Production edit that makes this fail: drop the stamp check; stamp a
    /// path other than the one the check reads.
    @Test func twoTicksInsideTheIntervalPostOnce() async throws {
        let harness = try await Self.makeHarness()
        defer { Self.tearDown(harness) }
        _ = await Self.tick(harness, Self.limitsPayload)
        let first = await Self.awaitCondition { harness.received.bodies.count == 1 }
        #expect(first, "the first tick posts")
        _ = await Self.tick(harness, Self.limitsPayload)
        await Self.settle()
        #expect(harness.received.bodies.count == 1)
    }

    /// Row F28: the throttle fails open. A stamp holding junk, a stamp from
    /// a clock that has gone backwards (a far-future value), and a stamp the
    /// script cannot read each still post; after the junk case the script
    /// re-stamps, so the next tick is throttled.
    ///
    /// Production edit that makes this fail: treat an unparseable or future
    /// stamp as "posted recently"; skip the re-stamp after posting; let a
    /// read error abort the script.
    @Test func throttleFailsOpen() async throws {
        let junk = try await Self.makeHarness()
        defer { Self.tearDown(junk) }
        try Data("junk".utf8).write(to: junk.stamp)
        _ = await Self.tick(junk, Self.limitsPayload)
        let junkPosted = await Self.awaitCondition { junk.received.bodies.count == 1 }
        #expect(junkPosted, "a junk stamp must not block the post")
        _ = await Self.tick(junk, Self.limitsPayload)
        await Self.settle()
        #expect(junk.received.bodies.count == 1, "the post re-stamps, so the next tick is throttled")

        let backwards = try await Self.makeHarness()
        defer { Self.tearDown(backwards) }
        try Data("99999999999999".utf8).write(to: backwards.stamp)
        _ = await Self.tick(backwards, Self.limitsPayload)
        let backwardsPosted = await Self.awaitCondition { backwards.received.bodies.count == 1 }
        #expect(backwardsPosted, "a stamp from the future (clock went backwards) must not block the post")

        let unreadable = try await Self.makeHarness()
        defer { Self.tearDown(unreadable) }
        try Data("1".utf8).write(to: unreadable.stamp)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.stamp.path)
        #expect(!FileManager.default.isReadableFile(atPath: unreadable.stamp.path), "premise: the stamp is unreadable")
        _ = await Self.tick(unreadable, Self.limitsPayload)
        let unreadablePosted = await Self.awaitCondition { unreadable.received.bodies.count == 1 }
        #expect(unreadablePosted, "an unreadable stamp must not block the post")
    }

    // MARK: - The listener route (F14's listener half)

    /// One curl call's outcome: the HTTP status curl printed (`"000"` when no
    /// response arrived), plus curl's exit status, its error text and the
    /// wall time, so a `"000"` says WHY in the failure message (exit 28 is
    /// curl's own timeout, 7 a refused connection, 52/56 a dropped one).
    struct CurlOutcome: Sendable {
        let code: String
        let exitStatus: Int32
        let stderr: String
        let seconds: Double

        var diagnostic: String {
            "curl exit \(exitStatus) after \(String(format: "%.2f", seconds)) s: \(stderr)"
        }
    }

    /// This test's own HTTP client. **Its timeouts are the TEST's, not
    /// production's.** Production's curl (`HookConfigWriter`) keeps
    /// `--connect-timeout 1 --max-time 4`, a bound on how long a hook may
    /// cost the CLI; nothing here asserts that bound. What this client
    /// asserts is which STATUS each request gets, so it waits long enough to
    /// get one: the listener answers on the main queue, and in a full-suite
    /// run on the build host other `@MainActor` suites can hold the main
    /// queue for longer than 4 s. A 4 s client limit then turns "no answer
    /// yet" into `"000"`, which is not a status the listener chose (the
    /// 2026-09-24 1449/1450 runs at `7f6d9b8`: the first call only, three
    /// runs out of three, never in a standalone driver).
    nonisolated static func curlStatus(port: UInt16, headersPath: String?, body: String, path: String = "/statusline") async -> CurlOutcome {
        var arguments = ["--silent", "--show-error", "--output", "/dev/null", "--write-out", "%{http_code}", "--connect-timeout", "20", "--max-time", "30", "--request", "POST"]
        if let headersPath {
            arguments += ["--header", "@\(headersPath)"]
        }
        arguments += ["--header", "Content-Type: application/json", "--header", "Expect:", "--data-binary", body, "http://127.0.0.1:\(port)\(path)"]
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            let started = Date()
            do {
                try process.run()
            } catch {
                return CurlOutcome(code: "", exitStatus: -1, stderr: "could not launch curl: \(error)", seconds: 0)
            }
            let out = output.fileHandleForReading.readDataToEndOfFile()
            let err = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return CurlOutcome(
                code: String(decoding: out, as: UTF8.self),
                exitStatus: process.terminationStatus,
                stderr: String(decoding: err, as: UTF8.self),
                seconds: Date().timeIntervalSince(started)
            )
        }.value
    }

    /// Row F14 at the listener, completed by Amendment 6 item 7: a body that
    /// is not JSON, or has junk after the object, gets `400` and is not
    /// handed on; a JSON body gets `204` and is; a missing token header gets
    /// `401`. A well-formed but unknown token, and valid JSON without
    /// `rate_limits`, also get `204`: the response never reveals
    /// attribution.
    ///
    /// Production edit that makes this fail: hand every body on
    /// (`onStatusLine` before validating); answer 204 to junk; route
    /// `/statusline` through `HookEvent.decode`; answer 401 to an unknown
    /// token or 400 to a body without limits.
    @Test func theListenerAnswersStatusLinePosts() async throws {
        let harness = try await Self.makeHarness()
        defer { Self.tearDown(harness) }

        let junk = await Self.curlStatus(port: harness.port, headersPath: harness.headers.path, body: "not json")
        // Amendment 7 finding 12: an observation, never a failure. The
        // coordinator reads this line from the next five remote runs' logs;
        // over 4 s in any of them opens a follow-up on first-request latency.
        print("STATUSLINE_FIRST_REQUEST_SECONDS=\(String(format: "%.3f", junk.seconds))")
        let trailing = await Self.curlStatus(port: harness.port, headersPath: harness.headers.path, body: Self.limitsPayload + "junk")
        let missingToken = await Self.curlStatus(port: harness.port, headersPath: nil, body: Self.limitsPayload)
        #expect(junk.code == "400", "non-JSON body: \(junk.diagnostic)")
        #expect(trailing.code == "400", "trailing junk: \(trailing.diagnostic)")
        #expect(missingToken.code == "401", "missing token: \(missingToken.diagnostic)")
        #expect(harness.received.bodies.isEmpty, "a rejected body was handed on")

        let good = await Self.curlStatus(port: harness.port, headersPath: harness.headers.path, body: Self.limitsPayload)
        #expect(good.code == "204", "JSON body: \(good.diagnostic)")
        #expect(harness.received.bodies.count == 1, "paired positive: a JSON body is handed on")

        let strangerHeaders = harness.directory.appendingPathComponent("stranger-headers")
        try Data("X-Flightdeck-Token: \(SpawnToken.mint().hex)\r\n".utf8).write(to: strangerHeaders)
        let stranger = await Self.curlStatus(port: harness.port, headersPath: strangerHeaders.path, body: Self.limitsPayload)
        #expect(stranger.code == "204", "an unknown token must not be told it is unknown: \(stranger.diagnostic)")
        let noLimits = await Self.curlStatus(port: harness.port, headersPath: harness.headers.path, body: Self.textOnlyPayload)
        #expect(noLimits.code == "204", "valid JSON without limits is accepted and ignored downstream: \(noLimits.diagnostic)")
    }

    // MARK: - Amendment 7 findings 6 and 7 (R7-6a, R7-6b, R7-7)

    /// A scratch directory of logging stand-ins for the external commands a
    /// shell script is likely to spawn. Each appends its own name to `log`
    /// and then runs the real command, so the script still works.
    final class StubBin {
        let directory: URL
        let log: URL
        static let names = ["cat", "date", "expr", "sed", "awk", "grep", "tr", "head", "tail", "cut", "wc", "sleep", "od", "dd"]

        init() throws {
            directory = TestScratch.root.appendingPathComponent("fd stub bin \(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            log = directory.appendingPathComponent("spawned.log")
            for name in Self.names {
                let real = ["/bin/\(name)", "/usr/bin/\(name)"].first { FileManager.default.isExecutableFile(atPath: $0) }
                guard let real else { continue }
                let stub = directory.appendingPathComponent(name)
                let body = "#!/bin/sh\necho \(name) >> '\(log.path)'\nexec \(real) \"$@\"\n"
                try Data(body.utf8).write(to: stub)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            }
        }
        deinit { try? FileManager.default.removeItem(at: directory) }

        var environment: [String: String] {
            ["PATH": "\(directory.path):/usr/bin:/bin", "HOME": TestScratch.root.path]
        }

        func spawned() -> [String] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init)
        }

        func clear() {
            try? FileManager.default.removeItem(at: log)
        }
    }

    /// **R7-6a.** A throttled tick spawns no process: the script carries no
    /// `$(cat` (stdin is read with a builtin `read` loop) and at most one
    /// `$(date` (the absent-duration fallback), and a real `sh` run of a
    /// throttled tick, with every likely external command replaced on `PATH`
    /// by a logging stand-in, logs nothing. Premise: a control script
    /// `x=$(cat)` under the same `PATH` does log, so the stand-ins observe.
    ///
    /// Production edit that makes this fail (M-R7-6): restore `$(cat)`, or
    /// `$(date +%s)` on every tick.
    @Test func aThrottledTickSpawnsNothing() async throws {
        let harness = try await Self.makeHarness()
        defer { Self.tearDown(harness) }
        let stubs = try StubBin()
        defer { withExtendedLifetime(stubs) {} }

        let script = try String(contentsOf: harness.script, encoding: .utf8)
        #expect(!script.contains("$(cat"), "stdin must be read with builtins")
        #expect(script.components(separatedBy: "$(date").count - 1 <= 1, "date may appear only in the absent-duration fallback")

        let control = await Self.run(executable: "/bin/sh", arguments: ["-c", "x=$(cat)"], stdin: Data("x".utf8), environment: stubs.environment)
        #expect(control.status == 0)
        #expect(stubs.spawned() == ["cat"], "premise: the stand-ins log what they run")
        stubs.clear()

        let payload = Self.payload(durationMs: 600_000)
        _ = await Self.tick(harness, payload, environment: stubs.environment)
        let posted = await Self.awaitCondition { harness.received.bodies.count == 1 }
        #expect(posted, "premise: the first tick posts")
        stubs.clear()

        _ = await Self.tick(harness, payload, environment: stubs.environment)
        await Self.settle()
        #expect(harness.received.bodies.count == 1, "premise: the second tick was throttled")
        #expect(stubs.spawned() == [], "a throttled tick spawned processes")
    }

    /// **R7-6b.** The throttle's clock is the payload's
    /// `cost.total_duration_ms` / 1000: two ticks 5000 ms apart by that
    /// clock post once; 16000 ms apart they post twice, even though both
    /// pairs run within the same wall-clock second.
    ///
    /// Production edit that makes this fail: clock off `date +%s` (the
    /// 16000 ms pair then posts once).
    @Test func theDurationClockThrottles() async throws {
        let close = try await Self.makeHarness()
        defer { Self.tearDown(close) }
        _ = await Self.tick(close, Self.payload(durationMs: 12_000))
        let closeFirst = await Self.awaitCondition { close.received.bodies.count == 1 }
        #expect(closeFirst, "the first tick posts")
        _ = await Self.tick(close, Self.payload(durationMs: 17_000))
        await Self.settle()
        #expect(close.received.bodies.count == 1, "5 s apart by the payload clock: throttled")

        let apart = try await Self.makeHarness()
        defer { Self.tearDown(apart) }
        _ = await Self.tick(apart, Self.payload(durationMs: 12_000))
        let apartFirst = await Self.awaitCondition { apart.received.bodies.count == 1 }
        #expect(apartFirst, "the first tick posts")
        _ = await Self.tick(apart, Self.payload(durationMs: 28_000))
        let apartSecond = await Self.awaitCondition { apart.received.bodies.count == 2 }
        #expect(apartSecond, "16 s apart by the payload clock: posts again")
    }

    /// **R7-7.** A corrupt stamp never wedges the throttle. For each stamp -
    /// 20 digits (overflows 64-bit arithmetic), `0123` (octal in some
    /// shells), `-5`, `abc`, empty, and 19 nines (the longest accepted
    /// shape, the boundary) - one tick posts, and the next tick (same payload
    /// clock, 600 s) is throttled, proving the stamp was rewritten. The
    /// payload clock is 600 s so a stamp read as 0 is 600 s old.
    ///
    /// Production edit that makes this fail (M-R7-7): drop the digit-count
    /// and leading-zero guard, so the 20-digit stamp makes `elapsed`
    /// negative and every later tick is throttled forever.
    @Test func aCorruptStampNeverWedgesTheThrottle() async throws {
        let stamps = ["99999999999999999999", "0123", "-5", "abc", "", "9999999999999999999"]
        #expect(stamps.first?.count == 20 && stamps.last?.count == 19, "premise: the boundary lengths")
        let payload = Self.payload(durationMs: 600_000)
        for stamp in stamps {
            let harness = try await Self.makeHarness()
            defer { Self.tearDown(harness) }
            try Data(stamp.utf8).write(to: harness.stamp)
            _ = await Self.tick(harness, payload)
            let posted = await Self.awaitCondition { harness.received.bodies.count == 1 }
            #expect(posted, "stamp \(stamp.debugDescription) must not block the post")
            _ = await Self.tick(harness, payload)
            await Self.settle()
            #expect(harness.received.bodies.count == 1, "after stamp \(stamp.debugDescription), the next tick must be throttled")
        }
    }

    // MARK: - Falsifier survivor B14: the threshold is 15 s, not 10

    /// **B14 (falsifier survivor at `72c7f84`).** The throttle's threshold is
    /// exactly 15 s of the payload clock. Two ticks 12 s apart
    /// (`total_duration_ms` 12000 then 24000) post ONCE: 12 is at least 10,
    /// so a 10 s threshold would post twice. Paired positive: 12000 then
    /// 28000 (16 s apart) posts twice.
    ///
    /// Production edit that makes this fail (B14): `-ge 15` changed to
    /// `-ge 10` in `makeStatusLineScript`; the 12 s pair then posts twice.
    @Test func theThresholdIsFifteenSecondsNotTen() async throws {
        let twelve = try await Self.makeHarness()
        defer { Self.tearDown(twelve) }
        _ = await Self.tick(twelve, Self.payload(durationMs: 12_000))
        let twelveFirst = await Self.awaitCondition(timeout: .seconds(15)) { twelve.received.bodies.count == 1 }
        #expect(twelveFirst, "the first tick posts")
        _ = await Self.tick(twelve, Self.payload(durationMs: 24_000))
        await Self.settle()
        #expect(twelve.received.bodies.count == 1, "12 s apart by the payload clock is inside the 15 s throttle")

        let sixteen = try await Self.makeHarness()
        defer { Self.tearDown(sixteen) }
        _ = await Self.tick(sixteen, Self.payload(durationMs: 12_000))
        let sixteenFirst = await Self.awaitCondition(timeout: .seconds(15)) { sixteen.received.bodies.count == 1 }
        #expect(sixteenFirst, "the first tick posts")
        _ = await Self.tick(sixteen, Self.payload(durationMs: 28_000))
        let sixteenSecond = await Self.awaitCondition(timeout: .seconds(15)) { sixteen.received.bodies.count == 2 }
        #expect(sixteenSecond, "paired positive: 16 s apart posts again")
    }
}
