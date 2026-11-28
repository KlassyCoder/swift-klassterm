import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, plan section 5.2: the name, entry, URL and cap
/// rules (rows R13, R15 to R17, R24, R35, R37, R70, R71; properties SP-M10,
/// SP-M13). Pure: no store, no registry.
///
/// Every expected value is written from the plan's text, never read back
/// from `MCPServerValidation`. Every refusal has its permit in the same
/// test, so the stub's blanket `.unsupportedTransport` cannot pass either
/// half.
@Suite("MCP server validation (MCP Server Definitions)")
struct MCPServerValidationTests {
    private typealias X = MCPFixture

    private func validate(_ draft: MCPServerDraft, editingID: UUID? = nil, existing: [MCPServerRecord] = [], liveProjects: Set<UUID> = [], liveWorkstreams: Set<WorkstreamID> = []) -> MCPServerValidationError? {
        MCPServerValidation.validate(draft, editingID: editingID, existing: existing, liveProjectIDs: liveProjects, liveWorkstreamIDs: liveWorkstreams)
    }

    // MARK: - SP-M10, R16: the server name rule

    /// **SP-M10 / R16.** The name rule is the intersection both CLIs accept,
    /// `[A-Za-z0-9_-]{1,32}` counted in bytes: `a.b` (Codex splits the `-c`
    /// key on `.`, measured M8), a space (Codex keeps the quotes, M8), a
    /// non-ASCII letter and 33 bytes are refused; `ok-name_1` and exactly 32
    /// bytes are accepted.
    ///
    /// Production edit that makes this fail: allow `.` in names; count
    /// characters instead of bytes; or cap at 31 or 33.
    @Test func theServerNameRuleIsTheIntersectionOfBothCLIs() {
        #expect(MCPServerValidation.isValidServerName("ok-name_1"))
        #expect(MCPServerValidation.isValidServerName(String(repeating: "a", count: 32)))
        #expect(MCPServerValidation.isValidServerName("GitHub"))

        #expect(!MCPServerValidation.isValidServerName(""))
        #expect(!MCPServerValidation.isValidServerName("a.b"))
        #expect(!MCPServerValidation.isValidServerName("my server"))
        #expect(!MCPServerValidation.isValidServerName("\u{00FC}"))
        #expect(!MCPServerValidation.isValidServerName(String(repeating: "a", count: 33)))
        #expect(!MCPServerValidation.isValidServerName("a\"b"))
    }

    /// **R17.** `flightdeck`, in any case, is reserved for the sibling
    /// messaging server; a same-shaped unreserved name passes.
    ///
    /// Production edit that makes this fail: compare the reserved name
    /// case-sensitively (lets `FlightDeck` through), or drop the check.
    @Test func theFlightdeckNameIsReservedInAnyCase() {
        #expect(MCPServerValidation.reservedServerName == "flightdeck")
        #expect(validate(X.stdioDraft("flightdeck")) == .reservedName)
        #expect(validate(X.stdioDraft("FlightDeck")) == .reservedName)
        #expect(validate(X.stdioDraft("flightdecks")) == nil)
    }

    // MARK: - Entry names

    /// **Plan 5.2, R46's other half.** An environment entry name follows
    /// `UserEnvironment`'s syntax but is NOT subject to the pane's reserved
    /// list (a server may need its own `PATH`), and may not start with
    /// `FLIGHTDECK_MCP_` (Flightdeck's own secret variables).
    ///
    /// Production edit that makes this fail: reuse `UserEnvironment
    /// .reservedNames` for server env names (refuses `PATH`), or drop the
    /// prefix check.
    @Test func environmentEntryNamesAllowPATHButNotTheSecretPrefix() {
        #expect(MCPServerValidation.isValidEnvironmentName("PATH"))
        #expect(MCPServerValidation.isValidEnvironmentName("GITHUB_TOKEN"))
        #expect(MCPServerValidation.isValidEnvironmentName("_x1"))
        #expect(MCPServerValidation.isValidEnvironmentName("FLIGHTDECK_MCP"))

        #expect(!MCPServerValidation.isValidEnvironmentName("FLIGHTDECK_MCP_SECRET_1"))
        #expect(!MCPServerValidation.isValidEnvironmentName("FLIGHTDECK_MCP_X"))
        #expect(!MCPServerValidation.isValidEnvironmentName("1ABC"))
        #expect(!MCPServerValidation.isValidEnvironmentName("A-B"))
        #expect(!MCPServerValidation.isValidEnvironmentName(""))
    }

