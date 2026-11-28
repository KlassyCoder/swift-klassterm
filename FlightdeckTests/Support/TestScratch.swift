import Darwin
import Foundation

/// The one place a test puts anything on disk. Every fixture that used to
/// mint `FileManager.default.temporaryDirectory/flightdeck-<suite>-<UUID>`
/// mints it under `TestScratch.root` instead.
///
/// **Why this exists (2026-09-26).** Those per-suite helpers created a
/// directory per test without removing it. Per-test teardown across
/// 80-odd suites (Swift Testing structs have no `tearDown`) would leak again
/// the first time a new suite forgot it, and never runs for a crashed or
/// stopped run anyway. So cleanup is per PROCESS, not per test:
///
/// - `root` is `$TMPDIR/flightdeck-tests/run-<pid>-<UUID>/`, created once.
/// - An `atexit` handler removes it when the test host exits normally.
/// - First use starts a background sweep of every sibling `run-<pid>-*` whose pid is gone (a
///   crash, a `stop`, a SIGKILLed host), plus any older than a day in case
///   the pid was reused. Concurrent runs on the build server each have
///   their own live pid, so one run never removes another's scratch.
///
/// Worst case, then, is one run's worth of scratch on disk, not every run's.
///
/// **`root` is deliberately NOT symlink-resolved.** `temporaryDirectory` is
/// `/var/folders/...`, which resolves through `/var -> /private/var`, and
/// several suites (`WorktreeReconcilerTests`, `WorktreeTeardownCoordinatorTests`,
/// `WorktreePlanContainmentRefusalTests`, `ConversationAdoptionTests`) depend
/// on being handed the UNRESOLVED form. Do not add `.resolvingSymlinksInPath()`.
nonisolated enum TestScratch {
    static let root: URL = {
        let fileManager = FileManager.default
        let parent = fileManager.temporaryDirectory.appendingPathComponent("flightdeck-tests", isDirectory: true)
        try? fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        // Off the caller's thread: `root` is first touched from MainActor
        // tests, and listing a `$TMPDIR` that still holds a backlog (the
        // 640k entries above) blocked the main actor long enough to time
        // out `UsageMonitorTests`' 10 s waits. Neither sweep can touch this
        // process's own directories, so nothing waits on it.
        let temporaryDirectory = fileManager.temporaryDirectory
        Thread.detachNewThread {
            sweepAbandonedRuns(in: parent)
            sweepAbandonedTestHostStateDirectories(in: temporaryDirectory)
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let url = parent.appendingPathComponent("run-\(pid)-\(UUID().uuidString)", isDirectory: true)
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        atexit {
            try? FileManager.default.removeItem(at: TestScratch.root)
        }
        return url
    }()

    /// Older than this, a run directory is abandoned even if its pid is
    /// alive: no test run lasts a day, and a reused pid must not pin a
    /// dead run's scratch forever.
    static let abandonedAge: TimeInterval = 24 * 60 * 60

    static func sweepAbandonedRuns(in parent: URL, now: Date = Date(), isAlive: (pid_t) -> Bool = TestScratch.isProcessAlive) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        for entry in entries {
            guard let pid = runPID(of: entry.lastPathComponent) else {
                continue
            }
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if !isAlive(pid) || now.timeIntervalSince(modified) > abandonedAge {
                try? fileManager.removeItem(at: entry)
            }
        }
    }

    /// `FlightdeckDatabase.stateDirectory` gives the test host its own
    /// `$TMPDIR/com.klassconcepts.Flightdeck.test-<pid>/` (the database and
    /// legacy registry file) and nothing removes it either. Same rule: gone
    /// once its pid is. Never the current process's, which is alive.
    static func sweepAbandonedTestHostStateDirectories(in directory: URL, isAlive: (pid_t) -> Bool = TestScratch.isProcessAlive) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for entry in entries {
            if let pid = testHostStatePID(of: entry.lastPathComponent), !isAlive(pid) {
                try? fileManager.removeItem(at: entry)
            }
        }
    }

    static let testHostStatePrefix = "com.klassconcepts.Flightdeck.test-"

    static func testHostStatePID(of name: String) -> pid_t? {
        guard name.hasPrefix(testHostStatePrefix), let pid = pid_t(name.dropFirst(testHostStatePrefix.count)), pid > 0 else {
            return nil
        }
        return pid
    }

    /// `run-<pid>-<anything>` -> pid; anything else -> nil, so the sweep
    /// never touches a name it did not mint.
    static func runPID(of name: String) -> pid_t? {
        let parts = name.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "run", let pid = pid_t(parts[1]), pid > 0 else {
            return nil
        }
        return pid
    }

    /// `kill(pid, 0)`: signal 0 delivers nothing, it only checks. `EPERM`
    /// means the process exists under another uid, which is alive.
    static func isProcessAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}
