import Foundation
import SwiftUI

/// Which host presents `PaneWorkspace.teardownPrompt` (row T26: both hosts
/// evaluate the binding for one prompt; exactly one presents it).
enum TeardownPromptHost: Equatable {
    /// `ConsoleRootView`'s root - the pane-close path, and any prompt the
    /// Worktrees sheet is not on screen to host.
    case console
    /// `WorktreesSheet`'s root - a sheet-initiated (`paneID == nil`) prompt
    /// presented over the sheet itself (row T22).
    case worktreesSheet
}

/// Closing a pane that owns a worktree, OR removing a worktree directly
/// from the Worktrees sheet (P4a amendment section B), OR the row 22
/// change-count reconfirmation - ONE `.sheet` host, anchored on its host's
/// root, never inside a `Menu` content closure (P4 plan step 27), reading
/// the ONE `PaneWorkspace.teardownPrompt` (SP-6). `ConsoleRootView` and
/// `WorktreesSheet` each apply this modifier with their own `host`, and
/// `host(for:isWorktreesSheetPresented:)` decides which of the two actually
/// presents a given prompt.
///
/// The sheet appears IMMEDIATELY (`TeardownMeasurements.pending`) with both
/// action buttons DISABLED and Cancel live; the buttons enable once the
/// probe lands (`actions(for:now:)`). **The `.disabled` modifier and the
/// action bodies read the SAME `Actions` value** (SP-3), so affordance and
/// enforcement cannot disagree - a disabled button is a UI affordance,
/// unobservable from tests; the action-body guard
/// (`runDestructiveAction`/`runNonDestructiveAction`) is what a test
/// drives.
///
/// **D7: the non-destructive option is the default.** "Close Pane Only"
/// (`paneID != nil`) / "Leave Worktree in Place" (`paneID == nil`) carries
/// `.keyboardShortcut(.defaultAction)` and no `role:`; the destructive
/// button is `role: .destructive` and never the default; "Cancel" carries
/// `.keyboardShortcut(.cancelAction)` and does NOTHING but dismiss (row
/// 34 / SP-4).
///
/// **Every `TeardownAuthorization(` construction lives in THIS file** (SP-9,
/// `TeardownAuthorizationConstructionScanTests`), inside `actions(for:now:)`
/// - the one gate through which the `.pending` case yields `nil` (SP-2).
struct WorktreeTeardownConfirmation: ViewModifier {
    let workspace: PaneWorkspace
    let host: TeardownPromptHost
    /// P5.3 Amendment 2 (A2-P4): the window this modifier's host is
    /// rendered in - `presentedPrompt` below uses it to ask `presents(...)`
    /// whether THIS window may present the current prompt.
    let windowID: WindowID
    let onCloseOnly: (PaneID) -> Void
    /// Takes the whole prompt, not just `paneID`, so a sheet-initiated
    /// (`paneID == nil`) removal still carries `worktreeRecord.id` - the
    /// only thing that identifies WHICH worktree to tear down when no pane
    /// is involved at all.
    let onCloseAndRemove: (PaneWorkspace.WorktreeTeardownPrompt, WorktreeTeardownCoordinator.TeardownAuthorization) -> Void

    /// Plan section 3.4: the spinner is suppressed for this long after
    /// presentation (measured common case 0.10 s, so a 2.5x margin), with
    /// the status row's HEIGHT reserved from frame 1 so nothing jumps at
    /// the grace or at resolution.
    static let spinnerGrace: TimeInterval = 0.25

    /// What the two action buttons may do RIGHT NOW, derived purely from
    /// the prompt value. `authorization` is `nil` exactly while
    /// `measurements == .pending` (SP-2) - the non-optional
    /// `TeardownAuthorization.derivedData:` makes that structural, since
    /// only a `.resolved` match can supply it.
    struct Actions: Equatable {
        let isEnabled: Bool
        let authorization: WorktreeTeardownCoordinator.TeardownAuthorization?
    }

    /// The status row under the message (rows T19/T20): the SAME reserved
    /// height in every case, so the sheet never resizes.
    enum StatusRow: Equatable {
        /// `.pending`, grace not yet elapsed: blank, height reserved.
        case reservedSpace
        /// `.pending`, grace elapsed: a `ProgressView` (its
        /// `.accessibilityLabel` on the `ProgressView` itself, never the
        /// enclosing `HStack`) beside this text.
        case checking(String)
        /// `.resolved`: blank, same reserved height - nothing jumps at
        /// resolution either.
        case resolved
    }

