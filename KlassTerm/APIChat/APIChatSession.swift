import Foundation
import Observation

nonisolated enum APIChatUnsavedResponseReason: Equatable, Sendable {
    case persistenceFailure
    case historyLimit
}

nonisolated struct APIChatSelectionUpdate: Equatable, Sendable {
    let providerID: UUID?
    let model: String
    let systemPrompt: String?
}

nonisolated enum APIChatSelectionUpdateResult: Equatable, Sendable {
    case saved
    case confirmationRequired(id: UUID)
    case refused
}

nonisolated enum APIChatSessionState: Equatable, Sendable {
    case ready
    case preparing(UUID)
    case sending(UUID)
    case failed(UUID, APIChatFailureCode)
    case interrupted(UUID)
    case unsavedResponse(UUID, String, APIChatUnsavedResponseReason = .persistenceFailure)
    case unavailable(String)
    case closed
}

@MainActor
@Observable
final class APIChatSession: Identifiable {
    /// The approval a send or retry runs under without a prompt, rechecked
    /// after preparation.
    private struct StandingApproval {
        let providerID: UUID
        let kind: AIProviderKind
        let origin: APIChatOrigin
    }

    private enum PendingDestinationAction {
        case send(text: String, providerID: UUID, kind: AIProviderKind, origin: APIChatOrigin)
        case retry(turnID: UUID, providerID: UUID, kind: AIProviderKind, origin: APIChatOrigin)

        var providerID: UUID {
            switch self {
            case .send(_, let providerID, _, _), .retry(_, let providerID, _, _): providerID
            }
        }

        var kind: AIProviderKind {
            switch self {
            case .send(_, _, let kind, _), .retry(_, _, let kind, _): kind
            }
        }

        var origin: APIChatOrigin {
            switch self {
            case .send(_, _, _, let origin), .retry(_, _, _, let origin): origin
            }
        }
    }

    let id: PaneID
    private(set) var pane: PaneRecord
    private(set) var record: APIChatPaneRecord
    private(set) var turns: [APIChatTurnRecord]
    private(set) var state: APIChatSessionState = .ready
    private(set) var pendingDestinationConsent: APIChatDestinationConsent?
    private(set) var pendingSystemPromptChangeID: UUID?
    private(set) var hasUnseenReply = false
    var composer = APIChatComposerState()
    /// Set when an "Always Allow" send started but its approval could not be
    /// saved. A send or retry that starts, or a change of provider, clears it.
    private(set) var destinationApprovalNotice: String?

    @ObservationIgnored private let providers: AIProviderRegistry
    @ObservationIgnored private let store: any APIChatStore
    @ObservationIgnored private let client: APIChatClient
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pendingDestinationAction: PendingDestinationAction?
    @ObservationIgnored private var pendingSelectionUpdate: APIChatSelectionUpdate?
    @ObservationIgnored private var presentedViewIDs: Set<UUID> = []

    init(
        pane: PaneRecord,
        record: APIChatPaneRecord,
        turns: [APIChatTurnRecord],
        providers: AIProviderRegistry,
        store: any APIChatStore,
        client: APIChatClient
    ) {
        self.id = pane.id
        self.pane = pane
        self.record = record
        self.turns = turns
        self.providers = providers
        self.store = store
        self.client = client
        self.pendingDestinationConsent = nil
        if let latest = turns.last {
            switch latest.state {
            case .failed: self.state = .failed(latest.id, latest.failureCode ?? .remoteFailure)
            case .interrupted: self.state = .interrupted(latest.id)
            case .pending: self.state = .unavailable("Conversation recovery is incomplete.")
            case .unsupported: self.state = .unavailable("Conversation history contains an unsupported state.")
            case .complete: break
            }
        }
    }

