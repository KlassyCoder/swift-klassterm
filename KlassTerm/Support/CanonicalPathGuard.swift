import Darwin
import Foundation

/// Component-wise, `realpath(3)`-canonicalized path containment and
/// deletion-safety checks - P4's Phase 2 prerequisite, built FIRST because
/// every destructive worktree operation (git worktree removal, DerivedData
/// deletion, LaunchServices unregistration) depends on it. P4 plan safety
/// property P2: "never deletes outside the worktree."
///
/// **Never `resolvingSymlinksInPath()`.** It does not reliably resolve
/// `/var` -> `/private/var` on this platform, which would make a
/// containment check against a path under `/var` silently wrong. `realpath`
/// resolves through the real filesystem instead.
///
/// `nonisolated enum`: pure, synchronous filesystem-metadata reads, callable
/// from anywhere (worktree creation validation, teardown,
/// `WorktreeReconciler`) without an actor hop.
nonisolated enum CanonicalPathGuard {
    enum CanonicalizationError: Error, Equatable, CustomStringConvertible {
        /// `realpath` failed with `ENOENT` - the path (or an intermediate
        /// component) does not exist.
        case doesNotExist(String)
        /// `realpath` failed for any other reason (a permissions error, a
        /// dangling symlink, `ELOOP`, ...). Carries the raw `errno` for
        /// diagnostics.
        case unresolvable(String, errno: Int32)

        var description: String {
            switch self {
            case .doesNotExist(let path):
                return "\(path) does not exist"
            case .unresolvable(let path, let code):
                return "\(path) could not be resolved (errno \(code))"
            }
        }
    }

    /// Resolves `path` to its canonical, symlink-free absolute form via
    /// `realpath(3)`, called with a `nil` result buffer so the C library
    /// allocates one of exactly the right size - `free`d in `defer`.
    static func canonical(_ path: String) throws -> String {
        guard let resolved = path.withCString({ cPath in realpath(cPath, nil) }) else {
            let code = errno
            if code == ENOENT {
                throw CanonicalizationError.doesNotExist(path)
            }
            throw CanonicalizationError.unresolvable(path, errno: code)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `true` when `candidate` IS `ancestor` or lies strictly inside it,
    /// compared COMPONENT-WISE after canonicalizing both - never a string
    /// prefix (`"/a/b".hasPrefix("/a/b")` would wrongly admit `/a/bc`) and
    /// never `resolvingSymlinksInPath()`. **Fails closed**: any
    /// canonicalization failure on either side (missing, unresolvable)
    /// returns `false`, never `true` - a containment check that cannot prove
    /// containment must refuse it, the same "fail closed" posture as
    /// `WorktreeTeardownCoordinator`'s own `realpath` re-check (safety
    /// property P2's second enforcement point).
    static func contains(_ ancestor: String, _ candidate: String) -> Bool {
        guard let canonicalAncestor = try? canonical(ancestor),
              let canonicalCandidate = try? canonical(candidate) else {
            return false
        }
        let ancestorComponents = URL(fileURLWithPath: canonicalAncestor).standardizedFileURL.pathComponents
        let candidateComponents = URL(fileURLWithPath: canonicalCandidate).standardizedFileURL.pathComponents
        guard candidateComponents.count >= ancestorComponents.count else { return false }
        return Array(candidateComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    /// **P4b-1, D-A: the DerivedData match predicate's ONLY admission rule.**
    /// `true` when `candidate` IS `ancestor` or lies strictly inside it,
    /// compared COMPONENT-WISE - never a string prefix - and, unlike
    /// `contains(_:_:)` above, doing **no filesystem I/O at all**: neither
    /// side is canonicalized here, resolved, or checked for existence.
    ///
    /// **A genuine match requires both sides to already be in canonical
    /// form when passed in - this function cannot verify that, cannot
    /// detect a symlink, and cannot tell you whether either side still
    /// exists.** That said, the two sides are guaranteed canonical (or not)
    /// by different means, and only one of the two guarantees actually
    /// holds - see the F7 correction below before relying on this.
    ///
    /// **The `ancestor` side (the worktree path) is canonical because
    /// worktree CREATION stores it canonical (design decision W6) - full
    /// stop, not because of anything `WorktreeTeardownCoordinator
    /// .runPrechecks` re-checks at teardown time.** Corrected 2026-09-08
    /// (F7, the P4b-1 review): an earlier version of this comment also
    /// credited `runPrechecks`'s `realpath(record.worktreePath) ==
    /// record.worktreePath` re-assertion as a SECOND, independent
    /// guarantor. That was wrong - `runPrechecks` SKIPS that assertion
    /// exactly when the worktree directory is already gone (it catches
    /// `.doesNotExist`, sets `directoryIsMissing`, and passes
    /// `record.worktreePath` through UNVERIFIED), and that skipped case is
    /// PRECISELY the resumed-teardown state (row 56) this function exists
    /// to serve. So the surviving guarantee is W6 alone, not two
    /// independent guarantees as originally claimed.
    ///
    /// **The `candidate` side (`WorkspacePath`, read verbatim from a
    /// DerivedData folder's `info.plist`) is used exactly as Xcode wrote
    /// it, never re-canonicalized, and carries NO guarantee of canonical
    /// form at all** - by the time a DerivedData sweep runs, the worktree
    /// directory that path names may already be gone (`git worktree
    /// remove` having already succeeded), and `canonical(_:)`/`contains(_:_:)`
    /// above would then fail CLOSED on a path that is nonetheless a
    /// genuine, exact match. **The behaviour this produces is correct even
    /// though the guarantee is one-sided**: if `WorkspacePath` ever were
    /// non-canonical, the component comparison simply fails to match
    /// (fail closed, per this function's own component-wise semantics),
    /// never matches incorrectly - so the absence of a candidate-side
    /// guarantee costs, at worst, a missed match, not an unsafe one. That
    /// existence requirement on BOTH sides is exactly what made the
    /// deleted first attempt at this feature fail closed after every
    /// ordinary teardown; see `DerivedDataSweeper.swift`'s own header
    /// comment for the fuller account.
    static func containsWithoutResolving(_ ancestor: String, _ candidate: String) -> Bool {
        let ancestorComponents = pathComponents(ancestor)
        let candidateComponents = pathComponents(candidate)
        guard candidateComponents.count >= ancestorComponents.count else { return false }
        return Array(candidateComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    // MARK: - resolveForCreation / isContainedForRefusal (P4a amendment section C)

    /// The result of resolving a path that may not exist YET (`realpath`
    /// only resolves paths that already exist) - `canonicalPath` is the
    /// `realpath`d existing prefix plus the literal missing tail;
    /// `existingAncestor` is the deepest directory that actually exists;
    /// `missingComponents` is everything beyond it, in original order.
    struct Resolution: Equatable {
        let canonicalPath: String
        let existingAncestor: String
        let missingComponents: [String]
    }

    enum ResolutionError: Error, Equatable {
        /// A GUI app's cwd is not the user's - `resolveForCreation` never
        /// resolves a relative path against it.
        case notAbsolute(String)
        /// A `..`/`.` component beyond the deepest EXISTING ancestor -
        /// `realpath` handles `..`/`.` completely for the existing prefix;
        /// popping one lexically beyond that is exactly the string
        /// arithmetic this guard exists to avoid.
        case traversalComponentBeyondExistingPath(String)
        /// The leaf itself is a symlink whose target does not exist -
        /// `realpath` calls that ENOENT (indistinguishable from "nothing
        /// here yet"), but `mkdir`/`git worktree add` do not: they follow
        /// it and write through to wherever it dangles.
        case danglingSymlinkAtTarget(String)
        /// A path component containing a NUL byte - `realpath`/the C
        /// string functions underneath it silently truncate at an embedded
        /// NUL, which would misinterpret the path rather than fail loudly.
        case emptyComponent(String)
        /// `realpath` failed on an existing ancestor for a reason other
        /// than ENOENT (a permissions error, `ELOOP`, ...).
        case unresolvable(String, errno: Int32)
    }

    /// Resolves `path` to its canonical form even when it (or an
    /// intermediate directory) does not exist yet - `canonical(_:)` alone
    /// cannot, since `realpath(3)` requires the whole path to exist.
    /// **Never resolves against the process cwd.** Algorithm (P4a amendment
    /// section C.2), exactly:
    /// 1. Refuse a non-absolute path.
    /// 2. Split on `/`, dropping empties (collapses `//`); refuse a
    ///    NUL-containing component.
    /// 3. Find the deepest existing ancestor by PROBING (`canonical(_:)`
    ///    on successively shorter prefixes), not string math. `/` always
    ///    succeeds, so this is bounded by the component count.
    /// 4. Refuse `..`/`.` anywhere in the components beyond that ancestor.
    /// 5. Refuse a dangling symlink AT the leaf (only reachable when
    ///    exactly one component is missing): `lstat` succeeding where
    ///    `canonical(_:)` already failed for the same path is only
    ///    possible for a symlink whose target does not exist.
    /// 6. `canonicalPath` = the resolved ancestor plus the literal missing
    ///    tail - every component either came from `realpath` or survived
    ///    step 4's traversal check.
    /// 7. When nothing is missing, `canonicalPath == try canonical(path)`
    ///    exactly (asserted by `resolveForCreationAgreesWithCanonicalWhenTheWholePathExists`).
    static func resolveForCreation(_ path: String) throws -> Resolution {
        guard path.hasPrefix("/") else {
            throw ResolutionError.notAbsolute(path)
        }

        let allComponents = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for component in allComponents where component.utf8.contains(0) {
            throw ResolutionError.emptyComponent(path)
        }

        var prefix = allComponents
        var removedCount = 0
        var resolvedAncestor: String?
        while resolvedAncestor == nil {
            let candidatePath = prefix.isEmpty ? "/" : "/" + prefix.joined(separator: "/")
            do {
                resolvedAncestor = try canonical(candidatePath)
            } catch CanonicalizationError.doesNotExist {
                if prefix.isEmpty {
                    // "/" always succeeds via a real `realpath` call; this
                    // is only a bound-of-last-resort so the loop provably
                    // terminates even if that assumption were ever
                    // violated.
                    resolvedAncestor = "/"
                } else {
                    prefix.removeLast()
                    removedCount += 1
                }
            } catch CanonicalizationError.unresolvable(let unresolvablePath, let code) {
                // F8: EACCES, ELOOP, ENAMETOOLONG, and anything else that
                // is NOT "this component does not exist" must never be
                // folded in with ENOENT. The old `if let resolved = try?
                // canonical(...)` treated every failure identically, so a
                // component `realpath` refused for a reason OTHER than
                // absence was silently popped into `missingComponents` and
                // re-embedded, literally, into `canonicalPath` - the
                // fail-OPEN direction for a predicate whose caller
                // (`isContainedForRefusal`) uses the answer to REFUSE
                // something.
                throw ResolutionError.unresolvable(unresolvablePath, errno: code)
            }
        }
        let existingAncestor = resolvedAncestor!
        let missingComponents = Array(allComponents.suffix(removedCount))

        for component in missingComponents where component == ".." || component == "." {
            throw ResolutionError.traversalComponentBeyondExistingPath(path)
        }

        if missingComponents.count == 1 {
            // Same `existingAncestor == "/"` special case `canonicalPath`
            // already applies below - without it this built `"//name"`,
            // which `lstat` does not reliably treat the same as `"/name"`.
            let leafPath = existingAncestor == "/" ? "/" + missingComponents[0] : existingAncestor + "/" + missingComponents[0]
            var statBuffer = stat()
            if lstat(leafPath, &statBuffer) == 0 {
                throw ResolutionError.danglingSymlinkAtTarget(path)
            }
        }

        let canonicalPath: String
        if missingComponents.isEmpty {
            canonicalPath = existingAncestor
        } else if existingAncestor == "/" {
            // Avoid a double slash when the resolved ancestor IS the root.
            canonicalPath = "/" + missingComponents.joined(separator: "/")
        } else {
            canonicalPath = existingAncestor + "/" + missingComponents.joined(separator: "/")
        }

        return Resolution(canonicalPath: canonicalPath, existingAncestor: existingAncestor, missingComponents: missingComponents)
    }

    /// Component-wise split on `/` (dropping empties, collapsing `//`),
    /// with a leading `"/"` element - matching `URL(fileURLWithPath:)
    /// .pathComponents`'s own convention (root counts as one component)
    /// WITHOUT ever calling `.standardizedFileURL`.
    ///
    /// **Why this exists rather than reusing `.standardizedFileURL`
    /// everywhere** (found running `aCreationRefusalRunsNoGitCommandAndLeavesNoRow`,
    /// W2, and the two `WorktreePlanContainmentRefusalTests` cases -
    /// discovered only by actually running them): `.standardizedFileURL`'s
    /// `/private`-stripping (documented above, on `isForbiddenTarget`) only
    /// fires CONSISTENTLY when BOTH sides of a comparison are guaranteed to
    /// exist on disk - `contains(_:_:)`'s own guarantee, since both inputs
    /// already went through `canonical(_:)`, which requires existence.
    /// `isContainedForRefusal`/`isForbiddenTarget` do NOT have that
    /// guarantee: a `resolveForCreation`-resolved candidate can have a
    /// LEAF that does not exist yet, so `.standardizedFileURL` strips
    /// `/private` off the (existing) ancestor while leaving it on the
    /// (non-existent-leaf) candidate - two paths naming the identical real
    /// directory now compare as DIFFERENT prefixes, and a target genuinely
    /// inside a repo silently reads as not-contained.
    private static func pathComponents(_ path: String) -> [String] {
        ["/"] + path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    /// The containment-as-REFUSAL predicate (P4a amendment section C.3) -
    /// unlike `contains(_:_:)` above, which fails CLOSED (returns `false`,
    /// "not contained") whenever either side cannot be canonicalized, this
    /// THROWS where it cannot decide, so a caller using the answer to
    /// REFUSE something never mistakes "could not tell" for "safe."
    /// `ancestor` resolves via plain `canonical(_:)` (it must already
    /// exist - a throw means the caller refuses); `candidate` resolves via
    /// `resolveForCreation(_:)`, since the candidate is typically a
    /// not-yet-created target.
    static func isContainedForRefusal(ancestor: String, candidate: String) throws -> Bool {
        let canonicalAncestor = try canonical(ancestor)
        let resolution = try resolveForCreation(candidate)
        let ancestorComponents = pathComponents(canonicalAncestor)
        let candidateComponents = pathComponents(resolution.canonicalPath)
        guard candidateComponents.count >= ancestorComponents.count else { return false }
        return Array(candidateComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    /// `true` when `canonicalPath` is a broadly-shared directory that must
    /// never be a deletion target - `/`, `/Users`, `/Volumes`, `/System`,
    /// `/Library`, the caller's home directory, and its
    /// `Documents`/`Desktop`/`Downloads`, plus a coarse backstop of any path
    /// with fewer than 3 path components. `canonicalPath` must ALREADY be
    /// canonicalized by the caller (via `canonical(_:)` above) - this
    /// performs no filesystem I/O of its own beyond canonicalizing
    /// `homeDirectory` itself (see below); it is otherwise a pure
    /// string/component check over an already-resolved path.
    ///
    /// **`homeDirectory` is run through the same `canonical(_:)` `realpath`
    /// path the candidate side already uses, not `.standardizedFileURL`.**
    /// A real bug lived here: `.standardizedFileURL`'s documented behaviour
    /// strips a `/private` prefix back off whenever the un-prefixed form
    /// also exists on disk - the opposite direction from `realpath`, which
    /// ADDS `/private` - so a `homeDirectory` that itself resolves through
    /// `/private` never compared equal to the `realpath`-canonicalized
    /// `canonicalPath`, and the guard silently failed to fire. Latent on a
    /// real machine (`/Users/<name>` never resolves through `/private`) but
    /// unacceptable in a guard whose entire job is refusing destructive
    /// targets. If `homeDirectory` cannot be canonicalized at all (it does
    /// not exist, or is otherwise unresolvable), this FAILS CLOSED: the
    /// un-canonicalized value is kept in the forbidden set too, rather than
    /// dropped, since this function returning `false` is what PERMITS a
    /// deletion.
    ///
    /// `WorktreePlan.validate`'s row 7 check is ONE of two production call
    /// sites, guarding the worktree creation target's RESOLVED PATH itself
    /// (P4a amendment section C.4 - moved from the target's PARENT: the
    /// parent version fail-opened on a missing parent, the ordinary case
    /// for a worktree's default `<repo>-worktrees/` directory, and
    /// false-refused a legitimate target directly under `~` or
    /// `~/Desktop`). **P4b-1 restores the second, original caller**:
    /// `DerivedDataSweeper.remove(_:root:homeDirectory:)` (P4 plan safety
    /// property P1: "the only `FileManager` delete in the slice")
    /// re-canonicalizes its candidate and calls this again, independently
    /// of `DerivedDataSweeper.freeze`'s own admission rule, immediately
    /// before ever deleting anything. `WorktreeTeardownCoordinator` still
    /// never deletes the worktree directory itself (D5), so it has no need
    /// to call this either way.
    ///
    /// **Renamed from `isForbiddenDeletionTarget`** (P4a amendment section
    /// C.4). At the time of that rename, P4b's DerivedData sweeping was
    /// deferred, so this function's only caller was creation validation,
    /// never a delete guard - a name saying "DeletionTarget" would have
    /// misled about what changing it affected. **That is no longer the
    /// state of the world (F6, the P4b-1 review): P4b-1 shipped and
    /// restored the second, original caller** (`DerivedDataSweeper
    /// .remove(_:root:homeDirectory:)`, documented above), so this
    /// function is back to guarding two production call sites, one
    /// creation-time and one delete-time, same as before the P4a-era
    /// deferral. The name stays `isForbiddenTarget` regardless - it never
    /// claimed to be delete-only, only stopped claiming to be
    /// deletion-specific - so there is nothing to rename back.
    static func isForbiddenTarget(_ canonicalPath: String, homeDirectory: String) -> Bool {
        let canonicalHome = (try? canonical(homeDirectory)) ?? homeDirectory
        var forbidden: Set<String> = [
            "/",
            "/Users",
            "/Volumes",
            "/System",
            "/Library",
        ]
        for home in Set([homeDirectory, canonicalHome]) {
            forbidden.insert(home)
            forbidden.insert(home + "/Documents")
            forbidden.insert(home + "/Desktop")
            forbidden.insert(home + "/Downloads")
        }
        if forbidden.contains(canonicalPath) { return true }
        // `pathComponents(_:)`, not `.standardizedFileURL`, for the same
        // reason `isContainedForRefusal` above uses it: under P4a's C.4
        // redesign, `canonicalPath` here can be a `resolveForCreation`
        // result whose LEAF does not exist yet, and `.standardizedFileURL`'s
        // `/private`-stripping only fires consistently for a path that
        // fully exists on disk.
        return pathComponents(canonicalPath).count < 3
    }
}
