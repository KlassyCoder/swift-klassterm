import Foundation
import Testing
@testable import KlassTerm

/// Hermes Agent Support, test batch 2: the launch plan and the handle title
/// (rows L1-L4, H1-H3; safety properties SP-H1, SP-H7 and the launch half
/// of SP-H8).
///
/// A Hermes pane has no Hermes session id KlassTerm can capture, so
/// KlassTerm mints a UUID, persists it before spawn exactly as it does for
/// Claude, and names the Hermes session after it:
/// `hermes chat -c <title> --create-if-missing` the first time and
/// `hermes chat -c <title>` on every later launch. The title spends
/// Hermes's whole 100-character title budget (Amendment 1, D1), so no
/// `<title> #...` sibling, which Hermes's resolver would prefer over the
/// title itself, can ever be stored.
///
/// **Provenance of every expected value.** The fixture title and the two
/// argv shapes are literals copied from Amendment 1 section 3.1. For a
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

    // MARK: - Literals with independent provenance (Amendment 1, section 3.1)

    /// Hermes's `MAX_TITLE_LENGTH` (`_store/core.py:178` in the installed
    /// payload, cited by Amendment 1 D1). The title writer refuses anything
    /// longer.
    static let hermesMaxTitleLength = 100

    static let titlePrefixLiteral = "KlassTerm "
    static let titleSuffixLiteral = " - resume handle of a KlassTerm pane; do not rename it"

    static let fixtureUUIDString = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
    /// Written out by hand: 10 + 36 + 54 = 100 characters.
    static let fixtureTitle = "KlassTerm e621e1f8-c36c-495a-93fc-0c247a3e6e5f - resume handle of a KlassTerm pane; do not rename it"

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
        try #require(titleSuffixLiteral.count == 54, "premise: the suffix literal is 54 characters")
        try #require(fixtureTitle.count == hermesMaxTitleLength, "premise: the fixture title literal is exactly 100 characters")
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
    /// **Predicted RED before implementation**: the argv prefix and last
    /// element read `["STUB"]`, then the `#require` on the minted id fails
    /// (`plan(.hermes, nil)` is stubbed `.fresh(nil)`).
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
    /// **Predicted RED before implementation**: argv is `["STUB"]` (the
    /// exact-equality line and the positive on the fresh form both fail;
    /// the `.resume(u)` mode and the negative pass at the stub because
    /// `plan` already resumes every non-shell kind with a stored id).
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

    /// **Row L3, SP-H7.** `HermesSessionHandle.title(for:)` on the fixture
    /// UUID is exactly the 100-character literal: prefix `"KlassTerm "`, the
    /// LOWERCASE UUID, the suffix. Parsing the lowercase spelling of the
    /// same UUID gives the same title, so the title depends on the UUID's
    /// value and not on how it was spelled when stored.
    ///
    /// Production edit that makes this fail: use `uuidString` (uppercase),
    /// change or drop the prefix or suffix, or insert any separator.
    ///
    /// **Predicted RED before implementation**: the title is `"STUB"`.
    @Test func theTitleForTheFixtureUUIDIsTheLiteral100CharacterTitle() throws {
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
    /// **Predicted RED before implementation**: the `#require` on the
    /// minted handle fails (`plan(.hermes, nil)` is stubbed `.fresh(nil)`).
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

    // MARK: - H1: exactly Hermes's whole title budget (SP-H8)

    /// **Row H1, SP-H8.** Every handle title is exactly 100 characters:
    /// the fixture's and 50 freshly minted UUIDs'. Exact, not `<=`: at 98
    /// or fewer a `<title> #N` (from `/branch`, or a user rename) becomes
    /// storable and Hermes's resolver prefers it over `<title>` itself, so
    /// the pane attaches to a different conversation; at 101 or more Hermes
    /// refuses the title and every fresh create fails.
    ///
    /// Range guard: the shortest sibling Hermes's resolver looks for is the
    /// title plus `" #"` (2), and the assertion pins that this combination
    /// exceeds the cap. Each minted title is also compared to the hand-built
    /// one, so a 100-character string of the wrong content cannot satisfy
    /// the count.
    ///
    /// Production edit that makes this fail: shorten or lengthen
    /// `titleSuffix` by any amount, or drop the prefix.
    ///
    /// **Predicted RED before implementation**: `"STUB".count == 4`, not
    /// 100.
    @Test func everyHandleTitleIsExactlyHermessWholeTitleBudget() throws {
        try Self.checkLiteralPremises()
        let fixture = try Self.fixtureUUID()
        let fixtureTitle = HermesSessionHandle.title(for: fixture)
        #expect(fixtureTitle.count == Self.hermesMaxTitleLength, "fixture title length \(fixtureTitle.count): \(fixtureTitle)")
        #expect(fixtureTitle.count + " #".count > Self.hermesMaxTitleLength, "a `<title> #` sibling would fit under Hermes's cap")

        var minted: [UUID] = []
        for _ in 0..<50 { minted.append(UUID()) }
        try #require(Set(minted).count == 50, "premise: 50 distinct UUIDs were minted")
        for id in minted {
            let title = HermesSessionHandle.title(for: id)
            #expect(title.count == Self.hermesMaxTitleLength, "title length \(title.count) for \(id)")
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
    /// proven to be the 100-character hand-built one, so a short stub
    /// string cannot satisfy them by being trivially clean.
    ///
    /// Production edit that makes this fail: put an em dash, a curly
    /// apostrophe, a double space or a trailing space in the suffix.
    ///
    /// **Predicted RED before implementation**: the vacuity guard
    /// (`"STUB"` is not the 100-character title) fails first.
    @Test func theTitleSurvivesHermessSanitizerUnchanged() throws {
        try Self.checkLiteralPremises()
        let fixture = try Self.fixtureUUID()
        let ids = [fixture, UUID(), UUID()]
        for id in ids {
            let title = HermesSessionHandle.title(for: id)
            try #require(title.count == Self.hermesMaxTitleLength && title == Self.handBuiltTitle(for: id), "vacuity guard: the title under test is the 100-character handle title, got \(title)")
            #expect(title == title.trimmingCharacters(in: .whitespacesAndNewlines), "the title has leading or trailing whitespace")
            #expect(!title.contains("  "), "the title contains a double space")
            let outOfRange = title.unicodeScalars.filter { !(0x20...0x7E).contains($0.value) }
            #expect(outOfRange.isEmpty, "the title has scalars outside printable ASCII: \(outOfRange.map { String($0.value, radix: 16) })")
        }
    }

    // MARK: - H3: prefix and suffix literals

    /// **Row H3, SP-H8.** `titlePrefix == "KlassTerm "`,
    /// `titleSuffix == " - resume handle of a KlassTerm pane; do not rename
    /// it"`, and the suffix is 54 characters (10 + 36 + 54 = 100).
    ///
    /// Production edit that makes this fail: change either constant's text
    /// or length.
    ///
    /// **Predicted RED before implementation**: both constants are
    /// `"STUB"` (and the suffix count is 4).
    @Test func thePrefixAndSuffixAreTheLiteralStrings() throws {
        try Self.checkLiteralPremises()
        #expect(HermesSessionHandle.titlePrefix == Self.titlePrefixLiteral)
        #expect(HermesSessionHandle.titleSuffix == Self.titleSuffixLiteral)
        #expect(HermesSessionHandle.titleSuffix.count == 54, "suffix length \(HermesSessionHandle.titleSuffix.count)")
        #expect(HermesSessionHandle.titlePrefix.count + 36 + HermesSessionHandle.titleSuffix.count == Self.hermesMaxTitleLength)
    }
}
