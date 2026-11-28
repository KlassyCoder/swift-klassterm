import Foundation
import Testing
@testable import Flightdeck

/// P5.1 property S1.9: `revealPane(id:)` is the only navigation entry from
/// OUTSIDE the rail, and `selectPane(id:)` stays the only one from INSIDE
/// it. The partition is real and diverges at P5.3: `revealPane` means "take
/// me to that pane, wherever it is" (expands a collapsed workstream today,
/// raises and keys the pane's window at P5.3); `selectPane` means "change
/// selection inside what I am already looking at" and must never raise a
/// window. Per `two-mechanisms-that-look-mergeable-must-stay-separate.md`'s
/// corollary, two mechanisms that are not jointly observable get merged by
/// the next editor - this scan is what makes the partition observable,
/// which is what it buys over a comment.
///
/// Comment-stripped (reusing `LaunchWiringSourceScanTests.strippingComments`
/// rather than a second stripper): `FlightdeckAppDelegate.swift`'s own
/// prose legitimately names `selectPane` when explaining why it calls
/// `revealPane`, and a raw-text scan would misfire on exactly that. The
/// call-shape tokens `selectPane(id:` / `revealPane(id:` are matched with
/// an identifier boundary BEFORE them (so `mySelectPane(id:` never
/// matches); the `(` bounds them after. `selectPane(atOrdinal:)` is a
/// different token and is deliberately not in scope - it is rail-side by
/// construction (Cmd-N over `visiblePanes`).
///
/// Every assertion is allowlist-EQUALITY in both directions, never merely
/// "no unexpected matches", so a walk that silently found zero files fails
/// rather than passes.
///
/// **Named residual limits** (review item 5), what this scan cannot see:
///
/// 1. **Indirection.** The scan matches DIRECT calls of `revealPane(id:`
///    / `selectPane(id:` in a file. A rail-side file that calls a
///    `PaneWorkspace` method which itself reveals is invisible to it.
///    `App/PaneCommands.swift` is exactly this case BY DESIGN: Ctrl-Cmd-N
///    calls `selectNextPaneNeedingAttention()`, which this slice re-routed
///    through `revealPane`, so at P5.3 window-raising WILL fire from that
///    file - correctly, because "next pane needing attention" is a queue
///    gesture wearing a shortcut, not a rail gesture. What the inside-the-
///    rail assertion enforces for `PaneCommands` is narrower and true: its
///    Cmd-N ordinals and Cmd-Shift-]/[ stay `selectPane(atOrdinal:)`/
///    `cycleSelection`, and no rail-side FILE reaches for `revealPane(id:`
///    directly.
/// 2. **`Workspace/PaneWorkspace.swift` is on BOTH allowlists**, legitimately
///    (it defines both and `selectNextPaneNeedingAttention()` calls
///    `revealPane`). Re-routing `cycleSelection`, `selectPane(atOrdinal:)`
///    or `selectPane(id:)` to `revealPane` INSIDE that file leaves every
///    assertion here green. Today the behavioural difference is only
///    collapse-expansion (`cycleSelection` already expands, by its own
///    design), which the existing `PaneWorkspaceTests` selection tests do
///    not assert either way; at P5.3, when `revealPane` also raises a
///    window, that distinction needs its own behavioural test inside
///    `PaneWorkspace`, which this scan is not.
@Suite("Navigation entry scan (S1.9)")
struct NavigationEntryScanTests {
    private static let selectToken = "selectPane(id:"
    private static let revealToken = "revealPane(id:"

    /// The files allowed to contain `selectPane(id:` in CODE: the rail's
    /// click handler and the definition itself.
    static let selectPaneAllowlist: Set<String> = [
        "UI/ConsoleRootView.swift",
        "Workspace/PaneWorkspace.swift",
    ]

    /// The files allowed to contain `revealPane(id:` in CODE: the
    /// notification tap (`FlightdeckAppDelegate.installLaunchWiring`), the
    /// popover row click, and the definition plus its two internal callers
    /// inside `selectNextPaneNeedingAttention()`.
    static let revealPaneAllowlist: Set<String> = [
        "App/FlightdeckAppDelegate.swift",
        "UI/AttentionQueuePopover.swift",
        "Workspace/PaneWorkspace.swift",
    ]

    /// The two files S1.9 names as "outside the rail".
    private static let outsideTheRail = ["App/FlightdeckAppDelegate.swift", "UI/AttentionQueuePopover.swift"]
    /// The rail-side files that must keep `selectPane` semantics and never
    /// reach for `revealPane`.
    private static let insideTheRail = ["UI/ConsoleRootView.swift", "UI/WorkstreamRailView.swift", "App/PaneCommands.swift"]

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/NavigationEntryScanTests.swift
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

