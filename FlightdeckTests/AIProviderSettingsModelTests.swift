import Foundation
import Testing
@testable import Flightdeck

/// The AI Providers list model and its per-presentation editor (AI Provider
/// Settings Redesign plan, sections 2, 4.4-4.6 and 7). Every row named PS<n>
/// is the plan's recovery-matrix row; SP<n> its safety property; RF-<n> its
/// race derivation (section 7.1). Message literals are copied from the
/// plan's section 4.6 table, never produced by the code under test.
@MainActor
@Suite("AI provider settings model")
struct AIProviderSettingsModelTests {

    // MARK: - Races (RF-1 .. RF-5)

    /// PS1 / RF-1 / SP6. Production edit that makes this fail: cache
    /// editors per provider id in the list model (the reopened editor
    /// receives the late models), or omit the probe-generation bump from
    /// `close()` (the closed editor publishes them).
    @Test func lateAnonymousProbeResultReachesNeitherTheClosedNorTheReopenedEditor() async throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentEdit(id: provider.id)
        let first = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")

        let probe = Task { await first.testConnection() }
        await Self.waitForCalls(fixture.lister, 1)
        try #require(await fixture.lister.recordedCalls().count == 1, "premise: the anonymous probe is parked inside the lister")

        fixture.settings.dismissEditor(ifCurrentIs: first.presentationID)
        fixture.settings.presentEdit(id: provider.id)
        let second = try #require(fixture.settings.editor, "premise: reopening presents an editor")
        await fixture.lister.resumeNext(with: .success([AIModelDescriptor(id: "late")]))
        await probe.value

