import SwiftUI

/// The ONLY source of pane keyboard shortcuts. CLAUDE.md: "shortcuts are
/// menu key equivalents only" - no `NSEvent` monitor, no `.onKeyPress`, no
/// first-responder key handling. Menu key equivalents pre-empt
/// `TerminalView.keyDown` deterministically because SwiftTerm's macOS view
/// never overrides `performKeyEquivalent` (P1 plan section 0, verified
/// against the real SwiftTerm source) - a menu equivalent is checked and
/// consumed before the event ever reaches the responder chain the terminal
/// view sits in.
///
/// **NO item below is EVER `.disabled`.** A disabled `NSMenuItem` does not
/// consume its key equivalent - `NSMenu.performKeyEquivalent` skips
/// disabled items and returns `NO`, so the event falls through to
/// `TerminalView.keyDown`, and because Claude Code negotiates the kitty
/// keyboard protocol (verified against the real 2.1.226 binary, P1 plan
/// section 0) it gets reported to the child as a `super`-modified key. Cmd-5
/// with 3 panes open would send bytes into the live prompt instead of
/// selecting a pane. Every action here is a GUARDED NO-OP instead:
/// `PaneWorkspace.selectPane(atOrdinal:)`/`selectNextPane()`/
/// `selectPreviousPane()` are already no-ops with zero panes or an
/// out-of-range ordinal, so this file adds no guards of its own - it just
/// never disables the menu item that reaches them.
///
/// Workstream Close and Project Manager, Amendment 1 section 12, **slice
/// E**: the single "Panes" `CommandMenu` this file used to declare is now
/// three, **Go / Pane / Workstream**, one noun per menu (section 12.2).
/// Every item keeps its exact title, key equivalent and action call from
/// before slice E - only its enclosing menu and its order within that menu
/// changed. `MenuStructureScanTests.theMenuTreeIsExactly` pins the tree;
/// `eachItemCallsTheSameVerb` pins that no action moved.
struct PaneCommands: Commands {
    let workspace: PaneWorkspace

    /// P5.3 (rows F2', W27): resolves at runtime inside this `Commands`
    /// conformer - measured at settle step S0.3, not merely permitted by
    /// the `_makeCommands` machinery `Commands` shares with `View`/`Scene`.
    /// Arm 1 of the fallback chain (`CommandGroup(replacing: .newItem)`)
    /// stood on its own; arms 2 and 3 were never needed.
    @Environment(\.openWindow) private var openWindow

    /// Amendment 1, section 11.3: the one place a console window's
    /// `WindowID` is minted for a window about to exist. "New Window",
    /// "Open Workstream in New Window" and a workstream header's "Move to
    /// New Window" all open through this, so `WindowID()` stays inside the
    /// file `FabricatedWindowIDScanTests` allows.
    static func openConsoleWindow(_ openWindow: OpenWindowAction) {
        openWindow(id: "console", value: WindowID())
    }

    /// Launch Window Restore (2026-10-14): reopens a persisted window row
    /// by its own id (`PaneWorkspace.takeWindowsToRestoreAtLaunch()`), so
    /// the new window's adoption claims exactly that row and its hosting.
    /// Mints nothing; kept beside `openConsoleWindow` so the console scene
    /// id lives in this one file.
    static func restoreConsoleWindow(_ openWindow: OpenWindowAction, id: WindowID) {
        openWindow(id: "console", value: id)
    }

