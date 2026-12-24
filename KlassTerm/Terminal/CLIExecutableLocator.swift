import Foundation

/// Resolves an absolute path to a CLI executable - `claude` or `codex`.
///
/// **No shell.** No `sh -lc "command -v claude"`, per CLAUDE.md's argv-only
/// process-spawning rule; the shell-string form is banned even for a
/// read-only lookup like this one.
///
/// **Does not `resolveSymlinksInPath`.** `~/.local/bin/claude` is a symlink
/// into a version-numbered directory
/// (`~/.local/share/claude/versions/2.1.226`, verified) that changes on
/// every Claude Code update. Resolving and pinning that target once means
/// this locator (and anything that cached its result) breaks silently on
/// the next update. The symlink path itself is passed through instead.
///
/// **There is deliberately no stored `kind`** (Codex plan section 5.1). One
/// locator instance is shared by every pane in the workspace: `PaneWorkspace`
/// builds it once and hands the SAME instance to every `PaneSession` it
/// creates, so a stored kind would be a single process-wide value in an app
/// whose entire point is that two panes can run different CLIs. Instead
/// `candidatePaths` is a FUNCTION of the kind and the kind is a required
/// argument to `resolve(kind:)` / `searchedPaths(kind:)` /
/// `overrideValue(kind:)`. That leaves exactly one channel carrying "which
/// CLI", so a locator asked for Codex cannot answer with Claude's paths -
/// there is nowhere to put a disagreeing value. No source scan guards this,
/// on purpose: the compiler already does, at every call.
struct CLIExecutableLocator {
    /// The `UserDefaults` domain to read the override key from. The app
    /// passes `.standard`; tests pass a throwaway suite, never `.standard`.
    let defaults: UserDefaults

    /// The ordered list of absolute paths tried for a given CLI when no
    /// override is set. The first one that passes `isExecutable` wins.
    let candidatePaths: (CLIKind) -> [String]

    /// Injected existence/executability check, so tests can simulate a
    /// filesystem without touching the real one.
    let isExecutable: (String) -> Bool

