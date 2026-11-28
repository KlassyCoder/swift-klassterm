import Foundation

/// Finds and removes the DerivedData folder(s) Xcode created for a
/// worktree - the ONLY `FileManager` delete this whole slice adds
/// (`DeleteCallSiteScanTests.allowlist`'s second entry).
///
/// **This is a REBUILD, not a restore, of the file deleted at the P4a
/// amendment (recoverable at commit `c1ec8c3`).** That version is KNOWN
/// BROKEN in two independent ways, both fixed here - see CLAUDE.md's
/// "Worktree lifecycle" section for the fuller writeup:
///
/// - **D-A.** The old `matches(root:worktreePath:)` admitted on
///   `CanonicalPathGuard.contains(worktreePath, workspacePath) ||
///   standardizedFileURL equality`. `contains` canonicalizes BOTH sides,
///   so it required the worktree directory to still exist - and by the
///   time a real teardown reached this step, `git worktree remove` had
///   already deleted it, so `contains` failed closed on every ordinary
///   run. The equality arm compared the worktree DIRECTORY against a
///   `WorkspacePath` Xcode records as the PROJECT FILE
///   (`.../Flightdeck.xcodeproj`), so it essentially never fired either.
///   Fixed here by `freeze(root:worktreePath:sizeBudget:)` admitting on
///   `CanonicalPathGuard.containsWithoutResolving(worktreePath,
///   workspacePath)` and NOTHING else - a predicate that does no
///   filesystem I/O and so cannot fail closed on a directory that is
///   already gone. See that function's own doc comment for the
///   precondition this depends on.
/// - **D-B.** The old code recomputed `matches` at execution time with no
///   record of what the confirmation dialog had shown, so a folder that
///   appeared between confirmation and execution was silently deleted (or,
///   worse, one the dialog counted could silently disappear from the
///   result with nobody told). Fixed here: `freeze(...)` is called ONCE,
///   at prompt time, producing a `DerivedDataMatchSet` that is carried
///   inside `WorktreeTeardownCoordinator.TeardownAuthorization` and
///   intersected against a FRESH `freeze(...)` at execution time - see
///   `WorktreeTeardownCoordinator.runSteps`'s own comment.
///
/// Flightdeck never deletes the WORKTREE directory itself (design decision
/// D5 - `git worktree remove` owns that); this is the one OTHER piece of
/// filesystem state a worktree leaves behind that nothing else will ever
/// clean up.
nonisolated enum DerivedDataSweeper {
    /// One DerivedData candidate whose `info.plist` admitted it into a
    /// `freeze(...)` result.
    struct Match: Equatable {
        let candidate: URL
        /// `candidate.path`, re-derived (realpath'd) at freeze time - the
        /// key `runSteps` intersects the frozen and re-derived sets by
        /// (row 52/53), never the raw, un-resolved `candidate` URL.
        let canonicalCandidatePath: String
        /// The exact string read from `info.plist`'s `WorkspacePath` key -
        /// kept for display/logging AND re-read (never trusted stale) by
        /// `remove(_:root:homeDirectory:)`'s own third guard (row 54).
        let workspacePath: String
        /// `.app`/`.appex` bundles under `candidate`, enumerated AT FREEZE
        /// TIME so `LaunchServicesUnregistrar` has real paths to pass to
        /// `lsregister -u` even if the candidate is later found gone by
        /// execution time (row 53 - the enumeration itself is harmless;
        /// only the delete is guarded).
        let bundlePaths: [URL]
    }

    /// The frozen result of one `freeze(root:worktreePath:sizeBudget:)`
    /// call - carried inside `WorktreeTeardownCoordinator
    /// .TeardownAuthorization` from prompt time to execution time (D-B).
    struct DerivedDataMatchSet: Equatable {
        let worktreePath: String
        let matches: [Match]
        /// Row 26: `false` when `root` itself could not be enumerated
        /// (absent, unreadable) - `matches` is then always empty, but a
        /// caller MUST NOT read that as "genuinely zero folders": the
        /// dialog must say "could not inspect," never "0 folders."
        let rootWasReadable: Bool
        /// Bytes actually walked before `sizeBudget` (file count and wall
        /// clock) was hit, summed across every match in `matches`.
        let totalSizeBytes: Int64
        /// `true` when the size walk stopped early because it hit
        /// `sizeBudget` - `totalSizeBytes` is then a LOWER bound, and any
        /// caller displaying it must say "at least," never a bare number
        /// (row 57).
        let totalSizeIsLowerBound: Bool
        let frozenAt: Date
    }

    /// File-count and wall-clock bound for the size walk - `directorySize`
    /// stops and reports `isLowerBound: true` on hitting either.
    struct SizeBudget: Equatable {
        let maxFileCount: Int
        let maxDuration: TimeInterval

        static let `default` = SizeBudget(maxFileCount: 200_000, maxDuration: 3.0)
    }

    enum RemovalError: Error, Equatable, CustomStringConvertible {
        case forbiddenTarget(String)
        case notADirectChildOfRoot(String)
        /// Row 54: the candidate's `info.plist` `WorkspacePath` no longer
        /// matches what it read at freeze time - refused rather than
        /// trusting a value that may have changed underneath a symlink
        /// swap or a re-run Xcode build between freeze and delete.
        case workspacePathChangedSinceFreeze(String)

        var description: String {
            switch self {
            case .forbiddenTarget(let path):
                return "refusing to delete \(path): it resolves to a forbidden deletion target"
            case .notADirectChildOfRoot(let path):
                return "refusing to delete \(path): it is not a direct child of the DerivedData root"
            case .workspacePathChangedSinceFreeze(let path):
                return "refusing to delete \(path): its info.plist WorkspacePath changed since this candidate was frozen"
            }
        }
    }

    static func derivedDataRoot(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory).appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
    }

    /// One non-recursive `contentsOfDirectory` - every direct child of
    /// `root` is a candidate DerivedData folder. `(candidates: [], rootWasReadable:
    /// false)`, never a throw, when `root` is absent or unreadable (row 26).
    private static func candidates(root: URL) -> (candidates: [URL], rootWasReadable: Bool) {
        do {
            let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            return (entries, true)
        } catch {
            return ([], false)
        }
    }

    /// Row 27: `nil` when `<candidate>/info.plist` is missing, unreadable,
    /// or has no `WorkspacePath` string - the candidate is skipped, never
    /// treated as a match by omission.
    static func workspacePath(of candidate: URL) -> String? {
        let infoPlistURL = candidate.appendingPathComponent("info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL) else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return nil }
        return plist["WorkspacePath"] as? String
    }

    /// `.app`/`.appex` bundles under `candidate`.
    static func bundlePaths(in candidate: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: candidate, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        var bundlePaths: [URL] = []
        for case let url as URL in enumerator {
            if url.pathExtension == "app" || url.pathExtension == "appex" {
                bundlePaths.append(url)
            }
        }
        return bundlePaths
    }

    /// Bounded, non-recursive-in-spirit-but-actually-recursive directory
    /// size walk - stops on hitting either half of `budget`, at which point
    /// the running total is a LOWER bound, never a precise figure (row 57).
    static func directorySize(at url: URL, budget: SizeBudget) -> (bytes: Int64, isLowerBound: Bool) {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return (0, false)
        }
        let start = Date()
        var total: Int64 = 0
        var fileCount = 0
        for case let fileURL as URL in enumerator {
            fileCount += 1
            if fileCount > budget.maxFileCount || Date().timeIntervalSince(start) > budget.maxDuration {
                return (total, true)
            }
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return (total, false)
    }

    /// **The slice's ONE admission rule (design decision D-A).** Admits a
    /// candidate ONLY on
    /// `CanonicalPathGuard.containsWithoutResolving(worktreePath,
    /// workspacePath)` - never `CanonicalPathGuard.contains` (which
    /// requires both sides to exist, and so fails closed once `git
    /// worktree remove` has already run) and never a separate exact-match
    /// fallback (containment already subsumes exact equality: row 28c).
    /// Row 28: a `WorkspacePath` that is merely a STRING PREFIX of
    /// `worktreePath` (e.g. `<worktreePath>-old`) is never a match, since
    /// `containsWithoutResolving` compares path COMPONENTS, not strings.
    ///
    /// Called TWICE per teardown, deliberately for different purposes: once
    /// at prompt time (`PaneWorkspace.buildTeardownPrompt`, `computeSizes:
    /// true` - the dialog names a byte total) and once inside
    /// `WorktreeTeardownCoordinator.runSteps` to recompute the set right
    /// before deleting anything (`computeSizes: false` - nothing at that
    /// point displays a size, so skipping the walk avoids a second,
    /// pointless full-tree enumeration during the actual delete). See this
    /// type's own header comment (design decision D-B) for why a caller
    /// must never treat either call's result as equally authoritative on
    /// its own without first intersecting it against whichever one was
    /// frozen and shown to the user.
    static func freeze(root: URL, worktreePath: String, sizeBudget: SizeBudget = .default, computeSizes: Bool = true) -> DerivedDataMatchSet {
        let (candidateURLs, rootWasReadable) = candidates(root: root)
        var matches: [Match] = []
        var totalSizeBytes: Int64 = 0
        var totalSizeIsLowerBound = false
        for candidate in candidateURLs {
            guard let workspacePath = workspacePath(of: candidate) else { continue }
            guard CanonicalPathGuard.containsWithoutResolving(worktreePath, workspacePath) else { continue }
            let canonicalCandidatePath = (try? CanonicalPathGuard.canonical(candidate.path)) ?? candidate.path
            let bundlePaths = bundlePaths(in: candidate)
            matches.append(Match(candidate: candidate, canonicalCandidatePath: canonicalCandidatePath, workspacePath: workspacePath, bundlePaths: bundlePaths))

            guard computeSizes else { continue }
            let (bytes, isLowerBound) = directorySize(at: candidate, budget: sizeBudget)
            totalSizeBytes += bytes
            totalSizeIsLowerBound = totalSizeIsLowerBound || isLowerBound
        }
        return DerivedDataMatchSet(
            worktreePath: worktreePath,
            matches: matches,
            rootWasReadable: rootWasReadable,
            totalSizeBytes: totalSizeBytes,
            totalSizeIsLowerBound: totalSizeIsLowerBound,
            frozenAt: Date()
        )
    }

    /// The slice's ONE `removeItem` call. TRIPLE-guarded, independently of
    /// `freeze`'s own admission rule above:
    /// 1. `candidate` re-canonicalized and refused by `CanonicalPathGuard
    ///    .isForbiddenTarget` - never a symlink escape to a forbidden
    ///    shared directory.
    /// 2. Refused unless it re-canonicalizes to a DIRECT CHILD of `root`'s
    ///    own canonical form - never a nested path several levels down.
    /// 3. **(P4b-1, row 54)** `candidate`'s `info.plist` is RE-READ, and
    ///    refused if its `WorkspacePath` no longer equals `match
    ///    .workspacePath` - the frozen value is never trusted stale.
    ///
    /// `root`/`homeDirectory` are parameters RE-DERIVED by the caller at
    /// the call site, never cached from the freeze - and the path handed to
    /// `removeItem` is the FRESHLY realpath'd candidate computed inside
    /// this function, never `match.canonicalCandidatePath` (itself already
    /// realpath'd at freeze time, but re-derived here anyway so a symlink
    /// swapped in between freeze and delete cannot redirect the delete).
    static func remove(_ match: Match, root: URL, homeDirectory: String) throws {
        let canonicalCandidate = try CanonicalPathGuard.canonical(match.candidate.path)
        guard !CanonicalPathGuard.isForbiddenTarget(canonicalCandidate, homeDirectory: homeDirectory) else {
            throw RemovalError.forbiddenTarget(canonicalCandidate)
        }
        let canonicalRoot = try CanonicalPathGuard.canonical(root.path)
        let candidateComponents = URL(fileURLWithPath: canonicalCandidate).standardizedFileURL.pathComponents
        let rootComponents = URL(fileURLWithPath: canonicalRoot).standardizedFileURL.pathComponents
        guard candidateComponents.count == rootComponents.count + 1,
              Array(candidateComponents.prefix(rootComponents.count)) == rootComponents else {
            throw RemovalError.notADirectChildOfRoot(canonicalCandidate)
        }
        let currentWorkspacePath = workspacePath(of: URL(fileURLWithPath: canonicalCandidate))
        guard currentWorkspacePath == match.workspacePath else {
            throw RemovalError.workspacePathChangedSinceFreeze(canonicalCandidate)
        }
        try FileManager.default.removeItem(atPath: canonicalCandidate)
    }
}