    /// What an action body did when driven (rows T8/T9, SP-3).
    enum ActionResult: Equatable {
        case acted
        /// `actions(for:now:).isEnabled == false`: the body returned early
        /// without calling its callback - independent of whether SwiftUI
        /// honours `.disabled` for a `.defaultAction` keystroke.
        case refusedWhilePending
    }

    /// AM-6 / SP-13: the sheet's three buttons, iterated by the view in
    /// `buttonOrder` - never in source order - so the order is a testable
    /// VALUE. Leading to trailing: Cancel, destructive, non-destructive
    /// default (NSAlert's own layout: the safe default sits in the
    /// trailing slot, under both the pointer and Return; the destructive
    /// button is never trailing).
    enum ButtonSlot: Hashable, CaseIterable {
        case cancel
        case destructive
        case nonDestructiveDefault
    }

    /// See `ButtonSlot`. The architect explicitly declines to claim a
    /// falsifier for "the constant is declared and then ignored by the
    /// view": that is a manual check (M10), not a unit-testable one.
    ///
    static let buttonOrder: [ButtonSlot] = [.cancel, .destructive, .nonDestructiveDefault]

    /// Conditional on `prompt.paneID`, same test as every button below:
    /// "Close Pane" only when a pane close is actually involved, "Remove
    /// Worktree" for the sheet-initiated (`paneID == nil`) path and the
    /// reconfirmation, where no pane is involved at all.
    static func title(for prompt: PaneWorkspace.WorktreeTeardownPrompt) -> String {
        prompt.paneID != nil ? "Close Pane" : "Remove Worktree"
    }

    /// "Close Pane Only" / "Leave Worktree in Place" - `paneID`-dependent.
    /// Does not depend on `measurements`: the button exists, disabled, from
    /// frame 1 (row T1).
    static func nonDestructiveLabel(for prompt: PaneWorkspace.WorktreeTeardownPrompt) -> String {
        prompt.paneID != nil ? "Close Pane Only" : "Leave Worktree in Place"
    }

    /// The destructive button's label: the verb ("Close Pane and Remove
    /// Worktree" / "Remove Worktree"), plus, once `.resolved`, "(discards N
    /// uncommitted change(s))" or "(uncommitted changes could not be
    /// measured)"; while `.pending` the bare verb, since no count is known
    /// yet (row T1).
    static func destructiveLabel(for prompt: PaneWorkspace.WorktreeTeardownPrompt) -> String {
        let verb = prompt.paneID != nil ? "Close Pane and Remove Worktree" : "Remove Worktree"
        guard case .resolved(let count, let measured, _) = prompt.measurements else {
            return verb
        }
        guard measured else {
            return "\(verb) (uncommitted changes could not be measured)"
        }
        guard count > 0 else {
            return verb
        }
        let plural = count == 1 ? "" : "s"
        return "\(verb) (discards \(count) uncommitted change\(plural))"
    }