    var body: some Commands {
        // P5.3 Amendment 3 (A3-3): NO binding here any more. Amendment 2's
        // `let commandTarget = workspace.commandTargetPane` resolved the
        // pane once, at Commands-body-BUILD time, and every button below
        // captured that value in its closure - so a pane that closed while
        // the menu was still open stayed reachable through the capture
        // (`closingPanes` holds a closing session strong, Rule 1's
        // retention paragraph), and "Restart Pane" on it would respawn a
        // `claude` child with no rail row and no owner. Every targeting
        // site below now calls a `PaneWorkspace` verb that resolves
        // `commandTargetPane` itself, at CLICK time, when the menu action
        // actually runs - after this change `PaneCommands.body` reads no
        // pane state at all (A2-P5's roster loses `commandTargetPane`).
        // P5.3, row F2'/F2a: replaces SwiftUI's own "New Window" item so it
        // does not also claim Cmd-N. Always enabled, guarded body (F2a):
        // opens a fresh `WindowID()`; the `ConsoleWindowRootView` that
        // window presents adopts it and, since the id is freshly minted and
        // names no persisted row, resolves through `WindowRegistry
        // .adoptPresented`'s W4 fallback (`claimWindow()`) rather than
        // trusting it directly.
        //
        // Sidebar Polish (2026-10-14): New Window now always opens EMPTY
        // (`requestEmptyNewWindow()` before the open), and "New Window with
        // Workstream" opens one already showing the chosen workstream -
        // the same two calls as the Workstream menu's "Open Workstream in
        // New Window", offered here at the user's request.
        CommandGroup(replacing: .newItem) {
            Button("New Window") {
                workspace.requestEmptyNewWindow()
                Self.openConsoleWindow(openWindow)
            }
            .keyboardShortcut("n", modifiers: .command)

            Menu("New Window with Workstream") {
                ForEach(workspace.workstreams.workstreams) { workstream in
                    Button(workstream.name) {
                        workspace.openWorkstreamInNewWindow(workstream.id)
                        Self.openConsoleWindow(openWindow)
                    }
                }
            }
        }

        // Slice E: navigation and the two attention verbs. "Go" is the
        // macOS name for this (Finder), so it sits in Finder's position,
        // right after View (section 12.2 reasoning 3). Not every item here
        // is inert: "Next Pane Needing Attention" hosts/reveals a pane
        // (bringing it into view, never creating, closing or moving one),
        // and "Retry Attention Listener" restarts the attention listener
        // itself - neither mutates a pane's row or a workstream's
        // membership, which is the property that actually groups them with
        // navigation rather than with "Pane" or "Workstream".
        CommandMenu("Go") {
            ForEach(1...9, id: \.self) { ordinal in
                Button("Pane \(ordinal)") {
                    workspace.selectPane(atOrdinal: ordinal)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(ordinal))), modifiers: .command)
            }

            Divider()

            // Cmd-9 selects the 9th pane, not the last - the rail prints
            // the ordinal on each row, and a shortcut disagreeing with the
            // number on screen is worse than one that no-ops. "Next"/
            // "Previous" below are the affordance for panes 10+.
            Button("Next Pane") {
                workspace.selectNextPane()
            }
            .keyboardShortcut("]", modifiers: [.command, .shift])

            Button("Previous Pane") {
                workspace.selectPreviousPane()
            }
            .keyboardShortcut("[", modifiers: [.command, .shift])

            Divider()

            // P3. Both items follow the same rule as every item in this
            // file: NEVER `.disabled`, guarded no-op bodies.
            //
            // Cmd-Ctrl-N (step 1.4's check): not a documented AppKit- or
            // system-reserved shortcut, and no other item in this file
            // claims `[.command, .control]` with `n` -
            // `NSWindow.allowsAutomaticWindowTabbing = false` already
            // removes the one KNOWN collision risk in this app
            // (`[.command, .shift]` with `]`/`[`), which does not overlap
            // this combination anyway.
            Button("Next Pane Needing Attention") {
                workspace.selectNextPaneNeedingAttention()
            }
            .keyboardShortcut("n", modifiers: [.command, .control])

