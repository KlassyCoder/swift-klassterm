import Foundation
import Observation
import SwiftUI

nonisolated protocol AIProviderModelListing: Sendable {
    func listModels(
        provider: AIProviderRecord,
        credential: String?
    ) async -> Result<[AIModelDescriptor], APIChatFailure>
}

extension APIChatClient: AIProviderModelListing {}

nonisolated enum AIProviderConnectionTestFailure: Error, Equatable, Sendable {
    case validation(AIProviderValidationError)
    case credential(SecureValueError)
    case request(APIChatFailure)
}

nonisolated enum AIProviderProbeAuthentication: Equatable, Sendable {
    case anonymous
    case authenticated
}

nonisolated enum AIProviderConnectionTestState: Equatable, Sendable {
    case idle
    case testing
    case awaitingConsent(APIChatDestinationConsent)
    case reachableAuthenticationRequired(APIChatOrigin)
    case succeeded(modelCount: Int, authentication: AIProviderProbeAuthentication)
    case failed(AIProviderConnectionTestFailure)
}

@MainActor
@Observable
final class AIProviderEditorModel: Identifiable {
    var draft: AIProviderDraft
    private(set) var discoveredModels: [AIModelDescriptor]
    private(set) var connectionTestState: AIProviderConnectionTestState
    let presentationID: UUID
    nonisolated var id: UUID { presentationID }
    private(set) var existingProviderID: UUID?
    private(set) var isClosed = false
    private(set) var saveMessage: String?

    @ObservationIgnored private var baseline: AIProviderRecord?
    @ObservationIgnored private let registry: AIProviderRegistry
    @ObservationIgnored private let modelLister: any AIProviderModelListing
    @ObservationIgnored private var probeGeneration = 0
    @ObservationIgnored private var pendingConsentKind: AIProviderKind?
    @ObservationIgnored private var pendingConsentBaseURL: String?
    @ObservationIgnored private var trackedTasks: [Task<Void, Never>] = []

    init(
        existingProviderID: UUID?,
        draft: AIProviderDraft,
        registry: AIProviderRegistry,
        modelLister: any AIProviderModelListing,
        discoveredModels: [AIModelDescriptor] = [],
        presentationID: UUID = UUID(),
        baseline: AIProviderRecord? = nil
    ) {
        self.existingProviderID = existingProviderID
        self.draft = draft
        self.registry = registry
        self.modelLister = modelLister
        self.discoveredModels = discoveredModels
        self.connectionTestState = .idle
        self.presentationID = presentationID
        self.baseline = baseline
    }

    // MARK: - Presentation (AI Provider Settings Redesign plan, section 4.5)

    var title: String { existingProviderID == nil ? "Add AI Provider" : "Edit AI Provider" }
    var saveButtonTitle: String { existingProviderID == nil ? "Add" : "Save" }

    /// The discovered model ids, plus the current default model if it is not
    /// already among them, each exactly once (PS30).
    var modelOptions: [String] {
        var options = discoveredModels.map(\.id)
        let current = draft.defaultModel
        if !current.isEmpty, !options.contains(current) {
            options.append(current)
        }
        return options
    }

    /// The Provider type selection, derived from the draft's kind plus an
    /// exact preset match (Q1) - never a substring heuristic.
    var typeChoice: AIProviderTypeChoice {
        let preset = AIProviderPresetTag.match(kind: draft.kind, baseURL: draft.baseURL)
        switch draft.kind {
        case .openAICompatible:
            if preset == .openAI { return .openAI }
            if preset == .lmStudio { return .lmStudio }
            return .customOpenAICompatible
        case .anthropic:
            if preset == .anthropic { return .anthropic }
            return .customAnthropic
        case .unsupported:
            return .customOpenAICompatible
        }
    }

    /// Applies a Provider type menu selection (PS27, PS28). A preset choice
    /// sets both kind and base URL; a Custom choice sets only the kind and
    /// clears the base URL when, and only when, it currently matches any
    /// built-in preset endpoint, of either kind (Amendment 1, A1-P1) - a
    /// typed base URL that matches no preset is left alone.
    func applyTypeChoice(_ choice: AIProviderTypeChoice) {
        switch choice {
        case .openAI:
            selectKind(.openAICompatible)
            updateBaseURL(AIProviderPreset.openAIBaseURL)
        case .lmStudio:
            selectKind(.openAICompatible)
            updateBaseURL(AIProviderPreset.lmStudioBaseURL)
        case .anthropic:
            selectKind(.anthropic)
            updateBaseURL(AIProviderPreset.anthropicBaseURL)
        case .customOpenAICompatible:
            selectKind(.openAICompatible)
            clearBaseURLIfItMatchesAPreset()
        case .customAnthropic:
            selectKind(.anthropic)
            clearBaseURLIfItMatchesAPreset()
        }
    }

