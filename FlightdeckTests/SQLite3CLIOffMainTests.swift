import Foundation
import Testing
@testable import Flightdeck

/// **2026-09-20 Flaky Suite Repair, T-6: the guard that keeps a `sqlite3`
/// spawn off the main thread.**
///
/// T-6 moved the blocking `sqlite3` work in `PaneCLIColumnMigrationTests`
/// and `PaneCLIPreservationTests` onto a GCD worker (`Support/SQLite3CLI
/// .swift`). The failure it addresses - a main-actor timing test elsewhere
/// in the parallel suite starved while those bodies held the main thread
/// - shows up at roughly 1 run in 6, so a clean run afterwards proves very
/// little. This file turns "the rate went down" into a structural claim,
/// in two halves that cover each other's gaps:
///
/// 1. **At runtime, every spawn measures where it blocked.**
///    `SQLite3CLI.Run.spawnedOnMainThread` is read on the thread that ran
///    `waitUntilExit()`, and `SQLite3CLI.run` expects it false on every
///    call. The two tests below prove the flag is a measurement: `false`
///    when called from the main actor through `run`, `true` when the
///    blocking core is run on the main thread directly. A flag that could
///    only ever read `false` would pass the first and fail the second.
///
/// 2. **In source, nothing can route around the helper.** A whole-tree
///    walk of `FlightdeckTests/` finds every file that names the `sqlite3`
///    executable in a string literal, and asserts that set EXACTLY equals
///    the helper plus a frozen list of pre-existing suites. The two suites
///    T-6 moved are not on the list, contain no blocking process primitive
///    at all, and do call `SQLite3CLI.run(`. So a new private spawn helper
///    in either of them - the shape both files had before T-6 - reddens
///    here, and so does a new file that spawns `sqlite3` its own way.
///
/// **What this does not reach, stated so it is not mistaken for more.**
/// The runtime half guards `SQLite3CLI.run`; deleting its `#expect` and
/// inlining the queue hop in the same edit defeats it, and only the first
/// test here would then catch the inline hop. The frozen list is a list of
/// suites that DO still spawn `sqlite3` on the main thread today - they
/// predate Slice A, exist on `main`, and are outside T-6's scope - so the
/// guard makes the cause impossible to reintroduce in the moved suites or
/// in any new file, not absent from the whole suite. Converting one of
/// them is a one-line change per call site onto `SQLite3CLI.run`, after
/// which its entry must come off the list (the equality is exact, so the
/// list can only shrink by an edit that someone reads).
///
/// Same whole-tree walk and comment-stripping technique as
/// `PaneCLIWriteScanTests` (`#filePath` resolved back to the real checkout,
/// reusing `LaunchWiringSourceScanTests.strippingComments`, which keeps
/// string literals intact).
@Suite("sqlite3 spawns stay off the main thread (T-6)")
struct SQLite3CLIOffMainTests {

    // MARK: - Runtime half

    private static func isMainThread() -> Bool {
        Thread.isMainThread
    }

