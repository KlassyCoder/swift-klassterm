import Foundation
import Testing
@testable import Flightdeck

/// P4a amendment section E.4: ONE whole-tree scan for every `removeItem(`/
/// `trashItem(`/`NSWorkspace.recycle` CALL (the shape, not the bare word)
/// anywhere under `Flightdeck/`, against a small, reviewable allowlist -
/// replacing `WorktreeSourceScanTests.swift` outright and the two vacuous
/// `StoreSourceScanTests` cases (`theTightenedMatchStillFindsARealRemoveItemCall`,
/// `theTightenedMatchIgnoresACommentNamingTheMethodWithoutCallingIt`, both of
/// which asserted `String.contains` against literals declared in their own
/// test bodies - they tested `Foundation`, never this codebase).
///
/// **Why one whole-tree scan, not one per directory.** A per-directory scan
/// (the shape `WorktreeSourceScanTests`/`StoreSourceScanTests` used) trips
/// nothing for a delete call added under `Support/`, `Workspace/`, or `UI/` -
/// none of which had their own scan - and every existing per-directory scan
/// goes stale independently as folders are added (`Attention/` did not exist
/// when the first one was written). A single derived expectation over the
/// WHOLE tree, with a small reviewable allowlist, cannot go stale silently
/// the way a missing per-directory scan can.
///
/// **Matches the call SHAPE, not the bare word.** `removeItem(`/`trashItem(`
/// with the opening paren - several files in this very tree narrate, in doc
/// comments, that a given type does NOT call `removeItem` (this file's own
/// header just did, twice), which a bare-word scan would misfire on.
@Suite("Flightdeck/ delete call-site scan")
struct DeleteCallSiteScanTests {
    /// **Two entries.** `HookConfigWriter.swift` removes this app's own
    /// `<stateDirectory>/hooks/` tree (one spawn attempt's config directory
    /// on close/supersede, and dead-process directories at launch) - never
    /// a worktree, never anything the user created.
    /// `Worktree/DerivedDataSweeper.swift` is P4b-1's addition, P4 plan
    /// safety property P1's original exception, restored (see that file's
    /// own header comment for the two independent bugs the deleted P4a-era
    /// first attempt had, both fixed here) - it removes a candidate
    /// DerivedData folder ONLY once its own triple guard (forbidden
    /// target, direct-child-of-root, unchanged `WorkspacePath`) passes.
    /// **The allowlist growing is the moment someone has to think** - this
    /// is a small, reviewable set precisely so that moment cannot pass
    /// unnoticed.
    static let allowlist: Set<String> = [
        "Attention/HookConfigWriter.swift",
        "Worktree/DerivedDataSweeper.swift",
    ]

    /// One `.swift` file under `Flightdeck/`, named by its path relative to
    /// `Flightdeck/` itself (e.g. `"Attention/HookConfigWriter.swift"`), so
    /// the allowlist above reads the same way regardless of where the repo
    /// is checked out.
    private struct ScannedFile {
        let relativePath: String
        let url: URL
        let containsADeleteCall: Bool
    }

