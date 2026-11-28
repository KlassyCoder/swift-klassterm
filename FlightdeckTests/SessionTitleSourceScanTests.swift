import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 5 source scans. Two properties, two suites, one file:
///
/// 1. **SP-N1, Rule 2** (`TitleReaderSourceScanTests`, the plan's name):
///    session titles come from files another program wrote, never from the
///    terminal. The title code must not read the terminal view, its buffer,
///    or `PaneSession.lastTitle` (the OSC window title the CLI sets on the
///    terminal, which is the tempting shortcut and is screen state).
/// 2. **The surfaces** (`SessionTitleSurfaceScanTests`): the header is fed
///    the session title rather than a literal `nil`, and the rail row reads
///    it (user answer Q10: the name first, the project beneath).
///
/// **Observable boundary: the source text**, comment-stripped with
/// `LaunchWiringSourceScanTests.strippingComments`, the stripper
/// `FabricatedWindowIDScanTests` and `StubSentinelLiteralScanTests` reuse.
/// Known limits, stated rather than discovered later: the Rule 2 scan reads
/// four regions (the whole reader and monitoring files and the bodies
/// of `refreshSessionTitle` and `noteSessionTitle`), so a private
/// helper those bodies call in another place escapes it; the surface scan
/// is name-level and says the rail row MENTIONS `sessionTitle`, not that it
/// renders it first. The rail's layout is manual-pass row MP-N1.
enum SessionTitleScanSupport {
    static func repoRoot(_ filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
    }

    static func strippedSource(_ relativePath: String) throws -> String {
        let url = repoRoot().appendingPathComponent("Flightdeck", isDirectory: true).appendingPathComponent(relativePath)
        let raw = try String(contentsOf: url, encoding: .utf8)
        return LaunchWiringSourceScanTests.strippingComments(raw)
    }

