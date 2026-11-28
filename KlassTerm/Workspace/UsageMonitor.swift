import AppKit
import CryptoKit
import Foundation
import Observation

/// Workstream Close and Project Manager, Amendment 2, slice F (revised by
/// Amendment 7): the one app-wide owner of the usage readings the rail's
/// footer shows. Readings live in memory only (decision 7).
///
/// Seams beyond the plan's section 6 signature, added by the test-first
/// stage and reported: `pollingPermitted` (`nil` means "not under the test
/// host"), `wakeCenter` (`nil` means `UsageMonitor.defaultWakeCenter`),
/// `activationCenter` (`nil` means `UsageMonitor.defaultActivationCenter`),
/// `stop()`, and the two readable states `claude`/`codex`.
@MainActor
@Observable
final class UsageMonitor {
    typealias CodexTail = (data: Data, dropFirstLine: Bool)

    @ObservationIgnored var onWeeklyUsageChanged: ((UsageSourceKey) -> Void)?

    private(set) var weeklyEvidenceBySource: [UsageSourceKey: WeeklyUsageEvidence] = [:]

    func weeklyEvidence(for source: UsageSourceKey) -> WeeklyUsageEvidence? {
        weeklyEvidenceBySource[source]
    }

    private struct WeeklySourceKey: Hashable {
        let scope: UsageSourceKey
        let source: ClaudeSourceKey
    }

    private struct WeeklySourcePost {
        let provenanceID: String
        var lastPostAt: Date
        let window: UsageWindow
        let after: Date?
        let atOrBefore: Date
    }

    @ObservationIgnored private var weeklyClaudeSources: [WeeklySourceKey: WeeklySourcePost] = [:]
    @ObservationIgnored private var weeklyResetFloors: [UsageSourceKey: Date] = [:]

    /// Amendment 7 finding 1: one Claude state per config dir (`nil` is the
    /// default dir), never merged across dirs.
    private(set) var claude: [String?: ClaudeUsageState] = [:]
    /// Amendment 7 finding 1: one Codex result per sessions root path.
    private(set) var codex: [String: CodexUsageResult] = [:]

    /// The installed CLIs, cached: computed from `installedKinds` at
    /// `start()` (whether or not polling is permitted) and again on each
    /// activation notification, never per render (Amendment 6 item 6).
    /// `usageRows(now:)` and the Codex refresh read this, never the
    /// closure.
    private(set) var installed: Set<CLIKind> = []

    /// SP-F6's observable: how many poll loops `start()` has launched.
    private(set) var pollLoopStartCount: Int = 0

    @ObservationIgnored let installedKinds: () -> Set<CLIKind>
    /// Amendment 7 finding 8: returns results already parsed (off the main
    /// actor), keyed by sessions root; the main actor only merges.
    @ObservationIgnored private let codexReader: (() async -> [String: CodexUsageResult])?
    @ObservationIgnored private let pollingPermitted: Bool
    @ObservationIgnored private let wakeCenter: NotificationCenter?
    @ObservationIgnored private let activationCenter: NotificationCenter?

    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?

    /// Amendment 7 finding 8: single-flights `refreshCodex()` - a refresh
    /// requested while one is already running awaits that one rather than
    /// starting a second read.
    @ObservationIgnored private var inFlightCodexRefresh: Task<[String: CodexUsageResult], Never>?

    /// Where one kept window came from, per config-dir key and window kind
    /// - internal bookkeeping only, never exposed, since `CLIUsageReading`
    /// itself carries one `observedAt` for the whole reading (the newest
    /// `atOrBefore` among the windows it kept). `after`/`atOrBefore` bound
    /// when the observation behind the window happened: later than `after`
    /// (unknown when `nil`) and no later than `atOrBefore`.
    private struct WindowProvenance {
        let source: ClaudeSourceKey?
        let receivedAt: Date
        let after: Date?
        let atOrBefore: Date
        /// Set when this window, or one it inherited from, replaced a higher
        /// figure on proof (rule 0 or 1); rule 2b.
        let resetFloor: Date?
    }