    /// Walks `Flightdeck/` (resolved from `#filePath`, the same
    /// runtime-derived-from-the-real-checkout technique every sibling
    /// source scan in this suite uses) recursively, reading every `.swift`
    /// file's text ONCE. Every other test in this file re-derives its
    /// answer from THIS one walk's result - never a second, independent
    /// `FileManager` traversal - so "found the delete call sites" and
    /// "covered every folder" can never silently disagree about what was
    /// actually scanned.
    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/DeleteCallSiteScanTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let flightdeckDir = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: flightdeckDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(flightdeckDir.path) - #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: flightdeckDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(flightdeckDir.path)"
        )

        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(flightdeckDir.path.count + 1))
            let contents = try String(contentsOf: url, encoding: .utf8)
            let containsADeleteCall = contents.contains("removeItem(") || contents.contains("trashItem(") || contents.contains("NSWorkspace.recycle(")
            results.append(ScannedFile(relativePath: relativePath, url: url, containsADeleteCall: containsADeleteCall))
        }
        return results
    }

    // MARK: - Anti-vacuity (Rule 4 of the four failure shapes this task names)

    /// Fails loudly if the walk above ever silently found zero files, or
    /// stopped finding the one known, deliberate delete call site - either
    /// would make `everyDeleteCallSiteInTheAppIsOnTheAllowlist` below pass
    /// VACUOUSLY, proving nothing, on every future run.
    @Test func theScanFindsTheKnownDeleteCallSites() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")

        let deleteCallSites = files.filter(\.containsADeleteCall).map(\.relativePath)
        #expect(!deleteCallSites.isEmpty, "expected at least one real delete call site (HookConfigWriter.swift)")
        #expect(deleteCallSites.contains("Attention/HookConfigWriter.swift"))
    }

    /// Anti-stale-walk: proves the enumerator is genuinely descending into
    /// every top-level folder this plan's own file list names, not just
    /// `Flightdeck/`'s immediate children. Falsifying edit: swap the
    /// recursive `FileManager.enumerator` for a single, non-recursive
    /// `contentsOfDirectory` call - this test would go red the moment any
    /// SUBDIRECTORY's own delete call (or lack of one) stopped being
    /// visible to the scan at all.
    @Test func theScanCoversEveryFolderUnderFlightdeck() throws {
        let files = try scanFlightdeckDirectory()
        let topLevelFolders = Set(files.compactMap { file -> String? in
            let components = file.relativePath.split(separator: "/")
            guard components.count > 1 else { return nil }
            return String(components[0])
        })
        let expected: Set<String> = ["App", "Attention", "Session", "Store", "Support", "Terminal", "UI", "Workspace", "Worktree"]
        let missing = expected.subtracting(topLevelFolders)
        #expect(missing.isEmpty, "the scan never descended into: \(missing) - #filePath layout assumption, or the enumerator itself, is stale")
    }

    // MARK: - The actual property P1 guard

    /// **P4a plan safety property P1, generalised to the whole tree**:
    /// "Flightdeck never deletes a worktree directory itself," and more
    /// broadly, every delete call anywhere in the app is one of the small,
    /// named, reviewed set. Falsifying edit: add `try FileManager.default
    /// .removeItem(at: url)` to `GitWorktreeService.swift` (or ANY other
    /// file not already on the allowlist) - this test must go red naming
    /// that exact file, in BOTH directions (a real call site missing from
    /// the allowlist, or an allowlist entry with no real call site left, are
    /// both reported so a stale allowlist entry cannot hide silently
    /// either).
    ///
    /// Under P4a this ALSO strengthened what the old, `Worktree/`-only scan
    /// asserted: no file under `Flightdeck/Worktree/` could contain a
    /// delete call at all, which fell out simply from the allowlist having
    /// no `Worktree/` entry. **That is no longer true as of P4b-1** -
    /// `Worktree/DerivedDataSweeper.swift` is now on the allowlist, by
    /// design (P4 plan safety property P1's original, restored exception).
    /// What the allowlist actually enforces going forward: `Worktree/`
    /// contains AT MOST the one file that was always meant to delete
    /// anything, never a second, undesigned one.
    @Test func everyDeleteCallSiteInTheAppIsOnTheAllowlist() throws {
        let files = try scanFlightdeckDirectory()
        let found = Set(files.filter(\.containsADeleteCall).map(\.relativePath))

        let unexpectedCallSites = found.subtracting(Self.allowlist)
        let staleAllowlistEntries = Self.allowlist.subtracting(found)

        #expect(unexpectedCallSites.isEmpty, "delete call site(s) not on the allowlist: \(unexpectedCallSites)")
        #expect(staleAllowlistEntries.isEmpty, "allowlist entry with no real delete call left in it: \(staleAllowlistEntries)")
    }

    // MARK: - `noFileInStoreCallsRemoveItemOrTrashItem`, folded in as a filter (E.4)

    /// **Moved from `StoreSourceScanTests.swift`**, per E.4: "stays as a
    /// filter over the same walk result, not a second walk." Carries its
    /// own, narrower reason independently of the allowlist above: the
    /// legacy JSON import is copy-never-delete
    /// (`LegacyProjectRegistryFile` has no delete path at all, ever), and
    /// this enforces CLAUDE.md's "`HookConfigWriter` must never move under
    /// `Flightdeck/Store/`" - a narrower, independently-named rule the
    /// whole-tree scan does not exist to state on its own. **Corrected**
    /// (opus review, this doc comment previously claimed
    /// `everyDeleteCallSiteInTheAppIsOnTheAllowlist` would "stay green" if
    /// `HookConfigWriter.swift` moved under `Store/` - that is FALSE: the
    /// allowlist is keyed by path RELATIVE TO `Flightdeck/`
    /// (`"Attention/HookConfigWriter.swift"`), so a move to
    /// `Store/HookConfigWriter.swift` changes that relative path and
    /// reddens BOTH tests - `unexpectedCallSites` picks up the new path,
    /// `staleAllowlistEntries` picks up the old one. This test's actual,
    /// distinct value is naming the CLAUDE.md rule specifically: a reviewer
    /// staring at a failing `everyDeleteCallSiteInTheAppIsOnTheAllowlist`
    /// sees only "the allowlist changed," while a failing
    /// `noFileInStoreCallsRemoveItemOrTrashItem` says exactly what rule
    /// broke and why. Falsifying edit: move `HookConfigWriter.swift` into
    /// `Flightdeck/Store/` - both tests redden, this one naming the reason.
    @Test func noFileInStoreCallsRemoveItemOrTrashItem() throws {
        let files = try scanFlightdeckDirectory()
        let storeFiles = files.filter { $0.relativePath.hasPrefix("Store/") }
        try #require(!storeFiles.isEmpty, "scanned zero Store/ files - this guard would pass vacuously")

        // E.1's anti-vacuity `#require`, missing until this fix: this test's
        // whole point is that the predicate IGNORES `WorktreeStore.swift`'s
        // own doc comment naming `FileManager.removeItem` in prose without
        // ever calling it. Without asserting that sentence is still there,
        // deleting it entirely would leave this test passing just as
        // vacuously as before - there would be nothing left in the file for
        // the predicate to correctly ignore.
        let worktreeStoreFile = try #require(storeFiles.first { $0.relativePath == "Store/WorktreeStore.swift" }, "Store/WorktreeStore.swift not found by the scan - the doc-comment-insensitivity property this test names has nothing to check")
        let worktreeStoreText = try String(contentsOf: worktreeStoreFile.url, encoding: .utf8)
        try #require(worktreeStoreText.contains("FileManager.removeItem"), "Store/WorktreeStore.swift no longer mentions FileManager.removeItem in prose - deleting that doc comment must not silently retire the doc-comment-insensitivity property this test exists to check")

        let offenders = storeFiles.filter(\.containsADeleteCall).map(\.relativePath)
        #expect(offenders.isEmpty, "Flightdeck/Store/ contains a delete call in: \(offenders) - the legacy import must stay copy-never-delete, and HookConfigWriter must never move here")
    }
}
