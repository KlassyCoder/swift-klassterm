import Foundation
import GRDB
import Testing
@testable import KlassTerm

/// AI Provider settings tests for standing conversation approvals, batch B6
/// of the API Chat Composer plan with Amendment 1 (rows D13 settings half,
/// D14, D18 Revoke disabled, D19 status line, D42 and D43 unknown state,
/// D50 settings half, D52, the `.onAppear` reload pin, and the row text and
/// accessible-label scan).
///
/// The model tests run over `SettingsApprovalStore`, an in-memory fake that
/// holds approval rows and can fail a load, a delete, or the first load
/// after a write; the tests seed and inspect its `approvals` directly. D52
/// needs the void-on-change rule, so it runs over a real
/// `GRDBAIProviderStore` in `TestScratch`, seeding and counting with raw SQL
/// bound to the lowercase id, and first requires the v22 table.
///
/// Provenance: the row text is "Conversations allowed without asking: "
/// plus the origin's display name (plan step 11), with display names derived
/// by hand (default ports are omitted: https 443). The failure message is
/// plan step 11's literal, and the unknown-state line is Amendment 1, 3.4's
/// literal.
///
/// Existing `AIProviderRowSummary` constructions (all memberwise, all
/// compiled unchanged against the defaulted new fields):
/// `AIProviderRowSummaryTests` lines 68, 73, 78, 83, 96, 110, 115, 120 and
/// `AIProviderSettingsModelTests` line 735. Their equality pins hold only if
/// a row with no approval keeps both new fields at their defaults, which
/// `rowSummaryShowsTheApprovalLineAndRevokeOnlyWhenWritable` also pins.
@MainActor
@Suite("AI provider conversation approval settings (B6)", .serialized)
struct AIProviderConversationApprovalSettingsTests {
    nonisolated private static let customURL = "https://custom.example/v1"
    nonisolated private static let otherURL = "https://other.example/v1"
    nonisolated private static let customOrigin = APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443)
    nonisolated private static let customLine = "Conversations allowed without asking: https://custom.example"
    nonisolated private static let revokeFailure = "Could not revoke the conversation approval."
    nonisolated private static let unknownState = "Could not read conversation approvals, so their state is unknown. Reopen Settings to retry."

    // MARK: - Row summary

    /// Plan step 11 (row summary). Production edit that makes this fail:
    /// ignore `conversationApproval` in `make`, render the raw URL or the
    /// stored port instead of the origin's display name, enable Revoke while
    /// read-only, or set either new field for a row with no approval (that
    /// breaks the existing memberwise equality pins).
    @Test func rowSummaryShowsTheApprovalLineAndRevokeOnlyWhenWritable() {
        let record = AIProviderRecord(name: "Custom", kind: .openAICompatible, baseURL: Self.customURL, defaultModel: "m")
        let approval = Self.approval(record.id, origin: Self.customOrigin)

        let writable = AIProviderRowSummary.make(record: record, isReadOnly: false, conversationApproval: approval)
        #expect(writable.conversationApprovalText == Self.customLine)
        #expect(writable.canRevokeConversationApproval)

        let readOnly = AIProviderRowSummary.make(record: record, isReadOnly: true, conversationApproval: approval)
        #expect(readOnly.conversationApprovalText == Self.customLine, "a read-only row still shows the approval")
        #expect(!readOnly.canRevokeConversationApproval, "Revoke is disabled while read-only")

        let loopback = AIProviderRecord(name: "LM Studio", kind: .openAICompatible, baseURL: AIProviderPreset.lmStudioBaseURL, defaultModel: "m")
        let loopbackRow = AIProviderRowSummary.make(
            record: loopback,
            isReadOnly: false,
            conversationApproval: Self.approval(loopback.id, origin: APIChatOrigin(scheme: "http", host: "localhost", effectivePort: 1234))
        )
        #expect(loopbackRow.conversationApprovalText == "Conversations allowed without asking: http://localhost:1234")

        let none = AIProviderRowSummary.make(record: record, isReadOnly: false)
        #expect(none.conversationApprovalText == nil)
        #expect(!none.canRevokeConversationApproval)
        #expect(none == AIProviderRowSummary.make(record: record, isReadOnly: false, conversationApproval: nil))
        #expect(writable != none, "permit: the approval changes the row")
    }

    // MARK: - D13, D14, D18: revoke from settings

    /// Row D13 (settings half). Production edit that makes this fail: make
    /// `revokeConversationApproval(id:)` skip the registry, keep the old
    /// failure message after a success, or keep showing the line after the
    /// row is gone. The failing first attempt gives the success a message to
    /// clear.
    @Test func settingsRevokeRemovesTheApprovalLineAndClearsTheMessage() throws {
        let f = Self.fixture(seeded: true)
        let row = try #require(f.settings.rows.first, "premise: one provider row")
        try #require(row.conversationApprovalText == Self.customLine, "premise: the row shows the approval")

        f.store.deleteError = SettingsTestError.write
        f.settings.revokeConversationApproval(id: f.provider.id)
        try #require(f.settings.message == Self.revokeFailure, "premise: the failed revoke reported")

        f.store.deleteError = nil
        f.settings.revokeConversationApproval(id: f.provider.id)
        #expect(f.settings.message == nil)
        #expect(f.store.approvals.isEmpty)
        #expect(f.settings.rows.first?.conversationApprovalText == nil)
        #expect(f.settings.rows.first?.canRevokeConversationApproval == false)
    }

    /// Row D14. Production edit that makes this fail: drop the failure
    /// message, use other text, or update the row from the attempted revoke
    /// rather than from the store (the line disappears though the row is
    /// still stored).
    @Test func failedRevokeReportsAndKeepsTheApprovalLine() throws {
        let f = Self.fixture(seeded: true)
        try #require(f.settings.rows.first?.conversationApprovalText == Self.customLine, "premise: the row shows the approval")
        f.store.deleteError = SettingsTestError.write

        f.settings.revokeConversationApproval(id: f.provider.id)

        #expect(f.store.deleteAttempts == [f.provider.id], "the revoke was attempted")
        #expect(f.settings.message == Self.revokeFailure)
        #expect(f.store.approvals.count == 1)
        #expect(f.settings.rows.first?.conversationApprovalText == Self.customLine)
        #expect(f.settings.rows.first?.canRevokeConversationApproval == true)
    }

    /// Row D18 (Revoke disabled). Production edit that makes this fail:
    /// enable Revoke on a read-only registry, hide the existing approval
    /// there, or let the settings revoke write through it.
    @Test func readOnlySettingsShowTheApprovalWithRevokeDisabled() throws {
        let f = Self.fixture(seeded: true, registryReadOnly: true)
        let row = try #require(f.settings.rows.first, "premise: one provider row")
        #expect(row.conversationApprovalText == Self.customLine)
        #expect(!row.canRevokeConversationApproval)

        f.settings.revokeConversationApproval(id: f.provider.id)
        #expect(f.store.deleteAttempts.isEmpty)
        #expect(f.store.approvals.count == 1)
    }

    // MARK: - D19, D42, D43, D50: the unknown state

    /// Rows D19 (status line) and SP8. Production edit that makes this fail:
    /// omit the approval load failure from `statusMessages`, report it as a
    /// read-only or provider load failure, or still show an approval line or
    /// Revoke while approvals are unreadable.
    @Test func approvalLoadFailureShowsTheUnknownStateAndNoApprovalLines() throws {
        let f = Self.fixture(seeded: true, approvalLoadFails: true)
        #expect(f.settings.statusMessages.filter { $0 == Self.unknownState }.count == 1)
        #expect(!f.settings.statusMessages.contains("Provider settings are read-only."))
        #expect(f.registry.loadFailure == nil)
        let row = try #require(f.settings.rows.first, "providers still list")
        #expect(row.name == "Custom")
        #expect(row.canEdit, "providers stay editable")
        #expect(row.conversationApprovalText == nil, "no definite 'present' while unknown")
        #expect(!row.canRevokeConversationApproval)
    }

    /// Row D42 (settings half). The approve write succeeds and the reload
    /// fails. Production edit that makes this fail: show the stored approval
    /// as definite, or clear the unknown state, after a failed reload.
    @Test func approveWithAFailedReloadShowsTheUnknownState() throws {
        let f = Self.fixture()
        f.store.failFirstLoadAfterWrite = true
        try #require(f.registry.approveConversationDestination(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin),
                     "premise: the approval write succeeded")
        #expect(f.store.approvals.count == 1)
        #expect(f.settings.statusMessages.contains(Self.unknownState))
        #expect(f.settings.rows.first?.conversationApprovalText == nil)
        #expect(f.settings.rows.first?.canRevokeConversationApproval == false)
    }

    /// Row D43 (settings half). The revoke write succeeds and the reload
    /// fails. Production edit that makes this fail: report the revoke as
    /// failed, keep the stale line, or present "absent" as definite.
    @Test func revokeWithAFailedReloadShowsTheUnknownState() throws {
        let f = Self.fixture(seeded: true)
        try #require(f.settings.rows.first?.conversationApprovalText == Self.customLine, "premise: the row shows the approval")
        f.store.failFirstLoadAfterWrite = true

        f.settings.revokeConversationApproval(id: f.provider.id)

        #expect(f.store.approvals.isEmpty, "the revoke wrote")
        #expect(f.settings.message == nil, "the write itself succeeded")
        #expect(f.settings.statusMessages.contains(Self.unknownState))
        #expect(f.settings.rows.first?.conversationApprovalText == nil)
        #expect(f.settings.rows.first?.canRevokeConversationApproval == false)
    }

    /// Row D50 (settings half). Production edit that makes this fail: make
    /// `AIProviderSettingsModel.reloadConversationApprovals()` skip the
    /// registry reload, or keep the unknown-state line after a good reload.
    @Test func reloadAfterALoadFailureRestoresTheApprovalLine() throws {
        let f = Self.fixture(seeded: true, approvalLoadFails: true)
        try #require(f.settings.statusMessages.contains(Self.unknownState), "premise: the first load failed")

        f.store.loadError = nil
        f.settings.reloadConversationApprovals()

        #expect(!f.settings.statusMessages.contains(Self.unknownState))
        #expect(f.settings.rows.first?.conversationApprovalText == Self.customLine)
        #expect(f.settings.rows.first?.canRevokeConversationApproval == true)
    }

    // MARK: - Review round 1 (findings 6 and 9)

    /// Review finding 6 (Codex 14; Amendment 1, 3.4). A send-time approval
    /// read (`hasConversationApproval`) that fails records the unknown state;
    /// Settings must then show no approval line and no Revoke, as it does
    /// after a failed reload. A later send-time read that succeeds ends the
    /// unknown state, and Settings shows what that read found. Production
    /// edit that makes this fail: record the failure in
    /// `hasConversationApproval` without emptying `conversationApprovals`
    /// (current code: the cached line and an enabled Revoke stay beside
    /// "state is unknown"), or never clear `conversationApprovalLoadFailure`
    /// on a later successful read (current code). The good first load is the
    /// premise and paired positive.
    @Test func sendTimeReadFailureHidesApprovalLinesAndALaterGoodReadEndsTheUnknownState() throws {
        let f = Self.fixture(seeded: true)
        try #require(f.settings.rows.first?.conversationApprovalText == Self.customLine, "premise: a good load shows the approval line")
        try #require(f.settings.rows.first?.canRevokeConversationApproval == true, "premise: Revoke is enabled")

        f.store.loadError = SettingsTestError.load
        try #require(!f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin),
                     "premise: the failed send-time read fails closed")

        #expect(f.settings.statusMessages.contains(Self.unknownState), "the failed read reports the unknown state")
        #expect(f.registry.conversationApprovals.isEmpty, "the cached approvals are not kept beside the unknown state")
        #expect(f.settings.rows.first?.conversationApprovalText == nil, "no approval line while the state is unknown")
        #expect(f.settings.rows.first?.canRevokeConversationApproval == false, "no Revoke while the state is unknown")

        f.store.loadError = nil
        try #require(f.registry.hasConversationApproval(providerID: f.provider.id, kind: .openAICompatible, origin: Self.customOrigin),
                     "premise: the later send-time read finds the stored approval")

        #expect(f.registry.conversationApprovalLoadFailure == nil, "a successful read ends the unknown state")
        #expect(!f.settings.statusMessages.contains(Self.unknownState))
        #expect(f.settings.rows.first?.conversationApprovalText == Self.customLine, "Settings shows the approval the read found, not a definite absence")
    }

    /// Review finding 9 (Codex 16). An approval row whose origin or kind no
    /// longer matches the provider's live binding is never honoured by a send
    /// (D34, D46), so Settings must not call it "Conversations allowed
    /// without asking". Neither the plan nor Amendment 1 specifies text for
    /// such a row; this test expects no approval line at all (and so no
    /// Revoke). Production edit that makes this fail: render every approval
    /// the registry loaded, filtered by provider id alone (current code). The
    /// matching row at the end is the paired positive.
    @Test func staleOriginOrWrongKindApprovalIsNotShownAsAllowed() throws {
        let f = Self.fixture()
        let otherOrigin = APIChatOrigin(scheme: "https", host: "other.example", effectivePort: 443)

        f.store.approvals = [Self.approval(f.provider.id, origin: otherOrigin)]
        f.registry.reloadConversationApprovals()
        try #require(f.registry.conversationApprovalLoadFailure == nil, "premise: the reload succeeded")
        let staleRow = try #require(f.settings.rows.first, "premise: the provider is listed")
        #expect(!(staleRow.conversationApprovalText ?? "").contains("Conversations allowed without asking"), "a stale-origin row is not shown as allowed")
        #expect(staleRow.conversationApprovalText == nil, "no approval line for a stale-origin row")

        f.store.approvals = [AIProviderConversationApproval(providerId: f.provider.id, kind: .anthropic, origin: Self.customOrigin, approvedAt: Date(timeIntervalSince1970: 1_800_000_000))]
        f.registry.reloadConversationApprovals()
        try #require(f.registry.conversationApprovalLoadFailure == nil, "premise: the reload succeeded")
        let wrongKindRow = try #require(f.settings.rows.first, "premise: the provider is listed")
        #expect(!(wrongKindRow.conversationApprovalText ?? "").contains("Conversations allowed without asking"), "a wrong-kind row is not shown as allowed")
        #expect(wrongKindRow.conversationApprovalText == nil, "no approval line for a wrong-kind row")

        f.store.approvals = [Self.approval(f.provider.id, origin: Self.customOrigin)]
        f.registry.reloadConversationApprovals()
        #expect(f.settings.rows.first?.conversationApprovalText == Self.customLine, "permit: the live binding's approval is shown")
        #expect(f.settings.rows.first?.canRevokeConversationApproval == true)
    }

    // MARK: - D52: partial save (GRDB)

    /// Row D52. The origin change commits with the row and the credential
    /// write fails. Production edit that makes this fail: void the approval
    /// outside the provider update (it survives the committed origin
    /// change), void on any update so the rebased Save again deletes an
    /// approval at the unchanged new origin, or have Cancel roll the origin
    /// back.
    @Test func originChangeWithAFailedCredentialWriteVoidsOnceAndCancelKeepsTheNewOrigin() throws {
        let saveAgain = try Self.grdbFixture()
        try Self.requireTable(saveAgain)
        try Self.insertApproval(saveAgain, providerID: saveAgain.provider.id, host: "custom.example")
        let editor = try Self.editMovedProvider(saveAgain)
        guard case .stayOpen = editor.save() else {
            Issue.record("premise: the failed credential write keeps the editor open")
            return
        }
        #expect(try Self.count(saveAgain) == 0, "the committed origin change voided the approval")
        #expect(try saveAgain.store.loadAll().first?.baseURL == Self.otherURL)

        try Self.insertApproval(saveAgain, providerID: saveAgain.provider.id, host: "other.example")
        saveAgain.secure.writeError = nil
        guard case .saved = editor.save() else {
            Issue.record("premise: Save again succeeded against the rebased baseline")
            return
        }
        #expect(try Self.count(saveAgain) == 1, "Save again at the same origin voids nothing further")

        let cancel = try Self.grdbFixture()
        try Self.requireTable(cancel)
        try Self.insertApproval(cancel, providerID: cancel.provider.id, host: "custom.example")
        let cancelled = try Self.editMovedProvider(cancel)
        guard case .stayOpen = cancelled.save() else {
            Issue.record("premise: the failed credential write keeps the editor open")
            return
        }
        cancel.settings.dismissEditor(ifCurrentIs: cancelled.presentationID)
        #expect(cancel.settings.editor == nil)
        #expect(try cancel.store.loadAll().first?.baseURL == Self.otherURL, "Cancel keeps the committed origin")
        #expect(try Self.count(cancel) == 0)
        #expect(cancel.settings.rows.first?.conversationApprovalText == nil)
    }

    // MARK: - Scans

    /// Plan step 11 and the label rule (row rendering). Production edit that
    /// makes this fail: render the approval line from a helper the row never
    /// draws, give Revoke no accessible name or a name without the provider,
    /// drop its `.disabled`, wire it to anything but
    /// `settings.revokeConversationApproval(id: row.id)`, or put it inside
    /// the row's `Menu` (where it would not be visible as a row control).
    @Test func rowViewDrawsTheApprovalLineAndALabeledRevokeOutsideTheMenu() throws {
        let sampleBad = "if let t = row.conversationApprovalText { Text(\"x\") }"
        let sampleGood = "if let t = row.conversationApprovalText { Text(t) }"
        try #require(!Self.drawsApprovalText(sampleBad), "anti-vacuity: the matcher rejects a line that is bound but not drawn")
        try #require(Self.drawsApprovalText(sampleGood), "anti-vacuity: the matcher accepts the drawn binding")

        let source = try Self.strippedSettingsSource()
        let rowView = try #require(
            Self.region(from: "private struct AIProviderRowView", to: "\nstruct ", in: source),
            "anti-vacuity: the row view is declared"
        )
        try #require(rowView.contains("actionsMenu"), "anti-vacuity: the region is the row view")
        #expect(Self.drawsApprovalText(rowView), "the row draws row.conversationApprovalText")

        let revoke = try #require(
            Self.region(from: "Button(\"Revoke\")", to: "Button(", in: rowView),
            "the row renders Button(\"Revoke\")"
        )
        #expect(revoke.contains("settings.revokeConversationApproval(id: row.id)"))
        #expect(revoke.contains(".disabled(!row.canRevokeConversationApproval)"))
        #expect(revoke.contains(".accessibilityLabel(\"Revoke conversation approval for \\(row.name)\")"))

        let menus = AIProviderSettingsSourceScanTests.menuContentClosures(in: rowView)
        try #require(!menus.isEmpty, "anti-vacuity: the row Menu is found")
        for menu in menus {
            #expect(!menu.contains("Revoke"), "Revoke sits inside the row Menu")
        }
    }

    /// Amendment 1, 3.4 (`.onAppear` reload). Production edit that makes
    /// this fail: drop the reload from the settings view's `.onAppear`, so a
    /// load failure never recovers by reopening Settings (row D50).
    @Test func settingsViewReloadsApprovalsOnAppear() throws {
        try #require(Self.bracedClosure(after: ".onAppear", in: "x.onAppear { a(); b() }") == "{ a(); b() }", "anti-vacuity: the brace matcher")

        let source = try Self.strippedSettingsSource()
        let view = try #require(
            Self.region(from: "struct AIProviderSettingsView: View", to: "private struct AIProviderRowView", in: source),
            "anti-vacuity: the settings view is declared"
        )
        let onAppear = try #require(Self.bracedClosure(after: ".onAppear", in: view), "the settings view has an .onAppear")
        #expect(onAppear.contains("settings.reloadConversationApprovals()"))
    }

    // MARK: - Fixtures

    private enum SettingsTestError: Error { case write, load }

    private struct Fixture {
        let settings: AIProviderSettingsModel
        let registry: AIProviderRegistry
        let store: SettingsApprovalStore
        let provider: AIProviderRecord
    }

    private static func approval(_ providerID: UUID, origin: APIChatOrigin) -> AIProviderConversationApproval {
        AIProviderConversationApproval(providerId: providerID, kind: .openAICompatible, origin: origin, approvedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private static func fixture(seeded: Bool = false, registryReadOnly: Bool = false, approvalLoadFails: Bool = false) -> Fixture {
        let provider = AIProviderRecord(name: "Custom", kind: .openAICompatible, baseURL: customURL, defaultModel: "m")
        let store = SettingsApprovalStore(rows: [provider])
        if seeded { store.approvals = [approval(provider.id, origin: customOrigin)] }
        if approvalLoadFails { store.loadError = SettingsTestError.load }
        let registry = AIProviderRegistry(store: store, secureStore: RecordingSecureValueStore(), isReadOnly: registryReadOnly)
        registry.load()
        let settings = AIProviderSettingsModel(registry: registry, modelLister: SettingsNoModelLister())
        return Fixture(settings: settings, registry: registry, store: store, provider: provider)
    }

    private struct GRDBFixture {
        let database: KlassTermDatabase
        let store: GRDBAIProviderStore
        let secure: RecordingSecureValueStore
        let registry: AIProviderRegistry
        let settings: AIProviderSettingsModel
        let provider: AIProviderRecord
    }

    private static func grdbFixture() throws -> GRDBFixture {
        let dir = TestScratch.root.appendingPathComponent("ai-provider-approval-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let database = try KlassTermDatabase.open(fileURL: dir.appendingPathComponent("klassterm.sqlite"), legacyRegistryURL: nil)
        let store = GRDBAIProviderStore(queue: database.queue)
        let provider = AIProviderRecord(name: "Custom", kind: .openAICompatible, baseURL: customURL, defaultModel: "m")
        try store.insert(provider)
        let secure = RecordingSecureValueStore(items: [AIProviderRegistry.account(for: provider.id): "old-key"])
        let registry = AIProviderRegistry(store: store, secureStore: secure)
        registry.load()
        let settings = AIProviderSettingsModel(registry: registry, modelLister: SettingsNoModelLister())
        return GRDBFixture(database: database, store: store, secure: secure, registry: registry, settings: settings, provider: provider)
    }

    /// Presents the editor, moves the provider to `otherURL` with a new key,
    /// and makes the key write fail.
    private static func editMovedProvider(_ f: GRDBFixture) throws -> AIProviderEditorModel {
        f.settings.presentEdit(id: f.provider.id)
        let editor = try #require(f.settings.editor, "premise: the editor presented")
        editor.updateBaseURL(otherURL)
        editor.setReplacementCredential("new-key")
        try #require(editor.draft.baseURL == otherURL, "premise: the draft moved")
        f.secure.writeError = .unexpected(-1)
        return editor
    }

    private static func requireTable(_ f: GRDBFixture) throws {
        let exists = try f.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'aiProviderConversationApproval'")
        }
        try #require(exists == 1, "v22 creates aiProviderConversationApproval (row D25)")
    }

    private static func insertApproval(_ f: GRDBFixture, providerID: UUID, host: String) throws {
        try f.database.queue.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO aiProviderConversationApproval (providerId, kind, scheme, host, effectivePort, approvedAt)
                VALUES (?, 'openAICompatible', 'https', ?, 443, '2027-01-15 08:00:00.000')
                """, arguments: [providerID.uuidString.lowercased(), host])
        }
    }

    private static func count(_ f: GRDBFixture) throws -> Int? {
        try f.database.queue.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM aiProviderConversationApproval WHERE providerId = ?",
                             arguments: [f.provider.id.uuidString.lowercased()])
        }
    }

    private static func strippedSettingsSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(contentsOf: root.appendingPathComponent("KlassTerm/UI/AIProviderSettingsView.swift"), encoding: .utf8)
        try #require(raw.utf8.count > 1_000, "premise: the settings source was read, not an empty file")
        return LaunchWiringSourceScanTests.strippingComments(raw)
    }

    /// True when the source binds `row.conversationApprovalText` with
    /// `if let NAME =` and draws `Text(NAME)`, or draws the property
    /// directly.
    private static func drawsApprovalText(_ source: String) -> Bool {
        if source.contains("Text(row.conversationApprovalText") { return true }
        guard let regex = try? NSRegularExpression(pattern: #"if let (\w+) = row\.conversationApprovalText"#),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let nameRange = Range(match.range(at: 1), in: source)
        else { return false }
        return source.contains("Text(\(source[nameRange]))")
    }

    private static func region(from startNeedle: String, to nextNeedle: String, in source: String) -> String? {
        guard let start = source.range(of: startNeedle) else { return nil }
        guard let next = source.range(of: nextNeedle, range: start.upperBound..<source.endIndex) else {
            return String(source[start.lowerBound...])
        }
        return String(source[start.lowerBound..<next.lowerBound])
    }

    private static func bracedClosure(after needle: String, in source: String) -> String? {
        guard let needleRange = source.range(of: needle),
              let open = source.range(of: "{", range: needleRange.upperBound..<source.endIndex)
        else { return nil }
        var depth = 0
        var index = open.lowerBound
        while index < source.endIndex {
            let character = source[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return String(source[open.lowerBound...index]) }
            }
            index = source.index(after: index)
        }
        return nil
    }
}

/// An in-memory provider store that holds conversation approvals.
@MainActor
private final class SettingsApprovalStore: AIProviderStore {
    private enum Failure: Error { case loadAfterWrite }

    var rows: [AIProviderRecord]
    var tombstones: [String] = []
    var approvals: [AIProviderConversationApproval] = []
    var loadError: Error?
    var deleteError: Error?
    /// When set, the first approval load after a successful save or delete
    /// throws (once).
    var failFirstLoadAfterWrite = false
    private var failNextLoad = false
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
        if failNextLoad {
            failNextLoad = false
            throw Failure.loadAfterWrite
        }
        if let loadError { throw loadError }
        return approvals
    }

    func saveConversationApproval(_ approval: AIProviderConversationApproval) throws {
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

/// A model lister the approval tests never reach.
private struct SettingsNoModelLister: AIProviderModelListing {
    func listModels(provider: AIProviderRecord, credential: String?) async -> Result<[AIModelDescriptor], APIChatFailure> {
        .failure(.transportFailure("unexpected model-list call"))
    }
}
