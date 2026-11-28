import Foundation
import os

/// Runs the actual `git` subprocess invocations the worktree lifecycle
/// needs, turning `WorktreePlan`'s pure argv builders into real
/// `ProcessRunner.Invocation`s. Mirrors `GitBranchProbe.runGit`'s pattern
/// exactly (`GitBranchProbe.swift:130-147`): seed the environment from
/// `ProcessInfo.processInfo.environment` first, then layer
/// `GIT_OPTIONAL_LOCKS=0`/`GIT_TERMINAL_PROMPT=0` on top - setting only the
/// two overrides would silently strip `PATH` and everything else `git`
/// itself needs (`ProcessRunner.Invocation.environment`'s own doc comment).
///
/// argv-only throughout, via `ProcessRunner` - never a shell string.
///
/// `gitPath` is a plain parameter, never resolved internally: the caller
/// (the creation flow, `WorktreeTeardownCoordinator`, `WorktreeReconciler`)
/// resolves it once via `GitExecutableLocator` (a `@MainActor` type, like
/// `GitBranchProbe.probe`'s own locator parameter) and hands in a plain
/// `String`, so this whole enum stays `nonisolated` and off-main-safe.
nonisolated enum GitWorktreeService {
    enum Outcome: Equatable {
        /// Trimmed stdout on a clean exit.
        case success(String)
        /// `git` ran to completion but exited non-zero - trimmed stderr,
        /// or a synthesized message when stderr was empty.
        case failed(String)
        /// `git` did not run to a real conclusion within its timeout.
        /// Distinguished from `.failed` for the SAME reason
        /// `GitBranchProbe.GitProbeOutcome.probeFailed` is: a caller
        /// deciding what to show/retry needs to know "we don't actually
        /// know" apart from "git told us no."
        case timedOut
        /// **P-2 (2026-09-20 Flaky Suite Repair).** `git` never produced an
        /// exit status: the process could not be spawned, or it was killed
        /// by a signal. Inconclusive, never a refusal.
        case couldNotRun(String)

        var isSuccess: Bool {
            if case .success = self { return true }
            return false
        }

        /// **P-2.** `true` for `.timedOut` and `.couldNotRun`, `false` for
        /// `.success` and `.failed` - the one predicate a caller deciding
        /// "may I write a terminal state" is allowed to use.
        var isInconclusive: Bool {
            switch self {
            case .timedOut, .couldNotRun: return true
            case .success, .failed: return false
            }
        }
    }

    /// `git worktree add`/`git worktree remove` can genuinely run long (a
    /// large repo, a slow filesystem, a submodule checkout) - 120s, the
    /// plan's starting proposal (P4 plan step 4). **Not independently
    /// re-verified against a submodule-heavy repo or an unreachable
    /// `origin` during this implementation pass** - flagged in the
    /// implementation report as a follow-up rather than silently assumed
    /// correct.
    static let longRunningTimeout: TimeInterval = 120
    /// Every other, ordinary probe - matches `GitBranchProbe`'s own
    /// per-invocation timeout.
    static let probeTimeout: TimeInterval = 5

    static func repositoryToplevel(gitPath: String, folderPath: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: ["rev-parse", "--show-toplevel"], timeout: probeTimeout)
    }

    /// Row 2: resolves the MAIN repository's `.git` common directory when
    /// `folderPath` is ITSELF a worktree - the caller strips the trailing
    /// `/.git` to get the main repo's own toplevel-equivalent path.
    static func gitCommonDir(gitPath: String, folderPath: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: ["rev-parse", "--git-common-dir"], timeout: probeTimeout)
    }

    static func checkRefFormat(gitPath: String, folderPath: String, branch: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: WorktreePlan.checkRefFormatArguments(branch: branch), timeout: probeTimeout)
    }

    /// Every LOCAL branch name, one per line - `WorktreePlan.validate`'s
    /// row 3 "branch already exists" check.
    static func listLocalBranches(gitPath: String, folderPath: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: ["for-each-ref", "--format=%(refname:short)", "refs/heads/"], timeout: probeTimeout)
    }

    static func add(gitPath: String, folderPath: String, newBranch branch: String, targetPath: String, baseRef: String) async -> Outcome {
        await run(
            gitPath: gitPath,
            folderPath: folderPath,
            arguments: WorktreePlan.addArguments(newBranch: branch, targetPath: targetPath, baseRef: baseRef),
            timeout: longRunningTimeout
        )
    }

    static func remove(gitPath: String, folderPath: String, targetPath: String, force: Bool) async -> Outcome {
        await run(
            gitPath: gitPath,
            folderPath: folderPath,
            arguments: WorktreePlan.removeArguments(targetPath: targetPath, force: force),
            timeout: longRunningTimeout
        )
    }

    static func prune(gitPath: String, folderPath: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: WorktreePlan.pruneArguments(), timeout: probeTimeout)
    }

    static func listPorcelain(gitPath: String, folderPath: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: WorktreePlan.listPorcelainArguments(), timeout: probeTimeout)
    }

    static func statusPorcelain(gitPath: String, folderPath: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: WorktreePlan.statusPorcelainArguments(), timeout: probeTimeout)
    }

    /// Row 16: `git branch -d` only, never `-D` - see
    /// `WorktreePlan.branchDeleteArguments`'s own comment.
    static func deleteBranch(gitPath: String, folderPath: String, branch: String) async -> Outcome {
        await run(gitPath: gitPath, folderPath: folderPath, arguments: WorktreePlan.branchDeleteArguments(branch: branch), timeout: probeTimeout)
    }

    private static func run(gitPath: String, folderPath: String, arguments: [String], timeout: TimeInterval) async -> Outcome {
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
            guard !result.timedOut else { return .timedOut }
            // P-4: a child killed by a signal never produced an exit
            // status - inconclusive, not a refusal. Ahead of the
            // `succeeded` check on purpose: `succeeded == false` alone
            // can't tell a genuine non-zero exit from a signal kill.
            guard result.terminationReason == .exit else {
                return .couldNotRun("git \(arguments.joined(separator: " ")) was killed by a signal before producing a result")
            }
            guard result.succeeded else {
                let trimmedErr = result.standardErrorString.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failed(trimmedErr.isEmpty ? "git \(arguments.joined(separator: " ")) failed" : trimmedErr)
            }
            return .success(result.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            // P-2: `ProcessRunner.run` throws only `RunnerError.launchFailed`
            // - a `posix_spawn` failure (EAGAIN under fork pressure) never
            // produced an exit status, so this is inconclusive, not a
            // refusal, and must not read the same as `fatal: not a git
            // repository`.
            Log.worktree.error("GitWorktreeService: git \(arguments.joined(separator: " "), privacy: .public) failed to launch for \(folderPath, privacy: .public): \(String(describing: error), privacy: .public)")
            return .couldNotRun("\(error)")
        }
    }
}

