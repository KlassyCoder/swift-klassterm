import Foundation

/// Pure pre-flight checks run before every `attemptSpawn`, never cached
/// across spawns: the working directory can be deleted under a live pane and
/// the CLI executable can be updated or removed between spawns (see the
/// P1 plan's recovery matrix), so both are re-resolved fresh each time
/// rather than trusted from a previous attempt.
///
/// Lifted from the P0 spike's `SpikeTerminalHost.performSpawn` (deleted
/// wholesale at P1; this type is the one thing carried forward from it,
/// verbatim on the two reason strings) so the loud-failure behavior it was
/// built to prove survives the deletion.
///
/// `nonisolated enum`: pure function of its arguments, directly testable
/// without touching `UserDefaults.standard` or the real filesystem.
nonisolated enum CLILaunchPreflight {
    enum Result: Equatable {
        case ready(executablePath: String)
        case failed(reason: String)
    }

    /// Runs the working-directory check, then resolves `kind`'s executable
    /// via `locator`. Order matters for the message a caller sees: a bad
    /// working directory is reported before anything about the executable
    /// is even attempted.
    ///
    /// **`kind` is a parameter here and is NOT read off the locator**
    /// (Codex plan section 5.1): one locator instance is shared by every
    /// pane in the workspace, so it carries no kind of its own to read.
    ///
    /// `@MainActor` on this one member, even though the enclosing enum is
    /// `nonisolated`: `CLIExecutableLocator` (unchanged in isolation, per
    /// this file's header comment) picks up the target's
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default like every other
    /// un-annotated type here. This function's only caller,
    /// `PaneSession.attemptSpawn()`, is itself main-actor isolated, so the
    /// annotation costs nothing there; it just makes the requirement
    /// explicit instead of leaving it as an isolation-mismatch warning at
    /// every call site.
    @MainActor
    static func resolve(
        kind: CLIKind,
        locator: CLIExecutableLocator,
        workingDirectory: String,
        bundleIdentifier: String,
        fileManager: FileManager = .default
    ) -> Result {
        var isDirectory: ObjCBool = false
        let directoryExists = fileManager.fileExists(atPath: workingDirectory, isDirectory: &isDirectory)
        guard directoryExists, isDirectory.boolValue else {
            return .failed(reason: "Working directory does not exist or is not a directory: \(workingDirectory)")
        }

        if let resolved = locator.resolve(kind: kind) {
            return .ready(executablePath: resolved)
        }

        // All five Claude-specific sites across the two reason strings below
        // are kind-derived, not just the two `overrideDefaultsKey`
        // interpolations - the bare CLI name (used twice) and the defaults
        // key named in prose (once, on the override reason's second line)
        // are exactly as easy to leave hardcoded, and a Codex preflight
        // failure whose prose still says `FlightdeckClaudePath` directly
        // above a `defaults delete ... FlightdeckCodexPath` line is the
        // shipped defect the plan's section 4.2 predicts (`PaneSupportTests
        // .aNonExecutableCodexOverrideNamesTheCodexKeyAndNeverTheClaudeOne`).
        //
        // `kind.rawValue` is the CLI's own name ("claude" / "codex" -
        // `CLIKind`'s raw values are the on-disk column values and read as
        // prose identically), so no separate name table is needed.
        //
        // Every `.claude` string produced below is byte-identical to the
        // pre-rename version. A changed `.claude` value means this was done
        // wrong.
        if let override = locator.overrideValue(kind: kind) {
            // A set-but-non-executable override fails loudly, naming the
            // override specifically, rather than silently falling through
            // to the candidate list (which would read as "the guard is
            // broken" to whoever set the override on purpose to test it).
            let reason = """
                \(kind.rawValue) override is set but not executable: \(override)

                \(CLIExecutableLocator.overrideDefaultsKey(for: kind)) (defaults domain \(bundleIdentifier)) points at that path, but it is not marked executable. Fix the override or remove it:
                defaults delete \(bundleIdentifier) \(CLIExecutableLocator.overrideDefaultsKey(for: kind))
                """
            return .failed(reason: reason)
        }

        let searched = locator.searchedPaths(kind: kind).joined(separator: "\n")
        let reason = """
            \(kind.rawValue) not found. Searched, in order:
            \(searched)

            Override with:
            defaults write \(bundleIdentifier) \(CLIExecutableLocator.overrideDefaultsKey(for: kind)) /path/to/\(kind.rawValue)
            """
        return .failed(reason: reason)
    }
}
