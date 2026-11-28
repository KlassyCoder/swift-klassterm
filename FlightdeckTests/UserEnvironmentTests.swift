import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 4, the pure half of the environment-variable matrix
/// (plan section 2.4): name validation, reserved names, value and total
/// caps, and project-over-global precedence. The two-store half is
/// `EnvironmentRegistryTests`; the child-environment merge is
/// `ChildEnvironmentUserVariablesTests`.
///
/// **Expected values are literals with their own provenance**, never read
/// back from `UserEnvironment`'s own constants: the reserved-name list and
/// its reasons are the plan's section 5.4 text; the caps are the plan's
/// 32 KiB and 256 KiB; ASCII ordering is the ASCII table.
///
/// **Every refusal has its permit in the same body**, so a stub that
/// returns one constant answer cannot pass either half.
@MainActor
@Suite("User environment: validation and precedence (Pane Actions slice 4)")
struct UserEnvironmentTests {

    // MARK: - Fixtures

    private static let projectID = UUID(uuidString: "11111111-2222-3333-4444-555555555555") ?? UUID()

    private static func plain(_ name: String, _ value: String, project: UUID? = nil) -> EnvironmentVariableRecord {
        EnvironmentVariableRecord(projectId: project, name: name, value: value, isSecure: false)
    }

    private static func validate(_ name: String, _ value: String = "v", existing: [String] = [], total: Int = 0) -> UserEnvironment.Refusal? {
        UserEnvironment.validate(name: name, value: value, existingInScope: existing, currentTotalBytes: total)
    }

    // MARK: - Reserved names (V5, SP-V1)

    /// The plan's section 5.4 reasons, verbatim, except `SHELL` (see
    /// `theReservedListIsExactlyThePlansTwentyNineNames`).
    static let nestedMarkerReason = "set by Claude Code or Codex inside their own children; passing it makes a pane think it is nested, and CLAUDE_CODE_CHILD_SESSION turns off transcript saving so the pane can never be resumed."
    static let flightdeckSetsReason = "Flightdeck sets this for every pane."
    static let shellReason = "Flightdeck sets this to the login shell for terminal panes."
    static let shellBookkeepingReason = "maintained by the shell itself."

    static let nestedMarkerNames = [
        "CLAUDECODE", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_EXECPATH",
        "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDE_CODE_SESSION_ATTENDED",
        "CLAUDE_CODE_SESSION_ID", "CLAUDE_EFFORT", "CLAUDE_PID",
        "CODEX_CI", "CODEX_MANAGED_BY_NPM", "CODEX_MANAGED_PACKAGE_ROOT", "CODEX_SANDBOX",
        "CODEX_SANDBOX_NETWORK_DISABLED", "CODEX_SESSION_ID", "CODEX_THREAD_ID", "CODEX_VERSION",
    ]
    static let flightdeckSetsNames = ["PATH", "TERM", "COLORTERM", "LANG", "HOME", "USER", "LOGNAME", "FLIGHTDECK_PANE_ID"]
    static let shellBookkeepingNames = ["PWD", "OLDPWD"]

    /// **Row V5, and the list itself.** Exactly the plan's 29 names, each
    /// with its reason. Arithmetic: 10 Claude markers + 8 Codex markers +
    /// 9 Flightdeck-set names (8 plus `SHELL`) + 2 shell-bookkeeping = 29.
    ///
    /// **`SHELL` keeps its reservation but not the plan's reason.** The plan
    /// groups it under "Flightdeck sets this for every pane", which slice 3
    /// made false: only a terminal pane gets `SHELL`, the login shell
    /// preflight resolved. The reservation is still justified - a user
    /// `SHELL` would otherwise apply to agent panes and silently not to
    /// terminal panes, where `ChildEnvironment.make` drops a name it already
    /// set - so the reason shown is the true one.
    ///
    /// Production edit that makes this fail: drop, add or rename any
    /// reserved name; reserve by prefix (`CLAUDE_CODE_*`) instead of by name;
    /// or restore "Flightdeck sets this for every pane." as `SHELL`'s reason.
    @Test func theReservedListIsExactlyThePlansTwentyNineNames() {
        var expected: [String: String] = [:]
        for name in Self.nestedMarkerNames { expected[name] = Self.nestedMarkerReason }
        for name in Self.flightdeckSetsNames { expected[name] = Self.flightdeckSetsReason }
        expected["SHELL"] = Self.shellReason
        for name in Self.shellBookkeepingNames { expected[name] = Self.shellBookkeepingReason }
        // Premise on the fixture itself: the literal lists above add up to
        // the plan's count, so a typo'd duplicate cannot shrink the set.
        #expect(expected.count == 29)

        #expect(UserEnvironment.reservedNames == expected)
    }

