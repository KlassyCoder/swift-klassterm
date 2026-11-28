import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Slice F (Amendment 2, revised by Amendments 6 and 7): `UsageMonitor`, the
/// app's one owner of usage readings. Rows F1 (the no-read half), F3, F4,
/// F22-F24, F26, R6-6, R6-7b, property SP-F6's idempotence half (the
/// call-site half is `UsageSourceScanTests`), and Amendment 7's R7-1c,
/// R7-3a-c and R7-8a-c.
///
/// **Amendment 7 rewrote this suite's shape.** Claude readings are keyed per
/// config dir (`claude[nil]` is the default dir) and Codex results per
/// sessions root; the reader seam returns results already parsed
/// (`codexReader`), so combining tails is the reader's job and lives in
/// `UsageParsersTests`/`CodexSessionTailsTests`; and Claude windows merge one
/// by one instead of newest-arrival (F18's "same account" premise is struck).
///
/// No test here reads the real `~/.codex` or `~/.claude`: every monitor gets
/// a scripted reader, or none.
@MainActor
@Suite("Usage monitor (slice F)")
struct UsageMonitorTests {

    // MARK: - Fixtures

    /// The one Codex root the single-root tests key by. Synthetic.
    static let root = "/h/.codex/sessions"
    /// 1790690000 = 2026-09-29T13:53:20Z.
    static let t0 = Date(timeIntervalSince1970: 1_790_690_000)

    /// Counts reader calls and hands out scripted results in order; past the
    /// end it repeats the last one.
    final class ScriptedReader {
        var calls = 0
        var script: [[String: CodexUsageResult]]
        init(_ script: [[String: CodexUsageResult]]) {
            self.script = script
        }
        func next() -> [String: CodexUsageResult] {
            calls += 1
            guard let last = script.last else { return [:] }
            let index = calls - 1
            return script.indices.contains(index) ? script[index] : last
        }
    }

    /// A Codex weekly reading at `observedAt`; its reset (t0 + 400000 s)
    /// sits inside the week's F12 bound for every `observedAt` used here.
    static func codexReading(_ percent: Double, observedAt: Date) -> CodexUsageResult {
        .reading(CLIUsageReading(kind: .codex, windows: [UsageWindow(kind: .week, usedPercent: percent, resetsAt: t0.addingTimeInterval(400_000))], observedAt: observedAt))
    }

    static func percents(_ result: CodexUsageResult?) -> [Double]? {
        guard case .reading(let reading)? = result else { return nil }
        return reading.windows.map { $0.usedPercent }
    }

    static func claudeReading(_ state: ClaudeUsageState?) -> CLIUsageReading? {
        guard case .reading(let reading)? = state else { return nil }
        return reading
    }

    /// The percent of `kind`'s window in `state`'s reading, if any.
    static func percent(_ state: ClaudeUsageState?, _ kind: UsageWindowKind) -> Double? {
        claudeReading(state)?.windows.first { $0.kind == kind }?.usedPercent
    }

