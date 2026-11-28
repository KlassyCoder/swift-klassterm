import Foundation
import Testing
@testable import Flightdeck

/// P5.1 property S1.4: no periodic ticker outside the attention popover
/// and (since slice F) the rail's one-minute usage footer.
/// The property cannot be expressed as behaviour, so this scan IS the
/// enforcement. Whole-tree walk over `Flightdeck/`, comment-stripped,
/// asserting the set of files that construct a `TimelineView` equals a
/// reviewed allowlist, in both directions - an unexpected site fails, and
/// an allowlist entry naming a file that no longer matches also fails, so
/// the allowlist cannot rot into a permanent pass.
///
/// **Why the property exists.** A 1 Hz view invalidation on the rail would
/// compete for the main queue with N `LocalProcess` backlogs draining on
/// that same queue - the open scaling question CLAUDE.md already flags. The
/// ticker is confined to the popover, which is closed almost all the time,
/// and inside it wraps only each row's elapsed `Text`, never the body
/// (plan section 4.5) - so `attentionQueue` is never re-derived by the
/// tick. That last clause is a code-reading fact this scan cannot see; it
/// is enforced by review, not here.
///
/// **Scope decision, stated rather than assumed.** Two tokens are
/// scanned, not one: the narrow `TimelineView(.periodic` pins that the ONE
/// sanctioned site really is the periodic ticker the plan specifies, and
/// the wide `TimelineView(` catches a schedule built any other way
/// (`.animation`, `.everyMinute`, `.explicit`, a custom `TimelineSchedule`,
/// or `SwiftUI.TimelineView(`, which contains the wide token) that would
/// otherwise evade a narrow-only scan. Both sets must equal the same
/// allowlist. **Named residual limit:** a ticker built without
/// `TimelineView` at all - `Timer.publish` + `.onReceive`, a `Task.sleep`
/// loop, `Timer.scheduledTimer` - is not matched. Today there are ZERO
/// `Timer` references anywhere under `Flightdeck/` (verified by grep at
/// the head this scan was written against), so adding a third token with
/// an EMPTY allowlist would have no positive proving the token is real, and
/// an empty-allowlist assertion is the vacuous shape this suite's
/// precedents exist to avoid. If a `Timer`-based ticker is ever added
/// anywhere, this scan will not see it; that is the limit.
///
/// Same whole-tree-walk technique as `DeleteCallSiteScanTests`
/// (`#filePath` resolved back to the real checkout), duplicated rather
/// than shared, per this suite's precedent of one small, self-contained
/// walk per scan file. Comment stripping reuses
/// `LaunchWiringSourceScanTests.strippingComments` rather than a second
/// stripper: `AttentionQueuePopover.swift`'s own doc comment names
/// `TimelineViewDefaultContext`, and a raw-text scan for the wide token
/// would not match that (no paren) today, but the next doc comment that
/// writes `TimelineView(` in prose would.
@Suite("Periodic ticker scan (S1.4)")
struct PeriodicTickerScanTests {
    /// **Two entries.** The attention popover's per-row elapsed ticker, and
    /// the rail's usage footer (`UI/WorkstreamRailView.swift`), sanctioned
    /// by "Workstream Close and Project Manager - Amendment 6 (slice F
    /// tests)", item 1, the architect's ruling on this change to S1.4. Its
    /// constraints (only the footer wrapped, exactly
    /// `.periodic(from: .now, by: 60)`, `usageRows(now:)` fed the closure's
    /// date and called nowhere else) are pinned by
    /// `UsageSourceScanTests.theRailTickerWrapsOnlyTheFooter`. The allowlist
    /// growing again needs its own ruling.
    static let allowlist: Set<String> = [
        "UI/AttentionQueuePopover.swift",
        "UI/WorkstreamRailView.swift",
    ]

