import SwiftUI

/// One workstream's sidebar section header (Pane Actions slice 6): name +
/// disambiguation suffix with the ellipsis menu on its first line, and
/// beneath it (Sidebar Polish, 2026-10-14) the pane count, a `Resume
/// Workstream` button (shown
/// only when the workstream holds at least one dormant-or-resume-failed
/// pane), and a `Menu` rendered from `WorkstreamMenuAction.groups(hasDormantPane:)`
/// (Workstream Close and Project Manager, slice B), repeated as the header's
/// context menu.
///
/// **Rail Header and Usage Text Polish:** there is no native leading
/// disclosure for a sidebar `Section`, so the collapse chevron is this
/// view's own leading `Button`, driven entirely by `isExpanded` and
/// `onToggleExpanded` - the header holds no expansion state of its own
/// (SP-1). It sits outside the rename `Group`, so it is the ONE control
/// present and working in both rename states (SP-2) - the pane count, the
/// needs-you count, Resume Workstream and the ellipsis `Menu` all live
/// inside the `Group`'s `else` branch and are absent while renaming.
/// That branch is two lines: the name and the ellipsis `Menu`, then the
/// counts, Resume Workstream and the message log.
struct WorkstreamHeaderRowView: View {
    let workstream: WorkstreamRecord
    /// The name plus its display-only ` #2` suffix, from `RailSectionModel`.
    let title: String
    /// Rail Header and Usage Text Polish (SP-1): the model's own
    /// `section.isExpanded`, read-only here - never mirrored into local
    /// `@State`, so the chevron and the rows it gates can never disagree.
    let isExpanded: Bool
    let paneCount: Int
    let terminalPaneCount: Int
    /// F5 (P2 review, plan §D3): how many of this workstream's panes are
    /// currently `.running` - used only to compute `resumedSummaryText`
    /// below.
    let runningCount: Int
    /// P3: how many of this workstream's panes are currently `.needsYou` -
    /// the only signal left once the workstream is COLLAPSED (every
    /// per-row `PaneRowView` badge is hidden then), so this header-level
    /// count is what makes a collapsed workstream's attention visible at
    /// all.
    let needsYouCount: Int
    /// P4 matrix row 35: how many of this workstream's panes own a
    /// worktree - named in the delete confirmation so the user knows those
    /// worktrees are left behind (never torn down by deleting a
    /// workstream, D6) and remain reachable from Manage Worktrees.
    let worktreeCount: Int
    /// MCP Server Definitions (row R8): definitions scoped to this
    /// workstream, named in its delete confirmation.
    let mcpServerCount: Int
    let hasDormantPane: Bool
    let projectChoices: [WorkstreamProjectChoice]
    let defaultProjectID: UUID?
    /// Rail Header and Usage Text Polish (SP-1): the chevron's only effect -
    /// wired by `WorkstreamRailView` to `workspace.toggleCollapse(id:
    /// section.id)` for THIS section, never a command-target lookup.
    let onToggleExpanded: () -> Void
    let onRename: (String) -> Void
    let onSetDefaultProject: (UUID?) -> Void
    let onNewPaneInDefaultProject: (CLIKind) -> Void
    let onNewPaneInWorkstream: () -> Void
    /// Slice B (row B1): wired by `WorkstreamRailView` to its own window's
    /// new-worktree sheet, targeting this workstream.
    let onNewWorktreePaneInWorkstream: () -> Void
    /// Amendment 1, section 11.5: wired by `WorkstreamRailView` to
    /// `requestMoveToNewWindow(section.id, fromWindow: windowID)`. The header
    /// opens a window through `PaneCommands.openConsoleWindow` only on `true`.
    let onMoveToNewWindow: () -> Bool
    /// Workstream Close slice C (Amendment 1 section 6): wired by
    /// `WorkstreamRailView` to `closeWorkstream(section.id, inWindow:
    /// windowID, stoppingActivePanes:hermesDisconnectWarned:)`. Called with
    /// `(false, false)` from the menu item, and with `true` only from the
    /// confirmation dialog, whose second argument says whether the dialog
    /// showed the Hermes sentence (Amendment 2, D8).
    let onCloseWorkstream: (_ stoppingActivePanes: Bool, _ hermesDisconnectWarned: Bool) -> WorkstreamCloseOutcome
    /// Hermes Agent Support (SP-H10): whether stopping this workstream's
    /// running panes would disconnect a running Hermes pane. Asked at the
    /// Close click, beside the active pane names.
    var onWorkstreamCloseStopsHermesPane: () -> Bool = { false }
    /// Wired to `deleteWorkstream(id:hermesDisconnectWarned:)`; the
    /// argument says whether the dialog showed the Hermes sentence
    /// (Amendment 2, D8).
    let onDeleteWorkstream: (_ hermesDisconnectWarned: Bool) -> WorkstreamDeleteOutcome
    let onResumeWorkstream: () -> Void
    /// Inter-Session Messaging, Slice C: this workstream's message log,
    /// snapshotted by `WorkstreamRailView` at render time. Defaulted so
    /// every existing construction site keeps compiling unchanged.
    var messageLog: [PeerMessageLogRow] = []
    var onReleasePeerMessages: (PaneID) -> PeerReleaseOutcome = { _ in .nothingWaiting }
    var onDismissPeerMessage: (PeerMessageID) -> Void = { _ in }
    /// Amendment 2 (F14): the log popover's own two additions.
    var onSelectPeerMessageRecipient: (PaneID) -> Void = { _ in }
    var peerMessageLogFooter: String? = nil
    let reorderGrip: WorkstreamRailGrip

