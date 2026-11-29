import Foundation
import os

/// MCP Server Definitions (plan sections 5.3 to 5.6): the per-spawn inputs
/// one pane receives, the spawn refusals, and the two CLIs' encodings.

nonisolated enum MCPResolvedValue: Equatable, Sendable {
    case literal(String)
    /// The name of a `KLASSTERM_MCP_SECRET_<n>` variable carrying a secure
    /// value in the child's environment. The value itself never appears
    /// here.
    case environmentVariable(String)
}

nonisolated struct MCPResolvedEntry: Equatable, Sendable {
    let name: String
    let value: MCPResolvedValue
}

nonisolated struct MCPResolvedServer: Equatable, Sendable {
    let name: String
    let transport: MCPTransport
    let command: String?
    let arguments: [String]
    let url: String?
    let environment: [MCPResolvedEntry]
    let headers: [MCPResolvedEntry]
}

nonisolated struct MCPSpawnInputs: Equatable, Sendable {
    let servers: [MCPResolvedServer]
    let secretEntries: [EnvironmentEntry]

    static let empty = MCPSpawnInputs(servers: [], secretEntries: [])
}

nonisolated enum MCPServerSpawnFailure: Error, Equatable, Sendable {
    case secureValueUnavailable(server: String, kind: MCPEntryKind, entry: String, scope: String, status: String)
    case codexConfigNameClash(server: String, path: String)
    case tooLarge(limit: Int, measured: Int)
    case configWriteFailed(String)
    case selectionUnavailable
    case selectionCatalogUnavailable
    case conflictingSelectedNames(String)
    case sessionSelectionStub

    /// Plan section 5.6's literal texts, verbatim.
    var preflightReason: String {
        switch self {
        case .secureValueUnavailable(let server, let kind, let entry, let scope, let status):
            let kindText = kind == .environment ? "environment variable" : "header"
            return "Could not read the secure \(kindText) \(entry) of MCP server \(server) (\(scope)) from the Keychain: \(status). Re-enter it or disable the server in Settings > MCP Servers, then Restart."
        case .codexConfigNameClash(let server, let path):
            return "Codex's own configuration also defines an MCP server named \(server) (\(path)). Codex merges the two and can refuse to start. Rename the server in Settings > MCP Servers or remove it from that file, then Restart."
        case .tooLarge(let limit, let measured):
            return "This pane's MCP servers need \(measured) bytes on the command line and in the environment, over the \(limit)-byte limit. Remove or shorten servers in Settings > MCP Servers, then Restart."
        case .configWriteFailed(let description):
            return "Could not write this pane's MCP server configuration: \(description). Restart to try again, or disable its MCP servers in Settings > MCP Servers."
        case .selectionUnavailable:
            return "Could not read this pane's MCP server selection."
        case .selectionCatalogUnavailable:
            return "Could not load the selected MCP servers."
        case .conflictingSelectedNames(let name):
            return "Multiple selected MCP servers use the name \(name)."
        case .sessionSelectionStub:
            return "SESSION_MCP_SPAWN_STUB"
        }
    }
}

