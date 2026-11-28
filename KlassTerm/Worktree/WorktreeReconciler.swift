import Foundation
import os

/// Resolves every worktree row not already `.removed` against reality at
/// launch (`PaneWorkspace.bootstrap()`, after `worktrees.load()`) - **never
/// deletes a directory**. `git worktree list --porcelain` is this type's
/// single source of truth for "does git still know about this worktree,"
/// cached per `repoPath` for the one launch-time pass since several rows
/// commonly share one repository.
struct WorktreeReconciler {
    /// One `git worktree list --porcelain` entry - `worktree <path>` plus
    /// its `branch refs/heads/<name>` line (`nil` for a detached HEAD).
    struct PorcelainEntry: Equatable {
        let worktreePath: String
        let branch: String?
    }

    /// **P-1 (2026-09-20 Flaky Suite Repair).** The three-way value
    /// `porcelainEntries` returns in place of the old `([PorcelainEntry]?,
    /// String)` tuple, so an inconclusive `git` (`.timedOut`/`.couldNotRun`)
    /// stops being indistinguishable from a `git` that ran and refused
    /// (`.failed`). Only `.gitSaidNo` may move a row to a terminal state
    /// (`handleUnreachableRepo`); `.inconclusive` leaves the row exactly as
    /// it was, logging why.
    enum RepoListing: Equatable {
        case listed([PorcelainEntry])
        /// `git` ran and refused. The trimmed stderr.
        case gitSaidNo(String)
        /// `git` never answered. The reason, for the log and for the row's
        /// message if one is ever written.
        case inconclusive(String)
    }

    /// Purge threshold for `.removed` rows - cosmetic housekeeping only;
    /// nothing keys on a `.removed` row's continued existence.
    private static let removedRowRetention: TimeInterval = 30 * 24 * 60 * 60

    let worktrees: WorktreeRegistry
    let gitPath: () -> String?
    /// The `GitWorktreeService` injection seam - `nil` at every existing
    /// call site defaults to the real `LiveGitWorktreeService()`; a test
    /// hands in `ScriptedGitWorktreeService` instead. See
    /// `GitWorktreeRunning`'s own doc comment.
    let gitService: any GitWorktreeRunning
    /// Resumes an interrupted `.tearingDown` row (row 25) -
    /// `WorktreeTeardownCoordinator.resume(...)`, which needs the live/
    /// persisted pane-folder overlap check (P6) only `PaneWorkspace` can
    /// answer; supplied by the caller (`PaneWorkspace.retryTeardown`)
    /// rather than this type reaching into `PaneWorkspace` itself.
    let resumeTeardown: (WorktreeID) async -> Void

    init(
        worktrees: WorktreeRegistry,
        gitPath: @escaping () -> String? = {
            GitExecutableLocator(defaults: .standard, candidatePaths: GitExecutableLocator.defaultCandidatePaths()).resolve()
        },
        gitService: (any GitWorktreeRunning)? = nil,
        resumeTeardown: @escaping (WorktreeID) async -> Void
    ) {
        self.worktrees = worktrees
        self.gitPath = gitPath
        self.gitService = gitService ?? LiveGitWorktreeService()
        self.resumeTeardown = resumeTeardown
    }

    // MARK: - Pure: porcelain parsing

