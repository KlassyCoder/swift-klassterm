import Foundation
import Darwin
import os

/// Spawns external processes (`git`, and any future non-`claude` child) as
/// an explicit argv array - never a shell string. CLAUDE.md's cross-cutting
/// rule: "`ProcessRunner` is argv-only, never shell-string concatenation. No
/// `sh -lc "cd ... && ..."`."
///
/// Adapted from an earlier implementation with three local changes:
/// 1. `JobRunStore.maxLogStreamBytes` (a type that does not exist in this
///    app) replaced with a local `maxCapturedOutputBytes` constant.
/// 2. `Log.process` -> `Log.git`, since this app's only caller is git
///    probing (`GitBranchProbe`), not a general job runner.
/// 3. `signalProcessTree`'s primary call rewritten from `kill(-pid, signal)`
///    to `killpg(pid, signal)` - the same syscall, spelled the way this
///    file's own review rule expects. The bare `kill(pid, signal)` fallback
///    is KEPT, not rewritten: `run(_:)`'s `setpgid` is best-effort and can
///    lose its race with the child's own `execve` (see the comment there),
///    and when it does, no process group with id == pid exists, so
///    `killpg(pid, ...)` fails with ESRCH and the child is otherwise never
///    signalled. This IS the one sanctioned bare `kill(` in this codebase;
///    see that call site's comment for the reasoning and CLAUDE.md's
///    grep-based review rule for how the exception is kept mechanical.
///
/// `nonisolated`: this does off-main process I/O by design (this app's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` setting would otherwise pull
/// it onto the main actor), and touches no actor-isolated state of its own.
nonisolated enum ProcessRunner {

    /// Owns native queue children independently of the Tasks awaiting them.
    /// Launch and the irreversible quit seal share a lock so every launched
    /// child is registered before quit can snapshot its termination targets.
    final class TerminationScope: @unchecked Sendable {
        private let lock = NSLock()
        private var quitting = false
        private var processes: [ObjectIdentifier: Process] = [:]

        init() {}

        func launch(_ process: Process) throws {
            lock.lock()
            defer { lock.unlock() }
            guard !quitting else { throw CancellationError() }
            try process.run()
            setpgid(process.processIdentifier, process.processIdentifier)
            processes[ObjectIdentifier(process)] = process
        }

        func remove(_ process: Process) {
            lock.lock()
            defer { lock.unlock() }
            processes.removeValue(forKey: ObjectIdentifier(process))
        }

        func beginApplicationQuitTermination() {
            lock.lock()
            quitting = true
            let snapshot = Array(processes.values)
            lock.unlock()
            signalRunningProcesses(snapshot, signal: SIGTERM)
        }

        var hasRunningProcesses: Bool {
            snapshot().contains { $0.isRunning }
        }

        var registeredProcessCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return processes.count
        }

        func escalateApplicationQuitTermination() {
            signalRunningProcesses(snapshot(), signal: SIGKILL)
        }

        private func snapshot() -> [Process] {
            lock.lock()
            defer { lock.unlock() }
            return Array(processes.values)
        }

        private func signalRunningProcesses(_ snapshot: [Process], signal: Int32) {
            for process in snapshot where process.isRunning {
                ProcessRunner.signalProcessTree(process.processIdentifier, signal)
            }
        }
    }

    struct Invocation: Sendable {
        var executableURL: URL
        var arguments: [String] = []
        var workingDirectory: URL?
        /// `Process.environment` semantics apply directly: `nil` inherits the
        /// parent process's whole environment, but setting this to a non-nil
        /// value REPLACES it wholesale rather than merging into it - there is
        /// no partial-override mode. A caller that wants to add or override
        /// one variable while keeping everything else the child needs (PATH,
        /// HOME, SHELL, ...) must seed from `ProcessInfo.processInfo
        /// .environment` first and mutate that copy; setting only the new
        /// key(s) here silently strips the rest and the child likely fails
        /// to run at all. `GitBranchProbe` follows this pattern.
        var environment: [String: String]?
        var standardInput: Data?
        /// Wall-clock limit before escalated termination kicks in. `nil` = no limit.
        var timeout: TimeInterval?
        /// Grace period between SIGTERM and SIGKILL, on timeout or Task cancellation.
        var killGracePeriod: TimeInterval = 5
        /// Which end of a large captured stream to keep once
        /// `maxCapturedOutputBytes`/an explicit `.tail` budget is exceeded -
        /// see `CaptureMode`'s own doc comment. `.head` (today's existing,
        /// unchanged behavior) for every pre-existing call site.
        var captureMode: CaptureMode = .head
        var diagnostics: Diagnostics = .standard
        var terminationScope: TerminationScope? = nil

        init(executableURL: URL, arguments: [String] = []) {
            self.executableURL = executableURL
            self.arguments = arguments
        }
    }

    struct Result: Sendable {
        let exitCode: Int32
        let terminationReason: Process.TerminationReason
        let standardOutput: Data
        let standardError: Data
        /// Distinguishes "killed for exceeding `timeout`" from any other
        /// non-zero-exit/termination-reason combination, which
        /// `exitCode`/`terminationReason` alone can't do (a plain SIGTERM
        /// from Task cancellation looks identical otherwise).
        let timedOut: Bool
        /// Non-nil only if `invocation.standardInput` was set and the write
        /// to the child's stdin pipe failed (a stable, greppable description
        /// including the underlying error, e.g. a broken pipe). `nil` both
        /// when there was no stdin to write and when the write succeeded -
        /// this is a surfaced failure signal, not a "was stdin sent" flag.
        let standardInputError: String?

        var succeeded: Bool { terminationReason == .exit && exitCode == 0 }
        /// **P-4 (2026-09-20 Flaky Suite Repair).** Distinguishes "killed by
        /// a signal" (inconclusive) from a completed non-zero exit, which
        /// `succeeded` alone folds together - a signal-killed `git
        /// rev-parse` used to read to `GitBranchProbe` as a POSITIVE "not a
        /// repository" answer.
        var wasSignalled: Bool { terminationReason == .uncaughtSignal }
        // `String(decoding:as:)`, not the failable `String(data:encoding:
        // .utf8)`: `readToEnd`'s cap can now slice a chunk mid-multibyte-
        // character at the truncation boundary, which the failable
        // initializer treats as invalid UTF-8 for the ENTIRE string -
        // silently turning a large, genuinely useful truncated capture into
        // an empty one. The lossy decoder replaces just the invalid tail
        // with U+FFFD instead.
        var standardOutputString: String { String(decoding: standardOutput, as: UTF8.self) }
        var standardErrorString: String { String(decoding: standardError, as: UTF8.self) }
    }

    enum RunnerError: Error, Sendable {
        case launchFailed(String)
    }

    /// Which bytes `readToEnd` retains once a capture exceeds its budget -
    /// draining to EOF is unconditional either way (see `readToEnd`'s own
    /// doc comment); only what's kept differs.
    enum CaptureMode: Sendable, Equatable {
        /// Keeps the FIRST `maxCapturedOutputBytes` - today's existing,
        /// unchanged behavior.
        case head
        /// Keeps the LAST `n` bytes instead, for a source whose useful
        /// content is at the END of a large stream.
        case tail(Int)
    }

    enum Diagnostics: Sendable, Equatable {
        case standard
        case sensitive
    }

    /// Runs a process to completion. Cancelling the calling Task sends SIGTERM
    /// (then SIGKILL after `killGracePeriod`) to the child rather than
    /// orphaning it; the same escalation applies if `timeout` elapses.
    static func run(_ invocation: Invocation) async throws -> Result {
        // Ordering-independent guarantee for any host with no AppDelegate
        // (a test host, a future CLI target): `FlightdeckAppDelegate
        // .applicationDidFinishLaunching` already installs this at real-app
        // launch, but this call makes `ProcessRunner` correct on its own
        // regardless of whether that ran. `SignalPolicy.install` is
        // idempotent (first caller wins), so this is not redundant work when
        // `FlightdeckAppDelegate` has already installed it - it's the
        // guarantee itself. See `SignalPolicy`'s doc comment for why.
        SignalPolicy.install(source: .processRunner)

        let process = Process()
        process.executableURL = invocation.executableURL
        process.arguments = invocation.arguments
        if let workingDirectory = invocation.workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        if let environment = invocation.environment {
            process.environment = environment
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        var stdinPipe: Pipe?
        if invocation.standardInput != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            // Per-file-description defence, independent of (and in addition
            // to) the process-wide `SignalPolicy` install above: matches
            // swift-nio's own approach to broken pipes on Darwin. Applies
            // only to this write end - the child receives a dup of the read
            // end via `process.standardInput`, so this has no child-visible
            // effect.
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            stdinPipe = pipe
        }

        // Launch synchronously and fail fast, before any pipe is read. If this
        // throws, nothing has touched the pipes yet, so there is nothing to
        // drain or leak - a launch failure never starts a blocked background read.
        do {
            if let scope = invocation.terminationScope {
                try scope.launch(process)
            } else {
                try process.run()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Kept at `.error` past the 2026-09-20 Flaky Suite Repair slice
            // (Amendment 2 section A-9): this fills a real gap rather than
            // adding one, since the branch-probe path had no captured
            // channel at all for a launch failure before this slice. The
            // `error:` text prefix and the direct stderr write that used to
            // sit alongside this call were scaffolding to survive the build
            // runner's line filter and are gone with the rest of it.
            if invocation.diagnostics == .standard {
                Log.git.error("ProcessRunner: launch FAILED for \(invocation.executableURL.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            throw RunnerError.launchFailed(error.localizedDescription)
        }
        defer { invocation.terminationScope?.remove(process) }
        let tLaunch = Date()

        // Puts the child in its own process group so `escalatedTerminate`
        // can reach its whole tree (e.g. a wrapper spawning `git`, which
        // spawns its own children) rather than orphaning grandchildren on
        // timeout/cancellation. Best effort: `Process` gives no pre-exec
        // hook, so this can lose a race with the child's own `execve` (in
        // which case it fails harmlessly and termination falls back to the
        // direct child only - no worse than before this call existed).
        if invocation.terminationScope == nil {
            setpgid(process.processIdentifier, process.processIdentifier)
        }

        let timedOutFlag = TimedOutFlag()
        let timeoutTask = invocation.timeout.map { timeout in
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                if invocation.diagnostics == .standard {
                    Log.git.warning("Process timed out after \(timeout, privacy: .public)s, terminating")
                }
                let stillRunning = process.isRunning
                // Kept permanently past the 2026-09-20 Flaky Suite Repair
                // slice (Amendment 2 section A-9): after P-3 this is the
                // ONLY observable for "a timeout deadline was reached
                // against a child that had already exited" - a genuine
                // scheduling-pressure signal on a loaded machine, not
                // scaffolding. `.notice` (persisted by os_log, unlike
                // `.info`) because it fires only when a deadline is reached,
                // so it is not noisy; the stderr write and `error:` prefix
                // this line used to carry were build-runner-filter
                // scaffolding and are gone with the rest of that slice's
                // instrumentation.
                if invocation.diagnostics == .standard {
                    Log.git.notice("ProcessRunner: timeout fired after \(timeout, privacy: .public)s for \(invocation.executableURL.lastPathComponent, privacy: .public) \(invocation.arguments.prefix(4).joined(separator: " "), privacy: .public); childStillRunning=\(stillRunning, privacy: .public)")
                }
                // P-3 (2026-09-20 Flaky Suite Repair): a child that already
                // exited must never be reported as timed out - measured 10
                // of 10 `childStillRunning=false` across four instrumented
                // runs, zero counter-examples. This does not close the
                // window: the child can still exit between this check and
                // the SIGTERM immediately below. It shrinks the window from
                // the whole post-exit drain (unbounded, gated on the
                // cooperative pool's own scheduling) to one syscall.
                guard stillRunning else { return }
                timedOutFlag.set()
                escalatedTerminate(process, gracePeriod: invocation.killGracePeriod)
            }
        }
        defer { timeoutTask?.cancel() }

        // Read concurrently with (not after) waiting for exit below, so a
        // child that fills the pipe buffer before exiting never deadlocks
        // against a parent that isn't reading yet. `readToEnd` blocks
        // (looping on `read(upToCount:)`, capped at `maxCapturedOutputBytes`
        // but still reading - and discarding - past the cap, see its own
        // doc comment) until the write end closes (at process exit), which
        // is also what makes this immune to the readabilityHandler race
        // where `terminationHandler` fires - and nils the handler - before
        // the last buffered chunk of a fast-exiting process is ever
        // delivered.
        async let stdoutData = readToEnd(stdoutPipe, captureMode: invocation.captureMode, diagnostics: invocation.diagnostics)
        async let stderrData = readToEnd(stderrPipe, captureMode: invocation.captureMode, diagnostics: invocation.diagnostics)

        // Written only now that the readers above are already draining
        // output, and off the calling task entirely: writing inline here
        // would block the caller on a synchronous pipe write, and for input
        // over the ~64KB pipe buffer sent to a child that emits its own
        // output before consuming stdin, that write and the child's
        // blocked-on-full-stdout-pipe write would deadlock each other
        // permanently, immune to `timeout` (which hasn't even started yet at
        // that point). `write(contentsOf:)` does surface a broken pipe as a
        // catchable Swift error rather than an Objective-C exception - but
        // that fact alone says nothing about SIGPIPE: if the child has
        // already exited (or been killed by `escalatedTerminate` above) by
        // the time this write happens, the *default* disposition of SIGPIPE
        // terminates this process before `write()` can ever return EPIPE for
        // `try?` to catch. `SignalPolicy.install` (called unconditionally
        // above, and again at app launch) plus the `F_SETNOSIGPIPE` fcntl on
        // this pipe's write descriptor above are what actually make this
        // `do`/`catch` reachable instead of the whole process dying first.
        let stdinWriteTask: Task<String?, Never>?
        if let data = invocation.standardInput, let stdinPipe {
            stdinWriteTask = Task.detached {
                let handle = stdinPipe.fileHandleForWriting
                defer { try? handle.close() }
                do {
                    try handle.write(contentsOf: data)
                    return nil
                } catch {
                    if invocation.diagnostics == .standard {
                        Log.git.warning("ProcessRunner: stdin write failed: \(String(describing: error), privacy: .public)")
                    }
                    return "stdin write failed: \(error)"
                }
            }
        } else {
            stdinWriteTask = nil
        }

        // Foundation calls `terminationHandler` exactly once whenever it is
        // assigned relative to the process's actual exit - including after
        // an already-finished process - so setting it post-launch is safe.
        let (exitCode, reason) = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, Process.TerminationReason), Never>) in
                process.terminationHandler = { finished in
                    continuation.resume(returning: (finished.terminationStatus, finished.terminationReason))
                }
            }
        } onCancel: {
            escalatedTerminate(process, gracePeriod: invocation.killGracePeriod)
        }
        let tExit = Date()

        // Awaiting stdinWriteTask here adds no latency in the ordinary case:
        // this point is only reached after the direct child has exited (the
        // continuation above already resumed), and once the last reader of
        // the stdin pipe is gone the write has either completed or unblocked
        // with EPIPE.
        //
        // Deliberately NOT stated as a guarantee, because it isn't one: a
        // grandchild that inherited stdin's read end keeps the pipe readable
        // after the direct child exits, so a write larger than the ~64KB
        // pipe buffer can still be blocked here. `escalatedTerminate` does
        // not rescue that case either - it bails on `guard process.isRunning`
        // once the direct child is gone. In practice the pre-existing
        // `await stdoutData` below hangs first in essentially every such
        // scenario, so this is the same pre-existing orphaned-grandchild
        // exposure rather than a new one.
        //
        // `stdinWriteTask?.value` is `String??` (chaining's own optional
        // wrapping `.value`'s own `String?` return) - `await ... ?? nil`
        // relies on Swift's standard optional-chaining-plus-await flattening
        // to collapse that back to a plain `String?`. Do not "simplify" this
        // to `try? await stdinWriteTask?.value` or an explicit `flatMap` -
        // both change the flattening behavior.
        let out = await stdoutData
        let err = await stderrData
        let tDrained = Date()
        let didTimeOut = timedOutFlag.get()
        if didTimeOut || reason != .exit || exitCode != 0 {
            // `launchToContinuation`, not `launchToExit`: `tExit` is captured
            // after the termination continuation resumes, which needs a
            // cooperative-pool thread, so under a starved pool this measures
            // launch-to-continuation-resumed, not the child's own runtime.
            // Misread as "git is slow" within minutes of commissioning
            // (2026-09-20 Flaky Suite Repair, Amendment 2 section 1.3) -
            // renamed rather than left to a comment, because a comment only
            // corrects the reader who reads it.
            //
            // Kept permanently past that slice (Amendment 2 section A-9):
            // this timing split is the only way to tell "git was slow" from
            // "we were starved", a distinction that will be needed again.
            // `.notice`, no stderr write, no `error:` prefix - those were
            // build-runner-filter scaffolding and are gone with the rest of
            // that slice's instrumentation.
            if invocation.diagnostics == .standard {
                Log.git.notice("ProcessRunner: \(invocation.executableURL.lastPathComponent, privacy: .public) exit=\(exitCode, privacy: .public) reason=\(reason == .exit ? "exit" : "uncaughtSignal", privacy: .public) timedOut=\(didTimeOut, privacy: .public) launchToContinuation=\(tExit.timeIntervalSince(tLaunch), privacy: .public)s exitToDrained=\(tDrained.timeIntervalSince(tExit), privacy: .public)s stderr=\(String(decoding: err.prefix(200), as: UTF8.self), privacy: .public)")
            }
        }
        return Result(
            exitCode: exitCode,
            terminationReason: reason,
            standardOutput: out,
            standardError: err,
            timedOut: didTimeOut,
            standardInputError: await stdinWriteTask?.value ?? nil
        )
    }

    /// A local constant, NOT `JobRunStore.maxLogStreamBytes` (the sibling's
    /// source of this number) - that type does not exist in this app. 1 MiB
    /// is generous for a `git rev-parse`/`symbolic-ref` probe's output, which
    /// is normally a single short line.
    private static let maxCapturedOutputBytes = 1 << 20
    private static let readChunkSize = 65_536

    /// The marker appended when output was cut, and the content budget that
    /// reserves room for it.
    ///
    /// The marker's bytes are reserved **inside** `maxCapturedOutputBytes`
    /// rather than appended on top of it, so a truncated capture is exactly
    /// `maxCapturedOutputBytes` total.
    /// Internal, not private, so tests can derive the exact cut boundary
    /// from these rather than hardcoding a byte offset that silently stops
    /// testing what it claims the moment the marker's wording changes.
    static let truncationMarker = Data("\n\n[output truncated at \(maxCapturedOutputBytes) bytes]".utf8)
    static var contentByteBudget: Int { maxCapturedOutputBytes - truncationMarker.count }

    /// The marker `.tail` capture PREPENDS when the START of the stream was
    /// cut - the opposite end from `.head`'s `truncationMarker` above,
    /// which marks a cut END. Never appended past a budget the way
    /// `.head`'s is: for `.tail`, the omitted bytes are always the OLDEST
    /// ones, at the front, so the marker belongs at the front too.
    static let tailTruncationMarker = Data("[output truncated - showing only the most recent output]\n\n".utf8)

    /// Reads `pipe`'s output according to `captureMode`, then keeps reading
    /// (and discarding) until EOF instead of returning early - unconditional
    /// regardless of `captureMode`, only which bytes are RETAINED differs
    /// between the two cases below.
    ///
    /// Draining to EOF past the cap is mandatory, not an optimization: the
    /// write end is held open by the child process (and, per `run`'s own
    /// comment above, potentially by a grandchild that inherited it too).
    /// Stopping the read the moment the cap is hit would leave that pipe's
    /// buffer able to fill right back up on the next write, blocking the
    /// child on a full pipe with nothing left reading it.
    private static func readToEnd(_ pipe: Pipe, captureMode: CaptureMode, diagnostics: Diagnostics) async -> Data {
        await Task.detached {
            let handle = pipe.fileHandleForReading
            switch captureMode {
            case .head:
                var captured = Data()
                var truncated = false
                while true {
                    let chunk: Data?
                    do {
                        chunk = try handle.read(upToCount: readChunkSize)
                    } catch {
                        if diagnostics == .standard {
                            Log.git.warning("ProcessRunner: pipe read failed, stopping early: \(String(describing: error), privacy: .public)")
                        }
                        break
                    }
                    guard let chunk, !chunk.isEmpty else { break }
                    guard !truncated else { continue }
                    let remainingCapacity = contentByteBudget - captured.count
                    if chunk.count <= remainingCapacity {
                        captured.append(chunk)
                    } else {
                        if remainingCapacity > 0 { captured.append(chunk.prefix(remainingCapacity)) }
                        truncated = true
                    }
                }
                if truncated {
                    captured.append(truncationMarker)
                }
                return captured
            case .tail(let maxBytes):
                let marker = tailTruncationMarker
                let budget = max(0, maxBytes - marker.count)
                var ring = Data()
                var truncated = false
                while true {
                    let chunk: Data?
                    do {
                        chunk = try handle.read(upToCount: readChunkSize)
                    } catch {
                        if diagnostics == .standard {
                            Log.git.warning("ProcessRunner: pipe read failed, stopping early: \(String(describing: error), privacy: .public)")
                        }
                        break
                    }
                    guard let chunk, !chunk.isEmpty else { break }
                    ring.append(chunk)
                    if ring.count > budget {
                        truncated = true
                        ring.removeFirst(ring.count - budget)
                    }
                }
                return truncated ? marker + ring : ring
            }
        }.value
    }

    private final class TimedOutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() {
            lock.lock()
            defer { lock.unlock() }
            value = true
        }

        func get() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// SIGTERM now; SIGKILL after `gracePeriod` if the process is still
    /// alive. Signals the child's process group (see `setpgid` in `run`)
    /// so a wrapper's own subprocesses are reached too, falling back to the
    /// direct PID if the group signal finds nothing (e.g. `setpgid` lost its
    /// race with the child's `execve`, so the child never actually left the
    /// caller's own group - see the note there).
    private static func escalatedTerminate(_ process: Process, gracePeriod: TimeInterval) {
        guard process.isRunning else { return }
        signalProcessTree(process.processIdentifier, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + gracePeriod) {
            if process.isRunning {
                signalProcessTree(process.processIdentifier, SIGKILL)
            }
        }
    }

    /// Primary call is `killpg`, matching CLAUDE.md's "killpg, never kill"
    /// rule. The fallback is a DIRECT, bare `kill(pid, signal)` - the ONE
    /// SANCTIONED bare `kill(` in this codebase - and it must stay that way:
    /// `run(_:)`'s `setpgid(child, child)` is best-effort and races the
    /// child's own `execve`. When `setpgid` loses that race, the child never
    /// leaves Flightdeck's own process group, so no process group with id ==
    /// `pid` exists and `killpg(pid, ...)` deterministically fails with
    /// ESRCH; re-issuing the identical `killpg` cannot help; only a direct
    /// `kill(pid, ...)` reaches a child still sitting in Flightdeck's group.
    /// Concrete failure this fixes: `GitBranchProbe` probes a repo with a
    /// wedged network remote, `setpgid` loses its race, the timeout fires,
    /// and without this fallback the child is never signalled and
    /// `run(_:)` never resumes (it awaits `terminationHandler`), hanging
    /// `refreshBranches()` with an orphaned `git` for the app's lifetime.
    ///
    /// Do NOT write this as `killpg(getpgid(pid), signal)` - that resolves
    /// to Flightdeck's OWN process group in exactly the failure case this
    /// exists for, and would signal this app's own process instead of the
    /// stuck child.
    ///
    /// This is a DIFFERENT situation from the PTY path
    /// (`SwiftTermChildProcessPort.signalProcessGroup`), where a bare `kill`
    /// is always wrong: `forkpty` guarantees the child is a session leader
    /// in its own process group, so there is no analogous race there and no
    /// exemption is needed. CLAUDE.md's grep-based review rule accounts for
    /// this single named exception; do not "fix" it by rewriting it to
    /// `killpg` again, and do not add a second bare, NON-ZERO-signal
    /// `kill(` elsewhere on the strength of this precedent.
    ///
    /// **Corrected at the P3 review (F9): this rule is about SIGNALLING
    /// `kill(`, not every `kill(`.** `HookConfigWriter.sweepDeadProcesses()`
    /// calls `kill(pid, 0)` - signal 0 delivers nothing; it only reads
    /// `errno` after a `-1` return to answer "is this pid alive" - which is
    /// a LIVENESS PROBE, a different category from a signalling call
    /// entirely, and does not fall under this fallback's "one sanctioned
    /// bare `kill(`" accounting at all. `killpg(pid, 0)` would be the wrong
    /// tool for that probe regardless (a probe asks about one PID, not a
    /// process group), so this is not a second instance of the exemption
    /// above; it is a different, ungated category with its own guard
    /// (`pid > 0`) against being misread as "alive" for `kill(0, 0)`/
    /// `kill(-1, 0)`.
    private static func signalProcessTree(_ pid: pid_t, _ signal: Int32) {
        if killpg(pid, signal) != 0 {
            kill(pid, signal)
        }
    }
}
