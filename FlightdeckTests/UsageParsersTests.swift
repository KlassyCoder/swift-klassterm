import Foundation
import Testing
@testable import Flightdeck

/// Slice F (Amendment 2): the pure usage parsers, `UsageParsers.codexResult`,
/// `.claudeReading` and `.window`. Rows F5-F7, F10, F12-F16 and properties
/// SP-F3, SP-F4, SP-F5.
///
/// Every fixture is synthetic. The Codex record shape was checked against a
/// real session file's KEY NAMES only (`timestamp`, `type`, `payload.type`,
/// `payload.rate_limits`); the plan's own quotation abbreviates
/// `payload.type` as `pt` and `payload.rate_limits` as `rl`, which are not
/// the real keys.
///
/// Arithmetic behind the pinned values (independent of the code):
/// - `2026-09-24T05:06:10.131Z` is epoch 1790226370.131 (`date -u -j -f`
///   gives 1790226370 for the whole seconds).
/// - Codex week: 1790712974 - 1790226370.131 = 486603.869 s, under
///   10080 * 60 + 300 = 605100 s, so it is accepted.
/// - Claude: 1790700000 - 1790690000 = 10000 s, under 18000 + 300 = 18300;
///   1791200000 - 1790690000 = 510000 s, under 604800 + 300 = 605100.
@Suite("Usage parsers (slice F)")
struct UsageParsersTests {

    // MARK: - Fixtures

    /// Epoch of `2026-09-24T05:06:10.131Z`.
    static let pinnedCodexObservedEpoch = 1_790_226_370.131
    static let pinnedCodexResetEpoch = 1_790_712_974.0

    /// The measured record's shape with its measured values: weekly window
    /// only, 35.0 %.
    static let pinnedCodexLine = #"{"timestamp":"2026-09-24T05:06:10.131Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":35.0,"window_minutes":10080,"resets_at":1790712974},"secondary":null,"credits":{"has_credits":false,"unlimited":false,"balance":"0"},"individual_limit":null,"spend_control_reached":null,"plan_type":"prolite","rate_limit_reached_type":null}}}"#

    /// A NEWER record (one minute later, 40.0 %) of the same shape, so a
    /// test can tell which of two records won.
    static let newerCodexLine = #"{"timestamp":"2026-09-24T05:07:10.131Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":40.0,"window_minutes":10080,"resets_at":1790712974},"secondary":null,"plan_type":"prolite"}}}"#

    /// An unrelated record type sharing the file.
    static let otherRecordLine = #"{"timestamp":"2026-09-24T05:08:00.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[]}}"#

    /// Measured once in 1907: a `token_count` record with `rate_limits: null`,
    /// newer than the pinned record.
    static let nullRateLimitsLine = #"{"timestamp":"2026-09-24T05:09:00.000Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":null}}"#

    static func tail(_ lines: [String], terminated: Bool = true) -> Data {
        Data((lines.joined(separator: "\n") + (terminated ? "\n" : "")).utf8)
    }

    static func codexReading(_ result: CodexUsageResult) -> CLIUsageReading? {
        if case .reading(let reading) = result { return reading }
        return nil
    }

    static let pinnedCodexWindow = UsageWindow(kind: .week, usedPercent: 35.0, resetsAt: Date(timeIntervalSince1970: pinnedCodexResetEpoch))

    /// Premise checks on the fixtures themselves: each line is a complete
    /// JSON object, the two token_count records differ only where the tests
    /// rely on it, and the newer one really is newer.
    @Test func theFixturesAreWhatTheTestsAssume() throws {
        for line in [Self.pinnedCodexLine, Self.newerCodexLine, Self.otherRecordLine, Self.nullRateLimitsLine] {
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
            #expect(object is [String: Any], "premise: every fixture line is one JSON object")
            #expect(!line.contains("\n"), "premise: a fixture line holds no newline")
        }
        #expect(Self.pinnedCodexLine.contains(#""used_percent":35.0"#))
        #expect(Self.newerCodexLine.contains(#""used_percent":40.0"#))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let pinned = try #require(formatter.date(from: "2026-09-24T05:06:10.131Z"))
        let newer = try #require(formatter.date(from: "2026-09-24T05:07:10.131Z"))
        #expect(abs(pinned.timeIntervalSince1970 - Self.pinnedCodexObservedEpoch) < 0.001, "premise: the pinned epoch arithmetic")
        #expect(newer > pinned)
    }

