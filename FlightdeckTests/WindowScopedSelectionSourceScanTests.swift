import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 2, property A2-P5, replacing Amendment 1's AM-P1 rule
/// inside this same suite file: every window-scoped view reads per-window
/// state, and no view under `Flightdeck/UI/` (nor `App/PaneCommands.swift`)
/// reads a `PaneWorkspace` PROPERTY that is not on a reviewed roster of
/// shared state.
///
/// **Why AM-P1's rule is gone.** AM-P1 forbade two named tokens
/// (`workspace.selectedPaneID`, `workspace.selectedPane`) in files that
/// declared `let windowID: WindowID`. It was green at `53dafa1` while three
/// more instances of the class it existed for shipped
/// (`isProjectChooserPresented`, `isWorktreesSheetPresented`,
/// `pendingWorktreeCloseRequestPaneID`: one global, N windows) and two lay
/// latent (`teardownPrompt`, the close request). Two blindnesses, both
/// closed here: the TOKEN set was an enumeration of two names, and the FILE
/// set never looked at `ProjectChooserSheet`, which declares no `windowID`
/// and holds defect D3.
///
/// **The rule now, in two halves.** (a) The scanned set is every `.swift`
/// under `Flightdeck/UI/` plus `App/PaneCommands.swift`, unconditionally -
/// not "declares the marker". (b) For each file, the distinct
/// receiver-qualified `workspace.<property>` reads (comment-stripped; the
/// byte after the identifier neither an identifier byte nor `(`, so a call
/// is excluded; the byte before `workspace` not an identifier byte, so
/// `paneWorkspace.x` is not a read of `workspace.x`) must be a subset of
/// `roster`, and the union over all files must EQUAL `roster`. Equality in
/// both directions, per AM-2's tightening of S3.4: a token leaving the
/// codebase forces a deliberate roster edit rather than silently shrinking
/// the guarded set.
///
/// **What the roster is and is not.** It is not a classification the scan
/// derives; Amendment 2 section 2.1 records why no scan can tell
/// "presentation" from "model" state. It is a TRIPWIRE: a view that starts
/// reading a `workspace.` property nobody has reviewed fails here until a
/// human adds it with a one-line reason, the `DeleteCallSiteScanTests`
/// allowlist shape. Per-window reads are CALLS (`presentation(inWindow:)`,
/// `presentedPane(inWindow:)`), so they never enter the roster by
/// construction; their liveness is `WindowAccessorLivenessScanTests`'
/// job (AM-P2), deliberately kept separate.
///
/// **Observable boundary: the source text, and nothing more.**
/// `FlightdeckTests` cannot evaluate a SwiftUI `body`, so it cannot see
/// which property a body read. UI tests require a GUI test host.
/// A green here says only that the text contains no off-roster property
/// read and every roster entry is read somewhere. It does NOT say a sheet
/// presents in the window whose flag is true, that a body iterates the
/// value it fetched, or that any call it contains is reached.
///
/// Comment stripping reuses `LaunchWiringSourceScanTests.strippingComments`
/// (`ConsoleRootView.swift:66-67` and `WorkstreamRailView.swift:27-28` name
/// `workspace.selectedPaneID` in doc comments only; a raw scan would count
/// them). Same whole-tree-walk technique as `DeleteCallSiteScanTests`,
/// duplicated per this suite's precedent.
@Suite("Window-scoped view state roster scan (A2-P5)")
struct WindowScopedSelectionSourceScanTests {
    /// The reviewed shared-state roster: every `PaneWorkspace` PROPERTY a
    /// view under the scanned set may read, each with the reason it is
    /// legitimately global. Handed by Amendment 2 section 3.5 as an input
    /// to verify and re-derived against the tree before being typed here
    /// (see the report for the derivation). Growth past
    /// `reviewabilityBudget` is meant to be the moment someone has to
    /// think; raising the budget is the deliberate act.
    static let roster: [String: String] = [
        "attention": "shared sub-model (AttentionCenter); routes hooks for every window",
        "attentionQueue": "shared derived; P5.1 S1.7 makes the queue global by design",
        "attentionUnavailablePaneCount": "shared derived over every pane, for the popover footer",
        "panes": "shared model; the live session list is not per-window",
        "panesNeedingAttention": "shared derived, rail-ordered; drives Ctrl-Cmd-N across windows (P5.1 S1.7)",
        "registry": "shared sub-model (ProjectRegistry)",
        "registryBanners": "shared banner, reviewed global (Amendment 2 section 4.6)",
        "windows": "shared sub-model (WindowRegistry); the per-window facts live inside it",
        "workstreams": "shared sub-model (WorkstreamRegistry)",
        "worktreeSheetNotice": "shared, reviewed global (Amendment 2 section 4.6)",
        "worktrees": "shared sub-model (WorktreeRegistry)",
    ]

