import Darwin
import Foundation
import SwiftTerm
import Testing
@testable import Flightdeck

@Suite("ChildEnvironment")
struct ChildEnvironmentTests {

    @Test func containsExactlyOneEachOfTermColortermAndPath() {
        let environment = ChildEnvironment.make(homeDirectory: "/Users/spike-test-home")

        let termEntries = environment.filter { $0.hasPrefix("TERM=") }
        let colortermEntries = environment.filter { $0.hasPrefix("COLORTERM=") }
        let pathEntries = environment.filter { $0.hasPrefix("PATH=") }

        #expect(termEntries == ["TERM=xterm-256color"])
        #expect(colortermEntries == ["COLORTERM=truecolor"])
        #expect(pathEntries.count == 1)
    }

    /// Not tautological: `TERM`/`COLORTERM` come from SwiftTerm's
    /// `getEnvironmentVariables`, which deliberately omits `PATH` (verified
    /// against SwiftTerm v1.20.0 source, see `ChildEnvironment`'s header
    /// comment). This is a real regression guard - it fails if a future
    /// SwiftTerm version starts emitting `PATH` itself (producing a
    /// duplicate) or if `ChildEnvironment` is changed to inherit
    /// `ProcessInfo.processInfo.environment["PATH"]` instead of building
    /// the explicit literal.
    @Test func pathEqualsExplicitLiteralEvenWhenTestHostPathDiffers() {
        let fakeHome = "/Users/spike-test-home-\(UUID().uuidString)"
        let environment = ChildEnvironment.make(homeDirectory: fakeHome)

        let pathEntry = environment.first(where: { $0.hasPrefix("PATH=") })
        let expectedPath = "PATH=\(ChildEnvironment.pathEntries(homeDirectory: fakeHome).joined(separator: ":"))"
        #expect(pathEntry == expectedPath)

        let testHostPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        #expect(pathEntry != "PATH=\(testHostPath)")
    }

    // MARK: - Row LP8: the resolved executable's own directory leads PATH

    /// Splits the child environment's single `PATH=` entry into its ordered
    /// directories. `try #require` rather than a force-unwrap: a missing
    /// `PATH` must fail this test, not kill the host and take the rest of
    /// the suite with it.
    private func pathDirectories(_ environment: [String]) throws -> [String] {
        let entry = try #require(environment.first(where: { $0.hasPrefix("PATH=") }), "the child environment carries no PATH at all")
        return String(entry.dropFirst("PATH=".count)).split(separator: ":").map(String.init)
    }

    /// **Row LP8.** An npm-installed `codex` is a Node script, not a native
    /// binary: `~/.nvm/versions/node/<v>/bin/codex` symlinks to `codex.js`,
    /// whose first line is `#!/usr/bin/env node`. Running it needs `node`
    /// on the child's `PATH`, and `pathEntries` contains no nvm directory
    /// and never can, because the version component is unknowable. So the
    /// directory the locator resolved this spawn goes on the FRONT, which
    /// is the one entry that carries `node` alongside `codex`.
    ///
    /// **Why this fails silently without the test.** It works on the
    /// machine this was measured on only because `/usr/local/bin/node`
    /// happens to exist, a standalone Node unrelated to nvm. On an nvm-only
    /// machine the child execs and dies at `/usr/bin/env node`, the pane
    /// reads `.exited`, and nothing anywhere names Node. That is
    /// `pty-and-terminal.md` line 19's shape a third time: the observable
    /// is right and the mechanism is not the one anybody would assume.
    ///
    /// The expected array is written out in full rather than built from
    /// `pathEntries(homeDirectory:)`, so both sides have independent
    /// provenance: an edit that changed the seven base entries AND this
    /// expectation together would otherwise still pass.
    ///
    /// Production edit that makes this fail: ignore `executableDirectory`,
    /// or append it instead of prepending it.
    @Test func theResolvedExecutableDirectoryLeadsThePath() throws {
        let environment = ChildEnvironment.make(
            homeDirectory: "/H",
            executableDirectory: "/H/.nvm/versions/node/v26.5.0/bin"
        )

        let directories = try pathDirectories(environment)
        #expect(directories.first == "/H/.nvm/versions/node/v26.5.0/bin")
        #expect(directories == [
            "/H/.nvm/versions/node/v26.5.0/bin",
            "/H/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ])
    }

