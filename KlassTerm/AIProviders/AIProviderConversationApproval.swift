import Foundation
import GRDB

/// A standing "Always Allow for This Provider" approval for conversation
/// sends to a custom destination. It is bound to the provider's id, kind,
/// and destination origin; a change to the kind or origin voids it.
nonisolated struct AIProviderConversationApproval: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "aiProviderConversationApproval"

    let providerId: UUID
    let kind: AIProviderKind
    let scheme: String
    let host: String
    let effectivePort: Int
    let approvedAt: Date

    init(providerId: UUID, kind: AIProviderKind, origin: APIChatOrigin, approvedAt: Date = Date()) {
        self.providerId = providerId
        self.kind = kind
        self.scheme = origin.scheme
        self.host = origin.host
        self.effectivePort = origin.effectivePort
        self.approvedAt = approvedAt
    }

    var origin: APIChatOrigin {
        APIChatOrigin(scheme: scheme, host: host, effectivePort: effectivePort)
    }

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}

/// The part of a provider an approval is bound to: its kind and the origin
/// of its normalized endpoint.
nonisolated struct AIProviderConversationBinding: Equatable, Sendable {
    let kind: AIProviderKind
    let origin: APIChatOrigin

    /// `nil` when the URL does not parse for the kind or the kind is
    /// unsupported, so the caller treats the provider as unbound.
    static func make(kind: AIProviderKind, baseURL: String) -> AIProviderConversationBinding? {
        guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: kind, baseURL: baseURL),
              let destination = APIChatDestinationPolicy.classify(kind: kind, endpoint: endpoint)
        else { return nil }
        let origin: APIChatOrigin
        switch destination {
        case .officialOpenAI(let value), .officialAnthropic(let value): origin = value
        case .custom(let value, _): origin = value
        }
        return AIProviderConversationBinding(kind: kind, origin: origin)
    }
}
