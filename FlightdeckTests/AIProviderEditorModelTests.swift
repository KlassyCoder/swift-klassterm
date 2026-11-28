import Foundation
import Testing
@testable import Flightdeck

/// Which draft field a direct (non-invalidating) write targets, for
/// `consentIsRefusedAfterADirectDraftWriteChangesTheOriginOrKind`.
enum DirectDraftWrite: String, CaseIterable, CustomStringConvertible, Sendable {
    case baseURL
    case kind

    var description: String { rawValue }
}

@MainActor
@Suite("AI provider editor connection test")
struct AIProviderEditorModelTests {
    /// Amendment 2 / R20. Production edit that makes this fail: treat a
    /// bounded model-list failure as truncated success, clear prior choices,
    /// change the typed default, or persist the transient provider.
    @Test(arguments: [APIChatFailure.tooManyModels, APIChatFailure.responseTooLarge])
    func boundedModelListFailurePreservesDefaultPriorListAndStore(
        _ expectedFailure: APIChatFailure
    ) async {
        let store = RecordingEditorProviderStore()
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: store, secureStore: secure)
        registry.load()
        let lister = RecordingProviderModelLister(result: .failure(expectedFailure))
        let prior = [AIModelDescriptor(id: "prior-model")]
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "keep-custom-model"),
            registry: registry,
            modelLister: lister,
            discoveredModels: prior
        )

        await model.testConnection()

        #expect(await lister.recordedCalls().count == 1)
        #expect(await lister.recordedCalls().first?.credential == nil)
        #expect(secure.reads.isEmpty)
        #expect(model.connectionTestState == .failed(.request(expectedFailure)))
        #expect(model.draft.defaultModel == "keep-custom-model")
        #expect(model.discoveredModels == prior)
        #expect(store.insertCount == 0)
        #expect(store.updateCount == 0)
        #expect(store.deleteCount == 0)
    }

    /// Amendment 2 / R20 success permit. Production edit that makes this
    /// fail: auto-select the first returned model or discard the complete
    /// discovered list instead of exposing it to the picker.
    @Test func successfulProbeExposesModelsWithoutAutoSelectingOne() async {
        let store = RecordingEditorProviderStore()
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: store, secureStore: secure)
        registry.load()
        let expected = [AIModelDescriptor(id: "model-a"), AIModelDescriptor(id: "model-b")]
        let lister = RecordingProviderModelLister(result: .success(expected))
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "custom-not-listed"),
            registry: registry,
            modelLister: lister
        )

        await model.testConnection()

        #expect(await lister.recordedCalls().count == 1)
        #expect(await lister.recordedCalls().first?.credential == nil)
        #expect(secure.reads.isEmpty)
        #expect(model.discoveredModels == expected)
        #expect(model.connectionTestState == .succeeded(modelCount: 2, authentication: .anonymous))
        #expect(model.draft.defaultModel == "custom-not-listed")
        #expect(store.insertCount == 0)
        #expect(store.updateCount == 0)
        #expect(store.deleteCount == 0)
    }

    /// Amendment 9 A9-R13 editor probe reader. Production edit that makes
    /// this fail: change either byte bound in `AIProviderEditorModel`
    /// `validationError()` to `.count` and let Test Connection reach a probe.
    @Test func testConnectionRejectsOverCapUTF8DraftFieldsBeforeListerOrCredentialRead() async throws {
        let prefix = "https://example.com/"
        let asciiBase = prefix + String(repeating: "a", count: APIChatLimits.baseURLBytes - prefix.utf8.count)
        let multibyteBase = prefix + String(repeating: "é", count: APIChatLimits.baseURLBytes - prefix.utf8.count)
        let asciiModel = String(repeating: "m", count: APIChatLimits.modelIdentifierBytes)
        let multibyteModel = String(repeating: "é", count: APIChatLimits.modelIdentifierBytes)
        try #require(URLComponents(string: asciiBase)?.host == "example.com")
        try #require(URLComponents(string: multibyteBase)?.host == "example.com")
        try #require(asciiBase.utf8.count == APIChatLimits.baseURLBytes)
        try #require(multibyteBase.count == asciiBase.count)
        try #require(multibyteBase.utf8.count > APIChatLimits.baseURLBytes)
        try #require(asciiModel.utf8.count == APIChatLimits.modelIdentifierBytes)
        try #require(multibyteModel.count == asciiModel.count)
        try #require(multibyteModel.utf8.count > APIChatLimits.modelIdentifierBytes)

        let permittedSecure = RecordingSecureValueStore()
        let permittedRegistry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: permittedSecure)
        permittedRegistry.load()
        let permittedLister = RecordingProviderModelLister(result: .success([]))
        let permitted = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: asciiModel, baseURL: asciiBase),
            registry: permittedRegistry,
            modelLister: permittedLister
        )
        await permitted.testConnection()
        #expect(await permittedLister.recordedCalls().count == 1)
        #expect(permitted.connectionTestState == .succeeded(modelCount: 0, authentication: .anonymous))
        #expect(permittedSecure.reads.isEmpty)

        for (baseURL, model, error) in [
            (asciiBase + "a", "model", AIProviderValidationError.baseURLTooLarge),
            (multibyteBase, "model", .baseURLTooLarge),
            ("https://example.com/v1", asciiModel + "m", .modelTooLarge),
            ("https://example.com/v1", multibyteModel, .modelTooLarge),
        ] {
            let secure = RecordingSecureValueStore()
            let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: secure)
            registry.load()
            let lister = RecordingProviderModelLister(result: .success([]))
            let modelUnderTest = AIProviderEditorModel(
                existingProviderID: nil,
                draft: Self.draft(defaultModel: model, baseURL: baseURL),
                registry: registry,
                modelLister: lister
            )
            await modelUnderTest.testConnection()
            #expect(modelUnderTest.connectionTestState == .failed(.validation(error)))
            #expect(await lister.recordedCalls().isEmpty)
            #expect(secure.reads.isEmpty)
        }
    }

    /// Amendment 2 credential source and permit. Production edit that makes
    /// this fail: read a stored credential despite typed replacement text,
    /// or resolve an edit credential through a provider name instead of its
    /// stable UUID account with interaction disabled.
    @Test func typedCredentialWinsAndBlankEditCredentialReadsStableAccountOnce() async {
        let provider = Self.provider(baseURL: AIProviderPreset.openAIBaseURL)
        let account = AIProviderRegistry.account(for: provider.id)

        let typedStore = RecordingEditorProviderStore(rows: [provider])
        let typedSecure = RecordingSecureValueStore(items: [account: "stored-key"])
        let typedRegistry = AIProviderRegistry(store: typedStore, secureStore: typedSecure)
        typedRegistry.load()
        let typedLister = RecordingProviderModelLister(result: .success([]))
        let typedModel = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(defaultModel: "model", replacementCredential: "typed-key", baseURL: AIProviderPreset.openAIBaseURL),
            registry: typedRegistry,
            modelLister: typedLister
        )
        await typedModel.testConnection()
        let typedCalls = await typedLister.recordedCalls()
        #expect(typedCalls.count == 1)
        #expect(typedCalls.first?.credential == "typed-key")
        #expect(typedSecure.reads.isEmpty)

        let storedStore = RecordingEditorProviderStore(rows: [provider])
        let storedSecure = RecordingSecureValueStore(items: [account: "stored-key"])
        let storedRegistry = AIProviderRegistry(store: storedStore, secureStore: storedSecure)
        storedRegistry.load()
        let storedLister = RecordingProviderModelLister(result: .success([]))
        let storedModel = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(defaultModel: "model", replacementCredential: "", baseURL: AIProviderPreset.openAIBaseURL),
            registry: storedRegistry,
            modelLister: storedLister
        )
        await storedModel.testConnection()
        let storedCalls = await storedLister.recordedCalls()
        #expect(storedCalls.count == 1)
        #expect(storedCalls.first?.credential == "stored-key")
        #expect(storedSecure.reads.count == 1)
        #expect(storedSecure.reads.first?.account == account)
        #expect(storedSecure.reads.first?.allowUserInteraction == false)
    }

    /// R6/R7 / SP7 optional-key recovery. Production edit that makes this
    /// fail: map a missing secure item for an existing OpenAI-compatible
    /// provider to a local credential error instead of probing anonymously.
    @Test func existingKeylessOpenAICompatibleProviderTestsAnonymouslyAfterNotFound() async {
        let provider = Self.provider(baseURL: AIProviderPreset.openAIBaseURL)
        let account = AIProviderRegistry.account(for: provider.id)
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(
            store: RecordingEditorProviderStore(rows: [provider]),
            secureStore: secure
        )
        registry.load()
        let discovered = [AIModelDescriptor(id: "anonymous-model")]
        let lister = RecordingProviderModelLister(result: .success(discovered))
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(
                defaultModel: provider.defaultModel,
                replacementCredential: "",
                baseURL: AIProviderPreset.openAIBaseURL
            ),
            registry: registry,
            modelLister: lister
        )

        await model.testConnection()

        #expect(secure.reads.count == 1)
        #expect(secure.reads.first?.account == account)
        #expect(secure.reads.first?.allowUserInteraction == false)
        let calls = await lister.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls.first?.credential == nil)
        #expect(model.discoveredModels == discovered)
        #expect(model.connectionTestState == .succeeded(modelCount: 1, authentication: .anonymous))
    }

    /// Amendment 2 duplicate-probe refusal and completion permit. Production
    /// edit that makes this fail: begin a second list request while the first
    /// action is suspended, or fail to publish the first request's result.
    @Test func secondProbeIsRefusedWhileTheFirstIsTesting() async {
        let store = RecordingEditorProviderStore()
        let registry = AIProviderRegistry(store: store, secureStore: RecordingSecureValueStore())
        registry.load()
        let lister = RecordingProviderModelLister()
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "keep"),
            registry: registry,
            modelLister: lister
        )

        let first = Task { await model.testConnection() }
        await Self.yieldForWork()
        let second = Task { await model.testConnection() }
        await second.value
        #expect(await lister.recordedCalls().count == 1)

        let discovered = [AIModelDescriptor(id: "one")]
        await lister.resumeNext(with: .success(discovered))
        await first.value
        #expect(model.discoveredModels == discovered)
        #expect(model.connectionTestState == .succeeded(modelCount: 1, authentication: .anonymous))
        #expect(model.draft.defaultModel == "keep")
    }

    /// C24 / DC-SP12. Production edit that makes this fail: classify either
    /// exact official preset as custom, omit its typed key, or report an
    /// anonymous result after the user explicitly requested the official
    /// connection test.
    @Test func exactOfficialPresetsAuthenticateDirectlyWithoutCustomConsent() async {
        let fixtures: [(kind: AIProviderKind, baseURL: String)] = [
            (.openAICompatible, AIProviderPreset.openAIBaseURL),
            (.anthropic, AIProviderPreset.anthropicBaseURL),
        ]
        for fixture in fixtures {
            let store = RecordingEditorProviderStore()
            let secure = RecordingSecureValueStore()
            let registry = AIProviderRegistry(store: store, secureStore: secure)
            registry.load()
            let lister = RecordingProviderModelLister(result: .success([AIModelDescriptor(id: "official-model")]))
            let model = AIProviderEditorModel(
                existingProviderID: nil,
                draft: Self.draft(
                    defaultModel: "keep",
                    replacementCredential: "official-test-key",
                    kind: fixture.kind,
                    baseURL: fixture.baseURL
                ),
                registry: registry,
                modelLister: lister
            )

            await model.testConnection()

            let calls = await lister.recordedCalls()
            #expect(calls.count == 1)
            #expect(calls.first?.credential == "official-test-key")
            #expect(secure.reads.isEmpty)
            #expect(model.connectionTestState == .succeeded(modelCount: 1, authentication: .authenticated))
            #expect(model.draft.defaultModel == "keep")
        }
    }

    /// C2/C4/C19 and DC-SP2/DC-SP3/DC-SP5. Production edit that makes this
    /// fail: read the stored key during the anonymous custom probe, fail to
    /// consume the consent before the read, or let the token authorize a
    /// second authenticated request.
    @Test func customProbeIsAnonymousThenConfirmedConsentReadsOneStoredKeyOnce() async throws {
        let provider = Self.provider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let secure = RecordingSecureValueStore(items: [account: "stored-key"])
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(rows: [provider]), secureStore: secure)
        registry.load()
        let prior = [AIModelDescriptor(id: "prior")]
        let lister = RecordingProviderModelLister(results: [
            .failure(.credentialRejected),
            .success([AIModelDescriptor(id: "authenticated")]),
        ])
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(defaultModel: "keep", replacementCredential: "", baseURL: "https://custom.example/v1"),
            registry: registry,
            modelLister: lister,
            discoveredModels: prior
        )

        await model.testConnection()
        let firstCalls = await lister.recordedCalls()
        #expect(firstCalls.count == 1)
        #expect(firstCalls.first?.credential == nil)
        #expect(secure.reads.isEmpty)
        #expect(model.discoveredModels == prior)
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected destination consent after anonymous 401/403, got \(model.connectionTestState)")
            return
        }
        #expect(consent.origin.displayName == "https://custom.example")
        #expect(consent.payloadClass == .modelDiscoveryCredential)

        await model.confirmConnectionTestConsent(id: consent.id)
        let confirmedCalls = await lister.recordedCalls()
        #expect(secure.reads.count == 1)
        #expect(secure.reads.first?.allowUserInteraction == false)
        #expect(confirmedCalls.count == 2)
        #expect(confirmedCalls.last?.credential == "stored-key")
        #expect(model.connectionTestState == .succeeded(modelCount: 1, authentication: .authenticated))
        #expect(model.discoveredModels == [AIModelDescriptor(id: "authenticated")])

        await model.confirmConnectionTestConsent(id: consent.id)
        #expect(secure.reads.count == 1)
        #expect(await lister.recordedCalls().count == 2)
    }

    /// C2 without an available credential. Production edit that makes this
    /// fail: publish consent that cannot continue, call the anonymous 401 an
    /// authenticated failure, or erase the typed default/prior model list.
    @Test func customAnonymousAuthenticationRequirementWithoutCredentialDoesNotOfferConsent() async {
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: secure)
        registry.load()
        let prior = [AIModelDescriptor(id: "prior")]
        let lister = RecordingProviderModelLister(result: .failure(.credentialRejected))
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "keep", replacementCredential: nil, baseURL: "https://custom.example/v1"),
            registry: registry,
            modelLister: lister,
            discoveredModels: prior
        )

        await model.testConnection()

        let calls = await lister.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls.first?.credential == nil)
        #expect(secure.reads.isEmpty)
        #expect(model.connectionTestState == .reachableAuthenticationRequired(
            APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443)
        ))
        #expect(model.discoveredModels == prior)
        #expect(model.draft.defaultModel == "keep")
    }

    /// C7. Production edit that makes this fail: read the stored credential
    /// before consent, retry anonymously after the confirmed read reports
    /// missing, or leave the consumed token reusable.
    @Test func missingStoredCredentialAfterConfirmationConsumesConsentWithoutSecondRequest() async {
        let provider = Self.provider(baseURL: "https://custom.example/v1")
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(rows: [provider]), secureStore: secure)
        registry.load()
        let lister = RecordingProviderModelLister(result: .failure(.credentialRejected))
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(defaultModel: "keep", replacementCredential: "", baseURL: "https://custom.example/v1"),
            registry: registry,
            modelLister: lister
        )

        await model.testConnection()
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected consent before stored-key resolution")
            return
        }
        #expect(secure.reads.isEmpty)
        await model.confirmConnectionTestConsent(id: consent.id)

        #expect(secure.reads.count == 1)
        #expect(await lister.recordedCalls().count == 1)
        #expect(model.connectionTestState == .reachableAuthenticationRequired(consent.origin))
        await model.confirmConnectionTestConsent(id: consent.id)
        #expect(secure.reads.count == 1)
    }

    /// C8 / DC-SP9. Production edit that makes this fail: call an
    /// authenticated 401/403 success, clear prior choices/default, or retry
    /// the authenticated probe automatically.
    @Test func authenticatedCustomProbeRejectionPreservesPriorStateWithoutRetry() async {
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: secure)
        registry.load()
        let prior = [AIModelDescriptor(id: "prior")]
        let lister = RecordingProviderModelLister(results: [
            .failure(.credentialRejected),
            .failure(.credentialRejected),
        ])
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "keep", replacementCredential: "typed-key", baseURL: "https://custom.example/v1"),
            registry: registry,
            modelLister: lister,
            discoveredModels: prior
        )

        await model.testConnection()
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected consent after anonymous rejection")
            return
        }
        await model.confirmConnectionTestConsent(id: consent.id)

        let calls = await lister.recordedCalls()
        #expect(calls.count == 2)
        #expect(calls.first?.credential == nil)
        #expect(calls.last?.credential == "typed-key")
        #expect(model.connectionTestState == .failed(.request(.credentialRejected)))
        #expect(model.discoveredModels == prior)
        #expect(model.draft.defaultModel == "keep")
        #expect(secure.reads.isEmpty)
    }

    /// C3. Production edit that makes this fail: resolve a credential or
    /// issue another request after the user declines the custom-origin
    /// model-discovery prompt.
    @Test func decliningCustomProbeConsentPerformsNoCredentialReadOrSecondRequest() async {
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: secure)
        registry.load()
        let prior = [AIModelDescriptor(id: "prior")]
        let lister = RecordingProviderModelLister(result: .failure(.credentialRejected))
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "keep", replacementCredential: "typed-key"),
            registry: registry,
            modelLister: lister,
            discoveredModels: prior
        )

        await model.testConnection()
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected custom probe consent")
            return
        }
        model.declineConnectionTestConsent(id: consent.id)
        await model.confirmConnectionTestConsent(id: consent.id)

        #expect(await lister.recordedCalls().count == 1)
        #expect(secure.reads.isEmpty)
        #expect(model.discoveredModels == prior)
        #expect(model.draft.defaultModel == "keep")
    }

    /// C5 / DC-SP7. Production edit that makes this fail: retain an old
    /// custom-origin token after the base URL changes, read the key, or send
    /// to either origin when the stale token is confirmed.
    @Test func editingOriginInvalidatesPendingProbeConsentBeforeCredentialRead() async {
        let provider = Self.provider(baseURL: "https://origin-a.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let secure = RecordingSecureValueStore(items: [account: "stored-key"])
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(rows: [provider]), secureStore: secure)
        registry.load()
        let lister = RecordingProviderModelLister(result: .failure(.credentialRejected))
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(defaultModel: "keep", replacementCredential: "", baseURL: "https://origin-a.example/v1"),
            registry: registry,
            modelLister: lister,
            discoveredModels: [AIModelDescriptor(id: "prior")]
        )

        await model.testConnection()
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected consent for origin A")
            return
        }
        model.updateBaseURL("https://origin-b.example/v1")
        await model.confirmConnectionTestConsent(id: consent.id)

        #expect(model.draft.baseURL == "https://origin-b.example/v1")
        #expect(model.discoveredModels.isEmpty)
        #expect(secure.reads.isEmpty)
        #expect(await lister.recordedCalls().count == 1)
    }

    /// C5 kind-edit branch. Production edit that makes this fail: retain a
    /// pending token after the wire kind changes, keep stale discoveries, or
    /// resolve the credential when the old token is confirmed.
    @Test func editingProviderKindInvalidatesPendingProbeConsentBeforeCredentialRead() async {
        let provider = Self.provider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let secure = RecordingSecureValueStore(items: [account: "stored-key"])
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(rows: [provider]), secureStore: secure)
        registry.load()
        let lister = RecordingProviderModelLister(result: .failure(.credentialRejected))
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(defaultModel: "keep", replacementCredential: "", baseURL: provider.baseURL),
            registry: registry,
            modelLister: lister,
            discoveredModels: [AIModelDescriptor(id: "prior")]
        )

        await model.testConnection()
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected consent before changing provider kind")
            return
        }
        model.updateKind(.anthropic)
        await model.confirmConnectionTestConsent(id: consent.id)

        #expect(model.draft.kind == .anthropic)
        #expect(model.discoveredModels.isEmpty)
        #expect(secure.reads.isEmpty)
        #expect(await lister.recordedCalls().count == 1)
    }

    /// C6. Production edit that makes this fail: apply an anonymous probe's
    /// late models or status after the base URL changed while it was
    /// suspended.
    @Test func editingOriginWhileAnonymousProbeIsSuspendedDiscardsTheLateResult() async {
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: secure)
        registry.load()
        let lister = RecordingProviderModelLister()
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "keep"),
            registry: registry,
            modelLister: lister,
            discoveredModels: [AIModelDescriptor(id: "prior")]
        )

        let probe = Task { await model.testConnection() }
        await Self.yieldForWork()
        #expect(await lister.recordedCalls().first?.credential == nil)
        model.updateBaseURL("https://edited.example/v1")
        await lister.resumeNext(with: .success([AIModelDescriptor(id: "stale")]))
        await probe.value

        #expect(model.draft.baseURL == "https://edited.example/v1")
        #expect(model.discoveredModels.isEmpty)
        #expect(model.connectionTestState == .idle)
        #expect(secure.reads.isEmpty)
    }

    // MARK: - AI Provider Settings Redesign (PS27, PS28, PS30, PS35, titles)

    /// PS27. Production edit that makes this fail: leave the Anthropic
    /// choice's max-tokens field blank (Save is then refused), overwrite a
    /// typed value on a kind or preset change, or clear it when switching
    /// back to an OpenAI-compatible preset.
    @Test func anthropicChoicePrefillsOnlyABlankMaxTokensField() {
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: RecordingSecureValueStore())
        registry.load()

        let blank = AIProviderEditorModel(
            existingProviderID: nil,
            draft: AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", defaultModel: "m"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([]))
        )
        #expect(blank.draft.maxOutputTokensText == "", "premise: the tokens field starts blank")
        blank.applyTypeChoice(.anthropic)
        #expect(blank.draft.kind == .anthropic)
        #expect(blank.draft.baseURL == "https://api.anthropic.com")
        #expect(blank.draft.maxOutputTokensText == "4096")

        let typed = AIProviderEditorModel(
            existingProviderID: nil,
            draft: AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", defaultModel: "m", maxOutputTokensText: "8000"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([]))
        )
        typed.applyTypeChoice(.anthropic)
        #expect(typed.draft.kind == .anthropic)
        #expect(typed.draft.maxOutputTokensText == "8000")
        typed.applyTypeChoice(.lmStudio)
        #expect(typed.draft.kind == .openAICompatible)
        #expect(typed.draft.baseURL == "http://localhost:1234/v1")
        #expect(typed.draft.maxOutputTokensText == "8000")
        typed.applyTypeChoice(.openAI)
        #expect(typed.draft.baseURL == "https://api.openai.com/v1")
        #expect(typed.draft.maxOutputTokensText == "8000")

        let viaKind = AIProviderEditorModel(
            existingProviderID: nil,
            draft: AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([]))
        )
        viaKind.selectKind(.anthropic)
        #expect(viaKind.draft.kind == .anthropic)
        #expect(viaKind.draft.maxOutputTokensText == "4096")
    }

    /// PS28. Production edit that makes this fail: leave a preset base URL
    /// in place when a Custom option is chosen (the picker snaps back to the
    /// preset), clear it by direct assignment instead of `updateBaseURL`
    /// (discoveries survive), or erase a typed base URL that matches no
    /// preset.
    @Test func customChoiceClearsOnlyAPresetBaseURLThroughTheInvalidatingPath() throws {
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: RecordingSecureValueStore())
        registry.load()

        let preset = AIProviderEditorModel(
            existingProviderID: nil,
            draft: AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", defaultModel: "m"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([])),
            discoveredModels: [AIModelDescriptor(id: "prior")]
        )
        try #require(preset.discoveredModels.count == 1, "premise: a prior discovery exists to be invalidated")
        preset.applyTypeChoice(.customOpenAICompatible)
        #expect(preset.draft.kind == .openAICompatible)
        #expect(preset.draft.baseURL == "")
        #expect(preset.discoveredModels.isEmpty)
        #expect(preset.connectionTestState == .idle)
        #expect(preset.typeChoice == .customOpenAICompatible)

        let typed = AIProviderEditorModel(
            existingProviderID: nil,
            draft: AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([]))
        )
        typed.applyTypeChoice(.customAnthropic)
        #expect(typed.draft.kind == .anthropic)
        #expect(typed.draft.baseURL == "https://custom.example/v1")
        #expect(typed.typeChoice == .customAnthropic)
    }

    /// Amendment 1 A1-T1 (finding 1, PS28 restated): a Custom choice clears
    /// a base URL that exactly matches any built-in preset endpoint, of
    /// either kind. `updateKind` alone already clears discoveries and state,
    /// so the discriminating assertion is the base URL. Production edit that
    /// makes this fail: match the base URL against the newly selected kind
    /// only (a preset of the other kind survives a Custom choice).
    @Test func customChoiceOfTheOtherKindClearsAPresetBaseURLOfEitherKind() throws {
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: RecordingSecureValueStore())
        registry.load()
        let table: [(kind: AIProviderKind, baseURL: String, tokens: String, choice: AIProviderTypeChoice, expectedKind: AIProviderKind)] = [
            (.openAICompatible, "https://api.openai.com/v1", "", .customAnthropic, .anthropic),
            (.openAICompatible, "http://localhost:1234/v1", "", .customAnthropic, .anthropic),
            (.anthropic, "https://api.anthropic.com", "4096", .customOpenAICompatible, .openAICompatible),
        ]
        for row in table {
            let model = AIProviderEditorModel(
                existingProviderID: nil,
                draft: AIProviderDraft(name: "N", kind: row.kind, baseURL: row.baseURL, defaultModel: "m", maxOutputTokensText: row.tokens),
                registry: registry,
                modelLister: RecordingProviderModelLister(result: .success([])),
                discoveredModels: [AIModelDescriptor(id: "prior")]
            )
            try #require(model.typeChoice != row.choice, "premise: the start URL is a preset, not already the chosen Custom option")

            model.applyTypeChoice(row.choice)

            #expect(model.draft.kind == row.expectedKind, "kind after choosing Custom from \(row.baseURL)")
            #expect(model.draft.baseURL == "", "a preset base URL of the other kind must be cleared: \(row.baseURL)")
            #expect(model.typeChoice == row.choice, "type choice after choosing Custom from \(row.baseURL)")
            #expect(model.discoveredModels.isEmpty)
            #expect(model.connectionTestState == .idle)
        }
    }

    /// Amendment 1 A1-T2 (finding 6): the key field writes through a
    /// guarded seam, so an end-editing commit that lands after `close()`
    /// cannot put the typed key back into a closed editor. Production edit
    /// that makes this fail: drop the `isClosed` check from
    /// `setReplacementCredential(_:)` (or refuse writes to an open editor).
    @Test func closedEditorIgnoresALateAPIKeyWriteAndAnOpenOneAcceptsIt() throws {
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: RecordingSecureValueStore())
        registry.load()
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "m"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([]))
        )

        model.setReplacementCredential("k1")
        #expect(model.draft.replacementCredential == "k1")

        model.close()
        try #require(model.draft.replacementCredential == nil, "premise: close() cleared the typed key")
        model.setReplacementCredential("typed-key")

        #expect(model.draft.replacementCredential == nil)
    }

    /// Q1 derived selection. Production edit that makes this fail: derive
    /// the Provider type from a substring heuristic (`localhost` as LM
    /// Studio) or from anything but kind plus an exact preset match.
    @Test func typeChoiceIsDerivedFromKindAndAnExactPresetMatch() {
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: RecordingSecureValueStore())
        registry.load()
        let table: [(kind: AIProviderKind, baseURL: String, expected: AIProviderTypeChoice)] = [
            (.openAICompatible, "https://api.openai.com/v1", .openAI),
            (.openAICompatible, "http://localhost:1234/v1", .lmStudio),
            (.anthropic, "https://api.anthropic.com", .anthropic),
            (.openAICompatible, "http://localhost:11434/v1", .customOpenAICompatible),
            (.openAICompatible, "https://custom.example/v1", .customOpenAICompatible),
            (.anthropic, "https://anthropic-proxy.example", .customAnthropic),
        ]
        for row in table {
            let model = AIProviderEditorModel(
                existingProviderID: nil,
                draft: AIProviderDraft(name: "N", kind: row.kind, baseURL: row.baseURL, defaultModel: "m"),
                registry: registry,
                modelLister: RecordingProviderModelLister(result: .success([]))
            )
            #expect(model.typeChoice == row.expected, "type choice for \(row.baseURL)")
        }
    }

    /// PS30. Production edit that makes this fail: build the discovered
    /// picker's options without the current default (the picker then has no
    /// matching tag) or add it a second time when it is already listed.
    @Test func modelOptionsContainTheCurrentDefaultExactlyOnce() {
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(), secureStore: RecordingSecureValueStore())
        registry.load()
        let discovered = [AIModelDescriptor(id: "model-a"), AIModelDescriptor(id: "model-b")]

        let listed = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "model-a"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([])),
            discoveredModels: discovered
        )
        #expect(listed.modelOptions.count == 2)
        #expect(Set(listed.modelOptions) == ["model-a", "model-b"])
        #expect(listed.modelOptions.filter { $0 == "model-a" }.count == 1)

        let unlisted = AIProviderEditorModel(
            existingProviderID: nil,
            draft: Self.draft(defaultModel: "custom-model"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([])),
            discoveredModels: discovered
        )
        #expect(unlisted.modelOptions.count == 3)
        #expect(Set(unlisted.modelOptions) == ["custom-model", "model-a", "model-b"])
        #expect(unlisted.modelOptions.filter { $0 == "custom-model" }.count == 1)
    }

    /// PS35. Production edit that makes this fail: treat an emptied API key
    /// field on Edit as "delete the stored key" or write "" over it.
    @Test func emptiedKeyOnEditSavesWithoutAnySecureWriteOrDelete() throws {
        let provider = Self.provider()
        let account = AIProviderRegistry.account(for: provider.id)
        let store = RecordingEditorProviderStore(rows: [provider])
        let secure = RecordingSecureValueStore(items: [account: "stored-key"])
        let registry = AIProviderRegistry(store: store, secureStore: secure)
        registry.load()
        let current = try #require(registry.providers.first, "premise: the provider loaded")
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: AIProviderDraft(name: "Existing Provider", kind: .openAICompatible, baseURL: "https://example.com/v1", defaultModel: "model", replacementCredential: ""),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([])),
            baseline: current
        )

        let result = model.save()

        let saved = try #require(result.savedRecord, "expected .saved for an unchanged provider with an emptied key field")
        #expect(saved.id == provider.id)
        #expect(store.updateCount == 1)
        #expect(secure.writes.isEmpty)
        #expect(secure.deletes.isEmpty)
        #expect(secure.items[account] == "stored-key")
    }

    /// PS11 editor half / SP3. Production edit that makes this fail: ignore
    /// `.savedWithoutCredential` and stay in add mode (the retry then
    /// inserts a duplicate), clear the typed key, or leave the title as Add.
    @Test func titleAndSaveButtonSwitchToEditAfterSavedWithoutCredential() throws {
        let store = RecordingEditorProviderStore()
        let secure = RecordingSecureValueStore()
        let registry = AIProviderRegistry(store: store, secureStore: secure)
        registry.load()
        let model = AIProviderEditorModel(
            existingProviderID: nil,
            draft: AIProviderDraft(name: "Keyed", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m", replacementCredential: "typed-key"),
            registry: registry,
            modelLister: RecordingProviderModelLister(result: .success([]))
        )
        #expect(model.title == "Add AI Provider")
        #expect(model.saveButtonTitle == "Add")

        secure.writeError = .denied(-25_293)
        let result = model.save()

        let expected = "The provider was saved, but its API key was not (could not save the credential). Save again to retry the key, or Cancel to keep the provider without it."
        #expect(result == .stayOpen(message: expected))
        #expect(model.saveMessage == expected)
        let committed = try #require(store.rows.first, "premise: the add committed its row")
        #expect(store.insertCount == 1)
        #expect(model.existingProviderID == committed.id)
        #expect(model.title == "Edit AI Provider")
        #expect(model.saveButtonTitle == "Save")
        #expect(model.draft.replacementCredential == "typed-key")

        let provider = Self.provider()
        let editRegistry = AIProviderRegistry(store: RecordingEditorProviderStore(rows: [provider]), secureStore: RecordingSecureValueStore())
        editRegistry.load()
        let edit = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: Self.draft(defaultModel: "model"),
            registry: editRegistry,
            modelLister: RecordingProviderModelLister(result: .success([])),
            baseline: editRegistry.providers.first
        )
        #expect(edit.title == "Edit AI Provider")
        #expect(edit.saveButtonTitle == "Save")
    }

    /// Editor seeding for presentEdit/presentAdd. Production edit that makes
    /// this fail: drop a record field (tokens, enabled) when seeding an Edit
    /// draft, seed a credential, or change the new-provider default.
    @Test func draftSeedsFromARecordAndTheNewProviderDefault() {
        let record = AIProviderRecord(name: "Rec", kind: .anthropic, baseURL: "https://proxy.example", defaultModel: "claude-x", maxOutputTokens: 4096, isEnabled: false)
        #expect(AIProviderEditorModel.draft(for: record) == AIProviderDraft(
            name: "Rec", kind: .anthropic, baseURL: "https://proxy.example", defaultModel: "claude-x",
            maxOutputTokensText: "4096", isEnabled: false, replacementCredential: nil
        ))
        let noTokens = AIProviderRecord(name: "Open", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m")
        #expect(AIProviderEditorModel.draft(for: noTokens) == AIProviderDraft(
            name: "Open", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m",
            maxOutputTokensText: "", isEnabled: true, replacementCredential: nil
        ))
        #expect(AIProviderEditorModel.newProviderDraft() == AIProviderDraft(
            name: "", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", defaultModel: ""
        ))
    }

    // MARK: - Review finding: consent bound to exact kind + baseURL (C5's
    // property restated as a direct-draft-write attack, not an
    // `updateBaseURL`/`updateKind` edit)

    /// A direct write to `draft.baseURL` or `draft.kind` - bypassing the
    /// invalidating setters `updateBaseURL`/`updateKind` entirely - must not
    /// let a pending model-discovery consent authorize a send. Both cases
    /// keep the same origin as the consent (`custom.example`), so the
    /// distinguishing guard is `confirmConnectionTestConsent`'s own
    /// `provider.kind == pendingConsentKind` / `draft.baseURL ==
    /// pendingConsentBaseURL` check, not the earlier `origin ==
    /// consent.origin` check (an outright origin change, e.g. to
    /// `https://other.example`, is already refused by that origin check
    /// regardless of this guard, so it would not distinguish the two
    /// production edits below from a correct implementation). Production
    /// edit that makes this fail: remove `provider.kind == pendingConsentKind`
    /// and/or `draft.baseURL == pendingConsentBaseURL` from
    /// `confirmConnectionTestConsent`'s guard.
    @Test(arguments: DirectDraftWrite.allCases)
    func consentIsRefusedAfterADirectDraftWriteChangesTheOriginOrKind(_ write: DirectDraftWrite) async throws {
        let provider = Self.provider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let secure = RecordingSecureValueStore(items: [account: "stored-key"])
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(rows: [provider]), secureStore: secure)
        registry.load()
        let lister = RecordingProviderModelLister(results: [
            .failure(.credentialRejected),
            .success([AIModelDescriptor(id: "authenticated")]),
        ])
        // maxOutputTokensText is pre-filled with a value valid under either
        // kind (Anthropic requires a value; OpenAI-compatible accepts one),
        // since a direct `draft.kind` write - unlike `selectKind(_:)` - never
        // autofills it, and an empty field would fail validation before
        // `confirmConnectionTestConsent` ever reaches the guard under test.
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: AIProviderDraft(
                name: "Existing Provider",
                kind: .openAICompatible,
                baseURL: "https://custom.example/v1",
                defaultModel: "keep",
                maxOutputTokensText: "4096",
                replacementCredential: ""
            ),
            registry: registry,
            modelLister: lister
        )

        await model.testConnection()
        let firstCalls = await lister.recordedCalls()
        try #require(firstCalls.count == 1, "premise: the anonymous probe ran once")
        try #require(firstCalls.first?.credential == nil, "premise: the anonymous probe sent no credential")
        try #require(secure.reads.isEmpty, "premise: no credential was read before consent")
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected consent after anonymous 401/403, got \(model.connectionTestState)")
            return
        }

        switch write {
        case .baseURL:
            model.draft.baseURL = "https://custom.example/v2"
        case .kind:
            model.draft.kind = .anthropic
        }
        // Premise: the direct write ran no invalidation - a mismatched
        // consent is still offered, which is the shape that distinguishes
        // this guard from `updateBaseURL`/`updateKind` already having
        // cleared it.
        try #require(
            model.connectionTestState == .awaitingConsent(consent),
            "premise: a direct draft write must not itself invalidate the pending consent (\(write))"
        )

        await model.confirmConnectionTestConsent(id: consent.id)

        #expect(secure.reads.isEmpty, "a credential must never be read for a consent whose kind/baseURL no longer matches what was granted (\(write))")
        #expect(await lister.recordedCalls().count == 1, "no second, authenticated request may be sent under a mismatched consent (\(write))")
        #expect(model.discoveredModels.isEmpty, "no models may be published from a send that should have been refused (\(write))")
    }

    /// Paired permit for the test above: proves the fixture can produce a
    /// send at all, so that test's refusal is not vacuous. Without any
    /// direct draft write, confirming the same consent reads the stored
    /// credential exactly once and makes the second, authenticated request.
    /// Production edit that makes this fail: any of C2/C4/C19's edits (read
    /// the stored key during the anonymous probe, fail to consume the
    /// consent, or let it authorize a second request) - see
    /// `customProbeIsAnonymousThenConfirmedConsentReadsOneStoredKeyOnce`,
    /// which this test's setup mirrors.
    @Test func confirmingWithoutADirectDraftWriteReadsTheStoredCredentialOnceAndSendsAuthenticated() async throws {
        let provider = Self.provider(baseURL: "https://custom.example/v1")
        let account = AIProviderRegistry.account(for: provider.id)
        let secure = RecordingSecureValueStore(items: [account: "stored-key"])
        let registry = AIProviderRegistry(store: RecordingEditorProviderStore(rows: [provider]), secureStore: secure)
        registry.load()
        let lister = RecordingProviderModelLister(results: [
            .failure(.credentialRejected),
            .success([AIModelDescriptor(id: "authenticated")]),
        ])
        let model = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: AIProviderDraft(
                name: "Existing Provider",
                kind: .openAICompatible,
                baseURL: "https://custom.example/v1",
                defaultModel: "keep",
                maxOutputTokensText: "4096",
                replacementCredential: ""
            ),
            registry: registry,
            modelLister: lister
        )

        await model.testConnection()
        guard case .awaitingConsent(let consent) = model.connectionTestState else {
            Issue.record("expected consent after anonymous 401/403, got \(model.connectionTestState)")
            return
        }

        await model.confirmConnectionTestConsent(id: consent.id)

        #expect(secure.reads.count == 1)
        #expect(secure.reads.first?.account == account)
        #expect(secure.reads.first?.allowUserInteraction == false)
        let confirmedCalls = await lister.recordedCalls()
        #expect(confirmedCalls.count == 2)
        #expect(confirmedCalls.last?.credential == "stored-key")
        #expect(model.discoveredModels == [AIModelDescriptor(id: "authenticated")])
        #expect(model.connectionTestState == .succeeded(modelCount: 1, authentication: .authenticated))
    }

    private static func draft(
        defaultModel: String,
        replacementCredential: String? = nil,
        kind: AIProviderKind = .openAICompatible,
        baseURL: String = "https://example.com/v1"
    ) -> AIProviderDraft {
        AIProviderDraft(
            name: "Unsaved Provider",
            kind: kind,
            baseURL: baseURL,
            defaultModel: defaultModel,
            maxOutputTokensText: kind == .anthropic ? "4096" : "",
            replacementCredential: replacementCredential
        )
    }

    private static func provider(baseURL: String = "https://example.com/v1") -> AIProviderRecord {
        AIProviderRecord(
            name: "Existing Provider",
            kind: .openAICompatible,
            baseURL: baseURL,
            defaultModel: "model"
        )
    }

    private static func yieldForWork() async {
        for _ in 0..<200 { await Task.yield() }
    }
}