    /// Sets the wire kind. Switching to Anthropic prefills the max-tokens
    /// field with the default "4096" only while that field is still blank
    /// (PS27); a typed value is never overwritten by a kind or preset
    /// change.
    func selectKind(_ kind: AIProviderKind) {
        updateKind(kind)
        if kind == .anthropic, draft.maxOutputTokensText.isEmpty {
            draft.maxOutputTokensText = "4096"
        }
    }

    /// Sets the typed API key (Amendment 1, A1-P2). A no-op once the editor
    /// is closed: without this guard, an AppKit end-editing commit that
    /// fires the `SecureField` binding's setter during dismissal - after
    /// `close()` already cleared `draft.replacementCredential` - could hand
    /// the closed editor its typed key back (finding 6). Every other field
    /// carries no secret, so only this seam is guarded.
    func setReplacementCredential(_ value: String) {
        guard !isClosed else { return }
        draft.replacementCredential = value
    }

    /// Clears the base URL when it exactly matches any built-in preset
    /// endpoint - checked under both supported kinds, not only the kind
    /// this Custom choice just selected (Amendment 1, A1-P1). Without this,
    /// choosing "Custom Anthropic-compatible" while the URL still reads the
    /// OpenAI preset (or the mirror case) left that preset's URL in place
    /// under the new kind, one "Allow" from sending its credential there. A
    /// URL matching neither preset kind is left untouched.
    private func clearBaseURLIfItMatchesAPreset() {
        let matchesAnyPreset = [AIProviderKind.openAICompatible, .anthropic].contains { kind in
            if let tag = AIProviderPresetTag.match(kind: kind, baseURL: draft.baseURL), tag != .custom {
                return true
            }
            return false
        }
        if matchesAnyPreset {
            updateBaseURL("")
        }
    }

    /// Records a Task created by the view (Test Connection or a consent
    /// action) so `close()` can cancel it. The view is responsible for
    /// wrapping every such Task in a call to this method.
    func track(_ task: Task<Void, Never>) {
        trackedTasks.append(task)
    }

    /// Ends this presentation. Idempotent (PS37): clears every transient
    /// value a late probe or consent could otherwise reach (SP1, SP6, SP9),
    /// and cancels any Task the view handed to `track(_:)` (PS2).
    func close() {
        probeGeneration += 1
        pendingConsentKind = nil
        pendingConsentBaseURL = nil
        connectionTestState = .idle
        discoveredModels = []
        draft.replacementCredential = nil
        for task in trackedTasks { task.cancel() }
        trackedTasks = []
        isClosed = true
    }

    /// Commits the draft (section 4.5). Order matters: closed/committed
    /// first, then read-only (so a load failure that empties the provider
    /// list is reported honestly rather than as "deleted", PS23), then, in
    /// edit mode only, that the row still exists and matches the baseline
    /// captured when this editor opened (PS18, PS19).
    func save() -> AIProviderEditorSaveResult {
        guard !isClosed else { return .ignored }
        guard !registry.isReadOnly else {
            return stayOpen("Could not save: provider settings are read-only.")
        }

        let outcome: AIProviderMutationOutcome
        if let existingProviderID {
            guard let current = registry.providers.first(where: { $0.id == existingProviderID }) else {
                return stayOpen("This provider no longer exists. Cancel to close the editor.")
            }
            guard current == baseline else {
                return stayOpen("This provider was changed while the editor was open. Cancel and reopen it to edit the current settings.")
            }
            outcome = registry.update(id: existingProviderID, draft: draft)
        } else {
            outcome = registry.add(draft)
        }

        switch outcome {
        case .saved(let record):
            close()
            return .saved(record)
        case .savedWithoutCredential(let record, let reason):
            // The row committed under a new id (add mode) or the same id
            // (edit mode); either way this editor now edits that row, so a
            // retry updates it instead of inserting a second one (SP3).
            existingProviderID = record.id
            baseline = registry.providers.first(where: { $0.id == record.id })
            return stayOpen("The provider was saved, but its API key was not (\(reason)). Save again to retry the key, or Cancel to keep the provider without it.")
        case .refused(let error):
            return stayOpen(error.providerSettingsMessage)
        case .saveFailed(let reason):
            // A partial update (the store committed, the credential write
            // failed) must not be re-reported as a conflict on retry, so the
            // baseline is rebased to what actually committed (PS12).
            if existingProviderID != nil {
                baseline = registry.providers.first(where: { $0.id == existingProviderID })
            }
            return stayOpen("Could not save: \(reason).")
        }
    }

    private func stayOpen(_ message: String) -> AIProviderEditorSaveResult {
        saveMessage = message
        return .stayOpen(message: message)
    }

    static func draft(for record: AIProviderRecord) -> AIProviderDraft {
        AIProviderDraft(
            name: record.name,
            kind: record.kind,
            baseURL: record.baseURL,
            defaultModel: record.defaultModel,
            maxOutputTokensText: record.maxOutputTokens.map(String.init) ?? "",
            isEnabled: record.isEnabled,
            replacementCredential: nil
        )
    }

    static func newProviderDraft() -> AIProviderDraft {
        AIProviderDraft(name: "", kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL, defaultModel: "")
    }

