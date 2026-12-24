import Foundation
import Testing
@testable import KlassTerm

/// Hermes Agent Support, test batch 1: the `.hermes` kind, its decode and
/// persistence (rows K1-K4), the per-kind values other surfaces read (S10,
/// D2, D5, D10, D11) and the dormant view's text (U-4).
///
/// Every expected value is a literal copied from the plan ("Hermes Agent
/// Support - Plan", step 1 and step 7), never read back from the code under
/// test. Each per-property assertion sits in its own test so a wrong
/// property reddens its own row even when its neighbours are also wrong.
///
/// **Rows that are green as soon as `case hermes` exists.** K1, K2, K3 and
/// D5 are consequences of the case declaration alone (the synthesized
/// `init?(rawValue:)` that `CLIKind.recognised` and both ownership policies
/// call). The case is itself the batch 1 stub, so these rows cannot be red
/// before implementation; each test says so in its doc comment.
@MainActor
@Suite("Hermes Agent kind and text (batch 1)")
struct HermesCLIKindTests {

    // MARK: - Literals with independent provenance

    /// The plan's L3 fixture UUID.
    static let fixtureUUIDString = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
    /// `"KlassTerm " + fixtureUUIDString.lowercased() + " - do not rename"`,
    /// written out by hand (Amendment 2, D7 and section 5.1): 10 + 36 + 16
    /// = 62 characters, leaving room under Hermes's 100-character cap for
    /// the ` #N` lineage suffix a `/branch` child gets.
    static let fixtureTitle = "KlassTerm e621e1f8-c36c-495a-93fc-0c247a3e6e5f - do not rename"

    /// Amendment 2 section 5.1: the dormant line, `"Hermes session: "` (16)
    /// + the 62-character title = 78 characters, written out by hand.
    static let fixtureSessionLine = "Hermes session: KlassTerm e621e1f8-c36c-495a-93fc-0c247a3e6e5f - do not rename"

    /// Amendment 1 step 1, verbatim (adds the environment clause).
    static let capabilityLimitsLiteral = "Hermes Agent runs its sessions in a shared background gateway that KlassTerm cannot configure per pane, so Hermes panes have no attention status, no peer messaging, and no KlassTerm MCP servers; they use your Hermes configuration and do not receive KlassTerm's environment variables. Closing a pane disconnects it from the session and may leave a running turn going."

    private static func fixtureUUID() throws -> UUID {
        let id = try #require(UUID(uuidString: fixtureUUIDString), "premise: the fixture UUID literal parses")
        try #require(id.uuidString == fixtureUUIDString, "premise: the fixture UUID's own uuidString is the uppercase literal")
        return id
    }

    // MARK: - K3: the case list

    /// **Row K3.** `.hermes` sits between `.codex` and `.shell` (the chooser
    /// follows `allCases`) and its raw value, the on-disk `pane.cli` value,
    /// is exactly `"hermes"`.
    ///
    /// Production edit that makes this fail: declare the case after
    /// `.shell`, or give it a raw value other than `"hermes"` (for example
    /// `"hermes-agent"`). **Predicted GREEN before implementation**: the
    /// case declaration is the stub.
    @Test func hermesIsTheThirdCaseAndItsRawValueIsHermes() {
        #expect(CLIKind.allCases == [.claude, .codex, .hermes, .shell])
        #expect(CLIKind.allCases.map(\.rawValue) == ["claude", "codex", "hermes", "shell"])
        #expect(CLIKind(rawValue: "hermes") == .hermes)
    }

    // MARK: - K4: per-kind values, one property per test

    /// **Row K4, `displayName`.** Production edit that makes this fail:
    /// return anything but `"Hermes Agent"` for `.hermes` ("Hermes", the
    /// raw value). **Predicted RED**: `"STUB"`.
    @Test func hermesDisplayNameIsHermesAgent() {
        #expect(CLIKind.hermes.displayName == "Hermes Agent")
        #expect([CLIKind.claude, .codex, .shell].map(\.displayName) == ["Claude Code", "Codex", "Terminal"], "the other kinds' names must be unchanged")
    }

