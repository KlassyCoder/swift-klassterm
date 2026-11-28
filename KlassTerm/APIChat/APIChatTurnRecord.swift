import Foundation
import GRDB

nonisolated enum APIChatTurnState: Equatable, Sendable, Codable {
    case pending
    case complete
    case failed
    case interrupted
    case unsupported(String)

    init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "pending": self = .pending
        case "complete": self = .complete
        case "failed": self = .failed
        case "interrupted": self = .interrupted
        default: self = .unsupported(rawValue)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .pending: try container.encode("pending")
        case .complete: try container.encode("complete")
        case .failed: try container.encode("failed")
        case .interrupted: try container.encode("interrupted")
        case .unsupported(let rawValue): try container.encode(rawValue)
        }
    }
}

nonisolated enum APIChatFailureCode: String, Equatable, Sendable, Codable {
    case credentialRejected
    case contextTooLarge
    case rateLimited
    case responseTooLarge
    case invalidResponse
    case timeout
    case offline
    case tlsFailure
    case remoteFailure
    case interrupted
    case persistenceFailure
}

nonisolated struct APIChatTurnRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "apiChatTurn"

    let id: UUID
    let paneId: PaneID
    var ordinal: Int
    var userText: String
    var userBytes: Int
    var assistantText: String?
    var assistantBytes: Int?
    var state: APIChatTurnState
    var failureCode: APIChatFailureCode?
    var providerIdAtSend: String?
    var providerNameAtSend: String
    var modelAtSend: String
    var createdAt: Date
    var completedAt: Date?

    init(
        id: UUID = UUID(),
        paneId: PaneID,
        ordinal: Int,
        userText: String,
        userBytes: Int? = nil,
        assistantText: String? = nil,
        assistantBytes: Int? = nil,
        state: APIChatTurnState = .pending,
        failureCode: APIChatFailureCode? = nil,
        providerIdAtSend: String? = nil,
        providerNameAtSend: String,
        modelAtSend: String,
        createdAt: Date = Date(),
        completedAt: Date? = nil
    ) {
        self.id = id
        self.paneId = paneId
        self.ordinal = ordinal
        self.userText = userText
        self.userBytes = userBytes ?? userText.utf8.count
        self.assistantText = assistantText
        self.assistantBytes = assistantBytes
        self.state = state
        self.failureCode = failureCode
        self.providerIdAtSend = providerIdAtSend
        self.providerNameAtSend = providerNameAtSend
        self.modelAtSend = modelAtSend
        self.createdAt = createdAt
        self.completedAt = completedAt
    }

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}
