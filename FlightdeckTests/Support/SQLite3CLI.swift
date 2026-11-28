import Foundation
import Testing

/// One real `/usr/bin/sqlite3` invocation, run OFF the main thread.
///
/// **2026-09-20 Flaky Suite Repair, T-6.** `PaneCLIColumnMigrationTests`
/// and `PaneCLIPreservationTests` used to spawn `sqlite3` from a
/// synchronous `@MainActor` test body and block in `waitUntilExit()`, so
/// every spawn held the main thread for its whole lifetime. Seventy of
/// them per run starved main-actor work elsewhere in the parallel suite
/// (the plan's mechanism B; the observed victim was
/// `PaneWorkspaceDiskCleanupWiringTests
/// .theFreezeAndSizeMeasurementDoNotStarveTheMainActor`). The spawns stay
/// REAL - every assertion in those suites is about bytes on disk, and
/// `PaneCLIPreservationTests` exists precisely because a fake cannot show
/// its defect - and only WHERE they block changes.
///
/// **Why a `DispatchQueue` and not `Task.detached`.** The plan's T-6 text
/// names `Task.detached`. That would move the blocking `waitUntilExit()`
/// and pipe reads onto the Swift cooperative pool, which is sized to the
/// core count and never grows when a thread blocks - the resource
/// Amendment 2 section 1.4 observed already saturated (mechanism A6). A
/// GCD queue's worker threads are backed by the kernel workqueue, which
/// DOES add a thread when one blocks in a syscall. So the load goes to the
/// one pool built to absorb blocking work, instead of from one starved
/// resource to another. Concurrent, so parallel tests do not serialise
/// behind each other's spawns.
///
/// **The guard is carried by the result.** `spawnedOnMainThread` is read
/// INSIDE the blocking closure, on whatever thread actually ran
/// `waitUntilExit()`, and `run` expects it false on every call. So any
/// edit that brings the blocking work back onto the main thread - calling
/// `runBlockingOnCurrentThread` directly from a main-actor body, or
/// replacing the queue hop with an inline call - reddens every test that
/// spawns, at the call, rather than only raising a flake rate somewhere
/// else. `SQLite3CLIOffMainTests` proves the flag can read `true` (so its
/// `false` is a measurement, not a constant) and scans the tree so no
/// suite spawns `sqlite3` except through here or from the frozen list of
/// pre-existing suites that still do it on the main thread.
enum SQLite3CLI {
    struct Run: Sendable {
        let stdout: String
        let stderr: String
        let status: Int32
        /// Whether the thread that blocked on this spawn was the main
        /// thread. Measured, never assigned from a constant.
        let spawnedOnMainThread: Bool
    }

    private static let queue = DispatchQueue(
        label: "com.klassconcepts.Flightdeck.tests.sqlite3-cli",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// The only entry point a test suite should call. Suspends the caller
    /// (freeing the main actor if that is where it runs) while the spawn
    /// blocks a GCD worker thread, then records an issue if the spawn ran
    /// on the main thread after all.
    static func run(_ dbPath: String, _ sql: String) async throws -> Run {
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Run, any Error>) in
            queue.async {
                continuation.resume(with: Result { try runBlockingOnCurrentThread(dbPath, sql) })
            }
        }
        #expect(
            !result.spawnedOnMainThread,
            "T-6 regression: a sqlite3 spawn blocked the MAIN thread, starving every main-actor test running alongside it. SQL: \(sql)"
        )
        return result
    }

    /// The blocking spawn itself, on whatever thread calls it. Internal
    /// only so `SQLite3CLIOffMainTests` can prove the flag reads `true` on
    /// the main thread; no test suite may call it, which the scan in that
    /// file enforces for the suites T-6 moved.
    static func runBlockingOnCurrentThread(_ dbPath: String, _ sql: String) throws -> Run {
        let onMainThread = Thread.isMainThread
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [dbPath, sql]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        // Both pipes drained BEFORE `waitUntilExit`: waiting first deadlocks
        // if either fills its buffer. These outputs are a handful of bytes,
        // but the ordering is free and the failure mode is a wedged test.
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(
            stdout: String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            status: process.terminationStatus,
            spawnedOnMainThread: onMainThread
        )
    }
}