    /// The brace-balanced body of the declaration beginning with the exact
    /// `prefix`, or `nil` when there is no such declaration.
    static func functionBody(declarationStartingWith prefix: String, in source: String) -> String? {
        guard let declaration = source.range(of: prefix) else { return nil }
        guard let open = source[declaration.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < source.endIndex {
            let character = source[index]
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[open...index])
                }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// The brace-balanced body of the first `func <name>` in `source`, or
    /// `nil` when there is no such declaration.
    static func functionBody(named name: String, in source: String) -> String? {
        functionBody(declarationStartingWith: "func \(name)", in: source)
    }

    /// `AttentionSourceScanTests`' Rule 2 token list, plus `lastTitle` and
    /// `.buffer`. Matched case-insensitively for the reason that suite
    /// records: `isTerminalViewAttachedForTesting` carries `TerminalView`
    /// with a capital T.
    static let terminalReadTokens = [
        "terminalView", "getTerminal", "BufferLine", "translateToString", "bytesReceived",
        "visibleFirstLineForTesting", "lineTextForTesting", "bufferLineCountForTesting", "gridSizeForTesting",
        "lastTitle", ".buffer",
    ]

    /// The terminal-read tokens present in `text`, case-insensitively.
    static func terminalReads(in text: String) -> [String] {
        let lowercased = text.lowercased()
        return terminalReadTokens.filter { lowercased.contains($0.lowercased()) }
    }

    /// `true` when `text` feeds `PaneHeaderModel.make` a literal `nil` title.
    static func headerGetsLiteralNilTitle(_ text: String) -> Bool {
        text.range(of: #"PaneHeaderModel\.make\(\s*session:[^)]*title:\s*nil\s*\)"#, options: .regularExpression) != nil
    }

    /// The window-local monitor must be inside the task whose lifetime
    /// follows the presented runtime. Capture its terminal binding so a
    /// global or unrelated pane id cannot satisfy the invocation check.
    static func hasWindowLocalMonitorTask(in source: String) -> Bool {
        guard let body = functionBody(declarationStartingWith: "var body: some View", in: source),
              body.contains("HSplitView"),
              body.contains("let presented = workspace.presentedRuntime(inWindow: windowID)"),
              let taskRange = body.range(of: #"\.task\s*\(\s*id:\s*presented\?\.id\s*\)"#, options: .regularExpression),
              let task = functionBody(declarationStartingWith: String(body[taskRange]), in: body),
              let binding = task.range(of: #"\.terminal\(let\s+[A-Za-z_][A-Za-z0-9_]*\)\??\s*=\s*presented"#, options: .regularExpression)
        else { return false }
        let declaration = String(task[binding])
        guard let nameRange = declaration.range(of: #"(?<=let\s)[A-Za-z_][A-Za-z0-9_]*"#, options: .regularExpression) else { return false }
        let name = String(declaration[nameRange])
        let invocation = #"await\s+workspace\.monitorSessionTitle\s*\(\s*for:\s*"#
            + NSRegularExpression.escapedPattern(for: name)
            + #"\.id\s*,\s*inWindow:\s*windowID\s*\)"#
        return task.range(of: invocation, options: .regularExpression) != nil
    }
}

@Suite("Title reader source scan (SP-N1, Rule 2)")
struct TitleReaderSourceScanTests {

    /// **Green by design scanner self-test.** The body extractor finds a
    /// brace-balanced body, distinguishes overloads by their exact prefix,
    /// and the token check flags a `lastTitle` read and passes a file read.
    ///
    /// Production edit that makes this fail: none; it fails if the scan's
    /// own machinery regresses.
    @Test func theScanMachineryFindsBodiesAndTerminalReads() {
        let fixture = """
            final class X {
                func refreshSessionTitle(for id: Int) async {
                    if true { let title = session.lastTitle }
                }
                func railModel(inWindow id: WindowID) -> String {
                    "one parameter"
                }
                func railModel(inWindow id: WindowID, visibleRuntimes: [PaneRuntime]) -> String {
                    "sessionTitle: session.sessionTitle"
                }
                func other() { let data = try? Data(contentsOf: url) }
            }
            """
        let body = SessionTitleScanSupport.functionBody(named: "refreshSessionTitle", in: fixture)
        #expect(body?.contains("session.lastTitle") == true)
        #expect(body?.contains("contentsOf") == false)
        #expect(SessionTitleScanSupport.terminalReads(in: body ?? "") == ["lastTitle"])
        #expect(SessionTitleScanSupport.terminalReads(in: "let data = try? Data(contentsOf: url)").isEmpty)
        #expect(SessionTitleScanSupport.functionBody(named: "missing", in: fixture) == nil)
        let exactRailBody = SessionTitleScanSupport.functionBody(
            declarationStartingWith: "func railModel(inWindow id: WindowID, visibleRuntimes: [PaneRuntime])",
            in: fixture
        )
        #expect(exactRailBody?.contains("sessionTitle: session.sessionTitle") == true)
        #expect(SessionTitleScanSupport.functionBody(named: "railModel", in: fixture)?.contains("sessionTitle: session.sessionTitle") == false)
        #expect(SessionTitleScanSupport.functionBody(
            declarationStartingWith: "func railModel(inWindow id: WindowID, missing: [PaneRuntime])",
            in: fixture
        ) == nil)
    }

    /// **SP-N1.** No title code reads the terminal. A green here is an
    /// absence and holds on the stub by construction; the premises (each
    /// region found and non-empty) are what keep it from passing vacuously
    /// after a rename.
    ///
    /// Production edit that makes this fail: read `session.lastTitle` or
    /// `terminalView.getTerminal()` in `refreshSessionTitle`,
    /// `noteSessionTitle`, `SessionTitleReaders.swift`, or anywhere in
    /// `PaneWorkspace+SessionTitleMonitoring.swift`.
    @Test func noTitleCodeReadsTheTerminal() throws {
        let readers = try SessionTitleScanSupport.strippedSource("Session/SessionTitleReaders.swift")
        let workspace = try SessionTitleScanSupport.strippedSource("Workspace/PaneWorkspace.swift")
        let session = try SessionTitleScanSupport.strippedSource("Session/PaneSession.swift")
        let monitoring = try SessionTitleScanSupport.strippedSource("Workspace/PaneWorkspace+SessionTitleMonitoring.swift")
        let refresh = try #require(SessionTitleScanSupport.functionBody(named: "refreshSessionTitle", in: workspace), "premise: PaneWorkspace declares refreshSessionTitle")
        let note = try #require(SessionTitleScanSupport.functionBody(named: "noteSessionTitle", in: session), "premise: PaneSession declares noteSessionTitle")
        #expect(readers.contains("ClaudeTranscriptTitles"), "premise: the readers file holds the Claude reader")
        let monitor = try #require(SessionTitleScanSupport.functionBody(named: "monitorSessionTitle", in: monitoring), "premise: the production monitoring file declares monitorSessionTitle")
        try #require(!monitor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        #expect(SessionTitleScanSupport.terminalReads(in: readers).isEmpty)
        #expect(SessionTitleScanSupport.terminalReads(in: monitoring).isEmpty)
        #expect(SessionTitleScanSupport.terminalReads(in: refresh).isEmpty)
        #expect(SessionTitleScanSupport.terminalReads(in: note).isEmpty)
    }
}

@Suite("Session title surface scan (Pane Actions slice 5)")
struct SessionTitleSurfaceScanTests {

    /// R14 green-by-design scanner check: deleting its body premise,
    /// invocation, or correct window/pane argument must make wiring false.
    @Test func monitorWiringScannerRejectsMissingBodiesAndWrongTargets() {
        let fixture = """
            var body: some View {
                let presented = workspace.presentedRuntime(inWindow: windowID)
                HSplitView { Text("pane") }
                    .task(id: presented?.id) {
                        if case .terminal(let pane)? = presented {
                            await workspace.monitorSessionTitle(for: pane.id, inWindow: windowID)
                        }
                    }
            }
            """
        #expect(SessionTitleScanSupport.hasWindowLocalMonitorTask(in: fixture))
        #expect(!SessionTitleScanSupport.hasWindowLocalMonitorTask(in:
            fixture.replacingOccurrences(of: "var body: some View", with: "var other: some View")))
        #expect(!SessionTitleScanSupport.hasWindowLocalMonitorTask(in:
            fixture.replacingOccurrences(of: "await workspace.monitorSessionTitle(for: pane.id, inWindow: windowID)", with: "")))
        #expect(!SessionTitleScanSupport.hasWindowLocalMonitorTask(in:
            fixture.replacingOccurrences(of: "for: pane.id", with: "for: workspace.selectedPaneID")))
        #expect(!SessionTitleScanSupport.hasWindowLocalMonitorTask(in:
            fixture.replacingOccurrences(of: "monitorSessionTitle(for: pane.id, inWindow: windowID)",
                with: "monitorSessionTitle(for: pane.id, inWindow: otherWindow)")))
        #expect(!SessionTitleScanSupport.hasWindowLocalMonitorTask(in:
            fixture.replacingOccurrences(of: ".task(id: presented?.id)", with: ".task(id: otherID)")))
        #expect(!SessionTitleScanSupport.hasWindowLocalMonitorTask(in: ""))
    }

    /// R14: deleting the task/invocation, using global selection, or
    /// dropping its presented-id key removes automatic rename ingestion.
    @Test func consoleRootStartsMonitorForItsWindowLocalPresentedRuntime() throws {
        let root = try SessionTitleScanSupport.strippedSource("UI/ConsoleRootView.swift")
        let body = try #require(SessionTitleScanSupport.functionBody(
            declarationStartingWith: "var body: some View", in: root), "premise: ConsoleRootView has a body")
        try #require(body.contains("HSplitView"), "premise: the scan found the actual console root body")
        #expect(SessionTitleScanSupport.hasWindowLocalMonitorTask(in: root))
    }

    /// **Self-test** for the literal-`nil` matcher: it flags today's shape
    /// and passes the fed shape, across a line break too.
    ///
    /// Production edit that makes this fail: none; it fails if the matcher
    /// regresses.
    @Test func theHeaderMatcherTellsNilFromAFedTitle() {
        #expect(SessionTitleScanSupport.headerGetsLiteralNilTitle("let model = PaneHeaderModel.make(session: session, title: nil)"))
        #expect(SessionTitleScanSupport.headerGetsLiteralNilTitle("PaneHeaderModel.make(\n    session: session,\n    title: nil\n)"))
        #expect(!SessionTitleScanSupport.headerGetsLiteralNilTitle("let model = PaneHeaderModel.make(session: session, title: session?.sessionTitle)"))
    }

    /// **Rows N14/N15 at the surfaces.** The compact header is built with
    /// the session title (never a literal `nil`, which is slice 2's
    /// placeholder), and the rail row reads `sessionTitle`.
    ///
    /// Production edit that makes this fail: leave
    /// `PaneHeaderModel.make(session: session, title: nil)` in
    /// `ConsoleRootView`; or leave the rail row on `displayName` alone.
    @Test func theHeaderAndTheRailReadTheSessionTitle() throws {
        let root = try SessionTitleScanSupport.strippedSource("UI/ConsoleRootView.swift")
        let row = try SessionTitleScanSupport.strippedSource("UI/PaneRowView.swift")
        #expect(root.contains("PaneHeaderModel.make("), "premise: ConsoleRootView still builds the header model")

        #expect(!SessionTitleScanSupport.headerGetsLiteralNilTitle(root))
        let header = try SessionTitleScanSupport.strippedSource("UI/CompactPaneHeader.swift")
        #expect(root.contains("PaneHeaderModel.make(runtime: runtime)"))
        #expect(header.contains("make(session: session, title: session.sessionTitle)"))
        // Pane Actions slice 6 (coordinator edit, recorded in the run
        // record): the row renders `RailRowModel.title`, which
        // the exact two-parameter `PaneWorkspace.railModel` overload builds
        // from the session title.
        let workspace = try SessionTitleScanSupport.strippedSource("Workspace/PaneWorkspace.swift")
        let railModel = try #require(SessionTitleScanSupport.functionBody(
            declarationStartingWith: "func railModel(inWindow id: WindowID, visibleRuntimes: [PaneRuntime])",
            in: workspace
        ), "premise: the exact two-parameter railModel(inWindow:visibleRuntimes:) overload exists")
        #expect(railModel.contains("sessionTitle: session.sessionTitle"))
        #expect(row.contains("row.title"))
    }
}

