import Foundation
import Testing
@testable import KlassTerm

/// Hermes Agent Support, test batch 2 (literals and rows H1', H2, H3'
/// rewritten in batch B6 for Amendment 2): the launch plan and the handle
/// title (rows L1-L4, H1', H2, H3'; safety properties SP-H1, SP-H7' and the
/// launch half of SP-H8').
///
/// A Hermes pane has no Hermes session id KlassTerm can capture, so
/// KlassTerm mints a UUID, persists it before spawn exactly as it does for
/// Claude, and names the Hermes session after it:
/// `hermes chat -c <title> --create-if-missing` the first time and
/// `hermes chat -c <title>` on every later launch. Amendment 2 (D7)
/// reverses Amendment 1's 100-character title: the title is 62 characters
/// (`"KlassTerm " + uuid + " - do not rename"`, 10 + 36 + 16), which leaves
/// 38 characters of Hermes's 100-character cap for the ` #N` lineage suffix
/// Hermes's `/branch` and `/rewind fork` give a child session. A resume
/// follows Hermes's own `-c` rule (exactly `<title>`, or the newest
/// `<title> #...`).
///
/// **Provenance of every expected value.** The fixture title and the two
/// argv shapes are literals copied from Amendment 2 section 5.1. For a
/// UUID the test cannot fix in advance (a minted one), the expected title
/// is built by hand in this file from the literal prefix and suffix
/// (`handBuiltTitle(for:)`), never by calling
/// `HermesSessionHandle.title(for:)`, so both sides of every comparison are
/// independent of the code under test.
///
/// **What this file does not prove.** `CLILaunchPlan` is a pure value; that
/// `PaneSession.attemptSpawn()` persists `sessionIDToPersistBeforeSpawn`
/// before `port.start` and passes `plan.arguments` through is proven
/// through a real spawn in batch 3 (`HermesPaneLifecycleTests`, rows S1-S3)
/// and through the workspace in batch 4 (SP-H2w).
@Suite("Hermes Agent launch plan and handle title (batch 2)")
struct HermesLaunchPlanTests {

    // MARK: - Literals with independent provenance (Amendment 2, section 5.1)

    /// Hermes's `MAX_TITLE_LENGTH` (`_store/core.py:178` in the installed
    /// payload, cited by Amendment 1 D1 and Amendment 2 SP-H8'). The title
    /// writer refuses anything longer, including a lineage title it derives
    /// for a branch child.
    static let hermesMaxTitleLength = 100

    /// Amendment 2 section 5.1: the handle title's length, 10 + 36 + 16.
    static let handleTitleLength = 62

    static let titlePrefixLiteral = "KlassTerm "
    static let titleSuffixLiteral = " - do not rename"

    /// Amendment 1's suffix, kept only so the H1' range guard can show it
    /// discriminates (it gives a 100-character title, and `T #2` = 103).
    static let amendment1SuffixLiteral = " - resume handle of a KlassTerm pane; do not rename it"

    static let fixtureUUIDString = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
    /// Written out by hand: 10 + 36 + 16 = 62 characters.
    static let fixtureTitle = "KlassTerm e621e1f8-c36c-495a-93fc-0c247a3e6e5f - do not rename"

    /// The expected title for a UUID this file cannot fix in advance, built
    /// from the two literals above and never from production code.
    static func handBuiltTitle(for id: UUID) -> String {
        titlePrefixLiteral + id.uuidString.lowercased() + titleSuffixLiteral
    }

    private static func fixtureUUID() throws -> UUID {
        let id = try #require(UUID(uuidString: fixtureUUIDString), "premise: the fixture UUID literal parses")
        try #require(id.uuidString == fixtureUUIDString, "premise: the fixture UUID's own uuidString is the uppercase literal")
        return id
    }

