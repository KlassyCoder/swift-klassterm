import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("AI provider bootstrap recovery")
struct AIProviderBootstrapRecoveryTests {
    /// Amendment 8 F3 bootstrap liveness. Production edit that makes this
    /// fail: omit the provider tombstone sweep from `PaneWorkspace.bootstrap`,
    /// or invoke a sweep that does not freshly load providers and tombstones.
    @Test func bootstrapSweepsAStaleProviderCredentialAndClearsItsTombstone() {
        let staleAccount = UUID().uuidString.lowercased()
        let store = BootstrapAIProviderStore(tombstones: [staleAccount])
        let secure = RecordingSecureValueStore(items: [staleAccount: "stale-secret"])
        let workspace = Self.workspace(providerStore: store, secureStore: secure)

        workspace.bootstrap()

        #expect(store.loadAllCount == 2, "one registry load plus one fresh sweep read")
        #expect(store.loadTombstonesCount == 1)
        #expect(secure.deletes == [staleAccount])
        #expect(secure.items[staleAccount] == nil)
        #expect(store.tombstones.isEmpty)
    }

    /// Amendment 8 F3 retry across launch. Production edit that makes this
    /// fail: clear a tombstone after a denied secure delete, omit bootstrap
    /// sweeping, or fail to retry the retained tombstone in a new workspace.
    @Test func deniedBootstrapDeleteRetainsItsTombstoneForANewWorkspaceRetry() {
        let staleAccount = UUID().uuidString.lowercased()
        let store = BootstrapAIProviderStore(tombstones: [staleAccount])
        let secure = RecordingSecureValueStore(items: [staleAccount: "stale-secret"])
        secure.deleteError = .denied(-25_293)

        let firstWorkspace = Self.workspace(providerStore: store, secureStore: secure)
        firstWorkspace.bootstrap()

        #expect(secure.deletes == [staleAccount], "premise: the first bootstrap attempted the exact tombstone")
        #expect(secure.items[staleAccount] == "stale-secret")
        #expect(store.tombstones == [staleAccount])

        secure.deleteError = nil
        let recreatedWorkspace = Self.workspace(providerStore: store, secureStore: secure)
        recreatedWorkspace.bootstrap()

        #expect(secure.deletes == [staleAccount, staleAccount])
        #expect(secure.items[staleAccount] == nil)
        #expect(store.tombstones.isEmpty)
    }

    private static func workspace(
        providerStore: BootstrapAIProviderStore,
        secureStore: RecordingSecureValueStore
    ) -> PaneWorkspace {
        PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            branchProbe: { _ in
                GitBranchProbe.Info(
                    isRepository: false,
                    currentBranch: nil,
                    defaultBranch: nil,
                    probeFailed: false
                )
            },
            gitService: ScriptedGitWorktreeService(),
            gitPathResolver: { nil },
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            providerSecureValueStore: secureStore,
            aiProviderStore: providerStore,
            apiChatStore: FakeAPIChatStore()
        )
    }
}

@MainActor
private final class BootstrapAIProviderStore: AIProviderStore {
    var rows: [AIProviderRecord]
    var tombstones: [String]
    private(set) var loadAllCount = 0
    private(set) var loadTombstonesCount = 0

    init(rows: [AIProviderRecord] = [], tombstones: [String] = []) {
        self.rows = rows
        self.tombstones = tombstones
    }

    func loadAll() throws -> [AIProviderRecord] {
        loadAllCount += 1
        return rows
    }

    func insert(_ record: AIProviderRecord) throws {
        rows.append(record)
    }

    func update(_ record: AIProviderRecord) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else { return }
        rows[index] = record
    }

    func delete(id: UUID, tombstoningAccount account: String) throws {
        rows.removeAll { $0.id == id }
        if !tombstones.contains(account) {
            tombstones.append(account)
        }
    }

    func insertTombstone(account: String) throws {
        if !tombstones.contains(account) {
            tombstones.append(account)
        }
    }

    func deleteTombstone(account: String) throws {
        tombstones.removeAll { $0 == account }
    }

    func loadTombstones() throws -> [String] {
        loadTombstonesCount += 1
        return tombstones
    }
}
