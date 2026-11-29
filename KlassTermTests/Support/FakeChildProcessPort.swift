import Darwin
import Foundation
@testable import KlassTerm

/// A scripted `ChildProcessPort` used to drive `PaneSession`'s lifecycle
/// state machine without a real PTY or `LocalProcess`. Per the P1 plan's
/// section 3 (and CLAUDE.md's mechanical constraint), no test file may
/// `import SwiftTerm`, so this fake - and every test that uses it - proves
/// the state machine's wiring against the `ChildProcessPort` protocol
/// seam. It proves nothing about `SwiftTermChildProcessPort` itself; that
/// class is deliberately kept "dumb" (see its header comment) so this gap
/// is as small as it can be.
///
/// `@MainActor`, matching `ChildProcessPort`'s own isolation requirement -
/// `KlassTermTests` does not carry the app target's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default, so this must be
/// explicit.
@MainActor
final class FakeChildProcessPort: ChildProcessPort {
    /// `weak`, matching every production conformer's `delegate` property
    /// (see `ChildProcessPort`'s protocol doc comment) - callers must keep
    /// their own strong reference to the `PaneSession` under test.
    weak var delegate: (any ChildProcessPortDelegate)?

    /// Settable, not `private(set)`: per the P1 plan's section 3, a test
    /// drives the winsize gate (`port.isRunning && port.childFileDescriptor
    /// >= 0`) directly through these three, independent of `start(_:)` -
    /// e.g. simulating the real port's documented "`childStopped()` clears
    /// `running` but not `childfd`" hazard without a full termination cycle.
    var isRunning: Bool = false
    var childFileDescriptor: Int32 = -1
    var processIdentifier: pid_t = 0
    private(set) var currentGeneration: Int = 0

    /// Consumed in order by `start(_:)`. Left empty, `start(_:)` falls back
    /// to a `.started` outcome with an auto-incrementing generation/pid/fd -
    /// the common case (a test that only cares about reaching `.running`
    /// does not need to script every spawn).
    var startOutcomes: [ChildStartOutcome] = []

    private(set) var startedRequests: [ChildSpawnRequest] = []
    private(set) var signals: [(signal: Int32, generation: Int)] = []
    private(set) var sentData: [[UInt8]] = []
    private(set) var windowSizes: [winsize] = []
    private(set) var terminateForQuitCount = 0

    private var autoGeneration = 0

    // MARK: - ChildProcessPort

    func start(_ request: ChildSpawnRequest) -> ChildStartOutcome {
        startedRequests.append(request)

        let outcome: ChildStartOutcome
        if startOutcomes.isEmpty {
            autoGeneration += 1
            outcome = .started(
                generation: autoGeneration,
                pid: pid_t(10_000 + autoGeneration),
                childFileDescriptor: Int32(100 + autoGeneration)
            )
        } else {
            outcome = startOutcomes.removeFirst()
        }

        if case .started(let generation, let pid, let childFileDescriptor) = outcome {
            isRunning = true
            self.childFileDescriptor = childFileDescriptor
            processIdentifier = pid
            currentGeneration = generation
        }

        return outcome
    }

    func send(data: ArraySlice<UInt8>) {
        sentData.append(Array(data))
    }

    /// The result `setWindowSize(_:)` returns on the NEXT call, settable so
    /// a test can simulate a failed ioctl. `0` (success) by default.
    var windowSizeResult: Int32 = 0

    @discardableResult
    func setWindowSize(_ size: winsize) -> Int32 {
        windowSizes.append(size)
        return windowSizeResult
    }

