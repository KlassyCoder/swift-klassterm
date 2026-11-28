import Foundation
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, slice A: safety property SP-13
/// ("one workstream picker, and it is a menu") and matrix row A1.
///
/// Before slice A the two sheets each carried their own segmented
/// workstream picker, and the second copy's comment said it "mirrors ...
/// exactly": two copies kept equal by a comment. SP-13 makes it one view,
/// `UI/WorkstreamPicker.swift`, and this scan keeps it one.
///
/// **What this scan cannot do, stated so it is not over-trusted.** It reads
/// source text. It proves the tokens are present in the right file and
/// absent from the wrong ones; it does not prove the pop-up renders or that
/// VoiceOver reads "Workstream" (U-1); that is manual row MP-A1. What the
/// sheets pass to the picker (the window's hosted list, the clamped
/// selection) and how the picker renders its rows (the computed labels, an
/// `Optional` tag, the modifier chain on the `Picker`) are pinned by the
/// span-scoped scans in `WorkstreamPickerWiringScanTests`.
/// `PaneWorkspaceChooserWorkstreamsTests` covers the accessor
/// `chooserWorkstreams(inWindow:)` and the static clamp, NOT the sheets'
/// call sites: a sheet passing the unfiltered registry would leave it
/// green.
///
/// Same whole-tree walk and comment stripping as
/// `CLIChooserReachabilityScanTests` (`#filePath` resolved back to the real
/// checkout, `LaunchWiringSourceScanTests.strippingComments`), so prose in
/// a doc comment about the old segmented picker is never read as code.
///
/// **RED by design at the test-first commit:** the placeholder
/// `WorkstreamPicker` renders `EmptyView()`, and both sheets still inline
/// their own segmented `Picker("Workstream", ...)`.
@Suite("Workstream picker scan (slice A, SP-13, row A1)")
struct WorkstreamPickerScanTests {

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    static let pickerPath = "UI/WorkstreamPicker.swift"
    static let chooserSheetPath = "UI/ProjectChooserSheet.swift"
    static let worktreeSheetPath = "UI/NewWorktreeSheet.swift"
    static let cliChooserPath = "UI/CLIChooser.swift"
    static let projectSettingsPath = "UI/ProjectSettingsView.swift"
    static let mcpSettingsPath = "UI/MCPServerSettingsView.swift"

    /// The workstream picker's own opening token. Includes the closing
    /// quote, so a `Picker("Workstreams"` elsewhere would not match.
    static let workstreamPickerToken = "Picker(\"Workstream\""
    static let segmentedToken = ".pickerStyle(.segmented)"

    // MARK: - The walk, with its anti-vacuity guards

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/WorkstreamPickerScanTests.swift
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
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        let sorted = results.sorted { $0.relativePath < $1.relativePath }

