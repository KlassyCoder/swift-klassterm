import Foundation
import Testing
@testable import Flightdeck

/// `HookConfigWriter.makeSettingsJSON` (pure) and the file-writing half
/// (`write`/`remove`/`sweepDeadProcesses`), against the test host's
/// pid-scoped `FlightdeckDatabase.stateDirectory` redirect - no real user
/// state is ever touched. Covers matrix rows 30, 32, 33 and falsifiability
/// property P6 (`"async": true` never dropped).
@Suite("HookConfigWriter")
struct HookConfigWriterTests {

    // MARK: - makeSettingsJSON (property P6)

    /// **Falsifiability property P6's actual assertion.** Falsifying edit:
    /// remove `"async": true` from the hook entry, or grow `"timeout"`/the
    /// curl `--max-time` value. Step 1.3 of this plan MEASURED (against the
    /// real 2.1.226 binary) that `async: true` is what keeps a hook from
    /// blocking a tool call; this test is what keeps that fact encoded in
    /// the emitted JSON rather than only in a comment.
    @Test func makeSettingsJSONSetsAsyncTrueAndTimeout5ForEveryRegisteredEvent() throws {
        let data = HookConfigWriter.makeSettingsJSON(port: 54321, headersPath: "/tmp/headers")
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooksSection = try #require(object["hooks"] as? [String: Any])

        #expect(Set(hooksSection.keys) == Set(HookConfigWriter.registeredEvents))

        for eventName in HookConfigWriter.registeredEvents {
            let matcherEntries = try #require(hooksSection[eventName] as? [[String: Any]], "no matcher entries for \(eventName)")
            let hooks = try #require(matcherEntries.first?["hooks"] as? [[String: Any]], "no hooks array for \(eventName)")
            let hook = try #require(hooks.first, "no hook entry for \(eventName)")

            #expect(hook["type"] as? String == "command")
            #expect(hook["command"] as? String == "/usr/bin/curl")
            #expect(hook["async"] as? Bool == true)
            #expect(hook["timeout"] as? Int == 5)

            let args = try #require(hook["args"] as? [String])
            #expect(args.contains("--max-time"))
            let maxTimeIndex = try #require(args.firstIndex(of: "--max-time"))
            #expect(args[maxTimeIndex + 1] == "4")
        }
    }

    /// Decodes through `JSONSerialization` rather than scanning the raw
    /// bytes for the expected substrings - `JSONSerialization` escapes `/`
    /// as `\/` in its output, so a raw-text `contains("http://...")` check
    /// fails on a correct implementation for a reason that has nothing to
    /// do with the property under test.
    @Test func makeSettingsJSONReferencesTheGivenPortAndHeadersPath() throws {
        let data = HookConfigWriter.makeSettingsJSON(port: 9999, headersPath: "/private/tmp/some-headers-file")
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooksSection = try #require(object["hooks"] as? [String: Any])
        let matcherEntries = try #require(hooksSection["SessionStart"] as? [[String: Any]])
        let hooks = try #require(matcherEntries.first?["hooks"] as? [[String: Any]])
        let args = try #require(hooks.first?["args"] as? [String])

        #expect(args.contains("http://127.0.0.1:9999/hook"))
        #expect(args.contains("@/private/tmp/some-headers-file"))
    }

    @Test func makeSettingsJSONIsPureAndDeterministicForTheSameInputs() {
        let first = HookConfigWriter.makeSettingsJSON(port: 1234, headersPath: "/tmp/h")
        let second = HookConfigWriter.makeSettingsJSON(port: 1234, headersPath: "/tmp/h")
        #expect(first == second)
    }

