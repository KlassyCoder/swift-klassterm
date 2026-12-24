import Foundation

// Usage MCP Tool and Reset Fix: the `get_usage` tool's pure report. It is
// built from the same in-memory readings the rail's footer shows, at call
// time, never carries a secure `CLAUDE_CONFIG_DIR` path (SP-U7), and never
// a Codex sessions root outside the poll's current set (SP-U16).

/// Who is asking: the caller pane, its CLI, and the account key that CLI
/// reads (a Claude config dir, or a Codex sessions root).
nonisolated struct UsageCaller: Equatable, Sendable {
    let paneID: PaneID
    let cli: CLIKind
    /// Read only when `cli == .claude`; `nil` is the default dir.
    let claudeConfigDir: String?
    /// Read only when `cli == .codex`; `nil` means unknown (a secure
    /// `CODEX_HOME`).
    let codexSessionsRoot: String?

    init(paneID: PaneID, cli: CLIKind, claudeConfigDir: String? = nil, codexSessionsRoot: String? = nil) {
        self.paneID = paneID
        self.cli = cli
        self.claudeConfigDir = claudeConfigDir
        self.codexSessionsRoot = codexSessionsRoot
    }
}

nonisolated struct UsageReport: Equatable, Sendable, Encodable {
    nonisolated struct You: Equatable, Sendable, Encodable {
        let paneId: String
        let cli: String
        let accountId: String?
        let accountUnknownReason: String?

        private enum CodingKeys: String, CodingKey {
            case paneId, cli, accountId, accountUnknownReason
        }

        /// Hand-written so an absent value is an explicit `null`, never a
        /// missing key (synthesized `Encodable` omits a `nil` optional).
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(paneId, forKey: .paneId)
            try container.encode(cli, forKey: .cli)
            try UsageReport.encodeOptional(accountId, in: &container, forKey: .accountId)
            try UsageReport.encodeOptional(accountUnknownReason, in: &container, forKey: .accountUnknownReason)
        }
    }

    nonisolated struct Window: Equatable, Sendable, Encodable {
        let window: String
        let windowMinutes: Int
        let usedPercent: Double
        let resetsAt: Date?
        let resetHasPassed: Bool?

        private enum CodingKeys: String, CodingKey {
            case window, windowMinutes, usedPercent, resetsAt, resetHasPassed
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(window, forKey: .window)
            try container.encode(windowMinutes, forKey: .windowMinutes)
            try container.encode(usedPercent, forKey: .usedPercent)
            try UsageReport.encodeOptional(resetsAt.map(UsageReport.isoText), in: &container, forKey: .resetsAt)
            try UsageReport.encodeOptional(resetHasPassed, in: &container, forKey: .resetHasPassed)
        }
    }

    nonisolated struct Account: Equatable, Sendable, Encodable {
        let id: String
        let cli: String
        let configDir: String?
        let configDirRedacted: Bool
        let sessionsRoot: String?
        let isDefault: Bool
        let isYou: Bool
        let state: String
        let observedAt: Date?
        let isStale: Bool?
        let windows: [Window]

        private enum CodingKeys: String, CodingKey {
            case id, cli, configDir, configDirRedacted, sessionsRoot, isDefault, isYou, state, observedAt, isStale, windows
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(cli, forKey: .cli)
            try UsageReport.encodeOptional(configDir, in: &container, forKey: .configDir)
            try container.encode(configDirRedacted, forKey: .configDirRedacted)
            try UsageReport.encodeOptional(sessionsRoot, in: &container, forKey: .sessionsRoot)
            try container.encode(isDefault, forKey: .isDefault)
            try container.encode(isYou, forKey: .isYou)
            try container.encode(state, forKey: .state)
            try UsageReport.encodeOptional(observedAt.map(UsageReport.isoText), in: &container, forKey: .observedAt)
            try UsageReport.encodeOptional(isStale, in: &container, forKey: .isStale)
            try container.encode(windows, forKey: .windows)
        }
    }

    let generatedAt: Date
    let staleAfterSeconds: Int
    let installedClaude: Bool
    let installedCodex: Bool
    let you: You
    let accounts: [Account]

    private enum CodingKeys: String, CodingKey {
        case generatedAt, staleAfterSeconds, installed, you, accounts
    }

    private enum InstalledKeys: String, CodingKey {
        case claude, codex
    }

    /// `installedClaude`/`installedCodex` encode as the nested `installed`
    /// object, and every date as `isoText`.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.isoText(generatedAt), forKey: .generatedAt)
        try container.encode(staleAfterSeconds, forKey: .staleAfterSeconds)
        var installed = container.nestedContainer(keyedBy: InstalledKeys.self, forKey: .installed)
        try installed.encode(installedClaude, forKey: .claude)
        try installed.encode(installedCodex, forKey: .codex)
        try container.encode(you, forKey: .you)
        try container.encode(accounts, forKey: .accounts)
    }

    /// `encode`, or an explicit `null` for an absent value.
    fileprivate static func encodeOptional<Key: CodingKey, Value: Encodable>(_ value: Value?, in container: inout KeyedEncodingContainer<Key>, forKey key: Key) throws {
        if let value {
            try container.encode(value, forKey: key)
        } else {
            try container.encodeNil(forKey: key)
        }
    }

    static func make(
        installed: Set<CLIKind>,
        claude: [String?: ClaudeUsageState],
        codex: [String: CodexUsageResult],
        caller: UsageCaller,
        publicClaudeConfigDirs: Set<String>,
        // Plan Amendment 1, finding 3 (SP-U16): the Codex sessions roots the
        // poll reads at call time; a held reading for any other root is not
        // listed (the caller's own root still is).
        publicCodexRoots: Set<String>,
        defaultCodexRoot: String,
        now: Date
    ) -> UsageReport {
        var accounts: [Account] = []
        var youAccountID: String?

        if installed.contains(.claude) || caller.cli == .claude {
            var keys = Set(claude.keys)
            if caller.cli == .claude { keys.insert(caller.claudeConfigDir) }
            if keys.isEmpty { keys.insert(nil) }
            let sorted = keys.sorted { ($0 ?? "") < ($1 ?? "") }
            var redactedCount = 0
            for key in sorted {
                let id: String
                var configDir: String?
                var redacted = false
                if let key {
                    if publicClaudeConfigDirs.contains(key) {
                        id = "claude:\(key)"
                        configDir = key
                    } else {
                        redactedCount += 1
                        id = "claude:private-\(redactedCount)"
                        redacted = true
                    }
                } else {
                    id = "claude:default"
                }
                let isYou = caller.cli == .claude && key == caller.claudeConfigDir
                if isYou { youAccountID = id }
                var state = "waiting"
                var reading: CLIUsageReading?
                switch claude[key] ?? .waiting {
                case .waiting: break
                case .yielding: state = "yielding"
                case .reading(let value):
                    state = "reading"
                    reading = value
                }
                accounts.append(account(id: id, cli: "claude", configDir: configDir, redacted: redacted, sessionsRoot: nil, isDefault: key == nil, isYou: isYou, state: state, reading: reading, now: now))
            }
        }

        if installed.contains(.codex) || caller.cli == .codex {
            var roots = Set(codex.keys).intersection(publicCodexRoots)
            if caller.cli == .codex, let root = caller.codexSessionsRoot { roots.insert(root) }
            if roots.isEmpty { roots.insert(defaultCodexRoot) }
            for root in roots.sorted() {
                let isYou = caller.cli == .codex && root == caller.codexSessionsRoot
                let id = "codex:\(root)"
                if isYou { youAccountID = id }
                var state = "none"
                var reading: CLIUsageReading?
                switch codex[root] ?? .none {
                case .none: break
                case .unrecognised: state = "unrecognised"
                case .reading(let value):
                    state = "reading"
                    reading = value
                }
                accounts.append(account(id: id, cli: "codex", configDir: nil, redacted: false, sessionsRoot: root, isDefault: root == defaultCodexRoot, isYou: isYou, state: state, reading: reading, now: now))
            }
        }

        var unknownReason: String?
        switch caller.cli {
        case .claude: break
        case .codex: if caller.codexSessionsRoot == nil { unknownReason = "secureCodexHome" }
        case .hermes: unknownReason = "STUB" // STUB (ship batch 1)
        case .shell: unknownReason = "noAccount"
        }

        return UsageReport(
            generatedAt: now,
            staleAfterSeconds: Int(UsageFormatting.staleAfterSeconds),
            installedClaude: installed.contains(.claude),
            installedCodex: installed.contains(.codex),
            you: You(paneId: caller.paneID.rawValue.uuidString.lowercased(), cli: caller.cli.rawValue, accountId: youAccountID, accountUnknownReason: unknownReason),
            accounts: accounts
        )
    }

    private static func account(id: String, cli: String, configDir: String?, redacted: Bool, sessionsRoot: String?, isDefault: Bool, isYou: Bool, state: String, reading: CLIUsageReading?, now: Date) -> Account {
        let windows = (reading?.windows ?? [])
            .sorted { minutes($0.kind) < minutes($1.kind) }
            .map { window in
                Window(
                    window: label(window.kind),
                    windowMinutes: minutes(window.kind),
                    usedPercent: window.usedPercent,
                    resetsAt: window.resetsAt,
                    resetHasPassed: window.resetsAt.map { $0 <= now }
                )
            }
        return Account(
            id: id, cli: cli, configDir: configDir, configDirRedacted: redacted, sessionsRoot: sessionsRoot,
            isDefault: isDefault, isYou: isYou, state: state,
            observedAt: reading?.observedAt,
            isStale: reading.map { now.timeIntervalSince($0.observedAt) > UsageFormatting.staleAfterSeconds },
            windows: windows
        )
    }

    private static func minutes(_ kind: UsageWindowKind) -> Int {
        switch kind {
        case .fiveHour: return 300
        case .week: return 10_080
        case .other(let minutes): return minutes
        }
    }

    private static func label(_ kind: UsageWindowKind) -> String {
        switch kind {
        case .fiveHour: return "five_hour"
        case .week: return "seven_day"
        case .other: return "other"
        }
    }

    /// Floored to whole seconds, UTC, `yyyy-MM-dd'T'HH:mm:ss'Z'`.
    static func isoText(_ date: Date) -> String {
        let floored = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: floored)
    }
}