private actor RecordingProviderModelLister: AIProviderModelListing {
    struct Call: Sendable {
        let provider: AIProviderRecord
        let credential: String?
    }

    private var queuedResults: [Result<[AIModelDescriptor], APIChatFailure>]
    private let suspendsWhenExhausted: Bool
    private var calls: [Call] = []
    private var continuations: [CheckedContinuation<Result<[AIModelDescriptor], APIChatFailure>, Never>] = []

    init(result: Result<[AIModelDescriptor], APIChatFailure>? = nil) {
        self.queuedResults = result.map { [$0] } ?? []
        self.suspendsWhenExhausted = result == nil
    }

    init(results: [Result<[AIModelDescriptor], APIChatFailure>]) {
        self.queuedResults = results
        self.suspendsWhenExhausted = false
    }

    func listModels(
        provider: AIProviderRecord,
        credential: String?
    ) async -> Result<[AIModelDescriptor], APIChatFailure> {
        calls.append(Call(provider: provider, credential: credential))
        if !queuedResults.isEmpty { return queuedResults.removeFirst() }
        if !suspendsWhenExhausted { return .failure(.transportFailure("unexpected extra model-list call")) }
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func recordedCalls() -> [Call] { calls }

    func resumeNext(with result: Result<[AIModelDescriptor], APIChatFailure>) {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: result)
    }
}