    // MARK: - Connection test (unchanged by the redesign, plus the isClosed guard)

    func testConnection() async {
        guard !isClosed else { return }
        if case .testing = connectionTestState { return }
        if case .awaitingConsent = connectionTestState { return }
        guard let provider = probeProvider(),
              let endpoint = endpoint(for: provider),
              let destination = APIChatDestinationPolicy.classify(kind: provider.kind, endpoint: endpoint)
        else {
            connectionTestState = .failed(.validation(validationError() ?? .invalidURL))
            return
        }

        let generation = beginProbe()
        switch destination {
        case .officialOpenAI, .officialAnthropic:
            switch resolvedCredential(for: provider.kind) {
            case .success(let credential):
                await probe(provider: provider, credential: credential, authentication: credential == nil ? .anonymous : .authenticated, generation: generation)
            case .failure(let error):
                connectionTestState = .failed(.credential(error))
            }
        case .custom(let origin, _):
            let result = await modelLister.listModels(provider: provider, credential: nil)
            guard probeGeneration == generation else { return }
            switch result {
            case .success(let models): publish(models: models, authentication: .anonymous)
            case .failure(.credentialRejected):
                if hasCredentialCandidate() {
                    connectionTestState = .awaitingConsent(APIChatDestinationConsent(
                        id: UUID(), origin: origin, payloadClass: .modelDiscoveryCredential
                    ))
                    pendingConsentKind = provider.kind
                    pendingConsentBaseURL = draft.baseURL
                } else {
                    connectionTestState = .reachableAuthenticationRequired(origin)
                }
            case .failure(let failure): connectionTestState = .failed(.request(failure))
            }
        }
    }

    func confirmConnectionTestConsent(id: UUID) async {
        guard !isClosed else { return }
        guard case .awaitingConsent(let consent) = connectionTestState, consent.id == id,
              let provider = probeProvider(),
              let endpoint = endpoint(for: provider),
              let destination = APIChatDestinationPolicy.classify(kind: provider.kind, endpoint: endpoint),
              case .custom(let origin, _) = destination,
              origin == consent.origin,
              provider.kind == pendingConsentKind,
              draft.baseURL == pendingConsentBaseURL
        else { return }
        let generation = beginProbe()
        switch resolvedCredential(for: provider.kind) {
        case .success(let credential):
            if credential == nil {
                connectionTestState = .reachableAuthenticationRequired(origin)
            } else {
                await probe(provider: provider, credential: credential, authentication: .authenticated, generation: generation)
            }
        case .failure(let error):
            connectionTestState = .failed(.credential(error))
        }
    }

    func declineConnectionTestConsent(id: UUID) {
        if case .awaitingConsent(let consent) = connectionTestState, consent.id == id {
            pendingConsentKind = nil
            pendingConsentBaseURL = nil
            connectionTestState = .idle
        }
    }

    func updateBaseURL(_ value: String) {
        invalidateProbe()
        draft.baseURL = value
    }

    func updateKind(_ value: AIProviderKind) {
        invalidateProbe()
        draft.kind = value
    }

    private func beginProbe() -> Int {
        probeGeneration += 1
        pendingConsentKind = nil
        pendingConsentBaseURL = nil
        connectionTestState = .testing
        return probeGeneration
    }

    private func invalidateProbe() {
        probeGeneration += 1
        pendingConsentKind = nil
        pendingConsentBaseURL = nil
        connectionTestState = .idle
        discoveredModels = []
    }

    private func probe(
        provider: AIProviderRecord,
        credential: String?,
        authentication: AIProviderProbeAuthentication,
        generation: Int
    ) async {
        let result = await modelLister.listModels(provider: provider, credential: credential)
        guard probeGeneration == generation else { return }
        switch result {
        case .success(let models): publish(models: models, authentication: authentication)
        case .failure(let failure): connectionTestState = .failed(.request(failure))
        }
    }

    private func publish(models: [AIModelDescriptor], authentication: AIProviderProbeAuthentication) {
        discoveredModels = models
        connectionTestState = .succeeded(modelCount: models.count, authentication: authentication)
    }

    private func probeProvider() -> AIProviderRecord? {
        guard validationError() == nil,
              case .success(let endpoint) = AIProviderEndpoint.parse(kind: draft.kind, baseURL: draft.baseURL)
        else { return nil }
        return AIProviderRecord(
            id: existingProviderID ?? UUID(),
            name: draft.name,
            kind: draft.kind,
            baseURL: endpoint.baseURL.absoluteString,
            defaultModel: draft.defaultModel,
            maxOutputTokens: Int(draft.maxOutputTokensText),
            isEnabled: draft.isEnabled
        )
    }