    /// Twelve entries is the reviewability budget Amendment 2 sets; a
    /// roster of 51 (calls included) would be a rubber stamp.
    static let reviewabilityBudget = 12

    /// The declaration that makes a file window-scoped, for guard (b).
    ///
    /// **Widened at P5.3 Amendment 3, A3-5 point 2, from
    /// `"let windowID: WindowID"` to `"windowID: WindowID"`.** The literal
    /// `let` excluded `UI/ConsoleWindowRootView.swift`, which declares
    /// `@State private var windowID: WindowID?` (`:33`) and is as
    /// window-scoped as any file in the set - it is the shim that decides
    /// which id a window adopts. Review found the omission; the marker is
    /// the thing that was wrong, not the file. Measured at `f9a3609`: under
    /// the widened marker exactly one file joins the marked set, that one,
    /// taking it from six to seven.
    static let windowScopeMarker = "windowID: WindowID"

    /// The shapes a window-scoped view reads per-window state through.
    /// **Widened from AM-P1's two literal tokens** (`presentedPane(inWindow:`
    /// and `let presentedPaneID:`) to the call SHAPE `(inWindow:` plus the
    /// one stored property. Reason: Amendment 2 adds the marker to four
    /// more files (`ProjectChooserSheet`, `NewWorktreeSheet`,
    /// `WorktreesSheet`, `WorktreeTeardownConfirmation`) that read
    /// per-window state through OTHER accessors (`chooserWorkstreams(inWindow:`,
    /// `presentation(inWindow:`, `presentedTeardownPrompt(inWindow:`) and
    /// never `presentedPane(inWindow:`. Under the old two tokens, guard (b)
    /// would go red the moment those files gained the marker, for a reason
    /// unrelated to the property it guards, which is exactly the red that
    /// gets "fixed" by weakening the guard. This is NOT a weakening: the
    /// guard still requires a per-window read; what widened is the set of
    /// accepted read shapes, not an allowlist of files.
    ///
    /// **Widened again at P5.3 Amendment 3, A3-5 points 1 and 2, in two
    /// ways.**
    ///
    /// 1. `"(inWindow:"` becomes `"inWindow:"`. The leading parenthesis
    ///    required `inWindow` to be the FIRST argument label, so a call
    ///    written `foo(paneID: p, inWindow: windowID)` did not count.
    ///    Measured at `f9a3609`: `UI/WorktreesSheet.swift` contains three
    ///    `inWindow:` occurrences but only ONE `(inWindow:`, so guard (b)
    ///    held for that file through a single helper's call shape
    ///    (`isPromptAlreadyUpInThisWindow`, review finding 8) rather than
    ///    through its three genuine per-window calls at `:121`, `:338` and
    ///    `:359`. Same for `UI/WorktreeTeardownConfirmation.swift`, 3
    ///    against 2. **Not a weakening**: the guard still requires a
    ///    per-window call; what widened is where the label may sit.
    /// 2. `"adoptWindow(presented:"` is added, for
    ///    `UI/ConsoleWindowRootView.swift`, which the widened
    ///    `windowScopeMarker` brings into the marked set. Its reason:
    ///    adopting an id IS the per-window work that shim does; it resolves
    ///    a window's identity and holds nothing else. Without this entry
    ///    guard (b) reddens on that file the moment the marker widens,
    ///    which is a red about the marker and not about the property the
    ///    guard states. Amendment 2's own section 9 step 4 lesson.
    static let perWindowReadShapes = ["inWindow:", "let presentedPaneID:", "adoptWindow(presented:"]

