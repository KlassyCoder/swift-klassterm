import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: the loop guard's pure bookkeeping
/// (rows G1-G3, G5, G8's reset, G7's chain rule, SP-12's per-pane key).
/// The same rules through the production send path are in
/// `MessageCenterTests` (G4, G5, G6, G7, G12) and `MCPToolRouterTests`
/// (SP-12 across a token change).
///
/// Hop is diagnostic. Rate-limiting rows R3, R4, R6 and R8 retain the
/// burst of 6 then one per 20 s, written as independent literals.
@Suite("PeerSendGuard")
struct PeerSendGuardTests {
    private let t0 = PeerMessagingFixtures.t0

    /// **Rows G1-G3.** A pane nothing has been offered to sends at hop 1;
    /// after a hop-1 offer it sends at hop 2; after a hop-3 offer, hop 4.
    ///
    /// Production edit that makes this fail: start at 0; add 2; ignore the
    /// offer.
    @Test func hopStartsAtOneAfterAHumanTurnAndFollowsOffers() {
        var guardState = PeerSendGuard()
        let pane = PaneID()
        #expect(guardState.peerHop(for: pane) == 0)
        #expect(guardState.nextHop(for: pane) == 1)
        guardState.noteOffered(hop: 1, to: pane)
        #expect(guardState.nextHop(for: pane) == 2)
        guardState.noteOffered(hop: 3, to: pane)
        #expect(guardState.peerHop(for: pane) == 3)
        #expect(guardState.nextHop(for: pane) == 4)
    }

    /// An offer never lowers the hop: max(3, 2) is 3.
    ///
    /// Production edit that makes this fail: assign instead of max.
    @Test func anOfferKeepsTheHigherHop() {
        var guardState = PeerSendGuard()
        let pane = PaneID()
        guardState.noteOffered(hop: 3, to: pane)
        guardState.noteOffered(hop: 2, to: pane)
        #expect(guardState.peerHop(for: pane) == 3)
    }

    /// **Row G8's reset.** A human turn sets the pane's hop back to 0, and
    /// only that pane's.
    ///
    /// Production edit that makes this fail: reset every pane; reset to 1.
    @Test func aHumanTurnResetsOnlyItsPane() {
        var guardState = PeerSendGuard()
        let pane = PaneID()
        let other = PaneID()
        guardState.noteOffered(hop: 4, to: pane)
        guardState.noteOffered(hop: 2, to: other)
        guardState.noteHumanTurn(for: pane)
        #expect(guardState.peerHop(for: pane) == 0)
        #expect(guardState.nextHop(for: pane) == 1)
        #expect(guardState.peerHop(for: other) == 2, "paired: the other pane keeps its hop")
    }

    /// **Row G7.** The hop is a property of the sender's causal chain, not
    /// of a sender-recipient pair: `nextHop` takes only the sender, so a
    /// pane holding hop 4 sends at 5 to anyone.
    ///
    /// Production edit that makes this fail: key hop by (sender, recipient).
    @Test func hopFollowsTheSenderNotAPair() {
        var guardState = PeerSendGuard()
        let holder = PaneID()
        guardState.noteOffered(hop: 4, to: holder)
        #expect(guardState.nextHop(for: holder) == 5)
    }

    /// **R3/G5, characterization.** Six grants at t0, the seventh refused; one more at
    /// t0 + 20 s (20 s / 20 s = one token), then refused again at the same
    /// instant. A second, identically drained bucket is still refused at
    /// t0 + 19 s (19 / 20 of a token). The two probes use separate buckets
    /// so no probe's own fractional refill feeds the other's.
    ///
    /// Production edit that makes this fail: burst 7; refill per 10 s; no
    /// refill at all.
    @Test func senderRateBurstThenRefill() {
        var guardState = PeerSendGuard()
        let sender = PaneID()
        // `#expect` cannot take a mutating call, so each grant is bound first.
        for index in 1...6 {
            let granted = guardState.consumeRateToken(sender: sender, at: t0)
            #expect(granted, "grant \(index) of the burst of 6")
        }
        let seventh = guardState.consumeRateToken(sender: sender, at: t0)
        #expect(!seventh, "the seventh inside the burst is refused")
        let refilled = guardState.consumeRateToken(sender: sender, at: t0.addingTimeInterval(20))
        #expect(refilled)
        let afterRefill = guardState.consumeRateToken(sender: sender, at: t0.addingTimeInterval(20))
        #expect(!afterRefill)

        var early = PeerSendGuard()
        for _ in 1...6 {
            let admitted = early.consumeRateToken(sender: sender, at: t0)
            #expect(admitted, "premise: the independent early-probe bucket is drained")
        }
        let tooEarly = early.consumeRateToken(sender: sender, at: t0.addingTimeInterval(19))
        #expect(!tooEarly)
    }

