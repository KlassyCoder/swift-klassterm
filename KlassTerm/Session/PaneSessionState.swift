import Foundation

/// What a `terminating` state is trying to accomplish - carried through so a
/// second `close()`/`restart()` call while already terminating can replace
/// the intent in place rather than losing track of which one is wanted (see
/// the lifecycle table's transition 19).
enum TerminationIntent: Equatable {
    case close
    case restart
    /// Workstream Close slice C (Amendment 1 section 2.1): terminate the
    /// child and land `.dormant`, keeping the row and the session id - the
    /// `.restart` shape with no respawn and no `markClosed()`.
    case stop
}

/// `PaneSession`'s lifecycle. See the P1 plan's section 2 for the full
/// transition table; this type is just the state shape, the transitions
/// live in `PaneSession` itself.
///
/// Every "bad" state below has a named clearer, so nothing here is a dead
/// end except `closed`:
/// - `preflightFailed`, `exited`, `ioError` are cleared by `restart()`.
/// - `terminating` is cleared by the termination delivery, or escalated (not
///   cleared) by the watchdog.
/// - `awaitingGeometry` is cleared by `containerDidLayout(size:)` or the
///   geometry backstop.
/// - `closed` is terminal by design: a pane that has been explicitly closed
///   stays closed, and `attach()`/`restart()` against it are refused and
///   logged (transition 21).
/// - P2: `dormant` is cleared by `resume()`. `resumeFailed` is cleared by
///   either `resume()` (try the same id again) or `startFreshSession()`
///   (mint a new one) - see `PaneSession`'s own doc comment on those two
///   methods for the D3 two-phase-restore reasoning.
///
/// **One test-host-only exception to "every bad state has a clearer":**
/// when `spawnPermitted == false` (the real test host, per
/// `PaneWorkspace.spawnPermitted`), `attemptSpawn()` sets
/// `state = .awaitingGeometry` and returns without
/// arming anything. Both production callers of `attemptSpawn()`
/// (`containerDidLayout(size:)` and the geometry backstop) have already
/// cancelled and nilled `geometryBackstop` by the time that branch runs, and
/// `restart()` from `.awaitingGeometry` is deliberately a no-op (see
/// `restart()`'s comment), so the only clearer left is another non-zero
/// layout pass - which the test host never delivers. This is a dead end
/// only under the test host, never in production (a real app run always has
/// `spawnPermitted == true`).
enum PaneSessionState: Equatable {
    case idle
    case awaitingGeometry
    case running
    case terminating(intent: TerminationIntent)
    /// The raw `waitpid` status, not an exit code - see `WaitStatus`'s
    /// header comment for why the distinction matters and why this must
    /// always be rendered through `WaitStatus.describe`, never printed raw.
    case exited(rawWaitStatus: Int32)
    /// `exitCode == nil` from `LocalProcessDelegate.processTerminated`: an
    /// IO error, not a clean exit with status 0. Kept as its own case
    /// rather than folded into `.exited` for exactly that reason.
    case ioError
    case preflightFailed(reason: String)
    case closed
    /// P2 design decision D3 (two-phase restore): a pane restored from the
    /// database materializes here, with NO child process - `attach(to:)`
    /// and `applyGeometry(size:)` must NOT spawn from this state (unlike
    /// `.idle`/`.awaitingGeometry`, both of which DO spawn on first
    /// geometry). Only an explicit `resume()` - "Resume Workstream" or a
    /// per-row "Resume" - leaves this state. Never reachable except at
    /// restore: a pane opened fresh during this run goes straight through
    /// `.idle`/`.awaitingGeometry` as before.
    case dormant
    /// A `.resume` launch-plan generation (§D3) whose child exited non-zero
    /// within `PaneSession.resumeFailureWindow` of its own spawn - the
    /// persisted `claudeSessionId` no longer resolves to a real transcript
    /// (a deleted/moved `~/.claude` directory, a hand-edited transcript,
    /// or - the still-open compaction question, P2 plan §0.2 - a session id
    /// `/compact` invalidated). `rawWaitStatus` is carried through for the
    /// same `WaitStatus.describe` rendering every other exit state uses.
    /// Cleared by `resume()` (try the same id again - a transient failure,
    /// e.g. `~/.claude` was on a not-yet-mounted volume, can genuinely
    /// succeed on a second attempt) or `startFreshSession()` (mint and
    /// persist a NEW id, then spawn with `--session-id`). NEVER cleared
    /// automatically - see `PaneSession.handleTermination`'s own comment on
    /// why an automatic fallback to a fresh session is exactly the
    /// unverifiable-success failure this state exists to avoid.
    case resumeFailed(sessionID: UUID, rawWaitStatus: Int32?)

    /// Short, human-readable status-line text. Decodes through
    /// `WaitStatus.describe` rather than showing the raw wait status.
    var displayText: String {
        switch self {
        case .idle:
            return "Idle"
        case .awaitingGeometry:
            return "Waiting for layout…"
        case .running:
            return "Running"
        case .terminating(let intent):
            switch intent {
            case .close: return "Closing…"
            case .restart: return "Restarting…"
            case .stop: return "Stopping…"
            }
        case .exited(let rawWaitStatus):
            return "Exited (\(WaitStatus.describe(rawWaitStatus)))"
        case .ioError:
            return "Exited (IO error - no wait status; see log)"
        case .preflightFailed(let reason):
            return "Pre-flight failed: \(reason)"
        case .closed:
            return "Closed"
        case .dormant:
            return "Not resumed"
        case .resumeFailed:
            return "Conversation not found"
        }
    }
}