    /// **Plan 5.2.** A header name is 1 to 256 bytes of RFC 7230 `tchar`.
    ///
    /// Production edit that makes this fail: allow a space or `:` (header
    /// injection), or cap at a different length.
    @Test func headerNamesAreTokenCharactersUpTo256Bytes() {
        #expect(MCPServerValidation.isValidHeaderName("Authorization"))
        #expect(MCPServerValidation.isValidHeaderName("X-Api-Key"))
        #expect(MCPServerValidation.isValidHeaderName("!#$%&'*+-.^_`|~09az"))
        #expect(MCPServerValidation.isValidHeaderName(String(repeating: "h", count: 256)))

        #expect(!MCPServerValidation.isValidHeaderName(""))
        #expect(!MCPServerValidation.isValidHeaderName("bad header"))
        #expect(!MCPServerValidation.isValidHeaderName("a:b"))
        #expect(!MCPServerValidation.isValidHeaderName("a\u{0}b"))
        #expect(!MCPServerValidation.isValidHeaderName(String(repeating: "h", count: 257)))
    }

    // MARK: - R13, R15: uniqueness per scope

    /// **R13 and R15.** Renaming `y` onto an existing `x` at the same scope
    /// is refused; the same name at a DIFFERENT scope is allowed (it is an
    /// override, R15); a definition saved under its own unchanged name is
    /// not a duplicate of itself.
    ///
    /// Production edit that makes this fail: compare names across all
    /// scopes; or forget to exclude `editingID` from the comparison.
    @Test func aRenameIntoAnExistingNameIsRefused() {
        let x = X.stdio("x")
        let y = X.stdio("y")
        let workstream = WorkstreamID()

        #expect(validate(X.stdioDraft("x"), editingID: y.id, existing: [x, y]) == .duplicateNameInScope)
        #expect(validate(X.stdioDraft("x"), editingID: nil, existing: [x, y]) == .duplicateNameInScope)
        #expect(validate(X.stdioDraft("x", scope: .workstream(workstream)), editingID: nil, existing: [x, y], liveWorkstreams: [workstream]) == nil)
        #expect(validate(X.stdioDraft("x"), editingID: x.id, existing: [x, y]) == nil)
    }

    /// **R59's validation half.** A scope naming a project or workstream no
    /// longer live is refused; the live one is accepted.
    ///
    /// Production edit that makes this fail: skip the scope-liveness check.
    @Test func aScopeThatNoLongerExistsIsRefused() {
        let live = UUID()
        let dead = UUID()
        let liveWorkstream = WorkstreamID()
        #expect(validate(X.stdioDraft("n", scope: .project(dead)), liveProjects: [live]) == .scopeNoLongerExists)
        #expect(validate(X.stdioDraft("n", scope: .workstream(WorkstreamID())), liveWorkstreams: [liveWorkstream]) == .scopeNoLongerExists)
        #expect(validate(X.stdioDraft("n", scope: .project(live)), liveProjects: [live]) == nil)
        #expect(validate(X.stdioDraft("n", scope: .workstream(liveWorkstream)), liveWorkstreams: [liveWorkstream]) == nil)
    }

    // MARK: - stdio and http fields

    /// **Plan 5.2 stdio rules.** Blank command, a 1,025-byte command, 65
    /// arguments, a 32,769-byte argument and a NUL are each refused; the
    /// boundary values (1,024 bytes, 64 arguments, 32,768 bytes) are
    /// accepted.
    ///
    /// Production edit that makes this fail: move any boundary by one; or
    /// skip the NUL scan on arguments.
    @Test func stdioFieldsAreBoundedAtThePlansLimits() {
        #expect(validate(X.stdioDraft("n", command: "   ")) == .missingCommand)
        #expect(validate(X.stdioDraft("n", command: "/" + String(repeating: "c", count: 1_024))) == .commandTooLong)
        #expect(validate(X.stdioDraft("n", command: "/" + String(repeating: "c", count: 1_023))) == nil)
        #expect(validate(X.stdioDraft("n", arguments: Array(repeating: "a", count: 65))) == .tooManyArguments)
        #expect(validate(X.stdioDraft("n", arguments: Array(repeating: "a", count: 64))) == nil)
        #expect(validate(X.stdioDraft("n", arguments: [String(repeating: "a", count: 32_769)])) == .argumentTooLarge)
        #expect(validate(X.stdioDraft("n", arguments: [String(repeating: "a", count: 32_768)])) == nil)
        #expect(validate(X.stdioDraft("n", arguments: ["a\u{0}b"])) == .containsNUL)
        #expect(validate(X.stdioDraft("n", command: "/bin/a\u{0}b")) == .containsNUL)
    }

