import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 3, terminal panes: the pure, below-the-session half
/// of the plan's recovery matrix (section 2.3) - the `CLIKind.shell`
/// literals, the launch plan, the candidate list and the login shell, the
/// preflight reason, the child environment, and the row and dormant-view
/// text. The session and workspace half (spawn, signals, quit, open,
/// duplicate, restore) is `TerminalPaneLifecycleTests`.
///
/// **Expected values are literals from the plan (section 5.3), from the
/// Darwin signal constants, or from an oracle this file computes itself**
/// (the password database read through `getpwuid`, not the `getpwuid_r`
/// path the implementation is named to use). None is read back from the
/// code under test.
///
/// `@MainActor`: `CLILaunchPreflight.resolve`, `CLIExecutableLocator`'s
/// initializer, `ChildEnvironment` and the view statics are main-actor
/// isolated under the app target's default, which the test target does not
/// inherit.
@MainActor
@Suite("Terminal panes: model (Pane Actions slice 3)")
struct TerminalPaneModelTests {

    // MARK: - CLIKind.shell literals

    /// **Section 5.3's literals.** The terminal kind's raw value is
    /// `"shell"` (the on-disk `pane.cli` value, which row T12's downgrade
    /// path and every relaunch depend on), its display name is
    /// `"Terminal"` (the chooser segment and the header glyph's spoken
    /// name), its override key is `"FlightdeckShellPath"`, and it is
    /// offered wherever the CLI choice is (`CLIKind.allCases`, which
    /// `CLIChooser` renders; section 11 answer 1). The three override keys
    /// are distinct.
    ///
    /// Production edit that makes it fail: rename the raw value, the
    /// display name or the key; or reuse Claude's key for the shell.
    /// **RED at the stub (predicted)**: `displayName` is `""`, not
    /// `"Terminal"`, and the key is `"FlightdeckShell"`, not
    /// `"FlightdeckShellPath"`. The raw value and `allCases` assertions
    /// pass at the stub: the case declaration is itself the stub.
    @Test func theTerminalKindCarriesItsDecidedLiterals() {
        #expect(CLIKind.shell.rawValue == "shell")
        #expect(CLIKind.allCases.contains(.shell), "the CLI chooser offers every case; Terminal must be one (section 11 answer 1)")
        #expect(CLIKind.shell.displayName == "Terminal")
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .shell) == "FlightdeckShellPath")

        let keys = CLIKind.allCases.map { CLIExecutableLocator.overrideDefaultsKey(for: $0) }
        #expect(Set(keys).count == keys.count, "two CLIs share an override key: \(keys)")
    }

    /// **Section 4.3, `carriesConversation`.** Claude and Codex carry a
    /// conversation (a session id, a resume, hooks); the terminal kind does
    /// not. Both values are asserted per case, so an implementation that
    /// answers one fixed value for every case fails on one side or the
    /// other.
    ///
    /// Production edit that makes it fail: return `true` for `.shell`, or
    /// `false` for either agent. **RED at the stub (predicted)**: the stub
    /// answers `true` for `.shell`.
    @Test func onlyTheTerminalKindCarriesNoConversation() {
        #expect(CLIKind.claude.carriesConversation == true)
        #expect(CLIKind.codex.carriesConversation == true)
        #expect(CLIKind.shell.carriesConversation == false)
    }

    /// **Section 5.3 / property SP-T3, `closeSignal`.** Agents keep SIGTERM
    /// byte for byte; the terminal kind closes on SIGHUP, which the plan
    /// measured an interactive login shell to honour where it ignores
    /// SIGTERM (section 1.3). Expected values are the Darwin constants.
    ///
    /// Production edit that makes it fail: SIGTERM for `.shell`, or SIGHUP
    /// for an agent. **RED at the stub (predicted)**: every case returns
    /// `0`.
    @Test func eachKindClosesWithItsDecidedSignal() {
        #expect(CLIKind.claude.closeSignal == SIGTERM)
        #expect(CLIKind.codex.closeSignal == SIGTERM)
        #expect(CLIKind.shell.closeSignal == SIGHUP)
        #expect(SIGHUP != SIGTERM, "premise: the two signals differ, so the shell arm is distinguishable")
    }

    /// **Row T20.** Offering Terminal in the chooser discloses nothing: a
    /// terminal pane launches with no hook-trust flag, so
    /// `hookTrustDisclosure` is `nil` for it, exactly as for Claude and
    /// unlike Codex. `CLIChooserReachabilityScanTests` stays green
    /// unchanged; this is the value half.
    ///
    /// Production edit that makes it fail: give `.shell` any disclosure,
    /// including `""` (an empty caption under the picker). **RED at the
    /// stub (predicted)**: the stub returns `""`, not `nil`.
    @Test func theTerminalChoiceCarriesNoHookTrustDisclosure() {
        #expect(CLIKind.shell.hookTrustDisclosure == nil)
        #expect(CLIKind.claude.hookTrustDisclosure == nil, "permit: Claude discloses nothing either")
        #expect(CLIKind.codex.hookTrustDisclosure != nil, "positive: Codex still discloses its flag")
    }

    // MARK: - Row T5: the launch plan

    /// **Row T5, property SP-T1.** `plan(kind: .shell, ...)` is always
    /// `.fresh` with no session id, whether or not an id is passed in: a
    /// terminal pane never mints, persists or resumes one. Its arguments
    /// are exactly `["-l"]` either way (row T2). The stale-id input is
    /// real, not contrived: row T12's downgrade path resumes a terminal
    /// row as a Claude pane in the older build, which writes a Claude id
    /// into that row's `claudeSessionId`, and the newer build then reads a
    /// `.shell` row carrying an id.
    ///
    /// Production edit that makes it fail: route `.shell` through the
    /// shared `if let existingSessionID` resume guard, or through the
    /// `.claude` arm (a minted id). **RED at the stub (predicted)**: with
    /// no id the plan is `.fresh(nil)` but its arguments are `[]`, not
    /// `["-l"]`; with an id the stub returns `.resume(stale)`.
    @Test func aShellPlanIsAlwaysFreshAndNeverCarriesAnID() {
        let stale = UUID()
        for existing in [nil, stale, UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))] as [UUID?] {
            let plan = CLILaunchPlan.plan(kind: .shell, existingSessionID: existing)
            guard case .fresh(let sessionID, _) = plan.mode else {
                Issue.record("a shell plan with existing id \(String(describing: existing)) was \(plan.mode), not .fresh")
                continue
            }
            #expect(sessionID == nil, "a shell plan carried an id: \(String(describing: sessionID))")
            #expect(plan.sessionIDToPersistBeforeSpawn == nil)
            #expect(plan.arguments == ["-l"], "shell argv for existing id \(String(describing: existing)): \(plan.arguments)")
            #expect(plan.kind == .shell)
        }

        // Paired positive: the same stale id DOES resume an agent, so the
        // shell's `.fresh` above is the shell rule and not a broken input.
        guard case .resume(let resumed) = CLILaunchPlan.plan(kind: .claude, existingSessionID: stale).mode else {
            Issue.record("premise: a Claude plan with an existing id resumes it")
            return
        }
        #expect(resumed == stale)
    }

    // MARK: - Row T13: the candidate list and the login shell

    /// **Row T13, section 5.3's literals.** The login shell comes first,
    /// then `/bin/zsh`, `/bin/bash`, `/bin/sh`, each at most once. A login
    /// shell that is not an absolute path (`"zsh"`, `""`) is rejected, as
    /// is none at all. The `/bin/bash` case is derived from the row's own
    /// rule ("the login shell first, and dedup"): it is the one input
    /// where "put it first" and "prepend only when absent" disagree.
    ///
    /// Production edit that makes it fail: drop the dedup (`/bin/zsh`
    /// twice), accept a relative path, or leave an already-listed login
    /// shell in its fallback slot. **RED at the stub (predicted)**: every
    /// input returns `[]`.
    @Test func shellCandidatePathsPutTheLoginShellFirstAndDedup() {
        let fallback = ["/bin/zsh", "/bin/bash", "/bin/sh"]
        #expect(CLIExecutableLocator.shellCandidatePaths(loginShell: "/opt/homebrew/bin/fish") == ["/opt/homebrew/bin/fish", "/bin/zsh", "/bin/bash", "/bin/sh"])
        #expect(CLIExecutableLocator.shellCandidatePaths(loginShell: "/bin/zsh") == fallback)
        #expect(CLIExecutableLocator.shellCandidatePaths(loginShell: "zsh") == fallback, "a relative login shell must be rejected")
        #expect(CLIExecutableLocator.shellCandidatePaths(loginShell: "") == fallback, "an empty login shell must be rejected")
        #expect(CLIExecutableLocator.shellCandidatePaths(loginShell: nil) == fallback)
        #expect(CLIExecutableLocator.shellCandidatePaths(loginShell: "/bin/bash") == ["/bin/bash", "/bin/zsh", "/bin/sh"])
    }

    /// The password database's shell for this uid, read through
    /// `getpwuid` - a different call from the `getpwuid_r` the
    /// implementation is named to use (section 4.3), so it is an oracle
    /// rather than a re-run of the code under test.
    private static func passwordDatabaseShell(uid: uid_t = getuid()) -> String? {
        guard let entry = getpwuid(uid), let shell = entry.pointee.pw_shell else { return nil }
        let value = String(cString: shell)
        return value.isEmpty ? nil : value
    }

    /// The uid of the named account, through `getpwnam`, or `nil`.
    private static func uid(named name: String) -> uid_t? {
        guard let entry = getpwnam(name) else { return nil }
        return entry.pointee.pw_uid
    }

    /// **Section 4.3, `LoginShell.passwdShell()`.** Returns the password
    /// database's shell for the current user, never `$SHELL` (a GUI app
    /// inherits that from `launchd`, not the login). The plan measured
    /// `/bin/zsh` on the developer's machine; the build runner's user may
    /// differ, so the expected value is this file's own oracle, not a
    /// literal.
    ///
    /// Production edit that makes it fail: read `$SHELL`
    /// (`ProcessInfo.processInfo.environment["SHELL"]`, which the test host
    /// may not carry at all), or return a hard-coded `/bin/zsh`. **RED at
    /// the stub (predicted)**: `passwdShell()` returns `nil`, the oracle a
    /// non-empty absolute path.
    @Test func theLoginShellComesFromThePasswordDatabase() throws {
        let oracle = try #require(Self.passwordDatabaseShell(), "premise: this uid has a pw_shell in the password database")
        try #require(oracle.hasPrefix("/"), "premise: the oracle is an absolute path: \(oracle)")

        #expect(LoginShell.passwdShell() == oracle)
    }

    /// **Review finding (slice 3): the lookup is keyed by uid, and reads
    /// the password database for THAT uid.** The current-user test above
    /// cannot tell `pw_shell` from `$SHELL` or a hard-coded `/bin/zsh`
    /// wherever all three agree, which on the developer's machine they
    /// do. So this asks for another account whose shell differs from
    /// `$SHELL`, from `/bin/zsh` and from the current user's shell, and
    /// compares against `getpwuid(<that uid>)`. The account is uid 0
    /// (`root`), falling back to `daemon`'s uid via `getpwnam`; measured on
    /// the developer's machine with `dscl`, root's `UserShell` is `/bin/sh`
    /// and daemon's is `/usr/bin/false`, while the user's and `$SHELL` are
    /// `/bin/zsh`, so root is the one chosen there. The premises re-check
    /// all of this on whatever machine runs the suite.
    ///
    /// Production edit that makes it fail: ignore `uid` and look up
    /// `getuid()`; read `ProcessInfo.processInfo.environment["SHELL"]`; or
    /// return a literal `/bin/zsh`. **RED at 77943dc plus the stub
    /// (predicted)**: the stub ignores `uid`, so `passwdShell(uid: 0)`
    /// returns the runner user's shell (`/bin/zsh` on the developer's
    /// machine), not root's `/bin/sh`.
    @Test func theLoginShellIsReadForTheUIDAskedFor() throws {
        let environmentShell = ProcessInfo.processInfo.environment["SHELL"]
        let currentShell = Self.passwordDatabaseShell()
        let candidates: [uid_t] = [0] + [Self.uid(named: "daemon")].compactMap { $0 }
        let chosen = candidates.lazy.compactMap { uid -> (uid: uid_t, shell: String)? in
            guard let shell = Self.passwordDatabaseShell(uid: uid),
                  shell.hasPrefix("/"),
                  shell != environmentShell,
                  shell != "/bin/zsh",
                  shell != currentShell
            else { return nil }
            return (uid, shell)
        }.first
        let account = try #require(chosen, "premise: neither root nor daemon has a shell distinct from $SHELL (\(environmentShell ?? "unset")), /bin/zsh and the current user's (\(currentShell ?? "none")) on this machine")
        try #require(account.uid != getuid(), "premise: the chosen account is not the current user")

        #expect(LoginShell.passwdShell(uid: account.uid) == account.shell, "uid \(account.uid)")
    }

    /// **Row T13 at the production seam.** `allCandidatePaths(kind:)` is
    /// what both production locator closures call, so it is where the
    /// terminal kind's list must come out: the login shell first, then the
    /// three system shells, deduplicated - and never a Claude or Codex
    /// entry, a home-directory entry, or an nvm expansion, even when
    /// `listVersions` offers versions. The expected list is derived here
    /// from the oracle by the row's rule, not by calling
    /// `shellCandidatePaths`.
    ///
    /// Production edit that makes it fail: leave `.shell` on
    /// `defaultCandidatePaths` without the login shell; or let the nvm
    /// expansion's `kind == .codex` guard become `kind != .claude`.
    /// **RED at the stub (predicted)**: the list is `[]`.
    @Test func theShellCandidateListIsTheLoginShellThenTheSystemShells() throws {
        let oracle = try #require(Self.passwordDatabaseShell(), "premise: this uid has a pw_shell in the password database")
        try #require(oracle.hasPrefix("/"), "premise: the oracle is an absolute path: \(oracle)")
        let system = ["/bin/zsh", "/bin/bash", "/bin/sh"]
        let expected = [oracle] + system.filter { $0 != oracle }

        let home = "/nonexistent-home-for-terminal-pane-tests"
        let list = CLIExecutableLocator.allCandidatePaths(kind: .shell, homeDirectory: home, listVersions: { _ in ["v22.1.0"] })

        #expect(list == expected)
        #expect(!list.contains { $0.contains(home) || $0.contains(".nvm") }, "the shell list reached a home or nvm entry: \(list)")
        #expect(!list.contains { $0.hasSuffix("/claude") || $0.hasSuffix("/codex") }, "the shell list reached an agent binary: \(list)")
    }

    // MARK: - Row T14: the preflight reason

    /// **Row T14.** A `FlightdeckShellPath` override that is set but not
    /// executable fails preflight loudly, naming the shell's key (written
    /// here as a literal, not read from `overrideDefaultsKey`) and never
    /// Claude's or Codex's, rather than falling through to the candidate
    /// list. The not-found reason also names the shell's key. Permit, same
    /// body: with no override the same locator resolves the candidate.
    ///
    /// Production edit that makes it fail: give `.shell` another CLI's
    /// key, or leave prose in `CLILaunchPreflight` un-derived from `kind`.
    /// **RED at the stub (predicted)**: the stub's key is
    /// `"FlightdeckShell"`, so the override set under
    /// `"FlightdeckShellPath"` is never read and the result is
    /// `.ready("/yes/candidate")`, not `.failed`.
    @Test func aNonExecutableShellOverrideNamesTheShellKey() throws {
        let suiteName = "com.klassconcepts.Flightdeck.tests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/candidate"] },
            isExecutable: { $0 == "/yes/candidate" }
        )
        let workingDirectory = TestScratch.root.path
        let bundleIdentifier = "com.klassconcepts.Flightdeck.tests"

        let permit = CLILaunchPreflight.resolve(kind: .shell, locator: locator, workingDirectory: workingDirectory, bundleIdentifier: bundleIdentifier)
        #expect(permit == .ready(executablePath: "/yes/candidate"), "permit: with no override the shell resolves its candidate")

        defaults.set("/override/shell-not-executable", forKey: "FlightdeckShellPath")
        let result = CLILaunchPreflight.resolve(kind: .shell, locator: locator, workingDirectory: workingDirectory, bundleIdentifier: bundleIdentifier)

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result) - a bad FlightdeckShellPath override fell through to the candidate list")
            return
        }
        #expect(reason.contains("/override/shell-not-executable"), "premise: the override branch was taken")
        #expect(reason.contains("defaults delete \(bundleIdentifier) FlightdeckShellPath"))
        #expect(!reason.contains("FlightdeckClaudePath"), "a shell override failure names Claude's key: \(reason)")
        #expect(!reason.contains("FlightdeckCodexPath"), "a shell override failure names Codex's key: \(reason)")
    }

    /// **Row T13's banner.** When no shell is found, the reason lists what
    /// was searched and names `FlightdeckShellPath` in its `defaults write`
    /// line.
    ///
    /// Production edit that makes it fail: give `.shell` another CLI's
    /// key. **RED at the stub (predicted)**: the reason's `defaults write`
    /// line names `FlightdeckShell`, and `"... FlightdeckShellPath "` is
    /// not in it.
    @Test func anUnresolvableShellNamesTheShellKeyInItsBanner() throws {
        let suiteName = "com.klassconcepts.Flightdeck.tests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let locator = CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/nope/fish", "/nope/zsh"] }, isExecutable: { _ in false })

        let result = CLILaunchPreflight.resolve(kind: .shell, locator: locator, workingDirectory: TestScratch.root.path, bundleIdentifier: "com.klassconcepts.Flightdeck.tests")

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result)")
            return
        }
        #expect(reason.contains("/nope/fish") && reason.contains("/nope/zsh"), "premise: the not-found branch lists what it searched: \(reason)")
        #expect(reason.contains("defaults write com.klassconcepts.Flightdeck.tests FlightdeckShellPath "), "the banner does not name FlightdeckShellPath: \(reason)")
    }

    // MARK: - Rows T15 and T16: the child environment

    /// **Rows T15 and T16.** `make(..., shellPath:)` emits exactly one
    /// `SHELL=<shellPath>`; without a `shellPath` (every agent spawn) there
    /// is no `SHELL=` entry at all. The shell is `/fixture/login/fish`, a
    /// path no environment or literal default could supply, so a `SHELL=`
    /// seeded from `ProcessInfo` or hard-coded to `/bin/zsh` cannot pass.
    /// Its directory is not on the standard `PATH`, so `ChildEnvironment`'s
    /// rule prepends it; a second arm with `/bin/sh` shows a directory
    /// already on `PATH` (`/bin`) is not prepended. The `PATH` literals are
    /// `ChildEnvironment`'s documented order written out here.
    ///
    /// Production edit that makes it fail: drop the `SHELL=` append, emit
    /// it for every spawn, seed it from `ProcessInfo`, or write a literal
    /// `/bin/zsh`. **RED at the stub (predicted)**: the shell environment
    /// has no `SHELL=` entry. **At 77943dc (predicted green)**: the
    /// implementation passes the resolved path through.
    @Test func aShellEnvironmentCarriesSHELLOnlyWhenGivenOne() {
        let home = "/Users/fixture-home"
        let standardPath = "PATH=\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        let shell = ChildEnvironment.make(homeDirectory: home, paneID: nil, executableDirectory: "/fixture/login", shellPath: "/fixture/login/fish")
        #expect(shell.filter { $0.hasPrefix("SHELL=") } == ["SHELL=/fixture/login/fish"])
        #expect(shell.filter { $0.hasPrefix("PATH=") } == ["PATH=/fixture/login:\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"])

        let systemShell = ChildEnvironment.make(homeDirectory: home, paneID: nil, executableDirectory: "/bin", shellPath: "/bin/sh")
        #expect(systemShell.filter { $0.hasPrefix("SHELL=") } == ["SHELL=/bin/sh"])
        #expect(systemShell.filter { $0.hasPrefix("PATH=") } == [standardPath])

        let agent = ChildEnvironment.make(homeDirectory: home, paneID: nil, executableDirectory: "\(home)/.local/bin")
        #expect(agent.filter { $0.hasPrefix("SHELL=") }.isEmpty, "an agent environment carries SHELL: \(agent)")
        #expect(agent.filter { $0.hasPrefix("PATH=") } == [standardPath], "premise: the agent control has the same standard PATH")
    }

    // MARK: - Rows T3/T4 at the row: no attention badge of any kind

    /// **Section 4.3 ("no attention badges"), rows T3 and T4 at the row.**
    /// A terminal pane shows no hook-channel badge in ANY channel state,
    /// and `NeedsYouAvailability.notApplicable` shows no availability
    /// badge. Permits in the same body: a Claude pane with an unavailable
    /// channel still says "Attention unavailable", and an unavailable
    /// availability still shows its reason.
    ///
    /// Production edit that makes it fail: group `.shell` with `.claude`
    /// in `hookChannelBadge`, or render `.notApplicable` as any text.
    /// **RED at the stub (predicted)**: both `.shell`/`.notApplicable`
    /// arms return `""`, not `nil`.
    @Test func aTerminalPaneShowsNoAttentionBadgeOfAnyKind() {
        let states: [HookChannelState] = [.unknown, .unavailable("attention listener not ready"), .silent, .awaitingHandshake, .live]
        for state in states {
            #expect(PaneRowView.hookChannelBadge(for: state, cli: .shell) == nil, "a terminal pane badged \(state)")
        }
        #expect(PaneRowView.needsYouAvailabilityBadge(for: .notApplicable) == nil)

        #expect(PaneRowView.hookChannelBadge(for: .unavailable("attention listener not ready"), cli: .claude) == "Attention unavailable", "permit: the Claude badge is unchanged")
        #expect(PaneRowView.needsYouAvailabilityBadge(for: .unavailable("Codex does not report when it is blocked")) == "Codex does not report when it is blocked", "permit")
    }

    // MARK: - Row T11 at the view: the dormant terminal pane

    /// **Row T11, section 5.3's literals.** A dormant terminal pane says
    /// `"Terminal panes start a new shell"` where an agent says it has no
    /// session yet, and its one action is titled `"Start Shell"`. The
    /// agent texts are pinned unchanged beside it (permits).
    ///
    /// Production edit that makes it fail: reuse Claude's "No session yet"
    /// or "Resume" for the shell. **RED at the stub (predicted)**: both
    /// `.shell` arms return `""`.
    @Test func theDormantTerminalPaneOffersStartShell() {
        #expect(DormantPaneView.noSessionText(cli: .shell) == "Terminal panes start a new shell")
        #expect(DormantPaneView.dormantActionTitle(cli: .shell) == "Start Shell")

        #expect(DormantPaneView.noSessionText(cli: .claude) == "No session yet")
        #expect(DormantPaneView.noSessionText(cli: .codex) == "No session ID until Codex starts")
        #expect(DormantPaneView.dormantActionTitle(cli: .claude) == "Resume")
        #expect(DormantPaneView.dormantActionTitle(cli: .codex) == "Resume")
    }

    /// **Review finding (slice 3, row T12's residue).** The dormant view's
    /// session line never shows a session id for a terminal pane, even one
    /// a downgraded build left in its row: it reads "Terminal panes start a
    /// new shell". Permits: a Claude or Codex pane with an id still shows
    /// `"Session: <uuid>"`, and without one its own no-session text.
    ///
    /// Production edit that makes it fail: show `"Session: <uuid>"`
    /// whenever an id is present, regardless of CLI (the view's shape at
    /// 77943dc). **RED at 77943dc plus the stub (predicted)**: the shell
    /// arm returns `"Session: <stale uuid>"`.
    @Test func aTerminalPanesSessionLineNeverShowsASessionID() {
        let stale = UUID()
        #expect(DormantPaneView.sessionLineText(cli: .shell, sessionID: stale) == "Terminal panes start a new shell")
        #expect(DormantPaneView.sessionLineText(cli: .shell, sessionID: nil) == "Terminal panes start a new shell")

        #expect(DormantPaneView.sessionLineText(cli: .claude, sessionID: stale) == "Session: \(stale.uuidString)")
        #expect(DormantPaneView.sessionLineText(cli: .codex, sessionID: stale) == "Session: \(stale.uuidString)")
        #expect(DormantPaneView.sessionLineText(cli: .claude, sessionID: nil) == "No session yet")
    }

    // MARK: - Row T11 on disk: a terminal row survives a relaunch as a terminal row

    /// **Row T11's persistence half, declared characterisation.** A pane
    /// row written with `cli: .shell` through the real GRDB store reads
    /// back as `.shell`, not degraded to `.claude` by `CLIKind`'s tolerant
    /// decoder. **GREEN at the stub by declaration**: the stub IS the
    /// `case shell = "shell"` declaration, and the tolerant decoder
    /// recognises any declared raw value. It is here to pin the round trip
    /// that a relaunch depends on, not to red first.
    ///
    /// Production edit that makes it fail: special-case `.shell` in
    /// `CLIKind.recognised(_:)`, or encode it as anything but its raw
    /// value.
    @Test func aPersistedShellRowReadsBackAsShell() throws {
        let directory = TestScratch.root.appendingPathComponent("flightdeck-terminal-pane-row-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try FlightdeckDatabase.open(fileURL: directory.appendingPathComponent("flightdeck.sqlite"), legacyRegistryURL: nil)
        try #require(!database.isReadOnly, "premise: a fresh database is writable")
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Terminals")
        let shellRow = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-terminal-row", displayName: "Terminal", cli: .shell, ordinal: 0)
        let claudeRow = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/flightdeck-claude-row", displayName: "Claude", cli: .claude, ordinal: 1)
        try store.insertPane(shellRow)
        try store.insertPane(claudeRow)

        let panes = try store.loadAll().panes
        try #require(panes.count == 2, "premise: both rows came back")
        #expect(panes.first(where: { $0.id == shellRow.id })?.cli == .shell)
        #expect(panes.first(where: { $0.id == shellRow.id })?.claudeSessionId == nil)
        #expect(panes.first(where: { $0.id == claudeRow.id })?.cli == .claude, "permit: the Claude row is unchanged")
    }
}
