import Foundation

/// Pure argv construction and pre-flight validation for the worktree
/// lifecycle - **no `ProcessRunner`, no `FileManager` writes**. Every fact
/// this type's validation needs (does the branch already exist, does the
/// target path exist and is it empty) is collected by the CALLER
/// (`GitWorktreeService`/the creation flow, which do the actual `git`
/// invocations and filesystem reads) and handed in as plain values - two
/// of the recovery matrix's seven creation refusals (row 1: not a git
/// repository; row 4: invalid branch name, via `git check-ref-format`)
/// genuinely require a `git` invocation and are refused one layer up, using
/// this same `PlanRefusal` type, before `WorktreePlan.validate` ever runs.
enum WorktreePlan {
    /// Every named refusal from the creation recovery matrix (rows 1, 3-7).
    /// Row 2 ("folder is itself a worktree") is not a refusal at all - it
    /// is resolved by `GitWorktreeService` reading `git rev-parse
    /// --git-common-dir` to find the MAIN repo's toplevel before this type
    /// ever sees a `repoPath`.
    enum PlanRefusal: Error, Equatable, CustomStringConvertible {
        /// Row 1: `git rev-parse --show-toplevel` failed for the chosen
        /// folder.
        case notAGitRepository(folderPath: String)
        /// Row 3: the branch name is already in use. "Use existing branch"
        /// is a separate, explicitly-chosen action (drops `-b`) - never a
        /// silent fallback from this refusal.
        case branchAlreadyExists(branch: String)
        /// Row 4: `git check-ref-format --branch <name>` failed; carries
        /// git's own stderr verbatim.
        case invalidBranchName(gitMessage: String)
        /// Row 5: the target path exists and is not an empty directory.
        /// The message this refusal renders to MUST NOT teach `--force`.
        case targetPathExistsAndNonEmpty(targetPath: String)
        /// Row 6: the target path is inside the SOURCE repo's own working
        /// tree - legal in git, but pollutes the parent repo's `git
        /// status`.
        case targetPathInsideSourceRepo(targetPath: String)
        /// Row 7: `CanonicalPathGuard` refuses the target's own resolved
        /// path (P4a amendment section C.4 - moved from the target's
        /// PARENT). The message this refusal renders MUST say the target
        /// is not a permissible location, never that the string itself is
        /// malformed.
        case pathGuardRefused(targetPath: String)
        /// P4a amendment section C.4, new: containment (row 6) could not be
        /// DECIDED at all (`CanonicalPathGuard.isContainedForRefusal`
        /// threw) - never silently treated as "not contained." An
        /// undecidable path is refused, not accepted.
        case targetPathUnresolvable(targetPath: String)

        var description: String {
            switch self {
            case .notAGitRepository(let folderPath):
                return "\(folderPath) is not a git repository."
            case .branchAlreadyExists(let branch):
                return "Branch \u{201C}\(branch)\u{201D} already exists."
            case .invalidBranchName(let gitMessage):
                return gitMessage
            case .targetPathExistsAndNonEmpty(let targetPath):
                return "\(targetPath) already exists and is not empty."
            case .targetPathInsideSourceRepo(let targetPath):
                return "\(targetPath) is inside the source repository\u{2019}s own working tree."
            case .pathGuardRefused(let targetPath):
                return "\(targetPath) is not a permissible location for a new worktree."
            case .targetPathUnresolvable(let targetPath):
                return "\(targetPath) could not be resolved; nothing was created."
            }
        }
    }

    /// Every pure-checkable fact `validate(_:homeDirectory:)` needs,
    /// collected by the caller.
    struct CreationRequest: Equatable {
        /// The MAIN repository's canonical toplevel (row 2's resolution,
        /// already applied by the caller).
        let repoPath: String
        let branch: String
        let baseRef: String
        /// The desired new worktree directory - does NOT exist yet in the
        /// ordinary case. `resolvedTargetPath` below is the caller's
        /// best-effort resolution of it (P4a amendment section C.4).
        let targetPath: String
        let existingBranches: Set<String>
        let targetPathExists: Bool
        /// Meaningful only when `targetPathExists` - an existing but EMPTY
        /// directory is not a row 5 refusal.
        let targetPathIsEmptyDirectory: Bool
        /// Row 6 (P4a amendment section C.4). Resolved by the caller via
        /// `CanonicalPathGuard.isContainedForRefusal`, which THROWS where
        /// it cannot decide. `nil` means "could not decide," which maps to
        /// `.targetPathUnresolvable` - never to "accept." `createWorktreePane`
        /// populates this via `try?` and only there.
        let targetIsInsideSourceRepo: Bool?
        /// Row 7 (P4a amendment section C.4). The caller's
        /// `CanonicalPathGuard.resolveForCreation(targetPath).canonicalPath`,
        /// via `try?` - `nil` means the target could not be resolved at
        /// all, which refuses via `.pathGuardRefused` (never "accept").
        let resolvedTargetPath: String?

