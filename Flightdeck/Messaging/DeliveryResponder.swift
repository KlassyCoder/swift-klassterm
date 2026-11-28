import Foundation

/// What `HookListener` writes for one `/deliver` request: `body == nil`
/// means an empty `204`; otherwise `200` with this exact body. `offered`
/// names the messages the body carries, so a failed send can requeue them
/// (row D14).
nonisolated struct DeliveryAnswer: Equatable, Sendable {
    let body: Data?
    let offered: [PeerMessageID]
}

/// Whether a `/deliver` request comes from the pane's main session (SP-7,
/// plan section 3.4): `MainSessionPredicate.isMainSession` (no `agent_id`,
/// `cwd` inside the pane folder and not under `.claude/worktrees`), and,
/// when the pane knows its session id, the event's `session_id` is absent
/// or equal to it (row D19).
nonisolated enum DeliveryGate {
    /// Amendment 2 (F9): the event's `session_id`, when present, must be in
    /// `acceptedSessionIDs` (the known id, the pending `/clear` id, and the
    /// id this token's own `/deliver` `SessionStart` introduced); an empty
    /// set accepts any.
    static func isMain(_ event: HookEvent, paneFolder: String, acceptedSessionIDs: Set<UUID>, isContained: (String, String) -> Bool?) -> Bool {
        guard MainSessionPredicate.isMainSession(event, paneFolder: paneFolder, isContained: isContained) else {
            return false
        }
        guard let eventSessionID = event.sessionID else { return true }
        guard !acceptedSessionIDs.isEmpty else { return true }
        return acceptedSessionIDs.contains(eventSessionID)
    }
}

/// Amendment 2 (F6): what a `UserPromptSubmit`'s own `prompt` says it is.
nonisolated enum DeliveryPromptKind: Equatable, Sendable {
    case human
    case flightdeckNudge
    case scheduledPrompt(PeerMessageID)
    case taskNotification
    case unknown
}

/// Amendment 2 (F6): classifies a `UserPromptSubmit` body by its `prompt`,
/// decoded tolerantly with `JSONDecoder`. `.taskNotification` when the
/// trimmed prompt starts `<task-notification>`; `.flightdeckNudge` when it
/// ends with `PeerMessageText.releaseNudge`; `.human` for any other string;
/// `.scheduledPrompt` only for the complete fixed scheduled nudge and its
/// canonical hyphenated UUID, with no surrounding text or whitespace;
/// `.unknown` when absent or not a string (including a non-object body, a
/// non-string `prompt`, or trailing junk after the JSON value - `JSONDecoder`
/// on this toolchain already rejects trailing bytes after the top-level
/// value, measured directly).
nonisolated enum DeliveryPromptClassifier {
    private struct Body: Decodable {
        let prompt: String?
    }

    static func kind(ofUserPromptSubmitBody body: Data) -> DeliveryPromptKind {
        guard let decoded = try? JSONDecoder().decode(Body.self, from: body), let prompt = decoded.prompt else {
            return .unknown
        }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Flightdeck has a user-scheduled prompt waiting (message "
        let suffix = "). Read the attached scheduled request."
        if prompt.hasPrefix(prefix), prompt.hasSuffix(suffix) {
            let identifier = String(prompt.dropFirst(prefix.count).dropLast(suffix.count))
            let bytes = Array(identifier.utf8)
            if bytes.count == 36, bytes.enumerated().allSatisfy({ index, byte in
                if [8, 13, 18, 23].contains(index) { return byte == 45 }
                return (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
            }), let uuid = UUID(uuidString: identifier) {
                return .scheduledPrompt(PeerMessageID(rawValue: uuid))
            }
        }
        if trimmed.hasPrefix("<task-notification>") {
            return .taskNotification
        }
        if trimmed.hasSuffix(PeerMessageText.releaseNudge) {
            return .flightdeckNudge
        }
        return .human
    }
}

/// The exact bytes a `/deliver` answer carries (SP-3): one `JSONEncoder`
/// value, `{"hookSpecificOutput":{"hookEventName":<the request's event>,
/// "additionalContext":<text>}}`, and nothing else. Only `contentEvents`
/// ever carry messages; `SessionStart` carries the instructions; every
/// other event, `Stop` included, is an empty `204`.
nonisolated enum DeliveryResponder {
    static let contentEvents: Set<String> = ["UserPromptSubmit", "PostToolUse"]
    static let confirmingEvents: Set<String> = ["UserPromptSubmit", "SessionStart", "Stop"]

    /// `JSONEncoder` only, one value, no trailing bytes (row D18): a
    /// hand-written `Encodable` wrapper so the emitted object has exactly
    /// `hookSpecificOutput: {hookEventName, additionalContext}` and nothing
    /// else - never a `decision`/`reason` key (M5's hazard).
    static func responseBody(eventName: String, additionalContext: String) -> Data {
        (try? JSONEncoder().encode(Payload(hookEventName: eventName, additionalContext: additionalContext))) ?? Data()
    }

    private struct Payload: Encodable {
        let hookEventName: String
        let additionalContext: String

        enum CodingKeys: String, CodingKey {
            case hookSpecificOutput
        }
        enum SpecificKeys: String, CodingKey {
            case hookEventName, additionalContext
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            var specific = container.nestedContainer(keyedBy: SpecificKeys.self, forKey: .hookSpecificOutput)
            try specific.encode(hookEventName, forKey: .hookEventName)
            try specific.encode(additionalContext, forKey: .additionalContext)
        }
    }
}