            // Matrix row 2's manual clearer for a `.failed` listener - no
            // key equivalent, since retrying the attention listener is not
            // a frequent enough action to deserve one, and
            // `HookListener.start()`'s own guard already makes this safe to
            // press while the listener is `.starting`/`.ready`. Kept next
            // to "Next Pane Needing Attention": both are attention verbs
            // (section 12.2 reasoning 3).
            Button("Retry Attention Listener") {
                workspace.attention.retryListener()
            }
        }

        // Slice E: everything about one pane - opening, closing,
        // restarting, and the actions Pane Actions slices 2-3 added, plus
        // the two management surfaces (Manage Worktrees…, Manage
        // Projects…) at the bottom, since they are what a pane opens
        // against (section 12.2 reasoning 4). Review finding 5
        // (coordinator decision): the five pane-action items below are
        // grouped exactly as `PaneAction.menuGroups` partitions them -
        // Duplicate/Finder/Terminal, then Restart/Close - the same
        // grouping the compact header and the rail's context menu already
        // render (`thePaneMenuFollowsMenuGroups` ties this menu to that
        // function).
        CommandMenu("Pane") {
            Button("New Pane…") {
                workspace.presentProjectChooserInFrontWindow(target: nil)
            }
            .keyboardShortcut("t", modifiers: .command)

            // P4. Flips a presentation flag - a `Menu`'s content closure
            // cannot host a sheet itself, so `ConsoleRootView` hosts the
            // actual `.sheet`. No key equivalent: not a frequent-enough
            // action to deserve one (same NEVER-`.disabled` rule as every
            // item in this file). Its sheet-presenting partner, "Manage
            // Worktrees…", is the same shape, further down this menu.
            Button("New Worktree Pane…") {
                workspace.presentNewWorktreeSheetInFrontWindow()
            }

            Divider()

            // Pane Actions slice 2 (section 4.2): no key equivalents,
            // always enabled, guarded no-ops through
            // `performPaneActionOnCommandTarget` - same NEVER-`.disabled`
            // rule as every item in this menu, and the same `nil`-with-no-
            // window-open guard `performPaneActionOnCommandTarget` itself
            // enforces (row H17). This group and the Restart/Close group
            // below it are `PaneAction.menuGroups`' own two groups, in
            // its own order.
            Button("Duplicate Pane") {
                workspace.performPaneActionOnCommandTarget(.duplicate)
            }

            Button("Open Pane in Finder") {
                workspace.performPaneActionOnCommandTarget(.openInFinder)
            }

            // Pane Actions slice 3 (section 4.3): the terminal pane action,
            // same no-key-equivalent, never-`.disabled` shape as the item
            // above. Titled to match its sibling ("Open Pane in Finder").
            Button("Open Pane in Terminal") {
                workspace.performPaneActionOnCommandTarget(.openTerminalHere)
            }

            Divider()

            Button("Restart Pane") {
                workspace.restartCommandTargetPane()
            }

            // Shift-Cmd-W, NOT Cmd-W: Cmd-W is AppKit's own window-close
            // gesture (`NSWindow.performClose(_:)`/`.close`), unclaimed by
            // this file both before and after P5.3 - `applicationShould
            // TerminateAfterLastWindowClosed` now returns `false` (C-F), so
            // closing a window no longer quits the app at all, but that
            // return value was never why Cmd-W was left alone; Cmd-W closing
            // the window it is pressed in is standard AppKit behaviour this
            // file has no reason to intercept.
            // P4: a `Commands` scene modifier cannot run an async check or
            // present a `confirmationDialog` itself, so EVERY close
            // request routes through `PaneWorkspace.pendingWorktreeCloseRequest`
            // (P5.3 Amendment 3, A3-2: recorded by `requestCloseOfCommandTargetPane()`,
            // naming both the target pane and the FRONT window) - that
            // window's `ConsoleRootView` observes its own
            // `pendingCloseRequest(inWindow:)` and calls
            // `PaneWorkspace.closeDecision(forPaneClosing:inWindow:)`, the
            // single seam that decides `.closeImmediately`/`.confirm`/
            // `.closeAndBanner` (section D.5). This file never
            // re-implements that guard's first branch itself (a worktree
            // record does/does not exist) - doing so here would be a
            // second copy that could silently drift from `closeDecision`'s
            // own.
            Button("Close Pane") {
                workspace.requestCloseOfCommandTargetPane()
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])

            Divider()

            // P2. Follows the same rule as every item above: NEVER
            // `.disabled`. Wraps its action in a guarded no-op instead
            // (empty `ForEach`), matching
            // `PaneWorkspace.selectPane(atOrdinal:)`'s own precedent.
            Menu("Move Pane to Workstream") {
                ForEach(workspace.workstreams.workstreams) { workstream in
                    Button(workstream.name) {
                        workspace.moveCommandTargetPane(toWorkstream: workstream.id)
                    }
                }
            }

            Divider()

            // P4. Flips a presentation flag, the same shape as "New
            // Worktree Pane…" above: `ConsoleRootView` hosts the actual
            // `.sheet`. No key equivalent for the same reason.
            Button("Manage Worktrees…") {
                workspace.presentWorktreesSheetInFrontWindow()
            }

            // Workstream Close and Project Manager, slice D (plan section
            // 4.4, row P1): no key equivalent - a key equivalent here would
            // take the keystroke from the TUI, the same reason every other
            // item in this file carries none once it is not a frequent,
            // safe, always-enabled action.
            Button("Manage Projects…") {
                openWindow(id: "projects")
            }
        }

        // Slice E: everything about one workstream - creating, resuming,
        // collapsing, and the two per-workstream picker submenus that move
        // or open one into a window (section 12.2 reasoning 4).
        CommandMenu("Workstream") {
            // P2. Follows the same rule as every item above: NEVER
            // `.disabled`. Unlike the command-target items in this file,
            // it needs no guarded no-op of its own - `createWorkstream(
            // name:)` names no target that could be absent, so it is
            // unconditionally safe to press.
            Button("New Workstream…") {
                // No inline text prompt from a menu command - creates a
                // workstream with a placeholder name the user renames via the
                // header's own `Rename…` menu item immediately afterward.
                // Keeps this item a single, always-safe action rather than
                // presenting a second sheet from a `Commands` scene
                // modifier, which (like `ConsoleRootView`'s own comment on
                // `isProjectChooserPresented` explains for "New Pane…")
                // a `Menu`'s content closure cannot host directly.
                workspace.createWorkstream(name: "New Workstream")
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("Resume Workstream") {
                workspace.resumeCommandTargetWorkstream()
            }
            .keyboardShortcut("r", modifiers: [.control, .command])

            Button("Toggle Workstream Collapsed") {
                // Review finding C: the rail's rows are gated on
                // `section.isExpanded` inside a `List`, which does not
                // animate on its own (inference) - the animation instead
                // wraps the mutation itself, here and at the chevron's own
                // toggle (`WorkstreamRailView`'s `onToggleExpanded`).
                withAnimation {
                    workspace.toggleCommandTargetWorkstreamCollapsed()
                }
            }

            Divider()

            // C-C: with a key window, hosts (moves) the workstream there.
            // With no key window, `showWorkstreamInFrontWindow` records a
            // request instead of a silent no-op (row W17's rule).
            Menu("Show Workstream in This Window") {
                ForEach(workspace.workstreams.workstreams) { workstream in
                    Button(workstream.name) {
                        workspace.showWorkstreamInFrontWindow(workstream.id)
                    }
                }
            }

            // C-C: `PaneWorkspace` cannot open a SwiftUI window itself
            // (plan correction 2.2), so this records a `WindowOpenRequest`
            // and opens a fresh window; the NEXT adoption (this one, since
            // the id is freshly minted) hosts the requested workstream and
            // consumes the request (`PaneWorkspace.adoptWindow(presented:)`).
            Menu("Open Workstream in New Window") {
                ForEach(workspace.workstreams.workstreams) { workstream in
                    Button(workstream.name) {
                        workspace.openWorkstreamInNewWindow(workstream.id)
                        Self.openConsoleWindow(openWindow)
                    }
                }
            }
        }
    }
}
