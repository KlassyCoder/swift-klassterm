import Foundation
import Testing
@testable import Flightdeck

/// **2026-09-20 Flaky Suite Repair, `T-NEW-6`, property SP-F3: a
/// `Result.timedOut` of `true` means "this runner killed the child", never
/// "five seconds of wall clock elapsed somewhere inside this function".**
///
/// **Enforced as a SOURCE SCAN, and stated as one.** Proving the behaviour
/// - a fast child plus a slow reader does not read as timed out - requires
/// controlling when `ProcessRunner`'s reader tasks are scheduled, which
/// needs a scheduling seam on `ProcessRunner` that one property does not
/// justify. A sleeping test would not be proof of it either. So this is a
/// scan, in the same family as `DiskCleanupFlagsAreNotAWorkQueueTests` and
/// `DeleteCallSiteScanTests`, and it is not dressed up as anything else.
///
/// **GREEN on arrival, deliberately: P-3 already landed** (`5ababb7`, "P-3:
/// a child that already exited is never reported as timed out"), measured
/// first. This is a declared REGRESSION PIN over a fix that has already
/// been verified in the field: across four instrumented runs the timeout
/// deadline was reached ten times, `childStillRunning=false` ten times out
/// of ten with no counter-example, and one of those produced `git exit=0
/// reason=exit timedOut=true` - a successful invocation reported as a
/// timeout, its complete stdout then discarded by `guard !result.timedOut`
/// before any caller saw it. In one post-fix run six timeouts still fired
/// against already-exited children and **zero** produced `timedOut=true`.
///
/// **What the guard does NOT close, so nobody reads more into this scan
/// than it says.** The child can still exit between the `isRunning` read
/// and the SIGTERM that follows it. The window shrinks from "the whole
/// post-exit drain, unbounded and gated on the cooperative pool's own
/// scheduling" to one syscall. It is not closed.
///
/// **No clock seam anywhere, and none is wanted.** The age-threshold
/// premise that this slice began with was disproved at line: there is no
/// elapsed-time comparison on the path that classifies a `.creating` row.
/// A seam for a defect that is not there would be the worst outcome of
/// this slice.
@Suite("ProcessRunner timeout guard scan (T-NEW-6, SP-F3)")
struct ProcessRunnerTimeoutGuardScanTests {
    static let declaringFile = "Support/ProcessRunner.swift"

    /// One occurrence of `timedOutFlag.set()`, and whether an early return
    /// on the child's liveness stands between it and its enclosing
    /// closure's opening line.
    struct SetSite: Equatable, CustomStringConvertible {
        let line: Int
        let isGuarded: Bool
        var description: String { "line \(line) (guarded: \(isGuarded))" }
    }

    struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/ProcessRunnerTimeoutGuardScanTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let flightdeckDir = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: flightdeckDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(flightdeckDir.path) - the #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: flightdeckDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(flightdeckDir.path)"
        )

        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(flightdeckDir.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, raw: raw, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: - The matcher

    /// Every `timedOutFlag.set()` in `stripped`, each labelled with whether
    /// the lines between it and its nearest enclosing `Task {` contain an
    /// early return whose CONDITION is the child's liveness - either
    /// `guard process.isRunning else { return }` directly, or a `let`
    /// binding of `process.isRunning` guarded by name.
    ///
    /// **The condition is compared EXACTLY, not by substring, and that is
    /// the load-bearing part.** The shape this scan must reject is the one
    /// that actually existed on this branch for two commits: the timeout
    /// `Task` read `process.isRunning` into `stillRunning` purely to LOG
    /// it, while the only early return in the closure was the unrelated
    /// `guard !Task.isCancelled else { return }`. A matcher that merely
    /// asked "does `process.isRunning` appear, and is there some `guard`"
    /// would have called that instrumented-but-unfixed shape guarded.
    /// `theMatcherRejectsTheInstrumentationOnlyShape` below is that exact
    /// text.
    ///
    /// Callers pass COMMENT-STRIPPED source: this file's own prose, and
    /// P-3's own comment inside the closure, name every token searched
    /// for.
    static func timedOutFlagSetSites(in stripped: String) -> [SetSite] {
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var sites: [SetSite] = []

        for (index, line) in lines.enumerated() where line.contains("timedOutFlag.set()") {
            var openerIndex: Int?
            var scan = index - 1
            while scan >= 0 {
                if lines[scan].trimmingCharacters(in: .whitespaces).hasSuffix("Task {") {
                    openerIndex = scan
                    break
                }
                scan -= 1
            }
            guard let opener = openerIndex, opener + 1 <= index else {
                // No enclosing closure found: cannot prove a guard, so this
                // is reported unguarded rather than skipped.
                sites.append(SetSite(line: index + 1, isGuarded: false))
                continue
            }

            let between = Array(lines[(opener + 1)..<index])
            var boundNames: Set<String> = []
            for candidate in between {
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("let "), trimmed.hasSuffix("= process.isRunning") else { continue }
                let afterLet = trimmed.dropFirst("let ".count)
                guard let equals = afterLet.firstIndex(of: "=") else { continue }
                let name = afterLet[..<equals].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { boundNames.insert(name) }
            }

            let guarded = between.contains { candidate in
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("guard "), let elseRange = trimmed.range(of: " else { return }") else { return false }
                let condition = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: "guard ".count)..<elseRange.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                return condition == "process.isRunning" || boundNames.contains(condition)
            }
            sites.append(SetSite(line: index + 1, isGuarded: guarded))
        }
        return sites
    }

    // MARK: - Anti-vacuity: the matcher, self-tested both ways

    /// **Known positives.** Both accepted spellings of the guard. Without
    /// these, a matcher that returned `isGuarded: false` for everything
    /// would look like a working scan right up until it reddened on
    /// correct code.
    @Test func theMatcherAcceptsBothSpellingsOfTheLivenessGuard() {
        let viaBinding = """
                let timeoutTask = invocation.timeout.map { timeout in
                    Task {
                        try? await Task.sleep(for: .seconds(timeout))
                        guard !Task.isCancelled else { return }
                        let stillRunning = process.isRunning
                        guard stillRunning else { return }
                        timedOutFlag.set()
                        escalatedTerminate(process, gracePeriod: invocation.killGracePeriod)
                    }
                }
            """
        #expect(Self.timedOutFlagSetSites(in: viaBinding) == [SetSite(line: 7, isGuarded: true)], "the matcher rejects the guard-by-binding shape, which is the one the fix actually uses: \(Self.timedOutFlagSetSites(in: viaBinding))")

        let direct = """
                Task {
                    guard process.isRunning else { return }
                    timedOutFlag.set()
                }
            """
        #expect(Self.timedOutFlagSetSites(in: direct) == [SetSite(line: 3, isGuarded: true)], "the matcher rejects a direct guard on process.isRunning: \(Self.timedOutFlagSetSites(in: direct))")
    }

    /// **Known negatives, three of them, each a shape that really existed
    /// or really could.** The second is the important one: it is
    /// `17514ff`'s instrumentation-only text, where `process.isRunning` was
    /// read and logged but nothing returned on it.
    @Test func theMatcherRejectsTheInstrumentationOnlyShape() {
        let preInstrumentation = """
                Task {
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    timedOutFlag.set()
                    escalatedTerminate(process, gracePeriod: invocation.killGracePeriod)
                }
            """
        #expect(Self.timedOutFlagSetSites(in: preInstrumentation) == [SetSite(line: 4, isGuarded: false)], "the matcher calls the ORIGINAL defect guarded: \(Self.timedOutFlagSetSites(in: preInstrumentation))")

        let instrumentationOnly = """
                Task {
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    let stillRunning = process.isRunning
                    Self.diag("timeout fired; childStillRunning=\\(stillRunning)")
                    timedOutFlag.set()
                    escalatedTerminate(process, gracePeriod: invocation.killGracePeriod)
                }
            """
        #expect(Self.timedOutFlagSetSites(in: instrumentationOnly) == [SetSite(line: 6, isGuarded: false)], "the matcher calls the instrumented-but-unfixed shape guarded, so it would have passed on the two commits where the defect was measured but not yet fixed: \(Self.timedOutFlagSetSites(in: instrumentationOnly))")

        let guardAfterTheSet = """
                Task {
                    timedOutFlag.set()
                    guard process.isRunning else { return }
                    escalatedTerminate(process, gracePeriod: invocation.killGracePeriod)
                }
            """
        #expect(Self.timedOutFlagSetSites(in: guardAfterTheSet) == [SetSite(line: 2, isGuarded: false)], "a guard placed AFTER the flag is set counts as guarding it, which it does not: \(Self.timedOutFlagSetSites(in: guardAfterTheSet))")
    }

    /// **Anti-vacuity over the real tree.** A renamed file, a matcher that
    /// silently stopped matching, or a `timedOutFlag` that has been
    /// renamed would each leave the property below with nothing to check,
    /// and it would pass on nothing.
    @Test func theScanReadsANonTrivialTreeAndFindsTheFlagItGuards() throws {
        let files = try scanFlightdeckDirectory()
        #expect(files.count >= 40, "only \(files.count) Swift files were scanned under Flightdeck/; the walk has stopped reaching the real tree")
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }), "\(Self.declaringFile) not found by the scan - the property below would have nothing to check")
        try #require(declaring.stripped.contains("static func run("), "\(Self.declaringFile) no longer declares `static func run(` - the file found is not the runner")

        let sites = Self.timedOutFlagSetSites(in: declaring.stripped)
        #expect(!sites.isEmpty, "no `timedOutFlag.set()` found in \(Self.declaringFile); if the flag was renamed, this scan is checking nothing and must be re-pointed rather than deleted")
    }

    // MARK: - SP-F3

    /// **The property.** Every `timedOutFlag.set()` in `ProcessRunner`
    /// stands behind an early return on the child's liveness.
    ///
    /// Production edit that makes it fail: delete the `guard stillRunning
    /// else { return }` line added ahead of `timedOutFlag.set()` - the
    /// pre-`5ababb7` behaviour, under which a `git` child that exited
    /// cleanly at t+10 ms and whose reader tasks were not scheduled until
    /// t+5.1 s returned `Result(exitCode: 0, terminationReason: .exit,
    /// standardOutput: <complete>, timedOut: true)`, and every caller
    /// checked `timedOut` first and discarded the good result.
    @Test func everyTimedOutFlagSetStandsBehindAChildLivenessGuard() throws {
        let files = try scanFlightdeckDirectory()
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }), "\(Self.declaringFile) not found by the scan")
        let sites = Self.timedOutFlagSetSites(in: declaring.stripped)
        try #require(!sites.isEmpty, "no `timedOutFlag.set()` found - this guard would pass vacuously")

        let unguarded = sites.filter { !$0.isGuarded }
        #expect(unguarded.isEmpty, "timedOut is set without first checking that the child was still running, at \(unguarded) in \(Self.declaringFile) - `timedOut: true` then means only that five seconds of wall clock elapsed somewhere inside run(_:), and every caller discards a complete, successful result on it")
    }
}
