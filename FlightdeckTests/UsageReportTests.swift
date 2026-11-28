import Foundation
import Testing
@testable import Flightdeck

/// Usage MCP Tool and Reset Fix, batch 3: `UsageReport.make`, the pure
/// report behind the `get_usage` MCP tool, and its hand-written JSON
/// encoding. Rows R-B1 to R-B16 (matrix rows B4-B18, properties SP-U7 and
/// SP-U8).
///
/// Every expected value is a literal: dates are written as epoch literals
/// with their UTC text beside them (1_790_690_000 = 2026-09-29T13:53:20Z,
/// 1_790_700_000 = 2026-09-29T16:40:00Z, 1_791_200_000 =
/// 2026-10-05T11:33:20Z), never produced by `UsageReport.isoText` itself.
/// The JSON is read back through `JSONValue` (Codable only), never
/// `JSONSerialization`, and string checks walk the decoded tree so that a
/// `JSONEncoder`'s `\/` slash escaping cannot hide or fake a match.
@Suite("Usage report (get_usage)")
struct UsageReportTests {

    // MARK: - Fixtures

    /// 1790690000 = 2026-09-29T13:53:20Z.
    static let t0 = Date(timeIntervalSince1970: 1_790_690_000)
    static let defaultRoot = "/h/.codex/sessions"
    /// Uppercase in `uuidString` ("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"),
    /// so the lowercase `paneId` the shape pins is a real transformation.
    static let callerID = PaneID(UUID(uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xBB, 0xBB, 0xCC, 0xCC, 0xDD, 0xDD, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE)))
    static let callerIDText = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    static func date(_ offset: TimeInterval) -> Date {
        t0.addingTimeInterval(offset)
    }

    /// The pinned Claude windows, deliberately in week-then-five order so the
    /// report's own length ordering is observable.
    static func claudePinned(observedAt: Date) -> ClaudeUsageState {
        .reading(CLIUsageReading(kind: .claude, windows: [
            UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: Date(timeIntervalSince1970: 1_791_200_000)),
            UsageWindow(kind: .fiveHour, usedPercent: 42.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000)),
        ], observedAt: observedAt))
    }

    /// A Codex weekly reading resetting at t0 + 400000 s.
    static func codexWeek(_ percent: Double, observedAt: Date) -> CodexUsageResult {
        .reading(CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: .week, usedPercent: percent, resetsAt: date(400_000))], observedAt: observedAt))
    }

    static func report(
        installed: Set<CLIKind> = [.claude, .codex],
        claude: [String?: ClaudeUsageState] = [:],
        codex: [String: CodexUsageResult] = [:],
        caller: UsageCaller,
        publicDirs: Set<String> = [],
        publicCodexRoots: Set<String>? = nil,
        now: Date = UsageReportTests.date(60)
    ) -> UsageReport {
        // Plan Amendment 1, finding 3: `nil` means "every root in `codex` is
        // polled", so every test written before the filter is unchanged.
        UsageReport.make(installed: installed, claude: claude, codex: codex, caller: caller, publicClaudeConfigDirs: publicDirs, publicCodexRoots: publicCodexRoots ?? Set(codex.keys), defaultCodexRoot: defaultRoot, now: now)
    }

    static func claudeCaller(_ dir: String? = nil) -> UsageCaller {
        UsageCaller(paneID: callerID, cli: .claude, claudeConfigDir: dir)
    }

    static func codexCaller(_ root: String?) -> UsageCaller {
        UsageCaller(paneID: callerID, cli: .codex, codexSessionsRoot: root)
    }

    /// Encodes with a plain `JSONEncoder` and reads it back as `JSONValue`.
    static func decoded(_ report: UsageReport) throws -> JSONValue {
        let data = try JSONEncoder().encode(report)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func objectKeys(_ value: JSONValue?) -> Set<String>? {
        guard case .object(let dictionary)? = value else { return nil }
        return Set(dictionary.keys)
    }

    static func elements(_ value: JSONValue?) -> [JSONValue]? {
        guard case .array(let items)? = value else { return nil }
        return items
    }

    /// Every string in the tree, object keys included.
    static func allStrings(_ value: JSONValue) -> [String] {
        switch value {
        case .string(let text): return [text]
        case .array(let items): return items.flatMap { allStrings($0) }
        case .object(let dictionary): return dictionary.flatMap { [$0.key] + allStrings($0.value) }
        case .number, .bool, .null: return []
        }
    }

    static func account(_ report: UsageReport, _ id: String) -> UsageReport.Account? {
        report.accounts.first { $0.id == id }
    }

    // MARK: - R-B1 / R-B2: the shape

    /// The R-B1 report: both CLIs installed, one default-dir Claude reading
    /// observed at t0, no Codex results, a default-dir Claude caller, now
    /// t0 + 60.
    static func pinnedReport() -> UsageReport {
        report(claude: [nil: claudePinned(observedAt: t0)], caller: claudeCaller())
    }

    /// **R-B1** (rows B4's reading case, B12's Codex default row, B18's
    /// ordering). The report's value and its JSON are both pinned. Values:
    /// `generatedAt` is now (t0 + 60 = 2026-09-29T13:54:20Z); the Claude
    /// default account is first, `isYou` and `isDefault`, observed at t0,
    /// not stale (60 s <= 3600 s), windows ordered five (300 min) before
    /// week (10080 min) although the reading lists the week first; the
    /// Codex default root, with no result, is one `none` account.
    ///
    /// Production edit that makes this fail: drop the empty-Codex default
    /// account; keep the reading's window order; encode a `Date` as a number
    /// (the default `JSONEncoder` strategy); uppercase `paneId`; flatten
    /// `installed` into `installedClaude`/`installedCodex` keys.
    @Test func theReportShapeIsPinned() throws {
        let report = Self.pinnedReport()
        let expected = UsageReport(
            generatedAt: Self.date(60),
            staleAfterSeconds: 3_600,
            installedClaude: true,
            installedCodex: true,
            you: UsageReport.You(paneId: Self.callerIDText, cli: "claude", accountId: "claude:default", accountUnknownReason: nil),
            accounts: [
                UsageReport.Account(
                    id: "claude:default", cli: "claude", configDir: nil, configDirRedacted: false, sessionsRoot: nil,
                    isDefault: true, isYou: true, state: "reading", observedAt: Self.t0, isStale: false,
                    windows: [
                        UsageReport.Window(window: "five_hour", windowMinutes: 300, usedPercent: 42.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000), resetHasPassed: false),
                        UsageReport.Window(window: "seven_day", windowMinutes: 10_080, usedPercent: 18.5, resetsAt: Date(timeIntervalSince1970: 1_791_200_000), resetHasPassed: false),
                    ]
                ),
                UsageReport.Account(
                    id: "codex:/h/.codex/sessions", cli: "codex", configDir: nil, configDirRedacted: false, sessionsRoot: "/h/.codex/sessions",
                    isDefault: true, isYou: false, state: "none", observedAt: nil, isStale: nil, windows: []
                ),
            ]
        )
        #expect(report == expected)

        let five: JSONValue = .object([
            "window": .string("five_hour"), "windowMinutes": .number(300), "usedPercent": .number(42.0),
            "resetsAt": .string("2026-09-29T16:40:00Z"), "resetHasPassed": .bool(false),
        ])
        let week: JSONValue = .object([
            "window": .string("seven_day"), "windowMinutes": .number(10_080), "usedPercent": .number(18.5),
            "resetsAt": .string("2026-10-05T11:33:20Z"), "resetHasPassed": .bool(false),
        ])
        let claudeAccount: JSONValue = .object([
            "id": .string("claude:default"), "cli": .string("claude"), "configDir": .null, "configDirRedacted": .bool(false),
            "sessionsRoot": .null, "isDefault": .bool(true), "isYou": .bool(true), "state": .string("reading"),
            "observedAt": .string("2026-09-29T13:53:20Z"), "isStale": .bool(false), "windows": .array([five, week]),
        ])
        let codexAccount: JSONValue = .object([
            "id": .string("codex:/h/.codex/sessions"), "cli": .string("codex"), "configDir": .null, "configDirRedacted": .bool(false),
            "sessionsRoot": .string("/h/.codex/sessions"), "isDefault": .bool(true), "isYou": .bool(false), "state": .string("none"),
            "observedAt": .null, "isStale": .null, "windows": .array([]),
        ])
        let you: JSONValue = .object([
            "paneId": .string(Self.callerIDText), "cli": .string("claude"), "accountId": .string("claude:default"), "accountUnknownReason": .null,
        ])
        let expectedJSON: JSONValue = .object([
            "generatedAt": .string("2026-09-29T13:54:20Z"),
            "staleAfterSeconds": .number(3_600),
            "installed": .object(["claude": .bool(true), "codex": .bool(true)]),
            "you": you,
            "accounts": .array([claudeAccount, codexAccount]),
        ])
        #expect(try Self.decoded(report) == expectedJSON)
    }

    /// **R-B2** (SP-U8). Every documented key is present and an absent value
    /// is an explicit `null`, not a missing key: the Codex account's
    /// `observedAt`, `isStale` and `configDir`, the Claude account's
    /// `sessionsRoot`, and `you.accountUnknownReason`. The top level has
    /// exactly five keys, and every account exactly eleven. Paired positive:
    /// the same keys carry values where the report has them (the Claude
    /// account's `observedAt` is a string).
    ///
    /// Production edit that makes this fail (M-B1): synthesized `Encodable`
    /// (it calls `encodeIfPresent`, so each `nil` key goes missing, and the
    /// top level gains `installedClaude`/`installedCodex`).
    @Test func absentValuesAreExplicitNull() throws {
        let json = try Self.decoded(Self.pinnedReport())
        #expect(Self.objectKeys(json) == ["generatedAt", "staleAfterSeconds", "installed", "you", "accounts"])
        let accounts = try #require(Self.elements(json["accounts"]), "an accounts array")
        try #require(accounts.count == 2, "premise: a Claude and a Codex account")
        let accountKeys: Set<String> = ["id", "cli", "configDir", "configDirRedacted", "sessionsRoot", "isDefault", "isYou", "state", "observedAt", "isStale", "windows"]
        for account in accounts {
            #expect(Self.objectKeys(account) == accountKeys)
        }
        let claude = try #require(accounts.first { $0["id"] == .string("claude:default") }, "the Claude account")
        let codex = try #require(accounts.first { $0["id"] == .string("codex:/h/.codex/sessions") }, "the Codex account")
        #expect(codex["observedAt"] == .null)
        #expect(codex["isStale"] == .null)
        #expect(codex["configDir"] == .null)
        #expect(claude["sessionsRoot"] == .null)
        #expect(json["you"]?["accountUnknownReason"] == .null)
        #expect(claude["observedAt"] == .string("2026-09-29T13:53:20Z"), "paired positive: a present value is not null")
    }

    // MARK: - R-B3 / R-B4: Claude accounts

    /// **R-B3** (row B4). No Claude readings at all and a default-dir Claude
    /// caller: one `claude:default` account, `waiting`, `isYou`, with no
    /// windows, no `observedAt` and no staleness. Claude alone is installed,
    /// so no Codex account appears.
    ///
    /// Production edit that makes this fail: list nothing when `claude` is
    /// empty; mark the synthetic account `reading`; list Codex although it
    /// is not installed.
    @Test func noClaudeReadingIsOneWaitingDefaultAccount() {
        let report = Self.report(installed: [.claude], caller: Self.claudeCaller())
        #expect(report.accounts == [UsageReport.Account(
            id: "claude:default", cli: "claude", configDir: nil, configDirRedacted: false, sessionsRoot: nil,
            isDefault: true, isYou: true, state: "waiting", observedAt: nil, isStale: nil, windows: []
        )])
        #expect(report.you.accountId == "claude:default")
    }

    /// **R-B4** (row B5). The caller's key `/cfg/D2` has no reading while
    /// `/cfg/D1` does: both are listed, sorted by path, D1 `reading` and not
    /// the caller's, D2 a synthetic `waiting` account marked `isYou`. The
    /// default key, absent from both, is not listed.
    ///
    /// Production edit that makes this fail (M-B6): list only the keys of
    /// `claude`, dropping the caller's own; also list the default key.
    @Test func theCallersKeyIsListedEvenWithoutAReading() {
        let report = Self.report(installed: [.claude], claude: ["/cfg/D1": Self.claudePinned(observedAt: Self.t0)], caller: Self.claudeCaller("/cfg/D2"), publicDirs: ["/cfg/D1", "/cfg/D2"])
        #expect(report.accounts.map(\.id) == ["claude:/cfg/D1", "claude:/cfg/D2"])
        #expect(report.accounts.map(\.state) == ["reading", "waiting"])
        #expect(report.accounts.map(\.isYou) == [false, true])
        #expect(report.accounts.map(\.configDir) == ["/cfg/D1", "/cfg/D2"])
        #expect(report.accounts.map(\.isDefault) == [false, false])
        #expect(report.you.accountId == "claude:/cfg/D2")
    }

    // MARK: - R-B5 / R-B6: redaction (SP-U7)

    /// **R-B5** (rows B6, B7; SP-U7). The caller's key
    /// `/Users/x/.claude-secret-acct` is not in the public set; `/cfg/pub`
    /// is. Sort order: `"/Users/..." < "/cfg/..."` (uppercase U is 0x55,
    /// lowercase c is 0x63), so the secret account is first. It reads
    /// `claude:private-1`, `configDir` null, `configDirRedacted` true,
    /// `isYou` true, and `you.accountId` names it the same way. No string in
    /// the encoded output (keys included) contains the path or its last
    /// component, and the raw text does not contain `claude-secret-acct`
    /// either (that needle has no slash, so escaping cannot hide it).
    /// Paired positive: the public account keeps `/cfg/pub` as its
    /// `configDir` and id, decoded from the same output.
    ///
    /// Production edit that makes this fail: M-B2, emit every key as
    /// `configDir`; M-B3, label a redacted account with its last path
    /// component; treat every key as public.
    @Test func aSecureConfigDirIsRedacted() throws {
        let secret = "/Users/x/.claude-secret-acct"
        let report = Self.report(
            installed: [.claude],
            claude: [secret: Self.claudePinned(observedAt: Self.t0), "/cfg/pub": Self.claudePinned(observedAt: Self.t0)],
            caller: Self.claudeCaller(secret),
            publicDirs: ["/cfg/pub"]
        )
        #expect(report.accounts.map(\.id) == ["claude:private-1", "claude:/cfg/pub"])
        let redacted = try #require(Self.account(report, "claude:private-1"), "the redacted account")
        #expect(redacted.configDir == nil)
        #expect(redacted.configDirRedacted)
        #expect(redacted.isYou)
        #expect(report.you.accountId == "claude:private-1")

        let text = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        #expect(!text.contains("claude-secret-acct"))
        let strings = Self.allStrings(try Self.decoded(report))
        #expect(!strings.contains { $0.contains(secret) || $0.contains("claude-secret-acct") })
        #expect(strings.contains("/cfg/pub"), "paired positive: the public dir is reported")
        #expect(strings.contains("claude:/cfg/pub"), "paired positive: the public id is reported")
    }

    /// **R-B6** (row B6). Two keys, neither public: numbered from 1 over the
    /// redacted keys in key order (`/a/s1` before `/b/s2`).
    ///
    /// Production edit that makes this fail: number every redacted key 1;
    /// number from 0; number in dictionary order.
    @Test func twoRedactedDirsAreNumberedInKeyOrder() {
        let report = Self.report(
            installed: [.claude],
            claude: ["/b/s2": Self.claudePinned(observedAt: Self.t0), "/a/s1": Self.claudePinned(observedAt: Self.t0)],
            caller: Self.claudeCaller("/a/s1")
        )
        #expect(report.accounts.map(\.id) == ["claude:private-1", "claude:private-2"])
        #expect(report.accounts.map(\.configDirRedacted) == [true, true])
        #expect(report.accounts.map(\.isYou) == [true, false])
    }

    // MARK: - R-B7 / R-B8 / R-B9 / R-B10: states and the caller's account

    /// **R-B7** (row B8). A yielding key: state `yielding`, no windows, no
    /// `observedAt`, no staleness. Paired positive: a reading key in the same
    /// report has windows.
    ///
    /// Production edit that makes this fail: report a yielding key as
    /// `waiting`; drop it.
    @Test func aYieldingKeyHasNoWindows() throws {
        let report = Self.report(
            installed: [.claude],
            claude: [nil: .yielding, "/cfg/D1": Self.claudePinned(observedAt: Self.t0)],
            caller: Self.claudeCaller(),
            publicDirs: ["/cfg/D1"]
        )
        let yielding = try #require(Self.account(report, "claude:default"), "the default account")
        #expect(yielding.state == "yielding")
        #expect(yielding.windows.isEmpty)
        #expect(yielding.observedAt == nil)
        #expect(yielding.isStale == nil)
        let reading = try #require(Self.account(report, "claude:/cfg/D1"), "the reading account")
        #expect(reading.windows.count == 2, "paired positive: a reading key has its windows")
    }

    /// **R-B8** (row B9). Codex roots `/r1/sessions` (a reading) and the
    /// default `/h/.codex/sessions` (unrecognised), caller Codex on
    /// `/r1/sessions`. Sorted: `/h/...` before `/r1/...` ('h' 0x68 < 'r'
    /// 0x72). States `unrecognised`, `reading`; `isYou` on `/r1` only;
    /// `isDefault` on `/h` only. No Claude account: Claude is not installed
    /// and the caller is Codex.
    ///
    /// Production edit that makes this fail: report `.unrecognised` as
    /// `none`; mark the default root `isYou`; sort by insertion.
    @Test func codexAccountsAndStates() {
        let report = Self.report(
            installed: [.codex],
            codex: ["/r1/sessions": Self.codexWeek(35, observedAt: Self.t0), Self.defaultRoot: .unrecognised],
            caller: Self.codexCaller("/r1/sessions")
        )
        #expect(report.accounts == [
            UsageReport.Account(
                id: "codex:/h/.codex/sessions", cli: "codex", configDir: nil, configDirRedacted: false, sessionsRoot: "/h/.codex/sessions",
                isDefault: true, isYou: false, state: "unrecognised", observedAt: nil, isStale: nil, windows: []
            ),
            UsageReport.Account(
                id: "codex:/r1/sessions", cli: "codex", configDir: nil, configDirRedacted: false, sessionsRoot: "/r1/sessions",
                isDefault: false, isYou: true, state: "reading", observedAt: Self.t0, isStale: false,
                windows: [UsageReport.Window(window: "seven_day", windowMinutes: 10_080, usedPercent: 35, resetsAt: Self.date(400_000), resetHasPassed: false)]
            ),
        ])
        #expect(report.you.accountId == "codex:/r1/sessions")
        #expect(report.you.cli == "codex")
    }

    /// **R-B9** (row B10; SP-U10's report half). A Codex caller whose own
    /// root is unknown (`nil`, its effective `CODEX_HOME` is secure): no
    /// account is `isYou`, `you.accountId` is null, the reason is
    /// `secureCodexHome`. Paired positive: the same report with the caller's
    /// root known marks that account and names it.
    ///
    /// Production edit that makes this fail (M-B7's report half): fall back
    /// to the default root for an unknown caller root; leave the reason
    /// null.
    @Test func aSecureCodexHomeLeavesTheCallerUnmarked() {
        let codex: [String: CodexUsageResult] = [Self.defaultRoot: Self.codexWeek(35, observedAt: Self.t0)]
        let unknown = Self.report(installed: [.codex], codex: codex, caller: Self.codexCaller(nil))
        #expect(unknown.accounts.map(\.id) == ["codex:/h/.codex/sessions"], "premise: the reading account is listed")
        #expect(unknown.accounts.allSatisfy { !$0.isYou })
        #expect(unknown.you.accountId == nil)
        #expect(unknown.you.accountUnknownReason == "secureCodexHome")

        let known = Self.report(installed: [.codex], codex: codex, caller: Self.codexCaller(Self.defaultRoot))
        #expect(known.accounts.map(\.isYou) == [true], "paired positive: a known root is the caller's")
        #expect(known.you.accountId == "codex:/h/.codex/sessions")
        #expect(known.you.accountUnknownReason == nil)
    }

    /// **R-B10** (row B11). A shell caller has no account: `accountId` null,
    /// reason `noAccount`, `cli` `shell`, no account `isYou`. Paired
    /// positive: the installed CLIs' accounts are still listed.
    ///
    /// Production edit that makes this fail: treat a shell caller as a
    /// default-dir Claude caller; report `secureCodexHome` for it.
    @Test func aShellCallerHasNoAccount() {
        let report = Self.report(claude: [nil: Self.claudePinned(observedAt: Self.t0)], caller: UsageCaller(paneID: Self.callerID, cli: .shell))
        #expect(report.you.cli == "shell")
        #expect(report.you.accountId == nil)
        #expect(report.you.accountUnknownReason == "noAccount")
        #expect(report.accounts.allSatisfy { !$0.isYou })
        #expect(report.accounts.map(\.id) == ["claude:default", "codex:/h/.codex/sessions"], "paired positive: both installed CLIs are listed")
    }

    // MARK: - R-B11: installed

    /// **R-B11** (row B12). Installed Claude only, Claude caller: no Codex
    /// account, `installedCodex` false, `installedClaude` true. Installed
    /// nothing, Codex caller on the default root: its Codex account is
    /// listed anyway (the caller's own CLI), and no Claude account.
    ///
    /// Production edit that makes this fail: M-B8, filter the caller's own
    /// CLI out too; ignore `installed` (Codex listed in the first case).
    @Test func installedFiltersAllButTheCallersOwnCLI() {
        let claudeOnly = Self.report(installed: [.claude], claude: [nil: Self.claudePinned(observedAt: Self.t0)], codex: [Self.defaultRoot: Self.codexWeek(35, observedAt: Self.t0)], caller: Self.claudeCaller())
        #expect(claudeOnly.accounts.map(\.cli) == ["claude"])
        #expect(claudeOnly.installedClaude)
        #expect(!claudeOnly.installedCodex)

        let nothing = Self.report(installed: [], claude: [nil: Self.claudePinned(observedAt: Self.t0)], codex: [Self.defaultRoot: Self.codexWeek(35, observedAt: Self.t0)], caller: Self.codexCaller(Self.defaultRoot))
        #expect(nothing.accounts.map(\.id) == ["codex:/h/.codex/sessions"])
        #expect(!nothing.installedClaude)
        #expect(!nothing.installedCodex)
    }

    /// **R-B11b** (row B12, mirror of R-B11's Codex case). A Claude caller
    /// whose CLI is not in `installed`: its own default Claude account is
    /// listed anyway and marked `isYou`, `installedClaude` stays false. With
    /// nothing installed only that account appears; with Codex installed the
    /// Codex account is listed after it and is not `isYou`.
    ///
    /// Production edit that makes this fail: M-B8, delete
    /// `|| caller.cli == .claude` from the Claude branch's gate (the Claude
    /// account then vanishes and `accounts` is empty).
    @Test func claudeCallerIsListedEvenWhenClaudeIsNotInstalled() throws {
        let nothing = Self.report(installed: [], claude: [nil: Self.claudePinned(observedAt: Self.t0)], codex: [Self.defaultRoot: Self.codexWeek(35, observedAt: Self.t0)], caller: Self.claudeCaller())
        #expect(nothing.accounts.map(\.id) == ["claude:default"])
        let own = try #require(Self.account(nothing, "claude:default"), "the caller's own Claude account")
        #expect(own.isYou)
        #expect(!nothing.installedClaude)
        #expect(!nothing.installedCodex)

        let codexOnly = Self.report(installed: [.codex], claude: [nil: Self.claudePinned(observedAt: Self.t0)], codex: [Self.defaultRoot: Self.codexWeek(35, observedAt: Self.t0)], caller: Self.claudeCaller())
        #expect(codexOnly.accounts.map(\.id) == ["claude:default", "codex:/h/.codex/sessions"])
        let codexAccount = try #require(Self.account(codexOnly, "codex:/h/.codex/sessions"), "the installed Codex account")
        #expect(!codexAccount.isYou)
        #expect(!codexOnly.installedClaude)
        #expect(codexOnly.installedCodex)
    }

    // MARK: - R-B12 to R-B16: values

    /// **R-B12** (row B13). A reading observed at t0 + 20: at t0 + 3620
    /// (exactly 3600 s old) it is not stale, at t0 + 3621 it is, and the
    /// footer's `UsageFormatting.rows` agrees at both instants. The shared
    /// constant is 3600.
    ///
    /// Production edit that makes this fail: M-B4, compare with `>=` (stale
    /// at 3600 s); a threshold of its own that disagrees with the footer.
    @Test func stalenessUsesTheFootersThreshold() throws {
        #expect(UsageFormatting.staleAfterSeconds == 3_600)
        let claude: [String?: ClaudeUsageState] = [nil: Self.claudePinned(observedAt: Self.date(20))]
        for (offset, expected) in [(3_620.0, false), (3_621.0, true)] {
            let now = Self.date(offset)
            let footer = UsageFormatting.rows(installed: [.claude], claude: claude, codex: [:], now: now)
            #expect(footer.map(\.isStale) == [expected], "premise: the footer's own staleness at t0 + \(offset)")
            let report = Self.report(installed: [.claude], claude: claude, caller: Self.claudeCaller(), now: now)
            let account = try #require(Self.account(report, "claude:default"), "the default account at t0 + \(offset)")
            #expect(account.isStale == expected, "t0 + \(offset)")
        }
    }

    /// **R-B13** (row B15). Floor, not rounding, to whole seconds, in UTC
    /// with `Z`: t0 + 0.999 and t0 both read 13:53:20Z; t0 - 0.001 reads
    /// 13:53:19Z. Rounding would give 13:53:21Z for the first and 13:53:20Z
    /// for the third.
    ///
    /// Production edit that makes this fail: M-B5, round (or use an
    /// `ISO8601DateFormatter` with fractional seconds); format in the local
    /// time zone.
    @Test func datesAreFlooredToWholeSecondsInUTC() {
        #expect(UsageReport.isoText(Self.t0.addingTimeInterval(0.999)) == "2026-09-29T13:53:20Z")
        #expect(UsageReport.isoText(Self.t0) == "2026-09-29T13:53:20Z")
        #expect(UsageReport.isoText(Self.t0.addingTimeInterval(-0.001)) == "2026-09-29T13:53:19Z")
    }

    /// **R-B14** (row B16). One Codex reading at now with three windows: the
    /// five-hour resets exactly at now (passed, the footer's `<=`), the week
    /// one second after now (not passed), a 60-minute window with no reset
    /// (null). The null is also explicit in the JSON, for both `resetsAt`
    /// and `resetHasPassed`.
    ///
    /// Production edit that makes this fail: compare with `<` (the
    /// five-hour reads false); report `false` for a missing reset.
    @Test func resetHasPassedMatchesTheFooter() throws {
        let now = Self.date(60)
        let reading = CodexUsageResult.reading(CLIUsageReading(kind: .codex, windows: [
            UsageWindow(kind: .fiveHour, usedPercent: 10, resetsAt: now),
            UsageWindow(kind: .week, usedPercent: 20, resetsAt: now.addingTimeInterval(1)),
            UsageWindow(kind: .other(minutes: 60), usedPercent: 30, resetsAt: nil),
        ], observedAt: now))
        let report = Self.report(installed: [.codex], codex: [Self.defaultRoot: reading], caller: Self.codexCaller(Self.defaultRoot), now: now)
        let account = try #require(Self.account(report, "codex:/h/.codex/sessions"), "the Codex account")
        let passed = account.windows.map { "\($0.window):\($0.resetHasPassed.map { String($0) } ?? "null")" }
        #expect(passed == ["other:null", "five_hour:true", "seven_day:false"])

        let json = try Self.decoded(report)
        let accounts = try #require(Self.elements(json["accounts"]), "an accounts array")
        let codex = try #require(accounts.first, "the Codex account in JSON")
        let windows = try #require(Self.elements(codex["windows"]), "a windows array")
        let other = try #require(windows.first { $0["window"] == .string("other") }, "the 60-minute window")
        #expect(other["resetsAt"] == .null)
        #expect(other["resetHasPassed"] == .null)
    }

    /// **R-B15** (row B17). A Codex percent above 100 is reported as it is
    /// (112.5), in the value and in the JSON.
    ///
    /// Production edit that makes this fail: clamp to 100.
    @Test func aCodexPercentAboveOneHundredIsNotClamped() throws {
        let report = Self.report(installed: [.codex], codex: [Self.defaultRoot: Self.codexWeek(112.5, observedAt: Self.t0)], caller: Self.codexCaller(Self.defaultRoot))
        let account = try #require(Self.account(report, "codex:/h/.codex/sessions"), "the Codex account")
        #expect(account.windows.map(\.usedPercent) == [112.5])
        let json = try Self.decoded(report)
        let accounts = try #require(Self.elements(json["accounts"]), "an accounts array")
        let codex = try #require(accounts.first, "the Codex account in JSON")
        let windows = try #require(Self.elements(codex["windows"]), "a windows array")
        #expect(windows.map { $0["usedPercent"] } == [.number(112.5)])
    }

    /// **R-B16** (row B18). Codex windows given as week, a 1440-minute
    /// window, five-hour come out ordered by length (300, 1440, 10080
    /// minutes), labelled `five_hour`, `other`, `seven_day`.
    ///
    /// Production edit that makes this fail: keep the reading's order; label
    /// an `.other` window by its minutes; report 0 minutes for it.
    @Test func otherWindowsAreLabelledAndOrdered() throws {
        let reading = CodexUsageResult.reading(CLIUsageReading(kind: .codex, windows: [
            UsageWindow(kind: .week, usedPercent: 20, resetsAt: Self.date(400_000)),
            UsageWindow(kind: .other(minutes: 1_440), usedPercent: 15, resetsAt: Self.date(80_000)),
            UsageWindow(kind: .fiveHour, usedPercent: 10, resetsAt: Self.date(10_000)),
        ], observedAt: Self.t0))
        let report = Self.report(installed: [.codex], codex: [Self.defaultRoot: reading], caller: Self.codexCaller(Self.defaultRoot))
        let account = try #require(Self.account(report, "codex:/h/.codex/sessions"), "the Codex account")
        #expect(account.windows.map(\.window) == ["five_hour", "other", "seven_day"])
        #expect(account.windows.map(\.windowMinutes) == [300, 1_440, 10_080])
        #expect(account.windows.map(\.usedPercent) == [10, 15, 20])
    }

    // MARK: - R-B17 (Plan Amendment 1, finding 3)

    /// The Codex account ids of `report`, in report order.
    static func codexIDs(_ report: UsageReport) -> [String] {
        report.accounts.filter { $0.cli == "codex" }.map(\.id)
    }

    /// **R-B17** (rows A39, A40, A42; SP-U16's pure half). A Codex reading
    /// the monitor still holds for a root the poll no longer reads (its
    /// `CODEX_HOME` turned secure, was deleted, or changed) is not listed.
    /// Shape 1: readings under `/s/secret-home/sessions` and the default
    /// `/h/.codex/sessions`, only the default public, a Claude caller: the
    /// Codex ids are exactly the default's, and the encoded text never says
    /// `secret-home` (no slash in that needle, so `\/` escaping cannot hide
    /// it). Paired positive: both public lists both, sorted (`/h` before
    /// `/s`, 'h' 0x68 < 's' 0x73), so the reading under the secret root is
    /// there to be filtered. Shape 2: a Codex caller on `/r1/sessions`,
    /// nothing in `codex`, nothing public: the caller's own root is still
    /// listed (inserted unfiltered) and `isYou`. Shape 3: the only reading
    /// is under the non-public secret root: filtered out, the default root
    /// is listed instead with state `none`.
    ///
    /// Production edit that makes this fail: M-C1, `make` ignores
    /// `publicCodexRoots` (shape 1 and shape 3 list `secret-home`); filter
    /// the caller's own root too (shape 2 lists the default instead);
    /// skip the default-root fallback when the filtered set is empty
    /// (shape 3 lists nothing).
    @Test func aCodexRootOutsideThePolledSetIsOmitted() throws {
        let secretRoot = "/s/secret-home/sessions"
        let codex: [String: CodexUsageResult] = [
            secretRoot: Self.codexWeek(20, observedAt: Self.t0),
            Self.defaultRoot: Self.codexWeek(35, observedAt: Self.t0),
        ]

        let filtered = Self.report(codex: codex, caller: Self.claudeCaller(), publicCodexRoots: [Self.defaultRoot])
        #expect(Self.codexIDs(filtered) == ["codex:/h/.codex/sessions"])
        let text = String(decoding: try JSONEncoder().encode(filtered), as: UTF8.self)
        #expect(!text.contains("secret-home"))
        #expect(!Self.allStrings(try Self.decoded(filtered)).contains { $0.contains("secret-home") })

        let both = Self.report(codex: codex, caller: Self.claudeCaller(), publicCodexRoots: [Self.defaultRoot, secretRoot])
        #expect(Self.codexIDs(both) == ["codex:/h/.codex/sessions", "codex:/s/secret-home/sessions"], "paired positive: a polled root is listed")

        let own = Self.report(codex: [:], caller: Self.codexCaller("/r1/sessions"), publicCodexRoots: [])
        #expect(Self.codexIDs(own) == ["codex:/r1/sessions"])
        let ownAccount = try #require(Self.account(own, "codex:/r1/sessions"), "the caller's own account")
        #expect(ownAccount.isYou)

        let emptied = Self.report(codex: [secretRoot: Self.codexWeek(20, observedAt: Self.t0)], caller: Self.claudeCaller(), publicCodexRoots: [])
        #expect(Self.codexIDs(emptied) == ["codex:/h/.codex/sessions"])
        let fallback = try #require(Self.account(emptied, "codex:/h/.codex/sessions"), "the default Codex account")
        #expect(fallback.state == "none")
    }
}
