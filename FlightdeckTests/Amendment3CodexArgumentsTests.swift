import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Amendment 3, A3-4: an end-to-end hostile-path
/// test for the Codex `http_headers_helper` value, through
/// `MessagingConfigWriter.codexArguments(directory:token:port:)` (the seam
/// the production `(paneID:attempt:token:port:)` form calls with
/// `HookConfigWriter.attemptDirectory`).
///
/// Why it exists: the test host's real attempt directory contains no `'`,
/// `\` or `"`, so a no-op `tomlEscaped` passed every production-path test,
/// and the earlier hostile-path test called the quoting helpers directly,
/// bypassing `codexArguments`.
@MainActor
@Suite("Amendment 3: Codex helper argument, hostile directory")
struct Amendment3CodexArgumentsTests {

    /// `/bin/sh -c <command>`, off the main actor (the
    /// `Amendment2CodexQuotingTests.sh` shape).
    nonisolated private static func sh(_ command: String) async -> (status: Int32, stdout: Data) {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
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

    /// **A3-4.** A directory named `fd a'b"c\d$e`f`: the helper value is one
    /// TOML basic string (decoded here with `JSONDecoder`, whose `\"` and
    /// `\\` escapes are TOML's), and the decoded command, run by
    /// `/bin/sh -c` exactly as Codex runs it, prints the token header JSON.
    /// Paired, same body: the url pair is present and names the port.
    ///
    /// Production edits that make this fail: `tomlEscaped` returns its
    /// input (the TOML string no longer decodes: a bare `"` or `\`);
    /// `shellQuoted` returns its input (the shell run fails).
    @Test func aHostileAttemptDirectoryRoundTripsThroughTOMLAndTheShell() async throws {
        let parent = TestScratch.root.appendingPathComponent("flightdeck-a3-\(UUID().uuidString)", isDirectory: true)
        let directory = parent.appendingPathComponent("fd a'b\"c\\d$e`f", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        for hostile in ["'", "\"", "\\", "$", "`", " "] {
            try #require(directory.path.contains(hostile), "premise: the directory path contains \(hostile)")
        }
        let token = SpawnToken.mint()

        let arguments = try MessagingConfigWriter.codexArguments(directory: directory, token: token, port: 4848)
        #expect(arguments.contains("mcp_servers.flightdeck.url=\"http://127.0.0.1:4848/mcp\""))
        let prefix = "mcp_servers.flightdeck.http_headers_helper="
        let helper = try #require(arguments.first { $0.hasPrefix(prefix) }, "the helper pair is on the argv")
        let quoted = String(helper.dropFirst(prefix.count))
        let decoded = try? JSONDecoder().decode([String].self, from: Data("[\(quoted)]".utf8))
        let command = try #require(decoded?.first, "the helper value is one valid basic string")

        let run = await Self.sh(command)
        #expect(run.status == 0)
        let header = try? JSONDecoder().decode([String: String].self, from: run.stdout)
        #expect(header == ["X-Flightdeck-Token": token.hex])
    }
}
