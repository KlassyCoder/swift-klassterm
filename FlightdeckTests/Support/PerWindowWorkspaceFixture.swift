import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2: the ONE fixture the per-window suites share
/// (`PaneWorkspacePerWindowPresentationTests`, `PaneWorkspaceCommandTargetTests`,
/// `PaneWorkspaceReopenExclusionTests`, `PaneWorkspaceChooserWorkstreamsTests`,
/// `WorktreeTeardownPromptOwnerTests`). It is `PaneWorkspaceWindowTests`'
/// private recipe lifted verbatim - the in-memory `PaneWorkspace.init`
/// branch over `StubProjectRegistryStore` + `FakeWorkstreamStore` +
/// `FakeWindowStore`, a scripted locator against a throwaway
/// `UserDefaults` suite (never `.standard`), a fixed "not a repository"
/// branch probe so no `openPane` ever forks a real `git`, and a scratch
/// `derivedDataRootOverride` so nothing can reach the developer's real
/// `~/Library/Developer/Xcode/DerivedData`.
///
/// **Two ways to put a window on screen, and which one a test must use.**
/// `openWindow(_:hosting:size:key:)` claims a row and hosts explicitly -
/// the state production presents, reached the short way; use it where the
/// hosting arrangement is the fixture, not the subject.
/// `adoptWindow(_:key:)` goes through `PaneWorkspace.adoptWindow(presented:)`,
/// production's own entry from `ConsoleWindowRootView.task`; Amendment 2
/// requires it wherever the adoption decision itself is under test
/// (A2-P1's anti-vacuity, A2-P7's fixture derivation). Hosting after an
/// adoption goes through `windows.host(...)`, in that order, because that
/// is production's order and hosting an id not in `openWindowIDs` would
/// build a state production never presents (the P4a B2 lesson).
///
/// **The fixture-premise trap carried from `PaneWorkspaceWindowTests`:**
/// under the test host there is no key window and
/// `startObservingWindows()` is never called, so `keyWindowID` is `nil`
/// unless a test sets it through `noteWindowBecameKey`. Every negative
/// that depends on "no key window" must carry a positive control in the
/// SAME body.
@MainActor
enum PerWindowWorkspaceFixture {
    static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.per-window-fixture-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    static func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-per-window-fixture-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    static func makeDerivedDataRootOverride() -> URL {
        TestScratch.root
            .appendingPathComponent("flightdeck-per-window-fixture-derived-\(UUID().uuidString)", isDirectory: true)
    }

    /// `git == nil` is `PaneWorkspaceWindowTests`' exact recipe. A non-nil
    /// `git` adds the worktree seams the teardown-prompt suite needs
    /// (`InMemoryWorktreeStore`, the scripted service, a fixed git path),
    /// the same three `AsyncTeardownPromptTests.makeWorkspace` passes.
    /// `workstreamStore` (P5.3 Amendment 3): a pre-seeded
    /// `FakeWorkstreamStore` so a test can `bootstrap()` a genuinely
    /// `.dormant` restored pane, which is the only state
    /// `resumeCommandTargetWorkstream()` has an observable effect on
    /// (`PaneSession.resume()` is a logged no-op for anything but
    /// `.dormant`/`.resumeFailed`). Defaulted, so every existing call site
    /// is unchanged. `attentionNotifier` (Workstream Close slice C, row
    /// K8): a `FakeAttentionNotifier` so a test can observe a withdrawal;
    /// `nil` keeps `AttentionCenter`'s own default, as before.
    static func makeWorkspace(windowStore: FakeWindowStore? = nil, git: ScriptedGitWorktreeService? = nil, workstreamStore: FakeWorkstreamStore? = nil, attentionNotifier: FakeAttentionNotifier? = nil) throws -> PaneWorkspace {
        let branchProbe: (String) async -> GitBranchProbe.Info = { _ in
            GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        }
        if let git {
            return try PaneWorkspace(
                registryStore: StubProjectRegistryStore(),
                workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
                worktreeStore: InMemoryWorktreeStore(),
                portFactory: { FakeChildProcessPort() },
                locator: succeedingLocator(),
                branchProbe: branchProbe,
                gitService: git,
                gitPathResolver: { "/usr/bin/env" },
                derivedDataRootOverride: makeDerivedDataRootOverride(),
                spawnPermittedOverride: true,
                quitDrainDuration: 0.05,
                windowStore: windowStore ?? FakeWindowStore(),
                attentionNotifier: attentionNotifier
            )
        }
        return try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: succeedingLocator(),
            branchProbe: branchProbe,
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: windowStore ?? FakeWindowStore(),
            attentionNotifier: attentionNotifier
        )
    }

    static func port(for session: PaneSession) throws -> FakeChildProcessPort {
        try #require(session.port as? FakeChildProcessPort, "session.port is not the FakeChildProcessPort the fixture injected")
    }

    static func createWorkstream(_ workspace: PaneWorkspace, _ name: String) throws -> WorkstreamID {
        try #require(workspace.createWorkstream(name: name), "createWorkstream returned nil on a fresh in-memory workspace").id
    }

    /// The short way: a claimed row (a persisted row, marked open), hosting
    /// `workstreams` in that order, laid out once at `size`, and - when
    /// `key` - the key window. Never goes through `adoptWindow(presented:)`.
    @discardableResult
    static func openWindow(_ workspace: PaneWorkspace, hosting workstreams: [WorkstreamID], size: CGSize = CGSize(width: 800, height: 600), key: Bool = false) -> WindowID {
        let window = workspace.windows.claimWindow()
        for workstream in workstreams {
            workspace.windows.host(workstream: workstream, in: window)
        }
        workspace.contentSizeDidChange(windowID: window, size: size)
        if key {
            workspace.windows.noteWindowBecameKey(window)
        }
        return window
    }

    /// Production's own entry: `adoptWindow(presented: nil)` (what
    /// `ConsoleWindowRootView.task` calls for a window presenting no
    /// persisted id), then one geometry broadcast, then keyness if asked.
    /// What the window ends up hosting is the adoption decision's - a test
    /// that wants a particular arrangement hosts explicitly afterward.
    @discardableResult
    static func adoptWindow(_ workspace: PaneWorkspace, size: CGSize = CGSize(width: 800, height: 600), key: Bool = false) -> WindowID {
        let window = workspace.adoptWindow(presented: nil)
        workspace.contentSizeDidChange(windowID: window, size: size)
        if key {
            workspace.windows.noteWindowBecameKey(window)
        }
        return window
    }

    static func openRunningPane(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, select: Bool = false) throws -> PaneSession {
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: name, workstreamID: workstream, select: select)
        try #require(session.state == .running, "fixture premise: \(name) did not reach .running against its fake port")
        return session
    }

    /// `PermissionRequest` raises with the literal reason `PaneAttentionSignal
    /// .applying(_:kind:at:)` writes. Direct, never through the router: a
    /// router-driven raise with no attention surface would post a real
    /// notification under the test host.
    static func raise(_ session: PaneSession, promptID: String, at now: Date? = nil) throws {
        let event = HookEvent(hookEventName: "PermissionRequest", promptID: promptID)
        if let now {
            session.applyHookEvent(event, at: now)
        } else {
            session.applyHookEvent(event)
        }
        try #require(session.attention == .needsYou, "fixture premise: the raise on \(session.displayName) did not take")
    }
}
