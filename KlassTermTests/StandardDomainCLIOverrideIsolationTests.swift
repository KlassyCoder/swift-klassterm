import Foundation
import Testing
@testable import KlassTerm

/// Review round 2, row 20: no two tests that read, clear or restore a CLI
/// path override (`KlassTermClaudePath`, `KlassTermCodexPath`,
/// `KlassTermHermesPath`) in `UserDefaults.standard` may overlap. The
/// mechanism is `StandardDomainCLIOverrides.withCleared` (see its doc
/// comment for why it serializes across suites); these tests pin its
/// restore semantics, its main-actor synchronous shape, and that every
/// standard-domain touch of those keys goes through it.
///
/// The helper's own source lives in the test target, so the scans read it
/// relative to this file (`#filePath`), not through
/// `NewWorktreeTargetTests.strippedSource` (which reads the app target).
@MainActor
@Suite("Standard-domain CLI override isolation (review round 2, row 20)")
struct StandardDomainCLIOverrideIsolationTests {
    /// The files allowed to touch the standard domain for these keys: the
    /// helper and this file (whose self-test drives the helper).
    static let helperFile = "Support/StandardDomainCLIOverrides.swift"
    static let thisFile = "StandardDomainCLIOverrideIsolationTests.swift"

    static let keyMarkers = ["KlassTermClaudePath", "KlassTermCodexPath", "KlassTermHermesPath", "overrideDefaultsKey("]
    static let standardDomainMarkers = ["UserDefaults.standard", ".standard.set(", ".standard.removeObject(", ".standard.object(", ".standard.string(", "CFPreferencesSetAppValue", "CFPreferencesSetValue"]

    static let sentinel = "/klassterm-tests/row-20-sentinel"

    // MARK: - The helper's restore semantics

    /// Inside `withCleared` the key reads `nil`; after it, a prior value is
    /// back exactly, and a key that had no prior value is removed again even
    /// though the body wrote one. The outer `withCleared` keeps the host's
    /// real value safe while the inner one is exercised.
    ///
    /// Premise checks: the outer call left the key `nil`, and the sentinel
    /// write is readable before the inner call.
    ///
    /// Production edit that makes this fail (test-support edit; the helper
    /// is the mechanism under test): restore every key to `nil`
    /// unconditionally (the sentinel is gone afterwards); skip the clear
    /// (the inner body reads the sentinel); skip the restore (the body's
    /// write survives).
    @Test func withClearedClearsForTheBodyAndRestoresWhatWasThere() {
        StandardDomainCLIOverrides.withCleared([.hermes]) {
            let key = StandardDomainCLIOverrides.Key.hermes.rawValue
            #expect(UserDefaults.standard.object(forKey: key) == nil, "premise: the outer call cleared the key")

            // A prior value is restored.
            UserDefaults.standard.set(Self.sentinel, forKey: key)
            #expect(UserDefaults.standard.string(forKey: key) == Self.sentinel, "premise: the sentinel write is readable")
            StandardDomainCLIOverrides.withCleared([.hermes]) {
                #expect(UserDefaults.standard.object(forKey: key) == nil, "withCleared did not clear the key for its body")
            }
            #expect(UserDefaults.standard.string(forKey: key) == Self.sentinel, "withCleared did not restore the prior value")

            // No prior value: a write inside the body does not survive.
            UserDefaults.standard.removeObject(forKey: key)
            StandardDomainCLIOverrides.withCleared([.hermes]) {
                UserDefaults.standard.set(Self.sentinel, forKey: key)
            }
            #expect(UserDefaults.standard.object(forKey: key) == nil, "withCleared left a value the key did not have before")
        }
    }

