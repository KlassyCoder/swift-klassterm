import Foundation
import Darwin

/// Everything needed to spawn one child process attempt. `Sendable` so it
/// can be built off-main and handed to the (main-actor) port without a hop.
struct ChildSpawnRequest: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]
    /// `["KEY=value", ...]`, from `ChildEnvironment.make`.
    let environment: [String]
    let workingDirectory: String
    /// Advisory only: the port still asks the delegate for the live window
    /// size at fork time via `ChildProcessPortDelegate.childProcessPortWindowSize(_:)`,
    /// which is what `LocalProcess.startProcess` actually forks with.
    let initialWindowSize: winsize

    /// Manual conformance: `winsize` is a plain Darwin C struct with no
    /// synthesized `Equatable`, so the compiler cannot derive this for a
    /// type that embeds one.
    static func == (lhs: ChildSpawnRequest, rhs: ChildSpawnRequest) -> Bool {
        lhs.executablePath == rhs.executablePath
            && lhs.arguments == rhs.arguments
            && lhs.environment == rhs.environment
            && lhs.workingDirectory == rhs.workingDirectory
            && lhs.initialWindowSize.ws_row == rhs.initialWindowSize.ws_row
            && lhs.initialWindowSize.ws_col == rhs.initialWindowSize.ws_col
            && lhs.initialWindowSize.ws_xpixel == rhs.initialWindowSize.ws_xpixel
            && lhs.initialWindowSize.ws_ypixel == rhs.initialWindowSize.ws_ypixel
    }
}

/// The outcome of one `ChildProcessPort.start(_:)` call. Carries the
/// generation the port assigned to a successful spawn - see
/// `PaneSession`'s state machine, transition 9: `generation` advances only
/// here, never anywhere else.
enum ChildStartOutcome: Equatable {
    case started(generation: Int, pid: pid_t, childFileDescriptor: Int32)
    /// `start` is a silent no-op over a live child - see invariant 1. No
    /// state should be written on this branch.
    case alreadyRunning
    /// The fork itself failed (`PseudoTerminalHelpers.fork` returned nil, or
    /// `startProcess` returned without `running` and a valid `childfd`).
    /// See invariant 2.
    case forkFailed
    /// The test host guard refused to fork a real child. See invariant 9.
    case refusedUnderTestHost
}

/// Callbacks a `ChildProcessPort` delivers to whatever owns it. `PaneSession`
/// is the only conformer in the app; `weak` on every implementation's
/// `delegate` property, so the session -> port -> weak session graph has no
/// retain cycle.
@MainActor protocol ChildProcessPortDelegate: AnyObject {
    func childProcessPort(_ port: any ChildProcessPort, didReceive slice: ArraySlice<UInt8>)
    func childProcessPort(
        _ port: any ChildProcessPort,
        didTerminateGeneration generation: Int,
        rawWaitStatus: Int32?
    )
    func childProcessPortWindowSize(_ port: any ChildProcessPort) -> winsize
}

/// The seam between `PaneSession` and the real process host. `SwiftTermChildProcessPort`
/// is the only production conformer, wrapping `LocalProcess`; tests drive the
/// state machine through a fake conformer instead, so `FlightdeckTests`
/// never needs `import SwiftTerm` (that module is linked to the app target
/// only - see the P1 plan's section 1.1).
@MainActor protocol ChildProcessPort: AnyObject {
    var delegate: (any ChildProcessPortDelegate)? { get set }
    var isRunning: Bool { get }
    /// `-1` when there is no child (never started, or exited and not yet
    /// replaced by a fresh spawn).
    var childFileDescriptor: Int32 { get }
    /// `0` when there is no child.
    var processIdentifier: pid_t { get }
    var currentGeneration: Int { get }

    func start(_ request: ChildSpawnRequest) -> ChildStartOutcome
    func send(data: ArraySlice<UInt8>)
    /// Takes `winsize` by value, not `inout`, so a fake can record the exact
    /// size it was asked to apply without aliasing the caller's storage.
    @discardableResult func setWindowSize(_ size: winsize) -> Int32
    /// Signals the child's process GROUP, never the child alone - `claude`
    /// is a session leader (forkpty) and everything it spawns shares its
    /// pgid, so a bare `kill` orphans them. See CLAUDE.md's "killpg, never
    /// kill" rule.
    @discardableResult func signalProcessGroup(_ signal: Int32) -> Int32
    /// The one path that may call the underlying `LocalProcess.terminate()`.
    /// See `SwiftTermChildProcessPort`'s implementation for why every other
    /// call site is forbidden from doing so.
    func terminateForApplicationQuit()
}