    private func endpoint(for provider: AIProviderRecord) -> AIProviderEndpoint? {
        guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: provider.kind, baseURL: provider.baseURL) else { return nil }
        return endpoint
    }

    private func hasCredentialCandidate() -> Bool {
        if let credential = draft.replacementCredential, !credential.isEmpty { return true }
        return existingProviderID != nil
    }

    private func resolvedCredential(for kind: AIProviderKind) -> Result<String?, SecureValueError> {
        if let credential = draft.replacementCredential, !credential.isEmpty { return .success(credential) }
        guard let existingProviderID else { return .success(nil) }
        switch registry.credential(for: existingProviderID) {
        case .success(let value): return .success(value)
        case .failure(.notFound) where !kind.requiresCredential: return .success(nil)
        case .failure(let error): return .failure(error)
        }
    }

    private func validationError() -> AIProviderValidationError? {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .invalidName }
        guard name.utf8.count <= APIChatLimits.providerNameBytes else { return .nameTooLarge }
        guard draft.baseURL.utf8.count <= APIChatLimits.baseURLBytes else { return .baseURLTooLarge }
        let model = draft.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.utf8.count <= APIChatLimits.modelIdentifierBytes else { return .modelTooLarge }
        guard case .unsupported = draft.kind else {
            guard case .success = AIProviderEndpoint.parse(kind: draft.kind, baseURL: draft.baseURL) else { return .invalidURL }
            if case .failure(let error) = APIChatLimits.parseMaximumOutputTokens(draft.maxOutputTokensText, required: draft.kind.requiresCredential) {
                return error
            }
            return nil
        }
        return .unsupportedKind
    }
}

/// The human-readable refusal text for each validation error (AI Provider
/// Settings Redesign plan, section 4.6). Shared by the editor's `save()` and
/// the list model's row-switch/delete refusal paths so both report the same
/// wording for the same underlying error.
private extension AIProviderValidationError {
    var providerSettingsMessage: String {
        switch self {
        case .invalidName: return "Enter a provider name."
        case .nameTooLarge: return "The name must be at most 120 bytes."
        case .baseURLTooLarge: return "The base URL must be at most 2048 bytes."
        case .invalidURL: return "Enter a valid http or https base URL."
        case .modelTooLarge: return "Enter a default model of at most 256 bytes."
        case .invalidMaxOutputTokens: return "Maximum output tokens must be a whole number from 1 to 1000000. Anthropic requires a value."
        case .providerLimitReached: return "KlassTerm supports at most 64 providers."
        case .unsupportedKind: return "This provider was created by a newer version of KlassTerm and cannot be edited here."
        }
    }
}

/// The tag a provider row's configuration exactly matches, or nil for a kind
/// this build cannot resolve to a wire protocol (AI Provider Settings
/// Redesign plan, section 4.3). A tag names a preset only when the stored
/// (kind, base URL) would send requests to exactly that preset's endpoint -
/// never a substring or host-only heuristic (SP8).
nonisolated enum AIProviderPresetTag: String, Equatable, Sendable, CaseIterable {
    case openAI = "OpenAI"
    case lmStudio = "LM Studio"
    case anthropic = "Anthropic"
    case custom = "Custom"

    /// The LM Studio preset's origin and normalized path, derived by
    /// parsing `AIProviderPreset.lmStudioBaseURL` through the same
    /// `AIProviderEndpoint.parse`/`APIChatDestinationPolicy.classify` path a
    /// stored provider's base URL goes through (Amendment 1, A1-P6) - never
    /// a second, hand-written literal that could drift from the preset.
    /// `nil` only if that constant itself stopped parsing, which would also
    /// fail `AIProviderRowSummaryTests`' LM Studio rows.
    private static let lmStudioReference: (origin: APIChatOrigin, path: [String])? = {
        guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: .openAICompatible, baseURL: AIProviderPreset.lmStudioBaseURL),
              let destination = APIChatDestinationPolicy.classify(kind: .openAICompatible, endpoint: endpoint),
              case .custom(let origin, _) = destination,
              let components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
        else { return nil }
        let path = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return (origin, path)
    }()

    static func match(kind: AIProviderKind, baseURL: String) -> AIProviderPresetTag? {
        switch kind {
        case .unsupported:
            return nil
        case .anthropic:
            guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: kind, baseURL: baseURL),
                  let destination = APIChatDestinationPolicy.classify(kind: kind, endpoint: endpoint),
                  case .officialAnthropic = destination
            else { return .custom }
            return .anthropic
        case .openAICompatible:
            guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: kind, baseURL: baseURL),
                  let destination = APIChatDestinationPolicy.classify(kind: kind, endpoint: endpoint)
            else { return .custom }
            switch destination {
            case .officialOpenAI:
                return .openAI
            case .custom(let origin, _):
                guard let reference = lmStudioReference,
                      let components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
                else { return .custom }
                let path = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                return (origin == reference.origin && path == reference.path) ? .lmStudio : .custom
            case .officialAnthropic:
                return .custom
            }
        }
    }
}