    /// The paired positive for the test above, and the reason the parameter
    /// is defaulted `nil` rather than required: a caller with no resolved
    /// executable gets the plain seven-entry `PATH`, unchanged from before
    /// this parameter existed. Without this, an implementation that
    /// prepended some fixed directory unconditionally would pass the
    /// prepend test and quietly change every Claude pane's `PATH` too.
    ///
    /// Production edit that makes this fail: prepend anything when
    /// `executableDirectory` is `nil`.
    @Test func omittingTheExecutableDirectoryLeavesThePathExactlyAsItWas() throws {
        let directories = try pathDirectories(ChildEnvironment.make(homeDirectory: "/H"))

        #expect(directories == [
            "/H/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ])
    }

    /// **T-A2-7 (Amendment 2, safety property S10). The prepend exists to
    /// make a directory REACHABLE, and a directory already on `PATH` is
    /// already reachable**, so nothing is inserted and nothing moves.
    ///
    /// **The rationale this doc comment replaces was false, and that is why
    /// the body changed rather than only its numbers** (matrix row PX7).
    /// The previous version said a duplicate entry is "harmless because
    /// lookup takes the first match, which is the same directory either
    /// way". That is true of the RESOLVED BINARY and false of every other
    /// name the child looks up: the duplicate's FIRST occurrence is a
    /// promotion, so prepending `/opt/homebrew/bin` outranks
    /// `<home>/.local/bin` for `node`, `git`, `python` and every user shim,
    /// and prepending `/usr/local/bin` (npm's default prefix, candidate
    /// three for BOTH CLIs) outranks both of those on Apple Silicon. A
    /// test passing for a stated reason that is false is worse than no
    /// test, which is why this is a rewrite and not a renumber.
    ///
    /// **The forbidden edit is narrower than "do not deduplicate", and the
    /// distinction is the whole of property S10.** SKIPPING an insert never
    /// moves anything. REMOVING a later occurrence does, and that is the
    /// "tidy-up" the plan correctly feared; the plan conflated the two.
    /// Only the removal shape reorders `PATH`, and the full-array equality
    /// below is what catches it: a dedup-by-removal yields
    /// `["/usr/local/bin", "<home>/.local/bin", "/opt/homebrew/bin",
    /// "/usr/bin", ...]`, seven entries in the WRONG order, which the count
    /// assertion alone could not distinguish from the right seven.
    ///
    /// Arithmetic: 7 static entries + 0 prepended = 7. Before Amendment 2
    /// it was 7 + 1 = 8, with `/usr/local/bin` appearing twice.
    ///
    /// The expected array is written out in full rather than built from
    /// `pathEntries(homeDirectory:)`, so both sides have independent
    /// provenance - the same reason `theResolvedExecutableDirectoryLeadsThePath`
    /// above writes its own out.
    ///
    /// Production edit that makes this fail: restore the unconditional
    /// `pathDirectories.insert(executableDirectory, at: 0)` in
    /// `ChildEnvironment.make`; or implement the membership test by
    /// removing a later duplicate instead of skipping the insert; or make
    /// the insert conditional on `CLIKind` rather than on membership.
    @Test func anExecutableDirectoryAlreadyOnThePathIsNotPrependedAgain() throws {
        let directories = try pathDirectories(
            ChildEnvironment.make(homeDirectory: "/H", executableDirectory: "/usr/local/bin")
        )

        #expect(directories == [
            "/H/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ])
        // Paired positive naming the quantity the assertion above encodes:
        // exactly one occurrence - not two (nothing was prepended) and not
        // zero (nothing was removed either).
        #expect(directories.filter { $0 == "/usr/local/bin" }.count == 1)
    }

