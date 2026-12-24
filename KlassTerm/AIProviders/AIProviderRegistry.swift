import Foundation
import Observation

@MainActor
@Observable
final class AIProviderRegistry {
    private(set) var providers: [AIProviderRecord] = []
    private(set) var isReadOnly: Bool
    private(set) var loadFailure: String?

    @ObservationIgnored private let store: any AIProviderStore
    @ObservationIgnored private let secureStore: any SecureValueStore

    init(store: any AIProviderStore, secureStore: any SecureValueStore, isReadOnly: Bool = false) {
        self.store = store
        self.secureStore = secureStore
        self.isReadOnly = isReadOnly
    }

    static func keychainService(bundleIdentifier: String) -> String {
        "\(bundleIdentifier).ai-provider"
    }

    static func account(for id: UUID) -> String {
        id.uuidString.lowercased()
    }

    func load() {
        do {
            let loaded = try store.loadAll().map { provider -> AIProviderRecord in
                guard case .unsupported = provider.kind else { return provider }
                var disabled = provider
                disabled.isEnabled = false
                return disabled
            }
            providers = loaded
            loadFailure = nil
        } catch {
            providers = []
            isReadOnly = true
            loadFailure = "Could not read AI providers: \(error)"
        }
        reloadConversationApprovals()
    }

    func add(_ draft: AIProviderDraft) -> AIProviderMutationOutcome {
        guard !isReadOnly else { return .saveFailed("provider settings are read-only") }
        guard providers.count < APIChatLimits.providers else { return .refused(.providerLimitReached) }
        if let error = validationError(for: draft) { return .refused(error) }
        guard let record = record(from: draft) else { return .saveFailed("could not save provider settings") }
        do {
            try store.insert(record)
            load()
            if let credential = nonemptyCredential(draft.replacementCredential) {
                do {
                    let account = Self.account(for: record.id)
                    try secureStore.write(account: account, value: credential, label: record.name)
                    try? store.deleteTombstone(account: account)
                }
                catch { return .savedWithoutCredential(record, reason: "could not save the credential") }
            }
            return .saved(record)
        } catch {
            return .saveFailed("could not save provider settings")
        }
    }

    func update(id: UUID, draft: AIProviderDraft) -> AIProviderMutationOutcome {
        guard !isReadOnly else { return .saveFailed("provider settings are read-only") }
        guard let existing = providers.first(where: { $0.id == id }) else { return .saveFailed("provider not found") }
        if let error = validationError(for: draft) { return .refused(error) }
        guard let record = record(from: draft, id: id, createdAt: existing.createdAt) else { return .saveFailed("could not save provider settings") }
        do {
            try store.update(record)
            load()
            if let credential = nonemptyCredential(draft.replacementCredential) {
                do {
                    let account = Self.account(for: id)
                    try secureStore.write(account: account, value: credential, label: record.name)
                    try? store.deleteTombstone(account: account)
                }
                catch { return .saveFailed("provider settings saved, but the credential was not replaced") }
            }
            return .saved(record)
        } catch {
            return .saveFailed("could not save provider settings")
        }
    }

    func setEnabled(id: UUID, _ enabled: Bool) -> AIProviderMutationOutcome {
        guard !isReadOnly else { return .saveFailed("provider settings are read-only") }
        guard var provider = providers.first(where: { $0.id == id }) else { return .saveFailed("provider not found") }
        // A newer build's kind is not one this build knows how to send a
        // request for, so re-enabling it here would silently persist a
        // provider that reads as active but can never be used (Q6).
        // Disabling one stays permitted.
        if enabled, case .unsupported = provider.kind { return .refused(.unsupportedKind) }
        provider.isEnabled = enabled
        do { try store.update(provider); load(); return .saved(provider) }
        catch { return .saveFailed("could not save provider settings") }
    }

    func remove(id: UUID) -> AIProviderMutationOutcome {
        guard !isReadOnly else { return .saveFailed("provider settings are read-only") }
        guard let provider = providers.first(where: { $0.id == id }) else { return .saveFailed("provider not found") }
        let account = Self.account(for: id)
        do {
            try store.delete(id: id, tombstoningAccount: account)
            load()
            do {
                try secureStore.delete(account: account)
                try? store.deleteTombstone(account: account)
            } catch SecureValueError.notFound {
                try? store.deleteTombstone(account: account)
            } catch { }
            return .saved(provider)
        } catch { return .saveFailed("could not delete provider") }
    }

    // MARK: - Conversation approvals

    /// The approvals as last loaded, for the settings UI only. Send
    /// decisions never read this map (Amendment 1, 3.4).
    private(set) var conversationApprovals: [UUID: AIProviderConversationApproval] = [:]
    private(set) var conversationApprovalLoadFailure: String?

    var canStoreConversationApprovals: Bool {
        !isReadOnly && conversationApprovalLoadFailure == nil
    }

    func conversationApproval(for providerID: UUID) -> AIProviderConversationApproval? {
        conversationApprovals[providerID]
    }