/// **Coordinator decision, slice 5 (surviving mutation M14).** Under the test
/// host the default Codex index reader reads nothing, so no test ever reads a
/// developer's real `~/.codex/session_index.jsonl`. No runtime test can
/// observe this (on the build server the file may or may not exist), so the
/// guard is pinned in the source: the body of `readDefaultCodexIndex` must
/// return before touching the file when `AppRuntimeConfig.isRunningUnderTestHost`
/// is true.
///
/// Production edit that makes this fail: delete the
/// `guard !AppRuntimeConfig.isRunningUnderTestHost else { return nil }` line.
@Suite("Codex index test-host guard (slice 5)")
struct CodexIndexTestHostGuardScanTests {
    @Test func theDefaultCodexReaderReadsNothingUnderTheTestHost() throws {
        let source = try SessionTitleScanSupport.strippedSource("Workspace/PaneWorkspace.swift")
        let body = try #require(SessionTitleScanSupport.functionBody(named: "readDefaultCodexIndex", in: source), "premise: readDefaultCodexIndex exists")
        let guardRange = body.range(of: "guard !AppRuntimeConfig.isRunningUnderTestHost else { return nil }")
        let readRange = body.range(of: "FileManager.default.contents(atPath:")
        let guarded = try #require(guardRange, "the default Codex reader has no test-host guard")
        let read = try #require(readRange, "premise: the reader opens the captured index file")
        #expect(guarded.lowerBound < read.lowerBound, "the guard must run before the index file is read")
    }
}