    /// `weekReset` (Usage MCP Tool and Reset Fix, R-A8) defaults to the
    /// week reset every earlier test used, so their bodies are unchanged.
    /// `sessionID` (Plan Amendment 1, R-A15) emits a payload `session_id`
    /// ahead of `rate_limits` when set; `nil`, every earlier caller's
    /// default, emits none, so their bodies are byte-for-byte unchanged.
    static func body(fiveHour: Double? = nil, fiveHourReset: Double? = 1_790_700_000, week: Double? = nil, weekReset: Double = 1_791_200_000, sessionID: String? = nil) -> Data {
        var parts: [String] = []
        if let fiveHour {
            let reset = fiveHourReset.map { #","resets_at":\#(Int($0))"# } ?? ""
            parts.append(#""five_hour":{"used_percentage":\#(fiveHour)\#(reset)}"#)
        }
        if let week {
            parts.append(#""seven_day":{"used_percentage":\#(week),"resets_at":\#(Int(weekReset))}"#)
        }
        let session = sessionID.map { #""session_id":"\#($0)","# } ?? ""
        return Data(#"{\#(session)"rate_limits":{\#(parts.joined(separator: ","))}}"#.utf8)
    }

    static func makeMonitor(_ reader: ScriptedReader, installed: Set<CLIKind> = [.claude, .codex], pollingPermitted: Bool? = false, wakeCenter: NotificationCenter? = nil, activationCenter: NotificationCenter? = nil) -> UsageMonitor {
        UsageMonitor(
            codexReader: { reader.next() },
            installedKinds: { installed },
            pollingPermitted: pollingPermitted,
            wakeCenter: wakeCenter ?? NotificationCenter(),
            activationCenter: activationCenter ?? NotificationCenter()
        )
    }

    /// A monitor that has been `start()`ed with polling NOT permitted: per
    /// Amendment 6 item 6, `start()` computes the cached `installed` set
    /// whether or not it launches the poll loop, and a Codex refresh reads
    /// that cache. No loop runs.
    static func startedMonitor(_ reader: ScriptedReader, installed: Set<CLIKind> = [.claude, .codex]) -> UsageMonitor {
        let monitor = makeMonitor(reader, installed: installed, pollingPermitted: false)
        monitor.start()
        return monitor
    }

    /// Bounded wait on the main actor, yielding between checks. Never a
    /// fixed sleep standing in for a result.
    static func awaitCondition(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - F3 / F1

    /// Row F3: Codex installed, no session files: a refresh consults the
    /// reader once and the root holds no reading.
    ///
    /// Production edit that makes this fail: skip the reader; map `.none` to
    /// `.unrecognised`.
    @Test func codexWithNoSessionsHasNoReading() async {
        let reader = ScriptedReader([[Self.root: .none]])
        let monitor = Self.startedMonitor(reader, installed: [.codex])
        await monitor.refreshCodex()
        #expect(reader.calls == 1, "a refresh with Codex installed reads once")
        let stored = monitor.codex[Self.root] ?? .none
        #expect(stored == .none)
    }

    /// Row F1's poller half: with no Codex installed, a refresh reads
    /// nothing. Paired positive: with Codex installed it reads once.
    ///
    /// Production edit that makes this fail: read regardless of `installed`.
    @Test func noCodexInstalledReadsNoFiles() async {
        let none = ScriptedReader([[Self.root: Self.codexReading(35, observedAt: Self.t0)]])
        await Self.startedMonitor(none, installed: []).refreshCodex()
        let claudeOnly = ScriptedReader([[Self.root: Self.codexReading(35, observedAt: Self.t0)]])
        await Self.startedMonitor(claudeOnly, installed: [.claude]).refreshCodex()
        let codex = ScriptedReader([[Self.root: Self.codexReading(35, observedAt: Self.t0)]])
        await Self.startedMonitor(codex, installed: [.codex]).refreshCodex()
        #expect(none.calls == 0)
        #expect(claudeOnly.calls == 0)
        #expect(codex.calls == 1, "paired positive: Codex installed reads")
    }

    // MARK: - F4 / F23 / R7-8b / R7-8c: Codex ordering

    /// Row F4: a later refresh that finds nothing (the files vanished or
    /// rotated) keeps the previous reading.
    ///
    /// Production edit that makes this fail: assign every result.
    @Test func aVanishedFileKeepsThePreviousReading() async {
        let reader = ScriptedReader([[Self.root: Self.codexReading(35, observedAt: Self.t0)], [Self.root: .none]])
        let monitor = Self.startedMonitor(reader)
        await monitor.refreshCodex()
        #expect(Self.percents(monitor.codex[Self.root]) == [35.0], "premise: the first refresh read a reading")
        await monitor.refreshCodex()
        #expect(reader.calls == 2, "premise: the second refresh read again")
        #expect(Self.percents(monitor.codex[Self.root]) == [35.0])
    }

    /// Row F23: a newer Codex reading replaces the older one; one entry per
    /// root, never an accumulation.
    ///
    /// Production edit that makes this fail: keep the first reading.
    @Test func readingsAreReplacedNotAccumulated() async {
        let reader = ScriptedReader([[Self.root: Self.codexReading(35, observedAt: Self.t0)], [Self.root: Self.codexReading(40, observedAt: Self.t0.addingTimeInterval(60))]])
        let monitor = Self.startedMonitor(reader)
        await monitor.refreshCodex()
        await monitor.refreshCodex()
        #expect(Self.percents(monitor.codex[Self.root]) == [40.0])
        #expect(monitor.codex.count == 1)
    }

    /// **R7-8b.** A result observed BEFORE the current reading never
    /// replaces it (t0 < t1).
    ///
    /// Production edit that makes this fail (M-R7-8b): assign without
    /// comparing `observedAt`.
    @Test func anOlderCodexReadingNeverReplacesANewer() async {
        let t1 = Self.t0.addingTimeInterval(600)
        let reader = ScriptedReader([[Self.root: Self.codexReading(40, observedAt: t1)], [Self.root: Self.codexReading(35, observedAt: Self.t0)]])
        let monitor = Self.startedMonitor(reader)
        await monitor.refreshCodex()
        #expect(Self.percents(monitor.codex[Self.root]) == [40.0], "premise: the newer reading landed")
        await monitor.refreshCodex()
        #expect(Self.percents(monitor.codex[Self.root]) == [40.0])
    }

    /// **R7-8c.** `.unrecognised` never replaces a reading. Paired positive:
    /// with no reading yet, `.unrecognised` is stored (so the row can say
    /// the format is not recognised).
    ///
    /// Production edit that makes this fail: let anything but `.none`
    /// replace a reading; drop `.unrecognised` entirely.
    @Test func unrecognisedNeverReplacesAReading() async {
        let reader = ScriptedReader([[Self.root: Self.codexReading(35, observedAt: Self.t0)], [Self.root: .unrecognised]])
        let monitor = Self.startedMonitor(reader)
        await monitor.refreshCodex()
        await monitor.refreshCodex()
        #expect(Self.percents(monitor.codex[Self.root]) == [35.0])

        let fresh = Self.startedMonitor(ScriptedReader([[Self.root: .unrecognised]]))
        await fresh.refreshCodex()
        #expect(fresh.codex[Self.root] == .unrecognised, "paired positive: with nothing to keep, unrecognised is shown")
    }

    // MARK: - R7-8a: single flight

    /// Holds every reader call until opened.
    @MainActor
    final class Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    final class CallCount {
        var calls = 0
    }

    /// **R7-8a.** A refresh requested while the first read is still running
    /// causes no second read: it awaits the running one.
    ///
    /// Production edit that makes this fail (M-R7-8a): remove the single
    /// flight, so each call starts its own read.
    @Test func concurrentRefreshesReadOnce() async {
        let gate = Gate()
        let count = CallCount()
        let result: [String: CodexUsageResult] = [Self.root: Self.codexReading(35, observedAt: Self.t0)]
        let monitor = UsageMonitor(
            codexReader: {
                count.calls += 1
                await gate.wait()
                return result
            },
            installedKinds: { [.codex] },
            pollingPermitted: false,
            wakeCenter: NotificationCenter(),
            activationCenter: NotificationCenter()
        )
        monitor.start()
        let first = Task { await monitor.refreshCodex() }
        let inside = await Self.awaitCondition { count.calls >= 1 }
        #expect(inside, "premise: the first refresh is inside its read")
        let second = Task { await monitor.refreshCodex() }
        // Let the second request reach the monitor while the gate is shut.
        try? await Task.sleep(for: .milliseconds(200))
        gate.open()
        await first.value
        await second.value
        #expect(count.calls == 1)
        #expect(Self.percents(monitor.codex[Self.root]) == [35.0], "the one read's result landed")
    }

    // MARK: - Claude: per config dir (R7-1c) and per window (R7-3a-c)

    /// **R7-1c.** Two config dirs keep separate readings, and the footer
    /// shows one row per dir, labelled by the dir's last path component,
    /// ordered by path.
    ///
    /// Production edit that makes this fail (M-R7-1b): ignore `configDir`,
    /// merging both into one reading.
    @Test func twoConfigDirsKeepSeparateReadings() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 60), receivedAt: Self.t0, configDir: "/cfg/D1")
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 10), receivedAt: Self.t0, configDir: "/cfg/D2")
        #expect(Self.percent(monitor.claude["/cfg/D1"], .fiveHour) == 60.0)
        #expect(Self.percent(monitor.claude["/cfg/D2"], .fiveHour) == 10.0)

        let rows = UsageFormatting.rows(installed: [.claude], claude: monitor.claude, codex: [:], now: Self.t0)
        let texts = rows.map { $0.text }
        #expect(texts == ["Claude (D1) · 5h 60.0% · 0 min ago", "Claude (D2) · 5h 10.0% · 0 min ago"])
    }

    /// **R7-3a**, rewriting slice F's newest-arrival test (F18). Same window
    /// (same `resets_at`): a lower percent never wins, whatever its arrival
    /// time; the kept window's `observedAt` (t0) is the reading's.
    ///
    /// Unattributed posts: order unprovable, so rule 3 (this behaviour)
    /// applies (Usage MCP Tool and Reset Fix, plan section 6).
    ///
    /// Production edit that makes this fail (M-R7-3): newest arrival wins.
    @Test func aLowerReadingForTheSameWindowNeverWins() throws {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 60), receivedAt: Self.t0)
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 20), receivedAt: Self.t0.addingTimeInterval(20))
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 60.0)
        let reading = try #require(Self.claudeReading(monitor.claude[nil]), "a reading")
        #expect(reading.observedAt == Self.t0)
    }

    /// **R7-3b.** A later `resets_at` is a new window and replaces the old,
    /// even at a lower percent. The amendment's example (a post at t0 + 30
    /// with reset R + 18000) fails F12's own bound (with R = t0 + 10000,
    /// R + 18000 - (t0 + 30) = 27970 s > 18300 s), so the second post here is
    /// at t0 + 10030, just after the old window reset: 1790718000 -
    /// 1790700030 = 17970 s, inside 18300.
    ///
    /// Production edit that makes this fail: keep the higher percent
    /// regardless of `resets_at`.
    @Test func aNewWindowReplacesTheOld() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 90, fiveHourReset: 1_790_700_000), receivedAt: Self.t0)
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 5, fiveHourReset: 1_790_718_000), receivedAt: Self.t0.addingTimeInterval(10_030))
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 5.0)
    }

    /// **R7-3c.** Windows merge independently: the 5h window from one post
    /// and the week from another are both kept, and the reading's
    /// `observedAt` is the newest of the kept windows' (t0 + 20). Also the old
    /// F23 Claude half: a later, higher 5h percent replaces the 5h window
    /// only.
    ///
    /// Production edit that makes this fail: replace the whole reading per
    /// post.
    @Test func windowsMergeIndependently() throws {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 42), receivedAt: Self.t0)
        monitor.ingestClaudeStatusLine(Self.body(week: 18.5), receivedAt: Self.t0.addingTimeInterval(20))
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 42.0)
        #expect(Self.percent(monitor.claude[nil], .week) == 18.5)
        let reading = try #require(Self.claudeReading(monitor.claude[nil]), "a reading")
        #expect(reading.observedAt == Self.t0.addingTimeInterval(20))

        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 50), receivedAt: Self.t0.addingTimeInterval(40))
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 50.0)
        #expect(Self.percent(monitor.claude[nil], .week) == 18.5)
    }

    /// Amendment 7 finding 3's third rule: a window with no `resets_at`
    /// falls back to the newer `observedAt` (the later, lower value wins).
    ///
    /// Production edit that makes this fail: compare percents when
    /// `resets_at` is absent.
    @Test func aWindowWithoutAResetFallsBackToTheNewer() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 50, fiveHourReset: nil), receivedAt: Self.t0)
        monitor.ingestClaudeStatusLine(Self.body(fiveHour: 30, fiveHourReset: nil), receivedAt: Self.t0.addingTimeInterval(20))
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 30.0)
    }

    // MARK: - Usage MCP Tool and Reset Fix: attributed posts (rules 0-3)
    //
    // Plan section 1.5. Times are offsets from t0; `source` is the posting
    // spawn token. Week bodies reset at 1_791_200_000 unless stated, which
    // is 510_000 s after t0 and so inside the week's 604_800 + 300 s bound
    // for every offset used here (plan section 7). Five-hour bodies reset at
    // 1_790_700_000 = t0 + 10_000, inside 18_000 + 300 s.

    /// Posts `body` for `configDir` at `t0 + offset` from `source`.
    static func post(_ monitor: UsageMonitor, _ body: Data, at offset: TimeInterval, from source: SpawnToken, configDir: String? = nil) {
        monitor.ingestClaudeStatusLine(body, receivedAt: t0.addingTimeInterval(offset), configDir: configDir, source: source)
    }

    /// **R-A1** (rows A1, A11 equal-reset case; SP-U1; the positive control
    /// for the reported symptom). A posts week 100 at t0 (first post, wins
    /// the empty window). B posts week 100 at t0 + 20 (rule 3: equal reset,
    /// 100 > 100 is false, A's window kept). A posts week 6 at t0 + 600 with
    /// the same `resets_at`, as after `/limit-reset`: rule 0 (same source,
    /// later receipt) accepts the drop. Expect 6.0 with `observedAt`
    /// t0 + 600.
    ///
    /// **Extended by Plan Amendment 1** (row A22; SP-U14, finding 1's
    /// positive control). B then re-posts its unchanged 100 at t0 + 700: its
    /// interval is still (nil, t0 + 20]; rule 0 no (the stored window is
    /// A's); rule 1 no `after`; rule 2 needs the stored `after` t0 >=
    /// t0 + 20 + 10, false; rule 2b: t0 + 20 < the floor t0 + 600 that A's
    /// proven drop set, so 6.0 is kept, `observedAt` still t0 + 600. Without
    /// 2b, rule 3 takes 100 > 6 at the equal reset: 100.0.
    ///
    /// Production edit that makes this fail (M-A0): reinstate `ca525e5`'s
    /// three-way merge alone (gives 100.0); drop rule 0. M-F1, delete rule
    /// 2b (100.0 at the extension, observed at t0 + 700).
    @Test func aManualResetFromTheSameSourceIsAccepted() throws {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100), at: 0, from: a)
        Self.post(monitor, Self.body(week: 100), at: 20, from: b)
        #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "premise: the pre-reset 100 is stored")
        Self.post(monitor, Self.body(week: 6), at: 600, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.0)
        let reading = try #require(Self.claudeReading(monitor.claude[nil]), "a reading")
        #expect(reading.observedAt == Self.t0.addingTimeInterval(600))

        Self.post(monitor, Self.body(week: 100), at: 700, from: b)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.0, "an idle pane's unchanged pre-reset repost cannot undo the reset")
        let afterRepost = try #require(Self.claudeReading(monitor.claude[nil]), "a reading after the repost")
        #expect(afterRepost.observedAt == Self.t0.addingTimeInterval(600))
    }

    /// **R-A2** (rows A2, A3; SP-U1, SP-U2, SP-U6). B posts week 100 at t0
    /// (stored, interval (nil, t0]). A posts 100 at t0 + 5 (first post;
    /// rule 3 keeps B's) and again at t0 + 300 (unchanged; A's last post is
    /// now t0 + 300). A posts 6 at t0 + 400: changed, interval
    /// (t0 + 300, t0 + 400]; rule 1 since 300 >= 0 + 10. Expect 6.0. Then B
    /// re-posts its unchanged 100 at t0 + 460: interval still (nil, t0];
    /// rule 2 since the stored `after` 300 >= 0 + 10. Expect 6.0 kept, with
    /// `observedAt` t0 + 400.
    ///
    /// Production edit that makes this fail: M-A0 (100.0 at the first
    /// check); M-A7, treat every attributed post as changed, so B's repost
    /// gets (t0, t0 + 460] and rule 3 restores 100.0. Plan Amendment 1:
    /// rules 2 and 2b both hold the second assertion (A's proven drop set
    /// the floor t0 + 400, and B's t0 is before it), so M-A1 (delete rule
    /// 2) survives here and dies on R-A11 (k = 10) instead.
    @Test func aResetSeenByAnotherPaneIsAcceptedAndAStaleRepostCannotUndoIt() throws {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100), at: 0, from: b)
        Self.post(monitor, Self.body(week: 100), at: 5, from: a)
        Self.post(monitor, Self.body(week: 100), at: 300, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "premise: the pre-reset 100 is stored")
        Self.post(monitor, Self.body(week: 6), at: 400, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.0, "a changed post proven newer is accepted")
        Self.post(monitor, Self.body(week: 100), at: 460, from: b)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.0, "an idle pane's unchanged repost cannot undo the reset")
        let reading = try #require(Self.claudeReading(monitor.claude[nil]), "a reading")
        #expect(reading.observedAt == Self.t0.addingTimeInterval(400))
    }

    /// **R-A3** (rows A4, A8; SP-U3). A posts five 60 at t0. B, a new
    /// process (first post, `after` unknown), posts five 20 at t0 + 20, then
    /// the same 20 at t0 + 40 (unchanged). Neither proves order, so rule 3
    /// keeps 60.0 after each. Paired positive: B then posts a CHANGED five 15
    /// at t0 + 100, interval (t0 + 40, t0 + 100]; rule 1 since 40 >= 0 + 10,
    /// so 15.0 wins - the setup can produce a proof, and the 60 kept above
    /// is rule 3's doing, not an inert source.
    ///
    /// Production edit that makes this fail: M-A6, rule 3 becomes newest
    /// arrival (20.0 at the first check); M-A0 (60.0 at the paired positive).
    @Test func anUnprovableLowerFigureFromAnotherSourceNeverWins() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(fiveHour: 60), at: 0, from: a)
        Self.post(monitor, Self.body(fiveHour: 20), at: 20, from: b)
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 60.0, "a first post proves nothing")
        Self.post(monitor, Self.body(fiveHour: 20), at: 40, from: b)
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 60.0, "an unchanged repost proves nothing")
        Self.post(monitor, Self.body(fiveHour: 15), at: 100, from: b)
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 15.0, "paired positive: a changed post 60 s later is proven newer")
    }

    /// **R-A4** (rows A5, A6; SP-U4). S1 posts week 100 at t0 (interval
    /// (nil, t0]). S2 posts week 50 at t0 + k (first post; lower; rule 3
    /// keeps 100), then a changed 6 at t0 + 100, interval (t0 + k, t0 + 100].
    /// k = 9: 9 >= 0 + 10 is false, rule 2 has no stored `after`, rule 3
    /// keeps 100.0. k = 10: 10 >= 10, rule 1, 6.0. Plus the constant itself.
    ///
    /// Production edit that makes this fail: M-A2, margin 0 (6.0 at k = 9);
    /// M-A3, margin 20 (100.0 at k = 10); M-A0 (100.0 at k = 10); compare
    /// with `>` instead of `>=` (100.0 at k = 10).
    @Test func theProvenOrderMarginIsTenSeconds() {
        #expect(UsageMonitor.claudeProvenOrderMargin == 10)
        for (k, expected) in [(9.0, 100.0), (10.0, 6.0)] {
            let monitor = Self.makeMonitor(ScriptedReader([]))
            let s1 = SpawnToken.mint()
            let s2 = SpawnToken.mint()
            Self.post(monitor, Self.body(week: 100), at: 0, from: s1)
            Self.post(monitor, Self.body(week: 50), at: k, from: s2)
            #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "premise (k = \(k)): the first post's 100 is stored")
            Self.post(monitor, Self.body(week: 6), at: 100, from: s2)
            #expect(Self.percent(monitor.claude[nil], .week) == expected, "k = \(k)")
        }
    }

    /// **R-A5** (row A9; SP-U5). S1 posts week 100 at t0 and S2 week 50 at
    /// t0 + 20 (loses), both under the default key. N filler sources each
    /// post week 1 at t0 + 30 + i under `"/cfg/filler"`. S2 then posts a
    /// changed 6 at t0 + 500. The table holds 2 + N sources and evicts the
    /// oldest `lastPostAt` while it holds more than 64.
    /// N = 63: one eviction (S1, t0); S2 is remembered, so its post is
    /// (t0 + 20, t0 + 500], and 20 >= 0 + 10 proves it: 6.0.
    /// N = 64: two evictions (S1, then S2 at t0 + 20); S2's post is a first
    /// post, unprovable; rule 3 keeps 100.0 (eviction only ever removes a
    /// proof, never makes one). Plus the constant itself.
    ///
    /// Production edit that makes this fail: M-A4, limit 65 (6.0 at
    /// N = 64); M-A5, evict the newest (6.0 at N = 64); M-A0 (100.0 at
    /// N = 63); key the source table per config dir (fillers never evict S2,
    /// 6.0 at N = 64).
    @Test func theSourceTableHoldsSixtyFourSources() {
        #expect(UsageMonitor.claudeSourceLimit == 64)
        for (fillers, expected) in [(63, 6.0), (64, 100.0)] {
            let monitor = Self.makeMonitor(ScriptedReader([]))
            let s1 = SpawnToken.mint()
            let s2 = SpawnToken.mint()
            Self.post(monitor, Self.body(week: 100), at: 0, from: s1)
            Self.post(monitor, Self.body(week: 50), at: 20, from: s2)
            for index in 0..<fillers {
                Self.post(monitor, Self.body(week: 1), at: 30 + Double(index), from: SpawnToken.mint(), configDir: "/cfg/filler")
            }
            #expect(Self.percent(monitor.claude["/cfg/filler"], .week) == 1.0, "premise (N = \(fillers)): the fillers posted")
            #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "premise (N = \(fillers)): the default key holds S1's 100")
            Self.post(monitor, Self.body(week: 6), at: 500, from: s2)
            #expect(Self.percent(monitor.claude[nil], .week) == expected, "N = \(fillers)")
        }
    }

    /// **R-A6** (row A7). Shape 1: B posts five 70 and week 100 at t0; A
    /// posts the same at t0 + 5 and t0 + 300; A posts five 65 and week 6 at
    /// t0 + 400, interval (t0 + 300, t0 + 400], rule 1 for both windows:
    /// five 65.0, week 6.0. Shape 2 (only the week changed): B posts five 75
    /// and week 100 at t0; A posts five 70 and week 100 at t0 + 5 and
    /// t0 + 300; A posts five 70 (unchanged from A's last) and week 6 at
    /// t0 + 400. The proof is a property of the whole post, so five 70.0
    /// replaces B's 75 although that window did not change.
    ///
    /// Production edit that makes this fail: M-A8, prove only the changed
    /// kinds (shape 2's five stays 75.0); M-A0 (shape 1's five stays 70.0).
    @Test func aProvenPostCarriesEveryWindow() {
        let first = Self.makeMonitor(ScriptedReader([]))
        let a1 = SpawnToken.mint()
        let b1 = SpawnToken.mint()
        Self.post(first, Self.body(fiveHour: 70, week: 100), at: 0, from: b1)
        Self.post(first, Self.body(fiveHour: 70, week: 100), at: 5, from: a1)
        Self.post(first, Self.body(fiveHour: 70, week: 100), at: 300, from: a1)
        Self.post(first, Self.body(fiveHour: 65, week: 6), at: 400, from: a1)
        #expect(Self.percent(first.claude[nil], .fiveHour) == 65.0)
        #expect(Self.percent(first.claude[nil], .week) == 6.0)

        let second = Self.makeMonitor(ScriptedReader([]))
        let a2 = SpawnToken.mint()
        let b2 = SpawnToken.mint()
        Self.post(second, Self.body(fiveHour: 75, week: 100), at: 0, from: b2)
        Self.post(second, Self.body(fiveHour: 70, week: 100), at: 5, from: a2)
        Self.post(second, Self.body(fiveHour: 70, week: 100), at: 300, from: a2)
        #expect(Self.percent(second.claude[nil], .fiveHour) == 75.0, "premise: B's higher five is stored")
        Self.post(second, Self.body(fiveHour: 70, week: 6), at: 400, from: a2)
        #expect(Self.percent(second.claude[nil], .week) == 6.0, "premise: the post is proven (its changed window won)")
        #expect(Self.percent(second.claude[nil], .fiveHour) == 70.0, "the unchanged window takes the proven post too")
    }

    /// **R-A8** (row A11, earlier-reset case). B posts week 100 resetting at
    /// 1_791_200_000 at t0; A the same at t0 + 5 and t0 + 300; A posts week
    /// 6 resetting at 1_791_190_000 (10_000 s earlier, same day) at
    /// t0 + 400. Parser bound: 1_791_190_000 - 1_790_690_400 = 499_600
    /// <= 605_100. Rule 1 (300 >= 0 + 10): 6.0 with the earlier reset.
    ///
    /// Production edit that makes this fail: M-A0 (an earlier `resets_at`
    /// loses under rule 3 alone: 100.0 and the old reset); let rule 3 run
    /// before rule 1.
    @Test func anEarlierResetFromAProvenPostWins() throws {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100), at: 0, from: b)
        Self.post(monitor, Self.body(week: 100), at: 5, from: a)
        Self.post(monitor, Self.body(week: 100), at: 300, from: a)
        Self.post(monitor, Self.body(week: 6, weekReset: 1_791_190_000), at: 400, from: a)
        let reading = try #require(Self.claudeReading(monitor.claude[nil]), "a reading")
        let week = try #require(reading.windows.first { $0.kind == .week }, "a week window")
        #expect(week.usedPercent == 6.0)
        #expect(week.resetsAt == Date(timeIntervalSince1970: 1_791_190_000))
    }

    /// **R-A9** (row A12, the absent-then-reappearing case). A posts five 90
    /// and week 10 at t0; A posts week 10 only at t0 + 50 (unchanged). B
    /// posts five 95 at t0 + 100 (first post; rule 3, higher: B's five,
    /// interval (nil, t0 + 100]). A posts week 10 at t0 + 300 (unchanged; A's
    /// last post t0 + 300). A posts five 3 and week 10 at t0 + 400: the five
    /// window was absent from A's last post, so the post is changed,
    /// (t0 + 300, t0 + 400]; rule 1 since 300 >= 100 + 10: five 3.0.
    ///
    /// Production edit that makes this fail: compare only the kinds present
    /// in both posts (the week is equal, the post counts as unchanged, rule
    /// 3 keeps 95.0); M-A0 (95.0).
    @Test func aFiveHourWindowReappearingCountsAsAChange() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(fiveHour: 90, week: 10), at: 0, from: a)
        Self.post(monitor, Self.body(week: 10), at: 50, from: a)
        Self.post(monitor, Self.body(fiveHour: 95), at: 100, from: b)
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 95.0, "premise: B's higher five is stored")
        Self.post(monitor, Self.body(week: 10), at: 300, from: a)
        Self.post(monitor, Self.body(fiveHour: 3, week: 10), at: 400, from: a)
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 3.0)
    }

    /// **R-A10** (row A13). B posts week 30 at t0 (interval (nil, t0]). A
    /// posts five 40 and week 10 at t0 + 100 (first post, (nil, t0 + 100];
    /// its lower week loses under rule 3). A posts week 10 only at t0 + 300:
    /// the five window was dropped (its reset passed, Claude filters it) and
    /// the week is equal, so the post is unchanged and stays
    /// (nil, t0 + 100]; rule 3 keeps 30.0. Paired positive: A then posts a
    /// CHANGED week 9 at t0 + 500, (t0 + 300, t0 + 500], proven by rule 1
    /// (300 >= 0 + 10): 9.0, so A's posts are attributed and able to prove.
    ///
    /// Production edit that makes this fail: count a dropped window as a
    /// change (A's t0 + 300 post becomes (t0 + 100, t0 + 300], rule 1 proves
    /// 100 >= 0 + 10, and the week reads 10.0); M-A0 (30.0 at the paired
    /// positive).
    @Test func aWindowDroppedByItsSourceIsNotAChange() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 30), at: 0, from: b)
        Self.post(monitor, Self.body(fiveHour: 40, week: 10), at: 100, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 30.0, "premise: B's 30 is stored")
        Self.post(monitor, Self.body(week: 10), at: 300, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 30.0, "a dropped window is not a change")
        Self.post(monitor, Self.body(week: 9), at: 500, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 9.0, "paired positive: a changed post is proven newer")
    }

    // MARK: - Plan Amendment 1: the reset floor (rule 2b), the source key, observedAt
    //
    // Section 8's derivations. Intervals are (after, atOrBefore]; F is the
    // floor a proven drop sets. R0 = 1_791_200_000 is the default week
    // reset; R1 = 1_791_190_000 (R1 - (t0 + 600) = 499_400 <= 605_100).

    /// **R-A11** (row A32; SP-U4's rule-2 half, SP-U14c; finding 5). Five-
    /// hour bodies with no `resets_at`, so rule 3 falls back to the later
    /// receipt and rule 1's margin cannot couple in. B 50 at t0 (empty slot,
    /// (nil, t0]). A 40 at t0 + k (first post, (nil, t0 + k]; no proof;
    /// rule 3 takes the later receipt, so no floor). A 45 at t0 + 100
    /// (changed, (t0 + k, t0 + 100]; rule 0; a rise, so no floor). B's
    /// unchanged 50 at t0 + 200 ((nil, t0]): rule 0 no, rule 1 no `after`,
    /// rule 2 asks t0 + k >= t0 + 10. k = 9: false, no floor, rule 3's later
    /// receipt takes 50.0. k = 10: true, 45.0 kept.
    ///
    /// Green by design before implementation: the rule already exists, and
    /// this test exists to kill margin mutants (amendment section 11).
    ///
    /// Production edit that makes this fail: M-A12, rule 2 alone uses margin
    /// 0 (45.0 at k = 9); M-A13, rule 2 alone uses 20 (50.0 at k = 10);
    /// M-A1, delete rule 2 (50.0 at k = 10); M-F4, set the floor on every
    /// rule-0/1 win (A's rise sets F = t0 + 100, B's t0 is before it: 45.0
    /// at k = 9).
    @Test func theRuleTwoMarginIsTenSeconds() {
        for (k, expected) in [(9.0, 50.0), (10.0, 45.0)] {
            let monitor = Self.makeMonitor(ScriptedReader([]))
            let a = SpawnToken.mint()
            let b = SpawnToken.mint()
            Self.post(monitor, Self.body(fiveHour: 50, fiveHourReset: nil), at: 0, from: b)
            #expect(Self.percent(monitor.claude[nil], .fiveHour) == 50.0, "premise (k = \(k)): B's 50 fills the empty slot")
            Self.post(monitor, Self.body(fiveHour: 40, fiveHourReset: nil), at: k, from: a)
            #expect(Self.percent(monitor.claude[nil], .fiveHour) == 40.0, "premise (k = \(k)): rule 3's no-reset fallback takes A's later 40")
            Self.post(monitor, Self.body(fiveHour: 45, fiveHourReset: nil), at: 100, from: a)
            #expect(Self.percent(monitor.claude[nil], .fiveHour) == 45.0, "premise (k = \(k)): rule 0 takes A's own rise")
            Self.post(monitor, Self.body(fiveHour: 50, fiveHourReset: nil), at: 200, from: b)
            #expect(Self.percent(monitor.claude[nil], .fiveHour) == expected, "k = \(k)")
        }
    }

    /// **R-A12** (rows A24, A30, A31; SP-U14a, SP-U14d). Shape 1: A 100 at
    /// t0, B 100 at t0 + 20 (rule 3 keeps A's), A 6 at t0 + 600 (rule 0,
    /// drop: F = t0 + 600). A 6.5 at t0 + 650 ((t0 + 600, t0 + 650]; rule 0;
    /// a rise, inherits F): 6.5. C 7 at t0 + 660 (first, (nil, t0 + 660];
    /// rule 2: stored `after` t0 + 600 >= t0 + 670 false; 2b: t0 + 660 <
    /// t0 + 600 false; rule 3: 7 > 6.5, wins, inherits F): 7.0. B's
    /// unchanged 100 at t0 + 700 ((nil, t0 + 20]; rule 2: C's `after` is
    /// nil; 2b: t0 + 20 < t0 + 600): 7.0 kept. Shape 2 (the tie): A 100 at
    /// t0, B 100 at t0 + 20, A 6 at t0 + 600, C 7 also at t0 + 600 ((nil,
    /// t0 + 600]; rule 2: t0 >= t0 + 610 false; 2b: t0 + 600 < t0 + 600
    /// false; rule 3: 7 > 6): 7.0.
    ///
    /// Production edit that makes this fail: M-F2, a non-drop winner gets
    /// `resetFloor: nil` (100.0 at shape 1's last check); M-F5, compare
    /// with `<=` (6.0 in shape 2); M-F1, delete rule 2b (100.0 at shape 1's
    /// last check); 2b with the comparison reversed, rejecting posts first
    /// received after the floor (6.5 in place of 7.0).
    @Test func theResetFloorIsInheritedAndStrict() {
        let first = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        let c = SpawnToken.mint()
        Self.post(first, Self.body(week: 100), at: 0, from: a)
        Self.post(first, Self.body(week: 100), at: 20, from: b)
        Self.post(first, Self.body(week: 6), at: 600, from: a)
        #expect(Self.percent(first.claude[nil], .week) == 6.0, "premise: rule 0 accepted A's drop")
        Self.post(first, Self.body(week: 6.5), at: 650, from: a)
        #expect(Self.percent(first.claude[nil], .week) == 6.5, "a proven rise after the floor is accepted")
        Self.post(first, Self.body(week: 7), at: 660, from: c)
        #expect(Self.percent(first.claude[nil], .week) == 7.0, "a higher figure first received after the floor is accepted")
        Self.post(first, Self.body(week: 100), at: 700, from: b)
        #expect(Self.percent(first.claude[nil], .week) == 7.0, "the floor survives both later winners")

        let tie = Self.makeMonitor(ScriptedReader([]))
        let a2 = SpawnToken.mint()
        let b2 = SpawnToken.mint()
        let c2 = SpawnToken.mint()
        Self.post(tie, Self.body(week: 100), at: 0, from: a2)
        Self.post(tie, Self.body(week: 100), at: 20, from: b2)
        Self.post(tie, Self.body(week: 6), at: 600, from: a2)
        #expect(Self.percent(tie.claude[nil], .week) == 6.0, "premise (tie): rule 0 accepted A's drop")
        Self.post(tie, Self.body(week: 7), at: 600, from: c2)
        #expect(Self.percent(tie.claude[nil], .week) == 7.0, "a snapshot first received at the floor itself is not rejected")
    }

    /// **R-A13** (row A23; SP-U14b). A 100 R0 at t0; B 100 R0 at t0 + 20
    /// (rule 3, equal reset, A's kept); A 6 R1 at t0 + 600 (rule 0, a drop to
    /// an earlier reset: F = t0 + 600); B's unchanged 100 R0 at t0 + 700
    /// ((nil, t0 + 20]; rule 2 false as in R-A1; 2b: t0 + 20 < t0 + 600):
    /// 6.0 with reset R1. Without 2b, rule 3's "later reset wins" (R0 > R1)
    /// gives 100.0 with R0.
    ///
    /// Production edit that makes this fail: M-F3, apply rule 2b only when
    /// the resets are equal; M-F1; run rule 3's reset comparison before 2b.
    @Test func theResetFloorHoldsAgainstALaterReset() throws {
        let r1: Double = 1_791_190_000
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100), at: 0, from: a)
        Self.post(monitor, Self.body(week: 100), at: 20, from: b)
        Self.post(monitor, Self.body(week: 6, weekReset: r1), at: 600, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.0, "premise: rule 0 accepted A's drop to the earlier reset")
        Self.post(monitor, Self.body(week: 100), at: 700, from: b)
        let reading = try #require(Self.claudeReading(monitor.claude[nil]), "a reading")
        let week = try #require(reading.windows.first { $0.kind == .week }, "a week window")
        #expect(week.usedPercent == 6.0)
        #expect(week.resetsAt == Date(timeIntervalSince1970: 1_791_190_000))
    }

    /// **R-A13b** (finding 18; the floor advances to the LATER proven drop).
    /// A 100 at t0 (first, wins the empty window). A 50 at t0 + 600 (rule 0,
    /// drop: F1 = t0 + 600). B 50 at t0 + 700 (B's first receipt, interval
    /// (nil, t0 + 700]; rule 2: stored `after` t0 >= t0 + 710 false; 2b:
    /// t0 + 700 < F1 false; rule 3: equal reset, 50 > 50 false, A's kept;
    /// premise: still 50, `observedAt` t0 + 600). A 40 at t0 + 800 (rule 0,
    /// drop: F2 = max(F1, t0 + 800) = t0 + 800; with `min` it stays F1 =
    /// t0 + 600; premise: 40, `observedAt` t0 + 800). B re-posts its
    /// unchanged 50 at t0 + 900 (interval still (nil, t0 + 700]; rule 0 no,
    /// the stored window is A's; rule 1 no `after`; rule 2: stored `after`
    /// t0 + 600 >= t0 + 710 false, so rule 2 alone does not reject it; 2b:
    /// t0 + 700 < F2 = t0 + 800 true, rejected): 40.0 kept. With the floor
    /// stuck at F1, 2b: t0 + 700 < t0 + 600 false, rule 3: 50 > 40 wins: 50.0.
    ///
    /// Production edit that makes this fail: M-X7, `max` replaced by `min` in
    /// the floor advance (`floor = min(stored.resetFloor ?? atOrBefore,
    /// atOrBefore)`): the last check reads 50.0.
    @Test func theResetFloorAdvancesToTheLaterDrop() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100), at: 0, from: a)
        Self.post(monitor, Self.body(week: 50), at: 600, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 50.0, "premise: A's first proven drop is accepted")
        Self.post(monitor, Self.body(week: 50), at: 700, from: b)
        #expect(Self.percent(monitor.claude[nil], .week) == 50.0, "premise: B's equal figure does not win")
        #expect(Self.claudeReading(monitor.claude[nil])?.observedAt == Self.t0.addingTimeInterval(600), "premise: the stored window is still A's, observed t0 + 600")
        Self.post(monitor, Self.body(week: 40), at: 800, from: a)
        #expect(Self.percent(monitor.claude[nil], .week) == 40.0, "premise: A's second proven drop is accepted")
        #expect(Self.claudeReading(monitor.claude[nil])?.observedAt == Self.t0.addingTimeInterval(800), "premise: the second drop is observed at t0 + 800")
        Self.post(monitor, Self.body(week: 50), at: 900, from: b)
        #expect(Self.percent(monitor.claude[nil], .week) == 40.0, "B's stale 50, first received before the later floor, stays out")
    }

    /// **R-A13c** (blind mutation A12; a rule-1 drop sets the floor). A 100
    /// at t0 (first, wins the empty window). B 100 at t0 + 20 (B's first,
    /// (nil, t0 + 20]; rule 3: equal reset, 100 > 100 false, A's kept). C 100
    /// at t0 + 100 (C's first, (nil, t0 + 100]; rule 3 keeps A's; premise:
    /// still 100). B 60 at t0 + 600 (changed for B: `after` t0 + 20, interval
    /// (t0 + 20, t0 + 600]; rule 0 no, the stored window is A's; rule 1:
    /// t0 + 20 >= stored `atOrBefore` t0 + 10 true, a proven drop, so the
    /// floor is max(t0 + 600, t0 + 600) = t0 + 600; premise: 60, `observedAt`
    /// t0 + 600). C re-posts its unchanged 100 at t0 + 700 (interval still
    /// (nil, t0 + 100]; rule 0 no; rule 1 no `after`; rule 2: stored `after`
    /// t0 + 20 >= t0 + 110 false, so rule 2 alone does not reject it; 2b:
    /// t0 + 100 < t0 + 600 true, rejected): 60.0 kept. Without the rule-1
    /// floor, 2b is skipped and rule 3 takes 100 > 60 at the equal reset:
    /// 100.0.
    ///
    /// Production edit that makes this fail: A12, rule 1's win no longer
    /// sets `proven`, so a rule-1 drop sets no reset floor (the last check
    /// reads 100.0).
    @Test func aRuleOneDropSetsTheResetFloor() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let b = SpawnToken.mint()
        let c = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100), at: 0, from: a)
        Self.post(monitor, Self.body(week: 100), at: 20, from: b)
        Self.post(monitor, Self.body(week: 100), at: 100, from: c)
        #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "premise: A's 100 is kept against B and C")
        Self.post(monitor, Self.body(week: 60), at: 600, from: b)
        #expect(Self.percent(monitor.claude[nil], .week) == 60.0, "premise: B's provably newer drop wins by rule 1")
        #expect(Self.claudeReading(monitor.claude[nil])?.observedAt == Self.t0.addingTimeInterval(600), "premise: the stored window is B's, observed t0 + 600")
        Self.post(monitor, Self.body(week: 100), at: 700, from: c)
        #expect(Self.percent(monitor.claude[nil], .week) == 60.0, "C's stale 100, first received before the rule-1 floor, stays out")
    }

    /// **R-A15** (rows A43, A46; SP-U17; finding 4). One spawn token T, two
    /// processes told apart by the payload's `session_id`. T/"s-main" 100 at
    /// t0 ((nil, t0]). T/"s-sub" 100 at t0 + 20 (first for its key,
    /// (nil, t0 + 20]; rule 3 keeps). T/"s-main" 6 at t0 + 600 (changed,
    /// (t0, t0 + 600]; rule 0; F = t0 + 600). T/"s-sub" 100 at t0 + 615
    /// (unchanged for its key, (nil, t0 + 20]; rule 0 no, another key; 2b
    /// keeps): 6.0. Keyed by token alone, the last post is the 6, so the
    /// 100 is a changed post (t0 + 600, t0 + 615] from the same source and
    /// rule 0 takes it: 100.0.
    ///
    /// Production edit that makes this fail: M-S1, key the source table by
    /// token only; ignore the parsed `session_id` (stub S7's sentinel would
    /// give every post one id: the same 100.0).
    @Test func twoProcessesUnderOneTokenAreTwoSources() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let token = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100, sessionID: "s-main"), at: 0, from: token)
        Self.post(monitor, Self.body(week: 100, sessionID: "s-sub"), at: 20, from: token)
        #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "premise: the pre-reset 100 is stored")
        Self.post(monitor, Self.body(week: 6, sessionID: "s-main"), at: 600, from: token)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.0, "premise: the main process's own drop is accepted")
        Self.post(monitor, Self.body(week: 100, sessionID: "s-sub"), at: 615, from: token)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.0, "a second process's stale snapshot under the same token cannot undo the reset")
    }

    /// **R-A16** (rows A33, A34; SP-U15; finding 2). One source A posts five
    /// 40 (reset t0 + 10_000) and week 30 at t0: `observedAt` t0. A posts the
    /// same at t0 + 5000: unchanged, (nil, t0]; rule 0 wins, but the
    /// snapshot was first received at t0, so `observedAt` stays t0 and the
    /// footer row is stale at now t0 + 5000 (5000 > 3600). Paired positive:
    /// a changed five 41 at t0 + 5100, (t0 + 5000, t0 + 5100], is fresh:
    /// `observedAt` t0 + 5100, not stale at now t0 + 5100 (and the five
    /// reset is 4_900 s ahead, inside 18_300).
    ///
    /// Production edit that makes this fail: M-O1, `observedAt` back to the
    /// newest `receivedAt` (t0 + 5000, not stale at the first half).
    @Test func anIdenticalRepostDoesNotFreshenTheReading() throws {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        Self.post(monitor, Self.body(fiveHour: 40, week: 30), at: 0, from: a)
        let first = try #require(Self.claudeReading(monitor.claude[nil]), "a reading")
        #expect(first.observedAt == Self.t0, "premise: a first post is observed at its receipt")

        Self.post(monitor, Self.body(fiveHour: 40, week: 30), at: 5000, from: a)
        let repost = try #require(Self.claudeReading(monitor.claude[nil]), "a reading after the repost")
        #expect(repost.observedAt == Self.t0)
        let staleRow = try #require(UsageFormatting.rows(installed: [.claude], claude: monitor.claude, codex: [:], now: Self.t0.addingTimeInterval(5000)).first, "a footer row")
        #expect(staleRow.isStale, "an unchanged figure ages")

        Self.post(monitor, Self.body(fiveHour: 41, week: 30), at: 5100, from: a)
        let changed = try #require(Self.claudeReading(monitor.claude[nil]), "a reading after the changed post")
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 41.0, "premise: the changed post won")
        #expect(changed.observedAt == Self.t0.addingTimeInterval(5100), "paired positive: a changed post is fresh")
        let freshRow = try #require(UsageFormatting.rows(installed: [.claude], claude: monitor.claude, codex: [:], now: Self.t0.addingTimeInterval(5100)).first, "a footer row")
        #expect(!freshRow.isStale, "paired positive: a changed figure is not stale")
    }

    /// **R-A17** (row A45; SP-U17). One token T. T/"s1" posts week 100 at t0
    /// and the same at t0 + 300 (unchanged, (nil, t0]; the token's last post
    /// is now t0 + 300). T/"s2" posts week 6 at t0 + 600: the first post for
    /// its key, (nil, t0 + 600]; rule 0 no; no proof; rule 3 keeps 100.0
    /// (residual A45 pinned). T/"s2" posts a changed 6.25 at t0 + 900,
    /// (t0 + 600, t0 + 900]; rule 1 since t0 + 600 >= t0 + 10: 6.25.
    ///
    /// Two deliberate deviations from amendment section 8, reported to the
    /// coordinator: the t0 + 300 repost (without it, M-S2's inherited
    /// `after` is t0, rule 1 needs t0 >= t0 + 10, and M-S2 survives the
    /// first check), and 6.25 for 6.1 (exact in binary, so the comparison
    /// cannot depend on how `JSONSerialization` rounds a decimal).
    ///
    /// Production edit that makes this fail: M-S2, a new (token, id) key
    /// takes the token's last post as `after` ((t0 + 300, t0 + 600], rule 1
    /// proves it: 6.0 at the first check); M-S1, key by token only (rule 0,
    /// 6.0 at the first check); drop rule 1 for a key's second post (100.0
    /// at the second check).
    @Test func aNewSessionIDCostsOneProofOnly() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        let token = SpawnToken.mint()
        Self.post(monitor, Self.body(week: 100, sessionID: "s1"), at: 0, from: token)
        Self.post(monitor, Self.body(week: 100, sessionID: "s1"), at: 300, from: token)
        #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "premise: s1's 100 is stored")
        Self.post(monitor, Self.body(week: 6, sessionID: "s2"), at: 600, from: token)
        #expect(Self.percent(monitor.claude[nil], .week) == 100.0, "a new session id's first post proves nothing")
        Self.post(monitor, Self.body(week: 6.25, sessionID: "s2"), at: 900, from: token)
        #expect(Self.percent(monitor.claude[nil], .week) == 6.25, "its next changed post is proven newer")
    }

    /// **R-A18** (rows A51, A52; SP-U18; Plan Amendment 2, finding 15). A
    /// new (token, session id) key that repeats a same-token sibling's
    /// current snapshot inherits that snapshot's first receipt, so a
    /// `/clear` cannot make an idle pane's stale figure look fresh.
    /// Shape 1: A (no session id) posts week 100 at t0; T/"s1" posts week
    /// 100 at t0 + 20 (rule 3 keeps A's); A posts week 6 at t0 + 600 (rule 0,
    /// drop: F = t0 + 600); T/"s2" posts week 100 at t0 + 700, unchanged
    /// from s1's last post, so it inherits (nil, t0 + 20]: rule 2 no (t0 <
    /// t0 + 30), rule 2b keeps (t0 + 20 < t0 + 600): 6.0, `observedAt`
    /// t0 + 600. Without inheritance its interval is (nil, t0 + 700] and
    /// rule 3 takes 100 > 6: 100.0. Shape 2: as shape 1, but s1 posts five
    /// 40 (reset t0 + 10_000) and week 100 at t0 + 20, and s2 posts week 100
    /// only at t0 + 700; a window the sibling had and this post lacks is not
    /// a change (line 254's predicate), so it still inherits: week 6.0.
    ///
    /// Production edit that makes this fail: M-I1, delete the inheritance
    /// (100.0 in both shapes); M-I2, compare the sibling's windows by exact
    /// dictionary equality (the missing five window counts as a change:
    /// 100.0 in shape 2); inherit from any token rather than the same one
    /// (passes here; Q1, not a guarded edit).
    @Test func aNewSessionIDCannotDateAStaleSnapshotFresh() throws {
        let first = Self.makeMonitor(ScriptedReader([]))
        let a = SpawnToken.mint()
        let t = SpawnToken.mint()
        Self.post(first, Self.body(week: 100), at: 0, from: a)
        Self.post(first, Self.body(week: 100, sessionID: "s1"), at: 20, from: t)
        #expect(Self.percent(first.claude[nil], .week) == 100.0, "premise: the pre-reset 100 is stored")
        Self.post(first, Self.body(week: 6), at: 600, from: a)
        #expect(Self.percent(first.claude[nil], .week) == 6.0, "premise: rule 0 accepted A's drop")
        Self.post(first, Self.body(week: 100, sessionID: "s2"), at: 700, from: t)
        #expect(Self.percent(first.claude[nil], .week) == 6.0, "a new session id repeating a stale snapshot cannot undo the reset")
        let reading = try #require(Self.claudeReading(first.claude[nil]), "a reading")
        #expect(reading.observedAt == Self.t0.addingTimeInterval(600))

        let second = Self.makeMonitor(ScriptedReader([]))
        let a2 = SpawnToken.mint()
        let t2 = SpawnToken.mint()
        Self.post(second, Self.body(week: 100), at: 0, from: a2)
        Self.post(second, Self.body(fiveHour: 40, week: 100, sessionID: "s1"), at: 20, from: t2)
        #expect(Self.percent(second.claude[nil], .week) == 100.0, "premise (shape 2): the pre-reset 100 is stored")
        #expect(Self.percent(second.claude[nil], .fiveHour) == 40.0, "premise (shape 2): s1's five window is stored")
        Self.post(second, Self.body(week: 6), at: 600, from: a2)
        #expect(Self.percent(second.claude[nil], .week) == 6.0, "premise (shape 2): rule 0 accepted A's drop")
        Self.post(second, Self.body(week: 100, sessionID: "s2"), at: 700, from: t2)
        #expect(Self.percent(second.claude[nil], .week) == 6.0, "a window the sibling had and this post lacks is not a change")
    }

    /// Rows F14/F15 at the monitor: a junk body and a body without limits
    /// leave the reading as it was. Paired positive: the pinned body reads.
    ///
    /// Production edit that makes this fail: clear or zero the reading when a
    /// body does not parse.
    @Test func anUnusableClaudeBodyLeavesTheReadingUnchanged() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        monitor.ingestClaudeStatusLine(Data(UsageParsersTests.pinnedClaudeBody.utf8), receivedAt: Self.t0)
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 42.0, "paired positive: the pinned body reads")
        monitor.ingestClaudeStatusLine(Data((UsageParsersTests.pinnedClaudeBody + "junk").utf8), receivedAt: Self.t0.addingTimeInterval(20))
        monitor.ingestClaudeStatusLine(Data(#"{"model":{"id":"m"}}"#.utf8), receivedAt: Self.t0.addingTimeInterval(40))
        #expect(Self.percent(monitor.claude[nil], .fiveHour) == 42.0)
        #expect(Self.percent(monitor.claude[nil], .week) == 18.5)
    }

    /// Row F19's monitor half: a yield marks its own key yielding.
    ///
    /// Production edit that makes this fail: make `noteClaudeYielded` a
    /// no-op.
    @Test func aYieldMakesClaudeYielding() {
        let monitor = Self.makeMonitor(ScriptedReader([]))
        #expect(monitor.claude[nil] == nil, "premise: a fresh monitor has no state")
        monitor.noteClaudeYielded(configDir: nil)
        #expect(monitor.claude[nil] == .yielding)
    }

    /// **R6-7b.** The newest event wins between a reading and a yield, per
    /// key.
    ///
    /// Production edit that makes this fail (M-R6-7b): let a yield never
    /// replace a reading, or a reading never replace a yield.
    @Test func theNewestOfReadingAndYieldWins() {
        let body = Data(UsageParsersTests.pinnedClaudeBody.utf8)

        let readingFirst = Self.makeMonitor(ScriptedReader([]))
        readingFirst.ingestClaudeStatusLine(body, receivedAt: Self.t0)
        #expect(Self.percent(readingFirst.claude[nil], .fiveHour) == 42.0, "premise: the reading landed")
        readingFirst.noteClaudeYielded(configDir: nil)
        #expect(readingFirst.claude[nil] == .yielding)

        let yieldFirst = Self.makeMonitor(ScriptedReader([]))
        yieldFirst.noteClaudeYielded(configDir: nil)
        #expect(yieldFirst.claude[nil] == .yielding, "premise: the yield landed")
        yieldFirst.ingestClaudeStatusLine(body, receivedAt: Self.t0)
        #expect(Self.percent(yieldFirst.claude[nil], .fiveHour) == 42.0)
    }

    // MARK: - SP-F6 / F24: one poller

    /// Property SP-F6, the idempotence half, and row F24: `start()` twice
    /// launches one poll loop.
    ///
    /// Production edit that makes this fail: launch a loop per `start()`.
    @Test func onePollerRegardlessOfWindows() async {
        let reader = ScriptedReader([[:]])
        let monitor = Self.makeMonitor(reader, pollingPermitted: true)
        defer { monitor.stop() }
        monitor.start()
        monitor.start()
        #expect(monitor.pollLoopStartCount == 1)
    }

    // MARK: - F22: wake and activation

    /// Scripted results for the wake/activation tests: the first read (the
    /// poll loop's own, at `start()`) returns a 35 % reading, every later one
    /// a newer 40 % reading, so "the first refresh has COMPLETED" and "a
    /// later refresh landed" are both observable in `codex`.
    static func pollThenNotificationScript() -> ScriptedReader {
        ScriptedReader([
            [root: codexReading(35, observedAt: t0)],
            [root: codexReading(40, observedAt: t0.addingTimeInterval(60))],
        ])
    }

    /// Row F22: the poll loop reads once on start, and a wake notification
    /// on the injected centre triggers another read.
    ///
    /// **Waits for the first refresh to COMPLETE, not merely to start**
    /// (`codex` holds its 35 % reading), before posting the wake. Refreshes
    /// are single-flight (Amendment 7 finding 8): `refreshCodex` clears its
    /// in-flight task only when the read's result resumes on the main actor,
    /// immediately before merging it, so a wake posted while the first read
    /// is still in flight joins that read and never makes a second. Waiting
    /// on `reader.calls >= 1` alone raced that window and flaked under load.
    /// Seeing the merged reading proves the in-flight task was cleared.
    ///
    /// Production edit that makes this fail: observe no wake, or observe it
    /// on another centre.
    @Test func wakeTriggersARefresh() async {
        let reader = Self.pollThenNotificationScript()
        let wake = NotificationCenter()
        let monitor = Self.makeMonitor(reader, installed: [.codex], pollingPermitted: true, wakeCenter: wake)
        defer { monitor.stop() }
        monitor.start()
        let firstCompleted = await Self.awaitCondition(timeout: .seconds(10)) { Self.percents(monitor.codex[Self.root]) == [35.0] }
        #expect(firstCompleted, "the poll loop's first refresh completes")
        let beforeWake = reader.calls
        wake.post(name: NSWorkspace.didWakeNotification, object: nil)
        let refreshed = await Self.awaitCondition(timeout: .seconds(10)) { reader.calls > beforeWake && Self.percents(monitor.codex[Self.root]) == [40.0] }
        #expect(refreshed, "a wake refreshes Codex")
    }

    /// Section 2 decision 6: app activation also refreshes.
    ///
    /// Production edit that makes this fail: observe only the wake.
    ///
    /// Waits for the first refresh to complete before posting, for the
    /// single-flight reason `wakeTriggersARefresh` gives.
    @Test func activationTriggersARefresh() async {
        let reader = Self.pollThenNotificationScript()
        let activation = NotificationCenter()
        let monitor = Self.makeMonitor(reader, installed: [.codex], pollingPermitted: true, activationCenter: activation)
        defer { monitor.stop() }
        monitor.start()
        let firstCompleted = await Self.awaitCondition(timeout: .seconds(10)) { Self.percents(monitor.codex[Self.root]) == [35.0] }
        #expect(firstCompleted, "the poll loop's first refresh completes")
        let beforeActivation = reader.calls
        activation.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let refreshed = await Self.awaitCondition(timeout: .seconds(10)) { reader.calls > beforeActivation && Self.percents(monitor.codex[Self.root]) == [40.0] }
        #expect(refreshed, "an activation refreshes Codex")
    }

    // MARK: - F26: under the test host (characterisation)

    /// Row F26, green by design: under the test host a monitor with the
    /// default `pollingPermitted` starts no loop and makes no read; one with
    /// no reader has nothing after a refresh.
    ///
    /// Production edit that makes this fail: poll under the test host; give
    /// the monitor its own fallback reader of `~/.codex`.
    @Test func testHostReadsNothingByDefault() async {
        let reader = ScriptedReader([[Self.root: Self.codexReading(35, observedAt: Self.t0)]])
        let scripted = UsageMonitor(codexReader: { reader.next() }, installedKinds: { [.codex] })
        scripted.start()
        defer { scripted.stop() }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(scripted.pollLoopStartCount == 0)
        #expect(reader.calls == 0)

        let unscripted = UsageMonitor(codexReader: nil, installedKinds: { [.codex] })
        unscripted.start()
        defer { unscripted.stop() }
        await unscripted.refreshCodex()
        #expect(unscripted.codex.isEmpty)
    }

    // MARK: - R6-6: installed kinds

    final class KindsCounter {
        var calls = 0
    }

    /// **R6-6.** `installedKinds` is computed once at `start()`, not re-read
    /// by the poll's refresh or by `usageRows(now:)`, and recomputed once per
    /// activation.
    ///
    /// Production edit that makes this fail (M-R6-6): call
    /// `installedKinds()` in the rows builder or in `refreshCodex`.
    @Test func installedKindsAreRecomputedOnActivationNotEveryRead() async {
        let counter = KindsCounter()
        let reader = ScriptedReader([[:]])
        let activation = NotificationCenter()
        let monitor = UsageMonitor(
            codexReader: { reader.next() },
            installedKinds: { counter.calls += 1; return [.codex] },
            pollingPermitted: true,
            wakeCenter: NotificationCenter(),
            activationCenter: activation
        )
        defer { monitor.stop() }
        monitor.start()
        #expect(counter.calls == 1, "start() computes the installed set once")
        #expect(monitor.installed == [.codex])

        let polled = await Self.awaitCondition { reader.calls >= 1 }
        #expect(polled, "premise: the first poll ran")
        #expect(counter.calls == 1, "the poll's refresh reads the cache, not the closure")

        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            spawnPermittedOverride: false,
            windowStore: FakeWindowStore(),
            usageMonitor: monitor
        )
        for _ in 0..<10 {
            _ = workspace.usageRows(now: Self.t0)
        }
        #expect(counter.calls == 1, "rendering rows never recomputes the installed set")

        activation.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let recomputed = await Self.awaitCondition { counter.calls >= 2 }
        #expect(recomputed, "an activation recomputes the installed set")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(counter.calls == 2, "exactly once per activation, including the refresh it triggers")
    }

    // MARK: - Falsifier survivor B16: the recomputed set is kept

    final class KindsBox {
        var kinds: Set<CLIKind>
        init(_ kinds: Set<CLIKind>) { self.kinds = kinds }
    }

    /// **B16 (falsifier survivor at `72c7f84`).** The installed set computed
    /// on activation is STORED, not merely computed: `installedKinds`
    /// answers `[.claude]` at `start()` and `[.codex]` after the user
    /// installs Codex and removes Claude; after one activation,
    /// `monitor.installed` and the rail's `usageRows` both show the new set.
    /// The start path is pinned by value the same way (`installed` and the
    /// rows are `[.claude]` before any activation).
    ///
    /// Production edit that makes this fail (B16): the activation handler
    /// computes `installedKinds()` and discards it (`_ = ...`); likewise a
    /// `start()` that never assigns `installed`.
    @Test func activationStoresTheRecomputedInstalledSet() async {
        let box = KindsBox([.claude])
        let reader = ScriptedReader([[:]])
        let activation = NotificationCenter()
        let monitor = UsageMonitor(
            codexReader: { reader.next() },
            installedKinds: { box.kinds },
            pollingPermitted: true,
            wakeCenter: NotificationCenter(),
            activationCenter: activation
        )
        defer { monitor.stop() }
        let workspace = PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            spawnPermittedOverride: false,
            windowStore: FakeWindowStore(),
            usageMonitor: monitor
        )

        monitor.start()
        #expect(monitor.installed == [.claude], "start() stores the set it computed")
        let startKinds = workspace.usageRows(now: Self.t0).map { $0.kind }
        #expect(startKinds == [.claude])

        box.kinds = [.codex]
        activation.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let stored = await Self.awaitCondition(timeout: .seconds(10)) { monitor.installed == [.codex] }
        #expect(stored, "an activation stores the recomputed set")
        let activatedKinds = workspace.usageRows(now: Self.t0).map { $0.kind }
        #expect(activatedKinds == [.codex])
    }
}
