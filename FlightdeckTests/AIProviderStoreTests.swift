import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("AI provider persistence")
struct AIProviderStoreTests {
    /// R2/R25. Production edit that makes this fail: delete the provider and
    /// insert its tombstone in separate transactions, or fail to persist the
    /// lowercase UUID account.
    @Test func providerDeleteAndCredentialTombstoneCommitTogether() throws {
        let fixture = try Self.fixture()
        let provider = Self.provider()
        do {
            try fixture.store.insert(provider)
            try fixture.store.delete(id: provider.id, tombstoningAccount: AIProviderRegistry.account(for: provider.id))
            #expect(try fixture.store.loadAll().isEmpty)
            #expect(try fixture.store.loadTombstones() == [provider.id.uuidString.lowercased()])
        } catch AIProviderStoreError.stubNotImplemented {
            Issue.record("AIProviderStore delete reached the test-first stub")
        }
    }

    /// R1/SP14 store half. Production edit that makes this fail: implement a
    /// rename as delete plus insert and thereby change the stable row id.
    @Test func updatingAProviderNameKeepsItsIdentity() throws {
        let fixture = try Self.fixture()
        var provider = Self.provider()
        do {
            try fixture.store.insert(provider)
            provider.name = "Renamed"
            try fixture.store.update(provider)
            let loaded = try #require(try fixture.store.loadAll().first)
            #expect(loaded.id == provider.id)
            #expect(loaded.name == "Renamed")
            #expect(try fixture.store.loadTombstones().isEmpty)
        } catch AIProviderStoreError.stubNotImplemented {
            Issue.record("AIProviderStore update reached the test-first stub")
        }
    }

    /// Provider-name uniqueness and its permit. Production edit that makes
    /// this fail: compare names case-sensitively or before trimming.
    @Test func normalizedProviderNamesAreUniqueCaseInsensitively() throws {
        let fixture = try Self.fixture()
        do {
            try fixture.store.insert(Self.provider(name: "OpenAI"))
            try fixture.store.insert(Self.provider(name: "LM Studio"))
            #expect(try fixture.store.loadAll().count == 2, "permit premise: distinct names persist")
            do {
                try fixture.store.insert(Self.provider(name: " openai "))
                Issue.record("expected normalized duplicate name to be refused")
            } catch AIProviderStoreError.stubNotImplemented {
                Issue.record("AIProviderStore uniqueness reached the test-first stub")
            } catch {
                // Expected database uniqueness refusal.
            }
        } catch AIProviderStoreError.stubNotImplemented {
            Issue.record("AIProviderStore insert reached the test-first stub")
        }
    }

    /// R25 sweep prerequisite. Production edit that makes this fail: load
    /// tombstones from a cache instead of the durable table.
    @Test func tombstonesReloadAcrossStoreInstances() throws {
        let fixture = try Self.fixture()
        let account = UUID().uuidString.lowercased()
        do {
            try fixture.store.insertTombstone(account: account)
            let reloaded = GRDBAIProviderStore(queue: fixture.database.queue)
            #expect(try reloaded.loadTombstones() == [account])
            try reloaded.deleteTombstone(account: account)
            #expect(try fixture.store.loadTombstones().isEmpty)
        } catch AIProviderStoreError.stubNotImplemented {
            Issue.record("AIProviderStore tombstones reached the test-first stub")
        }
    }

    private struct Fixture {
        let database: FlightdeckDatabase
        let store: GRDBAIProviderStore
    }

    private static func fixture() throws -> Fixture {
        let dir = TestScratch.root.appendingPathComponent("ai-provider-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let database = try FlightdeckDatabase.open(fileURL: dir.appendingPathComponent("flightdeck.sqlite"), legacyRegistryURL: nil)
        return Fixture(database: database, store: GRDBAIProviderStore(queue: database.queue))
    }

    private static func provider(name: String = "Provider") -> AIProviderRecord {
        AIProviderRecord(name: name, kind: .openAICompatible, baseURL: "https://example.com/v1", defaultModel: "model")
    }
}
