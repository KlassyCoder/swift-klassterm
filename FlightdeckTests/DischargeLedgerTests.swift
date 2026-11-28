import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.1 plan section 4.3: `PaneSession.dischargeAttention(reason:)` records
/// `lastDischargedAt`/`lastDischargeReason` ONLY when the discharge actually
/// cleared a raise - inside the existing `if next != attentionSignal` guard,
/// never on every call. Recording every call would let the per-keystroke
/// `.keystroke` overwrite the `.selected` that actually cleared the badge,
/// at typing cadence, and the ledger exists to answer "what cleared this
/// badge." Rows A13, A14, A15 and the `.keystroke` call site.
///
/// Every session here is spawned through `FakeChildProcessPort` exactly as
/// `PaneSessionLifecycleTests` does, so `attention` reads `.needsYou` for
/// real (`state == .running`) rather than the test writing the state it
/// then reads. `@MainActor` explicitly: `FlightdeckTests` does not carry the
/// app target's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`.
@MainActor
@Suite("Discharge ledger (P5.1)")
struct DischargeLedgerTests {

    // MARK: - Fixtures

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.ledger-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A `.running` session, generation 1, backed by the returned fake so a
    /// test can also deliver a termination through it.
    private func makeRunningSession() throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, locator: try Self.succeedingLocator())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        #expect(session.state == .running) // setup
        return (session, fake)
    }

    private func raise(_ session: PaneSession, promptID: String) {
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: promptID))
        #expect(session.attention == .needsYou) // setup: the raise really happened
    }

    /// Exhaustive switch with NO `default:` - the compile-time half of
    /// correction 4 (plan section 1.6): `DischargeReason` has exactly these
    /// four cases and no `.paneExited`. Adding a fifth case fails to compile
    /// HERE rather than silently gaining a caller somewhere.
    private static func label(_ reason: DischargeReason) -> String {
        switch reason {
        case .selected: return "selected"
        case .appBecameActive: return "appBecameActive"
        case .keystroke: return "keystroke"
        case .windowBecameKey: return "windowBecameKey"
        }
    }

    // MARK: - The enum's shape (compile-time; runtime assertion is trivially green by design)

    /// Declared green by design: the guard is the exhaustive switch in
    /// `label(_:)` above, which stops compiling if a case is added or
    /// removed. The runtime assertion only keeps that helper referenced.
    @Test func dischargeReasonHasExactlyFourCasesAndNoPaneExited() {
        #expect(Self.label(.selected) == "selected")
        #expect(Self.label(.appBecameActive) == "appBecameActive")
        #expect(Self.label(.keystroke) == "keystroke")
        #expect(Self.label(.windowBecameKey) == "windowBecameKey")
    }

    // MARK: - Row A13: two clearers in one turn, both orderings, twice

    /// **Row A13.** The real arrival order of `didBecomeActive` and
    /// `didBecomeKey` is UNVERIFIED (P5.3 resolves it), so the first-of-turn
    /// property must hold in BOTH orders. Run twice per order so the second
    /// turn proves the ledger is re-written by a NEW clear (not write-once)
    /// and still names the first clearer of THAT turn.
    ///
    /// Falsifying edits: (1) move the two ledger writes outside the
    /// `if next != attentionSignal` guard in `dischargeAttention(reason:)` -
    /// the second call of each turn then overwrites the first and
    /// `lastDischargeReason` reads `second`, not `first`; (2) never write
    /// the ledger (the stub) - `try #require(session.lastDischargedAt)`
    /// fails on `nil`.
    @Test(arguments: [
        (DischargeReason.appBecameActive, DischargeReason.windowBecameKey),
        (DischargeReason.windowBecameKey, DischargeReason.appBecameActive),
    ])
    func twoClearersInOneTurnRecordTheFirstOfTheTurnInEitherOrder(first: DischargeReason, second: DischargeReason) throws {
        let (session, _) = try makeRunningSession()
        var previousTurnAt: Date?

        for turn in 1...2 {
            raise(session, promptID: "p\(turn)")

            let before = Date()
            session.dischargeAttention(reason: first)
            session.dischargeAttention(reason: second)
            let after = Date()

            #expect(session.attention != .needsYou)
            #expect(session.lastDischargeReason == first)
            let at = try #require(session.lastDischargedAt)
            #expect(at >= before)
            #expect(at <= after)
            if let previousTurnAt {
                // The second turn genuinely re-wrote the timestamp.
                #expect(at >= previousTurnAt)
            }
            previousTurnAt = at
        }
    }

    // MARK: - Row A14: a discharge that clears nothing writes nothing

    /// **Row A14, the discriminator.** After `.selected` cleared a real
    /// raise, a later `.keystroke` on an already-clear pane must leave BOTH
    /// ledger fields exactly as they were, while `hasPendingBell = false`
    /// and `onAttentionDischarged?()` still run unconditionally (plan
    /// section 7: those two stay unconditional, so `dischargeCount` reads
    /// 2, not 1).
    ///
    /// Falsifying edits: record the ledger on every call (reason reads
    /// `.keystroke`, timestamp moves); gate the bell/callback on the
    /// clearing condition too (count reads 1, bell stays `true` - the
    /// section 8.3 change the plan explicitly declines).
    @Test func aDischargeThatClearsNothingLeavesTheLedgerUntouchedButStillFiresTheCallbackAndClearsTheBell() throws {
        let (session, _) = try makeRunningSession()
        var dischargeCount = 0
        session.onAttentionDischarged = { dischargeCount += 1 }

        raise(session, promptID: "p1")
        session.dischargeAttention(reason: .selected)
        #expect(session.attention != .needsYou) // setup: the clear really happened
        #expect(session.lastDischargeReason == .selected)
        let clearedAt = try #require(session.lastDischargedAt)
        #expect(dischargeCount == 1)

        // Nothing raised now. A keystroke on a clear pane.
        session.hasPendingBell = true
        session.dischargeAttention(reason: .keystroke)

        #expect(session.lastDischargeReason == .selected)
        #expect(session.lastDischargedAt == clearedAt)
        #expect(dischargeCount == 2)
        #expect(session.hasPendingBell == false)
    }

    /// **Row A14, the never-raised half.** `nil` means "no discharge has
    /// ever cleared a raise on this pane" - it does not distinguish "never
    /// raised" from "discharged while idle", and the plan accepts that
    /// (section 4.3). An absence assertion; the positive pair is the test
    /// above. Falsifying edit: record the ledger on every call.
    @Test func dischargingANeverRaisedPaneLeavesTheLedgerNil() throws {
        let (session, _) = try makeRunningSession()
        #expect(session.attention == .idle) // setup: nothing to clear

        session.dischargeAttention(reason: .keystroke)

        #expect(session.lastDischargeReason == nil)
        #expect(session.lastDischargedAt == nil)
    }

    // MARK: - Row A15: an exited pane's ledger versus its attention

    /// **Row A15.** `attention == .exited` comes from `PaneSessionState`
    /// alone (the state-first switch); the ledger is whatever LAST cleared
    /// the pane, possibly `nil`, and there is no `.paneExited` reason to
    /// write at exit. Two panes, one variable: whether anything ever
    /// cleared it before the kill.
    ///
    /// Falsifying edits: write a reason at termination (the never-cleared
    /// pane's ledger stops reading `nil`, and the previously-cleared pane's
    /// stops reading `.selected`); never write the ledger at all (the stub;
    /// the previously-cleared pane reads `nil` instead of `.selected`);
    /// clear `needsYouSince` at termination (the existing
    /// `attentionReadsExitedEvenWithNeedsYouStillRaisedWhenTheChildDiesWithNoStop`
    /// guard, re-asserted here on both panes).
    ///
    /// **The post-discharge premise is `.working`, not `.idle`, and that is
    /// deliberate - do not "simplify" it back.** A `PermissionRequest` raise
    /// also sets `PaneAttentionSignal.activePromptID` (the turn is open),
    /// and `discharged()` by its own documented contract never touches
    /// `activePromptID`: clearing needs-you says nothing about whether the
    /// pane is still working its turn. With no `Stop` ever delivered the
    /// prompt stays active and non-stale, so production reads `.working`
    /// after the clear - which is exactly the realistic state this row wants
    /// exercised, since A15's property is that `attention` is derived from
    /// `state` and the signal INDEPENDENTLY of the ledger. The sibling
    /// `PaneSessionLifecycleTests
    /// .dischargingARaiseThatNeverTouchedActivePromptIDLeavesThePaneIdle`
    /// raises via `Notification`/`idle_prompt` precisely so it CAN assert
    /// `.idle`; that repair was considered here and rejected because it
    /// would trade the realistic open-turn state for a tidier premise.
    @Test func anExitedPanesLedgerIsWhateverLastClearedItWhileAttentionComesFromStateAlone() throws {
        // Never cleared.
        let (neverCleared, neverClearedPort) = try makeRunningSession()
        raise(neverCleared, promptID: "p1")

        // Cleared once by selection, then raised again, then killed.
        let (clearedOnce, clearedOncePort) = try makeRunningSession()
        raise(clearedOnce, promptID: "p1")
        clearedOnce.dischargeAttention(reason: .selected)
        // The clear really happened (no longer `.needsYou`), and the turn is
        // still open (`.working`, not `.idle`) - see the doc comment above.
        #expect(clearedOnce.attention == .working) // setup
        #expect(clearedOnce.attentionSignal.needsYouSince == nil) // setup
        #expect(clearedOnce.attentionSignal.activePromptID == "p1") // setup: `discharged()` left the turn open
        raise(clearedOnce, promptID: "p2")

        // SIGKILL, no `Stop`, no hook of any kind.
        neverClearedPort.simulateTermination(generation: 1, rawWaitStatus: 9)
        clearedOncePort.simulateTermination(generation: 1, rawWaitStatus: 9)

        #expect(neverCleared.state == .exited(rawWaitStatus: 9))
        #expect(neverCleared.attention == .exited)
        #expect(neverCleared.attentionSignal.needsYouSince != nil)
        #expect(neverCleared.lastDischargeReason == nil)
        #expect(neverCleared.lastDischargedAt == nil)

        #expect(clearedOnce.state == .exited(rawWaitStatus: 9))
        #expect(clearedOnce.attention == .exited)
        #expect(clearedOnce.attentionSignal.needsYouSince != nil)
        #expect(clearedOnce.lastDischargeReason == .selected)
        #expect(clearedOnce.lastDischargedAt != nil)
    }

    // MARK: - The `.keystroke` call site

    /// The ledger's third production call site (plan section 1.1), and
    /// property S1.1's runnable companion: typing into a raised pane goes
    /// through `PaneSession.sendFromKeyboard(_:)` (the user-input funnel of
    /// the P5.1 three-way split; `sendToChild` is deleted, not aliased),
    /// which discharges `.keystroke` and then writes the bytes. Both halves
    /// asserted so the discharge cannot be "fixed" by dropping the write.
    ///
    /// Falsifying edits: pass `.selected` at that call site; delete the
    /// discharge there (reason stays `nil`, `attention` stays `.needsYou`);
    /// delete `port.send` (bytes never arrive).
    @Test func typingIntoARaisedPaneRecordsKeystrokeAndStillDeliversTheBytes() throws {
        let (session, port) = try makeRunningSession()
        raise(session, promptID: "p1")

        let bytes = ArraySlice(Array("y".utf8))
        session.sendFromKeyboard(bytes)

        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .keystroke)
        #expect(session.lastDischargedAt != nil)
        #expect(port.sentData.count == 1)
        #expect(port.sentData.first == Array(bytes))
    }
}
