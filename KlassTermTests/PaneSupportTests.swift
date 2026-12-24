import Foundation
import Testing
@testable import KlassTerm

/// Pure-function coverage for `PaneIdentity`, `WaitStatus`, and
/// `CLILaunchPreflight`.
///
/// **What this file does NOT prove**, per the P1 plan's caution about the
/// pure-function trap: calling `WaitStatus.outcome`/`describe` or
/// `CLILaunchPreflight.resolve` directly with hand-built inputs proves
/// only that those functions compute the right answer for those inputs. It
/// says nothing about whether `PaneSession` actually calls them (as opposed
/// to, say, printing a raw wait status, or skipping the working-directory
/// check). That wiring is proven separately, through the production path:
/// - `PaneSessionLifecycleTests.naturalExitWithARawStatusProducesExited` /
///   `.nilExitCodeProducesIoErrorNotExitedZero` prove `PaneSession` stores
///   the *raw* wait status rather than a decoded one.
/// - `PaneSessionLifecycleTests.attemptSpawnFailsPreflightWhenWorkingDirectoryIsMissing`
///   proves `PaneSession.attemptSpawn()` genuinely calls
///   `CLILaunchPreflight.resolve(...)` (and short-circuits before ever
///   reaching `port.start(_:)`) rather than skipping it.
/// - `displayTextForAnExecveFailureStatusDecodesRatherThanPrintingRaw` below
///   proves `PaneSessionState.displayText` renders *through*
///   `WaitStatus.describe`, not the raw `Int32` - the specific mistake
///   `WaitStatus`'s header comment warns about.
/// `@MainActor`: `CLILaunchPreflight.resolve(...)` is main-actor isolated
/// (see its own doc comment - `CLIExecutableLocator` picks up the app
/// target's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default even though
/// the enclosing `CLILaunchPreflight` enum is `nonisolated`), and
/// `KlassTermTests` does not carry that target default itself.
@MainActor
@Suite("Pane support types")
struct PaneSupportTests {

    // MARK: - PaneIdentity

    /// Fails if `PaneIdentity.init` stops routing `folderPath` through
    /// `URL(fileURLWithPath:).standardizedFileURL.path` and stores the raw
    /// string instead - a trailing slash would then make two identities for
    /// the same folder compare unequal.
    @Test func trailingSlashCanonicalisesToTheSamePathAsWithoutIt() {
        let withSlash = PaneIdentity(folderPath: "/Users/test/project/")
        let withoutSlash = PaneIdentity(folderPath: "/Users/test/project")
        #expect(withSlash.folderPath == withoutSlash.folderPath)
        #expect(withSlash == withoutSlash)
    }

    /// Fails the same way as above, for a `.` path component instead of a
    /// trailing slash.
    @Test func dotComponentCanonicalisesAwayLikeStandardizedFileURL() {
        let withDot = PaneIdentity(folderPath: "/Users/test/./project")
        let plain = PaneIdentity(folderPath: "/Users/test/project")
        #expect(withDot.folderPath == plain.folderPath)
        #expect(withDot == plain)
    }

    /// The component-wise half of Rule 4/the path-guard rule: a `..`
    /// segment must collapse via real path components, not be left in the
    /// string (which a string-prefix or `split(separator:)` comparison
    /// would fail to normalise). Fails if `init` were changed to a
    /// string-based canonicalisation (e.g. plain `replacingOccurrences`)
    /// that does not actually resolve `..`.
    @Test func dotDotComponentCollapsesToTheEquivalentPath() {
        let withDotDot = PaneIdentity(folderPath: "/Users/test/other/../project")
        let plain = PaneIdentity(folderPath: "/Users/test/project")
        #expect(withDotDot.folderPath == plain.folderPath)
        #expect(withDotDot == plain)
    }

