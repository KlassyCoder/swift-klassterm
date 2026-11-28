import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 `WindowRegistry` over `FakeWindowStore`: adoption (rows W2, W3, W4,
/// W5, C7, W30), keyness (rows W9, W10, C14), frame clamping (rows C9, W23),
/// the real-`NSWindow` adopt (row C15), the read-only shape (rows C16, W19),
/// hosting as a move (row C3, property S3.1's runnable companion), and the
/// derived autosave name (plan correction 2.6).
///
/// Every expected id below is the id the FIXTURE minted or seeded, never a
/// value read back from the registry and compared against itself.
///
/// `@MainActor` explicitly: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` is
/// set on the app target only, and `WindowRegistry` is main-actor isolated.
@MainActor
@Suite("WindowRegistry (P5.3)")
struct WindowRegistryTests {

    /// `store` is `FakeWindowStore?` rather than a non-optional default
    /// VALUE - the same isolation trap documented throughout this codebase:
    /// a default ARGUMENT expression constructing a main-actor type is
    /// type-checked outside this function's own isolation. Built in the
    /// body instead.
    private func makeRegistry(store: FakeWindowStore? = nil, isReadOnly: Bool = false) -> (registry: WindowRegistry, store: FakeWindowStore) {
        let resolved = store ?? FakeWindowStore()
        let registry = WindowRegistry(store: resolved, isReadOnly: isReadOnly)
        registry.load()
        return (registry, resolved)
    }

    // MARK: - Rows W2 and W3: adoption claims persisted rows, lowest ordinal first, and cannot interleave

    /// **Rows W2 and W3, the race fixture (plan section 8).** Two persisted
    /// rows, seeded OUT of ordinal order so ordinal rather than insertion
    /// order decides; `claimWindow()` twice in ONE synchronous turn with no
    /// `await` between the calls - production's two adoptions are two
    /// `.task` bodies on the main actor and cannot interleave either, so an
    /// inserted `await` would build a state production never presents and
    /// test a different function. Both claims are the persisted rows
    /// (lowest ordinal first), distinct, both open, no third row created.
    ///
    /// Production edit that makes it fail: `claimWindow()` creating a fresh
    /// row instead of reusing a persisted one (`a`/`b` are not the seeded
    /// ids; `store.windows.count` reads 3, `createWindowCallCount` 1); or
    /// not recording the claim in `openWindowIDs` before returning (the
    /// second claim returns `first.id` again, `a == b`).
    @Test func claimingTwiceInOneTurnHandsOutBothPersistedRowsLowestOrdinalFirstAndCreatesNoThird() throws {
        let store = FakeWindowStore()
        let second = store.seedWindow(ordinal: 1)
        let first = store.seedWindow(ordinal: 0)
        let (registry, _) = makeRegistry(store: store)
        try #require(registry.windows.map(\.id) == [first.id, second.id], "premise: load() did not order the persisted rows by ordinal")
        try #require(registry.openWindowIDs.isEmpty, "premise: nothing is open before the first claim")

        let a = registry.claimWindow()
        let b = registry.claimWindow()

        #expect(a == first.id, "the first claim is not the lowest-ordinal persisted row")
        #expect(b == second.id, "the second claim is not the next persisted row")
        #expect(a != b)
        #expect(registry.openWindowIDs == [a, b])
        #expect(store.windows.count == 2, "a claim created a row while persisted rows were still unclaimed")
        #expect(store.createWindowCallCount == 0)
    }

    /// **Row W2, the create arm.** With no persisted row at all, a claim
    /// creates exactly one row (ordinal 0), records it open, and the
    /// registry's own list reflects it. Production edit that makes it
    /// fail: return a fresh `WindowID()` without persisting it
    /// (`store.windows` stays empty).
    @Test func claimingWithNoPersistedRowCreatesOneAndMarksItOpen() throws {
        let (registry, store) = makeRegistry()
        try #require(store.windows.isEmpty, "premise: the store starts empty")

        let id = registry.claimWindow()

        #expect(store.createWindowCallCount == 1)
        #expect(store.windows.count == 1)
        #expect(store.windows.first?.id == id, "the claimed id is not the row that was created")
        #expect(store.windows.first?.ordinal == 0)
        #expect(registry.windows.map(\.id) == [id])
        #expect(registry.openWindowIDs == [id])
    }

    // MARK: - Row C7: a relaunch with persisted rows

    /// **Row C7.** At relaunch the launch window presents `nil` (settle
    /// S0.1, measured); `adoptPresented(nil)` must hand it the
    /// lowest-ordinal persisted row, in the order `load()` established. The
    /// second row is what the restore opens through `openWindow(id:value:)`
    /// - view-side, and not driven here (`restoreWindows()` is not a named
    /// signature; see the report). Production edit that makes it fail:
    /// `adoptPresented(nil)` creating a new row rather than falling through
    /// to `claimWindow()` (the id is neither seeded row).
    @Test func aLaunchWindowPresentingNilAdoptsTheLowestOrdinalPersistedRow() throws {
        let store = FakeWindowStore()
        let later = store.seedWindow(ordinal: 3)
        let earliest = store.seedWindow(ordinal: 1)
        let (registry, _) = makeRegistry(store: store)
        try #require(registry.windows.map(\.ordinal) == [1, 3], "premise: load() did not order by ordinal")

        let adopted = registry.adoptPresented(nil)

        #expect(adopted == earliest.id)
        #expect(adopted != later.id)
        #expect(registry.openWindowIDs == [earliest.id])
        #expect(store.windows.count == 2)
    }

    // MARK: - Row W4: a presented id naming no row

    /// **Row W4 (and W21, the second parser's failure shape).** A presented
    /// `WindowID` SwiftUI restored that names no `window` row is treated as
    /// nil: it re-adopts under a freshly created row, and NEVER creates a
    /// row under the foreign id. Production edit that makes it fail: trust
    /// the binding and return `preferred` as-is (`adopted == foreign`,
    /// `store.windows` empty); or create the row WITH the foreign id
    /// (`store.windows.first?.id == foreign`).
    @Test func aPresentedIDNamingNoRowReAdoptsUnderAFreshRowNeverUnderTheForeignID() throws {
        let (registry, store) = makeRegistry()
        let foreign = WindowID()
        try #require(store.windows.isEmpty, "premise: the store has no row for the foreign id to collide with")

        let adopted = registry.adoptPresented(foreign)

        #expect(adopted != foreign, "the registry trusted a presented id that names no row")
        #expect(store.windows.count == 1)
        #expect(store.windows.first?.id == adopted)
        #expect(!store.windows.contains(where: { $0.id == foreign }), "a row was created under the foreign id")
        #expect(registry.openWindowIDs == [adopted])
    }

    /// **The permit paired with W4's refusal.** A presented id that names a
    /// real, not-currently-open row IS adopted as-is - the binding round
    /// trip settle S0.3 measured is trusted when it is trustworthy.
    /// Production edit that makes it fail: always fall through to
    /// `claimWindow()` regardless of `preferred` (with one seeded row that
    /// happens to also be the lowest ordinal this would still pass, so a
    /// SECOND, lower-ordinal row is seeded to make the two paths
    /// distinguishable: `claimWindow()` would return `decoy`, not `row`).
    @Test func aPresentedIDNamingAPersistedClosedRowIsAdoptedAsIs() throws {
        let store = FakeWindowStore()
        let decoy = store.seedWindow(ordinal: 0)
        let row = store.seedWindow(ordinal: 1)
        let (registry, _) = makeRegistry(store: store)
        try #require(registry.windows.count == 2)

        let adopted = registry.adoptPresented(row.id)

        #expect(adopted == row.id)
        #expect(adopted != decoy.id, "adoptPresented ignored a valid presented id and claimed the lowest ordinal instead")
        #expect(registry.openWindowIDs == [row.id])
        #expect(store.windows.count == 2)
    }

    // MARK: - Row W5: two windows presenting the same id

    /// **Row W5 (Rule 1's guard at the window layer).** An id already in
    /// `openWindowIDs` presented a second time re-adopts under a DIFFERENT
    /// id rather than letting two windows render the same panes.
    /// Production edit that makes it fail: drop the open-id check in
    /// `adoptPresented` (`second == first`, `openWindowIDs.count` stays 1).
    @Test func aPresentedIDAlreadyOpenIsReAdoptedUnderADifferentID() throws {
        let (registry, store) = makeRegistry()
        let first = registry.claimWindow()
        try #require(registry.openWindowIDs == [first], "premise: the first window is open")

        let second = registry.adoptPresented(first)

        #expect(second != first, "the same id was handed to a second window")
        #expect(registry.openWindowIDs == [first, second])
        #expect(store.windows.count == 2)
    }

    // MARK: - Rows W9, W10, C14: the one key-window fact

    /// **Row W10 and the permit beside it.** `noteWindowBecameKey` for an id
    /// not in `openWindowIDs` (a panel, a sheet's own window) is ignored;
    /// for an adopted id it is recorded, and `isKeyWindow(_:)` is a pure
    /// comparison against it. Production edit that makes it fail: drop the
    /// membership guard (`keyWindowID` becomes the unknown id); make
    /// `isKeyWindow` read anything but `keyWindowID`.
    @Test func becameKeyIsRecordedForAnAdoptedWindowAndIgnoredForAnUnknownOne() throws {
        let (registry, _) = makeRegistry()
        let a = registry.claimWindow()
        let b = registry.claimWindow()
        try #require(registry.keyWindowID == nil, "premise: under the test host nothing is key until a test says so")

        registry.noteWindowBecameKey(a)
        #expect(registry.keyWindowID == a)
        #expect(registry.isKeyWindow(a))
        #expect(!registry.isKeyWindow(b))

        registry.noteWindowBecameKey(WindowID())
        #expect(registry.keyWindowID == a, "an unadopted id took keyness")

        registry.noteWindowBecameKey(b)
        #expect(registry.keyWindowID == b)
        #expect(!registry.isKeyWindow(a))
        #expect(registry.isKeyWindow(b))
    }

    /// `noteWindowResignedKey` clears `keyWindowID` only when the resigning
    /// window IS the key one - AppKit posts resign for the outgoing window
    /// and become for the incoming one in an order this registry must not
    /// depend on. Production edit that makes it fail: clear
    /// unconditionally (a stale resign for `a` clears `b`'s keyness).
    @Test func resignedKeyClearsOnlyTheMatchingWindow() throws {
        let (registry, _) = makeRegistry()
        let a = registry.claimWindow()
        let b = registry.claimWindow()
        registry.noteWindowBecameKey(a)
        try #require(registry.keyWindowID == a)

        registry.noteWindowResignedKey(a)
        #expect(registry.keyWindowID == nil)

        registry.noteWindowBecameKey(b)
        registry.noteWindowResignedKey(a)
        #expect(registry.keyWindowID == b, "a resign for a window that is not key cleared the key window")
    }

    /// **Row W9, the registry half** (the raise-survives half is
    /// `PaneWorkspaceWindowTests`). `willClose` clears `keyWindowID` when
    /// it matches - on `willClose`, not on a later `didBecomeKey` that may
    /// never arrive - removes the window from `openWindowIDs`, and leaves
    /// another window's keyness alone. Production edit that makes it fail:
    /// leave `keyWindowID` for the next `didBecomeKey` to overwrite (reads
    /// `a` after the close); remove from `openWindowIDs` unconditionally
    /// (a stale close for `a` evicts `b`).
    @Test func willCloseClearsTheKeyWindowIDAndForgetsTheWindowWithoutTouchingAnother() throws {
        let (registry, _) = makeRegistry()
        let a = registry.claimWindow()
        let b = registry.claimWindow()
        registry.noteWindowBecameKey(a)
        try #require(registry.keyWindowID == a, "premise: a is key")
        try #require(registry.openWindowIDs == [a, b])

        registry.noteWindowWillClose(a)

        #expect(registry.keyWindowID == nil, "the closing key window stayed key")
        #expect(registry.openWindowIDs == [b])

        registry.noteWindowBecameKey(b)
        registry.noteWindowWillClose(a)
        #expect(registry.keyWindowID == b, "a stale close for a cleared b's keyness")
        #expect(registry.openWindowIDs == [b])
    }

    // MARK: - Row C3: hosting is a move, never a duplicate

    /// **Row C3, property S3.1's runnable companion.** Hosting W in A and
    /// then in B moves it: `window(hosting: W)` is `b`, A hosts nothing,
    /// the store holds ONE hosting for W. Production edit that makes it
    /// fail: append to a per-window list instead of writing the one map
    /// entry (`hostedWorkstreams(in: a)` still contains W).
    @Test func hostingAWorkstreamInASecondWindowMovesItAndLeavesTheFirstEmpty() throws {
        let (registry, store) = makeRegistry()
        let a = registry.claimWindow()
        let b = registry.claimWindow()
        let w = WorkstreamID()

        registry.host(workstream: w, in: a)
        try #require(registry.window(hosting: w) == a, "premise: the first host took")
        try #require(registry.hostedWorkstreams(in: a) == [w])

        registry.host(workstream: w, in: b)

        #expect(registry.window(hosting: w) == b)
        #expect(registry.hostedWorkstreams(in: a).isEmpty, "the workstream is still hosted by the first window: a duplicate, not a move")
        #expect(registry.hostedWorkstreams(in: b) == [w])
        #expect(store.hosting == [w: b])
    }

    /// The unhost arm: `host(workstream:in: nil)` forgets the hosting in
    /// memory and in the store. Production edit that makes it fail: treat
    /// `nil` as a no-op.
    @Test func hostingInNilUnhosts() throws {
        let (registry, store) = makeRegistry()
        let a = registry.claimWindow()
        let w = WorkstreamID()
        registry.host(workstream: w, in: a)
        try #require(registry.window(hosting: w) == a)

        registry.host(workstream: w, in: nil)

        #expect(registry.window(hosting: w) == nil)
        #expect(registry.hostedWorkstreams(in: a).isEmpty)
        #expect(store.hosting[w] == nil)
    }

    // MARK: - Rows C16 and W19: read-only never refuses a window

    /// **Row C16.** A read-only registry still adopts, still hosts in
    /// memory, still forgets on close (row W19), skips every persist, and
    /// names the skipped persist in `lastSaveError` - the same fail-open
    /// shape as hook config: never refuse to open a window because the
    /// layout cannot be saved. Nothing throws. Production edit that makes
    /// it fail: `guard !isReadOnly else { return }` at the top of
    /// `claimWindow`/`host` (the window never opens, `openWindowIDs` stays
    /// empty); or persist despite read-only (`createWindowCallCount` reads
    /// 1).
    @Test func aReadOnlyRegistryStillAdoptsAndHostsInMemoryAndNamesTheSkippedPersist() throws {
        let (registry, store) = makeRegistry(isReadOnly: true)
        try #require(registry.isReadOnly)

        let a = registry.claimWindow()
        #expect(registry.openWindowIDs == [a], "a read-only registry refused to open a window")
        #expect(store.createWindowCallCount == 0, "a read-only registry persisted a row")
        #expect(registry.lastSaveError != nil, "the skipped persist was not named")

        let w = WorkstreamID()
        registry.host(workstream: w, in: a)
        #expect(registry.window(hosting: w) == a, "a read-only registry refused to host in memory")
        #expect(store.hosting.isEmpty, "a read-only registry persisted a hosting")

        registry.noteWindowBecameKey(a)
        #expect(registry.keyWindowID == a)

        // Row W19: closing still forgets the hosting for this run.
        registry.closeWindow(a)
        #expect(registry.window(hosting: w) == nil, "a read-only close did not forget the hosting in memory")
        #expect(!registry.openWindowIDs.contains(a))
        #expect(registry.lastClosedHostedWorkstreamID == w)
        #expect(registry.isReadOnly, "read-only never loosens")
    }

    /// A store that THROWS (not merely read-only) gets the same treatment:
    /// the window still opens and hosts in memory, the error lands in
    /// `lastSaveError`, and nothing propagates. Production edit that makes
    /// it fail: let the throw abort the claim (no id recorded open).
    @Test func aThrowingStoreStillOpensAndHostsInMemoryAndRecordsTheError() throws {
        let store = FakeWindowStore()
        store.createWindowError = StubStoreError("disk full")
        store.hostError = StubStoreError("disk full")
        let (registry, _) = makeRegistry(store: store)

        let a = registry.claimWindow()
        #expect(registry.openWindowIDs == [a])
        #expect(registry.lastSaveError?.contains("disk full") == true)

        let w = WorkstreamID()
        registry.host(workstream: w, in: a)
        #expect(registry.window(hosting: w) == a)
        #expect(store.hosting.isEmpty)
    }

    // MARK: - Row W30: rows count windows open simultaneously, not windows ever opened

    /// **Row W30.** Two windows, each hosting something, closed and then
    /// one reopened: the row count stays 2 and the reopened window is the
    /// lowest-ordinal closed row, not a third. Both windows host a
    /// workstream so this pins the "row is kept" arm unambiguously; the
    /// "hosted nothing and never persisted a frame" deletion arm is not
    /// pinned here (see the report). Production edit that makes it fail:
    /// `claimWindow()` always creating (`store.windows.count` reads 3,
    /// `c` is neither `a` nor `b`).
    @Test func closedWindowsRowsAreReusedByTheNextClaimSoRowsCountWindowsOpenSimultaneously() throws {
        let (registry, store) = makeRegistry()
        let a = registry.claimWindow()
        let b = registry.claimWindow()
        registry.host(workstream: WorkstreamID(), in: a)
        registry.host(workstream: WorkstreamID(), in: b)
        try #require(store.windows.count == 2, "premise: two rows after two claims")
        try #require(registry.openWindowIDs == [a, b])

        registry.closeWindow(a)
        registry.closeWindow(b)
        #expect(registry.openWindowIDs.isEmpty)
        #expect(store.windows.count == 2, "closing deleted a row that hosted a workstream")

        let c = registry.claimWindow()

        #expect(c == a, "the reopened window is not the lowest-ordinal closed row")
        #expect(store.windows.count == 2, "reopening created a third row")
        #expect(store.createWindowCallCount == 2)
        #expect(registry.openWindowIDs == [c])
    }

    // MARK: - Row C15: adopting a real NSWindow

    /// **Row C15.** `adopt(_:as:)` against a real `NSWindow` constructed
    /// here sets `isRestorable = false` (from the `true` a post-launch
    /// window starts with, spike F6 - set explicitly as the fixture's
    /// pre-state so the flip is observable), assigns the derived autosave
    /// name, and records the window open. The `didBecomeKey` backstop
    /// observer has no fixture here and is named as such. The autosave name
    /// AppKit writes into the real `UserDefaults.standard` (the app's own
    /// domain under the test host) is removed again in `defer`.
    ///
    /// Production edit that makes it fail: drop `window.isRestorable =
    /// false` from `adopt` (reads `true`); drop the `openWindowIDs` insert;
    /// skip `setFrameAutosaveName` (reads `""`).
    @Test func adoptingARealWindowTurnsOffRestorationAssignsTheAutosaveNameAndRecordsItOpen() throws {
        let (registry, _) = makeRegistry()
        let id = WindowID()
        let name = WindowRegistry.frameAutosaveName(for: id)
        try #require(!name.isEmpty, "premise: frameAutosaveName(for:) must derive a non-empty name, or the autosave assertion below is vacuous")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        // Never shown, never closed by AppKit: hold it for the test's own
        // lifetime and let ARC release it (`macos-ui-gotchas.md`'s
        // `NSWindow` double-free rule).
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        defer {
            _ = window.setFrameAutosaveName("")
            NSWindow.removeFrame(usingName: name)
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame \(name)")
        }
        try #require(window.isRestorable, "premise: the pre-adopt window is restorable, the state spike F6 measured")

        registry.adopt(window, as: id)

        #expect(!window.isRestorable, "adopt left state restoration on")
        #expect(window.frameAutosaveName == name, "adopt did not assign the derived autosave name")
        #expect(registry.openWindowIDs.contains(id), "adopt did not record the window open")
    }

    /// **Plan correction 2.6.** The autosave name is DERIVED from the id
    /// (`"Flightdeck.window.<lowercased-uuid>"`), never stored - the
    /// expected string is spelled out from a fixed UUID, not read back from
    /// the function. Production edit that makes it fail: any other
    /// spelling; uppercase; a stored column.
    @Test func frameAutosaveNameIsDerivedFromTheLowercasedID() throws {
        let uuid = try #require(UUID(uuidString: "F4BFFFF5-1234-4ABC-8DEF-0123456789AB"))
        let id = WindowID(uuid)

        #expect(WindowRegistry.frameAutosaveName(for: id) == "Flightdeck.window.f4bffff5-1234-4abc-8def-0123456789ab")
        #expect(WindowRegistry.frameAutosaveName(for: WindowID()) != WindowRegistry.frameAutosaveName(for: WindowID()))
    }

    // MARK: - Rows C9 and W23: frame clamping is pure over an injected screen list

    private static let screenA = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private static let screenB = NSRect(x: 1440, y: 0, width: 1920, height: 1080)

    /// **Row C9, three cases.** A frame fully inside a screen is returned
    /// unchanged; a frame off every screen (an external display gone, a
    /// hand-edited default) is re-placed inside the first screen with its
    /// size kept; a frame half on is moved fully onto the screen it
    /// overlaps with its size kept. The screen rects are literals, so the
    /// build host's (headless) display configuration never leaks in.
    /// Production edit that makes it fail: return `frame` unchanged for
    /// the off/half cases (`contains` reads `false`); clamp by shrinking
    /// (the size assertion moves).
    @Test func clampedFrameLeavesAnOnScreenFrameAloneAndMovesAnOffOrHalfOnFrameOntoTheScreen() {
        let fullyOn = NSRect(x: 100, y: 100, width: 800, height: 600)
        #expect(WindowRegistry.clampedFrame(fullyOn, into: [Self.screenA]) == fullyOn)

        // 5000 > 1440 + 800 and 5000 > 900 + 600: no overlap with screen A.
        let fullyOff = NSRect(x: 5000, y: 5000, width: 800, height: 600)
        let placed = WindowRegistry.clampedFrame(fullyOff, into: [Self.screenA])
        #expect(Self.screenA.contains(placed), "a frame off every screen was not re-placed on one: \(placed)")
        #expect(placed.size == fullyOff.size)

        // x 1100...1900 crosses screen A's right edge at 1440.
        let halfOn = NSRect(x: 1100, y: 500, width: 800, height: 600)
        let clamped = WindowRegistry.clampedFrame(halfOn, into: [Self.screenA])
        #expect(Self.screenA.contains(clamped), "a half-on frame was not moved fully onto the screen: \(clamped)")
        #expect(clamped.size == halfOn.size)
    }

    /// **Row W23 (the range guard, two values combining past it).** A frame
    /// that is valid against list A+B (it sits inside screen B) is clamped
    /// against a list that no longer has B: the result lands inside screen
    /// A, never where B used to be. `clampedFrame` takes the list as a
    /// parameter and is called once with the list read in the same
    /// statement, so a list read earlier can never be carried. Production
    /// edit that makes it fail: read `NSScreen.screens` inside the function
    /// (the parameter is ignored and the result depends on the build host).
    @Test func clampedFrameUsesTheListItIsHandedNotAScreenThatHasSinceGone() {
        let insideB = NSRect(x: 1500, y: 100, width: 800, height: 600)
        #expect(WindowRegistry.clampedFrame(insideB, into: [Self.screenA, Self.screenB]) == insideB, "premise: the frame is valid while B is present")

        let clamped = WindowRegistry.clampedFrame(insideB, into: [Self.screenA])

        #expect(Self.screenA.contains(clamped), "the frame was not moved onto the screen that still exists: \(clamped)")
        #expect(!Self.screenB.intersects(clamped), "the frame still overlaps where the removed screen was")
        #expect(clamped.size == insideB.size)
    }

    /// An empty screen list returns the frame unchanged - there is nothing
    /// to clamp against, and moving a frame to `.zero` on a machine that
    /// reports no screens would be worse than leaving it. Production edit
    /// that makes it fail: index `visibleFrames[0]` unguarded (a trap), or
    /// return `.zero`.
    @Test func clampedFrameWithNoScreensReturnsTheFrameUnchanged() {
        let frame = NSRect(x: 5000, y: 5000, width: 800, height: 600)
        #expect(WindowRegistry.clampedFrame(frame, into: []) == frame)
    }

    // MARK: - Row C4/F1': lastClosedHostedWorkstreamID names a workstream the window still hosts

    /// **The stale-selection guard in `closeWindow(_:)`, both directions.**
    /// `WindowRecord.selectedWorkstreamId` is written by
    /// `setSelectedWorkstream` and NOT touched by `host(workstream:in:)`, so
    /// after a hosted workstream is moved to another window the closing
    /// window's selection can name a workstream it no longer hosts. Falsifier
    /// survivor (2026-09-13): deleting the `hostedByThisWindow.contains(selected)`
    /// half of the guard left the suite green.
    ///
    /// Negative half: window A hosts One and Two, selection One, One moves
    /// to window B, A closes. The recorded reopen target must be Two (the
    /// only workstream A still hosts, so the fallback is deterministic), and
    /// One must stay hosted by B - A's close unhosts only what A hosted.
    /// Production edit that makes it fail: trust `selected` whenever
    /// non-nil (`lastClosedHostedWorkstreamID` reads One, a workstream B may
    /// be actively showing).
    ///
    /// Positive half: a selection that IS still hosted is the target, not
    /// the fallback. `hostedWorkstreams(in:)` returns dictionary order, so
    /// with one trial the always-fallback mutation would pass by chance
    /// 1 in 4; the trial is repeated over 8 independent registries with
    /// fresh UUIDs (independent hash positions), so that mutation passes all
    /// of them with probability 1 in 65536 while correct code never fails
    /// one. Production edit that makes it fail: always take
    /// `hostedByThisWindow[0]` (some trial reads a workstream that is not
    /// the selected one).
    @Test func closingUsesTheSelectionOnlyWhileTheWindowStillHostsItAndFallsThroughOtherwise() throws {
        // Negative half: the selection went stale when One moved to B.
        let (registry, store) = makeRegistry()
        let a = registry.claimWindow()
        let b = registry.claimWindow()
        let one = WorkstreamID()
        let two = WorkstreamID()
        registry.host(workstream: one, in: a)
        registry.host(workstream: two, in: a)
        registry.setSelectedWorkstream(windowID: a, to: one)
        try #require(registry.windows.first(where: { $0.id == a })?.selectedWorkstreamId == one, "premise: A's selection is One")
        try #require(Set(registry.hostedWorkstreams(in: a)) == [one, two], "premise: A hosts both")

        registry.host(workstream: one, in: b)
        try #require(registry.hostedWorkstreams(in: a) == [two], "premise: after the move A hosts only Two")
        try #require(registry.windows.first(where: { $0.id == a })?.selectedWorkstreamId == one, "premise: the move did NOT rewrite A's selection - that staleness is the whole fixture")

        registry.closeWindow(a)

        #expect(registry.lastClosedHostedWorkstreamID == two, "the close recorded a workstream A no longer hosted: \(String(describing: registry.lastClosedHostedWorkstreamID))")
        #expect(registry.lastClosedHostedWorkstreamID != one)
        #expect(registry.window(hosting: one) == b, "closing A unhosted a workstream B was hosting")
        #expect(registry.window(hosting: two) == nil)
        #expect(store.hosting == [one: b])

        // Positive half: a selection the window still hosts wins over the fallback.
        for trial in 0..<8 {
            let (fresh, _) = makeRegistry()
            let window = fresh.claimWindow()
            let hosted = (0..<4).map { _ in WorkstreamID() }
            for workstreamID in hosted {
                fresh.host(workstream: workstreamID, in: window)
            }
            let selected = try #require(hosted.indices.contains(2) ? hosted[2] : nil, "premise (trial \(trial)): the fixture has at least 3 hosted workstreams")
            fresh.setSelectedWorkstream(windowID: window, to: selected)
            try #require(fresh.hostedWorkstreams(in: window).contains(selected), "premise (trial \(trial)): the selection is hosted")

            fresh.closeWindow(window)

            #expect(fresh.lastClosedHostedWorkstreamID == selected, "trial \(trial): a still-hosted selection was not the reopen target: \(String(describing: fresh.lastClosedHostedWorkstreamID))")
        }
    }
}
