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
    /// The consent whose confirmation is in flight. A confirming marker
    /// survives `synchronize`, because the session clears the consent when
    /// the confirmation starts, before its result arrives.
    private var confirmingConsentID: UUID?
    var pendingConsentID: UUID? { pendingAction?.consentID }

    init(text: String = "") {
        self.text = text
        self.pendingAction = nil
        self.confirmingConsentID = nil
    }

    mutating func applySendRequest(capturedText: String, result: APIChatActionResult) {
        switch result {
        case .started:
            clearPendingAction()
            if text == capturedText { text = "" }
        case .consentRequired(let consent):
            pendingAction = .send(consentID: consent.id, capturedText: capturedText)
            confirmingConsentID = nil
        case .refused:
            break
        }
    }

    mutating func applyRetryRequest(result: APIChatActionResult) {
        switch result {
        case .consentRequired(let consent):
            pendingAction = .retry(consentID: consent.id)
            confirmingConsentID = nil
        case .started: clearPendingAction()
        case .refused: break
        }
    }

    mutating func applyConsentConfirmation(id: UUID, result: APIChatActionResult) {
        guard let pendingAction, pendingAction.consentID == id else { return }
        clearPendingAction()
        guard case .started = result else { return }
        if case .send(_, let capturedText) = pendingAction, text == capturedText {
            text = ""
        }
    }

    mutating func applyConsentDecline(id: UUID) {
        guard let pendingAction, pendingAction.consentID == id else { return }
        clearPendingAction()
    }

    mutating func synchronize(activeConsentID: UUID?) {
        guard let pendingAction, confirmingConsentID != pendingAction.consentID else { return }
        if pendingAction.consentID != activeConsentID {
            clearPendingAction()
        }
    }

    private mutating func clearPendingAction() {
        pendingAction = nil
        confirmingConsentID = nil
    }
}

extension APIChatComposerState {
    enum ConsentConfirmationStart: Equatable { case begin, alreadyInFlight }

    /// Moves a matching pending marker into the confirming state. A marker
    /// already confirming refuses a second begin; with no matching marker the
    /// session is authoritative, so the caller may proceed and nothing clears.
    mutating func beginConsentConfirmation(id: UUID) -> ConsentConfirmationStart {
        guard pendingConsentID == id else { return .begin }
        if confirmingConsentID == id { return .alreadyInFlight }
        confirmingConsentID = id
        return .begin
    }

    var isConfirmingConsent: Bool { confirmingConsentID != nil }

    /// True when the text holds a character outside whitespace and newlines.
    /// The scan stops at the first such character, so a draft that starts
    /// with text costs one step rather than a trimmed copy.
    static func isSubmittable(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    /// True while a Send consent is pending or confirming, so the visible
    /// draft stays equal to the text that will be sent. A Retry consent does
    /// not lock the unrelated draft.
    var locksDraftForPendingSend: Bool {
        if case .send = pendingAction { return true }
        return false
    }

    static func exceedsMessageLimit(_ text: String) -> Bool {
        text.utf8.count > APIChatLimits.userMessageBytes
    }
}

private let transcriptBottomID = "apiChatTranscriptBottom"

struct APIChatPaneView: View {
    @Bindable var session: APIChatSession
    let providers: AIProviderRegistry
    @State private var composerHandle = APIChatComposerHandle()
    @State private var composerHeight = APIChatComposerMetrics.height(contentHeight: 0, lineHeight: 0, verticalInset: APIChatComposerMetrics.verticalInset)
    @State private var modelDraft = ""
    @State private var providerDraft: UUID?
    @State private var systemPromptDraft = ""
    @State private var showsSettings = false
    @State private var selectionMessage: String?
    @State private var presentationID = UUID()

