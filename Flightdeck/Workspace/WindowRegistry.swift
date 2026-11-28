import AppKit
import Foundation
import Observation
import os

/// P5.3: the in-memory window list, the hosting map (which window shows
/// which workstream), the open-window set, and **the ONE key-window fact in
/// this app** (`keyWindowID`, plan correction 2.7, property S3.4). Mirrors
/// `WorkstreamRegistry`/`WorktreeRegistry`'s shape (same `@MainActor
/// @Observable`, same `loadFailure`/`lastSaveError`/`isReadOnly` vocabulary,
/// same reload-after-every-mutation discipline).
///
/// **Window awareness enters `PaneWorkspace` through this type and nowhere
/// else** - no rule anywhere reads `NSApp.keyWindow` or `NSWindow
/// .isKeyWindow` (`WindowKeynessSourceScanTests`). `keyWindowID` is written
/// only by `noteWindowBecameKey`/`noteWindowResignedKey`/`noteWindowWillClose`;
/// production reaches those three through the observers
/// `startObservingWindows()` installs, and a test calls them directly.
/// `startObservingWindows()` is the INJECTION point: production calls it
/// from `PaneWorkspace.bootstrap()`; no test ever does, which is what leaves
/// `keyWindowID` test-writable.
///
/// **`windows`/`hosting`/`selectedPaneByWorkstream` reload from `load()`
/// only, never re-derived after a mutation.** Every mutation below applies
/// OPTIMISTICALLY to its own in-memory state (so a read-only or throwing
/// store never leaves a window unopened or a hosting un-set, row C16) and
/// separately, best-effort, persists through `store`. `openWindowIDs`,
/// `keyWindowID`, `contentSizes` and `lastClosedHostedWorkstreamID` are
/// session-only and are never touched by `load()` - none of them is
/// persisted, and a reload must never wipe live window state.
@MainActor
@Observable
final class WindowRegistry {
    private(set) var windows: [WindowRecord] = []
    private(set) var hosting: [WorkstreamID: WindowID] = [:]
    private(set) var selectedPaneByWorkstream: [WorkstreamID: PaneID] = [:]
    private(set) var openWindowIDs: Set<WindowID> = []

    /// The ONE key-window fact. See the header comment.
    private(set) var keyWindowID: WindowID?

    /// Row F1'/W15: the workstream the most recently closed window was
    /// showing, re-resolved at call time by `PaneWorkspace.reopenTarget()`
    /// (a deleted workstream falls through to the next arm) and cleared
    /// when that workstream is deleted.
    private(set) var lastClosedHostedWorkstreamID: WorkstreamID?

    /// Workstream Close slice C (plan section 4.3): workstreams the user
    /// closed. Loaded from the store's snapshot; a closed workstream is
    /// unhosted and excluded from the adoption chooser. Every `host` with a
    /// non-nil window removes the id (SP-7).
    private(set) var closedWorkstreams: Set<WorkstreamID> = []

    /// Per open window, the last content size its `PaneContainerView` laid
    /// out at (row C12/C13). Entries are removed on `willClose`, so the map
    /// tracks OPEN windows rather than windows ever opened.
    ///
    /// **`@ObservationIgnored` is load-bearing and must not be removed.**
    /// This is written from `PaneWorkspace.contentSizeDidChange`, which runs
    /// inside `PaneContainerView.layout()`, i.e. INSIDE AppKit's layout
    /// pass. A tracked write there fires an Observation notification that
    /// invalidates a SwiftUI view mid-layout, reaching
    /// `-[NSWindow _postWindowNeedsLayout]`, which RAISES rather than
    /// tolerating it: the app dies with `EXC_BREAKPOINT` out of
    /// `+[NSApplication _crashOnException:]`. Found by the P5.3 manual pass
    /// (create a second workstream, open a pane in it) against a 705/705
    /// green suite, because reproducing it needs a real layout pass and
    /// `FlightdeckUITests` cannot run on the build server.
    ///
    /// Nothing observes this: it is engine state, read only by `openPane`'s
    /// seeding chain and the resume path. Do not "fix" a future need to
    /// observe it by deleting this attribute; publish a separate,
    /// view-facing value written OUTSIDE the layout pass instead.
    /// `PaneWorkspaceGeometryTests.theLayoutPassWriteOfContentSizeNotifiesNoObserver`
    /// is what catches the removal.
    @ObservationIgnored
    private(set) var contentSizes: [WindowID: CGSize] = [:]

