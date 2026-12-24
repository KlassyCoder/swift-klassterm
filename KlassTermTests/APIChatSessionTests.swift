import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("API chat session lifecycle")
struct APIChatSessionTests {
    /// Amendment 8 response budget. Production edit that makes this fail:
    /// pass a fixed 8 MiB cap after a nearly full durable conversation.
    @Test func transportReceivesRemainingHistoryCapacityAndCommitsNoPartialReply() async throws {
        let fixture = try Self.fixture()
        fixture.store.pane?.historyBytes = APIChatLimits.historyBytes - 18
        #expect(await fixture.session.requestSend(text: "x") == .started)
        await Self.yieldForWork()
        #expect(await fixture.transport.recordedLimits() == [17])
        #expect(fixture.store.calls.filter { if case .complete = $0 { true } else { false } }.isEmpty)
        guard case .failed(_, .responseTooLarge) = fixture.session.state else {
            Issue.record("an oversized response did not fail the durable turn")
            return
        }

        let roomy = try Self.fixture()
        #expect(await roomy.session.requestSend(text: "x") == .started)
        await Self.yieldForWork()
        #expect(await roomy.transport.recordedLimits() == [APIChatLimits.responseBytes])
    }
    /// R23 / SP4 / RF6. Production edit that makes this fail: start the
    /// transport before `createPendingTurn` has committed.
    @Test func pendingInsertFailureIssuesNoNetworkRequest() async throws {
        let fixture = try Self.fixture()
        fixture.store.error = SessionFixtureError.storeWrite
        await fixture.session.requestSend(text: "hello")
        await Self.yieldForWork()

        #expect(fixture.store.calls.contains { if case .create = $0 { true } else { false } }, "positive premise: the pending insert was attempted")
        #expect(await fixture.transport.callCount() == 0)
    }

    /// R12 / RF1. Production edit that makes this fail: allow a second send
    /// to insert a turn or enter transport while generation one is active.
    @Test func twoSendGesturesCreateExactlyOneTurnAndOneRequest() async throws {
        let fixture = try Self.fixture(suspending: true)
        let suspending = try #require(fixture.suspendingTransport)
        await fixture.session.requestSend(text: "first")
        await fixture.session.requestSend(text: "second")
        await Self.yieldForWork()

        let creates = fixture.store.calls.filter { if case .create = $0 { true } else { false } }
        #expect(creates.count == 1)
        #expect(await suspending.recordedCalls().count == 1)
    }

    /// R3 and its permit. Production edit that makes this fail: resolve an
    /// existing disabled provider and create a pending turn anyway.
    @Test func disabledProviderRefusesBeforeStoreAndReenabledProviderSends() async throws {
        let disabled = Self.makeProvider(enabled: false)
        let fixture = try Self.fixture(provider: disabled)
        await fixture.session.requestSend(text: "blocked")
        await Self.yieldForWork()
        #expect(fixture.store.calls.isEmpty)
        #expect(await fixture.transport.callCount() == 0)

        _ = fixture.providers.setEnabled(id: disabled.id, true)
        await fixture.session.requestSend(text: "permitted")
        await Self.yieldForWork()
        #expect(fixture.store.calls.contains { if case .create = $0 { true } else { false } })
        #expect(await fixture.transport.callCount() == 1)
    }

    /// R6 / SP7 and the optional-key permit. Production edit that makes this
    /// fail: send Anthropic without a key, or require a key for an exact
    /// official OpenAI-compatible request.
    @Test func requiredCredentialFailsClosedWhileOpenAICompatibleMayBeKeyless() async throws {
        let anthropic = Self.makeProvider(kind: .anthropic, baseURL: AIProviderPreset.anthropicBaseURL)
        let blocked = try Self.fixture(provider: anthropic)
        await blocked.session.requestSend(text: "blocked")
        await Self.yieldForWork()
        #expect(blocked.store.calls.isEmpty)
        #expect(await blocked.transport.callCount() == 0)

        let local = Self.makeProvider(kind: .openAICompatible, baseURL: AIProviderPreset.openAIBaseURL)
        let permitted = try Self.fixture(provider: local)
        await permitted.session.requestSend(text: "permitted")
        await Self.yieldForWork()
        #expect(permitted.store.calls.contains { if case .create = $0 { true } else { false } })
        #expect(await permitted.transport.callCount() == 1)
    }

    /// R8 / SP19 and its permit. Production edit that makes this fail:
    /// count characters, insert before validating, or silently trim the
    /// original user message to fit the cap.
    @Test func userMessageCapRefusesBeforeStoreAndNetwork() async throws {
        let exactText = String(repeating: "a", count: 262_144)
        let exact = try Self.fixture()
        await exact.session.requestSend(text: exactText)
        await Self.yieldForWork()
        #expect(exact.store.turns.first?.userText == exactText)
        #expect(await exact.transport.callCount() == 1)

        let overText = exactText + "b"
        let over = try Self.fixture()
        await over.session.requestSend(text: overText)
        await Self.yieldForWork()
        #expect(over.store.calls.isEmpty)
        #expect(await over.transport.callCount() == 0)
        #expect(over.session.state == .ready)
    }

    /// R24 / SP17 / RF7. Production edit that makes this fail: render a
    /// response as durable before `completeTurn` commits, or retry the network
    /// from Retry Save.
    @Test func completionFailureBlocksNextSendAndRetrySaveUsesNoNetwork() async throws {
        let fixture = try Self.fixture()
        fixture.store.completeError = SessionFixtureError.storeWrite
        await fixture.session.requestSend(text: "hello")
        await Self.yieldForWork()
        guard case .unsavedResponse(let turnID, let text, _) = fixture.session.state else {
            Issue.record("expected unsavedResponse after completion write failure, got \(fixture.session.state)")
            return
        }
        #expect(text == "answer")
        let callsBefore = await fixture.transport.callCount()
        await fixture.session.requestSend(text: "must stay blocked")
        fixture.store.completeError = nil
        fixture.session.retrySave()
        await Self.yieldForWork()
        #expect(await fixture.transport.callCount() == callsBefore)
        #expect(fixture.store.calls.contains(.complete(turnID, "answer")))
        #expect(fixture.session.state == .ready)
    }

    /// Amendment 8 F1/R24. A durable-history limit is not a transient
    /// database error: Retry Save cannot make the same bytes fit and must
    /// leave the response available to copy without another store attempt.
    @Test func historyLimitCompletionKeepsTheReplyButDisablesRetrySave() async throws {
        let fixture = try Self.fixture()
        fixture.store.completeError = APIChatStoreError.limitExceeded
        await fixture.session.requestSend(text: "hello")
        await Self.yieldForWork()
        guard case .unsavedResponse(let turnID, let text, let reason) = fixture.session.state else {
            Issue.record("expected an unsaved response after the history-limit refusal")
            return
        }
        #expect(reason == .historyLimit)
        #expect(text == "answer")
        #expect(fixture.store.calls.contains(.complete(turnID, "answer")))
        let completionAttempts = fixture.store.calls.filter { if case .complete = $0 { true } else { false } }.count

        fixture.session.retrySave()

        #expect(fixture.store.calls.filter { if case .complete = $0 { true } else { false } }.count == completionAttempts)
        #expect(await fixture.transport.callCount() == 1)
        #expect(fixture.session.state == .unsavedResponse(turnID, text, .historyLimit))
    }

