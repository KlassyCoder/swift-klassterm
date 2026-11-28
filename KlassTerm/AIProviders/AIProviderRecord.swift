import Foundation
import GRDB

nonisolated enum AIProviderKind: Equatable, Sendable, Codable {
    case openAICompatible
    case anthropic
    case unsupported(String)

    init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "openAICompatible": self = .openAICompatible
        case "anthropic": self = .anthropic
        default: self = .unsupported(rawValue)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .openAICompatible: try container.encode("openAICompatible")
        case .anthropic: try container.encode("anthropic")
        case .unsupported(let rawValue): try container.encode(rawValue)
        }
    }

    var requiresCredential: Bool {
        switch self {
        case .anthropic: true
        case .openAICompatible, .unsupported: false
        }
    }
}

nonisolated struct AIProviderRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "aiProvider"

    let id: UUID
    var name: String
    var kind: AIProviderKind
    var baseURL: String
    var defaultModel: String
    var maxOutputTokens: Int?
    var isEnabled: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        kind: AIProviderKind,
        baseURL: String,
        defaultModel: String,
        maxOutputTokens: Int? = nil,
        isEnabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.defaultModel = defaultModel
        self.maxOutputTokens = maxOutputTokens
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}

nonisolated struct AIProviderDraft: Equatable, Sendable {
    var name: String
    var kind: AIProviderKind
    var baseURL: String
    var defaultModel: String
    var maxOutputTokensText: String
    var isEnabled: Bool
    var replacementCredential: String?

    init(
        name: String,
        kind: AIProviderKind,
        baseURL: String,
        defaultModel: String,
        maxOutputTokensText: String = "",
        isEnabled: Bool = true,
        replacementCredential: String? = nil
    ) {
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.defaultModel = defaultModel
        self.maxOutputTokensText = maxOutputTokensText
        self.isEnabled = isEnabled
        self.replacementCredential = replacementCredential
    }
}

nonisolated enum AIProviderPreset {
    static let openAIBaseURL = "https://api.openai.com/v1"
    static let lmStudioBaseURL = "http://localhost:1234/v1"
    static let anthropicBaseURL = "https://api.anthropic.com"
}

nonisolated enum AIProviderValidationError: Error, Equatable, Sendable {
    case invalidURL
    case invalidName
    case nameTooLarge
    case baseURLTooLarge
    case modelTooLarge
    case invalidMaxOutputTokens
    case providerLimitReached
    case unsupportedKind
}

nonisolated enum AIProviderMutationOutcome: Equatable, Sendable {
    case saved(AIProviderRecord)
    case savedWithoutCredential(AIProviderRecord, reason: String)
    case refused(AIProviderValidationError)
    case saveFailed(String)
}