    /// **A3-5 point 3.** The only `workspace.windows.<identifier>` chained
    /// reads a file in the scanned set may contain, each with its reason.
    /// A chained read is invisible to `propertyReads(in:)`, which records
    /// only the first identifier after `workspace.` and so sees
    /// `workspace.windows.keyWindowID` as a read of the roster entry
    /// `windows` (review finding 6b). The reads this exists to refuse are
    /// `keyWindowID`, `frontmostWindowID` and `lastKeyWindowID`: a
    /// window-scoped view resolving "which window" for itself is the
    /// defect class A3-2 rules on, and the answer is that it already has
    /// its own `windowID`.
    static let chainedWindowReadAllowlist: [String: String] = [
        "adopt": "ConsoleWindowRootView's adoption of the NSWindow object it resolved; the registry seam, not a window-resolution read",
        "hostedWorkstreams": "WorkstreamRailView listing what ITS OWN window hosts, by the id it was handed",
    ]

    /// **A3-5 point 3's failure message names these explicitly**, because a
    /// scan that says only "off the allowlist" invites the allowlist to
    /// grow. These are the reads the rule exists to refuse.
    static let refusedChainedWindowReads = ["keyWindowID", "frontmostWindowID", "lastKeyWindowID"]

    struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/WindowScopedSelectionSourceScanTests.swift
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
            results.append(ScannedFile(relativePath: relativePath, raw: raw, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    /// Rule (a): the scanned set, derived from LOCATION, never from a marker.
    static func isInScannedSet(_ relativePath: String) -> Bool {
        relativePath.hasPrefix("UI/") || relativePath == "App/PaneCommands.swift"
    }

    private func scannedSet(in files: [ScannedFile]) -> [ScannedFile] {
        files.filter { Self.isInScannedSet($0.relativePath) }
    }

    /// Guard (b)'s predicate: does this file read per-window state?
    static func readsPerWindowState(_ stripped: String) -> Bool {
        perWindowReadShapes.contains { stripped.contains($0) }
    }

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    /// Every receiver-qualified PROPERTY read `workspace.<identifier>` in
    /// `stripped`, as `(line, identifier)`, in order of appearance. Byte
    /// rule: the byte before `workspace` is not an identifier byte; the byte
    /// after the identifier is neither an identifier byte (already consumed)
    /// nor `(`, so a method call is not a property read. A chained read
    /// `workspace.workstreams.workstreams` yields `workstreams` exactly once.
    static func propertyReads(in stripped: String) -> [(line: Int, token: String)] {
        let hay = Array(stripped.utf8)
        let needle = Array("workspace.".utf8)
        let paren = UInt8(ascii: "(")
        var found: [(line: Int, token: String)] = []
        var line = 1
        var i = 0
        while i < hay.count {
            if hay[i] == UInt8(ascii: "\n") { line += 1 }
            if i + needle.count <= hay.count, hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let beforeOK = i == 0 || !isIdentifierByte(hay[i - 1])
                var j = i + needle.count
                var ident: [UInt8] = []
                while j < hay.count, isIdentifierByte(hay[j]) {
                    ident.append(hay[j])
                    j += 1
                }
                let afterOK = j >= hay.count || hay[j] != paren
                if beforeOK, !ident.isEmpty, afterOK {
                    found.append((line: line, token: String(decoding: ident, as: UTF8.self)))
                }
            }
            i += 1
        }
        return found
    }

    /// **A3-5 point 3's matcher.** Every chained read
    /// `workspace.windows.<identifier>` in `stripped`, as
    /// `(line, identifier)`. Byte rule on BOTH ends, the same shape
    /// `propertyReads(in:)` uses: the byte before `workspace` is not an
    /// identifier byte, so `paneWorkspace.windows.x` is not a read of
    /// `workspace.windows.x`; and the identifier is consumed to its end,
    /// so `keyWindowIDExtra` is reported as `keyWindowIDExtra` rather than
    /// as `keyWindowID`. `workspace.windowsX.y` does not match, because
    /// the needle is the whole `workspace.windows.` chain.
    static func chainedWindowReads(in stripped: String) -> [(line: Int, token: String)] {
        let hay = Array(stripped.utf8)
        let needle = Array("workspace.windows.".utf8)
        var found: [(line: Int, token: String)] = []
        var line = 1
        var i = 0
        while i < hay.count {
            if hay[i] == UInt8(ascii: "\n") { line += 1 }
            if i + needle.count <= hay.count, hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let beforeOK = i == 0 || !isIdentifierByte(hay[i - 1])
                var j = i + needle.count
                var ident: [UInt8] = []
                while j < hay.count, isIdentifierByte(hay[j]) {
                    ident.append(hay[j])
                    j += 1
                }
                if beforeOK, !ident.isEmpty {
                    found.append((line: line, token: String(decoding: ident, as: UTF8.self)))
                }
            }
            i += 1
        }
        return found
    }

