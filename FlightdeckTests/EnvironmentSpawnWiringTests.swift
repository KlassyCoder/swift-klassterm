import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 4: user variables reaching a real spawn request, and
/// the workspace wiring around them (rows V1 to V4, V14, V21, V26;
/// property SP-V5).
///
/// **Every child here is `FakeChildProcessPort`**: nothing forks, execs or
/// signals. What is asserted is the `ChildSpawnRequest.environment` the
/// session hands the port, and whether the port was asked at all.
///
/// **The secure store is always a fake or the in-memory store** (row V26);
/// no test constructs the Keychain store.
@MainActor
@Suite("Environment variables at spawn (Pane Actions slice 4)")
struct EnvironmentSpawnWiringTests {
    private typealias F = PerWindowWorkspaceFixture

    // MARK: - Fixtures

    private static func locator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.env-spawn-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in kind == .shell ? ["/bin/zsh"] : ["/fixture/agent/bin/agent"] },
            isExecutable: { _ in true }
        )
    }

    private func makeSession(cli: CLIKind, port: FakeChildProcessPort) throws -> PaneSession {
        PaneSession(
            identity: PaneIdentity(folderPath: F.makeTempDirectory()),
            port: port,
            spawnPermitted: true,
            cli: cli,
            locator: try Self.locator()
        )
    }

    /// A real layout pass into a windowless container: what spawns an
    /// `.idle` session.
    private func layOut(_ session: PaneSession) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
    }

    @MainActor
    final class CallLog {
        private(set) var userEnvironmentCalls = 0
        private(set) var persistedSessionIDs: [UUID] = []
        private(set) var mintedTokens = 0
        func userEnvironment() { userEnvironmentCalls += 1 }
        func persisted(_ id: UUID) { persistedSessionIDs.append(id) }
        func minted() -> Bool { mintedTokens += 1; return true }
    }

    // MARK: - V1, V4: the variables reach the request

    /// **Row V1 through a real spawn.** The session's resolved entries are
    /// appended to the request's environment, sorted, after Flightdeck's own
    /// entries, and the closure is consulted exactly once per spawn.
    ///
    /// Production edit that makes this fail: never consult
    /// `onNeedsUserEnvironment`; or build the request's environment without
    /// passing `userVariables` to `ChildEnvironment.make`.
    @Test func aPaneAppendsItsUserVariablesAtSpawn() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let calls = CallLog()
        session.onNeedsUserEnvironment = {
            calls.userEnvironment()
            return .success([EnvironmentEntry("B_VAR", "2"), EnvironmentEntry("A_VAR", "1")])
        }

        layOut(session)

        #expect(session.state == .running)
        let request = try #require(port.startedRequests.first, "the session never asked the port to start")
        #expect(Array(request.environment.suffix(2)) == ["A_VAR=1", "B_VAR=2"])
        #expect(request.environment.filter { $0.hasPrefix("A_VAR=") }.count == 1)
        #expect(calls.userEnvironmentCalls == 1)
    }

    /// **Row V4 (assumed per the coordinator: every pane kind gets the
    /// variables).** A terminal pane's request carries the user variables,
    /// and still carries its own `SHELL=` (the login shell preflight
    /// resolved) exactly once.
    ///
    /// Production edit that makes this fail: consult the user environment
    /// only when `cli.carriesConversation`.
    @Test func aShellPaneGetsUserVariables() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .shell, port: port)
        session.onNeedsUserEnvironment = { .success([EnvironmentEntry("CODEX_FIXTURE_API_KEY", "fixture-key")]) }

        layOut(session)

        let request = try #require(port.startedRequests.first, "the shell never asked the port to start")
        #expect(request.environment.last == "CODEX_FIXTURE_API_KEY=fixture-key")
        #expect(request.environment.filter { $0.hasPrefix("SHELL=") } == ["SHELL=/bin/zsh"])
    }

    // MARK: - V14: an unreadable secure variable refuses the pane

    /// **Row V14, property SP-V5, and the recovery the refusal names.** A
    /// failed resolve leaves the pane `.preflightFailed` with the plan's
    /// message naming the variable, and NOTHING else happens: the port is
    /// never asked, no session id is minted or persisted, no hook token is
    /// registered. Then the user fixes it and clicks Restart: the closure
    /// is consulted again, the pane starts, carries the variable, and only
    /// now mints its id.
    ///
    /// **Why "before the mint" matters (a plan gap this pins).** The plan
    /// says "consulted after preflight"; if it were consulted after the
    /// session-id mint, a refused fresh Claude pane would keep an id no
    /// child ever used, and every later Restart would `--resume` a
    /// conversation that does not exist, ending in `.resumeFailed`.
    ///
    /// The expected reason is the plan's section 2.4 V14 text with its
    /// placeholders filled from the fixture failure.
    ///
    /// Production edit that makes this fail: treat a failure as "no
    /// variables" and spawn; consult it after the mint or the hook write;
    /// or word the reason differently.
    @Test func aSecureReadFailureRefusesThePaneBeforeAnythingIsMintedOrStarted() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let calls = CallLog()
        var outcome: Result<[EnvironmentEntry], UserEnvironmentFailure> = .failure(
            .secureValueUnavailable(name: "API_TOKEN", scope: "global", status: "not found")
        )
        session.onNeedsUserEnvironment = {
            calls.userEnvironment()
            return outcome
        }
        session.onSessionIDMinted = { _, id in calls.persisted(id) }
        session.onNeedsHookListenerPort = { 45_678 }
        session.onTokenMinted = { _, _ in calls.minted() }
        session.onTokenRetired = { _ in }

        layOut(session)

        #expect(session.state == .preflightFailed(reason: "Could not read the secure environment variable API_TOKEN (global) from the Keychain: not found. Re-enter or remove it in Settings > Environment, then Restart."))
        #expect(port.startedRequests.isEmpty)
        #expect(calls.persistedSessionIDs.isEmpty)
        #expect(session.claudeSessionID == nil)
        #expect(calls.mintedTokens == 0)
        #expect(calls.userEnvironmentCalls == 1)

        outcome = .success([EnvironmentEntry("API_TOKEN", "fixture-secret")])
        session.restart()

        #expect(calls.userEnvironmentCalls == 2)
        #expect(session.state == .running)
        let request = try #require(port.startedRequests.first, "Restart after the fix never started the child")
        #expect(request.environment.last == "API_TOKEN=fixture-secret")
        #expect(calls.persistedSessionIDs.count == 1)
    }

    /// A project-scoped failure names the project editor where its secure
    /// value can be repaired, while retaining the refusal's side-effect
    /// protections and allowing Restart after the value is fixed.
    @Test func aProjectSecureReadFailureNamesProjectSettingsBeforeAnythingIsMintedOrStarted() throws {
        let port = FakeChildProcessPort()
        let session = try makeSession(cli: .claude, port: port)
        let calls = CallLog()
        var outcome: Result<[EnvironmentEntry], UserEnvironmentFailure> = .failure(
            .secureValueUnavailable(name: "API_TOKEN", scope: "project", status: "not found")
        )
        session.onNeedsUserEnvironment = {
            calls.userEnvironment()
            return outcome
        }
        session.onSessionIDMinted = { _, id in calls.persisted(id) }
        session.onNeedsHookListenerPort = { 45_678 }
        session.onTokenMinted = { _, _ in calls.minted() }
        session.onTokenRetired = { _ in }

        layOut(session)

        #expect(session.state == .preflightFailed(reason: "Could not read the secure environment variable API_TOKEN (project) from the Keychain: not found. Re-enter or remove it in Project Settings > Environment, then Restart."))
        #expect(port.startedRequests.isEmpty)
        #expect(calls.persistedSessionIDs.isEmpty)
        #expect(session.claudeSessionID == nil)
        #expect(calls.mintedTokens == 0)
        #expect(calls.userEnvironmentCalls == 1)

        outcome = .success([EnvironmentEntry("API_TOKEN", "fixture-secret")])
        session.restart()

        #expect(calls.userEnvironmentCalls == 2)
        #expect(session.state == .running)
        let request = try #require(port.startedRequests.first, "Restart after the project fix never started the child")
        #expect(request.environment.last == "API_TOKEN=fixture-secret")
        #expect(calls.persistedSessionIDs.count == 1)
    }

    // MARK: - V2, V3 through the workspace wiring

    private func makeWorkspace(store: FakeEnvironmentVariableStore, secure: FakeSecureValueStore, projects: [ProjectRecord] = []) throws -> PaneWorkspace {
        try PaneWorkspace(
            registryStore: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects)),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            environmentStore: store,
            secureValueStore: secure
        )
    }

    /// **Rows V2 and V3 through `PaneWorkspace.wire`.** A pane opened for
    /// project P gets P's `FOO`; a pane with no project gets the global
    /// `FOO`; both get the global-only `BAR`. Sorted suffix, one `FOO`.
    ///
    /// Production edit that makes this fail: wire `onNeedsUserEnvironment`
    /// with `forProject: nil`; capture the wrong pane's project; or never
    /// load the registry.
    @Test func aPaneOpenedThroughTheWorkspaceGetsItsProjectsVariables() throws {
        let projectP = UUID()
        let store = FakeEnvironmentVariableStore(rows: [
            EnvironmentVariableRecord(projectId: nil, name: "FOO", value: "g", isSecure: false),
            EnvironmentVariableRecord(projectId: nil, name: "BAR", value: "b", isSecure: false),
            EnvironmentVariableRecord(projectId: projectP, name: "FOO", value: "p", isSecure: false),
        ])
        let workspace = try makeWorkspace(store: store, secure: FakeSecureValueStore())
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])

        let projectPane = workspace.openPane(projectID: projectP, folderPath: F.makeTempDirectory(), displayName: "P", workstreamID: workstream, select: false)
        let loosePane = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "Loose", workstreamID: workstream, select: false)

        let projectRequest = try #require(try F.port(for: projectPane).startedRequests.first, "premise: the project pane spawned")
        let looseRequest = try #require(try F.port(for: loosePane).startedRequests.first, "premise: the loose pane spawned")
        #expect(Array(projectRequest.environment.suffix(2)) == ["BAR=b", "FOO=p"])
        #expect(projectRequest.environment.filter { $0.hasPrefix("FOO=") }.count == 1)
        #expect(Array(looseRequest.environment.suffix(2)) == ["BAR=b", "FOO=g"])
    }

    // MARK: - Amendment 5, finding 5: the live projectID read

    /// The names a pane's environment closure resolves right now, or `nil`
    /// when it failed or is not wired.
    private func resolvedNames(_ session: PaneSession) -> [String]? {
        guard let closure = session.onNeedsUserEnvironment, case .success(let entries) = closure() else { return nil }
        return entries.map { $0.name }.sorted()
    }

    /// **Row R5-5 (Amendment 5, finding 5).** A pane whose project was
    /// deleted resolves the GLOBAL scope only, because `wire(_:)` reads
    /// `session.projectID` at call time and the delete cleared it. The
    /// discriminating shape: a variable for the deleted project's id is
    /// kept in the environment registry whatever the cascade did (re-added
    /// if it went), so a stale capture of the old id WOULD still see it.
    /// Paired positive in the same body: before the delete, the same
    /// closure sees both the global and the project variable.
    ///
    /// **Green before this amendment by design:** slice D already reads
    /// the id live. This row exists because nothing pinned it; mutation
    /// M-R5-5 proves it.
    ///
    /// Production edit that makes this fail (mutation M-R5-5): capturing
    /// `projectID = session.projectID` in the closure's capture list.
    @Test func aPaneWhoseProjectWasDeletedResolvesGlobalsOnly() throws {
        let project = ProjectRecord(folderPath: F.makeTempDirectory(), displayName: "X")
        let store = FakeEnvironmentVariableStore(rows: [
            EnvironmentVariableRecord(projectId: nil, name: "G", value: "1", isSecure: false),
            EnvironmentVariableRecord(projectId: project.id, name: "PV", value: "2", isSecure: false),
        ])
        let workspace = try makeWorkspace(store: store, secure: FakeSecureValueStore(), projects: [project])
        workspace.loadPersistedState()
        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])
        let pane = workspace.openPane(projectID: project.id, folderPath: project.folderPath, displayName: "X", workstreamID: workstream, select: false)
        try #require(pane.projectID == project.id, "fixture premise: the pane is linked to X")
        try #require(resolvedNames(pane) == ["G", "PV"], "fixture premise: before the delete the closure resolves X's scope")

        try #require(workspace.deleteProject(id: project.id) == .applied, "fixture premise: the delete applied")
        try #require(pane.projectID == nil, "fixture premise: the delete detached the pane")
        let stillPresent = workspace.environment.variables.contains { $0.projectId == project.id && $0.name == "PV" }
        if !stillPresent {
            try #require(workspace.environment.add(name: "PV", value: "2", isSecure: false, projectID: project.id) == nil, "fixture premise: the deleted project's variable could be re-added")
        }
        let present = workspace.environment.variables.contains { $0.projectId == project.id && $0.name == "PV" }
        try #require(present, "fixture premise: a variable for the deleted project's id exists, so a stale capture would see it")

        #expect(resolvedNames(pane) == ["G"])
    }

    // MARK: - Coordinator decision 1: the load-failure banner, and panes still start

    /// **Coordinator decision 1, the workspace half.** A failed environment
    /// load surfaces exactly "Environment variables could not be loaded, so
    /// panes start without them." once in `registryBanners` (verified: the
    /// banner list `ConsoleRootView` renders, and every window's content is
    /// a `ConsoleRootView`), with no variable name or value in any banner,
    /// and a pane opened afterwards still starts, carrying no user
    /// variable. Control in the same body: a workspace whose load succeeds
    /// shows no such banner.
    ///
    /// Production edit that makes this fail: leave `environment.loadFailure`
    /// out of `registryBanners`; interpolate the load error; or refuse the
    /// spawn after a failed load.
    @Test func aFailedEnvironmentLoadShowsABannerAndPanesStillStart() throws {
        let banner = "Environment variables could not be loaded, so panes start without them."
        let store = FakeEnvironmentVariableStore(rows: [EnvironmentVariableRecord(projectId: nil, name: "API_TOKEN", value: "fixture-secret", isSecure: false)])
        store.loadError = FakeEnvironmentStoreError(operation: "decode row API_TOKEN=fixture-secret")
        let workspace = try makeWorkspace(store: store, secure: FakeSecureValueStore())
        workspace.loadPersistedState()

        #expect(workspace.registryBanners.filter { $0 == banner }.count == 1)
        #expect(!workspace.registryBanners.contains { $0.contains("API_TOKEN") || $0.contains("fixture-secret") })

        let workstream = try F.createWorkstream(workspace, "W")
        F.openWindow(workspace, hosting: [workstream])
        let pane = workspace.openPane(projectID: nil, folderPath: F.makeTempDirectory(), displayName: "P", workstreamID: workstream, select: false)
        #expect(pane.state == .running)
        let request = try #require(try F.port(for: pane).startedRequests.first, "the pane did not start after a failed environment load")
        #expect(!request.environment.contains { $0.hasPrefix("API_TOKEN=") })

        let healthy = try makeWorkspace(store: FakeEnvironmentVariableStore(), secure: FakeSecureValueStore())
        healthy.loadPersistedState()
        #expect(!healthy.registryBanners.contains(banner))
    }

    // MARK: - V26: no real Keychain under the test host

    /// **Row V26, property SP-V8.** A workspace built under the test host
    /// with no secure store injected uses the in-memory store, never the
    /// Keychain.
    ///
    /// Production edit that makes this fail: default `secureValueStore` to
    /// `KeychainSecureValueStore` regardless of the test host.
    @Test func aTestHostWorkspaceUsesNoRealKeychain() throws {
        #expect(AppRuntimeConfig.isRunningUnderTestHost, "premise: this suite runs under the test host")
        let workspace = try F.makeWorkspace()
        #expect(workspace.environment.secureStoreKindForTesting == "in-memory")
    }

    // MARK: - Workspaces over a real database file (review round)

    private static let loadFailureBanner = "Environment variables could not be loaded, so panes start without them."

    private func makeTempDatabaseURL() throws -> URL {
        let directory = TestScratch.root
            .appendingPathComponent("flightdeck-env-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("flightdeck.sqlite")
    }

    /// A workspace through the production init path over `databaseURL`:
    /// no registry or workstream store injected, so `PaneWorkspace.init`
    /// opens the file with `FlightdeckDatabase.openOrDegrade` exactly as it
    /// does at launch, and passes that database's `openWarning` and
    /// `isReadOnly` on to the environment registry. Only the secure store
    /// is a fake (row V26), and git is scripted with no executable, so
    /// `bootstrap()`'s reconciliation never forks.
    private func makeDatabaseWorkspace(databaseURL: URL, secure: FakeSecureValueStore) throws -> PaneWorkspace {
        try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            secureValueStore: secure,
            databaseFileURL: databaseURL
        )
    }

    /// Seeds one tombstone row, and optionally marks the database as
    /// written by a newer build (R11's superseded path, which opens
    /// read-only). Raw SQL through `/usr/bin/sqlite3`, never GRDB.
    private func seedTombstone(_ account: String, databaseURL: URL, supersede: Bool) async throws {
        let supersedeSQL = supersede ? "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_a_future_build');" : ""
        let run = try await SQLite3CLI.run(databaseURL.path, "INSERT INTO environment_secret_tombstone (account, createdAt) VALUES ('\(account)', '2026-01-01 00:00:00.000'); \(supersedeSQL)")
        try #require(run.status == 0, "setup: seeding the tombstone was rejected (is the environment_secret_tombstone table there?): \(run.stderr)")
    }

    // MARK: - Coordinator test 1: the data-loss regression

    /// **Coordinator test 1, the regression.** A workspace over a FRESH,
    /// EMPTY database (what a user has after a quarantine moved the old one
    /// aside, or after deleting the database file) while the Keychain still
    /// holds an item under this service. `bootstrap()` must leave that item
    /// alone: nothing marked it for deletion. It never lists the Keychain.
    ///
    /// Production edit that makes this fail: a bootstrap sweep that
    /// enumerates the service's accounts and deletes every one with no row
    /// (the shipped slice-4 sweep, which erased every secret on such a
    /// launch).
    @Test func aBootstrapOverAnEmptyDatabaseNeverDeletesAnUntrackedItem() throws {
        let databaseURL = try makeTempDatabaseURL()
        let secure = FakeSecureValueStore()
        let untracked = UUID().environmentAccount
        secure.seed(account: untracked, value: "fixture-secret")
        let workspace = try makeDatabaseWorkspace(databaseURL: databaseURL, secure: secure)
        try #require(workspace.database.openWarning == nil && !workspace.database.isReadOnly, "premise: a fresh database opens clean and writable, so the sweep is permitted")

        workspace.bootstrap()

        #expect(secure.items[untracked] == "fixture-secret")
        #expect(secure.deleteCount == 0)
    }

    // MARK: - Review finding 2: the gates PaneWorkspace actually passes

    /// **Review finding 2, the quarantine arm, through the production init
    /// path, per coordinator decision 3 (follow R11).** A corrupt file is
    /// quarantined by `openOrDegrade`: an `openWarning`, and a fresh,
    /// writable database. The environment registry the workspace builds
    /// over it permits edits and permits the tombstone-only sweep, which is
    /// safe on an empty database: after `bootstrap()` an untracked item
    /// (a secret whose row was lost with the quarantined file) survives,
    /// while an item this session tombstoned (a secure variable deleted
    /// with a failing Keychain delete) is swept.
    ///
    /// Production edit that makes this fail: gate the sweep or the edits on
    /// `openWarning` (the shipped gate); or sweep by listing the Keychain
    /// (the untracked item).
    @Test func aWorkspaceOverAQuarantinedDatabasePermitsEditsAndTheTombstoneSweep() throws {
        let databaseURL = try makeTempDatabaseURL()
        try Data("not a sqlite database at all".utf8).write(to: databaseURL)
        let secure = FakeSecureValueStore()
        let untracked = UUID().environmentAccount
        secure.seed(account: untracked, value: "fixture-secret")
        let workspace = try makeDatabaseWorkspace(databaseURL: databaseURL, secure: secure)
        try #require(workspace.database.openWarning != nil, "premise: the corrupt file was quarantined")
        try #require(!workspace.database.isReadOnly, "premise: R11 makes the quarantined database writable")

        workspace.bootstrap()

        #expect(secure.items[untracked] == "fixture-secret")
        #expect(!workspace.environment.isReadOnly)
        #expect(workspace.environment.add(name: "FOO", value: "1", isSecure: false, projectID: nil) == nil)

        #expect(workspace.environment.add(name: "DOOMED", value: "doomed-secret", isSecure: true, projectID: nil) == nil)
        let doomed = try #require(workspace.environment.variables.first { $0.name == "DOOMED" }, "premise: the secure variable was added")
        secure.deleteFailuresRemaining = 1
        workspace.environment.delete(id: doomed.id)
        try #require(secure.items[doomed.id.environmentAccount] != nil, "premise: the failed delete left the item for the sweep")

        workspace.environment.sweepOrphanedSecureValues()

        #expect(secure.items[doomed.id.environmentAccount] == nil)
        #expect(secure.items[untracked] == "fixture-secret")
    }

    /// **Review finding 2, the read-only arm, through the production init
    /// path.** A database written by a newer build opens read-only. Its
    /// tombstone is real and its account unreferenced, so only the gate
    /// keeps the item: `bootstrap()` must not sweep, and edits are refused.
    /// Positive control in the same body: the identical database WITHOUT
    /// the newer-build marker is swept at bootstrap, which is also the
    /// proof that a bootstrap sweep deletes tombstoned items at all.
    ///
    /// Production edit that makes this fail: sweep regardless of
    /// `isReadOnly`; or never sweep at bootstrap (the control).
    @Test func aWorkspaceOverAReadOnlyDatabaseNeverSweepsAndRefusesEdits() async throws {
        let account = UUID().environmentAccount

        let readOnlyURL = try makeTempDatabaseURL()
        _ = try FlightdeckDatabase.open(fileURL: readOnlyURL, legacyRegistryURL: nil)
        try await seedTombstone(account, databaseURL: readOnlyURL, supersede: true)
        let readOnlySecure = FakeSecureValueStore()
        readOnlySecure.seed(account: account, value: "fixture-secret")
        let readOnly = try makeDatabaseWorkspace(databaseURL: readOnlyURL, secure: readOnlySecure)
        try #require(readOnly.database.isReadOnly, "premise: a newer build's database opens read-only")

        readOnly.bootstrap()

        #expect(readOnlySecure.items[account] == "fixture-secret")
        #expect(readOnly.environment.add(name: "FOO", value: "1", isSecure: false, projectID: nil) == .readOnly)

        let writableURL = try makeTempDatabaseURL()
        _ = try FlightdeckDatabase.open(fileURL: writableURL, legacyRegistryURL: nil)
        try await seedTombstone(account, databaseURL: writableURL, supersede: false)
        let writableSecure = FakeSecureValueStore()
        writableSecure.seed(account: account, value: "fixture-secret")
        let writable = try makeDatabaseWorkspace(databaseURL: writableURL, secure: writableSecure)
        try #require(!writable.database.isReadOnly && writable.database.openWarning == nil, "premise: the control database is clean")

        writable.bootstrap()

        #expect(writableSecure.items[account] == nil, "control: a tombstoned, unreferenced item is swept at bootstrap")
    }

    // MARK: - Review finding 10: the placeholder database's store

    /// **Review finding 10.** A workspace over the in-memory placeholder
    /// database (every test that injects registry and workstream stores)
    /// with NO environment store injected gets an in-memory environment
    /// store: it loads cleanly (no load-failure banner), accepts edits, and
    /// applies them.
    ///
    /// Production edit that makes this fail: default the environment store
    /// to `GRDBEnvironmentVariableStore` over the table-less placeholder
    /// (its load throws "no such table", the registry goes read-only, and
    /// every such workspace shows the banner).
    @Test func aPlaceholderWorkspaceGetsAnInMemoryEnvironmentStore() throws {
        let workspace = try F.makeWorkspace()
        workspace.loadPersistedState()

        #expect(!workspace.registryBanners.contains(Self.loadFailureBanner))
        #expect(!workspace.environment.isReadOnly)
        #expect(workspace.environment.add(name: "FOO", value: "1", isSecure: false, projectID: nil) == nil)
        #expect(workspace.environment.resolvedEntries(forProject: nil) == .success([EnvironmentEntry("FOO", "1")]))
    }

    // MARK: - V21: removing a project, under the tombstone rule

    /// **Row V21, the workspace half, rewritten for the tombstone rule, over
    /// a real database file.** `ProjectRegistry.remove(id:)` (the call
    /// `ProjectChooserSheet` makes) must first tombstone the project's
    /// secure accounts (`onWillRemoveProject`), then the project row's
    /// deletion cascades its variable rows, then the sweep
    /// (`onDidRemoveProject`) deletes exactly those items and clears their
    /// tombstones. The global secure variable's item survives. The Keychain
    /// is never listed.
    ///
    /// Production edit that makes this fail: leave `onWillRemoveProject`
    /// unwired (nothing is tombstoned, so nothing is deleted); or sweep by
    /// listing the Keychain.
    @Test func removingAProjectSweepsItsSecureValues() throws {
        let databaseURL = try makeTempDatabaseURL()
        let secure = FakeSecureValueStore()
        let workspace = try makeDatabaseWorkspace(databaseURL: databaseURL, secure: secure)
        workspace.loadPersistedState()
        guard case .success(let project) = workspace.registry.addProject(folderPath: F.makeTempDirectory(), displayName: "Doomed") else {
            Issue.record("setup: could not add the project")
            return
        }
        #expect(workspace.environment.add(name: "P_TOKEN", value: "project-secret", isSecure: true, projectID: project.id) == nil)
        #expect(workspace.environment.add(name: "KEEP", value: "kept", isSecure: true, projectID: nil) == nil)
        let store = GRDBEnvironmentVariableStore(queue: workspace.database.queue)
        let keep = try #require(try store.loadAll().first { $0.name == "KEEP" }, "premise: the global row is stored")
        try #require(secure.items.count == 2, "premise: both items are in the secure store")

        workspace.registry.remove(id: project.id)

        #expect(secure.items == [keep.id.environmentAccount: "kept"])
        #expect(try store.loadAll().map(\.name) == ["KEEP"])
        #expect(try store.loadTombstones().isEmpty)
    }
}