    /// **P3 review F13: the test above is VACUOUS.** Two calls in the SAME
    /// process compare equal regardless of whether `.sortedKeys` is even
    /// there, because `Dictionary`'s hash seed is fixed for one process's
    /// whole lifetime - removing `.sortedKeys` from `makeSettingsJSON` would
    /// leave that test green forever. THIS test asserts the thing
    /// `.sortedKeys` actually buys: keys appear in ALPHABETICAL order in the
    /// raw output bytes, not insertion order. `registeredEvents` is declared
    /// in TRAFFIC order (`SessionStart, UserPromptSubmit, PreToolUse,
    /// PermissionRequest, Notification, Stop`) - not alphabetical - so this
    /// only holds if `.sortedKeys` is actually doing something. Falsifying
    /// edit: drop `.sortedKeys` from `JSONSerialization.data(withJSONObject:
    /// options:)` - `hooksSection`'s keys would then come out in
    /// `registeredEvents`' own insertion order (or an unspecified hash
    /// order) instead of alphabetical, and this test would go red.
    @Test func makeSettingsJSONEmitsKeysInAlphabeticalOrderNotInsertionOrder() throws {
        let data = HookConfigWriter.makeSettingsJSON(port: 1234, headersPath: "/tmp/h")
        let text = try #require(String(data: data, encoding: .utf8))

        let alphabetical = HookConfigWriter.registeredEvents.sorted()
        try #require(alphabetical != HookConfigWriter.registeredEvents, "registeredEvents is already alphabetical - this test would pass even with insertion order; pick a different fixture")
        var lastIndex: String.Index?
        for eventName in alphabetical {
            let needle = "\"\(eventName)\":"
            let range = try #require(text.range(of: needle), "missing \(needle)")
            if let lastIndex {
                #expect(lastIndex < range.lowerBound, "\(eventName) appeared out of alphabetical order")
            }
            lastIndex = range.lowerBound
        }

        // Same property one level down, inside a single hook command
        // object: alphabetical is args, async, command, timeout, type.
        let commandKeysInSortedOrder = ["\"args\":", "\"async\":", "\"command\":", "\"timeout\":", "\"type\":"]
        var lastCommandKeyIndex: String.Index?
        for key in commandKeysInSortedOrder {
            let range = try #require(text.range(of: key), "missing \(key)")
            if let lastCommandKeyIndex {
                #expect(lastCommandKeyIndex < range.lowerBound, "\(key) appeared out of sorted order")
            }
            lastCommandKeyIndex = range.lowerBound
        }
    }

    /// Matrix row 9 ("Nested `claude` inside a pane -> fires NO Flightdeck
    /// hooks: `--settings` is not inherited. `FLIGHTDECK_PANE_ID` is
    /// inherited and never read") made concrete, at the boundary this suite
    /// owns: the hook config's `--settings` path must NEVER also be plumbed
    /// into `ChildEnvironment.make(...)`'s output. A nested `claude`
    /// inherits its parent's ENVIRONMENT but not its parent's `--settings`
    /// argv flag - `PaneSession.attemptSpawn()` only ever puts the written
    /// path into `arguments` (`settingsArguments = ["--settings",
    /// settingsURL.path]`), never into `environment`, and this is what that
    /// structural claim actually rests on. Falsifying edit: have
    /// `attemptSpawn()` also export the settings path as an environment
    /// variable "for convenience" - this test would then see it appear in
    /// `ChildEnvironment.make(...)`'s output.
    @Test func writtenSettingsPathNeverAppearsInAnyEnvironmentVariableOnlyInArguments() throws {
        let paneID = PaneID()
        defer { HookConfigWriter.remove(paneID: paneID, attempt: 1) }
        let settingsURL = try HookConfigWriter.write(paneID: paneID, attempt: 1, token: .mint(), port: 1)

        let environment = ChildEnvironment.make(homeDirectory: TestScratch.root.path, paneID: paneID)

        #expect(!environment.contains { $0.contains(settingsURL.path) })
    }

