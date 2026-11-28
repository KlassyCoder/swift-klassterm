import Foundation

// Workstream Close and Project Manager, Amendment 2, slice F: the usage
// status bar's pure model.

/// Which rate-limit window a reading describes. Codex identifies a window by
/// its `window_minutes`, never by its primary/secondary slot: 300 is the
/// five-hour window, 10080 the week, anything else is labelled from its
/// minutes.
nonisolated enum UsageWindowKind: Equatable, Hashable, Sendable {
    case fiveHour
    case week
    case other(minutes: Int)
}

nonisolated struct UsageWindow: Equatable, Sendable {
    let kind: UsageWindowKind
    /// A percentage (35.0 means 35 %), never a fraction.
    let usedPercent: Double
    let resetsAt: Date?
}

nonisolated struct CLIUsageReading: Equatable, Sendable {
    let kind: CLIKind
    let windows: [UsageWindow]
    let observedAt: Date
    /// Independently timed weekly telemetry; display windows and age retain
    /// their established newest-record semantics.
    var weekly: WeeklyUsageWindowSample? = nil
}

nonisolated struct WeeklyUsageWindowSample: Equatable, Sendable {
    let window: UsageWindow
    let observedAt: Date
}

nonisolated enum CodexUsageResult: Equatable, Sendable {
    case reading(CLIUsageReading)
    case unrecognised
    case none
}

