import SwiftUI

/// The sidebar (Pane Actions slice 6): a native macOS source list, one
/// `Section` per workstream this window hosts, with a leading chevron in
/// each header bound to the persisted collapse state; sections are
/// non-collapsible (Rail Header and Usage Text Polish - there is no native
/// leading disclosure for a sidebar `Section`), rendered entirely from
/// `PaneWorkspace.railModel(inWindow:visibleRuntimes:)` - this view holds no ordering,
/// ordinal, selection or badge rules of its own (those are the model's, and
/// its tests pin them). The printed "⌘N" ordinals are the model's, taken
/// from ONE `visiblePaneRuntimes(inWindow:)` lookup over the whole window, so
/// numbering never restarts per section.
///
/// **Never `List(selection:)`** (design note 5.7, row R9's scan): a
/// selection-driven `List` captures the arrow keys the TUI needs and has a
/// documented double-highlight seeding bug. The `List` here has no
/// `selection:`; rows select on a tap gesture with a drawn highlight (not
/// `Button`s, which blocked `.onMove`'s drag - see `PaneRowView`), and a row
/// click still bumps `ConsoleRootView`'s `focusToken` (F6) so first
/// responder returns to the terminal. Whether a click on a sidebar `List`
/// row can still take first responder is manual row MP-R2 (U-9).
///
/// **Still inside `ConsoleRootView`'s `HSplitView`, not a
/// `NavigationSplitView`** - a coordinator decision recorded in the run
/// record: the plan's `NavigationSplitView` swap (and its toolbar sidebar
/// toggle) could not be verified unattended against U-10 (does a sidebar
/// resize still reach `PaneContainerView.setFrameSize`?) and the window
/// overflow gotchas `macos-ui-gotchas.md` records for that container, so it
/// is deferred to a pass with a human running MP-R3.
struct WorkstreamRailView: View {
    let workspace: PaneWorkspace

    /// P5.3: the window this sidebar is in; everything rendered is scoped
    /// to it through `railModel(inWindow:)`.
    let windowID: WindowID

    /// Same F6 shape `PaneRailView.onSelectPane` documented: a same-row
    /// click must still bump `ConsoleRootView`'s `focusToken` even when
    /// the selection does not itself change.
    let onSelectPane: (PaneID) -> Void
    let onNewPaneInWorkstream: (WorkstreamID) -> Void
    /// Slice B (row B1): the header's "New Worktree Pane…"; `ConsoleRootView`
    /// wires it to THIS window's sheet, never the front window's.
    let onNewWorktreePaneInWorkstream: (WorkstreamID) -> Void
    let onNewWorkstream: () -> Void
    /// P4: routes a per-row close through `ConsoleRootView.requestClose(paneID:)`'s
    /// async worktree check, rather than calling `workspace.closePane(id:)`
    /// directly - a worktree-owning pane must show
    /// `WorktreeTeardownConfirmation` first, and only `ConsoleRootView` owns
    /// that sheet's `@State`.
    let onClosePane: (PaneID) -> Void
    /// Opens the editor in this row's originating window.
    let onSetCodexAutoCompaction: (PaneID) -> Void
    let onSetClaudeAutoCompaction: (PaneID) -> Void
    let onSetCodexNetworkAccess: (PaneID) -> Void
    let onEditSessionMCPServers: (PaneID) -> Void
    let onEditPromptSchedule: (PaneID) -> Void
    let onEditWeeklyUsagePrompt: (PaneID) -> Void
    /// Returns focus to the terminal after a pane reorder or a successful
    /// workstream reorder. A drag fires no tap to run `onSelectPane`.
    let onReorderPanes: () -> Void

    @State private var workstreamDrag = WorkstreamRailDragAdapter()

    private func weeklyUsagePromptCLI(for paneID: PaneID) -> CLIKind? {
        guard case .terminal(let session)? = workspace.runtime(id: paneID) else { return nil }
        return session.cli
    }

