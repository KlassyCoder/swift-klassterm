import Foundation

/// Decodes a raw `waitpid` status - the value `LocalProcessDelegate.processTerminated`
/// hands through as `exitCode`, unmodified.
///
/// **The input is a raw wait status, not an exit code, and must never be
/// printed raw.** `LocalProcess.processTerminated()` calls `waitpid(shellPid,
/// &n, WNOHANG)` and passes `n` straight through (`LocalProcess.swift:365-371`
/// in the SwiftTerm v1.20.0 checkout). Two consequences that make the raw
/// integer actively misleading on its own:
///
/// - An `execve` failure inside the forked child surfaces as `32512`, which
///   decodes under this bit layout to "exited normally, status 127" - the
///   conventional shell "command not found" code, but arrived at by a
///   completely different path than a shell choosing to report 127 itself.
/// - `WNOHANG` means a child that is not yet reapable at the instant the
///   exit-source callback fires yields `waitpid` status `0`, which decodes
///   to "exited normally, status 0" - indistinguishable from a genuine clean
///   exit. See `PaneSessionState`'s handling of transition 15 (a status-0
///   exit arriving right after this app signalled the process group is the
///   suspicious case, not the decoder's problem to solve).
///
/// `nonisolated enum`: this is pure decoding with no state, and must be
/// reachable from both the main-actor `PaneSession` and any off-main log
/// call without a hop.
nonisolated enum WaitStatus {
    /// The two shapes a raw `waitpid` status decodes to. Reimplemented here
    /// because the standard `WIFEXITED`/`WEXITSTATUS`/`WIFSIGNALED`/
    /// `WTERMSIG` C macros are not callable from Swift.
    enum Outcome: Equatable {
        case exited(code: Int32)
        case signalled(signal: Int32)
    }

    /// Decodes `raw` using the POSIX wait-status bit layout: the low 7 bits
    /// carry the terminating signal (0 means "exited normally, not
    /// signalled"), and when that field is 0 the next 8 bits carry the exit
    /// code.
    static func outcome(_ raw: Int32) -> Outcome {
        let signalPart = raw & 0x7f
        if signalPart == 0 {
            let exitCode = (raw >> 8) & 0xff
            return .exited(code: exitCode)
        } else {
            return .signalled(signal: signalPart)
        }
    }

    /// A human-readable rendering of `raw`, labelled as a wait status rather
    /// than as an exit code - the status line and every log call that shows
    /// this value must use this, never the bare `Int32`.
    static func describe(_ raw: Int32) -> String {
        switch outcome(raw) {
        case .exited(let code):
            return "exited normally, status \(code)"
        case .signalled(let signal):
            return "terminated by signal \(signal)"
        }
    }
}
