import AppKit
import SwiftUI
import os

/// "Manage Worktrees…" - one row per `WorktreeRecord`, the single recovery
/// surface named by P4 plan step 30 for rows 8, 9, 10, 14, 19, 21, 23, 24,
/// 30, 33, 35, 36: a worktree whose creation failed, whose teardown is
/// interrupted or refused, whose owning pane is gone, or whose bookkeeping
/// otherwise disagrees with reality.
struct WorktreesSheet: View {
    let workspace: PaneWorkspace

    /// P5.3 Amendment 2 (A2-1 point 8): the window this sheet was presented
    /// in - threaded into every teardown-prompt call this sheet makes, so
    /// a resulting prompt is owned by (and presentable only by) this
    /// window.
    let windowID: WindowID

    @Environment(\.dismiss) private var dismiss

    @State private var confirmingForgetRecordID: WorktreeID?
    @State private var busyRowIDs: Set<WorktreeID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Worktrees")
                .font(.headline)
                .padding()

            // UX-defect fix (P4a manual verification): a refusal reaching
            // `PaneWorkspace.lastTeardownFailure` shows in the WINDOW,
            // behind this sheet - it registers for a pane-close-driven
            // teardown (the pane visibly closes and the window is where
            // the user is already looking) but not for a removal started
            // from THIS sheet, where nothing here changes and it reads as
            // success. `noticeBanner` is a second, sheet-scoped surface for
            // the identical event, pinned where the user cannot miss it
            // without scrolling or dismissing the sheet.
            if let notice = workspace.worktreeSheetNotice {
                noticeBanner(notice)
            }

            // F4: read-only is a fact about the WHOLE database, not one
            // row - stated once here rather than only implied by every
            // row's destructive button silently disappearing.
            if workspace.worktrees.isReadOnly {
                Text("Flightdeck's database is read-only. Worktrees cannot be created, removed, or forgotten until this is resolved.")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
                    .padding(.bottom, 4)
            }

