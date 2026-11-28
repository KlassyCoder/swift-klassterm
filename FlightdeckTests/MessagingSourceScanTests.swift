import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: source scans over `Flightdeck/Messaging/`.
///
/// - SP-14 (Rule 2): no file reads the terminal buffer, with the same token
///   list `AttentionSourceScanTests` uses for `Attention/`, lowercased on
///   both sides.
/// - SP-3's precondition: no `"decision"` string literal (a Stop hook's
///   `decision: "block"` injects its reason as a user turn, plan M5).
/// - Plan section 8: the MCP parsers never use `JSONSerialization` (the
///   `1e999` finding); they decode with `JSONDecoder` only.
///
/// These assert absence, so they read green on the test-first stubs; the
/// non-vacuity test proves the scan reaches the real files. Slice C adds
/// the `sendProgrammatically` single-caller scan and the view scans.
@Suite("Messaging source scans (Slice A)")
struct MessagingSourceScanTests {
    private struct ScannedFile {
        let name: String
        let raw: String
        let stripped: String
    }

    private func messagingFiles() throws -> [ScannedFile] {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        let directory = repoRoot.appendingPathComponent("Flightdeck/Messaging", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/Messaging not found at \(directory.path)")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") }.sorted()
        return try names.map { name in
            let raw = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            return ScannedFile(name: name, raw: raw, stripped: LaunchWiringSourceScanTests.strippingComments(raw))
        }
    }

    /// The scanner that scans nothing: at least the seven Slice A files,
    /// including the two that matter most.
    ///
    /// Production edit that makes this fail: move `Messaging/` or its files.
    @Test func theScanFindsTheMessagingFiles() throws {
        let names = Set(try messagingFiles().map(\.name))
        #expect(names.count >= 7, "found \(names.sorted())")
        #expect(names.isSuperset(of: ["MessageCenter.swift", "MCPWire.swift", "MCPToolRouter.swift", "PeerMessageText.swift"]))
    }

    /// **SP-14.** Nothing under `Messaging/` names the terminal buffer.
    ///
    /// Production edit that makes this fail: read `terminalView` or a
    /// buffer accessor in `MessageCenter`.
    @Test func noMessagingFileReadsTheTerminalBuffer() throws {
        let files = try messagingFiles()
        try #require(!files.isEmpty, "scanned zero files")
        let forbidden = [
            "terminalView", "getTerminal()", "BufferLine", "translateToString", "bytesReceived",
            "visibleFirstLineForTesting", "lineTextForTesting", "bufferLineCountForTesting", "gridSizeForTesting",
        ].map { $0.lowercased() }
        let offenders = files.filter { file in
            let lowered = file.raw.lowercased()
            return forbidden.contains { lowered.contains($0) }
        }.map(\.name)
        #expect(offenders.isEmpty, "Messaging/ reads the terminal buffer in: \(offenders)")
    }

    /// **SP-3's precondition.** No string literal under `Messaging/` spells
    /// `"decision"`, so no delivery path can build a Stop-block response.
    /// Comments are stripped first, so prose about the rule is allowed.
    ///
    /// Production edit that makes this fail: encode a `decision` key.
    @Test func noMessagingFileSpellsADecisionKey() throws {
        let offenders = try messagingFiles().filter { $0.stripped.contains("\"decision\"") }.map(\.name)
        #expect(offenders.isEmpty, "a \"decision\" literal appears in: \(offenders)")
    }

    /// Plan section 8: the MCP wire is `JSONEncoder`/`JSONDecoder` only.
    /// Scoped to the two files that parse agent-supplied JSON-RPC
    /// (`MCPWire`, `MCPToolRouter`); the config writer's own output is not
    /// agent input.
    ///
    /// Production edit that makes this fail: parse MCP bodies or tool
    /// arguments with `JSONSerialization`.
    @Test func theMCPParsersNeverUseJSONSerialization() throws {
        let parsers = try messagingFiles().filter { ["MCPWire.swift", "MCPToolRouter.swift"].contains($0.name) }
        try #require(parsers.count == 2, "premise: both parser files were scanned")
        let offenders = parsers.filter { $0.stripped.contains("JSONSerialization") }.map(\.name)
        #expect(offenders.isEmpty, "JSONSerialization appears in: \(offenders)")
    }
}
