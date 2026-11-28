import Foundation

nonisolated enum CheckedByteBudgetResult: Equatable, Sendable {
    case accepted(Int)
    case exceeded
}

nonisolated enum CheckedByteBudget {
    static func adding(current: Int, increment: Int, limit: Int) -> CheckedByteBudgetResult {
        guard current >= 0, increment >= 0, limit >= 0 else { return .exceeded }
        let (total, overflow) = current.addingReportingOverflow(increment)
        guard !overflow, total <= limit else { return .exceeded }
        return .accepted(total)
    }
}

nonisolated enum APIChatLimits {
    static let providers = 64
    static let providerNameBytes = 120
    static let baseURLBytes = 2_048
    static let modelIdentifierBytes = 256
    static let systemPromptBytes = 65_536
    static let turnsPerPane = 1_000
    static let userMessageBytes = 262_144
    static let historyBytes = 16_777_216
    static let requestSourceBytes = 4_194_304
    static let encoderTemporaryOutputBytes = 33_554_432
    static let encodedRequestBytes = 4_194_304
    static let responseBytes = 8_388_608
    static let modelListResponseBytes = 2_097_152
    static let modelDescriptors = 1_000
    static let modelDescriptorFieldBytes = 512
    static let remoteErrorDetailBytes = 4_096
    static let maximumOutputTokens = 1_000_000
    static let sendTimeoutSeconds = 120
    static let modelListTimeoutSeconds = 15

    static func parseMaximumOutputTokens(_ text: String, required: Bool) -> Result<Int?, AIProviderValidationError> {
        if text.isEmpty { return required ? .failure(.invalidMaxOutputTokens) : .success(nil) }
        guard text.allSatisfy({ $0.isNumber }), let value = Int(text), (1...maximumOutputTokens).contains(value) else {
            return .failure(.invalidMaxOutputTokens)
        }
        return .success(value)
    }
}