    /// Reads the store on every call, never the map, so a revoke or void by
    /// any writer takes effect at once. A failed read fails closed and
    /// leaves providers and the read-only flag alone. A failure also empties
    /// the settings map and records the unknown state; the first success after
    /// one refreshes the map and ends that state.
    func hasConversationApproval(providerID: UUID, kind: AIProviderKind, origin: APIChatOrigin) -> Bool {
        do {
            let rows = try store.loadConversationApprovals()
            if conversationApprovalLoadFailure != nil { applyConversationApprovals(rows) }
            return rows.contains {
                $0.providerId == providerID && $0.kind == kind && $0.origin == origin
            }
        } catch {
            conversationApprovals = [:]
            conversationApprovalLoadFailure = Self.unknownApprovalStateMessage
            return false
        }
    }

    /// `true` when the write succeeded, whatever the reload that follows finds.
    func approveConversationDestination(providerID: UUID, kind: AIProviderKind, origin: APIChatOrigin) -> Bool {
        guard !isReadOnly else { return false }
        do {
            try store.saveConversationApproval(
                AIProviderConversationApproval(providerId: providerID, kind: kind, origin: origin)
            )
        } catch { return false }
        reloadConversationApprovals()
        return true
    }

    /// `true` when the delete succeeded, whatever the reload that follows finds.
    func revokeConversationApproval(providerID: UUID) -> Bool {
        guard !isReadOnly else { return false }
        do { try store.deleteConversationApproval(providerID: providerID) } catch { return false }
        reloadConversationApprovals()
        return true
    }

    /// Reloads only the approvals. A failure empties the map and records the
    /// failure instead of keeping a stale map.
    func reloadConversationApprovals() {
        do {
            applyConversationApprovals(try store.loadConversationApprovals())
        } catch {
            conversationApprovals = [:]
            conversationApprovalLoadFailure = Self.unknownApprovalStateMessage
        }
    }

    /// Keeps the rows whose provider is listed and whose kind and origin
    /// match that provider's current binding, the same test a send applies,
    /// so Settings never shows an approval a send would reject.
    private func applyConversationApprovals(_ rows: [AIProviderConversationApproval]) {
        let bindings = Dictionary(providers.map { provider in
            (provider.id, AIProviderConversationBinding.make(kind: provider.kind, baseURL: provider.baseURL))
        }, uniquingKeysWith: { _, last in last })
        let current = rows.filter { row in
            guard let binding = bindings[row.providerId] ?? nil else { return false }
            return binding.kind == row.kind && binding.origin == row.origin
        }
        conversationApprovals = Dictionary(current.map { ($0.providerId, $0) }, uniquingKeysWith: { _, last in last })
        conversationApprovalLoadFailure = nil
    }

    private static let unknownApprovalStateMessage =
        "Could not read conversation approvals, so their state is unknown. Reopen Settings to retry."

    func credential(for id: UUID) -> Result<String?, SecureValueError> {
        guard let provider = providers.first(where: { $0.id == id }) else { return .failure(.notFound) }
        guard case .unsupported = provider.kind else {
            return secureStore.read(account: Self.account(for: id), allowUserInteraction: false).map(Optional.some)
        }
        return .failure(.notFound)
    }

    func sweepTombstonedCredentials() {
        guard !isReadOnly, loadFailure == nil else { return }
        let liveAccounts: Set<String>
        let tombstones: [String]
        do {
            liveAccounts = Set(try store.loadAll().map { Self.account(for: $0.id) })
            tombstones = try store.loadTombstones()
        } catch { return }
        for account in tombstones where !liveAccounts.contains(account) {
            do {
                try secureStore.delete(account: account)
                try? store.deleteTombstone(account: account)
            } catch SecureValueError.notFound {
                try? store.deleteTombstone(account: account)
            } catch { }
        }
    }

    private func nonemptyCredential(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func record(from draft: AIProviderDraft, id: UUID = UUID(), createdAt: Date = Date()) -> AIProviderRecord? {
        guard validationError(for: draft) == nil else { return nil }
        let maxTokens: Int?
        switch APIChatLimits.parseMaximumOutputTokens(draft.maxOutputTokensText, required: draft.kind.requiresCredential) {
        case .success(let value): maxTokens = value
        case .failure: return nil
        }
        return AIProviderRecord(id: id, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), kind: draft.kind, baseURL: draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines), defaultModel: draft.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines), maxOutputTokens: maxTokens, isEnabled: draft.isEnabled, createdAt: createdAt)
    }

    private func validationError(for draft: AIProviderDraft) -> AIProviderValidationError? {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .invalidName }
        guard name.utf8.count <= APIChatLimits.providerNameBytes else { return .nameTooLarge }
        guard draft.baseURL.utf8.count <= APIChatLimits.baseURLBytes else { return .baseURLTooLarge }
        guard draft.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count <= APIChatLimits.modelIdentifierBytes, !draft.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .modelTooLarge }
        guard case .unsupported = draft.kind else {
            guard let components = URLComponents(string: draft.baseURL), components.scheme != nil, components.host != nil else { return .invalidURL }
            if case .failure(let error) = APIChatLimits.parseMaximumOutputTokens(draft.maxOutputTokensText, required: draft.kind.requiresCredential) { return error }
            return nil
        }
        return .unsupportedKind
    }
}