    /// P5.3 Amendment 2 (A2-1 point 2): per open window, the sheets it is
    /// showing and its chooser target. Lives HERE, beside `contentSizes`,
    /// and not on `PaneWorkspace`, because the entry must be dropped when a
    /// window closes and `closeWindow(_:)` below is the function production
    /// actually runs (`windowWillClose` -> `noteWindowWillClose` ->
    /// `closeWindow`), where `PaneWorkspace.closeWindow(_:)` was a
    /// production-dead forwarder (amendment section 3.6).
    ///
    /// **Deliberately NOT `@ObservationIgnored`, and the neighbouring
    /// property's warning must not be copied onto it** (A2-1 point 3):
    /// every writer is a menu action, a button action, a sheet dismissal,
    /// or the `willClose` callback - none runs inside AppKit's layout pass
    /// - and views MUST observe it or no sheet ever appears.
    ///
    /// Pruned by `closeWindow(_:)` below (row A2-R11), the same place
    /// `contentSizes`/`adoptedWindows`/`idsByWindowObject` are pruned, so a
    /// later window reclaiming the same persisted row (row W30's reuse)
    /// never inherits a previous window's open sheet.
    private(set) var presentationByWindow: [WindowID: WindowPresentation] = [:]

    private(set) var loadFailure: String?
    private(set) var lastSaveError: String?

    /// Seeded from `FlightdeckDatabase.isReadOnly` at construction; can only
    /// ever become MORE restrictive afterward (`load()`'s fail-closed
    /// catch, CLAUDE.md's R11). Row C16: a read-only database never refuses
    /// to OPEN a window - every mutation still applies in memory and only
    /// the persist is skipped, with `lastSaveError` naming it.
    private(set) var isReadOnly: Bool

    private let store: any WindowStore

    /// D3's real trigger, wired by `PaneWorkspace.bootstrap()` to
    /// `dischargeForWindow(_:reason:.windowBecameKey)`. Deliberately NOT
    /// invoked from `noteWindowBecameKey(_:)` itself - a test calling that
    /// method directly (every fixture in `PaneWorkspaceWindowTests` that
    /// sets up keyness as STATE, not as the production trigger) must not
    /// also fire a discharge as an unasked-for side effect. Only
    /// `startObservingWindows()`'s own `didBecomeKey` observer calls both.
    /// No fixture in this suite exercises `startObservingWindows()`
    /// itself, so this wiring is unverified by the suite - see CLAUDE.md's
    /// standing note on `startObservingWindows()`'s own doc comment.
    var onWindowBecameKey: ((WindowID) -> Void)?

    /// Production writers of `keyWindowID`, installed by
    /// `startObservingWindows()`; never installed under a test.
    /// `@ObservationIgnored` + `nonisolated(unsafe)`: same shape as
    /// `PaneWorkspace.didBecomeActiveObserver` - `deinit` runs nonisolated
    /// regardless of this class's own actor, and `NotificationCenter
    /// .removeObserver(_:)` is safe to call from any thread with the
    /// opaque tokens it handed out.
    @ObservationIgnored
    private nonisolated(unsafe) var windowObservers: [NSObjectProtocol] = []

    /// The AppKit side of `raiseWindow(_:)` - `NSApp.activate()` then
    /// `makeKeyAndOrderFront` - behind one injected closure, the same shape
    /// as `PaneWorkspace.dockBadgeWriter`: an AppKit global side effect
    /// that must never fire under the test host. `nil` (production) means
    /// `Self.activateAndOrderFront`; a test injects a recorder. The closure
    /// takes the RESOLVED `NSWindow`, so it cannot be invoked ahead of the
    /// resolution guard in `raiseWindow(_:)` - there is no window to hand
    /// it - which makes "activate before resolving" uncompilable rather
    /// than merely untested. A bare `NSApp.activate()` added above that
    /// guard is a different edit, and `WindowRaiseActivationScanTests` is
    /// what catches it.
    private let windowRaiser: @MainActor (NSWindow) -> Void

    init(store: any WindowStore, isReadOnly: Bool = false, windowRaiser: (@MainActor (NSWindow) -> Void)? = nil) {
        self.store = store
        self.isReadOnly = isReadOnly
        self.windowRaiser = windowRaiser ?? Self.activateAndOrderFront
    }