    /// Premise checks on the literals themselves, so a typo in this file
    /// cannot make every length assertion below vacuous or wrong.
    private static func checkLiteralPremises() throws {
        try #require(titlePrefixLiteral.count == 10, "premise: the prefix literal is 10 characters")
        try #require(titleSuffixLiteral.count == 16, "premise: the suffix literal is 16 characters")
        try #require(fixtureTitle.count == handleTitleLength, "premise: the fixture title literal is exactly 62 characters")
        let fixture = try fixtureUUID()
        try #require(handBuiltTitle(for: fixture) == fixtureTitle, "premise: the hand-built title for the fixture UUID equals the literal title")
    }

    // MARK: - L1: fresh plan mints a handle and creates the session titled for it

    /// **Row L1, SP-H2's plan half, SP-H7's fresh half.** A Hermes pane with
    /// no stored handle gets a `.fresh` plan carrying a freshly minted UUID
    /// `u`, `sessionIDToPersistBeforeSpawn == u` (so `attemptSpawn` writes it
    /// before Hermes starts), and argv exactly
    /// `["chat", "-c", <title for u>, "--create-if-missing"]`, the title
    /// built by hand from `u` here.
    ///
    /// Exact-array equality, not `contains`: a fresh argv missing the
    /// create flag, or carrying an extra element, fails.
    ///
    /// Production edit that makes this fail: return `.fresh(nil)` for
    /// `.hermes` the way `.codex` does (the pane would spawn under a title
    /// recorded nowhere); drop `--create-if-missing` from the fresh arm; put
    /// the uppercase `uuidString` in the fresh arm's title.
    ///
    /// **Predicted RED at the B6 stub**: only the final exact-array line;
    /// argv element 2 is Amendment 1's 100-character title, not the
    /// hand-built 62-character one (the mint and the argv shape pass).
    @Test func aFreshHermesPlanMintsAHandleAndCreatesTheSessionTitledForIt() throws {
        try Self.checkLiteralPremises()
        let plan = CLILaunchPlan.plan(kind: .hermes, existingSessionID: nil)

        #expect(plan.kind == .hermes)
        // Asserted before the id is unwrapped so a missing mint still shows
        // the argv in the failure text.
        #expect(Array(plan.arguments.prefix(2)) == ["chat", "-c"], "fresh Hermes argv: \(plan.arguments)")
        #expect(plan.arguments.last == "--create-if-missing", "fresh Hermes argv: \(plan.arguments)")

        guard case .fresh(let minted, _) = plan.mode else {
            Issue.record("a Hermes plan with no stored handle was \(plan.mode), not .fresh")
            return
        }
        let id = try #require(minted, "a fresh Hermes plan minted no handle")
        #expect(plan.sessionIDToPersistBeforeSpawn == id, "the handle to persist before spawn is not the minted one")
        #expect(plan.arguments == ["chat", "-c", Self.handBuiltTitle(for: id), "--create-if-missing"])
    }

    // MARK: - L2: resume asks for the title and never creates (SP-H1)

    /// **Row L2, SP-H1, SP-H7's resume half.** A Hermes pane with stored
    /// handle `u` gets `.resume(u)` and argv exactly
    /// `["chat", "-c", <literal title>]`: no `--create-if-missing`, so a
    /// renamed or deleted session makes Hermes exit non-zero (row X1)
    /// instead of silently opening an empty conversation under the old
    /// handle.
    ///
    /// The negative ("no create flag") is paired in the same body with the
    /// positive that the fresh form of the same kind does carry it, so the
    /// absence is the resume rule and not a flag the code never emits.
    ///
    /// Production edit that makes this fail: append `--create-if-missing`
    /// to the resume arm; put the uppercase `uuidString` in the resume arm's
    /// title; route a stored Hermes handle to `.fresh`.
    ///
    /// **Predicted RED at the B6 stub**: only the exact-equality line (the
    /// title element is Amendment 1's 100-character title); the mode, the
    /// negative and the paired positive pass.
    @Test func aHermesResumeAsksForTheTitleAndNeverCreatesASession() throws {
        try Self.checkLiteralPremises()
        let id = try Self.fixtureUUID()
        let plan = CLILaunchPlan.plan(kind: .hermes, existingSessionID: id)

        #expect(plan.mode == .resume(sessionID: id), "a stored Hermes handle must resume, got \(plan.mode)")
        #expect(plan.sessionIDToPersistBeforeSpawn == id)
        #expect(plan.arguments == ["chat", "-c", Self.fixtureTitle], "resume Hermes argv: \(plan.arguments)")
        #expect(!plan.arguments.contains("--create-if-missing"), "a Hermes resume asks Hermes to create a session: \(plan.arguments)")

        // Paired positive: the fresh form of the same kind does carry it.
        let fresh = CLILaunchPlan.plan(kind: .hermes, existingSessionID: nil)
        #expect(fresh.arguments.contains("--create-if-missing"), "premise for the negative above: the fresh Hermes form carries the create flag: \(fresh.arguments)")
    }

