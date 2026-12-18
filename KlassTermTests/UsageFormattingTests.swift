import Foundation
import Testing
@testable import KlassTerm

/// Slice F (Amendment 2 section 3): `UsageFormatting.rows`, the footer's
/// text. Rows F1, F2, F8, F9, F11, F13 and the section 3 table.
///
/// Every expected string is typed from the plan's section 3 table, with the
/// separator " · " (space, U+00B7, space). Footer redesign formats: ages are
/// "just now" under a minute, "Nm ago" for 1-59 min, "Nh ago" (floor) for
/// 1-47 h, "Nd ago" (floor) from 48 h, "time unknown" beyond 5 min in the
/// future. Windows are shown in ascending window length with the labels
/// "5h" and "7d"; unknown lengths read "Nd", "Nh", else "Nm". Percents are
/// whole numbers rounded half away from zero ("100%+" strictly over 100).
/// The age is no longer part of `detail`: it lives in `ageText` (short) and
/// `ageAccessibilityText` (spoken), and `detail` holds only the status
/// message or the unbarred windows.
///
/// Amendment 7 finding 1: `rows` now takes `claude` keyed by config dir and
/// `codex` keyed by sessions root, and a row's identity is `(kind, scope)`.
/// Every single-state call here was rewritten mechanically to the default
/// key (`[nil: state]`, `[Self.root: result]`); the multi-key rows are
/// `UsageMonitorTests.twoConfigDirsKeepSeparateReadings` (R7-1c).
@Suite("Usage formatting (slice F)")
struct UsageFormattingTests {

    // MARK: - Fixtures

    /// The Codex sessions root the single-root rows are keyed by (Amendment
    /// 7 finding 1). Synthetic; nothing reads it.
    static let root = "/h/.codex/sessions"

    /// 1790690000 = 2026-09-29T13:53:20Z.
    static let t0 = Date(timeIntervalSince1970: 1_790_690_000)