    /// R13 / SP13 / RF2. Production edit that makes this fail: remove the
    /// generation check after await and let a cancellation-ignoring response
    /// write completion state.
    @Test func lateResponseAfterCancelCannotCompleteTheTurn() async throws {
        let fixture = try Self.fixture(suspending: true)
        let suspending = try #require(fixture.suspendingTransport)
        await fixture.session.requestSend(text: "hello")
        await Self.yieldForWork()
        fixture.session.cancel()
        await suspending.resumeNext(with: Self.successResponse)
        await Self.yieldForWork()

        #expect(fixture.store.calls.contains { if case .interrupt = $0 { true } else { false } }, "positive premise: cancellation interrupted the pending turn")
        #expect(!fixture.store.calls.contains { if case .complete = $0 { true } else { false } })
    }

    /// Amendment 9 presentation-token lifecycle. Production edit that makes
    /// this fail: use a Boolean presentation flag, remove every token when
    /// one view disappears, or retain a stale presentation token after end.
    @Test func overlappingPresentationTokensKeepRepliesSeenUntilTheLastViewEnds() async throws {
        let fixture = try Self.fixture(suspending: true)
        let transport = try #require(fixture.suspendingTransport)
        let firstView = UUID()
        let secondView = UUID()

        fixture.session.beginPresentation(id: firstView)
        fixture.session.beginPresentation(id: firstView)
        fixture.session.beginPresentation(id: secondView)
        fixture.session.endPresentation(id: firstView)
        fixture.session.endPresentation(id: firstView)

        #expect(await fixture.session.requestSend(text: "while second view remains") == .started)
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 1)
        await transport.resumeNext(with: Self.successResponse)
        await Self.yieldForWork()
        #expect(fixture.session.state == .ready)
        #expect(!fixture.session.hasUnseenReply)