    /// **R4, characterization.** Refill is capped at the burst, where two guarded values combine:
    /// 1,000 s idle is 1,000 / 20 = 50 tokens of refill, but only 6 are
    /// granted.
    ///
    /// Production edit that makes this fail: an uncapped refill.
    @Test func refillNeverExceedsTheBurst() {
        var guardState = PeerSendGuard()
        let sender = PaneID()
        for _ in 1...6 {
            let admitted = guardState.consumeRateToken(sender: sender, at: t0)
            #expect(admitted, "premise: drain six initial tokens")
        }
        let empty = guardState.consumeRateToken(sender: sender, at: t0)
        #expect(!empty, "premise: the bucket is empty before the long idle")
        let later = t0.addingTimeInterval(1_000)
        var granted = 0
        for _ in 1...10 {
            if guardState.consumeRateToken(sender: sender, at: later) { granted += 1 }
        }
        #expect(granted == 6)
    }

    /// **R8.** After six grants at t0, a probe 20 s backward must not move
    /// the refill origin. Returning to t0 earns zero, +19 earns 19/20,
    /// and +20 earns exactly one token. No wall-clock sleeps are involved.
    /// Production edit that makes this fail: assign lastRefillAt = now
    /// instead of retaining its nondecreasing high-water mark.
    @Test func clockRollbackCannotManufactureRateCapacity() {
        var guardState = PeerSendGuard()
        let sender = PaneID()
        for _ in 1...6 {
            let admitted = guardState.consumeRateToken(sender: sender, at: t0)
            #expect(admitted, "premise: six grants exhaust the burst")
        }
        let empty = guardState.consumeRateToken(sender: sender, at: t0)
        #expect(!empty)
        let backward = guardState.consumeRateToken(sender: sender, at: t0.addingTimeInterval(-20))
        #expect(!backward)
        let returned = guardState.consumeRateToken(sender: sender, at: t0)
        #expect(!returned, "returning to t0 must not manufacture a token")
        let early = guardState.consumeRateToken(sender: sender, at: t0.addingTimeInterval(19))
        #expect(!early)
        let refilled = guardState.consumeRateToken(sender: sender, at: t0.addingTimeInterval(20))
        #expect(refilled)
        let spent = guardState.consumeRateToken(sender: sender, at: t0.addingTimeInterval(20))
        #expect(!spent)
    }

    /// **R6, characterization.** Resetting diagnostic hop after a human
    /// turn leaves the rate bucket drained; only 20 elapsed seconds refill
    /// one token. Production edit that makes this fail: clear the sender's
    /// rate bucket inside noteHumanTurn.
    @Test func aHumanTurnResetsHopWithoutRefillingRate() {
        var guardState = PeerSendGuard()
        let sender = PaneID()
        guardState.noteOffered(hop: 4, to: sender)
        #expect(guardState.nextHop(for: sender) == 5)
        for _ in 1...6 {
            let admitted = guardState.consumeRateToken(sender: sender, at: t0)
            #expect(admitted)
        }
        let empty = guardState.consumeRateToken(sender: sender, at: t0)
        #expect(!empty, "premise: drained before the human turn")
        guardState.noteHumanTurn(for: sender)
        #expect(guardState.nextHop(for: sender) == 1)
        let afterHuman = guardState.consumeRateToken(sender: sender, at: t0)
        #expect(!afterHuman)
        let refilled = guardState.consumeRateToken(sender: sender, at: t0.addingTimeInterval(20))
        #expect(refilled)
    }

    /// **SP-12's key.** Draining one sender leaves another's bucket full.
    ///
    /// Production edit that makes this fail: one shared bucket.
    @Test func rateIsKeyedPerSenderPane() {
        var guardState = PeerSendGuard()
        let drained = PaneID()
        let fresh = PaneID()
        for _ in 1...6 { _ = guardState.consumeRateToken(sender: drained, at: t0) }
        let drainedSeventh = guardState.consumeRateToken(sender: drained, at: t0)
        let freshFirst = guardState.consumeRateToken(sender: fresh, at: t0)
        #expect(!drainedSeventh)
        #expect(freshFirst)
    }
}
