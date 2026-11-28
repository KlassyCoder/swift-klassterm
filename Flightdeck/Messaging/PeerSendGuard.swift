import Foundation

/// Diagnostic hop bookkeeping and per-sender rate buckets. Hop does not
/// gate sending; rate capacity does. Pure; the clock is passed in.
/// Keyed by `PaneID`, never by `SpawnToken` (SP-12): a
/// respawn mints a fresh token but must not reset the sender's own rate
/// bucket or hop chain.
nonisolated struct PeerSendGuard {
    private struct RateBucket {
        var tokens: Double
        var lastRefillAt: Date
    }

    private var hops: [PaneID: Int] = [:]
    private var buckets: [PaneID: RateBucket] = [:]

    private static let burst = Double(PeerMessageLimits.senderBurst)
    private static let refillPerSecond = 1.0 / PeerMessageLimits.senderRefillInterval

    init() {}

    /// The highest hop offered to `pane` since its last human turn. `0` for
    /// a pane nothing has ever been offered to.
    func peerHop(for pane: PaneID) -> Int {
        hops[pane] ?? 0
    }

    /// Raises `pane`'s hop to `max(current, hop)` - an offer never lowers
    /// it.
    mutating func noteOffered(hop: Int, to pane: PaneID) {
        hops[pane] = max(hops[pane] ?? 0, hop)
    }

    /// Resets `pane`'s hop to 0 - only that pane's.
    mutating func noteHumanTurn(for pane: PaneID) {
        hops[pane] = 0
    }

    /// The hop a send from `sender` would carry: its `peerHop + 1`. A
    /// property of the sender's own causal chain, never of a
    /// (sender, recipient) pair.
    func nextHop(for sender: PaneID) -> Int {
        peerHop(for: sender) + 1
    }

    /// Takes one token from `sender`'s bucket (burst `senderBurst`, one back
    /// every `senderRefillInterval`) when one is available.
    mutating func consumeRateToken(sender: PaneID, at now: Date) -> Bool {
        var bucket = refilledBucket(for: sender, at: now)
        guard bucket.tokens >= 1 else {
            buckets[sender] = bucket
            return false
        }
        bucket.tokens -= 1
        buckets[sender] = bucket
        return true
    }

    private func refilledBucket(for sender: PaneID, at now: Date) -> RateBucket {
        var bucket = buckets[sender] ?? RateBucket(tokens: Self.burst, lastRefillAt: now)
        let elapsed = max(0, now.timeIntervalSince(bucket.lastRefillAt))
        bucket.tokens = min(Self.burst, bucket.tokens + elapsed * Self.refillPerSecond)
        // A backward clock reading must not create refill time when the
        // clock returns to its previous high-water mark.
        bucket.lastRefillAt = max(bucket.lastRefillAt, now)
        return bucket
    }
}
