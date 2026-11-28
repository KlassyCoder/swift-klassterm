import Foundation
import Testing
@testable import Flightdeck

@Suite("Codex auto-compaction: exact token policy (B1)")
struct CodexAutoCompactionPolicyTests {
    nonisolated struct ValidInput: Sendable {
        let text: String
        let value: Int64
        let decimal: String
    }

    /// R2. Replacing the parser's checked integer conversion with Double,
    /// rounding to thousands, or formatting arguments through floating point
    /// falsifies these literal values and the exact global option sequence.
    @Test(arguments: [
        ValidInput(text: "1", value: 1, decimal: "1"),
        ValidInput(text: "3000", value: 3000, decimal: "3000"),
        ValidInput(text: " \t3000\n", value: 3000, decimal: "3000"),
        ValidInput(text: "95000", value: 95000, decimal: "95000"),
        ValidInput(text: "9223372036854775807", value: 9_223_372_036_854_775_807, decimal: "9223372036854775807"),
    ])
    func exactPositiveIntegersRoundTrip(input: ValidInput) throws {
        #expect(CodexAutoCompactionPolicy.parse(input.text) == .success(input.value))
        #expect(try CodexAutoCompactionPolicy.arguments(tokenLimit: input.value)
                == ["--no-daemon", "-c", "model_auto_compact_token_limit=\(input.decimal)"])
    }

    /// R3. Accepting a numeric prefix, stripping punctuation, permitting
    /// signed integers or accepting Unicode digits in Policy.parse makes
    /// the corresponding refusal fail. Each arm also permits literal 3000.
    @Test(arguments: ["", " \t\n", "-1", "+1", "1.0", "1e3", "1,000", "٣٠٠٠", "３０００", "30\n00", "3000tokens"])
    func invalidInputsRefuse(text: String) {
        #expect(CodexAutoCompactionPolicy.parse("3000") == .success(3000))
        #expect(CodexAutoCompactionPolicy.parse(text) == .failure(.invalidInput))
    }

    /// R3 numeric domain. Removing the positive-value check in parse or
    /// arguments makes zero succeed; dropping the argv check permits a
    /// direct caller to bypass the editor with zero or negative values.
    @Test(arguments: [Int64(0), Int64(-1)])
    func nonpositiveValuesRefuse(value: Int64) throws {
        #expect(CodexAutoCompactionPolicy.parse("1") == .success(1))
        #expect(CodexAutoCompactionPolicy.parse("0") == .failure(.outOfRange))
        #expect(try CodexAutoCompactionPolicy.arguments(tokenLimit: 1)
                == ["--no-daemon", "-c", "model_auto_compact_token_limit=1"])
        #expect(throws: CodexAutoCompactionError.outOfRange) {
            try CodexAutoCompactionPolicy.arguments(tokenLimit: value)
        }
    }

    /// R4. Decimal prefix 922337203685477580 times ten is
    /// 9223372036854775800, which fits; adding 8 exceeds Int64.max by one.
    /// Clamping overflow to max or wrapping with &+ in Policy.parse fails
    /// the refusal, while rejecting max fails its independently literal permit.
    @Test func combinedDecimalAccumulatorOverflowRefuses() {
        #expect(CodexAutoCompactionPolicy.parse("9223372036854775807") == .success(9_223_372_036_854_775_807))
        #expect(CodexAutoCompactionPolicy.parse("9223372036854775808") == .failure(.outOfRange))
    }

    /// R6 policy half. Serializing nil as a zero/default flag, or leaving
    /// --no-daemon in the default path, fails this assertion. The non-nil
    /// permit proves arguments is reached and can produce the override.
    @Test func defaultOmitsOverrideAndIsolation() throws {
        #expect(try CodexAutoCompactionPolicy.arguments(tokenLimit: 3000)
                == ["--no-daemon", "-c", "model_auto_compact_token_limit=3000"])
        #expect(try CodexAutoCompactionPolicy.arguments(tokenLimit: nil) == [])
    }
}