/// The injection seam over `GitWorktreeService`'s statics - one method per
/// existing static, same signatures and `Outcome`. Precedent:
/// `ChildProcessPort` exists because a fake cannot synthesize a concrete
/// `LocalProcess` without forking a real pty; `GitWorktreeService` is the
/// same shape, a `nonisolated enum` of statics forking real `git`.
///
/// `PaneWorkspace.init` holds one of these (`gitService`) and hands it to
/// `WorktreeTeardownCoordinator.init`/`WorktreeReconciler.init` and its own
/// creation/teardown-prompt flow, so every real production path and every
/// test path share the identical seam rather than each type resolving
/// `GitWorktreeService` on its own.
///
/// `FlightdeckTests/Support/ScriptedGitWorktreeService.swift` is the test
/// double: an ordered `invocations` log plus per-method outcome scripts,
/// which is what makes "the row exists before the git call" (and similar
/// ordering claims) assertable rather than inferable.
protocol GitWorktreeRunning {
    func repositoryToplevel(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome
    func gitCommonDir(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome
    func checkRefFormat(gitPath: String, folderPath: String, branch: String) async -> GitWorktreeService.Outcome
    func listLocalBranches(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome
    func add(gitPath: String, folderPath: String, newBranch branch: String, targetPath: String, baseRef: String) async -> GitWorktreeService.Outcome
    func remove(gitPath: String, folderPath: String, targetPath: String, force: Bool) async -> GitWorktreeService.Outcome
    func prune(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome
    func listPorcelain(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome
    func statusPorcelain(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome
    func deleteBranch(gitPath: String, folderPath: String, branch: String) async -> GitWorktreeService.Outcome
}

/// The one production conformer - forwards straight to `GitWorktreeService`'s
/// statics, keeping every bit of environment/timeout logic in that one
/// home rather than duplicating it here.
struct LiveGitWorktreeService: GitWorktreeRunning {
    func repositoryToplevel(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.repositoryToplevel(gitPath: gitPath, folderPath: folderPath)
    }

    func gitCommonDir(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.gitCommonDir(gitPath: gitPath, folderPath: folderPath)
    }

    func checkRefFormat(gitPath: String, folderPath: String, branch: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.checkRefFormat(gitPath: gitPath, folderPath: folderPath, branch: branch)
    }

    func listLocalBranches(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.listLocalBranches(gitPath: gitPath, folderPath: folderPath)
    }

    func add(gitPath: String, folderPath: String, newBranch branch: String, targetPath: String, baseRef: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.add(gitPath: gitPath, folderPath: folderPath, newBranch: branch, targetPath: targetPath, baseRef: baseRef)
    }

    func remove(gitPath: String, folderPath: String, targetPath: String, force: Bool) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.remove(gitPath: gitPath, folderPath: folderPath, targetPath: targetPath, force: force)
    }

    func prune(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.prune(gitPath: gitPath, folderPath: folderPath)
    }

    func listPorcelain(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.listPorcelain(gitPath: gitPath, folderPath: folderPath)
    }

    func statusPorcelain(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.statusPorcelain(gitPath: gitPath, folderPath: folderPath)
    }

    func deleteBranch(gitPath: String, folderPath: String, branch: String) async -> GitWorktreeService.Outcome {
        await GitWorktreeService.deleteBranch(gitPath: gitPath, folderPath: folderPath, branch: branch)
    }
}
