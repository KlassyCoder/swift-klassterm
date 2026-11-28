import AppKit
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// Drives `PaneSession`'s lifecycle state machine (P1 plan section 2)
/// entirely through the `ChildProcessPort` seam, via `FakeChildProcessPort`.
/// No test here ever `import`s `SwiftTerm` or sleeps for a real deadline;
/// the termination watchdog and geometry backstop are driven through their
/// internal test hooks (`escalateIfStillTerminating(generation:)`,
/// `spawnBackstopFired()`), and the one real asynchronous hop in this file
/// (the restart-respawn `Task { @MainActor in }`, which has no test hook)
/// is awaited with a bounded `Task.yield()` poll rather than a sleep - see
/// `awaitCondition(_:)` below.
///
/// **Preflight is steered through an injected `CLIExecutableLocator`,
/// never through the process-wide `FlightdeckClaudePath` `UserDefaults`
/// key.** `PaneSession.init(locator:)` takes the locator as a parameter
/// (default: the real one), so `makeSession(port:)` below hands every test
/// session a scripted locator that resolves deterministically against
/// `/bin/ls`, regardless of what (if anything) this machine or a CI runner
/// has installed at the real candidate paths. There is therefore nothing
/// process-wide to mutate and nothing to restore in a `defer`, so this
/// suite is not `.serialized`: `.serialized` only orders tests *within* a
/// suite, and two `.serialized` suites still run concurrently with each
/// other - it was never what made the previous, `UserDefaults`-mutating
/// version of this suite safe. (What actually made it safe was that both
/// suites were `@MainActor` with no `await` inside the override body, so
/// the mutate/restore pair never yielded.) The test exercising a *missing
/// working directory* still uses a locator scripted to succeed, to prove
/// `PaneSession` really does call `CLILaunchPreflight.resolve(...)`
/// (which checks the working directory before ever consulting the locator)
/// rather than skip straight to the port.
@MainActor
@Suite("PaneSession lifecycle")
struct PaneSessionLifecycleTests {

    // MARK: - Fixtures

    /// A `CLIExecutableLocator` scripted to resolve to `/bin/ls`
    /// deterministically - any real executable works, since
    /// `CLILaunchPreflight` only checks `isExecutableFile`, never the
    /// binary's actual identity. Backed by a throwaway `UserDefaults` suite
    /// with no override key ever set, so `resolve()` always falls through to
    /// `candidatePaths`, whose sole entry `isExecutable` always accepts.
    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.lifecycle-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A literal-index subscript that returns `nil` rather than trapping
    /// when `index` is out of `array`'s bounds - a mutation that empties a
    /// fake's recorded array (e.g. `fake.signals`) must fail the following
    /// `try #require` instead of crashing the whole test host and cutting
    /// off the rest of the suite.
    private static func element<T>(_ index: Int, of array: [T]) -> T? {
        array.indices.contains(index) ? array[index] : nil
    }

    private func makeSession(port: FakeChildProcessPort, folderPath: String? = nil) -> PaneSession {
        let identity = PaneIdentity(folderPath: folderPath ?? TestScratch.root.path)
        return PaneSession(identity: identity, port: port, spawnPermitted: true, locator: Self.succeedingLocator())
    }

    /// P2: a restored-from-database (or resume-failed) session, built the
    /// same way `PaneWorkspace.restorePanes()` constructs one -
    /// `claudeSessionID` already set, `initialState:` non-`.idle` so
    /// `attach`/`applyGeometry` never spawn from it on their own (D3).
    private func makeSession(port: FakeChildProcessPort, claudeSessionID: UUID?, initialState: PaneSessionState, folderPath: String? = nil) -> PaneSession {
        let identity = PaneIdentity(folderPath: folderPath ?? TestScratch.root.path)
        return PaneSession(identity: identity, port: port, spawnPermitted: true, claudeSessionID: claudeSessionID, initialState: initialState, locator: Self.succeedingLocator())
    }