        fixture.session.endPresentation(id: secondView)
        fixture.session.endPresentation(id: secondView)
        #expect(await fixture.session.requestSend(text: "after every view ended") == .started)
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 2)
        await transport.resumeNext(with: Self.successResponse)
        await Self.yieldForWork()
        #expect(fixture.session.state == .ready)
        #expect(fixture.session.hasUnseenReply)
    }

    /// A failed interruption write leaves the durable turn ambiguous.
    /// Production edit that makes this fail: return from cancel with the
    /// session still reporting Sending after its request task was cancelled.
    @Test func failedInterruptWriteMakesTheStoppedChatUnavailable() async throws {
        let fixture = try Self.fixture(suspending: true)
        let transport = try #require(fixture.suspendingTransport)
        #expect(await fixture.session.requestSend(text: "stop this") == .started)
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 1, "premise: request reached the transport")
        fixture.store.interruptError = SessionFixtureError.storeWrite

        fixture.session.cancel()

        guard case .unavailable(let reason) = fixture.session.state else {
            Issue.record("cancel left a stopped request showing as available or Sending")
            return
        }
        #expect(!reason.isEmpty)
        #expect(fixture.store.calls.contains { if case .interrupt = $0 { true } else { false } })
        let turn = try #require(fixture.session.turns.first)
        #expect(await fixture.session.requestRetry(turnID: turn.id) == .refused)
        await transport.resumeNext(with: Self.successResponse)
        await Self.yieldForWork()
        #expect(!fixture.store.calls.contains { if case .complete = $0 { true } else { false } })
    }

    /// R17. Production edit that makes this fail: collapse timeout, offline,
    /// and TLS failures into an unbounded error, retry automatically, or
    /// erase the stored user turn.
    @Test(arguments: [
        (urlError: URLError.Code.notConnectedToInternet, failure: APIChatFailureCode.offline),
        (urlError: URLError.Code.timedOut, failure: APIChatFailureCode.timeout),
        (urlError: URLError.Code.secureConnectionFailed, failure: APIChatFailureCode.tlsFailure),
    ])
    func boundedTransportFailureMarksTheSameTurnFailedWithoutAutomaticRetry(
        urlError: URLError.Code,
        failure: APIChatFailureCode
    ) async throws {
        let transport = RecordingAPIChatTransport(urlError: urlError)
        let fixture = try Self.fixture(transport: transport)
        await fixture.session.requestSend(text: "keep this exact text")
        await Self.yieldForWork()

        #expect(await transport.callCount() == 1)
        #expect(fixture.store.turns.first?.userText == "keep this exact text")
        #expect(fixture.store.calls.contains { call in
            if case .fail(_, let code) = call { code == failure } else { false }
        })
    }

    /// Amendment 9 A9-R2. Production edit that makes this fail: swallow a
    /// `failTurn` write error, mutate the pending turn to Failed in memory,
    /// or permit Retry to issue a second request without a durable failure.
    @Test func failedTransportWhoseFailureWriteThrowsBecomesUnavailableAndIsNotRetryable() async throws {
        let transport = RecordingAPIChatTransport(urlError: .timedOut)
        let fixture = try Self.fixture(transport: transport)
        fixture.store.failTurnError = SessionFixtureError.storeWrite

        #expect(await fixture.session.requestSend(text: "durable pending") == .started)
        await Self.yieldForWork()

        let turn = try #require(fixture.session.turns.first, "premise: Send created the pending turn")
        #expect(await transport.callCount() == 1)
        #expect(fixture.store.calls.contains(.fail(turn.id, .timeout)))
        #expect(turn.state == .pending)
        #expect(fixture.session.state == .unavailable("Could not save the request failure. Reopen the conversation to recover its last turn."))
        #expect(await fixture.session.requestRetry(turnID: turn.id) == .refused)
        #expect(await transport.callCount() == 1)
    }

    /// Amendment 9 A9-R2 durable proof and A9-R1 permit. Production edit
    /// that makes this fail: claim an uncommitted transport failure in memory,
    /// recover a durable pending row as Ready/Failed, or resend on reopen
    /// before the user explicitly chooses Retry.
    @Test func failedTransportWriteErrorLeavesRealRowPendingUntilRelaunchRecovery() async throws {
        let directory = TestScratch.root
            .appendingPathComponent("api-chat-failure-write-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try KlassTermDatabase.open(
            fileURL: directory.appendingPathComponent("klassterm.sqlite"),
            legacyRegistryURL: nil
        )
        let workstreamStore = GRDBWorkstreamStore(queue: database.queue)
        let providerStore = GRDBAIProviderStore(queue: database.queue)
        let durableStore = GRDBAPIChatStore(queue: database.queue)
        let workstream = try workstreamStore.createWorkstream(name: "Failure recovery")
        let provider = Self.makeProvider()
        try providerStore.insert(provider)
        let pane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/private/failure-recovery",
            displayName: "Failure recovery",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let chat = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        try workstreamStore.insertAPIChatPane(pane: pane, chat: chat)
        let providers = AIProviderRegistry(store: providerStore, secureStore: InMemorySecureValueStore())
        providers.load()
        let failingStore = FailTurnAPIChatStore(base: durableStore)
        let transport = RecordingAPIChatTransport(urlError: .timedOut)
        let firstSession = APIChatSession(
            pane: pane,
            record: chat,
            turns: [],
            providers: providers,
            store: failingStore,
            client: APIChatClient(transport: transport)
        )

        #expect(await firstSession.requestSend(text: "possibly billed") == .started)
        await Self.yieldForWork()

        let firstTurn = try #require(firstSession.turns.first, "premise: the first session created a turn")
        let failureAttempt = try #require(failingStore.failedTurnAttempts.first)
        #expect(failingStore.failedTurnAttempts.count == 1)
        #expect(failureAttempt.0 == firstTurn.id)
        #expect(failureAttempt.1 == .timeout)
        #expect(firstTurn.state == .pending)
        #expect(firstSession.state == .unavailable("Could not save the request failure. Reopen the conversation to recover its last turn."))
        let stillPending = try #require(try durableStore.loadTurns(paneID: pane.id).first)
        #expect(stillPending.id == firstTurn.id)
        #expect(stillPending.state == .pending)
        #expect(await transport.callCount() == 1)

        try durableStore.recoverInterruptedTurns()
        let recoveredTurns = try durableStore.loadTurns(paneID: pane.id)
        let recovered = try #require(recoveredTurns.first)
        #expect(recovered.id == firstTurn.id)
        #expect(recovered.state == .interrupted)
        #expect(recovered.failureCode == .interrupted)
        let reopened = APIChatSession(
            pane: pane,
            record: try #require(try durableStore.loadPane(id: pane.id)),
            turns: recoveredTurns,
            providers: providers,
            store: durableStore,
            client: APIChatClient(transport: transport)
        )
        #expect(reopened.state == .interrupted(firstTurn.id))
        #expect(await transport.callCount() == 1, "reopen must not issue a request")

        #expect(await reopened.requestRetry(turnID: firstTurn.id) == .started)
        await Self.yieldForWork()
        #expect(await transport.callCount() == 2)
        let durablyFailed = try #require(try durableStore.loadTurns(paneID: pane.id).first)
        #expect(durablyFailed.state == .failed)
        #expect(durablyFailed.failureCode == .timeout)
    }

    /// R4/R5. Production edit that makes this fail: report 401/403 as an
    /// ordinary remote error, erase the user turn, or retry automatically.
    @Test func rejectedCredentialFailsTheExistingTurnWithoutHiddenResend() async throws {
        for status in [401, 403] {
            let response = APIChatHTTPResponse(statusCode: status, data: Data("private error body".utf8))
            let transport = RecordingAPIChatTransport(response: response)
            let fixture = try Self.fixture(transport: transport)
            await fixture.session.requestSend(text: "preserve me")
            await Self.yieldForWork()
            #expect(await transport.callCount() == 1)
            #expect(fixture.store.turns.first?.userText == "preserve me")
            #expect(fixture.store.calls.contains { call in
                if case .fail(_, .credentialRejected) = call { true } else { false }
            })
        }
    }

    /// R9. Production edit that makes this fail: truncate history or retry a
    /// provider context-limit response instead of failing the same turn.
    @Test func remoteContextLimitFailsTheExistingTurnWithoutTruncation() async throws {
        let response = APIChatHTTPResponse(statusCode: 413, data: Data("too large".utf8))
        let transport = RecordingAPIChatTransport(response: response)
        let prior = Self.turn(state: .complete, failure: nil)
        let fixture = try Self.fixture(turns: [prior], transport: transport)
        await fixture.session.requestSend(text: "new message")
        await Self.yieldForWork()
        #expect(await transport.callCount() == 1)
        #expect(fixture.store.turns.first?.id == prior.id, "premise: prior history remains")
        #expect(fixture.store.calls.contains { call in
            if case .fail(_, .contextTooLarge) = call { true } else { false }
        })
    }

    /// R19. Production edit that makes this fail: commit partial assistant
    /// text after the receive cap cancels the request.
    @Test func oversizedResponseFailsWithoutACompletionWrite() async throws {
        let transport = RecordingAPIChatTransport(transportError: .responseTooLarge)
        let fixture = try Self.fixture(transport: transport)
        await fixture.session.requestSend(text: "hello")
        await Self.yieldForWork()
        #expect(await transport.callCount() == 1)
        #expect(!fixture.store.calls.contains { if case .complete = $0 { true } else { false } })
        #expect(fixture.store.calls.contains { call in
            if case .fail(_, .responseTooLarge) = call { true } else { false }
        })
    }

    /// SP18. Production edit that makes this fail: create a new turn
    /// on retry instead of changing the latest failed row to pending.
    @Test func retryReusesTheFailedTurn() async throws {
        let failed = Self.turn(state: .failed, failure: .timeout)
        let fixture = try Self.fixture(turns: [failed])
        await fixture.session.requestRetry(turnID: failed.id)
        await Self.yieldForWork()

        #expect(fixture.store.calls.contains { call in
            if case .retry(let id) = call { id == failed.id } else { false }
        })
        #expect(!fixture.store.calls.contains { if case .create = $0 { true } else { false } })
        #expect(await fixture.transport.callCount() == 1)
    }

    /// Falsifier BLIND-3: an older failed turn cannot be retried after a
    /// later complete turn. Production edit that makes this fail: remove
    /// both latest-turn guards from the session Retry path.
    @Test func retryRefusesAnOlderFailedTurnAfterLaterConversationHistory() async throws {
        let older = Self.turn(state: .failed, failure: .timeout)
        let later = APIChatTurnRecord(
            paneId: older.paneId, ordinal: 1, userText: "later question",
            assistantText: "response", assistantBytes: 8, state: .complete,
            providerNameAtSend: "Provider", modelAtSend: "model"
        )
        let fixture = try Self.fixture(turns: [older, later])
        #expect(fixture.session.turns.count == 2)
        #expect(fixture.session.turns.last?.state == .complete)

        #expect(await fixture.session.requestRetry(turnID: older.id) == .refused)
        #expect(!fixture.store.calls.contains(.retry(older.id)))
        #expect(await fixture.transport.callCount() == 0)
    }

    /// R17 / SP18. Production edit that makes this fail: leave Retry gated
    /// to `.ready` after a live request sets `.failed`, insert a replacement
    /// user turn, or omit the second explicit network attempt.
    @Test func liveSendFailureCanRetryTheSameTurnExactlyOnce() async throws {
        let fixture = try Self.fixture(suspending: true)
        let transport = try #require(fixture.suspendingTransport)
        await fixture.session.requestSend(text: "preserve this user turn")
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 1, "premise: the live send reached transport")
        let originalTurn = try #require(fixture.store.turns.first, "premise: the pending turn committed before transport")

        await transport.failNext(with: URLError(.timedOut))
        await Self.yieldForWork()
        guard case .failed(let failedID, .timeout) = fixture.session.state else {
            Issue.record("premise: live timeout should leave the session failed, got \(fixture.session.state)")
            return
        }
        #expect(failedID == originalTurn.id)
        #expect(fixture.store.calls.contains(.fail(originalTurn.id, .timeout)))

        await fixture.session.requestRetry(turnID: originalTurn.id)
        await Self.yieldForWork()
        let callsAfterRetry = await transport.recordedCalls()
        #expect(fixture.store.calls.contains(.retry(originalTurn.id)))
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
        #expect(callsAfterRetry.count == 2)

        if callsAfterRetry.count == 2 {
            await transport.resumeNext(with: Self.successResponse)
            await Self.yieldForWork()
            #expect(fixture.store.turns.count == 1)
            #expect(fixture.store.calls.contains(.complete(originalTurn.id, "answer")))
            #expect(fixture.session.state == .ready)
        }
    }

    /// Read-only recovery contract. Production edit that makes this fail:
    /// omit the read-only guard from Retry and allow a persisted failed turn
    /// to enter the store or transport while chat storage is degraded.
    @Test func retryRefusesStoreAndNetworkWhileTheChatStoreIsReadOnly() async throws {
        let failed = Self.turn(state: .failed, failure: .timeout)
        let fixture = try Self.fixture(turns: [failed])
        fixture.store.isReadOnly = true
        #expect(fixture.store.turns.first?.state == .failed, "premise: a retryable failed turn exists")

        await fixture.session.requestRetry(turnID: failed.id)
        await Self.yieldForWork()

        #expect(!fixture.store.calls.contains { if case .retry = $0 { true } else { false } })
        #expect(await fixture.transport.callCount() == 0)
        #expect(fixture.store.turns.first?.state == .failed)
    }

    /// R9 / R28. Production edit that makes this fail: refuse selection
    /// repair while a live request is `.failed`, keep the old provider or
    /// model in memory, or snapshot those old values when Retry reuses the
    /// failed turn.
    @Test func failedLiveSendCanPersistNewSelectionThenRetryTheSameTurnWithTheNewModel() async throws {
        let originalProvider = Self.makeProvider(baseURL: AIProviderPreset.openAIBaseURL)
        let replacementProvider = Self.makeProvider(baseURL: AIProviderPreset.openAIBaseURL)
        let fixture = try Self.fixture(
            provider: originalProvider,
            additionalProviders: [replacementProvider],
            suspending: true,
            selectedModel: "old-pane-model"
        )
        let transport = try #require(fixture.suspendingTransport)
        await fixture.session.requestSend(text: "preserve this turn")
        await Self.yieldForWork()
        try #require(await transport.recordedCalls().count == 1, "premise: the original selection reached transport")
        let failedTurn = try #require(fixture.session.turns.first, "premise: the original turn was inserted")

        await transport.failNext(with: URLError(.timedOut))
        await Self.yieldForWork()
        guard case .failed(let failedID, .timeout) = fixture.session.state else {
            Issue.record("premise: the live request did not enter the failed state")
            return
        }
        try #require(failedID == failedTurn.id, "premise: the live failure names the inserted turn")

        let updateResult = fixture.session.requestSelectionUpdate(APIChatSelectionUpdate(
            providerID: replacementProvider.id,
            model: "replacement-model",
            systemPrompt: "replacement system"
        ))
        guard case .confirmationRequired(let promptChangeID) = updateResult else {
            Issue.record("changing prompt after a durable turn must request confirmation")
            return
        }
        #expect(fixture.session.confirmSystemPromptChange(id: promptChangeID))
        #expect(fixture.store.calls.contains(.updateSelection(
            fixture.session.id,
            replacementProvider.id,
            "replacement-model",
            "replacement system"
        )))
        #expect(fixture.session.record.providerId == replacementProvider.id)
        #expect(fixture.session.record.model == "replacement-model")

        await fixture.session.requestRetry(turnID: failedTurn.id)
        await Self.yieldForWork()
        let requests = await transport.recordedCalls()
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
        #expect(fixture.store.calls.contains(.retry(failedTurn.id)))
        #expect(requests.count == 2)
        let retryRequest = try #require(requests.last?.request, "Retry did not issue its request")
        #expect(retryRequest.url?.host == "api.openai.com")
        let retryBody = try #require(retryRequest.httpBody)
        let retryJSON = try #require(String(data: retryBody, encoding: .utf8))
        #expect(retryJSON.contains("replacement-model"))
        #expect(!retryJSON.contains("old-pane-model"))
        #expect(fixture.session.turns.first?.providerIdAtSend == replacementProvider.id.uuidString.lowercased())
        #expect(fixture.session.turns.first?.modelAtSend == "replacement-model")

        if requests.count == 2 {
            await transport.resumeNext(with: Self.successResponse)
            await Self.yieldForWork()
        }
    }

    /// Model-selection bounds and their permit. Production edit that makes
    /// this fail: persist an empty model, count Characters instead of UTF-8
    /// bytes, accept byte 257, or reject the literal 256-byte boundary.
    @Test func selectionModelRequiresOneThroughTwoHundredFiftySixUTF8BytesBeforeStoreUpdate() throws {
        let byteLimit = 256
        let atLimit = String(repeating: "a", count: byteLimit)
        let overByOne = atLimit + "b"
        let multibyteWithSameCharacterCount = String(repeating: "é", count: byteLimit)
        #expect(atLimit.utf8.count == 256)
        #expect(overByOne.utf8.count == 257)
        #expect(multibyteWithSameCharacterCount.count == atLimit.count, "premise: character counts are equal")
        #expect(multibyteWithSameCharacterCount.utf8.count == 512)

        let permitted = try Self.fixture()
        permitted.session.updateSelection(
            providerID: permitted.session.record.providerId,
            model: atLimit,
            systemPrompt: nil
        )
        #expect(permitted.store.calls.contains(.updateSelection(permitted.session.id, permitted.session.record.providerId, atLimit, nil)))
        #expect(permitted.session.record.model == atLimit)

        for refusedModel in ["", overByOne, multibyteWithSameCharacterCount] {
            let refused = try Self.fixture()
            let original = refused.session.record
            refused.session.updateSelection(
                providerID: original.providerId,
                model: refusedModel,
                systemPrompt: original.systemPrompt
            )
            #expect(!refused.store.calls.contains { if case .updateSelection = $0 { true } else { false } })
            #expect(refused.session.record == original)
        }
    }

    /// Amendment 9 A9-R12 session reader. Production edit that makes this
    /// fail: change `update.systemPrompt?.utf8.count` to `.count` in
    /// `APIChatSession.requestSelectionUpdate`.
    @Test func selectionUpdateUsesUTF8SystemPromptLimitBeforeStoreUpdate() throws {
        let asciiExact = String(repeating: "s", count: APIChatLimits.systemPromptBytes)
        let multibyteSameCharacters = String(repeating: "é", count: APIChatLimits.systemPromptBytes)
        try #require(asciiExact.count == APIChatLimits.systemPromptBytes)
        try #require(asciiExact.utf8.count == APIChatLimits.systemPromptBytes)
        try #require(multibyteSameCharacters.count == APIChatLimits.systemPromptBytes)
        try #require(multibyteSameCharacters.utf8.count == APIChatLimits.systemPromptBytes * 2)

        let permitted = try Self.fixture()
        let saved = permitted.session.requestSelectionUpdate(APIChatSelectionUpdate(
            providerID: permitted.session.record.providerId,
            model: "model",
            systemPrompt: asciiExact
        ))
        #expect(saved == .saved)
        #expect(permitted.store.calls.filter { if case .updateSelection = $0 { true } else { false } }.count == 1)
        #expect(permitted.session.record.systemPrompt?.utf8.count == APIChatLimits.systemPromptBytes)
        #expect(permitted.session.record.systemPrompt?.utf8.elementsEqual(asciiExact.utf8) == true)

        let refused = try Self.fixture()
        let original = refused.session.record
        let result = refused.session.requestSelectionUpdate(APIChatSelectionUpdate(
            providerID: original.providerId,
            model: original.model,
            systemPrompt: multibyteSameCharacters
        ))
        #expect(result == .refused)
        #expect(refused.store.calls.filter { if case .updateSelection = $0 { true } else { false } }.isEmpty)
        #expect(refused.session.record.systemPrompt == original.systemPrompt)
    }

    /// C9/C11/C19 and DC-SP3/DC-SP4/DC-SP5. Production edit that makes this
    /// fail: read a custom-origin credential, create a turn, or call the
    /// transport before confirmation; or leave the token reusable afterward.
    @Test func customSendRequiresOneShotConsentBeforeKeyStoreAndNetwork() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "custom-key"])

        let result = await fixture.session.requestSend(text: "sensitive message")
        guard case .consentRequired(let consent) = result else {
            Issue.record("expected custom Send to request destination consent, got \(result)")
            return
        }
        #expect(consent.origin.displayName == "https://custom.example")
        #expect(consent.payloadClass == .conversationHistoryAndConfiguredCredential)
        #expect(fixture.session.pendingDestinationConsent == consent)
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.store.calls.isEmpty)
        #expect(await fixture.transport.callCount() == 0)

        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .started)
        await Self.yieldForWork()
        #expect(fixture.secure.reads.count == 1)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
        #expect(await fixture.transport.callCount() == 1)
        #expect(fixture.session.pendingDestinationConsent == nil)

        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .refused)
        await Self.yieldForWork()
        #expect(fixture.secure.reads.count == 1)
        #expect(await fixture.transport.callCount() == 1)
    }

    /// C10. Production edit that makes this fail: decline a custom Send but
    /// lose its message/history, read a key, write a pending turn, or permit
    /// the declined token to start later.
    @Test func decliningCustomSendConsentLeavesEverySensitiveOperationUntouched() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "custom-key"])
        let turnsBefore = fixture.session.turns
        guard case .consentRequired(let consent) = await fixture.session.requestSend(text: "keep in composer") else {
            Issue.record("expected custom Send consent")
            return
        }

        fixture.session.declineDestinationConsent(id: consent.id)
        #expect(fixture.session.pendingDestinationConsent == nil)
        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .refused)
        await Self.yieldForWork()
        #expect(fixture.session.turns == turnsBefore)
        #expect(fixture.session.state == .ready)
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.store.calls.isEmpty)
        #expect(await fixture.transport.callCount() == 0)
    }

    /// C12. Production edit that makes this fail: retry a custom-origin turn
    /// without fresh consent, insert a second user turn, or read the key
    /// before confirmation.
    @Test func customRetryRequiresFreshConsentThenReusesTheFailedTurn() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let failed = Self.turn(state: .failed, failure: .timeout)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "custom-key"], turns: [failed])

        guard case .consentRequired(let consent) = await fixture.session.requestRetry(turnID: failed.id) else {
            Issue.record("expected custom Retry consent")
            return
        }
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.store.calls.isEmpty)
        #expect(await fixture.transport.callCount() == 0)

        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .started)
        await Self.yieldForWork()
        #expect(fixture.secure.reads.count == 1)
        #expect(fixture.store.calls.contains(.retry(failed.id)))
        #expect(!fixture.store.calls.contains { if case .create = $0 { true } else { false } })
        #expect(await fixture.transport.callCount() == 1)
        #expect(fixture.session.turns.count == 1)
    }

    /// Review finding 34 (Codex 15; session half). Which consent prompt the
    /// pane shows is keyed on `pendingConsentIsForRetry`, so the flag must be
    /// true exactly while a retry consent is pending and false for a send
    /// consent, and a confirm or decline must reset it. Expected values are
    /// the two request kinds themselves. Production edit that makes this
    /// fail: invert the property, derive it from the turn count or the draft,
    /// return a constant, or leave `pendingDestinationAction` set after a
    /// confirm or decline.
    @Test func pendingConsentIsForRetryTracksTheRequestKindAndResetsOnConfirmAndDecline() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let failed = Self.turn(state: .failed, failure: .timeout)

        let retrying = try Self.fixture(provider: provider, secrets: [account: "custom-key"], turns: [failed])
        try #require(!retrying.session.pendingConsentIsForRetry, "premise: nothing is pending before the request")
        guard case .consentRequired(let retryConsent) = await retrying.session.requestRetry(turnID: failed.id) else {
            Issue.record("expected custom Retry consent")
            return
        }
        #expect(retrying.session.pendingConsentIsForRetry, "a pending retry consent is for a retry")
        retrying.session.declineDestinationConsent(id: retryConsent.id)
        #expect(!retrying.session.pendingConsentIsForRetry, "declining resets the flag")
        guard case .consentRequired(let secondRetry) = await retrying.session.requestRetry(turnID: failed.id) else {
            Issue.record("expected a second custom Retry consent")
            return
        }
        try #require(retrying.session.pendingConsentIsForRetry, "premise: the second retry consent is pending")
        #expect(await retrying.session.confirmDestinationConsent(id: secondRetry.id) == .started)
        #expect(!retrying.session.pendingConsentIsForRetry, "confirming resets the flag")

        let sending = try Self.fixture(provider: provider, secrets: [account: "custom-key"])
        guard case .consentRequired(let sendConsent) = await sending.session.requestSend(text: "new text") else {
            Issue.record("expected custom Send consent")
            return
        }
        #expect(!sending.session.pendingConsentIsForRetry, "permit: a pending send consent is not for a retry")
        sending.session.declineDestinationConsent(id: sendConsent.id)
        guard case .consentRequired(let secondSend) = await sending.session.requestSend(text: "new text") else {
            Issue.record("expected a second custom Send consent")
            return
        }
        #expect(!sending.session.pendingConsentIsForRetry)
        #expect(await sending.session.confirmDestinationConsent(id: secondSend.id) == .started)
        #expect(!sending.session.pendingConsentIsForRetry, "permit: the flag stays false after a send confirms")
        await Self.yieldForWork()

        // Finding 54: a send consent in a conversation that already has
        // history is still a send, so the flag must not be derived from the
        // turn count.
        let earlier = Self.turn(state: .complete, failure: nil)
        let withHistory = try Self.fixture(provider: provider, secrets: [account: "custom-key"], turns: [earlier])
        try #require(withHistory.session.turns.count == 1, "premise: the conversation already has a turn")
        guard case .consentRequired = await withHistory.session.requestSend(text: "follow-up") else {
            Issue.record("expected custom Send consent in a conversation with history")
            return
        }
        #expect(!withHistory.session.pendingConsentIsForRetry, "a send consent after history is not a retry consent")
    }

    /// Review finding 39 (Codex 11). A pending custom-destination consent
    /// belongs to the provider it was offered for. Changing the
    /// conversation's provider selection must withdraw it, so the old prompt
    /// is gone and the draft it locked is editable again, with the draft kept.
    /// The paired positive changes only the model of the same provider and
    /// leaves the consent pending (the consent does not cover the model).
    /// Production edit that makes this fail: do not withdraw the pending
    /// consent in `persistSelection` when the provider id changes (current
    /// code), or withdraw it for a model-only change.
    @Test func changingTheProviderSelectionWithdrawsAPendingSendConsentAndUnlocksTheDraft() async throws {
        let first = Self.makeProvider(baseURL: "https://custom.example/v1")
        let second = Self.makeProvider(baseURL: "https://other.example/v1")
        try #require(first.id != second.id, "premise: two distinct providers")
        let secrets = [AIProviderRegistry.account(for: first.id): "k1", AIProviderRegistry.account(for: second.id): "k2"]

        let withdrawn = try Self.fixture(provider: first, additionalProviders: [second], secrets: secrets)
        withdrawn.session.composer.text = "keep this draft"
        guard case .consentRequired(let consent)? = await withdrawn.session.submitComposer() else {
            Issue.record("expected the composer send to ask for consent")
            return
        }
        try #require(withdrawn.session.pendingDestinationConsent == consent, "premise: the consent is pending")
        try #require(withdrawn.session.composer.locksDraftForPendingSend, "premise: the pending send locks the draft")
        try #require(withdrawn.session.record.providerId == first.id, "premise: the first provider is selected")

        let result = withdrawn.session.requestSelectionUpdate(
            APIChatSelectionUpdate(providerID: second.id, model: "pane-model", systemPrompt: nil)
        )
        try #require(result == .saved, "premise: the provider change is saved")
        try #require(withdrawn.session.record.providerId == second.id, "premise: the second provider is now selected")

        #expect(withdrawn.session.pendingDestinationConsent == nil, "the consent for the old provider is withdrawn")
        #expect(!withdrawn.session.composer.locksDraftForPendingSend, "the draft is editable again")
        #expect(withdrawn.session.composer.text == "keep this draft", "the draft is kept")
        #expect(await withdrawn.session.confirmDestinationConsent(id: consent.id) == .refused, "the old consent cannot be confirmed")
        #expect(await withdrawn.transport.callCount() == 0)
        #expect(withdrawn.secure.reads.isEmpty)

        let kept = try Self.fixture(provider: first, additionalProviders: [second], secrets: secrets)
        kept.session.composer.text = "keep this draft"
        guard case .consentRequired(let keptConsent)? = await kept.session.submitComposer() else {
            Issue.record("expected the composer send to ask for consent")
            return
        }
        let modelOnly = kept.session.requestSelectionUpdate(
            APIChatSelectionUpdate(providerID: first.id, model: "another-model", systemPrompt: nil)
        )
        try #require(modelOnly == .saved, "premise: the model change is saved")
        #expect(kept.session.pendingDestinationConsent == keptConsent, "permit: a model-only change leaves the consent pending")
        #expect(kept.session.composer.locksDraftForPendingSend, "permit: and the draft stays locked")
    }

    /// C20 / DC-SP13. Production edit that makes this fail: treat loopback as
    /// official and send before consent, or require a credential after the
    /// user confirms a keyless LM Studio destination.
    @Test func keylessLoopbackStillRequiresConversationConsentThenSendsWithoutAuthorization() async throws {
        let provider = Self.makeProvider(baseURL: AIProviderPreset.lmStudioBaseURL)
        let fixture = try Self.fixture(provider: provider)
        guard case .consentRequired(let consent) = await fixture.session.requestSend(text: "local message") else {
            Issue.record("expected loopback consent")
            return
        }
        #expect(consent.origin.displayName == "http://localhost:1234")
        #expect(fixture.secure.reads.isEmpty)
        #expect(await fixture.transport.callCount() == 0)

        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .started)
        await Self.yieldForWork()
        let request = try #require(await fixture.transport.recordedRequests().first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
    }

    /// C14/C15 and the C13 rename permit. Production edit that makes this
    /// fail: compare consent by provider identity alone, read a key after an
    /// origin/enable change, or invalidate consent merely because the same
    /// destination's provider was renamed.
    @Test func consentRevalidatesDestinationAndEnablementButNotProviderName() async throws {
        let provider = Self.makeProvider(baseURL: "https://origin-a.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)

        let invalidated = try Self.fixture(provider: provider, secrets: [account: "key"])
        guard case .consentRequired(let staleConsent) = await invalidated.session.requestSend(text: "blocked") else {
            Issue.record("expected custom consent before origin edit")
            return
        }
        let moved = AIProviderDraft(
            name: "Moved",
            kind: .openAICompatible,
            baseURL: "https://origin-b.example/v1",
            defaultModel: provider.defaultModel
        )
        guard case .saved(let movedProvider) = invalidated.providers.update(id: provider.id, draft: moved) else {
            Issue.record("premise: origin edit did not save")
            return
        }
        #expect(movedProvider.id == provider.id)
        #expect(await invalidated.session.confirmDestinationConsent(id: staleConsent.id) == .refused)
        await Self.yieldForWork()
        #expect(invalidated.secure.reads.isEmpty)
        #expect(invalidated.store.calls.isEmpty)
        #expect(await invalidated.transport.callCount() == 0)

        let renamed = try Self.fixture(provider: provider, secrets: [account: "key"])
        guard case .consentRequired(let validConsent) = await renamed.session.requestSend(text: "permitted") else {
            Issue.record("expected custom consent before rename")
            return
        }
        let sameDestination = AIProviderDraft(
            name: "Renamed Only",
            kind: .openAICompatible,
            baseURL: provider.baseURL,
            defaultModel: provider.defaultModel
        )
        guard case .saved(let renamedProvider) = renamed.providers.update(id: provider.id, draft: sameDestination) else {
            Issue.record("premise: rename did not save")
            return
        }
        #expect(renamedProvider.id == provider.id)
        #expect(await renamed.session.confirmDestinationConsent(id: validConsent.id) == .started)
        await Self.yieldForWork()
        #expect(renamed.secure.reads.count == 1)
        #expect(await renamed.transport.callCount() == 1)
    }

    /// C14. Production edit that makes this fail: authorize a consent token
    /// after its provider was disabled or deleted, or resolve that provider's
    /// key before rechecking its current availability.
    @Test func disablingOrDeletingProviderInvalidatesPendingConsentBeforeCredentialRead() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "key"])
        guard case .consentRequired(let consent) = await fixture.session.requestSend(text: "blocked") else {
            Issue.record("expected custom consent before disabling the provider")
            return
        }

        guard case .saved(let disabled) = fixture.providers.setEnabled(id: provider.id, false) else {
            Issue.record("premise: disabling the provider did not save")
            return
        }
        try #require(!disabled.isEnabled, "premise: the provider is disabled")
        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .refused)
        await Self.yieldForWork()
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.store.calls.isEmpty)
        #expect(await fixture.transport.callCount() == 0)

        let deleted = try Self.fixture(provider: provider, secrets: [account: "key"])
        guard case .consentRequired(let deletedConsent) = await deleted.session.requestSend(text: "also blocked") else {
            Issue.record("expected custom consent before deleting the provider")
            return
        }
        guard case .saved = deleted.providers.remove(id: provider.id) else {
            Issue.record("premise: deleting the provider did not save")
            return
        }
        try #require(deleted.providers.providers.allSatisfy { $0.id != provider.id }, "premise: the provider is absent")
        #expect(await deleted.session.confirmDestinationConsent(id: deletedConsent.id) == .refused)
        await Self.yieldForWork()
        #expect(deleted.secure.reads.isEmpty)
        #expect(deleted.store.calls.isEmpty)
        #expect(await deleted.transport.callCount() == 0)
    }

    /// C16 / DC-SP6. Production edit that makes this fail: capture a key in
    /// the consent value, read the old key before confirmation, or snapshot
    /// the old key after a same-origin replacement.
    @Test func confirmationReadsTheCurrentKeyAfterSameOriginReplacement() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "old-key"])
        guard case .consentRequired(let consent) = await fixture.session.requestSend(text: "current key") else {
            Issue.record("expected custom consent before replacing the credential")
            return
        }
        #expect(fixture.secure.reads.isEmpty)

        let replacement = AIProviderDraft(
            name: provider.name,
            kind: provider.kind,
            baseURL: provider.baseURL,
            defaultModel: provider.defaultModel,
            replacementCredential: "new-key"
        )
        guard case .saved = fixture.providers.update(id: provider.id, draft: replacement) else {
            Issue.record("premise: same-origin credential replacement did not save")
            return
        }
        try #require(fixture.secure.writes.last?.value == "new-key", "premise: the replacement key reached secure storage")
        #expect(fixture.secure.reads.isEmpty)

        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .started)
        await Self.yieldForWork()
        let request = try #require(await fixture.transport.recordedRequests().first)
        #expect(fixture.secure.reads.count == 1)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer new-key")
        #expect(request.value(forHTTPHeaderField: "Authorization") != "Bearer old-key")
    }

    /// C17. Production edit that makes this fail: retain consent when the
    /// workspace's close/delete lifecycle calls `cancel()`, or let a late
    /// confirmation read a key, write a turn, or enter the transport.
    @Test func lifecycleCancellationInvalidatesPendingConsentAndRejectsLateConfirmation() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "key"])
        guard case .consentRequired(let consent) = await fixture.session.requestSend(text: "close me") else {
            Issue.record("expected custom consent before the lifecycle transition")
            return
        }

        fixture.session.cancel()
        #expect(fixture.session.state == .ready)
        #expect(fixture.session.pendingDestinationConsent == nil)
        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .refused)
        await Self.yieldForWork()
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.store.calls.isEmpty)
        #expect(await fixture.transport.callCount() == 0)
    }

    /// C18. Production edit that makes this fail: persist a consent token in
    /// the chat store or restore it from the same pane and durable history
    /// into a new session instance.
    @Test func destinationConsentIsAbsentFromARecreatedSession() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let original = try Self.fixture(provider: provider, secrets: [account: "key"])
        guard case .consentRequired = await original.session.requestSend(text: "do not persist consent") else {
            Issue.record("expected the original custom session to hold consent")
            return
        }
        #expect(original.store.calls.isEmpty, "premise: consent itself did not write durable chat state")

        let recreatedTransport = RecordingAPIChatTransport(response: Self.successResponse)
        let recreated = APIChatSession(
            pane: original.session.pane,
            record: original.session.record,
            turns: original.store.turns,
            providers: original.providers,
            store: original.store,
            client: APIChatClient(transport: recreatedTransport)
        )
        #expect(recreated.id == original.session.id, "premise: restoration used the same pane identity")
        #expect(recreated.pendingDestinationConsent == nil)
        #expect(original.secure.reads.isEmpty)
        #expect(original.store.calls.isEmpty)
        #expect(await recreatedTransport.callCount() == 0)
    }

    /// C19 / DC-SP5. Production edit that makes this fail: consume consent
    /// after starting work, or allow two concurrent confirmations to read the
    /// key, insert turns, or issue requests.
    @Test func concurrentConfirmationsConsumeOneTokenExactlyOnce() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "key"])
        guard case .consentRequired(let consent) = await fixture.session.requestSend(text: "once") else {
            Issue.record("expected custom consent before concurrent confirmation")
            return
        }

        let first = Task { @MainActor in await fixture.session.confirmDestinationConsent(id: consent.id) }
        let second = Task { @MainActor in await fixture.session.confirmDestinationConsent(id: consent.id) }
        let firstResult = await first.value
        let secondResult = await second.value
        let results = [firstResult, secondResult]
        #expect(results.filter { $0 == .started }.count == 1)
        #expect(results.filter { $0 == .refused }.count == 1)
        await Self.yieldForWork()
        #expect(fixture.secure.reads.count == 1)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
        #expect(await fixture.transport.callCount() == 1)
    }

    /// C23 / DC-SP9. Production edit that makes this fail: retry a rejected
    /// credential automatically, create a replacement turn, or fail a row
    /// other than the one authorized by the consumed consent.
    @Test func postConsentCredentialRejectionFailsTheSameTurnWithoutAutomaticRetry() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let rejected = APIChatHTTPResponse(statusCode: 401, data: Data("secret response".utf8))
        let transport = RecordingAPIChatTransport(response: rejected)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "bad-key"], transport: transport)
        guard case .consentRequired(let consent) = await fixture.session.requestSend(text: "one turn") else {
            Issue.record("expected custom consent before the credential-bearing request")
            return
        }

        #expect(await fixture.session.confirmDestinationConsent(id: consent.id) == .started)
        await Self.yieldForWork()
        let failedTurn = try #require(fixture.session.turns.first)
        #expect(fixture.session.turns.count == 1)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
        #expect(fixture.store.calls.contains(.fail(failedTurn.id, .credentialRejected)))
        #expect(fixture.session.state == .failed(failedTurn.id, .credentialRejected))
        #expect(await fixture.transport.callCount() == 1)
    }

    /// C22 and its exact-boundary permit. Production edit that makes this
    /// fail: offer consent before validating the message byte cap, write or
    /// transmit an over-limit message, or reject the exact accepted boundary.
    @Test func customSendValidatesMessageBytesBeforeOfferingConsent() async throws {
        let provider = Self.makeProvider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let exactText = String(repeating: "a", count: 262_144)
        let permitted = try Self.fixture(provider: provider, secrets: [account: "key"])
        #expect(exactText.utf8.count == 262_144, "premise: fixture is the literal accepted byte boundary")
        guard case .consentRequired = await permitted.session.requestSend(text: exactText) else {
            Issue.record("exact-limit custom Send did not offer consent")
            return
        }
        #expect(permitted.secure.reads.isEmpty)
        #expect(permitted.store.calls.isEmpty)
        #expect(await permitted.transport.callCount() == 0)

        let overText = exactText + "b"
        let refused = try Self.fixture(provider: provider, secrets: [account: "key"])
        #expect(overText.utf8.count == 262_145, "premise: fixture is one byte over the cap")
        #expect(await refused.session.requestSend(text: overText) == .refused)
        #expect(refused.session.pendingDestinationConsent == nil)
        #expect(refused.secure.reads.isEmpty)
        #expect(refused.store.calls.isEmpty)
        #expect(await refused.transport.callCount() == 0)
    }

    /// Amendment 8 F1 / R8. Escaping can make a source below 4 MiB exceed
    /// the 4 MiB wire limit. Refusal must happen before the pending row and
    /// before the composer clears, even though the source budget passes.
    @Test func encodedWireOverflowKeepsTheDraftAndCreatesNoTurn() async throws {
        let paneID = PaneID()
        let escapedAssistant = String(repeating: "\u{0001}", count: 200_000)
        let completed = (0..<4).map { ordinal in
            APIChatTurnRecord(
                paneId: paneID,
                ordinal: ordinal,
                userText: "u",
                assistantText: escapedAssistant,
                assistantBytes: escapedAssistant.utf8.count,
                state: .complete,
                providerNameAtSend: "Provider",
                modelAtSend: "model"
            )
        }
        let sourceBytes = completed.reduce(0) { $0 + $1.userText.utf8.count + ($1.assistantText?.utf8.count ?? 0) }
        try #require(sourceBytes < APIChatLimits.requestSourceBytes, "premise: source budget accepts the fixture")
        let fixture = try Self.fixture(turns: completed)
        var composer = APIChatComposerState(text: "new draft")
        let captured = composer.text

        let result = await fixture.session.requestSend(text: captured)
        composer.applySendRequest(capturedText: captured, result: result)

        #expect(result == .refused)
        #expect(composer.text == captured)
        #expect(fixture.session.turns.count == completed.count)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.isEmpty)
        #expect(await fixture.transport.callCount() == 0)
    }

    /// C24 / DC-SP12. Production edit that makes this fail: prompt for the
    /// exact OpenAI origin or leave the official request behind the consent
    /// stub instead of starting its durable send immediately.
    @Test func officialSendStartsDirectlyWithoutCustomConsent() async throws {
        let provider = Self.makeProvider(baseURL: AIProviderPreset.openAIBaseURL)
        let fixture = try Self.fixture(provider: provider)

        #expect(await fixture.session.requestSend(text: "official message") == .started)
        await Self.yieldForWork()
        #expect(fixture.session.pendingDestinationConsent == nil)
        #expect(fixture.store.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
        #expect(await fixture.transport.callCount() == 1)
    }

    /// R10 / SP5 / SP6 / RF4. Production edit that makes this fail: resolve
    /// URL, credential, or default model again after the request has begun.
    @Test func providerEditDuringSendCannotMixFieldsIntoTheInFlightSnapshot() async throws {
        let provider = Self.makeProvider(defaultModel: "provider-default-old")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = try Self.fixture(provider: provider, secrets: [account: "old-key"], suspending: true, selectedModel: "pane-model")
        let suspending = try #require(fixture.suspendingTransport)
        await fixture.session.requestSend(text: "first")
        await Self.yieldForWork()
        let firstRequest = try #require(await suspending.recordedCalls().first?.request, "premise: the first request is in flight")

        let edited = AIProviderDraft(
            name: "Provider New",
            kind: .openAICompatible,
            baseURL: "https://new.example/v1",
            defaultModel: "provider-default-new",
            replacementCredential: "new-key"
        )
        _ = fixture.providers.update(id: provider.id, draft: edited)
        #expect(firstRequest.url?.host == "api.openai.com")
        #expect(firstRequest.value(forHTTPHeaderField: "Authorization") == "Bearer old-key")
        let firstBody = try #require(firstRequest.httpBody)
        #expect(String(data: firstBody, encoding: .utf8)?.contains("pane-model") == true)
        #expect(String(data: firstBody, encoding: .utf8)?.contains("provider-default-old") == false)
    }

    /// R11 / RF5. Production edit that makes this fail: cascade the pane or
    /// history when its provider is deleted, or let the next send reuse it.
    @Test func providerDeleteDuringSendAllowsOnlyTheAlreadySentTurnToFinish() async throws {
        let provider = Self.makeProvider()
        let fixture = try Self.fixture(provider: provider, suspending: true)
        let suspending = try #require(fixture.suspendingTransport)
        await fixture.session.requestSend(text: "already sent")
        await Self.yieldForWork()
        try #require(await suspending.recordedCalls().count == 1, "premise: the first request is in flight")
        _ = fixture.providers.remove(id: provider.id)
        await suspending.resumeNext(with: Self.successResponse)
        await Self.yieldForWork()
        let callsAfterFirst = await suspending.recordedCalls().count
        await fixture.session.requestSend(text: "must block")
        await Self.yieldForWork()
        #expect(await suspending.recordedCalls().count == callsAfterFirst)
        #expect(fixture.store.turns.first?.userText == "already sent")
    }

    private enum SessionFixtureError: Error { case storeWrite }

    private struct Fixture {
        let session: APIChatSession
        let providers: AIProviderRegistry
        let providerStore: SessionProviderStore
        let secure: RecordingSecureValueStore
        let store: FakeAPIChatStore
        let transport: RecordingAPIChatTransport
        let suspendingTransport: SuspendingAPIChatTransport?
    }

    private static let successResponse = APIChatHTTPResponse(
        statusCode: 200,
        data: Data(#"{"choices":[{"message":{"content":"answer"}}]}"#.utf8)
    )

    private static func fixture(
        provider suppliedProvider: AIProviderRecord? = nil,
        additionalProviders: [AIProviderRecord] = [],
        secrets: [String: String] = [:],
        turns: [APIChatTurnRecord] = [],
        suspending: Bool = false,
        selectedModel: String = "pane-model",
        transport suppliedTransport: RecordingAPIChatTransport? = nil
    ) throws -> Fixture {
        let provider = suppliedProvider ?? makeProvider()
        let providerStore = SessionProviderStore(rows: [provider] + additionalProviders)
        let secure = RecordingSecureValueStore(items: secrets)
        let providers = AIProviderRegistry(store: providerStore, secureStore: secure)
        providers.load()
        let paneID = turns.first?.paneId ?? PaneID()
        let pane = PaneRecord(id: paneID, workstreamId: WorkstreamID(), projectId: nil, folderPath: "/private/project-folder", displayName: "Chat", cli: .claude, ordinal: 0)
        let record = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: selectedModel)
        let store = FakeAPIChatStore(pane: record, turns: turns)
        let suspendingTransport = suspending ? SuspendingAPIChatTransport() : nil
        let transport = suppliedTransport ?? RecordingAPIChatTransport(response: successResponse)
        let selectedTransport: any APIChatTransport
        if let suspendingTransport {
            selectedTransport = suspendingTransport
        } else {
            selectedTransport = transport
        }
        let client = APIChatClient(transport: selectedTransport)
        let session = APIChatSession(pane: pane, record: record, turns: turns, providers: providers, store: store, client: client)
        return Fixture(session: session, providers: providers, providerStore: providerStore, secure: secure, store: store, transport: transport, suspendingTransport: suspendingTransport)
    }

    private static func makeProvider(
        kind: AIProviderKind = .openAICompatible,
        baseURL: String = AIProviderPreset.openAIBaseURL,
        defaultModel: String = "provider-default",
        enabled: Bool = true
    ) -> AIProviderRecord {
        AIProviderRecord(name: "Provider Old", kind: kind, baseURL: baseURL, defaultModel: defaultModel, maxOutputTokens: kind == .anthropic ? 4_096 : nil, isEnabled: enabled)
    }

    private static func turn(state: APIChatTurnState, failure: APIChatFailureCode?) -> APIChatTurnRecord {
        let assistantText: String?
        let assistantBytes: Int?
        if state == .complete {
            assistantText = "prior answer"
            assistantBytes = 12
        } else {
            assistantText = nil
            assistantBytes = nil
        }
        return APIChatTurnRecord(
            paneId: PaneID(),
            ordinal: 0,
            userText: "retry",
            assistantText: assistantText,
            assistantBytes: assistantBytes,
            state: state,
            failureCode: failure,
            providerNameAtSend: "Old",
            modelAtSend: "old-model"
        )
    }

    private static func yieldForWork() async {
        for _ in 0..<200 { await Task.yield() }
    }
}

