import Foundation
import os

/// Debug instrumentation for the P1 plan's section 8 four-pane backpressure
/// measurement: ticks a lightweight main-queue heartbeat and records how
/// late each tick lands relative to its scheduled time, so a flood in one
/// pane's PTY read loop (which shares the main queue with SwiftUI, per
/// CLAUDE.md's backpressure note) can be measured rather than only
/// eyeballed.
///
/// Gated on `UserDefaults.standard.bool(forKey: "FlightdeckPerfProbe")` -
/// `start()` is a no-op unless that key is set, so this never runs for an
/// ordinary launch. Not wired to any UI; read `latenciesForTesting` (or the
/// `.info` log line each sample emits) from a debugger or a log stream
/// during the manual measurement procedure.
@MainActor
final class MainQueueLatencyProbe {
    static let defaultsKey = "FlightdeckPerfProbe"

    /// F8: `latencies` was an unbounded array before this - at the default
    /// 20ms `sampleInterval` that is ~50 samples/s, and the section 8
    /// measurement procedure this probe exists for runs for up to an hour,
    /// i.e. exactly the condition under which an unbounded array would grow
    /// to ~180,000 `Duration` entries with nothing ever trimming it. This is
    /// a fixed-capacity ring buffer instead: `latencyBuffer`/
    /// `latencyWriteIndex` are the storage, `latencies` (below) is the
    /// public, chronologically-ordered read view over whatever is currently
    /// retained.
    private static let ringBufferCapacity = 6000

    private var task: Task<Void, Never>?
    private var latencyBuffer: [Duration] = []
    private var latencyWriteIndex = 0

    /// Oldest-first snapshot of whatever the ring buffer currently retains -
    /// once `latencyBuffer` fills to `ringBufferCapacity`, this is only the
    /// most recent `ringBufferCapacity` samples, not the full run's history.
    /// Computed on read, not cached, since this is debug instrumentation
    /// read rarely (a debugger, `percentileLatenciesForTesting`), never per
    /// sample.
    var latencies: [Duration] {
        guard latencyBuffer.count == Self.ringBufferCapacity else { return latencyBuffer }
        return Array(latencyBuffer[latencyWriteIndex...] + latencyBuffer[..<latencyWriteIndex])
    }

    /// How often to sample. 20ms by default - frequent enough to catch a
    /// hang shorter than a second, without itself being a meaningful source
    /// of main-queue load.
    private let sampleInterval: Duration

    init(sampleInterval: Duration = .milliseconds(20)) {
        self.sampleInterval = sampleInterval
    }

    /// No-op unless `UserDefaults.standard.bool(forKey: Self.defaultsKey)`
    /// is `true`. Idempotent: calling this again while already running just
    /// restarts sampling from an empty history.
    func start(defaults: UserDefaults = .standard) {
        guard defaults.bool(forKey: Self.defaultsKey) else { return }
        stop()
        latencyBuffer.removeAll()
        latencyWriteIndex = 0

        task = Task { @MainActor [sampleInterval] in
            while !Task.isCancelled {
                let scheduledFor = ContinuousClock.now
                // NEVER `try?`: see `PaneSession.armGeometryBackstop`'s
                // comment, same shape - swallowing cancellation here would
                // let a stopped probe keep sampling one more time after
                // `stop()`.
                do {
                    try await Task.sleep(for: sampleInterval)
                } catch {
                    return
                }
                let observedAt = ContinuousClock.now
                let latency = observedAt - (scheduledFor + sampleInterval)
                if self.latencyBuffer.count < Self.ringBufferCapacity {
                    self.latencyBuffer.append(latency)
                } else {
                    self.latencyBuffer[self.latencyWriteIndex] = latency
                    self.latencyWriteIndex = (self.latencyWriteIndex + 1) % Self.ringBufferCapacity
                }
                Log.perf.info("MainQueueLatencyProbe: tick latency \(latency.description, privacy: .public)")
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Internal, for the manual measurement procedure and any future
    /// automated check: p50/p99 computed from whatever has been sampled so
    /// far. `nil` when nothing has been sampled yet.
    func percentileLatenciesForTesting(_ percentiles: [Double]) -> [Double: Duration] {
        guard !latencies.isEmpty else { return [:] }
        let sorted = latencies.sorted()
        var result: [Double: Duration] = [:]
        for percentile in percentiles {
            let index = min(sorted.count - 1, max(0, Int((percentile * Double(sorted.count)).rounded(.down))))
            result[percentile] = sorted[index]
        }
        return result
    }
}