    /// **T-A2-8, and the discriminating member of the pair.** The membership
    /// test must run against the SAME seven entries
    /// `pathEntries(homeDirectory:)` actually emits, home interpolation
    /// included - not against a hardcoded list of the six machine-wide
    /// directories.
    ///
    /// An implementation comparing `executableDirectory` against a literal
    /// `["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
    /// "/usr/sbin", "/sbin"]` passes `T-A2-7` above and fails here. That is
    /// not an edge case: `claude` on the machine this slice was measured on
    /// lives at `~/.local/bin/claude`, so `<home>/.local/bin` is the
    /// commonest `executableDirectory` in production. It is also
    /// `pathEntries`' FIRST element, the one position where a wrongly
    /// unconditional prepend emits a `PATH` byte-identical to the correct
    /// one - which is exactly why nobody saw this defect.
    ///
    /// Arithmetic: 7 + 0 = 7.
    ///
    /// Production edit that makes this fail: build the membership check
    /// from anything other than `pathEntries(homeDirectory:)` itself - a
    /// literal list, a `static let Set` with no home component, or a
    /// suffix/prefix test.
    @Test func theHomeInterpolatedEntryIsRecognisedAsAlreadyOnThePath() throws {
        let directories = try pathDirectories(
            ChildEnvironment.make(homeDirectory: "/H", executableDirectory: "/H/.local/bin")
        )

        #expect(directories == [
            "/H/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ])
        #expect(directories.filter { $0 == "/H/.local/bin" }.count == 1)
    }

    /// **T-A2-11 (matrix rows PX4 and PX5): exact string equality, no
    /// canonicalization, pinned as a DECISION rather than left as an
    /// accident somebody later discovers and silently "fixes".**
    ///
    /// `"/usr/local/bin/"` is not string-equal to `"/usr/local/bin"`, so
    /// the odd spelling is prepended and the child gets eight entries, with
    /// the promotion back for that one spelling. The same holds for
    /// `/usr/local//bin`, for `/private/var/...` against `/var/...`, and
    /// for a symlinked directory. That is accepted: both sides of the
    /// comparison are built from the same literals and the same
    /// `FileManager.default.homeDirectoryForCurrentUser.path`, so only an
    /// operator-set `FlightdeckClaudePath`/`FlightdeckCodexPath` override
    /// can produce a divergent spelling, and the cost is bounded at one
    /// extra entry.
    ///
    /// **This test guards against the "fix", not against the behaviour.**
    /// Canonicalizing with `standardized` or `resolvingSymlinksInPath`
    /// would put a filesystem read on every spawn and make the emitted
    /// `PATH` depend on symlink state at spawn time. `CanonicalPathGuard`
    /// sits one directory away and looks like the obvious tool; it governs
    /// containment guards, not `PATH` assembly.
    ///
    /// Arithmetic: 7 + 1 = 8.
    ///
    /// Production edit that makes this fail: normalise `executableDirectory`
    /// (or the entries it is compared against) before the membership test -
    /// `standardized`, `resolvingSymlinksInPath`, a trailing-slash trim, or
    /// a `URL`-based comparison in place of `String` equality.
    @Test func aDirectorySpelledDifferentlyFromThePathEntryIsPrependedAnyway() throws {
        let directories = try pathDirectories(
            ChildEnvironment.make(homeDirectory: "/H", executableDirectory: "/usr/local/bin/")
        )

        #expect(directories.first == "/usr/local/bin/")
        #expect(directories.count == 8)
        // The standard entry is still in its own position: the odd
        // spelling was ADDED in front, never substituted for it. Index 3
        // is `/usr/local/bin`'s position once one entry precedes the seven.
        #expect(directories.dropFirst().elementsEqual([
            "/H/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]))
    }

    @Test func pathEntriesStartWithHomeLocalBin() {
        let entries = ChildEnvironment.pathEntries(homeDirectory: "/Users/spike-test-home")
        #expect(entries.first == "/Users/spike-test-home/.local/bin")
    }

    /// Pins the full ordered list against the plan's explicit literal
    /// (`<home>/.local/bin : /opt/homebrew/bin : /usr/local/bin : /usr/bin :
    /// /bin : /usr/sbin : /sbin`), not just the `make(...)`/`pathEntries(...)`
    /// pair's internal consistency. `pathEqualsExplicitLiteralEvenWhenTestHostPathDiffers`
    /// already proves those two agree with each other; this proves the
    /// agreed-upon value is actually the one the plan specifies, so a
    /// reordering or drop inside `pathEntries` itself is caught even though
    /// both call sites would still agree with each other.
    @Test func pathEntriesMatchesPlanLiteralOrder() {
        let entries = ChildEnvironment.pathEntries(homeDirectory: "/Users/spike-test-home")
        #expect(entries == [
            "/Users/spike-test-home/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ])
    }