        // Anti-vacuity: an empty or partial walk would make every
        // "exactly this file" and "no other file" assertion below pass or
        // fail for the wrong reason.
        try #require(sorted.count >= 30, "scanned only \(sorted.count) files; expected the whole Flightdeck/ tree")
        let paths = Set(sorted.map(\.relativePath))
        for required in [Self.pickerPath, Self.chooserSheetPath, Self.worktreeSheetPath, Self.cliChooserPath, Self.projectSettingsPath, Self.mcpSettingsPath] {
            try #require(paths.contains(required), "\(required) is not in the tree, so assertions about it would be vacuous")
        }
        return sorted
    }

    private func file(_ relativePath: String, in files: [ScannedFile]) throws -> ScannedFile {
        try #require(files.first(where: { $0.relativePath == relativePath }), "\(relativePath) not found by the scan")
    }

    // MARK: - SP-13: one picker, and it is a menu

    /// **SP-13 and row A1.** Exactly one file in `Flightdeck/` opens a
    /// `Picker("Workstream"`, and it is `UI/WorkstreamPicker.swift`. That
    /// file styles it `.pickerStyle(.menu)`, never `.segmented`, hides the
    /// picker's own label, and carries both the visible adjacent
    /// `Text("Workstream:")` and `.accessibilityLabel("Workstream")`
    /// (CLAUDE.md's cross-cutting rule for a control whose built-in label
    /// is hidden).
    ///
    /// Production edit that makes it fail (mutation M-A1): inline a
    /// segmented `Picker("Workstream", ...)` back into
    /// `ProjectChooserSheet` or `NewWorktreeSheet`; or change
    /// `WorkstreamPicker`'s style to `.segmented`; or drop its
    /// `.accessibilityLabel("Workstream")`.
    @Test func theOnlyWorkstreamPickerIsTheSharedMenuPicker() throws {
        let files = try scanFlightdeckDirectory()

        let owners = files.filter { $0.stripped.contains(Self.workstreamPickerToken) }.map(\.relativePath)
        #expect(owners == [Self.pickerPath], "files opening a workstream Picker: \(owners)")

        let picker = try file(Self.pickerPath, in: files).stripped
        #expect(picker.contains(".pickerStyle(.menu)"), "WorkstreamPicker is not a pop-up (.menu) picker")
        #expect(!picker.contains(".segmented"), "WorkstreamPicker still names .segmented")
        #expect(picker.contains(".labelsHidden()"), "WorkstreamPicker does not hide the Picker's own label beside the visible one")
        #expect(picker.contains("Text(\"Workstream:\")"), "WorkstreamPicker has no visible adjacent label")
        #expect(picker.contains(".accessibilityLabel(\"Workstream\")"), "WorkstreamPicker has no explicit accessibility label")
    }

    /// **SP-13's negative, with its positive controls in the same body.**
    /// The CLI chooser and Project Settings tab selector are the exact
    /// allowed set of segmented pickers. Asserting the whole set catches
    /// a workstream picker re-inlined under ANY title (`Picker("", ...)`,
    /// `Picker("Target", ...)`), which the token above would miss, including
    /// in either sheet. Both allowed paths are positive controls: the
    /// matcher finds the legitimate segmented controls.
    ///
    /// Production edit that makes it fail: a segmented picker of any title
    /// in either sheet; an additional segmented picker elsewhere; or an
    /// allowed control changing style without updating this expected set.
    @Test func segmentedPickersAreExactlyTheCLIChooserAndProjectSettingsTabs() throws {
        let files = try scanFlightdeckDirectory()
        let segmented = files.filter { $0.stripped.contains(Self.segmentedToken) }.map(\.relativePath)
        #expect(segmented == [Self.cliChooserPath, Self.projectSettingsPath], "files with a segmented picker: \(segmented)")
    }

    /// **Row A1: both dialogs render the shared picker.** Each sheet's
    /// source constructs `WorkstreamPicker(`. Together with the test above,
    /// this is what "both dialogs' workstream selection is a dropdown"
    /// means in source text.
    ///
    /// Production edit that makes it fail: either sheet dropping its
    /// `WorkstreamPicker(...)` call (for instance, replacing it with a
    /// hand-rolled `Menu` of workstreams, which the two scans above would
    /// not see).
    @Test func bothSheetsRenderTheSharedPicker() throws {
        let files = try scanFlightdeckDirectory()
        for path in [Self.chooserSheetPath, Self.worktreeSheetPath] {
            let sheet = try file(path, in: files).stripped
            #expect(sheet.contains("WorkstreamPicker("), "\(path) does not render WorkstreamPicker")
        }
    }

    /// A3-R1. Mutation A3-M1/M10: re-inline the Settings picker or retain
    /// a dead shared-helper declaration without invoking it in actual body.
    @Test func mcpSettingsRendersTheSharedPickerFromItsActualWorkstreamBranch() throws {
        let source = try file(Self.mcpSettingsPath, in: scanFlightdeckDirectory()).stripped
        let m = AIProviderSettingsSourceScanTests.self
        let sheet = try #require(m.bracedBody(after: "struct MCPServerEditorSheet", in: source)).body
        let body = try #require(m.bracedBody(after: "var body: some View", in: sheet)).body
        let branch = try #require(m.bracedBody(after: "else if model.scopeKind == .workstream", in: body)).body
        let helper = try #require(m.bracedBody(after: "private var workstreamPicker: some View", in: sheet)).body
        #expect(m.tokenOffsets("workstreamPicker", in: branch).count == 1)
        #expect(m.balancedArguments(of: "WorkstreamPicker(", in: helper).count == 1)
    }
}
