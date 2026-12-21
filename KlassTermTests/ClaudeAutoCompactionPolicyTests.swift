import Foundation
import Testing
@testable import KlassTerm

@Suite("Claude auto-compaction: window policy (B1)")
struct ClaudeAutoCompactionPolicyTests {
    nonisolated struct ValidInput: Sendable, CustomTestStringConvertible {
        let text: String
        let value: Int64
        let decimal: String
        var testDescription: String { "\(text.debugDescription) -> \(decimal)" }
    }

    /// R1, SP1. Fails if ClaudeAutoCompactionPolicy.parse stops trimming
    /// whitespace, narrows the inclusive bounds (`100_000...1_000_000`
    /// written as `..<`), or converts through Double; and if `arguments`
    /// emits anything but `["--autocompact", String(value)]` (for
    /// `"0000200000"` the canonical decimal is `"200000"`, never the
    /// user's zero-padded text).
    @Test(arguments: [
        ValidInput(text: "100000", value: 100_000, decimal: "100000"),
        ValidInput(text: "1000000", value: 1_000_000, decimal: "1000000"),
        ValidInput(text: "200000", value: 200_000, decimal: "200000"),
        ValidInput(text: " 200000\n", value: 200_000, decimal: "200000"),
        ValidInput(text: "0000200000", value: 200_000, decimal: "200000"),
    ])
    func validWindowsParseAndEmitCanonicalDecimal(input: ValidInput) throws {
        #expect(ClaudeAutoCompactionPolicy.parse(input.text) == .success(input.value))
        #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: input.value) == ["--autocompact", input.decimal])
        if case .success(let parsed) = ClaudeAutoCompactionPolicy.parse(input.text) {
            #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: parsed) == ["--autocompact", input.decimal])
        }
    }

    /// R2, SP1. Fails if ClaudeAutoCompactionPolicy.parse accepts any
    /// positive integer (the Codex rule, `value > 0`), widens the window
    /// range by one at either end (99999 = 100000 - 1, 1000001 = 1000000 + 1),
    /// reads 100 and 1000 as thousands like Claude's own shorthand
    /// (100 x 1000 = 100000, 1000 x 1000 = 1000000, both of which would be
    /// in range), or clamps the 20-digit Int64 overflow instead of refusing it.
    /// Each arm first permits literal 100000.
    @Test(arguments: ["99999", "1000001", "0", "100", "1000", "99999999999999999999"])
    func outOfRangeWindowsRefuse(text: String) {
        #expect(ClaudeAutoCompactionPolicy.parse("100000") == .success(100_000))
        #expect(ClaudeAutoCompactionPolicy.parse(text) == .failure(.outOfRange))
    }

    /// R3, SP1. Fails if ClaudeAutoCompactionPolicy.parse accepts a numeric
    /// prefix (`"200000x"` is accepted by Claude itself, so KlassTerm must
    /// refuse it), strips signs, separators or suffixes (`k`, `M`), parses
    /// floating point or exponent forms, or accepts non-ASCII digits.
    /// Each arm first permits literal 200000.
    @Test(arguments: [
        "", " \t\n", "-200000", "+200000", "200,000", "200000.0", "2e5", "200k", "1M",
        "200000x", "200000 tokens", "20 0000", "٢٠٠٠٠٠", "２０００００",
    ])
    func malformedInputsRefuseAsInvalid(text: String) {
        #expect(ClaudeAutoCompactionPolicy.parse("200000") == .success(200_000))
        #expect(ClaudeAutoCompactionPolicy.parse(text) == .failure(.invalidInput))
    }

    /// R4 permits and default. Fails if ClaudeAutoCompactionPolicy.arguments
    /// serializes nil as a flag (`--autocompact auto` or `0`), uses another
    /// flag spelling, or splits/joins the pair (`--autocompact=200000`).
    @Test func argumentsEmitExactPairOrNothing() throws {
        #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: nil) == [])
        #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: 200_000) == ["--autocompact", "200000"])
        #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: 100_000) == ["--autocompact", "100000"])
        #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: 1_000_000) == ["--autocompact", "1000000"])
    }

    /// R4 refusals, SP1. Fails if the guard in
    /// ClaudeAutoCompactionPolicy.arguments is relaxed to `> 0` (99999,
    /// 1000001 and Int64.max would be emitted) or dropped (0 and -1 too).
    /// Each arm first permits the 200000 pair, so a throw-everything
    /// arguments cannot pass.
    @Test(arguments: [Int64(99_999), Int64(1_000_001), Int64(0), Int64(-1), Int64.max])
    func argumentsRefuseOutOfRangeWindows(value: Int64) throws {
        #expect(try ClaudeAutoCompactionPolicy.arguments(windowTokens: 200_000) == ["--autocompact", "200000"])
        #expect(throws: ClaudeAutoCompactionError.outOfRange) {
            try ClaudeAutoCompactionPolicy.arguments(windowTokens: value)
        }
    }

    /// R5, SP7. With a window, fails if
    /// ClaudeAutoCompactionPolicy.childUserVariables filters by prefix
    /// (`CLAUDE_` or `CLAUDE_CODE_AUTO_COMPACT`), by substring, or
    /// case-insensitively, keeps any exact-name entry, or reorders the rest.
    /// The nil arm fails if the filter runs unconditionally. Expected lists
    /// are literals, never the filter's own output.
    @Test func childUserVariablesDropOnlyTheExactWindowName() {
        let input = [
            EnvironmentEntry("ALPHA", "1"),
            EnvironmentEntry("CLAUDE_CODE_AUTO_COMPACT_WINDOW", "300000"),
            EnvironmentEntry("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "50"),
            EnvironmentEntry("DISABLE_AUTO_COMPACT", "1"),
            EnvironmentEntry("claude_code_auto_compact_window", "7"),
            EnvironmentEntry("CLAUDE_CODE_AUTO_COMPACT_WINDOW_X", "8"),
            EnvironmentEntry("XCLAUDE_CODE_AUTO_COMPACT_WINDOW", "9"),
            EnvironmentEntry("CLAUDE_CONFIG_DIR", "/fixture/claude-config"),
            EnvironmentEntry("ZETA", "2"),
        ]
        let filtered = [
            EnvironmentEntry("ALPHA", "1"),
            EnvironmentEntry("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "50"),
            EnvironmentEntry("DISABLE_AUTO_COMPACT", "1"),
            EnvironmentEntry("claude_code_auto_compact_window", "7"),
            EnvironmentEntry("CLAUDE_CODE_AUTO_COMPACT_WINDOW_X", "8"),
            EnvironmentEntry("XCLAUDE_CODE_AUTO_COMPACT_WINDOW", "9"),
            EnvironmentEntry("CLAUDE_CONFIG_DIR", "/fixture/claude-config"),
            EnvironmentEntry("ZETA", "2"),
        ]
        // Premise: the fixture holds exactly one exact-name entry, so the
        // filtered list is one shorter (9 - 1 = 8).
        #expect(input.filter { $0.name == "CLAUDE_CODE_AUTO_COMPACT_WINDOW" }.count == 1)
        #expect(filtered.count == input.count - 1)
        #expect(ClaudeAutoCompactionPolicy.childUserVariables(input, windowTokens: 200_000) == filtered)
        #expect(ClaudeAutoCompactionPolicy.childUserVariables(input, windowTokens: nil) == input)
        #expect(ClaudeAutoCompactionPolicy.childUserVariables([], windowTokens: 200_000) == [])
    }
}
