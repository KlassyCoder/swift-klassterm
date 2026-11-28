import Foundation
import GRDB

nonisolated struct APIChatPaneRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "apiChatPane"

    let paneId: PaneID
    var providerId: UUID?
    var model: String
    var systemPrompt: String?
    var historyBytes: Int

    init(paneId: PaneID, providerId: UUID?, model: String, systemPrompt: String? = nil, historyBytes: Int = 0) {
        self.paneId = paneId
        self.providerId = providerId
        self.model = model
        self.systemPrompt = systemPrompt
        self.historyBytes = historyBytes
    }

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}
