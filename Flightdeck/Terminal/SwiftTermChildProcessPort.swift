import Foundation
import Darwin
import os
import SwiftTerm

/// The sole production conformer of `ChildProcessPort`, wrapping SwiftTerm's
/// `LocalProcess`.
///
/// **Deliberately dumb.** This class does no branching beyond the four
/// `ChildStartOutcome` cases, holds no state beyond the generation counter
/// and the retention map below, and makes no lifecycle policy decisions -
/// `PaneSession` owns the state machine, this type only reports outcomes.
/// A fake `ChildProcessPort` at this seam proves the state machine; it
/// proves nothing about SwiftTerm itself, and keeping this type free of
/// logic is what keeps that boundary honest.
@MainActor final class SwiftTermChildProcessPort: ChildProcessPort, LocalProcessDelegate {
    weak var delegate: (any ChildProcessPortDelegate)?

    /// Every `LocalProcess` instance this port has spawned, keyed by the
    /// generation it was assigned, retained until its termination has been
    /// delivered. **Must not be violated**: `LocalProcess.deinit` cancels
    /// its exit-monitor `DispatchSourceProcess` and closes its `DispatchIO`,
    /// so releasing an instance before `processTerminated` fires means
    /// `waitpid` never runs and the child zombies with no status ever
    /// delivered. Entries are removed only in `processTerminated(_:exitCode:)`
    /// below, or immediately on a `forkFailed` start (where no termination
    /// will ever arrive to remove them).
    private var processesByGeneration: [Int: LocalProcess] = [:]

    /// The generation currently considered "live" by this port - the one
    /// `isRunning` / `childFileDescriptor` / `processIdentifier` read from.
    /// `nil` when nothing has ever been started, or the last-started
    /// process has since terminated.
    private var liveGeneration: Int?

    private var nextGeneration = 1

    private var liveProcess: LocalProcess? {
        liveGeneration.flatMap { processesByGeneration[$0] }
    }

    var isRunning: Bool {
        liveProcess?.running ?? false
    }

    var childFileDescriptor: Int32 {
        liveProcess?.childfd ?? -1
    }

    var processIdentifier: pid_t {
        liveProcess?.shellPid ?? 0
    }

    var currentGeneration: Int {
        liveGeneration ?? 0
    }

    func start(_ request: ChildSpawnRequest) -> ChildStartOutcome {
        // The test suite hosts the real app (Xcode's `TEST_HOST` points at
        // `Flightdeck.app`), so a test run reaches this method through the
        // app's real launch path. This unconditional refusal is what stops
        // that from forking a real `claude` - `PaneSession.spawnPermitted`
        // alone is not sufficient, since it is just another value this port
        // could in principle ignore; the refusal has to live here.
        guard !AppRuntimeConfig.isRunningUnderTestHost else {
            return .refusedUnderTestHost
        }

        if isRunning {
            return .alreadyRunning
        }

        let generation = nextGeneration
        nextGeneration += 1

        // A fresh `LocalProcess` per spawn, never reused across attempts.
        // `childStopped()` clears `running` but does NOT reset `childfd` -
        // only `terminate()` does - so after a natural exit `childfd` would
        // hold a stale, already-closed descriptor on a reused instance. A
        // fresh instance also keeps generation stamping honest: one
        // `LocalProcess` maps 1:1 to one spawn attempt.
        let process = LocalProcess(delegate: self)
        processesByGeneration[generation] = process

        process.startProcess(
            executable: request.executablePath,
            args: request.arguments,
            environment: request.environment,
            execName: nil,
            currentDirectory: request.workingDirectory
        )

        // `PseudoTerminalHelpers.fork` returns nil on a `forkpty` failure,
        // and `startProcessWithForkpty` then falls through silently:
        // `running` stays false, `childfd` stays -1, and no exit monitor is
        // installed, so `processTerminated` can never fire for this
        // instance. Confirm the fork actually happened before claiming
        // success and before any ioctl against a possibly-invalid fd.
        guard process.running, process.childfd >= 0 else {
            // No termination will ever arrive for this instance - release
            // it here rather than leaving it in the retention map forever.
            processesByGeneration.removeValue(forKey: generation)
            Log.pty.error("SwiftTermChildProcessPort: forkpty failed for \(request.executablePath, privacy: .public)")
            return .forkFailed
        }

        // Second SIGPIPE instrument, alongside the process-wide `SignalPolicy`
        // install: a per-file-description defence on this specific fd,
        // matching the pattern CLAUDE.md records for `ProcessRunner`'s
        // stdin write and swift-nio's own Darwin behavior.
        _ = fcntl(process.childfd, F_SETNOSIGPIPE, 1)

        liveGeneration = generation
        Log.pty.info("SwiftTermChildProcessPort: spawned generation \(generation, privacy: .public) pid \(process.shellPid, privacy: .public)")
        return .started(generation: generation, pid: process.shellPid, childFileDescriptor: process.childfd)
    }

