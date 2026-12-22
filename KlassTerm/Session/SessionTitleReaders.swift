import Foundation

// Pane Actions slice 5 (plan section 4.5, as amended by Amendment 1
// section 6): session names read from the CLI's own files, and the pure
// decisions behind live-conversation adoption. Rule 2 is intact: every
// title here comes from a file another program wrote, never from the
// terminal buffer.

/// Title precedence, highest first: a manual `/rename` (`custom-title`),
/// then `agent-name`, then Claude's own `ai-title`, then `summary`
/// (Amendment 1, section 3.1).
nonisolated enum SessionTitleTier: Int, Comparable, Sendable {
    case summary = 1
    case aiTitle = 2
    case agentName = 3
    case customTitle = 4

    static func < (lhs: SessionTitleTier, rhs: SessionTitleTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated struct RankedTitle: Equatable, Sendable {
    let title: String
    let tier: SessionTitleTier
}

/// The newest valid value of each tier found in one transcript window.
nonisolated struct TranscriptTitles: Equatable, Sendable {
    var customTitle: String?
    var agentName: String?
    var aiTitle: String?
    var summary: String?

    /// The highest non-nil tier.
    var best: RankedTitle? {
        if let customTitle { return RankedTitle(title: customTitle, tier: .customTitle) }
        if let agentName { return RankedTitle(title: agentName, tier: .agentName) }
        if let aiTitle { return RankedTitle(title: aiTitle, tier: .aiTitle) }
        if let summary { return RankedTitle(title: summary, tier: .summary) }
        return nil
    }
}

nonisolated enum ClaudeTranscriptTitles {
    /// Property SP-N5: at most this many bytes read per Claude title refresh.
    static let tailWindowBytes = 1_048_576
    /// Property SP-N9: a stored or displayed title is at most this many
    /// `Character`s.
    static let maxTitleCharacters = 256

    private static let newline = UInt8(ascii: "\n")

    /// Bidi embedding, override and isolate controls: U+202A-U+202E and
    /// U+2066-U+2069.
    private static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    /// Slice 5 review, coordinator decision: a title is shown on one line in
    /// the rail and the header, and it comes from a file another program
    /// writes. Every control character (general category Cc, which includes
    /// the newlines) becomes one space, and the bidi controls are removed,
    /// so a title can neither break the row nor reorder the text around it.
    static func sanitized(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if isBidiControl(scalar) { continue }
            if scalar.properties.generalCategory == .control {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// Amendment 1 section 3.1/section 7. `tail` is a byte window read from
    /// the END of a transcript file (never the whole file - SP-N5). Splits
    /// on `\n`; when `dropFirstLine` is true (the window did not start at
    /// byte 0) the first split segment is a fragment and is dropped
    /// UNCONDITIONALLY, even if it happens to parse (row N9). When the data
    /// itself does not end with `\n`, the final segment is a write in
    /// progress and is dropped too (row N24). Every remaining line is
    /// parsed as a whole, top-level JSON object via `JSONSerialization`
    /// (never a synthesized `Decodable`, which throws away a whole line for
    /// one non-string field - section 2.3's measured table) - a line that
    /// fails to parse, whose `type` is unrecognised, or whose value field is
    /// missing/non-string/empty-after-trim is simply skipped, leaving
    /// whatever earlier valid record of that tier already won (row N8, N25).
    /// The newest valid record of a tier, by byte order, wins (row N23,
    /// U-12) because later lines simply overwrite earlier ones as this scans
    /// forward.
    static func scan(tail: Data, dropFirstLine: Bool) -> TranscriptTitles {
        var lines = tail.split(separator: newline, omittingEmptySubsequences: false)

        if let last = tail.last, last != newline {
            // The data does not end with a newline - the last segment is an
            // unterminated write in progress (row N24).
            if !lines.isEmpty {
                lines.removeLast()
            }
        }

        if dropFirstLine, !lines.isEmpty {
            lines.removeFirst()
        }

        var result = TranscriptTitles()
        for lineData in lines {
            guard !lineData.isEmpty else { continue }
            guard let object = try? JSONSerialization.jsonObject(with: Data(lineData), options: []) as? [String: Any] else { continue }
            guard let type = object["type"] as? String else { continue }

            let fieldKey: String
            switch type {
            case "custom-title": fieldKey = "customTitle"
            case "agent-name": fieldKey = "agentName"
            case "ai-title": fieldKey = "aiTitle"
            case "summary": fieldKey = "summary"
            default: continue
            }

            guard let rawValue = object[fieldKey] as? String else { continue }
            let trimmed = sanitized(rawValue).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // SP-N9: truncate by Character, never by unicode scalar or
            // UTF-16 unit, so a multi-scalar grapheme at the boundary is
            // never split (row N36).
            let truncated = String(trimmed.prefix(maxTitleCharacters))

            switch type {
            case "custom-title": result.customTitle = truncated
            case "agent-name": result.agentName = truncated
            case "ai-title": result.aiTitle = truncated
            case "summary": result.summary = truncated
            default: break
            }
        }
        return result
    }
}

nonisolated enum CodexSessionIndex {
    private static let newline = UInt8(ascii: "\n")

    /// Row N11: the index is read whole (it is small - plan section 1.5
    /// measured 9.8 KB) and the LAST line naming `threadID` wins. A
    /// malformed line (including an unterminated final one) fails the JSON
    /// parse and is simply skipped, leaving whichever earlier line already
    /// named the thread (row N13's pure half).
    static func latestName(forThreadID threadID: UUID, index: Data) -> String? {
        var result: String?
        for lineData in index.split(separator: newline, omittingEmptySubsequences: true) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(lineData), options: []) as? [String: Any] else { continue }
            guard let idString = object["id"] as? String, let id = UUID(uuidString: idString), id == threadID else { continue }
            guard let name = object["thread_name"] as? String else { continue }
            result = name
        }
        return result
    }
}

nonisolated enum MainSessionPredicate {
    /// `isContained(candidate, ancestor)`: `true` when `candidate` is
    /// `ancestor` or inside it, `nil` when that cannot be resolved. The main
    /// session is: no `agent_id` (a subagent's own turn never counts,
    /// whatever its `cwd`); a `cwd` that resolves inside the pane folder;
    /// and that `cwd` NOT resolving inside `<paneFolder>/.claude/worktrees`
    /// (a worktree sub-session, row N17 - the discriminating row, since a
    /// worktree sub-session's `cwd` IS inside the pane folder too).
    ///
    /// **The worktrees exclusion only ever EXCLUDES on an explicit `true`.**
    /// `CanonicalPathGuard.contains` fails closed to `false` when either
    /// side cannot be resolved, and `<paneFolder>/.claude/worktrees` usually
    /// does not exist at all - a `false` (or, for this pure predicate's own
    /// contract, `nil`) answer here must NOT be read as "excluded"; it must
    /// leave an otherwise-main event main.
    static func isMainSession(_ event: HookEvent, paneFolder: String, isContained: (String, String) -> Bool?) -> Bool {
        guard event.agentID == nil else { return false }
        guard let cwd = event.cwd else { return false }
        guard isContained(cwd, paneFolder) == true else { return false }
        let worktreesPath = paneFolder + "/.claude/worktrees"
        if isContained(cwd, worktreesPath) == true { return false }
        return true
    }
}

nonisolated enum ClaudeConversationAdoption {
    nonisolated enum Decision: Equatable, Sendable {
        case adopt(UUID)
        case holdPending(UUID)
        case ignore(String)
    }

    /// Amendment 1 section 6's 17-row table, and its own evaluation order,
    /// exactly:
    /// 1. No `session_id` on the event at all: `.ignore("no session id")`.
    /// 2. Not the main session: `.ignore("not the main session")`.
    /// 3. No stored id yet (a Codex pane's first `SessionStart`, or a fresh
    ///    Claude pane that has not minted one): `.ignore("no stored id")`.
    /// 4. `SessionStart`: an id equal to the stored one is a no-op
    ///    (`.ignore("same id")`) BEFORE the source is even read - checked
    ///    before the event-name branch below is reached, which is why row 9
    ///    (a `startup` for the SAME id) reads "same id", not "source
    ///    startup". `resume` adopts; `clear` holds pending; anything else is
    ///    `.ignore("source <source>")`.
    /// 5. `Stop`: an id equal to the pending clear adopts it; otherwise
    ///    `.ignore("no pending clear")`.
    /// 6. Anything else (a Subagent* event, `UserPromptSubmit`, ...):
    ///    `.ignore("not SessionStart or Stop")` - row 14 is the reason this
    ///    step exists SEPARATELY from step 4's same-id check, which applies
    ///    only to `SessionStart`.
    static func decide(event: HookEvent, storedID: UUID?, pendingClearID: UUID?, isMainSession: Bool) -> Decision {
        guard let eventID = event.sessionID else { return .ignore("no session id") }
        guard isMainSession else { return .ignore("not the main session") }
        guard let storedID else { return .ignore("no stored id") }

        switch event.hookEventName {
        case "SessionStart":
            if eventID == storedID { return .ignore("same id") }
            switch event.source {
            case "resume": return .adopt(eventID)
            case "clear": return .holdPending(eventID)
            default: return .ignore("source \(event.source ?? "none")")
            }
        case "Stop":
            if let pendingClearID, eventID == pendingClearID {
                return .adopt(eventID)
            }
            return .ignore("no pending clear")
        default:
            return .ignore("not SessionStart or Stop")
        }
    }
}

nonisolated enum CodexConversationAdoption {
    nonisolated enum Decision: Equatable, Sendable {
        case adopt(UUID)
        case ignore(String)
    }

    /// The Codex adoption decision, in this evaluation order:
    /// 1. No `session_id`: `.ignore("no session id")`.
    /// 2. Not the main session: `.ignore("not the main session")`.
    /// 3. An id equal to the pending (refused-persist) id: `.adopt`, a retry,
    ///    on any event name.
    /// 4. No stored id: `.ignore("no stored id")`; first sight stays with
    ///    `PaneSession.noteDiscoveredSessionID`.
    /// 5. An id equal to the stored one: `.ignore("same id")`; the caller
    ///    marks the generation confirmed.
    /// 6. Anything but `SessionStart`: `.ignore("not SessionStart")`.
    /// 7. `source`, matched exactly and case-sensitively: `startup`, `clear`
    ///    and `fork` adopt (Codex created a thread and the TUI is in it);
    ///    `resume` adopts only once this generation has seen its own stored
    ///    id, because a resume that reports another id before that is
    ///    Codex answering a resume KlassTerm launched with a different
    ///    conversation, not an in-TUI switch; `compact`, absent or any other
    ///    value never adopts.
    static func decide(
        event: HookEvent,
        storedID: UUID?,
        pendingID: UUID?,
        storedIDConfirmedThisGeneration: Bool,
        isMainSession: Bool
    ) -> Decision {
        guard let eventID = event.sessionID else { return .ignore("no session id") }
        guard isMainSession else { return .ignore("not the main session") }
        if let pendingID, eventID == pendingID { return .adopt(eventID) }
        guard let storedID else { return .ignore("no stored id") }
        if eventID == storedID { return .ignore("same id") }
        guard event.hookEventName == "SessionStart" else { return .ignore("not SessionStart") }

        switch event.source {
        case "startup", "clear", "fork":
            return .adopt(eventID)
        case "resume":
            return storedIDConfirmedThisGeneration ? .adopt(eventID) : .ignore("resume before the stored id was confirmed")
        default:
            return .ignore("source \(event.source ?? "none")")
        }
    }
}
