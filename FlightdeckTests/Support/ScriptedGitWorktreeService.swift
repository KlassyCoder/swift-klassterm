import Foundation
@testable import Flightdeck

/// A scripted `GitWorktreeRunning` used to drive `PaneWorkspace`'s worktree
/// lifecycle (creation, teardown, reconciliation) without forking a single
/// real `git` process. Precedent: `ChildProcessPort` exists because a fake
/// cannot synthesize a concrete `LocalProcess` without forking a real pty;
/// `GitWorktreeService` is the same shape, a `nonisolated enum` of statics
/// forking real `git` - see `GitWorktreeRunning`'s own doc comment.
///
/// `invocations` is an ORDERED log - the whole point of this seam over just
/// stubbing outcomes is that a wiring test can assert ORDER ("the row
/// exists before `git worktree add` ever runs," "no git command ran at
/// all"), not merely a final outcome.
///
/// `@MainActor`, matching `GitWorktreeRunning`'s own isolation (an
/// unannotated protocol in the app target, which carries
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`) - `FlightdeckTests` does
/// not carry that default, so this must be explicit, matching
/// `FakeChildProcessPort`/`FakeWorkstreamStore`'s identical precedent.
@MainActor
final class ScriptedGitWorktreeService: GitWorktreeRunning {
    /// One entry per call, in call order. `folderPath` is `-C`'s argument,
    /// never folded into `arguments` - the two are logically distinct even
    /// though the real service concatenates them onto one argv.
    struct Invocation: Equatable {
        let subcommand: String
        let arguments: [String]
        let folderPath: String
    }

    private(set) var invocations: [Invocation] = []

    // MARK: - Per-method outcome scripts, each defaulting to `.success("")`

    var repositoryToplevelResult: GitWorktreeService.Outcome = .success("")
    var gitCommonDirResult: GitWorktreeService.Outcome = .success("")
    var checkRefFormatResult: GitWorktreeService.Outcome = .success("")
    var listLocalBranchesResult: GitWorktreeService.Outcome = .success("")
    var addResult: GitWorktreeService.Outcome = .success("")
    var removeResult: GitWorktreeService.Outcome = .success("")
    var pruneResult: GitWorktreeService.Outcome = .success("")
    var listPorcelainResult: GitWorktreeService.Outcome = .success("")
    var statusPorcelainResult: GitWorktreeService.Outcome = .success("")
    var deleteBranchResult: GitWorktreeService.Outcome = .success("")

    /// Fired SYNCHRONOUSLY, at call time, before `add`/`remove` return their
    /// scripted outcome - what makes "the row exists at the instant `git
    /// worktree add` runs" (or, for `onRemove`, the equivalent for
    /// teardown) assertable rather than inferable from ordering alone.
    var onAdd: (() -> Void)?
    var onRemove: (() -> Void)?

    /// Awaited as the FIRST line of `statusPorcelain`, BEFORE
    /// `invocations.append` - a test-owned gate that can park a caller
    /// (the async teardown prompt's probe, or the coordinator's own
    /// precheck read) mid-flight. Appending first would make the log
    /// observable before the gate, so "the probe has not read git yet"
    /// could never be asserted. Runs INSIDE the calling task, so
    /// `Task.isCancelled` read after it resumes reports THAT task's
    /// cancellation - the only way a test can observe that a superseded
    /// probe was genuinely cancelled rather than merely dropped. Receives
    /// `folderPath` (the `-C` argument) so a gate can park the read for
    /// ONE worktree and let a concurrent read for another pass - the
    /// coordinator's own precheck read and a probe's read are otherwise
    /// indistinguishable, and parking the wrong one wedges the teardown
    /// task the test is awaiting.
    var onStatusPorcelain: (@MainActor (_ folderPath: String) async -> Void)?

    init() {}

    func repositoryToplevel(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "rev-parse", arguments: ["--show-toplevel"], folderPath: folderPath))
        return repositoryToplevelResult
    }

    func gitCommonDir(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "rev-parse", arguments: ["--git-common-dir"], folderPath: folderPath))
        return gitCommonDirResult
    }

    func checkRefFormat(gitPath: String, folderPath: String, branch: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "check-ref-format", arguments: WorktreePlan.checkRefFormatArguments(branch: branch), folderPath: folderPath))
        return checkRefFormatResult
    }

    func listLocalBranches(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "for-each-ref", arguments: ["--format=%(refname:short)", "refs/heads/"], folderPath: folderPath))
        return listLocalBranchesResult
    }

    func add(gitPath: String, folderPath: String, newBranch branch: String, targetPath: String, baseRef: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "worktree", arguments: WorktreePlan.addArguments(newBranch: branch, targetPath: targetPath, baseRef: baseRef), folderPath: folderPath))
        onAdd?()
        return addResult
    }

    func remove(gitPath: String, folderPath: String, targetPath: String, force: Bool) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "worktree", arguments: WorktreePlan.removeArguments(targetPath: targetPath, force: force), folderPath: folderPath))
        onRemove?()
        return removeResult
    }

    func prune(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "worktree", arguments: WorktreePlan.pruneArguments(), folderPath: folderPath))
        return pruneResult
    }

    func listPorcelain(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "worktree", arguments: WorktreePlan.listPorcelainArguments(), folderPath: folderPath))
        return listPorcelainResult
    }

    func statusPorcelain(gitPath: String, folderPath: String) async -> GitWorktreeService.Outcome {
        await onStatusPorcelain?(folderPath)
        invocations.append(Invocation(subcommand: "status", arguments: WorktreePlan.statusPorcelainArguments(), folderPath: folderPath))
        return statusPorcelainResult
    }

    func deleteBranch(gitPath: String, folderPath: String, branch: String) async -> GitWorktreeService.Outcome {
        invocations.append(Invocation(subcommand: "branch", arguments: WorktreePlan.branchDeleteArguments(branch: branch), folderPath: folderPath))
        return deleteBranchResult
    }
}
