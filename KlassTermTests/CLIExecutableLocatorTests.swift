import Foundation
import Testing
@testable import KlassTerm

/// Every `UserDefaults` use here goes through a throwaway suite created per
/// test, never `.standard` - a real `.standard` read risks picking up
/// whatever `KlassTermClaudePath` override a developer left set on this
/// machine from the spike's own manual pre-flight-failure test (plan step
/// 19: `defaults write com.klassconcepts.KlassTerm KlassTermClaudePath
/// /nope/claude`).
@Suite("CLIExecutableLocator")
struct CLIExecutableLocatorTests {

    private func makeDefaults(function: String = #function) -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.klassconcepts.KlassTerm.tests.\(function).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test func firstExecutableCandidateWins() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let candidates = ["/nope/one", "/nope/two", "/yes/three", "/yes/four"]
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in candidates },
            isExecutable: { $0 == "/yes/three" || $0 == "/yes/four" }
        )
        #expect(locator.resolve(kind: .claude) == "/yes/three")
    }

    @Test func nilWhenNoCandidateMatches() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/nope/one", "/nope/two"] },
            isExecutable: { _ in false }
        )
        #expect(locator.resolve(kind: .claude) == nil)
    }

    @Test func overrideBeatsCandidateList() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("/override/claude", forKey: CLIExecutableLocator.overrideDefaultsKey(for: .claude))
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/one"] },
            isExecutable: { _ in true }
        )
        #expect(locator.resolve(kind: .claude) == "/override/claude")
    }

    /// Demonstrates the override is scoped to the injected suite, not some
    /// process-wide default - a locator built against a different suite
    /// must not see it, which is the property that matters ("read from an
    /// injected suite, never `.standard`") without this test itself ever
    /// touching `.standard`.
    @Test func overrideDoesNotLeakAcrossSuites() {
        let (suiteWithOverride, suiteWithOverrideName) = makeDefaults(function: "overrideDoesNotLeakAcrossSuites.withOverride")
        defer { suiteWithOverride.removePersistentDomain(forName: suiteWithOverrideName) }
        suiteWithOverride.set("/override/claude", forKey: CLIExecutableLocator.overrideDefaultsKey(for: .claude))

        let (suiteWithoutOverride, suiteWithoutOverrideName) = makeDefaults(function: "overrideDoesNotLeakAcrossSuites.withoutOverride")
        defer { suiteWithoutOverride.removePersistentDomain(forName: suiteWithoutOverrideName) }

        let locator = CLIExecutableLocator(
            defaults: suiteWithoutOverride,
            candidatePaths: { _ in ["/yes/one"] },
            isExecutable: { _ in true }
        )
        #expect(locator.resolve(kind: .claude) == "/yes/one")
    }

    @Test func searchedPathsMatchesCandidateListInOrder() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let candidates = ["/a", "/b", "/c"]
        let locator = CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in candidates }, isExecutable: { _ in false })
        #expect(locator.searchedPaths(kind: .claude) == candidates)
    }

    /// `resolve()` guards `!override.isEmpty` before honoring the override
    /// key, so an empty string left in defaults (e.g. a `defaults write`
    /// typo, or a preference pane that writes `""` instead of removing the
    /// key) must fall through to the candidate list rather than resolving to
    /// an empty path.
    /// The defect that made plan step 19 unverifiable: the override used to be
    /// returned without an executability check, so pointing
    /// `KlassTermClaudePath` at a bogus path (which step 19 does deliberately,
    /// to watch the guard fire) produced a spawn rather than the banner. The
    /// child then died in `execve` and surfaced as raw wait status 32512, which
    /// is indistinguishable from a session that launched and quit, so the guard
    /// read as broken when it had simply never been reached.
    @Test func nonExecutableOverrideResolvesToNil() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("/nope/claude", forKey: CLIExecutableLocator.overrideDefaultsKey(for: .claude))
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/one"] },
            isExecutable: { $0 == "/yes/one" }
        )
        // Deliberately does NOT fall through to the working candidate: a stale
        // override quietly resolving to a different `claude` than the operator
        // set is its own confusing bug.
        #expect(locator.resolve(kind: .claude) == nil)
    }

    /// `overrideValue` is what lets the banner say "your override is wrong"
    /// instead of "nothing found", so it must survive a failed `resolve()`.
    @Test func overrideValueSurvivesAFailedResolveSoTheBannerCanNameIt() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("/nope/claude", forKey: CLIExecutableLocator.overrideDefaultsKey(for: .claude))
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/one"] },
            isExecutable: { $0 == "/yes/one" }
        )
        #expect(locator.resolve(kind: .claude) == nil)
        #expect(locator.overrideValue(kind: .claude) == "/nope/claude")
    }

    /// **The override key strings themselves, asserted against HARD
    /// LITERALS rather than against the constant.**
    ///
    /// `PaneSupportTests.resolveNamesTheOverridePathWhenItIsSetButNotExecutable`
    /// asserts `reason.contains(CLIExecutableLocator.overrideDefaultsKey(for:
    /// .claude))`, which cannot catch a changed key: both sides of that
    /// comparison read the same production constant, so it passes for any
    /// value the two agree on. It catches a preflight that stopped
    /// interpolating the key at all, and nothing more. This test is the
    /// other half.
    ///
    /// Why the `.claude` literal matters: the key is a `UserDefaults` key an
    /// operator may already have set with `defaults write com.klassconcepts
    /// .KlassTerm KlassTermClaudePath /path/to/claude`. Renaming it in
    /// passing during a CLI-generalisation rename would silently stop
    /// honouring every existing override, with no error anywhere.
    ///
    /// Production edit that makes either half fail: change either string
    /// returned by `overrideDefaultsKey(for:)`.
    @Test func theOverrideKeysAreTheLiteralStringsOperatorsAlreadyType() {
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .claude) == "KlassTermClaudePath")
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .codex) == "KlassTermCodexPath")
        // Paired positive: the two keys are genuinely distinct, so an
        // implementation returning one string for both CLIs fails here even
        // if a future edit made both literals match one of the two above.
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .claude) != CLIExecutableLocator.overrideDefaultsKey(for: .codex))
    }

    // MARK: - The candidate lists themselves (plan section 4.2a)

    /// **Full-array equality against literals, with a `homeDirectory` that
    /// is obviously not a real path.**
    ///
    /// `/H` is doing real work rather than being terse: it proves the
    /// interpolation happens, and it cannot be satisfied by a list of
    /// real-looking hardcoded constants. A property test (every entry
    /// absolute, every last component `codex`) was considered and rejected
    /// as vacuous: `["/STUB/codex"]` satisfies it. That is the same
    /// substring transparency that already bit this suite once, where
    /// `"STUB-KlassTermCodexPath"` contains `"KlassTermCodexPath"` and
    /// passed every `contains` assertion on the key.
    ///
    /// Provenance of each Codex literal, none of them invented:
    /// `~/.local/bin/codex` is read off the official installer
    /// (`BIN_DIR="${CODEX_INSTALL_DIR:-$HOME/.local/bin}"`);
    /// `/opt/homebrew/bin/codex` is the Apple Silicon cask prefix named in
    /// the project README; `/usr/local/bin/codex` is Homebrew on Intel and
    /// npm's default system prefix. THREE, not four: the `.claude` list's
    /// fourth entry is Claude Code's legacy local-install migration path
    /// and Codex has no analogue, so a fourth would be invented for
    /// symmetry.
    ///
    /// The `.claude` assertion is not redundant with the suite's other
    /// tests. It is the second cheap proof that the `CLIExecutableLocator`
    /// rename preserved values: this function grew a `kind:` parameter, and
    /// a botched switch would change the Claude list while every
    /// `.codex` assertion still passed.
    ///
    /// Production edit that makes this fail: any change to either returned
    /// list, including reordering it.
    @Test func defaultCandidatePathsAreTheExactLiteralListForEachCLI() {
        let codex = CLIExecutableLocator.defaultCandidatePaths(kind: .codex, homeDirectory: "/H")
        let claude = CLIExecutableLocator.defaultCandidatePaths(kind: .claude, homeDirectory: "/H")

        #expect(codex == [
            "/H/.local/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
        ])
        #expect(claude == [
            "/H/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "/H/.claude/local/claude",
        ])
        // Cheap and discriminating: a copy-paste that left one `claude`
        // entry in the Codex list passes both assertions above only if the
        // literal happens to match, but passes every OTHER assertion in
        // this suite regardless. This one does not.
        #expect(Set(codex).isDisjoint(with: Set(claude)))
    }

    /// **Rows LP1 and LP9.** A static list cannot name an nvm install,
    /// because the version component is unknowable, and on the one machine
    /// measured an nvm install is the only Codex there is.
    ///
    /// **`v9.0.0` is the whole point of this fixture.** A lexicographic
    /// sort puts `v9.0.0` FIRST ("v9" > "v2" as strings); only a numeric
    /// sort puts it LAST. A fixture of just `v20.1.0` and `v26.5.0` passes
    /// under either sort and proves nothing about which one was written.
    /// `lts` and `.DS_Store` pin that a non-version entry is DROPPED rather
    /// than interpolated into a nonsense path such as
    /// `/H/.nvm/versions/node/.DS_Store/bin/codex`, which `isExecutable`
    /// would then reject silently, hiding the bug.
    ///
    /// The captured directory is asserted too, and it is not decoration: a
    /// function that returned the right-shaped list without ever consulting
    /// the lister would pass the array assertion on a fixture and find
    /// nothing on a real machine.
    ///
    /// Production edit that makes this fail: sort ascending, sort
    /// lexicographically, keep non-version entries, or enumerate a
    /// directory other than `<home>/.nvm/versions/node`.
    @Test func nvmCandidatePathsSortVersionsNumericallyDescendingAndDropNonVersions() {
        var listedDirectory: String?
        let paths = CLIExecutableLocator.nvmCandidatePaths(
            homeDirectory: "/H",
            listVersions: { directory in
                listedDirectory = directory
                return ["v20.1.0", "v26.5.0", "v9.0.0", "lts", ".DS_Store"]
            }
        )

        #expect(paths == [
            "/H/.nvm/versions/node/v26.5.0/bin/codex",
            "/H/.nvm/versions/node/v20.1.0/bin/codex",
            "/H/.nvm/versions/node/v9.0.0/bin/codex",
        ])
        #expect(listedDirectory == "/H/.nvm/versions/node", "the lister was never called, or was called on the wrong directory")
    }

    /// The empty cases, separated from the fixture above so a nil-return
    /// implementation cannot pass by accident. A machine with no nvm at all
    /// is the common case, not an edge one, and it must produce an empty
    /// list rather than one entry pointing at a directory that is not
    /// there.
    ///
    /// Production edit that makes this fail: return a placeholder entry
    /// when the lister yields nothing, or force-unwrap the first version.
    @Test func nvmCandidatePathsAreEmptyWhenNothingVersionShapedIsPresent() {
        #expect(CLIExecutableLocator.nvmCandidatePaths(homeDirectory: "/H", listVersions: { _ in [] }) == [])
        #expect(CLIExecutableLocator.nvmCandidatePaths(homeDirectory: "/H", listVersions: { _ in ["lts", ".DS_Store", "node"] }) == [])
        // Paired positive: the same function with ONE version-shaped entry
        // does return a path, so the two empty results above are the
        // filter working rather than the function being inert.
        #expect(CLIExecutableLocator.nvmCandidatePaths(homeDirectory: "/H", listVersions: { _ in ["v1.2.3"] }) == ["/H/.nvm/versions/node/v1.2.3/bin/codex"])
    }

    // MARK: - The composition: the whole list, in the order that decides precedence

    /// **One equality, six discriminations, which is why it is one
    /// assertion and not six.** A static-only build fails on count; an
    /// nvm-only build fails on count; nvm entries placed FIRST fails, and
    /// that one matters most because it would let an nvm Codex beat a
    /// native install and silently invert the precedence this design
    /// states; a lexicographic sort fails, since `v9.0.0` would lead; a
    /// build that keeps `lts` fails; and a build that ignores
    /// `homeDirectory` fails on `/H`.
    ///
    /// This is the pure-function half. It cannot tell you the composition
    /// is ever REACHED, which is a different claim and the one that was
    /// actually false in this tree:
    /// `CandidatePathCompositionScanTests` holds that half.
    ///
    /// Production edit that makes this fail: return only the static
    /// entries, append the nvm entries before them, sort the versions
    /// ascending or lexicographically, or keep non-version directory
    /// entries.
    @Test func allCandidatePathsForCodexIsTheStaticThreeThenTheNvmExpansionNewestFirst() {
        let paths = CLIExecutableLocator.allCandidatePaths(
            kind: .codex,
            homeDirectory: "/H",
            listVersions: { _ in ["v20.1.0", "v26.5.0", "v9.0.0", "lts"] }
        )

        #expect(paths == [
            "/H/.local/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "/H/.nvm/versions/node/v26.5.0/bin/codex",
            "/H/.nvm/versions/node/v20.1.0/bin/codex",
            "/H/.nvm/versions/node/v9.0.0/bin/codex",
        ])
    }

    /// **The `listVersions` closure here is deliberately NON-EMPTY, and
    /// that is the whole discriminating power of this test.** With an empty
    /// list it would pass against a build that expanded nvm for BOTH kinds,
    /// which is the plausible wrong implementation: a single concatenation
    /// with no `kind` check reads as simpler and is wrong.
    ///
    /// `.claude` gets no nvm entries because this slice's commit sequencing
    /// rests on Claude resolution being byte-for-byte unchanged, extending
    /// it later is purely additive, and `~/.local/bin/claude` is a native
    /// binary with no Node shim underneath it, so no Claude case in
    /// evidence needs it.
    ///
    /// Exactly four entries, asserted as a full array rather than a count,
    /// so a build appending nvm paths fails on content as well as length.
    ///
    /// Production edit that makes this fail: append the nvm expansion for
    /// every kind rather than for `.codex` alone.
    @Test func allCandidatePathsForClaudeNeverExpandsNvmEvenWhenVersionsExist() {
        let paths = CLIExecutableLocator.allCandidatePaths(
            kind: .claude,
            homeDirectory: "/H",
            listVersions: { _ in ["v26.5.0"] }
        )

        #expect(paths == [
            "/H/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "/H/.claude/local/claude",
        ])
    }

    // MARK: - Hermes Agent Support (batch 2, row L5)

    /// The four Hermes candidates for home `/H`, written out by hand from the
    /// plan's Q9: the installer's `~/.local/bin` symlink, Homebrew on Apple
    /// Silicon and on Intel, and the installer's symlink target inside the
    /// public `Hermes Agent.app` bundle.
    private static let hermesCandidatesForH = [
        "/H/.local/bin/hermes",
        "/opt/homebrew/bin/hermes",
        "/usr/local/bin/hermes",
        "/Applications/Hermes Agent.app/Contents/Resources/agent-payload/bin/hermes",
    ]

    /// **Row L5, override key.** `overrideDefaultsKey(for: .hermes)` is the
    /// literal `"KlassTermHermesPath"` and differs from every other kind's
    /// key. Asserted against a hard literal for the same reason as
    /// `theOverrideKeysAreTheLiteralStringsOperatorsAlreadyType`: the
    /// preflight reason reads the key back from the same function, so only
    /// a literal catches a wrong value.
    ///
    /// Production edit that makes this fail: return any other string for
    /// `.hermes`, including Claude's or Codex's key.
    ///
    /// **Predicted RED before implementation**: the key is `"STUB"`.
    @Test func theHermesOverrideKeyIsKlassTermHermesPath() {
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .hermes) == "KlassTermHermesPath")
        let others = [CLIKind.claude, .codex, .shell].map { CLIExecutableLocator.overrideDefaultsKey(for: $0) }
        // Premise: the other keys are the known literals, so the
        // distinctness check below is against real values.
        #expect(others == ["KlassTermClaudePath", "KlassTermCodexPath", "KlassTermShellPath"], "premise: the other kinds' keys")
        #expect(!others.contains(CLIExecutableLocator.overrideDefaultsKey(for: .hermes)), "Hermes shares another kind's override key")
    }

    /// **Row L5, override honoured through `resolve`.** An override written
    /// under the LITERAL key `KlassTermHermesPath` (not under whatever the
    /// function returns) wins over a working candidate for `.hermes`, and
    /// an override under Claude's literal key does not reach a Hermes
    /// resolve. This is the operator-facing half: `defaults write ...
    /// KlassTermHermesPath /path` must actually take effect.
    ///
    /// Production edit that makes this fail: read the override for
    /// `.hermes` from any key other than `KlassTermHermesPath`.
    ///
    /// **Predicted RED before implementation**: the stub reads key
    /// `"STUB"`, so the override is ignored and the candidate
    /// `/yes/hermes-candidate` resolves instead of `/override/hermes`.
    @Test func aKlassTermHermesPathOverrideIsWhatAHermesResolveHonours() {
        // F9 (see `PaneSupportTests.resolveNamesTheOverridePathWhenItIsSetButNotExecutable`):
        // a suite read can fall through to the test host's own domain, so a
        // real Hermes override left on the host would decide the first
        // assertion below. Clear it explicitly.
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
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Paired negative first: Claude's key set, Hermes's not.
        defaults.set("/override/claude", forKey: "KlassTermClaudePath")
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/hermes-candidate"] },
            isExecutable: { _ in true }
        )
        #expect(locator.resolve(kind: .hermes) == "/yes/hermes-candidate", "Claude's override reached a Hermes resolve")
        // Premise: the Claude override is live for Claude, so the line above
        // is about key scoping and not an unread suite.
        #expect(locator.resolve(kind: .claude) == "/override/claude", "premise: the suite's override is readable")

        defaults.set("/override/hermes", forKey: "KlassTermHermesPath")
        #expect(locator.resolve(kind: .hermes) == "/override/hermes")
        #expect(locator.overrideValue(kind: .hermes) == "/override/hermes")
    }

    /// **Row L5, candidate list.** `defaultCandidatePaths(kind: .hermes,
    /// homeDirectory: "/H")` is exactly the four Q9 paths in order. `/H`
    /// proves the home-directory interpolation (a hard-coded real-looking
    /// path cannot satisfy it), and the list is disjoint from the Claude and
    /// Codex lists.
    ///
    /// Production edit that makes this fail: drop, add or reorder any
    /// entry; hard-code a home directory; return the Codex list.
    ///
    /// **Predicted RED before implementation**: the list is `[]`.
    @Test func defaultCandidatePathsForHermesAreTheFourInstallerPathsInOrder() {
        let hermes = CLIExecutableLocator.defaultCandidatePaths(kind: .hermes, homeDirectory: "/H")
        #expect(hermes == Self.hermesCandidatesForH)

        let claude = CLIExecutableLocator.defaultCandidatePaths(kind: .claude, homeDirectory: "/H")
        let codex = CLIExecutableLocator.defaultCandidatePaths(kind: .codex, homeDirectory: "/H")
        // Premise: the other lists are non-empty, so disjointness is not
        // vacuous.
        #expect(!claude.isEmpty && !codex.isEmpty, "premise: the Claude and Codex lists are populated")
        #expect(Set(hermes).isDisjoint(with: Set(claude + codex)), "a Claude or Codex path is in the Hermes list: \(hermes)")
    }

    /// **Row L5, composition.** `allCandidatePaths(kind: .hermes, ...)` is
    /// the four static entries only, even when the nvm lister returns a
    /// version (nvm expansion is Codex-only). The lister here is non-empty
    /// on purpose, for the reason
    /// `allCandidatePathsForClaudeNeverExpandsNvmEvenWhenVersionsExist`
    /// gives. This is the function both production locators call.
    ///
    /// Production edit that makes this fail: expand nvm for every kind;
    /// return a Hermes list other than the four Q9 paths.
    ///
    /// **Predicted RED before implementation**: the list is `[]`.
    @Test func allCandidatePathsForHermesNeverExpandsNvmEvenWhenVersionsExist() {
        let paths = CLIExecutableLocator.allCandidatePaths(
            kind: .hermes,
            homeDirectory: "/H",
            listVersions: { _ in ["v26.5.0"] }
        )
        #expect(paths == Self.hermesCandidatesForH)
        #expect(!paths.contains { $0.contains("/.nvm/") }, "nvm entries in the Hermes list: \(paths)")

        // Paired positive: the same lister does expand for Codex, so the
        // absence above is the kind rule and not an inert lister.
        let codex = CLIExecutableLocator.allCandidatePaths(kind: .codex, homeDirectory: "/H", listVersions: { _ in ["v26.5.0"] })
        #expect(codex.contains("/H/.nvm/versions/node/v26.5.0/bin/codex"), "premise: the lister expands for Codex")
    }

    @Test func emptyOverrideFallsBackToCandidateList() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("", forKey: CLIExecutableLocator.overrideDefaultsKey(for: .claude))
        let locator = CLIExecutableLocator(
            defaults: defaults,
            candidatePaths: { _ in ["/yes/one"] },
            isExecutable: { _ in true }
        )
        #expect(locator.resolve(kind: .claude) == "/yes/one")
    }
}