    func send(data: ArraySlice<UInt8>) {
        // Same gate as `setWindowSize` below, deliberately: invariant 4 is
        // "ioctl OR WRITE" against a live child. `LocalProcess.send`'s own
        // internal `guard running` happens to catch the not-running case
        // today, but leaning on a third-party guard is exactly what the
        // invariant forbids - this type must not depend on `LocalProcess`
        // failing safely on our behalf.
        guard let process = liveProcess, process.running, process.childfd >= 0 else { return }
        process.send(data: data)
    }

    @discardableResult
    func setWindowSize(_ size: winsize) -> Int32 {
        guard let process = liveProcess, process.running, process.childfd >= 0 else {
            return -1
        }
        var mutableSize = size
        return PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &mutableSize)
    }

    /// Signals the child's process GROUP, never the child alone. `forkpty`
    /// makes the child a session leader, so its pgid equals its pid and
    /// everything it spawns (`git`, `node`, a build) shares that group - a
    /// bare `kill` reaches `claude` alone and orphans the rest. NEVER `kill`
    /// here.
    ///
    /// KNOWN, ACCEPTED, PERMANENT test gap: `killpg` vs `kill` is
    /// structurally untestable at the `ChildProcessPort` seam.
    /// `FakeChildProcessPort.signalProcessGroup` records only which signal
    /// number was requested, so silently rewriting the line below as
    /// `kill(pid, signal)` would leave every test in this suite green.
    /// Wrapping `killpg` itself behind another seam only moves the untested
    /// line one level down; it does not close the gap. This is a case a
    /// human or a `grep 'kill('` has to catch, not a test - see CLAUDE.md's
    /// cross-cutting rule: every `kill(` in the tree must be `killpg`,
    /// EXCEPT the one sanctioned bare `kill(pid, ...)` fallback at
    /// `ProcessRunner.signalProcessTree` (a different situation - see that
    /// method's own doc comment for why the PTY path here gets no such
    /// exemption).
    @discardableResult
    func signalProcessGroup(_ signal: Int32) -> Int32 {
        let pid = processIdentifier
        guard pid > 0 else { return -1 }
        let result = killpg(pid, signal)
        if result != 0 {
            Log.pty.error("SwiftTermChildProcessPort: killpg(\(pid, privacy: .public), \(signal, privacy: .public)) failed, errno=\(errno, privacy: .public)")
        } else {
            Log.pty.info("SwiftTermChildProcessPort: killpg(\(pid, privacy: .public), \(signal, privacy: .public))")
        }
        return result
    }

    /// The ONE sanctioned call site for `LocalProcess.terminate()` in this
    /// app. Anywhere else, `terminate()` cancels the exit-monitor source
    /// before `processTerminated` can fire, so `waitpid` never runs and the
    /// child zombies with a permanently stale status - every other call
    /// site must go through `signalProcessGroup` instead, and let the
    /// monitor deliver the termination naturally so it can be reaped.
    /// Application quit is the one place `terminate()` is fine: the process
    /// is exiting anyway, so a zombie is moot, and no later code will ever
    /// need `processTerminated` to fire for this instance again.
    func terminateForApplicationQuit() {
        let pid = processIdentifier
        if pid > 0 {
            killpg(pid, SIGTERM)
        }
        liveProcess?.terminate()
    }

    // MARK: - LocalProcessDelegate

    // `nonisolated`, hopping via `MainActor.assumeIsolated`: `LocalProcess`
    // defaults its callback `dispatchQueue` to `DispatchQueue.main` (this
    // port never passes one - see CLAUDE.md's backpressure note), so these
    // are already running on the main thread when SwiftTerm invokes them;
    // the isolation assertion below is legitimate rather than a workaround.

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated {
            guard let generation = self.processesByGeneration.first(where: { $0.value === source })?.key else {
                Log.pty.error("SwiftTermChildProcessPort: processTerminated for an untracked LocalProcess instance")
                return
            }
            self.processesByGeneration.removeValue(forKey: generation)
            if self.liveGeneration == generation {
                self.liveGeneration = nil
            }
            self.delegate?.childProcessPort(self, didTerminateGeneration: generation, rawWaitStatus: exitCode)
        }
    }

    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated {
            self.delegate?.childProcessPort(self, didReceive: slice)
        }
    }

    nonisolated func getWindowSize() -> winsize {
        MainActor.assumeIsolated {
            self.delegate?.childProcessPortWindowSize(self) ?? winsize()
        }
    }

    // MARK: - Test-support accessors

    /// Internal, for tests: the generation number the next successful spawn
    /// would be assigned. Exists so `SwiftTermChildProcessPortTests` can
    /// prove the test-host guard in `start(_:)` runs before `nextGeneration`
    /// is ever consumed, not merely that `start(_:)` eventually returns
    /// `.refusedUnderTestHost` - see that test's doc comment for why
    /// `outcome`/`isRunning`/`processIdentifier` alone cannot discriminate a
    /// guard reordered to run after the fork.
    var nextGenerationForTesting: Int {
        nextGeneration
    }
}