    /// Discriminates against a bug where equality were computed by string
    /// prefix instead of the full canonical path: `/a/b` is a string-prefix
    /// of `/a/bb` but must NOT compare equal to it, since prefix comparison
    /// would incorrectly treat the two as the same pane.
    @Test func aPathIsNotEqualToADifferentPathItIsAStringPrefixOf() {
        let short = PaneIdentity(folderPath: "/Users/test/proj")
        let longer = PaneIdentity(folderPath: "/Users/test/proj-2")
        #expect(short != longer)
    }

    /// `Hashable` is synthesized from the canonical form, so two
    /// differently-spelled paths for the same folder must land in the same
    /// dictionary bucket - exercised through an actual `Set`/dictionary
    /// rather than just `==`, since a correct `Equatable` with a broken
    /// `hashValue` is a real (if unusual) way for this to fail.
    @Test func canonicallyEqualIdentitiesHashToTheSameSetMember() {
        var identities: Set<PaneIdentity> = []
        identities.insert(PaneIdentity(folderPath: "/Users/test/project/"))
        identities.insert(PaneIdentity(folderPath: "/Users/test/./project"))
        #expect(identities.count == 1)
    }

    // MARK: - WaitStatus

    /// Bit-layout correctness for the four raw statuses the plan calls out
    /// by name. `32512` is the documented `execve`-failure value, which
    /// must decode to `.exited(code: 127)`, not to a signal.
    @Test func outcomeDecodesTheFourDocumentedRawStatuses() {
        #expect(WaitStatus.outcome(0) == .exited(code: 0))
        #expect(WaitStatus.outcome(32512) == .exited(code: 127))
        #expect(WaitStatus.outcome(15) == .signalled(signal: 15))
        #expect(WaitStatus.outcome(9) == .signalled(signal: 9))
    }

    @Test func describeRendersEachOutcomeAsLabelledText() {
        #expect(WaitStatus.describe(0) == "exited normally, status 0")
        #expect(WaitStatus.describe(32512) == "exited normally, status 127")
        #expect(WaitStatus.describe(15) == "terminated by signal 15")
        #expect(WaitStatus.describe(9) == "terminated by signal 9")
    }

    /// The wiring test: proves `PaneSessionState.displayText` renders an
    /// `execve`-failure status through `WaitStatus.describe` (showing "127")
    /// rather than the raw `Int32` (which would show "32512"). Fails if
    /// `.exited`'s `displayText` case were changed to interpolate
    /// `rawWaitStatus` directly instead of calling `WaitStatus.describe(rawWaitStatus)`.
    @Test func displayTextForAnExecveFailureStatusDecodesRatherThanPrintingRaw() {
        let text = PaneSessionState.exited(rawWaitStatus: 32512).displayText
        #expect(text.contains("127"))
        #expect(!text.contains("32512"))
    }

    // MARK: - CLILaunchPreflight

    /// F8. Does NOT clean the suite domain up itself, despite a previous
    /// version of this comment claiming it did: a `defer` written inside
    /// this helper fires when THIS METHOD returns, not when the calling
    /// test ends, so it would remove the domain before the returned
    /// locator's caller ever gets to use it - an active trap for the next
    /// person who writes a key into that domain and finds it already gone.
    /// Every call site is on its own for cleanup, the same as
    /// `resolveNamesTheOverridePathWhenItIsSetButNotExecutable` below, which
    /// sets up its own suite ad hoc for exactly that reason. In practice
    /// this suite never needs the cleanup: each call gets a fresh
    /// `UUID`-scoped suite name, so leftover throwaway domains never
    /// collide with a later test.
    private func makeLocator(function: String = #function, candidatePaths: [String], isExecutable: @escaping (String) -> Bool) -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.\(function).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in candidatePaths }, isExecutable: isExecutable)
    }

