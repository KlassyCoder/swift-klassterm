import Foundation
import GRDB

// I1 STUB (Claude auto-compaction plan, Step 2). Reads return Int64.max and
// writes throw .persistenceFailed; increment I2 replaces both conformers and
// adds the v20_claude_auto_compaction migration (absent is the stub).

@MainActor
protocol ClaudeAutoCompactionStore {
    func readOverride(paneID: PaneID) throws -> Int64?
    func setOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedWindowTokens: Int64?,
        expectedSessionID: UUID?
    ) throws
}

@MainActor
struct GRDBClaudeAutoCompactionStore: ClaudeAutoCompactionStore {
    private let queue: DatabaseQueue
    private let isReadOnly: Bool

    init(queue: DatabaseQueue, isReadOnly: Bool) {
        self.queue = queue
        self.isReadOnly = isReadOnly
    }

    /// STUB: Int64.max is outside the 100000...1000000 window range.
    func readOverride(paneID: PaneID) throws -> Int64? {
        Int64.max
    }

    /// STUB.
    func setOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedWindowTokens: Int64?,
        expectedSessionID: UUID?
    ) throws {
        throw ClaudeAutoCompactionError.persistenceFailed
    }
}

@MainActor
final class InMemoryClaudeAutoCompactionStore: ClaudeAutoCompactionStore {
    init() {}

    /// STUB: Int64.max is outside the 100000...1000000 window range.
    func readOverride(paneID: PaneID) throws -> Int64? {
        Int64.max
    }

    /// STUB.
    func setOverride(
        paneID: PaneID,
        windowTokens: Int64?,
        expectedWindowTokens: Int64?,
        expectedSessionID: UUID?
    ) throws {
        throw ClaudeAutoCompactionError.persistenceFailed
    }
}