    // MARK: - L3: the title for a literal UUID is a literal string

    /// **Row L3, SP-H7'.** `HermesSessionHandle.title(for:)` on the fixture
    /// UUID is exactly the 62-character literal: prefix `"KlassTerm "`, the
    /// LOWERCASE UUID, the suffix. Parsing the lowercase spelling of the
    /// same UUID gives the same title, so the title depends on the UUID's
    /// value and not on how it was spelled when stored.
    ///
    /// Production edit that makes this fail: use `uuidString` (uppercase),
    /// change or drop the prefix or suffix, or insert any separator.
    ///
    /// **Predicted RED at the B6 stub**: both equality lines; the title is
    /// Amendment 1's 100-character string (`... - resume handle of a
    /// KlassTerm pane; do not rename it`), not the 62-character literal.
    @Test func theTitleForTheFixtureUUIDIsTheLiteral62CharacterTitle() throws {
        try Self.checkLiteralPremises()
        let id = try Self.fixtureUUID()
        #expect(HermesSessionHandle.title(for: id) == Self.fixtureTitle)

        let fromLowercase = try #require(UUID(uuidString: Self.fixtureUUIDString.lowercased()), "premise: the lowercase spelling parses")
        try #require(fromLowercase == id, "premise: both spellings are the same UUID value")
        #expect(HermesSessionHandle.title(for: fromLowercase) == Self.fixtureTitle)
    }

    // MARK: - SP-H7: both launch forms carry one identical string

    /// **SP-H7, cross-form.** For a minted handle `u`, the fresh argv's
    /// title element and the resume argv's title element for the same `u`
    /// are byte-identical and both equal the hand-built title. Hermes's
    /// exact title match is case-sensitive (Amendment 1, SP-H7), so a
    /// fresh form and a resume form that disagree in case make every
    /// resume miss while every fresh launch looks healthy.
    ///
    /// Production edit that makes this fail: build the title inline in one
    /// `arguments` arm with a different case or separator than the other.
    ///
    /// **Predicted RED at the B6 stub**: only the last line
    /// (`freshTitle == handBuiltTitle(for: id)`, 100 characters against
    /// 62); the two forms agree with each other.
    @Test func bothLaunchFormsCarryTheIdenticalTitleString() throws {
        try Self.checkLiteralPremises()
        let fresh = CLILaunchPlan.plan(kind: .hermes, existingSessionID: nil)
        let id = try #require(fresh.sessionIDToPersistBeforeSpawn, "a fresh Hermes plan minted no handle")
        let resume = CLILaunchPlan.plan(kind: .hermes, existingSessionID: id)

        try #require(fresh.arguments.count == 4, "fresh Hermes argv: \(fresh.arguments)")
        try #require(resume.arguments.count == 3, "resume Hermes argv: \(resume.arguments)")
        let freshTitle = try #require(fresh.arguments.dropFirst(2).first, "fresh Hermes argv has no title element")
        let resumeTitle = try #require(resume.arguments.dropFirst(2).first, "resume Hermes argv has no title element")
        #expect(freshTitle == resumeTitle, "the two launch forms name different titles")
        #expect(freshTitle == Self.handBuiltTitle(for: id))
    }

    // MARK: - L4: every mint is new

