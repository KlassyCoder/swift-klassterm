import Darwin
import Foundation
import os

/// Writes (and removes) one pane's per-spawn hook wiring: for `.claude`, the
/// `--settings` file plus its companion `0600` headers file (P3 plan
/// section 1.4/1.5); for `.codex`, the same `0600` headers file plus the
/// repeated `-c 'hooks.<Event>=[...]'` argv Codex takes its hook
/// configuration as per invocation (Codex CLI Support plan section 4.2a).
///
/// **Calls `FileManager.removeItem` (in `remove(paneID:attempt:)` and
/// `sweepDeadProcesses()`), so this type MUST live in `KlassTerm/Attention/`,
/// never `KlassTerm/Store/`** - `DeleteCallSiteScanTests
/// .noFileInStoreCallsRemoveItemOrTrashItem` text-scans `KlassTerm/Store/`
/// for exactly that call and would go red if this file were moved there.
///
/// **Fail-open, the opposite of `PaneSession.attemptSpawn`'s session-id mint
/// ordering.** `write(...)`/`codexArguments(...)` throwing here must NEVER
/// prevent a pane from starting - `PaneSession.attemptSpawn()` (the one call
/// site for each) catches this, spawns with no hook configuration, and
/// badges the pane "Attention unavailable" instead. See that call site's own
/// comment for the explicit contrast with the session-id mint, which fails
/// CLOSED (a missing session id makes a pane permanently unresumable while
/// looking healthy; a missing hook config only costs the attention feature,
/// and is visible on the row).
/// Amendment 7 finding 4: which kind of settings scope defines a pane's
/// `statusLine`. Only `.user` and `.managed` mark the usage state yielding.
nonisolated enum StatusLineScope: Equatable, Sendable {
    case user
    case managed
    case project
}