    /// **Row K4, `kindSymbol` (Q3).** Production edit that makes this fail:
    /// give `.hermes` another glyph, or reuse `"terminal"`/`"hexagon"`.
    /// **Predicted RED**: `"STUB"`.
    @Test func hermesKindSymbolIsPaperplane() {
        #expect(CLIKind.hermes.kindSymbol == "paperplane")
        #expect([CLIKind.claude, .codex, .shell].map(\.kindSymbol) == ["asterisk", "hexagon", "terminal"], "the other kinds' glyphs must be unchanged")
    }

    /// **Row K4, `kindTint` (Q3).** Production edit that makes this fail:
    /// tint Hermes with Claude's or Codex's brand colour. **Predicted RED**:
    /// `.claude`.
    @Test func hermesKindTintIsNeutral() {
        #expect(CLIKind.hermes.kindTint == .neutral)
        #expect(CLIKind.claude.kindTint == .claude)
        #expect(CLIKind.codex.kindTint == .codex)
        #expect(CLIKind.shell.kindTint == .neutral)
    }

    /// **Row K4, `closeSignal` (Q7).** Production edit that makes this
    /// fail: close a Hermes pane with SIGHUP (the shell's signal) or
    /// SIGKILL. **Predicted RED**: SIGKILL (9).
    @Test func hermesClosesWithSIGTERM() {
        #expect(CLIKind.hermes.closeSignal == SIGTERM)
        #expect(CLIKind.claude.closeSignal == SIGTERM)
        #expect(CLIKind.codex.closeSignal == SIGTERM)
        #expect(CLIKind.shell.closeSignal == SIGHUP)
    }

    /// **Row K4, `carriesConversation`.** A Hermes pane holds a resumable
    /// handle, so it carries a conversation. Production edit that makes
    /// this fail: return `false` for `.hermes` (the shell's value).
    /// **Predicted RED**: `false`.
    @Test func hermesCarriesAConversation() {
        #expect(CLIKind.hermes.carriesConversation == true)
        #expect(CLIKind.shell.carriesConversation == false, "paired negative: the terminal kind still carries none")
    }

    /// **Row K4, `supportsPerSpawnChannels` (SP-H3).** Only Claude and
    /// Codex take per-spawn hooks and MCP servers. Every case is asserted,
    /// so a constant answer fails on one side.
    ///
    /// Production edit that makes this fail: return `true` for `.hermes`,
    /// or define the property as `carriesConversation`. **Predicted RED**:
    /// the stub inverts every arm (`[false, false, true, true]`).
    @Test func onlyClaudeAndCodexSupportPerSpawnChannels() {
        #expect(CLIKind.claude.supportsPerSpawnChannels == true)
        #expect(CLIKind.codex.supportsPerSpawnChannels == true)
        #expect(CLIKind.hermes.supportsPerSpawnChannels == false)
        #expect(CLIKind.shell.supportsPerSpawnChannels == false)
    }

    /// **Row K4, `hookTrustDisclosure` (W11).** KlassTerm passes Hermes no
    /// trust-widening flag, so there is nothing to disclose. The Codex arm
    /// is the paired positive.
    ///
    /// Production edit that makes this fail: give `.hermes` a trust
    /// disclosure (or Codex's). **Predicted RED**: `"STUB"`.
    @Test func hermesHasNoHookTrustDisclosure() throws {
        #expect(CLIKind.hermes.hookTrustDisclosure == nil)
        let codex = try #require(CLIKind.codex.hookTrustDisclosure, "paired positive: Codex still discloses its flag")
        #expect(codex.contains("--dangerously-bypass-hook-trust"))
    }

    /// **Row K4, `capabilityLimitsDisclosure` (Q4).** Exactly the plan's
    /// step 1 literal for `.hermes`, `nil` for every other kind.
    ///
    /// Production edit that makes this fail: reword the Hermes text, or
    /// return it (or any text) for another kind. **Predicted RED**: every
    /// arm is `"STUB"`.
    @Test func onlyHermesCarriesTheCapabilityLimitsDisclosure() {
        #expect(CLIKind.hermes.capabilityLimitsDisclosure == Self.capabilityLimitsLiteral)
        #expect(CLIKind.claude.capabilityLimitsDisclosure == nil)
        #expect(CLIKind.codex.capabilityLimitsDisclosure == nil)
        #expect(CLIKind.shell.capabilityLimitsDisclosure == nil)
    }

