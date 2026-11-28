import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// T4: no test in this target calls `SwiftTermChildProcessPort.start(_:)`
/// before this file, so the guard `xcodebuild test` actually depends on -
/// `guard !AppRuntimeConfig.isRunningUnderTestHost else { return
/// .refusedUnderTestHost }` at the top of `start(_:)` - was asserted only by
/// a doc comment. Deleting that guard would make every `xcodebuild test` run
/// fork a real `claude` process, and nothing in the suite would go red.
///
/// The P1 plan's claim that `SwiftTermChildProcessPort` "cannot be tested"
/// is false for this one branch: `SwiftTermChildProcessPort`,
/// `ChildSpawnRequest`, and `ChildStartOutcome` are all `Flightdeck`-module
/// types, and `winsize`/`pid_t` come from `Darwin`, so this file never needs
/// to name a `SwiftTerm` type and compiles with no `import SwiftTerm` - the
/// mechanical constraint (`FlightdeckTests` does not link the `SwiftTerm`
/// product) is satisfied trivially here, not worked around.
@MainActor
@Suite("SwiftTermChildProcessPort test-host guard")
struct SwiftTermChildProcessPortTests {

    /// Fails if `SwiftTermChildProcessPort.start(_:)` dropped its
    /// `guard !AppRuntimeConfig.isRunningUnderTestHost else { return
    /// .refusedUnderTestHost }` guard, or reordered it to run after
    /// constructing a `LocalProcess` and calling `startProcess(...)` -
    /// either edit would let this test (running, like every test, under the
    /// real `TEST_HOST` process) fork a real child.
    ///
    /// The `nextGenerationForTesting` assertions are what actually
    /// discriminate a reorder that moves the guard below
    /// `let generation = nextGeneration; nextGeneration += 1` but still
    /// above `liveGeneration = generation`: in that reordering, `outcome ==
    /// .refusedUnderTestHost`, `isRunning == false`, and `processIdentifier
    /// == 0` would ALL still pass (`liveGeneration` is never assigned on
    /// that path either way, guard reordered or not), even though a real
    /// child was forked first. Only the generation counter shows the
    /// difference: correctly ordered, the guard returns before
    /// `nextGeneration` is ever read, so it stays at its initial value; a
    /// reordered guard would have already consumed it.
    @Test func startRefusesUnderTheTestHostBeforeConsumingAGeneration() {
        let port = SwiftTermChildProcessPort()
        #expect(port.nextGenerationForTesting == 1) // setup: nothing consumed yet
        let request = ChildSpawnRequest(
            executablePath: "/bin/ls",
            arguments: [],
            environment: [],
            workingDirectory: TestScratch.root.path,
            initialWindowSize: winsize()
        )

        let outcome = port.start(request)

        #expect(outcome == .refusedUnderTestHost)
        #expect(!port.isRunning)
        #expect(port.processIdentifier == 0)
        #expect(port.nextGenerationForTesting == 1)
    }
}