    @discardableResult
    func requestSend(text: String) async -> APIChatActionResult {
        guard textIsSendable(text), newSendIsPermitted, !store.isReadOnly,
              pendingDestinationConsent == nil, pendingSystemPromptChangeID == nil,
              let configuration = destinationConfiguration()
        else { return .refused }
        switch configuration.destination {
        case .officialOpenAI, .officialAnthropic:
            return await send(text: text, authorizedDestination: configuration.destination) ? .started : .refused
        case .custom(let origin, _):
            let provider = configuration.provider
            if providers.hasConversationApproval(providerID: provider.id, kind: provider.kind, origin: origin) {
                let standing = StandingApproval(providerID: provider.id, kind: provider.kind, origin: origin)
                return await send(text: text, authorizedDestination: configuration.destination, standing: standing) ? .started : .refused
            }
            return offerConsent(
                .send(text: text, providerID: configuration.provider.id, kind: configuration.provider.kind, origin: origin)
            )
        }
    }

    @discardableResult
    func requestRetry(turnID: UUID) async -> APIChatActionResult {
        guard retryIsPermitted(turnID: turnID), !store.isReadOnly,
              pendingDestinationConsent == nil, pendingSystemPromptChangeID == nil,
              let configuration = destinationConfiguration()
        else { return .refused }
        switch configuration.destination {
        case .officialOpenAI, .officialAnthropic:
            return await retry(turnID: turnID, authorizedDestination: configuration.destination) ? .started : .refused
        case .custom(let origin, _):
            let provider = configuration.provider
            if providers.hasConversationApproval(providerID: provider.id, kind: provider.kind, origin: origin) {
                let standing = StandingApproval(providerID: provider.id, kind: provider.kind, origin: origin)
                return await retry(turnID: turnID, authorizedDestination: configuration.destination, standing: standing) ? .started : .refused
            }
            return offerConsent(
                .retry(turnID: turnID, providerID: configuration.provider.id, kind: configuration.provider.kind, origin: origin)
            )
        }
    }

    /// With `rememberForProvider`, the approval is written only after the send
    /// or retry has started, at the live origin; a refusal writes nothing. A
    /// failed write leaves the send in place and sets
    /// `destinationApprovalNotice`.
    @discardableResult
    func confirmDestinationConsent(id: UUID, rememberForProvider: Bool = false) async -> APIChatActionResult {
        guard let consent = pendingDestinationConsent, consent.id == id,
              consent.payloadClass == .conversationHistoryAndConfiguredCredential,
              let action = pendingDestinationAction
        else { return .refused }
        setPendingDestinationConsent(nil)
        pendingDestinationAction = nil
        guard let configuration = destinationConfiguration(),
              configuration.provider.id == action.providerID,
              configuration.provider.kind == action.kind,
              case .custom(let origin, _) = configuration.destination,
              origin == action.origin,
              origin == consent.origin
        else { return .refused }
        let started: Bool
        switch action {
        case .send(let text, _, _, _): started = await send(text: text, authorizedDestination: configuration.destination)
        case .retry(let turnID, _, _, _): started = await retry(turnID: turnID, authorizedDestination: configuration.destination)
        }
        guard started else { return .refused }
        if rememberForProvider,
           !providers.approveConversationDestination(providerID: action.providerID, kind: action.kind, origin: origin) {
            destinationApprovalNotice = "Sent. KlassTerm could not save Always Allow for this provider, so it will ask again next time."
        }
        return .started
    }

    /// True when the pending consent is for resending a failed turn rather
    /// than sending the composer draft, so the prompt can say what is sent.
    var pendingConsentIsForRetry: Bool {
        if case .retry? = pendingDestinationAction { return true }
        return false
    }

    /// Whether "Always Allow for This Provider" can be offered.
    var canRememberDestinationApproval: Bool {
        providers.canStoreConversationApprovals && !store.isReadOnly
    }

    /// Sends the composer draft. Returns `nil` when the draft is blank, and
    /// `.refused` without a request when it is over the message limit.
    func submitComposer() async -> APIChatActionResult? {
        let captured = composer.text
        guard APIChatComposerState.isSubmittable(captured) else { return nil }
        guard !APIChatComposerState.exceedsMessageLimit(captured) else { return .refused }
        let result = await requestSend(text: captured)
        composer.applySendRequest(capturedText: captured, result: result)
        return result
    }

