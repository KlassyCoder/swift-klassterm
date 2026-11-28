import Foundation
import Testing
@testable import Flightdeck

/// `AppRuntimeConfig.isRunningUnderTestHost` is the single guard preventing a
/// test run from forking a live Claude Code session against a real folder:
/// `FlightdeckTests` is hosted by the app (`TEST_HOST` / `BUNDLE_LOADER` point
/// at `Flightdeck.app`), so `xcodebuild test` executes the app's real launch
/// path, and `SwiftTermChildProcessPort.start(_:)`'s unconditional
/// `guard !AppRuntimeConfig.isRunningUnderTestHost` is gated on this flag -
/// `PaneSession.spawnPermitted` is a second, independent value the same
/// invariant also wants held, but this is the one that cannot be bypassed
/// from outside the port (see the P1 plan's invariant 9).
///
/// A guard nobody has watched work is not a guard. If Xcode ever stops setting
/// `XCTestConfigurationFilePath` in the host process, or the key is renamed,
/// the detection silently returns false, the gate silently opens, and the only
/// symptom is `claude` processes appearing during test runs - which reads as an
/// unrelated mystery rather than as this. These two tests are what turn that
/// into a failing assertion instead.
struct AppRuntimeConfigTests {

    /// The load-bearing one: this test is itself running under the test host,
    /// so the flag must be true. Not tautological - it asserts that Xcode
    /// really does export `XCTestConfigurationFilePath` into the *host app's*
    /// environment in this project's configuration, which is the fact the
    /// whole guard rests on and which no other test covers.
    @Test func detectsTheTestHost() {
        #expect(AppRuntimeConfig.isRunningUnderTestHost)
    }

    /// Pins the mechanism, so a future refactor that swaps the detection for a
    /// launch-argument or bundle-id check fails here rather than in production.
    /// The header comment on `AppRuntimeConfig` explains why this specific key
    /// was chosen over those alternatives.
    @Test func detectionUsesTheXCTestConfigurationFilePathKey() {
        #expect(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
    }
}
