import Foundation
import Testing
@testable import Flightdeck

/// **The composition being CORRECT and the composition being REACHED are
/// different claims, and only the second one is the failure this file
/// exists to prevent.**
///
/// `CLIExecutableLocatorTests` pins that `allCandidatePaths` returns the
/// static entries followed by the nvm expansion, and pins each half
/// independently. None of that stops a production closure from calling one
/// half directly and never reaching the composition, which is exactly the
/// state the tree was in at `df079db`: `nvmCandidatePaths` had zero
/// production callers, an nvm-only machine could not find Codex at all, and
/// every test in the suite was green.
///
/// So this scan asserts a property of the SOURCE TEXT rather than of any
/// value: nothing under `Flightdeck/` outside
/// `Terminal/CLIExecutableLocator.swift` names either half. Callers get the
/// whole list or they get a compile error.
///
/// **The trap this scan has to survive, and the reason assertion 3 exists.**
/// `GitExecutableLocator.defaultCandidatePaths()` is a DIFFERENT function
/// on a DIFFERENT type with three live production call sites. A scan for
/// the bare token `defaultCandidatePaths(` flags all three. So the pattern
/// is the QUALIFIED `CLIExecutableLocator.defaultCandidatePaths(` plus the
/// unqualified `nvmCandidatePaths(`, the latter being unique to this type,
/// and assertion 3 proves that precision here, in the suite that owns the
/// pattern, rather than letting a loose pattern surface as a baffling red
/// somewhere in `Worktree/`.
///
/// Resolves the tree at RUNTIME from `#filePath` rather than a baked-in
/// string literal, matching `StoreSourceScanTests`' own reasoning: under
/// `xcodebuild test`, `#filePath` is the real absolute source path on the
/// machine that compiled it, which is the checkout this scan needs to
/// audit.
@Suite("Candidate path composition scan")
struct CandidatePathCompositionScanTests {

    /// The two halves. Neither may be named outside the locator's own file.
    ///
    /// The first is deliberately QUALIFIED: unqualified `defaultCandidatePaths(`
    /// collides with `GitExecutableLocator`'s, per this suite's header. The
    /// second is deliberately UNQUALIFIED: `nvmCandidatePaths` exists only
    /// on this type, so requiring the qualifier would let a call written as
    /// `Self.nvmCandidatePaths(` or a bare `nvmCandidatePaths(` inside an
    /// extension slip past.
    private static let forbiddenTokens = [
        "CLIExecutableLocator.defaultCandidatePaths(",
        "nvmCandidatePaths(",
    ]

    /// The one file allowed to name them, relative to the repo root.
    private static let allowedPath = "Flightdeck/Terminal/CLIExecutableLocator.swift"

    /// The precision control: a different type's similarly-named function,
    /// which a loose pattern would flag.
    private static let gitLocatorToken = "GitExecutableLocator.defaultCandidatePaths("

    private struct ScannedFile {
        let relativePath: String
        /// Comment lines removed - see `scanSources()` for why.
        let code: String
    }

    /// Every `.swift` file under `Flightdeck/`, with comment lines stripped.
    ///
    /// Stripping matters: the profile's recorded lesson is that a bare
    /// token match "hit ordinary prose in doc comments twice on a branch
    /// that never touched those files". This file's own production
    /// counterpart is full of doc comments naming both halves by name, and
    /// a scan that flagged them would be unfixable without deleting the
    /// documentation that makes the rule legible.
    private func scanSources() throws -> [ScannedFile] {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent()  // FlightdeckTests/
            .deletingLastPathComponent()  // repo root
        let sourceRoot = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true)

        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: sourceRoot.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(sourceRoot.path) - the #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: sourceRoot, includingPropertiesForKeys: nil),
            "could not enumerate \(sourceRoot.path)"
        )

        var scanned: [ScannedFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let code = text
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    return !(trimmed.hasPrefix("//") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*"))
                }
                .joined(separator: "\n")
            let relative = url.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            scanned.append(ScannedFile(relativePath: relative, code: code))
        }
        return scanned
    }

    /// **Assertion 1 is the guard; assertions 2 and 3 are what stop it
    /// passing vacuously.**
    ///
    /// Production edit that makes assertion 1 fail: point either production
    /// closure back at `CLIExecutableLocator.defaultCandidatePaths(...)`
    /// instead of `allCandidatePaths(...)`, which is not hypothetical - it
    /// is the literal state this scan was written to end. Wiring only ONE
    /// of the two closures fails it too, naming the other file.
    ///
    /// Production edit that makes assertion 3 fail: loosen the pattern to
    /// the bare `defaultCandidatePaths(`, which flags three unrelated Git
    /// locator call sites.
    @Test func noProductionFileOutsideTheLocatorReachesForEitherHalfOfTheCandidateList() throws {
        let scanned = try scanSources()

        // Assertion 2, first because everything below is vacuous without
        // it: a walk that found nothing proves nothing, on every future run.
        try #require(!scanned.isEmpty, "the scan found no Swift files at all")
        #expect(scanned.count >= 30, "expected the whole Flightdeck/ tree, found only \(scanned.count) files")
        try #require(
            scanned.contains(where: { $0.relativePath == Self.allowedPath }),
            "premise: the one allowed file was actually reached by the walk, so 'nothing else names it' is a real exclusion"
        )

        // Assertion 1, the guard.
        let offenders = scanned
            .filter { $0.relativePath != Self.allowedPath }
            .filter { file in Self.forbiddenTokens.contains(where: { file.code.contains($0) }) }
            .map(\.relativePath)
            .sorted()
        #expect(offenders.isEmpty, "these files call a HALF of the candidate list instead of allCandidatePaths: \(offenders)")

        // Assertion 3, the precision control. The Git locator's three call
        // sites must be SEEN by the walk and NOT flagged by the pattern.
        // Both halves matter: "not flagged" is trivially true if the walk
        // never read them.
        let gitSiteFiles = scanned
            .filter { $0.code.contains(Self.gitLocatorToken) }
            .map(\.relativePath)
            .sorted()
        // Sorted, so the order is `Workspace` before `Worktree` (`s` sorts
        // before `t`), not the order they appear in the tree. Writing them
        // in tree order instead is a mistake this test caught in its own
        // first draft.
        #expect(gitSiteFiles == [
            "Flightdeck/Workspace/GitBranchProbe.swift",
            "Flightdeck/Workspace/PaneWorkspace.swift",
            "Flightdeck/Worktree/WorktreeReconciler.swift",
        ], "the Git locator's call sites moved; this control needs updating before it means anything again")
        #expect(Set(gitSiteFiles).isDisjoint(with: Set(offenders)), "the pattern is loose enough to flag GitExecutableLocator.defaultCandidatePaths()")

        // And the sharpest half of the control: `PaneWorkspace.swift`
        // contains BOTH a Git locator call site AND a legitimate
        // `allCandidatePaths` call. It is the single file that a pattern
        // erring in either direction gets wrong, so it is named rather
        // than left to the set arithmetic above.
        let paneWorkspace = try #require(
            scanned.first(where: { $0.relativePath == "Flightdeck/Workspace/PaneWorkspace.swift" }),
            "premise: PaneWorkspace.swift was scanned"
        )
        #expect(paneWorkspace.code.contains(Self.gitLocatorToken))
        #expect(paneWorkspace.code.contains("CLIExecutableLocator.allCandidatePaths("), "the workspace closure no longer composes the whole list")
        #expect(!Self.forbiddenTokens.contains(where: { paneWorkspace.code.contains($0) }))
    }
}
