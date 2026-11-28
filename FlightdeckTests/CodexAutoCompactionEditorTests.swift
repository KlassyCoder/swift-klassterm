import Foundation
import Testing
@testable import Flightdeck

@MainActor
@Suite("Codex auto-compaction editor (B4 R33)")
struct CodexAutoCompactionEditorTests {
    @MainActor
    private final class Effects {
        var result: Result<CodexAutoCompactionApplyOutcome, CodexAutoCompactionError> = .success(.restarted)
        private(set) var values: [Int64?] = []

        func apply(_ value: Int64?) -> Result<CodexAutoCompactionApplyOutcome, CodexAutoCompactionError> {
            values.append(value)
            return result
        }
    }

    private func target(window: WindowID = WindowID(), original: Int64? = 95000) -> CodexAutoCompactionEditTarget {
        CodexAutoCompactionEditTarget(id: UUID(), paneID: PaneID(), windowID: window,
            generation: 7, sessionID: UUID(), originalTokenLimit: original, displayName: "Same label")
    }

    /// R33. Compiling falsifiers in CodexAutoCompactionEditorModel:
    /// save(): pass 3001 instead of the parsed value; call apply on invalid
    /// input; clear tokenText on failure; retain error after a successful
    /// retry; or return false after .savedForNextStart. useCodexDefault():
    /// bypass apply(nil), parse the draft, or return true after a failure.
    /// Adding didSet { _ = apply(nil) } to tokenText fails the Cancel arm.
    @Test(arguments: ["valid", "maximum", "deferred", "invalid", "overflow", "saveFailure", "default", "defaultFailure", "cancel", "retry"])
    func editorPreservesDraftAndUsesOneApplyPath(arm: String) throws {
        let effects = Effects()
        let captured = target()
        let model = CodexAutoCompactionEditorModel(target: captured, apply: effects.apply)
        #expect(model.target == captured && model.id == captured.id)
        #expect(model.tokenText == "95000")
        #expect(model.error == nil)
        try #require(effects.values.isEmpty, "constructing an editor must not apply a setting")

        if ["saveFailure", "defaultFailure", "retry"].contains(arm) {
            let permitEffects = Effects()
            let permit = CodexAutoCompactionEditorModel(target: target(), apply: permitEffects.apply)
            permit.tokenText = "3000"
            if arm == "defaultFailure" {
                #expect(permit.useCodexDefault())
                let expected: [Int64?] = [nil]
                #expect(permitEffects.values == expected)
            } else {
                #expect(permit.save())
                #expect(permitEffects.values == [Int64(3000)])
            }
        }

        switch arm {
        case "valid", "maximum", "deferred":
            let text = arm == "maximum" ? "9223372036854775807" : " \t3000\n"
            let expected: Int64 = arm == "maximum" ? 9_223_372_036_854_775_807 : 3000
            if arm == "deferred" { effects.result = .success(.savedForNextStart(.missingConversationID)) }
            model.tokenText = text
            #expect(effects.values.isEmpty, "editing is not an apply action")
            #expect(model.save(), "both restarted and saved-for-next-start are successful saves")
            #expect(effects.values == [expected])
            #expect(model.error == nil)
        case "invalid", "overflow":
            // A matching successful Save proves the shared apply closure
            // is reachable before the rejected parse is checked.
            let permitEffects = Effects()
            let permit = CodexAutoCompactionEditorModel(target: target(), apply: permitEffects.apply)
            permit.tokenText = "3000"
            #expect(permit.save())
            #expect(permitEffects.values == [Int64(3000)])
            let text = arm == "invalid" ? "3000tokens" : "9223372036854775808"
            let expected: CodexAutoCompactionError = arm == "invalid" ? .invalidInput : .outOfRange
            model.tokenText = text
            #expect(!model.save())
            #expect(model.error == expected)
            #expect(model.tokenText == text)
            #expect(effects.values.isEmpty, "invalid input must not reach persistence/restart")
        case "saveFailure":
            effects.result = .failure(.persistenceFailed)
            model.tokenText = " 3000 "
            #expect(!model.save(), "a failed apply must leave the sheet open")
            #expect(effects.values == [Int64(3000)])
            #expect(model.error == .persistenceFailed)
            #expect(model.tokenText == " 3000 ")
        case "default", "defaultFailure":
            model.tokenText = "invalid draft retained on failure"
            if arm == "defaultFailure" { effects.result = .failure(.readOnly) }
            let closed = model.useCodexDefault()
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
            model.tokenText = "4000"
            #expect(effects.values.isEmpty, "Cancel/dismissal invokes no model action")
            let permitEffects = Effects()
            let permit = CodexAutoCompactionEditorModel(target: target(), apply: permitEffects.apply)
            permit.tokenText = "3000"
            #expect(permit.save())
            #expect(permitEffects.values == [Int64(3000)], "positive control: explicit Save does apply")
            #expect(effects.values.isEmpty, "another presentation must not commit the canceled draft")
        default:
            effects.result = .failure(.staleTarget)
            model.tokenText = "3000"
            #expect(!model.save())
            #expect(model.error == .staleTarget && model.tokenText == "3000")
            effects.result = .success(.restarted)
            model.tokenText = "4000"
            #expect(model.save())
            #expect(effects.values == [Int64(3000), Int64(4000)])
            #expect(model.error == nil, "successful retry clears the preceding inline error")
        }
    }

    /// R33/R34. Compiling falsifier: replace tokenText's stored property
    /// with a computed get/set forwarding to a private static sharedText
    /// string initialized to "". The two window targets
    /// intentionally share a label but have distinct pane/presentation IDs.
    @Test func twoWindowPresentationsKeepTheirOwnDraftTargetAndError() {
        let aTarget = target()
        let bTarget = target(original: nil)
        let aEffects = Effects()
        let bEffects = Effects()
        aEffects.result = .failure(.readOnly)
        let a = CodexAutoCompactionEditorModel(target: aTarget, apply: aEffects.apply)
        let b = CodexAutoCompactionEditorModel(target: bTarget, apply: bEffects.apply)
        #expect(aTarget.windowID != bTarget.windowID && aTarget.paneID != bTarget.paneID)
        #expect(aTarget.id != bTarget.id && aTarget.displayName == bTarget.displayName)
        #expect(a.tokenText == "95000" && b.tokenText.isEmpty)
        a.tokenText = "3000"
        b.tokenText = "4000"
        #expect(!a.save())
        #expect(a.error == .readOnly && a.tokenText == "3000")
        #expect(b.error == nil && b.tokenText == "4000")
        #expect(b.save())
        #expect(aEffects.values == [Int64(3000)] && bEffects.values == [Int64(4000)])
        #expect(a.target == aTarget && b.target == bTarget)
        #expect(a.error == .readOnly && b.error == nil)
    }
}