    var body: some View {
        let runtimes = workspace.visiblePaneRuntimes(inWindow: windowID)
        let model = workspace.railModel(inWindow: windowID, visibleRuntimes: runtimes)
        VStack(spacing: 0) {
            Group {
                if model.sections.isEmpty {
                    emptyState(totalWorkstreamCount: workspace.workstreams.workstreams.count)
                } else {
                    List {
                        ForEach(model.sections) { section in
                            Section {
                                if section.isExpanded {
                                    ForEach(section.rows) { row in
                                        HStack(spacing: 4) {
                                            PaneRowView(
                                                row: row,
                                                onSelect: { onSelectPane(row.id) },
                                                onClose: { onClosePane(row.id) }
                                            )
                                            // Inter-Session Messaging, Slice C:
                                            // the waiting badge, fed by the same
                                            // `railModel` snapshot as every other
                                            // row field - `PaneRowView.swift`
                                            // and `RailRowModel` stay untouched.
                                            PeerWaitingBadge(count: model.waitingMessages[row.id] ?? 0, blockedReason: model.waitingBlockedReasons[row.id])
                                        }
                                        .padding(.bottom, 2)
                                        .overlay(alignment: .bottom) {
                                            if row.id != section.rows.last?.id {
                                                Rectangle()
                                                    .fill(Color.primary.opacity(0.09))
                                                    .frame(height: 1)
                                                    .padding(.horizontal, 32)
                                                    .allowsHitTesting(false)
                                                    .accessibilityHidden(true)
                                            }
                                        }
                                        .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                                        .contextMenu {
                                            PaneActionMenuItems(workspace: workspace, paneID: row.id, windowID: windowID)
                                            CodexAutoCompactionMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetCodexAutoCompaction)
                                            ClaudeAutoCompactionMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetClaudeAutoCompaction)
                                            CodexNetworkAccessMenuItem(workspace: workspace, paneID: row.id, onOpen: onSetCodexNetworkAccess)
                                            SessionMCPServersMenuItem(workspace: workspace, paneID: row.id,
                                                                      windowID: windowID, onOpen: onEditSessionMCPServers)
                                            PromptScheduleMenuItem(workspace: workspace, paneID: row.id, onOpen: onEditPromptSchedule)
                                            WeeklyUsagePromptMenuItem(paneID: row.id, cli: weeklyUsagePromptCLI(for: row.id),
                                                status: workspace.weeklyUsagePromptEditorStatus(paneID: row.id), onOpen: onEditWeeklyUsagePrompt)
                                            PeerAutoDeliverMenuItems(workspace: workspace, paneID: row.id)
                                            PaneIDMenuItem(workspace: workspace, paneID: row.id)
                                        }
                                    }
                                    // Sidebar Polish (2026-10-14): drag a row
                                    // up or down to reorder. On THIS
                                    // section's `ForEach`, so a drag stays
                                    // within its own workstream; moving to
                                    // another workstream remains the Pane
                                    // menu's job.
                                    .onMove { source, destination in
                                        workspace.movePanes(inWorkstream: section.id, fromOffsets: source, toOffset: destination)
                                        // Return focus to the terminal; see
                                        // `onReorderPanes`.
                                        onReorderPanes()
                                    }
                                }
                            } header: {
                                header(for: section, projectChoices: model.projectChoices)
                            }
                            // Rail Header and Usage Text Polish, review
                            // finding C: no `.animation(value:)` modifier
                            // here - a `List`/`Section` diffs its rows
                            // under the transaction of the state change
                            // that produced them (inference), not under a
                            // modifier attached to the `Section` itself.
                            // The animation instead wraps the mutation at
                            // its source: `onToggleExpanded` below and
                            // `PaneCommands.swift`'s "Toggle Workstream
                            // Collapsed" action.
                        }
                    }
                    .listStyle(.sidebar)
                    .overlay {
                        WorkstreamRailDropSurface(drag: workstreamDrag) { [workspace, windowID, onReorderPanes] source, target in
                            guard workspace.moveWorkstream(source, to: target, inWindow: windowID) else { return false }
                            onReorderPanes()
                            return true
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            // Slice F, decision 8 / Amendment 6 item 1: the usage footer,
            // OUTSIDE the `List`, on its own one-minute ticker so a 1 Hz
            // popover-style tick never competes with N `LocalProcess`
            // backlogs on the main queue (S1.4). `usageRows(now:)` is
            // called only here, fed the ticker's own `context.date`.
            TimelineView(.periodic(from: .now, by: 60)) { context in
                UsageStatusBar(rows: workspace.usageRows(now: context.date))
            }
        }
        // Resizable, not fixed - a fixed width pins the `HSplitView`
        // divider immovable, defeating its own role as the split-drag
        // winsize trigger CLAUDE.md requires.
        .frame(minWidth: 200, idealWidth: 260, maxWidth: 360)
    }

    @ViewBuilder
    private func header(for section: RailSectionModel, projectChoices: [WorkstreamProjectChoice]) -> some View {
        if let workstream = workspace.workstreams.workstreams.first(where: { $0.id == section.id }) {
            WorkstreamHeaderRowView(
                workstream: workstream,
                title: section.title,
                isExpanded: section.isExpanded,
                paneCount: section.paneCount,
                terminalPaneCount: section.terminalPaneCount,
                runningCount: section.runningCount,
                needsYouCount: section.needsYouCount,
                worktreeCount: section.worktreeCount,
                mcpServerCount: section.mcpServerCount,
                hasDormantPane: section.hasDormantPane,
                projectChoices: projectChoices,
                defaultProjectID: section.defaultProjectID,
                // Review finding C: this closure and `PaneCommands.swift`'s
                // "Toggle Workstream Collapsed" action both wrap their
                // mutation in `withAnimation`, on the inference that
                // `.animation(value:)` on a `Section` inside a `List` does
                // not animate row insertion/removal on its own.
                onToggleExpanded: { withAnimation { workspace.toggleCollapse(id: section.id) } },
                onRename: { newName in workspace.renameWorkstream(id: section.id, to: newName) },
                onSetDefaultProject: { projectID in _ = workspace.workstreams.setDefaultProject(id: section.id, projectID: projectID) },
                onNewPaneInDefaultProject: { cli in
                    _ = workspace.openPaneInDefaultProject(workstreamID: section.id, cli: cli, inWindow: windowID)
                },
                onNewPaneInWorkstream: { onNewPaneInWorkstream(section.id) },
                onNewWorktreePaneInWorkstream: { onNewWorktreePaneInWorkstream(section.id) },
                onMoveToNewWindow: { workspace.requestMoveToNewWindow(section.id, fromWindow: windowID) },
                onCloseWorkstream: { stoppingActivePanes, hermesDisconnectWarned in workspace.closeWorkstream(section.id, inWindow: windowID, stoppingActivePanes: stoppingActivePanes, hermesDisconnectWarned: hermesDisconnectWarned) },
                onWorkstreamCloseStopsHermesPane: { workspace.workstreamCloseStopsHermesPane(section.id) },
                onDeleteWorkstream: { hermesDisconnectWarned in workspace.deleteWorkstream(id: section.id, hermesDisconnectWarned: hermesDisconnectWarned) },
                onResumeWorkstream: { workspace.resumeWorkstream(id: section.id) },
                messageLog: workspace.peerMessageLog(forWorkstream: section.id, inWindow: windowID),
                onReleasePeerMessages: { paneID in workspace.releasePeerMessages(to: paneID, inWindow: windowID) },
                onDismissPeerMessage: { id in workspace.dismissPeerMessage(id) },
                onSelectPeerMessageRecipient: { paneID in workspace.revealPeerMessageRecipient(paneID) },
                peerMessageLogFooter: workspace.peerMessageLogFooter(inWindow: windowID),
                reorderGrip: WorkstreamRailGrip(id: section.id, title: section.title, drag: workstreamDrag)
            )
            .background { WorkstreamRailHeaderBounds(id: section.id, drag: workstreamDrag) }
        }
    }

    /// Matrix row 8: an empty database (first launch) shows this, not a
    /// default workstream - "no default workstream is created." AM-6: at a
    /// nonzero total, this window simply hosts none of them (a rail must
    /// never claim there are no workstreams when there are).
    private func emptyState(totalWorkstreamCount: Int) -> some View {
        VStack(spacing: 8) {
            Text(Self.emptyStateMessage(totalWorkstreamCount: totalWorkstreamCount))
                .foregroundStyle(.secondary)
            Button("New Workstream", action: onNewWorkstream)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// AM-6: "No workstreams yet." at zero, and "No workstreams in this
    /// window." otherwise - `static` and non-private, following
    /// `ConsoleRootView.needsYouControlLabel(count:)`'s own testability
    /// precedent, so the copy is asserted directly rather than through a
    /// rendered view.
    static func emptyStateMessage(totalWorkstreamCount: Int) -> String {
        totalWorkstreamCount == 0 ? "No workstreams yet." : "No workstreams in this window."
    }

    /// Display-only ` #2`-style suffix for two workstreams sharing a name -
    /// NEVER stored (matrix row 21: "two workstreams with the same name |
    /// allowed. Rail appends a per-render ` #2` suffix, NEVER stored").
    static func disambiguationSuffix(for index: Int, in workstreams: [WorkstreamRecord]) -> String {
        let name = workstreams[index].name
        let sameNameIndices = workstreams.indices.filter { workstreams[$0].name == name }
        guard sameNameIndices.count > 1, let position = sameNameIndices.firstIndex(of: index) else { return "" }
        return " #\(position + 1)"
    }

    /// P1's `PaneRailView.disambiguationSuffix`, now scoped PER WORKSTREAM
    /// (matrix row 22) rather than globally - `panes` here is already just
    /// the one workstream's sessions, so this is otherwise unchanged from the
    /// P1 implementation.
    static func paneDisambiguationSuffix(for index: Int, in panes: [PaneSession]) -> String {
        let name = panes[index].displayName
        let sameNameIndices = panes.indices.filter { panes[$0].displayName == name }
        guard sameNameIndices.count > 1, let position = sameNameIndices.firstIndex(of: index) else { return "" }
        return " #\(position + 1)"
    }

    /// Matrix row 7's fix, computed from the pane's OWN `folderPath` - never
    /// from `workspace.registry.availability(for: session.projectID)`, which
    /// P1's `PaneRailView.isMissing` used and which returns `false` for a
    /// `nil` `projectID` - exactly the pane that most needs a missing badge
    /// (its project record was removed, `ON DELETE SET NULL`) never got
    /// one. A live filesystem check, independent of the project registry
    /// entirely, so this is correct even for a pane whose project was never
    /// registered in the first place.
    static func isMissing(_ session: PaneSession, fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: session.identity.folderPath, isDirectory: &isDirectory)
        return !(exists && isDirectory.boolValue)
    }
}

private struct SessionMCPServersMenuItem: View {
    let workspace: PaneWorkspace
    let paneID: PaneID
    let windowID: WindowID
    let onOpen: (PaneID) -> Void

    var body: some View {
        if workspace.canEditSessionMCPServers(paneID: paneID, inWindow: windowID) {
            Button("MCP Servers…") {
                onOpen(paneID)
            }
        }
    }
}
