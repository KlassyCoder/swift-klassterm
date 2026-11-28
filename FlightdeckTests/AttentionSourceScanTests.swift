import Foundation
import Testing
@testable import Flightdeck

/// Falsifiability property P1's DERIVED source-scan guard: "attention state
/// never comes from the terminal buffer." Copied structurally from
/// `StoreSourceScanTests` (same `#filePath`-derived repo-root technique, same
/// reasoning for why a plain text scan - not an attempt at parsing Swift -
/// is the right tool here) per the plan's explicit instruction.
///
/// **Falsifying edit**: add `_ = session.visibleFirstLineForTesting` (or any
/// reference to `terminalView`, `getTerminal()`, `BufferLine`, or
/// `translateToString`) anywhere under `Flightdeck/Attention/` - e.g. inside
/// `AttentionCenter.route(token:event:)`. The scan must go red naming the
/// file.
///
/// **PERMANENT GAP, stated in the plan and repeated here rather than
/// silently narrowed:** this scan covers `Flightdeck/Attention/` ONLY.
/// `PaneSession.swift` legitimately touches `terminalView` throughout (it
/// owns the buffer - Rule 1), so a scan there would be all false positives.
/// That half of property P1 is REVIEW-ONLY, the same class as
/// `SwiftTermChildProcessPort.signalProcessGroup`'s own documented gap.
@Suite("Attention/ source scan")
struct AttentionSourceScanTests {
    private func attentionDirectoryURL() throws -> URL {
        // #filePath -> .../FlightdeckTests/AttentionSourceScanTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let attentionDir = repoRoot.appendingPathComponent("Flightdeck/Attention", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: attentionDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/Attention not found at \(attentionDir.path) - #filePath layout assumption is stale")
        return attentionDir
    }

    /// The non-vacuity companion: fails (loudly, via `#expect`) if the
    /// directory-resolution logic above ever silently found too few files -
    /// which would make the real guard below pass VACUOUSLY, proving
    /// nothing, on every future run. 10: the number of `.swift` files
    /// `Flightdeck/Attention/` holds as of this plan (`PaneAttention`,
    /// `HookEvent`, `SpawnToken`, `PaneAttentionSignal`, `HookRequestParser`,
    /// `HookConfigWriter`, `HookChannelState`, `HookListener`,
    /// `AttentionNotifier`, `AttentionCenter`).
    @Test func scanFindsAtLeastTheFilesKnownToExistInAttention() throws {
        let attentionDir = try attentionDirectoryURL()
        let swiftFiles = try FileManager.default.contentsOfDirectory(atPath: attentionDir.path)
            .filter { $0.hasSuffix(".swift") }
        #expect(swiftFiles.count >= 10, "expected at least the 10 known Attention/ files, found \(swiftFiles.count): \(swiftFiles)")
        #expect(swiftFiles.contains("AttentionCenter.swift"))
        #expect(swiftFiles.contains("PaneAttentionSignal.swift"))
    }

    /// The actual property P1 guard. Reads every `.swift` file's SOURCE TEXT
    /// under `Flightdeck/Attention/` and asserts none of them references the
    /// terminal buffer - the mechanical audit that Rule 2 ("attention comes
    /// from hooks, never from screen-scraping") stays true as this
    /// directory grows.
    @Test func noFileInAttentionReadsTheTerminalBuffer() throws {
        let attentionDir = try attentionDirectoryURL()
        let fileNames = try FileManager.default.contentsOfDirectory(atPath: attentionDir.path)
            .filter { $0.hasSuffix(".swift") }
        try #require(!fileNames.isEmpty, "scanned zero files - this guard would pass vacuously")

        let forbiddenTokens = [
            "terminalView", "getTerminal()", "BufferLine", "translateToString", "bytesReceived",
            // `PaneSession`'s TEST-ONLY buffer accessors - the plan's own
            // named falsifying edit (`_ = session.visibleFirstLineForTesting`)
            // does not contain any of the five tokens above at all (it is a
            // CALL to an accessor, not the accessor's own implementation),
            // so without these the scan passed vacuously against the exact
            // injection it claims to catch - caught by actually running the
            // falsification (step 6), not by review.
            "visibleFirstLineForTesting", "lineTextForTesting", "bufferLineCountForTesting", "gridSizeForTesting",
        ].map { $0.lowercased() }
        var offenders: [String] = []
        for name in fileNames {
            let contents = try String(contentsOf: attentionDir.appendingPathComponent(name), encoding: .utf8)
            // Lowercased on BOTH sides (P3 review, "weak or vacuous tests"):
            // `contents.contains("terminalView")` alone is case-sensitive
            // and does not match a camelCase identifier where the token
            // itself starts a new word, e.g. `isTerminalViewAttachedForTesting`
            // contains `"TerminalView"` (capital T), never lowercase-t
            // `"terminalView"`. Falsifying edit that stayed green against the
            // case-sensitive version: `_ = session.isTerminalViewAttachedForTesting`
            // added to `AttentionCenter.route`. Lowercasing both sides also
            // widens the net to `bufferLine` (vs. `BufferLine`) and similar.
            let lowercasedContents = contents.lowercased()
            if forbiddenTokens.contains(where: { lowercasedContents.contains($0) }) {
                offenders.append(name)
            }
        }
        #expect(offenders.isEmpty, "Flightdeck/Attention/ reads the terminal buffer in: \(offenders) - Rule 2 forbids screen-scraping as an attention source")
    }
}
