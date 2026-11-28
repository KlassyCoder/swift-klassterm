import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 5, the pure half (plan section 5.5 as replaced by
/// Amendment 1 section 6): `ClaudeTranscriptTitles.scan`, `TranscriptTitles.best`,
/// `SessionTitleTier`'s order, `CodexSessionIndex.latestName`,
/// `MainSessionPredicate.isMainSession` and `ClaudeConversationAdoption.decide`.
///
/// **Provenance of every expected value.** The transcript tails are
/// Amendment 1 section 7's fixtures T1-T10, written out literally here, and
/// their expected `best` values are that table's, not read back from the
/// implementation. The hook payloads H-clear, H-resume and H-subagent are
/// modeled on V-N1 records 11, 7 and 17 (Amendment 1 section 7). The
/// `decide` literals are section 6's 17-row table. The Codex index lines are
/// synthetic, in the measured `{"id","thread_name","updated_at"}` shape (plan
/// section 1.5); no test reads the user's real `~/.codex` or `~/.claude`.
///
/// The pure predicate tests use Amendment 1's pane folder
/// `/private/tmp/fd-vn1/proj` with a fake `isContained` that does a
/// component-wise comparison on literals and never touches the filesystem;
/// the integration tests in `ConversationAdoptionTests` use real temp
/// folders and the real `CanonicalPathGuard`.
@Suite("Session title readers and adoption decisions (Pane Actions slice 5)")
struct SessionTitleReadersTests {

    // MARK: - Literals

    static let c1 = "00000002-abcd-4000-8000-000000000002"
    static let c2 = "00000003-abcd-4000-8000-000000000003"
    static let d = "00000001-abcd-4000-8000-000000000001"
    static let w = "00000004-abcd-4000-8000-000000000004"
    static let e = "4a1f0c2e-9b7d-4e55-8c21-3f6a0d9e7b10"

    /// Amendment 1 section 7's `S`: the tail every Claude title record in
    /// the fixtures ends with.
    static let s = #","sessionId":"00000002-abcd-4000-8000-000000000002"}"#

    static let paneFolder = "/private/tmp/fd-vn1/proj"
    static let worktreeCWD = "/private/tmp/fd-vn1/proj/.claude/worktrees/agent-a0000000000000001"
    static let unresolvableCWD = "/private/tmp/fd-vn1/unresolvable"

    /// Each line terminated by `\n`, then an optional unterminated segment.
    static func tail(_ lines: [String], unterminated: String? = nil) -> Data {
        Data((lines.map { $0 + "\n" }.joined() + (unterminated ?? "")).utf8)
    }

    /// Component-wise containment on literals, no filesystem. `nil` (cannot
    /// resolve) for any query about `unresolvableCWD`.
    static func fakeIsContained(_ candidate: String, _ ancestor: String) -> Bool? {
        if candidate.hasPrefix(unresolvableCWD) { return nil }
        let candidateComponents = candidate.split(separator: "/")
        let ancestorComponents = ancestor.split(separator: "/")
        guard candidateComponents.count >= ancestorComponents.count else { return false }
        return Array(candidateComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    static func isMain(_ event: HookEvent) -> Bool {
        MainSessionPredicate.isMainSession(event, paneFolder: paneFolder, isContained: fakeIsContained)
    }

    static func uuid(_ string: String) throws -> UUID {
        try #require(UUID(uuidString: string), "fixture: \(string) is a UUID")
    }

    // MARK: - Tier order and `best`

    /// **SP-N7's order, as a type.** `custom-title` > `agent-name` >
    /// `ai-title` > `summary` (Amendment 1 section 3.1), so the tier guard
    /// and `best` can compare tiers directly.
    ///
    /// Production edit that makes this fail: reorder the raw values, or
    /// implement `<` on anything but them.
    @Test func tiersRankCustomTitleOverAgentNameOverAITitleOverSummary() {
        #expect(SessionTitleTier.summary < SessionTitleTier.aiTitle)
        #expect(SessionTitleTier.aiTitle < SessionTitleTier.agentName)
        #expect(SessionTitleTier.agentName < SessionTitleTier.customTitle)
        #expect(!(SessionTitleTier.customTitle < SessionTitleTier.summary))
    }

    /// **`best` is the highest non-nil tier** (Amendment 1 section 6).
    /// Three arms: a missing top tier falls to `agent-name`; only `summary`
    /// yields `summary`; nothing yields `nil`.
    ///
    /// Production edit that makes this fail: return the lowest tier, or the
    /// first non-nil field in declaration order read backwards.
    @Test func bestIsTheHighestTierPresent() {
        let three = TranscriptTitles(customTitle: nil, agentName: "B", aiTitle: "C", summary: "D")
        #expect(three.best == RankedTitle(title: "B", tier: .agentName))

        let summaryOnly = TranscriptTitles(customTitle: nil, agentName: nil, aiTitle: nil, summary: "D")
        #expect(summaryOnly.best == RankedTitle(title: "D", tier: .summary))

        let none = TranscriptTitles(customTitle: nil, agentName: nil, aiTitle: nil, summary: nil)
        #expect(none.best == nil)
    }

    // MARK: - Claude transcript tails (fixtures T1-T10)

    /// **Row N32, SP-N7, fixture T1: the measured post-rename triple.**
    /// After `/rename`, Claude Code keeps appending `ai-title` records with
    /// the OLD auto title, so the newest title record of any type is the AI
    /// one (Amendment 1 section 2.2). Precedence by type is required.
    ///
    /// Production edit that makes this fail: pick the newest title record of
    /// any type.
    @Test func customTitleBeatsALaterAITitle() {
        let data = Self.tail([
            #"{"type":"custom-title","customTitle":"Flight Deck Worker""# + Self.s,
            #"{"type":"ai-title","aiTitle":"What's next in this project""# + Self.s,
            #"{"type":"agent-name","agentName":"Flight Deck Worker""# + Self.s,
        ])

        let titles = ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: false)

        #expect(titles.best == RankedTitle(title: "Flight Deck Worker", tier: .customTitle))
        #expect(titles.aiTitle == "What's next in this project")
    }

    /// **Row N33, fixture T2.** `agent-name` present with no `custom-title`
    /// beats a later `ai-title`.
    ///
    /// Production edit that makes this fail: drop `agent-name` from the
    /// reader, or rank it below `ai-title`.
    @Test func agentNameBeatsAITitle() {
        let data = Self.tail([
            #"{"type":"agent-name","agentName":"Agent Name X""# + Self.s,
            #"{"type":"ai-title","aiTitle":"Reply with ok""# + Self.s,
        ])

        let titles = ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: false)

        #expect(titles.best == RankedTitle(title: "Agent Name X", tier: .agentName))
        #expect(titles.customTitle == nil)
    }

    /// **Row N34, fixtures T3a and T3b.** `ai-title` beats an older
    /// `summary`; `summary` alone is still a name.
    ///
    /// Production edit that makes this fail: rank `summary` above
    /// `ai-title`, or ignore `summary` records.
    @Test func aiTitleBeatsSummaryAndSummaryAloneIsUsed() {
        let t3a = Self.tail([
            #"{"type":"summary","summary":"Old summary","leafUuid":"x"}"#,
            #"{"type":"ai-title","aiTitle":"Reply with ok""# + Self.s,
        ])
        let t3b = Self.tail([
            #"{"type":"summary","summary":"Old summary","leafUuid":"x"}"#,
        ])

        #expect(ClaudeTranscriptTitles.scan(tail: t3a, dropFirstLine: false).best == RankedTitle(title: "Reply with ok", tier: .aiTitle))
        #expect(ClaudeTranscriptTitles.scan(tail: t3b, dropFirstLine: false).best == RankedTitle(title: "Old summary", tier: .summary))
    }

    /// **Row N23, fixture T4.** Several `ai-title` records, with an unrelated
    /// record between them: the one latest in byte order wins (U-12, a
    /// coordinator decision).
    ///
    /// Production edit that makes this fail: keep the first match of a tier
    /// instead of the last.
    @Test func theNewestOfSeveralAITitlesWins() {
        let data = Self.tail([
            #"{"type":"ai-title","aiTitle":"First AI title""# + Self.s,
            #"{"type":"user","message":{"content":"hi"}}"#,
            #"{"type":"ai-title","aiTitle":"Second AI title""# + Self.s,
        ])

        let titles = ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: false)

        #expect(titles.best == RankedTitle(title: "Second AI title", tier: .aiTitle))
    }

    /// **Rows N24 and N28, SP-N8, fixture T5.** A trailing-space line is
    /// valid; a complete line with junk after the JSON fails a whole-line
    /// parse; a final segment with no `\n` is a write in progress and is
    /// dropped. The control removes the `Spaced` line: the answer is then
    /// the OLDEST record, which proves both the junk line and the
    /// unterminated segment were skipped rather than one masking the other.
    ///
    /// Production edit that makes this fail: extract with a regex or a
    /// prefix parse that accepts `{...} trailing`; or parse the unterminated
    /// final segment.
    @Test func anUnterminatedLastLineIsDroppedAndTrailingJunkLinesAreSkipped() {
        let oldest = #"{"type":"ai-title","aiTitle":"Reply with the word three""# + Self.s
        let spaced = #"{"type":"ai-title","aiTitle":"Spaced"}   "#
        let junk = #"{"type":"ai-title","aiTitle":"Junk"} trailing"#
        let unterminated = #"{"type":"ai-title","aiTitle":"Half"#

        let withSpaced = ClaudeTranscriptTitles.scan(tail: Self.tail([oldest, spaced, junk], unterminated: unterminated), dropFirstLine: false)
        #expect(withSpaced.best == RankedTitle(title: "Spaced", tier: .aiTitle))

        let control = ClaudeTranscriptTitles.scan(tail: Self.tail([oldest, junk], unterminated: unterminated), dropFirstLine: false)
        #expect(control.best == RankedTitle(title: "Reply with the word three", tier: .aiTitle))
    }

    /// **Row N25, fixtures T6a and T6b.** A non-string `aiTitle` skips that
    /// record only; an older valid record of the same tier still wins. With
    /// only a number and a `null`, there is no `ai-title` tier at all.
    ///
    /// Production edit that makes this fail: decode the line with a
    /// synthesized `Decodable` (which throws on `42` and drops the line's
    /// neighbours' tier with it), or stringify the number.
    @Test func aNonStringAITitleIsSkippedAndAnOlderTitleWins() {
        let t6a = Self.tail([
            #"{"type":"ai-title","aiTitle":"Reply with ok""# + Self.s,
            #"{"type":"ai-title","aiTitle":42}"#,
        ])
        let t6b = Self.tail([
            #"{"type":"ai-title","aiTitle":42}"#,
            #"{"type":"ai-title","aiTitle":null}"#,
        ])

        #expect(ClaudeTranscriptTitles.scan(tail: t6a, dropFirstLine: false).best == RankedTitle(title: "Reply with ok", tier: .aiTitle))
        let onlyInvalid = ClaudeTranscriptTitles.scan(tail: t6b, dropFirstLine: false)
        #expect(onlyInvalid.aiTitle == nil)
        #expect(onlyInvalid.best == nil)
    }

    /// **Row N8.** A malformed line (a broken JSON string, and a line that
    /// is not JSON at all) is skipped, and an older valid record of the
    /// same tier wins.
    ///
    /// Production edit that makes this fail: abandon the whole window on the
    /// first parse failure, or clear the tier when a newer line of it fails.
    @Test func aMalformedLineIsSkippedAndAnOlderTitleWins() {
        let data = Self.tail([
            #"{"type":"custom-title","customTitle":"Older valid""# + Self.s,
            #"{"type":"custom-title","customTitle":"Brok"#,
            "not json at all",
        ])

        let titles = ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: false)

        #expect(titles.best == RankedTitle(title: "Older valid", tier: .customTitle))
    }

    /// **Row N29, SP-N8, fixture T7.** A title record quoted inside a
    /// `user` message's content is never a title: only a top-level `type`
    /// counts. Amendment 1 section 2.2 measured six such lines in one real
    /// transcript.
    ///
    /// Production edit that makes this fail: find titles by substring or
    /// regex over the line instead of the parsed top-level object.
    @Test func aTitleLiteralInsideAMessageIsNeverATitle() {
        let data = Self.tail([
            #"{"type":"user","message":{"content":"{\"type\":\"custom-title\",\"customTitle\":\"Injected\"}"}}"#,
            #"{"type":"ai-title","aiTitle":"Reply with ok""# + Self.s,
        ])

        let titles = ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: false)

        #expect(titles.customTitle == nil)
        #expect(titles.best == RankedTitle(title: "Reply with ok", tier: .aiTitle))
    }

    /// **Row N35, fixture T8, plus the trim rule.** A whitespace-only title
    /// at a higher tier counts as absent, so the next tier wins; a value
    /// with surrounding whitespace is trimmed (Amendment 1 section 3.1).
    ///
    /// Production edit that makes this fail: accept an empty-after-trim
    /// value as a title, or skip trimming.
    @Test func aBlankTitleCountsAsAbsent() {
        let t8 = Self.tail([
            #"{"type":"custom-title","customTitle":"   "}"#,
            #"{"type":"ai-title","aiTitle":"Reply with ok""# + Self.s,
        ])
        let blank = ClaudeTranscriptTitles.scan(tail: t8, dropFirstLine: false)
        #expect(blank.customTitle == nil)
        #expect(blank.best == RankedTitle(title: "Reply with ok", tier: .aiTitle))

        let padded = Self.tail([#"{"type":"agent-name","agentName":"  Trim me \t\n"}"#])
        #expect(ClaudeTranscriptTitles.scan(tail: padded, dropFirstLine: false).best == RankedTitle(title: "Trim me", tier: .agentName))
    }

    /// **Row N36, SP-N9, fixture T9, and the grapheme boundary.** A
    /// 300-Character title becomes its first 256 Characters. The second arm
    /// puts a five-scalar family emoji at Character 256: truncation by
    /// `Character` keeps it whole, where truncation by scalar or UTF-16
    /// unit would split it.
    ///
    /// Production edit that makes this fail: remove the truncation; or
    /// truncate `unicodeScalars`/`utf16` instead of `Character`s.
    @Test func aLongTitleIsTruncatedTo256Characters() {
        let t9 = Self.tail([#"{"type":"custom-title","customTitle":""# + String(repeating: "a", count: 300) + #""}"#])
        #expect(ClaudeTranscriptTitles.scan(tail: t9, dropFirstLine: false).best == RankedTitle(title: String(repeating: "a", count: 256), tier: .customTitle))

        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let long = String(repeating: "a", count: 255) + family + String(repeating: "b", count: 44)
        #expect(long.count == 300, "premise: the fixture is 300 Characters")
        #expect(family.count == 1 && family.unicodeScalars.count == 5, "premise: the emoji is one Character of five scalars")
        let graphemeTail = Self.tail([#"{"type":"ai-title","aiTitle":""# + long + #""}"#])

        let truncated = ClaudeTranscriptTitles.scan(tail: graphemeTail, dropFirstLine: false).aiTitle
        #expect(truncated == String(repeating: "a", count: 255) + family)
        #expect(truncated?.count == 256)
    }

    /// **Coordinator decision, slice 5 review (display safety).** A title
    /// is shown in the rail and the header, and it comes from a file another
    /// program writes. Every control character (newlines included) becomes
    /// one space, and the bidi override and isolate characters
    /// (U+202A-U+202E, U+2066-U+2069) are removed, so a title can neither
    /// break the one-line rail row nor reorder the text around it. The
    /// permit: ordinary punctuation and non-Latin text pass through unchanged.
    ///
    /// Production edit that makes this fail: drop the sanitising step (the
    /// newline, the bell and the override survive into the title).
    @Test func aTitleIsStrippedOfControlAndBidiCharacters() {
        let raw = #"Line one\nLine\u0007two \u202Egnp.exe"#
        let data = Self.tail([#"{"type":"custom-title","customTitle":""# + raw + #""}"#])
        let title = ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: false).customTitle
        #expect(title == "Line one Line two gnp.exe")

        let plain = Self.tail([#"{"type":"custom-title","customTitle":"Café: fix #42, then ship (日本語)"}"#])
        let permitted = ClaudeTranscriptTitles.scan(tail: plain, dropFirstLine: false).customTitle
        #expect(permitted == "Café: fix #42, then ship (日本語)")
    }

    /// **Row N9.** When the window does not start at byte 0 the first line
    /// is a fragment and is dropped, EVEN IF it happens to parse. The
    /// control, the same bytes with `dropFirstLine: false`, keeps it and it
    /// wins on tier, so the difference is the flag and nothing else.
    ///
    /// Production edit that makes this fail: ignore `dropFirstLine`.
    @Test func thePartialFirstLineIsDropped() {
        let data = Self.tail([
            #"{"type":"custom-title","customTitle":"Would win if kept"}"#,
            #"{"type":"ai-title","aiTitle":"Reply with ok""# + Self.s,
        ])

        #expect(ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: true).best == RankedTitle(title: "Reply with ok", tier: .aiTitle))
        #expect(ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: false).best == RankedTitle(title: "Would win if kept", tier: .customTitle))
    }

    /// **Row N31, fixture T10, the scan half.** The window starts inside the
    /// 110 bytes between a `custom-title` and its `ai-title` (Amendment 1
    /// section 2.2): the fragment is dropped and only the AI title is
    /// found. `ConversationAdoptionTests.aWindowSplitBetweenCustomAndAITitleKeepsTheCustomTitle`
    /// is the half that stops this demoting a renamed pane.
    ///
    /// Production edit that makes this fail: parse the fragment (it does not
    /// parse, but a lenient prefix parser would recover `customTitle`).
    @Test func aWindowSplitMidCustomTitleFindsOnlyTheAITitle() {
        let data = Self.tail([
            #"itle","customTitle":"Flight Deck Worker""# + Self.s,
            #"{"type":"ai-title","aiTitle":"What's next in this project""# + Self.s,
        ])

        let titles = ClaudeTranscriptTitles.scan(tail: data, dropFirstLine: true)

        #expect(titles.customTitle == nil)
        #expect(titles.best == RankedTitle(title: "What's next in this project", tier: .aiTitle))
    }

    // MARK: - Codex session index

    static let threadA = "0199a5c2-7b1e-7f30-9d4a-2c6e8f1a3b57"
    static let threadB = "0199a5c2-7b1e-7f30-9d4a-2c6e8f1a3b58"

    static func indexLine(_ id: String, _ name: String) -> String {
        #"{"id":""# + id + #"","thread_name":""# + name + #"","updated_at":"2026-09-19T13:08:17.000Z"}"#
    }

    /// **Row N11.** The index is read whole and the LAST line for the
    /// pane's thread wins; lines for other threads, before and after, are
    /// ignored. A thread with no line has no name.
    ///
    /// Production edit that makes this fail: take the first line for the
    /// thread; or take the last line of the file regardless of its id.
    @Test func theLatestCodexIndexLineWins() throws {
        let index = Self.tail([
            Self.indexLine(Self.threadA, "First name"),
            Self.indexLine(Self.threadB, "Other thread"),
            Self.indexLine(Self.threadA, "Renamed thread"),
            Self.indexLine(Self.threadB, "Other thread later"),
        ])

        let a = try Self.uuid(Self.threadA)
        let b = try Self.uuid(Self.threadB)
        let unknown = try Self.uuid(Self.e)

        #expect(CodexSessionIndex.latestName(forThreadID: a, index: index) == "Renamed thread")
        #expect(CodexSessionIndex.latestName(forThreadID: b, index: index) == "Other thread later")
        #expect(CodexSessionIndex.latestName(forThreadID: unknown, index: index) == nil)
    }

    /// **Row N13, the pure half.** A malformed final line is skipped, so
    /// the thread's previous line still names it.
    ///
    /// Production edit that makes this fail: return `nil` for the whole
    /// index on one bad line.
    @Test func aMalformedCodexIndexLineIsSkipped() throws {
        let index = Self.tail([
            Self.indexLine(Self.threadA, "Renamed thread"),
        ], unterminated: #"{"id":""# + Self.threadA + #"","thread_na"#)

        let a = try Self.uuid(Self.threadA)

        #expect(CodexSessionIndex.latestName(forThreadID: a, index: index) == "Renamed thread")
    }

    // MARK: - Main-session predicate

    /// **Row N1, the pure half.** `agent_id` nil, `cwd` the pane folder or
    /// inside it, and not under `.claude/worktrees`: the main session.
    ///
    /// Production edit that makes this fail: require `cwd` to EQUAL the
    /// folder (a `cd src` inside the pane is still the main session).
    @Test func aMainSessionEventIsTheMainSession() {
        #expect(Self.isMain(HookEvent(hookEventName: "Stop", cwd: Self.paneFolder)))
        #expect(Self.isMain(HookEvent(hookEventName: "Stop", cwd: Self.paneFolder + "/src")))
    }

    /// **Row N2, SP-N2.** A `cwd` under `<folder>/.claude/worktrees` is a
    /// worktree sub-session, even though it IS inside the pane folder (the
    /// premise). Control: the same event from the folder itself.
    ///
    /// Production edit that makes this fail: drop the worktrees exclusion.
    @Test func aWorktreeSubSessionIsNeverTheMainSession() {
        #expect(Self.fakeIsContained(Self.worktreeCWD, Self.paneFolder) == true, "premise: the worktree cwd is inside the pane folder, so only the exclusion can refuse it")

        #expect(!Self.isMain(HookEvent(hookEventName: "SessionStart", cwd: Self.worktreeCWD, source: "resume")))
        #expect(Self.isMain(HookEvent(hookEventName: "SessionStart", cwd: Self.paneFolder, source: "resume")))
    }

    /// **Row N3.** An event with `agent_id` set is a subagent's, whatever
    /// its `cwd`. Control: the same event without it.
    ///
    /// Production edit that makes this fail: drop the `agent_id` check.
    @Test func anEventWithAnAgentIDIsNeverTheMainSession() {
        #expect(!Self.isMain(HookEvent(hookEventName: "PreToolUse", agentID: "a0000000000000001", cwd: Self.paneFolder)))
        #expect(Self.isMain(HookEvent(hookEventName: "PreToolUse", cwd: Self.paneFolder)))
    }

    /// **Row N41.** No `cwd`, or a `cwd` that `isContained` cannot resolve
    /// (`nil`), is not the main session. Also a sibling folder sharing the
    /// pane folder's string prefix, which only a string-prefix comparison
    /// would admit. Control: the pane folder itself.
    ///
    /// Production edit that makes this fail: treat `nil` from `isContained`
    /// as contained; treat a missing `cwd` as the folder; or compare with
    /// `hasPrefix` instead of calling `isContained`.
    @Test func anEventWithNoCWDIsNeverTheMainSession() {
        #expect(!Self.isMain(HookEvent(hookEventName: "SessionStart", source: "resume")))
        #expect(!Self.isMain(HookEvent(hookEventName: "SessionStart", cwd: Self.unresolvableCWD, source: "resume")))
        #expect(!Self.isMain(HookEvent(hookEventName: "SessionStart", cwd: "/private/tmp/fd-vn1/proj2", source: "resume")))
        #expect(!Self.isMain(HookEvent(hookEventName: "SessionStart", cwd: "/private/tmp/other", source: "resume")))
        #expect(Self.isMain(HookEvent(hookEventName: "SessionStart", cwd: Self.paneFolder, source: "resume")))
    }

    // MARK: - `decide`, Amendment 1 section 6's table

    struct DecideRow: Sendable, CustomTestStringConvertible {
        let number: Int
        let eventName: String
        let source: String?
        let isMainSession: Bool
        let stored: String?
        let pending: String?
        let eventID: String?
        let expected: ClaudeConversationAdoption.Decision

        var testDescription: String { "row \(number)" }
    }

    static let decideRows: [DecideRow] = {
        func id(_ string: String) -> UUID { UUID(uuidString: string) ?? UUID() }
        return [
            DecideRow(number: 1, eventName: "SessionStart", source: "resume", isMainSession: true, stored: SessionTitleReadersTests.c2, pending: nil, eventID: SessionTitleReadersTests.c1, expected: .adopt(id(SessionTitleReadersTests.c1))),
            DecideRow(number: 2, eventName: "SessionStart", source: "resume", isMainSession: true, stored: SessionTitleReadersTests.c1, pending: nil, eventID: SessionTitleReadersTests.c1, expected: .ignore("same id")),
            DecideRow(number: 3, eventName: "SessionStart", source: "resume", isMainSession: false, stored: SessionTitleReadersTests.c2, pending: nil, eventID: SessionTitleReadersTests.c1, expected: .ignore("not the main session")),
            DecideRow(number: 4, eventName: "SessionStart", source: "clear", isMainSession: true, stored: SessionTitleReadersTests.c1, pending: nil, eventID: SessionTitleReadersTests.d, expected: .holdPending(id(SessionTitleReadersTests.d))),
            DecideRow(number: 5, eventName: "Stop", source: nil, isMainSession: true, stored: SessionTitleReadersTests.c1, pending: SessionTitleReadersTests.d, eventID: SessionTitleReadersTests.d, expected: .adopt(id(SessionTitleReadersTests.d))),
            DecideRow(number: 6, eventName: "Stop", source: nil, isMainSession: true, stored: SessionTitleReadersTests.c1, pending: nil, eventID: SessionTitleReadersTests.c1, expected: .ignore("no pending clear")),
            DecideRow(number: 7, eventName: "Stop", source: nil, isMainSession: true, stored: SessionTitleReadersTests.c1, pending: SessionTitleReadersTests.d, eventID: SessionTitleReadersTests.c1, expected: .ignore("no pending clear")),
            DecideRow(number: 8, eventName: "SessionStart", source: "resume", isMainSession: true, stored: SessionTitleReadersTests.c1, pending: SessionTitleReadersTests.d, eventID: SessionTitleReadersTests.e, expected: .adopt(id(SessionTitleReadersTests.e))),
            DecideRow(number: 9, eventName: "SessionStart", source: "startup", isMainSession: true, stored: SessionTitleReadersTests.c2, pending: nil, eventID: SessionTitleReadersTests.c2, expected: .ignore("same id")),
            DecideRow(number: 10, eventName: "SessionStart", source: "startup", isMainSession: true, stored: SessionTitleReadersTests.c1, pending: nil, eventID: SessionTitleReadersTests.d, expected: .ignore("source startup")),
            DecideRow(number: 11, eventName: "SessionStart", source: "compact", isMainSession: true, stored: SessionTitleReadersTests.c1, pending: nil, eventID: SessionTitleReadersTests.c1, expected: .ignore("same id")),
            DecideRow(number: 12, eventName: "SessionStart", source: nil, isMainSession: true, stored: SessionTitleReadersTests.c1, pending: nil, eventID: SessionTitleReadersTests.d, expected: .ignore("source none")),
            DecideRow(number: 13, eventName: "UserPromptSubmit", source: nil, isMainSession: true, stored: SessionTitleReadersTests.c1, pending: SessionTitleReadersTests.d, eventID: SessionTitleReadersTests.d, expected: .ignore("not SessionStart or Stop")),
            DecideRow(number: 14, eventName: "SubagentStart", source: nil, isMainSession: true, stored: SessionTitleReadersTests.w, pending: nil, eventID: SessionTitleReadersTests.w, expected: .ignore("not SessionStart or Stop")),
            DecideRow(number: 15, eventName: "SubagentStart", source: nil, isMainSession: false, stored: SessionTitleReadersTests.w, pending: nil, eventID: SessionTitleReadersTests.w, expected: .ignore("not the main session")),
            DecideRow(number: 16, eventName: "SessionStart", source: "resume", isMainSession: true, stored: nil, pending: nil, eventID: SessionTitleReadersTests.c1, expected: .ignore("no stored id")),
            DecideRow(number: 17, eventName: "SessionStart", source: "resume", isMainSession: true, stored: SessionTitleReadersTests.c1, pending: nil, eventID: nil, expected: .ignore("no session id")),
        ]
    }()

    /// **SP-N3, rows N16, N16b, N18, N21, N30, N43, and the whole of
    /// Amendment 1 section 6's `decide` table, one theory row per table
    /// row.** Row 1 is V-N1 records 5-7 (adopt a resume from a never-prompted
    /// minted id); row 4 is records 10-11 (a clear is held, not adopted);
    /// row 5 is record 13 (the first main-session `Stop` adopts it); row 14
    /// checks the event name before comparing ids.
    ///
    /// Production edit that makes this fail: adopt directly at
    /// `SessionStart source:"clear"` (row 4); adopt any unfamiliar id (rows
    /// 10, 12, 13); compare ids before the event name (row 14); reorder the
    /// evaluation steps (rows 16, 17); or change any reason string.
    @Test(arguments: SessionTitleReadersTests.decideRows)
    func decideFollowsTheAmendmentTable(_ row: DecideRow) {
        let event = HookEvent(
            hookEventName: row.eventName,
            sessionID: row.eventID.flatMap(UUID.init(uuidString:)),
            source: row.source
        )
        let decision = ClaudeConversationAdoption.decide(
            event: event,
            storedID: row.stored.flatMap(UUID.init(uuidString:)),
            pendingClearID: row.pending.flatMap(UUID.init(uuidString:)),
            isMainSession: row.isMainSession
        )
        #expect(decision == row.expected, "row \(row.number)")
    }

    // MARK: - V-N1 hook payloads with synthetic identifiers

    static let hClear = #"{"session_id":"00000001-abcd-4000-8000-000000000001","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000001-abcd-4000-8000-000000000001.jsonl","cwd":"/private/tmp/fd-vn1/proj","scratchpad_dir":"/private/tmp/x","hook_event_name":"SessionStart","source":"clear"}"#
    static let hResume = #"{"session_id":"00000002-abcd-4000-8000-000000000002","prompt_id":"00000005-abcd-4000-8000-000000000005","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000002-abcd-4000-8000-000000000002.jsonl","cwd":"/private/tmp/fd-vn1/proj","hook_event_name":"SessionStart","source":"resume","model":"claude-haiku-4-5-20251001","seconds_since_last_response":20,"context_tokens":46103,"prompt_cache_likely_expired":false,"estimated_cache_write_usd":0.0922}"#
    static let hSubagent = #"{"session_id":"00000004-abcd-4000-8000-000000000004","prompt_id":"00000006-abcd-4000-8000-000000000006","agent_id":"a0000000000000001","agent_type":"general-purpose","hook_event_name":"SubagentStart","cwd":"/private/tmp/fd-vn1/proj/.claude/worktrees/agent-a0000000000000001","transcript_path":"/Users/test/.claude/projects/-private-tmp-fd-vn1-proj/00000004-abcd-4000-8000-000000000004.jsonl"}"#

    /// **Row N26, V-N1 record 11.** A `/clear`'s `SessionStart` carries no
    /// `model` and no `prompt_id`; it still decodes, it is the main session,
    /// and with stored C1 the decision is `.holdPending(D)`. The decode half
    /// is a characterisation (it already holds); the decision half is what
    /// is under test.
    ///
    /// Production edit that makes this fail: adopt at `clear`; or require
    /// `model`/`prompt_id` anywhere on the adoption path.
    @Test func aClearWithNoModelFieldDecodesAndIsHeldPending() throws {
        let event = try #require(HookEvent.decode(Data(Self.hClear.utf8)), "record 11 decodes")
        let d = try Self.uuid(Self.d)
        let c1 = try Self.uuid(Self.c1)
        #expect(event.hookEventName == "SessionStart")
        #expect(event.sessionID == d)
        #expect(event.source == "clear")
        #expect(event.promptID == nil)
        #expect(event.agentID == nil)

        let main = Self.isMain(event)
        #expect(main)
        #expect(ClaudeConversationAdoption.decide(event: event, storedID: c1, pendingClearID: nil, isMainSession: main) == .holdPending(d))
    }

    /// **Row N44, V-N1 record 7.** A resume's `SessionStart` carries numeric
    /// and boolean extras; it decodes with them ignored, and from the
    /// never-prompted minted C2 it adopts C1.
    ///
    /// Production edit that makes this fail: a decoder change that throws on
    /// an unknown non-string key; or not adopting a resume from C2.
    @Test func aResumeSessionStartWithNumericExtrasDecodes() throws {
        let event = try #require(HookEvent.decode(Data(Self.hResume.utf8)), "record 7 decodes")
        let c1 = try Self.uuid(Self.c1)
        let c2 = try Self.uuid(Self.c2)
        #expect(event.source == "resume")
        #expect(event.promptID == "00000005-abcd-4000-8000-000000000005")
        #expect(event.sessionID == c1)

        let main = Self.isMain(event)
        #expect(main)
        #expect(ClaudeConversationAdoption.decide(event: event, storedID: c2, pendingClearID: nil, isMainSession: main) == .adopt(c1))
    }

    /// **Row N27, V-N1 record 17, the pure half.** A `SubagentStart` from a
    /// worktree subagent: parent's `session_id`, `agent_id` set, worktree
    /// `cwd`. It fails the main-session test on both fields, so the
    /// decision is "not the main session". Control: the same payload with
    /// the pane folder as `cwd` and no `agent_id` passes the predicate.
    ///
    /// Production edit that makes this fail: drop both the `agent_id` check
    /// and the worktrees exclusion (either alone still refuses this record;
    /// the per-field cases are `anEventWithAnAgentIDIsNeverTheMainSession`
    /// and `aWorktreeSubSessionIsNeverTheMainSession`).
    @Test func aSubagentRecordIsNotTheMainSession() throws {
        let event = try #require(HookEvent.decode(Data(Self.hSubagent.utf8)), "record 17 decodes")
        let w = try Self.uuid(Self.w)
        #expect(event.agentID == "a0000000000000001")
        #expect(event.agentType == "general-purpose")
        #expect(event.cwd == Self.worktreeCWD)

        let main = Self.isMain(event)
        #expect(!main)
        #expect(ClaudeConversationAdoption.decide(event: event, storedID: w, pendingClearID: nil, isMainSession: main) == .ignore("not the main session"))

        let control = HookEvent(hookEventName: "SubagentStart", sessionID: event.sessionID, cwd: Self.paneFolder)
        #expect(Self.isMain(control))
    }
}