    /// **Row V5 (SP-V1, the save-time filter).** Every reserved name is
    /// refused with `.reserved(<its reason>)`. Permits in the same body:
    /// names that merely resemble reserved ones are accepted, including
    /// `CLAUDE_CODE_USE_BEDROCK`, a real Claude Code setting a prefix-based
    /// reservation would wrongly refuse, and `LC_ALL`, the plan's stated
    /// locale escape hatch (`LANG` is reserved).
    ///
    /// Production edit that makes this fail: skip the reserved check in
    /// `validate`, or reserve every `CLAUDE_CODE_` name by prefix.
    @Test func aReservedNameIsRefusedWithItsReason() {
        #expect(Self.validate("CLAUDECODE") == .reserved(Self.nestedMarkerReason))
        #expect(Self.validate("CLAUDE_CODE_CHILD_SESSION") == .reserved(Self.nestedMarkerReason))
        #expect(Self.validate("CODEX_SANDBOX") == .reserved(Self.nestedMarkerReason))
        #expect(Self.validate("PATH") == .reserved(Self.flightdeckSetsReason))
        #expect(Self.validate("FLIGHTDECK_PANE_ID") == .reserved(Self.flightdeckSetsReason))
        #expect(Self.validate("SHELL") == .reserved(Self.shellReason))
        #expect(Self.validate("OLDPWD") == .reserved(Self.shellBookkeepingReason))

        // Permits.
        #expect(Self.validate("CLAUDE_CODE_USE_BEDROCK") == nil)
        #expect(Self.validate("LC_ALL") == nil)
        #expect(Self.validate("PATHS") == nil)
        #expect(Self.validate("CODEX_FIXTURE_API_KEY") == nil)
    }

    // MARK: - Invalid names (V7)

    /// **Row V7.** `^[A-Za-z_][A-Za-z0-9_]*$`: empty, `=`, NUL, a space, a
    /// leading digit, a hyphen and a non-ASCII letter are all
    /// `.invalidName`. Permits in the same body: a lone underscore, a
    /// lowercase name, a trailing digit.
    ///
    /// Production edit that makes this fail: accept `=` (the child would
    /// read `A=B=v` as `A` with value `B=v`), use `CharacterSet.letters`
    /// (which admits `É`), or allow a leading digit.
    @Test func invalidNamesAreRefused() {
        for name in ["", "A=B", "A\u{0}B", "A B", "1ABC", "MY-VAR", "\u{00C9}TAT"] {
            #expect(Self.validate(name) == .invalidName, "name \(name.debugDescription) should be invalid")
        }
        for name in ["_", "lower_case", "A1", "a_b_2"] {
            #expect(Self.validate(name) == nil, "name \(name.debugDescription) should be accepted")
        }
    }

    // MARK: - Values (V8, V9)

    /// **Rows V8 and V9.** A NUL in a value is refused (`execve` takes C
    /// strings). A newline and an `=` are allowed: `NAME=value` is passed
    /// verbatim and only the FIRST `=` separates.
    ///
    /// Production edit that makes this fail: drop the NUL check; or refuse
    /// newlines or `=` in values.
    @Test func aValueWithNULIsRefused() {
        #expect(Self.validate("TOKEN", "abc\u{0}def") == .valueContainsNUL)
        #expect(Self.validate("TOKEN", "a\nb=c") == nil)
        #expect(Self.validate("TOKEN", "") == nil)
    }

    // MARK: - Duplicates (V10)

    /// **Row V10, the pure half.** A name already in the scope is refused;
    /// a different name in the same scope is not. (The unique index is
    /// `EnvironmentVariableMigrationTests`; the registry's use of it is
    /// `EnvironmentRegistryTests`.)
    ///
    /// Production edit that makes this fail: ignore `existingInScope`.
    @Test func aDuplicateNameInOneScopeIsRefused() {
        #expect(Self.validate("FOO", existing: ["BAR", "FOO"]) == .duplicateInScope)
        #expect(Self.validate("BAZ", existing: ["BAR", "FOO"]) == nil)
    }