@MainActor
private final class FailTurnAPIChatStore: APIChatStore {
    private enum Failure: Error { case write }
    let base: GRDBAPIChatStore
    private(set) var failedTurnAttempts: [(UUID, APIChatFailureCode)] = []

    init(base: GRDBAPIChatStore) {
        self.base = base
    }

    var isReadOnly: Bool { base.isReadOnly }
    func loadPane(id: PaneID) throws -> APIChatPaneRecord? { try base.loadPane(id: id) }
    func loadTurns(paneID: PaneID) throws -> [APIChatTurnRecord] { try base.loadTurns(paneID: paneID) }
    func recoverInterruptedTurns() throws { try base.recoverInterruptedTurns() }
    func currentHistoryBytes(paneID: PaneID) throws -> Int { try base.currentHistoryBytes(paneID: paneID) }
    func createPendingTurn(_ turn: APIChatTurnRecord) throws -> Int { try base.createPendingTurn(turn) }
    func retryTurn(id: UUID, snapshot: APIChatSendSnapshot) throws -> Int { try base.retryTurn(id: id, snapshot: snapshot) }
    func completeTurn(id: UUID, assistantText: String, completedAt: Date) throws {
        try base.completeTurn(id: id, assistantText: assistantText, completedAt: completedAt)
    }
    func failTurn(id: UUID, code: APIChatFailureCode) throws {
        failedTurnAttempts.append((id, code))
        throw Failure.write
    }
    func interruptTurn(id: UUID) throws { try base.interruptTurn(id: id) }
    func updateSelection(paneID: PaneID, providerID: UUID?, model: String, systemPrompt: String?) throws {
        try base.updateSelection(paneID: paneID, providerID: providerID, model: model, systemPrompt: systemPrompt)
    }
}