        init(
            repoPath: String,
            branch: String,
            baseRef: String,
            targetPath: String,
            existingBranches: Set<String>,
            targetPathExists: Bool,
            targetPathIsEmptyDirectory: Bool,
            targetIsInsideSourceRepo: Bool? = nil,
            resolvedTargetPath: String? = nil
        ) {
            self.repoPath = repoPath
            self.branch = branch
            self.baseRef = baseRef
            self.targetPath = targetPath
            self.existingBranches = existingBranches
            self.targetPathExists = targetPathExists
            self.targetPathIsEmptyDirectory = targetPathIsEmptyDirectory
            self.targetIsInsideSourceRepo = targetIsInsideSourceRepo
            self.resolvedTargetPath = resolvedTargetPath
        }
    }

    /// Rows 3, 5, 6, 7 - the four refusals this type can decide WITHOUT any
    /// `git`/`FileManager` I/O of its own, given the facts already
    /// collected in `request`. `nil` means "nothing here refuses it,"
    /// never "this is safe to create" on its own - rows 1 and 4 are
    /// checked by the caller before this ever runs.
    ///
    /// **Stays pure** (P4a amendment section C.4): rows 6 and 7 both read
    /// pre-computed facts off `request` (`targetIsInsideSourceRepo`,
    /// `resolvedTargetPath`) rather than calling `CanonicalPathGuard`
    /// themselves - the caller (`createWorktreePane`) is the one place
    /// that resolves either, via `try?`, matching this type's own header
    /// comment: "every fact this type's validation needs is collected by
    /// the caller and handed in as plain values."
    static func validate(_ request: CreationRequest, homeDirectory: String) -> PlanRefusal? {
        if request.existingBranches.contains(request.branch) {
            return .branchAlreadyExists(branch: request.branch)
        }
        if request.targetPathExists, !request.targetPathIsEmptyDirectory {
            return .targetPathExistsAndNonEmpty(targetPath: request.targetPath)
        }
        switch request.targetIsInsideSourceRepo {
        case true:
            return .targetPathInsideSourceRepo(targetPath: request.targetPath)
        case nil:
            // Undecidable (`isContainedForRefusal` threw) - refuse, never
            // read as "not contained."
            return .targetPathUnresolvable(targetPath: request.targetPath)
        case false:
            break
        }
        // Row 7: the check runs on the RESOLVED TARGET itself, not its
        // parent - a resolution failure is itself the refusal (never
        // treated as "nothing to check here").
        guard let resolvedTargetPath = request.resolvedTargetPath else {
            return .pathGuardRefused(targetPath: request.targetPath)
        }
        if CanonicalPathGuard.isForbiddenTarget(resolvedTargetPath, homeDirectory: homeDirectory) {
            return .pathGuardRefused(targetPath: request.targetPath)
        }
        return nil
    }

    /// `NewWorktreeSheet`'s default, editable target path:
    /// `<repo>/../<repo-name>-worktrees/<branch>`, with any `/` in the
    /// branch name flattened so a branch like `feature/foo` never implies
    /// nested directories the user did not ask for.
    static func defaultTargetPath(repoPath: String, branch: String) -> String {
        let repoURL = URL(fileURLWithPath: repoPath)
        let repoName = repoURL.lastPathComponent
        let sanitizedBranch = branch.replacingOccurrences(of: "/", with: "-")
        return repoURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(repoName)-worktrees", isDirectory: true)
            .appendingPathComponent(sanitizedBranch, isDirectory: true)
            .path
    }

    // MARK: - Pure argv builders (subcommand + arguments only; the caller
    // prepends `-C <repoPath>` and the executable path)

    static func checkRefFormatArguments(branch: String) -> [String] {
        ["check-ref-format", "--branch", branch]
    }

    static func addArguments(newBranch branch: String, targetPath: String, baseRef: String) -> [String] {
        ["worktree", "add", "-b", branch, targetPath, baseRef]
    }

    // "Use existing branch" (dropping `-b`) has no call site anywhere in
    // this app (P4a review finding 12) - `NewWorktreeSheet` offers no such
    // action, and `.branchAlreadyExists` (row 3) is a plain refusal with
    // no "use it instead" affordance. Deleted rather than left dormant,
    // per this file's own copy-ledger discipline elsewhere in the repo:
    // unreferenced code with a plausible-looking signature is a trap for
    // the next person who assumes it is wired up. Revive it (and
    // `GitWorktreeService`/`GitWorktreeRunning`'s matching `add(...
    // existingBranch:)` overload) only alongside a real "Use existing
    // branch" UI action.

    static func removeArguments(targetPath: String, force: Bool) -> [String] {
        var arguments = ["worktree", "remove"]
        if force { arguments.append("-f") }
        arguments.append(targetPath)
        return arguments
    }

    static func pruneArguments() -> [String] {
        ["worktree", "prune"]
    }

    static func listPorcelainArguments() -> [String] {
        ["worktree", "list", "--porcelain"]
    }

    static func statusPorcelainArguments() -> [String] {
        ["status", "--porcelain"]
    }

    /// `git branch -d` ONLY, never `-D` - recovery matrix row 16: an
    /// optional branch delete after teardown must never force-delete an
    /// unmerged branch.
    static func branchDeleteArguments(branch: String) -> [String] {
        ["branch", "-d", branch]
    }
}