    /// Row T2/T3/T5/T6/T23: names the worktree path, branch, and - once
    /// `.resolved` - the change count (or that git status could not be
    /// read), the DerivedData sentence from `derivedDataLine(for:)`, the
    /// row 22 mismatch ("You confirmed N ...; this worktree now has M.
    /// Nothing was removed." plus that this is the only re-confirmation
    /// KlassTerm will offer), that the branch is left in place, and that
    /// this cannot be undone. While `.pending` it names only what is
    /// already known (path, branch, mismatch, the two constant closing
    /// sentences) - never a count or a folder sentence it does not have.
    ///
    /// **AM-3 / SP-10: a `changeCountMismatch` replaces only the
    /// CHANGE-COUNT sentences, never the DerivedData one.** The two are
    /// independent sections, not one `if`/`else if` chain - the earlier
    /// chain suppressed the DerivedData sentence for every mismatch
    /// prompt, so the dialog authorized deleting a frozen match set
    /// (`actions(for:now:)` builds the authorization from that exact set)
    /// while never naming it. D-B on the UI side: every `DerivedDataMatchSet`
    /// `actions(for:now:)` can turn into an authorization must be named by
    /// this SAME prompt's message.
    static func message(for prompt: PaneWorkspace.WorktreeTeardownPrompt) -> String {
        var lines = ["\(prompt.worktreeRecord.worktreePath)\nBranch: \(prompt.worktreeRecord.branch)"]
        if let mismatch = prompt.changeCountMismatch {
            lines.append("You confirmed \(mismatch.expectedCount) uncommitted change(s); this worktree now has \(mismatch.foundCount). Nothing was removed.")
            lines.append("This is the only re-confirmation KlassTerm will offer for this attempt; a further change will need a fresh removal.")
        } else if case .resolved(let count, let measured, _) = prompt.measurements {
            if !measured {
                lines.append("KlassTerm could not read this worktree's current git status, so the number of uncommitted changes below is unknown.")
            } else if count > 0 {
                lines.append("\(count) uncommitted change(s) will be discarded if you remove the worktree.")
            }
        }
        // Independent of the section above: whatever `actions(for:now:)`
        // would authorize deleting is named here regardless of whether
        // this is an ordinary prompt or a mismatch reconfirmation.
        if case .resolved(_, _, let derivedData) = prompt.measurements, let derivedDataLine = derivedDataLine(for: derivedData) {
            lines.append(derivedDataLine)
        }
        // Hermes Agent Support (SP-H10): KlassTerm cannot see or stop a
        // turn running in the shared Hermes gateway, so say so where the
        // user commits to removing the worktree.
        if prompt.closingPaneCLI == .hermes {
            lines.append("This is a Hermes Agent pane. Closing it only disconnects it from its Hermes session, so a turn that is still running continues in Hermes and may keep changing files in this worktree. Stop that turn in Hermes before removing the worktree.")
        }
        lines.append("The branch itself is left in place; delete it separately from Manage Worktrees if wanted.")
        lines.append("This cannot be undone.")
        return lines.joined(separator: "\n")
    }

    /// SP-2/SP-3: `.pending` -> `isEnabled: false, authorization: nil`;
    /// `.resolved` -> enabled, with the ONE `TeardownAuthorization(`
    /// construction in the app: `uncommittedChangeCount` from the
    /// measurement, `allowsForce: !wasMeasured || count > 0`,
    /// `alsoDeleteBranch: false` (no UI affordance exists to change it),
    /// `confirmedAt: now`, `derivedData:` the resolved, frozen set (D-B).
    static func actions(for prompt: PaneWorkspace.WorktreeTeardownPrompt, now: Date) -> Actions {
        guard case .resolved(let count, let measured, let derivedData) = prompt.measurements else {
            return Actions(isEnabled: false, authorization: nil)
        }
        return Actions(
            isEnabled: true,
            authorization: WorktreeTeardownCoordinator.TeardownAuthorization(
                uncommittedChangeCount: count,
                allowsForce: !measured || count > 0,
                alsoDeleteBranch: false,
                confirmedAt: now,
                derivedData: derivedData
            )
        )
    }

    /// Rows T19/T20: `graceElapsed` is a PARAMETER, not a timer read
    /// inside the view, so all three cases are reachable without waiting.
    static func statusRow(for prompt: PaneWorkspace.WorktreeTeardownPrompt, graceElapsed: Bool) -> StatusRow {
        switch prompt.measurements {
        case .pending:
            return graceElapsed ? .checking("Checking this worktree for uncommitted changes and Xcode build data...") : .reservedSpace
        case .resolved:
            return .resolved
        }
    }

    /// Row T26: exactly one host presents a given prompt. A pane-close
    /// prompt (`paneID != nil`) is always the console's (row T21 has
    /// already dismissed the Worktrees sheet). A `paneID == nil` prompt is
    /// the Worktrees sheet's while that sheet is up (row T22, presented
    /// over it) and the console's otherwise - including the row 22
    /// reconfirmation for a rail-driven close, which arrives with NO sheet
    /// open and must still be presented by somebody (row T25's would-be
    /// orphan).
    static func host(for prompt: PaneWorkspace.WorktreeTeardownPrompt, isWorktreesSheetPresented: Bool) -> TeardownPromptHost {
        prompt.paneID != nil || !isWorktreesSheetPresented ? .console : .worktreesSheet
    }

