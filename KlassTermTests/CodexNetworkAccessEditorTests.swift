import Foundation
import Testing
@testable import KlassTerm

/// B5 of the Codex Network Access plan: rows N59 (editor model) and N60
/// (messages and labels), plus the sheet's "this session started with" line
/// from plan Step 7 item 4, which has no matrix row of its own.
///
/// Every expected string is copied from the plan text (Step 6, N60, Step 7),
/// never read from `editorMessage`, `defaultChoiceLabel` or
/// `currentSessionLine`.
@MainActor
@Suite("Codex network access editor (B5)")
struct CodexNetworkAccessEditorTests {
    @MainActor
    private final class Effects {
        var result: Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError> = .success(.restarted)
        private(set) var values: [CodexNetworkAccessPaneSetting] = []

        func apply(_ setting: CodexNetworkAccessPaneSetting) -> Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError> {
            values.append(setting)
            return result
        }
    }

    private func target(
        original: CodexNetworkAccessPaneSetting = .off,
        defaultMode: CodexNetworkAccessMode? = .codexSettings,
        launched: CodexNetworkAccessLaunch? = nil
    ) -> CodexNetworkAccessEditTarget {
        CodexNetworkAccessEditTarget(id: UUID(), paneID: PaneID(), windowID: WindowID(),
            generation: 7, sessionID: UUID(), originalSetting: original, displayName: "Same label",
            defaultMode: defaultMode, launched: launched)
    }

    /// The target `beginCodexNetworkAccessEdit` returns for an invalid stored
    /// cell: no original setting, the cell's `quote()` literal kept.
    private func flaggedTarget() -> CodexNetworkAccessEditTarget {
        CodexNetworkAccessEditTarget(id: UUID(), paneID: PaneID(), windowID: WindowID(),
            generation: 7, sessionID: UUID(), originalSetting: nil, displayName: "Same label",
            invalidStoredLiteral: "'yes'", defaultMode: .on)
    }

    /// A separate presentation whose Save of `.useDefault` must apply
    /// `.useDefault` exactly once: the permit that proves the shared apply
    /// path is reachable while the arm under test asserts no apply.
    private func requireSavePermit() {
        let permitEffects = Effects()
        let permit = CodexNetworkAccessEditorModel(target: target(original: .off), apply: permitEffects.apply)
        permit.selection = .useDefault
        #expect(permit.save())
        #expect(permitEffects.values == [.useDefault])
        #expect(permit.error == nil)
    }

    // MARK: - N59: selection

    /// N59. Fails if CodexNetworkAccessEditorModel.init seeds `selection`
    /// from anything but `target.originalSetting` (a constant such as `.on`
    /// or `.useDefault`, or the target's `defaultMode`), takes its id from
    /// anywhere but the target, presets an error for an unflagged target, or
    /// applies anything at construction. The arguments are the two non-`.on`
    /// originals; each is paired with an `.on` original so a constant seed
    /// cannot satisfy both.
    @Test(arguments: [CodexNetworkAccessPaneSetting.useDefault, .off])
    func selectionStartsAtTheOriginalSetting(original: CodexNetworkAccessPaneSetting) throws {
        let captured = target(original: original, defaultMode: .on)
        try #require(captured.originalSetting == original, "fixture premise: target carries the original")
        try #require(captured.invalidStoredLiteral == nil, "fixture premise: target is not flagged")
        let effects = Effects()
        let model = CodexNetworkAccessEditorModel(target: captured, apply: effects.apply)

        let pairedTarget = target(original: .on, defaultMode: .on)
        let pairedEffects = Effects()
        let paired = CodexNetworkAccessEditorModel(target: pairedTarget, apply: pairedEffects.apply)

        #expect(model.selection == original)
        #expect(paired.selection == .on)
        #expect(model.selection != paired.selection, "selection follows each target's own original")
        #expect(model.target == captured && model.id == captured.id)
        #expect(model.error == nil && paired.error == nil, "an unflagged target opens without an error")
        #expect(effects.values.isEmpty && pairedEffects.values.isEmpty, "constructing an editor must not apply")
    }

