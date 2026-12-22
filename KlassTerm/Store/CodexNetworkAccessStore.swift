import Foundation
import GRDB

// STUB (I1): reads return `.invalid(storedLiteral: "STUB")`, `resolveLaunch`
// returns `(.codexSettings, followedDefault: false)` (no explicit pane
// value resolves to that), and every write throws
// `.persistenceFailed` without touching storage. I2 replaces the bodies;
// the v21 migration is deliberately absent until then.

@MainActor
protocol CodexNetworkAccessStore {
    func readPaneSetting(paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting
    func readDefault() throws -> CodexNetworkAccessStoredDefault
    func resolveLaunch(paneID: PaneID) throws -> CodexNetworkAccessLaunch
    func setPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expected: CodexNetworkAccessPaneSetting,
        expectedSessionID: UUID?
    ) throws
    func replaceInvalidPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws
    func setDefault(_ mode: CodexNetworkAccessMode) throws
}

@MainActor
struct GRDBCodexNetworkAccessStore: CodexNetworkAccessStore {
    private let queue: DatabaseQueue
    private let isReadOnly: Bool

    init(queue: DatabaseQueue, isReadOnly: Bool) {
        self.queue = queue
        self.isReadOnly = isReadOnly
    }

    func readPaneSetting(paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting {
        .invalid(storedLiteral: "STUB")
    }

    func readDefault() throws -> CodexNetworkAccessStoredDefault {
        .invalid(storedLiteral: "STUB")
    }

    func resolveLaunch(paneID: PaneID) throws -> CodexNetworkAccessLaunch {
        CodexNetworkAccessLaunch(mode: .codexSettings, followedDefault: false)
    }

    func setPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expected: CodexNetworkAccessPaneSetting,
        expectedSessionID: UUID?
    ) throws {
        throw CodexNetworkAccessError.persistenceFailed
    }

    func replaceInvalidPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        throw CodexNetworkAccessError.persistenceFailed
    }

    func setDefault(_ mode: CodexNetworkAccessMode) throws {
        throw CodexNetworkAccessError.persistenceFailed
    }
}

@MainActor
final class InMemoryCodexNetworkAccessStore: CodexNetworkAccessStore {
    init() {}

    func readPaneSetting(paneID: PaneID) throws -> CodexNetworkAccessStoredPaneSetting {
        .invalid(storedLiteral: "STUB")
    }

    func readDefault() throws -> CodexNetworkAccessStoredDefault {
        .invalid(storedLiteral: "STUB")
    }

    func resolveLaunch(paneID: PaneID) throws -> CodexNetworkAccessLaunch {
        CodexNetworkAccessLaunch(mode: .codexSettings, followedDefault: false)
    }

    func setPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expected: CodexNetworkAccessPaneSetting,
        expectedSessionID: UUID?
    ) throws {
        throw CodexNetworkAccessError.persistenceFailed
    }

    func replaceInvalidPaneSetting(
        paneID: PaneID,
        _ setting: CodexNetworkAccessPaneSetting,
        expectedStoredLiteral: String,
        expectedSessionID: UUID?
    ) throws {
        throw CodexNetworkAccessError.persistenceFailed
    }

    func setDefault(_ mode: CodexNetworkAccessMode) throws {
        throw CodexNetworkAccessError.persistenceFailed
    }
}
