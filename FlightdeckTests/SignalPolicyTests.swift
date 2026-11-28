import Testing
@testable import Flightdeck

/// `install` is process-wide and first-caller-wins, and
/// `FlightdeckAppDelegate.applicationDidFinishLaunching` already calls
/// `SignalPolicy.install(source: .appLaunch)` unconditionally as its first
/// statement - including under the test host, since that call is not
/// gated by `AppRuntimeConfig.isRunningUnderTestHost`. So by the time these
/// tests run, the policy is very likely already installed by the app's own
/// launch path; these tests do not depend on which call site won, only on
/// the live disposition `isSIGPIPEIgnored` reads back through `sigaction`.
@Suite("SignalPolicy")
struct SignalPolicyTests {

    @Test func installResultsInSIGPIPEIgnoredAsReadBackLiveViaSigaction() {
        SignalPolicy.install(source: .processRunner)
        #expect(SignalPolicy.isSIGPIPEIgnored)
    }

    @Test func installSourceIsSetAfterInstall() {
        SignalPolicy.install(source: .processRunner)
        #expect(SignalPolicy.installSource != nil)
    }
}