/// The Provider type menu's options (Q1): each preset plus a Custom option
/// per wire protocol, so a Custom base URL can never be mistaken for one
/// this build recognizes.
nonisolated enum AIProviderTypeChoice: Hashable, Sendable, CaseIterable {
    case openAI, lmStudio, anthropic, customOpenAICompatible, customAnthropic

    var label: String {
        switch self {
        case .openAI: return "OpenAI"
        case .lmStudio: return "LM Studio"
        case .anthropic: return "Anthropic"
        case .customOpenAICompatible: return "Custom OpenAI-compatible"
        case .customAnthropic: return "Custom Anthropic-compatible"
        }
    }
}

/// One list row's rendered fields (AI Provider Settings Redesign plan,
/// section 4.3), computed once per body and passed down rather than
/// re-derived inside a `ForEach` row.
nonisolated struct AIProviderRowSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let tags: [String]
    let detail: String
    let isEnabled: Bool
    let canToggleEnabled: Bool
    let canEdit: Bool
    let canDelete: Bool
    /// The standing conversation approval line, or `nil` when the provider
    /// has none (or approvals could not be read).
    var conversationApprovalText: String? = nil
    /// Whether the row's Revoke button is enabled.
    var canRevokeConversationApproval: Bool = false

    static func make(record: AIProviderRecord, isReadOnly: Bool, conversationApproval: AIProviderConversationApproval? = nil) -> AIProviderRowSummary {
        let kindTag: String
        switch record.kind {
        case .openAICompatible: kindTag = "OpenAI-compatible"
        case .anthropic: kindTag = "Anthropic"
        case .unsupported: kindTag = "Unsupported"
        }
        var tags = [kindTag]
        if let preset = AIProviderPresetTag.match(kind: record.kind, baseURL: record.baseURL), preset.rawValue != kindTag {
            tags.append(preset.rawValue)
        }

        var detailParts = [record.baseURL, "Default model: \(record.defaultModel)"]
        if let maxOutputTokens = record.maxOutputTokens {
            detailParts.append("Max output tokens: \(maxOutputTokens)")
        }

        let isSupported: Bool
        if case .unsupported = record.kind { isSupported = false } else { isSupported = true }

        return AIProviderRowSummary(
            id: record.id,
            name: record.name,
            tags: tags,
            detail: detailParts.joined(separator: " \u{00B7} "),
            isEnabled: record.isEnabled,
            canToggleEnabled: !isReadOnly && isSupported,
            canEdit: !isReadOnly && isSupported,
            canDelete: !isReadOnly,
            conversationApprovalText: conversationApproval.map {
                "Conversations allowed without asking: \($0.origin.displayName)"
            },
            canRevokeConversationApproval: conversationApproval != nil && !isReadOnly
        )
    }
}

nonisolated enum AIProviderEditorSaveResult: Equatable, Sendable {
    case saved(AIProviderRecord)
    case stayOpen(message: String)
    case ignored
}

/// Owns the AI Providers list's presented editor, pending deletion, and last
/// action message (AI Provider Settings Redesign plan, section 4.4). Every
/// mutation goes through the registry; this model adds no persisted state of
/// its own (PS39: none of it survives a relaunch).
@MainActor
@Observable
final class AIProviderSettingsModel {
    let registry: AIProviderRegistry
    private(set) var editor: AIProviderEditorModel?
    private(set) var pendingDeletionID: UUID?
    private(set) var message: String?

    @ObservationIgnored private let modelLister: any AIProviderModelListing

    init(registry: AIProviderRegistry, modelLister: any AIProviderModelListing) {
        self.registry = registry
        self.modelLister = modelLister
    }

    convenience init(registry: AIProviderRegistry) {
        self.init(registry: registry, modelLister: APIChatClient(transport: BoundedURLSessionChatTransport()))
    }

    var rows: [AIProviderRowSummary] {
        registry.providers.map {
            AIProviderRowSummary.make(
                record: $0,
                isReadOnly: registry.isReadOnly,
                conversationApproval: registry.conversationApproval(for: $0.id)
            )
        }
    }

    var statusMessages: [String] {
        var lines: [String] = []
        if let loadFailure = registry.loadFailure { lines.append(loadFailure) }
        if registry.isReadOnly { lines.append("Provider settings are read-only.") }
        if let approvalFailure = registry.conversationApprovalLoadFailure { lines.append(approvalFailure) }
        return lines
    }

    var canAddProvider: Bool {
        !registry.isReadOnly && registry.providers.count < APIChatLimits.providers
    }

    var addProviderDisabledReason: String? {
        if registry.isReadOnly { return "Provider settings are read-only." }
        if registry.providers.count >= APIChatLimits.providers { return "KlassTerm supports at most 64 providers." }
        return nil
    }

    var pendingDeletionName: String? {
        guard let pendingDeletionID else { return nil }
        return registry.providers.first(where: { $0.id == pendingDeletionID })?.name
    }

    /// Presents a fresh Add editor, closing any editor already presented
    /// (PS32: at most one editor ever exists).
    func presentAdd() {
        editor?.close()
        editor = AIProviderEditorModel(
            existingProviderID: nil,
            draft: AIProviderEditorModel.newProviderDraft(),
            registry: registry,
            modelLister: modelLister
        )
    }