    // MARK: - N59: save and cancel

    /// N59, D5. Fails if CodexNetworkAccessEditorModel.save(): passes
    /// anything but the current `selection` (for example the target's
    /// original), calls apply more or less than once, skips apply when the
    /// selection is unchanged (D5: an unchanged save still restarts, so the
    /// editor must not short-circuit), returns false after
    /// `.savedForNextStart`, sets an error on success, or keeps a preceding
    /// error after a successful retry; or if assigning `selection` applies
    /// (a `didSet` calling apply), which the cancel arm catches.
    @Test(arguments: ["changed", "unchanged", "deferred", "cancel", "retry"])
    func saveUsesOneApplyCallWithTheSelection(arm: String) throws {
        let effects = Effects()
        let captured = target(original: .off)
        try #require(captured.originalSetting == .off, "fixture premise: original is Off")
        let model = CodexNetworkAccessEditorModel(target: captured, apply: effects.apply)
        #expect(model.selection == .off)
        try #require(effects.values.isEmpty, "constructing an editor must not apply a setting")

        switch arm {
        case "changed":
            model.selection = .useDefault
            #expect(effects.values.isEmpty, "changing the selection is not an apply action")
            #expect(model.save())
            #expect(effects.values == [.useDefault], "save applies the selection, not the original")
            #expect(model.error == nil)
        case "unchanged":
            #expect(model.save())
            #expect(effects.values == [.off], "an unchanged save still applies, once")
            #expect(model.error == nil)
        case "deferred":
            effects.result = .success(.savedForNextStart(.inactivePane))
            model.selection = .on
            #expect(model.save(), "saved-for-next-start is a successful save")
            #expect(effects.values == [.on])
            #expect(model.error == nil)
        case "cancel":
            model.selection = .on
            model.selection = .useDefault
            #expect(effects.values.isEmpty, "Cancel/dismissal invokes no model action")
            requireSavePermit()
            #expect(effects.values.isEmpty, "another presentation must not commit the canceled selection")
        default:
            effects.result = .failure(.staleTarget)
            model.selection = .on
            #expect(!model.save())
            #expect(model.error == .staleTarget && model.selection == .on)
            effects.result = .success(.restarted)
            model.selection = .useDefault
            #expect(model.save())
            #expect(effects.values == [.on, .useDefault])
            #expect(model.error == nil, "a successful retry clears the preceding inline error")
        }
    }

    /// N59. Fails if CodexNetworkAccessEditorModel.save() returns true on an
    /// apply failure (the sheet would close on a failed save), drops or
    /// rewrites the failure (for example mapping every failure to
    /// `.persistenceFailed`), resets `selection` to the original on failure,
    /// skips apply, or calls it more than once. The permit is a separate
    /// presentation whose save succeeds. Amendment 1 row A5 adds the
    /// `.readOnlyInvalidDefault` arm so a mapping that rewrites the new case
    /// fails too.
    @Test(arguments: [CodexNetworkAccessError.paneGone, .unsupportedPane, .staleTarget, .readOnly,
                      .persistenceFailed, .invalidStoredValue, .invalidDefaultValue, .readOnlyInvalidDefault])
    func failedSaveKeepsTheSelectionAndShowsTheError(failure: CodexNetworkAccessError) {
        requireSavePermit()
        let effects = Effects()
        effects.result = .failure(failure)
        let model = CodexNetworkAccessEditorModel(target: target(original: .off), apply: effects.apply)
        model.selection = .on
        #expect(!model.save(), "a failed apply must leave the sheet open")
        #expect(effects.values == [.on], "the failed save still called apply exactly once")
        #expect(model.error == failure)
        #expect(model.selection == .on, "the user's selection survives a failed save")
    }

