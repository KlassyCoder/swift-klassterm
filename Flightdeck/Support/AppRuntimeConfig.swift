import Foundation

/// Whether the current process is running as the host for an XCTest /
/// Swift Testing run, rather than as the app a person launched.
///
/// `FlightdeckTests` is hosted by the app itself (`TEST_HOST` /
/// `BUNDLE_LOADER` point at `Flightdeck.app`), so `xcodebuild test` runs the
/// app's real launch path. Anything with a real side effect - here,
/// `SwiftTermChildProcessPort.start(_:)`'s spawn of a `claude` child
/// process, reached via `PaneWorkspace.bootstrap()`/`openPane(...)` and
/// `PaneSession.attemptSpawn()` on real layout - must be skipped under that
/// host, or every test run forks a real Claude Code session.
///
/// Detected via `XCTestConfigurationFilePath`, not a launch-argument or
/// bundle-ID check: Xcode sets this key in the test host process's
/// environment for the whole run, and it isn't something ordinary app code
/// would ever pass through by accident (a launch-argument check can be
/// fooled by an app relaunching itself with a copied argument list). See
/// `apple-native/concurrency-file-io/testing-host-and-state.md`.
nonisolated enum AppRuntimeConfig {
    static let isRunningUnderTestHost: Bool = {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }()
}