    /// Presents an Edit editor for `id`, closing any editor already
    /// presented first. Refuses (no editor, a message) when the id is gone
    /// or names a kind this build cannot edit (PS31).
    func presentEdit(id: UUID) {
        editor?.close()
        editor = nil
        guard let record = registry.providers.first(where: { $0.id == id }) else {
            message = "This provider no longer exists."
            return
        }
        guard case .unsupported = record.kind else {
            editor = AIProviderEditorModel(
                existingProviderID: id,
                draft: AIProviderEditorModel.draft(for: record),
                registry: registry,
                modelLister: modelLister,
                baseline: record
            )
            return
        }
        message = record.kind.providerSettingsUnsupportedMessage
    }

    /// Acts only if `presentationID` names the currently presented editor
    /// (PS36: a late call for an old presentation leaves a newer sheet
    /// alone).
    func dismissEditor(ifCurrentIs presentationID: UUID) {
        guard let editor, editor.presentationID == presentationID else { return }
        editor.close()
        self.editor = nil
    }

    func saveEditor(ifCurrentIs presentationID: UUID) {
        guard let editor, editor.presentationID == presentationID else { return }
        if case .saved(let record) = editor.save() {
            self.editor = nil
            message = "Saved \(record.name)."
        }
    }

    /// Routes the row switch through `registry.setEnabled(id:_:)` only
    /// (SP4) - never a full `registry.update`, which would also rewrite
    /// every other field.
    func setEnabled(id: UUID, _ enabled: Bool) {
        switch registry.setEnabled(id: id, enabled) {
        case .saved:
            // Amendment 1, A1-P4: a success clears an earlier failure's
            // message, so the line does not keep reporting a problem the
            // next successful toggle already resolved.
            message = nil
        case .savedWithoutCredential(let record, _):
            message = "Saved \(record.name)."
        case .refused(let error):
            message = "Could not save: \(error.providerSettingsMessage)"
        case .saveFailed(let reason):
            message = "Could not save: \(reason)."
        }
    }

    /// Arms the delete confirmation (SP7: nothing is deleted without an
    /// explicit `confirmDelete()`). Refuses silently when read-only or the
    /// id is already gone.
    func requestDelete(id: UUID) {
        guard !registry.isReadOnly, registry.providers.contains(where: { $0.id == id }) else { return }
        pendingDeletionID = id
    }

    func confirmDelete() {
        guard let id = pendingDeletionID else { return }
        pendingDeletionID = nil
        // Close an editor presenting the doomed provider first, so its Save
        // cannot recreate the row or write a credential to a deleted
        // account (PS15).
        if editor?.existingProviderID == id {
            editor?.close()
            editor = nil
        }
        switch registry.remove(id: id) {
        case .saved(let record), .savedWithoutCredential(let record, _):
            message = "Deleted \(record.name)."
        case .refused(let error):
            message = "Could not delete: \(error.providerSettingsMessage)"
        case .saveFailed(let reason):
            message = "Could not delete: \(reason)."
        }
    }

    func cancelDelete() {
        pendingDeletionID = nil
    }

    /// Revokes the provider's conversation approval; the next send asks again.
    func revokeConversationApproval(id: UUID) {
        message = registry.revokeConversationApproval(providerID: id)
            ? nil
            : "Could not revoke the conversation approval."
    }

    /// Re-reads the approvals, so a failed earlier read can recover when
    /// Settings reopens.
    func reloadConversationApprovals() {
        registry.reloadConversationApprovals()
    }
}

private extension AIProviderKind {
    var providerSettingsUnsupportedMessage: String {
        AIProviderValidationError.unsupportedKind.providerSettingsMessage
    }
}

// MARK: - Views

struct AIProviderSettingsView: View {
    let registry: AIProviderRegistry

    @State private var settings: AIProviderSettingsModel

    init(registry: AIProviderRegistry) {
        self.registry = registry
        _settings = State(initialValue: AIProviderSettingsModel(registry: registry))
    }

    var body: some View {
        // Amendment 1, A1-P3 (finding 7a): computed once per body, not once
        // for the empty check and again inside the List/ForEach branch.
        let rows = settings.rows
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("AI Providers").font(.title2).bold()
                Spacer()
                addProviderButton
            }