    // MARK: - Caps (V11, SP-V9)

    /// **Row V11, the per-value cap, counted in UTF-8 BYTES.** 32,768 bytes
    /// is allowed; 32,769 is `.valueTooLarge(32_768)` (the payload is the
    /// cap, shown to the user). The multi-byte arm is the discriminator for
    /// bytes versus characters: 16,385 copies of `é` (U+00E9, 2 bytes in
    /// UTF-8) is 16,385 characters but 32,770 bytes, so it is refused.
    ///
    /// Production edit that makes this fail: raise or remove the cap; or
    /// count `value.count` instead of `value.utf8.count`.
    @Test func aValueOverTheCapIsRefused() {
        let atCap = String(repeating: "a", count: 32_768)
        let overCap = String(repeating: "a", count: 32_769)
        let multiByte = String(repeating: "\u{00E9}", count: 16_385)
        // Premise on the fixture's own arithmetic.
        #expect(multiByte.utf8.count == 32_770)
        #expect(multiByte.count == 16_385)

        #expect(Self.validate("BIG", atCap) == nil)
        #expect(Self.validate("BIG", overCap) == .valueTooLarge(32_768))
        #expect(Self.validate("BIG", multiByte) == .valueTooLarge(32_768))
    }

    /// **Row V11, the per-pane total.** A variable contributes the UTF-8
    /// bytes of `NAME=value` (name + 1 + value). Landing exactly on 262,144
    /// is allowed; one byte over is `.totalTooLarge(<remaining budget>)`.
    /// With 262,138 already used, the budget is 6: `A=abcd` is 6 bytes and
    /// fits, `A=abcde` is 7 and does not.
    ///
    /// Production edit that makes this fail: ignore `currentTotalBytes`;
    /// count only the value's bytes; or report the cap instead of the
    /// remaining budget.
    @Test func theTotalCapCountsNameEqualsValueBytes() {
        #expect(Self.validate("A", "abcd", total: 262_138) == nil)
        #expect(Self.validate("A", "abcde", total: 262_138) == .totalTooLarge(6))
    }

    /// **Property SP-V9's bound.** The caps are the plan's numbers, and the
    /// combined worst case stays under `ARG_MAX` (1,048,576, measured with
    /// `getconf ARG_MAX` on the plan's machine) with room to spare:
    /// 262,144 of user variables + under 4,096 of Flightdeck's own
    /// environment + under 8,192 of Codex hook argv = under 274,432, which
    /// leaves 756 KiB (the plan's SP-V9 says 770, an arithmetic slip).
    ///
    /// The two "under" terms are measured here rather than trusted:
    /// Flightdeck's own entries for a long home path and a shell pane, and
    /// the argv `HookConfigWriter.codexArguments` builds for a worst-case
    /// port and a real attempt directory, from its own TOML builder.
    ///
    /// Production edit that makes this fail: remove or raise either cap.
    @Test func theLargestAllowedTotalStaysUnderArgMax() {
        #expect(UserEnvironment.maxValueBytes == 32_768)
        #expect(UserEnvironment.maxTotalBytes == 262_144)

        let longHome = "/Users/" + String(repeating: "h", count: 200)
        let own = ChildEnvironment.make(
            homeDirectory: longHome,
            paneID: PaneID(),
            executableDirectory: "/opt/" + String(repeating: "x", count: 200) + "/bin",
            shellPath: "/bin/zsh"
        )
        let ownBytes = own.reduce(0) { $0 + $1.utf8.count + 1 }
        #expect(ownBytes < 4_096, "Flightdeck's own environment measured \(ownBytes) bytes")

        let headersPath = HookConfigWriter.attemptDirectory(paneID: PaneID(), attempt: 99_999).appendingPathComponent("headers").path
        var codexArgv = ["--dangerously-bypass-hook-trust"]
        for event in HookConfigWriter.codexRegisteredEvents {
            codexArgv += ["-c", "hooks.\(event)=\(HookConfigWriter.makeCodexHookTOML(port: 65_535, headersPath: headersPath))"]
        }
        let argvBytes = codexArgv.reduce(0) { $0 + $1.utf8.count + 1 }
        #expect(argvBytes < 8_192, "Codex hook argv measured \(argvBytes) bytes")

        let worstCase = UserEnvironment.maxTotalBytes + 4_096 + 8_192
        #expect(worstCase < 1_048_576)
        // SP-V9 says "at least 770 KiB to spare"; the arithmetic gives 756:
        // 1,024 KiB - (256 + 4 + 8) KiB = 756 KiB = 774,144 bytes exactly.
        #expect(1_048_576 - worstCase == 756 * 1_024)
        // Non-vacuity: a zero cap would make every line above trivially true.
        #expect(UserEnvironment.maxTotalBytes > 0)
    }