    /// When non-`nil`, `signalProcessGroup(_:)` for `SIGTERM` schedules
    /// `isRunning = false` after this delay - a COOPERATIVE-child variant
    /// of this fake, as opposed to the default SIGTERM-ignoring behavior
    /// below. `nil` by default so every existing test's SIGTERM-ignorer
    /// assumption (including `PaneSessionLifecycleTests`'s watchdog/SIGKILL
    /// tests) is unaffected.
    ///
    /// This exists because a fake that never clears `isRunning` makes two
    /// production edits silently unreachable from any test: deleting
    /// `PaneWorkspace.terminateAllForApplicationQuit()`'s entire bounded
    /// drain loop, and deleting `escalateApplicationQuitTermination()`'s
    /// `guard port.isRunning else { return }`. Both only matter for a
    /// session whose `port.isRunning` can actually BECOME `false` between
    /// phase 1 (SIGTERM) and phase 2 (SIGKILL) - with the default
    /// always-still-running fake, `isRunning` is `true` at every point
    /// either edit could change, so removing either one changes nothing
    /// observable. See `PaneWorkspaceTests`'s quit-sweep discriminator test
    /// for the one caller.
    var terminatesAfterSignal: TimeInterval?
    var onSignal: ((Int32) -> Void)?

    /// Records `(signal, generation)`. By default DELIBERATELY does not
    /// flip `isRunning` to false - this is what makes the fake act as a
    /// SIGTERM-ignorer, so a test can arm `PaneSession`'s termination
    /// watchdog and then call `escalateIfStillTerminating(generation:)`
    /// directly to assert a SIGKILL follows, without a real process or a
    /// real sleep. `terminatesAfterSignal` above opts a specific instance
    /// out of that default.
    ///
    /// **A plain `Timer` added to `.default` mode, NOT a Swift Concurrency
    /// `Task.sleep`.** A `Task.sleep`-based version was tried first and
    /// empirically did NOT fire during
    /// `PaneWorkspace.terminateAllForApplicationQuit()`'s bounded drain
    /// under the unit-test host (the drain's `RunLoop.current.run(mode:
    /// .default, before:)` calls returned without ever giving the
    /// `MainActor`-hopping `Task` a turn, so `isRunning` was still `true`
    /// when phase 2 checked it) - this app's unit test target hosts inside
    /// the real `KlassTerm.app` but, unlike a genuine GUI run, never calls
    /// `NSApp.run()`, so whatever normally bridges GCD's main queue into
    /// arbitrary `RunLoop` modes is not guaranteed to be wired up. A `Timer`
    /// explicitly added to the SAME `.default` mode the drain pumps has no
    /// such dependency - `Timer`/`RunLoop` are the same underlying
    /// mechanism, not two things needing a bridge - and was confirmed to
    /// fire reliably in this host.
    @discardableResult
    func signalProcessGroup(_ signal: Int32) -> Int32 {
        signals.append((signal: signal, generation: currentGeneration))
        onSignal?(signal)
        if signal == SIGTERM, let terminatesAfterSignal {
            let timer = Timer(timeInterval: terminatesAfterSignal, repeats: false) { [weak self] _ in
                // The closure runs on whichever run loop/mode the timer was
                // added to below - `RunLoop.main`/`.default`, i.e. the main
                // thread - so this is genuinely main-actor-isolated despite
                // `Timer`'s callback type not being annotated as such. Same
                // shape as `PaneWorkspace.bootstrap()`'s `didBecomeActive`
                // observer, which makes the identical argument for
                // `queue: .main`.
                MainActor.assumeIsolated {
                    self?.isRunning = false
                }
            }
            RunLoop.main.add(timer, forMode: .default)
        }
        return 0
    }

    func terminateForApplicationQuit() {
        terminateForQuitCount += 1
    }

    // MARK: - Driving the delegate

    /// Delivers a termination for `generation` to the delegate, exactly as
    /// `SwiftTermChildProcessPort.processTerminated(_:exitCode:)` would.
    /// When `generation` matches `currentGeneration`, clears the running
    /// state first (mirroring the production port clearing its own
    /// `liveGeneration` bookkeeping before forwarding) - a stray
    /// termination for a superseded generation must NOT clear the state of
    /// whatever generation is actually current.
    func simulateTermination(generation: Int, rawWaitStatus: Int32?) {
        if generation == currentGeneration {
            isRunning = false
            childFileDescriptor = -1
            processIdentifier = 0
        }
        delegate?.childProcessPort(self, didTerminateGeneration: generation, rawWaitStatus: rawWaitStatus)
    }
}