    /// **P4a amendment section E.2, replacing
    /// `makeSettingsJSONNeverEmbedsTheTokensHexAnywhereInItsOutput`.** That
    /// test drove `makeSettingsJSON(port:headersPath:)` directly - a
    /// function whose signature has NO `token` parameter at all, so the
    /// assertion "the token's hex never appears in this function's output"
    /// held true for every possible implementation of that function,
    /// vacuously. This drives `HookConfigWriter.write(paneID:attempt:token:
    /// port:)` instead - the actual production entry point
    /// `PaneSession.attemptSpawn()` calls, and the only place the token and
    /// the settings JSON are ever produced together - and checks BOTH
    /// halves: the written `settings.json` never contains the hex, and its
    /// sibling headers file (the file's only legitimate resting place)
    /// always does. Without the second half, a "fixed" implementation that
    /// silently dropped the token ENTIRELY (never writing it anywhere) would
    /// also pass the first half - the identical vacuity, in the other
    /// direction.
    ///
    /// Falsifying edit: thread `token` into `makeSettingsJSON` and replace
    /// `"--header", "@\(headersURL.path)"` with `"--header",
    /// "X-Flightdeck-Token: \(token.hex)"` in `write(...)` - this test must
    /// go red at the settings-file assertion, since the token would then be
    /// legible to any local process that can read this pane's argv.
    ///
    /// **Fixture reachability:** `write(...)` is the real production call
    /// site; `makeSettingsJSON` alone (what the replaced test drove) is
    /// unreachable from any production path that carries a real token at
    /// all - `attemptSpawn()` never calls it directly.
    @Test func theWrittenSettingsFileNeverContainsTheTokenHexAndTheHeadersFileAlwaysDoes() throws {
        let paneID = PaneID()
        let token = SpawnToken.mint()
        defer { HookConfigWriter.remove(paneID: paneID, attempt: 1) }

        let settingsURL = try HookConfigWriter.write(paneID: paneID, attempt: 1, token: token, port: 4242)
        let settingsText = try String(contentsOf: settingsURL, encoding: .utf8)

        // The token's hex is plain hyphen-free hex, so a raw-text scan is
        // safe for THIS half - unlike a headers PATH, nothing here is
        // affected by `JSONSerialization`'s `/` -> `\/` escaping.
        #expect(!settingsText.contains(token.hex), "the written settings.json must never contain the token's hex")

        let headersURL = settingsURL.deletingLastPathComponent().appendingPathComponent("headers")
        let headersText = try String(contentsOf: headersURL, encoding: .utf8)
        #expect(headersText.contains(token.hex), "the sibling 0600 headers file must contain the token's hex - its ONLY legitimate resting place")

        // Positive proof the settings file genuinely references the headers
        // path (the thing that IS legitimately allowed on argv) - otherwise
        // the first assertion above would pass vacuously for a settings
        // file that references nothing at all. Decoded through
        // `JSONSerialization`, not a raw-text `contains(headersURL.path)` -
        // the path contains `/`, which `JSONSerialization` escapes as `\/`
        // in its raw output, so a raw-text check fails on a CORRECT
        // implementation for a reason unrelated to the property under test.
        let data = try #require(settingsText.data(using: .utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooksSection = try #require(object["hooks"] as? [String: Any])
        let matcherEntries = try #require(hooksSection["PermissionRequest"] as? [[String: Any]])
        let hooks = try #require(matcherEntries.first?["hooks"] as? [[String: Any]])
        let args = try #require(hooks.first?["args"] as? [String])
        #expect(args.contains("@\(headersURL.path)"))
    }

    // MARK: - write / remove (file I/O, matrix row 30)

    // MARK: - Codex: per-invocation hook flags rather than a settings file

