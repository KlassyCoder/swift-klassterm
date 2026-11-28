import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Amendment 2, slice R2 (F11, SP-26): Codex runs
/// `http_headers_helper` SHELL-INTERPRETED (measured against 0.157.0: a
/// path with a space exits 127 unquoted and works single-quoted), and the
/// real helper lives under `~/Library/Application Support/...`, which has a
/// space. Row RC1.
///
/// The test host's attempt directory has no space, so the tests do three
/// things: pin the exact TOML-and-shell shape of the generated value
/// against an independent POSIX quoting written here; execute the value
/// through `/bin/sh -c` exactly as Codex does; and reproduce the real
/// failure in a temporary directory whose name has a space, a `'`, a `$`, a
/// backtick and a `"`, where the unquoted form fails and production's
/// quoting survives.
@MainActor
@Suite("Amendment 2 R2: Codex helper quoting")
struct Amendment2CodexQuotingTests {
    private typealias F = PeerMessagingFixtures

    /// POSIX single-quoting, written here independently of production.
    private static func posixQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The content of a TOML basic string `"..."` (escapes `\"` and `\\`),
    /// or `nil` when `value` is not one.
    private static func tomlBasicString(_ value: String) -> String? {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return nil }
        var result = ""
        var escaping = false
        for character in value.dropFirst().dropLast() {
            if escaping {
                result.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        return escaping ? nil : result
    }

    /// `/bin/sh -c <command>`, off the main thread.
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

    private struct Written {
        let token: SpawnToken
        let arguments: [String]
        let directory: URL
    }

    private func writeCodexConfig() throws -> Written {
        let paneID = PaneID()
        let token = SpawnToken.mint()
        _ = try HookConfigWriter.codexArguments(paneID: paneID, attempt: 1, token: token, port: 4747)
        let arguments = try MessagingConfigWriter.codexArguments(paneID: paneID, attempt: 1, token: token, port: 4747)
        return Written(token: token, arguments: arguments, directory: HookConfigWriter.attemptDirectory(paneID: paneID, attempt: 1))
    }

    /// **Row RC1, SP-26.** The `http_headers_helper` value is a TOML basic
    /// string whose content is the helper path POSIX-single-quoted, so a
    /// shell splits it into exactly one word equal to the path; run through
    /// `/bin/sh -c` exactly as Codex runs it, it prints the token header.
    ///
    /// Production edit that makes this fail: double quotes (TOML only)
    /// instead of `shellQuoted` inside them.
    @Test func theCodexHelperPathIsShellQuotedInsideTOML() async throws {
        let written = try writeCodexConfig()
        let prefix = "mcp_servers.flightdeck.http_headers_helper="
        let helper = try #require(written.arguments.first { $0.hasPrefix(prefix) }, "the helper pair is on the argv")
        let command = try #require(Self.tomlBasicString(String(helper.dropFirst(prefix.count))), "the value is one TOML basic string")
        let scriptPath = written.directory.appendingPathComponent("mcp-headers.sh").path
        #expect(command == Self.posixQuoted(scriptPath))

        let oneWord = await Self.sh("printf '%s' \(command)")
        #expect(String(decoding: oneWord.stdout, as: UTF8.self) == scriptPath)

        let run = await Self.sh(command)
        #expect(run.status == 0)
        let object = try JSONSerialization.jsonObject(with: run.stdout)
        #expect((object as? NSDictionary) == (["X-Flightdeck-Token": written.token.hex] as NSDictionary))
    }

    /// **Row RC1, the script half.** The helper script is exactly
    /// `#!/bin/sh`, then `exec /bin/cat <its JSON path, POSIX-quoted>`, so
    /// `$`, backticks and spaces in the path are inert.
    ///
    /// Production edit that makes this fail: `cat "<path>"` (double quotes
    /// expand `$` and backticks).
    @Test func theHelperScriptQuotesItsJSONPath() throws {
        let written = try writeCodexConfig()
        let script = try String(contentsOf: written.directory.appendingPathComponent("mcp-headers.sh"), encoding: .utf8)
        let jsonPath = written.directory.appendingPathComponent("mcp-headers.json").path
        #expect(script == "#!/bin/sh\nexec /bin/cat \(Self.posixQuoted(jsonPath))\n")
    }

    /// **The real failure, reproduced.** A helper script in a directory
    /// named with a space, `'`, `$`, a backtick and `"`: the bare path, run
    /// by a shell, fails (the premise that the hazard is real); production's
    /// `HookConfigWriter.shellQuoted` of the same path runs it and prints its
    /// output, and a shell reads it back as exactly that one path.
    ///
    /// Production edit that makes this fail: a `shellQuoted` that does not
    /// escape an embedded `'`.
    @Test func productionShellQuotingSurvivesAHostilePath() async throws {
        let root = TestScratch.root.appendingPathComponent("fd a2 it's $HOME `id` \"q\" \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("mcp-headers.sh")
        try Data("#!/bin/sh\nprintf 'helper ran'\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let bare = await Self.sh(script.path)
        #expect(bare.status != 0, "premise: an unquoted spaced path does not run")

        let quoted = HookConfigWriter.shellQuoted(script.path)
        let run = await Self.sh(quoted)
        #expect(run.status == 0)
        #expect(String(decoding: run.stdout, as: UTF8.self) == "helper ran")
        let word = await Self.sh("printf '%s' \(quoted)")
        #expect(String(decoding: word.stdout, as: UTF8.self) == script.path)
    }
}
