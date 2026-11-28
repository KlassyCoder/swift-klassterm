import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 3, A3-5 point 7: **the Worktrees sheet's row-disabled
/// rule gets a test.** Review finding 8 is not "this predicate is wrong";
/// it is that a behaviour addition shipped with nothing driving it in
/// either direction (`grep`: zero references to
/// `isPromptAlreadyUpInThisWindow` anywhere in `FlightdeckTests` at
/// `8c3074a`). Extracting the predicate to a pure static is the cheapest
/// honest answer, and this is the test that answer exists for.
///
/// **What it deliberately cannot say.** That the two `.disabled`
/// modifiers on the row actually call this function is source text no
/// test in this project can see; `FlightdeckTests` cannot evaluate a
/// SwiftUI `body`. A green here says the rule is right, not that the row
/// uses it.
///
/// **Why the window scoping is not a parameter.** The caller passes
/// `workspace.presentedTeardownPrompt(inWindow: windowID)?.worktreeRecord.id`,
/// so the per-window filtering has already happened by the time this is
/// called: a prompt ANOTHER window is presenting for the same worktree
/// resolves to `nil` here and does not block this window's row. Making
/// the function take a `WindowID` would be a second place for the owner
/// rule to live, which is exactly what A3-4 removes elsewhere.
@MainActor
@Suite("Worktrees sheet row actions (P5.3 Amendment 3, A3-5 point 7)")
struct WorktreesSheetRowActionsTests {
    /// **T-A3-5g.** The row's actions are disabled when THIS window is
    /// already presenting a prompt for THIS row, or when the row is busy,
    /// and enabled otherwise. All four combinations, plus the case the
    /// per-window scoping exists for: a prompt up for a DIFFERENT
    /// worktree leaves this row alone.
    ///
    /// The `(false, false)` row is the positive control in the enabled
    /// direction: a predicate that returned `true` for everything would
    /// disable every row in the sheet permanently, and only this row
    /// catches it.
    ///
    /// Production edit that makes it fail: drop the `isBusy` disjunct
    /// (the busy rows move from `true` to `false`); compare against the
    /// global `workspace.teardownPrompt` instead of the window-scoped
    /// accessor at the call site (not observable here, and stated as
    /// such); return the identity of `presentedPromptWorktreeID != nil`
    /// (the different-worktree row moves from `false` to `true`).
    ///
    /// **RED by design at the stub**: the extracted static returns
    /// `false` for every input, so all three `true` rows reject it.
    @Test func aRowIsDisabledWhileThisWindowPromptsForItOrWhileItIsBusy() {
        let row = WorktreeID()
        let otherRow = WorktreeID()

        #expect(WorktreesSheet.rowActionsDisabled(presentedPromptWorktreeID: row, rowID: row, isBusy: false), "this window is already prompting for this row and its buttons are still live - a second click starts a second probe for the same worktree")
        #expect(WorktreesSheet.rowActionsDisabled(presentedPromptWorktreeID: nil, rowID: row, isBusy: true), "a busy row's buttons are still live")
        #expect(WorktreesSheet.rowActionsDisabled(presentedPromptWorktreeID: row, rowID: row, isBusy: true), "both reasons at once must still disable")

        #expect(!WorktreesSheet.rowActionsDisabled(presentedPromptWorktreeID: nil, rowID: row, isBusy: false), "the positive control: an idle row with no prompt up is disabled, so every row in the sheet is permanently dead")
        #expect(!WorktreesSheet.rowActionsDisabled(presentedPromptWorktreeID: otherRow, rowID: row, isBusy: false), "a prompt up for a DIFFERENT worktree disabled this row")
        #expect(WorktreesSheet.rowActionsDisabled(presentedPromptWorktreeID: otherRow, rowID: row, isBusy: true), "a busy row stayed live merely because the prompt up belongs to another worktree - the two reasons must be independent")
    }
}
