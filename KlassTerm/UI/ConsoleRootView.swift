import SwiftUI
import Foundation
import os

/// The multi-pane shell: `HSplitView { PaneRailView; content }`, where
/// `content` is the selected pane's terminal attachment or the empty state.
/// Design note 5.7: `HSplitView`'s divider drag is a plain `setFrameSize` on
/// `PaneContainerView`, exactly the split-drag winsize trigger CLAUDE.md
/// requires - no code here has to know that; it falls out of
/// `PaneContainerView.setFrameSize -> needsLayout -> layout()` unchanged.
///
/// Explicitly not a domain type named `Section` anywhere in this file, per
/// CLAUDE.md's cross-cutting rule (it would shadow `SwiftUI.Section`).
///
/// No keyboard shortcuts, no `.onKeyPress`, no `NSEvent` monitor in this
/// file - CLAUDE.md forbids intercepting anything above the terminal view.
/// Every pane shortcut lives in `PaneCommands`, a `Commands` scene modifier
/// attached at the `KlassTermApp` level, entirely separate from this view.
///
/// Takes `workspace` by reference rather than owning it, unlike P0's
/// `@State private var model = ConsoleModel()` - `PaneWorkspace` is created
/// once, by `KlassTermAppDelegate` (P5.1's `installLaunchWiring()` slice;
/// see that type's "P5.1 launch wiring" section), and `KlassTermApp.body`
/// reads `appDelegate.workspace` for both this view and `PaneCommands`,
/// since pane shortcuts have to reach the same workspace this view renders.
struct ConsoleRootView: View {
    let workspace: PaneWorkspace
    let providers: AIProviderRegistry

    /// P5.3: the window this view is rendered in - the id its two
    /// `contentSizeDidChange(windowID:size:)` calls pass, and the id the
    /// rail scopes its rows and printed ordinals to. Handed down by
    /// `ConsoleWindowRootView` once the window has adopted (plan section
    /// 6). P5.3 Amendment 2: also the id every sheet/prompt presentation in
    /// this view is scoped to (`presentation(inWindow:)`,
    /// `pendingCloseRequest(inWindow:)`, the teardown confirmation's own
    /// `windowID`).
    let windowID: WindowID

    /// Bumped on a rail click and on the project chooser sheet's dismissal
    /// to explicitly return first responder to the terminal - see
    /// `PaneTerminalAttachment.focusToken`'s own doc comment for why a
    /// monotonic counter, not a `Bool`, is what SwiftUI's `updateNSView`
    /// diffing needs here.
    @State private var focusToken = 0

    /// P5.1: the attention queue popover's presentation flag. Deliberately
    /// view state, not `PaneWorkspace` state (plan section 5's own
    /// signature list) - at P5.3, with panes able to live in separate
    /// windows, a flag on the workspace would open every window's popover
    /// at once.
    @State private var isAttentionPopoverPresented = false
    @State private var codexAutoCompactionEditor: CodexAutoCompactionEditorModel?
    @State private var claudeAutoCompactionEditor: ClaudeAutoCompactionEditorModel?
    @State private var codexNetworkAccessEditor: CodexNetworkAccessEditorModel?
    @State private var sessionMCPEditor: SessionMCPEditorRoute?
    @State private var promptEditor: PromptEditorRoute?

    private struct SessionMCPEditorRoute: Identifiable {
        let target: SessionMCPEditTarget
        let displayName: String

        var id: PaneID { target.paneID }
    }

    private enum PromptEditorRoute: Identifiable {
        case interval(PromptScheduleEditorModel)
        case weekly(WeeklyUsagePromptEditorModel)

        var id: UUID {
            switch self {
            case .interval(let model): return model.id
            case .weekly(let model): return model.id
            }
        }
    }