            ForEach(settings.statusMessages, id: \.self) { line in
                Text(line).font(.caption).foregroundStyle(.red)
            }
            if let message = settings.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Text("No AI providers yet.").foregroundStyle(.secondary)
                    addProviderButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(rows) { row in
                        AIProviderRowView(row: row, settings: settings)
                    }
                }
                .confirmationDialog(
                    "Delete \"\(settings.pendingDeletionName ?? "")\"?",
                    isPresented: Binding(
                        get: { settings.pendingDeletionID != nil },
                        set: { isPresented in if !isPresented { settings.cancelDelete() } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button("Delete", role: .destructive) { settings.confirmDelete() }
                    Button("Cancel", role: .cancel) { settings.cancelDelete() }
                } message: {
                    Text("Its API key is removed from the Keychain. Chat panes that use it keep their history but cannot send until another provider is chosen.")
                }
            }
        }
        .padding()
        .onAppear { settings.reloadConversationApprovals() }
        .sheet(item: Binding(
            get: { settings.editor },
            // Deliberately unscoped (Amendment 1, finding 2 - rejected the
            // no-op change, kept the behaviour, added this comment). A
            // binding closure is rebuilt on every body pass, so there is no
            // id to capture at `get` time that would still be the right one
            // when SwiftUI later calls `set` with `nil`; the `set` below
            // reads whichever editor is current at that moment and scopes
            // the dismissal to it, the same shape as
            // `WorktreeTeardownConfirmation`'s
            // `set: { if $0 == nil { workspace.dismissTeardownPrompt() } }`.
            // This fails safe: at worst it closes an editor it should not
            // have, and `close()` discards the draft and writes nothing
            // (SP2, SP9). Reaching that worst case also needs a presentation
            // switch with no interactive frame in between, which only a
            // programmatic caller can produce - the real UI sits behind a
            // window-modal sheet (manual row M3).
            set: { newValue in
                guard newValue == nil, let presentationID = settings.editor?.presentationID else { return }
                settings.dismissEditor(ifCurrentIs: presentationID)
            }
        )) { editor in
            AIProviderEditorSheet(settings: settings, model: editor)
        }
    }

    // MARK: - Amendment 1, A1-P3: `.help` only on a disabled control -
    // `.help("")` installs an empty tooltip rather than none at all (no
    // `Text?`/optional overload on this SDK), matching
    // `ProjectsWindowView.addFolderButton`'s pattern.

    @ViewBuilder
    private var addProviderButton: some View {
        let button = Button("Add Provider") { settings.presentAdd() }
            .disabled(!settings.canAddProvider)
        if let reason = settings.addProviderDisabledReason {
            button.help(reason)
        } else {
            button
        }
    }
}

