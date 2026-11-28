import Foundation
import Testing
@testable import Flightdeck

@Suite("Prompt schedule validation and anchored arithmetic")
struct PromptSchedulePolicyTests {
    private func draft(_ value: String = "5", unit: PromptIntervalUnit = .minutes, body: String = "Check progress") -> PromptScheduleDraft {
        PromptScheduleDraft(body: body, startAt: Date(timeIntervalSince1970: 100), endAt: nil, intervalValue: value, intervalUnit: unit)
    }

    /// R1. Falsifier: interpret minutes or hours as seconds.
    @Test func unitMultipliersAndDefaultR1() {
        for (unit, seconds) in [(PromptIntervalUnit.seconds, Int64(1)), (.minutes, 60), (.hours, 3_600)] {
            let result = PromptSchedulePolicy.validate(draft("1", unit: unit))
            #expect(result == .success(PromptScheduleDefinition(body: "Check progress", startAt: Date(timeIntervalSince1970: 100), endAt: nil, intervalSeconds: seconds)))
        }
        #expect(PromptSchedulePolicy.validate(draft()) == .success(PromptScheduleDefinition(body: "Check progress", startAt: Date(timeIntervalSince1970: 100), endAt: nil, intervalSeconds: 300)))
    }

    /// R2. Falsifier: accept a numeric prefix, sign, locale digit, or exponent.
    @Test(arguments: ["0", "-1", "+1", "1.0", "1e2", "1,000", "١٢", "１２", "12junk", "", " \n "])
    func strictDigitsR2(_ text: String) {
        #expect(PromptSchedulePolicy.validate(draft(text, unit: .seconds)) == .failure(.invalidInterval))
        #expect(PromptSchedulePolicy.validate(draft(" 12 \n", unit: .seconds)) == .success(PromptScheduleDefinition(body: "Check progress", startAt: Date(timeIntervalSince1970: 100), endAt: nil, intervalSeconds: 12)))
    }

    /// R3. Falsifier: cap the raw number before multiplying by the unit.
    @Test func combinedRangeAndOverflowR3() {
        let expected = PromptScheduleDefinition(body: "Check progress", startAt: Date(timeIntervalSince1970: 100), endAt: nil, intervalSeconds: 31_536_000)
        // 8,760 * 3,600 = 31,536,000; 8,761 * 3,600 = 31,539,600.
        #expect(PromptSchedulePolicy.validate(draft("31536000", unit: .seconds)) == .success(expected))
        #expect(PromptSchedulePolicy.validate(draft("8760", unit: .hours)) == .success(expected))
        #expect(PromptSchedulePolicy.validate(draft("8761", unit: .hours)) == .failure(.intervalOutOfRange))
        #expect(PromptSchedulePolicy.validate(draft("31536001", unit: .seconds)) == .failure(.intervalOutOfRange))
        #expect(PromptSchedulePolicy.validate(draft("9223372036854775808", unit: .hours)) == .failure(.intervalOutOfRange))
    }

    /// R4. Falsifier: count Characters, accept whitespace, or omit a named control.
    @Test func bodyBoundsAndNamedControlsR4() throws {
        let valid = String(repeating: "😀", count: 2_000)
        try #require(valid.count == 2_000 && valid.utf16.count == 4_000)
        #expect(PromptSchedulePolicy.validate(draft(body: valid)) == .success(PromptScheduleDefinition(body: valid, startAt: Date(timeIntervalSince1970: 100), endAt: nil, intervalSeconds: 300)))
        #expect(PromptSchedulePolicy.validate(draft(body: valid + "x")) == .failure(.invalidBody(.bodyTooLong)))
        for body in ["", " \n\t", "\u{00a0}"] {
            #expect(PromptSchedulePolicy.validate(draft(body: body)) == .failure(.emptyPrompt))
        }
        let values = Array(UInt32(0)...8) + Array(UInt32(11)...31) + Array(UInt32(127)...159) + Array(UInt32(0x2028)...0x202e) + Array(UInt32(0x2066)...0x2069)
        let scalars = values.compactMap(Unicode.Scalar.init)
        try #require(scalars.count == 74, "fixture premise: all 74 named forbidden scalar values exist")
        for scalar in scalars {
            #expect(PromptSchedulePolicy.validate(draft(body: "a" + String(scalar))) == .failure(.invalidBody(.invalidCharacters)))
        }
        let allowed = "text\n\tmore"
        #expect(PromptSchedulePolicy.validate(draft(body: allowed)) == .success(PromptScheduleDefinition(body: allowed, startAt: Date(timeIntervalSince1970: 100), endAt: nil, intervalSeconds: 300)))
    }

