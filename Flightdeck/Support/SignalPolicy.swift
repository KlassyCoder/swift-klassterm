import Foundation
import os

/// Process-wide SIGPIPE policy for this app.
///
/// The bug this exists to fix: `ProcessRunner.run(_:)` writes
/// `invocation.standardInput` to a child's stdin pipe from a detached task.
/// If the child has already exited (or been killed, e.g. by
/// `escalatedTerminate`), that write raises SIGPIPE - whose *default*
/// disposition **terminates the process**, before `write()` can even return
/// EPIPE. A stale comment in `ProcessRunner` used to claim that
/// `FileHandle.write(contentsOf:)` makes a broken pipe "a catchable Swift
/// error rather than an uncatchable exception" - true of Objective-C
/// exceptions, irrelevant to a Unix signal. `write(contentsOf:)` still
/// throws on EPIPE, but only if the process survives long enough to see
/// EPIPE at all, which the default SIGPIPE disposition prevents. Observed in
/// practice as `xcodebuild test` runs failing with hundreds of tests all
/// reporting the single message "Test crashed with signal pipe" (436 tests
/// in one run, 480 in another), interleaved with clean runs - intermittent
/// and load-sensitive, exactly what a timing-dependent write-after-exit race
/// looks like.
///
/// Two independent instruments close this, per the project's decision:
/// process-wide `signal(SIGPIPE, SIG_IGN)` (this type), plus
/// `F_SETNOSIGPIPE` on the specific stdin write file descriptor in
/// `ProcessRunner` (a per-file-description defence, matching swift-nio's own
/// Darwin behavior - NIO's global `signal(SIGPIPE, SIG_IGN)` install is
/// `#if os(Linux) || os(Android) || os(OpenBSD)` only, so it does nothing on
/// Darwin and can't be relied on here).
///
/// **Measured child-inheritance fact (not assumed):** a throwaway harness
/// outside this repo, verified two independent ways (a spawned `perl -e
/// 'print $SIG{PIPE}'` reading its own inherited disposition, and a compiled
/// C helper reading `sigaction(SIGPIPE, ...)` directly), confirmed that
/// **`Foundation.Process` resets SIGPIPE to `SIG_DFL` for every spawned
/// child on this platform, regardless of the parent's own disposition** -
/// the opposite of "children inherit the ignored disposition." This is
/// actually the more conservative outcome: `claude`/`git`/user shell
/// commands spawned by `ProcessRunner` keep the normal Unix SIGPIPE
/// behavior for their own broken-pipe writes (e.g. piping their own stdout
/// into a closed reader), unaffected by this app's process-wide install.
/// What `SIG_IGN` here actually protects is narrower and correct: *this
/// app's own* writes (the stdin-write `Task.detached` in `ProcessRunner`)
/// never raise SIGPIPE against this process, bounded by `ProcessRunner`'s
/// existing timeout/kill-grace-period escalation rather than by a signal
/// terminating the whole app.
///
/// `nonisolated enum`, load-bearing rather than style: this project sets
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, which would otherwise pull a
/// plain enum onto the main actor - builds clean under Debug's per-file
/// compilation and fails only under Release's whole-module pass (the same
/// trap already hit on `ProcessRunner`/`Log`). `ProcessRunner` itself is
/// `nonisolated` and calls this from a detached background task, so this
/// type must be reachable without hopping to the main actor.
///
/// Adapted from an earlier implementation with a local logging category.
nonisolated enum SignalPolicy {

    /// Which call site first installed the process-wide SIGPIPE policy -
    /// recorded for `installSource`, purely diagnostic (which of the two
    /// documented call sites - `AppDelegate` at launch, or `ProcessRunner`
    /// as an ordering-independent fallback - actually ran first).
    enum InstallSource: Sendable {
        case appLaunch
        case processRunner
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var source: InstallSource?

    /// Installs `signal(SIGPIPE, SIG_IGN)` process-wide, once. Safe to call
    /// from multiple sites (`AppDelegate.applicationDidFinishLaunching` and
    /// `ProcessRunner.run(_:)` both call this) and from concurrent tasks -
    /// `NSLock`-guarded, first caller wins, everyone else is a no-op.
    ///
    /// Deliberately a **plain synchronous function**, not `async`: an async
    /// version would need to acquire `lock` from an asynchronous context,
    /// which `NSLock` documents as unsafe (it is not reentrant-safe across a
    /// suspension point, and holding it across an `await` risks priority
    /// inversion). Calling this synchronous helper from either a synchronous
    /// site (`AppDelegate`) or an asynchronous one (`ProcessRunner.run`,
    /// itself `async`) is the sanctioned shape - the lock is only ever held
    /// for the duration of this one non-suspending function call.
    static func install(source installSource: InstallSource) {
        lock.lock()
        defer { lock.unlock() }
        guard source == nil else { return }
        signal(SIGPIPE, SIG_IGN)
        source = installSource
        Log.pty.info("SignalPolicy: installed SIGPIPE ignore (source: \(String(describing: installSource), privacy: .public))")
    }

    /// Which source installed the policy, or `nil` if `install` has never
    /// been called in this process. Lock-guarded read, for tests.
    static var installSource: InstallSource? {
        lock.lock()
        defer { lock.unlock() }
        return source
    }

    /// Reads the **live** SIGPIPE disposition back via `sigaction`, rather
    /// than trusting a stored flag - this is what lets a test prove the
    /// `signal()` syscall actually took effect, not just that `install` was
    /// called.
    ///
    /// `sa_handler` is a C function pointer (`(@convention(c) (Int32) ->
    /// Void)?`), which does not conform to `Equatable` in Swift - comparing
    /// it against `SIG_IGN` requires bit-casting both sides to `Int` first
    /// (verified directly against a throwaway harness; a plain `==` fails to
    /// compile with "type '... -> ()' cannot conform to 'Equatable'").
    static var isSIGPIPEIgnored: Bool {
        var current = sigaction()
        sigaction(SIGPIPE, nil, &current)
        let handler = current.__sigaction_u.__sa_handler
        return unsafeBitCast(handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
    }
}
