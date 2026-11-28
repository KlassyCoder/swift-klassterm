import Foundation
import os

/// Reads a folder's git state for the project registry: whether it is a
/// repository at all, its currently checked-out branch, and its inferred
/// default branch. Every failure mode - not a repository, `git` missing,
/// `git` hung past the timeout - collapses to the same "not a repository,
/// no branch" result. Recovery matrix: "`git` missing / CLT not installed:
/// branch probe returns `isRepository: false` after a timeout; never blocks
/// a pane." A caller that needs to tell those apart has no use for this type
/// today; adding that distinction back in is a P2+ decision, not a reason to
/// let a probe failure surface as anything louder than "no branch shown"
/// here.
///
/// argv-only throughout, via `ProcessRunner` - never a shell string, per
/// CLAUDE.md's cross-cutting rule.
///
/// `nonisolated enum`: pure async function of its arguments, reachable from
/// `ProjectRegistry.refreshBranches()` (main-actor) without a hop, and
/// exercisable in a throwaway harness without touching `UserDefaults
/// .standard` if a locator is injected.
nonisolated enum GitBranchProbe {
    struct Info: Equatable, Sendable {
        let isRepository: Bool
        /// The branch `git rev-parse --abbrev-ref HEAD` reports, or `nil`
        /// when detached (that command prints the literal string `"HEAD"` in
        /// that case, not a branch name) or when this is not a repository.
        let currentBranch: String?
        /// The branch `origin/HEAD` points at, with the `origin/` prefix
        /// stripped, or `nil` when there is no such ref (no remote, no
        /// tracking ref set up, ...).
        let defaultBranch: String?
        /// P2 §0.5 fix: `true` when this probe could not determine an
        /// answer at all - no `git` executable found, the `git` invocation
        /// itself errored (spawn failure), or it timed out. `false` for a
        /// genuine, completed answer, WHETHER OR NOT that answer was
        /// "repository" - in particular, `isRepository == false &&
        /// probeFailed == false` is a POSITIVE "this folder exists and `git`
        /// confirms it is not a repository" answer, not a failure.
        ///
        /// Before this field existed, `isRepository: false` meant BOTH "not
        /// a repository" and "git timed out/is missing", and a caller
        /// wanting to clear a stale `defaultBranch` on the former could not
        /// do so without also clearing a perfectly correct branch on the
        /// latter (a transient network-remote hang, an index lock) - exactly
        /// the P1 bug `ProjectRegistry.refreshBranches()`'s own comment
        /// describes. A caller that only needs "is this usable as a
        /// repository" (most callers) can keep ignoring this field
        /// entirely; only a caller that wants to CLEAR something on a
        /// negative answer needs to check it.
        let probeFailed: Bool
    }

    /// 5 second timeout on every `git` invocation - the recovery matrix's
    /// "`git` hangs (network remote, index lock)" row. `GIT_OPTIONAL_LOCKS=0`
    /// and `GIT_TERMINAL_PROMPT=0` reduce how often this timeout is actually
    /// needed; it exists for what those two cannot prevent (a genuinely
    /// stuck network remote).
    private static let timeout: TimeInterval = 5

    /// `@MainActor` on this one member, even though the enclosing enum is
    /// `nonisolated` - same shape as `CLILaunchPreflight.resolve(...)`'s
    /// own doc comment explains: `GitExecutableLocator` (unannotated) picks
    /// up this target's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default
    /// like every other un-annotated type here, so its `init`/`resolve()`
    /// are main-actor isolated. Caught only by the Release (whole-module)
    /// build, not Debug's per-file compilation - matching CLAUDE.md's own
    /// warning about that gap. This function's only caller,
    /// `ProjectRegistry.refreshBranches()`, is itself main-actor isolated,
    /// so the annotation costs nothing there; it just makes the requirement
    /// explicit instead of leaving it as an isolation warning.
    @MainActor
    static func probe(folderPath: String, locator: GitExecutableLocator? = nil) async -> Info {
        let resolvedLocator = locator ?? GitExecutableLocator(
            defaults: .standard,
            candidatePaths: GitExecutableLocator.defaultCandidatePaths()
        )

        guard let gitPath = resolvedLocator.resolve() else {
            Log.git.info("GitBranchProbe: no git executable found; probe failed for \(folderPath, privacy: .public)")
            return Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: true)
        }

        switch await runGit(gitPath: gitPath, folderPath: folderPath, arguments: ["rev-parse", "--abbrev-ref", "HEAD"]) {
        case .probeFailed:
            return Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: true)
        case .ranWithoutValue:
            // A genuine, completed answer: `git` ran to completion (no
            // timeout, no launch failure) and either exited non-zero
            // (typically "fatal: not a git repository") or printed nothing -
            // a POSITIVE "not a repository" answer, not a failure.
            return Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        case .value(let currentBranchOutput):
            // Detached HEAD prints the literal string "HEAD", not a branch name.
            let currentBranch: String? = currentBranchOutput == "HEAD" ? nil : currentBranchOutput

            let defaultBranch: String?
            switch await runGit(gitPath: gitPath, folderPath: folderPath, arguments: ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]) {
            case .value(let raw):
                defaultBranch = raw.hasPrefix("origin/") ? String(raw.dropFirst("origin/".count)) : raw
            case .ranWithoutValue, .probeFailed:
                // Already know this IS a repository (the first probe
                // succeeded) - a missing tracking ref, or this second probe
                // itself failing, is not fatal to the overall answer, just
                // "no default branch to report."
                defaultBranch = nil
            }

            return Info(isRepository: true, currentBranch: currentBranch, defaultBranch: defaultBranch, probeFailed: false)
        }
    }

    /// The three-way outcome of one `git` invocation - the distinction
    /// `Info.probeFailed` is built on. `.value`/`.ranWithoutValue` are BOTH
    /// genuine, completed answers (the difference is only whether there was
    /// non-empty stdout to report); `.probeFailed` is the ONLY case that
    /// means "we don't actually know."
    private enum GitProbeOutcome {
        /// Trimmed, non-empty stdout on a clean exit.
        case value(String)
        /// `git` ran to completion (no timeout, no launch failure) but
        /// either exited non-zero or produced no output - e.g. "not a git
        /// repository" or "no such ref."
        case ranWithoutValue
        /// `git` could not be run to a real conclusion at all: it timed out,
        /// or the process itself failed to launch/complete.
        case probeFailed
    }

    private static func runGit(gitPath: String, folderPath: String, arguments: [String]) async -> GitProbeOutcome {
        // `Process.environment` REPLACES wholesale rather than merging, so
        // the whole parent environment is seeded first and then the two
        // git-specific overrides are layered on top - see
        // `ProcessRunner.Invocation.environment`'s own doc comment for why
        // setting only the two overrides here would silently strip `PATH`
        // and everything else `git` itself might need.
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"

        var invocation = ProcessRunner.Invocation(
            executableURL: URL(fileURLWithPath: gitPath),
            arguments: ["-C", folderPath] + arguments
        )
        invocation.environment = environment
        invocation.timeout = timeout

        do {
            let result = try await ProcessRunner.run(invocation)
            // A timeout is a probe FAILURE, not a completed "not a
            // repository" answer - `result.succeeded` alone can't make this
            // distinction (a killed process's `terminationReason` is not
            // `.exit` either way), so `timedOut` is checked explicitly and
            // first.
            guard !result.timedOut else { return .probeFailed }
            // P-4 (2026-09-20 Flaky Suite Repair): a child killed by a
            // signal never produced an exit status - inconclusive, never a
            // CONFIRMED "not a repository" answer. Ahead of `succeeded` on
            // purpose: `succeeded == false` alone can't tell a genuine
            // non-zero exit from a signal kill.
            guard result.terminationReason == .exit else { return .probeFailed }
            guard result.succeeded else { return .ranWithoutValue }
            let trimmed = result.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .ranWithoutValue : .value(trimmed)
        } catch {
            Log.git.info("GitBranchProbe: git \(arguments.joined(separator: " "), privacy: .public) failed for \(folderPath, privacy: .public): \(String(describing: error), privacy: .public)")
            return .probeFailed
        }
    }
}