    /// The production `windowRaiser`, and the ONE `NSApp.activate()` in
    /// this file (`WindowRaiseActivationScanTests`). Reached only from
    /// `raiseWindow(_:)`, after a real, retained `NSWindow` has resolved.
    private static func activateAndOrderFront(_ window: NSWindow) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    deinit {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Load

    /// Idempotent. Every failure path (row W20: a `window.id` or
    /// `workstream.windowId` that does not decode) leaves `windows`/`hosting`
    /// empty and fails closed (`isReadOnly = true`, `loadFailure` set),
    /// matching `WorkstreamRegistry.load()` exactly.
    func load() {
        do {
            let snapshot = try store.loadAll()
            windows = snapshot.windows
            hosting = snapshot.hosting
            selectedPaneByWorkstream = snapshot.selectedPaneByWorkstream
            closedWorkstreams = snapshot.closedWorkstreams
            loadFailure = nil
        } catch {
            windows = []
            hosting = [:]
            selectedPaneByWorkstream = [:]
            closedWorkstreams = []
            isReadOnly = true
            loadFailure = "Could not read windows: \(error)"
            Log.store.error("WindowRegistry: load failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Adoption (rows W2, W4, W5, C15)

    /// Returns the `WindowID` a window with no presented value should
    /// present: the lowest-ordinal persisted row not currently in
    /// `openWindowIDs`, or a freshly created row. Marks it open before
    /// returning (row W3: `@MainActor` and synchronous, so two adoptions
    /// cannot interleave). Never returns an id already open.
    func claimWindow() -> WindowID {
        if let record = windows.first(where: { !openWindowIDs.contains($0.id) }) {
            openWindowIDs.insert(record.id)
            return record.id
        }
        return createAndOpenWindow()
    }

    /// Launch Window Restore (2026-10-14): every persisted row that is not
    /// open and still hosts at least one workstream, in ordinal order - the
    /// windows that were open at the last quit (`closeWindow` keeps their
    /// hosting while `isApplicationTerminating`) and that the launch's one
    /// SwiftUI window did not claim.
    func unopenedWindowsHostingWorkstreams() -> [WindowID] {
        windows
            .filter { !openWindowIDs.contains($0.id) && !hostedWorkstreams(in: $0.id).isEmpty }
            .map(\.id)
    }

    /// Sidebar Polish (2026-10-14): what an explicit File > New Window
    /// adopts. Like `claimWindow()`, but never a row that still hosts
    /// workstreams - a relaunch row not yet reopened carries its persisted
    /// hosting, and claiming it would fill the "new" window with those
    /// workstreams. User decision: "file -> new window is always empty".
    /// Reuses the lowest-ordinal closed row that hosts nothing (closing a
    /// window unhosts everything, so every row a window was closed from
    /// qualifies), else creates one. Marks it open before returning.
    func claimEmptyWindow() -> WindowID {
        if let record = windows.first(where: { !openWindowIDs.contains($0.id) && hostedWorkstreams(in: $0.id).isEmpty }) {
            openWindowIDs.insert(record.id)
            return record.id
        }
        return createAndOpenWindow()
    }

    /// `preferred` is the value SwiftUI handed back in the binding. Returns
    /// `preferred` when it names a real, not-currently-open row (marking it
    /// open), including an empty row. Otherwise (nil, a row that does not
    /// exist - row W4 - or a row already open in another window - row W5),
    /// launch may prefer the first unopened row with actual hosting before
    /// falling through to `claimWindow()`.
    func adoptPresented(_ preferred: WindowID?, preferringHostedWindow: Bool = false) -> WindowID {
        if let preferred, windows.contains(where: { $0.id == preferred }), !openWindowIDs.contains(preferred) {
            openWindowIDs.insert(preferred)
            return preferred
        }
        if preferringHostedWindow, let hosted = unopenedWindowsHostingWorkstreams().first {
            openWindowIDs.insert(hosted)
            return hosted
        }
        return claimWindow()
    }

    /// Row C16: a read-only registry, or a store that throws, still opens
    /// the window - it creates an in-memory-only row rather than refusing.
    private func createAndOpenWindow() -> WindowID {
        guard !isReadOnly else {
            let record = WindowRecord(ordinal: windows.count)
            windows.append(record)
            openWindowIDs.insert(record.id)
            lastSaveError = "could not create window: the window database is read-only"
            Log.store.error("WindowRegistry: createWindow refused, database is read-only")
            return record.id
        }
        do {
            let record = try store.createWindow()
            windows.append(record)
            openWindowIDs.insert(record.id)
            return record.id
        } catch {
            let record = WindowRecord(ordinal: windows.count)
            windows.append(record)
            openWindowIDs.insert(record.id)
            lastSaveError = "could not create window: \(error)"
            Log.store.error("WindowRegistry: createWindow failed: \(String(describing: error), privacy: .public)")
            return record.id
        }
    }

    /// Sets `isRestorable = false` (row C15), applies the saved frame
    /// (`setFrameUsingName` THEN `setFrameAutosaveName`, in that order - see
    /// `apple-native/macos-ui-gotchas.md`), clamps it onto a real screen
    /// (row C9), records the window as open, associates the real `NSWindow`
    /// with `id` (AM-2's `adoptedWindows`/`idsByWindowObject` tables - what
    /// the notification observers below resolve a bare `NSWindow` back to a
    /// `WindowID` through, since AppKit hands them only the window object,
    /// never our own id), and seeds keyness (AM-2 point 2).
    func adopt(_ window: NSWindow, as id: WindowID) {
        window.isRestorable = false

        let name = Self.frameAutosaveName(for: id)
        _ = window.setFrameUsingName(name)
        window.setFrameAutosaveName(name)

        let visibleFrames = NSScreen.screens.map(\.visibleFrame)
        let clamped = Self.clampedFrame(window.frame, into: visibleFrames)
        window.setFrame(clamped, display: true)

        // Order is load-bearing: `noteWindowBecameKey` (which `seedKeyness`
        // may route through) is membership-guarded on `openWindowIDs`.
        openWindowIDs.insert(id)

        adoptedWindows[id] = WeakWindowBox(window)
        idsByWindowObject[ObjectIdentifier(window)] = id

        seedKeyness(id: id, isKeyNow: window.isKeyWindow)
    }

    /// Derived, never stored (plan correction 2.6):
    /// `"Flightdeck.window.<lowercased-uuid>"`.
    static func frameAutosaveName(for id: WindowID) -> String {
        "Flightdeck.window.\(id.rawValue.uuidString.lowercased())"
    }

    /// Pure; the screen rects are a parameter so a test drives them (row
    /// W23) and the build host's display configuration never leaks in.
    /// A frame intersecting no rect in `visibleFrames` is re-placed inside
    /// the first one; a frame partly off is moved fully inside the rect it
    /// intersects most; a frame fully inside some rect is returned unchanged.
    /// An empty list returns `frame` unchanged - there is nothing to clamp
    /// against.
    static func clampedFrame(_ frame: NSRect, into visibleFrames: [NSRect]) -> NSRect {
        guard !visibleFrames.isEmpty else { return frame }
        if visibleFrames.contains(where: { $0.contains(frame) }) {
            return frame
        }

        // Pick the rect the frame overlaps most; when nothing overlaps at
        // all (every intersection area is zero), this deterministically
        // falls back to the FIRST rect in the list - never
        // `NSScreen.screens`' own ordering assumptions, since the list is
        // an injected parameter.
        var target = visibleFrames[0]
        var bestArea: CGFloat = -1
        for rect in visibleFrames {
            let intersection = rect.intersection(frame)
            let area = intersection.isNull ? 0 : intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                target = rect
            }
        }

        var x = frame.minX
        var y = frame.minY
        if x < target.minX { x = target.minX }
        if x + frame.width > target.maxX { x = target.maxX - frame.width }
        if y < target.minY { y = target.minY }
        if y + frame.height > target.maxY { y = target.maxY - frame.height }
        return NSRect(x: x, y: y, width: frame.width, height: frame.height)
    }

    // MARK: - Liveness and keyness (rows W9, W10, W11, C14)

    /// Ignored for an id not in `openWindowIDs` (row W10: a panel, a
    /// sheet's own window, an AppKit-internal window). AM-4: also writes
    /// `lastKeyWindowID`, which - unlike `keyWindowID` - is never cleared by
    /// a resign, so `frontmostWindowID` can still name the last window that
    /// was in front while the app itself is merely not active.
    func noteWindowBecameKey(_ id: WindowID) {
        guard openWindowIDs.contains(id) else { return }
        keyWindowID = id
        lastKeyWindowID = id
    }

    /// Clears `keyWindowID` only when the resigning window IS the key one -
    /// AppKit posts resign for the outgoing window and become for the
    /// incoming one in an order this registry must not depend on.
    func noteWindowResignedKey(_ id: WindowID) {
        if keyWindowID == id {
            keyWindowID = nil
        }
    }

    /// Row W9/C4: forgets the window's content size, unhosts every
    /// workstream it hosted (recording the shown one as
    /// `lastClosedHostedWorkstreamID`), removes it from `openWindowIDs`,
    /// and clears `keyWindowID` if it matches - on `willClose`, never on
    /// the next `didBecomeKey`, which may never arrive.
    ///
    /// Delegates to `closeWindow(_:)`, the same operation a menu-driven or
    /// programmatic close reaches - `willClose` is simply production's own
    /// route into it (`startObservingWindows()`'s observer).
    func noteWindowWillClose(_ id: WindowID) {
        closeWindow(id)
    }

    /// A pure comparison against `keyWindowID`.
    func isKeyWindow(_ id: WindowID) -> Bool {
        keyWindowID == id
    }

    // MARK: - Hosting (rows C2, C3, C4, C10)

    /// Moves, never duplicates: `hosting[workstreamID]` is one value. `nil`
    /// unhosts. Persists through the store unless read-only; the in-memory
    /// map is updated either way (row C16).
    /// Pane Actions slice 7: called after every hosting change (in memory,
    /// whether or not the write reached the store), so the workspace can
    /// re-apply the display profile of the window a workstream now sits in
    /// (row P15). One hook here rather than a call at each of the
    /// workspace's hosting sites, so no path that moves a workstream can
    /// forget it.
    @ObservationIgnored var onHostingChanged: (() -> Void)?

    /// Workstream Close slice C, SP-7: hosting into a real window (`id !=
    /// nil`) always clears the closed marker - the schema's `CHECK` makes
    /// "closed and hosted" impossible, so a hosting path that forgot this
    /// would fail the store write, not silently desynchronise.
    func host(workstream workstreamID: WorkstreamID, in id: WindowID?) {
        if let id {
            hosting[workstreamID] = id
            closedWorkstreams.remove(workstreamID)
        } else {
            hosting.removeValue(forKey: workstreamID)
        }
        defer { onHostingChanged?() }
        guard !isReadOnly else {
            lastSaveError = "could not host workstream: the window database is read-only"
            Log.store.error("WindowRegistry: host refused, database is read-only")
            return
        }
        do {
            try store.host(workstream: workstreamID, in: id)
        } catch {
            lastSaveError = "could not host workstream: \(error)"
            Log.store.error("WindowRegistry: host failed: \(String(describing: error), privacy: .public)")
        }
    }

    func isClosed(_ workstreamID: WorkstreamID) -> Bool {
        closedWorkstreams.contains(workstreamID)
    }

    /// Workstream Close slice C (plan section 4.3, SP-3): when `id` hosts
    /// `workstreamID`, unhosts it and marks it closed (in memory first,
    /// then one store write; read-only or a throwing store records
    /// `lastSaveError`, row C16's shape) and returns `true`; otherwise
    /// changes nothing and returns `false`.
    @discardableResult
    func closeWorkstream(_ workstreamID: WorkstreamID, in id: WindowID) -> Bool {
        guard hosting[workstreamID] == id else { return false }
        hosting.removeValue(forKey: workstreamID)
        closedWorkstreams.insert(workstreamID)
        defer { onHostingChanged?() }
        guard !isReadOnly else {
            lastSaveError = "could not close workstream: the window database is read-only"
            Log.store.error("WindowRegistry: closeWorkstream refused, database is read-only")
            return true
        }
        do {
            try store.closeWorkstream(workstreamID)
        } catch {
            lastSaveError = "could not close workstream: \(error)"
            Log.store.error("WindowRegistry: closeWorkstream failed: \(String(describing: error), privacy: .public)")
        }
        return true
    }

    /// Row C11: clears a lingering closed marker for a workstream about to
    /// be deleted, so an in-memory entry cannot survive past the row (whose
    /// `isClosed` column deletion already makes this true on disk).
    func forgetClosed(_ id: WorkstreamID) {
        closedWorkstreams.remove(id)
    }

    func window(hosting workstreamID: WorkstreamID) -> WindowID? {
        hosting[workstreamID]
    }

    /// In workstream-ordinal order is the CALLER's job (`PaneWorkspace`
    /// reads `workstreams.workstreams` and filters by this); this returns
    /// the hosted ids in no particular order.
    func hostedWorkstreams(in id: WindowID) -> [WorkstreamID] {
        hosting.filter { $0.value == id }.map(\.key)
    }

    /// C4: unhosts every workstream in the window and forgets its content
    /// size. **Contains no `closePane` call and never will** (S3.2).
    ///
    /// **Row AM-R15**: also prunes `id`'s entry from `adoptedWindows`/
    /// `idsByWindowObject` (AM-2's window-to-id resolution tables), so a
    /// closed window's NSWindow object no longer resolves - whether this is
    /// reached through the `windowWillClose` observer seam or called
    /// directly (every test in this suite that closes a window this way).
    func closeWindow(_ id: WindowID) {
        contentSizes.removeValue(forKey: id)
        presentationByWindow.removeValue(forKey: id)
        if keyWindowID == id {
            keyWindowID = nil
        }
        openWindowIDs.remove(id)
        adoptedWindows.removeValue(forKey: id)
        idsByWindowObject = idsByWindowObject.filter { $0.value != id }

        let hostedByThisWindow = hostedWorkstreams(in: id)
        guard !hostedByThisWindow.isEmpty else { return }

        // Quit is not a window close. AppKit posts `willClose` for every
        // open window during Cmd-Q, and unhosting here then persisted
        // `windowId = NULL` for every workstream, so the next launch's
        // adoption found an empty row and `reopenTarget()` hosted one
        // workstream instead of the window's whole set. The session-only
        // state above is still dropped; the persisted hosting is left for
        // the next launch's adoption to pick back up.
        guard !isApplicationTerminating else {
            Log.ui.notice("WindowRegistry: window closed during quit; kept \(hostedByThisWindow.count, privacy: .public) workstream(s) hosted for relaunch")
            return
        }

        let selected = windows.first(where: { $0.id == id })?.selectedWorkstreamId
        let target: WorkstreamID
        if let selected, hostedByThisWindow.contains(selected) {
            target = selected
        } else {
            target = hostedByThisWindow[0]
        }
        lastClosedHostedWorkstreamID = target

        for workstreamID in hostedByThisWindow {
            host(workstream: workstreamID, in: nil)
        }
    }

    /// Set once the app has committed to quitting, and never cleared: the
    /// process exits after it. Read only by `closeWindow(_:)`, which then
    /// keeps a closing window's persisted hosting instead of unhosting it.
    @ObservationIgnored
    private(set) var isApplicationTerminating = false

    /// Called from `FlightdeckAppDelegate.applicationShouldTerminate(_:)`,
    /// ahead of the `willClose` notifications AppKit posts while quitting.
    func beginApplicationTermination() {
        isApplicationTerminating = true
    }

    /// Row C12: the per-window content-size map's one writer.
    func noteContentSize(_ size: CGSize, for id: WindowID) {
        contentSizes[id] = size
    }

    /// Row F9/W15: clears the reopen chooser's last-closed pointer when the
    /// workstream it names is deleted - a no-op if `id` is not currently
    /// the recorded value.
    func forgetLastClosedHostedWorkstream(_ id: WorkstreamID) {
        if lastClosedHostedWorkstreamID == id {
            lastClosedHostedWorkstreamID = nil
        }
    }

    // MARK: - Per-workstream selection (plan correction 2.4, property S3.11)

    func setSelectedWorkstream(windowID: WindowID, to workstreamID: WorkstreamID?) {
        if let index = windows.firstIndex(where: { $0.id == windowID }) {
            windows[index].selectedWorkstreamId = workstreamID
        }
        guard !isReadOnly else {
            lastSaveError = "could not update window: the window database is read-only"
            Log.store.error("WindowRegistry: setSelectedWorkstream refused, database is read-only")
            return
        }
        do {
            try store.setSelectedWorkstream(windowID: windowID, to: workstreamID)
        } catch {
            lastSaveError = "could not update window: \(error)"
            Log.store.error("WindowRegistry: setSelectedWorkstream failed: \(String(describing: error), privacy: .public)")
        }
    }

    func setSelectedPane(inWorkstream workstreamID: WorkstreamID, to paneID: PaneID?) {
        if let paneID {
            selectedPaneByWorkstream[workstreamID] = paneID
        } else {
            selectedPaneByWorkstream.removeValue(forKey: workstreamID)
        }
        guard !isReadOnly else {
            lastSaveError = "could not save pane selection: the window database is read-only"
            Log.store.error("WindowRegistry: setSelectedPane refused, database is read-only")
            return
        }
        do {
            try store.setSelectedPane(inWorkstream: workstreamID, to: paneID)
        } catch {
            lastSaveError = "could not save pane selection: \(error)"
            Log.store.error("WindowRegistry: setSelectedPane failed: \(String(describing: error), privacy: .public)")
        }
    }

    func selectedPane(inWorkstream workstreamID: WorkstreamID) -> PaneID? {
        selectedPaneByWorkstream[workstreamID]
    }

    // MARK: - Per-window presentation (P5.3 Amendment 2, A2-1)

    /// The presentation state of `id`, or a default-constructed value for
    /// an id that never adopted or has closed (row A2-R18) - never an
    /// Optional, so no call site grows a nil-handling branch.
    func presentation(inWindow id: WindowID) -> WindowPresentation {
        presentationByWindow[id] ?? WindowPresentation()
    }

    /// Row A2-R20: session-only state, never persisted - no store call, so
    /// a read-only registry still takes the write in memory (R11's
    /// fail-closed rule is about STORE writes; there is none here).
    ///
    /// P5.3 Amendment 3, A3-1 point 5: every mutator below is guarded on
    /// `openWindowIDs.contains(id)` - `presentationByWindow[id, default:]`
    /// inserts for ANY id, so an unguarded write for a closed window (row
    /// A3-R8) or a window that never adopted (row A3-R9) grew the map with
    /// nothing to prune it. `presentationByWindow.count <=
    /// openWindowIDs.count` is the bound this guard makes real, together
    /// with the existing prune in `closeWindow(_:)`; A2-R19's "bounded by
    /// the `WindowID` space" was never a bound.
    func setProjectChooserPresented(inWindow id: WindowID, to isPresented: Bool) {
        guard openWindowIDs.contains(id) else { return }
        presentationByWindow[id, default: WindowPresentation()].isProjectChooserPresented = isPresented
    }

    func setProjectChooserTarget(inWindow id: WindowID, to workstreamID: WorkstreamID?) {
        guard openWindowIDs.contains(id) else { return }
        presentationByWindow[id, default: WindowPresentation()].projectChooserTargetWorkstreamID = workstreamID
    }

    func setNewWorktreeSheetPresented(inWindow id: WindowID, to isPresented: Bool) {
        guard openWindowIDs.contains(id) else { return }
        presentationByWindow[id, default: WindowPresentation()].isNewWorktreeSheetPresented = isPresented
    }

    /// Slice B (rows B1-B4): the new-worktree sheet's target workstream,
    /// guarded on `openWindowIDs` like every sibling here (row B4).
    func setNewWorktreeSheetTarget(inWindow id: WindowID, to workstreamID: WorkstreamID?) {
        guard openWindowIDs.contains(id) else { return }
        presentationByWindow[id, default: WindowPresentation()].newWorktreeSheetTargetWorkstreamID = workstreamID
    }

    func setWorktreesSheetPresented(inWindow id: WindowID, to isPresented: Bool) {
        guard openWindowIDs.contains(id) else { return }
        presentationByWindow[id, default: WindowPresentation()].isWorktreesSheetPresented = isPresented
    }

    /// Pane Actions slice 2 (row H15, property SP-H7): same guard as every
    /// mutator above - a notice for a window that has already closed is
    /// never stored, so `presentationByWindow.count <= openWindowIDs.count`
    /// stays true.
    func setPaneActionNotice(inWindow id: WindowID, to message: String?) {
        guard openWindowIDs.contains(id) else { return }
        presentationByWindow[id, default: WindowPresentation()].paneActionNotice = message
    }

    // MARK: - Attention surface (rows F3', W12)

    /// "At least one window is OPEN", independent of hosting (plan
    /// correction 2.3): `ConsoleRootView.compactHeader` (formerly
    /// `statusBar`) renders the global needs-you count regardless of what
    /// its window hosts.
    var anyAttentionSurfaceExists: Bool {
        !openWindowIDs.isEmpty
    }

    // MARK: - Observers (the injection point, plan correction 2.7)

    /// Installs the `didBecomeKey`/`didResignKey`/`willClose` observers that
    /// are the ONLY production writers of `keyWindowID`. Production calls
    /// this from `PaneWorkspace.bootstrap()`; no test ever does - this is
    /// what leaves `keyWindowID` test-writable through the three `note...`
    /// methods above (there is no fixture in this suite for this method
    /// itself; under `xcodebuild test` there is no real key window).
    ///
    /// Three one-line delegations to `windowDidBecomeKey`/`windowDidResignKey`/
    /// `windowWillClose` (AM-2 point 3), which resolve the notification's
    /// `NSWindow` back to a `WindowID` through `idsByWindowObject`, written
    /// only by `adopt(_:as:)`. NOT `NSApp.keyWindow` - `WindowKeynessSourceScanTests`
    /// allows this file, and only this file, to read AppKit's own key-window
    /// state, and even here the read is the notification's own `object`,
    /// never a fresh poll of `NSApp`.
    ///
    /// AM-2 point 4: ends with a one-shot sweep of `NSApp.windows` for an
    /// already-key window this registry has never been told about - closes
    /// the gap between a window adopting and these observers being
    /// installed. Filtered to `openWindowIDs`, which is what makes this safe
    /// against `NSApp.windows` transiently counting a closing window (the
    /// settle addendum's finding A): a closing window has already left
    /// `openWindowIDs` by the time `willClose` runs.
    func startObservingWindows() {
        let center = NotificationCenter.default
        let becomeKey = center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow else { return }
                self?.windowDidBecomeKey(window)
            }
        }
        let resignKey = center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow else { return }
                self?.windowDidResignKey(window)
            }
        }
        let willClose = center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow else { return }
                self?.windowWillClose(window)
            }
        }
        windowObservers = [becomeKey, resignKey, willClose]

        for window in NSApp.windows {
            guard window.isKeyWindow, let id = idsByWindowObject[ObjectIdentifier(window)], openWindowIDs.contains(id) else { continue }
            seedKeyness(id: id, isKeyNow: true)
        }
    }

    // MARK: - AM-2: window-to-id resolution (the identifier round trip's replacement)

    /// A weak reference to a real, adopted `NSWindow`, keyed by `WindowID`
    /// in `adoptedWindows`. `NSWindow`'s own `identifier` property is never
    /// written by this file (AM-2 point 1, row AM-R16): it may be a
    /// property SwiftUI owns for its own window management, and this table
    /// resolves a bare `NSWindow` back to a `WindowID` without touching it.
    private final class WeakWindowBox {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    /// Written only by `adopt(_:as:)`; pruned by `closeWindow(_:)` and by
    /// `pruneDeallocatedWindowEntries()`.
    @ObservationIgnored
    private var adoptedWindows: [WindowID: WeakWindowBox] = [:]

    /// The reverse index `windowDidBecomeKey`/`windowDidResignKey`/
    /// `windowWillClose` resolve a notification's `NSWindow` through.
    @ObservationIgnored
    private var idsByWindowObject: [ObjectIdentifier: WindowID] = [:]

    /// Row AM-R15: an `NSWindow` can deallocate without ever going through
    /// `closeWindow(_:)`; `ObjectIdentifier` is a pointer value, so a LATER
    /// window allocated at the same address would otherwise resolve to the
    /// stale id. Called at the top of every observer dispatch, before
    /// resolving, so a dealloc'd entry can never be mistaken for a live one.
    private func pruneDeallocatedWindowEntries() {
        let staleIDs = adoptedWindows.filter { $0.value.window == nil }.map(\.key)
        guard !staleIDs.isEmpty else { return }
        for windowID in staleIDs {
            adoptedWindows.removeValue(forKey: windowID)
        }
        let staleSet = Set(staleIDs)
        idsByWindowObject = idsByWindowObject.filter { !staleSet.contains($0.value) }
    }

    private func resolvedWindowID(for window: NSWindow) -> WindowID? {
        pruneDeallocatedWindowEntries()
        guard let id = idsByWindowObject[ObjectIdentifier(window)], openWindowIDs.contains(id) else { return nil }
        return id
    }

    /// AM-2 point 2: the one keyness seed both `adopt(_:as:)` and
    /// `raiseWindow(_:)` route through - sets keyness when `isKeyNow`, and
    /// ALSO when `keyWindowID == nil` (the presumption that the first
    /// window to adopt, or the window being raised with nothing currently
    /// known to be key, is in front until the OS says otherwise). Both arms
    /// route through `noteWindowBecameKey(_:)`, so there is still exactly
    /// one writer of `keyWindowID`.
    func seedKeyness(id: WindowID, isKeyNow: Bool) {
        guard isKeyNow || keyWindowID == nil else { return }
        noteWindowBecameKey(id)
    }

    /// AM-2 point 3: the extracted `didBecomeKey` observer body. Resolves
    /// `window` through `idsByWindowObject`; the membership guard inside
    /// `resolvedWindowID(for:)` covers EVERYTHING below, not only the state
    /// write (row AM-R13) - a window that was adopted and has since closed
    /// neither writes state, fires the callback, nor touches
    /// `isRestorable`. Also clears `isRestorable` again (row C15's second
    /// site, restored): AppKit re-marks a window restorable after launch
    /// (spike F6), so this must run every time a window becomes key, not
    /// only at adoption.
    func windowDidBecomeKey(_ window: NSWindow) {
        guard let id = resolvedWindowID(for: window) else { return }
        noteWindowBecameKey(id)
        onWindowBecameKey?(id)
        window.isRestorable = false
    }

    /// AM-2 point 3: the extracted `didResignKey` observer body.
    func windowDidResignKey(_ window: NSWindow) {
        guard let id = resolvedWindowID(for: window) else { return }
        noteWindowResignedKey(id)
    }

    /// AM-2 point 3: the extracted `willClose` observer body - production's
    /// own route into `noteWindowWillClose(_:)`/`closeWindow(_:)`, which is
    /// what actually prunes `adoptedWindows`/`idsByWindowObject` for `id`
    /// (row AM-R15). Resolved BEFORE delegating (not membership-gated on
    /// `openWindowIDs` beyond that resolution): `closeWindow` is idempotent
    /// for an id already out of `openWindowIDs`, so there is nothing this
    /// guard needs to add beyond "the window is a real, adopted one".
    func windowWillClose(_ window: NSWindow) {
        pruneDeallocatedWindowEntries()
        guard let id = idsByWindowObject[ObjectIdentifier(window)] else { return }
        noteWindowWillClose(id)
    }

    // MARK: - AM-4: the frontmost window and raising it

    /// Written only by `noteWindowBecameKey`, never cleared by a resign -
    /// what lets `frontmostWindowID` still name the last window that was in
    /// front while the app itself is merely not active.
    private(set) var lastKeyWindowID: WindowID?

    /// `keyWindowID`, else `lastKeyWindowID` if it is still open, else the
    /// lowest-ordinal open window (`windows` stays in ascending-ordinal
    /// order by construction: `load()` orders by `(ordinal, id)` and
    /// `createAndOpenWindow` always appends the next ordinal). `nil` if and
    /// only if `openWindowIDs.isEmpty` (property AM-P10).
    var frontmostWindowID: WindowID? {
        if let keyWindowID { return keyWindowID }
        if let lastKeyWindowID, openWindowIDs.contains(lastKeyWindowID) { return lastKeyWindowID }
        return windows.first(where: { openWindowIDs.contains($0.id) })?.id
    }

    /// AM-4: records the DECISION to raise `id` (`lastRaisedWindowID`,
    /// diagnostic only - no control flow reads it) unconditionally, then -
    /// **gated on actually resolving a real, retained `NSWindow`** - hands
    /// the window to `windowRaiser` (production: `NSApp.activate()` and
    /// `window.makeKeyAndOrderFront(nil)`), and seeds keyness so the
    /// discharge that follows is deterministic rather than dependent on
    /// whether `didBecomeKey` has been delivered yet. Under the test host
    /// nothing resolves unless a test `adopt(_:as:)`-ed a real `NSWindow`
    /// (a `claimWindow()`-ed row alone never does), so the activation never
    /// reaches AppKit during a test run - this gate is what makes that
    /// true, and reversing it (activating regardless of resolution) would
    /// activate the developer's own Mac mid test run. Pinned by
    /// `WindowRegistryAmendmentTests` through the injected raiser and by
    /// `WindowRaiseActivationScanTests` for a bare `NSApp.activate()`.
    func raiseWindow(_ id: WindowID) {
        lastRaisedWindowID = id
        guard let window = adoptedWindows[id]?.window else { return }
        windowRaiser(window)
        seedKeyness(id: id, isKeyNow: window.isKeyWindow)
    }

    /// Diagnostic: no control flow reads it, mirroring the discharge
    /// ledger's own discipline (P5.1).
    private(set) var lastRaisedWindowID: WindowID?
}
