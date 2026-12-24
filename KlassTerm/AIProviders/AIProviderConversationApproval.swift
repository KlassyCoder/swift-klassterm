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

    /// STUB (test-first): sentinel origin (empty scheme and host, port
    /// `Int.min`), which no stored row produces.
    var origin: APIChatOrigin {
        APIChatOrigin(scheme: "", host: "", effectivePort: Int.min)
    }

    // STUB (test-first, declarative): `databaseUUIDEncodingStrategy(for:)`
    // returning `.lowercaseString` is deliberately absent.
}

/// The part of a provider an approval is bound to: its kind and the origin
/// of its normalized endpoint.
nonisolated struct AIProviderConversationBinding: Equatable, Sendable {
    let kind: AIProviderKind
    let origin: APIChatOrigin

    /// STUB (test-first): sentinel binding (unsupported empty kind, empty
    /// scheme and host, port `Int.min`) for every input, never `nil`.
    static func make(kind: AIProviderKind, baseURL: String) -> AIProviderConversationBinding? {
        AIProviderConversationBinding(kind: .unsupported(""), origin: APIChatOrigin(scheme: "", host: "", effectivePort: Int.min))
    }
}