    /// Order matters (per the header comment on `resolve`): a bad working
    /// directory must be reported before anything about `claude`, so the
    /// locator here is scripted to SUCCEED for every candidate path. That is
    /// what makes this test discriminating: if `resolve`'s checks were
    /// reversed (claude-lookup before the working-directory check), this
    /// locator would resolve `claude` successfully and `resolve` would
    /// return `.ready`, not `.failed` - so the `.contains("does not exist")`
    /// assertion below would fail loudly rather than passing by accident.
    /// (A locator scripted to fail would not discriminate: both orderings
    /// would then produce *some* `.failed` reason, and this test could not
    /// tell which check actually ran first.)
    @Test func resolveFailsFastOnAMissingWorkingDirectoryBeforeCheckingClaude() {
        let missingPath = TestScratch.root
            .appendingPathComponent("klassterm-missing-\(UUID().uuidString)").path
        let locator = makeLocator(candidatePaths: ["/yes/claude"], isExecutable: { _ in true })

        let result = CLILaunchPreflight.resolve(
            kind: .claude,
            locator: locator,
            workingDirectory: missingPath,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result)")
            return
        }
        #expect(reason.contains("does not exist"))
    }

    /// The working directory existing as a plain *file* (not a directory)
    /// must also fail. NOT distinct from "does not exist": `resolve`'s guard
    /// is `guard directoryExists, isDirectory.boolValue else { ... }`, a
    /// single combined condition that emits one shared reason string
    /// ("Working directory does not exist or is not a directory: ...") for
    /// both cases - `isDirectory.boolValue` being false is not its own
    /// branch. This test asserts on `reason.contains(filePath)` rather than
    /// on any "not a directory"-specific wording, precisely because no such
    /// wording exists to assert on.
    @Test func resolveFailsWhenWorkingDirectoryIsAFileNotADirectory() throws {
        let filePath = TestScratch.root
            .appendingPathComponent("klassterm-file-\(UUID().uuidString)").path
        FileManager.default.createFile(atPath: filePath, contents: Data("not a directory".utf8))
        defer { try? FileManager.default.removeItem(atPath: filePath) }

        let locator = makeLocator(candidatePaths: ["/yes/claude"], isExecutable: { _ in true })

        let result = CLILaunchPreflight.resolve(
            kind: .claude,
            locator: locator,
            workingDirectory: filePath,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result)")
            return
        }
        #expect(reason.contains(filePath))
    }

    /// A non-executable override names itself specifically in the reason,
    /// rather than silently falling through to a working candidate -
    /// `candidatePaths` here deliberately contains a path that WOULD
    /// resolve, so this discriminates a fall-through bug: if `resolve`
    /// mistakenly tried the candidate list after a bad override, this would
    /// return `.ready(executablePath: "/yes/candidate")` instead of
    /// `.failed`.
    @Test func resolveNamesTheOverridePathWhenItIsSetButNotExecutable() {
        // F9. `UserDefaults(suiteName:)` is not fully isolated from this
        // process's own bundle domain (`com.klassconcepts.KlassTerm` - the
        // test host here IS `KlassTerm.app`): the suite is folded into the
        // shared CFPreferences search list, so a real `KlassTermClaudePath`
        // override an operator has set on this machine could in principle
        // be read instead of the suite-scoped value this test writes below.
        // Currently latent (the key is unset on this machine) - clear the
        // real domain explicitly rather than relying on that.
        // Row R12 (Amendment 2, D12): save the host's own value and restore it
        // when this test returns, so clearing it never deletes an operator's
        // real override.
        let claudeOverrideKey = CLIExecutableLocator.overrideDefaultsKey(for: .claude)
        let claudeOverridePrior = UserDefaults.standard.object(forKey: claudeOverrideKey)
        defer {
            if let claudeOverridePrior {
                UserDefaults.standard.set(claudeOverridePrior, forKey: claudeOverrideKey)
            } else {
                UserDefaults.standard.removeObject(forKey: claudeOverrideKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: claudeOverrideKey)

        let suiteName = "com.klassconcepts.KlassTerm.tests.\(#function).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("/override/not-executable", forKey: CLIExecutableLocator.overrideDefaultsKey(for: .claude))

        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/candidate"] },
            isExecutable: { $0 == "/yes/candidate" }
        )

        let result = CLILaunchPreflight.resolve(
            kind: .claude,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result)")
            return
        }
        #expect(reason.contains("/override/not-executable"))
        #expect(reason.contains("defaults delete"))
        #expect(reason.contains(CLIExecutableLocator.overrideDefaultsKey(for: .claude)))
    }

    /// No override, no matching candidate: the reason lists every searched
    /// path (so an operator can see exactly what was tried) and the
    /// `defaults write` hint to set an override.
    @Test func resolveListsEverySearchedPathWhenClaudeIsNotFound() {
        let candidates = ["/nope/one", "/nope/two", "/nope/three"]
        let locator = makeLocator(candidatePaths: candidates, isExecutable: { _ in false })

        let result = CLILaunchPreflight.resolve(
            kind: .claude,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result)")
            return
        }
        for candidate in candidates {
            #expect(reason.contains(candidate))
        }
        #expect(reason.contains("defaults write"))
    }

    // MARK: - Codex: the reason strings name the CLI that was actually asked for

    /// A locator whose candidate list DIFFERS per CLI, so a reason naming
    /// the wrong list is visible rather than coincidentally identical.
    /// Nothing is executable, so every `resolve` fails and both branches
    /// below reach a reason string.
    private func makeTwoCLILocator(function: String = #function) -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.\(function).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in
                switch kind {
                case .claude: return ["/nope/claude-only-path"]
                case .codex: return ["/nope/codex-only-path"]
                // Pane Actions slice 3: the terminal kind gets its own
                // distinct list, so the per-CLI discrimination holds for it too.
                case .shell: return ["/nope/shell-only-path"]
                // Hermes Agent Support: its own distinct list too.
                case .hermes: return ["/nope/hermes-only-path"]
                }
            },
            isExecutable: { _ in false }
        )
    }

    /// **Row LP1.** A Codex pane whose executable is nowhere on the
    /// candidate list must fail with a reason naming `codex`, never
    /// `claude`.
    ///
    /// **The assertion is a TRIPLE and the negative is the load-bearing
    /// member.** `CLILaunchPreflight`'s two reason strings carry five
    /// Claude-specific sites and only two of them are interpolated from
    /// `overrideDefaultsKey`; the rest are hardcoded prose. An implementer
    /// who kind-derives only the interpolated sites ships a Codex failure
    /// whose prose still says `claude`, and BOTH positives below
    /// (`contains("codex")`, `contains(searched codex path)`) pass against
    /// exactly that half-done change. Only `#expect(!reason.contains(
    /// "claude"))` catches it.
    ///
    /// The `.claude` half is asserted in the same test, not a separate one,
    /// because safety property S3's shape applies here too: the property is
    /// only satisfied if the Codex text is new AND the Claude text is
    /// untouched. A test that checked only the Codex half would pass
    /// against an implementation that renamed both.
    ///
    /// Production edit that makes this fail: leave any of the three
    /// hardcoded `claude` literals in `CLILaunchPreflight`'s "not found"
    /// reason un-derived from `kind`.
    @Test func codexNotFoundNamesCodexEverywhereAndClaudeNowhere() {
        let locator = makeTwoCLILocator()

        let codexResult = CLILaunchPreflight.resolve(
            kind: .codex,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )
        guard case .failed(let codexReason) = codexResult else {
            Issue.record("expected .failed for codex, got \(codexResult)")
            return
        }
        // Premise: the reason really is the "not found" one and really did
        // search the CODEX list, so the wording assertions below are about
        // wording and not about the wrong branch or the wrong list.
        #expect(codexReason.contains("/nope/codex-only-path"), "premise: the codex candidate list was the one searched")
        #expect(!codexReason.contains("/nope/claude-only-path"), "premise: the claude candidate list was not searched")

        #expect(codexReason.contains("codex not found"))
        #expect(codexReason.contains("/path/to/codex"))
        // The member that actually discriminates. Substring, not equality,
        // and deliberately the bare word rather than `KlassTermClaudePath`:
        // it catches the prose literal, the `/path/to/claude` hint and the
        // "claude not found" opener in one assertion.
        #expect(!codexReason.contains("claude"), "a Codex preflight failure still names claude: \(codexReason)")

        // The other half of the property: `.claude` is untouched.
        let claudeResult = CLILaunchPreflight.resolve(
            kind: .claude,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )
        guard case .failed(let claudeReason) = claudeResult else {
            Issue.record("expected .failed for claude, got \(claudeResult)")
            return
        }
        #expect(claudeReason.contains("claude not found"))
        #expect(claudeReason.contains("/path/to/claude"))
        #expect(claudeReason.contains(CLIExecutableLocator.overrideDefaultsKey(for: .claude)))
        #expect(!claudeReason.contains("codex"), "the Claude reason must not have been generalised into naming both")
    }

    /// **Row LP2.** A Codex override that is set but not executable must
    /// fail loudly naming that override and the CODEX defaults key, never
    /// silently falling through to the candidate list and never naming
    /// Claude's key.
    ///
    /// Same triple as row LP1 above, applied to the OTHER reason string,
    /// and here the negative catches a specific line: the override reason's
    /// second line hardcodes the literal `KlassTermClaudePath` in prose
    /// while its fourth line interpolates the key. An implementer who
    /// changes only the interpolation ships a Codex failure reading
    /// "KlassTermClaudePath ... points at that path" directly above
    /// "defaults delete ... KlassTermCodexPath". The two positives pass
    /// against precisely that; `#expect(!reason.contains("KlassTermClaudePath"))`
    /// does not.
    ///
    /// The override is written under whatever key `overrideDefaultsKey(for:
    /// .codex)` currently returns rather than under a hard literal, so this
    /// test stays about the WORDING; the key's own value is pinned by
    /// `CLIExecutableLocatorTests
    /// .theOverrideKeysAreTheLiteralStringsOperatorsAlreadyType`.
    ///
    /// Production edit that makes this fail: leave the prose
    /// `KlassTermClaudePath` or the prose `claude` in
    /// `CLILaunchPreflight`'s override reason un-derived from `kind`.
    @Test func aNonExecutableCodexOverrideNamesTheCodexKeyAndNeverTheClaudeOne() {
        // Row R12 (Amendment 2, D12): save the host's own value and restore it
        // when this test returns, so clearing it never deletes an operator's
        // real override.
        let codexOverrideKey = CLIExecutableLocator.overrideDefaultsKey(for: .codex)
        let codexOverridePrior = UserDefaults.standard.object(forKey: codexOverrideKey)
        defer {
            if let codexOverridePrior {
                UserDefaults.standard.set(codexOverridePrior, forKey: codexOverrideKey)
            } else {
                UserDefaults.standard.removeObject(forKey: codexOverrideKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: codexOverrideKey)

        let suiteName = "com.klassconcepts.KlassTerm.tests.\(#function).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("/override/codex-not-executable", forKey: CLIExecutableLocator.overrideDefaultsKey(for: .codex))

        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/candidate"] },
            isExecutable: { $0 == "/yes/candidate" }
        )

        let result = CLILaunchPreflight.resolve(
            kind: .codex,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result) - a bad override fell through to the candidate list")
            return
        }
        // Premise: this is the OVERRIDE reason, not the not-found one, so
        // the wording assertions below are about the right string.
        #expect(reason.contains("/override/codex-not-executable"), "premise: the override branch was the one taken")

        #expect(reason.contains("codex override is set but not executable"))
        #expect(reason.contains(CLIExecutableLocator.overrideDefaultsKey(for: .codex)))
        // The member that actually discriminates: the prose literal on the
        // reason's second line, which no interpolation touches.
        #expect(!reason.contains("KlassTermClaudePath"), "a Codex override failure still names Claude's defaults key in prose: \(reason)")
        #expect(!reason.contains("claude"), "a Codex override failure still names claude: \(reason)")
    }

    // MARK: - Hermes Agent Support (batch 2): rows L6 and K8 (preflight half)

    /// **Row L6, override branch.** A `KlassTermHermesPath` override that is
    /// set but not executable fails preflight naming `hermes`, the Hermes
    /// key in prose and in the `defaults delete` line, and never Claude's or
    /// Codex's key or name. The candidate list holds a path that WOULD
    /// resolve, so a fall-through bug returns `.ready` instead.
    ///
    /// The override is written under the LITERAL key, not under
    /// `overrideDefaultsKey(for: .hermes)`, so a wrong key fails here rather
    /// than agreeing with itself on both sides.
    ///
    /// Production edit that makes this fail: give `.hermes` any override
    /// key other than `KlassTermHermesPath` (including Claude's or Codex's),
    /// or let the preflight prose name a fixed CLI.
    ///
    /// **Predicted RED before implementation**: the stub key is `"STUB"`,
    /// so the literal-key override is never read, `/yes/candidate` resolves
    /// and the guard records "expected .failed, got ready(executablePath:
    /// \"/yes/candidate\")".
    @Test func aNonExecutableHermesOverrideNamesTheHermesKeyAndNeverClaudeOrCodex() {
        // F9, as in the Claude and Codex override tests above.
        // Row R12 (Amendment 2, D12): save the host's own value and restore it
        // when this test returns, so clearing it never deletes an operator's
        // real override.
        let hermesOverrideKey = "KlassTermHermesPath"
        let hermesOverridePrior = UserDefaults.standard.object(forKey: hermesOverrideKey)
        defer {
            if let hermesOverridePrior {
                UserDefaults.standard.set(hermesOverridePrior, forKey: hermesOverrideKey)
            } else {
                UserDefaults.standard.removeObject(forKey: hermesOverrideKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: hermesOverrideKey)

        let suiteName = "com.klassconcepts.KlassTerm.tests.\(#function).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("premise: a throwaway defaults suite can be created")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("/override/hermes-not-executable", forKey: "KlassTermHermesPath")

        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/candidate"] },
            isExecutable: { $0 == "/yes/candidate" }
        )

        let result = CLILaunchPreflight.resolve(
            kind: .hermes,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed, got \(result) - a Hermes override at KlassTermHermesPath was not honoured")
            return
        }
        // Premise: the override branch, not the not-found one.
        #expect(reason.contains("/override/hermes-not-executable"), "premise: the override branch was the one taken")

        #expect(reason.contains("hermes override is set but not executable"))
        #expect(reason.contains("KlassTermHermesPath (defaults domain com.klassconcepts.KlassTerm.tests)"))
        #expect(reason.contains("defaults delete com.klassconcepts.KlassTerm.tests KlassTermHermesPath"))
        #expect(!reason.contains("KlassTermClaudePath"), "a Hermes override failure names Claude's key: \(reason)")
        #expect(!reason.contains("KlassTermCodexPath"), "a Hermes override failure names Codex's key: \(reason)")
        #expect(!reason.contains("claude"), "a Hermes override failure names claude: \(reason)")
        #expect(!reason.contains("codex"), "a Hermes override failure names codex: \(reason)")
    }

    /// **Rows L6 (not-found branch) and K8 (preflight half).** A Mac with no
    /// Hermes installed (for example one a KlassTerm database was copied to)
    /// fails preflight with a reason that lists the four Hermes candidate
    /// paths in order and the exact `defaults write ... KlassTermHermesPath
    /// /path/to/hermes` hint, and names neither Claude nor Codex nor any nvm
    /// path.
    ///
    /// The locator's candidate closure is the production composition
    /// (`CLIExecutableLocator.allCandidatePaths`, the same call
    /// `PaneWorkspace` and `PaneSession` install), with a home of `/H` and a
    /// non-empty nvm lister, so the reason reflects the list a real pane
    /// would search. `PaneSession.attemptSpawn` passes its own `cli` as
    /// `kind:` (`PaneSession.swift`, the `CLILaunchPreflight.resolve` call);
    /// the restore half of K8 (stored handle untouched) is batch 4.
    ///
    /// Production edit that makes this fail: drop, add or reorder a Hermes
    /// candidate; expand nvm for Hermes; give `.hermes` another key.
    ///
    /// **Predicted RED before implementation**: the stub candidate list is
    /// `[]` and the key is `"STUB"`, so the searched block and the
    /// `defaults write` line both fail to match.
    @Test func hermesNotFoundListsTheFourHermesPathsAndTheHermesDefaultsWriteHint() {
        // F9: a real Hermes (or Codex, for the paired positive) override on
        // the host would turn this into the override branch.
        // Row R12 (Amendment 2, D12): save the host's own value and restore it
        // when this test returns, so clearing it never deletes an operator's
        // real override.
        let hermesOverrideKey = "KlassTermHermesPath"
        let hermesOverridePrior = UserDefaults.standard.object(forKey: hermesOverrideKey)
        defer {
            if let hermesOverridePrior {
                UserDefaults.standard.set(hermesOverridePrior, forKey: hermesOverrideKey)
            } else {
                UserDefaults.standard.removeObject(forKey: hermesOverrideKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: hermesOverrideKey)
        // Row R12 (Amendment 2, D12): save the host's own value and restore it
        // when this test returns, so clearing it never deletes an operator's
        // real override.
        let codexOverrideKey = "KlassTermCodexPath"
        let codexOverridePrior = UserDefaults.standard.object(forKey: codexOverrideKey)
        defer {
            if let codexOverridePrior {
                UserDefaults.standard.set(codexOverridePrior, forKey: codexOverrideKey)
            } else {
                UserDefaults.standard.removeObject(forKey: codexOverrideKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: codexOverrideKey)

        let suiteName = "com.klassconcepts.KlassTerm.tests.\(#function).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("premise: a throwaway defaults suite can be created")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { kind in
                CLIExecutableLocator.allCandidatePaths(kind: kind, homeDirectory: "/H", listVersions: { _ in ["v26.5.0"] })
            },
            isExecutable: { _ in false }
        )

        let result = CLILaunchPreflight.resolve(
            kind: .hermes,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        guard case .failed(let reason) = result else {
            Issue.record("expected .failed with nothing executable, got \(result)")
            return
        }
        // Premise: the not-found branch, not the override one.
        #expect(!reason.contains("override is set"), "premise: no override was read: \(reason)")

        let searchedBlock = """
            hermes not found. Searched, in order:
            /H/.local/bin/hermes
            /opt/homebrew/bin/hermes
            /usr/local/bin/hermes
            /Applications/Hermes Agent.app/Contents/Resources/agent-payload/bin/hermes

            """
        #expect(reason.hasPrefix(searchedBlock), "Hermes not-found reason: \(reason)")
        #expect(reason.contains("defaults write com.klassconcepts.KlassTerm.tests KlassTermHermesPath /path/to/hermes"))
        #expect(!reason.contains("claude"), "a Hermes not-found reason names claude: \(reason)")
        #expect(!reason.contains("codex"), "a Hermes not-found reason names codex: \(reason)")
        #expect(!reason.contains("/.nvm/"), "a Hermes not-found reason lists an nvm path: \(reason)")

        // Paired positive: the same locator does list an nvm path for Codex,
        // so the absence above is Hermes's rule and not an inert lister.
        let codexResult = CLILaunchPreflight.resolve(
            kind: .codex,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )
        guard case .failed(let codexReason) = codexResult else {
            Issue.record("premise: expected .failed for codex, got \(codexResult)")
            return
        }
        #expect(codexReason.contains("/H/.nvm/versions/node/v26.5.0/bin/codex"), "premise: the lister expands for Codex")
    }

    @Test func resolveSucceedsWithTheResolvedExecutablePath() {
        let locator = makeLocator(candidatePaths: ["/nope/one", "/yes/two"], isExecutable: { $0 == "/yes/two" })

        let result = CLILaunchPreflight.resolve(
            kind: .claude,
            locator: locator,
            workingDirectory: TestScratch.root.path,
            bundleIdentifier: "com.klassconcepts.KlassTerm.tests"
        )

        #expect(result == .ready(executablePath: "/yes/two"))
    }
}
