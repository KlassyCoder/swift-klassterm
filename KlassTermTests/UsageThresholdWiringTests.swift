import Foundation
import Testing
@testable import KlassTerm

/// Usage Threshold Preferences, the workspace wiring: the footer rows read
/// the workspace's threshold store live (R41, fixture F1), and a workspace
/// built under the test host without an injected store never persists
/// (R30's workspace half, SP6).
///
/// Every workspace here is built from in-memory fakes with polling off, the
/// same shape `StatusLineRoutingTests.makeWorkspace(monitor:)` uses, and no
/// test touches `UserDefaults.standard`.
@MainActor
@Suite("Usage threshold wiring")
struct UsageThresholdWiringTests {
    private static let t0 = Date(timeIntervalSince1970: 1_790_690_000)

    /// 5h 60% resetting at t0 + 10000 s and 7d 19% resetting at t0 +
    /// 500000 s; both resets are inside the window guard (10000 <= 18000 +
    /// 300 and 500000 <= 604800 + 300).
    private static let body = Data(#"{"rate_limits":{"five_hour":{"used_percentage":60,"resets_at":1790700000},"seven_day":{"used_percentage":19,"resets_at":1791190000}}}"#.utf8)

    private static func locator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.usage-threshold-wiring-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private static func monitor() -> UsageMonitor {
        let monitor = UsageMonitor(codexReader: { [:] }, installedKinds: { [.claude] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        // Caches the installed set; no poll runs.
        monitor.start()
        return monitor
    }

    private static func makeWorkspace(monitor: UsageMonitor, settings: UsageThresholdSettings?) throws -> PaneWorkspace {
        let resolvedLocator = try locator()
        return PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: resolvedLocator,
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: false,
            windowStore: FakeWindowStore(),
            usageMonitor: monitor,
            usageThresholdSettings: settings
        )
    }

    /// **R41, SP1 (fixture F1).** One workspace, one reading (5h 60%, 7d
    /// 19%), one `now`; the thresholds change after the first read and each
    /// change shows in the next `usageRows(now:)`:
    /// 1. defaults (70, 90): 60 < 70, normal.
    /// 2. `setWarning(60)` gives (60, 90): 60 >= 60 and < 90, warning.
    /// 3. `setWarning(50)` gives (50, 90): 60 >= 50 and < 90, warning.
    /// 4. `setCritical(60)` gives (50, 60): 60 >= 60, critical.
    /// The weekly bar stays normal throughout (19 < 50), the paired
    /// negative that shows a change does not paint every bar.
    ///
    /// Production edit that makes this fail: `usageRows(now:)` omits
    /// `thresholds:` (steps 2 to 4 stay normal); the workspace copies
    /// `usageThresholds.current` once at init instead of reading it per
    /// call; the workspace ignores the injected store and builds its own;
    /// the setters refuse (the stub).
    @Test func aThresholdChangeShowsInTheNextFooterRows() throws {
        let monitor = Self.monitor()
        let settings = UsageThresholdSettings(defaults: nil)
        let workspace = try Self.makeWorkspace(monitor: monitor, settings: settings)
        try #require(workspace.usageThresholds === settings, "premise: the workspace uses the injected store")
        monitor.ingestClaudeStatusLine(Self.body, receivedAt: Self.t0)

        func bars() throws -> (session: UsageProgressModel, weekly: UsageProgressModel) {
            let row = try #require(workspace.usageRows(now: Self.t0).first, "expected a Claude row")
            let session = try #require(row.sessionProgress, "expected a session bar")
            let weekly = try #require(row.weeklyProgress, "expected a weekly bar")
            return (session, weekly)
        }

        let first = try bars()
        #expect(first.session.valueText == "60%", "premise: the session bar shows the fixture's 60")
        #expect(first.weekly.valueText == "19%", "premise: the weekly bar shows the fixture's 19")
        #expect(first.session.level == .normal, "step 1: 60 is below the default warning 70")
        #expect(first.weekly.level == .normal)

        #expect(settings.setWarning(60), "step 2: (60, 90) is a valid pair")
        let second = try bars()
        #expect(second.session.level == .warning, "step 2: 60 is at warning 60")
        #expect(second.weekly.level == .normal)

        #expect(settings.setWarning(50), "step 3: (50, 90) is a valid pair")
        let third = try bars()
        #expect(third.session.level == .warning, "step 3: 60 is above warning 50, below critical 90")
        #expect(third.weekly.level == .normal)

        #expect(settings.setCritical(60), "step 4: (50, 60) is a valid pair")
        let fourth = try bars()
        #expect(fourth.session.level == .critical, "step 4: 60 is at critical 60")
        #expect(fourth.weekly.level == .normal, "step 4: 19 is below warning 50")
    }

    /// **R30, SP6 (workspace half, negative).** A workspace built under the
    /// test host without an injected store gets one that does not persist,
    /// so no test and no test-host launch writes the Debug app's real
    /// defaults domain. Declared green before implementation: the stub
    /// store never persists. Paired positives:
    /// `theDefaultWorkspaceStoreIsLiveInMemory` (the default store is a
    /// working store, not an inert one) and
    /// `aStoreOverASuitePersists` (the same property reads true when there
    /// is somewhere to persist).
    ///
    /// Production edit that makes this fail: build the default store as
    /// `UsageThresholdSettings(defaults: .standard)` unconditionally.
    @Test func aDefaultWorkspaceUnderTheTestHostDoesNotPersistThresholds() throws {
        try #require(AppRuntimeConfig.isRunningUnderTestHost, "premise: this runs under the test host")
        let workspace = try Self.makeWorkspace(monitor: Self.monitor(), settings: nil)
        #expect(workspace.usageThresholds.persistsChanges == false)
    }

    /// **R30's paired positive, and R28 through the workspace.** The default
    /// store a workspace builds for itself accepts a valid change in memory:
    /// from (70, 90), `setWarning(60)` returns true and the store reads
    /// (60, 90).
    ///
    /// Production edit that makes this fail: default to a store that
    /// refuses every change (the stub), or one whose setters only write to
    /// defaults and never update `current`.
    @Test func theDefaultWorkspaceStoreIsLiveInMemory() throws {
        let workspace = try Self.makeWorkspace(monitor: Self.monitor(), settings: nil)
        let store = workspace.usageThresholds
        #expect(store.current.warning == 70, "premise: a fresh store starts at warning 70")
        #expect(store.current.critical == 90, "premise: a fresh store starts at critical 90")
        #expect(store.setWarning(60))
        #expect(store.current.warning == 60)
        #expect(store.current.critical == 90)
    }

    /// **R30's paired positive for `persistsChanges`.** A store over a real
    /// (fresh, isolated) suite reports that it persists, so the `false` in
    /// `aDefaultWorkspaceUnderTheTestHostDoesNotPersistThresholds` is about
    /// the missing defaults store and not a constant.
    ///
    /// Production edit that makes this fail: `persistsChanges` returns a
    /// constant `false` (the stub).
    @Test func aStoreOverASuitePersists() throws {
        let suiteName = "com.klassconcepts.KlassTerm.tests.usage-thresholds.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }
        #expect(UsageThresholdSettings(defaults: suite).persistsChanges)
    }
}