    /// R5. Falsifier: accept nonfinite/out-of-range dates or delay the first slot.
    @Test func inclusiveStartAndDateValidationR5() {
        let start = Date(timeIntervalSince1970: 100)
        #expect(PromptSchedulePolicy.latestDueOrdinal(startAt: start, intervalSeconds: 60, at: start) == 0)
        #expect(PromptSchedulePolicy.latestDueOrdinal(startAt: start, intervalSeconds: 60, at: Date(timeIntervalSince1970: 99)) == nil)
        for end in [Date(timeIntervalSince1970: 99), start, Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: 253_402_300_800)] {
            var input = draft()
            input.endAt = end
            #expect(PromptSchedulePolicy.validate(input) == .failure(.invalidDates))
        }
        for badStart in [-1.0, Double.infinity, Double.nan, 253_402_300_800] {
            var input = draft()
            input.startAt = Date(timeIntervalSince1970: badStart)
            #expect(PromptSchedulePolicy.validate(input) == .failure(.invalidDates))
        }
        var boundary = draft()
        boundary.startAt = Date(timeIntervalSince1970: 0)
        boundary.endAt = Date(timeIntervalSince1970: 253_402_300_799)
        #expect(PromptSchedulePolicy.validate(boundary) == .success(PromptScheduleDefinition(body: boundary.body, startAt: boundary.startAt, endAt: boundary.endAt, intervalSeconds: 300)))
    }

    /// R6. Falsifier: use now + interval or iterate over every missed slot.
    @Test(.timeLimit(.minutes(1))) func anchoredSlotsAndHugeGapR6() {
        let start = Date(timeIntervalSince1970: 100)
        // (1,000 - 100) / 60 = 15; start + 16 * 60 = 1,060.
        #expect(PromptSchedulePolicy.latestDueOrdinal(startAt: start, intervalSeconds: 60, at: Date(timeIntervalSince1970: 1_000)) == 15)
        #expect(PromptSchedulePolicy.nextSlot(startAt: start, intervalSeconds: 60, after: Date(timeIntervalSince1970: 1_000)) == Date(timeIntervalSince1970: 1_060))
        #expect(PromptSchedulePolicy.nextSlot(startAt: start, intervalSeconds: 60, after: Date(timeIntervalSince1970: 1_001)) == Date(timeIntervalSince1970: 1_060))
        #expect(PromptSchedulePolicy.nextSlot(startAt: start, intervalSeconds: 60, after: Date(timeIntervalSince1970: 99)) == start)
        #expect(PromptSchedulePolicy.latestDueOrdinal(startAt: start, intervalSeconds: 1, at: Date(timeIntervalSince1970: 250_000_000_000)) == 249_999_999_900)
        #expect(PromptSchedulePolicy.nextSlot(startAt: start, intervalSeconds: 1, after: Date(timeIntervalSince1970: 250_000_000_000)) == Date(timeIntervalSince1970: 250_000_000_001))
    }

    /// R5/R6 arithmetic refusal arm. Falsifier: divide by zero, overflow, or substitute now for nil.
    @Test func invalidDirectArithmeticR6() {
        let start = Date(timeIntervalSince1970: 100)
        for interval in [Int64(0), -1, .max] {
            #expect(PromptSchedulePolicy.latestDueOrdinal(startAt: start, intervalSeconds: interval, at: start) == nil)
            #expect(PromptSchedulePolicy.nextSlot(startAt: start, intervalSeconds: interval, after: start) == nil)
        }
        for value in [Double.nan, Double.infinity, -1, 253_402_300_800] {
            let invalid = Date(timeIntervalSince1970: value)
            #expect(PromptSchedulePolicy.latestDueOrdinal(startAt: invalid, intervalSeconds: 1, at: start) == nil)
            #expect(PromptSchedulePolicy.nextSlot(startAt: start, intervalSeconds: 1, after: invalid) == nil)
        }
        #expect(PromptSchedulePolicy.nextSlot(startAt: Date(timeIntervalSince1970: 253_402_300_799), intervalSeconds: 1, after: Date(timeIntervalSince1970: 253_402_300_799)) == nil)
        #expect(PromptSchedulePolicy.nextSlot(startAt: start, intervalSeconds: 1, after: start) == Date(timeIntervalSince1970: 101))
    }
}