/// Amendment 2/6: the pure parsers over a Codex session tail or a Claude
/// status-line body, plus the shared window-validation guard (`window(...)`)
/// both parsers route every extracted window through (SP-F3, SP-F4).
nonisolated enum UsageParsers {
    /// Separate weekly extraction; existing display selection is unchanged.
    static func codexWeeklyEvidence(fromTails tails: [(data: Data, dropFirstLine: Bool)], source: UsageSourceKey) -> WeeklyUsageEvidence? {
        guard case .codex = source,
              case .reading(let reading) = codexResult(fromTails: tails),
              let weekly = reading.weekly else { return nil }
        return WeeklyUsageEvidence(source: source, usedPercent: weekly.window.usedPercent, resetsAt: weekly.window.resetsAt, observedAt: weekly.observedAt, provenanceID: nil, after: nil)
    }

    private static let isoWithFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// One qualifying `token_count` record from a Codex session file: its own
    /// timestamp and whatever windows it yielded (possibly none, for a
    /// schema-drifted record).
    private struct CodexRecord {
        let timestamp: Date
        let windows: [UsageWindow]
    }

    /// Splits a tail into whole lines only (F5/SP-F5): the final segment is
    /// always dropped (either a genuinely unterminated line, or the empty
    /// remainder after a trailing newline), and `dropFirstLine` additionally
    /// drops the first segment (the tail window cut it mid-line).
    private static func wholeLines(_ data: Data, dropFirstLine: Bool) -> [Data] {
        guard !data.isEmpty else { return [] }
        var parts = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
        if !parts.isEmpty { parts.removeLast() }
        if dropFirstLine, !parts.isEmpty { parts.removeFirst() }
        return parts
    }

    private static func codexWindow(_ dict: [String: Any], observedAt: Date) -> UsageWindow? {
        guard let usedPercent = dict["used_percent"] as? Double else { return nil }
        guard let minutesValue = dict["window_minutes"] as? Double else { return nil }
        let minutes = Int(minutesValue)
        let kind: UsageWindowKind
        switch minutes {
        case 300: kind = .fiveHour
        case 10_080: kind = .week
        default: kind = .other(minutes: minutes)
        }
        let resetsAtEpoch = dict["resets_at"] as? Double
        let windowSeconds = Double(minutes) * 60
        return window(kind: kind, usedPercent: usedPercent, resetsAtEpoch: resetsAtEpoch, observedAt: observedAt, windowSeconds: windowSeconds)
    }

    /// Parses one raw JSON line into a qualifying Codex record: `type ==
    /// "event_msg"`, `payload.type == "token_count"`, and a non-null
    /// `payload.rate_limits` object. A record with `rate_limits` missing or
    /// `null` (measured F6) is not a candidate at all - it is neither a
    /// reading nor drift, it simply is not returned here.
    private static func parseCodexRecord(_ line: Data) -> CodexRecord? {
        guard let raw = try? JSONSerialization.jsonObject(with: line), let object = raw as? [String: Any] else { return nil }
        guard object["type"] as? String == "event_msg" else { return nil }
        guard let payload = object["payload"] as? [String: Any], payload["type"] as? String == "token_count" else { return nil }
        guard let timestampText = object["timestamp"] as? String, let timestamp = isoWithFraction.date(from: timestampText) else { return nil }
        guard let rateLimitsValue = payload["rate_limits"], !(rateLimitsValue is NSNull) else { return nil }
        guard let rateLimits = rateLimitsValue as? [String: Any] else { return nil }

        var windows: [UsageWindow] = []
        if let primary = rateLimits["primary"] as? [String: Any], let window = codexWindow(primary, observedAt: timestamp) {
            windows.append(window)
        }
        if let secondary = rateLimits["secondary"] as? [String: Any], let window = codexWindow(secondary, observedAt: timestamp) {
            windows.append(window)
        }
        return CodexRecord(timestamp: timestamp, windows: windows)
    }

    /// One session tail's worth of Codex records. Amendment 6 item 5's gap:
    /// the plan named `codexResult(fromTails:)` with no signature - this is
    /// it, combining every qualifying record across every tail and keeping
    /// the newest one that produced at least one valid window (section 2
    /// decision 6: "a drifted tail does not hide a valid one").
    static func codexResult(fromTails tails: [(data: Data, dropFirstLine: Bool)]) -> CodexUsageResult {
        var candidates: [CodexRecord] = []
        for tail in tails {
            for line in wholeLines(tail.data, dropFirstLine: tail.dropFirstLine) {
                if let record = parseCodexRecord(line) {
                    candidates.append(record)
                }
            }
        }
        guard !candidates.isEmpty else { return .none }
        let ordered = candidates.sorted(by: { $0.timestamp > $1.timestamp })
        let weekly = ordered.lazy.compactMap { record -> WeeklyUsageWindowSample? in
            guard let window = record.windows.first(where: { $0.kind == .week }) else { return nil }
            return WeeklyUsageWindowSample(window: window, observedAt: record.timestamp)
        }.first
        for candidate in ordered {
            if !candidate.windows.isEmpty {
                return .reading(CLIUsageReading(kind: .codex, windows: candidate.windows, observedAt: candidate.timestamp, weekly: weekly))
            }
        }
        return .unrecognised
    }

    static func codexResult(fromTail data: Data, dropFirstLine: Bool) -> CodexUsageResult {
        codexResult(fromTails: [(data: data, dropFirstLine: dropFirstLine)])
    }

    private static func claudeWindow(_ dict: [String: Any], kind: UsageWindowKind, observedAt: Date, windowSeconds: Double) -> UsageWindow? {
        guard let usedPercent = dict["used_percentage"] as? Double else { return nil }
        let resetsAtEpoch = dict["resets_at"] as? Double
        return window(kind: kind, usedPercent: usedPercent, resetsAtEpoch: resetsAtEpoch, observedAt: observedAt, windowSeconds: windowSeconds)
    }

    /// The Claude status-line body: `rate_limits.five_hour`/`.seven_day`,
    /// each independently validated through `window(...)`. `nil` when the
    /// body is not exactly one JSON object (F14: not JSON, trailing junk,
    /// two objects back to back, a top-level array) or carries no usable
    /// window at all (F15).
    static func claudeReading(fromStatusLineBody data: Data, receivedAt: Date) -> CLIUsageReading? {
        guard let raw = try? JSONSerialization.jsonObject(with: data), let object = raw as? [String: Any] else { return nil }
        guard let rateLimits = object["rate_limits"] as? [String: Any] else { return nil }

        var windows: [UsageWindow] = []
        if let fiveHour = rateLimits["five_hour"] as? [String: Any],
           let window = claudeWindow(fiveHour, kind: .fiveHour, observedAt: receivedAt, windowSeconds: 18_000) {
            windows.append(window)
        }
        if let sevenDay = rateLimits["seven_day"] as? [String: Any],
           let window = claudeWindow(sevenDay, kind: .week, observedAt: receivedAt, windowSeconds: 604_800) {
            windows.append(window)
        }
        guard !windows.isEmpty else { return nil }
        return CLIUsageReading(kind: .claude, windows: windows, observedAt: receivedAt)
    }

    /// Plan Amendment 1, finding 4 (SP-U17): the most UTF-8 bytes a status
    /// line's `session_id` may carry and still split a source. It bounds the
    /// memory one remembered source key holds.
    static let claudeSessionIDByteLimit = 128

    /// Plan Amendment 1, finding 4 (SP-U17): the status-line payload's
    /// `session_id`, used only to split one spawn token's posts into
    /// per-process sources. Same single-object rule as `claudeReading`; `nil`
    /// when the body is not exactly one JSON object, or `session_id` is
    /// absent, not a string, empty, or longer than `claudeSessionIDByteLimit`
    /// UTF-8 bytes (bytes, not characters).
    static func claudeStatusLineSessionID(fromStatusLineBody data: Data) -> String? {
        guard let raw = try? JSONSerialization.jsonObject(with: data), let object = raw as? [String: Any] else { return nil }
        guard let value = object["session_id"] as? String, !value.isEmpty, value.utf8.count <= claudeSessionIDByteLimit else { return nil }
        return value
    }

    /// The shared window guard (SP-F3, SP-F4): rejects a non-finite or
    /// negative percentage (never clamped, never guessed), and rejects a
    /// `resetsAtEpoch` whose distance from `observedAt` exceeds `windowSeconds
    /// + 300` (a unit error or a stale/mismatched window) - but never rejects
    /// a reset already in the past (F9 shows that as "reset").
    static func window(kind: UsageWindowKind, usedPercent: Double, resetsAtEpoch: Double?, observedAt: Date, windowSeconds: Double) -> UsageWindow? {
        guard usedPercent.isFinite, usedPercent >= 0 else { return nil }
        guard let resetsAtEpoch else {
            return UsageWindow(kind: kind, usedPercent: usedPercent, resetsAt: nil)
        }
        guard resetsAtEpoch.isFinite else { return nil }
        let resetsAt = Date(timeIntervalSince1970: resetsAtEpoch)
        let delta = resetsAt.timeIntervalSince(observedAt)
        guard delta <= windowSeconds + 300 else { return nil }
        return UsageWindow(kind: kind, usedPercent: usedPercent, resetsAt: resetsAt)
    }
}