    @Environment(\.openWindow) private var openWindow

    @State private var isRenaming = false
    @State private var renameText = ""
    @State private var isConfirmingDelete = false
    @State private var isShowingMessageLog = false
    /// Amendment 1 section 4.1: set by the Close item whenever
    /// `onCloseWorkstream(false)` answers `.needsConfirmation`, so the
    /// dialog names exactly the panes that were live at THAT click - never
    /// recomputed for the dialog's own display, only for the confirm.
    @State private var isConfirmingClose = false
    @State private var pendingCloseActivePaneNames: [String] = []
    /// Recorded at the same click as `pendingCloseActivePaneNames`.
    @State private var pendingCloseIncludesHermesPane = false
    /// Recorded when Delete is chosen (or when the confirm is re-asked), so
    /// the delete dialog's message and its confirm agree on whether the
    /// Hermes sentence was shown.
    @State private var pendingDeleteIncludesHermesPane = false

    var body: some View {
        // Sidebar Polish (2026-10-14): `.top`, so the chevron sits level
        // with the name's line rather than centred across the header's two
        // lines (the name, then the counts and Resume beneath it).
        HStack(alignment: .top, spacing: 6) {
            // Rail Header and Usage Text Polish (SP-1, SP-2): the leading
            // chevron, outside the rename Group so it exists (and toggles)
            // in both rename states. Only this button toggles - clicking the
            // name does nothing (user decision). The glyph itself stays
            // small (`.caption`), but the tappable area is a 16 x 22 box,
            // the height of the `.title3` name line it sits beside, so a
            // click just above or below the glyph still reaches it.
            Button(action: onToggleExpanded) {
                Image(systemName: Self.disclosureSymbolName(isExpanded: isExpanded))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Self.disclosureHelp(isExpanded: isExpanded))
            .accessibilityLabel(Self.disclosureAccessibilityLabel(title: title))
            .accessibilityValue(Self.disclosureAccessibilityValue(isExpanded: isExpanded))

            // Amendment 4 finding 2: the close dialog's carrier must exist in
            // BOTH rename states - `Text(title)` alone exists only in the
            // `else` branch, so choosing Close during a rename used to set
            // `isConfirmingClose = true` with nothing on screen to present
            // it. This `Group` wraps the whole `if isRenaming { ... } else {
            // ... }` so the dialog is always attached to something visible,
            // and it is not the `HStack` below (the delete dialog's own
            // carrier - U-4: whether two `.confirmationDialog`s on one view
            // both present on macOS 14 is unverified; separate carriers make
            // the question moot). Choosing Close does not end the rename:
            // discarding a typed name unasked would be a second, silent
            // loss.
            Group {
                if isRenaming {
                    renameField
                } else {
                    // Sidebar Polish (2026-10-14): two lines, so the name
                    // gets the row's whole width beside only the ellipsis
                    // menu. Everything that used to share its line (the
                    // pane count or resumed summary, the needs-you count,
                    // Resume Workstream, the message log) moved to the
                    // second line beneath it - user request: "move the
                    // resume items below the name of the workstream".
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(title)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(title)

                            Spacer(minLength: 4)

                            Menu {
                                actionItems
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .menuStyle(.borderlessButton)
                            .frame(width: 20)
                            .accessibilityLabel("Workstream actions")

                            reorderGrip
                                .frame(width: 18, height: 22)
                        }

                        HStack(spacing: 6) {
                            // F5 (P2 review, plan §D3): "the workstream header shows `3
                            // of 4 resumed` after a Resume Workstream that hit one dead
                            // id." Per-pane badges already cover an individual failure,
                            // but a COLLAPSED workstream hides every one of them - this
                            // header-level aggregate is the only signal left in that
                            // case, which is exactly why it lives here rather than only
                            // in `PaneRowView`.
                            if let summary = Self.resumedSummaryText(runningCount: runningCount, totalCount: terminalPaneCount) {
                                Text(summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text("(\(paneCount))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            // P3: the collapsed-workstream aggregate named in this
                            // property's own doc comment above.
                            if needsYouCount > 0 {
                                Text("Needs you: \(needsYouCount)")
                                    .font(.caption.bold())
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if hasDormantPane {
                                Button("Resume Workstream", action: onResumeWorkstream)
                                    .font(.caption)
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                            }

                            // Inter-Session Messaging, Slice C: the message log
                            // button, after Resume - not one of
                            // `WorkstreamMenuAction`'s pinned groups.
                            if !messageLog.isEmpty {
                                Button {
                                    isShowingMessageLog = true
                                } label: {
                                    HStack(spacing: 2) {
                                        Image(systemName: "envelope")
                                        Text("\(messageLog.count)")
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .accessibilityLabel("Peer messages")
                                .popover(isPresented: $isShowingMessageLog) {
                                    MessageLogPopover(rows: messageLog, onRelease: onReleasePeerMessages, onDismiss: onDismissPeerMessage, onSelectRecipient: onSelectPeerMessageRecipient, footer: peerMessageLogFooter)
                                }
                            }
                        }
                    }
                }
            }
            // Amendment 4 finding 2: present in both rename states (the
            // Group above), so choosing Close mid-rename always has
            // somewhere to appear - see the Group's own comment.
            .confirmationDialog(
                "Close “\(workstream.name)”?",
                isPresented: $isConfirmingClose,
                titleVisibility: .visible
            ) {
                Button(Self.closeConfirmationButtonTitle(count: pendingCloseActivePaneNames.count), role: .destructive) {
                    // A confirm can be answered `.needsConfirmation` once
                    // more (a Hermes pane started after the dialog was
                    // built); it is re-presented on the next main-actor
                    // turn, since SwiftUI resets `isPresented` after this
                    // action returns.
                    presentCloseOutcome(onCloseWorkstream(true, pendingCloseIncludesHermesPane), deferPresentation: true)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Self.closeConfirmationMessage(activePaneNames: pendingCloseActivePaneNames, includesHermesPane: pendingCloseIncludesHermesPane))
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        // Pane Actions slice 6: the same actions as the trailing menu, on a
        // right-click of the section header too. Rail Header and Usage Text
        // Polish: the section is no longer collapsible, so U-11 (a click on
        // a control toggling the disclosure instead of reaching the
        // control) is [inference] moot now that the chevron is the only
        // thing that toggles - not re-verified at runtime.
        .contextMenu {
            actionItems
        }
        // Matrix row 2: confirmation NAMING THE PANE COUNT is mandatory -
        // enforced HERE, in the view, before `onDeleteWorkstream` (wired to
        // `PaneWorkspace.deleteWorkstream(id:)`) is ever called.
        .confirmationDialog(
            "Delete “\(workstream.name)”?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Workstream and \(paneCount) Pane\(paneCount == 1 ? "" : "s")", role: .destructive) {
                // `.needsHermesConfirmation`: a running Hermes pane appeared
                // after the dialog was built and nothing was deleted; ask
                // again with the Hermes sentence, on the next main-actor
                // turn (see the Close dialog's confirm).
                if onDeleteWorkstream(pendingDeleteIncludesHermesPane) == .needsHermesConfirmation {
                    pendingDeleteIncludesHermesPane = true
                    Task { @MainActor in isConfirmingDelete = true }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.deleteConfirmationMessage(paneCount: paneCount, worktreeCount: worktreeCount, mcpServerCount: mcpServerCount, includesHermesPane: pendingDeleteIncludesHermesPane))
        }
    }

    /// Workstream Close and Project Manager, slice B (plan section 4.2,
    /// Amendment 1 section 11.3): rendered entirely from
    /// `WorkstreamMenuAction.groups(hasDormantPane:)`, so the ellipsis menu
    /// and the right-click menu (both of which use this same computed
    /// property) can never drift from each other or from the model. Never
    /// `.disabled` (Move to New Window is always enabled, the approved
    /// decision); `.close` is not emitted by `groups` until slice C, so its
    /// switch arm below renders nothing.
    @ViewBuilder
    private var actionItems: some View {
        let groups = WorkstreamMenuAction.groups(hasDormantPane: hasDormantPane, hasDefaultProject: defaultProjectID != nil)
        ForEach(Array(groups.enumerated()), id: \.offset) { groupIndex, group in
            ForEach(Array(group.enumerated()), id: \.offset) { _, action in
                actionButton(for: action)
            }
            if groupIndex < groups.count - 1 {
                Divider()
            }
        }
    }

    @ViewBuilder
    private func actionButton(for action: WorkstreamMenuAction) -> some View {
        switch action {
        case .rename:
            Button(action.title) {
                renameText = workstream.name
                isRenaming = true
            }
        case .defaultProject:
            Picker("Default Project", selection: Binding(
                get: { defaultProjectID },
                set: { onSetDefaultProject($0) }
            )) {
                Text("None").tag(nil as UUID?)
                ForEach(projectChoices) { choice in
                    Text(choice.title).tag(Optional(choice.id))
                }
            }
        case .newPane:
            Button(action.title, action: onNewPaneInWorkstream)
        case .newWorktreePane:
            Button(action.title) { onNewWorktreePaneInWorkstream() }
        case .resume:
            Button(action.title, action: onResumeWorkstream)
        case .newClaudePane:
            Button(action.title) { onNewPaneInDefaultProject(.claude) }
        case .newCodexPane:
            Button(action.title) { onNewPaneInDefaultProject(.codex) }
        case .newTerminalPane:
            Button(action.title) { onNewPaneInDefaultProject(.shell) }
        case .moveToNewWindow:
            Button(action.title) {
                if onMoveToNewWindow() {
                    PaneCommands.openConsoleWindow(openWindow)
                }
            }
        case .close:
            Button(action.title) {
                presentCloseOutcome(onCloseWorkstream(false, false), deferPresentation: false)
            }
        case .delete:
            Button(action.title, role: .destructive) {
                pendingDeleteIncludesHermesPane = onWorkstreamCloseStopsHermesPane()
                isConfirmingDelete = true
            }
        }
    }

    /// Handles a Close outcome from either the menu item or the dialog's
    /// confirm: a confirmation request records the names and the Hermes
    /// flag as they are NOW, then presents the dialog.
    private func presentCloseOutcome(_ outcome: WorkstreamCloseOutcome, deferPresentation: Bool) {
        switch outcome {
        case .closed:
            break
        case .needsConfirmation(let activePaneNames):
            pendingCloseActivePaneNames = activePaneNames
            pendingCloseIncludesHermesPane = onWorkstreamCloseStopsHermesPane()
            if deferPresentation {
                Task { @MainActor in isConfirmingClose = true }
            } else {
                isConfirmingClose = true
            }
        case .refusedNotHostedHere:
            break
        }
    }

    private var renameField: some View {
        HStack {
            Text("Name:")
            TextField("", text: $renameText)
                .accessibilityLabel("Workstream name")
                .onSubmit { commitRename() }
            Button("Save") { commitRename() }
            Button("Cancel") { isRenaming = false }
        }
    }

    /// P4 matrix row 35: a second sentence naming how many worktrees are
    /// left behind and where to find them, only when there are any -
    /// leaves the message unchanged for every ordinary (no-worktree)
    /// workstream.
    ///
    /// Hermes Agent Support Amendment 2 (D10, step 11): when the delete
    /// closes a running Hermes pane the worktree sentence drops
    /// "unmodified" (a Hermes turn may still change the files) and a final
    /// sentence says the turn keeps running in Hermes.
    static func deleteConfirmationMessage(paneCount: Int, worktreeCount: Int, mcpServerCount: Int, includesHermesPane: Bool = false) -> String {
        var message = "This closes \(paneCount) pane\(paneCount == 1 ? "" : "s") in this workstream. This cannot be undone."
        if worktreeCount > 0 {
            let plural = worktreeCount == 1 ? "" : "s"
            let left = includesHermesPane ? "left behind" : "left behind, unmodified,"
            message += " \(worktreeCount) worktree\(plural) will be \(left) and remain reachable from Manage Worktrees."
        }
        if mcpServerCount > 0 {
            let plural = mcpServerCount == 1 ? "" : "s"
            message += " \(mcpServerCount) MCP server\(plural) scoped to this workstream will be deleted."
        }
        if includesHermesPane {
            message += " A Hermes Agent pane is only disconnected; a turn it started keeps running in Hermes."
        }
        return message
    }

    private func commitRename() {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isRenaming = false
            return
        }
        onRename(trimmed)
        isRenaming = false
    }

    /// The fixed sentence every close confirmation ends with (Amendment 1
    /// section 4.1's pinned table).
    private static let closeConfirmationFixedSentence = "Nothing is deleted. Reopen the workstream and choose Resume to continue; a pane with a saved conversation resumes it, and a terminal pane starts a new shell."

    /// Workstream Close slice C (Amendment 1 section 4.1): the close
    /// confirmation's message, pinned literals. Names verbatim - never
    /// trimmed, never escaped - three or fewer listed in full, otherwise the
    /// first two and "and K more".
    ///
    /// Hermes Agent Support Amendment 1, step 9 (row T3): when
    /// `includesHermesPane` is `true`, one space and a fixed sentence
    /// saying a running Hermes turn keeps running follow; with `false`
    /// (the default) the message is unchanged.
    static func closeConfirmationMessage(activePaneNames: [String], includesHermesPane: Bool = false) -> String {
        let count = activePaneNames.count
        let plural = count == 1 ? "pane" : "panes"
        let quoted = activePaneNames.map { "“\($0)”" }
        let list: String
        if count <= 3 {
            list = Self.joinedWithAnd(quoted)
        } else {
            let more = count - 2
            list = "\(quoted[0]), \(quoted[1]) and \(more) more"
        }
        let message = "This stops \(count) running \(plural): \(list). " + Self.closeConfirmationFixedSentence
        return includesHermesPane
            ? message + " A Hermes Agent pane is only disconnected; a turn it started keeps running in Hermes."
            : message
    }

    /// "a" / "a and b" / "a, b and c" - never an Oxford comma before "and".
    private static func joinedWithAnd(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) and \(items[1])"
        default: return "\(items.dropLast().joined(separator: ", ")) and \(items[items.count - 1])"
        }
    }

    /// Workstream Close slice C (Amendment 1 section 4.1): "Stop 1 Pane and
    /// Close" / "Stop N Panes and Close".
    static func closeConfirmationButtonTitle(count: Int) -> String {
        "Stop \(count) \(count == 1 ? "Pane" : "Panes") and Close"
    }

    /// Rail Header and Usage Text Polish: the leading chevron's symbol,
    /// accessibility label and value, and help text.
    static func disclosureSymbolName(isExpanded: Bool) -> String {
        isExpanded ? "chevron.down" : "chevron.right"
    }

    /// Names the workstream, not the control, so VoiceOver can tell two
    /// headers' chevrons apart (a bare "Panes" label would not).
    static func disclosureAccessibilityLabel(title: String) -> String {
        "Panes in \(title)"
    }

    static func disclosureAccessibilityValue(isExpanded: Bool) -> String {
        isExpanded ? "Expanded" : "Collapsed"
    }

    static func disclosureHelp(isExpanded: Bool) -> String {
        isExpanded ? "Collapse Workstream" : "Expand Workstream"
    }

    /// F5 (P2 review, plan §D3): `nil` (render the ordinary "(N)" pane
    /// count instead) unless at least one pane has resumed AND at least one
    /// has not - that is what distinguishes "a resume was attempted and
    /// partly failed" (the case this exists for) from "nothing has been
    /// resumed yet" (every pane still `.dormant`, `runningCount == 0`, where
    /// showing "0 of 4 resumed" before the user has even tried would just be
    /// noise) or "fully resumed" (`runningCount == totalCount`, where the
    /// ordinary pane count already says everything this would).
    /// `totalCount <= 0` is guarded so a workstream with zero panes can
    /// never divide-by-zero its way into a summary.
    static func resumedSummaryText(runningCount: Int, totalCount: Int) -> String? {
        guard totalCount > 0, runningCount > 0, runningCount < totalCount else { return nil }
        return "\(runningCount) of \(totalCount) resumed"
    }
}