    /// Attaches to a laid-out container and delivers a non-zero
    /// `containerDidLayout(size:)`, which is the only production trigger for
    /// `attemptSpawn()` (see the P1 plan's spawn-trigger section - there is
    /// no direct test hook for `attemptSpawn` itself, deliberately, since it
    /// is `private`).
    private func spawn(_ session: PaneSession) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
    }

    /// Polls a condition by yielding the main actor's queue rather than
    /// sleeping for a fixed interval - bounded by iteration count, never by
    /// wall-clock time, so it stays fast and never becomes the flaky
    /// "increase the timeout" kind of test. Used only for the
    /// restart-respawn hop, which (unlike the watchdog/backstop) has no
    /// internal test hook to call directly.
    private func awaitCondition(iterations: Int = 200, _ condition: () -> Bool) async {
        for _ in 0..<iterations {
            if condition() { return }
            await Task.yield()
        }
    }

    // MARK: - Rows LP3 and LP5, WIRED: what attemptSpawn actually builds

    /// A `.codex` pane with a scripted locator, built directly because
    /// `makeSession` takes no `cli:`.
    private func makeCodexSession(
        port: FakeChildProcessPort,
        claudeSessionID: UUID? = nil,
        initialState: PaneSessionState = .idle
    ) -> PaneSession {
        PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: port,
            spawnPermitted: true,
            claudeSessionID: claudeSessionID,
            cli: .codex,
            initialState: initialState,
            locator: Self.succeedingLocator()
        )
    }

    /// **Row LP3, the WIRED half.** `CLILaunchPlanTests` proves the plan
    /// carries no id to persist for a fresh Codex launch. Nothing there
    /// proves `attemptSpawn` then SKIPS the persist rather than unwrapping
    /// the `nil` into an id of its own.
    ///
    /// **The assertion is "the closure was never called", not "nothing was
    /// persisted", and those are different builds.** A closure invoked with
    /// a fabricated id that the store happens to reject would satisfy a
    /// naive "no id ended up stored" check while leaving the fabrication in
    /// place for some later caller to trust. Recording every call and
    /// asserting the record is EMPTY is what distinguishes them.
    ///
    /// Why it matters more than it looks: a fabricated id makes the pane
    /// believe it has a resumable session. The resume then fails with
    /// V-CX5's measured `no rollout found for thread id <uuid>`, naming an
    /// id that never existed anywhere. A wrong value wearing the shape of a
    /// right one.
    ///
    /// Production edit that makes this fail: replace `attemptSpawn`'s
    /// `if claudeSessionID == nil, let mintedSessionID = plan
    /// .sessionIDToPersistBeforeSpawn` with an unconditional call, or mint
    /// a `UUID()` when the plan carries none.
    @Test func aFreshCodexSpawnNeverCallsThePersistClosureAtAll() {
        let codexPort = FakeChildProcessPort()
        codexPort.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        var codexCalls: [UUID] = []
        let codex = makeCodexSession(port: codexPort)
        codex.onSessionIDMinted = { _, sessionID in codexCalls.append(sessionID) }

        spawn(codex)

        // The pane must still START. The skip is about the persist step
        // only, and a build that refused to spawn without an id would pass
        // every assertion below except this one.
        #expect(codex.state == .running)
        #expect(codexPort.startedRequests.count == 1)

        #expect(codexCalls.isEmpty, "a fresh Codex spawn persisted an id Codex never minted: \(codexCalls)")
        #expect(codex.claudeSessionID == nil, "the pane believes it has a session id that names no conversation")

        // The paired positive, in the same test so the two cannot drift: a
        // CLAUDE pane spawned the same way DOES call the closure exactly
        // once with a real minted id. Without it, a build where the closure
        // is simply never wired passes everything above.
        let claudePort = FakeChildProcessPort()
        claudePort.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        var claudeCalls: [UUID] = []
        let claude = makeSession(port: claudePort)
        claude.onSessionIDMinted = { _, sessionID in claudeCalls.append(sessionID) }

        spawn(claude)

        #expect(claudeCalls.count == 1, "the fixture cannot observe a persist call at all, so the Codex assertions above prove nothing")
        #expect(claude.claudeSessionID == claudeCalls.first)
    }

    /// **Row LP5, the WIRED half, and the half that decides whether any
    /// Codex resume works at all.**
    ///
    /// F12 measured that `codex exec resume <id> --sandbox read-only`
    /// fails with `error: unexpected argument '--sandbox' found`, while the
    /// same options placed before `resume` work. Every hook flag Flightdeck
    /// passes is a global option, so if `attemptSpawn` concatenated
    /// `plan.arguments + hookArguments` instead of the other way round,
    /// every Codex resume would fail outright. `CLILaunchPlanTests`
    /// proves only that `resume` leads what the PLAN contributes; nothing
    /// there observes the concatenation.
    ///
    /// Two assertions with different jobs. The first is that a Codex pane
    /// gets CODEX's hook configuration rather than Claude Code's
    /// `--settings` file, which Codex has no flag for and would reject.
    /// The second is structural and holds whatever the values are: the
    /// plan's contribution must be the SUFFIX of the argv. That one is the
    /// real ordering guard, because it stays meaningful under any future
    /// change to either half's contents.
    ///
    /// Production edit that makes either fail: build the argv as
    /// `plan.arguments + hookArguments`; keep passing `--settings` for a
    /// Codex pane.
    @Test func aCodexSpawnPassesCodexsHookFlagsAndPutsThePlansArgumentsLast() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let existingID = UUID()
        let session = makeCodexSession(port: fake, claudeSessionID: existingID, initialState: .dormant)
        session.onNeedsHookListenerPort = { 55_010 }
        defer { HookConfigWriter.remove(paneID: session.id, attempt: 1) }

        session.resume()

        #expect(fake.startedRequests.count == 1) // setup
        let argv = fake.startedRequests.first?.arguments ?? []
        #expect(!argv.isEmpty, "premise: the spawn carried arguments at all, without which both assertions below are vacuous")

        #expect(argv.contains("--dangerously-bypass-hook-trust"), "a Codex pane got no Codex hook configuration: \(argv)")
        #expect(!argv.contains("--settings"), "a Codex pane got Claude Code's settings flag, which Codex has no flag for: \(argv)")

        // The ordering guard, expressed structurally so it survives any
        // change to what either half contains: whatever the plan
        // contributes must sit at the END, after everything the hook
        // configuration contributed.
        let planArguments = CLILaunchPlan.plan(kind: .codex, existingSessionID: existingID).arguments
        #expect(Array(argv.suffix(planArguments.count)) == planArguments, "the plan's arguments are not the argv's suffix, so a global option now follows the subcommand: \(argv)")
    }

    /// The positional half of row LP5, stated in the terms F12 actually
    /// measured: the `resume` SUBCOMMAND must come after every `-c` hook
    /// flag. Separate from the test above because it can only be asserted
    /// once `resume` is genuinely in the argv, and an ordering assertion
    /// over an absent element is the sort of thing that reads as coverage
    /// and is not.
    ///
    /// Production edit that makes this fail: build the argv as
    /// `plan.arguments + hookArguments`, which puts `resume` at index 0 and
    /// every `-c` after it.
    @Test func everyCodexHookFlagPrecedesTheResumeSubcommand() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let existingID = UUID()
        let session = makeCodexSession(port: fake, claudeSessionID: existingID, initialState: .dormant)
        session.onNeedsHookListenerPort = { 55_011 }
        defer { HookConfigWriter.remove(paneID: session.id, attempt: 1) }

        session.resume()

        let argv = try #require(fake.startedRequests.first?.arguments, "premise: the pane spawned")
        let resumeIndex = try #require(argv.firstIndex(of: "resume"), "the argv carries no resume subcommand, so a Codex pane cannot continue its conversation: \(argv)")
        let lastHookFlagIndex = try #require(argv.lastIndex(of: "-c"), "the argv carries no hook flags, so there is no ordering to check: \(argv)")

        #expect(lastHookFlagIndex < resumeIndex, "a hook flag follows the resume subcommand, which codex rejects with 'unexpected argument': \(argv)")
        // Paired positive: the VALUE belonging to the last `-c` also
        // precedes the subcommand. A build that put the flags first but
        // split a flag from its value around `resume` satisfies the index
        // comparison above and still produces an argv codex rejects.
        #expect(lastHookFlagIndex + 1 < resumeIndex, "the last hook flag's value does not precede the subcommand: \(argv)")
    }

    // MARK: - Row LP8: the spawn wires the resolved directory onto PATH

    /// **Row LP8, the WIRED half.** `ChildEnvironmentTests
    /// .theResolvedExecutableDirectoryLeadsThePath` proves the function
    /// prepends what it is given; it says nothing about whether
    /// `attemptSpawn` gives it anything, which is the half that actually
    /// decides whether a Codex pane on an nvm-only machine runs. This
    /// drives a REAL spawn and reads the environment the port was handed.
    ///
    /// The locator is scripted to resolve an nvm-shaped path that does not
    /// exist: `CLILaunchPreflight` only ever asks `isExecutable`, which is
    /// injected here, so the path's reality is irrelevant and its SHAPE is
    /// the whole point. The expected directory is derived by hand in the
    /// test (the literal below) rather than by calling
    /// `deletingLastPathComponent` the way production does, so both sides
    /// have independent provenance.
    ///
    /// Production edit that makes this fail: stop passing
    /// `executableDirectory:` at `attemptSpawn`'s `ChildEnvironment.make`
    /// call, or pass the executable path itself rather than its parent
    /// directory.
    @Test func aSpawnPutsTheResolvedExecutablesOwnDirectoryFirstOnTheChildPath() throws {
        let suiteName = "com.klassconcepts.Flightdeck.tests.lp8-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let resolvedPath = "/H/.nvm/versions/node/v26.5.0/bin/codex"
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in [resolvedPath] },
            isExecutable: { _ in true }
        )

        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: fake,
            spawnPermitted: true,
            cli: .codex,
            locator: locator
        )
        spawn(session)

        let request = try #require(fake.startedRequests.first, "premise: the pane actually spawned")
        #expect(request.executablePath == resolvedPath, "premise: preflight resolved the scripted nvm path")
        let pathEntry = try #require(
            request.environment.first(where: { $0.hasPrefix("PATH=") }),
            "the spawn request carries no PATH at all"
        )
        let directories = String(pathEntry.dropFirst("PATH=".count)).split(separator: ":").map(String.init)

        #expect(directories.first == "/H/.nvm/versions/node/v26.5.0/bin")
        // Paired negative: the executable PATH itself must not be what was
        // prepended. An implementation passing `executablePath` rather than
        // its parent satisfies "something new is at the front" and still
        // leaves `node` unfindable.
        #expect(!directories.contains(resolvedPath))
    }

    // MARK: - Amendment 2, property S10: a standard install reorders nothing

    /// Splits a spawn request's single `PATH=` entry into its ordered
    /// directories. `try #require` rather than a force-unwrap: a spawn that
    /// carried no `PATH` at all must fail the calling test, not kill the
    /// host and take the rest of the suite with it.
    private func spawnedPathDirectories(_ request: ChildSpawnRequest) throws -> [String] {
        let entry = try #require(
            request.environment.first(where: { $0.hasPrefix("PATH=") }),
            "the spawn request carries no PATH at all"
        )
        return String(entry.dropFirst("PATH=".count)).split(separator: ":").map(String.init)
    }

    /// Builds a session whose locator resolves exactly `resolvedPath`,
    /// backed by a throwaway `UserDefaults` suite with no override key, so
    /// `CLIExecutableLocator.resolve()` always falls through to the single
    /// scripted candidate. Modelled on
    /// `aSpawnPutsTheResolvedExecutablesOwnDirectoryFirstOnTheChildPath`'s
    /// own setup; the path's reality is irrelevant because `isExecutable`
    /// is injected.
    private func makeSessionResolving(
        _ resolvedPath: String,
        cli: CLIKind,
        port: FakeChildProcessPort,
        suiteTag: String
    ) throws -> PaneSession {
        let suiteName = "com.klassconcepts.Flightdeck.tests.\(suiteTag).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in [resolvedPath] },
            isExecutable: { _ in true }
        )
        return PaneSession(
            identity: PaneIdentity(folderPath: TestScratch.root.path),
            port: port,
            spawnPermitted: true,
            cli: cli,
            locator: locator
        )
    }

    /// **T-A2-9 (Amendment 2, safety property S10; matrix row PX1). A pane's
    /// child `PATH` never changes the relative order of the seven standard
    /// entries.**
    ///
    /// **Why a spawn test and not only `ChildEnvironmentTests`.** The
    /// defect lives at the CALL SITE, not in the function: `attemptSpawn`
    /// computes `executableDirectory` and passes it on EVERY spawn, both
    /// CLIs, so a pure-function test of `ChildEnvironment.make` alone was
    /// green throughout the whole life of the bug. That is section 4.2a's
    /// own S9 lesson applied again - "the function behaves correctly" and
    /// "the call site reaches it" are different claims.
    ///
    /// **This is not a Codex-only problem, which is why the pair is one
    /// test per CLI.** The reorder follows from WHERE the executable
    /// resolved, never from which CLI resolved it. `/opt/homebrew/bin` is
    /// candidate two of the `.claude` list, so before Amendment 2 a
    /// Homebrew-installed `claude` put `/opt/homebrew/bin` in front of
    /// `<home>/.local/bin` for `node`, `git`, `python` and every user shim
    /// inside that pane.
    ///
    /// **Fixture derivation, and the one real constraint.** `attemptSpawn`
    /// reads the home directory from
    /// `FileManager.default.homeDirectoryForCurrentUser.path` and it is not
    /// injectable, so this test cannot use `/H` the way the pure-function
    /// tests do. Comparing against
    /// `ChildEnvironment.pathEntries(homeDirectory: home)` would normally
    /// be circular provenance; it is not circular here, because
    /// `ChildEnvironmentTests.pathEntriesMatchesPlanLiteralOrder` already
    /// pins that function's full ordered output against an explicit
    /// literal, for exactly this reason. **The two tests together assert
    /// what neither can alone: that the list is right, and that the spawn
    /// emits it unchanged.** Do not delete either as redundant.
    ///
    /// Production edit that makes this fail: restore the unconditional
    /// `pathDirectories.insert(executableDirectory, at: 0)` in
    /// `ChildEnvironment.make`; or make the membership test conditional on
    /// `CLIKind` so only Codex panes get it; or dedup by removing the later
    /// occurrence (which leaves seven entries in the wrong order, caught by
    /// the full-array equality rather than by the count).
    @Test func aClaudeSpawnFromHomebrewLeavesTheStandardPathOrderUntouched() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = try makeSessionResolving(
            "/opt/homebrew/bin/claude",
            cli: .claude,
            port: fake,
            suiteTag: "a2-9-locator"
        )
        // A real hook listener port, so the argv this test inspects is the
        // one production builds rather than an empty one - without it the
        // bypass-flag negative below would hold vacuously for any build.
        session.onNeedsHookListenerPort = { 55_020 }
        defer { HookConfigWriter.remove(paneID: session.id, attempt: 1) }
        spawn(session)

        let request = try #require(fake.startedRequests.first, "premise: the pane actually spawned")
        #expect(request.executablePath == "/opt/homebrew/bin/claude", "premise: preflight resolved the scripted Homebrew path")
        let directories = try spawnedPathDirectories(request)
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        #expect(directories == ChildEnvironment.pathEntries(homeDirectory: home))
        #expect(directories.filter { $0 == "/opt/homebrew/bin" }.count == 1)
        // Cross-CLI negative (T-A2-3's wired half): a Claude pane must
        // never carry Codex's hook-trust flag. `claude` would reject it as
        // an unknown flag, which reads as a dead pane, not as a flag
        // defect. Meaningful only because the listener port above makes
        // this argv a real hook-configured one.
        #expect(!request.arguments.contains("--dangerously-bypass-hook-trust"), "a Claude pane carries Codex's bypass flag: \(request.arguments)")
    }

    /// **T-A2-10 (Amendment 2, safety property S10; matrix row PX2).** The
    /// `.codex` half of the pair, and the worse case of the two:
    /// `/usr/local/bin` is candidate three for Codex and npm's default
    /// prefix, so before Amendment 2 an npm-installed `codex` promoted
    /// `/usr/local/bin` above BOTH `<home>/.local/bin` and
    /// `/opt/homebrew/bin` - on Apple Silicon that outranks every Homebrew
    /// binary with whatever Intel-era or npm-era copy sits there.
    ///
    /// **Why both spawn tests and not one.** The membership test has two
    /// branches at the call site (hit and miss) and two CLIs. The
    /// pre-existing `aSpawnPutsTheResolvedExecutablesOwnDirectoryFirstOnTheChildPath`
    /// covers only (miss, `.codex`). This pair covers (hit, `.claude`) and
    /// (hit, `.codex`). The remaining combination, (miss, `.claude`), is
    /// matrix row PX6 - a legacy `~/.claude/local/claude` install - which
    /// has no machine to be true on today and is recorded rather than
    /// tested.
    ///
    /// Same fixture derivation and the same non-circularity argument as
    /// `aClaudeSpawnFromHomebrewLeavesTheStandardPathOrderUntouched` above.
    ///
    /// Production edit that makes this fail: the same three as T-A2-9. The
    /// CLI-conditional variant ("prepend for Codex only") is the one this
    /// test catches and its Claude sibling does not.
    @Test func aCodexSpawnFromAStandardBinDirectoryLeavesThePathOrderUntouched() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = try makeSessionResolving(
            "/usr/local/bin/codex",
            cli: .codex,
            port: fake,
            suiteTag: "a2-10-locator"
        )
        session.onNeedsHookListenerPort = { 55_021 }
        defer { HookConfigWriter.remove(paneID: session.id, attempt: 1) }
        spawn(session)

        let request = try #require(fake.startedRequests.first, "premise: the pane actually spawned")
        #expect(request.executablePath == "/usr/local/bin/codex", "premise: preflight resolved the scripted npm-prefix path")
        let directories = try spawnedPathDirectories(request)
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        #expect(directories == ChildEnvironment.pathEntries(homeDirectory: home))
        #expect(directories.filter { $0 == "/usr/local/bin" }.count == 1)
        // Paired positive for T-A2-9's negative above: the SAME fixture
        // shape, differing only in `cli:`, does put the flag on the argv.
        // Without this, "no bypass flag on the Claude argv" is compatible
        // with a build that emits the flag for neither CLI - which would
        // silently cost every Codex pane its hooks, its session id, its
        // resume and its attention, with no other observable.
        #expect(request.arguments.contains("--dangerously-bypass-hook-trust"), "a Codex pane lost its hook-trust flag: \(request.arguments)")
    }

    // MARK: - Spawn happy path

    /// Fails if `attemptSpawn()` stops assigning `self.generation = generation`
    /// on a `.started` outcome, or stops calling `applyWindowSize(context:
    /// "post-spawn")` immediately afterward - either edit leaves `generation`
    /// at its initial `0` or leaves `fake.windowSizes` empty even though the
    /// state correctly reads `.running`.
    @Test func spawnHappyPathReachesRunningWithImmediateWinsizeAndGenerationOne() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 4242, childFileDescriptor: 7)]
        let session = makeSession(port: fake)

        spawn(session)

        #expect(fake.startedRequests.count == 1)
        #expect(session.state == .running)
        #expect(session.generation == 1)
        #expect(fake.windowSizes.count == 1)
    }

    // MARK: - Preflight

    /// Fails if the `.forkFailed` branch of `attemptSpawn()`'s switch over
    /// `port.start(request)` stops setting `state = .preflightFailed(...)`,
    /// e.g. if it were merged into the `.alreadyRunning` "no state write"
    /// branch by mistake.
    @Test func forkptyFailureProducesPreflightFailed() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.forkFailed]
        let session = makeSession(port: fake)

        spawn(session)

        #expect(fake.startedRequests.count == 1)
        guard case .preflightFailed(let reason) = session.state else {
            Issue.record("expected preflightFailed, got \(session.state)")
            return
        }
        #expect(reason.contains("forkpty failed"))
    }

    /// Proves `PaneSession` really calls `CLILaunchPreflight.resolve(...)`
    /// rather than skipping straight to `port.start(_:)` - a test supplying
    /// its own inputs to `CLILaunchPreflight` directly (see
    /// `PaneSupportTests`) cannot show this; only entering through
    /// `attemptSpawn()` can. Fails if `attemptSpawn()` stopped calling
    /// `CLILaunchPreflight.resolve(...)` (or called it with the wrong
    /// working directory) and went straight to `port.start(_:)` instead -
    /// `fake.startedRequests` would then be non-empty.
    @Test func attemptSpawnFailsPreflightWhenWorkingDirectoryIsMissing() {
        let fake = FakeChildProcessPort()
        let missingPath = TestScratch.root
            .appendingPathComponent("flightdeck-missing-\(UUID().uuidString)").path
        let session = makeSession(port: fake, folderPath: missingPath)

        spawn(session)

        #expect(fake.startedRequests.isEmpty)
        guard case .preflightFailed(let reason) = session.state else {
            Issue.record("expected preflightFailed, got \(session.state)")
            return
        }
        #expect(reason.contains("does not exist"))
    }

    // MARK: - Termination

    /// Fails if the "child exited on its own" branch of `handleTermination`
    /// stops writing `state = .exited(rawWaitStatus:)`, or if it folded the
    /// non-nil case into `.ioError`.
    @Test func naturalExitWithARawStatusProducesExited() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.state == .running)

        fake.simulateTermination(generation: 1, rawWaitStatus: 512)

        #expect(session.state == .exited(rawWaitStatus: 512))
    }

    /// Invariant 5. Fails if `handleTermination` folds a `nil` `rawWaitStatus`
    /// into `.exited(rawWaitStatus: 0)` instead of `.ioError` - the explicit
    /// inequality check makes that exact confusion fail loudly rather than
    /// merely leaving `#expect(state == .ioError)` to fail for an unclear
    /// reason.
    @Test func nilExitCodeProducesIoErrorNotExitedZero() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.state == .running)

        fake.simulateTermination(generation: 1, rawWaitStatus: nil)

        #expect(session.state == .ioError)
        #expect(session.state != .exited(rawWaitStatus: 0))
    }

    /// Invariant 4. Uses a termination for a generation the session has
    /// already superseded (via a completed restart), not an arbitrary
    /// unused number - the point is that a stray/duplicate termination for
    /// the *old* `LocalProcess` must not clobber the *new* one's state.
    /// Fails if `handleTermination` drops or weakens its
    /// `guard terminatedGeneration == generation else { return }` check.
    @Test func terminationForASupersededGenerationIsDropped() async {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.generation == 1)

        session.restart()
        fake.startOutcomes = [.started(generation: 2, pid: 2, childFileDescriptor: 6)]
        fake.simulateTermination(generation: 1, rawWaitStatus: 0) // gen 1 -> respawn scheduled

        await awaitCondition { session.generation == 2 }
        // Positive proof the setup really reached generation 2 before the
        // stray termination below is applied.
        #expect(session.state == .running)
        #expect(session.generation == 2)

        // A stray/duplicate termination for the now-superseded generation 1
        // (e.g. a slow delegate callback racing the respawn) must be
        // dropped, not acted on.
        fake.simulateTermination(generation: 1, rawWaitStatus: 42)

        #expect(session.state == .running)
        #expect(session.state != .exited(rawWaitStatus: 42))
        #expect(session.generation == 2)
    }

    // MARK: - Restart

    /// Invariant 7's SIGTERM half, plus the "no second start until the
    /// termination lands" ordering. Fails if `restart()` over `.running`
    /// stopped calling `signalGroup(SIGTERM)`, or if the `.restart` branch
    /// of `handleTermination` called `attemptSpawn()` synchronously instead
    /// of through `Task { @MainActor in }` - the assertion immediately after
    /// `simulateTermination` (before the yield loop) is what catches a
    /// synchronous call, since it would already show 2 started requests at
    /// that point.
    @Test func restartOverALiveChildSignalsTheGroupThenRespawnsExactlyOnceAfterTerminationLands() async throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.state == .running)
        #expect(session.generation == 1)

        session.restart()

        #expect(session.state == .terminating(intent: .restart))
        #expect(fake.signals.count == 1)
        let firstSignal = try #require(fake.signals.first, "premise: exactly one signal was recorded")
        #expect(firstSignal.signal == SIGTERM)
        #expect(firstSignal.generation == 1)
        #expect(fake.startedRequests.count == 1)

        fake.startOutcomes = [.started(generation: 2, pid: 2, childFileDescriptor: 6)]
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)

        // Must NOT have respawned synchronously.
        #expect(fake.startedRequests.count == 1)

        await awaitCondition { fake.startedRequests.count == 2 }

        #expect(fake.startedRequests.count == 2)
        #expect(session.state == .running)
        #expect(session.generation == 2)
    }

    /// Invariant 1, exercised through the real restart-respawn path (not a
    /// direct call to the private `attemptSpawn()`): when the port reports
    /// `.alreadyRunning`, `attemptSpawn()` must write no state at all. Fails
    /// if the `.alreadyRunning` case of `attemptSpawn()`'s switch started
    /// writing `state = .running` or bumping `generation` the way `.started`
    /// does.
    @Test func alreadyRunningOutcomeWritesNoState() async {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        session.restart()
        #expect(session.state == .terminating(intent: .restart))

        fake.startOutcomes = [.alreadyRunning]
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)

        // Positive proof the respawn attempt actually happened (setup
        // worked) before asserting it changed nothing.
        await awaitCondition { fake.startedRequests.count == 2 }
        #expect(fake.startedRequests.count == 2)

        #expect(session.state == .terminating(intent: .restart))
        #expect(session.generation == 1)
    }

    /// F1. The re-arm this test used to prove for was deleted: it certified
    /// wrong behaviour, since the watchdog it re-armed targeted whatever
    /// generation the port currently considers live, never the generation
    /// whose termination just landed - exactly the "signal a pid this
    /// session's generation does not own" hazard the generation gate exists
    /// to prevent, one hop downstream. This branch is unreachable with the
    /// real port (`SwiftTermChildProcessPort` clears `liveGeneration` before
    /// forwarding a termination), so this test can only reach it through
    /// `FakeChildProcessPort`, which can report `.alreadyRunning` on the
    /// respawn hop regardless of what actually happened. Fails if
    /// `attemptSpawn()`'s `.alreadyRunning` branch started arming a
    /// termination watchdog again, or started writing to `state`/
    /// `generation`.
    @Test func alreadyRunningWhileTerminatingIsLoggedWithNoSignalAndNoStateWrite() async {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        session.restart()
        #expect(session.state == .terminating(intent: .restart)) // setup
        #expect(fake.signals.count == 1) // setup: restart()'s SIGTERM

        fake.startOutcomes = [.alreadyRunning]
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)

        await awaitCondition { fake.startedRequests.count == 2 }

        // The respawn attempt reported `.alreadyRunning`: no additional
        // signal is sent (the deleted re-arm was the only thing that would
        // have led to one), the session is parked in `.terminating` with no
        // live generation left to act on, and `generation` is untouched.
        #expect(fake.signals.count == 1)
        #expect(session.state == .terminating(intent: .restart))
        #expect(session.generation == 1)
    }

    // MARK: - Close

    /// Fails if the `.close` branch of `handleTermination` stops setting
    /// `state = .closed`, or if `close()`/`restart()` stopped refusing to
    /// act once `state == .closed` (transition 21).
    @Test func closeSignalsThenReachesClosedAndRefusesFurtherRestarts() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)

        session.close()
        #expect(session.state == .terminating(intent: .close))
        #expect(fake.signals.count == 1)
        let firstSignal = try #require(fake.signals.first, "premise: exactly one signal was recorded")
        #expect(firstSignal.signal == SIGTERM)

        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(session.state == .closed)

        session.restart()
        #expect(session.state == .closed)
        #expect(fake.startedRequests.count == 1)
    }

    /// F6. A termination delivered while `state` is already `.closed` (the
    /// documented race: `terminateForApplicationQuit()`'s `killpg(SIGTERM)`
    /// can kill the child fast enough that the exit event is already
    /// enqueued on the main queue before `LocalProcess.terminate()` cancels
    /// its own exit monitor, so the delivery lands after `.closed` is
    /// already current) must not flip `.closed` back to `.exited`/
    /// `.ioError` - `.closed` is terminal (transition 21), and accepting a
    /// state write here would let `restart()` stop refusing afterward.
    /// Fails if `handleTermination`'s non-`.terminating` branch were still a
    /// bare `default:` that writes `.exited`/`.ioError` for ANY state other
    /// than `.terminating`, instead of being narrowed to `case .running:`.
    @Test func terminationDeliveredWhileAlreadyClosedDoesNotReopenTheState() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)

        session.close()
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(session.state == .closed) // setup

        // A second, stray termination for the same generation - simulating
        // the documented quit-time race - arrives after `.closed` is
        // already reached.
        fake.simulateTermination(generation: 1, rawWaitStatus: 42)

        #expect(session.state == .closed)
        session.restart()
        #expect(session.state == .closed)
        #expect(fake.startedRequests.count == 1)
    }

    // MARK: - Restart before first layout

    /// D4: `restart()` from `.idle`/`.awaitingGeometry` must be a no-op, not
    /// a direct spawn. Fails if `restart()`'s `.idle`/`.awaitingGeometry`
    /// case were folded back into the `.preflightFailed`/`.exited`/`.ioError`
    /// "no live child - spawn directly" branch, e.g. by widening that case's
    /// pattern to `.idle, .awaitingGeometry, .preflightFailed, .exited,
    /// .ioError` the way it read before this fix - `fake.startedRequests`
    /// would then be non-empty and `state` would move to `.running`/
    /// `.preflightFailed` instead of staying `.awaitingGeometry`.
    @Test func restartBeforeFirstLayoutIsANoOp() {
        let fake = FakeChildProcessPort()
        let session = makeSession(port: fake)
        #expect(session.state == .idle)

        session.restart()
        #expect(session.state == .idle)
        #expect(fake.startedRequests.isEmpty)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        #expect(session.state == .awaitingGeometry)

        session.restart()
        #expect(session.state == .awaitingGeometry)
        #expect(fake.startedRequests.isEmpty)
    }

    // MARK: - SIGTERM-ignorer escalation

    /// Invariant 7's SIGKILL half. `fake.signalProcessGroup` deliberately
    /// leaves `isRunning == true` after the SIGTERM (see its doc comment),
    /// simulating a child that ignores the signal, then the watchdog's
    /// internal test hook is called directly instead of sleeping for the
    /// real grace interval. Fails if `escalateIfStillTerminating` stopped
    /// calling `signalGroup(SIGKILL)`, or if a future edit changed that call
    /// back to `signalGroup(SIGTERM)` (a second SIGTERM, not an escalation) -
    /// the exact-signal assertion on `fake.signals[1].signal` catches that
    /// specifically.
    @Test func sigtermIgnorerEscalatesToSigkillOnTheSameGeneration() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)

        session.close()
        #expect(fake.signals.count == 1)
        #expect(fake.isRunning) // the fake deliberately did not stop the "child"

        session.escalateIfStillTerminating(generation: 1)

        #expect(fake.signals.count == 2)
        let secondSignal = try #require(Self.element(1, of: fake.signals), "premise: a second signal was recorded")
        #expect(secondSignal.signal == SIGKILL)
        #expect(secondSignal.generation == 1)
        #expect(session.state == .terminating(intent: .close))
    }

    /// Fails if `escalateIfStillTerminating` dropped its
    /// `generation == self.generation` guard - a watchdog task armed for an
    /// old generation must not be able to SIGKILL whatever the session now
    /// considers current.
    @Test func escalateIfStillTerminatingIgnoresASupersededGeneration() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)

        session.close()
        #expect(fake.signals.count == 1) // setup: one SIGTERM recorded

        session.escalateIfStillTerminating(generation: 999)

        #expect(fake.signals.count == 1)
    }

    // MARK: - Winsize gating

    /// Fails if `applyWindowSize(context:)` drops the
    /// `port.childFileDescriptor >= 0` half of its guard (leaving only
    /// `port.isRunning`) - a stale fd left over from a natural exit (see
    /// `SwiftTermChildProcessPort`'s `childStopped()`/`childfd` comment)
    /// would then get ioctl'd.
    @Test func winsizeIsSuppressedWhenChildFileDescriptorIsNegativeOne() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(fake.windowSizes.count == 1) // post-spawn winsize, setup proof

        fake.childFileDescriptor = -1
        session.applyWindowSize(context: "test-suppressed")
        #expect(fake.windowSizes.count == 1) // unchanged: suppressed

        fake.childFileDescriptor = 5
        session.applyWindowSize(context: "test-restored")
        #expect(fake.windowSizes.count == 2) // positive proof the gate reopens
    }

    /// F7. Fails if `applyWindowSize(context:)` dropped its `if result == 0`
    /// guard around updating `lastWindowSize` - `FakeChildProcessPort.setWindowSize`
    /// returns 0 unconditionally by default, so this is the only test that
    /// can discriminate the guard's removal.
    @Test func failedWindowSizeIoctlDoesNotUpdateLastWindowSize() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        let recordedBeforeFailure = session.lastWindowSize
        #expect(recordedBeforeFailure != nil) // setup: post-spawn winsize succeeded

        fake.windowSizeResult = -1
        session.applyWindowSize(context: "test-failed-ioctl")

        #expect(fake.windowSizes.count == 2) // the attempt still happened
        #expect(session.lastWindowSize?.cols == recordedBeforeFailure?.cols)
        #expect(session.lastWindowSize?.rows == recordedBeforeFailure?.rows)
    }

    /// This test's `spawn(_:)` helper attaches to a bare, never-laid-out
    /// `NSView`, so `terminalView.bounds` is `.zero` and SwiftTerm reports
    /// its unlaid-out default (80x25, 0x0 device pixels) - `ws_col > 0`/
    /// `ws_row > 0` below pass on that default, not on real geometry, and
    /// the pixel fields are never asserted at all. What this test actually
    /// proves is narrower than it looks: `currentWindowSize()` reads SOME
    /// positive `cols`/`rows` and `session.lastWindowSize` mirrors exactly
    /// what was recorded on the fake. `PaneContainerViewTests.postSpawnWinsizeReflectsRealLaidOutGeometryNotSwiftTermsDefault`
    /// is the test that actually closes the gap CLAUDE.md names ("A
    /// `currentWindowSize()` returning an all-zero `winsize` ... passes the
    /// entire suite.") - it spawns behind a real AppKit layout pass at a
    /// known size and asserts non-zero pixel fields and a non-default
    /// column count, which this test structurally cannot do.
    @Test func postSpawnWinsizeHasNonZeroRowsAndColsAndMatchesLastWindowSize() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)

        #expect(fake.windowSizes.count == 1)
        let size = try #require(fake.windowSizes.first, "premise: exactly one winsize was recorded")
        #expect(size.ws_col > 0)
        #expect(size.ws_row > 0)

        let recorded = session.lastWindowSize
        #expect(recorded != nil)
        #expect(recorded?.cols == Int(size.ws_col))
        #expect(recorded?.rows == Int(size.ws_row))
    }

    // MARK: - Bytes out: the three-way send split (P5.1)

    /// F4, renamed at P5.1 (`sendToChild` -> `sendFromKeyboard`, intent
    /// unchanged). Fails if `PaneSession+TerminalViewDelegate`'s
    /// `send(source:data:)` stopped forwarding to `sendFromKeyboard(_:)` and
    /// called `port.send(data:)` directly again instead, or if
    /// `sendFromKeyboard` itself stopped writing. The delegate method
    /// itself cannot be tested from this file - it names `TerminalView`,
    /// which no file in this target imports - so this covers everything on
    /// the keystroke path except that one-line forward.
    @Test func sendFromKeyboardForwardsBytesToThePort() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)

        let bytes = ArraySlice(Array("hello".utf8))
        session.sendFromKeyboard(bytes)

        #expect(fake.sentData.count == 1)
        #expect(fake.sentData.first == Array(bytes))
    }

    /// **Property S1.5.** `sendProgrammatically` (bracketed paste, P8's
    /// `Workstream_send`; no caller yet) writes the bytes and does NOT
    /// discharge: a script injecting text is not a human attending to the
    /// pane. Both halves asserted so the property cannot be "fixed" by
    /// dropping the write. Falsifying edits: add
    /// `dischargeAttention(reason: .keystroke)` to it (`.needsYou` lost,
    /// ledger reads `.keystroke`); delete `port.send` (nothing delivered).
    @Test func sendProgrammaticallyForwardsBytesWithoutDischarging() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup
        let since = try #require(session.attentionSignal.needsYouSince)

        let bytes = ArraySlice(Array("pasted text\n".utf8))
        session.sendProgrammatically(bytes)

        #expect(fake.sentData == [Array(bytes)])
        #expect(session.attention == .needsYou)
        #expect(session.attentionSignal.needsYouSince == since)
        #expect(session.lastDischargeReason == nil)
    }

    /// **Property S1.6, the `PaneSession` half.** `sendEmulatorReport`
    /// (the emulator answering the child: focus reports, mouse reports,
    /// device responses) writes the bytes and does NOT discharge. The
    /// routing half - that `FlightdeckTerminalView` actually sends the
    /// emulator funnel here rather than to the delegate - is
    /// `SendSplitTests`. Falsifying edits: add a discharge here; delete
    /// `port.send`.
    @Test func sendEmulatorReportForwardsBytesWithoutDischarging() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup
        let since = try #require(session.attentionSignal.needsYouSince)

        // `ESC[I`, the focus-in report: 0x1B 0x5B 0x49.
        let bytes = ArraySlice<UInt8>([0x1B, 0x5B, 0x49])
        session.sendEmulatorReport(bytes)

        #expect(fake.sentData == [Array(bytes)])
        #expect(session.attention == .needsYou)
        #expect(session.attentionSignal.needsYouSince == since)
        #expect(session.lastDischargeReason == nil)
    }

    // MARK: - Geometry backstop

    /// T3: exercises `spawnBackstopFired()` directly - the geometry
    /// backstop is otherwise never driven by any test in this suite despite
    /// this suite's own header comment claiming it is. Fails if
    /// `spawnBackstopFired()` stopped calling `attemptSpawn()` when `state
    /// == .awaitingGeometry`.
    @Test func geometryBackstopFiringWhileAwaitingGeometrySpawns() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        #expect(session.state == .awaitingGeometry)

        session.spawnBackstopFired()

        #expect(fake.startedRequests.count == 1)
        #expect(session.state == .running)
    }

    /// The backstop must be a no-op once real layout already spawned -
    /// fails if `spawnBackstopFired()` dropped its `state ==
    /// .awaitingGeometry` guard, which would let a late-firing backstop
    /// spawn a second time over an already-running child.
    @Test func geometryBackstopFiringAfterRealLayoutAlreadySpawnedIsANoOp() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.state == .running)

        session.spawnBackstopFired()

        #expect(fake.startedRequests.count == 1)
        #expect(session.state == .running)
    }

    /// F2. Both tests above call `spawnBackstopFired()` directly, which
    /// proves the backstop's firing behaviour but nothing about whether
    /// `attach(to:)` ever arms it - deleting `armGeometryBackstop()` from
    /// `attach(to:)`'s `.idle` case would leave both of them, and every
    /// other test in this target, green. Fails if that call were deleted
    /// (backstop never arms after `attach` from `.idle`), or if
    /// `containerDidLayout(size:)` stopped cancelling and nilling it once
    /// real geometry arrives (backstop would stay armed, and a late real
    /// timer firing after a real spawn could spawn a second time).
    @Test func attachFromIdleArmsTheGeometryBackstopAndLayoutClearsIt() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        #expect(!session.hasArmedGeometryBackstopForTesting) // setup: nothing armed yet

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)

        #expect(session.state == .awaitingGeometry)
        #expect(session.hasArmedGeometryBackstopForTesting)

        session.containerDidLayout(size: container.bounds.size)

        #expect(session.state == .running)
        #expect(!session.hasArmedGeometryBackstopForTesting)
    }

    // MARK: - Untested attemptSpawn branches (T4)

    /// Fails if the `.refusedUnderTestHost` case of `attemptSpawn()`'s
    /// switch over `port.start(request)` stopped setting
    /// `state = .preflightFailed(...)`, e.g. if it were folded into the
    /// `.alreadyRunning` "no state write" branch by mistake.
    @Test func refusedUnderTestHostOutcomeProducesPreflightFailed() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.refusedUnderTestHost]
        let session = makeSession(port: fake)

        spawn(session)

        #expect(fake.startedRequests.count == 1)
        guard case .preflightFailed(let reason) = session.state else {
            Issue.record("expected preflightFailed, got \(session.state)")
            return
        }
        #expect(reason.contains("test host"))
    }

    /// Fails if `attemptSpawn()`'s `guard spawnPermitted else { ... }` were
    /// dropped, which would let a session built with `spawnPermitted: false`
    /// (as `ConsoleModel` builds every session under the real test host,
    /// independent of `SwiftTermChildProcessPort`'s own unconditional
    /// refusal - invariant 9) reach `port.start(_:)` anyway.
    @Test func spawnNotPermittedNeverReachesThePort() {
        let fake = FakeChildProcessPort()
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: false, locator: Self.succeedingLocator())

        spawn(session)

        #expect(fake.startedRequests.isEmpty)
        #expect(session.state == .awaitingGeometry)
    }

    // MARK: - Application quit (T1)

    /// T1: `FakeChildProcessPort.terminateForQuitCount` was incremented by
    /// `terminateForApplicationQuit()` but read by no test - deleting
    /// `port.terminateForApplicationQuit()`, or the `signalGroup(SIGTERM)`
    /// call above it, or the `state = .closed` assignment, would leave the
    /// whole suite green. Quitting with a child live is a named requirement
    /// (recovery matrix, "app quit with a child live"); this asserts all
    /// three effects of `terminateForApplicationQuit()`.
    @Test func terminateForApplicationQuitSignalsThenTerminatesThePortAndClosesTheState() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.state == .running)

        session.terminateForApplicationQuit()

        #expect(fake.signals.count == 1)
        let firstSignal = try #require(fake.signals.first, "premise: exactly one signal was recorded")
        #expect(firstSignal.signal == SIGTERM)
        #expect(fake.terminateForQuitCount == 1)
        #expect(session.state == .closed)
    }

    // MARK: - P2: session id / --session-id vs --resume (property P6)

    /// **Property P6, the single highest-value new test in this suite.**
    /// Falsifying edit: revert `CLILaunchPlan.plan(kind:existingSessionID:)`
    /// to always build `.fresh`, or give `CLILaunchPlan` a "retry fresh
    /// with the same id" branch that reuses a non-nil stored id with
    /// `--session-id`. Drives a session through a REAL spawn (mint,
    /// `--session-id`), a natural exit, and `restart()` (the pane-restarted-
    /// after-its-child-exited path, matrix row 18) - and asserts the SECOND
    /// launch used `["--resume", <same id>]` and NEVER `["--session-id", ...]`.
    /// `--session-id` with an already-used id fails hard in the same cwd and
    /// silently duplicates the transcript from a different one (P2 plan
    /// §0.1) - this test is what stands between the app and either outcome.
    @Test func restartAfterExitUsesResumeWithTheSameIdNeverSessionIdAgain() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        var mintedID: UUID?
        let session = makeSession(port: fake)
        session.onSessionIDMinted = { _, sessionID in mintedID = sessionID }

        spawn(session)

        #expect(fake.startedRequests.count == 1)
        let firstArguments = try #require(fake.startedRequests.first, "premise: exactly one start request was recorded").arguments
        #expect(firstArguments.first == "--session-id")
        #expect(mintedID != nil)
        guard let id = mintedID else {
            Issue.record("expected onSessionIDMinted to have set mintedID")
            return
        }
        #expect(firstArguments == ["--session-id", id.uuidString])
        #expect(session.claudeSessionID == id)

        // The child exits naturally (not a signalled close/restart) - the
        // ordinary "pane restarted after its child exited" path.
        fake.startOutcomes = [.started(generation: 2, pid: 2, childFileDescriptor: 6)]
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        #expect(session.state == .exited(rawWaitStatus: 0)) // setup: reached a clearer state

        session.restart()

        #expect(fake.startedRequests.count == 2)
        let secondArguments = try #require(Self.element(1, of: fake.startedRequests), "premise: a second start request was recorded").arguments
        #expect(secondArguments == ["--resume", id.uuidString])
        #expect(!secondArguments.contains("--session-id"))
        // The id itself never changed across the restart (verified fact,
        // P2 plan §0.1: plain `--resume` never mints or changes the id).
        #expect(session.claudeSessionID == id)
    }

    // MARK: - P2: persist before spawn (property P7)

    /// **Property P7.** Falsifying edit: reorder `attemptSpawn()` so
    /// `port.start(request)` runs BEFORE `onSessionIDMinted` is called (or
    /// remove the `do`/`catch` around the mint-and-persist call entirely,
    /// spawning regardless of whether the persist succeeded). A store
    /// double that throws on the session-id write must leave the session
    /// `.preflightFailed` with `port.startedRequests` completely EMPTY - a
    /// child that starts before its id is durably recorded is an
    /// unresumable pane that looks perfectly healthy (matrix row 20), which
    /// this test is what rules out.
    @Test func aThrowingSessionIDPersistNeverSpawnsAChild() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        struct PersistFailure: Error {}
        session.onSessionIDMinted = { _, _ in throw PersistFailure() }

        spawn(session)

        #expect(fake.startedRequests.isEmpty)
        guard case .preflightFailed(let reason) = session.state else {
            Issue.record("expected preflightFailed, got \(session.state)")
            return
        }
        #expect(reason.contains("session id"))
        // The id was never adopted either - a session whose persist failed
        // must not silently believe it minted one, or a LATER spawn attempt
        // would skip minting and go straight to `.resume` with an id that
        // was never actually recorded.
        #expect(session.claudeSessionID == nil)
    }

    // MARK: - P2: resume() is idempotent by state (property P5, partial)

    /// **Property P5's `PaneSession`-level half.** Falsifying edit: drop
    /// `resume()`'s `switch state { case .dormant, .resumeFailed: ... }`
    /// guard, or widen it to fire from `.running` too. Calling `resume()`
    /// TWICE on a `.dormant` session must spawn exactly once: the first call
    /// moves `state` to `.running` (synchronously, since the fake's
    /// `.started` outcome resolves immediately), so the second call falls
    /// into the `default:` no-op branch and logs rather than spawning again.
    ///
    /// **Known, accepted partial gap (P2 plan §B, property P5):** this
    /// proves ONLY `PaneSession`'s own guard. The SECOND, independent gate -
    /// `SwiftTermChildProcessPort.start`'s own `if running { return
    /// .alreadyRunning }` - is not reproducible here: `FakeChildProcessPort
    /// .start(_:)` always honours whatever `startOutcomes` (or its
    /// auto-incrementing default) says, regardless of `isRunning`, so a
    /// hypothetical future bug that removed `PaneSession`'s own guard while
    /// leaving the real port's guard intact would NOT be caught by any test
    /// in this file. Recorded here rather than papered over with a test that
    /// would only look like coverage.
    @Test func resumeCalledTwiceOnADormantSessionSpawnsExactlyOnce() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let existingID = UUID()
        let session = makeSession(port: fake, claudeSessionID: existingID, initialState: .dormant)
        #expect(session.state == .dormant) // setup

        session.resume()
        #expect(session.state == .running)
        #expect(fake.startedRequests.count == 1)

        session.resume()

        #expect(fake.startedRequests.count == 1)
        #expect(session.state == .running)
    }

    /// `resume()` on a `.dormant` session builds a `.resume` plan from the
    /// ALREADY-SET id, not a freshly minted one - `--resume`, never
    /// `--session-id`, and `onSessionIDMinted` is never invoked at all (no
    /// new id to persist).
    @Test func resumeFromDormantUsesTheExistingIdAndNeverMintsANewOne() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let existingID = UUID()
        var mintCallCount = 0
        let session = makeSession(port: fake, claudeSessionID: existingID, initialState: .dormant)
        session.onSessionIDMinted = { _, _ in mintCallCount += 1 }

        session.resume()

        #expect(fake.startedRequests.count == 1)
        let firstRequest = try #require(fake.startedRequests.first, "premise: exactly one start request was recorded")
        #expect(firstRequest.arguments == ["--resume", existingID.uuidString])
        #expect(mintCallCount == 0)
        #expect(session.claudeSessionID == existingID)
        #expect(session.state == .running)
    }

    // MARK: - P2: every bad state has a clearer (property P10)

    /// From `.dormant`, `resume()` reaches `.running`.
    @Test func dormantIsClearedByResumeReachingRunning() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake, claudeSessionID: UUID(), initialState: .dormant)
        #expect(session.state == .dormant) // setup

        session.resume()

        #expect(session.state == .running)
    }

    /// From `.resumeFailed`, `resume()` (try the same id again) reaches
    /// `.running` too - a transient failure (e.g. `~/.claude` on a
    /// not-yet-mounted volume) can genuinely succeed on a second attempt,
    /// per `resume()`'s own doc comment.
    @Test func resumeFailedIsClearedByResumeReachingRunning() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let sessionID = UUID()
        let session = makeSession(port: fake, claudeSessionID: sessionID, initialState: .resumeFailed(sessionID: sessionID, rawWaitStatus: 1))
        #expect(session.state == .resumeFailed(sessionID: sessionID, rawWaitStatus: 1)) // setup

        session.resume()

        #expect(session.state == .running)
        #expect(fake.startedRequests.count == 1)
        let firstRequest = try #require(fake.startedRequests.first, "premise: exactly one start request was recorded")
        #expect(firstRequest.arguments == ["--resume", sessionID.uuidString])
    }

    /// From `.resumeFailed`, `startFreshSession()` mints and persists a
    /// DIFFERENT id, then reaches `.running` with `--session-id`. Falsifying
    /// edit: `startFreshSession()` forgetting to clear `claudeSessionID`
    /// before calling `attemptSpawn()` - `CLILaunchPlan.plan` would then
    /// see the OLD (known-bad) id and build `.resume` again, wedging the
    /// pane on the exact id that just failed.
    @Test func startFreshSessionFromResumeFailedMintsADifferentIdAndReachesRunning() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let oldID = UUID()
        var mintedID: UUID?
        let session = makeSession(port: fake, claudeSessionID: oldID, initialState: .resumeFailed(sessionID: oldID, rawWaitStatus: 1))
        session.onSessionIDMinted = { _, sessionID in mintedID = sessionID }

        session.startFreshSession()

        #expect(session.state == .running)
        #expect(mintedID != nil)
        let newID = try #require(mintedID, "premise: a fresh id was minted")
        #expect(newID != oldID)
        #expect(session.claudeSessionID == newID)
        let firstRequest = try #require(fake.startedRequests.first, "premise: exactly one start request was recorded")
        #expect(firstRequest.arguments == ["--session-id", newID.uuidString])
    }

    /// **F7 (P2 review).** Falsifying edit: revert `startFreshSession()` to
    /// clear `claudeSessionID` directly (`claudeSessionID = nil`) BEFORE
    /// calling `attemptSpawn()`, instead of setting `wantsFreshSession` and
    /// clearing only once `attemptSpawn()` confirms preflight has passed.
    /// With that revert, a preflight failure (the working directory is
    /// gone) would leave `claudeSessionID` `nil` IN MEMORY while the
    /// database still holds the old id - `DormantPaneView` would have
    /// nothing to render, and the next successful resume/restart would mint
    /// a NEW id over a database row this clear was never actually persisted
    /// to, silently discarding the prior conversation.
    @Test func startFreshSessionPreservesTheOldIdWhenPreflightFails() {
        let fake = FakeChildProcessPort()
        let missingPath = TestScratch.root
            .appendingPathComponent("flightdeck-missing-\(UUID().uuidString)").path
        let oldID = UUID()
        let session = makeSession(port: fake, claudeSessionID: oldID, initialState: .resumeFailed(sessionID: oldID, rawWaitStatus: 1), folderPath: missingPath)
        #expect(session.claudeSessionID == oldID) // setup

        session.startFreshSession()

        #expect(fake.startedRequests.isEmpty)
        guard case .preflightFailed = session.state else {
            Issue.record("expected preflightFailed, got \(session.state)")
            return
        }
        #expect(session.claudeSessionID == oldID)
    }

    // MARK: - P2: .dormant never spawns from attach/applyGeometry

    /// D3: a restored `.dormant` pane must NOT spawn just because it was
    /// attached or handed a geometry broadcast - only an explicit
    /// `resume()`/`startFreshSession()` may leave this state. Falsifying
    /// edit: `attach(to:)`'s `switch state` gaining a `.dormant` case that
    /// arms the geometry backstop the way `.idle` does, or `applyGeometry
    /// (size:)`'s `.idle, .awaitingGeometry` case widened to include
    /// `.dormant`.
    @Test func dormantPaneDoesNotSpawnOnAttachOrGeometryBroadcast() {
        let fake = FakeChildProcessPort()
        let session = makeSession(port: fake, claudeSessionID: UUID(), initialState: .dormant)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        session.applyGeometry(size: CGSize(width: 800, height: 600))

        #expect(fake.startedRequests.isEmpty)
        #expect(session.state == .dormant)
    }

    // MARK: - P2: resume-failure classification (property P13, bounded)

    /// A `.resume`-intent generation that exits non-zero WITHIN the window
    /// is classified `.resumeFailed`, carrying the id and raw status.
    @Test func aFastNonZeroExitAfterAResumeLaunchIsClassifiedAsResumeFailed() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let existingID = UUID()
        let session = makeSession(port: fake, claudeSessionID: existingID, initialState: .dormant)
        session.resume()
        #expect(session.state == .running) // setup: real spawn happened

        fake.simulateTermination(generation: 1, rawWaitStatus: 1)

        #expect(session.state == .resumeFailed(sessionID: existingID, rawWaitStatus: 1))
    }

    /// Positive/negative pairing for the classification's exclusions
    /// (`resumeFailureWindow`'s own doc comment): a ZERO wait status within
    /// the window is deliberately excluded - a clean, fast exit is not a
    /// resume failure by any reading. Fails if the `rawWaitStatus != 0`
    /// guard in `handleTermination`'s classification were dropped.
    @Test func aZeroStatusExitAfterAResumeLaunchIsOrdinaryExitedNotResumeFailed() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let existingID = UUID()
        let session = makeSession(port: fake, claudeSessionID: existingID, initialState: .dormant)
        session.resume()
        #expect(session.state == .running)

        fake.simulateTermination(generation: 1, rawWaitStatus: 0)

        #expect(session.state == .exited(rawWaitStatus: 0))
    }

    /// The OTHER exclusion: a `.fresh`-intent (not `.resume`) generation's
    /// fast non-zero exit is an ordinary `.exited`, never `.resumeFailed` -
    /// `lastLaunchWasResume` must gate the classification, not merely the
    /// timing window. Fails if `handleTermination`'s classification dropped
    /// the `lastLaunchWasResume` check and classified ANY fast non-zero exit
    /// as a resume failure regardless of how the child was launched.
    @Test func aFastNonZeroExitAfterAFreshLaunchIsOrdinaryExitedNotResumeFailed() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake) // fresh: claudeSessionID starts nil
        spawn(session)
        #expect(session.state == .running)

        fake.simulateTermination(generation: 1, rawWaitStatus: 1)

        #expect(session.state == .exited(rawWaitStatus: 1))
    }

    /// The window's upper edge, exercised with a REAL (short) wait rather
    /// than a mocked clock - `resumeFailureWindow` is a fixed `static let`,
    /// not injectable, so this is the one test in this suite that pays a
    /// real-time cost (~3.2s) for a property nothing else here can reach.
    /// Fails if `resumeFailureWindow` were widened past this test's margin,
    /// or if the `Date().timeIntervalSince(spawnedAt) < resumeFailureWindow`
    /// comparison in `handleTermination` were dropped (which would classify
    /// EVERY resume-intent failure as `.resumeFailed` regardless of how long
    /// the child had been running).
    @Test func aResumeIntentExitAfterTheWindowHasElapsedIsOrdinaryExitedNotResumeFailed() async throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let existingID = UUID()
        let session = makeSession(port: fake, claudeSessionID: existingID, initialState: .dormant)
        session.resume()
        #expect(session.state == .running) // setup

        try await Task.sleep(for: .seconds(PaneSession.resumeFailureWindow + 0.3))

        fake.simulateTermination(generation: 1, rawWaitStatus: 1)

        #expect(session.state == .exited(rawWaitStatus: 1))
    }

    // MARK: - P3: hook config wiring (fail-open, token lifecycle, handshake)

    /// A session with the hook-wiring closures scripted like
    /// `PaneWorkspace.wire(_:)` does, so `attemptSpawn()` actually reaches
    /// `HookConfigWriter.write(...)` for real (against the test host's
    /// pid-scoped state root - no real user state touched) rather than
    /// falling straight into the fail-open "listener not ready" branch
    /// every OTHER test in this suite exercises by omission.
    private func makeSessionWithHookWiring(port: FakeChildProcessPort, listenerPort: UInt16 = 55_000) -> PaneSession {
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: port, spawnPermitted: true, locator: Self.succeedingLocator())
        session.onNeedsHookListenerPort = { listenerPort }
        session.onTokenMinted = { _, _ in true }
        session.onTokenRetired = { _ in }
        return session
    }

    /// Falsifying edit: delete either `retireActiveHookToken()`'s call
    /// inside `handleTermination`, or `markClosed()`'s own call to it - a
    /// closed pane's token would stay registered forever, which is exactly
    /// what matrix row 4 ("hook POSTs after its pane closed -> 401") exists
    /// to prevent one layer up in `AttentionCenter`.
    @Test func closingASessionRetiresItsMostRecentlyMintedToken() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())
        final class Box { var minted: [SpawnToken] = []; var retired: [SpawnToken] = [] }
        let box = Box()
        session.onNeedsHookListenerPort = { 55_001 }
        session.onTokenMinted = { _, token in box.minted.append(token); return true }
        session.onTokenRetired = { token in box.retired.append(token) }

        spawn(session)
        #expect(box.minted.count == 1) // setup: a token really was minted and registered

        session.close()
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)

        #expect(box.retired == box.minted)
    }

    /// Property P7 (matrix row 29): a `HookConfigWriter.write` failure must
    /// NEVER prevent the spawn.
    ///
    /// **P3 review F7:** forced by planting a plain FILE at the exact
    /// attempt directory THIS test's own session will use (`<session.id>-1`,
    /// via `HookConfigWriter.attemptDirectory(paneID:attempt:)`, so this
    /// test never has to duplicate that naming scheme by hand) - never by
    /// deleting/replacing the process-wide `HookConfigWriter.hooksRoot`
    /// itself. The earlier version of this test did the latter
    /// (`removeItem(at: hooksRoot)` then wrote a file there) and raced
    /// every OTHER concurrently-running test that also writes under that
    /// same shared directory: Swift Testing parallelizes across suites and
    /// nothing here is `.serialized`, so deleting the whole shared parent
    /// out from under `closingASessionRetiresItsMostRecentlyMintedToken`/
    /// `handshakeDeadlineFiringWithNoEventProducesSilentAndALaterEventClearsIt`/
    /// etc. (all writing under the SAME `hooksRoot` in this same suite) was
    /// a real, observed flake, not a hypothetical one. `session.id` is
    /// randomly generated per-session, so the specific path this test plants
    /// a file at can never collide with any other test's own attempt
    /// directory.
    @Test func hookConfigWriteFailureStillSpawnsTheChildAndMarksAttentionUnavailable() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())
        session.onNeedsHookListenerPort = { 55_002 }

        try FileManager.default.createDirectory(at: HookConfigWriter.hooksRoot, withIntermediateDirectories: true)
        let attemptDirectory = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1)
        try Data().write(to: attemptDirectory)
        defer { try? FileManager.default.removeItem(at: attemptDirectory) }

        spawn(session)

        // NEVER let attention config prevent a pane from starting - the
        // whole point of this test.
        #expect(session.state == .running)
        #expect(fake.startedRequests.count == 1)
        let firstRequest = try #require(fake.startedRequests.first, "premise: exactly one start request was recorded")
        #expect(!firstRequest.arguments.contains("--settings"))
        guard case .unavailable = session.hookChannelState else {
            Issue.record("expected .unavailable, got \(session.hookChannelState)")
            return
        }
    }

    /// Matrix row 27, the handshake's own falsification (property P7's
    /// listener-silence half). Fails if `armHookHandshake()`'s deadline
    /// Task were never armed, or if `hookHandshakeDeadlineFired()` dropped
    /// its `hookChannelState == .awaitingHandshake` guard.
    @Test func handshakeDeadlineFiringWithNoEventProducesSilentAndALaterEventClearsIt() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSessionWithHookWiring(port: fake)

        spawn(session)
        #expect(session.hookChannelState == .awaitingHandshake) // setup

        session.hookHandshakeDeadlineFired()
        #expect(session.hookChannelState == .silent)

        // The clearer: ANY event, including one with no attention-signal
        // effect at all, flips `.silent` back to `.live`.
        session.applyHookEvent(HookEvent(hookEventName: "SessionStart"))
        #expect(session.hookChannelState == .live)
    }

    /// A handshake deadline firing AFTER a real event already arrived must
    /// be a no-op - fails if `hookHandshakeDeadlineFired()`'s guard were
    /// dropped, which would let a stale, already-cancelled-in-principle
    /// deadline Task overwrite a genuinely `.live` channel back to
    /// `.silent`.
    @Test func handshakeDeadlineFiringAfterAnEventAlreadyArrivedIsANoOp() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSessionWithHookWiring(port: fake)
        spawn(session)

        session.applyHookEvent(HookEvent(hookEventName: "SessionStart"))
        #expect(session.hookChannelState == .live) // setup

        session.hookHandshakeDeadlineFired()

        #expect(session.hookChannelState == .live)
    }

    /// Matrix row 22, the `PaneSession`-level half of falsifiability
    /// property P1: a child that dies with NO `Stop` ever arriving (a
    /// SIGKILL, not a graceful close) must still read `.exited`, because
    /// `attention`'s switch checks `state` FIRST, unconditionally, for
    /// every non-`.running` case. Falsifying edit: move the
    /// `attentionSignal.needsYouSince != nil` check ahead of the `state`
    /// switch (or add it as an early return before the switch entirely) -
    /// this test would then see `.needsYou` survive a termination that
    /// carries no `Stop` at all, which is exactly the "pane stuck in
    /// needs-you forever" failure row 23 exists to rule out.
    @Test func attentionReadsExitedEvenWithNeedsYouStillRaisedWhenTheChildDiesWithNoStop() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.state == .running) // setup

        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attentionSignal.needsYouSince != nil) // setup: the raise really happened
        #expect(session.attention == .needsYou) // setup

        // A SIGKILL, not `close()` - no `Stop` (or any other hook) ever
        // arrives for this generation, so nothing but the state-first
        // switch order could possibly clear this.
        fake.simulateTermination(generation: 1, rawWaitStatus: 9)

        #expect(session.state == .exited(rawWaitStatus: 9))
        // The signal itself is untouched by termination - `discharged()`
        // never ran - proving `attention`'s answer comes from checking
        // `state` first, not from the signal happening to clear too.
        #expect(session.attentionSignal.needsYouSince != nil)
        #expect(session.attention == .exited)
    }

    /// Matrix row 21 plus the P1-carried-forward `hasPendingBell` gap
    /// (`dischargeAttention()`'s own doc comment: "P3 closes this gap").
    /// Falsifying edit: delete either the `onAttentionDischarged?()` call
    /// or the `hasPendingBell = false` line inside `dischargeAttention()` -
    /// this test would then see the callback never fire, or the bell status
    /// survive a discharge with no clearer of its own.
    @Test func dischargeAttentionInvokesTheCallbackAndClearsHasPendingBell() {
        let fake = FakeChildProcessPort()
        let session = makeSession(port: fake)
        session.hasPendingBell = true
        var dischargeCount = 0
        session.onAttentionDischarged = { dischargeCount += 1 }

        session.dischargeAttention(reason: .selected)

        #expect(dischargeCount == 1)
        #expect(session.hasPendingBell == false)
        // P5.1 matrix row A14: this pane was never raised, so the discharge
        // cleared nothing and the ledger must stay empty - a `.selected`
        // here would mean the ledger records every CALL rather than every
        // CLEAR (the falsifying edit: move the two ledger writes outside
        // the `if next != attentionSignal` guard). An absence assertion by
        // design; its positive pair is `DischargeLedgerTests`.
        #expect(session.lastDischargeReason == nil)
        #expect(session.lastDischargedAt == nil)
    }

    /// **Falsifiability property P4's own literal scenario** (plan section
    /// 4): "raise, deliver NO further hook, select the pane while active ->
    /// `.idle`." A `Notification`-based raise (unlike `PreToolUse`/
    /// `PermissionRequest`) never touches `activePromptID`, so discharging
    /// it with nothing else in flight must land on exactly `.idle`, not
    /// merely "not `.needsYou`". Falsifying edit: make the clearer
    /// additionally require a `Stop` to have been seen before it will drop
    /// the pane out of `.needsYou` - this test would then see `.needsYou`
    /// survive `dischargeAttention()`.
    ///
    /// The raise is `permission_prompt` since 2026-09-25: `idle_prompt` no
    /// longer raises (Background Agent Attention, N1), so it could not
    /// build this fixture's needs-you premise any more.
    @Test func dischargingARaiseThatNeverTouchedActivePromptIDLeavesThePaneIdle() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        #expect(session.state == .running) // setup

        session.applyHookEvent(HookEvent(hookEventName: "Notification", notificationType: "permission_prompt"))
        #expect(session.attention == .needsYou) // setup
        #expect(session.attentionSignal.activePromptID == nil) // setup: nothing else was touched

        session.dischargeAttention(reason: .selected)

        #expect(session.attention == .idle)
        // P5.1: this discharge DID clear a raise, so the ledger names it.
        // Fails if `dischargeAttention(reason:)` never writes
        // `lastDischargeReason` (the stub), or writes a reason other than
        // the one it was handed.
        #expect(session.lastDischargeReason == .selected)
    }

    /// **P3 review F2.** Matrix row 25 ("Stop lost; pane pinned at working ->
    /// 15 min drops to .idle") cannot actually happen through
    /// `PaneAttentionSignal.applying(_:kind:at:)`'s own staleness backstop alone,
    /// because that backstop only runs when a NEW hook event arrives - and
    /// row 25's whole premise is that no further event EVER arrives. Falsifying
    /// edit: change `attention(at:)` back to reading `attentionSignal
    /// .activePromptID != nil` alone (dropping the `!isActivePromptStale(at:)`
    /// half of the check) - this test would then see `.working` survive
    /// indefinitely with no event ever needed to clear it.
    @Test func attentionDropsToIdleAtReadTimeAfterTheStaleIntervalWithNoFurtherEventEverArriving() {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = makeSession(port: fake)
        spawn(session)
        let start = Date()

        session.applyHookEvent(HookEvent(hookEventName: "UserPromptSubmit", promptID: "p1"))
        #expect(session.attention(at: start) == .working) // setup

        // No further event of any kind arrives - this is the whole point.
        let stillEarly = start.addingTimeInterval(PaneAttentionSignal.workingStaleInterval - 1)
        #expect(session.attention(at: stillEarly) == .working)

        let stale = start.addingTimeInterval(PaneAttentionSignal.workingStaleInterval + 1)
        #expect(session.attention(at: stale) == .idle)
    }

    /// **P3 review F5.** A raise from a superseded generation must not
    /// survive into the NEXT one - falsifying edit: delete the
    /// `attentionSignal = PaneAttentionSignal()` reset at the top of
    /// `attemptSpawn()` - this test would then see `.needsYou` (with the OLD
    /// generation's reason) reappear the instant the restarted child reaches
    /// `.running`, with no hook from the new generation ever having raised
    /// anything.
    @Test func restartingAPaneThatWasRaisedClearsTheSignalBeforeTheNewGenerationRuns() async {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [
            .started(generation: 1, pid: 1, childFileDescriptor: 5),
            .started(generation: 2, pid: 2, childFileDescriptor: 6),
        ]
        let session = makeSession(port: fake)
        spawn(session)
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup: the raise really happened

        session.restart()
        #expect(session.state == .terminating(intent: .restart)) // setup
        fake.simulateTermination(generation: 1, rawWaitStatus: 0)
        // `handleTermination`'s `.restart` branch hops one main-queue turn
        // before calling `attemptSpawn()` again (invariant 3) - polled via
        // this suite's own `awaitCondition(_:)` helper, never a sleep.
        await awaitCondition { session.state == .running }

        #expect(session.state == .running) // setup: the new generation actually started
        #expect(session.attention != .needsYou)
        #expect(session.attentionSignal.needsYouSince == nil)
    }

    /// Matrix row 7's `PaneSession`-level consequence, the sibling of
    /// `hookConfigWriteFailureStillSpawnsTheChildAndMarksAttentionUnavailable`
    /// above: when `onTokenMinted` (wired to `AttentionCenter.register(token:paneID:)`
    /// in production) refuses - an astronomically unlikely token collision -
    /// the spawn must still proceed WITHOUT `--settings`, exactly as the
    /// plan's own comment at the `attemptSpawn()` call site states ("do not
    /// spawn with a `--settings` file whose hooks would be misattributed to
    /// another pane"). Falsifying edit: drop the `if onTokenMinted?(id,
    /// mintedToken) ?? true` guard and spawn with `--settings` regardless -
    /// a hook from THIS spawn would then be routed to whichever OTHER pane
    /// the token actually belongs to.
    ///
    /// **The `hookChannelState` assertion below is the row-7 SPEC** ("pane
    /// gets `hookChannelState = .unavailable` and no hooks"), not an
    /// observed-and-copied value. `attemptSpawn()`'s `.started` branch only
    /// calls `armHookHandshake()` when `settingsArguments` is non-empty (see
    /// that branch's own comment), and `settingsArguments` stays empty on
    /// exactly this path - a refused `onTokenMinted` never assigns it - so a
    /// refused registration is NOT overwritten back to `.awaitingHandshake`:
    /// `hookChannelState` stays `.unavailable("token registration refused")`
    /// for a config the child was never actually told to use and so can
    /// never generate an event for. (Corrected at the P3 review: an earlier
    /// version of this comment described a pre-fix defect - the handshake
    /// being armed unconditionally off `justWrittenHookConfigAttempt` alone,
    /// before the `onTokenMinted` check - as still-current behaviour; it was
    /// not, and documenting a live defect that had already been fixed was
    /// itself misleading.)
    @Test func aRefusedTokenRegistrationStillSpawnsTheChildWithoutSettingsAndMarksAttentionUnavailable() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: Self.succeedingLocator())
        session.onNeedsHookListenerPort = { 55_003 }
        session.onTokenMinted = { _, _ in false } // simulated collision
        defer { HookConfigWriter.remove(paneID: session.id, attempt: 1) }

        spawn(session)

        #expect(session.state == .running)
        #expect(fake.startedRequests.count == 1)
        let firstRequest = try #require(fake.startedRequests.first, "premise: exactly one start request was recorded")
        #expect(!firstRequest.arguments.contains("--settings"))
        guard case .unavailable = session.hookChannelState else {
            Issue.record("expected .unavailable per matrix row 7, got \(session.hookChannelState) - see this test's own comment")
            return
        }
    }
}
