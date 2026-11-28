import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("AI provider registry")
struct AIProviderRegistryTests {
    /// R1 / SP14. Production edit that makes this fail: derive the Keychain
    /// account from provider name or touch the secure store during rename.
    @Test func renameKeepsTheStableAccountAndMakesNoSecureStoreCall() throws {
        let original = Self.provider(name: "Old Name")
        let fixture = Self.fixture(rows: [original], secrets: [AIProviderRegistry.account(for: original.id): "secret"])
        fixture.registry.load()

        let outcome = fixture.registry.update(id: original.id, draft: Self.draft(name: "New Name", replacement: nil))
        let saved = try #require(outcome.savedRecord)
        #expect(saved.id == original.id)
        #expect(saved.name == "New Name")
        #expect(AIProviderRegistry.account(for: saved.id) == original.id.uuidString.lowercased())
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.secure.writes.isEmpty)
        #expect(fixture.secure.deletes.isEmpty)
    }

    /// R6/R7 / SP7. Production edit that makes this fail: cache a missing
    /// credential instead of reading the stable account on each action.
    @Test func credentialIsReadFreshAfterAPreviouslyMissingItemReturns() {
        let provider = Self.provider()
        let fixture = Self.fixture(rows: [provider])
        fixture.registry.load()

        #expect(fixture.registry.credential(for: provider.id) == .failure(.notFound))
        fixture.secure.items[AIProviderRegistry.account(for: provider.id)] = "restored"
        #expect(fixture.registry.credential(for: provider.id) == .success("restored"))
        #expect(fixture.secure.reads.count == 2)
        #expect(fixture.secure.reads.allSatisfy { !$0.allowUserInteraction })
    }

    /// R25 / SP15. Production edit that makes this fail: clear a tombstone
    /// after a denied delete, enumerate the Keychain, or delete another id.
    @Test func deniedCredentialDeleteLeavesOnlyThatProvidersTombstoneForRetry() throws {
        let provider = Self.provider()
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "secret"])
        fixture.secure.deleteError = .denied(-25_293)
        fixture.registry.load()

        let outcome = fixture.registry.remove(id: provider.id)
        #expect(outcome.savedRecord?.id == provider.id)
        #expect(fixture.store.rows.isEmpty)
        #expect(fixture.store.tombstones == [account])
        #expect(fixture.secure.deletes == [account])

        fixture.secure.deleteError = nil
        fixture.registry.sweepTombstonedCredentials()
        #expect(fixture.store.tombstones.isEmpty)
        #expect(fixture.secure.deletes == [account, account])
    }

    /// R25's not-found permit. Production edit that makes this fail: treat
    /// an already absent item as an unresolved tombstone.
    @Test func notFoundCredentialDeleteClearsTheTombstone() {
        let provider = Self.provider()
        let fixture = Self.fixture(rows: [provider])
        fixture.registry.load()
        #expect(fixture.registry.remove(id: provider.id).savedRecord?.id == provider.id)
        #expect(fixture.store.tombstones.isEmpty)
    }

    /// Amendment 8 F3. Production edit that makes this fail: sweep from a
    /// cached provider list, or delete a tombstoned account that a freshly
    /// loaded provider row still references.
    @Test func sweepFreshlyReadsProvidersAndTombstonesAndSkipsALiveProviderAccount() {
        let live = Self.provider(name: "Live")
        let liveAccount = AIProviderRegistry.account(for: live.id)
        let staleAccount = UUID().uuidString.lowercased()
        let fixture = Self.fixture(
            rows: [live],
            secrets: [liveAccount: "live-secret", staleAccount: "stale-secret"]
        )
        fixture.store.tombstones = [liveAccount, staleAccount]
        fixture.registry.load()
        #expect(fixture.store.loadAllCount == 1, "premise: the ordinary registry load happened once")

        fixture.registry.sweepTombstonedCredentials()

        #expect(fixture.store.loadAllCount == 2, "the sweep must make its own fresh provider read")
        #expect(fixture.store.loadTombstonesCount == 1)
        #expect(fixture.secure.deletes == [staleAccount])
        #expect(fixture.secure.items[liveAccount] == "live-secret")
        #expect(fixture.secure.items[staleAccount] == nil)
        #expect(fixture.store.tombstones == [liveAccount])
    }

    /// Amendment 8 F3 provider-load failure. Production edit that makes
    /// this fail: continue with tombstone deletion after the fresh provider
    /// read throws, or reuse the last successful in-memory provider list.
    @Test func sweepFailsClosedWhenTheFreshProviderLoadThrows() {
        let staleAccount = UUID().uuidString.lowercased()
        let fixture = Self.fixture(secrets: [staleAccount: "secret"])
        fixture.store.tombstones = [staleAccount]
        fixture.registry.load()
        fixture.store.loadAllError = ProviderRecoveryStoreError.injected

        fixture.registry.sweepTombstonedCredentials()

        #expect(fixture.store.loadAllCount == 2, "the sweep must attempt a fresh provider read")
        #expect(fixture.store.loadTombstonesCount == 0, "a failed provider read must stop before tombstones")
        #expect(fixture.secure.deletes.isEmpty)
        #expect(fixture.secure.items[staleAccount] == "secret")
        #expect(fixture.store.tombstones == [staleAccount])
    }

    /// Amendment 8 F3 tombstone-load failure. Production edit that makes
    /// this fail: omit the fresh provider read before loading tombstones, or
    /// delete credentials after the tombstone read throws.
    @Test func sweepFailsClosedWhenTheFreshTombstoneLoadThrows() {
        let staleAccount = UUID().uuidString.lowercased()
        let fixture = Self.fixture(secrets: [staleAccount: "secret"])
        fixture.store.tombstones = [staleAccount]
        fixture.registry.load()
        fixture.store.loadTombstonesError = ProviderRecoveryStoreError.injected

        fixture.registry.sweepTombstonedCredentials()

        #expect(fixture.store.loadAllCount == 2, "the provider rows must be refreshed before tombstones")
        #expect(fixture.store.loadTombstonesCount == 1)
        #expect(fixture.secure.deletes.isEmpty)
        #expect(fixture.secure.items[staleAccount] == "secret")
        #expect(fixture.store.tombstones == [staleAccount])
    }

    /// Amendment 8 F3 read-only gate. Production edit that makes this fail:
    /// perform either database reads or a secure delete after the provider
    /// registry has entered degraded read-only mode.
    @Test func readOnlySweepRefusesBeforeFreshReadsOrSecureDeletes() {
        let staleAccount = UUID().uuidString.lowercased()
        let fixture = Self.fixture(secrets: [staleAccount: "secret"], isReadOnly: true)
        fixture.store.tombstones = [staleAccount]
        fixture.registry.load()
        #expect(fixture.registry.isReadOnly, "premise: the registry is in degraded read-only mode")

        fixture.registry.sweepTombstonedCredentials()

        #expect(fixture.store.loadAllCount == 1, "only the ordinary registry load is permitted")
        #expect(fixture.store.loadTombstonesCount == 0)
        #expect(fixture.secure.deletes.isEmpty)
        #expect(fixture.secure.items[staleAccount] == "secret")
        #expect(fixture.store.tombstones == [staleAccount])
    }

    /// R26, rewritten by the AI Provider Settings Redesign plan (PS11,
    /// SP3): the committed-then-failed add now names the committed row so
    /// the editor can switch to Edit instead of inserting a duplicate on
    /// retry. Production edit that makes this fail: roll back or hide a
    /// committed provider when its optional credential write fails, or
    /// return `.saveFailed` (no record) instead of `.savedWithoutCredential`
    /// carrying the committed row's id.
    @Test func addKeepsCommittedConfigurationWhenCredentialWriteFails() throws {
        let fixture = Self.fixture()
        fixture.secure.writeError = .denied(-25_293)
        let outcome = fixture.registry.add(Self.draft(name: "OpenAI", replacement: "secret"))
        #expect(fixture.store.rows.map(\.name) == ["OpenAI"])
        let committed = try #require(fixture.store.rows.first, "premise: the provider row committed before the credential write")
        #expect(fixture.secure.writes.count == 1, "premise: the credential write was attempted once")
        let partial = try #require(outcome.savedWithoutCredential, "expected .savedWithoutCredential for a committed row whose credential write failed")
        #expect(partial.record.id == committed.id)
        #expect(partial.record.name == "OpenAI")
        #expect(partial.reason == "could not save the credential")
        #expect(fixture.store.insertCount == 1)
    }

    /// PS21 / Q6. Production edit that makes this fail: let
    /// `setEnabled(id:_:)` write `isEnabled = true` for an `.unsupported`
    /// kind (the pre-change body did, then `load()` hid it in memory), or
    /// refuse disabling one, or refuse enabling a supported kind.
    @Test func setEnabledRefusesEnablingAnUnsupportedKindButPermitsDisableAndSupportedEnable() throws {
        let future = AIProviderRecord(name: "Future", kind: .unsupported("future-wire"), baseURL: "https://example.com", defaultModel: "m", isEnabled: false)
        let refused = Self.fixture(rows: [future])
        refused.registry.load()
        try #require(refused.registry.providers.map(\.id) == [future.id], "premise: the unsupported provider loaded")
        #expect(refused.registry.setEnabled(id: future.id, true) == .refused(.unsupportedKind))
        #expect(refused.store.updateCount == 0)
        #expect(refused.store.rows.first?.isEnabled == false)
        #expect(refused.secure.writes.isEmpty)

        let disable = Self.fixture(rows: [future])
        disable.registry.load()
        let disabled = disable.registry.setEnabled(id: future.id, false)
        #expect(disabled.savedRecord?.id == future.id)
        #expect(disable.store.updateCount == 1)
        #expect(disable.store.rows.first?.isEnabled == false)

        let supported = Self.provider(name: "Supported")
        var supportedOff = supported
        supportedOff.isEnabled = false
        let enable = Self.fixture(rows: [supportedOff])
        enable.registry.load()
        #expect(enable.registry.setEnabled(id: supported.id, true).savedRecord?.isEnabled == true)
        #expect(enable.store.updateCount == 1)
        #expect(enable.store.rows.first?.isEnabled == true)
        #expect(enable.secure.writes.isEmpty)
    }

    /// R27. Production edit that makes this fail: leave optimistic metadata
    /// in memory after a credential replacement fails, or claim full save.
    @Test func editReloadsCommittedMetadataAndReportsCredentialFailure() {
        let provider = Self.provider(name: "Before")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "old-secret"])
        fixture.registry.load()
        fixture.secure.writeError = .denied(-25_293)

        let outcome = fixture.registry.update(id: provider.id, draft: Self.draft(name: "After", replacement: "new-secret"))
        #expect(outcome == .saveFailed("provider settings saved, but the credential was not replaced"))
        #expect(fixture.store.rows.first?.name == "After")
        #expect(fixture.registry.providers.first?.name == "After")
        #expect(fixture.secure.items[account] == "old-secret")
    }

    /// Amendment 8 F3 replacement recovery. Production edit that makes
    /// this fail: successfully replace the exact account's credential but
    /// leave its stale deletion tombstone queued for a later bootstrap.
    @Test func successfulCredentialReplacementClearsTheSameAccountsStaleTombstone() {
        let provider = Self.provider(name: "Before")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "old-secret"])
        fixture.store.tombstones = [account]
        fixture.registry.load()

        let outcome = fixture.registry.update(
            id: provider.id,
            draft: Self.draft(name: "After", replacement: "new-secret")
        )

        #expect(outcome.savedRecord?.id == provider.id)
        #expect(fixture.secure.writes == [
            RecordingSecureValueStore.Write(account: account, value: "new-secret", label: "After")
        ])
        #expect(fixture.secure.items[account] == "new-secret")
        #expect(fixture.store.tombstones.isEmpty)
    }

    /// Provider count refusal and permit. Production edit that makes this
    /// fail: write the 65th provider or refuse the literal 64th.
    @Test func providerCountCapIsCheckedBeforeEitherStoreWrite() {
        let sixtyThree = (0..<63).map { Self.provider(name: "P\($0)") }
        let fixture = Self.fixture(rows: sixtyThree)
        fixture.registry.load()
        #expect(fixture.registry.add(Self.draft(name: "P63")).savedRecord != nil)
        let writesAtCap = fixture.store.insertCount
        #expect(fixture.registry.add(Self.draft(name: "P64")) == .refused(.providerLimitReached))
        #expect(fixture.store.insertCount == writesAtCap)
        #expect(fixture.secure.writes.isEmpty)
    }

    /// UTF-8 field caps and their permit. Production edit that makes this
    /// fail: count provider names as Characters, or write before validation.
    @Test func providerNameCapCountsUTF8BytesBeforeWrites() {
        let asciiAtCap = String(repeating: "a", count: 120)
        let multibyteSameCharacters = String(repeating: "é", count: 120)
        #expect(asciiAtCap.count == multibyteSameCharacters.count, "fixture premise: character counts are equal")
        #expect(asciiAtCap.utf8.count == 120)
        #expect(multibyteSameCharacters.utf8.count == 240)

        let permitted = Self.fixture()
        #expect(permitted.registry.add(Self.draft(name: asciiAtCap)).savedRecord != nil)
        #expect(permitted.store.insertCount == 1)

        let refused = Self.fixture()
        #expect(refused.registry.add(Self.draft(name: multibyteSameCharacters)) == .refused(.nameTooLarge))
        #expect(refused.store.insertCount == 0)
        #expect(refused.secure.writes.isEmpty)
    }

    /// Plain-HTTP credential save. Production edit that makes this fail:
    /// refuse to save a credential for a non-loopback HTTP base URL (removed
    /// 2026-09-25; the credential still goes to the secure store, never GRDB).
    @Test func credentialSavesForNonLoopbackHTTPDomainAndAddress() {
        for baseURL in ["http://ai-box.lan:1234/v1", "http://192.168.1.20:1234/v1"] {
            let fixture = Self.fixture()
            let draft = AIProviderDraft(
                name: "LAN",
                kind: .openAICompatible,
                baseURL: baseURL,
                defaultModel: "model",
                replacementCredential: "secret"
            )
            #expect(fixture.registry.add(draft).savedRecord?.baseURL == baseURL)
            #expect(fixture.store.insertCount == 1)
            #expect(fixture.secure.writes.count == 1)
        }
    }

    /// R22 / SP20 unknown provider kind. Production edit that makes this
    /// fail: treat an unknown persisted kind as OpenAI-compatible or enabled.
    @Test func unknownProviderKindLoadsDisabledAndCannotResolveACredentialForSend() {
        let provider = AIProviderRecord(name: "Future", kind: .unsupported("future-wire"), baseURL: "https://example.com", defaultModel: "m", isEnabled: true)
        let fixture = Self.fixture(rows: [provider], secrets: [AIProviderRegistry.account(for: provider.id): "secret"])
        fixture.registry.load()
        #expect(fixture.registry.providers.first?.isEnabled == false)
        #expect(fixture.secure.reads.isEmpty)
    }

    /// Provider mutation recovery in degraded storage. Production edit that
    /// makes this fail: remove the read-only guards from enable or delete and
    /// let either operation write configuration, tombstones, or credentials.
    @Test func readOnlyRegistryRefusesEnableAndDeleteWithoutAnyStoreOrSecureWrite() {
        let provider = Self.provider()
        let fixture = Self.fixture(
            rows: [provider],
            secrets: [AIProviderRegistry.account(for: provider.id): "secret"],
            isReadOnly: true
        )
        fixture.registry.load()
        #expect(fixture.registry.providers == [provider], "premise: the read-only registry loaded the provider")
        #expect(fixture.registry.isReadOnly, "premise: mutations are disabled")

        let enable = fixture.registry.setEnabled(id: provider.id, false)
        let remove = fixture.registry.remove(id: provider.id)

        #expect(enable == .saveFailed("provider settings are read-only"))
        #expect(remove == .saveFailed("provider settings are read-only"))
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.store.deleteCount == 0)
        #expect(fixture.store.rows == [provider])
        #expect(fixture.store.tombstones.isEmpty)
        #expect(fixture.secure.writes.isEmpty)
        #expect(fixture.secure.deletes.isEmpty)
    }

    /// Stable service separation. Production edit that makes this fail:
    /// reuse the environment-variable Keychain service.
    @Test func providerCredentialsUseTheirOwnService() {
        #expect(AIProviderRegistry.keychainService(bundleIdentifier: "com.example.Flightdeck") == "com.example.Flightdeck.ai-provider")
        #expect(AIProviderRegistry.keychainService(bundleIdentifier: "com.example.Flightdeck") != EnvironmentRegistry.keychainService(bundleIdentifier: "com.example.Flightdeck"))
    }

    /// Amendment 9 A9-R13 registry add reader. Production edit that makes
    /// this fail: change either provider URL/model UTF-8 bound in
    /// `AIProviderRegistry.validationError(for:)` to a character count.
    @Test func registryAddUsesUTF8BoundsForBaseURLAndDefaultModelBeforeWrites() throws {
        let prefix = "https://example.com/"
        let asciiBase = prefix + String(repeating: "a", count: APIChatLimits.baseURLBytes - prefix.utf8.count)
        let overBase = asciiBase + "a"
        let multibyteBase = prefix + String(repeating: "é", count: APIChatLimits.baseURLBytes - prefix.utf8.count)
        let asciiModel = String(repeating: "m", count: APIChatLimits.modelIdentifierBytes)
        let overModel = asciiModel + "m"
        let multibyteModel = String(repeating: "é", count: APIChatLimits.modelIdentifierBytes)
        try #require(URLComponents(string: asciiBase)?.host == "example.com")
        try #require(URLComponents(string: overBase)?.host == "example.com")
        try #require(URLComponents(string: multibyteBase)?.host == "example.com")
        try #require(asciiBase.utf8.count == APIChatLimits.baseURLBytes)
        try #require(multibyteBase.count == asciiBase.count)
        try #require(multibyteBase.utf8.count > APIChatLimits.baseURLBytes)
        try #require(asciiModel.utf8.count == APIChatLimits.modelIdentifierBytes)
        try #require(multibyteModel.count == asciiModel.count)
        try #require(multibyteModel.utf8.count > APIChatLimits.modelIdentifierBytes)

        let permitted = Self.fixture()
        let saved = permitted.registry.add(AIProviderDraft(name: "Exact", kind: .openAICompatible, baseURL: asciiBase, defaultModel: asciiModel))
        #expect(saved.savedRecord?.baseURL == asciiBase)
        #expect(saved.savedRecord?.defaultModel == asciiModel)
        #expect(permitted.store.insertCount == 1)

        for (baseURL, model, error) in [
            (overBase, "model", AIProviderValidationError.baseURLTooLarge),
            (multibyteBase, "model", .baseURLTooLarge),
            ("https://example.com/v1", overModel, .modelTooLarge),
            ("https://example.com/v1", multibyteModel, .modelTooLarge),
        ] {
            let refused = Self.fixture(secrets: ["account": "secret"])
            #expect(refused.registry.add(AIProviderDraft(name: "Refused", kind: .openAICompatible, baseURL: baseURL, defaultModel: model, replacementCredential: "new-secret")) == .refused(error))
            #expect(refused.store.insertCount == 0)
            #expect(refused.store.rows.isEmpty)
            #expect(refused.secure.writes.isEmpty)
        }
    }

    /// Amendment 9 A9-R13 registry edit reader. Production edit that makes
    /// this fail: bypass the base URL/model byte validation on
    /// `AIProviderRegistry.update(id:draft:)`.
    @Test func registryEditUsesUTF8BoundsAndPreservesExistingRecordAndCredentialOnRefusal() throws {
        let prefix = "https://example.com/"
        let asciiBase = prefix + String(repeating: "a", count: APIChatLimits.baseURLBytes - prefix.utf8.count)
        let multibyteBase = prefix + String(repeating: "é", count: APIChatLimits.baseURLBytes - prefix.utf8.count)
        let asciiModel = String(repeating: "m", count: APIChatLimits.modelIdentifierBytes)
        let multibyteModel = String(repeating: "é", count: APIChatLimits.modelIdentifierBytes)
        try #require(URLComponents(string: asciiBase)?.host == "example.com")
        try #require(URLComponents(string: multibyteBase)?.host == "example.com")
        try #require(multibyteBase.count == asciiBase.count)
        try #require(multibyteBase.utf8.count > APIChatLimits.baseURLBytes)
        try #require(multibyteModel.count == asciiModel.count)
        try #require(multibyteModel.utf8.count > APIChatLimits.modelIdentifierBytes)

        let provider = Self.provider(name: "Before")
        let account = AIProviderRegistry.account(for: provider.id)
        let permitted = Self.fixture(rows: [provider], secrets: [account: "old-secret"])
        permitted.registry.load()
        let saved = permitted.registry.update(
            id: provider.id,
            draft: AIProviderDraft(name: "After", kind: .openAICompatible, baseURL: asciiBase, defaultModel: asciiModel)
        )
        #expect(saved.savedRecord?.baseURL == asciiBase)
        #expect(permitted.store.rows.first?.defaultModel == asciiModel)
        #expect(permitted.store.updateCount == 1)

        for (baseURL, model, error) in [
            (asciiBase + "a", "model", AIProviderValidationError.baseURLTooLarge),
            (multibyteBase, "model", .baseURLTooLarge),
            ("https://example.com/v1", asciiModel + "m", .modelTooLarge),
            ("https://example.com/v1", multibyteModel, .modelTooLarge),
        ] {
            let refused = Self.fixture(rows: [provider], secrets: [account: "old-secret"])
            refused.registry.load()
            #expect(refused.registry.update(id: provider.id, draft: AIProviderDraft(name: "Rejected", kind: .openAICompatible, baseURL: baseURL, defaultModel: model, replacementCredential: "new-secret")) == .refused(error))
            #expect(refused.store.updateCount == 0)
            #expect(refused.store.rows == [provider])
            #expect(refused.secure.items[account] == "old-secret")
            #expect(refused.secure.writes.isEmpty)
        }
    }

    private static func fixture(
        rows: [AIProviderRecord] = [],
        secrets: [String: String] = [:],
        isReadOnly: Bool = false
    ) -> (registry: AIProviderRegistry, store: FakeAIProviderStore, secure: RecordingSecureValueStore) {
        let store = FakeAIProviderStore(rows: rows)
        let secure = RecordingSecureValueStore(items: secrets)
        return (AIProviderRegistry(store: store, secureStore: secure, isReadOnly: isReadOnly), store, secure)
    }

    private static func provider(name: String = "Provider") -> AIProviderRecord {
        AIProviderRecord(name: name, kind: .openAICompatible, baseURL: "https://example.com/v1", defaultModel: "model")
    }

    private static func draft(name: String, replacement: String? = nil) -> AIProviderDraft {
        AIProviderDraft(name: name, kind: .openAICompatible, baseURL: "https://example.com/v1", defaultModel: "model", replacementCredential: replacement)
    }
}