    // MARK: - K1 and K2: persistence and tolerant decode

    private func makeTempDirectory() throws -> URL {
        let url = TestScratch.root
            .appendingPathComponent("klassterm-hermes-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// **Row K1.** A pane inserted with `cli: .hermes` is stored as bare
    /// TEXT `hermes` and reloads as `.hermes` through `loadAll()`. The
    /// Claude sibling proves the column is not a constant.
    ///
    /// Production edit that makes this fail: give `CLIKind` a custom
    /// `encode(to:)` that writes a keyed container, or map `.hermes` to
    /// another raw value. **Predicted GREEN before implementation**: the
    /// case declaration is the stub.
    @Test func aHermesPaneIsStoredAsBareTextAndReloadsAsHermes() async throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("klassterm.sqlite")
        let database = try KlassTermDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Hermes")
        let claude = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-k1-claude",
                                displayName: "Claude", cli: .claude, ordinal: 0)
        let hermes = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-k1-hermes",
                                displayName: "Hermes", cli: .hermes, ordinal: 1)
        _ = try store.insertPane(claude)
        _ = try store.insertPane(hermes)
        let hermesID = hermes.id.rawValue.uuidString.lowercased()
        try #require(try await SQLite3CLI.run(dbURL.path, "SELECT count(*) FROM pane;").stdout == "2", "premise: both panes were inserted")

        #expect(try await SQLite3CLI.run(dbURL.path, "SELECT cli FROM pane WHERE id = '\(hermesID)';").stdout == "hermes")
        #expect(try await SQLite3CLI.run(dbURL.path, "SELECT typeof(cli) FROM pane WHERE id = '\(hermesID)';").stdout == "text")
        #expect(try await SQLite3CLI.run(dbURL.path, "SELECT count(DISTINCT cli) FROM pane;").stdout == "2", "paired positive: two different values were written")