    /// Confirms the pending consent, tracking the confirmation in the
    /// composer. Returns `nil` when a confirmation is already in flight.
    func confirmComposerConsent(id: UUID, rememberForProvider: Bool) async -> APIChatActionResult? {
        guard composer.beginConsentConfirmation(id: id) == .begin else { return nil }
        let result = await confirmDestinationConsent(id: id, rememberForProvider: rememberForProvider)
        composer.applyConsentConfirmation(id: id, result: result)
        return result
    }

    func declineComposerConsent(id: UUID) {
        declineDestinationConsent(id: id)
        composer.applyConsentDecline(id: id)
    }

    @discardableResult
    func retryFromComposer(turnID: UUID) async -> APIChatActionResult {
        let result = await requestRetry(turnID: turnID)
        composer.applyRetryRequest(result: result)
        return result
    }

    /// Drops a pending consent without sending, keeping the draft. The
    /// workspace calls this when it closes the chat's workstream.
    func withdrawPendingDestinationConsent() {
        setPendingDestinationConsent(nil)
        pendingDestinationAction = nil
    }

    func declineDestinationConsent(id: UUID) {
        if pendingDestinationConsent?.id == id {
            setPendingDestinationConsent(nil)
            pendingDestinationAction = nil
        }
    }

    private func send(text: String, authorizedDestination: APIChatDestinationClass, standing: StandingApproval? = nil) async -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              newSendIsPermitted,
              !store.isReadOnly,
              text.utf8.count <= APIChatLimits.userMessageBytes,
              let snapshot = sendSnapshot(),
              let history = try? store.currentHistoryBytes(paneID: id),
              case .accepted = CheckedByteBudget.adding(current: history, increment: text.utf8.count, limit: APIChatLimits.historyBytes - 1)
        else { return false }