    var body: some View {
        // AM-1: bound ONCE, at the top of `body` (AM-10's cost arithmetic
        // is what forces this shape - a per-rail-row read would be O(P)
        // times more expensive per body pass). Every content-area read in
        // this view uses `presented`, never `workspace.selectedPane`/
        // `selectedPaneID` - property AM-P1's scan enforces that this is
        // the only window-scoped view state this window's content reads.
        let presented = workspace.presentedRuntime(inWindow: windowID)
        HSplitView {
            WorkstreamRailView(
                workspace: workspace,
                windowID: windowID,
                onSelectPane: { id in
                    // F6: bump `focusToken` HERE, unconditionally, not only
                    // via the `.onChange(of: workspace.selectedPaneID)`
                    // below - a click on the ALREADY-selected row leaves
                    // `selectedPaneID` unchanged, so that `onChange` would
                    // never fire and first responder would stay on the rail
                    // button. See P1's `PaneRailView.onSelectPane`'s own doc
                    // comment (now on `WorkstreamRailView`) for the full
                    // reasoning.
                    workspace.selectPane(id: id)
                    focusToken += 1
                },
                onNewPaneInWorkstream: { workstreamID in
                    workspace.setProjectChooserTarget(inWindow: windowID, to: workstreamID)
                    workspace.setProjectChooserPresented(inWindow: windowID, to: true)
                },
                onNewWorktreePaneInWorkstream: { workstreamID in
                    workspace.setNewWorktreeSheetTarget(inWindow: windowID, to: workstreamID)
                    workspace.setNewWorktreeSheetPresented(inWindow: windowID, to: true)
                },
                onNewWorkstream: {
                    workspace.createWorkstream(name: "New Workstream")
                },
                onClosePane: { id in
                    requestClose(paneID: id)
                },
                onSetCodexAutoCompaction: { paneID in
                    switch workspace.beginCodexAutoCompactionEdit(paneID: paneID, inWindow: windowID) {
                    case .success(let target):
                        codexAutoCompactionEditor = CodexAutoCompactionEditorModel(target: target) { [weak workspace] tokenLimit in
                            guard let workspace else { return .failure(.paneGone) }
                            return workspace.applyCodexAutoCompaction(target, tokenLimit: tokenLimit)
                        }
                    case .failure(let error):
                        workspace.setCodexAutoCompactionEditorNotice(inWindow: windowID, to: error.editorMessage)
                    }
                },
                onSetClaudeAutoCompaction: { paneID in
                    switch workspace.beginClaudeAutoCompactionEdit(paneID: paneID, inWindow: windowID) {
                    case .success(let target):
                        claudeAutoCompactionEditor = ClaudeAutoCompactionEditorModel(target: target) { [weak workspace] windowTokens in
                            guard let workspace else { return .failure(.paneGone) }
                            return workspace.applyClaudeAutoCompaction(target, windowTokens: windowTokens)
                        }
                    case .failure(let error):
                        workspace.setClaudeAutoCompactionEditorNotice(inWindow: windowID, to: error.editorMessage)
                    }
                },
                onSetCodexNetworkAccess: { paneID in
                    switch workspace.beginCodexNetworkAccessEdit(paneID: paneID, inWindow: windowID) {
                    case .success(let target):
                        codexNetworkAccessEditor = CodexNetworkAccessEditorModel(target: target) { [weak workspace] setting in
                            guard let workspace else { return .failure(.paneGone) }
                            return workspace.applyCodexNetworkAccess(target, setting: setting)
                        }
                    case .failure(let error):
                        workspace.setCodexNetworkAccessEditorNotice(inWindow: windowID, to: error.editorMessage)
                    }
                },
                onEditSessionMCPServers: { paneID in
                    switch workspace.beginSessionMCPEdit(paneID: paneID, inWindow: windowID) {
                    case .success(let target):
                        sessionMCPEditor = SessionMCPEditorRoute(
                            target: target, displayName: workspace.runtime(id: paneID)?.displayName ?? target.folderPath
                        )
                    case .failure(let error):
                        workspace.setSessionMCPEditorNotice(inWindow: windowID, to: error.message)
                    }
                },
                onEditPromptSchedule: { paneID in
                    switch workspace.beginPromptScheduleEdit(paneID: paneID, inWindow: windowID) {
                    case .success(let target):
                        let draft = target.originalDefinition.map {
                            PromptScheduleDraft(body: $0.body, startAt: $0.startAt, endAt: $0.endAt,
                                intervalValue: String($0.intervalSeconds), intervalUnit: .seconds)
                        } ?? PromptScheduleEditorModel.defaultDraft(at: Date())
                        promptEditor = .interval(PromptScheduleEditorModel(target: target, draft: draft,
                            status: workspace.promptScheduleEditorStatus(paneID: paneID),
                            onSave: { [weak workspace] draft in
                                guard let workspace else { return .failure(.paneGone) }
                                return workspace.applyPromptSchedule(target, draft: draft)
                            }, onCancelSchedule: { [weak workspace] in
                                guard let workspace else { return .failure(.paneGone) }
                                return workspace.cancelPromptSchedule(target)
                            }, canMutate: !workspace.promptScheduleEditingIsReadOnly()))
                    case .failure(let error):
                        workspace.setPromptScheduleEditorNotice(inWindow: windowID, to: error.editorMessage)
                    }
                },
                onEditWeeklyUsagePrompt: { paneID in
                    switch workspace.beginWeeklyUsagePromptEdit(paneID: paneID, inWindow: windowID) {
                    case .success(let target):
                        let draft = target.originalDefinition.map {
                            WeeklyUsagePromptDraft(body: $0.body, remainingPercent: String($0.remainingPercent),
                                removeAfterDelivery: $0.removeAfterDelivery)
                        } ?? WeeklyUsagePromptEditorModel.defaultDraft()
                        promptEditor = .weekly(WeeklyUsagePromptEditorModel(target: target, draft: draft,
                            status: workspace.weeklyUsagePromptEditorStatus(paneID: paneID),
                            canMutate: !workspace.weeklyUsagePromptEditingIsReadOnly(),
                            onSave: { [weak workspace] draft in
                                guard let workspace else { return .failure(.paneGone) }
                                return workspace.applyWeeklyUsagePrompt(target, draft: draft)
                            }, onRemove: { [weak workspace] in
                                guard let workspace else { return .failure(.paneGone) }
                                return workspace.removeWeeklyUsagePrompt(target)
                            }))
                    case .failure(let error):
                        workspace.setPromptScheduleEditorNotice(inWindow: windowID, to: error.editorMessage)
                    }
                },
                onReorderPanes: {
                    // A drag-reorder fires no tap, so nothing else would
                    // return first responder to the terminal: bump the
                    // token only, selection is unchanged.
                    focusToken += 1
                }
            )

            VStack(spacing: 0) {
                compactHeader(presented: presented)

                // Pane Actions slice 2 (row H9/H15): the dismissible notice
                // a failed pane action posts in the window it was performed
                // in - same banner shape as the registry/listener banners
                // below, never auto-dismissed except by the user.
                if let notice = workspace.presentation(inWindow: windowID).paneActionNotice {
                    HStack {
                        Text(notice)
                            .font(.caption)
                        Spacer()
                        Button("Dismiss") {
                            workspace.dismissPaneActionNotice(inWindow: windowID)
                        }
                        .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.yellow.opacity(0.2))
                }

                ForEach(workspace.registryBanners, id: \.self) { banner in
                    bannerView(banner)
                }

                // P3: two independent banner sources, same shape as the
                // registry ones above - neither masks the other, and
                // neither is ever auto-dismissed (matching every other
                // banner in this view). Matrix row 2's manual clearer
                // ("Retry Attention Listener") is available both here and
                // as a `PaneCommands` menu item, so it is reachable even
                // when this banner is not currently on screen.
                if let failure = workspace.attention.lastListenerFailure {
                    HStack {
                        Text("Attention listener unavailable: \(failure)")
                            .font(.caption)
                        Spacer()
                        Button("Retry") {
                            workspace.attention.retryListener()
                        }
                        .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.yellow.opacity(0.2))
                }
                // Matrix row 19: NEVER re-prompts - this banner is purely
                // informational, dismissible only by the user actually
                // granting the permission in System Settings, which
                // `UserNotificationAttentionNotifier` has no way to detect
                // proactively (it only learns "granted" the next time it
                // itself checks, at the next `post(...)` call).
                if workspace.attention.notifier.authorizationDenied {
                    bannerView("Notifications for KlassTerm are turned off - needs-you alerts while the app is in the background will not appear.")
                }

                if let presented {
                    switch presented {
                    case .terminal(let session):
                    // F10 (P2 review): exhaustive, NO `default:` - matching
                    // `PaneRowView.badge(for:)`'s own deliberate discipline
                    // (its doc comment states the reasoning this switch now
                    // shares): a `default:` here would let a FUTURE
                    // `PaneSessionState` case silently fall through to
                    // `PaneTerminalAttachment` - which, for a state with no
                    // live child process the way `.dormant`/`.resumeFailed`
                    // have none, would attach a terminal view with nothing
                    // behind it - rather than failing to compile until this
                    // switch is deliberately updated.
                    switch session.state {
                    case .preflightFailed(let reason):
                        errorBanner(reason: reason)
                        PaneTerminalAttachment(
                            session: session,
                            focusToken: focusToken,
                            onLayout: { size in
                                workspace.contentSizeDidChange(windowID: windowID, size: size)
                            }
                        )
                    case .dormant, .resumeFailed:
                        // P2 design decision D3: a dormant/resume-failed
                        // pane has no child process and nothing to attach a
                        // terminal view to - `DormantPaneView` is the
                        // content area for exactly these two states,
                        // replacing `PaneTerminalAttachment` rather than
                        // layering alongside it.
                        DormantPaneView(session: session)
                    case .idle, .awaitingGeometry, .running, .terminating, .exited, .ioError, .closed:
                        PaneTerminalAttachment(
                            session: session,
                            focusToken: focusToken,
                            onLayout: { size in
                                workspace.contentSizeDidChange(windowID: windowID, size: size)
                            }
                        )
                    }
                    case .apiChat(let session):
                        APIChatPaneView(session: session, providers: providers)
                            .id(session.id)
                    case .unavailable(_, let reason):
                        EmptyPaneView { }
                            .overlay(Text("Pane unavailable: \(reason)"))
                    }
                } else {
                    EmptyPaneView {
                        workspace.setProjectChooserTarget(inWindow: windowID, to: nil)
                        workspace.setProjectChooserPresented(inWindow: windowID, to: true)
                    }
                }
            }
        }
        .frame(minWidth: 720, minHeight: 420)
        // Pane Actions slice 6 (user answer Q19): "New Workstream" lives in
        // the window toolbar, the native place for a sidebar's add action,
        // rather than a footer button under the rail.
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    workspace.createWorkstream(name: "New Workstream")
                } label: {
                    Label("New Workstream", systemImage: "plus")
                }
                // Icon-only, reversing Amendment 4 finding 4's
                // `.titleAndIcon` (2026-09-24): the two titled items took
                // about 405 pt beside the traffic lights and ran past the
                // rail's divider (the rail is 200-360 pt). The title still
                // reaches the user as the tooltip and the accessibility
                // name, and the chooser hint names it by its icon.
                .labelStyle(.iconOnly)
                .help("New Workstream")
                .accessibilityLabel("New Workstream")
            }
            // Workstream Close slice C (row C8, question 2): closed,
            // not-shown, and other-window workstreams for THIS window,
            // reopened by hosting them here (which also clears closed,
            // SP-7).
            ToolbarItem(placement: .navigation) {
                Menu {
                    let reopenable = workspace.reopenableWorkstreams(inWindow: windowID)
                    if reopenable.isEmpty {
                        Button("Every workstream is in this window") {}
                            .disabled(true)
                    } else {
                        ForEach(reopenable) { item in
                            Button(item.menuTitle) {
                                workspace.showWorkstream(item.id, inWindow: windowID)
                            }
                        }
                    }
                } label: {
                    Label("Open Workstream", systemImage: "arrow.up.forward.app")
                }
                // Icon-only for the same reason as "New Workstream" above.
                .labelStyle(.iconOnly)
                .help("Open Workstream")
                .accessibilityLabel("Open Workstream")
            }
        }
        .onAppear {
            Log.ui.info("ConsoleRootView: appeared")
            // P5.3 (change C-A/C-B): `bootstrap()` moved to
            // `KlassTermAppDelegate.runLaunchBootstrap()`, the LAST
            // statement of `applicationDidFinishLaunching` - the app must
            // load its registries, restore its panes, and start the hook
            // listener because it LAUNCHED, not because a window drew
            // (`LaunchWiringSourceScanTests`' S7 pins `bootstrap()` to
            // exactly that one call site). `noteConsoleRootViewAppeared()`
            // is what replaces it here: a counter incremented ONLY by this
            // view (`LaunchWiringSourceScanTests`' T-S10), which is what
            // lets `KlassTermAppDelegateLaunchWiringTests`' L4 keep telling
            // "the scene rendered the delegate's workspace" apart from "the
            // scene rendered some other instance" now that bootstrapping
            // itself no longer distinguishes the two (the standing
            // obligation `PaneWorkspace.swift` used to carry on
            // `hasBootstrappedForTesting`, discharged here).
            //
            // Deliberately NOT wiring `KlassTermAppDelegate.onTerminate` /
            // `.onNotificationTapped` here (P5.1: `2026-09-11 Launch
            // Wiring Defect - Plan`). The `if let delegate = NSApp.delegate
            // as? KlassTermAppDelegate` cast that used to sit here never
            // once succeeded - `@NSApplicationDelegateAdaptor` installs a
            // `SwiftUI.AppDelegate` proxy as `NSApp.delegate`, not this
            // instance - so neither closure had ever been assigned in any
            // build to date: Cmd-Q ran no quit teardown, and tapping the
            // attention notification selected nothing. Both closures are now
            // assigned once, from `KlassTermAppDelegate
            // .applicationDidFinishLaunching` via `installLaunchWiring()`,
            // over the delegate's OWN `workspace` - the same instance this
            // view is handed above, by construction (see `KlassTermApp
            // .body`'s doc comment) - so the wiring holds even if this view
            // never appears at all.
            workspace.noteConsoleRootViewAppeared()
        }
        // Deliberately NO `.onDisappear { workspace.terminateAllForApplicationQuit() }`.
        // `KlassTermAppDelegate.applicationWillTerminate` (via `onTerminate`,
        // wired at launch by `installLaunchWiring()`, not by this view) is
        // the ONE quit teardown path. An `onDisappear`
        // here would be a second, unconditional entry into
        // `terminateForApplicationQuit()`, which drives `state = .closed` -
        // terminal, so `attach()`/`restart()` are refused forever after -
        // reached from a view-lifecycle callback rather than the app
        // actually quitting.
        //
        // **P5.3 correction (change C-F): this window closing (or every
        // window closing) no longer leads to `applicationWillTerminate` at
        // all.** `applicationShouldTerminateAfterLastWindowClosed` now
        // returns `false` - closing a window (including the last one)
        // unhosts its workstreams and leaves every child running
        // (`WindowRegistry.closeWindow(_:)` - production's own close path,
        // `noteWindowWillClose -> closeWindow`; the P5.3 Amendment 2 era
        // `PaneWorkspace.closeWindow(_:)` forwarder this comment used to
        // name was a production-dead trap and is deleted, property S3.2).
        // Cmd-Q is the app's only remaining quit gesture,
        // reached the same way as always (`applicationWillTerminate` ->
        // `onTerminate?()`). This view's own window disappearing is
        // therefore NOT evidence the app is quitting, which is exactly why
        // it must never drive `terminateForApplicationQuit()` from here.
        .task(id: presented?.id) {
            guard case .terminal(let pane)? = presented else { return }
            await workspace.monitorSessionTitle(for: pane.id, inWindow: windowID)
        }
        .onChange(of: presented?.id) {
            focusToken += 1
        }
        // P4: `PaneCommands`'s "Close Pane" cannot run this async check or
        // present a sheet itself - see `pendingCloseRequest(inWindow:)`'s
        // own doc comment. P5.3 Amendment 2: scoped to THIS window, so
        // exactly one window's `.onChange` acts on a given request.
        .onChange(of: workspace.pendingCloseRequest(inWindow: windowID)) {
            guard let id = workspace.pendingCloseRequest(inWindow: windowID) else { return }
            workspace.clearPendingWorktreeCloseRequest()
            requestClose(paneID: id)
        }
        .sheet(item: $codexAutoCompactionEditor, onDismiss: {
            focusToken += 1
        }) { model in
            CodexAutoCompactionEditorSheet(model: model)
        }
        .sheet(item: $claudeAutoCompactionEditor, onDismiss: {
            focusToken += 1
        }) { model in
            ClaudeAutoCompactionEditorSheet(model: model)
        }
        .sheet(item: $codexNetworkAccessEditor, onDismiss: {
            focusToken += 1
        }) { model in
            CodexNetworkAccessEditorSheet(model: model)
        }
        .sheet(item: $sessionMCPEditor, onDismiss: {
            focusToken += 1
        }) { route in
            SessionMCPServersEditorSheet(workspace: workspace, target: route.target, displayName: route.displayName)
        }
        .sheet(item: $promptEditor, onDismiss: {
            focusToken += 1
        }) { route in
            switch route {
            case .interval(let model): PromptScheduleEditorSheet(model: model)
            case .weekly(let model): WeeklyUsagePromptEditorSheet(model: model)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { workspace.presentation(inWindow: windowID).isProjectChooserPresented },
                set: { workspace.setProjectChooserPresented(inWindow: windowID, to: $0) }
            ),
            onDismiss: {
                focusToken += 1
            }
        ) {
            ProjectChooserSheet(workspace: workspace, providers: providers, windowID: windowID)
        }
        .sheet(
            isPresented: Binding(
                get: { workspace.presentation(inWindow: windowID).isNewWorktreeSheetPresented },
                set: { workspace.setNewWorktreeSheetPresented(inWindow: windowID, to: $0) }
            ),
            onDismiss: {
                focusToken += 1
            }
        ) {
            NewWorktreeSheet(workspace: workspace, windowID: windowID)
        }
        .sheet(
            isPresented: Binding(
                get: { workspace.presentation(inWindow: windowID).isWorktreesSheetPresented },
                set: { workspace.setWorktreesSheetPresented(inWindow: windowID, to: $0) }
            ),
            onDismiss: {
                focusToken += 1
                // UX-defect fix: `WorktreesSheet`'s own "Close" button
                // already clears this, but Esc/click-outside dismisses the
                // sheet without running that button's action - this is the
                // one path every dismissal goes through, so it is the
                // right place to retire a stale notice regardless of how
                // the sheet closed.
                workspace.dismissWorktreeSheetNotice()
            }
        ) {
            WorktreesSheet(workspace: workspace, windowID: windowID)
        }
        // The ONE `PaneWorkspace.teardownPrompt` (SP-6), hosted here for
        // every prompt `WorktreeTeardownConfirmation.presents(...)`
        // resolves to THIS window and `.console` - the pane-close path,
        // and any `paneID == nil` prompt (sheet-initiated removal, the row
        // 22 reconfirmation) the Worktrees sheet is not on screen to host.
        .worktreeTeardownConfirmation(
            workspace: workspace,
            host: .console,
            windowID: windowID,
            onCloseOnly: { paneID in
                workspace.closePane(id: paneID)
            },
            onCloseAndRemove: { prompt, authorization in
                // AM-2: the ONE decision function, mirroring
                // `closeDecision(forPaneClosing:)` - never an expression
                // duplicated here and in `WorktreesSheet`'s identical
                // closure, which is exactly how `isReconfirmation` could
                // drift between the two hosts.
                switch workspace.teardownConfirmationDecision(for: prompt, authorization: authorization) {
                case .closePaneWithTeardown(let paneID, let request):
                    workspace.closePane(id: paneID, teardown: request)
                case .performTeardownDirectly(let worktreeID, let isReconfirmation):
                    Task {
                        _ = await workspace.performTeardown(worktreeID: worktreeID, authorization: authorization, isReconfirmation: isReconfirmation, inWindow: windowID)
                    }
                }
            }
        )
    }

    /// The one entry point for closing a pane from THIS view - defers the
    /// actual decision to `PaneWorkspace.closeDecision(forPaneClosing:)`
    /// (D.5) and switches over the result: a pane with no worktree (or
    /// whose worktree measurement came back empty) closes immediately;
    /// one that owns a worktree populates `worktreeTeardownPrompt` instead
    /// of closing immediately (row 34: closing NEVER happens silently for
    /// a worktree-owning pane). Row 37: `.closeAndBanner` means
    /// `closeDecision` already recorded `lastTeardownFailure` itself (a
    /// read-only database) - this view's only remaining job is to actually
    /// close the pane, since the destructive option was never offered.
    private func requestClose(paneID: PaneID) {
        Task {
            switch await workspace.closeDecision(forPaneClosing: paneID, inWindow: windowID) {
            case .closeImmediately:
                workspace.closePane(id: paneID)
            case .confirm:
                // Already presented: `closeDecision` -> `prepareWorktreeTeardownPrompt`
                // -> `presentTeardownPrompt` set `workspace.teardownPrompt`
                // synchronously, `.pending`, with its probe running behind
                // the sheet. Nothing to store here (SP-6: no per-host copy).
                break
            case .closeAndBanner:
                workspace.closePane(id: paneID)
            }
        }
    }

    /// AM-1/AM-10: takes the ONE `presented` value `body` already computed,
    /// rather than reading `workspace.selectedPane` itself - a second
    /// window-scoped read here would be exactly the per-call multiplication
    /// AM-10's cost table exists to avoid, and would be a second global
    /// read for AM-P1's scan to catch.
    ///
    /// Pane Actions slice 2 (section 4.2): replaces the old `statusBar`/
    /// `controlBar` pair - one row, built from `PaneHeaderModel.make`, with
    /// `PaneActionButtons` (Duplicate/Open in Finder/Restart/Close) plus the
    /// unchanged Needs-you popover button as its trailing content. The
    /// footer is deleted; Restart and Close now live only in this header and
    /// the rail's context menu (`PaneActionMenuItems`).
    /// The "Aa" menu's tooltip: what the presented pane's font resolves to,
    /// and which level supplied it (row P1), so a user can tell why a pane
    /// looks the way it does.
    static func displayProfileHelp(_ resolved: ResolvedDisplayFont?) -> String {
        guard let resolved else { return "Display profile for this window" }
        let family = resolved.fontName ?? "System Monospaced"
        let source: String
        switch resolved.source {
        case .window: source = "this window's profile"
        case .project: source = "the project's profile"
        case .global: source = "the default profile"
        case .builtIn: source = "the built-in default"
        }
        return "Display profile for this window. Now: \(family) \(Int(resolved.size)) pt, from \(source)."
    }

    private func compactHeader(presented runtime: PaneRuntime?) -> some View {
        // P5.1 review: reads `panesNeedingAttention`, NOT `attentionQueue` -
        // the O(P squared) derivation's own safety argument (plan section
        // 8.2) is "read once per popover body evaluation", which this is
        // not: this re-evaluates on every `ConsoleRootView` body pass.
        // `attentionQueue` also tracks `displayName`/`workstreamID`/
        // `needsYouReason` per needs-you pane plus every workstream, so
        // reading it here would widen the root body's Observation
        // dependency for no reason - a needs-you pane rename would
        // invalidate the whole root body, `PaneTerminalAttachment
        // .updateNSView` included, rather than only this count.
        // `panesNeedingAttention.count` and `attentionQueue.count` are always
        // the same NUMBER (same underlying set, different ordering), so this
        // is a dependency-width fix, not a behaviour change.
        let needsYouCount = workspace.panesNeedingAttention.count
        // Pane Actions slice 5, row N14/N15: the session title when one is
        // known, else `PaneHeaderModel.make` falls back to `displayName`.
        let model = PaneHeaderModel.make(runtime: runtime)
        return CompactPaneHeader(model: model) {
            if let runtime {
                PaneActionButtons(workspace: workspace, paneID: runtime.id, windowID: windowID)
            }
            // Pane Actions slice 7: this window's display profile. Choosing
            // one overrides the project and global profiles for every pane
            // this window shows, live; "Use Default" clears the override.
            Menu {
                ForEach(workspace.displayProfileChoices(inWindow: windowID)) { choice in
                    Button {
                        workspace.setDisplayProfile(inWindow: windowID, to: choice.profileID)
                    } label: {
                        if choice.isSelected {
                            Label(choice.name, systemImage: "checkmark")
                        } else {
                            Text(choice.name)
                        }
                    }
                }
            } label: {
                Image(systemName: "textformat.size")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Display profile for this window")
            .help(Self.displayProfileHelp({
                guard case .terminal(let session) = runtime else { return nil }
                return workspace.resolvedDisplayFont(for: session)
            }()))
            // P3/P5.1: always present (not hidden at zero), so the
            // affordance's position never shifts as panes raise/discharge.
            // Unlike `PaneCommands`'s "Next Pane Needing Attention" menu
            // item - which CLAUDE.md forbids ever disabling, since a
            // disabled `NSMenuItem` stops consuming its key equivalent and
            // the keystroke falls through to the terminal - this is a
            // plain content-area `Button` with no key equivalent of its
            // own.
            //
            // **P5.1: no longer `.disabled` at zero (plan section 4.4,
            // row A28).** The one-click jump to the next needs-you pane is
            // gone from this control; Ctrl-Cmd-N
            // (`selectNextPaneNeedingAttention()`) keeps that behaviour.
            // This control now opens the queue popover, which - at zero -
            // still carries the only place the app says "N panes cannot
            // report attention at all" (the A3 footer). Disabling the
            // control at zero would make that statement unreachable
            // exactly when the queue looks reassuringly empty.
            Button {
                isAttentionPopoverPresented = true
            } label: {
                Label(Self.needsYouControlLabel(count: needsYouCount), systemImage: "exclamationmark.triangle.fill")
            }
            .popover(isPresented: $isAttentionPopoverPresented, arrowEdge: .top) {
                AttentionQueuePopover(workspace: workspace, isPresented: $isAttentionPopoverPresented)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// `static` and non-`private`, following `WorktreeTeardownConfirmation
    /// .message(for:)`/`WorktreesSheet.diskCleanupLine(for:)`'s own
    /// precedent, so the label is testable independent of the view body.
    static func needsYouControlLabel(count: Int) -> String {
        "Needs you: \(count)"
    }

    private func bannerView(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.yellow.opacity(0.2))
    }

    private func errorBanner(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Pre-flight failed")
                .font(.headline)
            Text(reason)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.red.opacity(0.15))
    }
}
