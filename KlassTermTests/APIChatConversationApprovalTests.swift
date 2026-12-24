import Foundation
import GRDB
import Testing
@testable import KlassTerm

/// Session and registry tests for standing conversation approvals ("Always
/// Allow for This Provider"), batch B5 of the API Chat Composer plan with
/// Amendment 1 (rows D1-D4, D12, D13, D15-D20, D22, D24, D34, D40-D51, B8,
/// and the SP10 timing line).
///
/// Two provider stores are used:
/// - `ApprovalProviderStore`, an in-memory fake that holds approval rows and
///   can fail a load, a save, a delete, or the first load after a write. The
///   tests seed and inspect its `approvals` array directly, so the expected
///   rows do not come from the registry under test.
/// - A real `GRDBAIProviderStore` over a `KlassTermDatabase` in
///   `TestScratch`, for rows that need the durable table (D4, D12, D16, D44,
///   D47, D51, the timing line). Those tests seed and count rows with raw SQL
///   bound to the lowercase provider id, and first require the v22 table, so
///   before the migration exists they fail on that assertion.
///
/// Provenance: origins are hand-derived literals (RFC 3986 default ports:
/// https 443, http 80; LM Studio's preset is `http://localhost:1234/v1`).
/// The "Sent. ..." notice is the literal text from Amendment 1, 3.3 step 5.
/// Approval rows are compared field by field (`ApprovalFields`), never
/// through `AIProviderConversationApproval.origin`.
///
/// Gated tests (solo for mutation runs: they hold preparation or the
/// transport): D15, D45, D16, D44, the four post-prepare recheck arms, the
/// D40 cancel and prepare-refusal tests, and D24.
@MainActor
@Suite("API chat conversation approval (B5)", .serialized)
struct APIChatConversationApprovalTests {
    nonisolated private static let customURL = "https://custom.example/v1"
    nonisolated private static let customOrigin = APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443)
    nonisolated private static let otherURL = "https://other.example/v1"
    nonisolated private static let otherOrigin = APIChatOrigin(scheme: "https", host: "other.example", effectivePort: 443)
    nonisolated private static let loopbackOrigin = APIChatOrigin(scheme: "http", host: "localhost", effectivePort: 1234)
    nonisolated private static let notice = "Sent. KlassTerm could not save Always Allow for this provider, so it will ask again next time."
    nonisolated private static let approvedAtText = "2027-01-15 08:00:00.000"

    // MARK: - D1, D2, D3, B8: the three consent answers and the direct send

    /// Row D1 (SP4 ordering). Production edit that makes this fail: ignore
    /// `rememberForProvider` in `confirmDestinationConsent`, write the
    /// approval before `await send` (the write sees no pending turn), write
    /// the consent's origin or a different kind, skip the standing-approval
    /// branch in `requestSend` (the second send prompts), or set the notice
    /// after a successful write. Paired positive for D2 and D3.
    @Test func alwaysAllowSavesTheApprovalAfterTheSendStartsAndTheNextSendSkipsThePrompt() async throws {
        let f = Self.fixture()
        try #require(f.session.canRememberDestinationApproval, "premise: a writable registry and chat store can remember an approval")
        var createsWhenSaved: Int?
        f.providerStore.onSave = { createsWhenSaved = Self.creates(f.chatStore) }
        f.session.composer.text = "first"
        guard case .consentRequired(let consent)? = await f.session.submitComposer() else {
            Issue.record("premise: a custom provider with no approval asks for consent")
            return
        }
        #expect(consent.origin == Self.customOrigin)

        let before = Date()
        let result = await f.session.confirmComposerConsent(id: consent.id, rememberForProvider: true)
        let after = Date()
        await Self.yieldForWork()

        #expect(result == .started)
        #expect(f.providerStore.approvals.map(Self.fields) == [ApprovalFields(f.provider.id, .openAICompatible, Self.customOrigin)])
        let approvedAt = try #require(f.providerStore.approvals.first?.approvedAt, "an approval row was saved")
        #expect(approvedAt >= before.addingTimeInterval(-1) && approvedAt <= after.addingTimeInterval(1), "approvedAt is the click time")
        #expect(createsWhenSaved == 1, "the approval was written after the pending turn was persisted")
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(f.session.composer.text == "")
        #expect(await f.transport.callCount() == 1)

        let second = await f.session.requestSend(text: "second")
        await Self.yieldForWork()
        #expect(second == .started, "the next send starts without a prompt")
        #expect(f.session.pendingDestinationConsent == nil)
        #expect(Self.creates(f.chatStore) == 2)
        #expect(await f.transport.callCount() == 2)
    }

    /// Row D2. Production edit that makes this fail: save an approval for
    /// "Allow Once" (default `rememberForProvider: false`), or treat a
    /// one-shot consent as standing. The premise proves the registry could
    /// have saved one, so the absence is the answer's doing.
    @Test func allowOnceSavesNothingAndTheNextSendPrompts() async throws {
        let f = Self.fixture()
        try #require(f.session.canRememberDestinationApproval, "premise: this registry could save an approval")
        f.session.composer.text = "once"
        guard case .consentRequired(let consent)? = await f.session.submitComposer() else {
            Issue.record("premise: a custom provider with no approval asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: consent.id, rememberForProvider: false) == .started)
        await Self.yieldForWork()

        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.providerStore.approvals.isEmpty)
        #expect(await f.transport.callCount() == 1, "the one message was sent")
        #expect(Self.isConsentRequest(await f.session.requestSend(text: "next")), "the next send prompts again")
    }

    /// Row D3. Production edit that makes this fail: save an approval or
    /// send on Decline, lose the draft, or leave the consent pending. The
    /// final arm proves the provider still prompts afterwards.
    @Test func declineSavesNothingAndSendsNothing() async throws {
        let f = Self.fixture()
        try #require(f.session.canRememberDestinationApproval, "premise: this registry could save an approval")
        f.session.composer.text = "keep me"
        guard case .consentRequired(let consent)? = await f.session.submitComposer() else {
            Issue.record("premise: a custom provider with no approval asks for consent")
            return
        }
        f.session.declineComposerConsent(id: consent.id)
        await Self.yieldForWork()

        #expect(f.session.pendingDestinationConsent == nil)
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.providerStore.approvals.isEmpty)
        #expect(f.chatStore.calls.isEmpty)
        #expect(await f.transport.callCount() == 0)
        #expect(f.session.composer.text == "keep me")
        #expect(Self.isConsentRequest(await f.session.submitComposer()), "the next send prompts again")
    }

    /// Row B8. Production edit that makes this fail: route a standing
    /// approval through the consent prompt, or skip
    /// `composer.applySendRequest` on the direct `.started` path (the draft
    /// stays).
    @Test func standingApprovalComposerSendStartsDirectlyAndClearsTheDraft() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)])
        f.session.composer.text = "hello"
        let result = await f.session.submitComposer()
        await Self.yieldForWork()

        #expect(result == .started)
        #expect(f.session.pendingDestinationConsent == nil)
        #expect(f.session.composer.text == "")
        #expect(f.session.composer.pendingConsentID == nil)
        #expect(f.chatStore.turns.last?.userText == "hello")
        #expect(await f.transport.callCount() == 1)
    }

    // MARK: - D4 and the D40 provider-changed arms (GRDB)

    /// Rows D4 and D40 (provider changed, send and retry), SP4 falsifier
    /// (a). Production edit that makes this fail: write the approval before
    /// the revalidation guard (for example
    /// `approveConversationDestination(..., origin: consent.origin)` right
    /// after the first guard), so a refused click leaves a durable row at
    /// the old origin. The final arm is the paired permit at the new origin.
    @Test func originEditBetweenPromptAndAlwaysRefusesAndSavesNoApproval() async throws {
        let f = try Self.grdbFixture(failedTurn: true)
        try Self.requireTable(f)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")

        guard case .consentRequired(let sendConsent) = await f.session.requestSend(text: "send") else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        guard case .saved = f.registry.update(id: f.provider.id, draft: Self.draft(baseURL: Self.otherURL)) else {
            Issue.record("premise: the origin edit saved")
            return
        }
        #expect(await f.session.confirmDestinationConsent(id: sendConsent.id, rememberForProvider: true) == .refused)
        #expect(try Self.count(f, f.provider.id) == 0, "no durable approval after the refused send click")
        #expect(f.session.destinationApprovalNotice == nil)

        guard case .consentRequired(let retryConsent) = await f.session.requestRetry(turnID: failedID) else {
            Issue.record("premise: the custom retry asks for consent")
            return
        }
        guard case .saved = f.registry.update(id: f.provider.id, draft: Self.draft(baseURL: Self.customURL)) else {
            Issue.record("premise: the second origin edit saved")
            return
        }
        #expect(await f.session.confirmDestinationConsent(id: retryConsent.id, rememberForProvider: true) == .refused)
        #expect(try Self.count(f, f.provider.id) == 0, "no durable approval after the refused retry click")
        #expect(f.session.destinationApprovalNotice == nil)
        await Self.yieldForWork()
        #expect(await f.transport.callCount() == 0)
        #expect(Self.creates(f.chatStore) == 0)

        guard case .consentRequired(let permitConsent) = await f.session.requestSend(text: "permit") else {
            Issue.record("premise: the permit send asks for consent")
            return
        }
        #expect(await f.session.confirmDestinationConsent(id: permitConsent.id, rememberForProvider: true) == .started)
        #expect(try Self.rawApproval(f, f.provider.id) == "openAICompatible|https|custom.example|443", "permit: Always at the live origin is saved")
    }

    // MARK: - D12, D13, D34, D46, D20, D22: which approvals count

    /// Row D12 (session half, with the credential-replaced arm; GRDB).
    /// Production edit that makes this fail: void the approval on any
    /// provider update (compare whole records, or the name, enablement, or
    /// credential), or have a disabled provider bypass
    /// `destinationConfiguration`. Also proves the approved send reads the
    /// current key at send time.
    @Test func disableReenableRenameAndCredentialReplacementKeepTheApproval() async throws {
        let f = try Self.grdbFixture()
        try Self.requireTable(f)
        try Self.insertApproval(f, providerID: f.provider.id)
        try #require(f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin),
                     "premise: the stored approval counts")

        guard case .saved = f.registry.setEnabled(id: f.provider.id, false) else {
            Issue.record("premise: disabling saved")
            return
        }
        #expect(await f.session.requestSend(text: "while disabled") == .refused)
        #expect(try Self.count(f, f.provider.id) == 1, "disabling keeps the approval")

        guard case .saved = f.registry.setEnabled(id: f.provider.id, true) else {
            Issue.record("premise: re-enabling saved")
            return
        }
        #expect(await f.session.requestSend(text: "after re-enable") == .started)
        await Self.yieldForWork()

        let renamed = Self.draft(name: "Renamed", baseURL: Self.customURL, replacementCredential: "new-key")
        guard case .saved = f.registry.update(id: f.provider.id, draft: renamed) else {
            Issue.record("premise: the rename and credential replacement saved")
            return
        }
        #expect(try Self.count(f, f.provider.id) == 1, "a rename and a new credential keep the approval")
        #expect(await f.session.requestSend(text: "after rename") == .started)
        await Self.yieldForWork()

        let requests = await f.transport.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer key")
        #expect(requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer new-key")
    }

    /// Row D13 (session half). Production edit that makes this fail: make
    /// `revokeConversationApproval` delete nothing, delete another
    /// provider's row, or keep honouring the revoked approval. The first
    /// send is the paired positive.
    @Test func revokeMakesTheNextSendPrompt() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)])
        #expect(await f.session.requestSend(text: "approved") == .started)
        await Self.yieldForWork()

        #expect(f.registry.revokeConversationApproval(providerID: f.provider.id))
        #expect(f.providerStore.deleteAttempts == [f.provider.id])
        #expect(f.providerStore.approvals.isEmpty)
        #expect(Self.isConsentRequest(await f.session.requestSend(text: "after revoke")))
        #expect(await f.transport.callCount() == 1)
    }

    /// Row D34 (session half; SP1 falsifier (b)). Production edit that makes
    /// this fail: compare only the provider id in `hasConversationApproval`,
    /// so a row whose origin no longer matches the live classification is
    /// honoured. The matching row is the paired permit.
    @Test func approvalRowAtAStaleOriginIsNeverHonoured() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.otherOrigin)])
        #expect(!f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin))
        guard case .consentRequired(let consent) = await f.session.requestSend(text: "stale") else {
            Issue.record("a stale-origin approval was honoured")
            return
        }
        f.session.declineDestinationConsent(id: consent.id)

        f.providerStore.approvals = [Self.approval(f.provider.id, .openAICompatible, Self.customOrigin)]
        #expect(await f.session.requestSend(text: "live") == .started, "permit: the live-origin approval counts")
    }

    /// Row D46 (SP1 falsifier (d), request-time half; the post-prepare half
    /// is `postPrepareRecheckComparesKindAndOrigin`). Production edit that
    /// makes this fail: compare only the origin, so an approval written for
    /// another kind at the same origin skips the prompt on send or retry.
    @Test func wrongKindApprovalAtTheLiveOriginPromptsForSendAndRetry() async throws {
        let f = Self.fixture(seed: [(.anthropic, Self.customOrigin)], failedTurn: true)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")

        guard case .consentRequired(let retryConsent) = await f.session.requestRetry(turnID: failedID) else {
            Issue.record("a wrong-kind approval skipped the retry prompt")
            return
        }
        f.session.declineDestinationConsent(id: retryConsent.id)
        guard case .consentRequired(let sendConsent) = await f.session.requestSend(text: "send") else {
            Issue.record("a wrong-kind approval skipped the send prompt")
            return
        }
        f.session.declineDestinationConsent(id: sendConsent.id)
        #expect(await f.transport.callCount() == 0)

        f.providerStore.approvals = [Self.approval(f.provider.id, .openAICompatible, Self.customOrigin)]
        #expect(await f.session.requestRetry(turnID: failedID) == .started, "permit: the right kind counts")
    }

    /// Row D20. Production edit that makes this fail: leave `requestRetry`
    /// without the standing-approval branch (it prompts), or retry by
    /// inserting a new turn. The no-approval arm is the existing D21 pin,
    /// repeated as the paired negative.
    @Test func retryWithAStandingApprovalStartsDirectlyAndReusesTheTurn() async throws {
        let unapproved = Self.fixture(failedTurn: true)
        let unapprovedID = try #require(unapproved.session.turns.last?.id, "premise: the fixture has a failed turn")
        #expect(Self.isConsentRequest(await unapproved.session.requestRetry(turnID: unapprovedID)))

        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], failedTurn: true)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")
        #expect(await f.session.requestRetry(turnID: failedID) == .started)
        await Self.yieldForWork()
        #expect(f.session.pendingDestinationConsent == nil)
        #expect(f.chatStore.calls.contains(.retry(failedID)))
        #expect(Self.creates(f.chatStore) == 0)
        #expect(f.session.turns.count == 1)
        #expect(await f.transport.callCount() == 1)
    }

    /// Row D22. Production edit that makes this fail: require a credential
    /// for an approved keyless loopback provider, attach an Authorization
    /// header, or prompt despite the approval.
    @Test func keylessLoopbackWithAnApprovalSendsWithoutPromptOrAuthorization() async throws {
        let f = Self.fixture(baseURL: AIProviderPreset.lmStudioBaseURL, secret: nil, seed: [(.openAICompatible, Self.loopbackOrigin)])
        #expect(await f.session.requestSend(text: "local") == .started)
        await Self.yieldForWork()
        let request = try #require(await f.transport.recordedRequests().first, "the approved loopback request was sent")
        #expect(request.url?.host == "localhost")
        #expect(request.url?.port == 1234)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    // MARK: - D15, D45, D16, D44, SP1: the post-prepare recheck (gated)

    /// Row D15 (SP1 falsifier (a), send). Production edit that makes this
    /// fail: drop the post-prepare approval recheck in `send`, so a revoke
    /// during `client.prepare` still creates a turn and calls the transport.
    /// Reaching preparation without a prompt is the paired positive.
    @Test func revokeDuringStandingApprovalSendPrepareRefusesBeforeAnyTurnOrRequest() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], gated: true)
        let task = Task { await f.session.requestSend(text: "x") }
        guard await Self.gateEntered(f.gate) else {
            await f.gate.release()
            _ = await task.value
            Issue.record("premise: the standing-approval send did not reach preparation")
            return
        }
        try #require(Self.isPreparing(f.session), "premise: the send is preparing")
        try #require(f.registry.revokeConversationApproval(providerID: f.provider.id), "premise: the revoke wrote")

        await f.gate.release()
        let result = await task.value
        await Self.yieldForWork()

        #expect(result == .refused)
        #expect(Self.creates(f.chatStore) == 0)
        #expect(f.session.turns.isEmpty)
        #expect(f.session.state == .ready)
        #expect(await f.transport.callCount() == 0)
    }

    /// Row D45 (SP1 falsifier (c)). Production edit that makes this fail:
    /// drop only the retry path's post-prepare recheck, so a revoke during a
    /// standing-approval retry still reruns the failed turn.
    @Test func revokeDuringStandingApprovalRetryPrepareRefusesAndLeavesTheTurnFailed() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], failedTurn: true, gated: true)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")
        let task = Task { await f.session.requestRetry(turnID: failedID) }
        guard await Self.gateEntered(f.gate) else {
            await f.gate.release()
            _ = await task.value
            Issue.record("premise: the standing-approval retry did not reach preparation")
            return
        }
        try #require(f.registry.revokeConversationApproval(providerID: f.provider.id), "premise: the revoke wrote")

        await f.gate.release()
        let result = await task.value
        await Self.yieldForWork()

        #expect(result == .refused)
        #expect(!f.chatStore.calls.contains(.retry(failedID)))
        #expect(f.session.turns.last?.state == .failed)
        #expect(f.session.state == .failed(failedID, .timeout))
        #expect(await f.transport.callCount() == 0)
    }

    enum RecheckPath: String, CaseIterable, Sendable { case send, retry }
    enum RecheckSwap: String, CaseIterable, Sendable { case wrongKind, wrongOrigin }

    /// SP1 discriminator for both paths at the post-prepare check (rows D15,
    /// D45, D46, D34). Another writer replaces the approval during
    /// preparation with one of the wrong kind at the live origin, or the
    /// right kind at another origin. Production edit that makes this fail:
    /// drop either post-prepare recheck, compare only the origin (wrong-kind
    /// arms), or only the provider id (both arms), or recheck from the
    /// in-memory map.
    @Test(arguments: RecheckPath.allCases, RecheckSwap.allCases)
    func postPrepareRecheckComparesKindAndOrigin(path: RecheckPath, swap: RecheckSwap) async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], failedTurn: true, gated: true)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")
        let task = Task { () -> APIChatActionResult in
            switch path {
            case .send: return await f.session.requestSend(text: "x")
            case .retry: return await f.session.requestRetry(turnID: failedID)
            }
        }
        guard await Self.gateEntered(f.gate) else {
            await f.gate.release()
            _ = await task.value
            Issue.record("premise: the standing-approval request did not reach preparation")
            return
        }
        switch swap {
        case .wrongKind: f.providerStore.approvals = [Self.approval(f.provider.id, .anthropic, Self.customOrigin)]
        case .wrongOrigin: f.providerStore.approvals = [Self.approval(f.provider.id, .openAICompatible, Self.otherOrigin)]
        }

        await f.gate.release()
        let result = await task.value
        await Self.yieldForWork()

        #expect(result == .refused)
        #expect(Self.creates(f.chatStore) == 0)
        #expect(!f.chatStore.calls.contains(.retry(failedID)))
        #expect(await f.transport.callCount() == 0)
    }

    /// Row D16 (GRDB). What it discriminates (corrected in review finding
    /// 13, Codex 27): the origin edit voids the approval, and the edited
    /// provider's send is refused with no turn and no request. Production
    /// edit that makes this fail: remove the void-on-binding-change from
    /// `GRDBAIProviderStore.update` (the refusal still comes from the live
    /// destination guard, but the approval survives). It cannot detect
    /// removal of the live destination guard alone: the registry edit also
    /// removes the approval, so the post-prepare approval recheck refuses
    /// the send anyway.
    @Test func originEditDuringStandingApprovalPrepareRefusesAndVoidsTheApproval() async throws {
        let f = try Self.grdbFixture(gated: true)
        try Self.requireTable(f)
        try Self.insertApproval(f, providerID: f.provider.id)
        let task = Task { await f.session.requestSend(text: "x") }
        guard await Self.gateEntered(f.gate) else {
            await f.gate.release()
            _ = await task.value
            Issue.record("premise: the standing-approval send did not reach preparation")
            return
        }
        guard case .saved = f.registry.update(id: f.provider.id, draft: Self.draft(baseURL: Self.otherURL)) else {
            await f.gate.release()
            _ = await task.value
            Issue.record("premise: the origin edit saved")
            return
        }

        await f.gate.release()
        let result = await task.value
        await Self.yieldForWork()

        #expect(result == .refused)
        #expect(Self.creates(f.chatStore) == 0)
        #expect(await f.transport.callCount() == 0)
        #expect(try Self.count(f, f.provider.id) == 0, "the origin edit voided the approval")
        #expect(f.registry.conversationApproval(for: f.provider.id) == nil)
    }

    /// Row D44 (SP10; GRDB). A raw-SQL delete stands in for a second app
    /// instance revoking between the request-time check and the
    /// post-prepare check. Production edit that makes this fail: make
    /// `hasConversationApproval` read the in-memory map (or cache the
    /// request-time answer), so the post-prepare check misses the external
    /// revoke. The final arm is the paired permit through the same gate.
    @Test func independentWriterRevokeDuringPrepareRefusesAtThePostPrepareCheck() async throws {
        let f = try Self.grdbFixture(gated: true)
        try Self.requireTable(f)
        try Self.insertApproval(f, providerID: f.provider.id)
        let task = Task { await f.session.requestSend(text: "x") }
        guard await Self.gateEntered(f.gate) else {
            await f.gate.release()
            _ = await task.value
            Issue.record("premise: the standing-approval send did not reach preparation")
            return
        }
        try await f.database.queue.write {
            try $0.execute(sql: "DELETE FROM aiProviderConversationApproval WHERE providerId = ?",
                           arguments: [f.provider.id.uuidString.lowercased()])
        }

        await f.gate.release()
        let result = await task.value
        await Self.yieldForWork()
        #expect(result == .refused)
        #expect(Self.creates(f.chatStore) == 0)
        #expect(await f.transport.callCount() == 0)

        try Self.insertApproval(f, providerID: f.provider.id)
        #expect(await f.session.requestSend(text: "permit") == .started, "permit: the reinserted approval counts")
    }

    // MARK: - D24: revoke after the transport call

    /// Row D24 (revised). The revoke happens after the request reached the
    /// transport (not merely `.started`). Production edit that makes this
    /// fail: cancel or fail the in-flight request on revoke, or keep
    /// honouring the approval for the next send.
    @Test func revokeAfterTheRequestReachedTheTransportLetsItFinish() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], holdResponses: true)
        #expect(await f.session.requestSend(text: "in flight") == .started)
        guard await Self.eventually({ await f.transport.callCount() == 1 }) else {
            await f.transport.releaseResponses()
            Issue.record("premise: the request never reached the transport")
            return
        }
        #expect(f.registry.revokeConversationApproval(providerID: f.provider.id))
        await f.transport.releaseResponses()
        await Self.yieldForWork()

        let turnID = try #require(f.session.turns.last?.id, "premise: the started send created a turn")
        #expect(f.chatStore.calls.contains(.complete(turnID, "answer")))
        #expect(f.session.turns.last?.state == .complete)
        #expect(f.session.state == .ready)
        #expect(Self.isConsentRequest(await f.session.requestSend(text: "next")))
        #expect(await f.transport.callCount() == 1)
    }

    // MARK: - D40: "Always" followed by a refusal writes nothing

    /// Row D40 (cancel during confirmation, send and retry). Production edit
    /// that makes this fail: write the approval before `await send` or on a
    /// refused send, set the notice on a refusal, or clear the draft. The
    /// final send arm is the paired permit.
    @Test func alwaysThenCancelDuringPreparationSavesNoApproval() async throws {
        let f = Self.fixture(gated: true)
        f.session.composer.text = "hello"
        guard case .consentRequired(let consent)? = await f.session.submitComposer() else {
            Issue.record("premise: a custom provider with no approval asks for consent")
            return
        }
        let confirm = Task { await f.session.confirmComposerConsent(id: consent.id, rememberForProvider: true) }
        guard await Self.gateEntered(f.gate) else {
            await f.gate.release()
            _ = await confirm.value
            Issue.record("premise: the confirmed send did not reach preparation")
            return
        }
        f.session.cancel()
        await f.gate.release()
        let result = await confirm.value
        await Self.yieldForWork()

        #expect(result == .refused)
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(f.session.composer.text == "hello")
        #expect(f.session.composer.pendingConsentID == nil)
        #expect(Self.creates(f.chatStore) == 0)
        #expect(await f.transport.callCount() == 0)

        guard case .consentRequired(let permit)? = await f.session.submitComposer() else {
            Issue.record("premise: the permit send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: permit.id, rememberForProvider: true) == .started)
        #expect(f.providerStore.approvals.count == 1, "permit: an uncancelled Always is saved")

        let r = Self.fixture(failedTurn: true, gated: true)
        let failedID = try #require(r.session.turns.last?.id, "premise: the fixture has a failed turn")
        r.session.composer.text = "unrelated draft"
        guard case .consentRequired(let retryConsent) = await r.session.retryFromComposer(turnID: failedID) else {
            Issue.record("premise: the custom retry asks for consent")
            return
        }
        let retryConfirm = Task { await r.session.confirmComposerConsent(id: retryConsent.id, rememberForProvider: true) }
        guard await Self.gateEntered(r.gate) else {
            await r.gate.release()
            _ = await retryConfirm.value
            Issue.record("premise: the confirmed retry did not reach preparation")
            return
        }
        r.session.cancel()
        await r.gate.release()
        #expect(await retryConfirm.value == .refused)
        #expect(r.providerStore.saveAttempts.isEmpty)
        #expect(r.session.destinationApprovalNotice == nil)
        #expect(r.session.composer.text == "unrelated draft")
        #expect(r.session.turns.last?.state == .failed)
    }

    /// Row D40 (credential unavailable, send and retry; SP4 falsifier (b)).
    /// Production edit that makes this fail: move the approval write before
    /// `await send`/`await retry` (the credential failure refuses after the
    /// write), or set the notice on the refusal. The final arm is the paired
    /// permit once the credential reads.
    @Test func alwaysThenCredentialFailureSavesNoApproval() async throws {
        let f = Self.fixture(failedTurn: true)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")
        f.secure.readFailures[f.account] = .interactionRequired

        f.session.composer.text = "hello"
        guard case .consentRequired(let sendConsent)? = await f.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: sendConsent.id, rememberForProvider: true) == .refused)
        #expect(!f.secure.reads.isEmpty, "premise: the confirmed send tried the credential")
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(f.session.composer.text == "hello")

        guard case .consentRequired(let retryConsent) = await f.session.retryFromComposer(turnID: failedID) else {
            Issue.record("premise: the custom retry asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: retryConsent.id, rememberForProvider: true) == .refused)
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(f.session.composer.text == "hello")
        #expect(await f.transport.callCount() == 0)

        f.secure.readFailures = [:]
        guard case .consentRequired(let permit)? = await f.session.submitComposer() else {
            Issue.record("premise: the permit send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: permit.id, rememberForProvider: true) == .started)
        #expect(f.providerStore.approvals.count == 1, "permit: Always is saved once the credential reads")
    }

    /// Row D40 (prepare refusal: the encoded request exceeds the wire
    /// limit; send and retry). Production edit that makes this fail: write
    /// the approval when preparation fails, or set the notice. The gate
    /// proves each refusal came after preparation began: the send arm waits
    /// for entry, and (review finding 13, Codex 35) the retry arm requires a
    /// second gate entry, so a confirmed retry refused before encoding (for
    /// example by a guard ahead of `client.prepare`) fails the retry arm.
    @Test func alwaysThenPrepareRefusalSavesNoApproval() async throws {
        let f = Self.fixture(failedTurn: true, overflowHistory: true, gated: true)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")
        let sourceBytes = f.session.turns.reduce(0) { $0 + $1.userText.utf8.count + ($1.assistantText?.utf8.count ?? 0) }
        try #require(sourceBytes < APIChatLimits.requestSourceBytes, "premise: the source budget accepts the history, so only the encoded size refuses")

        f.session.composer.text = "hello"
        guard case .consentRequired(let sendConsent)? = await f.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        let confirm = Task { await f.session.confirmComposerConsent(id: sendConsent.id, rememberForProvider: true) }
        guard await Self.gateEntered(f.gate) else {
            await f.gate.release()
            _ = await confirm.value
            Issue.record("premise: the confirmed send did not reach preparation")
            return
        }
        await f.gate.release()
        #expect(await confirm.value == .refused)
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(f.session.composer.text == "hello")
        let entriesAfterSend = await f.gate.entryCount()

        guard case .consentRequired(let retryConsent) = await f.session.retryFromComposer(turnID: failedID) else {
            Issue.record("premise: the custom retry asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: retryConsent.id, rememberForProvider: true) == .refused)
        #expect(await f.gate.entryCount() == entriesAfterSend + 1, "the confirmed retry reached preparation before it was refused")
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(Self.creates(f.chatStore) == 0)
        #expect(!f.chatStore.calls.contains(.retry(failedID)))
        #expect(await f.transport.callCount() == 0)
    }

    /// Row D40 (`createPendingTurn` / `retryTurn` throws). Production edit
    /// that makes this fail: write the approval after the turn write is
    /// attempted but before it succeeds, or on a refused send. The final arm
    /// is the paired permit once the chat store writes.
    @Test func alwaysThenTurnWriteFailureSavesNoApproval() async throws {
        let f = Self.fixture(failedTurn: true)
        let failedID = try #require(f.session.turns.last?.id, "premise: the fixture has a failed turn")
        f.chatStore.error = ApprovalTestError.write

        f.session.composer.text = "hello"
        guard case .consentRequired(let sendConsent)? = await f.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: sendConsent.id, rememberForProvider: true) == .refused)
        #expect(Self.creates(f.chatStore) == 1, "premise: the pending turn write was attempted")
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(f.session.composer.text == "hello")

        guard case .consentRequired(let retryConsent) = await f.session.retryFromComposer(turnID: failedID) else {
            Issue.record("premise: the custom retry asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: retryConsent.id, rememberForProvider: true) == .refused)
        #expect(f.chatStore.calls.contains(.retry(failedID)), "premise: the retry write was attempted")
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.session.destinationApprovalNotice == nil)
        #expect(await f.transport.callCount() == 0)

        f.chatStore.error = nil
        guard case .consentRequired(let permit)? = await f.session.submitComposer() else {
            Issue.record("premise: the permit send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: permit.id, rememberForProvider: true) == .started)
        #expect(f.providerStore.approvals.count == 1, "permit: Always is saved once the turn write succeeds")
    }

    // MARK: - D17/D41, D42, D43: write and reload failures

    /// Rows D17 and D41. Production edit that makes this fail: refuse the
    /// send when the approval cannot be saved, skip the notice, use other
    /// notice text, or write through a read-only registry. Each arm ends by
    /// proving no approval exists (the next send prompts).
    @Test func approvalWriteFailureAfterAStartedSendShowsTheSentNotice() async throws {
        let failing = Self.fixture()
        failing.providerStore.saveError = ApprovalTestError.write
        failing.session.composer.text = "hello"
        guard case .consentRequired(let consent)? = await failing.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await failing.session.confirmComposerConsent(id: consent.id, rememberForProvider: true) == .started)
        await Self.yieldForWork()
        #expect(failing.session.destinationApprovalNotice == Self.notice)
        #expect(failing.providerStore.saveAttempts.count == 1, "the write was attempted")
        #expect(failing.providerStore.approvals.isEmpty)
        #expect(failing.session.composer.text == "")
        #expect(await failing.transport.callCount() == 1, "the message was sent once")
        #expect(Self.isConsentRequest(await failing.session.requestSend(text: "next")))

        let readOnly = Self.fixture(registryReadOnly: true)
        readOnly.session.composer.text = "hello"
        guard case .consentRequired(let readOnlyConsent)? = await readOnly.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await readOnly.session.confirmComposerConsent(id: readOnlyConsent.id, rememberForProvider: true) == .started)
        await Self.yieldForWork()
        #expect(readOnly.session.destinationApprovalNotice == Self.notice)
        #expect(readOnly.providerStore.saveAttempts.isEmpty, "a read-only registry writes nothing")
        #expect(await readOnly.transport.callCount() == 1)
        #expect(Self.isConsentRequest(await readOnly.session.requestSend(text: "next")))
    }

    /// Row D42 (SP10). The approval write succeeds and the approval reload
    /// fails. Production edit that makes this fail: decide sends from the
    /// in-memory map (the next send prompts), report the failed reload as a
    /// failed write (notice set), or leave "Always" offered while the map is
    /// unknown.
    @Test func approvalReloadFailureAfterAGoodWriteStillHonoursTheStoredApproval() async throws {
        let f = Self.fixture()
        f.providerStore.failFirstLoadAfterWrite = true
        f.session.composer.text = "hello"
        guard case .consentRequired(let consent)? = await f.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: consent.id, rememberForProvider: true) == .started)
        await Self.yieldForWork()

        #expect(f.providerStore.approvals.map(Self.fields) == [ApprovalFields(f.provider.id, .openAICompatible, Self.customOrigin)])
        #expect(f.session.destinationApprovalNotice == nil, "the write succeeded")
        #expect(f.registry.conversationApprovals.isEmpty)
        #expect(f.registry.conversationApprovalLoadFailure != nil)
        #expect(!f.session.canRememberDestinationApproval, "Always is hidden while approvals are unknown")
        #expect(await f.session.requestSend(text: "next") == .started, "the stored approval decides the send")
    }

    /// Row D43. The revoke write succeeds and the reload fails. Production
    /// edit that makes this fail: keep the stale map after a failed reload
    /// and decide sends from it, or report the revoke as failed. The first
    /// send is the paired positive.
    @Test func revokeReloadFailureAfterAGoodWriteMakesTheNextSendPrompt() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)])
        f.registry.reloadConversationApprovals()
        #expect(await f.session.requestSend(text: "approved") == .started)
        await Self.yieldForWork()

        f.providerStore.failFirstLoadAfterWrite = true
        #expect(f.registry.revokeConversationApproval(providerID: f.provider.id), "the write itself succeeded")
        #expect(f.providerStore.approvals.isEmpty)
        #expect(f.registry.conversationApprovalLoadFailure != nil)
        #expect(!f.session.canRememberDestinationApproval)
        #expect(Self.isConsentRequest(await f.session.requestSend(text: "after revoke")))
    }

    // MARK: - D18, D19, D48, D49, D50, D51: read-only and load failures

    /// Row D18. Production edit that makes this fail: ignore the registry's
    /// read-only flag or the approval load failure in
    /// `canStoreConversationApprovals`, or make
    /// `canRememberDestinationApproval` a constant. The writable arm is the
    /// paired positive.
    @Test func canRememberDestinationApprovalFollowsTheRegistry() {
        #expect(Self.fixture().session.canRememberDestinationApproval, "writable registry with loaded approvals")
        #expect(Self.fixture().registry.canStoreConversationApprovals)

        let readOnly = Self.fixture(registryReadOnly: true)
        #expect(!readOnly.session.canRememberDestinationApproval)
        #expect(!readOnly.registry.canStoreConversationApprovals)

        let failedLoad = Self.fixture(approvalLoadFails: true)
        #expect(!failedLoad.session.canRememberDestinationApproval)
        #expect(!failedLoad.registry.canStoreConversationApprovals)
    }

    /// Row D49. Production edit that makes this fail: drop
    /// `!store.isReadOnly` from `canRememberDestinationApproval`, or let a
    /// standing approval bypass the chat store's read-only refusal. The
    /// approval is readable (paired positive), so the refusal is the chat
    /// store's.
    @Test func readOnlyChatStoreHidesAlwaysAndRefusesApprovedSends() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], chatStoreReadOnly: true)
        #expect(f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin),
                "the approval itself is readable")
        #expect(f.registry.canStoreConversationApprovals, "the registry is writable")
        #expect(!f.session.canRememberDestinationApproval)
        #expect(await f.session.requestSend(text: "x") == .refused)
        #expect(f.chatStore.calls.isEmpty)
        #expect(await f.transport.callCount() == 0)
    }

    /// Row D48. A superseded database: the registry and the chat store are
    /// both flagged read-only and an approval already exists. Production
    /// edit that makes this fail: let approve or revoke write through a
    /// read-only registry, or let the approval bypass the chat store's
    /// read-only refusal.
    @Test func supersededDatabaseKeepsItsApprovalButRefusesApproveRevokeAndSends() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], registryReadOnly: true, chatStoreReadOnly: true)
        #expect(f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin),
                "the existing approval is readable")
        #expect(!f.registry.revokeConversationApproval(providerID: f.provider.id))
        #expect(!f.registry.approveConversationDestination(providerID: f.provider.id, kind: .openAICompatible, origin: Self.otherOrigin))
        #expect(f.providerStore.deleteAttempts.isEmpty)
        #expect(f.providerStore.saveAttempts.isEmpty)
        #expect(f.providerStore.approvals.map(Self.fields) == [ApprovalFields(f.provider.id, .openAICompatible, Self.customOrigin)])
        #expect(!f.session.canRememberDestinationApproval)
        #expect(await f.session.requestSend(text: "x") == .refused)
        #expect(await f.transport.callCount() == 0)
    }

    /// Row D19 and SP8. Production edit that makes this fail: (a) treat an
    /// approval load failure as a provider load failure (providers cleared
    /// or the registry made read-only); (b) keep the previous approval map
    /// after a failing reload; or skip recording the failure. The good load
    /// and the Allow Once send are the paired positives.
    @Test func approvalLoadFailureFailsClosedWithoutDisablingProviders() async throws {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], approvalLoadFails: true)
        #expect(f.registry.providers.map(\.id) == [f.provider.id])
        #expect(!f.registry.isReadOnly)
        #expect(f.registry.loadFailure == nil)
        #expect(f.registry.conversationApprovals.isEmpty)
        #expect(f.registry.conversationApprovalLoadFailure != nil)
        guard case .consentRequired(let consent) = await f.session.requestSend(text: "x") else {
            Issue.record("an unreadable approval table did not fail closed")
            return
        }
        #expect(await f.session.confirmDestinationConsent(id: consent.id) == .started, "the provider is still usable")

        let g = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)])
        try #require(g.registry.conversationApprovals[g.provider.id] != nil, "premise: a good load fills the map")
        g.providerStore.loadError = ApprovalTestError.load
        g.registry.load()
        #expect(g.registry.conversationApprovals.isEmpty, "a failing reload does not keep the stale map")
        #expect(g.registry.conversationApprovalLoadFailure != nil)
        #expect(g.registry.providers.map(\.id) == [g.provider.id])
        #expect(!g.registry.isReadOnly)
    }

    /// Row D50 (registry half; the settings half is B6). Production edit
    /// that makes this fail: leave the failure message after a good reload,
    /// skip refilling the map, or have `reloadConversationApprovals` do
    /// nothing.
    @Test func approvalLoadFailureRecoversOnReload() {
        let f = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)], approvalLoadFails: true)
        #expect(f.registry.conversationApprovalLoadFailure != nil, "premise: the first load failed")
        #expect(!f.session.canRememberDestinationApproval)

        f.providerStore.loadError = nil
        f.registry.reloadConversationApprovals()
        #expect(f.registry.conversationApprovalLoadFailure == nil)
        #expect(f.registry.conversationApprovals.values.map(Self.fields) == [ApprovalFields(f.provider.id, .openAICompatible, Self.customOrigin)])
        #expect(f.registry.conversationApproval(for: f.provider.id).map(Self.fields) == ApprovalFields(f.provider.id, .openAICompatible, Self.customOrigin))
        #expect(f.session.canRememberDestinationApproval, "Always is offered again")
    }

    /// Row D51 (session half; GRDB). Production edit that makes this fail:
    /// skip undecodable rows so the valid approval still counts, or swallow
    /// the load error without recording it. The valid-only arm is the paired
    /// positive.
    @Test func undecodableApprovalRowFailsClosedForEveryProvider() async throws {
        let f = try Self.grdbFixture()
        try Self.requireTable(f)
        let other = AIProviderRecord(name: "Other", kind: .openAICompatible, baseURL: Self.customURL, defaultModel: "model")
        try f.providerStore.insert(other)
        f.registry.load()
        try Self.insertApproval(f, providerID: f.provider.id)
        try #require(f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin),
                     "premise: the valid approval counts")

        try Self.insertApproval(f, providerID: other.id, approvedAt: "junk")
        #expect(!f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin))
        #expect(!f.registry.hasConversationApproval(providerID: other.id, kind: .openAICompatible, origin: Self.customOrigin))
        #expect(f.registry.conversationApprovalLoadFailure != nil)
        #expect(Self.isConsentRequest(await f.session.requestSend(text: "x")))
    }

    // MARK: - SP10: send decisions read the store, every time

    /// SP10 (Amendment 1, 3.4). Production edit that makes this fail: have
    /// `hasConversationApproval` consult `conversationApprovals`, cache an
    /// earlier answer, or return a stale `true` when the store read throws.
    /// Arms: map has it but the store does not; the store has it but the map
    /// does not; the store read throws; and the store is read at request
    /// time and again after preparation.
    @Test func sendDecisionsReadTheStoreEveryTimeAndFailClosed() async throws {
        let stale = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)])
        stale.registry.reloadConversationApprovals()
        try #require(stale.registry.conversationApprovals[stale.provider.id] != nil, "premise: the map holds the approval")
        stale.providerStore.approvals = []
        #expect(Self.isConsentRequest(await stale.session.requestSend(text: "x")), "a row gone from the store is not honoured")

        let fresh = Self.fixture()
        try #require(fresh.registry.conversationApprovals.isEmpty, "premise: the map is empty")
        fresh.providerStore.approvals = [Self.approval(fresh.provider.id, .openAICompatible, Self.customOrigin)]
        let loadsBefore = fresh.providerStore.loadCount
        #expect(await fresh.session.requestSend(text: "x") == .started, "a row written behind the registry is honoured")
        #expect(fresh.providerStore.loadCount - loadsBefore >= 2, "request-time and post-prepare checks each read the store")

        let unreadable = Self.fixture(seed: [(.openAICompatible, Self.customOrigin)])
        unreadable.registry.reloadConversationApprovals()
        try #require(unreadable.registry.conversationApprovals[unreadable.provider.id] != nil, "premise: the map holds the approval")
        unreadable.providerStore.loadError = ApprovalTestError.load
        #expect(Self.isConsentRequest(await unreadable.session.requestSend(text: "x")), "an unreadable store fails closed")
        #expect(unreadable.registry.conversationApprovalLoadFailure != nil)
        #expect(!unreadable.registry.isReadOnly)
        #expect(unreadable.registry.providers.map(\.id) == [unreadable.provider.id])
    }

    /// SP10 timing line (Amendment 1, 3.4; UNMEASURED). Reads at the
    /// 64-provider cap on GRDB. Prints `API_CHAT_APPROVAL_READ_COST` with the
    /// median and max of 50 `hasConversationApproval` calls; the coordinator
    /// records it against the 2 ms median budget. The timing is reported,
    /// not asserted. What it discriminates (corrected in review finding 13,
    /// Codex 29): a misread at the cap (a row the store holds that
    /// `hasConversationApproval` does not find, or a read that throws). It
    /// cannot tell a store read from a cached map: the registry has loaded
    /// all 64 approvals before timing and the store does not change, so a
    /// map lookup gives the same 50 answers. Store freshness is
    /// `sendDecisionsReadTheStoreEveryTimeAndFailClosed` and
    /// `independentWriterRevokeDuringPrepareRefusesAtThePostPrepareCheck`.
    /// Production edit that makes this fail: compare a field wrongly so the
    /// row at the cap is not found.
    @Test func approvalReadCostAtTheProviderCap() throws {
        let f = try Self.grdbFixture()
        try Self.requireTable(f)
        try #require(APIChatLimits.providers == 64, "premise: the provider cap is 64")
        var last = f.provider
        try Self.insertApproval(f, providerID: f.provider.id)
        for index in 1..<64 {
            let provider = AIProviderRecord(name: "P\(index)", kind: .openAICompatible, baseURL: Self.customURL, defaultModel: "model")
            try f.providerStore.insert(provider)
            try Self.insertApproval(f, providerID: provider.id)
            last = provider
        }
        f.registry.load()
        let rows = try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM aiProviderConversationApproval") }
        try #require(rows == 64, "premise: one approval per provider at the cap")

        let clock = ContinuousClock()
        var samples: [Double] = []
        var honoured = 0
        for _ in 0..<50 {
            let start = clock.now
            if f.registry.hasConversationApproval(providerID: last.id, kind: .openAICompatible, origin: Self.customOrigin) { honoured += 1 }
            let elapsed = clock.now - start
            samples.append(Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15)
        }
        samples.sort()
        try #require(samples.count == 50, "premise: fifty timed reads")
        let lowerMiddle = try #require(samples.dropFirst(24).first)
        let upperMiddle = try #require(samples.dropFirst(25).first)
        let maximum = try #require(samples.last)
        print("API_CHAT_APPROVAL_READ_COST rows=64 calls=50 medianMs=\((lowerMiddle + upperMiddle) / 2) maxMs=\(maximum)")
        #expect(honoured == 50, "every read found the approval at the cap")
    }

    // MARK: - D47: cold reopen (GRDB)

    /// Row D47. Production edit that makes this fail: keep approvals in
    /// memory only, save through a path the reopened store cannot read (for
    /// example an uppercase id), or skip the standing branch after a fresh
    /// registry `load()`.
    @Test func coldReopenHonoursThePersistedApproval() async throws {
        let f = try Self.grdbFixture()
        try Self.requireTable(f)
        guard case .consentRequired(let consent) = await f.session.requestSend(text: "first") else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await f.session.confirmDestinationConsent(id: consent.id, rememberForProvider: true) == .started)
        try #require(try Self.rawApproval(f, f.provider.id) == "openAICompatible|https|custom.example|443", "premise: Always persisted a row")

        let reopened = try KlassTermDatabase.open(fileURL: f.url, legacyRegistryURL: nil)
        let registry = AIProviderRegistry(store: GRDBAIProviderStore(queue: reopened.queue), secureStore: f.secure)
        registry.load()
        let parts = Self.sessionParts(registry: registry, provider: f.provider, turns: { _ in [] }, gated: false, holdResponses: false)
        #expect(await parts.session.requestSend(text: "after reopen") == .started)
        await Self.yieldForWork()
        #expect(parts.session.pendingDestinationConsent == nil)
        #expect(await parts.transport.callCount() == 1)
    }

    // MARK: - Review round 1 (findings 4 and 13)

    /// Review finding 4 (Codex 40). A refused attempt must not erase the
    /// "Sent. ..." notice: nothing new was sent and the approval is still
    /// unsaved. The request is held at the transport, so the session is
    /// `.sending` and a new send or a retry of the pending turn is refused.
    /// Production edit that makes this fail: clear
    /// `destinationApprovalNotice` at the top of `requestSend` or
    /// `requestRetry`, before their eligibility guards (current code). The
    /// Allow Once send that starts at the end is the paired positive: a send
    /// that starts clears the notice.
    @Test func refusedAttemptsKeepTheApprovalNoticeAndAStartedSendClearsIt() async throws {
        let f = Self.fixture(holdResponses: true)
        f.providerStore.saveError = ApprovalTestError.write
        f.session.composer.text = "hello"
        guard case .consentRequired(let consent)? = await f.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: consent.id, rememberForProvider: true) == .started)
        try #require(f.session.destinationApprovalNotice == Self.notice, "premise: the approval write failed after the send started")
        try #require(await Self.eventually { await f.transport.callCount() == 1 }, "premise: the request is held at the transport")
        try #require(Self.isSending(f.session), "premise: the session is sending")
        let pendingID = try #require(f.session.turns.last?.id, "premise: the started send appended a turn")

        #expect(await f.session.requestSend(text: "while sending") == .refused, "premise: a send during a request is refused")
        #expect(f.session.destinationApprovalNotice == Self.notice, "a refused send keeps the notice")
        #expect(await f.session.requestRetry(turnID: pendingID) == .refused, "premise: a pending turn cannot be retried")
        #expect(f.session.destinationApprovalNotice == Self.notice, "a refused retry keeps the notice")

        await f.transport.releaseResponses()
        try #require(await Self.eventually { Self.isReady(f.session) }, "premise: the held reply completed")
        guard case .consentRequired(let next) = await f.session.requestSend(text: "next") else {
            Issue.record("premise: with no saved approval the next send asks for consent")
            return
        }
        #expect(await f.session.confirmDestinationConsent(id: next.id) == .started)
        #expect(f.session.destinationApprovalNotice == nil, "permit: a send that starts clears the notice")
    }

    /// Review finding 4 (provider-change half; R9). The notice says Always
    /// Allow was not saved "for this provider"; once the conversation points
    /// at another provider it describes nothing current. Production edit that
    /// makes this fail: leave `destinationApprovalNotice` alone when a
    /// selection change saves a different provider (current code). The
    /// refused update (empty model) is the paired negative: a change that
    /// does not save keeps the notice.
    @Test func changingTheProviderSelectionClearsTheApprovalNotice() async throws {
        let f = Self.fixture()
        let other = AIProviderRecord(name: "Other", kind: .openAICompatible, baseURL: Self.otherURL, defaultModel: "model")
        f.providerStore.rows.append(other)
        f.registry.load()
        try #require(f.registry.providers.contains { $0.id == other.id }, "premise: the second provider is listed")
        f.providerStore.saveError = ApprovalTestError.write
        f.session.composer.text = "hello"
        guard case .consentRequired(let consent)? = await f.session.submitComposer() else {
            Issue.record("premise: the custom send asks for consent")
            return
        }
        #expect(await f.session.confirmComposerConsent(id: consent.id, rememberForProvider: true) == .started)
        try #require(f.session.destinationApprovalNotice == Self.notice, "premise: the approval write failed after the send started")
        try #require(await Self.eventually { Self.isReady(f.session) }, "premise: the reply completed, so selection changes are allowed")

        #expect(f.session.requestSelectionUpdate(APIChatSelectionUpdate(providerID: other.id, model: " ", systemPrompt: nil)) == .refused,
            "premise: a blank model is refused")
        #expect(f.session.destinationApprovalNotice == Self.notice, "a refused selection change keeps the notice")

        #expect(f.session.requestSelectionUpdate(APIChatSelectionUpdate(providerID: other.id, model: "model", systemPrompt: nil)) == .saved,
            "premise: the provider change saved")
        try #require(f.session.record.providerId == other.id, "premise: the conversation now points at the other provider")
        #expect(f.session.destinationApprovalNotice == nil, "the notice about the previous provider is gone")
    }

    /// Review finding 13 (Codex 36; SP1 per provider). Providers A and B
    /// share kind and origin; only A holds an approval. Production edit that
    /// makes this fail: drop `$0.providerId == providerID` from
    /// `hasConversationApproval` (kind and origin still match, so A's row
    /// authorizes B). A's own send starting directly is the paired permit.
    @Test func approvalForOneProviderDoesNotAuthorizeAnotherAtTheSameKindAndOrigin() async throws {
        let a = AIProviderRecord(name: "A", kind: .openAICompatible, baseURL: Self.customURL, defaultModel: "model")
        let b = AIProviderRecord(name: "B", kind: .openAICompatible, baseURL: Self.customURL, defaultModel: "model")
        let store = ApprovalProviderStore(rows: [a, b])
        store.approvals = [Self.approval(a.id, .openAICompatible, Self.customOrigin)]
        let secure = RecordingSecureValueStore(items: [
            AIProviderRegistry.account(for: a.id): "key",
            AIProviderRegistry.account(for: b.id): "key",
        ])
        let registry = AIProviderRegistry(store: store, secureStore: secure)
        registry.load()
        try #require(registry.providers.map(\.id) == [a.id, b.id], "premise: both providers load")
        let sessionA = Self.sessionParts(registry: registry, provider: a, turns: { _ in [] }, gated: false, holdResponses: false)
        let sessionB = Self.sessionParts(registry: registry, provider: b, turns: { _ in [] }, gated: false, holdResponses: false)

        #expect(!registry.hasConversationApproval(providerID: b.id, kind: .openAICompatible, origin: Self.customOrigin))
        #expect(Self.isConsentRequest(await sessionB.session.requestSend(text: "to b")), "B asks for consent despite A's approval")
        #expect(Self.creates(sessionB.chatStore) == 0)
        #expect(await sessionB.transport.callCount() == 0)

        #expect(await sessionA.session.requestSend(text: "to a") == .started, "permit: A's own approval counts")
        #expect(sessionA.session.pendingDestinationConsent == nil)
    }

    // MARK: - Fixtures

    private enum ApprovalTestError: Error { case write, load }

    private static func isSending(_ session: APIChatSession) -> Bool {
        if case .sending = session.state { return true }
        return false
    }

    private static func isReady(_ session: APIChatSession) -> Bool {
        if case .ready = session.state { return true }
        return false
    }

    private struct ApprovalFields: Equatable, CustomStringConvertible {
        let providerId: UUID
        let kind: AIProviderKind
        let scheme: String
        let host: String
        let effectivePort: Int

        init(_ providerId: UUID, _ kind: AIProviderKind, _ origin: APIChatOrigin) {
            self.init(providerId: providerId, kind: kind, scheme: origin.scheme, host: origin.host, effectivePort: origin.effectivePort)
        }

        init(providerId: UUID, kind: AIProviderKind, scheme: String, host: String, effectivePort: Int) {
            self.providerId = providerId
            self.kind = kind
            self.scheme = scheme
            self.host = host
            self.effectivePort = effectivePort
        }

        var description: String { "\(providerId)|\(kind)|\(scheme)://\(host):\(effectivePort)" }
    }

    private static func fields(_ approval: AIProviderConversationApproval) -> ApprovalFields {
        ApprovalFields(providerId: approval.providerId, kind: approval.kind, scheme: approval.scheme, host: approval.host, effectivePort: approval.effectivePort)
    }

    private static func approval(_ providerID: UUID, _ kind: AIProviderKind, _ origin: APIChatOrigin) -> AIProviderConversationApproval {
        AIProviderConversationApproval(providerId: providerID, kind: kind, origin: origin, approvedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private struct SessionParts {
        let session: APIChatSession
        let chatStore: FakeAPIChatStore
        let transport: ApprovalTransport
        let gate: ApprovalPreparationGate
    }

    private struct Fixture {
        let session: APIChatSession
        let registry: AIProviderRegistry
        let providerStore: ApprovalProviderStore
        let provider: AIProviderRecord
        let secure: RecordingSecureValueStore
        let chatStore: FakeAPIChatStore
        let transport: ApprovalTransport
        let gate: ApprovalPreparationGate
        let account: String
    }

    private struct GRDBFixture {
        let url: URL
        let database: KlassTermDatabase
        let providerStore: GRDBAIProviderStore
        let registry: AIProviderRegistry
        let secure: RecordingSecureValueStore
        let provider: AIProviderRecord
        let session: APIChatSession
        let chatStore: FakeAPIChatStore
        let transport: ApprovalTransport
        let gate: ApprovalPreparationGate
    }

    /// A keyed custom provider (`https://custom.example/v1`, model `model`)
    /// over `ApprovalProviderStore`. `seed` rows are written into the fake
    /// before the registry loads.
    private static func fixture(
        baseURL: String = customURL,
        secret: String? = "key",
        seed: [(AIProviderKind, APIChatOrigin)] = [],
        failedTurn: Bool = false,
        overflowHistory: Bool = false,
        gated: Bool = false,
        holdResponses: Bool = false,
        registryReadOnly: Bool = false,
        chatStoreReadOnly: Bool = false,
        approvalLoadFails: Bool = false
    ) -> Fixture {
        let provider = AIProviderRecord(name: "Custom", kind: .openAICompatible, baseURL: baseURL, defaultModel: "model")
        let account = AIProviderRegistry.account(for: provider.id)
        let providerStore = ApprovalProviderStore(rows: [provider])
        providerStore.approvals = seed.map { approval(provider.id, $0.0, $0.1) }
        if approvalLoadFails { providerStore.loadError = ApprovalTestError.load }
        let secure = RecordingSecureValueStore(items: secret.map { [account: $0] } ?? [:])
        let registry = AIProviderRegistry(store: providerStore, secureStore: secure, isReadOnly: registryReadOnly)
        registry.load()
        let parts = sessionParts(
            registry: registry,
            provider: provider,
            turns: { paneID in turns(paneID: paneID, failedTurn: failedTurn, overflowHistory: overflowHistory) },
            gated: gated,
            holdResponses: holdResponses
        )
        parts.chatStore.isReadOnly = chatStoreReadOnly
        return Fixture(
            session: parts.session,
            registry: registry,
            providerStore: providerStore,
            provider: provider,
            secure: secure,
            chatStore: parts.chatStore,
            transport: parts.transport,
            gate: parts.gate,
            account: account
        )
    }

    private static func grdbFixture(gated: Bool = false, failedTurn: Bool = false) throws -> GRDBFixture {
        let dir = TestScratch.root.appendingPathComponent("api-chat-approval-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("klassterm.sqlite")
        let database = try KlassTermDatabase.open(fileURL: url, legacyRegistryURL: nil)
        let providerStore = GRDBAIProviderStore(queue: database.queue)
        let provider = AIProviderRecord(name: "Custom", kind: .openAICompatible, baseURL: customURL, defaultModel: "model")
        try providerStore.insert(provider)
        let secure = RecordingSecureValueStore(items: [AIProviderRegistry.account(for: provider.id): "key"])
        let registry = AIProviderRegistry(store: providerStore, secureStore: secure)
        registry.load()
        let parts = sessionParts(
            registry: registry,
            provider: provider,
            turns: { paneID in turns(paneID: paneID, failedTurn: failedTurn, overflowHistory: false) },
            gated: gated,
            holdResponses: false
        )
        return GRDBFixture(
            url: url,
            database: database,
            providerStore: providerStore,
            registry: registry,
            secure: secure,
            provider: provider,
            session: parts.session,
            chatStore: parts.chatStore,
            transport: parts.transport,
            gate: parts.gate
        )
    }

    private static func sessionParts(
        registry: AIProviderRegistry,
        provider: AIProviderRecord,
        turns makeTurns: (PaneID) -> [APIChatTurnRecord],
        gated: Bool,
        holdResponses: Bool
    ) -> SessionParts {
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/api-chat-approval",
            displayName: "Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let turns = makeTurns(pane.id)
        let record = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        let chatStore = FakeAPIChatStore(pane: record, turns: turns)
        let transport = ApprovalTransport(holdResponses: holdResponses)
        let gate = ApprovalPreparationGate(released: !gated)
        let session = APIChatSession(
            pane: pane,
            record: record,
            turns: turns,
            providers: registry,
            store: chatStore,
            client: APIChatClient(transport: transport, beforePreparation: { await gate.pause() })
        )
        return SessionParts(session: session, chatStore: chatStore, transport: transport, gate: gate)
    }

    /// Optional history: four completed turns whose control characters
    /// escape past the 4 MiB wire limit (the existing
    /// `encodedWireOverflowKeepsTheDraftAndCreatesNoTurn` fixture), then an
    /// optional failed last turn (timeout).
    private static func turns(paneID: PaneID, failedTurn: Bool, overflowHistory: Bool) -> [APIChatTurnRecord] {
        var turns: [APIChatTurnRecord] = []
        if overflowHistory {
            let escaped = String(repeating: "\u{0001}", count: 200_000)
            for ordinal in 0..<4 {
                turns.append(APIChatTurnRecord(
                    paneId: paneID,
                    ordinal: ordinal,
                    userText: "u",
                    assistantText: escaped,
                    assistantBytes: escaped.utf8.count,
                    state: .complete,
                    providerNameAtSend: "Custom",
                    modelAtSend: "model"
                ))
            }
        }
        if failedTurn {
            turns.append(APIChatTurnRecord(
                paneId: paneID,
                ordinal: turns.count,
                userText: "retry this",
                state: .failed,
                failureCode: .timeout,
                providerNameAtSend: "Custom",
                modelAtSend: "model"
            ))
        }
        return turns
    }

    private static func draft(name: String = "Custom", baseURL: String, replacementCredential: String? = nil) -> AIProviderDraft {
        AIProviderDraft(name: name, kind: .openAICompatible, baseURL: baseURL, defaultModel: "model", replacementCredential: replacementCredential)
    }

    private static func requireTable(_ f: GRDBFixture) throws {
        let exists = try f.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'aiProviderConversationApproval'")
        }
        try #require(exists == 1, "v22 creates aiProviderConversationApproval (row D25)")
    }

    private static func insertApproval(_ f: GRDBFixture, providerID: UUID, approvedAt: String = approvedAtText) throws {
        try f.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO aiProviderConversationApproval (providerId, kind, scheme, host, effectivePort, approvedAt)
                VALUES (?, 'openAICompatible', 'https', 'custom.example', 443, ?)
                """, arguments: [providerID.uuidString.lowercased(), approvedAt])
        }
    }

    private static func count(_ f: GRDBFixture, _ providerID: UUID) throws -> Int? {
        try f.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM aiProviderConversationApproval WHERE providerId = ?",
                             arguments: [providerID.uuidString.lowercased()])
        }
    }

    private static func rawApproval(_ f: GRDBFixture, _ providerID: UUID) throws -> String? {
        try f.database.queue.read {
            try String.fetchOne($0, sql: """
                SELECT kind || '|' || scheme || '|' || host || '|' || effectivePort
                FROM aiProviderConversationApproval WHERE providerId = ?
                """, arguments: [providerID.uuidString.lowercased()])
        }
    }

    private static func creates(_ store: FakeAPIChatStore) -> Int {
        store.calls.filter { if case .create = $0 { true } else { false } }.count
    }

    private static func isConsentRequest(_ result: APIChatActionResult?) -> Bool {
        if case .consentRequired? = result { return true }
        return false
    }

    private static func isPreparing(_ session: APIChatSession) -> Bool {
        if case .preparing = session.state { return true }
        return false
    }

    private static func yieldForWork() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// Bounded entry check (200 yields): `false` if preparation is never
    /// reached, so a refused or prompting request cannot hang the test.
    private static func gateEntered(_ gate: ApprovalPreparationGate) async -> Bool {
        for _ in 0..<200 {
            if await gate.hasEntered() { return true }
            await Task.yield()
        }
        return await gate.hasEntered()
    }

    /// Bounded wait (200 yields) for an asynchronous condition.
    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }
}

/// An in-memory provider store that holds conversation approvals. Tests
/// write `approvals` directly to stand in for another writer.
@MainActor
private final class ApprovalProviderStore: AIProviderStore {
    private enum Failure: Error { case loadAfterWrite }

    var rows: [AIProviderRecord]
    var tombstones: [String] = []
    var approvals: [AIProviderConversationApproval] = []
    var loadError: Error?
    var saveError: Error?
    var deleteError: Error?
    /// When set, the first approval load after a successful save or delete
    /// throws (once).
    var failFirstLoadAfterWrite = false
    var onSave: (() -> Void)?
    private var failNextLoad = false
    private(set) var loadCount = 0
    private(set) var saveAttempts: [AIProviderConversationApproval] = []
    private(set) var deleteAttempts: [UUID] = []

    init(rows: [AIProviderRecord]) { self.rows = rows }

    func loadAll() throws -> [AIProviderRecord] { rows }
    func insert(_ record: AIProviderRecord) throws { rows.append(record) }
    func update(_ record: AIProviderRecord) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else { return }
        rows[index] = record
    }
    func delete(id: UUID, tombstoningAccount account: String) throws {
        rows.removeAll { $0.id == id }
        approvals.removeAll { $0.providerId == id }
        tombstones.append(account)
    }
    func insertTombstone(account: String) throws { tombstones.append(account) }
    func deleteTombstone(account: String) throws { tombstones.removeAll { $0 == account } }
    func loadTombstones() throws -> [String] { tombstones }

    func loadConversationApprovals() throws -> [AIProviderConversationApproval] {
        loadCount += 1
        if failNextLoad {
            failNextLoad = false
            throw Failure.loadAfterWrite
        }
        if let loadError { throw loadError }
        return approvals
    }

    func saveConversationApproval(_ approval: AIProviderConversationApproval) throws {
        saveAttempts.append(approval)
        onSave?()
        if let saveError { throw saveError }
        approvals.removeAll { $0.providerId == approval.providerId }
        approvals.append(approval)
        armLoadFailureAfterWrite()
    }

    func deleteConversationApproval(providerID: UUID) throws {
        deleteAttempts.append(providerID)
        if let deleteError { throw deleteError }
        approvals.removeAll { $0.providerId == providerID }
        armLoadFailureAfterWrite()
    }

    private func armLoadFailureAfterWrite() {
        guard failFirstLoadAfterWrite else { return }
        failFirstLoadAfterWrite = false
        failNextLoad = true
    }
}

/// Pauses `APIChatClient.prepare` until released (copied from the private
/// gate in `APIChatPaneIntegrationTests`, with an initially released mode
/// for ungated fixtures).
private actor ApprovalPreparationGate {
    private var entered = false
    private var entries = 0
    private var released: Bool
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(released: Bool) { self.released = released }

    func pause() async {
        entered = true
        entries += 1
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func hasEntered() -> Bool { entered }
    /// How many preparations have reached the gate.
    func entryCount() -> Int { entries }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

/// Records each request and answers with one OpenAI-compatible reply. With
/// `holdResponses`, each call waits until `releaseResponses()`.
private actor ApprovalTransport: APIChatTransport {
    private var requests: [URLRequest] = []
    private var holdResponses: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(holdResponses: Bool) { self.holdResponses = holdResponses }

    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        requests.append(request)
        if holdResponses {
            await withCheckedContinuation { waiters.append($0) }
        }
        return APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"choices":[{"message":{"content":"answer"}}]}"#.utf8)
        )
    }

    func callCount() -> Int { requests.count }
    func recordedRequests() -> [URLRequest] { requests }

    func releaseResponses() {
        holdResponses = false
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