private struct AIProviderRowView: View {
    let row: AIProviderRowSummary
    let settings: AIProviderSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.name).font(.headline)
                ForEach(row.tags, id: \.self) { tag in
                    Text(tag)
                        .font(.caption2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                }
                Spacer()
                enabledToggle
                actionsMenu
            }
            Text(row.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let approvalText = row.conversationApprovalText {
                HStack {
                    Text(approvalText).font(.caption).foregroundStyle(.secondary)
                    Button("Revoke") { settings.revokeConversationApproval(id: row.id) }
                        .disabled(!row.canRevokeConversationApproval)
                        .accessibilityLabel("Revoke conversation approval for \(row.name)")
                }
            }
        }
    }

    // MARK: - Amendment 1, A1-P3: `.help` only on a disabled control.

    @ViewBuilder
    private var enabledToggle: some View {
        let toggle = Toggle("Enabled", isOn: Binding(
            get: { row.isEnabled },
            set: { settings.setEnabled(id: row.id, $0) }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
        .disabled(!row.canToggleEnabled)
        .accessibilityLabel("Enabled, \(row.name)")
        if let reason = disabledMutationReason(canAct: row.canToggleEnabled) {
            toggle.help(reason)
        } else {
            toggle
        }
    }

    @ViewBuilder
    private var actionsMenu: some View {
        Menu {
            editButton
            Divider()
            deleteButton
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 24)
        .accessibilityLabel("Provider actions for \(row.name)")
    }

    @ViewBuilder
    private var editButton: some View {
        let button = Button("Edit…") { settings.presentEdit(id: row.id) }
            .disabled(!row.canEdit)
        if let reason = disabledMutationReason(canAct: row.canEdit) {
            button.help(reason)
        } else {
            button
        }
    }

    @ViewBuilder
    private var deleteButton: some View {
        let button = Button("Delete…", role: .destructive) { settings.requestDelete(id: row.id) }
            .disabled(!row.canDelete)
        if !row.canDelete {
            button.help("Provider settings are read-only.")
        } else {
            button
        }
    }

    /// The reason a control gated by `canToggleEnabled`/`canEdit` is
    /// disabled: read-only when the whole registry refuses writes,
    /// otherwise this provider's kind is one this build cannot edit.
    /// `AIProviderRowSummary` carries no separate flag for that (it does
    /// not change here, A1-P3) - both flags are `!isReadOnly && isSupported`,
    /// so `false` while the registry is writable can only mean the kind.
    private func disabledMutationReason(canAct: Bool) -> String? {
        guard !canAct else { return nil }
        if settings.registry.isReadOnly { return "Provider settings are read-only." }
        return "This provider was created by a newer version of KlassTerm and cannot be edited here."
    }
}

/// The Add/Edit modal (AI Provider Settings Redesign plan, section 4.1),
/// presented per presentation with `.sheet(item:)`. `settings` only receives
/// the two calls that can end this presentation (Cancel, Save); every other
/// field reads and writes `model` directly.
struct AIProviderEditorSheet: View {
    let settings: AIProviderSettingsModel
    let model: AIProviderEditorModel

    var body: some View {
        VStack(spacing: 0) {
            Text(model.title).font(.title2).bold().padding()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    labeledField("Name", caption: "Shown in the chat pane's provider picker.") {
                        TextField("", text: Binding(get: { model.draft.name }, set: { model.draft.name = $0 }))
                            .accessibilityLabel("Name")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Provider type").font(.headline)
                        Picker("", selection: Binding(get: { model.typeChoice }, set: { model.applyTypeChoice($0) })) {
                            ForEach(AIProviderTypeChoice.allCases, id: \.self) { choice in
                                Text(choice.label).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .accessibilityLabel("Provider type")
                    }

                    labeledField("Base URL", caption: "For OpenAI-compatible servers, /v1 is added when missing.") {
                        TextField("", text: Binding(get: { model.draft.baseURL }, set: { model.updateBaseURL($0) }))
                            .accessibilityLabel("Base URL")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Default model").font(.headline)
                        TextField("", text: Binding(get: { model.draft.defaultModel }, set: { model.draft.defaultModel = $0 }))
                            .accessibilityLabel("Default model")
                        if !model.discoveredModels.isEmpty {
                            Picker("Discovered models", selection: Binding(get: { model.draft.defaultModel }, set: { model.draft.defaultModel = $0 })) {
                                ForEach(model.modelOptions, id: \.self) { option in
                                    Text(option).tag(option)
                                }
                            }
                            .accessibilityLabel("Discovered models")
                        }
                        Text("Test Connection lists the models this server offers.").font(.caption).foregroundStyle(.secondary)
                    }

                    labeledField(
                        "API key",
                        caption: model.existingProviderID == nil
                            ? "Optional for OpenAI-compatible servers that need no key. Required for Anthropic."
                            : "Leave blank to keep the currently stored key."
                    ) {
                        SecureField("", text: Binding(get: { model.draft.replacementCredential ?? "" }, set: { model.setReplacementCredential($0) }))
                            .accessibilityLabel("API key")
                    }

                    labeledField("Maximum output tokens", caption: "Required for Anthropic. Optional for OpenAI-compatible; leave blank to let the server decide.") {
                        TextField("", text: Binding(get: { model.draft.maxOutputTokensText }, set: { model.draft.maxOutputTokensText = $0 }))
                            .accessibilityLabel("Maximum output tokens")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Enabled", isOn: Binding(get: { model.draft.isEnabled }, set: { model.draft.isEnabled = $0 }))
                        Text("Disabled providers cannot be used by chat panes.").font(.caption).foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Button("Test Connection") { model.track(Task { await model.testConnection() }) }
                                .disabled(isTesting)
                            if isTesting { ProgressView().controlSize(.small) }
                        }
                        connectionStatus.font(.caption).foregroundStyle(.secondary)
                        if case .awaitingConsent(let consent) = model.connectionTestState {
                            VStack(alignment: .leading, spacing: 8) {
                                if consent.payloadClass == .modelDiscoveryCredential {
                                    Text("Send this API credential to \(consent.origin.displayName) to discover models?")
                                }
                                HStack {
                                    Button("Allow model discovery") {
                                        model.track(Task { await model.confirmConnectionTestConsent(id: consent.id) })
                                    }
                                    Button("Decline", role: .cancel) {
                                        model.declineConnectionTestConsent(id: consent.id)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            }

            Divider()
            VStack(spacing: 8) {
                if let saveMessage = model.saveMessage {
                    Text(saveMessage).font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { settings.dismissEditor(ifCurrentIs: model.presentationID) }
                        .keyboardShortcut(.cancelAction)
                    saveButton
                }
            }
            .padding()
        }
        .frame(minWidth: 480, minHeight: 520)
    }

    // `.help` only while disabled, the same pattern as
    // `AIProviderSettingsView.addProviderButton`: `.help("")` would install
    // an empty tooltip on a writable Save.
    @ViewBuilder
    private var saveButton: some View {
        let button = Button(model.saveButtonTitle) { settings.saveEditor(ifCurrentIs: model.presentationID) }
            .keyboardShortcut(.defaultAction)
            .disabled(settings.registry.isReadOnly)
        if settings.registry.isReadOnly {
            button.help("Provider settings are read-only.")
        } else {
            button
        }
    }

    @ViewBuilder
    private func labeledField<Field: View>(_ label: String, caption: String, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.headline)
            field()
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var isTesting: Bool {
        if case .testing = model.connectionTestState { return true }
        return false
    }

    @ViewBuilder private var connectionStatus: some View {
        switch model.connectionTestState {
        case .idle: EmptyView()
        case .testing: Text("Testing connection…")
        case .awaitingConsent: Text("Confirmation is required before a credential can be sent.")
        case .reachableAuthenticationRequired(let origin): Text("\(origin.displayName) requires a configured credential.")
        case .succeeded(let count, let authentication): Text("Found \(count) models (\(authentication == .authenticated ? "authenticated" : "anonymous")).")
        case .failed(let failure): Text("Connection test failed: \(String(describing: failure))")
        }
    }
}
