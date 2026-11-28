import Darwin
import Foundation
import Testing

/// `TestScratch` is fixture infrastructure, but its sweep deletes
/// directories, so what it will and will not remove is pinned here rather
/// than trusted. `nonisolated`: nothing here needs the main actor, and
/// `UsageMonitorTests`' wake/activation waits already spend most of their
/// budget starved of it in a full run - one more main-actor suite was
/// enough to tip them over (2026-09-26).
nonisolated struct TestScratchTests {
    private func makeParent() throws -> URL {
        let parent = TestScratch.root.appendingPathComponent("sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        return parent
    }

    private func makeChild(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url.appendingPathComponent("file"))
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    @Test func rootExistsIsUnresolvedAndIsThisProcesssRun() {
        let root = TestScratch.root
        #expect(exists(root))
        #expect(root.path.hasPrefix(FileManager.default.temporaryDirectory.path), "root must stay under the UNRESOLVED temporaryDirectory: \(root.path)")
        #expect(TestScratch.runPID(of: root.lastPathComponent) == ProcessInfo.processInfo.processIdentifier)
    }

    @Test func runPIDParsesOnlyNamesTheSweepMints() {
        #expect(TestScratch.runPID(of: "run-123-ABC") == 123)
        #expect(TestScratch.runPID(of: "run-123-ABC-DEF") == 123)
        #expect(TestScratch.runPID(of: "run-0-ABC") == nil)
        #expect(TestScratch.runPID(of: "run--1-ABC") == nil)
        #expect(TestScratch.runPID(of: "run-123") == nil)
        #expect(TestScratch.runPID(of: "run-x-ABC") == nil)
        #expect(TestScratch.runPID(of: "flightdeck-queue-tests-ABC") == nil)
    }

    @Test func sweepRemovesDeadRunsAndKeepsLiveOnesAndForeignNames() throws {
        let parent = try makeParent()
        let dead = try makeChild("run-111-DEAD", in: parent)
        let live = try makeChild("run-222-LIVE", in: parent)
        let foreign = try makeChild("not-a-run-333", in: parent)

        TestScratch.sweepAbandonedRuns(in: parent, isAlive: { $0 == 222 })

        #expect(!exists(dead))
        #expect(exists(live))
        #expect(exists(foreign))
    }

    @Test func sweepRemovesALiveRunOlderThanADay() throws {
        let parent = try makeParent()
        let stale = try makeChild("run-222-STALE", in: parent)
        let fresh = try makeChild("run-222-FRESH", in: parent)
        let old = Date().addingTimeInterval(-(TestScratch.abandonedAge + 60))
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: stale.path)

        TestScratch.sweepAbandonedRuns(in: parent, isAlive: { _ in true })

        #expect(!exists(stale))
        #expect(exists(fresh))
    }

    @Test func testHostStateSweepRemovesOnlyDeadPIDsExactlyNamed() throws {
        let parent = try makeParent()
        let dead = try makeChild("com.klassconcepts.Flightdeck.test-111", in: parent)
        let live = try makeChild("com.klassconcepts.Flightdeck.test-222", in: parent)
        let suffixed = try makeChild("com.klassconcepts.Flightdeck.test-111-keep", in: parent)
        let other = try makeChild("com.klassconcepts.Flightdeck.debug", in: parent)

        TestScratch.sweepAbandonedTestHostStateDirectories(in: parent, isAlive: { $0 == 222 })

        #expect(!exists(dead))
        #expect(exists(live))
        #expect(exists(suffixed))
        #expect(exists(other))
    }

    @Test func thisProcessIsAliveAndAnUnusedPIDIsNot() {
        #expect(TestScratch.isProcessAlive(ProcessInfo.processInfo.processIdentifier))
        // pid_max on macOS is 99998; this one cannot be in use.
        #expect(!TestScratch.isProcessAlive(999_999))
    }
}
