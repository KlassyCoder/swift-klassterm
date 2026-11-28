import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 1, property AM-P2: no `(inWindow:)` accessor on
/// `PaneWorkspace` is production-dead. Derived on BOTH sides: every
/// declaration matching `func <name>(inWindow` in
/// `Flightdeck/Workspace/PaneWorkspace.swift` must either have its call
/// shape in another production file, or be an explicit inner node whose
/// live outer accessor consumes it. A P5.4 accessor is covered
/// automatically.
///
/// **This is the amendment's headline enforcement**, and the class it
/// catches is the one this project has now shipped six times: an accessor
/// built for exactly one purpose (`presentedPane(inWindow:)`, so that a
/// window renders its own pane rather than the global one) with zero
/// callers outside the file that declares it, while a model-level test of
/// that accessor stayed green. This scan would have failed at `d5adeac`,
/// before the implementer wrote a line.
///
/// **Observable boundary: the source text.** `FlightdeckTests` cannot
/// evaluate a SwiftUI `body`, and `FlightdeckUITests` cannot run on the
/// headless build server, so the call graph is only observable as text. The
/// scan says an external call shape exists, plus an allowlisted outer body
/// calls its inner accessor; it does not say the calls are reached or their
/// results are rendered. Do not read more into a green than that.
///
/// **`private`/`fileprivate` declarations are excluded from the left side,
/// a deviation from Amendment 1's literal wording**, which says "every
/// declaration". A private function cannot have a caller in another file
/// by construction, so including one would be a permanent red that names
/// nothing actionable. The dodge this opens (marking a dead accessor
/// `private` to drop it from the scan) is closed by the anti-vacuity
/// guard, which requires both legacy terminal accessors and both mixed
/// runtime accessors to be in the derived set.
///
/// **Correction, P5.3 Amendment 3, A3-5 point 6.** This paragraph used to
/// justify the exclusion with a worked example,
/// "`private func presentedWorkstream(inWindow:)`, a helper of
/// `presentedPane(inWindow:)`". That was false in both particulars and is
/// removed rather than supplemented. Measured at `f9a3609`:
/// `presentedWorkstream(inWindow:)` is declared non-private at
/// `PaneWorkspace.swift:1750` and has two cross-file callers
/// (`NewWorktreeSheet.swift:66`, `ProjectChooserSheet.swift:88`), so it is
/// squarely IN the derived set and passes on its own merits; and
/// `PaneWorkspace` declares **no** `private func <name>(inWindow`
/// whatsoever today, so the exclusion currently has no subject at all. It
/// is kept for the next private helper, not for a present one.
///
/// **Known limit: the domain is FIRST-LABEL ONLY** (P5.3 Amendment 3,
/// section 2.2, and the matcher self-test below pins it deliberately).
/// The declaration matcher is `func\s+(<name>)\s*\(\s*inWindow`, so an
/// accessor that takes `inWindow:` in any position but the first is
/// outside this scan entirely. Measured at `f9a3609`: 11 declarations
/// match the first-label shape, 16 declaration lines mention `inWindow`
/// anywhere, so **5 are outside** - and those five are exactly the
/// windowed teardown functions (`presentTeardownPrompt`,
/// `prepareWorktreeTeardownPrompt` twice, `closeDecision`,
/// `performTeardown`), the set whose un-windowed siblings shipped
/// production-dead. This scan was structurally blind to all of them.
/// **Recorded, not closed.** Widening it needs a use-side matcher that
/// can see `foo(a:, b:, inWindow:)` across line breaks, plus an allowlist
/// for the two windowed functions whose only callers are intra-file
/// (`presentTeardownPrompt(paneID:record:inWindow:)`, called from the two
/// `prepare` overloads and `performTeardown`;
/// `prepareWorktreeTeardownPrompt(forPaneClosing:inWindow:)`, called only
/// from `closeDecision`). Two allowlist entries on a scan whose whole
/// value is being enumeration-free is the wrong trade; the dead-overload
/// class is closed instead by A3-P3 (`FabricatedWindowIDScanTests`).
///
/// Comment stripping reuses `LaunchWiringSourceScanTests.strippingComments`
/// on BOTH sides so a prose mention cannot count as a caller. Same
/// whole-tree-walk technique as `DeleteCallSiteScanTests`, duplicated per
/// this suite's precedent.
@Suite("PaneWorkspace (inWindow:) accessor liveness scan (AM-P2)")
struct WindowAccessorLivenessScanTests {
    static let declaringFile = "Workspace/PaneWorkspace.swift"