    /// One source: a spawn token and the payload's `session_id`, normally
    /// one Claude process (Amendment 1 finding 4). A post with no usable
    /// `session_id` is the token's `nil`-session source.
    private struct ClaudeSourceKey: Hashable {
        let token: SpawnToken
        let sessionID: String?
    }

    /// What one source last posted, and the observation interval of its
    /// current snapshot.
    private struct SourcePost {
        var lastPostAt: Date
        var windows: [UsageWindowKind: UsageWindow]
        var after: Date?
        var atOrBefore: Date
    }

    @ObservationIgnored private var claudeProvenance: [String?: [UsageWindowKind: WindowProvenance]] = [:]
    @ObservationIgnored private var claudeSources: [ClaudeSourceKey: SourcePost] = [:]

    private static let pollInterval: Duration = .seconds(60)

    /// The bound on the render-to-receipt latency of one status-line post
    /// (the script's `curl --max-time 4` plus the main-actor hop, with
    /// headroom): the separation two posts from different sources need
    /// before their order counts as proven (SP-U4).
    static let claudeProvenOrderMargin = WeeklyUsagePromptPolicy.claudeProvenOrderMargin

    /// The most sources (spawn token plus session id) whose last post is remembered; the
    /// one with the oldest `lastPostAt` is evicted past it (SP-U5).
    static let claudeSourceLimit = 64

    init(
        codexReader: (() async -> [String: CodexUsageResult])?,
        installedKinds: @escaping () -> Set<CLIKind>,
        pollingPermitted: Bool? = nil,
        wakeCenter: NotificationCenter? = nil,
        activationCenter: NotificationCenter? = nil
    ) {
        self.codexReader = codexReader
        self.installedKinds = installedKinds
        self.pollingPermitted = pollingPermitted ?? !AppRuntimeConfig.isRunningUnderTestHost
        self.wakeCenter = wakeCenter
        self.activationCenter = activationCenter
    }

    /// Idempotent; computes the cached `installed` set whether or not
    /// polling is permitted (Amendment 6 item 6), and never polls under the
    /// test host.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        installed = installedKinds()

        // F26: under the test host `pollingPermitted` is false, and nothing
        // past this point may run - not the poll loop, and not the
        // wake/activation observers either, so a real system notification
        // arriving during a test's settle window can never sneak in a
        // refresh and make `reader.calls` nondeterministic.
        guard pollingPermitted else { return }

