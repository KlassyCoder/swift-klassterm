import SwiftUI

struct APIChatComposerState {
    private enum PendingAction {
        case send(consentID: UUID, capturedText: String)
        case retry(consentID: UUID)

        var consentID: UUID {
            switch self {
            case .send(let consentID, _), .retry(let consentID): consentID
            }
        }
    }

    var text: String
    private var pendingAction: PendingAction?
    var pendingConsentID: UUID? { pendingAction?.consentID }

    init(text: String = "") {
        self.text = text
        self.pendingAction = nil
    }

    mutating func applySendRequest(capturedText: String, result: APIChatActionResult) {
        switch result {
        case .started:
            pendingAction = nil
            if text == capturedText { text = "" }
        case .consentRequired(let consent):
            pendingAction = .send(consentID: consent.id, capturedText: capturedText)
        case .refused:
            break
        }
    }

    mutating func applyRetryRequest(result: APIChatActionResult) {
        switch result {
        case .consentRequired(let consent): pendingAction = .retry(consentID: consent.id)
        case .started: pendingAction = nil
        case .refused: break
        }
    }

    mutating func applyConsentConfirmation(id: UUID, result: APIChatActionResult) {
        guard let pendingAction, pendingAction.consentID == id else { return }
        self.pendingAction = nil
        guard case .started = result else { return }
        if case .send(_, let capturedText) = pendingAction, text == capturedText {
            text = ""
        }
    }

    mutating func applyConsentDecline(id: UUID) {
        guard let pendingAction, pendingAction.consentID == id else { return }
        self.pendingAction = nil
    }

    mutating func synchronize(activeConsentID: UUID?) {
        guard let pendingAction else { return }
        if pendingAction.consentID != activeConsentID {
            self.pendingAction = nil
        }
    }
}

extension APIChatComposerState {
    enum ConsentConfirmationStart: Equatable { case begin, alreadyInFlight }

    /// STUB (test-first): sentinel `.alreadyInFlight`, no state change.
    mutating func beginConsentConfirmation(id: UUID) -> ConsentConfirmationStart {
        .alreadyInFlight
    }

    /// STUB (test-first): sentinel `true`.
    var isConfirmingConsent: Bool { true }

    /// STUB (test-first): sentinel `false`.
    static func isSubmittable(_ text: String) -> Bool { false }

    /// STUB (test-first): sentinel `true`.
    var locksDraftForPendingSend: Bool { true }

    /// STUB (test-first): sentinel `true`.
    static func exceedsMessageLimit(_ text: String) -> Bool { true }
}