    private func file(_ relativePath: String, in files: [ScannedFile]) throws -> ScannedFile {
        try #require(files.first(where: { $0.relativePath == relativePath }), "\(relativePath) not found by the scan")
    }

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    /// Whether `token` occurs in `text` with a non-identifier byte (or the
    /// start of the text) immediately before it.
    private static func containsCall(_ token: String, in text: String) -> Bool {
        let hay = Array(text.utf8)
        let needle = Array(token.utf8)
        guard !needle.isEmpty, hay.count >= needle.count else { return false }
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                if i == 0 || !isIdentifierByte(hay[i - 1]) { return true }
            }
            i += 1
        }
        return false
    }

    private func pathsCalling(_ token: String, in files: [ScannedFile]) -> Set<String> {
        Set(files.filter { Self.containsCall(token, in: $0.stripped) }.map(\.relativePath))
    }

    // MARK: - Anti-vacuity

    /// Fails if the walk finds zero files, if either token no longer
    /// appears ANYWHERE in code (a typo in the token would make every
    /// negative below pass by matching nothing), or if the stripper has
    /// nothing to ignore - the delegate must still name `selectPane` in
    /// prose, since that prose is precisely what a raw scan would misfire
    /// on.
    @Test func theScanFindsBothEntriesInCodeAndProseToIgnore() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        for path in Self.outsideTheRail + Self.insideTheRail {
            _ = try file(path, in: files)
        }

        #expect(!pathsCalling(Self.selectToken, in: files).isEmpty, "\(Self.selectToken) appears nowhere in code - the token searched for may be a typo")
        #expect(!pathsCalling(Self.revealToken, in: files).isEmpty, "\(Self.revealToken) appears nowhere in code - the token searched for may be a typo")

        // The stripper is load-bearing for the negative below: at the head
        // this scan was written against, BOTH outside-the-rail files name
        // `selectPane(id:` in prose only (the delegate explaining why it
        // does not call it, the popover's doc comment likewise), so a scan
        // that stopped stripping comments would misfire on exactly them.
        // Requiring that prose to still be there keeps the premise checkable.
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for path in Self.outsideTheRail {
            let raw = try String(contentsOf: repoRoot.appendingPathComponent("Flightdeck/\(path)"), encoding: .utf8)
            #expect(raw.contains(Self.selectToken), "\(path) no longer mentions \(Self.selectToken) in prose - the comment-insensitivity premise has nothing to check")
        }
    }

    // MARK: - The property, outside the rail

    /// **S1.9, the outside-the-rail half.** Neither the notification tap
    /// nor the popover row may call `selectPane(id:`; each calls
    /// `revealPane(id:` (the paired positive, so a file that calls NEITHER
    /// is also red). Falsifying edit: revert `installLaunchWiring()`'s
    /// `onNotificationTapped` to `workspace.selectPane(id: id)` - this
    /// reddens naming `App/FlightdeckAppDelegate.swift` on both assertions,
    /// and reproduces the live defect `revealPane` fixed (a tapped
    /// notification for a pane in a collapsed workstream selecting something
    /// the rail does not show).
    @Test func theDelegateAndThePopoverRevealAndNeverSelect() throws {
        let files = try scanFlightdeckDirectory()
        for path in Self.outsideTheRail {
            let scanned = try file(path, in: files)
            #expect(!Self.containsCall(Self.selectToken, in: scanned.stripped), "\(path) calls selectPane(id:) - outside the rail, only revealPane(id:) is a navigation entry")
            #expect(Self.containsCall(Self.revealToken, in: scanned.stripped), "\(path) does not call revealPane(id:) at all - the partition's positive half is missing")
        }
    }

    // MARK: - The property, inside the rail

    /// **S1.9, the inside-the-rail half.** The rail click, the rail view
    /// and every `PaneCommands` shortcut keep `selectPane`/`cycleSelection`
    /// semantics ("change selection inside what I am already looking at")
    /// and never call `revealPane(id:`, which at P5.3 will raise a window.
    /// Paired positive: the rail click genuinely calls `selectPane(id:`.
    /// Falsifying edit: change `ConsoleRootView`'s `onSelectPane` to
    /// `workspace.revealPane(id: id)` - reddens naming
    /// `UI/ConsoleRootView.swift` on both assertions.
    @Test func theRailSideSelectsAndNeverReveals() throws {
        let files = try scanFlightdeckDirectory()
        for path in Self.insideTheRail {
            let scanned = try file(path, in: files)
            #expect(!Self.containsCall(Self.revealToken, in: scanned.stripped), "\(path) calls revealPane(id:) directly - a rail-side file's own navigation calls stay selectPane/cycleSelection; the one sanctioned reveal a rail-side file may reach (PaneCommands' Ctrl-Cmd-N, via selectNextPaneNeedingAttention) is by indirection and by design, see this suite's residual limit 1")
        }
        let rail = try file("UI/ConsoleRootView.swift", in: files)
        #expect(Self.containsCall(Self.selectToken, in: rail.stripped), "UI/ConsoleRootView.swift no longer calls selectPane(id:) - the rail's own entry is missing")
    }

    // MARK: - Allowlist equality, both directions

    /// The whole-tree form of the two halves above: every file calling
    /// either entry is on that entry's allowlist, and every allowlist entry
    /// still calls it. A new caller of either anywhere under `Flightdeck/`
    /// (a future sheet, a future command) has to be added here deliberately,
    /// choosing which partition it belongs to. Falsifying edits: the two
    /// above, plus adding `workspace.revealPane(id: ...)` to any file not
    /// listed - `unexpectedReveal` names it.
    @Test func everyCallerOfEitherEntryIsOnItsAllowlist() throws {
        let files = try scanFlightdeckDirectory()
        let selectCallers = pathsCalling(Self.selectToken, in: files)
        let revealCallers = pathsCalling(Self.revealToken, in: files)

        let unexpectedSelect = selectCallers.subtracting(Self.selectPaneAllowlist)
        let staleSelect = Self.selectPaneAllowlist.subtracting(selectCallers)
        let unexpectedReveal = revealCallers.subtracting(Self.revealPaneAllowlist)
        let staleReveal = Self.revealPaneAllowlist.subtracting(revealCallers)

        #expect(unexpectedSelect.isEmpty, "selectPane(id:) caller(s) not on the allowlist: \(unexpectedSelect)")
        #expect(staleSelect.isEmpty, "allowlist entry that no longer calls selectPane(id:): \(staleSelect)")
        #expect(unexpectedReveal.isEmpty, "revealPane(id:) caller(s) not on the allowlist: \(unexpectedReveal)")
        #expect(staleReveal.isEmpty, "allowlist entry that no longer calls revealPane(id:): \(staleReveal)")
    }
}