    // MARK: - Codex: the pinned record

    /// The plan's pinned Codex example: one weekly window at 35.0 %,
    /// resetting at 1790712974, observed at the record's own timestamp.
    ///
    /// Production edit that makes this fail: read `used_percentage` (Claude's
    /// key) instead of `used_percent`; take `observedAt` from the file's
    /// mtime or `Date()` rather than the record's `timestamp`; map
    /// `window_minutes` 10080 to anything but `.week`.
    @Test func codexPinnedRecordIsOneWeeklyWindow() throws {
        let result = UsageParsers.codexResult(fromTail: Self.tail([Self.otherRecordLine, Self.pinnedCodexLine]), dropFirstLine: false)
        let reading = try #require(Self.codexReading(result), "expected a reading from the pinned record")
        #expect(reading.kind == .codex)
        #expect(reading.windows == [Self.pinnedCodexWindow])
        #expect(abs(reading.observedAt.timeIntervalSince1970 - Self.pinnedCodexObservedEpoch) < 0.001)
    }

    /// An empty tail, and a tail of only unrelated records, are `.none`,
    /// never `.unrecognised`: nothing was recorded, nothing drifted. Paired
    /// positive: the same unrelated record plus the pinned one reads.
    ///
    /// Production edit that makes this fail: return `.unrecognised` when no
    /// `token_count` record is found.
    @Test func noTokenCountRecordIsNoneNotUnrecognised() {
        #expect(UsageParsers.codexResult(fromTail: Data(), dropFirstLine: false) == .none)
        #expect(UsageParsers.codexResult(fromTail: Self.tail([Self.otherRecordLine]), dropFirstLine: false) == .none)
        let positive = UsageParsers.codexResult(fromTail: Self.tail([Self.otherRecordLine, Self.pinnedCodexLine]), dropFirstLine: false)
        #expect(Self.codexReading(positive) != nil, "paired positive: the pinned record reads")
    }

    /// The newest record by its `timestamp` wins, not the last line: the
    /// newer record written FIRST still wins.
    ///
    /// Production edit that makes this fail: keep the last valid line in
    /// file order instead of the newest by timestamp.
    @Test func theNewestRecordByTimestampWinsNotTheLastLine() throws {
        let result = UsageParsers.codexResult(fromTail: Self.tail([Self.newerCodexLine, Self.pinnedCodexLine]), dropFirstLine: false)
        let reading = try #require(Self.codexReading(result), "expected a reading")
        let percents = reading.windows.map { $0.usedPercent }
        #expect(percents == [40.0])
    }

