import Foundation

/// Per-spawn MCP registration for the `flightdeck` server (plan section 0
/// finding 5). Claude gets a `0600` `mcp.json` passed by path through
/// `--mcp-config`; Codex gets a `0700` header helper that prints a `0600`
/// JSON file, passed by path through `-c`. The token is never on an argv
/// or in an environment (SP-10). Every file lives in the spawn attempt's
/// own directory (`HookConfigWriter.attemptDirectory`, already created by
/// the hook config write this always follows), so the existing removal and
/// dead-pid sweep cover it (row T11).
nonisolated enum MessagingConfigWriter {
    static let serverName = "flightdeck"

    /// `["--mcp-config", <0600 path>]`.
    static func claudeArguments(paneID: PaneID, attempt: Int, token: SpawnToken, port: UInt16) throws -> [String] {
        let path = HookConfigWriter.attemptDirectory(paneID: paneID, attempt: attempt).appendingPathComponent("mcp.json")
        let data = makeClaudeMCPConfigJSON(port: port, token: token)
        guard FileManager.default.createFile(atPath: path.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw HookConfigWriter.ConfigWriterError.couldNotWriteFile(path: path.path, underlying: nil)
        }
        return ["--mcp-config", path.path]
    }

    /// Two `-c` pairs: the server url and its `http_headers_helper`, quoted
    /// as Codex's own TOML `-c key="value"` shape (M9). Writes the `0700`
    /// helper script and its `0600` JSON file; the token is on neither
    /// argv element (SP-10) - only the helper's path is, and the helper
    /// reads the token from its own file.
    static func codexArguments(paneID: PaneID, attempt: Int, token: SpawnToken, port: UInt16) throws -> [String] {
        try codexArguments(directory: HookConfigWriter.attemptDirectory(paneID: paneID, attempt: attempt), token: token, port: port)
    }

    /// Amendment 3 (A3-4): the real implementation, over an explicit,
    /// already-existing `directory` - `codexArguments(paneID:attempt:token:port:)`
    /// is a one-line call to this with `HookConfigWriter.attemptDirectory`.
    /// Two `-c` pairs: the server url and its `http_headers_helper`, quoted
    /// as Codex's own TOML `-c key="value"` shape (M9). Writes the `0700`
    /// helper script and its `0600` JSON file; the token is on neither
    /// argv element (SP-10) - only the helper's path is, and the helper
    /// reads the token from its own file.
    static func codexArguments(directory: URL, token: SpawnToken, port: UInt16) throws -> [String] {
        let jsonPath = directory.appendingPathComponent("mcp-headers.json")
        let jsonData = (try? JSONEncoder().encode(TokenHeaderPayload(token: token.hex))) ?? Data()
        guard FileManager.default.createFile(atPath: jsonPath.path, contents: jsonData, attributes: [.posixPermissions: 0o600]) else {
            throw HookConfigWriter.ConfigWriterError.couldNotWriteFile(path: jsonPath.path, underlying: nil)
        }

        let scriptPath = directory.appendingPathComponent("mcp-headers.sh")
        // Amendment 2 (F11, SP-26): Codex runs this helper SHELL-INTERPRETED
        // (measured against 0.157.0), and the real path lives under
        // `~/Library/Application Support/...`, which has a space - so both
        // the script's own read of its JSON path and the `-c` value naming
        // the script must be POSIX-shell-quoted, never bare or merely
        // double-quoted (TOML's own quoting says nothing about the shell
        // that then interprets the string).
        let scriptText = "#!/bin/sh\nexec /bin/cat \(HookConfigWriter.shellQuoted(jsonPath.path))\n"
        guard FileManager.default.createFile(atPath: scriptPath.path, contents: Data(scriptText.utf8), attributes: [.posixPermissions: 0o700]) else {
            throw HookConfigWriter.ConfigWriterError.couldNotWriteFile(path: scriptPath.path, underlying: nil)
        }

        return [
            "-c", "mcp_servers.\(serverName).url=\"http://127.0.0.1:\(port)/mcp\"",
            "-c", "mcp_servers.\(serverName).http_headers_helper=\"\(tomlEscaped(HookConfigWriter.shellQuoted(scriptPath.path)))\"",
        ]
    }

    /// Escapes `\` and `"` for embedding `text` inside a TOML basic string
    /// (`"..."`) - `text` here is always already POSIX-single-quoted
    /// (`HookConfigWriter.shellQuoted`), so this only ever needs to escape
    /// the backslashes that quoting introduced.
    private static func tomlEscaped(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            if character == "\\" || character == "\"" {
                result.append("\\")
            }
            result.append(character)
        }
        return result
    }

    private struct TokenHeaderPayload: Encodable {
        let token: String

        enum CodingKeys: String, CodingKey {
            case token = "X-Flightdeck-Token"
        }
    }

    private struct MCPServerConfig: Encodable {
        struct Headers: Encodable {
            let token: String

            enum CodingKeys: String, CodingKey {
                case token = "X-Flightdeck-Token"
            }
        }

        struct Server: Encodable {
            let type = "http"
            let url: String
            let headers: Headers
        }

        let mcpServers: [String: Server]
    }

    /// The Claude `mcp.json`'s exact bytes (plan section 11):
    /// `{mcpServers:{flightdeck:{type:"http",url:"http://127.0.0.1:<port>/mcp",headers:{"X-Flightdeck-Token":<hex>}}}}`.
    /// Separately testable from the file write, so `claudeArguments` writes
    /// exactly what this builds and nothing else.
    ///
    /// `.sortedKeys`, matching `HookConfigWriter.makeSettingsJSON`'s own
    /// reasoning: `JSONEncoder`'s default keyed-container output is NOT
    /// declaration-order-preserving - measured directly (a standalone
    /// repro of this exact struct shape, five separate process launches)
    /// to vary per PROCESS on this toolchain, though it is stable within
    /// one process. `theClaudeFileIsTheBuildersOutput` compares this
    /// function's output against the SEPARATE bytes `claudeArguments`
    /// already wrote to disk - two independent encodes of the same value -
    /// so without a pinned key order that comparison is a latent,
    /// non-deterministic flake, not a real content difference.
    static func makeClaudeMCPConfigJSON(port: UInt16, token: SpawnToken) -> Data {
        let server = MCPServerConfig.Server(url: "http://127.0.0.1:\(port)/mcp", headers: .init(token: token.hex))
        let config = MCPServerConfig(mcpServers: [serverName: server])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(config)) ?? Data()
    }
}