nonisolated enum HookConfigWriter {
    enum ConfigWriterError: Error, CustomStringConvertible {
        case curlNotExecutable(String)
        case couldNotCreateDirectory(path: String, underlying: Error)
        case couldNotWriteFile(path: String, underlying: Error?)

        var description: String {
            switch self {
            case .curlNotExecutable(let path):
                return "curl is not executable at \(path); attention hooks are unavailable"
            case .couldNotCreateDirectory(let path, let underlying):
                return "could not create hook config directory at \(path): \(underlying)"
            case .couldNotWriteFile(let path, let underlying):
                return "could not write hook config file at \(path)" + (underlying.map { ": \($0)" } ?? "")
            }
        }
    }

    /// The hook events P3 registers (plan section 1.6), plus `StopFailure`
    /// (added 2026-09-24: Claude Code fires it INSTEAD of `Stop` when an
    /// API error ends the turn, so without it such a turn stayed `.working`
    /// until the staleness backstop), plus `SubagentStart`/`SubagentStop`
    /// (Background Agent Attention, 2026-09-25, G1: nine total) - without
    /// these two, a background agent's own lifecycle is invisible and the
    /// only signal left is `background_tasks` on the events already
    /// registered above, which is enough to reconcile Working/Done (A13/
    /// A14) but not to raise Working the instant an agent starts (A1).
    /// Deliberately NOT `PostToolUse` (P5 wants it; doubling hook traffic
    /// now buys no P3 state change), `SessionEnd` (measured fact I: never
    /// fires on SIGTERM), `PermissionDenied` (measured fact C: cannot be a
    /// clearer), `PreCompact`/`PostCompact`, or `Elicitation`.
    static let registeredEvents: [String] = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PermissionRequest",
        "Notification",
        "Stop",
        "StopFailure",
        "SubagentStart",
        "SubagentStop",
    ]

    /// Codex's own registered set, and it is FIVE where Claude Code's is
    /// six. Deliberately NOT `Notification`, because **Codex has no such
    /// event at all** (measured: the surface is 12 events, not Claude
    /// Code's 31), which also means the roughly six second `Notification`
    /// backstop protecting Claude Code against a lost `PermissionRequest`
    /// has no Codex analogue. Not `Interrupt` (row AT5: it is not a
    /// clearer and registering it only doubles traffic), not
    /// `SubagentStart`/`SubagentStop` (Slice B), not
    /// `PreCompact`/`PostCompact`.
    ///
    /// `SessionStart` is the load-bearing one: it is the ONLY way a Codex
    /// pane ever learns its own session id, because there is no
    /// `--session-id` to mint one with (F11).
    static let codexRegisteredEvents: [String] = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PermissionRequest",
        "Stop",
    ]

    /// Inter-Session Messaging, Slice B: the events whose synchronous hook
    /// posts to `/deliver`. `PostToolUse` is not in `registeredEvents` (this
    /// app has never registered it for attention) - it gets its own,
    /// brand-new matcher entry carrying the deliver hook alone; the other
    /// three ride alongside the existing async attention hook. `StopFailure`
    /// (Idle Reconcile Delivery) rides the same way: an errored turn is a
    /// completed turn for peer release, and the endpoint answers it 204.
    static let deliverEvents: [String] = ["SessionStart", "UserPromptSubmit", "PostToolUse", "Stop", "StopFailure"]

    private static let curlPath = "/usr/bin/curl"

    /// `<state directory>/hooks/<this KlassTerm process's own pid>/` -
    /// pid-scoped so two KlassTerm processes running at once (matrix row
    /// 33) never share a directory, and so `sweepDeadProcesses()` below can
    /// tell a live process's directory from an abandoned one with nothing
    /// more than `kill(pid, 0)`. Under `KlassTermDatabase.stateDirectory`,
    /// which is itself already redirected to a pid-scoped temp root under
    /// the test host (matrix row 40) - nothing here needs its own
    /// test-host branch.
    static var hooksRoot: URL {
        KlassTermDatabase.stateDirectory
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent(String(ProcessInfo.processInfo.processIdentifier), isDirectory: true)
    }

    /// Internal, not `private` - purely so a test can derive the exact
    /// directory a `write(...)` call for a given `(paneID, attempt)` will
    /// use, WITHOUT duplicating this naming scheme by hand and without
    /// touching the process-wide shared `hooksRoot` itself to force a
    /// failure (P3 review F7: an earlier test forced `write(...)` to throw
    /// by deleting `hooksRoot` and replacing it with a plain file, which
    /// raced every other concurrently-running test also writing under that
    /// same shared directory - Swift Testing parallelizes across suites and
    /// nothing here is `.serialized`). Planting a file at THIS specific,
    /// per-test-unique path instead - `<paneID>-<attempt>`, keyed off a
    /// randomly-generated `PaneID` the test itself owns - forces the same
    /// `createDirectory` failure with no shared state touched.
    static func attemptDirectory(paneID: PaneID, attempt: Int) -> URL {
        hooksRoot.appendingPathComponent("\(paneID.rawValue.uuidString.lowercased())-\(attempt)", isDirectory: true)
    }

    /// Writes this spawn attempt's `--settings` file (plus its companion
    /// `0600` headers file) and returns the `--settings` path. Matrix row
    /// 30: the directory is keyed `<paneID>-<attempt>`, so a RESTARTED
    /// pane's new attempt writes to a fresh directory rather than
    /// overwriting the previous one while it might still be in use - the
    /// caller (`PaneSession.attemptSpawn()`) removes the PREVIOUS attempt's
    /// directory only AFTER this new one is confirmed written.
    ///
    /// Slice F: `injectStatusLine` (default `false`, so every existing call
    /// writes today's bytes) additionally writes the `0700` status-line
    /// script beside `settings.json` and names it in the settings'
    /// `statusLine`.
    /// Inter-Session Messaging, Slice B: `deliverHooks` (default `false`,
    /// today's bytes) adds the synchronous `/deliver` hooks.
    static func write(paneID: PaneID, attempt: Int, token: SpawnToken, port: UInt16, injectStatusLine: Bool = false, deliverHooks: Bool = false) throws -> URL {
        let headersURL = try writeHeadersFile(paneID: paneID, attempt: attempt, token: token)
        let directory = headersURL.deletingLastPathComponent()

        var statusLineScriptPath: String?
        if injectStatusLine {
            let scriptURL = directory.appendingPathComponent("statusline.sh")
            let stampURL = directory.appendingPathComponent("statusline.stamp")
            let scriptText = makeStatusLineScript(port: port, headersPath: headersURL.path, stampPath: stampURL.path)
            guard FileManager.default.createFile(
                atPath: scriptURL.path,
                contents: Data(scriptText.utf8),
                attributes: [.posixPermissions: 0o700]
            ) else {
                throw ConfigWriterError.couldNotWriteFile(path: scriptURL.path, underlying: nil)
            }
            statusLineScriptPath = scriptURL.path
        }

        let settingsURL = directory.appendingPathComponent("settings.json")
        let settingsData = makeSettingsJSON(port: port, headersPath: headersURL.path, statusLineScriptPath: statusLineScriptPath, deliverHooks: deliverHooks)
        guard FileManager.default.createFile(
            atPath: settingsURL.path,
            contents: settingsData,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw ConfigWriterError.couldNotWriteFile(path: settingsURL.path, underlying: nil)
        }

        return settingsURL
    }

    /// The half of `write(...)` shared with `codexArguments(...)`: the
    /// `0700` attempt directory and its `0600` headers file, with the
    /// token as the ONLY thing that file ever carries. Codex needs no
    /// `settings.json` (it takes its hook config as `-c` argv flags, not a
    /// file), so this is the whole of what its spawn needs written.
    ///
    /// The token's ONLY resting place. Not on any argv (a `ps` listing
    /// would leak it - both `makeSettingsJSON` and `codexArguments` put
    /// only this file's PATH on the child's argv, via `-H @<path>` /
    /// `--header @<path>`) and not in any environment (inheritance would
    /// leak it) - see this type's own header comment and `SpawnToken`'s
    /// for the honest limit this does NOT close.
    private static func writeHeadersFile(paneID: PaneID, attempt: Int, token: SpawnToken) throws -> URL {
        // Matrix row 28: a preflight existence check naming curl in the
        // reason, rather than only discovering curl is missing at the first
        // hook delivery attempt (which would surface as row 27's generic
        // "silent" handshake timeout with no hint of why).
        guard FileManager.default.isExecutableFile(atPath: curlPath) else {
            throw ConfigWriterError.curlNotExecutable(curlPath)
        }

        let directory = attemptDirectory(paneID: paneID, attempt: attempt)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ConfigWriterError.couldNotCreateDirectory(path: directory.path, underlying: error)
        }

        let headersURL = directory.appendingPathComponent("headers")
        let headersContent = Data("X-KlassTerm-Token: \(token.hex)\r\n".utf8)
        guard FileManager.default.createFile(
            atPath: headersURL.path,
            contents: headersContent,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw ConfigWriterError.couldNotWriteFile(path: headersURL.path, underlying: nil)
        }

        return headersURL
    }

    /// Codex's equivalent of `write(...)`: the same `0600` headers file in
    /// the same `<paneID>-<attempt>` directory, so `remove(paneID:attempt:)`
    /// and `sweepDeadProcesses()` need no change, and an ARGV rather than a
    /// settings file, because Codex takes its hook config per invocation as
    /// repeated `-c 'hooks.<Event>=[...]'` flags.
    ///
    /// **Every flag returned here must precede any subcommand** (F12:
    /// `codex exec resume <id> --sandbox read-only` fails with `unexpected
    /// argument`), which is why `attemptSpawn` builds the argv as
    /// `hookArguments + plan.arguments` and why `CLILaunchPlan` puts
    /// `resume` first in its own contribution.
    ///
    /// The returned argv also carries `--dangerously-bypass-hook-trust`.
    /// That is load-bearing, not convenient: measured both ways, without
    /// the flag the hook silently does not run, with no warning, no log
    /// line, exit 0 and otherwise identical output. No flag, no hooks, no
    /// `SessionStart`, no session id, therefore no resume and no
    /// attention.
    ///
    /// **Corrected 2026-09-19 (Amendment 2): this comment used to say
    /// "Safety property S5 is what keeps it disclosed," which was false in
    /// the tree - nothing disclosed the flag anywhere in `KlassTerm/`.**
    /// The disclosure is `CLIKind.hookTrustDisclosure`, rendered by
    /// `CLIChooser` next to the CLI picker; `CLIHookTrustDisclosureTests`
    /// (T-A2-1) holds this argv and that string to the same flag literal,
    /// and `CLIChooserReachabilityScanTests` (T-A2-2) keeps the one view
    /// offering the Codex choice from offering it without the disclosure.
    /// The rendering half (does the text actually draw) is manual-pass row
    /// 13 and is not suite-enforced.
    ///
    /// **Corrected 2026-09-19: the containment-vs-equality test shape.**
    /// This paragraph used to describe
    /// `HookConfigWriterTests.theCodexArgvNeverContainsTheTokenHexAndTheHeadersFileAlwaysDoes`
    /// as requiring an argv element whose text, after its first `@`, is
    /// EXACTLY `headersPath` with nothing trailing, and reported that
    /// requirement as an unresolved known-red assertion. That test was
    /// rewritten during this slice to a containment check instead: the
    /// path must appear after a `@`, but nothing requires it to end the
    /// string, because the `-c` value here is one TOML string in which any
    /// embedded `@<headersPath>` is necessarily followed by a closing
    /// quote and several closing brackets (F2's own measured, working
    /// shape) - no ordering of curl's flags removes that trailing
    /// punctuation without breaking F12's measured argv-ordering
    /// requirement or producing TOML Codex rejects. Claude's sibling test
    /// keeps the exact-suffix form because `JSONSerialization` decodes
    /// `args` back into discrete, syntax-stripped elements, so that
    /// assertion is meaningful there; the test's own comment says not to
    /// unify the two forms back together, because the equality requirement
    /// is an artifact of Claude's decode step, not a rule Codex's argv can
    /// satisfy.
    ///
    /// Inter-Session Messaging, Slice B: `deliverHooks` (default `false`,
    /// today's argv). When `true`, `SessionStart`/`UserPromptSubmit`/`Stop`
    /// each get a SECOND hook object inside the SAME `-c` pair's TOML array
    /// (never a second `-c` for the same event - TOML `-c` overrides, it
    /// does not append), and one new `-c hooks.PostToolUse=` pair carries
    /// the deliver hook alone. The argv grows by exactly one `-c` pair.
    static func codexArguments(paneID: PaneID, attempt: Int, token: SpawnToken, port: UInt16, deliverHooks: Bool = false) throws -> [String] {
        let headersURL = try writeHeadersFile(paneID: paneID, attempt: attempt, token: token)

        var arguments: [String] = ["--dangerously-bypass-hook-trust"]
        for eventName in codexRegisteredEvents {
            var hookObjects = [codexAttentionHookObjectTOML(port: port, headersPath: headersURL.path)]
            if deliverHooks, deliverEvents.contains(eventName) {
                hookObjects.append(codexDeliverHookObjectTOML(port: port, headersPath: headersURL.path))
            }
            arguments.append("-c")
            arguments.append("hooks.\(eventName)=[{hooks=[\(hookObjects.joined(separator: ","))]}]")
        }
        if deliverHooks {
            arguments.append("-c")
            arguments.append("hooks.PostToolUse=[{hooks=[\(codexDeliverHookObjectTOML(port: port, headersPath: headersURL.path))]}]")
        }
        return arguments
    }

    /// The TOML value for ONE event, separately testable from file I/O -
    /// the same seam `makeSettingsJSON` provides for Claude Code.
    ///
    /// The shape is `[{hooks=[{type="command",command=...,timeout=...}]}]`,
    /// the same `{Event: [{hooks: [{type, command, timeout}]}]}` structure
    /// Claude Code's `settings.json` uses, which is what makes one listener
    /// serve both CLIs with no transport change.
    ///
    /// Matches F2's measured, WORKING invocation
    /// (`-c 'hooks.PermissionRequest=[{hooks=[{type="command",command="...",timeout=5}]}]'`)
    /// exactly: one outer array, one hook object carrying `type`,
    /// `command`, `timeout`, with `command` a single shell string (curl
    /// plus every flag it needs, including the `--header @<headersPath>`
    /// auth reference and `--data-binary @-` to pipe the event body from
    /// stdin, mirroring `makeSettingsJSON`'s own curl invocation). See
    /// `codexArguments`'s own doc comment for the one assertion this shape
    /// cannot satisfy and why.
    static func makeCodexHookTOML(port: UInt16, headersPath: String) -> String {
        "[{hooks=[\(codexAttentionHookObjectTOML(port: port, headersPath: headersPath))]}]"
    }

    /// The attention hook's own TOML object, factored out of
    /// `makeCodexHookTOML` so `codexArguments` can place it alongside a
    /// second (deliver) object in the SAME array without duplicating the
    /// escaping logic. `makeCodexHookTOML`'s own output is unchanged byte
    /// for byte by this factoring.
    private static func codexAttentionHookObjectTOML(port: UInt16, headersPath: String) -> String {
        let command = "\(curlPath) --silent --show-error --connect-timeout 1 --max-time 4 --request POST --header '@\(headersPath)' --header 'Content-Type: application/json' --header 'Expect:' --data-binary @- http://127.0.0.1:\(port)/hook"
        // TOML basic strings escape a literal `"` as `\"` - this command
        // contains none today, but a future flag value might, so this is
        // defensive rather than provably dead.
        let escapedCommand = command.replacingOccurrences(of: "\"", with: "\\\"")
        return "{type=\"command\",command=\"\(escapedCommand)\",timeout=5}"
    }

    /// Inter-Session Messaging, Slice B: the synchronous `/deliver` hook's
    /// TOML object (SP-9's Codex half) - `--max-time 2`, `timeout=3`, no
    /// analogue of Claude's `async` key (Codex hooks have none to omit).
    private static func codexDeliverHookObjectTOML(port: UInt16, headersPath: String) -> String {
        let command = "\(curlPath) --silent --show-error --connect-timeout 1 --max-time 2 --request POST --header '@\(headersPath)' --header 'Content-Type: application/json' --header 'Expect:' --data-binary @- http://127.0.0.1:\(port)/deliver"
        let escapedCommand = command.replacingOccurrences(of: "\"", with: "\\\"")
        return "{type=\"command\",command=\"\(escapedCommand)\",timeout=3}"
    }

    /// MCP Server Definitions (plan section 5.4): writes a Claude pane's
    /// `mcp-servers.json` (`0600`) into this attempt's directory, creating
    /// it (`0700`) when absent, and returns the file's URL.
    ///
    /// R43: this can run BEFORE `write(...)`/`codexArguments(...)` write
    /// their own files into the SAME `<paneID>-<attempt>` directory (the MCP
    /// block runs first in `attemptSpawn()`) - `createDirectory(
    /// withIntermediateDirectories: true)` succeeds on an already-existing
    /// directory, so whichever writer runs first creates it and the second
    /// is a no-op on that front.
    static func writeMCPServerConfig(paneID: PaneID, attempt: Int, contents: Data) throws -> URL {
        let directory = attemptDirectory(paneID: paneID, attempt: attempt)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ConfigWriterError.couldNotCreateDirectory(path: directory.path, underlying: error)
        }
        let fileURL = directory.appendingPathComponent("mcp-servers.json")
        guard FileManager.default.createFile(
            atPath: fileURL.path,
            contents: contents,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw ConfigWriterError.couldNotWriteFile(path: fileURL.path, underlying: nil)
        }
        return fileURL
    }

    /// Removes one spawn attempt's directory (both files). Best-effort and
    /// silent on failure beyond a log line - by the time this is called the
    /// pane is either closing or has already superseded this attempt, so
    /// there is no user-facing recovery action for a failed cleanup, only a
    /// harmless leftover file `sweepDeadProcesses()` will eventually catch
    /// if this whole process dies before a later `remove` call ever runs.
    static func remove(paneID: PaneID, attempt: Int) {
        let directory = attemptDirectory(paneID: paneID, attempt: attempt)
        do {
            try FileManager.default.removeItem(at: directory)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already gone - never written (fail-open path), or removed by
            // an earlier call. Not worth a log line.
        } catch {
            Log.attention.error("HookConfigWriter: could not remove \(directory.path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Matrix row 32: a launch-time sweep of `hooks/` (the parent of
    /// `hooksRoot` - EVERY pid's directory, not just this process's own),
    /// removing only directories whose pid is NOT alive
    /// (`kill(pid, 0)` failing with `ESRCH`). A pid that IS alive but
    /// belongs to some unrelated process that happens to have been
    /// recycled onto this number is an accepted, vanishingly rare false
    /// negative - the alternative (also checking the directory's contents
    /// somehow "belong" to KlassTerm) has no cheap signal to check against
    /// and is not worth the complexity for a leftover-cleanup sweep.
    static func sweepDeadProcesses() {
        let hooksParent = KlassTermDatabase.stateDirectory.appendingPathComponent("hooks", isDirectory: true)
        guard let pidDirectories = try? FileManager.default.contentsOfDirectory(at: hooksParent, includingPropertiesForKeys: nil) else {
            // Most common case by far: `hooks/` does not exist yet (first
            // launch ever, or a test-host pid-scoped root that was never
            // used). Not an error.
            return
        }
        for pidDirectory in pidDirectories {
            guard let pid = pid_t(pidDirectory.lastPathComponent) else { continue }
            // P3 review F9: `kill(pid, 0)` is a liveness PROBE (signal 0
            // delivers nothing), the one CLAUDE.md-sanctioned exemption from
            // "every `kill(` must be `killpg`" - but only for a genuine,
            // positive pid. `pid <= 0` is never a real KlassTerm-minted
            // directory name (`String(ProcessInfo.processInfo
            // .processIdentifier)` is always positive), so a directory
            // somehow named `0` or `-1` must not be parsed into a probe of
            // THIS process's own process group (`kill(0, 0)`) or a broadcast
            // to every process this uid owns (`kill(-1, 0)`) and read back
            // as "alive."
            guard pid > 0 else { continue }
            if kill(pid, 0) != 0, errno == ESRCH {
                do {
                    try FileManager.default.removeItem(at: pidDirectory)
                } catch {
                    Log.attention.error("HookConfigWriter: sweep could not remove \(pidDirectory.path, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// The `--settings` file's CONTENTS, as pure data - separately
    /// testable from `write(...)`'s file I/O (plan section 2.4). Builds the
    /// exact curl invocation from plan section 1.5 for each of
    /// `registeredEvents`, with `"async": true` (property P6 - measured, in
    /// step 1.3, to make the tool call proceed without waiting for the
    /// hook) and a 5s command timeout backed by curl's own
    /// `--connect-timeout 1 --max-time 4` (so curl itself gives up before
    /// Claude Code's own hook timeout would).
    ///
    /// `"matcher": "*"` on every event, including the session-lifecycle
    /// ones that have nothing to match against (`SessionStart`,
    /// `UserPromptSubmit`, `Stop`) - verified harmless against the real
    /// 2.1.226 binary during this plan's step 1 checks; a stray, unused
    /// `matcher` key does not stop those events from firing.
    ///
    /// Slice F: `statusLineScriptPath` defaults to `nil`, which emits
    /// exactly today's bytes; when supplied, adds a `statusLine` of type
    /// `command` running that script (shell-quoted, so a path containing
    /// spaces still runs correctly).
    ///
    /// Inter-Session Messaging, Slice B: `deliverHooks` (default `false`,
    /// today's bytes). When `true`, `SessionStart`, `UserPromptSubmit` and
    /// `Stop` gain a second, synchronous hook object in the same matcher
    /// entry (curl `--connect-timeout 1 --max-time 2` to `/deliver`,
    /// `timeout: 3`, no `async` key), and a `PostToolUse` key carries that
    /// hook alone (SP-9). Test-first checkpoint: accepted and ignored.
    static func makeSettingsJSON(port: UInt16, headersPath: String, statusLineScriptPath: String? = nil, deliverHooks: Bool = false) -> Data {
        let curlArguments: [String] = [
            "--silent", "--show-error",
            "--connect-timeout", "1", "--max-time", "4",
            "--request", "POST",
            "--header", "@\(headersPath)",
            "--header", "Content-Type: application/json",
            // Suppresses `Expect: 100-continue` regardless of curl version -
            // plan section 1.5's exact reasoning; without this, a curl that
            // decides to negotiate 100-continue on a body over some
            // internal threshold would add one full round trip's latency to
            // every hook.
            "--header", "Expect:",
            "--data-binary", "@-",
            "http://127.0.0.1:\(port)/hook",
        ]
        let hookCommand: [String: Any] = [
            "type": "command",
            "command": curlPath,
            "args": curlArguments,
            "timeout": 5,
            "async": true,
        ]
        var hooksSection: [String: Any] = [:]
        for eventName in registeredEvents {
            var hooks: [[String: Any]] = [hookCommand]
            // SP-9: the deliver hook rides in the SAME matcher entry as the
            // existing async attention hook, as a second hook object -
            // never a second matcher entry (Claude Code runs every hook in
            // one matcher entry's `hooks` array in order; a second entry
            // would be an unrelated, untested shape).
            if deliverHooks, deliverEvents.contains(eventName) {
                hooks.append(makeDeliverHookCommand(port: port, headersPath: headersPath))
            }
            let matcherEntry: [String: Any] = ["matcher": "*", "hooks": hooks]
            hooksSection[eventName] = [matcherEntry]
        }
        if deliverHooks {
            // `PostToolUse` carries the deliver hook alone (plan section 8
            // Slice B) - Claude Code's own `PreToolUse`/`PostToolUse` pair
            // for mid-turn delivery; this app has never registered
            // `PostToolUse` for attention (see `registeredEvents`'s own
            // comment), so this is a brand-new key, not an addition to an
            // existing matcher entry.
            let postToolUseEntry: [String: Any] = ["matcher": "*", "hooks": [makeDeliverHookCommand(port: port, headersPath: headersPath)]]
            hooksSection["PostToolUse"] = [postToolUseEntry]
        }
        var settings: [String: Any] = ["hooks": hooksSection]
        if let statusLineScriptPath {
            settings["statusLine"] = [
                "type": "command",
                "command": shellQuoted(statusLineScriptPath),
            ]
        }

        // `.sortedKeys`: deterministic output, both for
        // `HookConfigWriterTests` asserting on the emitted JSON and for a
        // human reading the file on disk while debugging a pane's hook
        // wiring. `JSONSerialization` (not `JSONEncoder`/`Codable`) because
        // this shape is heterogeneous (`Any` values: string, bool, int,
        // nested arrays/dictionaries) in a way that does not map cleanly
        // onto a single `Encodable` struct without more ceremony than this
        // one-shot builder is worth.
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys]) else {
            // `JSONSerialization.data(withJSONObject:)` can only fail for a
            // non-property-list-compatible value (NaN, a non-string
            // dictionary key, a reference cycle) - none of which this
            // literal, hand-built `settings` value can ever contain. This
            // is unreachable in practice; `{}` is a safe, honestly-labeled
            // fallback rather than a crash for something that cannot happen.
            Log.attention.error("HookConfigWriter: makeSettingsJSON's own literal input failed to serialize - this should be unreachable")
            return Data("{}".utf8)
        }
        return data
    }

    /// Inter-Session Messaging, Slice B: the synchronous `/deliver` hook
    /// object (SP-9) - `--max-time 2`, `timeout: 3`, no `async` key (this is
    /// what makes it synchronous: Claude Code waits for a hook entry with no
    /// `async` key before the turn proceeds).
    private static func makeDeliverHookCommand(port: UInt16, headersPath: String) -> [String: Any] {
        let deliverArguments: [String] = [
            "--silent", "--show-error",
            "--connect-timeout", "1", "--max-time", "2",
            "--request", "POST",
            "--header", "@\(headersPath)",
            "--header", "Content-Type: application/json",
            "--header", "Expect:",
            "--data-binary", "@-",
            "http://127.0.0.1:\(port)/deliver",
        ]
        return [
            "type": "command",
            "command": curlPath,
            "args": deliverArguments,
            "timeout": 3,
        ]
    }

    // MARK: - Slice F: the per-spawn status line

    /// Single-quotes `text` for verbatim inclusion as one `/bin/sh` argument,
    /// escaping any embedded single quote the POSIX way (`'\''`).
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The POSIX `sh` script a Claude pane's injected `statusLine` runs:
    /// forwards a payload carrying the quoted key `"rate_limits"` to
    /// `POST /statusline` at most once per 15 s (throttled through
    /// `stampPath`), and prints nothing.
    ///
    /// **Amendment 7 findings 6 and 7: builtins only, and a clock that never
    /// wedges.** Stdin is read with a `while read` loop, never `$(cat)`; the
    /// clock is the payload's own `cost.total_duration_ms` (a per-process
    /// counter), divided by 1000 through parameter expansion, with
    /// `$(date +%s)` used only when that field is absent - so a THROTTLED
    /// tick spawns no process at all, not even to read its own clock. A
    /// stamp is trusted only when it matches `0` or `[1-9]` followed by at
    /// most 18 digits (finding 7: longer values overflow `$(( ))`, and a
    /// leading zero risks octal reinterpretation); anything else - missing,
    /// unreadable, or failing that shape - never blocks a post, exactly like
    /// a resulting negative `elapsed` (the clock having gone backwards)
    /// never does. A post always re-stamps, so the throttle above is what
    /// actually holds the NEXT tick.
    static func makeStatusLineScript(port: UInt16, headersPath: String, stampPath: String) -> String {
        let stampAssignment = shellQuoted(stampPath)
        let headerArgument = shellQuoted("@" + headersPath)
        let urlArgument = shellQuoted("http://127.0.0.1:\(port)/statusline")
        return #"""
        #!/bin/sh
        nl='
        '
        payload=""
        while IFS= read -r line || [ -n "$line" ]; do
            payload="$payload$line$nl"
        done
        case "$payload" in
            *\"rate_limits\"*) ;;
            *) exit 0 ;;
        esac
        now=""
        case "$payload" in
            *'"total_duration_ms"'*)
                rest=${payload#*\"total_duration_ms\"}
                rest=${rest#*:}
                digits=${rest%%[!0-9]*}
                case "$digits" in
                    ''|*[!0-9]*) ;;
                    *) now=$((digits / 1000)) ;;
                esac
                ;;
        esac
        if [ -z "$now" ]; then
            now=$(date +%s)
        fi
        stamp_file=\#(stampAssignment)
        raw_last=""
        if [ -r "$stamp_file" ]; then
            IFS= read -r raw_last < "$stamp_file" 2>/dev/null
        fi
        stamp_ok=0
        last=0
        case "$raw_last" in
            ''|*[!0-9]*) ;;
            0) stamp_ok=1 ;;
            [1-9]*)
                if [ ${#raw_last} -le 19 ]; then
                    stamp_ok=1
                    last=$raw_last
                fi
                ;;
        esac
        should_post=0
        if [ "$stamp_ok" -eq 0 ]; then
            should_post=1
        else
            elapsed=$((now - last))
            if [ "$elapsed" -lt 0 ] || [ "$elapsed" -ge 15 ]; then
                should_post=1
            fi
        fi
        if [ "$should_post" -eq 0 ]; then
            exit 0
        fi
        echo "$now" > "$stamp_file" 2>/dev/null
        printf '%s' "$payload" | /usr/bin/curl --silent --show-error --connect-timeout 1 --max-time 4 --request POST --header \#(headerArgument) --header 'Content-Type: application/json' --header 'Expect:' --data-binary @- \#(urlArgument) >/dev/null 2>&1
        exit 0
        """#
    }

    /// Whether any settings scope KlassTerm can read for a pane in
    /// `folderPath` already defines a `statusLine` (decision 2: yield,
    /// never chain). A file that exists but cannot be read, does not parse
    /// as JSON, carries trailing junk, or parses to something other than a
    /// JSON object all count as defined (F20: fail toward yielding). A
    /// `"statusLine": null` in an otherwise-parseable object does NOT count
    /// as defined (R6-7a): a null cannot render anything, so injecting
    /// displaces nothing visible.
    static func definesStatusLine(folderPath: String, homeDirectory: String, fileExists: (String) -> Bool, read: (String) -> Data?) -> Bool {
        let scopes = [
            homeDirectory + "/.claude/settings.json",
            folderPath + "/.claude/settings.json",
            folderPath + "/.claude/settings.local.json",
            "/Library/Application Support/ClaudeCode/managed-settings.json",
        ]
        for scope in scopes {
            guard fileExists(scope) else { continue }
            guard let data = read(scope) else { return true }
            guard let raw = try? JSONSerialization.jsonObject(with: data) else { return true }
            guard let object = raw as? [String: Any] else { return true }
            guard let statusLineValue = object["statusLine"] else { continue }
            if statusLineValue is NSNull { continue }
            return true
        }
        return false
    }

    /// Amendment 7 findings 1 and 4: WHICH scope defines a `statusLine` for a
    /// pane in `folderPath` (`nil`: none does), so a project-scope yield can
    /// leave the usage state alone while a user or managed one marks it
    /// yielding. `claudeConfigDir` is the pane's resolved
    /// `CLAUDE_CONFIG_DIR`: when non-empty, `<claudeConfigDir>/settings.json`
    /// is a user scope checked alongside `~/.claude/settings.json`, and a
    /// value that is not an absolute path (relative, or `~`-prefixed, which
    /// exec does not expand) is unknown and counts as a defining user scope,
    /// with no file ever read at that path. Unreadable or unparseable files
    /// count as defining, `null` does not (as `definesStatusLine`). Checked
    /// in precedence order - home, then the config dir, then the managed
    /// policy, then the project scopes - so a pane whose home AND project
    /// both define one reports `.user`, the scope that must mark the usage
    /// state (finding 4).
    static func definingScope(folderPath: String, homeDirectory: String, claudeConfigDir: String?, fileExists: (String) -> Bool, read: (String) -> Data?) -> StatusLineScope? {
        func fileDefines(_ path: String) -> Bool {
            guard fileExists(path) else { return false }
            guard let data = read(path) else { return true }
            guard let raw = try? JSONSerialization.jsonObject(with: data) else { return true }
            guard let object = raw as? [String: Any] else { return true }
            guard let statusLineValue = object["statusLine"] else { return false }
            if statusLineValue is NSNull { return false }
            return true
        }

        if fileDefines(homeDirectory + "/.claude/settings.json") {
            return .user
        }
        if let claudeConfigDir, !claudeConfigDir.isEmpty {
            guard claudeConfigDir.hasPrefix("/") else {
                return .user
            }
            if fileDefines(claudeConfigDir + "/settings.json") {
                return .user
            }
        }
        if fileDefines("/Library/Application Support/ClaudeCode/managed-settings.json") {
            return .managed
        }
        if fileDefines(folderPath + "/.claude/settings.json") {
            return .project
        }
        if fileDefines(folderPath + "/.claude/settings.local.json") {
            return .project
        }
        return nil
    }
}