    init(
        defaults: UserDefaults,
        candidatePaths: @escaping (CLIKind) -> [String],
        isExecutable: @escaping (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.defaults = defaults
        self.candidatePaths = candidatePaths
        self.isExecutable = isExecutable
    }

    /// The `UserDefaults` key an operator can set to force a specific path
    /// for one CLI, bypassing `candidatePaths` entirely. Also read by
    /// `CLILaunchPreflight.resolve(...)` to name the exact `defaults write`
    /// command in the reason string `ConsoleRootView`'s pre-flight banner
    /// then displays.
    ///
    /// `.claude` returns the LITERAL pre-existing string, unchanged, so no
    /// operator's existing override silently stops working.
    ///
    /// `nonisolated`, explicit rather than inherited. This type is
    /// otherwise un-annotated and so picks up the app target's
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, but both statics here
    /// are pure functions of their arguments with no state to protect, and
    /// `defaultCandidatePaths` in particular is now called from inside the
    /// `candidatePaths` closure, which is nonisolated. Matching this
    /// codebase's own convention (`CLILaunchPlan.MintToken`) of never
    /// relying on isolation propagation.
    nonisolated static func overrideDefaultsKey(for kind: CLIKind) -> String {
        switch kind {
        case .claude:
            return "KlassTermClaudePath"
        case .codex:
            return "KlassTermCodexPath"
        case .hermes:
            return "KlassTermHermesPath"
        case .shell:
            return "KlassTermShellPath"
        }
    }

    /// The default ordered candidate list for one CLI, built from the
    /// current user's home directory via `FileManager`, never a `~` literal.
    ///
    /// The Codex list is THREE entries, not four (plan section 4.2a). The
    /// `.claude` list's fourth entry is Claude Code's legacy local-install
    /// migration path; Codex has no analogue on this machine (no
    /// `~/.codex/bin`, and the binary carries no string for one), so a
    /// fourth entry would be invented rather than measured.
    nonisolated static func defaultCandidatePaths(kind: CLIKind, homeDirectory: String) -> [String] {
        switch kind {
        case .claude:
            return [
                "\(homeDirectory)/.local/bin/claude",
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
                "\(homeDirectory)/.claude/local/claude",
            ]
        case .codex:
            return [
                "\(homeDirectory)/.local/bin/codex",
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex",
            ]
        case .hermes:
            return [
                "\(homeDirectory)/.local/bin/hermes",
                "/opt/homebrew/bin/hermes",
                "/usr/local/bin/hermes",
                "/Applications/Hermes Agent.app/Contents/Resources/agent-payload/bin/hermes",
            ]
        case .shell:
            return shellCandidatePaths(loginShell: LoginShell.passwdShell())
        }
    }

    /// Pane Actions slice 3, row T13: the terminal pane's candidate list -
    /// the login shell first (if it resolves to an absolute path), then the
    /// three system shells `/bin/zsh`, `/bin/bash`, `/bin/sh`, each at most
    /// once. A login shell that is not an absolute path (`nil`, `""`, or a
    /// bare name like `"zsh"`) is rejected outright and only the fallback
    /// list is returned.
    nonisolated static func shellCandidatePaths(loginShell: String?) -> [String] {
        let fallback = ["/bin/zsh", "/bin/bash", "/bin/sh"]
        guard let loginShell, loginShell.hasPrefix("/") else { return fallback }
        return [loginShell] + fallback.filter { $0 != loginShell }
    }

    /// The nvm-installed Codex candidates, appended AFTER the static three
    /// so a native install always wins.
    ///
    /// **Why this exists at all, and it is not convenience** (plan section
    /// 4.2a): a static list cannot name an nvm install, because the version
    /// component is unknowable, and on the one machine measured an nvm
    /// install is the only Codex there is. Shipping a list that cannot find
    /// the sole known binary is not a defensible default.
    ///
    /// Enumerates `<homeDirectory>/.nvm/versions/node/` through the
    /// injected `listVersions`, keeps entries parsing as
    /// `v<major>.<minor>.<patch>`, sorts DESCENDING NUMERICALLY, and maps
    /// each to `<that>/bin/codex`. Numerically, not lexicographically:
    /// `v9.0.0` sorts after `v20.1.0` under a string compare and before it
    /// under a numeric one, and only the numeric answer is right.
    ///
    /// Highest version wins when several nvm Nodes each carry a codex. That
    /// is a stated tiebreak, not a guess at which Node the user's shell
    /// would pick; `~/.nvm/alias/default` is where that answer lives and
    /// nobody has a case needing it. The static three are tried first
    /// regardless.
    ///
    /// `listVersions` is injected rather than defaulted to a real
    /// `FileManager` read, so this function is testable with no filesystem
    /// and stays pure. The production caller supplies the read; `resolve`
    /// is re-evaluated per spawn attempt, so a version installed after
    /// launch is found without restarting the app (row LP9).
    nonisolated static func nvmCandidatePaths(
        homeDirectory: String,
        listVersions: (String) -> [String]
    ) -> [String] {
        let directory = "\(homeDirectory)/.nvm/versions/node"
        let versions: [(major: Int, minor: Int, patch: Int, entry: String)] = listVersions(directory).compactMap { entry in
            guard entry.hasPrefix("v") else { return nil }
            let parts = entry.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  let major = Int(parts[0]),
                  let minor = Int(parts[1]),
                  let patch = Int(parts[2])
            else { return nil }
            return (major, minor, patch, entry)
        }
        let descending = versions.sorted { lhs, rhs in
            if lhs.major != rhs.major { return lhs.major > rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor > rhs.minor }
            return lhs.patch > rhs.patch
        }
        return descending.map { "\(directory)/\($0.entry)/bin/codex" }
    }

    /// The WHOLE candidate list for `kind`: the static entries followed by
    /// the nvm expansion. **This is what the two production closures call**,
    /// and calling either half directly from outside this file is what
    /// `CandidatePathCompositionScanTests` exists to prevent.
    ///
    /// Named `all` rather than `composed` because the property that must
    /// hold is "this is the whole list", not "this concatenates"; and not
    /// `candidatePaths`, which would shadow this type's own stored property
    /// at every call site.
    ///
    /// **`.claude` gets NO nvm entries, even when `listVersions` returns
    /// versions.** Three reasons: this slice's commit sequencing rests on
    /// `.claude` resolution being byte-for-byte unchanged, extending it
    /// later is purely additive, and `~/.local/bin/claude` is a native
    /// binary with no Node shim underneath it, so there is no Claude case
    /// in evidence that needs it.
    ///
    /// **Order is load-bearing, not cosmetic.** The static three come
    /// FIRST so a native install always beats every nvm one; reversing it
    /// would let an nvm Codex win and silently invert the precedence.
    ///
    /// `listVersions` is deliberately NOT defaulted, unlike `isExecutable`
    /// on this type's initializer. The asymmetry has a reason rather than a
    /// rule behind it: `isExecutable` has around thirty call sites and its
    /// default is the real behaviour, so the default earns its keep;
    /// `listVersions` has exactly two production call sites, both already
    /// writing a multi-line closure, so a default buys nothing and costs a
    /// path by which a test silently reads the real `~/.nvm`.
    nonisolated static func allCandidatePaths(
        kind: CLIKind,
        homeDirectory: String,
        listVersions: (String) -> [String]
    ) -> [String] {
        let staticEntries = defaultCandidatePaths(kind: kind, homeDirectory: homeDirectory)
        guard kind == .codex else { return staticEntries }
        return staticEntries + nvmCandidatePaths(homeDirectory: homeDirectory, listVersions: listVersions)
    }

    /// Returns an absolute path to `kind`'s executable, or `nil` if nothing
    /// was found.
    ///
    /// Order: the `UserDefaults` override first, then the first
    /// `candidatePaths(kind)` entry that passes `isExecutable`.
    ///
    /// **A set-but-non-executable override fails loudly rather than falling
    /// through to the candidate list.** A stale override silently resolving
    /// to a different executable than the one the operator thinks they set
    /// is its own confusing bug - if the override is wrong,
    /// `resolve(kind:)` returns `nil` and the caller's banner names the
    /// override specifically (see `overrideValue(kind:)`), rather than
    /// silently trying the candidate list as though no override had been
    /// set at all.
    func resolve(kind: CLIKind) -> String? {
        if let override = defaults.string(forKey: Self.overrideDefaultsKey(for: kind)), !override.isEmpty {
            return isExecutable(override) ? override : nil
        }
        return candidatePaths(kind).first(where: isExecutable)
    }

    /// Every path this locator would try for `kind`, in order, for display
    /// in `CLILaunchPreflight`'s "not found" reason, which
    /// `ConsoleRootView`'s pre-flight banner then renders. Does not include
    /// the override key's value even when set - the banner shows that
    /// separately, alongside the exact `defaults write` command to set it.
    func searchedPaths(kind: CLIKind) -> [String] {
        candidatePaths(kind)
    }

    /// The raw override value currently in `defaults` for `kind`, if any,
    /// regardless of whether it passes `isExecutable`. Exists only so a
    /// caller whose `resolve(kind:)` returned `nil` can tell "an override is
    /// set but is not executable" apart from "no override was set and no
    /// candidate matched" and name the actual cause in its banner.
    /// `resolve(kind:)` itself never returns a non-executable override.
    func overrideValue(kind: CLIKind) -> String? {
        guard let override = defaults.string(forKey: Self.overrideDefaultsKey(for: kind)), !override.isEmpty else {
            return nil
        }
        return override
    }
}
