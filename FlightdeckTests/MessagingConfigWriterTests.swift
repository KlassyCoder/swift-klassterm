import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: `MessagingConfigWriter` on its own.
/// The Claude `mcp.json` shape (plan section 11), the Codex `-c` pair and
/// header helper (plan finding 5, M9), SP-10 at the writer, row T11 (the
/// files live in the attempt directory and go with it), and a write
/// failure surfacing as a throw.
///
/// Each test first writes the hook config for the same attempt, as
/// `PaneSession.attemptSpawn` does, so the attempt directory exists the
/// way it does in production. The deliver-hook parameters on
/// `HookConfigWriter` (SP-9 and the default-byte-identity check) are Slice
/// B and are not here.
@MainActor
@Suite("MessagingConfigWriter (Slice A)")
struct MessagingConfigWriterTests {
    private typealias F = PeerMessagingFixtures

    /// The pane, token and port one test writes for, with the hook config
    /// for attempt 1 already written.
    private struct Attempt {
        let paneID: PaneID
        let token: SpawnToken
        let port: UInt16
        var directory: URL { HookConfigWriter.attemptDirectory(paneID: paneID, attempt: 1) }
    }

    private func prepare(port: UInt16 = 4242) throws -> Attempt {
        let attempt = Attempt(paneID: PaneID(), token: SpawnToken.mint(), port: port)
        _ = try HookConfigWriter.write(paneID: attempt.paneID, attempt: 1, token: attempt.token, port: port)
        return attempt
    }