    /// N59 (two windows). Fails if `selection` or `error` is shared storage
    /// (for example a static), or if one model seeds its selection from
    /// another presentation.
    @Test func twoWindowPresentationsKeepTheirOwnSelectionTargetAndError() {
        let aTarget = target(original: .off)
        let bTarget = target(original: .useDefault)
        let aEffects = Effects()
        let bEffects = Effects()
        aEffects.result = .failure(.readOnly)
        let a = CodexNetworkAccessEditorModel(target: aTarget, apply: aEffects.apply)
        let b = CodexNetworkAccessEditorModel(target: bTarget, apply: bEffects.apply)
        #expect(aTarget.windowID != bTarget.windowID && aTarget.paneID != bTarget.paneID)
        #expect(a.selection == .off && b.selection == .useDefault)
        a.selection = .on
        #expect(b.selection == .useDefault, "editing one presentation leaves the other alone")
        #expect(!a.save())
        #expect(a.error == .readOnly && a.selection == .on)
        #expect(b.error == nil && b.selection == .useDefault)
        #expect(b.save())
        #expect(aEffects.values == [.on] && bEffects.values == [.useDefault])
        #expect(a.target == aTarget && b.target == bTarget)
        #expect(a.error == .readOnly && b.error == nil)
    }

    // MARK: - N59: flagged target

    /// N59, D8. Fails if CodexNetworkAccessEditorModel.init ignores
    /// `invalidStoredLiteral` (the sheet would open with no explanation of
    /// why the pane refuses to start), seeds a flagged selection with
    /// anything but `.useDefault`, applies at construction, keeps the repair
    /// error after a successful save, or clears the selection or error on a
    /// failed one. The unflagged permit opens with no error.
    @Test(arguments: ["saveOff", "saveDefault", "failure"])
    func flaggedTargetOpensAtDefaultWithTheRepairMessage(arm: String) throws {
        let permitEffects = Effects()
        let permit = CodexNetworkAccessEditorModel(target: target(original: .useDefault), apply: permitEffects.apply)
        #expect(permit.error == nil && permit.selection == .useDefault)

        let flagged = flaggedTarget()
        try #require(flagged.originalSetting == nil, "fixture premise: a flagged target has no original")
        try #require(flagged.invalidStoredLiteral != nil, "fixture premise: a flagged target keeps the literal")
        let effects = Effects()
        let model = CodexNetworkAccessEditorModel(target: flagged, apply: effects.apply)
        #expect(model.target == flagged)
        #expect(model.selection == .useDefault)
        #expect(model.error == .invalidStoredValue)
        try #require(effects.values.isEmpty, "constructing a flagged editor must not apply a setting")

        switch arm {
        case "saveOff":
            model.selection = .off
            #expect(model.save())
            #expect(effects.values == [.off])
            #expect(model.error == nil, "a successful repair clears the repair message")
        case "saveDefault":
            #expect(model.save())
            #expect(effects.values == [.useDefault], "Save with the preset Default applies Default")
            #expect(model.error == nil)
        default:
            effects.result = .failure(.persistenceFailed)
            model.selection = .on
            #expect(!model.save())
            #expect(effects.values == [.on])
            #expect(model.error == .persistenceFailed && model.selection == .on)
        }
    }

    // MARK: - N60: messages and labels

    nonisolated struct Message: Sendable, CustomTestStringConvertible {
        let error: CodexNetworkAccessError
        let text: String
        var testDescription: String { "\(error)" }
    }

    /// N60. Fails if any CodexNetworkAccessError.editorMessage literal
    /// differs from plan Step 6 (copied here as literals). The `staleTarget`
    /// text tells the user to close and reopen the editor, carrying Claude
    /// finding 7 forward. Amendment 1 row A5 (finding 1): the
    /// `readOnlyInvalidDefault` arm fails if its message is anything but the
    /// amendment's E1 literal, for example the test-first sentinel or the
    /// writable `invalidDefaultValue` text that tells the user to choose a
    /// default Settings cannot save.
    @Test(arguments: [
        Message(error: .paneGone, text: "This pane is no longer available. Close this editor and choose an available Codex pane."),
        Message(error: .unsupportedPane, text: "Network access settings are available only for Codex terminal panes."),
        Message(error: .staleTarget, text: "This pane or its setting changed while the editor was open. Close and reopen the editor to try again."),
        Message(error: .readOnly, text: "Settings are read-only. The network access setting was not saved."),
        Message(error: .persistenceFailed, text: "The network access setting could not be saved. Try again."),
        Message(error: .invalidStoredValue, text: "The saved network access setting for this pane is not valid. Choose Default, On or Off and choose Save & Restart to replace it."),
        Message(error: .invalidDefaultValue, text: "The saved default for Codex network access is not valid. Choose a default in Settings > Codex."),
        Message(error: .readOnlyInvalidDefault, text: "The saved default for Codex network access is not valid, and Settings are read-only, so it cannot be replaced in this build."),
    ])
    func editorMessagesMatchPlanLiterals(message: Message) {
        #expect(message.error.editorMessage == message.text)
    }