struct APIChatPaneView: View {
    let session: APIChatSession
    let providers: AIProviderRegistry
    @State private var composerState = APIChatComposerState()
    @State private var modelDraft = ""
    @State private var providerDraft: UUID?
    @State private var systemPromptDraft = ""
    @State private var showsSettings = false
    @State private var selectionMessage: String?
    @State private var presentationID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(session.pane.displayName).font(.headline)
            Button("Conversation Settings") { showsSettings.toggle() }
                .popover(isPresented: $showsSettings) {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Provider", selection: $providerDraft) {
                            Text("No provider").tag(UUID?.none)
                            ForEach(providers.providers) { provider in Text(provider.name).tag(Optional(provider.id)) }
                        }
                        TextField("Model", text: $modelDraft)
                        Text("System prompt (optional)").font(.caption)
                        TextEditor(text: $systemPromptDraft)
                            .frame(width: 320, height: 100)
                            .accessibilityLabel("System prompt")
                        Button("Apply settings") {
                            let result = session.requestSelectionUpdate(APIChatSelectionUpdate(
                                providerID: providerDraft, model: modelDraft, systemPrompt: systemPromptDraft
                            ))
                            switch result {
                            case .saved: selectionMessage = nil; showsSettings = false
                            case .confirmationRequired: selectionMessage = nil
                            case .refused: selectionMessage = "Check the model and system prompt lengths."
                            }
                        }
                        if let confirmationID = session.pendingSystemPromptChangeID {
                            Text("Changing the system prompt changes the context for future messages in this conversation.")
                                .font(.caption)
                            HStack {
                                Button("Confirm prompt change") {
                                    if session.confirmSystemPromptChange(id: confirmationID) {
                                        selectionMessage = nil
                                        showsSettings = false
                                    } else { selectionMessage = "Could not save conversation settings." }
                                }
                                Button("Keep current prompt", role: .cancel) {
                                    session.declineSystemPromptChange(id: confirmationID)
                                }
                            }
                        }
                    }
                    .padding()
                }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(session.turns) { turn in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("You").font(.caption.bold())
                            Text(turn.userText).textSelection(.enabled)
                            Text("Sent with \(turn.providerNameAtSend) · \(turn.modelAtSend)")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if let assistant = turn.assistantText {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Assistant").font(.caption.bold())
                                Text(assistant).textSelection(.enabled).foregroundStyle(.secondary)
                            }
                        }
                        switch turn.state {
                        case .failed:
                            Text("Failed: \(turn.failureCode?.rawValue ?? "unknown error")").font(.caption).foregroundStyle(.red)
                        case .interrupted:
                            Text("Interrupted. You can retry after authorization.").font(.caption).foregroundStyle(.orange)
                        case .pending:
                            Text("Sending…").font(.caption).foregroundStyle(.secondary)
                        case .complete, .unsupported:
                            EmptyView()
                        }
                    }
                }
            }
            TextEditor(text: $composerState.text).frame(minHeight: 90).accessibilityLabel("Message")
            HStack {
                Button("Send") {
                    let capturedText = composerState.text
                    Task {
                        let result = await session.requestSend(text: capturedText)
                        composerState.applySendRequest(capturedText: capturedText, result: result)
                    }
                }
                .disabled(composerState.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityHint("Custom providers ask for destination confirmation before sending.")
                Button("Retry") {
                    guard let turn = session.turns.last(where: { $0.state == .failed || $0.state == .interrupted }) else { return }
                    Task {
                        let result = await session.requestRetry(turnID: turn.id)
                        composerState.applyRetryRequest(result: result)
                    }
                }
                .disabled(!hasRetryableTurn)
                .accessibilityHint("Custom providers ask for destination confirmation before retrying.")
                if case .unsavedResponse(_, _, .persistenceFailure) = session.state {
                    Button("Retry Save") { session.retrySave() }
                }
            }
            if let consent = session.pendingDestinationConsent,
               consent.payloadClass == .conversationHistoryAndConfiguredCredential {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Send the new message and conversation history, along with the configured API credential, to \(consent.origin.displayName)?")
                    HStack {
                        Button("Allow conversation send") {
                            Task {
                                let result = await session.confirmDestinationConsent(id: consent.id)
                                composerState.applyConsentConfirmation(id: consent.id, result: result)
                            }
                        }
                        Button("Decline", role: .cancel) {
                            session.declineDestinationConsent(id: consent.id)
                            composerState.applyConsentDecline(id: consent.id)
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if case .unavailable(let reason) = session.state { Text(reason).foregroundStyle(.red) }
            if case .unsavedResponse(_, let text, let reason) = session.state {
                Text("Assistant response (not saved)").font(.caption.bold())
                Text(text).textSelection(.enabled)
                if reason == .historyLimit {
                    Text("Conversation history is full. Copy this response before closing the pane.").foregroundStyle(.orange)
                } else {
                    Text("Response received but not saved. Retry Save stores it locally without sending another request.").foregroundStyle(.orange)
                }
            }
            if case .sending = session.state { Text("Sending…").foregroundStyle(.secondary) }
            if let selectionMessage { Text(selectionMessage).font(.caption).foregroundStyle(.red) }
        }
        .padding()
        .onAppear {
            modelDraft = session.record.model
            providerDraft = session.record.providerId
            systemPromptDraft = session.record.systemPrompt ?? ""
            session.beginPresentation(id: presentationID)
        }
        .onDisappear {
            session.endPresentation(id: presentationID)
        }
        .onChange(of: session.pendingDestinationConsent?.id) { _, activeConsentID in
            composerState.synchronize(activeConsentID: activeConsentID)
        }
    }

    private var hasRetryableTurn: Bool {
        guard let turn = session.turns.last else { return false }
        return turn.state == .failed || turn.state == .interrupted
    }
}
