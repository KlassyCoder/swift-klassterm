import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, plan section 5.5 and 5.6: the Codex TOML
/// encoding, the `/bin/sh -c` launcher (user decision Q2), the Claude
/// `mcp-servers.json` object, the spawn-byte measure, and the refusal texts
/// (rows R24 to R26, R35; properties SP-M1, SP-M9).
///
/// **Every expected string is the plan's literal table or is written out
/// by hand from its rules**, never produced by `MCPLaunchConfig` itself.
/// Where a raw string (`#"..."#`) holds an expected value, a `\n` in it is
/// the two characters backslash and `n`, exactly as TOML must see them.
@Suite("MCP launch configuration encodings (MCP Server Definitions)")
struct MCPLaunchConfigTests {

    private static func stdio(_ name: String, command: String, arguments: [String] = [], environment: [MCPResolvedEntry] = []) -> MCPResolvedServer {
        MCPResolvedServer(name: name, transport: .stdio, command: command, arguments: arguments, url: nil, environment: environment, headers: [])
    }

    private static func http(_ name: String, url: String, headers: [MCPResolvedEntry]) -> MCPResolvedServer {
        MCPResolvedServer(name: name, transport: .http, command: nil, arguments: [], url: url, environment: [], headers: headers)
    }

    private static func literal(_ name: String, _ value: String) -> MCPResolvedEntry {
        MCPResolvedEntry(name: name, value: .literal(value))
    }

    private static func secret(_ name: String, _ variable: String) -> MCPResolvedEntry {
        MCPResolvedEntry(name: name, value: .environmentVariable(variable))
    }

    // MARK: - Names

    /// **Plan 5.4 and 5.5.** The secret variable naming and the Claude file
    /// name, which the sibling messaging branch's `mcp.json` must never
    /// collide with (plan "Read this first" item 1).
    ///
    /// Production edit that makes this fail: rename the file `mcp.json`, or
    /// number secrets from 0.
    @Test func theSecretVariableNamesAndTheFileNameAreThePlans() {
        #expect(MCPLaunchConfig.secretVariablePrefix == "FLIGHTDECK_MCP_SECRET_")
        #expect(MCPLaunchConfig.secretVariableName(ordinal: 1) == "FLIGHTDECK_MCP_SECRET_1")
        #expect(MCPLaunchConfig.secretVariableName(ordinal: 12) == "FLIGHTDECK_MCP_SECRET_12")
        #expect(MCPLaunchConfig.claudeConfigFileName == "mcp-servers.json")
        #expect(MCPLaunchConfig.claudeArguments(configPath: "/tmp/x/mcp-servers.json") == ["--mcp-config", "/tmp/x/mcp-servers.json"])
    }

    // MARK: - SP-M9: TOML basic strings (plan 5.5 literal table)