    static let claudeReading = CLIUsageReading(
        kind: .claude,
        windows: [
            UsageWindow(kind: .fiveHour, usedPercent: 42.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000)),
            UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: Date(timeIntervalSince1970: 1_791_200_000)),
        ],
        observedAt: t0
    )

    /// A Codex weekly reading at `t0`, resetting well after any `now` these
    /// tests use (t0 + 400000 s, inside the week's 605100 s bound).
    static func codexReading(percent: Double = 35.0, observedAt: Date = t0, resetsAt: Date? = Date(timeIntervalSince1970: 1_790_690_000 + 400_000)) -> CLIUsageReading {
        CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: .week, usedPercent: percent, resetsAt: resetsAt)], observedAt: observedAt)
    }

    static func text(_ rows: [UsageRowModel], _ id: CLIKind) -> String? {
        rows.first { $0.kind == id }?.text
    }

    private struct TextRow: Equatable {
        let kind: CLIKind
        let scope: String?
        let text: String
        let isStale: Bool
    }

    private static func textRows(_ rows: [UsageRowModel]) -> [TextRow] {
        rows.map { TextRow(kind: $0.kind, scope: $0.scope, text: $0.text, isStale: $0.isStale) }
    }

    /// Rail Header and Usage Text Polish: a row's visible split, the bold
    /// `label`, the `detail` second line, and the short age. `text` (the
    /// full reading) is asserted separately beside each use.
    private struct LabelRow: Equatable {
        let kind: CLIKind
        let scope: String?
        let label: String
        let detail: String
        let ageText: String?
    }

    private static func labelRows(_ rows: [UsageRowModel]) -> [LabelRow] {
        rows.map { LabelRow(kind: $0.kind, scope: $0.scope, label: $0.label, detail: $0.detail, ageText: $0.ageText) }
    }

    /// Premise checks on the fixtures: every window that a test expects to
    /// show a percentage resets after the latest `now` those tests use
    /// (t0 + 3660 s), and the Codex fixture's reset sits inside the week's
    /// F12 bound, so it is a reading the parser could really produce.
    @Test func theFixturesResetAfterEveryNowUsed() {
        let latestNow = Self.t0.addingTimeInterval(3660)
        let claudeResets = Self.claudeReading.windows.compactMap { $0.resetsAt }
        #expect(claudeResets.count == 2)
        let claudeAllLater = claudeResets.allSatisfy { $0 > latestNow }
        #expect(claudeAllLater)
        let codexReset = Self.codexReading().windows.first?.resetsAt ?? .distantPast
        #expect(codexReset > latestNow)
        #expect(codexReset.timeIntervalSince(Self.t0) <= 604_800 + 300)
    }

    // MARK: - Section 3 table: pinned rows

    /// The plan's pinned Claude row at `now = receivedAt`, and three minutes
    /// later. Footer redesign: windows read "5h" and "7d", percents are whole
    /// numbers rounded half away from zero (18.5 reads "19%"), and the age is
    /// the short form ("just now", "3m ago"). The age also lives in `ageText`
    /// and the row's `detail` is empty because both windows have a bar.
    ///
    /// Production edit that makes this fail: change the separator, the
    /// window labels ("5h", "7d"), the whole-number percent (a one-decimal
    /// "42.0%", or `%.0f` banker's rounding that reads 18.5 as "18%"), the
    /// age wording, or the order (5h before 7d).
    @Test func claudeBothWindowsRow() {
        let atReceipt = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(Self.claudeReading)], codex: [Self.root: .none], now: Self.t0)
        #expect(Self.textRows(atReceipt) == [TextRow(kind: .claude, scope: nil, text: "Claude · 5h 42% · 7d 19% · just now", isStale: false)])
        let later = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(Self.claudeReading)], codex: [Self.root: .none], now: Self.t0.addingTimeInterval(180))
        #expect(Self.textRows(later) == [TextRow(kind: .claude, scope: nil, text: "Claude · 5h 42% · 7d 19% · 3m ago", isStale: false)])
    }

    /// The plan's pinned Codex row: weekly only, as measured. Now at
    /// t0 + 720 s = 12 minutes after the reading.
    ///
    /// Production edit that makes this fail: print an empty 5h slot for a
    /// window that is absent; print "35.0%" with a decimal; label the week
    /// "week" instead of "7d"; spell the age "12 min ago".
    @Test func codexWeeklyOnlyRow() {
        let rows = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(Self.codexReading())], now: Self.t0.addingTimeInterval(720))
        #expect(Self.textRows(rows) == [TextRow(kind: .codex, scope: nil, text: "Codex · 7d 35% · 12m ago", isStale: false)])
    }

    /// The four status rows with no numbers: Claude waiting and yielding,
    /// Codex with nothing recorded and with an unrecognised format. A status
    /// row has no age at all, spoken or short.
    ///
    /// Production edit that makes this fail: any change to these strings;
    /// omitting the row instead of explaining it; populating either
    /// progress slot when there is no measured numeric window; or giving a
    /// status row an age (a "just now" next to "shows after a Claude reply").
    @Test func statusRowsWithoutNumbers() {
        let waiting = UsageFormatting.rows(installed: [.claude, .codex], claude: [nil: .waiting], codex: [Self.root: .none], now: Self.t0)
        #expect(Self.textRows(waiting) == [
            TextRow(kind: .claude, scope: nil, text: "Claude · shows after a Claude reply", isStale: false),
            TextRow(kind: .codex, scope: nil, text: "Codex · no usage recorded yet", isStale: false),
        ])
        #expect(waiting.allSatisfy { $0.sessionProgress == nil && $0.weeklyProgress == nil })
        #expect(waiting.allSatisfy { $0.ageText == nil && $0.ageAccessibilityText == nil })
        let yielding = UsageFormatting.rows(installed: [.claude, .codex], claude: [nil: .yielding], codex: [Self.root: .unrecognised], now: Self.t0)
        #expect(Self.textRows(yielding) == [
            TextRow(kind: .claude, scope: nil, text: "Claude · your own status line is set", isStale: false),
            TextRow(kind: .codex, scope: nil, text: "Codex · usage format not recognised", isStale: false),
        ])
        #expect(yielding.allSatisfy { $0.sessionProgress == nil && $0.weeklyProgress == nil })
        #expect(yielding.allSatisfy { $0.ageText == nil && $0.ageAccessibilityText == nil })
    }

    // MARK: - F1 / F2: installed CLIs only

    /// Row F1: neither CLI installed gives no rows at all (no footer). A
    /// shell is never a row, even if it is in the set.
    ///
    /// Production edit that makes this fail: always emit both rows; emit a
    /// row for `.shell`.
    @Test func noRowsWhenNothingIsInstalled() {
        #expect(UsageFormatting.rows(installed: [], claude: [nil: .reading(Self.claudeReading)], codex: [Self.root: .reading(Self.codexReading())], now: Self.t0) == [])
        #expect(UsageFormatting.rows(installed: [.shell], claude: [nil: .waiting], codex: [Self.root: .none], now: Self.t0) == [])
        // Paired positive: installing Claude gives its row.
        let ids = UsageFormatting.rows(installed: [.claude], claude: [nil: .waiting], codex: [Self.root: .none], now: Self.t0).map { $0.kind }
        #expect(ids == [.claude])
    }

    /// Row F2 and the ordering rule: one row per installed CLI, Claude first,
    /// then Codex, and never a shell row.
    ///
    /// Production edit that makes this fail: iterate the `Set` unordered;
    /// put Codex first; show a Claude row when only Codex is installed.
    @Test func onlyInstalledCLIsGetARow() {
        let onlyCodex = UsageFormatting.rows(installed: [.codex], claude: [nil: .reading(Self.claudeReading)], codex: [Self.root: .none], now: Self.t0).map { $0.kind }
        #expect(onlyCodex == [.codex])
        let both = UsageFormatting.rows(installed: [.codex, .shell, .claude], claude: [nil: .waiting], codex: [Self.root: .none], now: Self.t0).map { $0.kind }
        #expect(both == [.claude, .codex])
    }

    // MARK: - F8: clock skew

    /// Row F8: an `observedAt` more than 5 minutes in the future shows "time
    /// unknown", never a negative age. Paired positive: 2 minutes in the
    /// future (inside the 5-minute tolerance) reads "just now".
    ///
    /// Production edit that makes this fail: print a negative age ("-10m
    /// ago"); print the future reading as "just now" too; spell the clamped
    /// age "0m ago".
    @Test func futureTimestampHasUnknownAge() {
        let farFuture = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(Self.codexReading(observedAt: Self.t0.addingTimeInterval(600)))], now: Self.t0)
        #expect(Self.text(farFuture, .codex) == "Codex · 7d 35% · time unknown")
        let nearFuture = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(Self.codexReading(observedAt: Self.t0.addingTimeInterval(120)))], now: Self.t0)
        #expect(Self.text(nearFuture, .codex) == "Codex · 7d 35% · just now")
    }

    // MARK: - F9: a window whose reset has passed

    /// Row F9 and section 3's staleness rule: a window whose `resetsAt` is
    /// before `now` reads "<label> reset" in place of its percentage; the
    /// other window keeps its number. The row is not stale for that (the row
    /// rule is age only).
    ///
    /// Production edit that makes this fail: keep showing the old percent
    /// after the reset; mark the whole row stale; drop the window.
    @Test func aPastResetShowsReset() {
        let pastReset = Self.codexReading(resetsAt: Self.t0.addingTimeInterval(-60))
        let codexRows = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(pastReset)], now: Self.t0.addingTimeInterval(180))
        #expect(Self.textRows(codexRows) == [TextRow(kind: .codex, scope: nil, text: "Codex · 7d reset · 3m ago", isStale: false)])

        // Claude's 5h window resets at 1790700000; at now = that + 60 it has
        // passed, the week (1791200000) has not.
        let claudeRows = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(Self.claudeReading)], codex: [Self.root: .none], now: Date(timeIntervalSince1970: 1_790_700_060))
        // 1790700060 - 1790690000 = 10060 s = 167 min = 2 h 47 min: floor
        // 2 h, and past the 60-minute staleness line.
        #expect(Self.textRows(claudeRows) == [TextRow(kind: .claude, scope: nil, text: "Claude · 5h reset · 7d 19% · 2h ago", isStale: true)])
    }

    // MARK: - F11: over 100 and whole-number rounding

    /// Row F11: strictly over 100 shows "100%+"; exactly 100.0 is not over
    /// and shows "100%". Whole-number rounding applies below it: 99.4 reads
    /// "99%", and both 99.5 (an exact half) and 99.6 read "100%". The same
    /// fixture reads "100%+" at 100.1, so "100%" at 99.5 is rounding, not a
    /// cap. The old 99.9 case read "99.9%" and is retired with the decimal.
    ///
    /// Production edit that makes this fail: clamp to "100%"; print
    /// "250%"; use `>=` so 100.0 becomes "100%+"; truncate instead of
    /// rounding (99.6 reads "99%"); round down at the half (99.5 reads
    /// "99%").
        @Test func overOneHundredShowsPlus() {
        func codexText(_ percent: Double) -> String? {
            Self.text(UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(Self.codexReading(percent: percent))], now: Self.t0), .codex)
        }
        #expect(codexText(250.0) == "Codex · 7d 100%+ · just now")
        #expect(codexText(100.1) == "Codex · 7d 100%+ · just now")
        #expect(codexText(100.0) == "Codex · 7d 100% · just now")
        #expect(codexText(99.6) == "Codex · 7d 100% · just now")
        #expect(codexText(99.5) == "Codex · 7d 100% · just now")
        #expect(codexText(99.4) == "Codex · 7d 99% · just now")
    }

    /// **D2.** Exact halves round away from zero, never to even: 18.5 reads
    /// "19%" (even would give "18%"), 0.5 reads "1%" (even: "0%"), 2.5 reads
    /// "3%" (even: "2%"), 12.5 reads "13%" (even: "12%"). Paired positives
    /// either side of a half: 18.4 reads "18%", 18.6 reads "19%".
    ///
    /// Production edit that makes this fail: format with `%.0f` (round half
    /// to even); truncate with `Int(percent)`.
    @Test func roundsHalfAwayFromZero() {
        func weeklyValue(_ percent: Double) -> String? {
            let rows = UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(Self.codexReading(percent: percent))], now: Self.t0)
            return rows.first?.weeklyProgress?.valueText
        }
        #expect(weeklyValue(18.4) == "18%")
        #expect(weeklyValue(18.5) == "19%")
        #expect(weeklyValue(18.6) == "19%")
        #expect(weeklyValue(0.5) == "1%")
        #expect(weeklyValue(2.5) == "3%")
        #expect(weeklyValue(12.5) == "13%")
        #expect(weeklyValue(0) == "0%")
    }

    // MARK: - F13: unknown window lengths

    /// Row F13: a window length other than 300 or 10080 is labelled from its
    /// minutes: whole days as "Nd", otherwise whole hours as "Nh".
    /// 120 min = 2 h; 2880 min = 2 d.
    ///
    /// Production edit that makes this fail: label every unknown window
    /// "7d"; print the raw minutes.
    @Test func unknownWindowLengthIsLabelledFromItsMinutes() {
        let reading = CLIUsageReading(
            kind: .codex,
            windows: [
                UsageWindow(kind: .other(minutes: 120), usedPercent: 10.0, resetsAt: nil),
                UsageWindow(kind: .other(minutes: 2880), usedPercent: 20.0, resetsAt: nil),
            ],
            observedAt: Self.t0
        )
        let rows = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(reading)], now: Self.t0)
        #expect(Self.text(rows, .codex) == "Codex · 2h 10% · 2d 20% · just now")
    }

    // MARK: - Row staleness

    /// Section 3: a row is stale when `observedAt` is older than 60 minutes;
    /// the reading is kept and its age still shown. 3600 s is not older than
    /// 60 min (not stale); 3660 s is.
    ///
    /// Production edit that makes this fail: drop the reading after an hour;
    /// use `>=` at the boundary; never set `isStale`.
    @Test func aRowOlderThanAnHourIsStaleButStillShown() throws {
        let atHour = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(Self.codexReading())], now: Self.t0.addingTimeInterval(3600))
        let atHourRow = try #require(atHour.first, "expected a Codex row at 60 min")
        #expect(atHourRow.isStale == false)

        let pastHour = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(Self.codexReading())], now: Self.t0.addingTimeInterval(3660))
        let pastHourRow = try #require(pastHour.first, "expected a Codex row at 61 min")
        #expect(pastHourRow.isStale == true)
        // 3660 s = 61 min: floor 1 h.
        #expect(pastHourRow.text == "Codex · 7d 35% · 1h ago", "the stale reading is still shown, with its age")
        #expect(pastHourRow.ageText == "1h ago")
    }

    // MARK: - Amendment 6 item 7 (R6-7c, R6-7d, R6-7e)

    /// **R6-7c.** Windows are shown in ascending window length, whichever
    /// slot carries them: a reading whose windows arrive week-first reads
    /// "5h ... · 7d ...", and a 120-minute window sits before both. The
    /// same holds through the Codex parser for primary = 10080, secondary =
    /// 300 (observed 2026-09-29T13:53:20Z = t0; primary resets t0 + 400000,
    /// secondary t0 + 10000, both inside their F12 bounds).
    ///
    /// Production edit that makes this fail (M-R6-7c): order by slot, or
    /// keep the parser's order.
    @Test func windowsAreOrderedByLength() throws {
        let weekFirst = CLIUsageReading(
            kind: .codex,
            windows: [
                UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: Date(timeIntervalSince1970: 1_790_690_000 + 400_000)),
                UsageWindow(kind: .fiveHour, usedPercent: 42.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000)),
                UsageWindow(kind: .other(minutes: 120), usedPercent: 7.0, resetsAt: nil),
            ],
            observedAt: Self.t0
        )
        let rows = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(weekFirst)], now: Self.t0)
        #expect(Self.text(rows, .codex) == "Codex · 2h 7% · 5h 42% · 7d 19% · just now")

        let line = UsageParsersTests.tokenCountLine(
            timestamp: "2026-09-29T13:53:20.000Z",
            primary: #"{"used_percent":18.5,"window_minutes":10080,"resets_at":1791090000}"#,
            secondary: #"{"used_percent":42.0,"window_minutes":300,"resets_at":1790700000}"#
        )
        let parsed = UsageParsers.codexResult(fromTail: UsageParsersTests.tail([line]), dropFirstLine: false)
        let parsedReading = try #require(UsageParsersTests.codexReading(parsed), "the slot-swapped record should read")
        let parsedRows = UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(parsedReading)], now: Self.t0)
        #expect(Self.text(parsedRows, .codex) == "Codex · 5h 42% · 7d 19% · just now")
    }

    /// **R6-7d.** The age format across its boundaries, `now` = t0 + 48 h
    /// (the fixture's reset, t0 + 400000 s, is still ahead):
    /// 59 min, 60 min = 1 h, 47 h 59 min floors to 47 h, 48 h = 2 d,
    /// 4 min in the future reads "just now", 6 min reads "time unknown".
    ///
    /// Production edit that makes this fail (M-R6-7d): "Nm ago"
    /// unbounded; round instead of floor; switch to days at 24 h.
    @Test func hourAndDayAges() {
        let now = Self.t0.addingTimeInterval(172_800)
        func age(_ offset: TimeInterval) -> String? {
            let reading = Self.codexReading(observedAt: now.addingTimeInterval(-offset))
            return Self.text(UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(reading)], now: now), .codex)
        }
        #expect(age(59 * 60) == "Codex · 7d 35% · 59m ago")
        #expect(age(60 * 60) == "Codex · 7d 35% · 1h ago")
        #expect(age(47 * 3600 + 59 * 60) == "Codex · 7d 35% · 47h ago")
        #expect(age(48 * 3600) == "Codex · 7d 35% · 2d ago")
        #expect(age(-4 * 60) == "Codex · 7d 35% · just now")
        #expect(age(-6 * 60) == "Codex · 7d 35% · time unknown")
    }

    /// The short age and its spoken form side by side, across the minute
    /// edge and every bucket: 0 s and 59 s read "just now", 60 s reads "1m
    /// ago" (singular), 59 min, 60 min, 47 h 59 min, 48 h, a 4-minute skew
    /// (clamped) and a 6-minute skew. Both forms come from the same bucket,
    /// so a divergence between the visible and the spoken age fails here.
    ///
    /// Production edit that makes this fail: move the "just now" cutoff
    /// (59 s or 60 s flips); pluralise "1 minute"/"1 hour"; compute the
    /// spoken age from different buckets than the short one; drop the
    /// "updated" prefix; read the unknown-skew age as "updated unknown".
    @Test func ageAndSpokenAgeShareBuckets() throws {
        let now = Self.t0.addingTimeInterval(172_800)
        func ages(_ offset: TimeInterval) throws -> (short: String?, spoken: String?) {
            let reading = Self.codexReading(observedAt: now.addingTimeInterval(-offset))
            let rows = UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(reading)], now: now)
            let row = try #require(rows.first, "expected a Codex row")
            return (row.ageText, row.ageAccessibilityText)
        }
        let zero = try ages(0)
        #expect(zero.short == "just now" && zero.spoken == "updated just now")
        let fiftyNine = try ages(59)
        #expect(fiftyNine.short == "just now" && fiftyNine.spoken == "updated just now")
        let sixty = try ages(60)
        #expect(sixty.short == "1m ago" && sixty.spoken == "updated 1 minute ago")
        let fiftyNineMinutes = try ages(59 * 60)
        #expect(fiftyNineMinutes.short == "59m ago" && fiftyNineMinutes.spoken == "updated 59 minutes ago")
        let oneHour = try ages(3600)
        #expect(oneHour.short == "1h ago" && oneHour.spoken == "updated 1 hour ago")
        let fortySevenHours = try ages(47 * 3600 + 59 * 60)
        #expect(fortySevenHours.short == "47h ago" && fortySevenHours.spoken == "updated 47 hours ago")
        let twoDays = try ages(48 * 3600)
        #expect(twoDays.short == "2d ago" && twoDays.spoken == "updated 2 days ago")
        let nearSkew = try ages(-4 * 60)
        #expect(nearSkew.short == "just now" && nearSkew.spoken == "updated just now")
        let farSkew = try ages(-6 * 60)
        #expect(farSkew.short == "time unknown" && farSkew.spoken == "update time unknown")
    }

    /// The header's VoiceOver label is the row label, a comma, and the
    /// spoken age; a status row has no age so its header is the bare label,
    /// and a scoped label keeps its suffix.
    ///
    /// Production edit that makes this fail: build the header from the
    /// short age ("7m ago" read aloud as "7 meters"); drop the comma; append
    /// a trailing comma to a status row's bare label; or drop the scope
    /// suffix.
    @Test func headerAccessibilityLabelFoldsInTheSpokenAge() throws {
        let claude = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(Self.claudeReading)], codex: [:], now: Self.t0.addingTimeInterval(180))
        let claudeRow = try #require(claude.first, "expected a Claude row")
        #expect(claudeRow.headerAccessibilityLabel == "Claude, updated 3 minutes ago")

        let status = UsageFormatting.rows(installed: [.claude], claude: [nil: .waiting], codex: [:], now: Self.t0)
        let statusRow = try #require(status.first, "expected a status row")
        #expect(statusRow.ageText == nil, "premise: a status row has no age")
        #expect(statusRow.headerAccessibilityLabel == "Claude")

        let scoped = UsageFormatting.rows(
            installed: [.claude],
            claude: [
                "/cfg/D1": .reading(CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 60.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000))], observedAt: Self.t0)),
                "/cfg/D2": .waiting,
            ],
            codex: [:],
            now: Self.t0
        )
        let headers = scoped.map(\.headerAccessibilityLabel)
        #expect(headers == ["Claude (D1), updated just now", "Claude (D2)"])
    }

    /// **R6-7e.** An unknown window length reads "Nd" when its minutes are
    /// whole days, "Nh" when whole hours, else "Nm": 90 is "90m", 120 is
    /// "2h", 2880 is "2d".
    ///
    /// Production edit that makes this fail: floor 90 minutes to "1h"; show
    /// every unknown length in minutes.
    @Test func unknownWindowMinutesFallBackToMinutes() {
        func label(_ minutes: Int) -> String? {
            let reading = CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: .other(minutes: minutes), usedPercent: 10.0, resetsAt: nil)], observedAt: Self.t0)
            return Self.text(UsageFormatting.rows(installed: [.codex], claude: [nil: .waiting], codex: [Self.root: .reading(reading)], now: Self.t0), .codex)
        }
        #expect(label(90) == "Codex · 90m 10% · just now")
        #expect(label(120) == "Codex · 2h 10% · just now")
        #expect(label(2880) == "Codex · 2d 10% · just now")
    }

    // MARK: - Multi-key labels (coordinator decision after Amendment 7)

    /// The default Codex root, as `CodexSessionTails.defaultSessionsRoot`
    /// builds it for a home of `/h` (parent `.codex`, last component
    /// `sessions`).
    static let defaultCodexRoot = "/h/.codex/sessions"
    /// The root for `CODEX_HOME=/x/work` (parent `work`).
    static let workCodexRoot = "/x/work/sessions"

    /// A CLI with several keys gets one labelled row per key, each carrying
    /// its key as `scope`; a CLI with one key stays unlabelled with
    /// `scope: nil` (pinned by every single-key row in this suite).
    /// - Two Claude config dirs: "Claude (D1)" and "Claude (D2)", from each
    ///   dir's last path component, ordered by path.
    /// - Two Codex roots, the default and `CODEX_HOME=/x/work`: the default
    ///   stays "Codex" (never "Codex (sessions)", the root's own last
    ///   component, nor "Codex (.codex)", its parent's), and the other reads
    ///   "Codex (work)", its `CODEX_HOME`'s last component.
    ///
    /// The default root is identified only by `defaultCodexRoot`, passed
    /// explicitly here; the paired call with `nil` labels both roots.
    ///
    /// Production edit that makes this fail: label a root by its own last
    /// component (every root is `.../sessions`); label the default root;
    /// ignore `defaultCodexRoot` (either call then reds); set `scope` only on
    /// labelled non-default rows.
    @Test func severalKeysAreLabelled() {
        #expect((Self.defaultCodexRoot as NSString).lastPathComponent == "sessions", "premise: a root's own last component is 'sessions'")
        #expect(((Self.workCodexRoot as NSString).deletingLastPathComponent as NSString).lastPathComponent == "work", "premise: the CODEX_HOME component is 'work'")

        let claudeRows = UsageFormatting.rows(
            installed: [.claude],
            claude: [
                "/cfg/D1": .reading(CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 60.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000))], observedAt: Self.t0)),
                "/cfg/D2": .reading(CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 10.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000))], observedAt: Self.t0)),
            ],
            codex: [:],
            now: Self.t0
        )
        #expect(Self.textRows(claudeRows) == [
            TextRow(kind: .claude, scope: "/cfg/D1", text: "Claude (D1) · 5h 60% · just now", isStale: false),
            TextRow(kind: .claude, scope: "/cfg/D2", text: "Claude (D2) · 5h 10% · just now", isStale: false),
        ])

        let codexRows = UsageFormatting.rows(
            installed: [.codex],
            claude: [:],
            codex: [
                Self.defaultCodexRoot: .reading(Self.codexReading(percent: 35.0)),
                Self.workCodexRoot: .reading(Self.codexReading(percent: 12.0)),
            ],
            now: Self.t0,
            defaultCodexRoot: Self.defaultCodexRoot
        )
        #expect(Self.textRows(codexRows) == [
            TextRow(kind: .codex, scope: Self.defaultCodexRoot, text: "Codex · 7d 35% · just now", isStale: false),
            TextRow(kind: .codex, scope: Self.workCodexRoot, text: "Codex (work) · 7d 12% · just now", isStale: false),
        ])

        // Paired row: the same two roots with `defaultCodexRoot: nil`. No
        // root is the default, so both are labelled by their CODEX_HOME's
        // last component; only the parameter separates this from the rows
        // above.
        let unmarkedRows = UsageFormatting.rows(
            installed: [.codex],
            claude: [:],
            codex: [
                Self.defaultCodexRoot: .reading(Self.codexReading(percent: 35.0)),
                Self.workCodexRoot: .reading(Self.codexReading(percent: 12.0)),
            ],
            now: Self.t0,
            defaultCodexRoot: nil
        )
        #expect(Self.textRows(unmarkedRows) == [
            TextRow(kind: .codex, scope: Self.defaultCodexRoot, text: "Codex (.codex) · 7d 35% · just now", isStale: false),
            TextRow(kind: .codex, scope: Self.workCodexRoot, text: "Codex (work) · 7d 12% · just now", isStale: false),
        ])
    }

    // MARK: - Structured progress slots

    /// **R25.** A fresh two-window reading keeps the established summary
    /// text and independently derives exact 0...1 fractions, levels, short
    /// and spoken resets, and the one-sentence accessibility label for the 5h
    /// and 7d slots. Arithmetic: 5h resets in 10000 s = 166 min = 2 h 46 min;
    /// the week in 510000 s = 8500 min = 5 d 21 h 40 min, floored to 5 d 21 h.
    ///
    /// Production edit that makes this fail: leave the progress fields nil,
    /// divide by a value other than 100, swap the slots, change the summary
    /// text, round the percent differently, drop the reset suffix from the
    /// label, or return the stub's sentinel.
    @Test func bothKnownWindowsProduceIndependentProgressValues() throws {
        let rows = UsageFormatting.rows(
            installed: [.claude],
            claude: [nil: .reading(Self.claudeReading)],
            codex: [:],
            now: Self.t0
        )
        let row = try #require(rows.first)

        #expect(row.text == "Claude · 5h 42% · 7d 19% · just now")
        #expect(row.sessionProgress == UsageProgressModel(
            label: "5h", valueText: "42%", fraction: 0.42, level: .normal,
            accessibilityLabel: "Claude 5-hour window, 42 percent used, resets in 2 hours 46 minutes",
            resetText: "2h 46m", resetAccessibilityText: "resets in 2 hours 46 minutes"
        ))
        #expect(row.weeklyProgress == UsageProgressModel(
            label: "7d", valueText: "19%", fraction: 0.185, level: .normal,
            accessibilityLabel: "Claude 7-day window, 19 percent used, resets in 5 days 21 hours",
            resetText: "5d 21h", resetAccessibilityText: "resets in 5 days 21 hours"
        ))
    }

    /// **R28/R29.** A weekly-only reading occupies only the weekly model
    /// slot, while a session-only reading occupies only the session slot.
    /// The nil opposite is what lets the view render one row per present
    /// window with no placeholder, without fabricating content. The Codex
    /// week resets at t0 + 400000 s = 6666 min = 4 d 15 h 6 min.
    ///
    /// Production edit that makes this fail: compact known windows into the
    /// first available slot or fabricate a missing window.
    @Test func singleKnownWindowsKeepTheirSemanticSlot() throws {
        let weeklyRows = UsageFormatting.rows(
            installed: [.codex],
            claude: [:],
            codex: [Self.root: .reading(Self.codexReading())],
            now: Self.t0
        )
        let weekly = try #require(weeklyRows.first)
        #expect(weekly.sessionProgress == nil)
        #expect(weekly.weeklyProgress == UsageProgressModel(
            label: "7d", valueText: "35%", fraction: 0.35, level: .normal,
            accessibilityLabel: "Codex 7-day window, 35 percent used, resets in 4 days 15 hours",
            resetText: "4d 15h", resetAccessibilityText: "resets in 4 days 15 hours"
        ))

        let sessionReading = CLIUsageReading(
            kind: .claude,
            windows: [UsageWindow(kind: .fiveHour, usedPercent: 12.5, resetsAt: nil)],
            observedAt: Self.t0
        )
        let sessionRows = UsageFormatting.rows(
            installed: [.claude],
            claude: [nil: .reading(sessionReading)],
            codex: [:],
            now: Self.t0
        )
        let session = try #require(sessionRows.first)
        // 12.5 is an exact half: rounds away from zero to 13.
        #expect(session.sessionProgress == UsageProgressModel(
            label: "5h", valueText: "13%", fraction: 0.125, level: .normal,
            accessibilityLabel: "Claude 5-hour window, 13 percent used"
        ))
        #expect(session.weeklyProgress == nil)
    }

    /// **R26/R27, SP16.** Values above 100 keep `100%+` text but clamp the
    /// fraction to exactly 1 and read as critical; a passed reset uses
    /// `reset`, fraction 0, the normal level, no reset text, and its own
    /// accessibility sentence. The reset row remains fresh because staleness
    /// is still age-only.
    ///
    /// Production edit that makes this fail: feed 2.5 to the bar, reuse an
    /// expired percent, keep a level or reset text on a passed reset, say
    /// "250 percent used", or tie staleness to reset time.
    @Test func progressClampsOverageAndZerosAPassedReset() throws {
        let overRows = UsageFormatting.rows(
            installed: [.codex],
            claude: [:],
            codex: [Self.root: .reading(Self.codexReading(percent: 250))],
            now: Self.t0
        )
        let over = try #require(overRows.first)
        #expect(over.text == "Codex · 7d 100%+ · just now")
        #expect(over.weeklyProgress == UsageProgressModel(
            label: "7d", valueText: "100%+", fraction: 1, level: .critical,
            accessibilityLabel: "Codex 7-day window, more than 100 percent used, resets in 4 days 15 hours",
            resetText: "4d 15h", resetAccessibilityText: "resets in 4 days 15 hours"
        ))

        let resetRows = UsageFormatting.rows(
            installed: [.codex],
            claude: [:],
            codex: [Self.root: .reading(Self.codexReading(percent: 63, resetsAt: Self.t0.addingTimeInterval(-1)))],
            now: Self.t0.addingTimeInterval(60)
        )
        let reset = try #require(resetRows.first)
        #expect(reset.text == "Codex · 7d reset · 1m ago")
        #expect(reset.weeklyProgress == UsageProgressModel(
            label: "7d", valueText: "reset", fraction: 0, level: .normal,
            accessibilityLabel: "Codex 7-day window, reset"
        ))
        #expect(!reset.isStale)
    }

    /// **Accessibility sentences.** The window's one-sentence label in each
    /// state: a present reset ("..., resets in ..."), no reset time (no
    /// suffix, no dangling comma), exactly 100 ("100 percent used", not
    /// "more than"), 99.6 (rounds to "100 percent used"), strictly over 100
    /// ("more than 100 percent used"), and a passed reset ("..., reset"
    /// with no percent). The row label leads, so a scoped row reads
    /// "Claude (D1) 5-hour window, ...".
    ///
    /// Production edit that makes this fail: speak the unrounded percent;
    /// treat 100.0 as over 100; add the reset suffix without a reset time;
    /// drop the row label; name the window with the short label ("5h").
    @Test func windowAccessibilityLabelsCoverEveryState() throws {
        func weeklyLabel(percent: Double, resetsAt: Date?, now: Date = Self.t0) -> String? {
            let rows = UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(Self.codexReading(percent: percent, resetsAt: resetsAt))], now: now)
            return rows.first?.weeklyProgress?.accessibilityLabel
        }
        let future = Self.t0.addingTimeInterval(400_000)
        #expect(weeklyLabel(percent: 35, resetsAt: future) == "Codex 7-day window, 35 percent used, resets in 4 days 15 hours")
        #expect(weeklyLabel(percent: 35, resetsAt: nil) == "Codex 7-day window, 35 percent used")
        #expect(weeklyLabel(percent: 100.0, resetsAt: nil) == "Codex 7-day window, 100 percent used")
        #expect(weeklyLabel(percent: 99.6, resetsAt: nil) == "Codex 7-day window, 100 percent used")
        #expect(weeklyLabel(percent: 100.1, resetsAt: nil) == "Codex 7-day window, more than 100 percent used")
        #expect(weeklyLabel(percent: 63, resetsAt: Self.t0.addingTimeInterval(-1), now: Self.t0.addingTimeInterval(60)) == "Codex 7-day window, reset")

        let scoped = UsageFormatting.rows(
            installed: [.claude],
            claude: [
                "/cfg/D1": .reading(CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 60.0, resetsAt: nil)], observedAt: Self.t0)),
                "/cfg/D2": .reading(CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 10.0, resetsAt: nil)], observedAt: Self.t0)),
            ],
            codex: [:],
            now: Self.t0
        )
        let labels = scoped.map { $0.sessionProgress?.accessibilityLabel }
        #expect(labels == ["Claude (D1) 5-hour window, 60 percent used", "Claude (D2) 5-hour window, 10 percent used"])
    }

    /// **R26/R27 reset boundary.** A reset timestamp exactly equal to `now`
    /// is already reset for both semantic slots: each summary label says
    /// `reset`, each native progress fraction is zero, and the level is
    /// normal.
    ///
    /// Production edit that makes this fail: change either reset guard from
    /// `resetsAt <= now` to `resetsAt < now`, or preserve either slot's
    /// expired percentage at the equality boundary.
    @Test func resetAtExactlyNowZerosBothKnownProgressSlots() throws {
        let now = Self.t0.addingTimeInterval(600)
        let reading = CLIUsageReading(
            kind: .claude,
            windows: [
                UsageWindow(kind: .fiveHour, usedPercent: 42, resetsAt: now),
                UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: now),
            ],
            observedAt: Self.t0
        )
        #expect(reading.windows.count == 2, "fixture premise: both known windows must be present")
        #expect(reading.windows.allSatisfy { $0.resetsAt == now }, "fixture premise: each reset must land exactly at now")

        let rows = UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(reading)], codex: [:], now: now)
        let row = try #require(rows.first, "expected one Claude row at the reset boundary")
        #expect(row.text == "Claude · 5h reset · 7d reset · 10m ago")
        #expect(row.sessionProgress == UsageProgressModel(
            label: "5h", valueText: "reset", fraction: 0, level: .normal,
            accessibilityLabel: "Claude 5-hour window, reset"
        ))
        #expect(row.weeklyProgress == UsageProgressModel(
            label: "7d", valueText: "reset", fraction: 0, level: .normal,
            accessibilityLabel: "Claude 7-day window, reset"
        ))
    }

    /// **R30, SP18.** Unknown windows remain in the established summary and
    /// do not masquerade as either known progress slot. A real known window
    /// in the same row is the positive premise that progress derivation ran.
    ///
    /// Production edit that makes this fail: treat `.other` as session or
    /// weekly, or drop its existing text.
    @Test func unknownWindowsStayTextOnly() throws {
        let reading = CLIUsageReading(
            kind: .codex,
            windows: [
                UsageWindow(kind: .other(minutes: 90), usedPercent: 7, resetsAt: nil),
                UsageWindow(kind: .week, usedPercent: 40, resetsAt: nil),
            ],
            observedAt: Self.t0
        )
        let rows = UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(reading)], now: Self.t0)
        let row = try #require(rows.first)

        #expect(row.text == "Codex · 90m 7% · 7d 40% · just now")
        #expect(row.sessionProgress == nil)
        #expect(row.weeklyProgress == UsageProgressModel(
            label: "7d", valueText: "40%", fraction: 0.4, level: .normal,
            accessibilityLabel: "Codex 7-day window, 40 percent used"
        ))
        #expect(row.detail == "90m 7%", "the unbarred window is shown in the second line")
    }

    /// **R31/R32.** Multiple scopes retain `(kind, scope)` identity and
    /// their own progress values and levels; making a row stale changes only
    /// its stale flag and age text, never its structured progress. 3660 s
    /// is floor 1 h, so both rows read "1h ago". 20 is normal, 80 is a
    /// warning (70 to 89).
    ///
    /// Production edit that makes this fail: merge scopes, key progress by
    /// CLI alone, zero/drop progress when a reading becomes stale, or take
    /// the level from the stale flag.
    @Test func scopedAndStaleRowsPreserveTheirOwnProgress() throws {
        let firstReading = CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 20, resetsAt: nil)], observedAt: Self.t0)
        let secondReading = CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 80, resetsAt: nil)], observedAt: Self.t0)
        let rows = UsageFormatting.rows(
            installed: [.claude],
            claude: ["/cfg/A": .reading(firstReading), "/cfg/B": .reading(secondReading)],
            codex: [:],
            now: Self.t0.addingTimeInterval(3_660)
        )
        let first = try #require(rows.first { $0.scope == "/cfg/A" })
        let second = try #require(rows.first { $0.scope == "/cfg/B" })

        #expect(first.id == "claude|/cfg/A")
        #expect(second.id == "claude|/cfg/B")
        #expect(first.isStale && second.isStale)
        #expect(first.ageText == "1h ago" && second.ageText == "1h ago")
        #expect(first.sessionProgress == UsageProgressModel(
            label: "5h", valueText: "20%", fraction: 0.2, level: .normal,
            accessibilityLabel: "Claude (A) 5-hour window, 20 percent used"
        ))
        #expect(second.sessionProgress == UsageProgressModel(
            label: "5h", valueText: "80%", fraction: 0.8, level: .warning,
            accessibilityLabel: "Claude (B) 5-hour window, 80 percent used"
        ))
    }

    // MARK: - Sidebar Polish: reset countdown

    /// **Sidebar Polish, footer redesign.** The short countdown floors to
    /// the minute and shows at most two units: minutes alone under an hour,
    /// hours and minutes under a day, days and hours from a day. Under a
    /// minute (or a non-positive interval) reads "<1m", never a negative or
    /// a zero. The "resets in " prefix is gone: the cell sits beside a
    /// percent, and the full sentence moved to the tooltip.
    ///
    /// Production edit that makes this fail: round instead of floor; show
    /// days with minutes; drop the hours from a day-plus countdown; return a
    /// negative or "0m" for an imminent or passed reset; keep the "resets
    /// in " prefix.
    @Test func resetCountdownFloorsToTheMinuteAndShowsTwoUnits() {
        func text(_ seconds: TimeInterval) -> String {
            UsageFormatting.resetCountdownText(until: Self.t0.addingTimeInterval(seconds), now: Self.t0)
        }
        #expect(text(-30) == "<1m")
        #expect(text(0) == "<1m")
        #expect(text(59) == "<1m")
        #expect(text(60) == "1m")
        #expect(text(59 * 60 + 59) == "59m")
        #expect(text(3_600) == "1h 0m")
        #expect(text(10_000) == "2h 46m")
        #expect(text(86_399) == "23h 59m")
        #expect(text(86_400) == "1d 0h")
        #expect(text(510_000) == "5d 21h")
    }

    /// **Footer redesign.** The spoken countdown uses the same floor and
    /// units as the short one, spelled out, singular at one, dropping a zero
    /// minor unit; under a minute or non-positive it reads "less than a
    /// minute". Derived from the plan's table: 3660 s is 61 min = 1 h 1 min;
    /// 7200 s is exactly 2 h; 172800 s is exactly 2 d.
    ///
    /// Production edit that makes this fail: pluralise "1 minute", "1 hour"
    /// or "1 day"; print a zero minor unit ("1 hour 0 minutes"); abbreviate
    /// ("2h 46m", read aloud as "2 h 46 meters"); drop the "resets in "
    /// prefix; return the stub's sentinel.
    @Test func resetCountdownAccessibilityTextSpellsOutUnits() {
        func text(_ seconds: TimeInterval) -> String {
            UsageFormatting.resetCountdownAccessibilityText(until: Self.t0.addingTimeInterval(seconds), now: Self.t0)
        }
        #expect(text(-30) == "resets in less than a minute")
        #expect(text(0) == "resets in less than a minute")
        #expect(text(59) == "resets in less than a minute")
        #expect(text(60) == "resets in 1 minute")
        #expect(text(120) == "resets in 2 minutes")
        #expect(text(59 * 60 + 59) == "resets in 59 minutes")
        #expect(text(3_600) == "resets in 1 hour")
        #expect(text(3_660) == "resets in 1 hour 1 minute")
        #expect(text(7_200) == "resets in 2 hours")
        #expect(text(10_000) == "resets in 2 hours 46 minutes")
        #expect(text(86_399) == "resets in 23 hours 59 minutes")
        #expect(text(86_400) == "resets in 1 day")
        #expect(text(90_000) == "resets in 1 day 1 hour")
        #expect(text(172_800) == "resets in 2 days")
        #expect(text(510_000) == "resets in 5 days 21 hours")
    }

    /// **Footer redesign.** The spoken name of a window kind: "5-hour",
    /// "7-day", and for an unknown length days when whole days, else hours
    /// when whole hours, else minutes: 90 is "90-minute", 120 is "2-hour",
    /// 2880 is "2-day", and the boundary values 60 ("1-hour") and 1440
    /// ("1-day").
    ///
    /// Production edit that makes this fail: check hours before days (2880
    /// reads "48-hour"); drop the hyphen; floor 90 minutes to "1-hour";
    /// return the stub's sentinel.
    @Test func windowAccessibilityNameSpellsTheWindowLength() {
        #expect(UsageFormatting.windowAccessibilityName(.fiveHour) == "5-hour")
        #expect(UsageFormatting.windowAccessibilityName(.week) == "7-day")
        #expect(UsageFormatting.windowAccessibilityName(.other(minutes: 90)) == "90-minute")
        #expect(UsageFormatting.windowAccessibilityName(.other(minutes: 120)) == "2-hour")
        #expect(UsageFormatting.windowAccessibilityName(.other(minutes: 2880)) == "2-day")
        #expect(UsageFormatting.windowAccessibilityName(.other(minutes: 60)) == "1-hour")
        #expect(UsageFormatting.windowAccessibilityName(.other(minutes: 1440)) == "1-day")
    }

    /// **Sidebar Polish, footer redesign.** A window with a future reset
    /// carries its short countdown and its spoken sentence into its
    /// progress slot; a window with no reset time, or a reset already
    /// passed, carries neither (the two are nil together).
    ///
    /// Production edit that makes this fail: attach a countdown to a
    /// passed reset; fabricate one for a window with no reset time; set one
    /// of the two fields without the other.
    @Test func onlyAFutureResetCarriesACountdown() throws {
        let future = try #require(UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(Self.codexReading())], now: Self.t0).first)
        #expect(future.weeklyProgress?.resetText == "4d 15h")
        #expect(future.weeklyProgress?.resetAccessibilityText == "resets in 4 days 15 hours")

        let unknown = try #require(UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(Self.codexReading(resetsAt: nil))], now: Self.t0).first)
        try #require(unknown.weeklyProgress != nil, "premise: a week window with no reset time still gets its bar")
        #expect(unknown.weeklyProgress?.resetText == nil)
        #expect(unknown.weeklyProgress?.resetAccessibilityText == nil)

        let passed = try #require(UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(Self.codexReading(resetsAt: Self.t0.addingTimeInterval(-1)))], now: Self.t0).first)
        #expect(passed.weeklyProgress?.valueText == "reset", "premise: the passed reset reads reset")
        #expect(passed.weeklyProgress?.resetText == nil)
        #expect(passed.weeklyProgress?.resetAccessibilityText == nil)
    }

    // MARK: - Rail Header and Usage Text Polish: label and detail (SP-3)

    /// **Plan section 8 rows S1-S4.** A status row splits into the CLI's
    /// label and the unchanged message; `text` stays the byte-identical
    /// "label · message"; and there is no age. With several config dirs the
    /// label carries the whole suffix ("Claude (D1)"), so it must be inside
    /// `label`, not `detail`.
    ///
    /// Production edit that makes this fail: pass the sentinel (the stub);
    /// leave the suffix out of `label` or put it in `detail`; rebuild
    /// `text` from anything other than label + " · " + message; or give a
    /// status row an `ageText`.
    @Test func statusRowsSplitLabelAndMessage() {
        let waiting = UsageFormatting.rows(installed: [.claude, .codex], claude: [nil: .waiting], codex: [Self.root: .none], now: Self.t0)
        #expect(Self.labelRows(waiting) == [
            LabelRow(kind: .claude, scope: nil, label: "Claude", detail: "shows after a Claude reply", ageText: nil),
            LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "no usage recorded yet", ageText: nil),
        ])
        #expect(waiting.map(\.text) == ["Claude · shows after a Claude reply", "Codex · no usage recorded yet"])

        let yielding = UsageFormatting.rows(installed: [.claude, .codex], claude: [nil: .yielding], codex: [Self.root: .unrecognised], now: Self.t0)
        #expect(Self.labelRows(yielding) == [
            LabelRow(kind: .claude, scope: nil, label: "Claude", detail: "your own status line is set", ageText: nil),
            LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "usage format not recognised", ageText: nil),
        ])
        #expect(yielding.map(\.text) == ["Claude · your own status line is set", "Codex · usage format not recognised"])

        let suffixed = UsageFormatting.rows(installed: [.claude], claude: ["/cfg/D1": .waiting, "/cfg/D2": .yielding], codex: [:], now: Self.t0)
        #expect(Self.labelRows(suffixed) == [
            LabelRow(kind: .claude, scope: "/cfg/D1", label: "Claude (D1)", detail: "shows after a Claude reply", ageText: nil),
            LabelRow(kind: .claude, scope: "/cfg/D2", label: "Claude (D2)", detail: "your own status line is set", ageText: nil),
        ])
        #expect(suffixed.map(\.text) == ["Claude (D1) · shows after a Claude reply", "Claude (D2) · your own status line is set"])
    }

    /// **Plan section 8 rows D1-D14, SP-3, recovery rows U1 and U3; footer
    /// redesign.** A reading's `detail` is every window that has NO bar, in
    /// window-length order, and nothing else: the age left it and lives in
    /// `ageText`, so a reading whose windows are all barred has `detail ==
    /// ""`. A window with a bar (the first 5h, the first week) is shown only
    /// in its bar, including when it reads "reset". `text` still carries the
    /// full reading with the short age. Each expected string is typed from
    /// the plan's table, not computed.
    ///
    /// Production edit that makes this fail: pass the sentinel (the stub);
    /// keep a barred value in `detail`; keep the age in `detail`; drop an
    /// `.other` window (D8, D10, D11) from `detail`; drop `ageText`; or
    /// change `text` while splitting.
    @Test func detailKeepsUnbarredWindowsAndAgeLivesInAgeText() {
        func codexRows(_ reading: CLIUsageReading, now: Date) -> [UsageRowModel] {
            UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(reading)], now: now)
        }
        func claudeRows(_ reading: CLIUsageReading, now: Date) -> [UsageRowModel] {
            UsageFormatting.rows(installed: [.claude], claude: [nil: .reading(reading)], codex: [:], now: now)
        }

        // D1, D2: both windows barred, so detail is empty.
        let d1 = claudeRows(Self.claudeReading, now: Self.t0)
        #expect(Self.labelRows(d1) == [LabelRow(kind: .claude, scope: nil, label: "Claude", detail: "", ageText: "just now")])
        #expect(d1.map(\.text) == ["Claude · 5h 42% · 7d 19% · just now"])
        let d2 = claudeRows(Self.claudeReading, now: Self.t0.addingTimeInterval(180))
        #expect(Self.labelRows(d2) == [LabelRow(kind: .claude, scope: nil, label: "Claude", detail: "", ageText: "3m ago")])
        #expect(d2.map(\.text) == ["Claude · 5h 42% · 7d 19% · 3m ago"])

        // D3: weekly only.
        let d3 = codexRows(Self.codexReading(), now: Self.t0.addingTimeInterval(720))
        #expect(Self.labelRows(d3) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "", ageText: "12m ago")])
        #expect(d3.map(\.text) == ["Codex · 7d 35% · 12m ago"])

        // D4: observed 10 min in the future.
        let d4 = codexRows(Self.codexReading(observedAt: Self.t0.addingTimeInterval(600)), now: Self.t0)
        #expect(Self.labelRows(d4) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "", ageText: "time unknown")])
        #expect(d4.map(\.text) == ["Codex · 7d 35% · time unknown"])

        // D5 (U3): the barred week has reset; "reset" lives in the bar only.
        let d5 = codexRows(Self.codexReading(resetsAt: Self.t0.addingTimeInterval(-60)), now: Self.t0.addingTimeInterval(180))
        #expect(Self.labelRows(d5) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "", ageText: "3m ago")])
        #expect(d5.map(\.text) == ["Codex · 7d reset · 3m ago"])

        // D6: 5h reset, week live, 10060 s old (floor 2 h), stale.
        let d6 = claudeRows(Self.claudeReading, now: Date(timeIntervalSince1970: 1_790_700_060))
        #expect(Self.labelRows(d6) == [LabelRow(kind: .claude, scope: nil, label: "Claude", detail: "", ageText: "2h ago")])
        #expect(d6.map(\.text) == ["Claude · 5h reset · 7d 19% · 2h ago"])
        #expect(d6.map(\.isStale) == [true])

        // D7: over 100.
        let d7 = codexRows(Self.codexReading(percent: 250), now: Self.t0)
        #expect(Self.labelRows(d7) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "", ageText: "just now")])
        #expect(d7.map(\.text) == ["Codex · 7d 100%+ · just now"])

        // D8: two unbarred `.other` windows, both kept, in length order.
        let d8Reading = CLIUsageReading(
            kind: .codex,
            windows: [
                UsageWindow(kind: .other(minutes: 120), usedPercent: 10.0, resetsAt: nil),
                UsageWindow(kind: .other(minutes: 2880), usedPercent: 20.0, resetsAt: nil),
            ],
            observedAt: Self.t0
        )
        let d8 = codexRows(d8Reading, now: Self.t0)
        #expect(Self.labelRows(d8) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "2h 10% · 2d 20%", ageText: "just now")])
        #expect(d8.map(\.text) == ["Codex · 2h 10% · 2d 20% · just now"])
        #expect(d8.allSatisfy { $0.sessionProgress == nil && $0.weeklyProgress == nil }, "premise: D8 has no bar, so nothing may leave its detail")

        // D9: stale at 61 min (floor 1 h).
        let d9 = codexRows(Self.codexReading(), now: Self.t0.addingTimeInterval(3660))
        #expect(Self.labelRows(d9) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "", ageText: "1h ago")])
        #expect(d9.map(\.text) == ["Codex · 7d 35% · 1h ago"])

        // D10: week-first arrival, a 5h, and an unbarred 120-minute window.
        let d10Reading = CLIUsageReading(
            kind: .codex,
            windows: [
                UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: Date(timeIntervalSince1970: 1_790_690_000 + 400_000)),
                UsageWindow(kind: .fiveHour, usedPercent: 42.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000)),
                UsageWindow(kind: .other(minutes: 120), usedPercent: 7.0, resetsAt: nil),
            ],
            observedAt: Self.t0
        )
        let d10 = codexRows(d10Reading, now: Self.t0)
        #expect(Self.labelRows(d10) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "2h 7%", ageText: "just now")])
        #expect(d10.map(\.text) == ["Codex · 2h 7% · 5h 42% · 7d 19% · just now"])

        // D11: one unbarred 90-minute window.
        let d11Reading = CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: .other(minutes: 90), usedPercent: 10.0, resetsAt: nil)], observedAt: Self.t0)
        let d11 = codexRows(d11Reading, now: Self.t0)
        #expect(Self.labelRows(d11) == [LabelRow(kind: .codex, scope: nil, label: "Codex", detail: "90m 10%", ageText: "just now")])
        #expect(d11.map(\.text) == ["Codex · 90m 10% · just now"])

        // D12: two Claude config dirs, each 5h-only.
        let d12 = UsageFormatting.rows(
            installed: [.claude],
            claude: [
                "/cfg/D1": .reading(CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 60.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000))], observedAt: Self.t0)),
                "/cfg/D2": .reading(CLIUsageReading(kind: .claude, windows: [UsageWindow(kind: .fiveHour, usedPercent: 10.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000))], observedAt: Self.t0)),
            ],
            codex: [:],
            now: Self.t0
        )
        #expect(Self.labelRows(d12) == [
            LabelRow(kind: .claude, scope: "/cfg/D1", label: "Claude (D1)", detail: "", ageText: "just now"),
            LabelRow(kind: .claude, scope: "/cfg/D2", label: "Claude (D2)", detail: "", ageText: "just now"),
        ])
        #expect(d12.map(\.text) == ["Claude (D1) · 5h 60% · just now", "Claude (D2) · 5h 10% · just now"])

        // D13: two Codex roots, with and without the default root named.
        let twoRoots: [String: CodexUsageResult] = [
            Self.defaultCodexRoot: .reading(Self.codexReading(percent: 35.0)),
            Self.workCodexRoot: .reading(Self.codexReading(percent: 12.0)),
        ]
        let d13Default = UsageFormatting.rows(installed: [.codex], claude: [:], codex: twoRoots, now: Self.t0, defaultCodexRoot: Self.defaultCodexRoot)
        #expect(Self.labelRows(d13Default) == [
            LabelRow(kind: .codex, scope: Self.defaultCodexRoot, label: "Codex", detail: "", ageText: "just now"),
            LabelRow(kind: .codex, scope: Self.workCodexRoot, label: "Codex (work)", detail: "", ageText: "just now"),
        ])
        #expect(d13Default.map(\.text) == ["Codex · 7d 35% · just now", "Codex (work) · 7d 12% · just now"])
        let d13Unmarked = UsageFormatting.rows(installed: [.codex], claude: [:], codex: twoRoots, now: Self.t0, defaultCodexRoot: nil)
        #expect(Self.labelRows(d13Unmarked) == [
            LabelRow(kind: .codex, scope: Self.defaultCodexRoot, label: "Codex (.codex)", detail: "", ageText: "just now"),
            LabelRow(kind: .codex, scope: Self.workCodexRoot, label: "Codex (work)", detail: "", ageText: "just now"),
        ])
        #expect(d13Unmarked.map(\.text) == ["Codex (.codex) · 7d 35% · just now", "Codex (work) · 7d 12% · just now"])

        // D14 (U3): both barred windows reset exactly at now.
        let d14Now = Self.t0.addingTimeInterval(600)
        let d14Reading = CLIUsageReading(
            kind: .claude,
            windows: [
                UsageWindow(kind: .fiveHour, usedPercent: 42, resetsAt: d14Now),
                UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: d14Now),
            ],
            observedAt: Self.t0
        )
        let d14 = claudeRows(d14Reading, now: d14Now)
        #expect(Self.labelRows(d14) == [LabelRow(kind: .claude, scope: nil, label: "Claude", detail: "", ageText: "10m ago")])
        #expect(d14.map(\.text) == ["Claude · 5h reset · 7d reset · 10m ago"])
    }

    /// **Plan section 8 row D15, SP-3, recovery row U2.** Only the FIRST
    /// 5h window gets the session bar, so a reading with two 5h windows
    /// (the Codex parser admits primary and secondary both at 300 minutes)
    /// has one window with no bar, and that one must stay in `detail`.
    /// Which of the two is barred rests on sort stability, so the expected
    /// detail is derived from the bar's own `valueText`: whichever value is
    /// not in the bar must be in the text. The full reading keeps both.
    ///
    /// Production edit that makes this fail: exclude windows from `detail`
    /// by kind (`kind != .fiveHour && kind != .week`), under which the
    /// detail reads "" and the unbarred value is on screen nowhere; or pass
    /// the sentinel (the stub).
    @Test func aSecondWindowOfABarredKindStaysInTheDetail() throws {
        let reading = CLIUsageReading(
            kind: .codex,
            windows: [
                UsageWindow(kind: .fiveHour, usedPercent: 42.0, resetsAt: nil),
                UsageWindow(kind: .fiveHour, usedPercent: 10.0, resetsAt: nil),
            ],
            observedAt: Self.t0
        )
        #expect(reading.windows.count == 2, "fixture premise: two windows of the one barred kind")
        let rows = UsageFormatting.rows(installed: [.codex], claude: [:], codex: [Self.root: .reading(reading)], now: Self.t0)
        let row = try #require(rows.first, "expected one Codex row")
        #expect(rows.count == 1)
        #expect(row.weeklyProgress == nil, "premise: no week window, so no weekly bar")
        let barred = try #require(row.sessionProgress, "premise: the first 5h window gets the session bar").valueText
        #expect(["42%", "10%"].contains(barred), "the session bar shows neither fixture value")
        let unbarred = barred == "42%" ? "10%" : "42%"
        #expect(row.label == "Codex")
        #expect(row.detail == "5h \(unbarred)", "the second 5h window is on screen nowhere")
        #expect(row.ageText == "just now")
        // Positive: the full reading (the text oracle) keeps both.
        #expect(row.text.contains("5h 42%") && row.text.contains("5h 10%"), "the full reading lost a window")
    }
}