    nonisolated struct ChoiceLabel: Sendable, CustomTestStringConvertible {
        let mode: CodexNetworkAccessMode?
        let text: String
        var testDescription: String { mode.map { "\($0)" } ?? "nil" }
    }

    /// N60. Fails if CodexNetworkAccessPolicy.defaultChoiceLabel differs from
    /// the N60 literals: for example a missing "Default (" prefix, the
    /// Settings tab's bare option names, or a nil (invalid or unreadable
    /// global) label that names a value instead of "not available".
    @Test(arguments: [
        ChoiceLabel(mode: nil, text: "Default (not available)"),
        ChoiceLabel(mode: .codexSettings, text: "Default (Use Codex Settings)"),
        ChoiceLabel(mode: .on, text: "Default (On)"),
        ChoiceLabel(mode: .off, text: "Default (Off)"),
    ])
    func defaultChoiceLabelsMatchPlanLiterals(label: ChoiceLabel) {
        #expect(CodexNetworkAccessPolicy.defaultChoiceLabel(label.mode) == label.text)
    }

    // MARK: - Step 7 item 4: current session line (no matrix row)

    nonisolated struct SessionLine: Sendable, CustomTestStringConvertible {
        let mode: CodexNetworkAccessMode
        let followedDefault: Bool
        let text: String
        var testDescription: String { "\(mode), followedDefault \(followedDefault)" }
    }

    /// Plan Step 7 item 4. Fails if CodexNetworkAccessEditorModel
    /// .currentSessionLine is non-nil for a target with no launched record
    /// (the sheet would describe a session that never started), or if its
    /// text differs from the Step 7 literals. The plan writes the three
    /// variants as "This session started with network access On." / "Off." /
    /// "following Codex settings."; the third is the first sentence with its
    /// last word replaced, so it reads "This session started with network
    /// access following Codex settings." The plan names no variant for
    /// `followedDefault`, so both values give the same text.
    @Test(arguments: [
        SessionLine(mode: .on, followedDefault: false, text: "This session started with network access On."),
        SessionLine(mode: .on, followedDefault: true, text: "This session started with network access On."),
        SessionLine(mode: .off, followedDefault: false, text: "This session started with network access Off."),
        SessionLine(mode: .off, followedDefault: true, text: "This session started with network access Off."),
        SessionLine(mode: .codexSettings, followedDefault: true,
                    text: "This session started with network access following Codex settings."),
    ])
    func currentSessionLineDescribesTheLaunchedValue(line: SessionLine) throws {
        let noLaunch = target(original: .off, launched: nil)
        try #require(noLaunch.launched == nil, "fixture premise: no launched record")
        let silent = CodexNetworkAccessEditorModel(target: noLaunch, apply: Effects().apply)
        #expect(silent.currentSessionLine == nil, "no launched record, no session line")

        let launched = CodexNetworkAccessLaunch(mode: line.mode, followedDefault: line.followedDefault)
        let launchedTarget = target(original: .off, launched: launched)
        try #require(launchedTarget.launched == launched, "fixture premise: target carries the launch")
        let model = CodexNetworkAccessEditorModel(target: launchedTarget, apply: Effects().apply)
        #expect(model.currentSessionLine == line.text)
    }
}