    private static let narrowToken = "TimelineView(.periodic"
    private static let wideToken = "TimelineView("

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/PeriodicTickerScanTests.swift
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
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results
    }

    private func pathsContaining(_ token: String, in files: [ScannedFile]) -> Set<String> {
        Set(files.filter { $0.stripped.contains(token) }.map(\.relativePath))
    }

    // MARK: - Anti-vacuity

    /// Fails if the walk silently finds zero files, never descends into
    /// `UI/`, or no longer finds the one sanctioned ticker - any of which
    /// would let the two allowlist tests below pass vacuously.
    @Test func theScanCoversUIAndFindsTheSanctionedTicker() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        #expect(files.contains(where: { $0.relativePath.hasPrefix("UI/") }), "scanned zero UI/ files")
        #expect(files.contains(where: { $0.relativePath.hasPrefix("Session/") }), "scanned zero Session/ files - the walk is not recursive")

        let popover = try #require(files.first(where: { $0.relativePath == "UI/AttentionQueuePopover.swift" }), "UI/AttentionQueuePopover.swift not found by the scan")
        #expect(popover.stripped.contains(Self.narrowToken), "the sanctioned site no longer contains \(Self.narrowToken) in CODE - the token searched for may be stale")
    }

    /// The stripper is load-bearing: the popover's doc comment must still
    /// mention `TimelineView` in prose, so that a scan which stopped
    /// stripping comments would have something to wrongly match. Without
    /// this premise, deleting that sentence would silently retire the
    /// comment-insensitivity this scan relies on.
    @Test func theStripperHasProseToIgnoreInTheSanctionedFile() throws {
        let thisFile = URL(fileURLWithPath: #filePath)
        let popoverURL = thisFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Flightdeck/UI/AttentionQueuePopover.swift")
        let raw = try String(contentsOf: popoverURL, encoding: .utf8)
        let commentLinesNamingTimelineView = raw.split(separator: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("///") && trimmed.contains("TimelineView")
        }
        #expect(!commentLinesNamingTimelineView.isEmpty, "AttentionQueuePopover.swift no longer names TimelineView in a doc comment - the comment-insensitivity premise has nothing to check")
    }

    // MARK: - The property, narrow token

    /// **S1.4, narrow.** The set of files constructing a PERIODIC
    /// `TimelineView` equals the allowlist. Falsifying edits:
    /// add `TimelineView(.periodic(from: .now, by: 1)) { _ in ... }` to
    /// `UI/PaneRowView.swift` - `unexpected` reads `["UI/PaneRowView.swift"]`;
    /// delete the ticker from the popover - `stale` reads
    /// `["UI/AttentionQueuePopover.swift"]`.
    @Test func theOnlyPeriodicTimelineViewInTheAppIsTheAttentionPopoversRowTicker() throws {
        let files = try scanFlightdeckDirectory()
        let found = pathsContaining(Self.narrowToken, in: files)

        let unexpected = found.subtracting(Self.allowlist)
        let stale = Self.allowlist.subtracting(found)

        #expect(unexpected.isEmpty, "periodic TimelineView outside the allowlisted files, a 1 Hz invalidation competing with N LocalProcess drains on the main queue: \(unexpected)")
        #expect(stale.isEmpty, "allowlist entry with no periodic TimelineView left in it: \(stale)")
    }

    // MARK: - The property, wide token

    /// **S1.4, wide.** ANY `TimelineView(` construction, whatever its
    /// schedule, is confined to the same allowlisted files - so a ticker rebuilt on
    /// `.animation`/`.everyMinute`/a custom schedule cannot evade the narrow
    /// scan above. Falsifying edit: add `TimelineView(.animation) { _ in
    /// ... }` to `UI/PaneRowView.swift` - the narrow test stays green and
    /// this one reddens with `unexpected == ["UI/PaneRowView.swift"]`.
    @Test func noTimelineViewOfAnyScheduleExistsOutsideTheAttentionPopover() throws {
        let files = try scanFlightdeckDirectory()
        let found = pathsContaining(Self.wideToken, in: files)

        let unexpected = found.subtracting(Self.allowlist)
        let stale = Self.allowlist.subtracting(found)

        #expect(unexpected.isEmpty, "TimelineView (any schedule) outside the allowlisted files: \(unexpected)")
        #expect(stale.isEmpty, "allowlist entry with no TimelineView left in it: \(stale)")
    }
}