            if workspace.worktrees.records.isEmpty {
                Text("No worktrees yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // `ScrollViewReader` is what lets `noticeBanner` scroll the
                // named row into view (`.onChange` below) rather than only
                // naming it in text the user still has to hunt for.
                ScrollViewReader { proxy in
                    List {
                        ForEach(workspace.worktrees.records) { record in
                            row(for: record)
                        }
                    }
                    .listStyle(.inset)
                    .onChange(of: workspace.worktreeSheetNotice) { _, newValue in
                        guard let newValue else { return }
                        withAnimation {
                            proxy.scrollTo(newValue.worktreeID, anchor: .center)
                        }
                    }
                }
            }

            Divider()
            HStack {
                Spacer()
                // `dismiss()` here and Esc/click-outside both terminate in
                // `ConsoleRootView`'s `.sheet(onDismiss:)`, which is what
                // actually retires `worktreeSheetNotice` - the one path
                // every dismissal goes through, regardless of how it
                // started.
                Button("Close") { dismiss() }
            }
            .padding()
        }
        .frame(minWidth: 560, minHeight: 380)
        // P4a amendment section B: the SAME `WorktreeTeardownConfirmation`
        // pane-close uses, reading the ONE `PaneWorkspace.teardownPrompt`
        // (SP-6) and presenting it OVER this sheet (row T22) whenever
        // `host(for:isWorktreesSheetPresented:)` assigns it here.
        .worktreeTeardownConfirmation(
            workspace: workspace,
            host: .worktreesSheet,
            windowID: windowID,
            onCloseOnly: { _ in
                // Never reached: every prompt this sheet presents has
                // `paneID == nil` (`prepareWorktreeTeardownPrompt(forWorktree:)`).
            },
            onCloseAndRemove: { prompt, authorization in
                // AM-2: the ONE decision function - see `ConsoleRootView`'s
                // identical closure for why this is never an expression
                // duplicated between the two hosts. `.closePaneWithTeardown`
                // is never reached here (every prompt this sheet presents
                // has `paneID == nil`), but the switch states that
                // impossibility rather than assuming it - a bare `break`
                // said nothing at runtime, and by the time this callback
                // runs `onDismiss` has already fired, so a silently
                // unreachable path taken anyway would close the sheet
                // having done nothing. Structurally unreachable via
                // `host(for:)`, so this is hygiene, not a live bug.
                switch workspace.teardownConfirmationDecision(for: prompt, authorization: authorization) {
                case .closePaneWithTeardown:
                    Log.worktree.error("WorktreesSheet: onCloseAndRemove received .closePaneWithTeardown, which every prompt this sheet presents (paneID == nil) should make impossible")
                case .performTeardownDirectly(let worktreeID, let isReconfirmation):
                    busyRowIDs.insert(worktreeID)
                    Task {
                        _ = await workspace.performTeardown(worktreeID: worktreeID, authorization: authorization, isReconfirmation: isReconfirmation, inWindow: windowID)
                        busyRowIDs.remove(worktreeID)
                    }
                }
            }
        )
    }

    /// Pinned above the row list whenever `workspace.worktreeSheetNotice`
    /// is set - see that property's own doc comment for why this exists
    /// alongside the window banner rather than instead of it. Dismissible
    /// on its own (an explicit "Dismiss" button) and never blocks the rest
    /// of the sheet: every other row's buttons stay live underneath it.
    /// Not `@ViewBuilder` - a plain function computing what to render, so
    /// the `switch` below is ordinary Swift assignment rather than
    /// something the `ViewBuilder` DSL has to interpret as View-producing
    /// (a `switch` whose cases only assign to locals does not typecheck
    /// inside a `@ViewBuilder` body).
    private func noticeBannerContent(_ notice: PaneWorkspace.WorktreeSheetNotice) -> (isRefusal: Bool, headline: String, detail: String?) {
        switch notice.kind {
        case .refused(let message):
            // The single source of `message` stays
            // `TeardownRefusal.persistedMessage` - not re-worded here.
            return (true, "\"\(notice.worktreeBranch)\" was not removed.", message)
        case .removed:
            return (false, "\"\(notice.worktreeBranch)\" removed.", nil)
        }
    }

    @ViewBuilder
    private func noticeBanner(_ notice: PaneWorkspace.WorktreeSheetNotice) -> some View {
        let (isRefusal, headline, detail) = noticeBannerContent(notice)

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isRefusal ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isRefusal ? .red : .green)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.callout.bold())
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            Button {
                workspace.dismissWorktreeSheetNotice()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(8)
        .background((isRefusal ? Color.red : Color.green).opacity(0.15))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func row(for record: WorktreeRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(record.branch)
                    .font(.body.bold())
                Text(stateLabel(record.state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(record.worktreePath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text(paneLabel(record))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let diskCleanupLine = Self.diskCleanupLine(for: record) {
                Text(diskCleanupLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let teardownError = record.teardownError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(teardownError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    // A.3: "last attempt <relative date>" beside the error.
                    if let lastAttemptAt = record.lastAttemptAt {
                        Text("(last attempt \(lastAttemptAt, format: .relative(presentation: .named)))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                // P4a amendment section B: the affordance replaces the
                // single "Retry Teardown" button that used to span two row
                // states meaning different things.
                //
                // F4: gated ALSO on `workspace.worktrees.isReadOnly`, never
                // only on `teardownAffordance` - `runPrechecks` refuses
                // both `.resume` and `.authorizedRemoval` unconditionally
                // when the database is read-only (D.5's "offering an
                // affordance that will always refuse is a lying
                // affordance," applied here the same as the pane-close
                // path).
                if !workspace.worktrees.isReadOnly {
                    switch record.teardownAffordance {
                    case .resume:
                        Button("Resume Teardown") {
                            retryTeardown(record.id)
                        }
                        .disabled(Self.rowActionsDisabled(presentedPromptWorktreeID: presentedPromptWorktreeID, rowID: record.id, isBusy: busyRowIDs.contains(record.id)))
                    case .authorizedRemoval:
                        Button("Remove Worktree…") {
                            requestTeardown(record.id)
                        }
                        .disabled(Self.rowActionsDisabled(presentedPromptWorktreeID: presentedPromptWorktreeID, rowID: record.id, isBusy: busyRowIDs.contains(record.id)))
                    case .none:
                        EmptyView()
                    }
                }
                // Review finding 7: `checkWorktreesNow()` reconciles EVERY
                // non-removed row, not just this one - on a read-only
                // database an unrelated `.tearingDown` row elsewhere would
                // still be swept, refuse `.readOnlyDatabase`, and banner
                // about a row the user never touched by clicking here.
                // Gated the same way `.resume`/`.authorizedRemoval` are
                // above, not disabled-with-reason: unlike "Forget Record",
                // there is no reasonable "try it anyway" case, since this
                // button's whole effect is a global sweep whose only
                // possible read-only outcome is a misleading side effect.
                if !workspace.worktrees.isReadOnly, record.state == .failedCreate || record.state == .unknown || record.state == .abandoned {
                    Button("Check Now") {
                        checkNow()
                    }
                }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.selectFile(record.worktreePath, inFileViewerRootedAtPath: "")
                }
                Spacer()
                // See `forgetRecordButton(for:)`'s own doc comment for why
                // this is relabelled from "Remove Record" and disabled-
                // with-reason rather than hidden.
                forgetRecordButton(for: record)
            }
            .font(.caption)
        }
        .padding(.vertical, 4)
        // Row-only, never touches disk - the confirmation says so
        // explicitly, per this file's own header comment.
        .confirmationDialog(
            "Forget this worktree record?",
            isPresented: Binding(
                get: { confirmingForgetRecordID == record.id },
                set: { if !$0 { confirmingForgetRecordID = nil } }
            )
        ) {
            Button("Forget Record", role: .destructive) {
                workspace.forgetWorktreeRecord(id: record.id)
                confirmingForgetRecordID = nil
            }
            Button("Cancel", role: .cancel) {
                confirmingForgetRecordID = nil
            }
        } message: {
            Text("This only removes Flightdeck's own record. It does not touch \(record.worktreePath), the branch, or any DerivedData folder.")
        }
    }

    /// Review finding 10: `.help("")` installs an EMPTY tooltip, not no
    /// tooltip at all - there is no `Text?`/optional overload of `.help`
    /// on this SDK, so the modifier is applied conditionally instead of
    /// fed an empty string for the writable case.
    ///
    /// F4: disabled-with-reason rather than hidden, unlike the teardown
    /// affordance buttons above - `forgetWorktreeRecord` is idempotent
    /// bookkeeping a user may reasonably still want to attempt once the
    /// database becomes writable again, and unlike a destructive git
    /// operation there is no confirmation text promising a discard that a
    /// hidden button would silently never make good on.
    @ViewBuilder
    private func forgetRecordButton(for record: WorktreeRecord) -> some View {
        // Relabelled from "Remove Record" (P4a amendment section B): this
        // button, unlike "Remove Worktree…" above, never touches the
        // worktree directory or `git` at all - only Flightdeck's own row.
        // Two buttons in one row, one destroying a worktree (with
        // confirmation) and one deleting a row (also with confirmation)
        // under similar labels was a misleading-copy trap.
        let button = Button("Forget Record", role: .destructive) {
            confirmingForgetRecordID = record.id
        }
        .disabled(workspace.worktrees.isReadOnly)
        if workspace.worktrees.isReadOnly {
            button.help("Flightdeck's database is read-only; this record cannot be forgotten right now.")
        } else {
            button
        }
    }

    /// P5.3 Amendment 2: the worktree THIS window's current teardown
    /// prompt (if any) belongs to. Scoped to this window through
    /// `presentedTeardownPrompt(inWindow:)`, never the global
    /// `teardownPrompt`: a prompt another window is presenting for the
    /// same worktree must not block this row. The per-window filtering
    /// happens HERE, at the one call site, so `rowActionsDisabled` below
    /// stays a plain value comparison with no `WindowID` of its own - a
    /// second place for the owner rule to live is exactly what A3-4
    /// removes elsewhere.
    private var presentedPromptWorktreeID: WorktreeID? {
        workspace.presentedTeardownPrompt(inWindow: windowID)?.worktreeRecord.id
    }

    /// P5.3 Amendment 3, A3-5 point 7 (review finding 8): the row's
    /// actions are disabled while THIS window is already presenting a
    /// teardown prompt for `rowID` - the confirmation is up
    /// (`requestTeardown` already ran, or a resume already started), so a
    /// second click cannot start a second probe for the same worktree
    /// from the same window - or while the row is busy
    /// (`retryTeardown`/`checkNow` in flight). A pure static, extracted
    /// so a test can drive it directly: this was a behaviour addition
    /// with no test in either direction before this amendment.
    static func rowActionsDisabled(presentedPromptWorktreeID: WorktreeID?, rowID: WorktreeID, isBusy: Bool) -> Bool {
        presentedPromptWorktreeID == rowID || isBusy
    }

    private func retryTeardown(_ id: WorktreeID) {
        busyRowIDs.insert(id)
        Task {
            _ = await workspace.retryTeardown(worktreeID: id)
            busyRowIDs.remove(id)
        }
    }

    /// P4a amendment section B: "Remove Worktree…" runs the IDENTICAL
    /// authorized-removal path a pane close does - `paneID == nil` on the
    /// resulting prompt is what tells `WorktreeTeardownConfirmation` this
    /// is sheet-initiated (its default button reads "Leave Worktree in
    /// Place" rather than "Close Pane Only").
    private func requestTeardown(_ id: WorktreeID) {
        Task {
            // Presents `workspace.teardownPrompt` itself, synchronously and
            // `.pending`, owned by THIS window; this sheet's modifier above
            // picks it up.
            _ = await workspace.prepareWorktreeTeardownPrompt(forWorktree: id, inWindow: windowID)
        }
    }

    /// `git worktree list --porcelain` re-resolution for a `.failedCreate`/
    /// `.unknown`/`.abandoned` row - runs the SAME reconciliation the
    /// launch-time sweep does, on demand.
    private func checkNow() {
        Task {
            // F13: routed through `PaneWorkspace.checkWorktreesNow()`
            // rather than building a `WorktreeReconciler` here directly -
            // building it here passed neither `gitPath:` nor
            // `gitService:`, so "Check Now" forked real `git` regardless
            // of what a test injected into `workspace`.
            await workspace.checkWorktreesNow()
        }
    }

    /// P4b-1. `nil` (`derivedDataRemoved == nil`, "P4b's own nullable-record
    /// contract): no disk cleanup step was ever applicable to this row -
    /// renders nothing. `true`: past tense throughout, per the P4a
    /// `teardownError` finding that a live-sounding present-tense claim
    /// goes stale the instant the underlying condition changes - this text
    /// is written once and never re-evaluated, exactly like `teardownError`.
    /// `false`: cleanup did not finish; the row's own `teardownError`
    /// alongside this line already names why.
    ///
    /// **F1 (P4b-1 review): `true` with a ZERO count renders NOTHING, not
    /// "removed 0 DerivedData folders."** The confirmation dialog itself
    /// never says "0 folders" (`WorktreeTeardownConfirmation.derivedDataLine(for:)`
    /// returns `nil` for genuinely zero matches) - this line must say the
    /// same nothing for the same row, for a worktree whose project was
    /// never opened in Xcode. This is safe to read as "genuinely zero,"
    /// never as "the root could not be inspected," because F2's execution-time
    /// fix means an unreadable root at execution is ALWAYS recorded as
    /// `derivedDataRemoved == false` (with `teardownError` naming why),
    /// never as `true` with a zero count.
    ///
    /// `static` and non-`private` (not `self`-dependent) so tests can
    /// exercise it directly, same as `WorktreeTeardownConfirmation
    /// .message(for:)`'s own precedent.
    static func diskCleanupLine(for record: WorktreeRecord) -> String? {
        guard let derivedDataRemoved = record.derivedDataRemoved else { return nil }
        if derivedDataRemoved {
            let count = record.derivedDataMatchCount ?? 0
            guard count > 0 else { return nil }
            let plural = count == 1 ? "" : "s"
            return "removed \(count) DerivedData folder\(plural)"
        }
        return "DerivedData cleanup incomplete"
    }

    private func paneLabel(_ record: WorktreeRecord) -> String {
        guard let paneId = record.paneId else { return "no pane" }
        if let session = workspace.panes.first(where: { $0.id == paneId }) {
            return "pane: \(session.displayName)"
        }
        return "pane: \(paneId.rawValue.uuidString)"
    }

    private func stateLabel(_ state: WorktreeState) -> String {
        switch state {
        case .creating: return "creating"
        case .active: return "active"
        case .failedCreate: return "failed to create"
        case .tearingDown: return "tearing down"
        case .removed: return "removed"
        case .unknown: return "unknown"
        case .abandoned: return "abandoned"
        }
    }
}