private actor RecordingAPIChatTransport: APIChatTransport {
    private enum Outcome: Sendable {
        case response(APIChatHTTPResponse)
        case urlError(URLError.Code)
        case transportError(APIChatTransportError)
    }

    private let outcome: Outcome
    private var requests: [URLRequest] = []
    private var limits: [Int] = []

    init(response: APIChatHTTPResponse) { outcome = .response(response) }
    init(urlError: URLError.Code) { outcome = .urlError(urlError) }
    init(transportError: APIChatTransportError) { outcome = .transportError(transportError) }

    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        requests.append(request)
        limits.append(responseByteLimit)
        switch outcome {
        case .response(let response):
            if response.data.count > responseByteLimit { throw APIChatTransportError.responseTooLarge }
            return response
        case .urlError(let code): throw URLError(code)
        case .transportError(let error): throw error
        }
    }

    func callCount() -> Int { requests.count }
    func recordedRequests() -> [URLRequest] { requests }
    func recordedLimits() -> [Int] { limits }
}

@MainActor
private final class SessionProviderStore: AIProviderStore {
    var rows: [AIProviderRecord]
    var tombstones: [String] = []

    init(rows: [AIProviderRecord]) { self.rows = rows }
    func loadAll() throws -> [AIProviderRecord] { rows }
    func insert(_ record: AIProviderRecord) throws { rows.append(record) }
    func update(_ record: AIProviderRecord) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else { return }
        rows[index] = record
    }
    func delete(id: UUID, tombstoningAccount account: String) throws {
        rows.removeAll { $0.id == id }
        tombstones.append(account)
    }
    func insertTombstone(account: String) throws { tombstones.append(account) }
    func deleteTombstone(account: String) throws { tombstones.removeAll { $0 == account } }
    func loadTombstones() throws -> [String] { tombstones }
}