    /// **Row L4, SP-H5's plan half.** Two fresh Hermes plans mint two
    /// different handles, so a handle is never reused or derived from a
    /// constant.
    ///
    /// Production edit that makes this fail: mint a fixed UUID (for example
    /// the zero UUID) or cache one in a static.
    ///
    /// **Predicted RED before implementation**: the `#require` on the first
    /// minted handle fails (stubbed `.fresh(nil)`).
    @Test func twoFreshHermesPlansMintDifferentHandles() throws {
        let first = try #require(
            CLILaunchPlan.plan(kind: .hermes, existingSessionID: nil).sessionIDToPersistBeforeSpawn,
            "the first fresh Hermes plan minted no handle"
        )
        let second = try #require(
            CLILaunchPlan.plan(kind: .hermes, existingSessionID: nil).sessionIDToPersistBeforeSpawn,
            "the second fresh Hermes plan minted no handle"
        )
        #expect(first != second, "two fresh Hermes plans minted the same handle \(first)")
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        #expect(first != zero && second != zero, "a fresh Hermes plan minted the zero UUID")
    }

    // MARK: - H1': room for Hermes's lineage suffix (SP-H8')

    /// **Row H1', SP-H8'.** Every handle title is exactly 62 characters (the
    /// fixture's and 50 freshly minted UUIDs'), each equal to the hand-built
    /// title, and the two values that combine, the title and the ` #N`
    /// lineage suffix Hermes's gateway gives a branch child
    /// (`next_title_in_lineage`), fit under Hermes's 100-character cap:
    /// `(title + " #2").count == 62 + 3 == 65 <= 100`, and the longest
    /// suffix a 64-bit counter can print,
    /// `(title + " #9223372036854775807").count == 62 + 2 + 19 == 83 <= 100`.
    /// At Amendment 1's 100 characters the first gives 103 > 100: Hermes's
    /// `sanitize_title` raises inside the branch transaction and every
    /// `/branch` and `/rewind fork` in a Hermes pane fails (review row 1).
    ///
    /// Range guard premise: the same arithmetic on Amendment 1's suffix
    /// gives 103, so the `<= 100` check is not vacuous.
    ///
    /// Production edit that makes this fail: lengthen `titleSuffix` so the
    /// title is 98 characters or more (`T #2` > 100; Amendment 1's suffix
    /// gives 100), shorten or lengthen it by any amount (the exact count),
    /// or drop the prefix.
    ///
    /// **Predicted RED at the B6 stub**: `100 == 62` on the fixture and on
    /// every minted title, the equality with the hand-built title, and
    /// `103 == 65` / `103 <= 100` on the `#2` guard (`121 == 83` on the long
    /// suffix guard).
    @Test func everyHandleTitleLeavesRoomForHermessLineageSuffix() throws {
        try Self.checkLiteralPremises()
        let lineageTwo = " #2"
        let longestLineage = " #9223372036854775807"
        try #require(lineageTwo.count == 3, "premise: the `#2` lineage suffix is 3 characters")
        try #require(longestLineage.count == 2 + 19, "premise: the longest 64-bit lineage suffix is 21 characters")
        try #require(String(Int64.max) == "9223372036854775807", "premise: the long suffix's digits are Int64.max")
        let amendment1Title = Self.titlePrefixLiteral + Self.fixtureUUIDString.lowercased() + Self.amendment1SuffixLiteral
        try #require(amendment1Title.count == 100 && (amendment1Title + lineageTwo).count == 103, "premise: Amendment 1's title is 100 characters and its `#2` child 103, so the guard below discriminates")

        let fixture = try Self.fixtureUUID()
        let fixtureTitle = HermesSessionHandle.title(for: fixture)
        #expect(fixtureTitle.count == Self.handleTitleLength, "fixture title length \(fixtureTitle.count): \(fixtureTitle)")
        #expect(fixtureTitle == Self.fixtureTitle)
        #expect((fixtureTitle + lineageTwo).count == 65, "the `#2` lineage title is \((fixtureTitle + lineageTwo).count) characters")
        #expect((fixtureTitle + lineageTwo).count <= Self.hermesMaxTitleLength, "a `<title> #2` branch child would exceed Hermes's cap")
        #expect((fixtureTitle + longestLineage).count == 83, "the longest lineage title is \((fixtureTitle + longestLineage).count) characters")
        #expect((fixtureTitle + longestLineage).count <= Self.hermesMaxTitleLength, "the longest lineage title would exceed Hermes's cap")

        var minted: [UUID] = []
        for _ in 0..<50 { minted.append(UUID()) }
        try #require(Set(minted).count == 50, "premise: 50 distinct UUIDs were minted")
        for id in minted {
            let title = HermesSessionHandle.title(for: id)
            #expect(title.count == Self.handleTitleLength, "title length \(title.count) for \(id)")
            #expect(title == Self.handBuiltTitle(for: id))
        }
    }

    // MARK: - H2: Hermes's sanitizer leaves the title unchanged

    /// **Row H2.** Hermes strips control and zero-width characters and
    /// collapses whitespace before storing a title (Amendment 1 H2), so any
    /// of those in the handle title would change the stored title or its
    /// length and break both the exact resume match and H1. The title equals
    /// itself trimmed, has no double space, and every scalar is printable
    /// ASCII (`0x20...0x7E`).
    ///
    /// Vacuity guard: the property checks run only on a title already
    /// proven to be the 62-character hand-built one, so a short stub
    /// string cannot satisfy them by being trivially clean.
    ///
    /// Production edit that makes this fail: put an em dash, a curly
    /// apostrophe, a double space or a trailing space in the suffix.
    ///
    /// **Predicted RED at the B6 stub**: the vacuity guard (`#require`)
    /// on the first id: the title is Amendment 1's 100-character string,
    /// not the 62-character hand-built one.
    @Test func theTitleSurvivesHermessSanitizerUnchanged() throws {
        try Self.checkLiteralPremises()
        let fixture = try Self.fixtureUUID()
        let ids = [fixture, UUID(), UUID()]
        for id in ids {
            let title = HermesSessionHandle.title(for: id)
            try #require(title.count == Self.handleTitleLength && title == Self.handBuiltTitle(for: id), "vacuity guard: the title under test is the 62-character handle title, got \(title)")
            #expect(title == title.trimmingCharacters(in: .whitespacesAndNewlines), "the title has leading or trailing whitespace")
            #expect(!title.contains("  "), "the title contains a double space")
            let outOfRange = title.unicodeScalars.filter { !(0x20...0x7E).contains($0.value) }
            #expect(outOfRange.isEmpty, "the title has scalars outside printable ASCII: \(outOfRange.map { String($0.value, radix: 16) })")
        }
    }

    // MARK: - H3': prefix and suffix literals

    /// **Row H3', SP-H8'.** `titlePrefix == "KlassTerm "`,
    /// `titleSuffix == " - do not rename"`, the suffix is 16 characters, and
    /// 10 + 36 + 16 = 62.
    ///
    /// Production edit that makes this fail: change either constant's text
    /// or length (a same-length text change makes the resume ask for a
    /// title the pane's existing sessions do not hold).
    ///
    /// **Predicted RED at the B6 stub**: the suffix equality (Amendment 1's
    /// 54-character suffix), `54 == 16`, and `100 == 62`; the prefix line
    /// passes.
    @Test func thePrefixAndSuffixAreTheLiteralStrings() throws {
        try Self.checkLiteralPremises()
        #expect(HermesSessionHandle.titlePrefix == Self.titlePrefixLiteral)
        #expect(HermesSessionHandle.titleSuffix == Self.titleSuffixLiteral)
        #expect(HermesSessionHandle.titleSuffix.count == 16, "suffix length \(HermesSessionHandle.titleSuffix.count)")
        #expect(HermesSessionHandle.titlePrefix.count + 36 + HermesSessionHandle.titleSuffix.count == Self.handleTitleLength)
    }
}