    /// **SP-M9, R24: the plan's literal table, verbatim,** plus the three
    /// named short escapes the table's rule lists and two further control
    /// scalars. Every other scalar passes through as UTF-8.
    ///
    /// Production edit that makes this fail (the plan's falsifier): drop
    /// the `\\` escape; emit lowercase hex; or escape `]`/`=`.
    @Test func tomlBasicStringsEscapeExactlyThePlansTable() {
        let table: [(input: String, expected: String)] = [
            ("a\"b", #""a\"b""#),
            ("a\\b", #""a\\b""#),
            ("line1\nline2", #""line1\nline2""#),
            ("]", #""]""#),
            ("x=y", #""x=y""#),
            ("t\tb", #""t\tb""#),
            ("\u{1F}", #""\u001F""#),
            ("\u{7F}", #""\u007F""#),
            ("\u{00E9}", "\"\u{00E9}\""),
            ("\u{8}", #""\b""#),
            ("\u{C}", #""\f""#),
            ("\r", #""\r""#),
            ("\u{1}", #""\u0001""#),
            ("", #""""#),
        ]
        for row in table {
            #expect(MCPLaunchConfig.tomlBasicString(row.input) == row.expected)
        }
    }

    // MARK: - Codex inline tables (plan 5.5)

    /// **Plan 5.5, stdio with no secure env:** fixed key order, empty
    /// collections omitted, `enabled=true` last; env keys always quoted.
    ///
    /// Production edit that makes this fail: emit `args=[]` for no
    /// arguments; put `enabled` first; or leave an env key bare.
    @Test func aPlainStdioServerEncodesInTheFixedKeyOrder() {
        #expect(MCPLaunchConfig.codexInlineTable(Self.stdio("s1", command: "/bin/echo", arguments: ["a"])) == #"mcp_servers.s1={command="/bin/echo",args=["a"],enabled=true}"#)
        #expect(MCPLaunchConfig.codexInlineTable(Self.stdio("s2", command: "/c", environment: [Self.literal("K", "v"), Self.literal("K2", "w")])) == #"mcp_servers.s2={command="/c",env={"K"="v","K2"="w"},enabled=true}"#)
        #expect(MCPLaunchConfig.codexInlineTable(Self.stdio("bare", command: "/bin/true")) == #"mcp_servers.bare={command="/bin/true",enabled=true}"#)
    }

    /// **Q2, plan 5.5, measured M7: a secure stdio env value in Codex.** The
    /// server runs through `/bin/sh -c <launcher>` with the real command and
    /// its arguments as positional parameters; the launcher copies
    /// `FLIGHTDECK_MCP_SECRET_1` to the server's own name and unsets it;
    /// `env_vars` passes the Flightdeck variable through; literal env stays
    /// in `env`.
    ///
    /// Production edit that makes this fail: interpolate the user's command
    /// into the script text; forget `env_vars`; or put the secret name in
    /// `env`.
    @Test func aSecureStdioEnvValueRunsThroughTheShellLauncher() {
        let server = Self.stdio("gh", command: "/usr/bin/gh-mcp", arguments: ["--flag"], environment: [
            Self.literal("K", "v"),
            Self.secret("GITHUB_TOKEN", "FLIGHTDECK_MCP_SECRET_1"),
        ])
        let expected = #"mcp_servers.gh={command="/bin/sh",args=["-c","export GITHUB_TOKEN=\"$FLIGHTDECK_MCP_SECRET_1\"; unset FLIGHTDECK_MCP_SECRET_1; exec \"$0\" \"$@\"","/usr/bin/gh-mcp","--flag"],env={"K"="v"},env_vars=["FLIGHTDECK_MCP_SECRET_1"],enabled=true}"#
        #expect(MCPLaunchConfig.codexInlineTable(server) == expected)
    }

    /// **Plan 5.5, the launcher text.** One mapping is the plan's example
    /// verbatim; two mappings repeat the `export ...; unset ...; ` pair in
    /// order before the one `exec`.
    ///
    /// Production edit that makes this fail: `exec` before the exports; or
    /// omit the `unset`.
    @Test func theLauncherScriptIsThePlansExample() {
        #expect(MCPLaunchConfig.codexSecretLauncherScript([(target: "GITHUB_TOKEN", source: "FLIGHTDECK_MCP_SECRET_1")]) == #"export GITHUB_TOKEN="$FLIGHTDECK_MCP_SECRET_1"; unset FLIGHTDECK_MCP_SECRET_1; exec "$0" "$@""#)
        #expect(MCPLaunchConfig.codexSecretLauncherScript([(target: "A", source: "FLIGHTDECK_MCP_SECRET_1"), (target: "B", source: "FLIGHTDECK_MCP_SECRET_2")]) == #"export A="$FLIGHTDECK_MCP_SECRET_1"; unset FLIGHTDECK_MCP_SECRET_1; export B="$FLIGHTDECK_MCP_SECRET_2"; unset FLIGHTDECK_MCP_SECRET_2; exec "$0" "$@""#)
    }

    /// **Plan 5.5 and 5.8, http.** Plain headers in `http_headers`, secure
    /// ones in `env_http_headers` naming the secret variable (measured M7).
    /// The plan 5.8 server `h` is exactly 114 bytes.
    ///
    /// Production edit that makes this fail: put a secure header's variable
    /// name in `http_headers` (Codex would send the name as the value); or
    /// use `bearer_token_env_var`.
    @Test func anHttpServerSplitsPlainAndSecureHeaders() {
        let both = Self.http("h", url: "https://x.test/mcp", headers: [Self.literal("X-Plain", "p"), Self.secret("Authorization", "FLIGHTDECK_MCP_SECRET_1")])
        #expect(MCPLaunchConfig.codexInlineTable(both) == #"mcp_servers.h={url="https://x.test/mcp",http_headers={"X-Plain"="p"},env_http_headers={"Authorization"="FLIGHTDECK_MCP_SECRET_1"},enabled=true}"#)

        let planH = Self.http("h", url: "https://x.test/mcp", headers: [Self.secret("Authorization", "FLIGHTDECK_MCP_SECRET_1")])
        let value = MCPLaunchConfig.codexInlineTable(planH)
        #expect(value == #"mcp_servers.h={url="https://x.test/mcp",env_http_headers={"Authorization"="FLIGHTDECK_MCP_SECRET_1"},enabled=true}"#)
        #expect(value.utf8.count == 114)
    }

    /// **R24, measured M8: hostile values.** Quote, newline, `]`, backslash
    /// in arguments; `=`, a C0 control and a non-ASCII letter in env values:
    /// each is one TOML basic string, escaped per the table, so Codex reads
    /// the arguments back as `q"uote`, `nl<LF>x`, `]`, `back\slash`.
    ///
    /// Production edit that makes this fail: build any value by string
    /// concatenation instead of `tomlBasicString`.
    @Test func hostileValuesEncodeExactly() {
        let server = Self.stdio("ok-name_1", command: "/bin/echo", arguments: ["q\"uote", "nl\nx", "]", "back\\slash"], environment: [
            Self.literal("A", "="),
            Self.literal("B", "\u{1F}"),
            Self.literal("C", "\u{00E9}"),
        ])
        let expected = "mcp_servers.ok-name_1={command=\"/bin/echo\",args=[\"q\\\"uote\",\"nl\\nx\",\"]\",\"back\\\\slash\"],env={\"A\"=\"=\",\"B\"=\"\\u001F\",\"C\"=\"\u{00E9}\"},enabled=true}"
        #expect(MCPLaunchConfig.codexInlineTable(server) == expected)
    }

    /// **Plan 5.5 argv, SP-M8's Codex half starts here.** One `-c` pair per
    /// server, in the order given (the registry hands them over sorted by
    /// name).
    ///
    /// Production edit that makes this fail: join every server into one
    /// `-c` value; or drop the `-c`.
    @Test func codexArgumentsAreOneDashCPairPerServer() {
        let args = MCPLaunchConfig.codexArguments([
            Self.stdio("a", command: "/bin/true"),
            Self.stdio("b", command: "/bin/false"),
        ])
        #expect(args == [
            "-c", #"mcp_servers.a={command="/bin/true",enabled=true}"#,
            "-c", #"mcp_servers.b={command="/bin/false",enabled=true}"#,
        ])
    }

    // MARK: - Claude JSON (R26)

    /// **R26, measured M2/M16.** The exact bytes decode back (no trailing
    /// junk, which Claude rejects) to the expected object: `type`, the
    /// fields, empty collections omitted, secure values as
    /// `${FLIGHTDECK_MCP_SECRET_n}`. Keys are sorted (`bare` < `gh` < `h`).
    ///
    /// Production edit that makes this fail: build the JSON by string
    /// concatenation; write a secure value as its variable's bare name;
    /// or emit `"args":[]`.
    @Test func theClaudeFileDecodesToTheExpectedObject() throws {
        let servers = [
            Self.stdio("bare", command: "/bin/true"),
            Self.stdio("gh", command: "/usr/bin/gh-mcp", arguments: ["--flag"], environment: [Self.literal("K", "v"), Self.secret("GITHUB_TOKEN", "FLIGHTDECK_MCP_SECRET_1")]),
            Self.http("h", url: "https://x.test/mcp", headers: [Self.literal("X-Plain", "p"), Self.secret("Authorization", "FLIGHTDECK_MCP_SECRET_2")]),
        ]
        let data = MCPLaunchConfig.claudeConfigJSON(servers)
        let decoded = try JSONSerialization.jsonObject(with: data)
        let expected: [String: Any] = [
            "mcpServers": [
                "bare": ["type": "stdio", "command": "/bin/true"],
                "gh": [
                    "type": "stdio",
                    "command": "/usr/bin/gh-mcp",
                    "args": ["--flag"],
                    "env": ["K": "v", "GITHUB_TOKEN": "${FLIGHTDECK_MCP_SECRET_1}"],
                ],
                "h": [
                    "type": "http",
                    "url": "https://x.test/mcp",
                    "headers": ["X-Plain": "p", "Authorization": "${FLIGHTDECK_MCP_SECRET_2}"],
                ],
            ],
        ]
        let decodedDictionary = try #require(decoded as? NSDictionary, "the file is not a JSON object")
        #expect(decodedDictionary == expected as NSDictionary)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.hasPrefix(#"{"mcpServers":{"bare":{"command":"#), "keys are not sorted: \(text.prefix(60))")
    }

    // MARK: - SP-M1: no secure value on disk or argv

    /// **SP-M1.** Two secure values held only by the secure store, resolved
    /// through the registry: neither marker appears in the Claude file's
    /// bytes or in any Codex argv element, and each appears exactly once,
    /// as the value of one secret environment entry.
    ///
    /// Production edit that makes this fail (the plan's falsifier):
    /// `claudeConfigJSON` writes the plaintext for a secure entry; or
    /// `resolveForSpawn` resolves a secure entry to `.literal(value)`.
    @MainActor
    @Test func secureValuesAppearOnlyInTheSecretEntries() throws {
        let envMarker = "s3cr3t-marker-7f"
        let headerMarker = "s3cr3t-header-9c"
        let envEntry = MCPFixture.secure(.environment, "GITHUB_TOKEN", valueBytes: envMarker.utf8.count)
        let headerEntry = MCPFixture.secure(.header, "Authorization", valueBytes: headerMarker.utf8.count)
        let store = FakeMCPServerStore(rows: [
            MCPFixture.stdio("gh", command: "/usr/bin/gh-mcp", environment: [envEntry]),
            MCPFixture.http("h", headers: [headerEntry]),
        ])
        let secure = FakeSecureValueStore()
        secure.seed(account: MCPFixture.account(envEntry.id), value: envMarker)
        secure.seed(account: MCPFixture.account(headerEntry.id), value: headerMarker)
        let registry = MCPServerRegistry(store: store, secureStore: secure, isReadOnly: false)
        registry.load()

        let result = registry.resolveForSpawn(projectID: nil, workstreamID: nil, describeScope: { _ in "global" })
        guard case .success(let inputs) = result else {
            Issue.record("resolution failed: \(result)")
            return
        }
        try #require(inputs.servers.map(\.name) == ["gh", "h"], "premise: both servers resolved")

        let fileText = String(decoding: MCPLaunchConfig.claudeConfigJSON(inputs.servers), as: UTF8.self)
        let argv = MCPLaunchConfig.codexArguments(inputs.servers)
        try #require(argv.count == 4, "premise: two -c pairs were encoded")
        for marker in [envMarker, headerMarker] {
            #expect(!fileText.contains(marker))
            #expect(!argv.contains { $0.contains(marker) })
            #expect(inputs.secretEntries.filter { $0.value == marker }.count == 1)
        }
        #expect(inputs.secretEntries.map(\.name) == ["FLIGHTDECK_MCP_SECRET_1", "FLIGHTDECK_MCP_SECRET_2"])
    }

    // MARK: - R35: the spawn-byte measure (plan 5.8)

    /// **Plan 5.8 arithmetic.** Each argv element and each `NAME=value`
    /// entry counts its UTF-8 bytes plus one. The 32,059-byte `s1` value
    /// with its `-c`: 32,063. A secret entry `FLIGHTDECK_MCP_SECRET_1` with
    /// a 10-byte value: 24 + 10 + 1 = 35. The `h` pair: 118.
    ///
    /// Production edit that makes this fail: drop the `+ 1`; or count
    /// characters rather than bytes.
    @Test func spawnBytesCountEachElementPlusOne() {
        let s1 = "mcp_servers.s1={command=\"/bin/echo\",args=[\"" + MCPFixture.bigArgument + "\"],enabled=true}"
        #expect(s1.utf8.count == 32_059, "fixture premise: the plan's 32,059-byte value")
        #expect(MCPLaunchConfig.spawnBytes(codexArguments: ["-c", s1], secretEntries: []) == 32_063)
        #expect(MCPLaunchConfig.spawnBytes(codexArguments: ["-c", s1], secretEntries: [EnvironmentEntry("FLIGHTDECK_MCP_SECRET_1", "0123456789")]) == 32_063 + 35)
        let h = #"mcp_servers.h={url="https://x.test/mcp",env_http_headers={"Authorization"="FLIGHTDECK_MCP_SECRET_1"},enabled=true}"#
        #expect(MCPLaunchConfig.spawnBytes(codexArguments: ["-c", h], secretEntries: []) == 118)
        #expect(MCPLaunchConfig.spawnBytes(codexArguments: [], secretEntries: [EnvironmentEntry("K", "\u{00E9}")]) == 1 + 1 + 2 + 1)
    }

    // MARK: - Plan 5.6: refusal texts

    /// **Plan 5.6, every spawn refusal verbatim.** `<N>` is a plain number
    /// (the plan's own `131072-byte` spelling).
    ///
    /// Production edit that makes this fail: any wording change; or a
    /// thousands separator in the byte counts.
    @Test func theRefusalTextsAreThePlansLiterals() {
        #expect(MCPServerSpawnFailure.secureValueUnavailable(server: "gh", kind: .environment, entry: "GITHUB_TOKEN", scope: "global", status: "not found").preflightReason
            == "Could not read the secure environment variable GITHUB_TOKEN of MCP server gh (global) from the Keychain: not found. Re-enter it or disable the server in Settings > MCP Servers, then Restart.")
        #expect(MCPServerSpawnFailure.secureValueUnavailable(server: "h", kind: .header, entry: "Authorization", scope: "project Alpha", status: "OSStatus -25293").preflightReason
            == "Could not read the secure header Authorization of MCP server h (project Alpha) from the Keychain: OSStatus -25293. Re-enter it or disable the server in Settings > MCP Servers, then Restart.")
        #expect(MCPServerSpawnFailure.codexConfigNameClash(server: "dup", path: "/Users/x/.codex/config.toml").preflightReason
            == "Codex's own configuration also defines an MCP server named dup (/Users/x/.codex/config.toml). Codex merges the two and can refuse to start. Rename the server in Settings > MCP Servers or remove it from that file, then Restart.")
        #expect(MCPServerSpawnFailure.tooLarge(limit: 131_072, measured: 160_315).preflightReason
            == "This pane's MCP servers need 160315 bytes on the command line and in the environment, over the 131072-byte limit. Remove or shorten servers in Settings > MCP Servers, then Restart.")
        #expect(MCPServerSpawnFailure.configWriteFailed("disk full").preflightReason
            == "Could not write this pane's MCP server configuration: disk full. Restart to try again, or disable its MCP servers in Settings > MCP Servers.")
    }

    // MARK: - R20: the transport raw values

    /// **R20.** `stdio` and `http` round-trip; anything else is
    /// `.unsupported(raw)` carrying the raw text, and writes back unchanged.
    ///
    /// Production edit that makes this fail: fail the decode on an unknown
    /// value; or lose the raw text.
    @Test func transportRawValuesRoundTripAndUnknownsAreKept() {
        #expect(MCPTransport(rawValue: "stdio") == .stdio)
        #expect(MCPTransport(rawValue: "http") == .http)
        #expect(MCPTransport(rawValue: "sse") == .unsupported("sse"))
        #expect(MCPTransport.stdio.rawValue == "stdio")
        #expect(MCPTransport.http.rawValue == "http")
        #expect(MCPTransport.unsupported("sse").rawValue == "sse")
    }
}