    /// P5.3 Amendment 3, A3-4, property A3-P7's host half (replacing
    /// Amendment 2's A2-P4 `presents(prompt:inWindow:isWorktreesSheetPresented:host:)`):
    /// a PURE HOST PARTITION over `host(for:isWorktreesSheetPresented:)`,
    /// with no owner term of its own. `PaneWorkspace.presentedTeardownPrompt(inWindow:)`
    /// is the single owner gate (`prompt.owningWindowID == id`); duplicating
    /// that check here made A2-P4's own named falsifying edit - "delete the
    /// `prompt.owningWindowID == windowID` check from
    /// `WorktreeTeardownConfirmation.presentedPrompt`" - a no-op against
    /// production, since the copy this function used to carry was
    /// unreachable behind the model's own gate. The view's `presentedPrompt`
    /// calls `presentedTeardownPrompt(inWindow:)` FIRST and this SECOND, so
    /// the owner check runs exactly once, in the one place a test can drive
    /// it (SP-3's "affordance and enforcement cannot disagree" shape).
    static func presents(prompt: PaneWorkspace.WorktreeTeardownPrompt, isWorktreesSheetPresented: Bool, host: TeardownPromptHost) -> Bool {
        Self.host(for: prompt, isWorktreesSheetPresented: isWorktreesSheetPresented) == host
    }

    /// The destructive button's action BODY, extracted so a test can drive
    /// it directly: re-reads `actions(for:now:)` and returns
    /// `.refusedWhilePending` without calling EITHER callback when there
    /// is no authorization (SP-3, row T8 guard (b), row T28); otherwise
    /// calls `onDismiss()` FIRST, then `onCloseAndRemove(prompt,
    /// authorization)`, and returns `.acted` (AM-1 / SP-11 / rows T9, T27:
    /// acting and dismissing are one event). Dismiss-before-callback
    /// because the decision is taken at that instant, so the prompt is
    /// stale from that instant, and it stays correct if a callback ever
    /// presents a new prompt synchronously; safe because `prompt` is a
    /// value parameter. `onDismiss` is NOT defaulted - a `{}` default is
    /// the exact omission AM-1 fixes - and sits BEFORE the action callback
    /// so trailing-closure call sites keep binding to the action.
    ///
    static func runDestructiveAction(
        for prompt: PaneWorkspace.WorktreeTeardownPrompt,
        now: Date,
        onDismiss: () -> Void,
        onCloseAndRemove: (PaneWorkspace.WorktreeTeardownPrompt, WorktreeTeardownCoordinator.TeardownAuthorization) -> Void
    ) -> ActionResult {
        let gate = actions(for: prompt, now: now)
        guard gate.isEnabled, let authorization = gate.authorization else {
            return .refusedWhilePending
        }
        onDismiss()
        onCloseAndRemove(prompt, authorization)
        return .acted
    }

    /// The non-destructive (default) button's action BODY: same
    /// `actions(for:now:).isEnabled` guard, refusing without calling
    /// EITHER callback while `.pending` (row T28); when enabled, calls
    /// `onDismiss()` FIRST, then `onCloseOnly(paneID)` for a pane-close
    /// prompt, and returns `.acted`. For a `paneID == nil` prompt there is
    /// nothing to close, so the dismissal IS the whole action - which is
    /// only true because this body actually dismisses (AM-1 corrected the
    /// earlier wording here, which described dismissal as happening while
    /// the body never called it, so "Leave Worktree in Place" did nothing
    /// at all on the sheet-initiated path, row T30). Same
    /// dismiss-before-callback ordering and non-defaulted `onDismiss` as
    /// `runDestructiveAction`.
    ///
    static func runNonDestructiveAction(
        for prompt: PaneWorkspace.WorktreeTeardownPrompt,
        now: Date,
        onDismiss: () -> Void,
        onCloseOnly: (PaneID) -> Void
    ) -> ActionResult {
        guard actions(for: prompt, now: now).isEnabled else {
            return .refusedWhilePending
        }
        onDismiss()
        if let paneID = prompt.paneID {
            onCloseOnly(paneID)
        }
        return .acted
    }

    /// `nil` (no sentence at all) when nothing was found - row 26 requires
    /// this to stay DISTINCT from an unreadable root, which gets its own,
    /// different sentence, never silence. Row 57: "at least" only when the
    /// size walk was bounded. Unchanged from P4b-1 (SP-8).
    static func derivedDataLine(for derivedData: DerivedDataSweeper.DerivedDataMatchSet) -> String? {
        guard derivedData.rootWasReadable else {
            return "KlassTerm could not inspect the Xcode DerivedData folder, so build data for this worktree may be left behind."
        }
        guard !derivedData.matches.isEmpty else {
            return nil
        }
        let plural = derivedData.matches.count == 1 ? "" : "s"
        let formattedSize = ByteCountFormatter.string(fromByteCount: derivedData.totalSizeBytes, countStyle: .file)
        let sizePrefix = derivedData.totalSizeIsLowerBound ? "at least " : ""
        return "\(derivedData.matches.count) Xcode DerivedData folder\(plural) (\(sizePrefix)\(formattedSize)) will also be removed."
    }

