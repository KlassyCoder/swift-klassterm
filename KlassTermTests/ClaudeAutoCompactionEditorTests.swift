import Foundation
import Testing
@testable import KlassTerm

@MainActor
@Suite("Claude auto-compaction editor (B5)")
struct ClaudeAutoCompactionEditorTests {
    @MainActor
    private final class Effects {
        var result: Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError> = .success(.restarted)
        private(set) var values: [Int64?] = []

        func apply(_ value: Int64?) -> Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError> {
            values.append(value)
            return result
        }
    }

    private func target(window: WindowID = WindowID(), original: Int64? = 500_000) -> ClaudeAutoCompactionEditTarget {
        ClaudeAutoCompactionEditTarget(id: UUID(), paneID: PaneID(), windowID: window,
            generation: 7, sessionID: UUID(), originalWindowTokens: original, displayName: "Same label")
    }

    /// Amendment 1: the target begin returns for an invalid stored cell.
    private func flaggedTarget() -> ClaudeAutoCompactionEditTarget {
        ClaudeAutoCompactionEditTarget(id: UUID(), paneID: PaneID(), windowID: WindowID(),
            generation: 7, sessionID: UUID(), originalWindowTokens: nil, displayName: "Same label",
            invalidStoredLiteral: "99999")
    }

    /// A separate presentation whose Save of "200000" must apply 200000: the
    /// permit that proves the shared apply path is reachable.
    private func requireSavePermit() {
        let permitEffects = Effects()
        let permit = ClaudeAutoCompactionEditorModel(target: target(), apply: permitEffects.apply)
        permit.tokenText = "200000"
        #expect(permit.save())
        #expect(permitEffects.values == [Int64(200_000)])
    }

    /// R44. Fails if ClaudeAutoCompactionEditorModel: takes its id from
    /// anywhere but the target, seeds tokenText from anything but the
    /// stored window; save() passes anything but the parsed value, applies
    /// on invalid or out-of-range input, clears the draft on failure, keeps
    /// the error after a successful retry, or returns false after
    /// `.savedForNextStart`; useClaudeDefault() bypasses apply(nil), parses
    /// the draft, or returns true after a failure; or if construction or
    /// editing the draft applies anything (Cancel arm).
    @Test(arguments: ["valid", "lowerBound", "upperBound", "deferred", "invalid", "outOfRange", "overflow",
                      "saveFailure", "default", "defaultFailure", "cancel", "retry"])
    func editorPreservesDraftAndUsesOneApplyPath(arm: String) throws {
        let effects = Effects()
        let captured = target()
        let model = ClaudeAutoCompactionEditorModel(target: captured, apply: effects.apply)
        #expect(model.target == captured && model.id == captured.id)
        #expect(model.tokenText == "500000")
        #expect(model.error == nil)
        try #require(effects.values.isEmpty, "constructing an editor must not apply a setting")

        switch arm {
        case "valid", "lowerBound", "upperBound", "deferred":
            let text: String
            let expected: Int64
            switch arm {
            case "lowerBound": text = "100000"; expected = 100_000
            case "upperBound": text = "1000000"; expected = 1_000_000
            default: text = " \t200000\n"; expected = 200_000
            }
            if arm == "deferred" { effects.result = .success(.savedForNextStart(.missingConversationID)) }
            model.tokenText = text
            #expect(effects.values.isEmpty, "editing is not an apply action")
            #expect(model.save(), "both restarted and saved-for-next-start are successful saves")
            #expect(effects.values == [expected])
            #expect(model.error == nil)
        case "invalid", "outOfRange", "overflow":
            requireSavePermit()
            let text: String
            let expected: ClaudeAutoCompactionError
            switch arm {
            case "invalid": text = "200000x"; expected = .invalidInput
            case "outOfRange": text = "99999"; expected = .outOfRange
            default: text = "99999999999999999999"; expected = .outOfRange
            }
            model.tokenText = text
            #expect(!model.save())
            #expect(model.error == expected)
            #expect(model.tokenText == text)
            #expect(effects.values.isEmpty, "invalid input must not reach persistence or restart")
        case "saveFailure":
            requireSavePermit()
            effects.result = .failure(.persistenceFailed)
            model.tokenText = " 200000 "
            #expect(!model.save(), "a failed apply must leave the sheet open")
            #expect(effects.values == [Int64(200_000)])
            #expect(model.error == .persistenceFailed)
            #expect(model.tokenText == " 200000 ")
        case "default", "defaultFailure":
            if arm == "defaultFailure" {
                let permitEffects = Effects()
                let permit = ClaudeAutoCompactionEditorModel(target: target(), apply: permitEffects.apply)
                #expect(permit.useClaudeDefault())
                let permitExpected: [Int64?] = [nil]
                #expect(permitEffects.values == permitExpected)
                effects.result = .failure(.readOnly)
            }
            model.tokenText = "invalid draft retained on failure"
            let closed = model.useClaudeDefault()
            #expect(closed == (arm == "default"))
            let expected: [Int64?] = [nil]
            #expect(effects.values == expected, "Default uses the same supplied apply closure with nil")
            if arm == "defaultFailure" {
                #expect(model.error == .readOnly)
                #expect(model.tokenText == "invalid draft retained on failure")
            } else {
                #expect(model.error == nil)
            }
        case "cancel":
            model.tokenText = "300000"
            #expect(effects.values.isEmpty, "Cancel/dismissal invokes no model action")
            requireSavePermit()
            #expect(effects.values.isEmpty, "another presentation must not commit the canceled draft")
        default:
            requireSavePermit()
            effects.result = .failure(.staleTarget)
            model.tokenText = "200000"
            #expect(!model.save())
            #expect(model.error == .staleTarget && model.tokenText == "200000")
            effects.result = .success(.restarted)
            model.tokenText = "300000"
            #expect(model.save())
            #expect(effects.values == [Int64(200_000), Int64(300_000)])
            #expect(model.error == nil, "successful retry clears the preceding inline error")
        }
    }