    /// **Plan 5.2 http rules, R56.** Only `http`/`https` with a host, no
    /// whitespace or control scalar, at most 2,048 bytes.
    ///
    /// Production edit that makes this fail: accept any scheme; accept a
    /// URL with an embedded space; or move the 2,048-byte boundary.
    @Test func httpURLsMustBeHttpOrHttpsWithAHost() {
        #expect(validate(X.httpDraft("h", url: "https://x.test/mcp")) == nil)
        #expect(validate(X.httpDraft("h", url: "http://127.0.0.1:8080/mcp")) == nil)
        #expect(validate(X.httpDraft("h", url: "ftp://x.test/mcp")) == .invalidURL)
        #expect(validate(X.httpDraft("h", url: "https://")) == .invalidURL)
        #expect(validate(X.httpDraft("h", url: "https://x.test/a b")) == .invalidURL)
        #expect(validate(X.httpDraft("h", url: "https://x.test/a\tb")) == .invalidURL)
        #expect(validate(X.httpDraft("h", url: "")) == .invalidURL)

        let prefix = "https://x.test/"
        let atLimit = prefix + String(repeating: "p", count: 2_048 - prefix.utf8.count)
        let overLimit = atLimit + "p"
        #expect(atLimit.utf8.count == 2_048, "fixture premise")
        #expect(validate(X.httpDraft("h", url: atLimit)) == nil)
        #expect(validate(X.httpDraft("h", url: overLimit)) == .urlTooLong)
    }

    // MARK: - Entries

    /// **R70.** Header names compare case-insensitively within a
    /// definition; environment names compare exactly (`FOO` and `foo` are
    /// two variables).
    ///
    /// Production edit that makes this fail: compare header names exactly
    /// (both `Authorization`s reach the server); or fold env names.
    @Test func headerNamesAreUniqueIgnoringCaseAndEnvNamesExactly() {
        var draft = X.httpDraft("h", headers: [X.entryDraft("Authorization", "a"), X.entryDraft("authorization", "b")])
        let refusal = validate(draft)
        if case .duplicateEntryName(.header, _) = refusal {} else {
            Issue.record("expected .duplicateEntryName(.header, _), got \(String(describing: refusal))")
        }
        draft.headers = [X.entryDraft("Authorization", "a"), X.entryDraft("X-Other", "b")]
        #expect(validate(draft) == nil)

        let env = X.stdioDraft("s", environment: [X.entryDraft("FOO", "1"), X.entryDraft("foo", "2")])
        #expect(validate(env) == nil)
        let envDuplicate = X.stdioDraft("s", environment: [X.entryDraft("FOO", "1"), X.entryDraft("FOO", "2")])
        #expect(validate(envDuplicate) == .duplicateEntryName(.environment, "FOO"))
    }

