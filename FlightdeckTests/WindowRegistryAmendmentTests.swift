import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.3 Amendment 1, the `WindowRegistry` half: keyness seeded at adoption
/// (AM-2, property AM-P4, row AM-R5), the extracted observer bodies and
/// their hoisted membership guard (AM-2 point 3, property AM-P5, rows
/// AM-R13 and AM-R15), `isRestorable`'s second site (property AM-P6), and
/// the frontmost-window fact AM-4 adds (property AM-P10, row AM-R12).
///
/// Every test that needs a window object constructs a real `NSWindow`,
/// never shows it, and holds it for the test's own lifetime with
/// `isReleasedWhenClosed = false` (`macos-ui-gotchas.md`'s `NSWindow`
/// double-free rule) - the same recipe `WindowRegistryTests
/// .adoptingARealWindowTurnsOffRestorationAssignsTheAutosaveNameAndRecordsItOpen`
/// already uses, including the `UserDefaults.standard` autosave cleanup.
/// **No test here ever calls `noteWindowBecameKey(_:)` to arrange the state
/// under test** (section 5's rule for AM-R5/AM-R13): that is the
/// state-setting seam every other fixture in the suite uses, and using it
/// here would bypass the window-to-id resolution that is the thing being
/// tested. It is used only to arrange a positive control's PRE-state where
/// the amendment's own fixture says so.
///
/// **Observable boundary, stated:** a never-shown `NSWindow` on a headless
/// runner reports `isKeyWindow == false`, so nothing here observes AppKit
/// making a window key. What is observed is the registry's DECISION - the
/// `keyWindowID == nil` presumption at adopt, the resolution of a window
/// object back to its id, and the guard around what the observer body then
/// does. `startObservingWindows()`'s one-shot sweep (AM-2 point 4) has no
/// fixture here for the same reason the plan's C14 gave: no test installs
/// the real observers.
///
/// `@MainActor` explicitly: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` is
/// set on the app target only.
@MainActor
@Suite("WindowRegistry (P5.3 Amendment 1)")
struct WindowRegistryAmendmentTests {

    // MARK: - Fixtures

    /// Same shape as `WindowRegistryTests.makeRegistry`: `store` is an
    /// optional parameter rather than a default VALUE, because a default
    /// argument constructing a main-actor type is type-checked outside this
    /// function's isolation.
    private func makeRegistry(store: FakeWindowStore? = nil, raiser: RaiseRecorder? = nil) -> (registry: WindowRegistry, store: FakeWindowStore) {
        let resolved = store ?? FakeWindowStore()
        var windowRaiser: (@MainActor (NSWindow) -> Void)?
        if let raiser {
            windowRaiser = { window in raiser.record(window) }
        }
        let registry = WindowRegistry(store: resolved, isReadOnly: false, windowRaiser: windowRaiser)
        registry.load()
        return (registry, resolved)
    }

    /// Records every window handed to the injected `windowRaiser`, in
    /// order, by identity - the seam `raiseWindow(_:)`'s AppKit side effect
    /// (`NSApp.activate()` + `makeKeyAndOrderFront`) sits behind.
    @MainActor
    private final class RaiseRecorder {
        private(set) var raised: [NSWindow] = []
        func record(_ window: NSWindow) { raised.append(window) }
    }