        #expect(second !== first)
        #expect(fixture.settings.editor === second)
        #expect(second.discoveredModels.isEmpty)
        #expect(second.connectionTestState == .idle)
        #expect(first.discoveredModels.isEmpty)
        #expect(first.connectionTestState == .idle)
    }

    /// PS2. Production edit that makes this fail: drop the tracked-Task
    /// cancellation from `close()`, or apply the authenticated probe's late
    /// result to the closed editor.
    @Test func dismissalCancelsTheTrackedAuthenticatedProbeAndDropsItsResult() async throws {
        let provider = Self.customProvider()
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "stored-key"], results: [.failure(.credentialRejected)], parksWhenExhausted: true)
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        await editor.testConnection()
        let consent = try #require(Self.pendingConsent(editor), "premise: the anonymous 401 published a consent prompt")

        let confirm = Task { await editor.confirmConnectionTestConsent(id: consent.id) }
        editor.track(confirm)
        await Self.waitForCalls(fixture.lister, 2)
        try #require(await fixture.lister.recordedCalls().count == 2, "premise: the authenticated probe is parked inside the lister")
        #expect(fixture.secure.reads.count == 1, "premise: the confirmed consent read the stored key once")

        fixture.settings.dismissEditor(ifCurrentIs: editor.presentationID)
        #expect(confirm.isCancelled)
        await fixture.lister.resumeNext(with: .success([AIModelDescriptor(id: "late")]))
        await confirm.value

        #expect(fixture.settings.editor == nil)
        #expect(editor.discoveredModels.isEmpty)
        #expect(editor.connectionTestState == .idle)
    }

    /// PS3 / RF-2 / SP1b. Production edit that makes this fail: remove the
    /// `isClosed` guard at the top of `testConnection()` (the enqueued Task
    /// then sends the typed key to the official endpoint after dismissal).
    @Test func testConnectionEnqueuedBeforeDismissalNeverSendsTheTypedKey() async throws {
        let fixture = Self.fixture(results: [.success([])])
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "premise: presentAdd presents an editor")
        Self.fillOfficialOpenAI(editor)

        let probe = Task { await editor.testConnection() }
        fixture.settings.dismissEditor(ifCurrentIs: editor.presentationID)
        await probe.value

        #expect(await fixture.lister.recordedCalls().isEmpty)
        #expect(fixture.secure.reads.isEmpty)
    }

    /// PS3 permit twin for RF-2. Production edit that makes this fail: a
    /// fixture or editor that never reaches the official send, which would
    /// make the dismissal test above pass vacuously.
    @Test func testConnectionWithoutDismissalSendsTheTypedKeyOnce() async throws {
        let fixture = Self.fixture(results: [.success([])])
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "premise: presentAdd presents an editor")
        Self.fillOfficialOpenAI(editor)

        let probe = Task { await editor.testConnection() }
        await probe.value

        let calls = await fixture.lister.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls.first?.credential == "typed-key")
        #expect(fixture.secure.reads.isEmpty)
    }

    /// PS6 / RF-2 variant / SP1. Production edit that makes this fail (the
    /// combined edit, Amendment 1 finding 4): delete the `isClosed` guard in
    /// `confirmConnectionTestConsent` AND the three consent lines in
    /// `close()` (`pendingConsentKind = nil`, `pendingConsentBaseURL = nil`,
    /// `connectionTestState = .idle`), so a confirm enqueued before
    /// dismissal reads the stored key and sends it. Removing any one of
    /// those alone leaves this test green by design (defence in depth).
    @Test func consentConfirmationEnqueuedBeforeDismissalReadsAndSendsNothing() async throws {
        let provider = Self.customProvider()
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "stored-key"], results: [.failure(.credentialRejected), .success([])])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        await editor.testConnection()
        let consent = try #require(Self.pendingConsent(editor), "premise: the anonymous 401 published a consent prompt")
        try #require(fixture.secure.reads.isEmpty, "premise: nothing was read before consent")

        let confirm = Task { await editor.confirmConnectionTestConsent(id: consent.id) }
        fixture.settings.dismissEditor(ifCurrentIs: editor.presentationID)
        await confirm.value

        #expect(fixture.secure.reads.isEmpty)
        #expect(await fixture.lister.recordedCalls().count == 1)
    }

    /// PS4 / RF-3 / SP1. Production edit that makes this fail: cache the
    /// editor (or its consent) per provider id, so reopening the same
    /// provider carries a confirmable token that reads the stored key.
    @Test func reopeningTheSameProviderAfterCancelLeavesNoUsableConsent() async throws {
        let provider = Self.customProvider()
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "stored-key"], results: [.failure(.credentialRejected)])
        fixture.settings.presentEdit(id: provider.id)
        let first = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        await first.testConnection()
        let consent = try #require(Self.pendingConsent(first), "premise: the anonymous 401 published a consent prompt")

        fixture.settings.dismissEditor(ifCurrentIs: first.presentationID)
        fixture.settings.presentEdit(id: provider.id)
        let second = try #require(fixture.settings.editor, "premise: reopening presents an editor")
        await first.confirmConnectionTestConsent(id: consent.id)
        await second.confirmConnectionTestConsent(id: consent.id)

        #expect(second !== first)
        #expect(fixture.secure.reads.isEmpty)
        #expect(await fixture.lister.recordedCalls().count == 1)
        #expect(second.connectionTestState == .idle)
        #expect(first.connectionTestState == .idle)
    }

    /// PS5 / RF-3. Production edit that makes this fail: hold the pending
    /// consent on the list model (or anywhere shared), so provider B's
    /// editor accepts provider A's token and reads either key.
    @Test func openingADifferentProviderAfterCancelCarriesNoConsent() async throws {
        let providerA = Self.customProvider(name: "A", baseURL: "https://a.example/v1")
        let providerB = Self.customProvider(name: "B", baseURL: "https://b.example/v1")
        let fixture = Self.fixture(
            rows: [providerA, providerB],
            secrets: [
                AIProviderRegistry.account(for: providerA.id): "key-a",
                AIProviderRegistry.account(for: providerB.id): "key-b",
            ],
            results: [.failure(.credentialRejected)]
        )
        fixture.settings.presentEdit(id: providerA.id)
        let first = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        await first.testConnection()
        let consent = try #require(Self.pendingConsent(first), "premise: the anonymous 401 published a consent prompt")

        fixture.settings.dismissEditor(ifCurrentIs: first.presentationID)
        fixture.settings.presentEdit(id: providerB.id)
        let second = try #require(fixture.settings.editor, "premise: presentEdit presents B's editor")
        await first.confirmConnectionTestConsent(id: consent.id)
        await second.confirmConnectionTestConsent(id: consent.id)

        #expect(second.existingProviderID == providerB.id)
        #expect(fixture.secure.reads.isEmpty)
        #expect(await fixture.lister.recordedCalls().count == 1)
        #expect(second.connectionTestState == .idle)
    }

    /// PS7. Production edit that makes this fail: refuse Save while a
    /// consent is pending, or leave the consent confirmable after the Save
    /// closed the editor.
    @Test func saveWhileConsentIsPendingCommitsAndKillsTheConsent() async throws {
        let provider = Self.customProvider()
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "stored-key"], results: [.failure(.credentialRejected), .success([])])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        await editor.testConnection()
        let consent = try #require(Self.pendingConsent(editor), "premise: the anonymous 401 published a consent prompt")

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(fixture.store.updateCount == 1)
        #expect(fixture.settings.editor == nil)
        #expect(editor.isClosed)
        #expect(fixture.settings.message == "Saved Custom.")

        await editor.confirmConnectionTestConsent(id: consent.id)
        #expect(fixture.secure.reads.isEmpty)
        #expect(await fixture.lister.recordedCalls().count == 1)
    }

    /// PS8 / RF-4. Production edit that makes this fail: Save that does not
    /// close the editor (the late probe result then lands on it), or a Save
    /// that writes twice.
    @Test func saveWhileAProbeIsSuspendedInsertsOnceAndDropsTheLateResult() async throws {
        let fixture = Self.fixture()
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "premise: presentAdd presents an editor")
        editor.draft = AIProviderDraft(name: "Late", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m")

        let probe = Task { await editor.testConnection() }
        await Self.waitForCalls(fixture.lister, 1)
        try #require(await fixture.lister.recordedCalls().count == 1, "premise: the probe is parked inside the lister")

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(fixture.store.insertCount == 1)
        #expect(fixture.settings.editor == nil)
        #expect(editor.isClosed)

        await fixture.lister.resumeNext(with: .success([AIModelDescriptor(id: "late")]))
        await probe.value
        #expect(editor.discoveredModels.isEmpty)
        #expect(fixture.store.insertCount == 1)
        #expect(fixture.store.updateCount == 0)
    }

    /// PS9 / RF-5 / SP3. Zero providers, so the cap cannot mask a
    /// duplicate. There is no `hasCommitted` flag: a committed `save()`
    /// closes its editor, so the second call hits `save()`'s
    /// `guard !isClosed` (returns `.ignored`) and `saveEditor` finds no
    /// current editor. Production edit that makes this fail: drop the
    /// `close()` on `.saved` in `save()` (the direct `editor.save()` below
    /// then inserts a second row instead of returning `.ignored`), or keep
    /// the editor presented after a successful `saveEditor` while also
    /// dropping that `close()` (the second `saveEditor` then inserts).
    @Test func doubleSaveForOnePresentationInsertsExactlyOneRow() throws {
        let fixture = Self.fixture()
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "premise: presentAdd presents an editor")
        editor.draft = AIProviderDraft(name: "Twice", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m")

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.store.insertCount == 1)
        #expect(fixture.registry.providers.count == 1)
        #expect(fixture.settings.editor == nil)
        #expect(fixture.settings.message == "Saved Twice.")
        #expect(editor.save() == .ignored)
        #expect(fixture.store.insertCount == 1)
    }

    // MARK: - Save outcomes (PS10-PS12, PS18, PS19, PS23)

    /// PS10, one case per validation error, literals from section 4.6.
    /// Production edit that makes this fail: close the sheet on a refusal,
    /// show the enum case name ("invalidURL"), clear the draft or typed
    /// key, or write anything before validation.
    @Test(arguments: AIProviderSettingsValidationCase.allCases)
    func validationRefusalKeepsTheSheetOpenWithAHumanMessage(_ validation: AIProviderSettingsValidationCase) throws {
        let fixture = Self.fixture()
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "premise: presentAdd presents an editor")
        let draft = validation.draft
        if validation == .baseURLTooLarge {
            try #require(draft.baseURL.utf8.count == 2_049, "premise: 20-byte prefix plus 2029 bytes is one over the 2048-byte cap")
        }
        if validation == .nameTooLarge {
            try #require(draft.name.utf8.count == 121, "premise: one byte over the 120-byte cap")
        }
        if validation == .modelTooLarge {
            try #require(draft.defaultModel.utf8.count == 257, "premise: one byte over the 256-byte cap")
        }
        editor.draft = draft

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor === editor)
        #expect(!editor.isClosed)
        #expect(editor.saveMessage == validation.message)
        #expect(editor.draft == draft)
        #expect(editor.draft.replacementCredential == "typed-key")
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.secure.writes.isEmpty)
    }

    /// PS11 / SP3, at 0 and at 63 existing providers (at 63 the retry must
    /// be an update: a second add would be the 65th and be refused).
    /// Production edit that makes this fail: ignore `.savedWithoutCredential`
    /// and stay in add mode, clear the typed key, or retry through
    /// `registry.add`.
    @Test(arguments: [0, 63])
    func committedAddWhoseKeyFailedRetriesAsAnUpdateOfTheSameRow(existing: Int) throws {
        let rows = (0..<existing).map { Self.customProvider(name: "P\($0)") }
        let fixture = Self.fixture(rows: rows)
        try #require(fixture.registry.providers.count == existing, "premise: the existing providers loaded")
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor, "premise: presentAdd presents an editor")
        editor.draft = AIProviderDraft(name: "Keyed", kind: .openAICompatible, baseURL: "https://keyed.example/v1", defaultModel: "m", replacementCredential: "typed-key")
        fixture.secure.writeError = .denied(-25_293)

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor === editor)
        #expect(fixture.store.insertCount == 1)
        let committed = try #require(fixture.store.rows.last, "premise: the add committed its row")
        #expect(committed.name == "Keyed")
        #expect(editor.existingProviderID == committed.id)
        #expect(editor.title == "Edit AI Provider")
        #expect(editor.saveButtonTitle == "Save")
        #expect(editor.saveMessage == "The provider was saved, but its API key was not (could not save the credential). Save again to retry the key, or Cancel to keep the provider without it.")
        #expect(editor.draft.replacementCredential == "typed-key")

        fixture.secure.writeError = nil
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.store.insertCount == 1)
        #expect(fixture.store.updateCount == 1)
        #expect(fixture.secure.items[AIProviderRegistry.account(for: committed.id)] == "typed-key")
        #expect(fixture.settings.editor == nil)
        #expect(fixture.registry.providers.count == existing + 1)
    }

    /// PS12. Production edit that makes this fail: leave the baseline at
    /// the pre-save record after a partial update, so the retry is refused
    /// as "changed while the editor was open" and the key is never stored.
    @Test func editWhoseKeyFailedRetriesWithoutAConflictRefusal() throws {
        let provider = Self.customProvider(name: "Before")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "old-key"])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        editor.draft.name = "After"
        editor.draft.replacementCredential = "new-key"
        fixture.secure.writeError = .denied(-25_293)

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor === editor)
        #expect(editor.saveMessage == "Could not save: provider settings saved, but the credential was not replaced.")
        #expect(fixture.store.updateCount == 1)
        #expect(fixture.store.rows.first?.name == "After")
        #expect(fixture.secure.items[account] == "old-key")

        fixture.secure.writeError = nil
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor == nil)
        #expect(fixture.store.updateCount == 2)
        #expect(fixture.secure.items[account] == "new-key")
        #expect(fixture.settings.message == "Saved After.")
    }

    /// PS18 / SP2. Production edit that makes this fail: fall back to
    /// `registry.add` when the edited id is gone (recreating the provider
    /// under a new UUID with the typed key), or write the key to the deleted
    /// account (a permanent orphan: its tombstone is already cleared).
    @Test func saveForAProviderDeletedElsewhereRefusesWithoutRecreatingIt() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        editor.draft.replacementCredential = "typed-key"
        _ = fixture.registry.remove(id: provider.id)
        try #require(fixture.registry.providers.isEmpty, "premise: the provider was deleted elsewhere")

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor === editor)
        #expect(!editor.isClosed)
        #expect(editor.saveMessage == "This provider no longer exists. Cancel to close the editor.")
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.secure.writes.isEmpty)
        #expect(fixture.registry.providers.isEmpty)
    }

    /// PS19 / Q2. Production edit that makes this fail: drop the baseline
    /// comparison, so the draft's stale `isEnabled` (and every other field)
    /// silently overwrites a change made while the sheet was open.
    @Test func saveForAProviderChangedElsewhereRefusesWithoutOverwriting() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        editor.draft.name = "Renamed"
        let concurrent = fixture.registry.setEnabled(id: provider.id, false)
        try #require(concurrent.isSaved, "premise: the concurrent writer disabled the provider")
        try #require(fixture.store.updateCount == 1, "premise: exactly the concurrent write reached the store")

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor === editor)
        #expect(editor.saveMessage == "This provider was changed while the editor was open. Cancel and reopen it to edit the current settings.")
        #expect(fixture.store.updateCount == 1)
        #expect(fixture.store.rows.first?.name == "Custom")
        #expect(fixture.store.rows.first?.isEnabled == false)
        #expect(fixture.secure.writes.isEmpty)
    }

    /// PS23 / SP5. Providers are empty after the failed load, so the
    /// discriminator is which message wins. Production edit that makes this
    /// fail: drop the read-only check at the top of `save()` (the "no longer
    /// exists" message then shows), or write while read-only.
    @Test func registryTurningReadOnlyUnderTheSheetRefusesSaveWithTheReadOnlyReason() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        editor.draft.replacementCredential = "typed-key"
        fixture.store.loadAllError = AIProviderSettingsStoreError.injected
        fixture.registry.load()
        try #require(fixture.registry.isReadOnly, "premise: the failed load flipped the registry to read-only")
        try #require(fixture.registry.loadFailure == "Could not read AI providers: injected", "premise: the load failure text")

        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor === editor)
        #expect(editor.saveMessage == "Could not save: provider settings are read-only.")
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.secure.writes.isEmpty)

        fixture.settings.dismissEditor(ifCurrentIs: editor.presentationID)
        #expect(fixture.settings.editor == nil)
        #expect(fixture.settings.statusMessages == ["Could not read AI providers: injected", "Provider settings are read-only."])
    }

    // MARK: - Cancel and dismissal (PS13, PS32, PS36, PS37, PS38)

    /// PS13 / SP9. Production edit that makes this fail: omit clearing
    /// `draft.replacementCredential` in `close()`, keep the editor on the
    /// list model after Cancel, or save on Cancel.
    @Test func cancelWritesNothingAndLeavesNoTypedKeyReachable() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        editor.draft.replacementCredential = "typed-key"
        try #require(editor.draft.replacementCredential == "typed-key", "premise: the key was typed into this editor")

        fixture.settings.dismissEditor(ifCurrentIs: editor.presentationID)

        #expect(fixture.settings.editor == nil)
        #expect(editor.isClosed)
        #expect(editor.draft.replacementCredential == nil)
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.secure.writes.isEmpty)
    }

    /// PS32. Production edit that makes this fail: replace the presented
    /// editor without closing the old one (its typed key and consent stay
    /// live), or keep two editors.
    @Test func presentingAgainClosesTheCurrentEditorFirst() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentAdd()
        let first = try #require(fixture.settings.editor, "premise: presentAdd presents an editor")
        first.draft.replacementCredential = "typed-key"

        fixture.settings.presentEdit(id: provider.id)
        let second = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        #expect(second !== first)
        #expect(first.isClosed)
        #expect(first.draft.replacementCredential == nil)
        #expect(!second.isClosed)

        fixture.settings.presentAdd()
        let third = try #require(fixture.settings.editor, "premise: presentAdd presents another editor")
        #expect(third !== second)
        #expect(second.isClosed)
        #expect(fixture.settings.editor === third)
    }

    /// PS36. Pins the model's scoped methods only, not the sheet binding:
    /// the `.sheet(item:)` binding's setter is deliberately unscoped
    /// (Amendment 1 finding 2) and no test drives it. Production edit that
    /// makes this fail: let `dismissEditor(ifCurrentIs:)` or
    /// `saveEditor(ifCurrentIs:)` act on the current editor without checking
    /// the named presentation id, so a call naming an old presentation
    /// closes or saves the new sheet.
    @Test func lateDismissalOrSaveForAnOldPresentationLeavesTheNewSheetAlone() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentEdit(id: provider.id)
        let first = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        fixture.settings.dismissEditor(ifCurrentIs: first.presentationID)
        try #require(fixture.settings.editor == nil, "premise: the first sheet was dismissed")
        fixture.settings.presentAdd()
        let second = try #require(fixture.settings.editor, "premise: presentAdd presents a new editor")
        second.draft = AIProviderDraft(name: "New", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m")

        fixture.settings.dismissEditor(ifCurrentIs: first.presentationID)
        fixture.settings.saveEditor(ifCurrentIs: first.presentationID)

        #expect(fixture.settings.editor === second)
        #expect(!second.isClosed)
        #expect(fixture.store.insertCount == 0)

        fixture.settings.dismissEditor(ifCurrentIs: second.presentationID)
        #expect(fixture.settings.editor == nil)
        #expect(second.isClosed)
    }

    /// PS37. Production edit that makes this fail: a `close()` that is not
    /// idempotent, or that leaves the typed key, discoveries, or probe state
    /// behind.
    @Test func closeIsIdempotentAndClearsEverythingTransient() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        let editor = AIProviderEditorModel(
            existingProviderID: provider.id,
            draft: AIProviderDraft(name: "Custom", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m", replacementCredential: "typed-key"),
            registry: fixture.registry,
            modelLister: fixture.lister,
            discoveredModels: [AIModelDescriptor(id: "prior")],
            baseline: fixture.registry.providers.first
        )
        try #require(!editor.isClosed && editor.discoveredModels.count == 1, "premise: an open editor with a prior discovery")

        editor.close()
        editor.close()

        #expect(editor.isClosed)
        #expect(editor.draft.replacementCredential == nil)
        #expect(editor.discoveredModels.isEmpty)
        #expect(editor.connectionTestState == .idle)
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.secure.writes.isEmpty)
    }

    /// PS38 and its permit. Production edit that makes this fail: a closed
    /// editor whose `save()` still calls the registry, or an open one whose
    /// valid `save()` does not.
    @Test func saveOnAClosedEditorIsIgnoredAndAnOpenOneSaves() throws {
        let fixture = Self.fixture()
        let draft = AIProviderDraft(name: "Open", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m")
        let closed = AIProviderEditorModel(existingProviderID: nil, draft: draft, registry: fixture.registry, modelLister: fixture.lister)
        closed.close()
        #expect(closed.save() == .ignored)
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)

        let open = AIProviderEditorModel(existingProviderID: nil, draft: draft, registry: fixture.registry, modelLister: fixture.lister)
        let result = open.save()
        let saved = try #require(result.savedRecord, "expected .saved from an open editor with a valid draft")
        #expect(saved.name == "Open")
        #expect(fixture.store.insertCount == 1)
    }

    // MARK: - Delete (PS14-PS17)

    /// PS14 / SP7. Production edit that makes this fail: `requestDelete`
    /// that calls `registry.remove`, a Cancel that deletes, a Remove that
    /// deletes twice, or a request for an unknown id that arms the dialog.
    @Test func deleteRequiresAnExplicitConfirmation() throws {
        let provider = Self.customProvider(name: "Doomed")
        let fixture = Self.fixture(rows: [provider])

        fixture.settings.requestDelete(id: UUID())
        #expect(fixture.settings.pendingDeletionID == nil)

        fixture.settings.requestDelete(id: provider.id)
        #expect(fixture.settings.pendingDeletionID == provider.id)
        #expect(fixture.settings.pendingDeletionName == "Doomed")
        #expect(fixture.store.deleteCount == 0)

        fixture.settings.cancelDelete()
        #expect(fixture.settings.pendingDeletionID == nil)
        #expect(fixture.store.deleteCount == 0)
        #expect(fixture.registry.providers.map(\.id) == [provider.id])

        fixture.settings.requestDelete(id: provider.id)
        fixture.settings.confirmDelete()
        #expect(fixture.store.deleteCount == 1)
        #expect(fixture.settings.pendingDeletionID == nil)
        #expect(fixture.registry.providers.isEmpty)
        #expect(fixture.settings.message == "Deleted Doomed.")

        fixture.settings.confirmDelete()
        #expect(fixture.store.deleteCount == 1)
    }

    /// PS15 / SP2. Production edit that makes this fail: delete without
    /// closing an editor presenting that provider, so its late Save
    /// recreates the provider or writes the key to the deleted account.
    @Test func confirmingDeleteClosesAnEditorForThatProviderFirst() throws {
        let provider = Self.customProvider(name: "Doomed")
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.presentEdit(id: provider.id)
        let editor = try #require(fixture.settings.editor, "premise: presentEdit presents an editor")
        editor.draft.replacementCredential = "typed-key"

        fixture.settings.requestDelete(id: provider.id)
        fixture.settings.confirmDelete()

        #expect(fixture.store.deleteCount == 1)
        #expect(fixture.settings.editor == nil)
        #expect(editor.isClosed)
        #expect(editor.draft.replacementCredential == nil)
        #expect(editor.save() == .ignored)
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.secure.writes.isEmpty)
    }

    /// PS16. Production edit that makes this fail: report success (or
    /// nothing) when the confirmed provider was already deleted elsewhere,
    /// or issue a second store delete.
    @Test func confirmingDeleteForAnIdAlreadyGoneShowsTheRegistryReason() throws {
        let provider = Self.customProvider(name: "Doomed")
        let fixture = Self.fixture(rows: [provider])
        fixture.settings.requestDelete(id: provider.id)
        try #require(fixture.settings.pendingDeletionID == provider.id, "premise: the dialog is armed for the provider")
        _ = fixture.registry.remove(id: provider.id)
        try #require(fixture.store.deleteCount == 1, "premise: the provider was deleted elsewhere")

        fixture.settings.confirmDelete()

        #expect(fixture.store.deleteCount == 1)
        #expect(fixture.settings.pendingDeletionID == nil)
        let message = try #require(fixture.settings.message, "expected a message for the refused delete")
        #expect(message.contains("provider not found"))
    }

    /// PS17. The tombstone half is pinned by the registry's R25 test.
    /// Production edit that makes this fail: report "not deleted" when the
    /// row is gone and only the Keychain delete failed.
    @Test func deleteWhoseKeychainDeleteFailedStillReportsTheDeletion() throws {
        let provider = Self.customProvider(name: "Doomed")
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "secret"])
        fixture.secure.deleteError = .denied(-25_293)

        fixture.settings.requestDelete(id: provider.id)
        fixture.settings.confirmDelete()

        #expect(fixture.store.deleteCount == 1)
        #expect(fixture.store.tombstones == [account])
        let message = try #require(fixture.settings.message, "expected a message for the completed delete")
        #expect(message.contains("Doomed"))
        #expect(!message.contains("Could not"))
    }

    // MARK: - Row switch (PS20)

    /// PS20 / SP4. `"  Padded  "` is legal in the store and `update` would
    /// trim it, so only a `setEnabled` path keeps it byte-identical.
    /// Production edit that makes this fail: build a draft from the record
    /// and call `registry.update(id:draft:)`, touch the secure store, or
    /// report a message on success.
    @Test func rowSwitchChangesOnlyIsEnabledThroughSetEnabled() throws {
        let padded = AIProviderRecord(name: "  Padded  ", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m", isEnabled: true)
        let account = AIProviderRegistry.account(for: padded.id)
        let fixture = Self.fixture(rows: [padded], secrets: [account: "secret"])
        try #require(fixture.registry.providers.first?.name == "  Padded  ", "premise: the padded name loaded untrimmed")

        fixture.settings.setEnabled(id: padded.id, false)

        var expected = padded
        expected.isEnabled = false
        #expect(fixture.store.rows == [expected])
        #expect(fixture.store.updateCount == 1)
        #expect(fixture.secure.reads.isEmpty)
        #expect(fixture.secure.writes.isEmpty)
        #expect(fixture.secure.deletes.isEmpty)
        #expect(fixture.settings.message == nil)
        let row = try #require(fixture.settings.rows.first, "expected one row")
        #expect(row.isEnabled == false)
    }

    /// PS20 failure half. Production edit that makes this fail: swallow a
    /// failed `setEnabled` silently, or bind the switch to local state that
    /// keeps the unpersisted value.
    @Test func rowSwitchFailureShowsTheMessageAndThePersistedValue() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.store.updateError = AIProviderSettingsStoreError.injected

        fixture.settings.setEnabled(id: provider.id, false)

        #expect(fixture.store.updateCount == 1)
        let message = try #require(fixture.settings.message, "expected a message for the failed switch")
        #expect(message.contains("could not save provider settings"))
        let row = try #require(fixture.settings.rows.first, "expected one row")
        #expect(row.isEnabled == true)
    }

    /// Amendment 1 A1-T3 (finding 7c). Production edit that makes this
    /// fail: leave `case .saved: break` in `AIProviderSettingsModel.setEnabled`,
    /// so a successful switch keeps an earlier failure line on screen.
    @Test func successfulRowSwitchClearsAnEarlierFailureMessage() throws {
        let provider = Self.customProvider()
        let fixture = Self.fixture(rows: [provider])
        fixture.store.updateError = AIProviderSettingsStoreError.injected
        fixture.settings.setEnabled(id: provider.id, false)
        try #require(fixture.settings.message == "Could not save: could not save provider settings.", "premise: the failed switch showed its message")

        fixture.store.updateError = nil
        fixture.settings.setEnabled(id: provider.id, false)

        #expect(fixture.store.updateCount == 2)
        #expect(fixture.settings.message == nil)
        let row = try #require(fixture.settings.rows.first, "expected one row")
        #expect(row.isEnabled == false)
    }

    // MARK: - Read-only, load failure, cap, unsupported (PS22, PS24, PS25, PS31)

    /// PS22 / SP5. Production edit that makes this fail: leave Add, a
    /// switch, Edit or Delete enabled while read-only, arm the delete
    /// dialog, or let any direct model call write.
    @Test func readOnlyRegistryDisablesEveryMutationAndWritesNothing() throws {
        let provider = Self.customProvider()
        let account = AIProviderRegistry.account(for: provider.id)
        let fixture = Self.fixture(rows: [provider], secrets: [account: "secret"], isReadOnly: true)
        try #require(fixture.registry.isReadOnly && fixture.registry.providers.count == 1, "premise: a read-only registry with one provider")

        #expect(!fixture.settings.canAddProvider)
        #expect(fixture.settings.addProviderDisabledReason == "Provider settings are read-only.")
        #expect(fixture.settings.statusMessages == ["Provider settings are read-only."])
        #expect(fixture.settings.rows == [AIProviderRowSummary(
            id: provider.id, name: "Custom", tags: ["OpenAI-compatible", "Custom"],
            detail: "https://custom.example/v1 \u{00B7} Default model: m",
            isEnabled: true, canToggleEnabled: false, canEdit: false, canDelete: false
        )])

        fixture.settings.setEnabled(id: provider.id, false)
        fixture.settings.requestDelete(id: provider.id)
        #expect(fixture.settings.pendingDeletionID == nil)
        fixture.settings.confirmDelete()

        #expect(fixture.store.insertCount == 0)
        #expect(fixture.store.updateCount == 0)
        #expect(fixture.store.deleteCount == 0)
        #expect(fixture.secure.writes.isEmpty)
        #expect(fixture.secure.deletes.isEmpty)
    }

    /// PS24. Production edit that makes this fail: render only an empty
    /// state when the load failed, dropping the failure text or the
    /// read-only line.
    @Test func bootstrapLoadFailureShowsBothStatusLinesWithAnEmptyList() {
        let fixture = Self.fixture(rows: [Self.customProvider()], loadFails: true)

        #expect(fixture.settings.statusMessages == ["Could not read AI providers: injected", "Provider settings are read-only."])
        #expect(fixture.settings.rows.isEmpty)
        #expect(!fixture.settings.canAddProvider)
    }

    /// PS25, both sides of the 64-provider cap, and the `.providerLimitReached`
    /// literal. Production edit that makes this fail: enable Add at 64,
    /// disable it at 63, or show the enum case instead of the literal.
    @Test func addProviderIsGatedAtTheSixtyFourProviderCap() throws {
        let atCap = Self.fixture(rows: (0..<64).map { Self.customProvider(name: "P\($0)") })
        try #require(atCap.registry.providers.count == 64, "premise: 64 providers loaded")
        #expect(!atCap.settings.canAddProvider)
        #expect(atCap.settings.addProviderDisabledReason == "Flightdeck supports at most 64 providers.")

        let belowCap = Self.fixture(rows: (0..<63).map { Self.customProvider(name: "P\($0)") })
        try #require(belowCap.registry.providers.count == 63, "premise: 63 providers loaded")
        #expect(belowCap.settings.canAddProvider)
        #expect(belowCap.settings.addProviderDisabledReason == nil)
        belowCap.settings.presentAdd()
        let editor = try #require(belowCap.settings.editor, "premise: presentAdd presents an editor at 63")
        editor.draft = AIProviderDraft(name: "Sixty-fourth", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m")
        belowCap.settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(belowCap.settings.editor == nil)
        #expect(belowCap.store.insertCount == 1)
        #expect(belowCap.registry.providers.count == 64)

        let raced = Self.fixture(rows: (0..<63).map { Self.customProvider(name: "P\($0)") })
        raced.settings.presentAdd()
        let racedEditor = try #require(raced.settings.editor, "premise: presentAdd presents an editor at 63")
        racedEditor.draft = AIProviderDraft(name: "Too many", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m")
        let elsewhere = raced.registry.add(AIProviderDraft(name: "Elsewhere", kind: .openAICompatible, baseURL: "https://custom.example/v1", defaultModel: "m"))
        try #require(elsewhere.isSaved, "premise: another add reached the cap")
        try #require(raced.registry.providers.count == 64, "premise: the cap is reached under the open sheet")
        raced.settings.saveEditor(ifCurrentIs: racedEditor.presentationID)
        #expect(raced.settings.editor === racedEditor)
        #expect(racedEditor.saveMessage == "Flightdeck supports at most 64 providers.")
        #expect(raced.store.insertCount == 1)
    }

    /// PS31. Production edit that makes this fail: open the editor for a
    /// provider of a kind this build cannot edit (its Save then fails with
    /// `.unsupportedKind`), or refuse a supported one.
    @Test func editingAnUnsupportedKindIsRefusedWithAMessage() throws {
        let future = AIProviderRecord(name: "Future", kind: .unsupported("future-wire"), baseURL: "https://example.com", defaultModel: "m", isEnabled: false)
        let supported = Self.customProvider()
        let fixture = Self.fixture(rows: [future, supported])

        fixture.settings.presentEdit(id: future.id)
        #expect(fixture.settings.editor == nil)
        #expect(fixture.settings.message == "This provider was created by a newer version of Flightdeck and cannot be edited here.")

        fixture.settings.presentEdit(id: supported.id)
        let editor = try #require(fixture.settings.editor, "the supported provider's editor presents")
        #expect(editor.existingProviderID == supported.id)
    }

    // MARK: - Fixture

    private struct Fixture {
        let settings: AIProviderSettingsModel
        let registry: AIProviderRegistry
        let store: AIProviderSettingsFakeStore
        let secure: RecordingSecureValueStore
        let lister: AIProviderSettingsParkingLister
    }

    private static func fixture(
        rows: [AIProviderRecord] = [],
        secrets: [String: String] = [:],
        results: [Result<[AIModelDescriptor], APIChatFailure>] = [],
        parksWhenExhausted: Bool? = nil,
        isReadOnly: Bool = false,
        loadFails: Bool = false
    ) -> Fixture {
        let store = AIProviderSettingsFakeStore(rows: rows)
        if loadFails { store.loadAllError = AIProviderSettingsStoreError.injected }
        let secure = RecordingSecureValueStore(items: secrets)
        let registry = AIProviderRegistry(store: store, secureStore: secure, isReadOnly: isReadOnly)
        registry.load()
        let lister = AIProviderSettingsParkingLister(results: results, parksWhenExhausted: parksWhenExhausted ?? results.isEmpty)
        let settings = AIProviderSettingsModel(registry: registry, modelLister: lister)
        return Fixture(settings: settings, registry: registry, store: store, secure: secure, lister: lister)
    }

    private static func customProvider(name: String = "Custom", baseURL: String = "https://custom.example/v1") -> AIProviderRecord {
        AIProviderRecord(name: name, kind: .openAICompatible, baseURL: baseURL, defaultModel: "m")
    }

    private static func fillOfficialOpenAI(_ editor: AIProviderEditorModel) {
        editor.updateKind(.openAICompatible)
        editor.updateBaseURL("https://api.openai.com/v1")
        editor.draft.name = "Official"
        editor.draft.defaultModel = "gpt-x"
        editor.draft.replacementCredential = "typed-key"
    }

    private static func pendingConsent(_ editor: AIProviderEditorModel) -> APIChatDestinationConsent? {
        guard case .awaitingConsent(let consent) = editor.connectionTestState else { return nil }
        return consent
    }

    private static func waitForCalls(_ lister: AIProviderSettingsParkingLister, _ count: Int) async {
        for _ in 0..<1_000 {
            if await lister.recordedCalls().count >= count { return }
            await Task.yield()
        }
    }
}

/// PS10 cases. Each draft trips exactly one registry validation branch (the
/// registry checks name, name bytes, base URL bytes, model, kind, URL shape,
/// then tokens, in that order) and carries a typed key the refusal must
/// preserve.
enum AIProviderSettingsValidationCase: String, CaseIterable, Sendable {
    case invalidName
    case nameTooLarge
    case baseURLTooLarge
    case invalidURL
    case modelTooLarge
    case invalidMaxOutputTokens
    case unsupportedKind

    var draft: AIProviderDraft {
        let base = "https://custom.example/v1"
        switch self {
        case .invalidName:
            return AIProviderDraft(name: "   ", kind: .openAICompatible, baseURL: base, defaultModel: "m", replacementCredential: "typed-key")
        case .nameTooLarge:
            return AIProviderDraft(name: String(repeating: "a", count: 121), kind: .openAICompatible, baseURL: base, defaultModel: "m", replacementCredential: "typed-key")
        case .baseURLTooLarge:
            return AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: "https://example.com/" + String(repeating: "a", count: 2_029), defaultModel: "m", replacementCredential: "typed-key")
        case .invalidURL:
            return AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: "example.com/v1", defaultModel: "m", replacementCredential: "typed-key")
        case .modelTooLarge:
            return AIProviderDraft(name: "N", kind: .openAICompatible, baseURL: base, defaultModel: String(repeating: "m", count: 257), replacementCredential: "typed-key")
        case .invalidMaxOutputTokens:
            return AIProviderDraft(name: "N", kind: .anthropic, baseURL: "https://anthropic-proxy.example", defaultModel: "m", maxOutputTokensText: "", replacementCredential: "typed-key")
        case .unsupportedKind:
            return AIProviderDraft(name: "N", kind: .unsupported("future-wire"), baseURL: base, defaultModel: "m", replacementCredential: "typed-key")
        }
    }

    var message: String {
        switch self {
        case .invalidName: return "Enter a provider name."
        case .nameTooLarge: return "The name must be at most 120 bytes."
        case .baseURLTooLarge: return "The base URL must be at most 2048 bytes."
        case .invalidURL: return "Enter a valid http or https base URL."
        case .modelTooLarge: return "Enter a default model of at most 256 bytes."
        case .invalidMaxOutputTokens: return "Maximum output tokens must be a whole number from 1 to 1000000. Anthropic requires a value."
        case .unsupportedKind: return "This provider was created by a newer version of Flightdeck and cannot be edited here."
        }
    }
}