    /// **R71, R24.** A header value with CR, LF, another C0 control (HTAB
    /// excepted) or DEL is refused; HTAB and non-ASCII are accepted. An env
    /// value may carry a newline but never NUL.
    ///
    /// Production edit that makes this fail: allow CR/LF in header values
    /// (header injection); refuse HTAB; or allow NUL in any value.
    @Test func headerValuesRefuseLineBreaksAndControls() {
        for bad in ["a\r\nX-Injected: 1", "a\nb", "a\rb", "a\u{1F}b", "a\u{7F}b"] {
            let refusal = validate(X.httpDraft("h", headers: [X.entryDraft("X-Key", bad)]))
            if case .headerValueNotAllowed = refusal {} else {
                Issue.record("expected .headerValueNotAllowed for a control in a header value, got \(String(describing: refusal))")
            }
        }
        #expect(validate(X.httpDraft("h", headers: [X.entryDraft("X-Key", "a\tb \u{00E9}")])) == nil)
        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("K", "line1\nline2")])) == nil)
        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("K", "a\u{0}b")])) == .containsNUL)
    }

    /// **Plan 5.2 entry rules.** An env entry named with the reserved prefix
    /// is an invalid entry name; an invalid header name likewise; a value
    /// over 32,768 bytes is too large; 33 entries of one kind is too many;
    /// a new secure entry with no value is missing its value.
    ///
    /// Production edit that makes this fail: skip any one of those checks.
    @Test func entryRulesRefuseEachBadShapeAndAcceptItsNeighbour() {
        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("FLIGHTDECK_MCP_SECRET_1", "v")])) == .invalidEntryName(.environment, "FLIGHTDECK_MCP_SECRET_1"))
        #expect(validate(X.httpDraft("h", headers: [X.entryDraft("bad header", "v")])) == .invalidEntryName(.header, "bad header"))
        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("K", String(repeating: "v", count: 32_769))])) == .valueTooLarge("K"))
        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("K", String(repeating: "v", count: 32_768))])) == nil)

        let thirtyThree = (0..<33).map { X.entryDraft("K\($0)", "v") }
        #expect(validate(X.stdioDraft("s", environment: thirtyThree)) == .tooManyEntries(.environment))
        #expect(validate(X.stdioDraft("s", environment: Array(thirtyThree.prefix(32)))) == nil)

        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("TOKEN", "", isSecure: true)])) == .missingValue("TOKEN"))
        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("TOKEN", "t", isSecure: true)])) == nil)
    }

    /// **R20's save half.** A draft for a transport this build does not
    /// know is refused; the same draft as stdio is accepted (the permit, so
    /// the stub's blanket refusal cannot pass).
    ///
    /// Production edit that makes this fail: accept `.unsupported` drafts.
    @Test func anUnsupportedTransportCannotBeSavedButStdioCan() {
        var draft = X.stdioDraft("s")
        draft.transport = .unsupported("sse")
        #expect(validate(draft) == .unsupportedTransport)
        draft.transport = .stdio
        #expect(validate(draft) == nil)
    }

    // MARK: - R37: the server limit

    /// **R37.** With 64 definitions stored, a new one is refused; editing
    /// one of the 64 is not an addition and is accepted; with 63 a new one
    /// is accepted.
    ///
    /// Production edit that makes this fail: count the edited definition as
    /// a new one; or move the limit.
    @Test func the65thServerIsRefusedButEditingAtTheLimitIsNot() {
        let sixtyFour = (0..<64).map { X.stdio("s\($0)") }
        #expect(validate(X.stdioDraft("new"), existing: sixtyFour) == .serverLimitReached)
        let editedID = sixtyFour.first?.id
        #expect(editedID != nil, "fixture premise: sixty-four servers were built")
        #expect(validate(X.stdioDraft("s0-renamed"), editingID: editedID, existing: sixtyFour) == nil)
        #expect(validate(X.stdioDraft("new"), existing: Array(sixtyFour.prefix(63))) == nil)
    }

    // MARK: - Secure-count guard (plan 5.8 last bullet)

    /// **Plan 5.8, the secure-count guard.** Two stored servers with 32
    /// secure entries each make 64: one more secure entry anywhere is
    /// refused; a new server with only plain entries is accepted.
    ///
    /// Production edit that makes this fail: count secure entries per
    /// server rather than in total; or move the 64.
    @Test func the65thSecureEntryIsRefused() {
        let a = X.stdio("a", environment: (0..<32).map { X.secure(.environment, "A\($0)", valueBytes: 1, ordinal: $0) })
        let b = X.stdio("b", environment: (0..<32).map { X.secure(.environment, "B\($0)", valueBytes: 1, ordinal: $0) })
        #expect(validate(X.stdioDraft("c", environment: [X.entryDraft("T", "t", isSecure: true)]), existing: [a, b]) == .tooManySecureEntries)
        #expect(validate(X.stdioDraft("c", environment: [X.entryDraft("T", "t")]), existing: [a, b]) == nil)
    }

    // MARK: - R35, SP-M13: the save-time byte cap (plan 5.8 literals)

    /// **Plan 5.8 arithmetic, the save-time measure.** One stdio server
    /// `s1`, command `/bin/echo`, one 32,000-byte argument: its `-c` pair
    /// measures 3 + 32,060 = 32,063. Four such: 128,252. The http server `h`
    /// with one secure `Authorization` header stored at `valueBytes` v
    /// measures 118 (its `-c` pair) + 25 + v. A disabled server counts for
    /// nothing.
    ///
    /// Production edit that makes this fail: leave out the `+ 1` per
    /// element; count disabled definitions; or count a secure value by
    /// anything but its stored `valueBytes`.
    @Test func saveTimeBytesMatchThePlansArithmetic() {
        let servers = (1...4).map { X.stdio("s\($0)", arguments: [X.bigArgument]) }
        let h = X.http("h", headers: [X.secure(.header, "Authorization", valueBytes: 2_677)])
        let disabled = X.stdio("s9", arguments: [X.bigArgument], isEnabled: false)

        #expect(MCPServerValidation.saveTimeBytes(Array(servers.prefix(1))) == 32_063)
        #expect(MCPServerValidation.saveTimeBytes(servers) == 128_252)
        #expect(MCPServerValidation.saveTimeBytes([h]) == 118 + 25 + 2_677)
        #expect(MCPServerValidation.saveTimeBytes(servers + [h]) == 131_072)
        #expect(MCPServerValidation.saveTimeBytes(servers + [disabled]) == 128_252)
    }

    /// **SP-M13 at save, the plan's boundary pair.** Four stored servers
    /// plus a fifth: `.totalTooLarge(limit: 131_072, measured: 160_315)`.
    /// Four stored plus `h` whose typed secure header value is 2,677 bytes:
    /// exactly 131,072, accepted; 2,678 bytes: 131,073, refused. Three
    /// stored plus a disabled fourth plus a new fourth: accepted (disabled
    /// definitions count for nothing).
    ///
    /// Production edit that makes this fail (the plan's SP-M13 falsifier):
    /// remove the save-time check; or compare with `<` instead of `<=`.
    @Test func theSaveTimeCapRefusesOneByteOver() {
        let four = (1...4).map { X.stdio("s\($0)", arguments: [X.bigArgument]) }
        #expect(validate(X.stdioDraft("s5", arguments: [X.bigArgument]), existing: four) == .totalTooLarge(limit: 131_072, measured: 160_315))

        let atCap = X.httpDraft("h", headers: [X.entryDraft("Authorization", String(repeating: "t", count: 2_677), isSecure: true)])
        let overCap = X.httpDraft("h", headers: [X.entryDraft("Authorization", String(repeating: "t", count: 2_678), isSecure: true)])
        #expect(validate(atCap, existing: four) == nil)
        #expect(validate(overCap, existing: four) == .totalTooLarge(limit: 131_072, measured: 131_073))

        let threePlusDisabled = Array(four.prefix(3)) + [X.stdio("s9", arguments: [X.bigArgument], isEnabled: false)]
        #expect(validate(X.stdioDraft("s4", arguments: [X.bigArgument]), existing: threePlusDisabled) == nil)
    }

    // MARK: - Amendment 1

    /// **Amendment 1 finding 6.** `isReservedServerName` is the
    /// case-insensitive reserved check `validate`, `effective` and
    /// `notAppliedReason` all share; a longer name is not reserved.
    ///
    /// Production edit that makes this fail: compare case-sensitively; or
    /// match by prefix.
    @Test func theReservedNameHelperIgnoresCase() {
        #expect(MCPServerValidation.isReservedServerName("flightdeck"))
        #expect(MCPServerValidation.isReservedServerName("FlightDeck"))
        #expect(MCPServerValidation.isReservedServerName("FLIGHTDECK"))
        #expect(!MCPServerValidation.isReservedServerName("flightdecks"))
        #expect(!MCPServerValidation.isReservedServerName("gh"))
    }

    /// **Amendment 1 finding 3, A1-R8.** An HTTP draft carrying a hidden
    /// environment entry with an invalid name is not refused: the unused
    /// kind is ignored by validation. Paired control: the same entry on a
    /// stdio draft is refused.
    ///
    /// Production edit that makes this fail: validate both kinds whatever
    /// the transport (the code at 288695b).
    @Test func anHttpDraftIgnoresItsHiddenEnvironmentEntries() {
        var http = X.httpDraft("h")
        http.environment = [X.entryDraft("bad name", "v")]
        #expect(validate(http) == nil)
        #expect(validate(X.stdioDraft("s", environment: [X.entryDraft("bad name", "v")])) == .invalidEntryName(.environment, "bad name"))
    }

    /// **Amendment 1 finding 3, the byte measure.** An HTTP record's secure
    /// env entry of 1,000 stored bytes costs nothing: `saveTimeBytes` equals
    /// the same record without it.
    ///
    /// Production edit that makes this fail: count both kinds' secrets for
    /// every transport.
    @Test func saveTimeBytesIgnoreTheUnusedKind() {
        let without = X.http("h", headers: [X.plain(.header, "X-A", "1")])
        var withEnv = without
        withEnv.environment = [X.secure(.environment, "E", valueBytes: 1_000)]
        #expect(MCPServerValidation.saveTimeBytes([withEnv]) == MCPServerValidation.saveTimeBytes([without]))
    }
}