    /// **Five events, not Claude Code's six, and the missing one is the
    /// point.** Codex's surface is 12 events where Claude Code's is 31,
    /// and it has **no `Notification` event at all**. Registering one would
    /// be registering for something that never fires; more importantly,
    /// its absence means the roughly six second `Notification` backstop
    /// that protects a Claude Code pane against a lost `PermissionRequest`
    /// has no Codex analogue, which is why `workingStaleInterval` is the
    /// only exit from a stuck `.working` on Codex.
    ///
    /// Full-array equality including ORDER, not set membership: the flags
    /// are emitted in this order and a reordering is a diff a reviewer
    /// should see rather than one the test absorbs.
    ///
    /// Production edit that makes this fail: add `Notification` for
    /// symmetry with `registeredEvents`, or add `Interrupt`,
    /// `PostToolUse`, or the subagent pair.
    @Test func codexRegisteredEventsAreItsOwnFiveAndDeliberatelyExcludeNotification() {
        #expect(HookConfigWriter.codexRegisteredEvents == [
            "SessionStart",
            "UserPromptSubmit",
            "PreToolUse",
            "PermissionRequest",
            "Stop",
        ])
        // Paired positives. The first is the claim above stated as the
        // absence it is; the second proves the two CLIs' sets are genuinely
        // different objects, so an implementation aliasing one to the other
        // fails here even if `registeredEvents` were later trimmed to five.
        #expect(!HookConfigWriter.codexRegisteredEvents.contains("Notification"))
        #expect(HookConfigWriter.registeredEvents.contains("Notification"), "premise: Claude Code's set still has the event Codex lacks")
        #expect(HookConfigWriter.codexRegisteredEvents != HookConfigWriter.registeredEvents)
    }

    /// The per-event TOML value, the seam `makeSettingsJSON` provides for
    /// Claude Code. The shape is the same `{hooks: [{type, command,
    /// timeout}]}` structure Claude Code's `settings.json` uses, which is
    /// what lets one listener serve both CLIs with no transport change.
    ///
    /// Asserted by CONTENT rather than by exact string: TOML has freedom in
    /// whitespace and key order that a byte-equality assertion would pin
    /// for no benefit, and every substring below is a fact about what the
    /// value must carry. The `port` and the headers path are what actually
    /// have to arrive; `type="command"` is what makes Codex treat it as
    /// one.
    ///
    /// Production edit that makes this fail: hardcode the port, drop the
    /// `-H @<headers path>` reference, or emit a bare command string
    /// rather than the `{hooks=[...]}` structure.
    @Test func makeCodexHookTOMLCarriesThePortAndTheHeadersPathInCodexsOwnHookShape() {
        let toml = HookConfigWriter.makeCodexHookTOML(port: 51_234, headersPath: "/tmp/flightdeck-hooks/headers")

        #expect(toml.contains("51234"), "the listener port is not in the emitted hook: \(toml)")
        #expect(toml.contains("/tmp/flightdeck-hooks/headers"), "the headers path is not in the emitted hook: \(toml)")
        #expect(toml.contains("hooks"), "the value is not in the {hooks=[...]} shape Codex expects: \(toml)")
        #expect(toml.contains("command"), "the value declares no command type: \(toml)")
        // Paired positive: a different port produces a different value, so
        // the `contains` assertions above cannot be passing against a
        // constant string that happens to contain the digits.
        #expect(HookConfigWriter.makeCodexHookTOML(port: 51_235, headersPath: "/tmp/flightdeck-hooks/headers") != toml)
    }

    /// **The argv, and the flag the user explicitly approved.**
    ///
    /// Measured both ways: without `--dangerously-bypass-hook-trust` the
    /// hook silently does not run. No warning, no log line, exit 0, output
    /// otherwise identical. So a test that could not tell a configured hook
    /// from an unconfigured one would be worthless here specifically, which
    /// is why this asserts the flag is present AND that one `-c` pair
    /// exists per registered event rather than merely that the argv is
    /// non-empty.
    ///
    /// Production edit that makes this fail: drop the bypass flag (the
    /// hooks then never run and every Codex pane silently loses its session
    /// id and its attention), or emit fewer `-c` pairs than there are
    /// registered events.
    ///
    /// **Amendment 2 correction: "the flag the user explicitly approved"
    /// is true of one user and was never true of anybody else, and nothing
    /// disclosed it.** The plan named a disclosure in safety property S5
    /// and in one matrix row and never said where it renders, what it
    /// says, or which view owns it, so the flag shipped and the disclosure
    /// did not - and `HookConfigWriter.codexArguments`' own doc comment
    /// stated outright that "Safety property S5 is what keeps it
    /// disclosed", which was false in the tree. The disclosure is now
    /// `CLIKind.hookTrustDisclosure`, rendered by `CLIChooser`;
    /// `CLIHookTrustDisclosureTests` (T-A2-1) is what holds this argv and
    /// that string to the same flag literal, and
    /// `CLIChooserReachabilityScanTests` (T-A2-2) is what keeps the one
    /// view offering the Codex choice from offering it without the
    /// disclosure. S5's rendering half is manual pass row 13 and is not
    /// suite-enforced. The plan's `T-LP7` biconditional is struck; the
    /// reason is in `CLIHookTrustDisclosureTests`' own header.
    @Test func codexArgumentsCarryOneHookFlagPerRegisteredEventPlusTheBypassFlag() throws {
        let paneID = PaneID()
        let token = SpawnToken.mint()
        defer { HookConfigWriter.remove(paneID: paneID, attempt: 1) }

        let argv = try HookConfigWriter.codexArguments(paneID: paneID, attempt: 1, token: token, port: 51_234)

        #expect(argv.contains("--dangerously-bypass-hook-trust"), "without this flag the hook silently does not run: \(argv)")
        #expect(argv.filter { $0 == "-c" }.count == HookConfigWriter.codexRegisteredEvents.count)
        for event in HookConfigWriter.codexRegisteredEvents {
            #expect(argv.contains(where: { $0.contains("hooks.\(event)=") }), "no -c value configures \(event): \(argv)")
        }
        // Order, not just membership (F12): every one of these is a GLOBAL
        // option and `codex exec resume <id> --sandbox read-only` fails
        // with `unexpected argument`, so anything a subcommand follows must
        // come first. `attemptSpawn` concatenates these BEFORE
        // `plan.arguments`, so what this argv must guarantee is that it
        // contains no subcommand of its own that a later flag would fall
        // behind.
        #expect(!argv.contains("resume"), "a subcommand in the hook argv would put every later global option after it")
    }

    /// The Codex sibling of
    /// `theWrittenSettingsFileNeverContainsTheTokenHexAndTheHeadersFileAlwaysDoes`.
    /// Without it the token-handling guarantee is half-enforced: the Claude
    /// path is proven and the Codex path, which builds its config a
    /// completely different way, is not.
    ///
    /// **The argv is where this could go wrong and the settings file could
    /// not.** A `ps` listing shows every argument of every process on the
    /// machine, so a token on the Codex argv would be readable by any local
    /// user, which is strictly worse than the `0600` file the Claude path
    /// uses. The rule is unchanged: the token's only resting place is the
    /// headers file, and only its PATH may travel.
    ///
    /// Production edit that makes this fail: interpolate `token.hex`
    /// directly into the `-c` value instead of referencing the headers file.
    @Test func theCodexArgvNeverContainsTheTokenHexAndTheHeadersFileAlwaysDoes() throws {
        let paneID = PaneID()
        let token = SpawnToken.mint()
        defer { HookConfigWriter.remove(paneID: paneID, attempt: 2) }

        let argv = try HookConfigWriter.codexArguments(paneID: paneID, attempt: 2, token: token, port: 51_234)
        let joined = argv.joined(separator: " ")

        // The expected path is DERIVED, not parsed back out of the argv.
        // Parsing it out would make the argv both the question and the
        // answer; deriving it from `attemptDirectory` also pins that the
        // Codex path writes into the SAME per-attempt directory the Claude
        // path does, which is what keeps `remove(paneID:attempt:)` and
        // `sweepDeadProcesses()` working for both without either knowing a
        // CLI exists.
        let expectedHeadersPath = HookConfigWriter
            .attemptDirectory(paneID: paneID, attempt: 2)
            .appendingPathComponent("headers")
            .path

        // The positive FIRST, and halting, because the negative below is
        // satisfied vacuously by an argv that references nothing at all.
        // Together they say "the path travels and the token does not",
        // which is the actual property; either alone is passable by a
        // broken build.
        //
        // **Containment, not equality, and the asymmetry with the Claude
        // sibling is deliberate rather than a weakening.** Claude's argv is
        // `["--settings", <path>]`, and that test reaches the `@` reference
        // by DECODING `settings.json`, where `JSONSerialization` hands back
        // each `args` element as its own clean string with all surrounding
        // syntax stripped - so an exact-suffix check is meaningful there.
        // Codex has no settings file and no decode step: the whole hook
        // config is one TOML string per `-c`, so any embedded
        // `@<headersPath>` is necessarily followed by a closing quote and
        // several closing brackets. Requiring the path to END the string
        // would demand a `-c` value real Codex rejects as malformed TOML.
        // **Do not "unify" these two tests back into the equality form**;
        // that requirement is an artifact of Claude's decode step, not the
        // rule. The rule is the two assertions here.
        //
        // The `@` prefix is asserted with the path rather than separately:
        // it is what makes curl read the argument as a FILE rather than as
        // a literal header value, so `--header <path>` without it would
        // send the path as the header and authenticate nothing.
        try #require(
            joined.contains("@\(expectedHeadersPath)"),
            "no argument references the headers file with curl's @<path> form, so the token-absence assertion below would be vacuous: \(argv)"
        )
        #expect(!joined.contains(token.hex), "the per-spawn token is on the argv, where any `ps` can read it")

        // And the other half of "the token has exactly one resting place":
        // it really is in that file, and that file really is `0600`. The
        // mode check is what proves `codexArguments` went through the
        // shared writer rather than writing the file itself with whatever
        // umask the process happened to have.
        let headersContents = try String(contentsOfFile: expectedHeadersPath, encoding: .utf8)
        #expect(headersContents.contains(token.hex), "the headers file does not carry the token, so no hook would authenticate")
        let mode = try #require(
            FileManager.default.attributesOfItem(atPath: expectedHeadersPath)[.posixPermissions] as? NSNumber,
            "the headers file has no readable permissions attribute"
        )
        #expect(mode.intValue == 0o600, "the headers file is mode \(String(mode.intValue, radix: 8)), not 0600, so the token is readable by other local users")
    }

    @Test func writeProducesA0700DirectoryWithA0600HeadersFileAndA0600SettingsFile() throws {
        let paneID = PaneID()
        let token = SpawnToken.mint()
        defer { HookConfigWriter.remove(paneID: paneID, attempt: 1) }

        let settingsURL = try HookConfigWriter.write(paneID: paneID, attempt: 1, token: token, port: 12345)

        let directory = settingsURL.deletingLastPathComponent()
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        let settingsAttributes = try FileManager.default.attributesOfItem(atPath: settingsURL.path)
        #expect((settingsAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let headersURL = directory.appendingPathComponent("headers")
        let headersAttributes = try FileManager.default.attributesOfItem(atPath: headersURL.path)
        #expect((headersAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let headersContents = try String(contentsOf: headersURL, encoding: .utf8)
        #expect(headersContents.contains("X-Flightdeck-Token: \(token.hex)"))
    }

    /// Matrix row 30: a restarted pane's new attempt writes to a DIFFERENT
    /// directory, keyed `<paneID>-<attempt>` - never overwriting the
    /// previous attempt's files in place, which the caller
    /// (`PaneSession.attemptSpawn()`) still needs intact until this new
    /// write is confirmed.
    @Test func differentAttemptsForTheSamePaneProduceDifferentDirectories() throws {
        let paneID = PaneID()
        defer {
            HookConfigWriter.remove(paneID: paneID, attempt: 1)
            HookConfigWriter.remove(paneID: paneID, attempt: 2)
        }

        let first = try HookConfigWriter.write(paneID: paneID, attempt: 1, token: .mint(), port: 1)
        let second = try HookConfigWriter.write(paneID: paneID, attempt: 2, token: .mint(), port: 1)

        #expect(first.deletingLastPathComponent() != second.deletingLastPathComponent())
        // The first attempt's files are still there - `write` never touches
        // a DIFFERENT attempt's directory.
        #expect(FileManager.default.fileExists(atPath: first.path))
    }

    @Test func removeDeletesTheDirectoryAndIsSafeToCallAgainForAnAlreadyRemovedAttempt() throws {
        let paneID = PaneID()
        let settingsURL = try HookConfigWriter.write(paneID: paneID, attempt: 1, token: .mint(), port: 1)
        #expect(FileManager.default.fileExists(atPath: settingsURL.path)) // setup

        HookConfigWriter.remove(paneID: paneID, attempt: 1)
        #expect(!FileManager.default.fileExists(atPath: settingsURL.path))

        // Idempotent - matrix accepts a second `remove` for an id already
        // gone as a silent no-op, not a crash or a thrown/propagated error
        // (the method does not even throw).
        HookConfigWriter.remove(paneID: paneID, attempt: 1)
    }

    // MARK: - sweepDeadProcesses (matrix rows 32, 33)

    /// Plants two extra pid-named directories directly under `hooks/`
    /// (`HookConfigWriter.hooksRoot`'s PARENT) - one for a pid this test
    /// proves is genuinely dead (a real child process, spawned and waited
    /// on to exit), one for `launchd` (pid 1, always alive on macOS) - and
    /// asserts the sweep removes only the dead one.
    ///
    /// **Deliberately does NOT use THIS process's own pid** as the "alive"
    /// directory: that pid IS `HookConfigWriter.hooksRoot` itself, which
    /// the `write`/`remove` tests in this same suite are concurrently
    /// creating and deleting files inside (Swift Testing parallelizes
    /// across `@Test` functions by default) - tearing down a directory
    /// literally named after our own pid raced those tests and deleted
    /// their files out from under them the first time this test was
    /// written this way (caught by actually running it, not by review).
    @Test func sweepDeadProcessesRemovesOnlyDirectoriesForPidsThatAreNoLongerAlive() async throws {
        let hooksParent = HookConfigWriter.hooksRoot.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: hooksParent, withIntermediateDirectories: true)

        // A genuinely dead pid: spawn `/bin/echo`, wait for it to exit and
        // be reaped by `Process`, then use its pid - `kill(pid, 0)` on an
        // already-reaped pid deterministically returns `ESRCH`.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/echo")
        process.arguments = ["hi"]
        try process.run()
        process.waitUntilExit()
        let deadPid = process.processIdentifier

        let deadDirectory = hooksParent.appendingPathComponent(String(deadPid), isDirectory: true)
        let unrelatedAliveDirectory = hooksParent.appendingPathComponent("1", isDirectory: true) // launchd
        try FileManager.default.createDirectory(at: deadDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedAliveDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: deadDirectory)
            try? FileManager.default.removeItem(at: unrelatedAliveDirectory)
        }

        HookConfigWriter.sweepDeadProcesses()

        #expect(!FileManager.default.fileExists(atPath: deadDirectory.path))
        #expect(FileManager.default.fileExists(atPath: unrelatedAliveDirectory.path))
    }

    /// **P3 review F13: renamed from `...IsANoOpWhenTheHooksDirectoryDoesNotExistYet`.**
    /// That name and comment claimed a precondition ("`hooks/` does not
    /// exist yet") this test never actually arranged - other tests in this
    /// same suite run concurrently (Swift Testing parallelizes across
    /// `@Test` functions by default) and may well have already created
    /// `hooks/` by the time this one runs, so the ORIGINAL name was, at
    /// best, sometimes true by luck. It also asserted nothing: calling
    /// `sweepDeadProcesses()` and returning is not itself an `#expect`. This
    /// version is honest about both: it makes no claim about the directory's
    /// existence either way, and the only property it can actually verify -
    /// "does not throw or crash regardless" - is exactly what its name now
    /// says.
    @Test func sweepDeadProcessesDoesNotCrashRegardlessOfWhetherHooksDirectoryAlreadyExists() {
        HookConfigWriter.sweepDeadProcesses()
    }
}