    // MARK: - Precedence (V2, V3, V6)

    /// **Row V2 (decided by the user: the project wins).** The same name in
    /// both scopes yields the project's record; names in only one scope
    /// pass through; the result is sorted by name (ASCII: `A` < `F` < `Z`).
    ///
    /// Production edit that makes this fail: let global win; or keep both.
    @Test func aProjectVariableOverridesTheGlobalOne() {
        let global = [Self.plain("ZED", "g-zed"), Self.plain("FOO", "g")]
        let project = [Self.plain("FOO", "p", project: Self.projectID), Self.plain("ALPHA", "p-alpha", project: Self.projectID)]

        let result = UserEnvironment.effective(global: global, project: project)

        #expect(result.map(\.name) == ["ALPHA", "FOO", "ZED"])
        #expect(result.map(\.value) == ["p-alpha", "p", "g-zed"])
    }

    /// **Row V3.** No project: the global variables only, sorted.
    ///
    /// Production edit that makes this fail: return `[]` for an empty
    /// project list, or skip the sort.
    @Test func aPaneWithNoProjectGetsGlobalVariablesOnly() {
        let result = UserEnvironment.effective(global: [Self.plain("B", "2"), Self.plain("A", "1")], project: [])
        #expect(result.map(\.name) == ["A", "B"])
    }

    /// **Row V6 and V7's "rechecked at merge" (SP-V1, the second filter).**
    /// A stored row whose name is reserved (hand-edited, or reserved by a
    /// later build) or invalid is dropped by `effective`, in either scope,
    /// while its valid neighbour survives. Sorting is ASCII byte order:
    /// `B2` (0x42) < `ZED` (0x5A) < `_UNDER` (0x5F) < `alpha` (0x61).
    ///
    /// Production edit that makes this fail: drop the merge-time filter and
    /// rely on save-time validation alone.
    @Test func aStoredReservedNameIsSkippedAtMerge() {
        let global = [Self.plain("PATH", "/evil"), Self.plain("alpha", "1"), Self.plain("1BAD", "x"), Self.plain("_UNDER", "u")]
        let project = [Self.plain("CLAUDE_CODE_CHILD_SESSION", "1", project: Self.projectID), Self.plain("ZED", "z", project: Self.projectID), Self.plain("B2", "b", project: Self.projectID)]

        let result = UserEnvironment.effective(global: global, project: project)

        #expect(result.map(\.name) == ["B2", "ZED", "_UNDER", "alpha"])
    }

    // MARK: - Warnings (V29)

    /// **Row V29.** `CLAUDE_CONFIG_DIR` and `CODEX_HOME` are allowed (not
    /// reserved) and carry a warning that existing sessions may stop
    /// resuming. An ordinary name carries none.
    ///
    /// Production edit that makes this fail: reserve either name; or drop
    /// the warning.
    @Test func configDirectoryNamesCarryAWarning() {
        #expect(Self.validate("CLAUDE_CONFIG_DIR", "/tmp/x") == nil)
        #expect(Self.validate("CODEX_HOME", "/tmp/y") == nil)

        let claudeWarning = UserEnvironment.warning(for: "CLAUDE_CONFIG_DIR")
        let codexWarning = UserEnvironment.warning(for: "CODEX_HOME")
        #expect(claudeWarning?.lowercased().contains("resum") == true, "got \(String(describing: claudeWarning))")
        #expect(codexWarning?.lowercased().contains("resum") == true, "got \(String(describing: codexWarning))")
        #expect(UserEnvironment.warning(for: "FOO") == nil)
    }
}
