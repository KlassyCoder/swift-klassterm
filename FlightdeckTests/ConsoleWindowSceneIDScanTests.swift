import Foundation
import Testing
@testable import Flightdeck

/// Slice B falsifier survivor B10: `PaneCommands.openConsoleWindow(_:)` is
/// the one place a console window is opened ("New Window", "Open Workstream
/// in New Window", a workstream header's "Move to New Window"). It calls
/// `openWindow(id:value:)` with a scene id, and SwiftUI opens a window only
/// when that id names a scene. If it drifts from the id of the console
/// `WindowGroup(id:for: WindowID.self)` in `FlightdeckApp.swift`, all three
/// commands open nothing, and no model test can see it: `PaneWorkspace`
/// never opens a window itself.
///
/// **Observable boundary: the source text.** Both ids are string literals
/// extracted from comment-stripped source (`LaunchWiringSourceScanTests
/// .strippingComments`, so the `WindowGroup(id: "console", ...)` quoted in
/// `FlightdeckApp`'s own comments is never read) and compared by exact
/// equality. A green says the two literals agree; it does not say SwiftUI
/// opens the window (manual row MP-MV1).
@Suite("Console window scene id scan (slice B survivor B10)")
struct ConsoleWindowSceneIDScanTests {

    private static func strippedSource(_ relativePath: String) throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let url = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true).appendingPathComponent(relativePath)
        let raw = try String(contentsOf: url, encoding: .utf8)
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)
        try #require(!stripped.isEmpty, "scan premise: the scanned source file is empty")
        return stripped
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// The whole string literal that immediately follows `marker` (after
    /// optional spaces), up to its closing quote: `"console-window"` yields
    /// `console-window`, never a prefix of it. `nil` when no literal
    /// follows.
    static func quotedLiteral(after marker: String, in source: String) -> String? {
        guard let markerRange = source.range(of: marker) else { return nil }
        var index = markerRange.upperBound
        while index < source.endIndex, source[index] == " " {
            index = source.index(after: index)
        }
        guard index < source.endIndex, source[index] == "\"" else { return nil }
        let start = source.index(after: index)
        guard let close = source[start...].firstIndex(of: "\"") else { return nil }
        return String(source[start..<close])
    }

    /// The body of the brace-matched block that follows `label`.
    static func blockBody(after label: String, in source: String) -> String? {
        guard let labelRange = source.range(of: label) else { return nil }
        guard let open = source[labelRange.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[source.index(after: open)..<index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// Every `WindowGroup(` call whose argument list names `WindowID.self`,
    /// as the text from `WindowGroup(` to its closing parenthesis.
    static func consoleWindowGroupDeclarations(in source: String) -> [String] {
        var found: [String] = []
        var searchStart = source.startIndex
        while let range = source.range(of: "WindowGroup(", range: searchStart..<source.endIndex) {
            guard let close = source[range.upperBound...].firstIndex(of: ")") else { break }
            let arguments = String(source[range.lowerBound...close])
            if arguments.contains("WindowID.self") {
                found.append(arguments)
            }
            searchStart = range.upperBound
        }
        return found
    }

    /// **Survivor B10.** The id `PaneCommands.openConsoleWindow(_:)` passes
    /// to `openWindow(id:value:)` is exactly the id of the one console
    /// `WindowGroup(id:for: WindowID.self)` in `FlightdeckApp.swift`.
    /// Vacuity guards: `openConsoleWindow`'s body is found and holds exactly
    /// one `openWindow(id:` call with a non-empty literal id, and exactly
    /// one `WindowGroup(` names `WindowID.self`, with a non-empty literal id.
    ///
    /// Production edit that makes this fail: mutation B10, changing
    /// `openConsoleWindow`'s `openWindow(id: "console", ...)` to
    /// `id: "console-window"` (the ids read `console-window` and
    /// `console`); equally, renaming the `WindowGroup`'s id alone.
    @Test func openConsoleWindowOpensTheConsoleScenesID() throws {
        let commands = try Self.strippedSource("App/PaneCommands.swift")
        let body = try #require(Self.blockBody(after: "static func openConsoleWindow(", in: commands), "scan premise: openConsoleWindow's body was not found")
        try #require(Self.occurrences(of: "openWindow(id:", in: body) == 1, "scan premise: openConsoleWindow does not make exactly one openWindow(id:) call")
        let openedID = try #require(Self.quotedLiteral(after: "openWindow(id:", in: body), "scan premise: openConsoleWindow's openWindow(id:) does not pass a string literal")
        try #require(!openedID.isEmpty, "scan premise: openConsoleWindow passes an empty id")

        let app = try Self.strippedSource("FlightdeckApp.swift")
        let groups = Self.consoleWindowGroupDeclarations(in: app)
        try #require(groups.count == 1, "scan premise: FlightdeckApp does not declare exactly one WindowGroup for WindowID")
        let group = try #require(groups.first, "scan premise: the console WindowGroup was not found")
        let sceneID = try #require(Self.quotedLiteral(after: "WindowGroup(id:", in: group), "scan premise: the console WindowGroup's id is not a string literal")
        try #require(!sceneID.isEmpty, "scan premise: the console WindowGroup's id is empty")

        #expect(openedID == sceneID, "openConsoleWindow opens a scene id that is not the console WindowGroup's")
    }

    /// **The trailing-junk row.** The extractor reads a whole literal:
    /// `"console-window"` yields `console-window`, which is not `console`,
    /// so a prefix match can never pass B10. The permit: `"console"` yields
    /// exactly `console`. It also rejects a non-literal id and finds the
    /// `WindowID.self` group among other scenes.
    ///
    /// Production edit that makes this fail: none; this pins the matcher
    /// the scan above relies on, and is green by construction.
    @Test func theIDExtractorReadsWholeLiteralsOnly() {
        let exact = Self.quotedLiteral(after: "openWindow(id:", in: "openWindow(id: \"console\", value: WindowID())")
        let longer = Self.quotedLiteral(after: "openWindow(id:", in: "openWindow(id: \"console-window\", value: WindowID())")
        let notLiteral = Self.quotedLiteral(after: "openWindow(id:", in: "openWindow(id: sceneID, value: WindowID())")

        #expect(exact == "console", "the permit: \"console\" was not read exactly")
        #expect(longer == "console-window", "\"console-window\" was not read as a whole literal")
        #expect(longer != "console", "\"console-window\" was matched as \"console\"")
        #expect(notLiteral == nil, "a non-literal id was read as a literal")

        let scenes = "WindowGroup(id: \"console\", for: WindowID.self) { _ in }\nWindowGroup(id: \"other\") { }\nWindow(\"Projects\", id: \"projects\") { }"
        let groups = Self.consoleWindowGroupDeclarations(in: scenes)
        #expect(groups.count == 1, "the WindowID group was not singled out among the scenes")
        let groupID = groups.first.flatMap { declaration in Self.quotedLiteral(after: "WindowGroup(id:", in: declaration) }
        #expect(groupID == "console", "the WindowID group's id was not read")
    }
}