    /// R44 (two windows). Fails if tokenText or error is shared storage
    /// (for example a static), or if a model seeds its draft from another
    /// presentation: an absent stored window must start empty.
    @Test func twoWindowPresentationsKeepTheirOwnDraftTargetAndError() {
        let aTarget = target()
        let bTarget = target(original: nil)
        let aEffects = Effects()
        let bEffects = Effects()
        aEffects.result = .failure(.readOnly)
        let a = ClaudeAutoCompactionEditorModel(target: aTarget, apply: aEffects.apply)
        let b = ClaudeAutoCompactionEditorModel(target: bTarget, apply: bEffects.apply)
        #expect(aTarget.windowID != bTarget.windowID && aTarget.paneID != bTarget.paneID)
        #expect(a.tokenText == "500000" && b.tokenText.isEmpty)
        a.tokenText = "200000"
        b.tokenText = "300000"
        #expect(!a.save())
        #expect(a.error == .readOnly && a.tokenText == "200000")
        #expect(b.error == nil && b.tokenText == "300000")
        #expect(b.save())
        #expect(aEffects.values == [Int64(200_000)] && bEffects.values == [Int64(300_000)])
        #expect(a.target == aTarget && b.target == bTarget)
        #expect(a.error == .readOnly && b.error == nil)
    }

    nonisolated struct Message: Sendable, CustomTestStringConvertible {
        let error: ClaudeAutoCompactionError
        let text: String
        var testDescription: String { "\(error)" }
    }

    /// R45 (amended). Fails if any ClaudeAutoCompactionError.editorMessage
    /// literal differs from plan Step 6: the four Claude-specific strings,
    /// the three Codex strings carried over verbatim (copied here as
    /// literals, never read from CodexAutoCompactionError.editorMessage),
    /// and Amendment 1's `invalidStoredValue` text, which describes the
    /// in-app repair instead of telling the user to wait for one.
    @Test(arguments: [
        Message(error: .invalidInput, text: "Enter a whole number of tokens from 100000 through 1000000 using decimal digits only."),
        Message(error: .outOfRange, text: "Enter a window from 100000 through 1000000 tokens."),
        Message(error: .paneGone, text: "This pane is no longer available. Close this editor and choose an available Claude Code pane."),
        Message(error: .unsupportedPane, text: "This auto-compaction setting is available only for Claude Code terminal panes."),
        Message(error: .staleTarget, text: "This pane or its setting changed while the editor was open. Close and reopen the editor to try again."),
        Message(error: .readOnly, text: "Settings are read-only. The auto-compaction setting was not saved."),
        Message(error: .persistenceFailed, text: "The auto-compaction setting could not be saved. Try again."),
        Message(error: .invalidStoredValue, text: "The saved auto-compaction window is not valid. Enter a window from 100000 through 1000000 tokens and choose Save & Restart, or choose Use Claude Default to remove it."),
    ])
    func editorMessagesMatchPlanLiterals(message: Message) {
        #expect(message.error.editorMessage == message.text)
    }

    /// A21 (amends R44), SP12. Fails if ClaudeAutoCompactionEditorModel's
    /// init ignores `invalidStoredLiteral` (the sheet would open with no
    /// explanation of why the pane refuses to launch), pre-fills the field
    /// with the bad literal, applies at construction, lets an empty Save
    /// through, keeps the error after a successful repair, or routes Use
    /// Claude Default anywhere but apply(nil). The unflagged permit still
    /// starts with no error.
    @Test(arguments: ["save", "default"])
    func flaggedTargetOpensWithTheRepairMessage(arm: String) throws {
        let permitEffects = Effects()
        let permit = ClaudeAutoCompactionEditorModel(target: target(original: nil), apply: permitEffects.apply)
        #expect(permit.error == nil && permit.tokenText.isEmpty)

        let effects = Effects()
        let flagged = flaggedTarget()
        let model = ClaudeAutoCompactionEditorModel(target: flagged, apply: effects.apply)
        #expect(model.target == flagged)
        #expect(model.tokenText == "")
        #expect(model.error == .invalidStoredValue)
        try #require(effects.values.isEmpty, "constructing a flagged editor must not apply a setting")

        if arm == "save" {
            #expect(!model.save())
            #expect(model.error == .invalidInput)
            #expect(effects.values.isEmpty, "an empty draft must not reach persistence")
            model.tokenText = "200000"
            #expect(model.save())
            #expect(effects.values == [Int64(200_000)])
            #expect(model.error == nil)
        } else {
            #expect(model.useClaudeDefault())
            let expected: [Int64?] = [nil]
            #expect(effects.values == expected)
            #expect(model.error == nil)
        }
    }
}