    /// The guarded keys are exactly the three operator-facing spellings,
    /// which are also what the app reads (paired against
    /// `CLIExecutableLocator.overrideDefaultsKey(for:)`), so the helper
    /// cannot guard a key the app does not use or miss one it does.
    ///
    /// Production edit that makes this fail: rename one of the app's
    /// override keys (the helper would clear a dead key while tests touch
    /// the live one); drop a case from `Key`.
    @Test func theGuardedKeysAreTheAppsOverrideKeys() {
        #expect(StandardDomainCLIOverrides.Key.allCases.map(\.rawValue) == ["KlassTermClaudePath", "KlassTermCodexPath", "KlassTermHermesPath"])
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .claude) == StandardDomainCLIOverrides.Key.claude.rawValue)
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .codex) == StandardDomainCLIOverrides.Key.codex.rawValue)
        #expect(CLIExecutableLocator.overrideDefaultsKey(for: .hermes) == StandardDomainCLIOverrides.Key.hermes.rawValue)
    }

    // MARK: - The helper's shape (source scan)

    /// The helper is `@MainActor` and its body parameter is synchronous;
    /// that is what makes save, clear, body and restore one uninterruptible
    /// main-actor job. Rejects the `async` body and a `nonisolated`
    /// `withCleared` explicitly.
    ///
    /// Vacuity guard: the scanned file declares the helper.
    ///
    /// Production edit that makes this fail (test-support edit): drop
    /// `@MainActor` from the enum; make `body` `async` (a suspension inside
    /// the body would let another suite's test interleave); mark
    /// `withCleared` `nonisolated`.
    @Test func theHelperIsMainActorWithASynchronousBody() throws {
        let source = try Self.testSource(Self.helperFile)
        try #require(source.contains("enum StandardDomainCLIOverrides"), "scan premise: this is the helper's source")
        let squeezed = Self.squeezed(source)
        #expect(squeezed.contains("@MainActor enum StandardDomainCLIOverrides {"), "the helper is not main-actor isolated")
        #expect(squeezed.contains("static func withCleared(_ keys: [Key], _ body: () throws -> Void) rethrows {"), "withCleared's body is not a synchronous closure")
        #expect(!squeezed.contains("() async"), "withCleared takes an async body")
        #expect(!squeezed.contains("nonisolated static func withCleared"), "withCleared opted out of the main actor")
    }

    // MARK: - Every standard-domain touch goes through the helper (scan)

    /// No test file other than the helper and this file both mentions a
    /// guarded key (or `overrideDefaultsKey(`) and touches
    /// `UserDefaults.standard` (or a CFPreferences setter) in code. The five
    /// tests that must clear the host's value call `withCleared`: four in
    /// `PaneSupportTests`, one in `CLIExecutableLocatorTests`.
    ///
    /// Vacuity guards: the walk finds this file, `PaneSupportTests.swift`
    /// and `CLIExecutableLocatorTests.swift`; at least three files mention a
    /// key in code; the matcher self-test below proves the predicate both
    /// matches and rejects.
    ///
    /// Mutation that must turn this red: put back a per-test
    /// `let prior = UserDefaults.standard.object(forKey: hermesOverrideKey)`
    /// save/clear/restore in
    /// `CLIExecutableLocatorTests.aKlassTermHermesPathOverrideIsWhatAHermesResolveHonours`
    /// (the pre-row-20 shape) in place of `withCleared`.
    @Test func noTestTouchesTheOverrideKeysInTheStandardDomainOutsideTheHelper() throws {
        let files = try Self.testSourceFiles()
        try #require(files[Self.thisFile] != nil, "scan premise: the walk finds this file")
        let paneSupport = try #require(files["PaneSupportTests.swift"], "scan premise: the walk finds PaneSupportTests.swift")
        let locator = try #require(files["CLIExecutableLocatorTests.swift"], "scan premise: the walk finds CLIExecutableLocatorTests.swift")

        let mentioning = files.filter { _, source in Self.mentionsAKey(source) }
        try #require(mentioning.count >= 3, "scan premise: several test files mention an override key in code")

        let offenders = files
            .filter { path, _ in path != Self.helperFile && path != Self.thisFile }
            .filter { _, source in Self.isOffender(source) }
            .map { $0.key }
            .sorted()
        #expect(offenders.isEmpty, "these test files touch a CLI override key in UserDefaults.standard outside StandardDomainCLIOverrides.withCleared: \(offenders)")

        #expect(NewWorktreeTargetTests.occurrences(of: "StandardDomainCLIOverrides.withCleared(", in: paneSupport) == 4, "PaneSupportTests does not clear the host's value through withCleared in its four override tests")
        #expect(NewWorktreeTargetTests.occurrences(of: "StandardDomainCLIOverrides.withCleared(", in: locator) == 1, "CLIExecutableLocatorTests does not clear the host's Hermes value through withCleared")
    }

    /// The offender predicate against synthetic sources: a key and a
    /// standard-domain touch together match; either alone does not; a key
    /// named only in a comment does not count once comments are stripped;
    /// `overrideDefaultsKey(` counts as a key.
    ///
    /// Production edit that makes this fail: none; this pins the matcher
    /// (requiring only one of the two marker kinds, or reading comments,
    /// fails a case).
    ///
    /// **Green by design**: a characterisation row of the scanner.
    @Test func theOffenderMatcherNeedsAKeyAndAStandardDomainTouchInCode() {
        let both = "let k = \"KlassTermHermesPath\"\nUserDefaults.standard.removeObject(forKey: k)\n"
        let viaFunction = "let k = CLIExecutableLocator.overrideDefaultsKey(for: .codex)\nlet p = UserDefaults.standard.object(forKey: k)\n"
        let keyOnly = "defaults.set(\"/x\", forKey: \"KlassTermHermesPath\")\n"
        let standardOnly = "let d = UserDefaults.standard\nd.set(1, forKey: \"Other\")\n"
        let keyInComment = "// KlassTermHermesPath is cleared elsewhere\nlet d = UserDefaults.standard\n"

        #expect(Self.isOffender(LaunchWiringSourceScanTests.strippingComments(both)))
        #expect(Self.isOffender(LaunchWiringSourceScanTests.strippingComments(viaFunction)))
        #expect(!Self.isOffender(LaunchWiringSourceScanTests.strippingComments(keyOnly)), "a suite-only key use counted as a standard-domain touch")
        #expect(!Self.isOffender(LaunchWiringSourceScanTests.strippingComments(standardOnly)), "an unrelated standard-domain use counted as a key touch")
        #expect(!Self.isOffender(LaunchWiringSourceScanTests.strippingComments(keyInComment)), "a key named only in a comment counted")
    }

    // MARK: - Helpers

    static func mentionsAKey(_ source: String) -> Bool {
        keyMarkers.contains { source.contains($0) }
    }

    static func isOffender(_ source: String) -> Bool {
        mentionsAKey(source) && standardDomainMarkers.contains { source.contains($0) }
    }

    static func squeezed(_ source: String) -> String {
        source.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static var testsRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    }

    /// One comment-stripped file of the test target, by path relative to
    /// `KlassTermTests/`.
    static func testSource(_ relativePath: String) throws -> String {
        let raw = try String(contentsOf: testsRoot.appendingPathComponent(relativePath), encoding: .utf8)
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)
        try #require(!stripped.isEmpty, "scan premise: the scanned source file is empty")
        return stripped
    }

    /// Every `.swift` file under `KlassTermTests/`, comment-stripped, keyed
    /// by its path relative to that folder.
    static func testSourceFiles() throws -> [String: String] {
        let root = testsRoot.standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil), "scan premise: the test folder can be walked")
        var files: [String: String] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(rootPath) else { continue }
            let relative = String(path.dropFirst(rootPath.count))
            let raw = try String(contentsOf: url, encoding: .utf8)
            files[relative] = LaunchWiringSourceScanTests.strippingComments(raw)
        }
        return files
    }
}