    /// Accessors whose view reaches them through another accessor that has an
    /// outside caller. The terminal entries use their mixed-runtime
    /// counterparts. Each entry names that outer accessor, and
    /// `theLivenessAllowlistIsReachedThroughALiveAccessor` fails if the outer
    /// accessor itself goes dead or stops consuming the legacy accessor.
    static let reachedThrough: [String: String] = [
        "visiblePanes(inWindow:)": "visiblePaneRuntimes(inWindow:)",
        "presentedPane(inWindow:)": "presentedRuntime(inWindow:)",
        // Pane Actions slice 7: the header's "Aa" menu reads the window's
        // override through `displayProfileChoices(inWindow:)`.
        "displayProfileID(inWindow:)": "displayProfileChoices(inWindow:)",
    ]

    private struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/WindowAccessorLivenessScanTests.swift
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
        return results
    }

    /// Every non-private `func <name>(inWindow` declared in `stripped`,
    /// returned as `"<name>(inWindow:)"`, in declaration order, deduplicated.
    /// The `private`/`fileprivate` exclusion looks only at the declaration's
    /// own line, which is where Swift puts access modifiers.
    static func declaredAccessors(in stripped: String) -> [String] {
        var names: [String] = []
        for line in stripped.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            guard let range = text.range(of: #"func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*inWindow"#, options: .regularExpression) else { continue }
            let prefix = text[..<range.lowerBound]
            if prefix.contains("private") { continue } // covers `private` and `fileprivate`
            let match = String(text[range])
            let afterFunc = match.dropFirst("func".count).drop(while: { $0 == " " || $0 == "\t" })
            let name = String(afterFunc.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
            let key = "\(name)(inWindow:)"
            if !names.contains(key) { names.append(key) }
        }
        return names
    }

    /// The call shape a caller of `"<name>(inWindow:)"` writes.
    static func callShape(of accessor: String) -> String {
        String(accessor.dropLast()) // "<name>(inWindow:)" -> "<name>(inWindow:"
    }

    // MARK: - Anti-vacuity: the derived declaration set

    /// A rename of the declaring file, of the `inWindow` label, or a
    /// `private` slapped onto a legacy or mixed runtime accessor all empty or
    /// shrink the left side; each must fail loudly here rather than let the
    /// property below pass on nothing. Production edit that makes this fail:
    /// remove or privatize any of the four required accessor declarations.
    @Test func theDerivedDeclarationSetContainsLegacyAndRuntimeAccessors() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }), "\(Self.declaringFile) not found by the scan")

        let declared = Self.declaredAccessors(in: declaring.stripped)
        try #require(!declared.isEmpty, "\(Self.declaringFile) declares no non-private `func <name>(inWindow` - the label was renamed and the property below would pass on an empty set")
        #expect(declared.contains("presentedPane(inWindow:)"), "presentedPane(inWindow:) is no longer a non-private declaration in \(Self.declaringFile); derived: \(declared)")
        #expect(declared.contains("visiblePanes(inWindow:)"), "visiblePanes(inWindow:) is no longer a non-private declaration in \(Self.declaringFile); derived: \(declared)")
        #expect(declared.contains("presentedRuntime(inWindow:)"), "presentedRuntime(inWindow:) is no longer a non-private declaration in \(Self.declaringFile); derived: \(declared)")
        #expect(declared.contains("visiblePaneRuntimes(inWindow:)"), "visiblePaneRuntimes(inWindow:) is no longer a non-private declaration in \(Self.declaringFile); derived: \(declared)")
    }

    /// The declaration matcher itself, over literal text: catches the
    /// plain, `@MainActor`-prefixed, and `nonisolated` forms; ignores a
    /// `private` and a `fileprivate` one; ignores a function whose FIRST
    /// label is not `inWindow`; and, because the input is comment-stripped
    /// first, ignores a declaration that exists only in prose.
    @Test func theDeclarationMatcherCatchesNonPrivateAccessorsOnly() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            func visiblePanes(inWindow id: WindowID?) -> [PaneSession] {
            private func presentedWorkstream(inWindow id: WindowID) -> WorkstreamID? {
            fileprivate func hidden(inWindow id: WindowID) {}
            @MainActor func presentedPane(inWindow id: WindowID) -> PaneSession? {
            func visiblePaneRuntimes(inWindow id: WindowID?) -> [PaneRuntime] {
            func presentedRuntime(inWindow id: WindowID) -> PaneRuntime? {
            nonisolated func other(inWindow: WindowID) {}
            func selectPane(id: PaneID, inWindow w: WindowID) {}
            /// func documented(inWindow id: WindowID)
            """)
        #expect(Self.declaredAccessors(in: sample) == [
            "visiblePanes(inWindow:)",
            "presentedPane(inWindow:)",
            "visiblePaneRuntimes(inWindow:)",
            "presentedRuntime(inWindow:)",
            "other(inWindow:)",
        ])
    }

    /// **Green by design scanner self-test.** A comment-only legacy call is
    /// removed while the mixed-runtime code call survives. Production edit
    /// that makes this fail: none; it fails if the shared comment stripper
    /// stops protecting this scan from prose callers.
    @Test func theStripperRejectsACommentCallerAndKeepsTheRuntimeCaller() {
        let fixture = """
            // workspace.visiblePanes(inWindow: windowID)
            let runtimes = workspace.visiblePaneRuntimes(inWindow: windowID)
            """
        let stripped = LaunchWiringSourceScanTests.strippingComments(fixture)
        #expect(!stripped.contains("visiblePanes(inWindow:"))
        #expect(stripped.contains("visiblePaneRuntimes(inWindow:"))
    }

    // MARK: - The property

    /// **T-AM-P2.** Every non-private `(inWindow:)` accessor declared on
    /// `PaneWorkspace` is called, in CODE, from at least one other file under
    /// `Flightdeck/`, unless its explicit graph edge is checked below.
    /// Falsifying edit: delete the `presentedRuntime(inWindow:)` read from
    /// `ConsoleRootView` - `deadAccessors` gains
    /// `"presentedRuntime(inWindow:)"`.
    @Test func noInWindowAccessorOnPaneWorkspaceIsProductionDead() throws {
        let files = try scanFlightdeckDirectory()
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }), "\(Self.declaringFile) not found by the scan")
        let declared = Self.declaredAccessors(in: declaring.stripped)
        try #require(!declared.isEmpty, "no accessors derived - this guard would pass vacuously")

        let otherFiles = files.filter { $0.relativePath != Self.declaringFile }
        try #require(!otherFiles.isEmpty, "no files other than \(Self.declaringFile) were scanned - every accessor would read as dead for the wrong reason")

        let deadAccessors = declared.filter { accessor in
            if Self.reachedThrough[accessor] != nil { return false }
            let shape = Self.callShape(of: accessor)
            return !otherFiles.contains(where: { $0.stripped.contains(shape) })
        }
        #expect(deadAccessors.isEmpty, "PaneWorkspace (inWindow:) accessor(s) with no caller in the CODE of any other file under Flightdeck/ - built for a view that does not use them: \(deadAccessors)")
    }

    /// The allowlist above is honest only while each outer accessor is
    /// itself called from another file AND its body calls the inner one.
    /// Falsifying edit: drop a view's mixed-runtime accessor call, or stop a
    /// mixed-runtime accessor consuming its paired legacy terminal accessor.
    @Test func theLivenessAllowlistIsReachedThroughALiveAccessor() throws {
        let files = try scanFlightdeckDirectory()
        let declaring = try #require(files.first(where: { $0.relativePath == Self.declaringFile }))
        let otherFiles = files.filter { $0.relativePath != Self.declaringFile }
        for (inner, outer) in Self.reachedThrough {
            #expect(otherFiles.contains(where: { $0.stripped.contains(Self.callShape(of: outer)) }), "\(outer) has no caller outside \(Self.declaringFile), so it cannot keep \(inner) alive")
            let outerName = String(outer.prefix(while: { $0 != "(" }))
            let body = try #require(SessionTitleScanSupport.functionBody(named: outerName, in: declaring.stripped), "\(outer) is not declared in \(Self.declaringFile)")
            #expect(body.contains(Self.callShape(of: inner)), "\(outer) no longer calls \(inner)")
        }
    }
}