        let activation = activationCenter ?? Self.defaultActivationCenter
        activationObserver = activation.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.installed = self?.installedKinds() ?? []
                let _ = Task { [weak self] in
                    await self?.refreshCodex()
                }
            }
        }

        let wake = wakeCenter ?? Self.defaultWakeCenter
        wakeObserver = wake.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let _ = Task { [weak self] in
                    await self?.refreshCodex()
                }
            }
        }

        pollLoopStartCount += 1
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshCodex()
                do {
                    try await Task.sleep(for: Self.pollInterval)
                } catch {
                    return
                }
            }
        }
    }

    /// Cancels the poll loop and removes the observers.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        if let wakeObserver {
            (wakeCenter ?? Self.defaultWakeCenter).removeObserver(wakeObserver)
        }
        wakeObserver = nil
        if let activationObserver {
            (activationCenter ?? Self.defaultActivationCenter).removeObserver(activationObserver)
        }
        activationObserver = nil
        hasStarted = false
    }

    /// Reads every Codex root's already-parsed result and merges it into
    /// `codex`. Amendment 7 finding 8: single-flighted, and a result
    /// replaces the current one only when it is `.reading` at or after the
    /// current reading's `observedAt` - `.none` never replaces anything,
    /// and `.unrecognised` never replaces an existing `.reading`.
    func refreshCodex() async {
        guard installed.contains(.codex) else { return }
        if let inFlightCodexRefresh {
            _ = await inFlightCodexRefresh.value
            return
        }
        let reader = codexReader
        let task = Task { await reader?() ?? [:] }
        inFlightCodexRefresh = task
        let results = await task.value
        inFlightCodexRefresh = nil
        for (root, result) in results {
            mergeCodex(result, forRoot: root)
        }
    }

    private func mergeCodex(_ result: CodexUsageResult, forRoot root: String) {
        let source = UsageSourceKey.codex(sessionsRoot: root)
        if case .reading(let reading) = result {
            // Old callers may supply a plain reading. Production's parser
            // carries the independent week from this same tail scan.
            let sample = reading.weekly ?? reading.windows.first(where: { $0.kind == .week }).map {
                WeeklyUsageWindowSample(window: $0, observedAt: reading.observedAt)
            }
            if let sample,
               weeklyEvidenceBySource[source].map({ sample.observedAt > $0.observedAt }) ?? true {
                weeklyEvidenceBySource[source] = WeeklyUsageEvidence(source: source, usedPercent: sample.window.usedPercent, resetsAt: sample.window.resetsAt, observedAt: sample.observedAt, provenanceID: nil, after: nil)
            }
        }
        defer { onWeeklyUsageChanged?(source) }
        switch result {
        case .none:
            return
        case .reading(let newReading):
            if case .reading(let existing)? = codex[root], newReading.observedAt < existing.observedAt {
                return
            }
            codex[root] = result
        case .unrecognised:
            if case .reading? = codex[root] { return }
            codex[root] = result
        }
    }

    /// Ingests one Claude status-line body. F14/F15: a body that fails to
    /// parse, or carries no usable window, leaves the reading unchanged.
    ///
    /// Amendment 7: `configDir` keys the reading (finding 1). Windows merge
    /// one by one, independently (finding 3). A post from a `source` carries
    /// an observation interval (see `SourcePost`), and per window, in order:
    /// rule 0, the stored window came from the same source (spawn token plus
    /// the payload's `session_id`) and this post is no earlier, so this post
    /// wins; rule 1, this post's observation is provably newer than the
    /// stored one (`claudeProvenOrderMargin` apart), so it wins whatever its
    /// percent or `resets_at`; rule 2, it is provably older, so the stored
    /// window is kept; rule 2b, the reset floor: once a window was replaced
    /// on proof (rule 0 or 1) by a strictly lower figure, the floor is that
    /// post's `atOrBefore`, inherited by every later winner of the window,
    /// and a post whose snapshot was first received before it is kept out
    /// whatever its percent or `resets_at`; rule 3, order unprovable (always
    /// so for a `nil` source), finding 3's rule: a later `resets_at` wins, an
    /// equal one keeps the higher percent, a window missing `resets_at` falls
    /// back to the later receipt. Rules 0 to 2b are what let `/limit-reset`'s
    /// drop through and keep it. The reading's `observedAt` is the newest
    /// `atOrBefore` among the kept windows, the first receipt of the snapshot
    /// behind them, so an identical repost never freshens a figure.
    ///
    /// A new session id under a spawn token whose other key last posted the
    /// same snapshot inherits that snapshot's first receipt (Amendment 2), so
    /// a `/clear` cannot date a stale figure fresh; a new token's stale first
    /// post, and a sibling already evicted from the source table, are not
    /// covered.
    ///
    /// Residuals: a drop that is not provable (within the margin) sets no
    /// floor and rule 3 keeps the higher figure until a changed post proves
    /// order; a stale snapshot first received after the floor wins by rule 3;
    /// a genuine higher figure first received before the floor is kept out
    /// until its source's next changed post.
    func ingestClaudeStatusLine(_ body: Data, receivedAt: Date, configDir: String? = nil, source: SpawnToken? = nil) {
        guard let incomingReading = UsageParsers.claudeReading(fromStatusLineBody: body, receivedAt: receivedAt) else { return }
        publishClaudeWeek(incomingReading, body: body, receivedAt: receivedAt, configDir: configDir, source: source)

        var key: ClaudeSourceKey?
        var after: Date?
        var atOrBefore = receivedAt
        if let source {
            let sourceKey = ClaudeSourceKey(token: source, sessionID: UsageParsers.claudeStatusLineSessionID(fromStatusLineBody: body))
            key = sourceKey
            var incomingByKind: [UsageWindowKind: UsageWindow] = [:]
            for window in incomingReading.windows { incomingByKind[window.kind] = window }
            if var post = claudeSources[sourceKey] {
                let changed = incomingByKind.contains { kind, window in post.windows[kind] != window }
                if changed {
                    post.after = post.lastPostAt
                    post.atOrBefore = receivedAt
                }
                after = post.after
                atOrBefore = post.atOrBefore
                post.lastPostAt = receivedAt
                post.windows = incomingByKind
                claudeSources[sourceKey] = post
            } else {
                // A new key repeating a same-token sibling's current snapshot
                // (a `/clear` re-rendering stale figures) inherits that
                // snapshot's first receipt, never its `after`, so it can only
                // look older. A window the sibling had but this post lacks is
                // not a change, as above.
                let inherited = claudeSources
                    .filter { entry in
                        entry.key.token == source && entry.key != sourceKey
                            && !incomingByKind.contains { kind, window in entry.value.windows[kind] != window }
                    }
                    .values.map(\.atOrBefore)
                    .min()
                atOrBefore = inherited ?? receivedAt
                claudeSources[sourceKey] = SourcePost(lastPostAt: receivedAt, windows: incomingByKind, after: nil, atOrBefore: atOrBefore)
            }
            while claudeSources.count > Self.claudeSourceLimit {
                guard let oldest = claudeSources.min(by: { $0.value.lastPostAt < $1.value.lastPostAt })?.key else { break }
                claudeSources[oldest] = nil
            }
        }

        var windows: [UsageWindowKind: UsageWindow] = [:]
        if case .reading(let existing)? = claude[configDir] {
            for window in existing.windows { windows[window.kind] = window }
        }
        var provenance = claudeProvenance[configDir] ?? [:]
        let margin = Self.claudeProvenOrderMargin

        for incoming in incomingReading.windows {
            guard let existingWindow = windows[incoming.kind], let stored = provenance[incoming.kind] else {
                windows[incoming.kind] = incoming
                provenance[incoming.kind] = WindowProvenance(source: key, receivedAt: receivedAt, after: after, atOrBefore: atOrBefore, resetFloor: nil)
                continue
            }
            let incomingWins: Bool
            var proven = false
            if let key, stored.source == key, receivedAt >= stored.receivedAt {
                incomingWins = true
                proven = true
            } else if let after, after >= stored.atOrBefore.addingTimeInterval(margin) {
                incomingWins = true
                proven = true
            } else if let storedAfter = stored.after, storedAfter >= atOrBefore.addingTimeInterval(margin) {
                incomingWins = false
            } else if let floor = stored.resetFloor, atOrBefore < floor {
                incomingWins = false
            } else if let existingReset = existingWindow.resetsAt, let incomingReset = incoming.resetsAt {
                incomingWins = incomingReset != existingReset ? incomingReset > existingReset : incoming.usedPercent > existingWindow.usedPercent
            } else {
                incomingWins = receivedAt > stored.receivedAt
            }
            if incomingWins {
                var floor = stored.resetFloor
                if proven, incoming.usedPercent < existingWindow.usedPercent {
                    floor = max(stored.resetFloor ?? atOrBefore, atOrBefore)
                }
                windows[incoming.kind] = incoming
                provenance[incoming.kind] = WindowProvenance(source: key, receivedAt: receivedAt, after: after, atOrBefore: atOrBefore, resetFloor: floor)
            }
        }

        claudeProvenance[configDir] = provenance
        let observedAt = provenance.values.map(\.atOrBefore).max() ?? receivedAt
        claude[configDir] = .reading(CLIUsageReading(kind: .claude, windows: Array(windows.values), observedAt: observedAt))
    }

    /// The weekly clock never advances for a five-hour-only post, including
    /// its ordering lower bound. The footer's combined history stays separate.
    private func publishClaudeWeek(_ reading: CLIUsageReading, body: Data, receivedAt: Date, configDir: String?, source: SpawnToken?) {
        let scope = UsageSourceKey.claude(configDir: configDir)
        defer { onWeeklyUsageChanged?(scope) }
        guard let source, let window = reading.windows.first(where: { $0.kind == .week }) else { return }
        let process = ClaudeSourceKey(token: source, sessionID: UsageParsers.claudeStatusLineSessionID(fromStatusLineBody: body))
        let key = WeeklySourceKey(scope: scope, source: process)
        let post: WeeklySourcePost
        if let old = weeklyClaudeSources[key] {
            // Replayed receipts cannot move either endpoint backwards.
            guard receivedAt >= old.lastPostAt else { return }
            let changed = window != old.window
            post = WeeklySourcePost(provenanceID: old.provenanceID, lastPostAt: receivedAt, window: window,
                after: changed ? old.lastPostAt : old.after,
                atOrBefore: changed ? receivedAt : old.atOrBefore)
        } else {
            let inherited = weeklyClaudeSources.filter {
                $0.key.scope == scope && $0.key.source.token == source && $0.value.window == window
            }.values.map(\.atOrBefore).min()
            // A new incarnation after history eviction has no ordering proof,
            // even if the same authenticated process posts again.
            let session = process.sessionID.map { "\($0.utf8.count):\($0)" } ?? "nil"
            let discriminator = source.hex + ":" + session + ":" + UUID().uuidString
            let digest = SHA256.hash(data: Data(discriminator.utf8))
                .map { String(format: "%02x", $0) }.joined()
            post = WeeklySourcePost(provenanceID: digest, lastPostAt: receivedAt, window: window, after: nil, atOrBefore: inherited ?? receivedAt)
        }
        weeklyClaudeSources[key] = post
        while weeklyClaudeSources.count > Self.claudeSourceLimit {
            guard let oldest = weeklyClaudeSources.min(by: { $0.value.lastPostAt < $1.value.lastPostAt })?.key else { break }
            weeklyClaudeSources[oldest] = nil
        }
        let incoming = WeeklyUsageEvidence(source: scope, usedPercent: window.usedPercent, resetsAt: window.resetsAt,
            observedAt: post.atOrBefore, provenanceID: post.provenanceID, after: post.after)
        if let floor = weeklyResetFloors[scope], incoming.observedAt < floor { return }
        if let previous = weeklyEvidenceBySource[scope] {
            let rollover = previous.resetsAt.map { deadline in
                deadline <= receivedAt && incoming.observedAt >= deadline
                    && incoming.resetsAt.map { $0 > deadline } == true
            } ?? false
            guard incoming.observedAt > previous.observedAt,
                  WeeklyUsagePromptPolicy.isNewer(incoming, than: previous) || rollover else { return }
            if WeeklyUsagePromptPolicy.isReplenishment(incoming, after: previous) {
                weeklyResetFloors[scope] = max(weeklyResetFloors[scope] ?? incoming.observedAt, incoming.observedAt)
            }
        }
        weeklyEvidenceBySource[scope] = incoming
    }

    /// R6-7b: the newest event always wins - a yield unconditionally
    /// supersedes whatever `claude[configDir]` held before it, reading or
    /// waiting, and clears that key's window-merge history so a later
    /// reading starts fresh rather than merging against stale windows from
    /// before the yield.
    func noteClaudeYielded(configDir: String? = nil) {
        claude[configDir] = .yielding
        claudeProvenance[configDir] = nil
        let scope = UsageSourceKey.claude(configDir: configDir)
        weeklyEvidenceBySource[scope] = nil
        weeklyResetFloors[scope] = nil
        weeklyClaudeSources = weeklyClaudeSources.filter { $0.key.scope != scope }
        onWeeklyUsageChanged?(scope)
    }
}