    private var presentedPrompt: PaneWorkspace.WorktreeTeardownPrompt? {
        // A3-4: the owner gate runs FIRST, through the model's own
        // `presentedTeardownPrompt(inWindow:)` - the single reader that
        // decides "does THIS window own the current prompt at all". Only
        // once that holds does the host partition (no owner term of its
        // own) decide whether THIS host, within that window, is the one
        // that presents it.
        guard let prompt = workspace.presentedTeardownPrompt(inWindow: windowID),
              Self.presents(prompt: prompt, isWorktreesSheetPresented: workspace.presentation(inWindow: windowID).isWorktreesSheetPresented, host: host) else {
            return nil
        }
        return prompt
    }

    func body(content: Content) -> some View {
        content.sheet(
            item: Binding(
                get: { presentedPrompt },
                // Interactive dismissal (Esc, click-outside) has no prompt
                // of its own to scope to - it is SwiftUI clearing the item
                // it is currently presenting, which by definition is
                // whatever `presentedPrompt` returned a moment ago. Stays
                // unscoped.
                set: { if $0 == nil { workspace.dismissTeardownPrompt() } }
            )
        ) { prompt in
            // Scoped: this closure's own `prompt` is a value captured at
            // presentation, so a late write-back of `nil` through the
            // binding's `set` (SwiftUI completing THIS dismissal after
            // AM-1's action bodies already dismissed and a callback has
            // since presented a NEW prompt) names the prompt that started
            // this action, never whatever is current by the time it runs.
            WorktreeTeardownSheetContent(prompt: prompt, onCloseOnly: onCloseOnly, onCloseAndRemove: onCloseAndRemove, onDismiss: { workspace.dismissTeardownPrompt(ifCurrentIs: prompt.id) })
        }
    }
}

/// The sheet's content: title, message, status row (spinner after
/// `spinnerGrace`), Cancel (`.cancelAction`), the non-destructive default
/// (`.defaultAction`, `.borderedProminent` ONLY while enabled -
/// `.bordered` when disabled, since a disabled prominent button is invisible
/// in an inactive window), and the destructive button (`role:
/// .destructive`). Both action buttons carry `.disabled(!actions.isEnabled)`
/// AND route through `runDestructiveAction`/`runNonDestructiveAction` (SP-3:
/// affordance and enforcement read the SAME `Actions` value, so they cannot
/// disagree even though only the enforcement half is testable).
///
/// `graceElapsed` is timer-driven HERE (`.task(id: prompt.id)`, keyed on the
/// prompt's stable id so it survives a `.pending` -> `.resolved` update in
/// place rather than restarting) - `statusRow(for:graceElapsed:)` itself
/// takes it as a plain parameter so every case is reachable from
/// `KlassTermTests` without waiting (plan section 9).
struct WorktreeTeardownSheetContent: View {
    let prompt: PaneWorkspace.WorktreeTeardownPrompt
    let onCloseOnly: (PaneID) -> Void
    let onCloseAndRemove: (PaneWorkspace.WorktreeTeardownPrompt, WorktreeTeardownCoordinator.TeardownAuthorization) -> Void
    let onDismiss: () -> Void

    @State private var graceElapsed = false

