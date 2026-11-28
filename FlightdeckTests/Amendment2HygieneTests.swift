import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Amendment 2, slice R5: the log's model values
/// (F14: the release outcome texts, the read-only footer; row RU1) and the
/// dead-member removal (F16d, O16: `PeerSendGuard.wouldAllowRate`). The
/// liveness-scan extension (O17) lives beside the scan itself, in
/// `PaneWorkspaceMemberLivenessScanTests`. Rendering is manual (MP-12).
@MainActor
@Suite("Amendment 2 R5: log model values and hygiene")
struct Amendment2HygieneTests {
    private typealias W = PerWindowWorkspaceFixture

    /// **Row RU1, F14.** The outcome texts, exactly; a blocked outcome says
    /// its block's own reason (and every reason is non-empty).
    ///
    /// Production edit that makes this fail: any wording change; a generic
    /// "Blocked" for every block.
    @Test func releaseOutcomeTextsAreExact() {
        #expect(PeerReleaseOutcome.released.userFacingText == "Delivery prompt sent.")
        #expect(PeerReleaseOutcome.nothingWaiting.userFacingText == "Nothing is waiting.")
        for block in PeerReleaseBlock.allCases {
            #expect(PeerReleaseOutcome.blocked(block).userFacingText == block.userFacingReason, "\(block)")
            #expect(!block.userFacingReason.isEmpty, "\(block) has a reason")
        }
    }

    private func makeDatabaseWorkspace(_ url: URL) throws -> PaneWorkspace {
        try PaneWorkspace(
            portFactory: { FakeChildProcessPort() },
            locator: W.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            derivedDataRootOverride: W.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            databaseFileURL: url,
            attentionNotifier: FakeAttentionNotifier()
        )
    }

    /// **Row RU1, the footer.** Over a database a newer build has migrated
    /// (opened read-only), the log footer is the store banner, exactly;
    /// over a writable database it is `nil`. The footer depends only on the
    /// store, so any window id serves.
    ///
    /// Production edit that makes this fail: never show the footer; show it
    /// always.
    @Test func theLogFooterShowsTheStoreBannerWhenReadOnly() async throws {
        let directory = TestScratch.root.appendingPathComponent("flightdeck-a2-footer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("flightdeck.sqlite")
        do {
            let writable = try makeDatabaseWorkspace(url)
            writable.loadPersistedState()
            let window = WindowID()
            #expect(!writable.messages.isReadOnly, "premise: writable")
            #expect(writable.peerMessageLogFooter(inWindow: window) == nil)
        }
        let future = try await SQLite3CLI.run(url.path, "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_a_future_build');")
        try #require(future.status == 0, "fixture premise: \(future.stderr)")
        let readOnly = try makeDatabaseWorkspace(url)
        readOnly.loadPersistedState()
        #expect(readOnly.messages.isReadOnly, "premise: a newer build's database opens read-only")
        let window = WindowID()
        #expect(readOnly.peerMessageLogFooter(inWindow: window) == "Messages cannot be saved right now; sending and delivery are paused.")
    }

    /// **F16d, O16.** `PeerSendGuard.wouldAllowRate` had no production caller
    /// and is removed: the name appears nowhere in `Flightdeck/` code.
    /// Non-vacuity: `consumeRateToken` (its live sibling) is found.
    ///
    /// Production edit that makes this fail: keep (or re-add) the dead
    /// member.
    @Test func theDeadRateProbeIsGone() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Flightdeck", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil), "could not enumerate Flightdeck/")
        var sawLiveSibling = false
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let stripped = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
            if stripped.contains("consumeRateToken(") { sawLiveSibling = true }
            if stripped.contains("wouldAllowRate") { offenders.append(url.lastPathComponent) }
        }
        try #require(sawLiveSibling, "premise: the scan reached PeerSendGuard")
        #expect(offenders.isEmpty, "wouldAllowRate is still declared or called in: \(offenders)")
    }
}
