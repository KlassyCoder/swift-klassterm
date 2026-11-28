import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 2, row H11 and property SP-H5: Open in Finder never
/// launches anything. A pane's folder can be a bundle (`Foo.app`);
/// `NSWorkspace.shared.open(url)` on it would LAUNCH the app, where a
/// Finder reveal only shows it. So `NSWorkspace.shared.open(` may appear
/// in exactly one place in `Flightdeck/`: the terminal's link handler,
/// `requestOpenLink` in `Session/PaneSession+TerminalViewDelegate.swift`,
/// which opens a URL the user clicked in the terminal and is meant to.
///
/// **This suite is green before the implementation, by design.** It
/// asserts the ABSENCE of a call shape, and the tree has none outside the
/// link handler today; it exists to stop one arriving with the reveal.
/// That the reveal really does not launch a bundle is MP-H4 step 2.
///
/// **Observable boundary: the source text, comment-stripped.** A call
/// through a local alias (`let ws = NSWorkspace.shared; ws.open(url)`) or
/// through `openApplication(at:configuration:)` escapes this scan; both
/// are left to review. Same whole-tree walk and comment stripper as
/// `WindowAccessorLivenessScanTests`.
@Suite("Open in Finder never uses NSWorkspace.open (H11)")
struct OpenInFinderWorkspaceOpenScanTests {
    static let linkHandlerFile = "Session/PaneSession+TerminalViewDelegate.swift"
    static let linkHandlerFunction = "requestOpenLink"

    struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    struct Occurrence: Equatable {
        let relativePath: String
        let line: Int
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/OpenInFinderWorkspaceOpenScanTests.swift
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
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: - The matcher

    /// `NSWorkspace.shared.open(`, with any whitespace around the dots and
    /// before the parenthesis. `open` must be followed (after optional
    /// whitespace) by `(`, so `openApplication(` and `openURL` are not
    /// matches.
    static let pattern = #"NSWorkspace\s*\.\s*shared\s*\.\s*open\s*\("#

    /// 1-based line numbers of every match in already comment-stripped
    /// text.
    static func matchLines(in stripped: String) -> [Int] {
        var lines: [Int] = []
        for (index, line) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if String(line).range(of: pattern, options: .regularExpression) != nil {
                lines.append(index + 1)
            }
        }
        return lines
    }

    /// The name of the nearest `func` declared at or above `line`, or
    /// `nil`. Enough to tell `requestOpenLink`'s body from a sibling's in
    /// a delegate-conformance file whose functions are flat and short.
    static func enclosingFunctionName(atLine line: Int, in stripped: String) -> String? {
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var index = min(line, lines.count) - 1
        while index >= 0 {
            if let range = lines[index].range(of: #"func\s+([A-Za-z_][A-Za-z0-9_]*)"#, options: .regularExpression) {
                let match = lines[index][range].dropFirst("func".count).drop(while: { $0 == " " || $0 == "\t" })
                return String(match.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
            }
            index -= 1
        }
        return nil
    }

    // MARK: - Scanner self-test

    /// The matcher over literal text: every spelling of the call is found,
    /// the two near-misses are not, and a commented-out call is gone after
    /// stripping. Falsifying edit: tighten `pattern` to the exact spelling
    /// `NSWorkspace.shared.open(url)` (the second and third samples stop
    /// matching), or loosen it to `NSWorkspace.shared.open` (the
    /// `openApplication` sample starts matching).
    @Test func theMatcherFindsEverySpellingAndNoNearMiss() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            NSWorkspace.shared.open(url)
            NSWorkspace.shared.open(url, configuration: config) { _, _ in }
            NSWorkspace .shared. open (url)
            NSWorkspace.shared.openApplication(at: url, configuration: config)
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
            // NSWorkspace.shared.open(url)
            let text = "not a call"
            """)
        #expect(Self.matchLines(in: sample) == [1, 2, 3])
    }

    /// The enclosing-function finder over literal text.
    @Test func theEnclosingFunctionFinderNamesTheNearestFunc() {
        let sample = """
            nonisolated func bell(source: TerminalView) {
                ring()
            }
            nonisolated func requestOpenLink(source: TerminalView, link: String) {
                NSWorkspace.shared.open(url)
            }
            """
        #expect(Self.enclosingFunctionName(atLine: 2, in: sample) == "bell")
        #expect(Self.enclosingFunctionName(atLine: 5, in: sample) == "requestOpenLink")
    }

    // MARK: - Vacuity guard

    /// The one permitted call is found where it is expected, inside
    /// `requestOpenLink`. If this fails the walk, the stripper or the
    /// matcher has stopped seeing real source, and the property below
    /// would pass on nothing; or the link handler moved, and the allowance
    /// must move with it.
    @Test func theLinkHandlersOwnCallIsFound() throws {
        let files = try scanFlightdeckDirectory()
        try #require(files.count > 20, "scanned only \(files.count) files - the walk is not seeing the tree")
        let handler = try #require(files.first(where: { $0.relativePath == Self.linkHandlerFile }), "\(Self.linkHandlerFile) not found by the scan")
        let lines = Self.matchLines(in: handler.stripped)
        #expect(lines.count == 1, "expected exactly one NSWorkspace.shared.open( in the link handler file, found lines \(lines)")
        for line in lines {
            #expect(Self.enclosingFunctionName(atLine: line, in: handler.stripped) == Self.linkHandlerFunction, "the permitted call at line \(line) is not inside \(Self.linkHandlerFunction)")
        }
    }

    // MARK: - The property

    /// **Row H11 / SP-H5.** Every `NSWorkspace.shared.open(` in the code
    /// of `Flightdeck/` is the link handler's one call. Falsifying edit:
    /// implement Open in Finder as `NSWorkspace.shared.open(URL(fileURLWithPath:
    /// folder))` anywhere, including a second call in the link handler's
    /// own file.
    @Test func openInFinderNeverUsesWorkspaceOpenScan() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - the property would pass vacuously")

        var occurrences: [Occurrence] = []
        for file in files {
            for line in Self.matchLines(in: file.stripped) {
                occurrences.append(Occurrence(relativePath: file.relativePath, line: line))
            }
        }
        let outsideTheHandler = occurrences.filter { occurrence in
            guard occurrence.relativePath == Self.linkHandlerFile,
                  let handler = files.first(where: { $0.relativePath == Self.linkHandlerFile }) else { return true }
            return Self.enclosingFunctionName(atLine: occurrence.line, in: handler.stripped) != Self.linkHandlerFunction
        }
        #expect(outsideTheHandler.isEmpty, "NSWorkspace.shared.open( outside the terminal link handler launches a bundle folder instead of revealing it: \(outsideTheHandler.map { "\($0.relativePath):\($0.line)" })")
        #expect(occurrences.count == 1, "exactly one NSWorkspace.shared.open( is permitted in Flightdeck/, found \(occurrences.map { "\($0.relativePath):\($0.line)" })")
    }
}