    /// **A3-5 point 4's matcher.** Every `inWindow: nil` in `stripped`, by
    /// 1-based line. `visiblePanes(inWindow:)` is the only accessor whose
    /// parameter is Optional, so `visiblePanes(inWindow: nil)` is a read
    /// across EVERY window written as a call - a global read the roster
    /// cannot see, because the roster records properties and this is a
    /// call. Byte rule at the end only: the byte after `nil` must not be
    /// an identifier byte, so `inWindow: nilable` is not a match. Any
    /// amount of horizontal whitespace after the colon is accepted,
    /// including none.
    static func nilWindowReads(in stripped: String) -> [Int] {
        let hay = Array(stripped.utf8)
        let label = Array("inWindow:".utf8)
        let nilBytes = Array("nil".utf8)
        let space = UInt8(ascii: " ")
        let tab = UInt8(ascii: "\t")
        var found: [Int] = []
        var line = 1
        var i = 0
        while i < hay.count {
            if hay[i] == UInt8(ascii: "\n") { line += 1 }
            if i + label.count <= hay.count, hay[i] == label[0], Array(hay[i..<(i + label.count)]) == label {
                var j = i + label.count
                while j < hay.count, hay[j] == space || hay[j] == tab { j += 1 }
                if j + nilBytes.count <= hay.count, Array(hay[j..<(j + nilBytes.count)]) == nilBytes {
                    let after = j + nilBytes.count
                    if after >= hay.count || !isIdentifierByte(hay[after]) { found.append(line) }
                }
            }
            i += 1
        }
        return found
    }

    // MARK: - Anti-vacuity (a): the scanned set is derived by location and holds the named files

    /// A moved `UI/` folder, a renamed `PaneCommands.swift`, or a walk that
    /// stopped recursing would empty or shrink the scanned set and let the
    /// roster properties below pass on nothing. This names the three files
    /// Amendment 2 says must be in the set, including the one AM-P1's
    /// marker-derived set never looked at (`ProjectChooserSheet`).
    @Test func theScannedSetContainsTheThreeNamedFiles() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        let scanned = scannedSet(in: files).map(\.relativePath)
        try #require(!scanned.isEmpty, "the scanned set is empty - UI/ or App/PaneCommands.swift has moved and every property below would pass on nothing")
        #expect(scanned.contains("UI/ConsoleRootView.swift"), "scanned set lacks UI/ConsoleRootView.swift: \(scanned)")
        #expect(scanned.contains("UI/ProjectChooserSheet.swift"), "scanned set lacks UI/ProjectChooserSheet.swift, the file AM-P1's derivation never saw: \(scanned)")
        #expect(scanned.contains("App/PaneCommands.swift"), "scanned set lacks App/PaneCommands.swift: \(scanned)")
        #expect(!scanned.contains("App/FlightdeckAppDelegate.swift"), "the scanned set is UI/ plus PaneCommands only; the delegate is not a view: \(scanned)")

