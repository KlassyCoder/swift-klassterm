import Foundation
import Testing
@testable import KlassTerm

/// **T-A2-6 (Amendment 2, matrix rows WT2 and WT3). The "New Worktree
/// Pane" sheet's pre-commit workspace-trust caption names the CLI it will
/// actually launch.**
///
/// The caption is P4a matrix row 12: the creation sheet says this BEFORE
/// the user commits. It was an inline literal naming Claude Code, which
/// was correct for as long as that sheet could only create Claude panes.
/// The moment Amendment 2 gives the sheet a `CLIChooser`, a user who picks
/// Codex is told about a workspace-trust prompt from a different product.
///
/// Extracting it to a static function follows this codebase's own
/// established pattern for view-layer copy - a testable static below the
/// view, the `Text` above it manual - the same shape as
/// `ProjectChooserSheet.workstreamPickerMessage(totalCount:)` (which
/// `NewWorktreeSheet` already calls) and
/// `PaneRowView.hookChannelBadge(for:cli:)`.
///
/// **What these tests cannot do.** That `body` calls this function is not
/// observable from here; no test in this project can evaluate a SwiftUI
/// `body`. Manual pass row 15 is that half, and it is a MEASUREMENT
/// rather than a confirmation: what the Codex TUI actually does about
/// workspace trust inside a KlassTerm PTY is matrix row WT3's open
/// `[UNVERIFIED]`, which is why the `.codex` wording says "may".
@Suite("NewWorktreeSheet.workspaceTrustCaption")
struct NewWorktreeSheetCaptionTests {

    /// **Assertion 1.** The `.claude` value is byte-for-byte the literal
    /// that was inline at `NewWorktreeSheet.swift:41` before the
    /// extraction, written out here rather than read from production.
    ///
    /// This is a characterisation pin, and its whole job is to make the
    /// extraction provably faithful: a changed `.claude` string does not
    /// mean the copy was improved, it means the extraction was done
    /// wrong, and it would silently reword a caption P4a's own recovery
    /// matrix specified.
    ///
    /// Production edit that makes this fail: any change to the `.claude`
    /// arm of `NewWorktreeSheet.workspaceTrustCaption(for:)`.
    @Test func theClaudeCaptionIsUnchangedFromTheInlineLiteralItReplaced() {
        #expect(NewWorktreeSheet.workspaceTrustCaption(for: .claude) == "A brand-new worktree folder will prompt Claude Code for workspace trust the first time it opens; attention stays unavailable until that trust is accepted.")
    }

    /// **Assertion 2.** The `.codex` value names Codex, so the caption is
    /// about the product the pane will actually run.
    ///
    /// Production edit that makes this fail: return the `.claude` string
    /// for both cases (the shape a `default:` arm, or a forgotten switch,
    /// would produce).
    @Test func theCodexCaptionNamesCodex() {
        #expect(NewWorktreeSheet.workspaceTrustCaption(for: .codex).contains("Codex"))
    }

    /// **Assertion 3, and the only one of the three that catches the
    /// failure that actually happens.** A copy-pasted `.codex` arm that
    /// still says "Claude Code" passes assertions 1 and 2 (it contains
    /// "Codex" if the author added the word anywhere) and is exactly the
    /// wrong-product caption row WT2 exists for.
    ///
    /// Production edit that makes this fail: copy the `.claude` literal
    /// into the `.codex` arm and edit it incompletely.
    @Test func theCodexCaptionDoesNotMentionClaudeCode() {
        let caption = NewWorktreeSheet.workspaceTrustCaption(for: .codex)
        #expect(!caption.contains("Claude Code"), "the Codex caption tells a Codex user about Claude Code: \(caption)")
    }

    /// The two captions are distinct. A single implementation returning
    /// one string for both cases satisfies "names Codex" only if that one
    /// string names Codex, in which case a CLAUDE pane's caption would
    /// name the wrong product instead - the same defect with the arms
    /// swapped. This is the same independent-provenance guard
    /// `CLIKindDisplayNameTests.theTwoDisplayNamesAreDistinct` applies to
    /// `displayName`, and for the same reason.
    ///
    /// Production edit that makes this fail: return the same value from
    /// both arms.
    @Test func theTwoCaptionsAreDistinct() {
        #expect(NewWorktreeSheet.workspaceTrustCaption(for: .claude) != NewWorktreeSheet.workspaceTrustCaption(for: .codex))
    }

    /// The `.codex` wording claims only what F4 and F11 support: no
    /// session start means no `SessionStart` hook, therefore no session
    /// id. Whether a prompt appears at all in the TUI is row WT3's open
    /// `[UNVERIFIED]`, which is why the sentence hedges with "may" - and
    /// this asserts the hedge, because an implementer tightening it to
    /// "will" would be making a claim nobody has measured.
    ///
    /// Production edit that makes this fail: reword the `.codex` arm to
    /// assert a prompt definitely appears.
    @Test func theCodexCaptionHedgesTheUnverifiedPrompt() {
        let caption = NewWorktreeSheet.workspaceTrustCaption(for: .codex)
        #expect(caption.contains("may"), "row WT3 is unverified, so the caption must not promise a prompt: \(caption)")
        #expect(caption.contains("session id"), "the caption drops the one consequence F4 and F11 do support: \(caption)")
    }

    // MARK: - Hermes row U-3

    /// **Hermes row U-3.** The `.hermes` caption is the plan's step 7
    /// literal, which claims only what KlassTerm does (it names the Hermes
    /// session for the pane and does not wait on a trust prompt), and does
    /// not name another product.
    ///
    /// Production edit that makes this fail: return the Claude or Codex
    /// caption for `.hermes`, or reword it. **Predicted RED**: `"STUB"`.
    @Test func theHermesCaptionIsThePlansLiteral() {
        let caption = NewWorktreeSheet.workspaceTrustCaption(for: .hermes)
        #expect(caption == "A Hermes Agent pane opens a new Hermes session named for this pane in the new worktree; KlassTerm does not wait on a workspace-trust prompt for it.")
        #expect(!caption.contains("Claude Code") && !caption.contains("Codex"), "the Hermes caption names another product: \(caption)")
    }

    /// **Hermes row U-3, the other kinds byte-identical.** The Codex and
    /// shell captions are pinned to their literals at the base commit (the
    /// Claude one already is, above), so adding the `.hermes` arm cannot
    /// reword a neighbour.
    ///
    /// Production edit that makes this fail: any change to the `.codex` or
    /// `.shell` arm. **Declared characterisation row: predicted GREEN
    /// before and after the Hermes implementation.**
    @Test func theCodexAndShellCaptionsAreUnchangedByHermes() {
        #expect(NewWorktreeSheet.workspaceTrustCaption(for: .codex) == "A brand-new worktree folder is not yet trusted by Codex, so the pane may open on a workspace-trust prompt; until it is accepted the session has not started and the pane has no session id.")
        #expect(NewWorktreeSheet.workspaceTrustCaption(for: .shell) == "A terminal pane opens the login shell directly; there is no workspace-trust prompt and no session id to wait on.")
    }
}