    private func makeTempDatabasePath() throws -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-sqlite3-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.appendingPathComponent("probe.sqlite").path
    }

    /// **The property itself.** Called from a main-actor test body - the
    /// exact context the two moved suites call it from - the spawn still
    /// runs the real binary and returns its real output, and the thread
    /// that blocked on it was not the main thread.
    ///
    /// Expected `2` is SQLite's own arithmetic, not a value read back from
    /// the helper.
    ///
    /// Test-harness edit that makes this fail: in `SQLite3CLI.run`, replace
    /// the `queue.async { ... }` hop with a direct
    /// `continuation.resume(with: Result { try runBlockingOnCurrentThread(dbPath, sql) })`.
    /// The caller is on the main actor, so the spawn then blocks the main
    /// thread: `spawnedOnMainThread` reads `true`, and both this test's
    /// assertion and the helper's own `#expect` red.
    @MainActor
    @Test func aSpawnCalledFromTheMainActorBlocksAWorkerThreadNotTheMainThread() async throws {
        try #require(Self.isMainThread(), "premise: this body runs on the main thread, so a false flag below means the helper moved the spawn and not that the caller was elsewhere")
        let dbPath = try makeTempDatabasePath()

        let run = try await SQLite3CLI.run(dbPath, "SELECT 1 + 1;")

        #expect(run.status == 0, "the real sqlite3 did not run cleanly: \(run.stderr)")
        #expect(run.stdout == "2", "the helper did not return the real binary's output")
        #expect(!run.spawnedOnMainThread, "a sqlite3 spawn called from the main actor blocked the main thread")
    }

    /// **Positive control for the flag.** The blocking core, run directly
    /// on the main thread, must report that it did. Without this, the test
    /// above and every per-call `#expect` in `SQLite3CLI.run` would pass
    /// against a `Run` whose flag was hard-coded `false`.
    ///
    /// This is the one deliberate main-thread `sqlite3` spawn in the suite:
    /// a single sub-10 ms spawn, against the seventy T-6 removed.
    ///
    /// Test-harness edit that makes this fail: in
    /// `SQLite3CLI.runBlockingOnCurrentThread`, construct the `Run` with
    /// `spawnedOnMainThread: false` instead of the measured value.
    @MainActor
    @Test func theFlagReadsTrueWhenTheBlockingCoreRunsOnTheMainThread() throws {
        try #require(Self.isMainThread(), "premise: this body runs on the main thread")
        let dbPath = try makeTempDatabasePath()

        let run = try SQLite3CLI.runBlockingOnCurrentThread(dbPath, "SELECT 1 + 1;")

        #expect(run.stdout == "2", "premise: the control really spawned the binary, so the flag below was measured on a real spawn")
        #expect(run.spawnedOnMainThread, "the flag read false for a spawn that blocked the main thread; it is not a measurement")
    }

    // MARK: - Source half: the walk

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    /// This file's own path relative to `FlightdeckTests/`. It is excluded
    /// from the hit sets because its matcher self-tests necessarily spell
    /// the patterns they test; it is still required to have been READ.
    private static let thisFileRelativePath = "SQLite3CLIOffMainTests.swift"
    private static let helperRelativePath = "Support/SQLite3CLI.swift"
    private static let movedSuites = [
        "PaneCLIColumnMigrationTests.swift",
        "PaneCLIPreservationTests.swift",
    ]

    /// Suites that spawn `sqlite3` synchronously on the main thread TODAY.
    /// Recorded, not endorsed: every one predates Slice A and exists on
    /// `main`, where the starvation this guards against was never
    /// observed, and converting them is outside T-6's scope. The equality
    /// below is exact, so a converted suite must come off this list and a
    /// new one cannot join it silently.
    private static let preExistingMainThreadSpawners: Set<String> = [
        "FlightdeckDatabaseTests.swift",
        "FlightdeckSchemaTests.swift",
        "PaneWorkspaceWorktreeWiringTests.swift",
        "WindowStoreTests.swift",
        "WorktreeStoreTests.swift",
    ]

    private func scanTestsDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/SQLite3CLIOffMainTests.swift
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: testsDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "FlightdeckTests/ not found at \(testsDir.path) - the #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: testsDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(testsDir.path)"
        )

        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(testsDir.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: - Matchers

    /// 1-based line numbers of every line in comment-free source holding a
    /// string literal that names the `sqlite3` executable: a literal whose
    /// whole content is `sqlite3` (an argv element behind `/usr/bin/env`)
    /// or ends in `/sqlite3` (an absolute or relative path).
    ///
    /// The literal must END at `sqlite3`, which keeps `"libsqlite3"`,
    /// `"sqlite3 is missing"` and every SQL string off the list; the
    /// preceding byte must be the opening quote or a `/`, which keeps
    /// `"libsqlite3"` off it too. Identifiers such as `sqlite3Run(` are
    /// never inside quotes. Line-scoped: a literal split across a
    /// multi-line string is not seen, a stated limit.
    static func sqlite3ExecutableLiteralLines(in stripped: String) -> [Int] {
        let pattern = #""(?:[^"\n]*/)?sqlite3""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var lines: [Int] = []
        for (index, lineSlice) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(lineSlice)
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            if regex.firstMatch(in: line, range: range) != nil {
                lines.append(index + 1)
            }
        }
        return lines
    }

    /// The blocking process primitives, plus the helper's own blocking
    /// core, which a suite may not call either.
    static let blockingTokens = [
        "Process()",
        "waitUntilExit(",
        "readDataToEndOfFile(",
        "runBlockingOnCurrentThread(",
    ]

    /// 1-based line numbers of every line in comment-free source containing
    /// any of `blockingTokens`.
    static func blockingPrimitiveLines(in stripped: String) -> [Int] {
        var lines: [Int] = []
        for (index, lineSlice) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(lineSlice)
            if blockingTokens.contains(where: { line.contains($0) }) {
                lines.append(index + 1)
            }
        }
        return lines
    }

    // MARK: - Matcher self-tests

    /// **The executable-literal matcher, against known positives and
    /// negatives.** Every positive is a real spelling a spawn could use;
    /// the first is byte-for-byte the line every pre-existing suite has.
    ///
    /// Test edit that makes this fail: drop the optional `(?:[^"\n]*/)?`
    /// prefix from the pattern (the absolute paths stop matching, and the
    /// scan below goes blind to every spawn in the tree).
    @Test func theExecutableLiteralMatcherCatchesEverySpellingAndNoSQLOrIdentifier() {
        #expect(Self.sqlite3ExecutableLiteralLines(in: #"        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")"#) == [1])
        #expect(Self.sqlite3ExecutableLiteralLines(in: #"process.arguments = ["sqlite3", dbPath, sql]"#) == [1])
        #expect(Self.sqlite3ExecutableLiteralLines(in: #"URL(fileURLWithPath: "/opt/homebrew/opt/sqlite/bin/sqlite3")"#) == [1])
        #expect(Self.sqlite3ExecutableLiteralLines(in: "let a = 1\n" + #"let path = "/usr/bin/sqlite3""#) == [2])

        #expect(Self.sqlite3ExecutableLiteralLines(in: "try await sqlite3Run(dbPath, sql)").isEmpty)
        #expect(Self.sqlite3ExecutableLiteralLines(in: #"try await SQLite3CLI.run(dbPath, "SELECT count(*) FROM sqlite_master;")"#).isEmpty)
        #expect(Self.sqlite3ExecutableLiteralLines(in: #"let lib = "libsqlite3""#).isEmpty)
        #expect(Self.sqlite3ExecutableLiteralLines(in: #"let message = "sqlite3 is missing""#).isEmpty)

        // A doc-comment mention is not a spawn: matched raw, gone once
        // stripped - the control proving stripping is what removes it.
        let commented = #"/// through the stock "/usr/bin/sqlite3" CLI"#
        #expect(Self.sqlite3ExecutableLiteralLines(in: commented) == [1], "sanity: unstripped, the commented literal matches, otherwise the stripped control proves nothing")
        #expect(Self.sqlite3ExecutableLiteralLines(in: LaunchWiringSourceScanTests.strippingComments(commented)).isEmpty, "a commented mention survived stripping")
    }

    /// Test edit that makes this fail: remove `"waitUntilExit("` from
    /// `blockingTokens`.
    @Test func theBlockingPrimitiveMatcherCatchesEachTokenAndNotItsNeighbours() {
        #expect(Self.blockingPrimitiveLines(in: "        process.waitUntilExit()") == [1])
        #expect(Self.blockingPrimitiveLines(in: "let process = Process()") == [1])
        #expect(Self.blockingPrimitiveLines(in: "let data = out.fileHandleForReading.readDataToEndOfFile()") == [1])
        #expect(Self.blockingPrimitiveLines(in: "let run = try SQLite3CLI.runBlockingOnCurrentThread(dbPath, sql)") == [1])

        #expect(Self.blockingPrimitiveLines(in: "let run = try await SQLite3CLI.run(dbPath, sql)").isEmpty)
        #expect(Self.blockingPrimitiveLines(in: "let result = await ProcessRunner.run(request)").isEmpty)
        #expect(Self.blockingPrimitiveLines(in: LaunchWiringSourceScanTests.strippingComments("// process.waitUntilExit()")).isEmpty)
    }

    // MARK: - The scan

    /// **Premise for every scan assertion: a non-trivial walk that reached
    /// the files it is about.** A walk that read nothing would pass the
    /// equality and every emptiness check below vacuously.
    ///
    /// Test edit that makes this fail: point `scanTestsDirectory` at an
    /// empty or wrong directory.
    @Test func theScanReadsTheWholeTestTreeIncludingTheMovedSuitesAndTheHelper() throws {
        let files = try scanTestsDirectory()
        try #require(!files.isEmpty, "scanned zero files - every assertion below would pass vacuously")
        #expect(files.count >= 80, "expected the whole FlightdeckTests/ tree, found only \(files.count) files")

        let paths = Set(files.map(\.relativePath))
        for suite in Self.movedSuites {
            #expect(paths.contains(suite), "the walk did not reach \(suite)")
        }
        #expect(paths.contains(Self.helperRelativePath), "the walk did not reach Support/, where the helper lives")
        #expect(paths.contains(Self.thisFileRelativePath), "the walk did not reach this file, so the self-exclusion below excludes nothing")
        for legacy in Self.preExistingMainThreadSpawners {
            #expect(paths.contains(legacy), "a frozen-list entry, \(legacy), is not in the tree - remove it from the list")
        }
    }

    /// **The ratchet.** The set of files naming the `sqlite3` executable is
    /// exactly the helper plus the frozen pre-existing list. The helper's
    /// own presence in the set is the known positive in the real corpus:
    /// if the matcher stopped matching real source, it would drop out and
    /// this reddens rather than going green forever.
    ///
    /// Test edits that make this fail: restore either moved suite's pre-T-6
    /// private `sqlite3Run` (its `"/usr/bin/sqlite3"` literal puts it in
    /// the set), or convert a frozen-list suite without removing its entry.
    @Test func onlyTheHelperAndTheFrozenPreExistingSuitesNameTheSqlite3Executable() throws {
        let files = try scanTestsDirectory()
        try #require(files.count >= 80, "premise: the walk read the whole tree")

        let spawners = Set(
            files
                .filter { $0.relativePath != Self.thisFileRelativePath }
                .filter { !Self.sqlite3ExecutableLiteralLines(in: $0.stripped).isEmpty }
                .map(\.relativePath)
        )

        #expect(spawners.contains(Self.helperRelativePath), "the matcher no longer finds the helper's own spawn - it has gone blind to real source")
        #expect(
            spawners == Self.preExistingMainThreadSpawners.union([Self.helperRelativePath]),
            "files naming the sqlite3 executable changed. Unexpected: \(spawners.subtracting(Self.preExistingMainThreadSpawners).subtracting([Self.helperRelativePath]).sorted()); no longer present: \(Self.preExistingMainThreadSpawners.subtracting(spawners).sorted())"
        )
    }

    /// **The moved suites cannot block on a process themselves, and still
    /// spawn the real binary through the helper.** Zero blocking
    /// primitives in either file, and at least one `SQLite3CLI.run(` call
    /// each - the paired positive, without which a suite that stopped
    /// touching SQLite entirely (a fake, which `PaneCLIPreservationTests`
    /// exists to refuse) would pass the emptiness checks.
    ///
    /// The helper is the known positive for the primitive matcher in the
    /// real corpus: it must hit, or the matcher is blind.
    ///
    /// Test edit that makes this fail: in either moved suite, call
    /// `SQLite3CLI.runBlockingOnCurrentThread` from a test body, or add a
    /// local `Process()` spawn.
    @Test func theMovedSuitesHoldNoBlockingProcessPrimitiveAndSpawnOnlyThroughTheHelper() throws {
        let files = try scanTestsDirectory()
        let byPath = Dictionary(files.map { ($0.relativePath, $0.stripped) }, uniquingKeysWith: { first, _ in first })

        let helper = try #require(byPath[Self.helperRelativePath], "premise: the helper was read")
        #expect(!Self.blockingPrimitiveLines(in: helper).isEmpty, "the primitive matcher finds nothing in the one file that must contain them - it is blind")

        for suite in Self.movedSuites {
            let stripped = try #require(byPath[suite], "premise: \(suite) was read")
            #expect(Self.blockingPrimitiveLines(in: stripped).isEmpty, "\(suite) blocks on a process itself at lines \(Self.blockingPrimitiveLines(in: stripped)); route it through SQLite3CLI.run")
            #expect(Self.sqlite3ExecutableLiteralLines(in: stripped).isEmpty, "\(suite) names the sqlite3 executable itself at lines \(Self.sqlite3ExecutableLiteralLines(in: stripped))")
            #expect(stripped.contains("SQLite3CLI.run("), "\(suite) no longer spawns the real sqlite3 through the helper, so its on-disk assertions are no longer on disk")
        }
    }
}