nonisolated enum ClaudeUsageState: Equatable, Sendable {
    case waiting
    case yielding
    case reading(CLIUsageReading)
}

nonisolated struct UsageProgressModel: Equatable, Sendable {
    let label: String
    let valueText: String
    /// A finite value in `0...1`, ready for `ProgressView`.
    let fraction: Double
    /// Sidebar Polish (2026-10-14): "resets in 2h 46m", the time left until
    /// this window resets, from `UsageFormatting.resetCountdownText`. `nil`
    /// when the reading carries no reset time, or the reset has already
    /// passed (`valueText` then reads "reset" on its own).
    var resetText: String? = nil
}

/// One footer row. Amendment 7 finding 1: a CLI can have several rows (one
/// per Claude config dir, one per Codex sessions root), so identity is the
/// pair `(kind, scope)`, never the kind alone. `scope` is the config dir or
/// root the row describes, `nil` for the default one.
nonisolated struct UsageRowModel: Equatable, Identifiable, Sendable {
    let kind: CLIKind
    let scope: String?
    /// Rail Header and Usage Text Polish: the row's name (CLI plus any
    /// multi-key suffix, e.g. "Claude (D1)"), rendered bold by
    /// `UsageStatusBar.summary(label:detail:)`.
    let label: String
    /// What follows the label in the visible summary: for a status row, the
    /// unchanged message; for a reading, every window with no progress bar
    /// (SP-3) plus the age.
    let detail: String
    /// The full reading; the row's VoiceOver label; never rendered visibly.
    let text: String
    let isStale: Bool
    let sessionProgress: UsageProgressModel?
    let weeklyProgress: UsageProgressModel?

    init(
        kind: CLIKind,
        scope: String? = nil,
        label: String,
        detail: String,
        text: String,
        isStale: Bool,
        sessionProgress: UsageProgressModel? = nil,
        weeklyProgress: UsageProgressModel? = nil
    ) {
        self.kind = kind
        self.scope = scope
        self.label = label
        self.detail = detail
        self.text = text
        self.isStale = isStale
        self.sessionProgress = sessionProgress
        self.weeklyProgress = weeklyProgress
    }

    var id: String {
        "\(kind.rawValue)|\(scope ?? "")"
    }
}