    /// `git worktree list --porcelain` emits one blank-line-separated block
    /// per worktree: `worktree <path>`, `HEAD <sha>`, then either `branch
    /// refs/heads/<name>` or the bare word `detached`. Only the two lines
    /// this type needs are read; everything else in a block is ignored.
    static func parsePorcelain(_ output: String) -> [PorcelainEntry] {
        var entries: [PorcelainEntry] = []
        var currentPath: String?
        var currentBranch: String?

        func flush() {
            if let currentPath {
                entries.append(PorcelainEntry(worktreePath: currentPath, branch: currentBranch))
            }
            currentPath = nil
            currentBranch = nil
        }

        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                flush()
                continue
            }
            if line.hasPrefix("worktree ") {
                flush()
                currentPath = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                currentBranch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            }
        }
        flush()
        return entries
    }

    // MARK: - Impure: the launch-time pass

    func reconcileAtLaunch() async {
        guard let gitPath = gitPath() else {
            Log.worktree.notice("WorktreeReconciler: no git executable found; skipping reconciliation")
            return
        }

        var porcelainCache: [String: [PorcelainEntry]] = [:]
        for record in worktrees.records where record.state != .removed {
            switch record.state {
            case .creating, .unknown:
                await resolveUnresolved(record, gitPath: gitPath, cache: &porcelainCache)
            case .tearingDown:
                await resumeTeardown(record.id)
            case .active:
                await reconcileActivePath(record, gitPath: gitPath, cache: &porcelainCache)
            case .failedCreate, .abandoned:
                // Terminal, user-actionable-only states ("Check Now"/
                // "Forget Record" in the Worktrees sheet) - never
                // auto-resolved.
                break
            case .removed:
                break // unreachable, filtered above
            }
        }

        purgeOldRemovedRows()
    }

    /// Rows 10, 14: `.creating` (interrupted before the row ever learned
    /// whether `git worktree add` finished) or `.unknown` resolve to:
    /// registered in `git worktree list` under the exact stored path ->
    /// `.active`; registered under a DIFFERENT path but the same branch ->
    /// path repaired and `.active` (review finding 5); not registered and
    /// the directory absent -> `.failedCreate`; directory present but not
    /// registered -> `.unknown` (unchanged), NEVER auto-deleted.
    private func resolveUnresolved(_ record: WorktreeRecord, gitPath: String, cache: inout [String: [PorcelainEntry]]) async {
        let entries: [PorcelainEntry]
        switch await porcelainEntries(for: record.repoPath, gitPath: gitPath, cache: &cache) {
        case .listed(let listed):
            entries = listed
        case .gitSaidNo(let reason):
            await handleUnreachableRepo(record, reason: reason)
            return
        case .inconclusive(let reason):
            logInconclusive(record, reason: reason)
            return
        }
        if entries.contains(where: { $0.worktreePath == record.worktreePath }) {
            worktrees.updateState(worktreeID: record.id, state: .active)
            return
        }
        // Review finding 5 (F7's dead end): the stored path can itself be
        // NON-canonical - `PaneWorkspace.createWorktreePane`'s own
        // path-repair `updatePath` call can fail to persist, leaving the
        // row `.unknown` with the pre-canonicalization path recorded
        // forever, while git DOES know about the worktree under its
        // canonical path. Without this branch "Check Now" cannot repair
        // that row at all: `entries.contains` above matches by exact
        // string on a path git will never emit again. Same repair
        // `reconcileActivePath` already performs below, on an EXACT
        // `(repoPath, branch)` match only - never a further guess.
        if let moved = entries.first(where: { $0.branch == record.branch }) {
            worktrees.updatePath(worktreeID: record.id, to: moved.worktreePath)
            worktrees.updateState(worktreeID: record.id, state: .active)
            return
        }
        do {
            _ = try CanonicalPathGuard.canonical(record.worktreePath)
            worktrees.updateState(worktreeID: record.id, state: .unknown)
        } catch CanonicalPathGuard.CanonicalizationError.doesNotExist {
            worktrees.updateState(worktreeID: record.id, state: .failedCreate, teardownError: "the worktree directory is missing and git no longer lists it")
        } catch {
            worktrees.updateState(worktreeID: record.id, state: .unknown)
        }
    }

    /// Row 14: a currently `.active` worktree whose stored path git no
    /// longer lists AS-IS - updates `worktreePath` only on an EXACT
    /// `(repoPath, branch)` match (the worktree was moved, not deleted);
    /// otherwise `.unknown`, never guessed at further.
    private func reconcileActivePath(_ record: WorktreeRecord, gitPath: String, cache: inout [String: [PorcelainEntry]]) async {
        let entries: [PorcelainEntry]
        switch await porcelainEntries(for: record.repoPath, gitPath: gitPath, cache: &cache) {
        case .listed(let listed):
            entries = listed
        case .gitSaidNo(let reason):
            await handleUnreachableRepo(record, reason: reason)
            return
        case .inconclusive(let reason):
            logInconclusive(record, reason: reason)
            return
        }
        if entries.contains(where: { $0.worktreePath == record.worktreePath }) {
            return
        }
        if let moved = entries.first(where: { $0.branch == record.branch }) {
            worktrees.updatePath(worktreeID: record.id, to: moved.worktreePath)
        } else {
            worktrees.updateState(worktreeID: record.id, state: .unknown)
        }
    }

    /// Row 19: `git -C <repoPath>` RAN AND REFUSED (parent repo moved or
    /// deleted) - falls back to `<worktreePath>/.git`'s `gitdir:` line; if
    /// that ALSO cannot be resolved, marks `.abandoned` with the exact path
    /// to remove by hand. **Deletes nothing either way.**
    ///
    /// Only reached from `RepoListing.gitSaidNo` - a CONCLUSIVE refusal.
    /// `RepoListing.inconclusive` (a timeout, or a `git` that never
    /// produced an exit status) never reaches here; see `resolveUnresolved`/
    /// `reconcileActivePath`'s own call sites and `logInconclusive` below.
    ///
    /// `reason` is the trimmed stderr `git` produced, appended to the
    /// persisted message so a red naming `.abandoned` also names its own
    /// cause.
    private func handleUnreachableRepo(_ record: WorktreeRecord, reason: String) async {
        Log.worktree.notice("WorktreeReconciler: git worktree list --porcelain refused for \(record.repoPath, privacy: .public): \(reason, privacy: .public)")
        if let gitCommonDir = Self.readGitCommonDirLine(worktreePath: record.worktreePath),
           FileManager.default.fileExists(atPath: gitCommonDir) {
            // The worktree's own `.git` file still resolves to a real
            // common dir - the repo is reachable through the worktree
            // itself even though `-C repoPath` failed; leave the row as-is
            // for the next reconciliation pass rather than guessing at a
            // new `repoPath` here.
            return
        }
        worktrees.updateState(
            worktreeID: record.id,
            state: .abandoned,
            teardownError: "the parent repository at \(record.repoPath) is unreachable; remove \(record.worktreePath) by hand (\(reason))"
        )
    }

    /// **P-1: the other half of the split.** `RepoListing.inconclusive` -
    /// `git` never produced an exit status - leaves the row EXACTLY as it
    /// was; nothing here writes to `worktrees`. `.notice`, matching
    /// `handleUnreachableRepo`'s own log level, naming both the row and why
    /// nothing changed, so the next launch's retry has something to read
    /// against.
    private func logInconclusive(_ record: WorktreeRecord, reason: String) {
        Log.worktree.notice("WorktreeReconciler: git worktree list --porcelain was inconclusive for \(record.repoPath, privacy: .public); leaving \(record.worktreePath, privacy: .public) (state \(String(describing: record.state), privacy: .public)) untouched: \(reason, privacy: .public)")
    }

    /// `<worktreePath>/.git` for a worktree is a FILE (not a directory)
    /// containing a single `gitdir: <path>` line pointing at
    /// `<mainRepo>/.git/worktrees/<name>`.
    static func readGitCommonDirLine(worktreePath: String) -> String? {
        let gitFileURL = URL(fileURLWithPath: worktreePath).appendingPathComponent(".git")
        guard let contents = try? String(contentsOf: gitFileURL, encoding: .utf8) else { return nil }
        guard let line = contents.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        return String(line.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespaces)
    }

    /// **P-1 (2026-09-20 Flaky Suite Repair).** The three-way split that
    /// replaces the old `([PorcelainEntry]?, String)` tuple: only a `git`
    /// that ran and refused (`.failed`) may become `.gitSaidNo`, which is
    /// the only case `resolveUnresolved`/`reconcileActivePath` are allowed
    /// to move a row to a terminal state on. `.timedOut` and `.couldNotRun`
    /// both become `.inconclusive` - a `git` that never produced an exit
    /// status is not a `git` that said no, and must leave the row alone.
    private func porcelainEntries(for repoPath: String, gitPath: String, cache: inout [String: [PorcelainEntry]]) async -> RepoListing {
        if let cached = cache[repoPath] { return .listed(cached) }
        switch await gitService.listPorcelain(gitPath: gitPath, folderPath: repoPath) {
        case .success(let output):
            let entries = Self.parsePorcelain(output)
            cache[repoPath] = entries
            return .listed(entries)
        case .failed(let message):
            return .gitSaidNo(message)
        case .timedOut:
            return .inconclusive("git worktree list --porcelain timed out before producing a result")
        case .couldNotRun(let message):
            return .inconclusive("git worktree list --porcelain could not be run: \(message)")
        }
    }

    /// Cosmetic housekeeping (matrix: "purge `.removed` rows older than 30
    /// days") - never load-bearing, since nothing keys on a `.removed`
    /// row's continued presence.
    private func purgeOldRemovedRows() {
        let cutoff = Date().addingTimeInterval(-Self.removedRowRetention)
        for record in worktrees.records where record.state == .removed {
            if let removedAt = record.removedAt, removedAt < cutoff {
                worktrees.deleteRow(worktreeID: record.id)
            }
        }
    }
}