nonisolated enum MCPLaunchConfig {
    static let secretVariablePrefix = "KLASSTERM_MCP_SECRET_"
    static let claudeConfigFileName = "mcp-servers.json"

    static func secretVariableName(ordinal: Int) -> String {
        "\(secretVariablePrefix)\(ordinal)"
    }

    /// A TOML basic string: `"` + every scalar, with `\`, `"` and the C0
    /// controls (plus DEL) escaped, everything else verbatim UTF-8, + `"`.
    static func tomlBasicString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\":
                result += "\\\\"
            case "\"":
                result += "\\\""
            case "\u{08}":
                result += "\\b"
            case "\u{09}":
                result += "\\t"
            case "\u{0A}":
                result += "\\n"
            case "\u{0C}":
                result += "\\f"
            case "\u{0D}":
                result += "\\r"
            default:
                if scalar.value <= 0x1F || scalar.value == 0x7F {
                    result += String(format: "\\u%04X", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        result += "\""
        return result
    }

    private static func literalEntries(_ entries: [MCPResolvedEntry]) -> [(name: String, value: String)] {
        entries.compactMap { entry in
            guard case .literal(let value) = entry.value else { return nil }
            return (entry.name, value)
        }
    }

    private static func secretEntries(_ entries: [MCPResolvedEntry]) -> [(name: String, variable: String)] {
        entries.compactMap { entry in
            guard case .environmentVariable(let variable) = entry.value else { return nil }
            return (entry.name, variable)
        }
    }

    private static func tomlObject(_ pairs: [(name: String, value: String)]) -> String {
        "{\(pairs.map { "\(tomlBasicString($0.name))=\(tomlBasicString($0.value))" }.joined(separator: ","))}"
    }

    /// One server's Codex `-c` value: a fixed key order, empty collections
    /// omitted, `enabled=true` always last. A stdio server with a secure
    /// environment entry runs through `/bin/sh -c <launcher>` (Q2, measured
    /// M7): the real command and its arguments travel as separate argv
    /// elements, never interpolated into the script text.
    static func codexInlineTable(_ server: MCPResolvedServer) -> String {
        var parts: [String] = []
        switch server.transport {
        case .http:
            parts.append("url=\(tomlBasicString(server.url ?? ""))")
            let plainHeaders = literalEntries(server.headers)
            if !plainHeaders.isEmpty {
                parts.append("http_headers=\(tomlObject(plainHeaders))")
            }
            let secureHeaders = secretEntries(server.headers)
            if !secureHeaders.isEmpty {
                parts.append("env_http_headers=\(tomlObject(secureHeaders.map { (name: $0.name, value: $0.variable) }))")
            }
        default:
            let plainEnv = literalEntries(server.environment)
            let secureEnv = secretEntries(server.environment)
            if secureEnv.isEmpty {
                parts.append("command=\(tomlBasicString(server.command ?? ""))")
                if !server.arguments.isEmpty {
                    parts.append("args=[\(server.arguments.map(tomlBasicString).joined(separator: ","))]")
                }
                if !plainEnv.isEmpty {
                    parts.append("env=\(tomlObject(plainEnv))")
                }
            } else {
                let mappings = secureEnv.map { (target: $0.name, source: $0.variable) }
                let script = codexSecretLauncherScript(mappings)
                let argsElements = ["-c", script, server.command ?? ""] + server.arguments
                parts.append("command=\(tomlBasicString("/bin/sh"))")
                parts.append("args=[\(argsElements.map(tomlBasicString).joined(separator: ","))]")
                if !plainEnv.isEmpty {
                    parts.append("env=\(tomlObject(plainEnv))")
                }
                parts.append("env_vars=[\(secureEnv.map { tomlBasicString($0.variable) }.joined(separator: ","))]")
            }
        }
        parts.append("enabled=true")
        return "mcp_servers.\(server.name)={\(parts.joined(separator: ","))}"
    }

    /// One `-c` pair per server, in the order given.
    static func codexArguments(_ servers: [MCPResolvedServer]) -> [String] {
        var result: [String] = []
        for server in servers {
            result.append("-c")
            result.append(codexInlineTable(server))
        }
        return result
    }

    /// `export <target>="$<source>"; unset <source>; ` repeated in order,
    /// then `exec "$0" "$@"`. Only validated identifiers are interpolated;
    /// user strings travel as positional arguments, never inside this text.
    static func codexSecretLauncherScript(_ mappings: [(target: String, source: String)]) -> String {
        var script = ""
        for mapping in mappings {
            script += "export \(mapping.target)=\"$\(mapping.source)\"; unset \(mapping.source); "
        }
        script += "exec \"$0\" \"$@\""
        return script
    }

    private static func jsonValues(_ entries: [MCPResolvedEntry]) -> [String: String] {
        var result: [String: String] = [:]
        for entry in entries {
            switch entry.value {
            case .literal(let value):
                result[entry.name] = value
            case .environmentVariable(let variable):
                result[entry.name] = "${\(variable)}"
            }
        }
        return result
    }

    /// `{"mcpServers":{<name>:{...}}}`, secure values as
    /// `"${KLASSTERM_MCP_SECRET_n}"`, empty `args`/`env`/`headers` omitted,
    /// keys sorted (R26: the bytes must decode back exactly, with no
    /// trailing junk).
    static func claudeConfigJSON(_ servers: [MCPResolvedServer]) -> Data {
        var mcpServers: [String: Any] = [:]
        for server in servers {
            var object: [String: Any]
            switch server.transport {
            case .http:
                object = ["type": "http", "url": server.url ?? ""]
                let headers = jsonValues(server.headers)
                if !headers.isEmpty { object["headers"] = headers }
            default:
                object = ["type": "stdio", "command": server.command ?? ""]
                if !server.arguments.isEmpty { object["args"] = server.arguments }
                let env = jsonValues(server.environment)
                if !env.isEmpty { object["env"] = env }
            }
            mcpServers[server.name] = object
        }
        let root: [String: Any] = ["mcpServers": mcpServers]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else {
            // Unreachable in practice: every value above is a plain string,
            // array of strings, or a string-keyed dictionary of strings.
            Log.store.error("MCPLaunchConfig: claudeConfigJSON's own literal input failed to serialize - this should be unreachable")
            return Data("{}".utf8)
        }
        return data
    }

    static func claudeArguments(configPath: String) -> [String] {
        ["--mcp-config", configPath]
    }

    /// Sum over every Codex MCP argv element of (UTF-8 bytes + 1) plus sum
    /// over every MCP secret env entry `NAME=value` of (UTF-8 bytes + 1)
    /// (plan section 5.8).
    static func spawnBytes(codexArguments: [String], secretEntries: [EnvironmentEntry]) -> Int {
        let argvBytes = codexArguments.reduce(0) { $0 + $1.utf8.count + 1 }
        let secretBytes = secretEntries.reduce(0) { $0 + "\($1.name)=\($1.value)".utf8.count + 1 }
        return argvBytes + secretBytes
    }
}
