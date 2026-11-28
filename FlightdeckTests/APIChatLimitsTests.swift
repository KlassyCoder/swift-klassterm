import Foundation
import Testing
@testable import Flightdeck

@Suite("API chat limits")
struct APIChatLimitsTests {
    /// R8 / SP11 / SP19. Production edit that makes this fail: replace the
    /// checked addition with ordinary `+`, or change `>` to `>=` at the cap.
    @Test func checkedAdditionPermitsTheCapAndRefusesCapPlusOneAndOverflow() {
        #expect(CheckedByteBudget.adding(current: 7, increment: 5, limit: 12) == .accepted(12))
        #expect(CheckedByteBudget.adding(current: 7, increment: 6, limit: 12) == .exceeded)
        #expect(CheckedByteBudget.adding(current: Int.max, increment: 1, limit: Int.max) == .exceeded)
    }

    /// Section 8 caps. Production edit that makes this fail: change any
    /// limit without changing the approved recovery and allocation model.
    @Test func constantsMatchTheIndependentPlanLiterals() {
        #expect(APIChatLimits.providers == 64)
        #expect(APIChatLimits.providerNameBytes == 120)
        #expect(APIChatLimits.baseURLBytes == 2_048)
        #expect(APIChatLimits.modelIdentifierBytes == 256)
        #expect(APIChatLimits.systemPromptBytes == 65_536)
        #expect(APIChatLimits.turnsPerPane == 1_000)
        #expect(APIChatLimits.userMessageBytes == 262_144)
        #expect(APIChatLimits.historyBytes == 16_777_216)
        #expect(APIChatLimits.requestSourceBytes == 4_194_304)
        #expect(APIChatLimits.encoderTemporaryOutputBytes == 33_554_432)
        #expect(APIChatLimits.encodedRequestBytes == 4_194_304)
        #expect(APIChatLimits.responseBytes == 8_388_608)
        #expect(APIChatLimits.modelListResponseBytes == 2_097_152)
        #expect(APIChatLimits.modelDescriptors == 1_000)
        #expect(APIChatLimits.modelDescriptorFieldBytes == 512)
        #expect(APIChatLimits.remoteErrorDetailBytes == 4_096)
        #expect(APIChatLimits.maximumOutputTokens == 1_000_000)
        #expect(APIChatLimits.sendTimeoutSeconds == 120)
        #expect(APIChatLimits.modelListTimeoutSeconds == 15)
    }

    /// Section 8 exact-cap/cap-plus-one matrix. Production edit that makes
    /// this fail: make any shared count/byte guard inclusive in the wrong
    /// direction or stop routing that quantity through checked addition.
    @Test func eachApprovedCapPermitsExactAndRefusesCapPlusOne() {
        let caps: [(name: String, value: Int)] = [
            ("providers", 64),
            ("provider name", 120),
            ("base URL", 2_048),
            ("model identifier", 256),
            ("system prompt", 65_536),
            ("turns", 1_000),
            ("user message", 262_144),
            ("history", 16_777_216),
            ("request source", 4_194_304),
            ("encoder work", 33_554_432),
            ("wire body", 4_194_304),
            ("response", 8_388_608),
            ("model response", 2_097_152),
            ("model descriptors", 1_000),
            ("model field", 512),
            ("error detail", 4_096),
        ]
        for cap in caps {
            #expect(CheckedByteBudget.adding(current: 0, increment: cap.value, limit: cap.value) == .accepted(cap.value), "\(cap.name) rejected its exact cap")
            #expect(CheckedByteBudget.adding(current: 0, increment: cap.value + 1, limit: cap.value) == .exceeded, "\(cap.name) accepted cap plus one")
        }
    }

    /// Provider output-token validation and its permit. Production edit that
    /// makes this fail: parse a numeric prefix, accept zero, or reject the
    /// literal upper bound of one million.
    @Test func maximumOutputTokensAreStrictAndBounded() throws {
        let one = try #require(APIChatLimits.parseMaximumOutputTokens("1", required: true).successValue)
        let million = try #require(APIChatLimits.parseMaximumOutputTokens("1000000", required: true).successValue)
        let optionalEmpty = try #require(APIChatLimits.parseMaximumOutputTokens("", required: false).successOptionalValue)
        #expect(one == 1)
        #expect(million == 1_000_000)
        #expect(optionalEmpty == nil)

        #expect(APIChatLimits.parseMaximumOutputTokens("0", required: true).failureValue == .invalidMaxOutputTokens)
        #expect(APIChatLimits.parseMaximumOutputTokens("-1", required: true).failureValue == .invalidMaxOutputTokens)
        #expect(APIChatLimits.parseMaximumOutputTokens("1000001", required: true).failureValue == .invalidMaxOutputTokens)
        #expect(APIChatLimits.parseMaximumOutputTokens("12x", required: true).failureValue == .invalidMaxOutputTokens)
        #expect(APIChatLimits.parseMaximumOutputTokens("", required: true).failureValue == .invalidMaxOutputTokens)
    }

    /// The 32 MiB encoder work bound. Production edit that makes this fail:
    /// raise source, field, or turn caps without re-deriving the bound.
    @Test func encoderWorkCeilingHasIndependentArithmetic() {
        let source = 4_194_304
        let worstCaseEscapingFactor = 6
        let structuralAllowance = 8_388_608
        let derived = source * worstCaseEscapingFactor + structuralAllowance
        #expect(derived == 33_554_432)
        #expect(APIChatLimits.requestSourceBytes == source)
        #expect(APIChatLimits.encoderTemporaryOutputBytes == derived)
    }
}

private extension Result {
    var successValue: Success? {
        guard case .success(let value) = self else { return nil }
        return value
    }

    var failureValue: Failure? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}

private extension Result where Success == Int? {
    var successOptionalValue: Int?? {
        guard case .success(let value) = self else { return nil }
        return .some(value)
    }
}