    /// Runs `/bin/sh <script>` off the main thread and returns its stdout.
    nonisolated private static func runShell(_ script: String) async -> (status: Int32, stdout: Data) {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script]
            process.standardInput = FileHandle.nullDevice
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return (-1, Data())
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, data)
        }.value
    }

    /// Amendment 2 (F11) makes the helper value a TOML string holding a
    /// single-quoted shell word; this strips that shell quoting when present
    /// (and leaves an unquoted path alone), so the path comparison below
    /// holds before and after the fix. Input tolerance only: the expected
    /// path is unchanged.
    private func shellWord(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") else { return value }
        return String(value.dropFirst().dropLast()).replacingOccurrences(of: "'\\''", with: "'")
    }

    private func unquoted(_ value: String) -> String {
        var text = value
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        return text
    }

    // MARK: - Claude

    /// The Claude argv is exactly `["--mcp-config", <attempt dir>/mcp.json]`,
    /// and that file decodes to exactly
    /// `{mcpServers:{flightdeck:{type:"http",url:"http://127.0.0.1:<port>/mcp",headers:{"X-Flightdeck-Token":<hex>}}}}`
    /// (plan section 11), mode `0600`.
    ///
    /// Production edit that makes this fail: `type:"sse"`; a `/hook` url;
    /// the token under another header name; world-readable permissions.
    @Test func theClaudeConfigNamesTheLoopbackMCPRouteAndCarriesTheTokenHeader() throws {
        let attempt = try prepare(port: 51_234)
        let arguments = try MessagingConfigWriter.claudeArguments(paneID: attempt.paneID, attempt: 1, token: attempt.token, port: attempt.port)
        let expectedPath = attempt.directory.appendingPathComponent("mcp.json")
        #expect(arguments.count == 2)
        #expect(F.element(arguments, 0) == "--mcp-config")
        let path = try #require(F.element(arguments, 1), "the path follows the flag")
        #expect(URL(fileURLWithPath: path).standardizedFileURL.path == expectedPath.standardizedFileURL.path)

        let object = try JSONSerialization.jsonObject(with: try Data(contentsOf: expectedPath))
        let headers: [String: Any] = ["X-Flightdeck-Token": attempt.token.hex]
        let server: [String: Any] = ["type": "http", "url": "http://127.0.0.1:51234/mcp", "headers": headers]
        let servers: [String: Any] = ["flightdeck": server]
        let expected: NSDictionary = ["mcpServers": servers]
        #expect((object as? NSDictionary) == expected)
        #expect(try F.mode(of: expectedPath) == 0o600)
    }

    /// The file's bytes are `makeClaudeMCPConfigJSON(port:token:)`'s, so the
    /// pure builder is the thing the spawn actually writes.
    ///
    /// Production edit that makes this fail: build the file's JSON a second
    /// way inside `claudeArguments`.
    @Test func theClaudeFileIsTheBuildersOutput() throws {
        let attempt = try prepare()
        _ = try MessagingConfigWriter.claudeArguments(paneID: attempt.paneID, attempt: 1, token: attempt.token, port: attempt.port)
        let written = try Data(contentsOf: attempt.directory.appendingPathComponent("mcp.json"))
        #expect(!written.isEmpty, "premise: something was written")
        #expect(written == MessagingConfigWriter.makeClaudeMCPConfigJSON(port: attempt.port, token: attempt.token))
    }

    /// The server is named `flightdeck` (open choice O11), which is what
    /// makes the agent-facing tool names `mcp__flightdeck__*`.
    ///
    /// Production edit that makes this fail: rename the server.
    @Test func theServerIsNamedFlightdeck() {
        #expect(MessagingConfigWriter.serverName == "flightdeck")
    }

    // MARK: - Codex

    /// The Codex argv is exactly two `-c` pairs: the server url, and the
    /// `http_headers_helper` naming `mcp-headers.sh` in the attempt
    /// directory. The token is not on it (SP-10: `http_headers` would put
    /// it there).
    ///
    /// Production edit that makes this fail: `http_headers={...}` or
    /// `bearer_token_env_var`; a relative helper path.
    @Test func theCodexArgumentsAreTwoDashCPairsNamingTheURLAndTheHelper() throws {
        let attempt = try prepare(port: 51_235)
        let arguments = try MessagingConfigWriter.codexArguments(paneID: attempt.paneID, attempt: 1, token: attempt.token, port: attempt.port)
        #expect(arguments.count == 4)
        #expect(F.element(arguments, 0) == "-c")
        #expect(F.element(arguments, 2) == "-c")
        let url = try #require(F.element(arguments, 1))
        let helper = try #require(F.element(arguments, 3))
        let urlPrefix = "mcp_servers.flightdeck.url="
        let helperPrefix = "mcp_servers.flightdeck.http_headers_helper="
        #expect(url.hasPrefix(urlPrefix))
        #expect(unquoted(String(url.dropFirst(urlPrefix.count))) == "http://127.0.0.1:51235/mcp")
        #expect(helper.hasPrefix(helperPrefix))
        let helperPath = shellWord(unquoted(String(helper.dropFirst(helperPrefix.count))))
        let expected = attempt.directory.appendingPathComponent("mcp-headers.sh")
        #expect(URL(fileURLWithPath: helperPath).standardizedFileURL.path == expected.standardizedFileURL.path)
        #expect(!arguments.contains { $0.contains(attempt.token.hex) })
    }

    /// **The header-helper pattern (M9).** The helper is `0700`, its JSON
    /// `0600`; running the helper prints exactly
    /// `{"X-Flightdeck-Token":<hex>}`; the script's own text does not carry
    /// the token (it reads the JSON file).
    ///
    /// Production edit that makes this fail: embed the token in the script
    /// (`echo`); print a bare token rather than a header object.
    @Test func theCodexHelperPrintsTheTokenHeaderFromItsOwnJSONFile() async throws {
        let attempt = try prepare()
        _ = try MessagingConfigWriter.codexArguments(paneID: attempt.paneID, attempt: 1, token: attempt.token, port: attempt.port)
        let script = attempt.directory.appendingPathComponent("mcp-headers.sh")
        let json = attempt.directory.appendingPathComponent("mcp-headers.json")
        #expect(try F.mode(of: script) == 0o700)
        #expect(try F.mode(of: json) == 0o600)
        let scriptText = try String(contentsOf: script, encoding: .utf8)
        #expect(!scriptText.contains(attempt.token.hex))

        let run = await Self.runShell(script.path)
        #expect(run.status == 0)
        let object = try JSONSerialization.jsonObject(with: run.stdout)
        #expect((object as? NSDictionary) == (["X-Flightdeck-Token": attempt.token.hex] as NSDictionary))
    }

    // MARK: - T11, failure

    /// **Row T11.** The three messaging files live in the attempt
    /// directory, so `HookConfigWriter.remove` (and the dead-pid sweep,
    /// which removes the same directories) takes them with it; no new
    /// delete call site is needed.
    ///
    /// Production edit that makes this fail: write the MCP files under
    /// another root.
    @Test func messagingFilesLiveInTheAttemptDirectory() throws {
        let attempt = try prepare()
        _ = try MessagingConfigWriter.claudeArguments(paneID: attempt.paneID, attempt: 1, token: attempt.token, port: attempt.port)
        _ = try MessagingConfigWriter.codexArguments(paneID: attempt.paneID, attempt: 1, token: attempt.token, port: attempt.port)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: attempt.directory.path))
        #expect(names.isSuperset(of: ["mcp.json", "mcp-headers.json", "mcp-headers.sh"]))
        HookConfigWriter.remove(paneID: attempt.paneID, attempt: 1)
        #expect(!FileManager.default.fileExists(atPath: attempt.directory.path))
    }

    /// A directory planted where `mcp.json` goes makes `claudeArguments`
    /// throw, and one planted where the helper goes makes `codexArguments`
    /// throw. Paired positives: the unplanted writes above succeed.
    ///
    /// Production edit that makes this fail: swallow the write failure and
    /// return the flags anyway.
    @Test func aWriteFailureThrows() throws {
        let claude = try prepare()
        try FileManager.default.createDirectory(at: claude.directory.appendingPathComponent("mcp.json", isDirectory: true), withIntermediateDirectories: true)
        #expect(throws: (any Error).self) {
            _ = try MessagingConfigWriter.claudeArguments(paneID: claude.paneID, attempt: 1, token: claude.token, port: claude.port)
        }
        let codex = try prepare()
        for name in ["mcp-headers.json", "mcp-headers.sh"] {
            try FileManager.default.createDirectory(at: codex.directory.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
        }
        #expect(throws: (any Error).self) {
            _ = try MessagingConfigWriter.codexArguments(paneID: codex.paneID, attempt: 1, token: codex.token, port: codex.port)
        }
    }
}