/// Amendment 2 section 3, completed by Amendment 6 item 7: the footer's
/// text, entirely pure over the two CLI states and `now`.
nonisolated enum UsageFormatting {
    /// Usage MCP Tool and Reset Fix: a reading older than this many seconds
    /// is stale, in the footer and in `get_usage` alike.
    static let staleAfterSeconds: TimeInterval = 3_600

    /// Amendment 7 finding 1: `claude` is keyed by config dir (`nil` is the
    /// default) and `codex` by sessions root. A CLI with only one key
    /// (however that key is spelled) shows one unlabelled row; with several
    /// keys, every OTHER row is labelled by its key's last path component -
    /// EXCEPT the default one, which stays unlabelled even among several
    /// (Claude's default is structurally distinct, the `nil` key; Codex has
    /// no such marker in a `[String: CodexUsageResult]`, so `defaultCodexRoot`
    /// names it explicitly). `scope` (the row's identity, for `Identifiable`)
    /// is still populated on every row once a CLI has several keys,
    /// including the unlabelled default one - only the TEXT differs.
    ///
    /// `defaultCodexRoot` defaults to `nil`, under which no key is treated
    /// as the default: in the multi-key case every root is then labelled,
    /// including the one that is actually the default - reachable only by a
    /// caller that omits the argument, since production
    /// (`PaneWorkspace.usageRows`) always supplies the real one from
    /// `CodexSessionTails.defaultSessionsRoot`.
    static func rows(installed: Set<CLIKind>, claude: [String?: ClaudeUsageState], codex: [String: CodexUsageResult], now: Date, defaultCodexRoot: String? = nil) -> [UsageRowModel] {
        var rows: [UsageRowModel] = []
        if installed.contains(.claude) {
            rows.append(contentsOf: claudeRows(claude, now: now))
        }
        if installed.contains(.codex) {
            rows.append(contentsOf: codexRows(codex, defaultCodexRoot: defaultCodexRoot, now: now))
        }
        return rows
    }

    private static func claudeRows(_ claude: [String?: ClaudeUsageState], now: Date) -> [UsageRowModel] {
        let keys = claude.isEmpty ? [nil] : claude.keys.sorted { ($0 ?? "") < ($1 ?? "") }
        let labelled = keys.count > 1
        return keys.map { key in
            let state = claude[key] ?? .waiting
            let suffix = (labelled ? key.map { " (\(($0 as NSString).lastPathComponent))" } : nil) ?? ""
            return claudeRow(state, scope: labelled ? key : nil, suffix: suffix, now: now)
        }
    }

    private static func codexRows(_ codex: [String: CodexUsageResult], defaultCodexRoot: String?, now: Date) -> [UsageRowModel] {
        guard !codex.isEmpty else {
            return [codexRow(.none, scope: nil, suffix: "", now: now)]
        }
        let keys = codex.keys.sorted()
        let labelled = keys.count > 1
        return keys.map { key in
            let result = codex[key] ?? .none
            let suffix = (labelled && key != defaultCodexRoot) ? " (\(URL(fileURLWithPath: key).deletingLastPathComponent().lastPathComponent))" : ""
            return codexRow(result, scope: labelled ? key : nil, suffix: suffix, now: now)
        }
    }

    private static func claudeRow(_ state: ClaudeUsageState, scope: String?, suffix: String, now: Date) -> UsageRowModel {
        switch state {
        case .waiting:
            return UsageRowModel(kind: .claude, scope: scope, label: "Claude\(suffix)", detail: "shows after a Claude reply", text: "Claude\(suffix) · shows after a Claude reply", isStale: false)
        case .yielding:
            return UsageRowModel(kind: .claude, scope: scope, label: "Claude\(suffix)", detail: "your own status line is set", text: "Claude\(suffix) · your own status line is set", isStale: false)
        case .reading(let reading):
            return readingRow(id: .claude, label: "Claude\(suffix)", scope: scope, reading: reading, now: now)
        }
    }

    private static func codexRow(_ result: CodexUsageResult, scope: String?, suffix: String, now: Date) -> UsageRowModel {
        switch result {
        case .none:
            return UsageRowModel(kind: .codex, scope: scope, label: "Codex\(suffix)", detail: "no usage recorded yet", text: "Codex\(suffix) · no usage recorded yet", isStale: false)
        case .unrecognised:
            return UsageRowModel(kind: .codex, scope: scope, label: "Codex\(suffix)", detail: "usage format not recognised", text: "Codex\(suffix) · usage format not recognised", isStale: false)
        case .reading(let reading):
            return readingRow(id: .codex, label: "Codex\(suffix)", scope: scope, reading: reading, now: now)
        }
    }

    /// SP-3: the bar and the detail's exclusion come from ONE index set
    /// (`barred`) so a window can never be dropped from both (excluding by
    /// kind would lose a second window of an already-barred kind, D15).
    private static func readingRow(id: CLIKind, label: String, scope: String?, reading: CLIUsageReading, now: Date) -> UsageRowModel {
        let orderedWindows = reading.windows.sorted { windowSeconds($0.kind) < windowSeconds($1.kind) }
        let sessionIndex = orderedWindows.firstIndex { $0.kind == .fiveHour }
        let weeklyIndex = orderedWindows.firstIndex { $0.kind == .week }
        let barred = Set([sessionIndex, weeklyIndex].compactMap { $0 })
        let windowTexts = orderedWindows.map { windowText($0, now: now) }
        let age = ageText(observedAt: reading.observedAt, now: now)
        let text = ([label] + windowTexts + [age]).joined(separator: " · ")
        let detail = (windowTexts.indices.filter { !barred.contains($0) }.map { windowTexts[$0] } + [age]).joined(separator: " · ")
        let isStale = now.timeIntervalSince(reading.observedAt) > staleAfterSeconds
        let sessionProgress = sessionIndex.map { progress(for: orderedWindows[$0], now: now) }
        let weeklyProgress = weeklyIndex.map { progress(for: orderedWindows[$0], now: now) }
        return UsageRowModel(
            kind: id,
            scope: scope,
            label: label,
            detail: detail,
            text: text,
            isStale: isStale,
            sessionProgress: sessionProgress,
            weeklyProgress: weeklyProgress
        )
    }

    private static func windowSeconds(_ kind: UsageWindowKind) -> Double {
        switch kind {
        case .fiveHour: return 18_000
        case .week: return 604_800
        case .other(let minutes): return Double(minutes) * 60
        }
    }

    private static func windowLabel(_ kind: UsageWindowKind) -> String {
        switch kind {
        case .fiveHour: return "5h"
        case .week: return "week"
        case .other(let minutes):
            if minutes % 1_440 == 0 { return "\(minutes / 1_440)d" }
            if minutes % 60 == 0 { return "\(minutes / 60)h" }
            return "\(minutes)m"
        }
    }

    private static func percentText(_ percent: Double) -> String {
        if percent > 100 { return "100%+" }
        return String(format: "%.1f%%", percent)
    }

    /// F9: a window whose `resetsAt` has already passed reads "<label>
    /// reset" instead of its percentage; the row itself is not stale for
    /// that (row staleness is age-only, see `readingRow`).
    private static func windowText(_ window: UsageWindow, now: Date) -> String {
        let label = windowLabel(window.kind)
        if let resetsAt = window.resetsAt, resetsAt <= now {
            return "\(label) reset"
        }
        return "\(label) \(percentText(window.usedPercent))"
    }

    /// Produces a native progress value only for known semantic windows.
    /// `text` and `detail` remain independently derived above, preserving
    /// their established reset and unknown-window wording exactly.
    private static func progress(for window: UsageWindow, now: Date) -> UsageProgressModel {
        let label = windowLabel(window.kind)
        if let resetsAt = window.resetsAt, resetsAt <= now {
            return UsageProgressModel(label: label, valueText: "reset", fraction: 0)
        }
        return UsageProgressModel(
            label: label,
            valueText: percentText(window.usedPercent),
            fraction: min(max(window.usedPercent / 100, 0), 1),
            resetText: window.resetsAt.map { resetCountdownText(until: $0, now: now) }
        )
    }

    /// Sidebar Polish (2026-10-14), user request: how long until a window
    /// resets. Floored to the minute, then shown at two units at most:
    /// "resets in <1m", "resets in 12m", "resets in 2h 46m" under a day,
    /// "resets in 5d 21h" from a day. Only ever called for a reset still in
    /// the future (`progress(for:now:)` handles a passed one first), but a
    /// non-positive interval reads "<1m" rather than going negative. Moves
    /// on the rail footer's one-minute ticker, which is what `now` is.
    static func resetCountdownText(until resetsAt: Date, now: Date) -> String {
        let totalMinutes = Int(max(0, resetsAt.timeIntervalSince(now)) / 60)
        guard totalMinutes > 0 else { return "resets in <1m" }
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "resets in \(days)d \(hours)h" }
        if hours > 0 { return "resets in \(hours)h \(minutes)m" }
        return "resets in \(minutes)m"
    }

    /// R6-7d: "N min ago" for 0-59 min, "N h ago" (floored) for 1-47 h, "N d
    /// ago" (floored) from 48 h; more than 5 minutes in the future reads
    /// "time unknown", and a smaller future skew reads "0 min ago" rather
    /// than a negative age.
    private static func ageText(observedAt: Date, now: Date) -> String {
        let delta = now.timeIntervalSince(observedAt)
        guard delta >= -300 else { return "time unknown" }
        let clamped = max(0, delta)
        let minutes = Int(clamped / 60)
        if minutes < 60 { return "\(minutes) min ago" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours) h ago" }
        let days = hours / 24
        return "\(days) d ago"
    }
}