    private var actions: WorktreeTeardownConfirmation.Actions {
        WorktreeTeardownConfirmation.actions(for: prompt, now: Date())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(WorktreeTeardownConfirmation.title(for: prompt))
                .font(.headline)
            Text(WorktreeTeardownConfirmation.message(for: prompt))
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            statusRowView

            // AM-6 / SP-13: built by ITERATING `buttonOrder`, never
            // hardcoded source order, so the order is the testable
            // constant rather than merely a comment describing the layout
            // below it.
            HStack {
                Spacer()
                ForEach(WorktreeTeardownConfirmation.buttonOrder, id: \.self) { slot in
                    buttonView(for: slot)
                }
            }
        }
        .padding()
        .frame(minWidth: 420)
        .task(id: prompt.id) {
            graceElapsed = false
            try? await Task.sleep(nanoseconds: UInt64(WorktreeTeardownConfirmation.spinnerGrace * 1_000_000_000))
            guard !Task.isCancelled else { return }
            graceElapsed = true
        }
    }

    /// The one place each `ButtonSlot` becomes an actual `Button` -
    /// `buttonOrder` decides ONLY the ordering, never the content, which
    /// stays exactly what it was before AM-6.
    @ViewBuilder
    private func buttonView(for slot: WorktreeTeardownConfirmation.ButtonSlot) -> some View {
        switch slot {
        case .cancel:
            Button("Cancel") {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)
        case .destructive:
            Button(WorktreeTeardownConfirmation.destructiveLabel(for: prompt), role: .destructive) {
                _ = WorktreeTeardownConfirmation.runDestructiveAction(for: prompt, now: Date(), onDismiss: onDismiss, onCloseAndRemove: onCloseAndRemove)
            }
            .disabled(!actions.isEnabled)
        case .nonDestructiveDefault:
            // Row T1/T8: the default button's PROMINENCE follows
            // enablement, not just its `.disabled` state - a
            // `.borderedProminent` button disabled in an inactive window
            // renders invisible.
            //
            // **Both branches force the active control state**, which is
            // the OTHER half of `macos-ui-gotchas.md`'s fix and the half
            // that was missing when this shipped. macOS strips the
            // accent-color fill from a prominent button in an inactive
            // window, and the default white label goes with it, so the
            // ENABLED default button vanished entirely when the user
            // switched apps - a worse failure than the disabled case the
            // prominence switch above was written for, and the one
            // observed by hand on 2026-09-11. The doc's own wording is
            // "applies to enabled and disabled buttons"; only the
            // disabled half had been applied.
            //
            // No `#if os(macOS)` guard: `SUPPORTED_PLATFORMS = macosx`
            // and this app has no multiplatform ambition, so the guard in
            // the doc's snippet would be dead code here.
            if actions.isEnabled {
                Button(WorktreeTeardownConfirmation.nonDestructiveLabel(for: prompt)) {
                    _ = WorktreeTeardownConfirmation.runNonDestructiveAction(for: prompt, now: Date(), onDismiss: onDismiss, onCloseOnly: onCloseOnly)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .environment(\.controlActiveState, .active)
            } else {
                Button(WorktreeTeardownConfirmation.nonDestructiveLabel(for: prompt)) {
                    _ = WorktreeTeardownConfirmation.runNonDestructiveAction(for: prompt, now: Date(), onDismiss: onDismiss, onCloseOnly: onCloseOnly)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.bordered)
                .environment(\.controlActiveState, .active)
                .disabled(true)
            }
        }
    }

    /// Row T19/T20: the SAME reserved height in every `StatusRow` case, so
    /// the sheet never resizes between `.pending`'s grace, the spinner
    /// appearing, and resolution. **The `.checking` text is forced to ONE
    /// line with tail truncation** (`.lineLimit(1)`, `.truncationMode(.tail)`)
    /// rather than left to wrap: an `HStack` gives `Text` no width
    /// constraint of its own, so the full sentence beside a spinner in a
    /// 420pt-wide sheet wraps onto a second line that the fixed
    /// `.frame(height: 20)` then clips - truncating keeps the row exactly
    /// as tall as the other two cases (the whole point of reserving the
    /// height) instead of letting it grow or clip.
    @ViewBuilder
    private var statusRowView: some View {
        switch WorktreeTeardownConfirmation.statusRow(for: prompt, graceElapsed: graceElapsed) {
        case .reservedSpace, .resolved:
            Color.clear.frame(height: 20)
        case .checking(let text):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Checking this worktree")
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(height: 20, alignment: .leading)
        }
    }
}

extension View {
    func worktreeTeardownConfirmation(
        workspace: PaneWorkspace,
        host: TeardownPromptHost,
        windowID: WindowID,
        onCloseOnly: @escaping (PaneID) -> Void,
        onCloseAndRemove: @escaping (PaneWorkspace.WorktreeTeardownPrompt, WorktreeTeardownCoordinator.TeardownAuthorization) -> Void
    ) -> some View {
        modifier(WorktreeTeardownConfirmation(workspace: workspace, host: host, windowID: windowID, onCloseOnly: onCloseOnly, onCloseAndRemove: onCloseAndRemove))
    }
}