private enum AIProviderSettingsStoreError: Error {
    case injected
}

private extension AIProviderMutationOutcome {
    var isSaved: Bool {
        guard case .saved = self else { return false }
        return true
    }
}

private extension AIProviderEditorSaveResult {
    var savedRecord: AIProviderRecord? {
        guard case .saved(let record) = self else { return nil }
        return record
    }
}

private actor AIProviderSettingsParkingLister: AIProviderModelListing {
    struct Call: Sendable {
        let provider: AIProviderRecord
        let credential: String?
    }

    private var queued: [Result<[AIModelDescriptor], APIChatFailure>]
    private let parksWhenExhausted: Bool
    private var calls: [Call] = []
    private var parked: [CheckedContinuation<Result<[AIModelDescriptor], APIChatFailure>, Never>] = []

    init(results: [Result<[AIModelDescriptor], APIChatFailure>], parksWhenExhausted: Bool) {
        self.queued = results
        self.parksWhenExhausted = parksWhenExhausted
    }

    func listModels(provider: AIProviderRecord, credential: String?) async -> Result<[AIModelDescriptor], APIChatFailure> {
        calls.append(Call(provider: provider, credential: credential))
        if !queued.isEmpty { return queued.removeFirst() }
        if !parksWhenExhausted { return .failure(.transportFailure("unexpected extra model-list call")) }
        return await withCheckedContinuation { continuation in
            parked.append(continuation)
        }
    }

    func recordedCalls() -> [Call] { calls }

    func resumeNext(with result: Result<[AIModelDescriptor], APIChatFailure>) {
        guard !parked.isEmpty else { return }
        parked.removeFirst().resume(returning: result)
    }
}

@MainActor
private final class AIProviderSettingsFakeStore: AIProviderStore {
    var rows: [AIProviderRecord]
    var tombstones: [String] = []
    var loadAllError: Error?
    var updateError: Error?
    private(set) var insertCount = 0
    private(set) var updateCount = 0
    private(set) var deleteCount = 0

    init(rows: [AIProviderRecord]) {
        self.rows = rows
    }

    func loadAll() throws -> [AIProviderRecord] {
        if let loadAllError { throw loadAllError }
        return rows
    }

    func insert(_ record: AIProviderRecord) throws {
        insertCount += 1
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