        let reloaded = try store.loadAll().panes.sorted { $0.ordinal < $1.ordinal }
        #expect(reloaded.map(\.cli) == [CLIKind.claude, .hermes])
    }

    /// **Row K2 (SP-H4), the parser trailing-junk row.** Each near miss
    /// degrades its own row to `.claude` while the exact `"hermes"` and
    /// `"codex"` rows in the same `loadAll()` keep their kinds.
    ///
    /// - `"hermes "` and `" hermes"` defeat `trimmingCharacters`.
    /// - `"Hermes"` and `"HERMES"` defeat `lowercased()`.
    /// - `"hermesX"` defeats `hasPrefix`.
    ///
    /// The NUL-suffixed spelling is the next test: it cannot travel through
    /// the `sqlite3` CLI's argv.
    ///
    /// Production edit that makes this fail: trim, lowercase, or
    /// prefix-match inside `CLIKind.recognised(_:)`. **Predicted GREEN
    /// before implementation**: the case declaration is the stub.
    @Test func everyNearMissHermesSpellingDegradesToClaudeAndTheExactOneDoesNot() async throws {
        let rawValues = ["hermes ", " hermes", "Hermes", "HERMES", "hermesX", "hermes", "codex"]
        let dbURL = try makeTempDirectory().appendingPathComponent("klassterm.sqlite")
        let database = try KlassTermDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly)
        let store = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try store.createWorkstream(name: "Near misses")
        for (index, raw) in rawValues.enumerated() {
            let pane = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-k2-\(index)",
                                  displayName: "Raw \(index)", ordinal: index)
            _ = try store.insertPane(pane)
            let paneID = pane.id.rawValue.uuidString.lowercased()
            let run = try await SQLite3CLI.run(dbURL.path, "UPDATE pane SET cli = '\(raw)' WHERE id = '\(paneID)';")
            try #require(run.status == 0, "setup: writing the raw cli value was rejected: \(run.stderr)")
        }
        try #require(
            try await SQLite3CLI.run(dbURL.path, "SELECT count(*) FROM pane WHERE cli = 'hermes ' OR cli = ' hermes';").stdout == "2",
            "premise: the padded spellings reached the column with their whitespace intact"
        )

        let panes = try store.loadAll().panes.sorted { $0.ordinal < $1.ordinal }
        try #require(panes.count == rawValues.count, "premise: every row came back, so the assertion is about values and not a lost snapshot")
        #expect(panes.map(\.cli) == [
            CLIKind.claude, // "hermes "
            .claude,        // " hermes"
            .claude,        // "Hermes"
            .claude,        // "HERMES"
            .claude,        // "hermesX"
            .hermes,        // "hermes", the genuine one
            .codex,         // "codex", the sibling genuine one
        ])
    }

    /// **Row K2, the NUL-suffixed spelling.** Decoded through `CLIKind`'s
    /// own `init(from:)` (the path `loadAll()` uses) from a JSON string,
    /// because a NUL byte cannot be passed to `/usr/bin/sqlite3` as an
    /// argument. The exact spelling is the paired positive.
    ///
    /// Production edit that makes this fail: strip control characters or
    /// truncate at NUL inside `CLIKind.recognised(_:)`. **Predicted GREEN
    /// before implementation**: the case declaration is the stub.
    @Test func aNULSuffixedHermesDegradesToClaude() throws {
        let decoder = JSONDecoder()
        let withNUL = Data(#""hermes\u0000""#.utf8)
        let raw = try decoder.decode(String.self, from: withNUL)
        try #require(raw.utf8.count == 7 && raw.hasPrefix("hermes"), "premise: the fixture decodes to \"hermes\" plus one NUL")
        #expect(try decoder.decode(CLIKind.self, from: withNUL) == .claude)
        #expect(try decoder.decode(CLIKind.self, from: Data(#""hermes""#.utf8)) == .hermes)
    }

    // MARK: - S10: needs-you availability

    private func makeSession(cli: CLIKind) throws -> PaneSession {
        let session = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: false,
            cli: cli,
            locator: PerWindowWorkspaceFixture.succeedingLocator()
        )
        try #require(session.cli == cli, "fixture premise: a \(cli) pane")
        return session
    }

    /// **Row S10 (Q5).** A Hermes pane reports why it cannot say it is
    /// blocked, with the plan's literal reason. Claude's `.available` is
    /// the paired positive.
    ///
    /// Production edit that makes this fail: return `.available` or
    /// `.notApplicable` for `.hermes`, or reword the reason. **Predicted
    /// RED**: `.available`.
    @Test func aHermesPaneSaysItDoesNotReportItsState() throws {
        let hermes = try makeSession(cli: .hermes)
        #expect(hermes.needsYouAvailability == .unavailable("Hermes Agent does not report its state to KlassTerm"))
        let claude = try makeSession(cli: .claude)
        #expect(claude.needsYouAvailability == .available)
    }

    // MARK: - D2: peer auto-deliver and context budget

    /// **Row D2 (SP-H6).** Auto-deliver is never offered to a Hermes pane.
    ///
    /// Production edit that makes this fail: return `true` for `.hermes`
    /// in `PeerAutoDeliverEligibility.isOffered(cli:)`. **Predicted RED**:
    /// `true`.
    @Test func autoDeliverIsNeverOfferedToHermes() {
        #expect(PeerAutoDeliverEligibility.isOffered(cli: .hermes) == false)
        #expect(PeerAutoDeliverEligibility.isOffered(cli: .claude) == true)
        #expect(PeerAutoDeliverEligibility.isOffered(cli: .codex) == true)
    }

    /// **Row D2.** A Hermes pane has no peer context budget.
    ///
    /// Production edit that makes this fail: give `.hermes` Claude's or
    /// Codex's budget. **Predicted RED**: `Int.max`.
    @Test func hermesHasNoPeerContextBudget() {
        #expect(PeerMessageLimits.contextBudget(for: .hermes) == 0)
        #expect(PeerMessageLimits.contextBudget(for: .claude) == 8_000)
        #expect(PeerMessageLimits.contextBudget(for: .codex) == 6_000)
    }

    // MARK: - D5: auto-compaction and network access ownership

    /// **Row D5, the policies.** Once `"hermes"` is recognised, neither the
    /// Claude auto-compaction override nor the Codex network setting owns a
    /// Hermes pane. The near miss `"Hermes"` degrades to Claude and so
    /// still owns a Claude override (paired positive for the first half);
    /// `"codex"` owns the Codex setting (paired positive for the second).
    ///
    /// Production edit that makes this fail: write `ownsOverride` as
    /// `recognised(rawCLI) != .codex`, or `ownsSetting` as `!= .claude`.
    /// **Predicted GREEN before implementation**: both policies call
    /// `CLIKind.recognised`, which recognises `"hermes"` as soon as the case
    /// exists (at the base commit `"hermes"` was unrecognised and so OWNED a
    /// Claude override).
    @Test func neitherOwnershipPolicyOwnsAHermesPane() {
        #expect(ClaudeAutoCompactionPolicy.ownsOverride(rawCLI: "hermes", rawKind: "terminal") == false)
        #expect(ClaudeAutoCompactionPolicy.ownsOverride(rawCLI: "claude", rawKind: "terminal") == true)
        #expect(ClaudeAutoCompactionPolicy.ownsOverride(rawCLI: "Hermes", rawKind: "terminal") == true)
        #expect(CodexNetworkAccessPolicy.ownsSetting(rawCLI: "hermes", rawKind: "terminal") == false)
        #expect(CodexNetworkAccessPolicy.ownsSetting(rawCLI: "codex", rawKind: "terminal") == true)
    }

    /// **Row D5, the stores.** Both stores refuse a Hermes pane
    /// `.unsupportedPane` through their own owner SQL, while the matching
    /// owner in the same database reads without error.
    ///
    /// Production edit that makes this fail: let either store's owner check
    /// accept any `terminal` pane, or accept `"hermes"` explicitly.
    /// **Predicted GREEN before implementation**: same reason as the policy
    /// test above.
    @Test func bothStoresRefuseAHermesPane() throws {
        let dbURL = try makeTempDirectory().appendingPathComponent("klassterm.sqlite")
        let database = try KlassTermDatabase.open(fileURL: dbURL, legacyRegistryURL: nil)
        try #require(!database.isReadOnly && database.openWarning == nil)
        let workstreams = GRDBWorkstreamStore(queue: database.queue)
        let workstream = try workstreams.createWorkstream(name: "Owners")
        let claude = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d5-claude",
                                displayName: "Claude", claudeSessionId: UUID(), cli: .claude, ordinal: 0)
        let codex = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d5-codex",
                               displayName: "Codex", claudeSessionId: UUID(), cli: .codex, ordinal: 1)
        let hermes = PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: "/tmp/klassterm-hermes-d5-hermes",
                                displayName: "Hermes", claudeSessionId: UUID(), cli: .hermes, ordinal: 2)
        for pane in [claude, codex, hermes] { _ = try workstreams.insertPane(pane) }
        try #require(try workstreams.loadAll().panes.map(\.cli) == [.claude, .codex, .hermes], "premise: the three owners persisted with their kinds")

        let compaction = GRDBClaudeAutoCompactionStore(queue: database.queue, isReadOnly: database.isReadOnly)
        #expect(throws: ClaudeAutoCompactionError.unsupportedPane) { try compaction.readOverride(paneID: hermes.id) }
        #expect(throws: Never.self) { try compaction.readOverride(paneID: claude.id) }

        let network = GRDBCodexNetworkAccessStore(queue: database.queue, isReadOnly: database.isReadOnly)
        #expect(throws: CodexNetworkAccessError.unsupportedPane) { try network.readPaneSetting(paneID: hermes.id) }
        #expect(throws: Never.self) { try network.readPaneSetting(paneID: codex.id) }
    }

    // MARK: - D10: composer keystrokes

    /// **Row D10.** Every keystroke on a Hermes pane is a draft keystroke,
    /// including the four encodings Claude exempts. Claude's exemption of a
    /// lone carriage return is the paired positive: it proves the slices
    /// can discriminate.
    ///
    /// Production edit that makes this fail: route `.hermes` to Claude's
    /// `classify(slice) == .draft` arm, or return `false`. **Predicted
    /// RED**: `false` for every slice.
    @Test func everyHermesKeystrokeIsADraft() {
        let slices: [[UInt8]] = [
            [0x0d],                               // Return
            [0x1b, 0x5b, 0x31, 0x33, 0x75],       // kitty Return
            [0x1b, 0x5b, 0x5a],                   // Shift-Tab
            [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75], // kitty Shift-Tab
            [0x61],                               // "a"
            [0x1b],                               // Esc
            [0x03],                               // Ctrl-C
        ]
        for slice in slices {
            #expect(ComposerKeystroke.isDraft(slice[...], cli: .hermes) == true, "a Hermes keystroke \(slice) was not a draft")
        }
        #expect(ComposerKeystroke.isDraft([UInt8(0x0d)][...], cli: .claude) == false, "paired positive: Claude exempts a lone Return")
    }

    // MARK: - D11: raise reason

    /// **Row D11.** A `PermissionRequest` never raises needs-you on a
    /// Hermes pane (no hook can reach one). Claude's raise is the paired
    /// positive.
    ///
    /// Production edit that makes this fail: give `.hermes` Claude's
    /// `"Needs your permission"` arm. **Predicted RED**: `"STUB"`.
    @Test func aPermissionRequestRaisesNothingOnHermes() {
        let event = HookEvent(hookEventName: "PermissionRequest", promptID: "h1")
        #expect(PaneAttentionSignal.raiseReason(for: event, kind: .hermes) == nil)
        #expect(PaneAttentionSignal.raiseReason(for: event, kind: .claude) == "Needs your permission")
    }

    // MARK: - U-4: the dormant view

    /// **Row U-4, `noSessionText`.** Production edit that makes this fail:
    /// give `.hermes` Codex's "until it starts" wording or the shell's.
    /// **Predicted RED**: `"STUB"`.
    @Test func aHermesPaneWithNoHandleSaysNoSessionYet() {
        #expect(DormantPaneView.noSessionText(cli: .hermes) == "No session yet")
        #expect(DormantPaneView.noSessionText(cli: .codex) == "No session ID until Codex starts", "the Codex wording must be unchanged")
    }

    /// **Row U-4, `sessionLineText`.** A Hermes pane names the Hermes
    /// session title it resumes (the lowercase handle), so the user can
    /// find it in `hermes sessions list`; with no handle it falls back to
    /// "No session yet". Claude's uppercase line is the paired control.
    ///
    /// Production edit that makes this fail: show `"Session: <UPPERCASE
    /// uuid>"` for Hermes (the title would then not match what Hermes
    /// stores), or treat Hermes like the shell. **Predicted RED**: `"STUB"`.
    /// **Predicted RED at the B6 stub** (Amendment 2): only the Hermes line
    /// with a handle (the stub's title is Amendment 1's 100 characters, so
    /// the line is 116, not the 78-character literal).
    @Test func aHermesSessionLineNamesTheHermesTitle() throws {
        try #require(Self.fixtureTitle.count == 62, "premise: the fixture title literal is 62 characters")
        try #require(Self.fixtureSessionLine.count == 16 + 62, "premise: the session line literal is 78 characters")
        try #require(Self.fixtureSessionLine == "Hermes session: " + Self.fixtureTitle, "premise: the two literals agree")
        let id = try Self.fixtureUUID()
        #expect(DormantPaneView.sessionLineText(cli: .hermes, sessionID: id) == Self.fixtureSessionLine)
        #expect(DormantPaneView.sessionLineText(cli: .hermes, sessionID: nil) == "No session yet")
        #expect(DormantPaneView.sessionLineText(cli: .claude, sessionID: id) == "Session: " + Self.fixtureUUIDString, "the Claude line must be unchanged")
    }

    /// **Row U-4, `dormantActionTitle`.** Production edit that makes this
    /// fail: label a Hermes pane's action "Start Shell". **Predicted RED**:
    /// `"STUB"`.
    @Test func aDormantHermesPaneOffersResume() {
        #expect(DormantPaneView.dormantActionTitle(cli: .hermes) == "Resume")
        #expect(DormantPaneView.dormantActionTitle(cli: .shell) == "Start Shell", "paired control: the shell's title is different")
    }

    /// **Row U-4, `resumeFailedDetailText` (X1, X10; Amendment 1 step 7).**
    /// The Hermes detail names the title in curly quotes, says renaming the
    /// session back CAN reconnect the pane (review row 32: not guaranteed,
    /// since a newer `<title> #N` row still wins and an exact-title holder
    /// can block the rename), and says what Start fresh does. Claude's and
    /// Codex's are byte-identical to the literal inline in
    /// `DormantPaneView.stateContent` at the base.
    ///
    /// Production edit that makes this fail: promise that renaming back
    /// "reconnects this pane" (unhedged) instead of "can reconnect this
    /// pane"; drop the rename-back recovery; show the uppercase id or the
    /// 46-character plan-era title for Hermes; or change the Claude/Codex
    /// sentence.
    /// **Predicted RED at `fd2ff1f` (review row 32)**: only the Hermes arm,
    /// whose production text still says "reconnects this pane".
    /// **Predicted RED**: every arm of the stub is `"STUB"`.
    /// **Predicted RED at the B6 stub** (Amendment 2, section 5.1 literal):
    /// only the Hermes arm (the stub's quoted title is Amendment 1's
    /// 100-character one); the Claude and Codex arms pass.
    @Test func resumeFailedDetailNamesTheHermesTitleAndKeepsTheOtherCLIsText() throws {
        let id = try Self.fixtureUUID()
        let reason = "exited with status 1"
        #expect(
            DormantPaneView.resumeFailedDetailText(cli: .hermes, sessionID: id, exitReason: reason)
                == "Hermes could not resume the session titled \u{201C}KlassTerm e621e1f8-c36c-495a-93fc-0c247a3e6e5f - do not rename\u{201D} (exited with status 1). If that session still exists under another title, renaming it back to this title in Hermes can reconnect this pane. Start fresh session creates a new Hermes session for this pane."
        )
        #expect(
            DormantPaneView.resumeFailedDetailText(cli: .claude, sessionID: id, exitReason: reason)
                == "Session E621E1F8-C36C-495A-93FC-0C247A3E6E5F could not be resumed (exited with status 1)."
        )
        #expect(
            DormantPaneView.resumeFailedDetailText(cli: .codex, sessionID: id, exitReason: reason)
                == "Session E621E1F8-C36C-495A-93FC-0C247A3E6E5F could not be resumed (exited with status 1)."
        )
    }

    /// **Row U-4, the wiring.** The `.resumeFailed` branch of
    /// `DormantPaneView.stateContent` renders
    /// `resumeFailedDetailText(cli: session.cli, ...)` inside a `Text(`,
    /// and the old inline Claude-only literal is gone. Vacuity guard: the
    /// file was read and still has a `.resumeFailed` branch.
    ///
    /// Production edit that makes this fail: leave the inline
    /// `Text("Session \(sessionID.uuidString) could not be resumed ...")`
    /// in place (every Hermes resume failure would then show the uppercase
    /// id and no hedge, while the helper above passes). **Predicted RED**:
    /// the stub does not wire the helper.
    @Test func theResumeFailedBranchRendersTheDetailHelper() throws {
        let thisFile = URL(fileURLWithPath: #filePath)
        let source = thisFile.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("KlassTerm/UI/DormantPaneView.swift")
        let raw = try String(contentsOf: source, encoding: .utf8)
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)
        try #require(stripped.contains("case .resumeFailed(let sessionID"), "vacuity guard: DormantPaneView.swift was read and still has a .resumeFailed branch")
        let branch = try #require(
            stripped.range(of: "case .resumeFailed(let sessionID").map { String(stripped[$0.lowerBound...]) },
            "premise: the branch text can be sliced"
        )
        let branchEnd = branch.range(of: "default:").map { String(branch[..<$0.lowerBound]) } ?? branch
        let rendersHelper = branchEnd.contains("Text(Self.resumeFailedDetailText(cli: session.cli")
            || branchEnd.contains("Text(DormantPaneView.resumeFailedDetailText(cli: session.cli")
        #expect(rendersHelper, "the .resumeFailed branch does not render resumeFailedDetailText for the pane's own CLI")
        #expect(!branchEnd.contains("could not be resumed ("), "the old inline Claude-only detail literal is still in the .resumeFailed branch")
    }
}