    /// Moved here from `UsageMonitorTests` by Amendment 7 finding 8 (the
    /// reader now parses, so combining tails is `codexResult(fromTails:)`'s
    /// job): across several tails the newest valid record wins whatever the
    /// tail order; a drifted tail does not hide a valid one; drift alone is
    /// `.unrecognised`.
    ///
    /// Production edit that makes this fail: keep the first or last tail's
    /// result; let `.unrecognised` override a reading.
    @Test func theNewestReadingAcrossTailsWins() throws {
        let pinned = (data: Self.tail([Self.pinnedCodexLine]), dropFirstLine: false)
        let newer = (data: Self.tail([Self.newerCodexLine]), dropFirstLine: false)
        let drift = (data: Self.tail([Self.tokenCountLine(timestamp: "2026-09-24T05:10:00.000Z", primary: #"{"used_pct":35.0,"window_minutes":10080,"resets_at":1790712974}"#)]), dropFirstLine: false)

        let forward = try #require(Self.codexReading(UsageParsers.codexResult(fromTails: [pinned, newer])), "forward order reads")
        let forwardPercents = forward.windows.map { $0.usedPercent }
        #expect(forwardPercents == [40.0])
        let reversed = try #require(Self.codexReading(UsageParsers.codexResult(fromTails: [newer, pinned])), "reversed order reads")
        let reversedPercents = reversed.windows.map { $0.usedPercent }
        #expect(reversedPercents == [40.0])
        let withDrift = try #require(Self.codexReading(UsageParsers.codexResult(fromTails: [drift, pinned])), "a valid tail beside drift reads")
        let withDriftPercents = withDrift.windows.map { $0.usedPercent }
        #expect(withDriftPercents == [35.0])
        #expect(UsageParsers.codexResult(fromTails: [drift, (data: Data(), dropFirstLine: false)]) == .unrecognised)
    }

    // MARK: - F5 / SP-F5: whole lines only (trailing junk)

    /// Row F5, all three shapes, each against a paired positive:
    /// 1. An unterminated last line is dropped even when it is a complete,
    ///    NEWER record (a write in progress looks exactly like this).
    /// 2. With `dropFirstLine`, the first line is dropped even when it is a
    ///    complete, newer record (the tail window cut it).
    /// 3. `{...}junk` fails `JSONDecoder` and is skipped.
    ///
    /// Production edit that makes this fail (M-F5): parse the final segment
    /// when the data does not end in a newline; ignore `dropFirstLine`; use a
    /// lenient decode that accepts a prefix object.
    @Test func codexTrailingJunk() throws {
        // 1. Unterminated newer record: dropped, the older one reads.
        let unterminated = Data((Self.pinnedCodexLine + "\n" + Self.newerCodexLine).utf8)
        #expect(!unterminated.isEmpty && unterminated.last != UInt8(ascii: "\n"), "premise: the tail ends mid-line")
        let first = try #require(Self.codexReading(UsageParsers.codexResult(fromTail: unterminated, dropFirstLine: false)), "the terminated older record should read")
        let firstUsedPercents = first.windows.map { $0.usedPercent }
        #expect(firstUsedPercents == [35.0])

        // A single unterminated line is nothing at all.
        #expect(UsageParsers.codexResult(fromTail: Data(Self.pinnedCodexLine.utf8), dropFirstLine: false) == .none)

        // 2. dropFirstLine drops a complete newer first line; without it the
        //    same bytes read the newer record.
        let cutWindow = Self.tail([Self.newerCodexLine, Self.pinnedCodexLine])
        let dropped = try #require(Self.codexReading(UsageParsers.codexResult(fromTail: cutWindow, dropFirstLine: true)), "the second line should read")
        let droppedUsedPercents = dropped.windows.map { $0.usedPercent }
        #expect(droppedUsedPercents == [35.0])
        let kept = try #require(Self.codexReading(UsageParsers.codexResult(fromTail: cutWindow, dropFirstLine: false)), "paired positive: the first line reads when not cut")
        let keptUsedPercents = kept.windows.map { $0.usedPercent }
        #expect(keptUsedPercents == [40.0])

        // 3. `{...}junk` on the newer record: skipped.
        let junk = Self.tail([Self.newerCodexLine + "junk", Self.pinnedCodexLine])
        let afterJunk = try #require(Self.codexReading(UsageParsers.codexResult(fromTail: junk, dropFirstLine: false)), "the clean record should read")
        let afterJunkUsedPercents = afterJunk.windows.map { $0.usedPercent }
        #expect(afterJunkUsedPercents == [35.0])
    }

    // MARK: - F6: rate_limits null

    /// Row F6: a newer `rate_limits: null` record is skipped and the earlier
    /// valid record wins. Alone, it is `.none` (nothing recorded), not
    /// `.unrecognised` (nothing drifted).
    ///
    /// Production edit that makes this fail: let the newest token_count
    /// record win before checking `rate_limits`; treat `null` as drift.
    @Test func aNullRateLimitsRecordIsSkipped() throws {
        let result = UsageParsers.codexResult(fromTail: Self.tail([Self.pinnedCodexLine, Self.nullRateLimitsLine]), dropFirstLine: false)
        let reading = try #require(Self.codexReading(result), "the earlier valid record should win")
        #expect(reading.windows == [Self.pinnedCodexWindow])
        #expect(UsageParsers.codexResult(fromTail: Self.tail([Self.nullRateLimitsLine]), dropFirstLine: false) == .none)
    }

    // MARK: - F7: schema drift

    static func tokenCountLine(timestamp: String, primary: String, secondary: String = "null") -> String {
        #"{"timestamp":""# + timestamp + #"","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","primary":"# + primary + #","secondary":"# + secondary + #"}}}"#
    }

    /// Row F7: `used_percent` renamed, or `window_minutes` absent, drops the
    /// window; a record left with no window is `.unrecognised`, never a
    /// guessed value. A drifted primary beside a valid secondary keeps the
    /// secondary. A newer drifted record does not hide an older valid one
    /// ("keeps the newest VALID record").
    ///
    /// Production edit that makes this fail: default a missing
    /// `window_minutes` to 10080 or read `used_pct` as a fallback; return
    /// `.none` for drift; let a drifted newest record win.
    @Test func driftIsUnrecognisedNotGuessed() throws {
        let renamed = Self.tokenCountLine(timestamp: "2026-09-24T05:10:00.000Z", primary: #"{"used_pct":35.0,"window_minutes":10080,"resets_at":1790712974}"#)
        let noMinutes = Self.tokenCountLine(timestamp: "2026-09-24T05:10:00.000Z", primary: #"{"used_percent":35.0,"resets_at":1790712974}"#)
        for line in [renamed, noMinutes] {
            #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil, "premise: the drift fixture is valid JSON")
            #expect(UsageParsers.codexResult(fromTail: Self.tail([line]), dropFirstLine: false) == .unrecognised)
        }

        // Drifted primary, valid 300-minute secondary: 1790690000 + 10000
        // resets inside 300 * 60 + 300 = 18300 s of 2026-09-29T13:53:20Z
        // (epoch 1790690000).
        let mixed = Self.tokenCountLine(
            timestamp: "2026-09-29T13:53:20.000Z",
            primary: #"{"used_pct":35.0,"window_minutes":10080,"resets_at":1790712974}"#,
            secondary: #"{"used_percent":12.5,"window_minutes":300,"resets_at":1790700000}"#
        )
        let mixedReading = try #require(Self.codexReading(UsageParsers.codexResult(fromTail: Self.tail([mixed]), dropFirstLine: false)), "the valid secondary should survive")
        #expect(mixedReading.windows == [UsageWindow(kind: .fiveHour, usedPercent: 12.5, resetsAt: Date(timeIntervalSince1970: 1_790_700_000))])

        // Older valid record, newer drifted record: the valid one reads.
        let olderValid = UsageParsers.codexResult(fromTail: Self.tail([Self.pinnedCodexLine, renamed]), dropFirstLine: false)
        let olderReading = try #require(Self.codexReading(olderValid), "the newest VALID record should win over newer drift")
        #expect(olderReading.windows == [Self.pinnedCodexWindow])
    }

    /// Row F13 at parse time: `window_minutes` other than 300 or 10080 is
    /// `.other(minutes:)`, and its F12 bound is its own length
    /// (120 * 60 + 300 = 7500 s).
    ///
    /// Production edit that makes this fail: drop unknown window lengths;
    /// map every non-300 length to `.week`.
    @Test func unknownWindowLengthIsKeptWithItsMinutes() throws {
        // Observed 2026-09-29T13:53:20Z = 1790690000; resets 7000 s later.
        let line = Self.tokenCountLine(timestamp: "2026-09-29T13:53:20.000Z", primary: #"{"used_percent":10.0,"window_minutes":120,"resets_at":1790697000}"#)
        let reading = try #require(Self.codexReading(UsageParsers.codexResult(fromTail: Self.tail([line]), dropFirstLine: false)), "a 120-minute window should read")
        #expect(reading.windows == [UsageWindow(kind: .other(minutes: 120), usedPercent: 10.0, resetsAt: Date(timeIntervalSince1970: 1_790_697_000))])

        // Past its own length: 1790690000 + 7501 is rejected, so the record
        // has no window left.
        let beyond = Self.tokenCountLine(timestamp: "2026-09-29T13:53:20.000Z", primary: #"{"used_percent":10.0,"window_minutes":120,"resets_at":1790697501}"#)
        #expect(UsageParsers.codexResult(fromTail: Self.tail([beyond]), dropFirstLine: false) == .unrecognised)
    }

    /// Row F10 through the Codex parser: a negative `used_percent` drops its
    /// window. Paired positive: 0.0 is a real reading.
    ///
    /// Production edit that makes this fail (M-F3): drop the `>= 0` guard.
    @Test func aNegativeCodexPercentDropsTheWindow() throws {
        let negative = Self.tokenCountLine(timestamp: "2026-09-24T05:06:10.131Z", primary: #"{"used_percent":-1.0,"window_minutes":10080,"resets_at":1790712974}"#)
        #expect(UsageParsers.codexResult(fromTail: Self.tail([negative]), dropFirstLine: false) == .unrecognised)
        let zero = Self.tokenCountLine(timestamp: "2026-09-24T05:06:10.131Z", primary: #"{"used_percent":0.0,"window_minutes":10080,"resets_at":1790712974}"#)
        let reading = try #require(Self.codexReading(UsageParsers.codexResult(fromTail: Self.tail([zero]), dropFirstLine: false)), "0.0 % is a reading")
        let readingUsedPercents = reading.windows.map { $0.usedPercent }
        #expect(readingUsedPercents == [0.0])
    }

    // MARK: - window(...): F10, F11, F12 (SP-F3, SP-F4)

    static let observed = Date(timeIntervalSince1970: 1_790_690_000)

    /// Row F10, the range guard: negative, NaN and infinite percentages are
    /// rejected; 0 is accepted (paired positive). A NaN `resets_at` is
    /// rejected too, since a NaN compares false against the F12 bound and
    /// would otherwise slip through it (an interpretation of SP-F3, which
    /// says a malformed value is never shown).
    ///
    /// Production edit that makes this fail (M-F3): drop the
    /// `isFinite && >= 0` guard.
    @Test func negativeOrNonFinitePercentRejected() {
        for bad in [-0.1, -100.0, Double.nan, Double.infinity, -Double.infinity] {
            #expect(UsageParsers.window(kind: .fiveHour, usedPercent: bad, resetsAtEpoch: 1_790_700_000, observedAt: Self.observed, windowSeconds: 18_000) == nil)
        }
        #expect(UsageParsers.window(kind: .fiveHour, usedPercent: 42.0, resetsAtEpoch: .nan, observedAt: Self.observed, windowSeconds: 18_000) == nil)
        let zero = UsageParsers.window(kind: .fiveHour, usedPercent: 0.0, resetsAtEpoch: 1_790_700_000, observedAt: Self.observed, windowSeconds: 18_000)
        #expect(zero == UsageWindow(kind: .fiveHour, usedPercent: 0.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000)))
    }

    /// Row F11 at parse time: a percentage over 100 is kept as it is, never
    /// clamped and never rejected; formatting shows it as "100%+".
    ///
    /// Production edit that makes this fail: reject or clamp values over 100.
    @Test func aPercentOverOneHundredIsKeptUnclamped() {
        let window = UsageParsers.window(kind: .week, usedPercent: 250.0, resetsAtEpoch: nil, observedAt: Self.observed, windowSeconds: 604_800)
        #expect(window == UsageWindow(kind: .week, usedPercent: 250.0, resetsAt: nil))
    }

    /// Row F12, the combine-past-range input: a valid percent and a valid
    /// `resets_at`, each fine alone, whose difference exceeds the window's
    /// length plus 5 minutes. 18000 + 300 = 18300 s is the last accepted
    /// offset; 18301 is rejected; a millisecond `resets_at` (a unit error)
    /// is rejected. A `resets_at` already in the past is NOT rejected here
    /// (row F9 shows it as "reset").
    ///
    /// Production edit that makes this fail (M-F4): drop the F12 check, or
    /// compare with `>=` (rejecting the boundary) or against the window
    /// length alone.
    @Test func aResetBeyondOneWindowIsRejected() {
        let base = 1_790_690_000.0
        let atBound = UsageParsers.window(kind: .fiveHour, usedPercent: 42.0, resetsAtEpoch: base + 18_300, observedAt: Self.observed, windowSeconds: 18_000)
        #expect(atBound == UsageWindow(kind: .fiveHour, usedPercent: 42.0, resetsAt: Date(timeIntervalSince1970: base + 18_300)))
        #expect(UsageParsers.window(kind: .fiveHour, usedPercent: 42.0, resetsAtEpoch: base + 18_301, observedAt: Self.observed, windowSeconds: 18_000) == nil)
        #expect(UsageParsers.window(kind: .fiveHour, usedPercent: 42.0, resetsAtEpoch: 1_790_700_000_000, observedAt: Self.observed, windowSeconds: 18_000) == nil)
        // Week: 604800 + 300 = 605100.
        #expect(UsageParsers.window(kind: .week, usedPercent: 18.5, resetsAtEpoch: base + 605_100, observedAt: Self.observed, windowSeconds: 604_800) != nil)
        #expect(UsageParsers.window(kind: .week, usedPercent: 18.5, resetsAtEpoch: base + 605_101, observedAt: Self.observed, windowSeconds: 604_800) == nil)
        // Already past: kept.
        let past = UsageParsers.window(kind: .week, usedPercent: 18.5, resetsAtEpoch: base - 60, observedAt: Self.observed, windowSeconds: 604_800)
        #expect(past == UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: Date(timeIntervalSince1970: base - 60)))
    }

    // MARK: - Claude: the status-line body (F14-F16)

    static let pinnedClaudeBody = #"{"rate_limits":{"five_hour":{"used_percentage":42.0,"resets_at":1790700000},"seven_day":{"used_percentage":18.5,"resets_at":1791200000}}}"#

    static let pinnedClaudeWindows = [
        UsageWindow(kind: .fiveHour, usedPercent: 42.0, resetsAt: Date(timeIntervalSince1970: 1_790_700_000)),
        UsageWindow(kind: .week, usedPercent: 18.5, resetsAt: Date(timeIntervalSince1970: 1_791_200_000)),
    ]

    /// The plan's pinned Claude example: two windows, 42.0 and 18.5, in 5h
    /// then week order, observed at `receivedAt`.
    ///
    /// Production edit that makes this fail: read `five_hour`/`seven_day`
    /// under other names; take `observedAt` from `Date()`.
    @Test func claudePinnedBodyIsTwoWindows() throws {
        let reading = try #require(UsageParsers.claudeReading(fromStatusLineBody: Data(Self.pinnedClaudeBody.utf8), receivedAt: Self.observed), "expected a reading from the pinned body")
        #expect(reading == CLIUsageReading(kind: .claude, windows: Self.pinnedClaudeWindows, observedAt: Self.observed))
    }

    /// A realistic status-line payload carries many other keys, including a
    /// `cwd` whose text contains `rate_limits`. Extra keys never break the
    /// parse.
    ///
    /// Production edit that makes this fail: decode into a type that rejects
    /// unknown keys, or match on `rate_limits` text rather than the key.
    @Test func claudeBodyWithOtherKeysStillReads() throws {
        let body = #"{"session_id":"s","cwd":"/tmp/rate_limits","model":{"id":"m","display_name":"M"},"cost":{"total_duration_ms":12000,"total_cost_usd":0.1},"rate_limits":{"five_hour":{"used_percentage":42.0,"resets_at":1790700000},"seven_day":{"used_percentage":18.5,"resets_at":1791200000}},"vim":{"mode":"NORMAL"}}"#
        #expect((try? JSONSerialization.jsonObject(with: Data(body.utf8))) != nil, "premise: the fixture is valid JSON")
        let reading = try #require(UsageParsers.claudeReading(fromStatusLineBody: Data(body.utf8), receivedAt: Self.observed), "extra keys should not stop the parse")
        #expect(reading.windows == Self.pinnedClaudeWindows)
    }

    /// Row F14: not JSON, trailing junk after the object, and two objects
    /// back to back are rejected. Paired positive: trailing whitespace is
    /// valid JSON and reads.
    ///
    /// Production edit that makes this fail: scan for the first balanced
    /// object and ignore the rest; decode with a lenient reader.
    @Test func claudeBodyTrailingJunk() {
        for bad in ["hello", "", Self.pinnedClaudeBody + "junk", Self.pinnedClaudeBody + Self.pinnedClaudeBody, "[" + Self.pinnedClaudeBody + "]"] {
            #expect(UsageParsers.claudeReading(fromStatusLineBody: Data(bad.utf8), receivedAt: Self.observed) == nil)
        }
        #expect(UsageParsers.claudeReading(fromStatusLineBody: Data((Self.pinnedClaudeBody + "\n").utf8), receivedAt: Self.observed) != nil, "paired positive: trailing whitespace is valid JSON")
    }

    /// **R-P1** (rows A44, A50; SP-U17's parser half, Plan Amendment 1
    /// finding 4). The status line's `session_id` is read from a body that is
    /// exactly one JSON object, and only when it is a non-empty string of at
    /// most `claudeSessionIDByteLimit` (128) UTF-8 bytes. A real 36-character
    /// UUID reads back verbatim. No key, a number, and an empty string give
    /// `nil`. 128 ASCII `a`s (128 bytes) read; 129 (129 bytes) give `nil`.
    /// 127 `a`s plus a precomposed U+00E9, written as a `\u{00E9}` escape so
    /// no editor can store it decomposed (profile section 13's NFD hazard),
    /// is 128 characters and 127 + 2 = 129 bytes: `nil`, so the bound counts
    /// bytes, not characters. Premises check both counts. Trailing junk, the
    /// body twice and the body in a top-level array give `nil` (the same
    /// single-object rule as `claudeReading`).
    ///
    /// Production edit that makes this fail: M-S3, count characters (the
    /// 128-character, 129-byte id is returned); M-S4, no cap (the 129-`a` id
    /// is returned); return an empty string as an id; coerce a number to a
    /// string; scan for the first balanced object (junk is accepted); stub
    /// S7 (the sentinel for every body).
    @Test func theStatusLineSessionIDIsReadAndBounded() {
        func sessionID(_ text: String) -> String? {
            UsageParsers.claudeStatusLineSessionID(fromStatusLineBody: Data(text.utf8))
        }
        #expect(UsageParsers.claudeSessionIDByteLimit == 128)

        let uuid = "0fa8b81a-e764-4cad-8607-c96571c7aa35"
        let valid = #"{"session_id":"0fa8b81a-e764-4cad-8607-c96571c7aa35","rate_limits":{}}"#
        #expect(sessionID(valid) == uuid)

        #expect(sessionID(#"{"rate_limits":{}}"#) == nil, "no session_id key")
        #expect(sessionID(#"{"session_id":42,"rate_limits":{}}"#) == nil, "a number is not an id")
        #expect(sessionID(#"{"session_id":"","rate_limits":{}}"#) == nil, "an empty id is absent")

        let a128 = String(repeating: "a", count: 128)
        let a129 = String(repeating: "a", count: 129)
        #expect(a128.utf8.count == 128 && a129.utf8.count == 129, "premise: ASCII byte counts")
        #expect(sessionID(#"{"session_id":"\#(a128)"}"#) == a128, "128 bytes is inside the bound")
        #expect(sessionID(#"{"session_id":"\#(a129)"}"#) == nil, "129 bytes is past the bound")

        let accented = String(repeating: "a", count: 127) + "\u{00E9}"
        #expect(accented.count == 128, "premise: 128 characters")
        #expect(accented.utf8.count == 129, "premise: 129 UTF-8 bytes (U+00E9 is two)")
        #expect(sessionID(#"{"session_id":"\#(accented)"}"#) == nil, "the bound counts bytes, not characters")

        for bad in [valid + "junk", valid + valid, "[" + valid + "]"] {
            #expect(sessionID(bad) == nil, "not exactly one JSON object")
        }
    }

    /// Row F15: a body without `rate_limits`, or with no window inside it, is
    /// ignored (`nil`). Paired positive: the pinned body reads.
    ///
    /// Production edit that makes this fail: return a zero-window reading
    /// for a body with no limits, which would replace a real reading.
    @Test func claudeBodyWithoutRateLimitsIsIgnored() {
        for body in [#"{"model":{"id":"m"}}"#, #"{"rate_limits":{}}"#, #"{"rate_limits":null}"#] {
            #expect(UsageParsers.claudeReading(fromStatusLineBody: Data(body.utf8), receivedAt: Self.observed) == nil)
        }
        #expect(UsageParsers.claudeReading(fromStatusLineBody: Data(Self.pinnedClaudeBody.utf8), receivedAt: Self.observed) != nil, "paired positive")
    }

    /// Row F16: `used_percentage` is already a percentage (Claude Code's
    /// `Qot` rounds a fraction times 100 to one decimal). A small value is
    /// never re-scaled: 0.5 stays 0.5, not 50.
    ///
    /// Production edit that makes this fail: multiply values under 1 by 100,
    /// or divide everything by 100.
    @Test func claudePercentIsTakenAsPercent() throws {
        let body = #"{"rate_limits":{"five_hour":{"used_percentage":0.5,"resets_at":1790700000}}}"#
        let reading = try #require(UsageParsers.claudeReading(fromStatusLineBody: Data(body.utf8), receivedAt: Self.observed), "expected a reading")
        #expect(reading.windows == [UsageWindow(kind: .fiveHour, usedPercent: 0.5, resetsAt: Date(timeIntervalSince1970: 1_790_700_000))])
    }

    /// Rows F10 and F12 through the Claude parser: each bad window is
    /// dropped on its own and the good one survives. A string percentage is
    /// not a number. 1790690000 + 18301 is past the 5h bound.
    ///
    /// Production edit that makes this fail (M-F3/M-F4): skip
    /// `UsageParsers.window` in the Claude path; coerce a string to a number.
    @Test func claudeBadWindowsAreDroppedOneByOne() throws {
        let beyond = #"{"rate_limits":{"five_hour":{"used_percentage":42.0,"resets_at":1790708301},"seven_day":{"used_percentage":18.5,"resets_at":1791200000}}}"#
        let beyondReading = try #require(UsageParsers.claudeReading(fromStatusLineBody: Data(beyond.utf8), receivedAt: Self.observed), "the week window should survive")
        let beyondReadingKinds = beyondReading.windows.map { $0.kind }
        #expect(beyondReadingKinds == [.week])

        let negative = #"{"rate_limits":{"five_hour":{"used_percentage":-3.0,"resets_at":1790700000},"seven_day":{"used_percentage":18.5,"resets_at":1791200000}}}"#
        let negativeReading = try #require(UsageParsers.claudeReading(fromStatusLineBody: Data(negative.utf8), receivedAt: Self.observed), "the week window should survive")
        let negativeReadingKinds = negativeReading.windows.map { $0.kind }
        #expect(negativeReadingKinds == [.week])

        let stringPercent = #"{"rate_limits":{"five_hour":{"used_percentage":"42","resets_at":1790700000}}}"#
        #expect(UsageParsers.claudeReading(fromStatusLineBody: Data(stringPercent.utf8), receivedAt: Self.observed) == nil)
    }
}