private extension AIProviderMutationOutcome {
    var savedRecord: AIProviderRecord? {
        guard case .saved(let record) = self else { return nil }
        return record
    }

    var savedWithoutCredential: (record: AIProviderRecord, reason: String)? {
        guard case .savedWithoutCredential(let record, let reason) = self else { return nil }
        return (record, reason)
    }
}

private enum ProviderRecoveryStoreError: Error {
    case injected
}

@MainActor
private final class FakeAIProviderStore: AIProviderStore {
    var rows: [AIProviderRecord]
    var tombstones: [String] = []
    var loadAllError: Error?
    var loadTombstonesError: Error?
    var insertError: Error?
    var updateError: Error?
    var deleteError: Error?
    private(set) var loadAllCount = 0
    private(set) var loadTombstonesCount = 0
    private(set) var insertCount = 0
    private(set) var updateCount = 0
    private(set) var deleteCount = 0

    init(rows: [AIProviderRecord]) {
        self.rows = rows
    }

    func loadAll() throws -> [AIProviderRecord] {
        loadAllCount += 1
        if let loadAllError { throw loadAllError }
        return rows
    }

    func insert(_ record: AIProviderRecord) throws {
        insertCount += 1
        if let insertError { throw insertError }
        rows.append(record)
    }

    func update(_ record: AIProviderRecord) throws {
        updateCount += 1
        if let updateError { throw updateError }
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else { return }
        rows[index] = record
    }

    func delete(id: UUID, tombstoningAccount account: String) throws {
        deleteCount += 1
        if let deleteError { throw deleteError }
        rows.removeAll { $0.id == id }
        if !tombstones.contains(account) { tombstones.append(account) }
    }

    func insertTombstone(account: String) throws {
        if !tombstones.contains(account) { tombstones.append(account) }
    }

    func deleteTombstone(account: String) throws {
        tombstones.removeAll { $0 == account }
    }

    func loadTombstones() throws -> [String] {
        loadTombstonesCount += 1
        if let loadTombstonesError { throw loadTombstonesError }
        return tombstones
    }
}
