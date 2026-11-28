import Foundation
import SwiftTerm

/// Builds the child process environment for a PTY-hosted `claude` (or
/// control-child) session.
///
/// **Verified fact:** `Terminal.getEnvironmentVariables(termName:trueColor:)`
/// deliberately omits `PATH` - `"PATH"` is commented out of its passthrough
/// list at `Sources/SwiftTerm/Terminal.swift:7115` (SwiftTerm v1.20.0). It
/// emits `TERM`, `COLORTERM=truecolor`, `LANG=en_US.UTF-8`, and
/// `LOGNAME`/`USER`/`DISPLAY`/`LC_TYPE`/`HOME` when present. `claude` shells
/// out to `git`, `node`, and friends, so a child with no `PATH` is a
/// half-broken session that would read as a SwiftTerm failure, not a
/// missing-environment-variable one.
///
/// **`PATH` is an explicit ordered literal, never inherited from
/// `ProcessInfo.processInfo.environment["PATH"]`.** A GUI app launched from
/// Finder or Xcode runs under `launchd`'s `PATH`, not the login shell's, so
/// inheriting it silently drops the very directories (`~/.local/bin`,
/// `/opt/homebrew/bin`) a child process needs.
///
/// **P2 finding (plan §0.3), load-bearing for the whole session-id/resume
/// design (Rule 4, matrix row 31):** a real `claude` run under this machine
/// reported `⚠ Transcript saving is off — inherited CLAUDE_CODE_CHILD_SESSION
/// marker` when that variable was present in its environment. Transcript
/// saving being off means the persisted `claude` session id
/// (`pane.claudeSessionId`) becomes PERMANENTLY unresolvable - every future
/// `--resume <id>` for that pane fails, forever, with no recovery path
/// short of `startFreshSession()`. Flightdeck is safe from this ONLY
/// because `make(homeDirectory:)` below builds the child's environment from
/// scratch (`Terminal.getEnvironmentVariables` plus an explicit `PATH`)
/// rather than inheriting `ProcessInfo.processInfo.environment` at all - if
/// a future edit "fixes" this function to inherit the parent environment
/// (e.g. to pass through some other variable), and Flightdeck itself is
/// ever launched from inside a Claude Code pane, EVERY pane this app spawns
/// would silently stop persisting resumable sessions. Do not add
/// `ProcessInfo.processInfo.environment` merging here without re-reading
/// this comment first.
///
/// **P3 adds one variable, `FLIGHTDECK_PANE_ID`, to this from-scratch
/// build.** It is ADVISORY ONLY - a convenience for a user's own scripts
/// running inside a pane - and is NEVER the attention join key.
/// `AttentionCenter.route(token:event:)` attributes every hook exclusively
/// by the per-spawn `SpawnToken` baked into the hook command's `args`
/// inside the pane's `--settings` file, precisely BECAUSE `--settings` is a
/// per-invocation flag a nested `claude` launched inside this pane does NOT
/// inherit, while an environment variable like this one WOULD be inherited
/// by that nested process - keying on this instead would reopen the
/// nested-session hazard the token exists to close structurally. See the P3
/// plan section 1.1.
enum ChildEnvironment {
    /// The ordered `PATH` entries appended to every child's environment.
    /// `homeDirectory` must come from
    /// `FileManager.default.homeDirectoryForCurrentUser.path`, never a `~`
    /// literal and never `NSHomeDirectory()` string concatenation.
    static func pathEntries(homeDirectory: String) -> [String] {
        [
            "\(homeDirectory)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
    }

    /// The full `["KEY=value", ...]` environment array, in the form
    /// `LocalProcessTerminalView.startProcess(environment:)` takes.
    ///
    /// `paneID` is `PaneID?` (not `PaneID`, not defaulted to a freshly-minted
    /// one): a caller with no pane context (a future control-child spawn, a
    /// test exercising only `PATH`/`TERM` behaviour) should get an
    /// environment with no `FLIGHTDECK_PANE_ID` at all rather than a bogus
    /// minted-on-the-spot value that names nothing real.
    /// `executableDirectory` is the parent directory of the executable
    /// `CLIExecutableLocator` resolved FOR THIS SPAWN, prepended to `PATH`.
    ///
    /// **Why it is needed, measured 2026-09-19** (plan section 4.2a): an
    /// npm-installed `codex` is not a native binary. `~/.nvm/versions/node/
    /// <v>/bin/codex` symlinks to `codex.js`, whose first line is
    /// `#!/usr/bin/env node`, so running it needs `node` on the child's
    /// `PATH` - and `pathEntries` above contains no nvm directory and never
    /// can, since the version component is unknowable. It works on THIS
    /// machine only because `/usr/local/bin/node` happens to exist, a
    /// standalone Node unrelated to nvm. On an nvm-only machine the
    /// resolved `codex` execs and dies at `/usr/bin/env node`, and the pane
    /// reads `.exited` with nothing anywhere naming Node. One prepended
    /// entry fixes it, because an nvm bin directory holds `codex`, `node`,
    /// `npm` and `npx` together.
    ///
    /// **This is NOT the environment inheritance this file forbids**, and
    /// the distinction has to be stated or it reads as a violation. The
    /// prohibition above is specifically against merging
    /// `ProcessInfo.processInfo.environment`, because a GUI app's
    /// environment is `launchd`'s. A directory Flightdeck itself resolved,
    /// this spawn, through its own locator, is neither inherited nor a
    /// hardcoded literal.
    ///
    /// Defaulted `nil` on the same reasoning as `paneID` above: a caller
    /// with no resolved executable should get the plain `PATH` rather than
    /// a fabricated entry.
    ///
    /// **Prepended only when not already reachable (Amendment 2, safety
    /// property S10).** The prepend exists to make a directory REACHABLE,
    /// and a directory already on `pathEntries` is already reachable, so
    /// inserting it again buys nothing but a precedence change nobody
    /// asked for.
    ///
    /// **The old rationale here was false and is corrected, not just
    /// renumbered (matrix row PX7).** It used to say a duplicate entry is
    /// "harmless because `PATH` lookup takes the first match, which names
    /// the same directory either way." That is true only of the RESOLVED
    /// BINARY's own lookup. It is false for every other name the child
    /// looks up: the duplicate's FIRST occurrence is a promotion, so an
    /// unconditional prepend of `/opt/homebrew/bin` outranks
    /// `<home>/.local/bin` for `node`, `git`, `python` and every user shim,
    /// and prepending `/usr/local/bin` (npm's default prefix, candidate
    /// three for both CLIs) outranks both of those on Apple Silicon.
    ///
    /// **The forbidden edit is narrower than "never deduplicate", and the
    /// distinction is the whole of property S10.** Skipping an insert here
    /// never moves anything that was already in `pathDirectories`.
    /// Deduplicating by REMOVING a later occurrence would: that is the one
    /// edit that actually reorders `PATH`, and it must never be
    /// substituted for the membership test below.
    ///
    /// Pane Actions slice 3, rows T15/T16: `shellPath` becomes exactly one
    /// `SHELL=<shellPath>` entry, for a terminal pane only. Every agent
    /// spawn passes no `shellPath`, so it emits no `SHELL=` entry at all -
    /// this deliberately never draws on `ProcessInfo`, for the same reason
    /// `PATH` above is a from-scratch literal rather than inherited.
    ///
    /// Pane Actions slice 4, rows V1/V8 and properties SP-V2/SP-V3:
    /// `userVariables` are the pane's effective user-defined variables
    /// (`EnvironmentRegistry.resolvedEntries(forProject:)`). They are
    /// appended AFTER every entry above, sorted by name, and a name already
    /// present in Flightdeck's own entries is dropped, so a user variable
    /// can never override `PATH`, `TERM`, `FLIGHTDECK_PANE_ID` or a shell
    /// pane's `SHELL`. They never draw on `ProcessInfo` either: the
    /// from-scratch rule above is unchanged.
    ///
    /// MCP Server Definitions (plan section 5.4, property SP-M19):
    /// `mcpSecretEntries` are the pane's `FLIGHTDECK_MCP_SECRET_<n>`
    /// entries, appended after Flightdeck's own entries (`PATH`,
    /// `FLIGHTDECK_PANE_ID`, `SHELL`) and before user variables, in the
    /// given order. A name already present in Flightdeck's own entries
    /// (impossible by construction) is dropped, never duplicated; a user
    /// variable of the same name is dropped instead (SP-M19: a user
    /// variable can never shadow an MCP secret).
    static func make(homeDirectory: String, paneID: PaneID? = nil, executableDirectory: String? = nil, shellPath: String? = nil, userVariables: [EnvironmentEntry] = [], mcpSecretEntries: [EnvironmentEntry] = []) -> [String] {
        var environment = Terminal.getEnvironmentVariables(termName: "xterm-256color", trueColor: true)
        var pathDirectories = pathEntries(homeDirectory: homeDirectory)
        if let executableDirectory, !pathDirectories.contains(executableDirectory) {
            pathDirectories.insert(executableDirectory, at: 0)
        }
        environment.append("PATH=\(pathDirectories.joined(separator: ":"))")
        if let paneID {
            environment.append("FLIGHTDECK_PANE_ID=\(paneID.rawValue.uuidString)")
        }
        if let shellPath {
            environment.append("SHELL=\(shellPath)")
        }
        if !mcpSecretEntries.isEmpty {
            let existingNames = Set(environment.compactMap { entry -> String? in
                guard let equalsIndex = entry.firstIndex(of: "=") else { return nil }
                return String(entry[..<equalsIndex])
            })
            for secret in mcpSecretEntries where !existingNames.contains(secret.name) {
                environment.append("\(secret.name)=\(secret.value)")
            }
        }
        if !userVariables.isEmpty {
            // Names already present in Flightdeck's OWN entries (built
            // above) are never overridden - defence in depth behind the
            // reserved-name save-time filter (property SP-V3).
            let existingNames = Set(environment.compactMap { entry -> String? in
                guard let equalsIndex = entry.firstIndex(of: "=") else { return nil }
                return String(entry[..<equalsIndex])
            })
            for variable in userVariables.sorted(by: { $0.name < $1.name }) where !existingNames.contains(variable.name) {
                environment.append("\(variable.name)=\(variable.value)")
            }
        }
        return environment
    }
}