    /// A real, never-shown window. `isRestorable = true` is set explicitly
    /// as the pre-state spike F6 measured for a post-launch window, so the
    /// flip `adopt`/`windowDidBecomeKey` perform is observable.
    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        return window
    }

    /// `adopt(_:as:)` assigns a frame autosave name, which AppKit writes
    /// into the real `UserDefaults.standard` (the app's own domain under the
    /// test host). Removed again so no test leaves a key behind.
    private func cleanUpAutosave(_ window: NSWindow, id: WindowID) {
        let name = WindowRegistry.frameAutosaveName(for: id)
        _ = window.setFrameAutosaveName("")
        NSWindow.removeFrame(usingName: name)
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame \(name)")
    }

    /// Records every `onWindowBecameKey` callback, in order.
    @MainActor
    private final class KeyCallbackRecorder {
        private(set) var ids: [WindowID] = []
        func record(_ id: WindowID) { ids.append(id) }
    }

    // MARK: - AM-P4 / AM-R5: keyness is seeded at adoption

    /// **T-AM4a, property AM-P4, row AM-R5.** A window adopted while nothing
    /// is known to be key becomes the front window: `keyWindowID` reads the
    /// adopted id although the window itself is not key (a never-shown
    /// window on a headless runner is never key, which is exactly why the
    /// decision routes through `seedKeyness`). Positive control in the same
    /// body: with `keyWindowID` already held by another open window, a
    /// second adoption leaves it alone, so "adopt always takes keyness"
    /// cannot pass. Production edit that makes it fail: delete the
    /// `keyWindowID == nil` arm of `seedKeyness` (`keyWindowID` reads `nil`
    /// after the first adopt); seed unconditionally (the control reads
    /// `second` instead of `other`).
    @Test func adoptingWhileNothingIsKnownToBeKeyPresumesTheAdoptedWindowIsInFront() throws {
        let (registry, _) = makeRegistry()
        let id = WindowID()
        let window = makeWindow()
        defer { cleanUpAutosave(window, id: id) }
        try #require(!window.isKeyWindow, "premise: a never-shown window is not key on this host")
        try #require(registry.keyWindowID == nil, "premise: nothing is key before the first adopt")

        registry.adopt(window, as: id)

        #expect(registry.keyWindowID == id, "the first adopted window was not presumed to be in front")
        #expect(registry.frontmostWindowID == id)
        #expect(registry.openWindowIDs.contains(id))

        // Positive control: keyness already held by another open window.
        let other = registry.claimWindow()
        registry.noteWindowBecameKey(other)
        try #require(registry.keyWindowID == other, "premise: the control's pre-state")
        let second = WindowID()
        let secondWindow = makeWindow()
        defer { cleanUpAutosave(secondWindow, id: second) }

        registry.adopt(secondWindow, as: second)

        #expect(registry.keyWindowID == other, "adopting a second window took keyness from the window that already had it")
        #expect(registry.openWindowIDs.contains(second))
    }

    /// **Row AM-R5, both orderings in one body (section 5's fixture
    /// derivation).** (a) adopt then become key: `windowDidBecomeKey(w1)`
    /// resolves the window to its id and keys it. (b) become key then
    /// adopt: `windowDidBecomeKey(w2)` BEFORE `adopt(w2, as:)` is a no-op
    /// (unresolvable - the table has no entry yet), and the adopt alone
    /// leaves `keyWindowID` unchanged because it is already set. Afterwards
    /// the OS wins: a resolvable `windowDidBecomeKey(w2)` moves keyness to
    /// `id2`. Never `noteWindowBecameKey` directly - the resolution step is
    /// the thing under test. Production edit that makes it fail: resolve
    /// the window through anything but the table `adopt` writes (the
    /// pre-adopt call keys `id2`, or the post-adopt call keys nothing);
    /// drop the seed (`keyWindowID` reads `nil` after (a)'s adopt, and the
    /// first assertion below is on the observer route, so it is the
    /// observer's resolution that carries it).
    @Test func keynessArrivesWhetherTheWindowBecomesKeyBeforeOrAfterItIsAdopted() throws {
        let (registry, _) = makeRegistry()
        let id1 = WindowID()
        let w1 = makeWindow()
        defer { cleanUpAutosave(w1, id: id1) }
        let id2 = WindowID()
        let w2 = makeWindow()
        defer { cleanUpAutosave(w2, id: id2) }

        // (a) adopt, then the OS says it became key.
        registry.adopt(w1, as: id1)
        registry.windowDidBecomeKey(w1)
        #expect(registry.keyWindowID == id1, "the observer route did not key the adopted window")

        // (b) the OS says w2 became key BEFORE it adopts.
        registry.windowDidBecomeKey(w2)
        #expect(registry.keyWindowID == id1, "an unadopted window's didBecomeKey resolved to an id and took keyness")
        registry.adopt(w2, as: id2)
        #expect(registry.keyWindowID == id1, "adopting a second window while one is already key changed the key window")
        #expect(registry.openWindowIDs == [id1, id2])

        // Then the OS wins.
        registry.windowDidBecomeKey(w2)
        #expect(registry.keyWindowID == id2, "a resolvable didBecomeKey after adoption did not follow the OS")
        registry.windowDidResignKey(w2)
        #expect(registry.keyWindowID == nil, "the resign seam did not clear keyness for the window that was key")
        #expect(registry.lastKeyWindowID == id2, "a resign cleared lastKeyWindowID, which only a close may")
        #expect(registry.frontmostWindowID == id2)
    }

    // MARK: - AM-P5 / AM-R13: the membership guard covers the callback too

    /// **T-AM5, property AM-P5, row AM-R13.** `windowDidBecomeKey` for a
    /// window that was adopted and has since closed neither writes state
    /// nor fires `onWindowBecameKey`: the guard covers everything the body
    /// does, not only the state write. `keyWindowID == a` stays green
    /// throughout, which is what stops this passing because nothing
    /// happened at all; the positive control (`windowDidBecomeKey(wA)`
    /// records exactly once) is what a no-op body cannot satisfy. The close
    /// goes through `closeWindow(_:)`, the operation `willClose` itself
    /// delegates to, so the "closed" premise holds independently of the
    /// `windowWillClose` seam (which `T-AM15b` below covers). Production
    /// edit that makes it fail: move the membership guard back inside
    /// `noteWindowBecameKey` only, leaving `onWindowBecameKey?(id)`
    /// ungated - the state at `f93d985` (`recorder.ids` gains `b`).
    @Test func becameKeyForAClosedWindowNeitherWritesStateNorFiresTheCallback() throws {
        let (registry, _) = makeRegistry()
        let recorder = KeyCallbackRecorder()
        registry.onWindowBecameKey = { recorder.record($0) }
        let a = WindowID()
        let wA = makeWindow()
        defer { cleanUpAutosave(wA, id: a) }
        let b = WindowID()
        let wB = makeWindow()
        defer { cleanUpAutosave(wB, id: b) }
        registry.adopt(wA, as: a)
        registry.adopt(wB, as: b)
        registry.closeWindow(b)
        try #require(!registry.openWindowIDs.contains(b), "premise: b is closed")
        try #require(registry.openWindowIDs.contains(a))
        let idsBefore = recorder.ids

        registry.windowDidBecomeKey(wB)

        #expect(recorder.ids == idsBefore, "didBecomeKey for a closed window fired onWindowBecameKey: \(recorder.ids)")
        #expect(registry.keyWindowID != b, "didBecomeKey for a closed window took keyness")

        // Positive control: the open window's didBecomeKey records exactly once.
        registry.windowDidBecomeKey(wA)
        #expect(recorder.ids == idsBefore + [a], "the positive control did not fire the callback exactly once for a: \(recorder.ids)")
        #expect(registry.keyWindowID == a)
    }

    /// **T-AM15b, row AM-R15.** After `windowWillClose`, the closed window's
    /// object no longer resolves: it leaves `openWindowIDs`, loses keyness
    /// on the close itself (row W9), and a later `windowDidBecomeKey` for
    /// the SAME object returns without effect. The positive control in the
    /// same body: the still-open window's object resolves and keys.
    /// Production edit that makes it fail: leave the table entry in place
    /// on close (a later `didBecomeKey` for the closed object keys `b`, or
    /// fires the callback); route `windowWillClose` anywhere but
    /// `closeWindow` (`openWindowIDs` still contains `b`).
    @Test func willCloseThroughTheObserverSeamPrunesTheWindowSoItsObjectNoLongerResolves() throws {
        let (registry, _) = makeRegistry()
        let recorder = KeyCallbackRecorder()
        registry.onWindowBecameKey = { recorder.record($0) }
        let a = WindowID()
        let wA = makeWindow()
        defer { cleanUpAutosave(wA, id: a) }
        let b = WindowID()
        let wB = makeWindow()
        defer { cleanUpAutosave(wB, id: b) }
        registry.adopt(wA, as: a)
        registry.adopt(wB, as: b)
        registry.windowDidBecomeKey(wB)
        try #require(registry.keyWindowID == b, "premise: b is key before it closes")

        registry.windowWillClose(wB)

        #expect(registry.openWindowIDs == [a], "willClose through the seam did not remove b from the open set")
        #expect(registry.keyWindowID == nil, "the closing key window stayed key")
        let idsBefore = recorder.ids

        registry.windowDidBecomeKey(wB)
        #expect(registry.keyWindowID == nil, "a closed window's object still resolved and took keyness")
        #expect(recorder.ids == idsBefore, "a closed window's object still resolved and fired the callback")

        // Positive control.
        registry.windowDidBecomeKey(wA)
        #expect(registry.keyWindowID == a)
        #expect(recorder.ids == idsBefore + [a])
    }

    // MARK: - AM-P6: isRestorable's second site

    /// **T-AM6, property AM-P6 (row C15's promised second site, restored).**
    /// A window AppKit re-marked restorable after launch is cleared again
    /// when it becomes key: adopt, set `isRestorable = true` by hand, drive
    /// `windowDidBecomeKey`, read `false`. The negative beside it: an
    /// UNADOPTED window stays restorable, because the membership guard
    /// covers the `isRestorable` write too (AM-2 point 3). Production edit
    /// that makes it fail: delete `window.isRestorable = false` from
    /// `windowDidBecomeKey` (reads `true`); write it before the guard (the
    /// unadopted window reads `false`).
    @Test func becomingKeyClearsIsRestorableAgainForAnAdoptedWindowOnly() throws {
        let (registry, _) = makeRegistry()
        let id = WindowID()
        let window = makeWindow()
        defer { cleanUpAutosave(window, id: id) }
        registry.adopt(window, as: id)
        try #require(!window.isRestorable, "premise: adopt's own first site cleared it")
        window.isRestorable = true
        try #require(window.isRestorable, "premise: the post-launch re-mark spike F6 measured")

        registry.windowDidBecomeKey(window)

        #expect(!window.isRestorable, "didBecomeKey left state restoration on: row C15's second site is missing")

        // The unadopted negative.
        let stranger = makeWindow()
        try #require(stranger.isRestorable)
        registry.windowDidBecomeKey(stranger)
        #expect(stranger.isRestorable, "didBecomeKey touched an unadopted window's isRestorable ahead of the membership guard")
        #expect(registry.keyWindowID == id)
    }

    // MARK: - AM-P10 / AM-R12: frontmostWindowID is nil exactly when no window is open

    /// **T-AM10, property AM-P10, row AM-R12.** The three arms in order,
    /// each discriminated from the next: (1) the key window; (2) with no
    /// key window, the last window that WAS key while it is still open -
    /// `b`, not `a`, even though `a` has the lower ordinal; (3) with that
    /// window closed, the lowest-ordinal open window. And the "only if"
    /// direction: with nothing open, `nil`. `lastKeyWindowID` is asserted
    /// directly as well, so the arm (2) reads it through is pinned rather
    /// than inferred. Windows are claimed rows (no `NSWindow` needed - this
    /// is pure registry state), keyed through `noteWindowBecameKey`, which
    /// is the correct seam here because resolution is not what is under
    /// test. Production edit that makes it fail: delete the lowest-ordinal
    /// fallback arm (step 3 reads `nil`); clear `lastKeyWindowID` on resign
    /// (step 2 reads `a`); return `openWindowIDs.first` unconditionally
    /// (step 2 may read `a`, the "only if" half still holds - which is why
    /// step 2 exists).
    @Test func frontmostWindowIsTheKeyWindowThenTheLastKeyedOpenWindowThenTheLowestOrdinalAndNilOnlyWithNoneOpen() throws {
        let (registry, _) = makeRegistry()
        try #require(registry.openWindowIDs.isEmpty)
        #expect(registry.frontmostWindowID == nil, "frontmostWindowID is non-nil with no window open")

        let a = registry.claimWindow()
        let b = registry.claimWindow()
        try #require(registry.windows.map(\.id) == [a, b], "premise: a has the lower ordinal")

        // (1) the key window.
        registry.noteWindowBecameKey(a)
        registry.noteWindowBecameKey(b)
        #expect(registry.frontmostWindowID == b)
        #expect(registry.lastKeyWindowID == b)

        // (2) no key window, b still open and last keyed.
        registry.noteWindowResignedKey(b)
        try #require(registry.keyWindowID == nil, "premise: nothing is key")
        #expect(registry.lastKeyWindowID == b, "a resign cleared lastKeyWindowID")
        #expect(registry.frontmostWindowID == b, "with no key window the last-keyed open window is not frontmost")

        // (3) the last-keyed window closes: the lowest-ordinal open window.
        registry.closeWindow(b)
        try #require(registry.openWindowIDs == [a])
        #expect(registry.frontmostWindowID == a, "with the last-keyed window closed, the lowest-ordinal open window is not frontmost")

        // The "only if" direction.
        registry.closeWindow(a)
        try #require(registry.openWindowIDs.isEmpty)
        #expect(registry.frontmostWindowID == nil, "frontmostWindowID is non-nil with no window open")
    }

    /// **The AM-P10 invariant as a single statement over every step above:**
    /// `frontmostWindowID == nil` if and only if `openWindowIDs.isEmpty`,
    /// checked after every transition of a two-window life cycle. A
    /// fallback that always returns something fails on the empty steps; a
    /// missing fallback fails on the resigned-and-closed step. Production
    /// edit that makes it fail: either of T-AM10's.
    @Test func frontmostWindowIsNilIfAndOnlyIfNoWindowIsOpenAcrossAWholeLifeCycle() throws {
        let (registry, _) = makeRegistry()
        func check(_ step: String) {
            #expect((registry.frontmostWindowID == nil) == registry.openWindowIDs.isEmpty, "iff violated at step \(step): frontmost \(String(describing: registry.frontmostWindowID)), open \(registry.openWindowIDs)")
        }
        check("empty")
        let a = registry.claimWindow()
        check("one claimed, never key")
        let b = registry.claimWindow()
        check("two claimed, never key")
        registry.noteWindowBecameKey(a)
        check("a key")
        registry.noteWindowResignedKey(a)
        check("a resigned")
        registry.closeWindow(a)
        check("a closed, b never key")
        registry.closeWindow(b)
        check("all closed")
        let c = registry.claimWindow()
        check("reopened")
        registry.closeWindow(c)
        check("closed again")
    }

    // MARK: - AM-4: raiseWindow reaches AppKit only once a real window has resolved

    /// **The resolution gate in `raiseWindow(_:)`, both directions.** The
    /// AppKit side effect (`NSApp.activate()` + `makeKeyAndOrderFront`) is
    /// behind the injected `windowRaiser`, which is handed the RESOLVED
    /// window - so this pins what no fixture could see before (falsifier
    /// survivor, 2026-09-13: the activation moved above the guard left the
    /// suite green, because nothing observed it).
    ///
    /// Negative: a claimed-but-never-adopted row, and an id the registry
    /// has never seen, raise nothing; the DECISION (`lastRaisedWindowID`)
    /// is still recorded, pinning that the diagnostic is not gated.
    /// Positive: an adopted real window IS handed to the raiser, by
    /// identity, and keyness is seeded for it. Negative again: after
    /// `closeWindow` prunes the adoption (row AM-R15), the same id raises
    /// nothing even though the window object is still alive and retained
    /// by this test.
    ///
    /// Production edit that makes it fail: delete the `windowRaiser(window)`
    /// call (the positive reads `[]`); stop pruning `adoptedWindows` in
    /// `closeWindow` (the closed-window raise reads a second entry); gate
    /// `lastRaisedWindowID` behind the resolution (the first assertion
    /// reads `nil`). Calling the raiser before the guard is not a runnable
    /// edit here - the closure needs the window the guard produces - and a
    /// bare `NSApp.activate()` added above the guard is
    /// `WindowRaiseActivationScanTests`' edit, not this one's.
    @Test func raiseWindowInvokesTheRaiserOnlyForAResolvedAdoptedWindow() throws {
        let raiser = RaiseRecorder()
        let (registry, _) = makeRegistry(raiser: raiser)

        // Negative: claimed, never adopted.
        let claimed = registry.claimWindow()
        registry.raiseWindow(claimed)
        #expect(registry.lastRaisedWindowID == claimed, "the decision to raise was not recorded for an unresolved window")
        #expect(raiser.raised.isEmpty, "raise reached AppKit for a window that never resolved")

        // Negative: never seen at all.
        registry.raiseWindow(WindowID())
        #expect(raiser.raised.isEmpty, "raise reached AppKit for an id the registry has never seen")

        // Positive: adopted against a real window.
        let id = WindowID()
        let window = makeWindow()
        defer { cleanUpAutosave(window, id: id) }
        registry.adopt(window, as: id)
        try #require(registry.openWindowIDs.contains(id), "premise: the adoption took")
        try #require(raiser.raised.isEmpty, "premise: adopting alone does not raise")

        registry.raiseWindow(id)

        #expect(raiser.raised.count == 1, "the raiser was not invoked exactly once for a resolved window: \(raiser.raised.count)")
        #expect(raiser.raised.first === window, "the raiser was handed a different window than the one adopted under this id")
        #expect(registry.lastRaisedWindowID == id)
        #expect(registry.keyWindowID == id, "keyness was not seeded for the raised window")

        // Negative: closed, so no longer resolvable, though the object lives.
        registry.closeWindow(id)
        try #require(!registry.openWindowIDs.contains(id), "premise: the window is closed")

        registry.raiseWindow(id)

        #expect(raiser.raised.count == 1, "raise reached AppKit for a window that has been closed")
        #expect(registry.lastRaisedWindowID == id)
    }
}