@MainActor
private final class RecordingEditorProviderStore: AIProviderStore {
    var rows: [AIProviderRecord]
    private(set) var tombstones: [String] = []
    private(set) var insertCount = 0
    private(set) var updateCount = 0
    private(set) var deleteCount = 0

    init(rows: [AIProviderRecord] = []) {
        self.rows = rows
    }

    func loadAll() throws -> [AIProviderRecord] { rows }

    func insert(_ record: AIProviderRecord) throws {
        insertCount += 1
        rows.append(record)
    }

    func update(_ record: AIProviderRecord) throws {
        updateCount += 1
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else { return }
        rows[index] = record
    }

    func delete(id: UUID, tombstoningAccount account: String) throws {
        deleteCount += 1
        rows.removeAll { $0.id == id }
        if !tombstones.contains(account) { tombstones.append(account) }
    }

    func insertTombstone(account: String) throws {
        if !tombstones.contains(account) { tombstones.append(account) }
    }

    func deleteTombstone(account: String) throws {
        tombstones.removeAll { $0 == account }
    }

    func loadTombstones() throws -> [String] { tombstones }
}

private extension AIProviderEditorSaveResult {
    var savedRecord: AIProviderRecord? {
        guard case .saved(let record) = self else { return nil }
        return record
    }
}