    /// P2 matrix row 31, load-bearing for the whole session-id/resume
    /// design: `make(homeDirectory:)` must build the child's environment
    /// from scratch (`Terminal.getEnvironmentVariables` plus an explicit
    /// `PATH`) and NEVER merge in `ProcessInfo.processInfo.environment`
    /// wholesale. If it ever did, and Flightdeck itself were launched from
    /// inside a Claude Code pane (which sets `CLAUDE_CODE_CHILD_SESSION` in
    /// ITS OWN child environment), every pane this app spawns would
    /// silently inherit that marker and stop persisting resumable sessions
    /// forever - `⚠ Transcript saving is off` with no error surfaced
    /// anywhere in this app.
    ///
    /// Fails if `make(homeDirectory:)` were changed to seed from
    /// `ProcessInfo.processInfo.environment` (directly, or merged under any
    /// of its own real keys) instead of building the array from
    /// `Terminal.getEnvironmentVariables` plus the explicit `PATH` literal -
    /// this test sets `CLAUDE_CODE_CHILD_SESSION` in ITS OWN process
    /// environment first (the test host's own environment, harmless to
    /// mutate for the duration of one test), which only a real inheritance
    /// bug could leak into the built array.
    @Test func neverInheritsClaudeCodeChildSessionMarkerFromTheParentEnvironment() {
        setenv("CLAUDE_CODE_CHILD_SESSION", "1", 1)
        defer { unsetenv("CLAUDE_CODE_CHILD_SESSION") }
        // Positive proof the marker really is present in this process's own
        // environment before asserting the built array excludes it - a
        // `setenv` that silently failed would make the negative assertion
        // below pass vacuously.
        #expect(ProcessInfo.processInfo.environment["CLAUDE_CODE_CHILD_SESSION"] == "1")

        let environment = ChildEnvironment.make(homeDirectory: "/Users/spike-test-home")

        #expect(!environment.contains { $0.hasPrefix("CLAUDE_CODE_") })
    }

    // MARK: - P3: FLIGHTDECK_PANE_ID (advisory only)

    /// `paneID: nil` (the default, e.g. a caller with no pane context at
    /// all) must never emit `FLIGHTDECK_PANE_ID` - a stray, unaddressable
    /// value would be worse than omitting the variable entirely.
    @Test func noPaneIDMeansNoFlightdeckPaneIDVariableAtAll() {
        let environment = ChildEnvironment.make(homeDirectory: "/Users/spike-test-home")
        #expect(!environment.contains { $0.hasPrefix("FLIGHTDECK_PANE_ID=") })
    }

    /// P3 plan section 1.1: the variable IS set (a user's own scripts inside
    /// a pane may want it) but is ADVISORY ONLY - `AttentionCenter.route`
    /// never reads it; the per-spawn `SpawnToken` baked into `--settings`
    /// is the real join key. This test only proves the value is emitted
    /// correctly; `AttentionCenterTests`/`HookConfigWriterTests` are what
    /// prove nothing routes hooks by it.
    @Test func paneIDIsEmittedAsAnExplicitUppercaseUUIDString() {
        let paneID = PaneID()
        let environment = ChildEnvironment.make(homeDirectory: "/Users/spike-test-home", paneID: paneID)
        #expect(environment.contains("FLIGHTDECK_PANE_ID=\(paneID.rawValue.uuidString)"))
    }

    @Test func containsExactlyOneFlightdeckPaneIDVariableWhenAPaneIDIsGiven() {
        let environment = ChildEnvironment.make(homeDirectory: "/Users/spike-test-home", paneID: PaneID())
        let matches = environment.filter { $0.hasPrefix("FLIGHTDECK_PANE_ID=") }
        #expect(matches.count == 1)
    }
}