        let priorState = state
        let preparationID = UUID()
        state = .preparing(preparationID)
        generation += 1
        let currentGeneration = generation
        let prepared = await client.prepare(snapshot: snapshot, completedTurns: turns.filter { $0.state == .complete }, pendingUserText: text)
        guard !Task.isCancelled, generation == currentGeneration,
              state == .preparing(preparationID) else { return false }
        guard let live = destinationConfiguration(), live.provider.id == snapshot.providerID,
              live.provider.kind == snapshot.kind, live.destination == authorizedDestination else {
            state = priorState
            return false
        }
        if let standing, !providers.hasConversationApproval(
            providerID: standing.providerID, kind: standing.kind, origin: standing.origin
        ) {
            state = priorState
            return false
        }
        guard case .success(let request) = prepared else {
            state = priorState
            return false
        }
        let turn = APIChatTurnRecord(
            paneId: id,
            ordinal: turns.count,
            userText: text,
            providerIdAtSend: snapshot.providerID.uuidString.lowercased(),
            providerNameAtSend: snapshot.providerName,
            modelAtSend: snapshot.model
        )
        do {
            let history = try store.createPendingTurn(turn)
            turns.append(turn)
            let remaining = APIChatLimits.historyBytes - history
            destinationApprovalNotice = nil
            startRequest(turnID: turn.id, prepared: request, responseByteLimit: min(APIChatLimits.responseBytes, remaining))
            return true
        } catch {
            state = priorState
            return false
        }
    }

    private func retry(turnID: UUID, authorizedDestination: APIChatDestinationClass, standing: StandingApproval? = nil) async -> Bool {
        guard retryIsPermitted(turnID: turnID),
              !store.isReadOnly,
              let index = turns.firstIndex(where: { $0.id == turnID }),
              index == turns.count - 1,
              turns[index].state == .failed || turns[index].state == .interrupted,
              let snapshot = sendSnapshot(),
              let historyBefore = try? store.currentHistoryBytes(paneID: id),
              historyBefore < APIChatLimits.historyBytes else { return false }
        let priorState = state
        let preparationID = UUID()
        state = .preparing(preparationID)
        generation += 1
        let currentGeneration = generation
        let prepared = await client.prepare(snapshot: snapshot, completedTurns: turns.filter { $0.state == .complete }, pendingUserText: turns[index].userText)
        guard !Task.isCancelled, generation == currentGeneration,
              state == .preparing(preparationID) else { return false }
        guard let live = destinationConfiguration(), live.provider.id == snapshot.providerID,
              live.provider.kind == snapshot.kind, live.destination == authorizedDestination else {
            state = priorState
            return false
        }
        if let standing, !providers.hasConversationApproval(
            providerID: standing.providerID, kind: standing.kind, origin: standing.origin
        ) {
            state = priorState
            return false
        }
        guard case .success(let request) = prepared else {
            state = priorState
            return false
        }
        let history: Int
        do {
            history = try store.retryTurn(id: turnID, snapshot: snapshot)
        } catch {
            state = priorState
            return false
        }
        turns[index].state = .pending
        turns[index].failureCode = nil
        turns[index].providerIdAtSend = snapshot.providerID.uuidString.lowercased()
        turns[index].providerNameAtSend = snapshot.providerName
        turns[index].modelAtSend = snapshot.model
        destinationApprovalNotice = nil
        startRequest(turnID: turnID, prepared: request, responseByteLimit: min(APIChatLimits.responseBytes, APIChatLimits.historyBytes - history))
        return true
    }

    func retrySave() {
        guard case .unsavedResponse(let id, let text, let reason) = state, reason != .historyLimit else { return }
        do {
            try store.completeTurn(id: id, assistantText: text, completedAt: Date())
        } catch {
            return
        }
        if let index = turns.firstIndex(where: { $0.id == id }) {
            turns[index].assistantText = text
            turns[index].assistantBytes = text.utf8.count
            turns[index].state = .complete
            turns[index].failureCode = nil
            turns[index].completedAt = Date()
        }
        state = .ready
    }

    /// Changes only future-send selection. Existing turn snapshots remain
    /// immutable, so a provider or model repair never rewrites history.
    func updateSelection(providerID: UUID?, model: String, systemPrompt: String?) {
        _ = requestSelectionUpdate(APIChatSelectionUpdate(providerID: providerID, model: model, systemPrompt: systemPrompt))
    }

    @discardableResult
    func requestSelectionUpdate(_ update: APIChatSelectionUpdate) -> APIChatSelectionUpdateResult {
        switch state {
        case .ready, .failed, .interrupted:
            break
        case .preparing, .sending, .unsavedResponse, .unavailable, .closed:
            return .refused
        }
        let trimmedModel = update.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty,
              trimmedModel.utf8.count <= APIChatLimits.modelIdentifierBytes,
              (update.systemPrompt?.utf8.count ?? 0) <= APIChatLimits.systemPromptBytes,
              !store.isReadOnly else { return .refused }
        let validated = APIChatSelectionUpdate(providerID: update.providerID, model: trimmedModel, systemPrompt: update.systemPrompt)
        if !turns.isEmpty, validated.systemPrompt != record.systemPrompt {
            let consentID = UUID()
            pendingSelectionUpdate = validated
            pendingSystemPromptChangeID = consentID
            return .confirmationRequired(id: consentID)
        }
        return persistSelection(validated) ? .saved : .refused
    }

    func confirmSystemPromptChange(id: UUID) -> Bool {
        guard pendingSystemPromptChangeID == id, let update = pendingSelectionUpdate else { return false }
        pendingSystemPromptChangeID = nil
        pendingSelectionUpdate = nil
        guard !store.isReadOnly else { return false }
        switch state {
        case .ready, .failed, .interrupted: break
        case .preparing, .sending, .unsavedResponse, .unavailable, .closed: return false
        }
        return persistSelection(update)
    }

    func declineSystemPromptChange(id: UUID) {
        guard pendingSystemPromptChangeID == id else { return }
        pendingSystemPromptChangeID = nil
        pendingSelectionUpdate = nil
    }

    private func persistSelection(_ update: APIChatSelectionUpdate) -> Bool {
        do {
            try store.updateSelection(paneID: id, providerID: update.providerID, model: update.model, systemPrompt: update.systemPrompt)
            // The notice describes the provider the last send used.
            if record.providerId != update.providerID {
                destinationApprovalNotice = nil
                // A pending prompt names the previous provider's destination.
                if pendingDestinationConsent != nil {
                    setPendingDestinationConsent(nil)
                    pendingDestinationAction = nil
                }
            }
            record.providerId = update.providerID
            record.model = update.model
            record.systemPrompt = update.systemPrompt
            return true
        } catch { return false }
    }

    func cancel() {
        setPendingDestinationConsent(nil)
        pendingDestinationAction = nil
        if case .preparing = state {
            generation += 1
            state = stateForLatestTurn()
            return
        }
        guard case .sending(let turnID) = state else { return }
        generation += 1
        requestTask?.cancel()
        requestTask = nil
        do {
            try store.interruptTurn(id: turnID)
        } catch {
            state = .unavailable("Could not save the interruption. Reopen the conversation to recover its last turn.")
            return
        }
        if let index = turns.firstIndex(where: { $0.id == turnID }) {
            turns[index].state = .interrupted
            turns[index].failureCode = .interrupted
        }
        state = .interrupted(turnID)
    }

    func markUnavailable(_ reason: String) {
        generation += 1
        requestTask?.cancel()
        requestTask = nil
        setPendingDestinationConsent(nil)
        pendingDestinationAction = nil
        state = .unavailable(reason)
    }

    func updatePane(_ pane: PaneRecord) {
        self.pane = pane
    }
    func providerName(for id: UUID) -> String? {
        providers.providers.first(where: { $0.id == id })?.name
    }
    func markPresented() { hasUnseenReply = false }

    func beginPresentation(id: UUID) {
        presentedViewIDs.insert(id)
        hasUnseenReply = false
    }

    func endPresentation(id: UUID) {
        presentedViewIDs.remove(id)
    }

    private func stateForLatestTurn() -> APIChatSessionState {
        guard let last = turns.last else { return .ready }
        switch last.state {
        case .failed: return .failed(last.id, last.failureCode ?? .remoteFailure)
        case .interrupted: return .interrupted(last.id)
        case .pending, .complete, .unsupported: return .ready
        }
    }

    private struct DestinationConfiguration {
        let provider: AIProviderRecord
        let endpoint: AIProviderEndpoint
        let destination: APIChatDestinationClass
    }

    private func textIsSendable(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        text.utf8.count <= APIChatLimits.userMessageBytes
    }

    private var newSendIsPermitted: Bool {
        switch state {
        case .ready, .failed, .interrupted: true
        case .preparing, .sending, .unsavedResponse, .unavailable, .closed: false
        }
    }

    private func retryIsPermitted(turnID: UUID) -> Bool {
        switch state {
        case .ready:
            break
        case .failed(let failedID, _):
            guard failedID == turnID else { return false }
        case .interrupted(let interruptedID):
            guard interruptedID == turnID else { return false }
        default:
            return false
        }
        guard let index = turns.firstIndex(where: { $0.id == turnID }) else { return false }
        return index == turns.count - 1 && (turns[index].state == .failed || turns[index].state == .interrupted)
    }

    private func destinationConfiguration() -> DestinationConfiguration? {
        guard let providerID = record.providerId,
              let provider = providers.providers.first(where: { $0.id == providerID }),
              provider.isEnabled else { return nil }
        if case .unsupported = provider.kind { return nil }
        guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: provider.kind, baseURL: provider.baseURL),
              let destination = APIChatDestinationPolicy.classify(kind: provider.kind, endpoint: endpoint),
              !record.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              record.model.utf8.count <= APIChatLimits.modelIdentifierBytes
        else { return nil }
        return DestinationConfiguration(provider: provider, endpoint: endpoint, destination: destination)
    }

    private func offerConsent(_ action: PendingDestinationAction) -> APIChatActionResult {
        guard pendingDestinationConsent == nil else { return .refused }
        let consent = APIChatDestinationConsent(
            id: UUID(),
            origin: action.origin,
            payloadClass: .conversationHistoryAndConfiguredCredential
        )
        pendingDestinationAction = action
        setPendingDestinationConsent(consent)
        return .consentRequired(consent)
    }

    /// The only writer of `pendingDestinationConsent` after init. It keeps the
    /// composer's consent marker in step, so a view that is not mounted when
    /// the consent changes cannot leave a stale marker behind.
    private func setPendingDestinationConsent(_ consent: APIChatDestinationConsent?) {
        pendingDestinationConsent = consent
        composer.synchronize(activeConsentID: consent?.id)
    }

    private func sendSnapshot() -> APIChatSendSnapshot? {
        guard let providerID = record.providerId,
              let provider = providers.providers.first(where: { $0.id == providerID }),
              provider.isEnabled else { return nil }
        if case .unsupported = provider.kind { return nil }
        guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: provider.kind, baseURL: provider.baseURL) else { return nil }
        let credential: String?
        switch providers.credential(for: providerID) {
        case .success(let value): credential = value
        case .failure(.notFound) where !provider.kind.requiresCredential: credential = nil
        case .failure: return nil
        }
        guard !record.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if provider.kind.requiresCredential && (credential == nil || credential?.isEmpty == true) { return nil }
        return APIChatSendSnapshot(
            paneID: id,
            providerID: providerID,
            providerName: provider.name,
            kind: provider.kind,
            endpoint: endpoint,
            credential: credential,
            model: record.model,
            systemPrompt: record.systemPrompt,
            maxOutputTokens: provider.maxOutputTokens
        )
    }

    private func startRequest(turnID: UUID, prepared: APIChatClient.PreparedRequest, responseByteLimit: Int) {
        generation += 1
        let requestGeneration = generation
        state = .sending(turnID)
        requestTask = Task { [weak self, client] in
            guard let self else { return }
            let result = await client.send(prepared: prepared, responseByteLimit: responseByteLimit)
            guard !Task.isCancelled, self.generation == requestGeneration,
                  case .sending(let activeID) = self.state, activeID == turnID else { return }
            self.requestTask = nil
            switch result {
            case .success(let reply):
                do {
                    try self.store.completeTurn(id: turnID, assistantText: reply.text, completedAt: Date())
                    if let index = self.turns.firstIndex(where: { $0.id == turnID }) {
                        self.turns[index].assistantText = reply.text
                        self.turns[index].assistantBytes = reply.text.utf8.count
                        self.turns[index].state = .complete
                        self.turns[index].failureCode = nil
                        self.turns[index].completedAt = Date()
                    }
                    self.state = .ready
                    self.hasUnseenReply = self.presentedViewIDs.isEmpty
                } catch {
                    let reason: APIChatUnsavedResponseReason = (error as? APIChatStoreError) == .limitExceeded ? .historyLimit : .persistenceFailure
                    self.state = .unsavedResponse(turnID, reply.text, reason)
                }
            case .failure(let failure):
                let code = Self.failureCode(for: failure)
                self.persistRequestFailure(turnID: turnID, code: code)
            }
        }
    }

    private func persistRequestFailure(
        turnID: UUID,
        code: APIChatFailureCode
    ) {
        do {
            try store.failTurn(id: turnID, code: code)
        } catch {
            state = .unavailable(
                "Could not save the request failure. Reopen the conversation to recover its last turn."
            )
            return
        }

        if let index = turns.firstIndex(where: { $0.id == turnID }) {
            turns[index].state = .failed
            turns[index].failureCode = code
        }
        state = .failed(turnID, code)
    }

    private static func failureCode(for failure: APIChatFailure) -> APIChatFailureCode {
        switch failure {
        case .credentialRejected: .credentialRejected
        case .contextTooLarge, .requestTooLarge: .contextTooLarge
        case .rateLimited: .rateLimited
        case .responseTooLarge: .responseTooLarge
        case .invalidResponse: .invalidResponse
        case .timeout: .timeout
        case .offline: .offline
        case .tlsFailure: .tlsFailure
        case .remoteFailure, .transportFailure, .tooManyModels: .remoteFailure
        }
    }
}