        let marked = scannedSet(in: files).filter { $0.stripped.contains(Self.windowScopeMarker) }.map(\.relativePath)
        try #require(!marked.isEmpty, "no scanned file declares `\(Self.windowScopeMarker)` in code - guard (b) would pass on an empty set")
        #expect(marked.contains("UI/ConsoleRootView.swift"), "UI/ConsoleRootView.swift no longer declares the marker; marked: \(marked)")
        #expect(marked.contains("UI/WorkstreamRailView.swift"), "UI/WorkstreamRailView.swift no longer declares the marker; marked: \(marked)")
        // Row A3-R17 (A3-5 point 2): the widened marker's whole point. Under
        // the old literal `let windowID: WindowID` this file was outside
        // guard (b) despite declaring `@State private var windowID: WindowID?`
        // and being the shim that decides which id a window adopts.
        #expect(marked.contains("UI/ConsoleWindowRootView.swift"), "UI/ConsoleWindowRootView.swift is not in the marked set - the window-scope marker has narrowed back to a `let`-only literal and the adoption shim is unguarded again; marked: \(marked)")
        // **The widened marker and guard (b) are OBSERVED firing together**
        // (probe PR-A3-3, run at `bd05f0d`): adding a bare
        // `@State private var windowID: WindowID?` to `UI/EmptyPaneView.swift`
        // and nothing else reddened
        // `everyWindowScopedViewReadsPerWindowState` with
        // `rendersNothingPerWindow -> ["UI/EmptyPaneView.swift"]`. Under the
        // OLD `let`-only marker that same edit was silently green, which is
        // the whole reason the marker widened.
    }

    // MARK: - Anti-vacuity (b): each window-scoped view actually reads per-window state

    /// A window-scoped view that reads NEITHER an off-roster global NOR any
    /// per-window accessor would pass the roster properties while rendering
    /// nothing per window. Every file in the scanned set that declares the
    /// marker must contain one of `perWindowReadShapes` (see that constant
    /// for why the accepted shapes were widened from AM-P1's two tokens).
    /// Production edit that makes it fail: delete every `(inWindow:` call
    /// from `WorkstreamRailView` (and its `let presentedPaneID:`) without
    /// removing its `windowID`.
    @Test func everyWindowScopedViewReadsPerWindowState() throws {
        let files = try scanFlightdeckDirectory()
        let marked = scannedSet(in: files).filter { $0.stripped.contains(Self.windowScopeMarker) }
        try #require(!marked.isEmpty, "no window-scoped files derived - this guard would pass vacuously")

        let rendersNothingPerWindow = marked.filter { !Self.readsPerWindowState($0.stripped) }.map(\.relativePath)
        #expect(rendersNothingPerWindow.isEmpty, "window-scoped view(s) that declare `\(Self.windowScopeMarker)` but read no per-window state (none of \(Self.perWindowReadShapes)): \(rendersNothingPerWindow)")
    }

    /// Guard (b)'s predicate over literal text: a call through any
    /// `(inWindow:` accessor passes, the stored `presentedPaneID` passes, and
    /// a file whose only qualified read is the per-WORKSTREAM call fails.
    @Test func thePerWindowReadPredicateAcceptsAnyInWindowCallAndRejectsAPerWorkstreamOne() {
        #expect(Self.readsPerWindowState("let p = workspace.presentation(inWindow: windowID)"))
        #expect(Self.readsPerWindowState("ForEach(workspace.chooserWorkstreams(inWindow: windowID)) { _ in }"))
        #expect(Self.readsPerWindowState("    let presentedPaneID: PaneID?"))
        #expect(!Self.readsPerWindowState("let id = workspace.selectedPane(inWorkstream: w)"), "a per-workstream call is not a per-window read")
        #expect(!Self.readsPerWindowState("let id = workspace.selectedPaneID"), "a global read is not a per-window read")

        // A3-5 point 1: the widened shape. A trailing `inWindow:` label now
        // counts, which is what makes guard (b) hold for WorktreesSheet
        // through its three genuine per-window calls rather than through
        // one helper's call shape (review finding 8).
        #expect(Self.readsPerWindowState("workspace.presentTeardownPrompt(paneID: p, record: r, inWindow: windowID)"), "a trailing inWindow: label is a per-window read; the shape list has narrowed back to first-label-only")
        #expect(Self.readsPerWindowState("workspace.performTeardown(worktreeID: id, authorization: a, inWindow: windowID)"))
        // A3-5 point 2: the adoption shim's accepted shape.
        #expect(Self.readsPerWindowState("let id = workspace.adoptWindow(presented: presentedID)"), "adopting an id is ConsoleWindowRootView's per-window work; the shape list no longer accepts it")
        // Still rejected, so the widening did not turn the predicate into
        // "contains the letters inWindow anywhere useful".
        #expect(!Self.readsPerWindowState("let id = workspace.selectedPane(inWorkstream: w)"), "a per-workstream call became a per-window read under the widened shapes")
        #expect(!Self.readsPerWindowState("let n = workspace.panes.count"), "an unrelated global read became a per-window read under the widened shapes")
    }

    // MARK: - A3-5 point 3: no window-scoped view resolves "which window" itself

    /// **A3-5 point 3, rows A3-R14 and A3-R16.** A view in the scanned set
    /// may not reach through `workspace.windows` to a fact it has no
    /// business resolving. `propertyReads(in:)` records only the first
    /// identifier after `workspace.`, so `workspace.windows.keyWindowID`
    /// reads to the roster as the allowed entry `windows` and the roster
    /// tripwire never fires (review finding 6b). Every chained read must
    /// be on a two-entry allowlist, each with a reviewed reason.
    ///
    /// Production edit that makes it fail: replace
    /// `ConsoleWindowRootView`'s own `windowID` with
    /// `workspace.windows.keyWindowID` at any read site in `UI/` - the
    /// offender list gains that file, line and token.
    ///
    /// **Green at `f9a3609` for want of a subject**: measured, the scanned
    /// set contains exactly the two allowed chains today (`adopt` at
    /// `UI/ConsoleWindowRootView.swift:41`, `hostedWorkstreams` at
    /// `UI/WorkstreamRailView.swift:53`).
    ///
    /// **OBSERVED FIRING, not merely documented** (probe PR-A3-1, run at
    /// `bd05f0d`). Changing `ConsoleRootView.swift:242` to
    /// `pendingCloseRequest(inWindow: workspace.windows.keyWindowID ?? windowID)`
    /// reddened this rule with `offenders ->
    /// ["UI/ConsoleRootView.swift:242 workspace.windows.keyWindowID"]`. That
    /// matters here specifically: the chained read is the blindness review
    /// identified as the defect class A2-P5 exists for, and a rule nobody
    /// has seen fire is the state this project keeps getting burned by.
    @Test func noViewResolvesAWindowThroughTheRegistryChain() throws {
        let files = try scanFlightdeckDirectory()
        let scanned = scannedSet(in: files)
        try #require(!scanned.isEmpty, "the scanned set is empty - this rule would pass vacuously")

        var all: [String] = []
        var offenders: [String] = []
        for file in scanned {
            for read in Self.chainedWindowReads(in: file.stripped) {
                all.append("\(file.relativePath):\(read.line) \(read.token)")
                if Self.chainedWindowReadAllowlist[read.token] == nil {
                    offenders.append("\(file.relativePath):\(read.line) workspace.windows.\(read.token)")
                }
            }
        }
        // Anti-vacuity: the matcher finds the chains that ARE there, so a
        // matcher that matched nothing could not pass this rule silently.
        try #require(!all.isEmpty, "no workspace.windows.<x> chain found anywhere in the scanned set - the matcher or the receiver name has drifted and the rule below would pass on nothing")

        #expect(offenders.isEmpty, "a window-scoped view reaches through workspace.windows to resolve a fact it must not (the reads this refuses are \(Self.refusedChainedWindowReads); a view already has its own windowID): \(offenders)")
    }

    /// **Row A3-R16, the mandatory trailing-junk row for the chained-read
    /// matcher.** `workspace.windowsX.keyWindowID` is not a `windows`
    /// chain; `workspace.windows.keyWindowIDExtra` is a distinct
    /// identifier and must be reported as `keyWindowIDExtra`, not as
    /// `keyWindowID`; `paneWorkspace.windows.adopt(` has an identifier
    /// byte before `workspace`; a comment-only chain is stripped.
    ///
    /// **No production edit can make this fail**; it is the matcher's own
    /// self-test. The regressions it pins: dropping the byte-before rule
    /// reddens the `paneWorkspace.` case; stopping at a fixed length
    /// instead of consuming the identifier reddens the `Extra` case;
    /// scanning `raw` instead of `stripped` reddens the comment case.
    @Test func theChainedReadMatcherRejectsItsTrailingJunkNeighbours() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            let a = workspace.windows.keyWindowID
            let b = workspace.windowsX.keyWindowID
            let c = workspace.windows.keyWindowIDExtra
            let d = paneWorkspace.windows.adopt(window, as: id)
            let e = workspace.windows.hostedWorkstreams(in: windowID)
            // workspace.windows.frontmostWindowID in a comment
            """)
        let reads = Self.chainedWindowReads(in: sample).map { "\($0.line):\($0.token)" }
        #expect(reads == ["1:keyWindowID", "3:keyWindowIDExtra", "5:hostedWorkstreams"], "got \(reads)")
    }

    // MARK: - A3-5 point 4: no global read written as a call

    /// **A3-5 point 4, row A3-R18.** No file in the scanned set passes a
    /// literal `nil` to an `inWindow:` accessor. `visiblePanes(inWindow:)`
    /// is the only accessor whose parameter is Optional
    /// (`PaneWorkspace.swift:1726`), so `visiblePanes(inWindow: nil)` is a
    /// read across every window - a global read the roster cannot see,
    /// because the roster records properties and this is a call.
    ///
    /// Production edit that makes it fail: change any
    /// `workspace.visiblePanes(inWindow: windowID)` in `UI/` to
    /// `workspace.visiblePanes(inWindow: nil)` - the offender list gains
    /// that file and line.
    ///
    /// **Green at `f9a3609`, and it closes a blindness with no current
    /// instance**: measured, zero occurrences anywhere under `Flightdeck/`
    /// (the one occurrence in the tree is `PaneWorkspaceTests.swift:579`,
    /// which is not in the scanned set and is a deliberate model-level
    /// read). Unproven until the probe in this slice's report runs.
    @Test func noViewReadsEveryWindowByPassingNil() throws {
        let files = try scanFlightdeckDirectory()
        let scanned = scannedSet(in: files)
        try #require(!scanned.isEmpty, "the scanned set is empty - this rule would pass vacuously")

        var offenders: [String] = []
        var perWindowCallSites = 0
        for file in scanned {
            for line in Self.nilWindowReads(in: file.stripped) {
                offenders.append("\(file.relativePath):\(line)")
            }
            perWindowCallSites += file.stripped.components(separatedBy: "inWindow:").count - 1
        }
        // Anti-vacuity: `inWindow:` call sites exist to pass nil AT, so a
        // scanned set that had stopped containing them would make the
        // negative below meaningless.
        try #require(perWindowCallSites > 0, "no inWindow: call site anywhere in the scanned set - there is nothing for this rule to be about")

        #expect(offenders.isEmpty, "a window-scoped view reads across EVERY window by passing a literal nil to an inWindow: accessor, which is a global read written as a call and invisible to the roster: \(offenders)")
    }

    /// **The `inWindow: nil` matcher's trailing-junk row.** A bare nil
    /// matches with or without the space; `nilable` does not (the byte
    /// after must not be an identifier byte); a real window id does not; a
    /// comment-only mention is stripped; and a per-WORKSTREAM nil is not
    /// an `inWindow:` nil.
    ///
    /// **No production edit can make this fail**; it is the matcher's own
    /// self-test. The regressions it pins: dropping the byte-after rule
    /// reddens the `nilable` case; matching the bare token `nil` anywhere
    /// reddens the `inWorkstream:` case.
    @Test func theNilWindowReadMatcherRejectsItsTrailingJunkNeighbours() {
        #expect(Self.nilWindowReads(in: "let p = workspace.visiblePanes(inWindow: nil)") == [1])
        #expect(Self.nilWindowReads(in: "let p = workspace.visiblePanes(inWindow:nil)") == [1], "no space after the colon is still a literal nil")
        #expect(Self.nilWindowReads(in: "let p = workspace.visiblePanes(inWindow: nilable)").isEmpty, "nilable is a different identifier")
        #expect(Self.nilWindowReads(in: "let p = workspace.visiblePanes(inWindow: windowID)").isEmpty)
        #expect(Self.nilWindowReads(in: "let p = workspace.selectedPane(inWorkstream: nil)").isEmpty, "a per-workstream nil is not an inWindow: nil")
        #expect(Self.nilWindowReads(in: LaunchWiringSourceScanTests.strippingComments("// visiblePanes(inWindow: nil) in a comment")).isEmpty, "a comment-only mention was matched - the input is not comment-stripped")
    }

    // MARK: - Anti-vacuity (c): the matcher, over literal text

    /// Exactly the property reads match, once each: a global id read, an
    /// optional-chained session read, a chained sub-model read (as
    /// `workstreams`, once), and a read at end of input. NOT matched: a
    /// method call (`(` byte), a per-window accessor call, a different
    /// receiver whose name merely ends in `workspace`, and a comment-only
    /// mention (stripped before matching).
    @Test func theMatcherCatchesPropertyReadsAndNotCallsOrProse() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            let a = workspace.selectedPaneID
            if let s = workspace.selectedPane?.id {
            ForEach(workspace.workstreams.workstreams) { _ in }
            let c = workspace.selectedPane(inWorkstream: w)
            let p = workspace.presentation(inWindow: id)
            let d = paneWorkspace.panes
            // workspace.teardownPrompt in a comment
            workspace.attention
            """)
        let reads = Self.propertyReads(in: sample)
        let asStrings = reads.map { "\($0.line):\($0.token)" }
        #expect(asStrings == ["1:selectedPaneID", "2:selectedPane", "3:workstreams", "8:attention"], "got \(asStrings)")
    }

    // MARK: - The properties

    /// **T-A2-P5 (the tripwire).** No file in the scanned set reads a
    /// `workspace.<property>` that is not on `roster`. Two falsifying
    /// edits, deliberately not merged: (1) after A2-4 lands, add
    /// `workspace.selectedPaneID` anywhere in `PaneCommands` -
    /// `offRoster` gains `App/PaneCommands.swift:<line> selectedPaneID`;
    /// (2) add a new global `var isFooSheetPresented` to `PaneWorkspace`
    /// and read it from `ConsoleRootView` - `offRoster` gains that token.
    /// The second is the edit AM-P1 could never see, and it is the point.
    /// **RED at `53dafa1` by design**: production reads eight off-roster
    /// tokens today (`isProjectChooserPresented`,
    /// `projectChooserTargetWorkstreamID`, `isNewWorktreeSheetPresented`,
    /// `isWorktreesSheetPresented`, `pendingWorktreeCloseRequestPaneID`,
    /// `teardownPrompt`, `selectedPane`, `selectedPaneID`), which ARE
    /// defects D1, D3, the two latent instances, and A2-4's menu targeting.
    @Test func noViewReadsAWorkspacePropertyOffTheRoster() throws {
        let files = try scanFlightdeckDirectory()
        let scanned = scannedSet(in: files)
        try #require(!scanned.isEmpty, "the scanned set is empty - this property would pass vacuously")

        var offRoster: [String] = []
        for file in scanned {
            for read in Self.propertyReads(in: file.stripped) where Self.roster[read.token] == nil {
                offRoster.append("\(file.relativePath):\(read.line) \(read.token)")
            }
        }
        #expect(offRoster.isEmpty, "view(s) read a PaneWorkspace property that is not on the reviewed shared-state roster - either it is per-window state that must move (Amendment 2 A2-1) or it needs a roster entry with a reason: \(offRoster)")
    }

    /// **T-A2-P5, the other direction of equality.** Every roster entry is
    /// read by at least one file in the scanned set, so a token leaving the
    /// codebase forces a deliberate roster edit rather than leaving a stale
    /// entry that would later admit a same-named global for free.
    /// Falsifying edit (after the fix): delete the `workspace.commandTargetPane`
    /// binding from `PaneCommands` - `unread` gains `commandTargetPane`.
    /// **RED at `53dafa1` by design**: `commandTargetPane` does not exist
    /// yet (A2-4), so the roster names one token nothing reads.
    @Test func everyRosterEntryIsReadBySomeView() throws {
        let files = try scanFlightdeckDirectory()
        let scanned = scannedSet(in: files)
        try #require(!scanned.isEmpty, "the scanned set is empty - this property would pass vacuously")

        var union: Set<String> = []
        for file in scanned {
            for read in Self.propertyReads(in: file.stripped) { union.insert(read.token) }
        }
        try #require(!union.isEmpty, "no workspace.<property> read found in any scanned file - the matcher or the receiver name has drifted and both roster properties would be meaningless")

        let unread = Set(Self.roster.keys).subtracting(union).sorted()
        #expect(unread.isEmpty, "roster entries no view reads - remove them, or the roster silently admits a future same-named global: \(unread)")
    }

    /// The roster stays within the reviewability budget. Falsifying edit:
    /// add a thirteenth entry without raising `reviewabilityBudget`.
    @Test func theRosterIsWithinTheReviewabilityBudget() {
        #expect(Self.roster.count <= Self.reviewabilityBudget, "roster has \(Self.roster.count) entries, over the budget of \(Self.reviewabilityBudget) - growth past it is the moment someone has to think, and raising the budget is the deliberate act")
    }
}