    var body: some View {
        let unsavedReplyTurnID = Self.unsavedReplyTurnID(session.state)
        return VStack(alignment: .leading, spacing: 6) {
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
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(session.turns) { turn in
                            VStack(alignment: .leading, spacing: 12) {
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
                                    if turn.id != unsavedReplyTurnID {
                                        Text("Sending…").font(.caption).foregroundStyle(.secondary)
                                    }
                                case .complete, .unsupported:
                                    EmptyView()
                                }
                            }
                            .id(turn.id)
                        }
                        if case .unsavedResponse(_, let text, let reason) = session.state {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Assistant response (not saved)").font(.caption.bold())
                                Text(text).textSelection(.enabled)
                                if reason == .historyLimit {
                                    Text("Conversation history is full. Copy this response before closing the pane.").foregroundStyle(.orange)
                                } else {
                                    Text("Response received but not saved. Retry Save stores it locally without sending another request.").foregroundStyle(.orange)
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id(transcriptBottomID)
                    }
                }
                // The transcript gives up height first: its 80 pt floor applies
                // until a destination consent asks for a decision, and it is
                // the last view to receive space.
                .frame(minHeight: session.pendingDestinationConsent == nil ? 80 : 0, maxHeight: .infinity)
                .layoutPriority(-1)
                .onChange(of: APIChatTranscriptRevision.make(turns: session.turns)) {
                    proxy.scrollTo(transcriptBottomID, anchor: .bottom)
                }
                .onChange(of: unsavedReplyTurnID) {
                    proxy.scrollTo(transcriptBottomID, anchor: .bottom)
                }
                .onAppear { proxy.scrollTo(transcriptBottomID, anchor: .bottom) }
            }
            Text("Message").font(.caption)
            APIChatComposerTextView(text: $session.composer.text,
                height: $composerHeight,
                accessibilityLabel: "Message",
                isEditable: !session.composer.locksDraftForPendingSend,
                handle: composerHandle,
                onSubmit: {
                    composerHandle.flushPendingEdits()
                    Task { _ = await session.submitComposer() }
                }
            )
            // The composer takes its measured height when the pane has room
            // and shrinks to three lines before anything else does.
            .frame(minHeight: min(composerHeight, composerHandle.minimumHeight), maxHeight: composerHeight)
            // The draft is a native string, so the byte count is a stored length
            // and the submittable scan stops at the first visible character.
            if APIChatComposerState.exceedsMessageLimit(session.composer.text) {
                Text("This message is longer than 262,144 bytes and cannot be sent.")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Send") {
                    guard !composerHandle.hasMarkedText else { return }
                    composerHandle.flushPendingEdits()
                    Task { _ = await session.submitComposer() }
                }
                .disabled(!APIChatComposerState.isSubmittable(session.composer.text)
                    || APIChatComposerState.exceedsMessageLimit(session.composer.text))
                .accessibilityHint("A custom provider asks for destination confirmation first unless you chose Always Allow for it. Command-Return in the message field also sends.")
                Button("Retry") {
                    guard let turn = session.turns.last(where: { $0.state == .failed || $0.state == .interrupted }) else { return }
                    Task { await session.retryFromComposer(turnID: turn.id) }
                }
                .disabled(!hasRetryableTurn)
                .accessibilityHint("Resends the earlier message after a failure or interruption. A custom provider asks for destination confirmation first unless you chose Always Allow for it.")
                if case .unsavedResponse(_, _, .persistenceFailure) = session.state {
                    Button("Retry Save") { session.retrySave() }
                }
            }
            if let consent = session.pendingDestinationConsent,
               consent.payloadClass == .conversationHistoryAndConfiguredCredential {
                VStack(alignment: .leading, spacing: 4) {
                    if session.pendingConsentIsForRetry {
                        Text("Resend the earlier message and conversation history, along with the configured API credential, to \(consent.origin.displayName)?")
                    } else {
                        Text("Send the new message and conversation history, along with the configured API credential, to \(consent.origin.displayName)?")
                    }
                    HStack {
                        Button("Allow Once") {
                            Task { _ = await session.confirmComposerConsent(id: consent.id, rememberForProvider: false) }
                        }
                        if session.canRememberDestinationApproval {
                            Button("Always Allow for This Provider") {
                                Task { _ = await session.confirmComposerConsent(id: consent.id, rememberForProvider: true) }
                            }
                            .accessibilityHint("Remembers this approval for this provider until you revoke it in provider settings or the provider's kind or origin changes.")
                        }
                        Button("Decline", role: .cancel) {
                            session.declineComposerConsent(id: consent.id)
                        }
                    }
                    .disabled(session.composer.isConfirmingConsent)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let notice = session.destinationApprovalNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
            if case .unavailable(let reason) = session.state { Text(reason).foregroundStyle(.red) }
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
    }

    /// The turn whose reply is held unsaved, if any.
    private static func unsavedReplyTurnID(_ state: APIChatSessionState) -> UUID? {
        if case .unsavedResponse(let id, _, _) = state { return id }
        return nil
    }

    private var hasRetryableTurn: Bool {
        guard let turn = session.turns.last else { return false }
        return turn.state == .failed || turn.state == .interrupted
    }
}
