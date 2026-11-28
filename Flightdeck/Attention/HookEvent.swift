import Foundation

/// One hook POST body, decoded from the raw JSON Claude Code's hook
/// mechanism sends via curl - `HookListener` hands the exact, unmodified
/// bytes off the wire to `decode(_:)` below, per the P3 plan's wire
/// contract (section 1.4): "the raw hook JSON, unmodified."
///
/// Carries only the base-payload fields (`mh()` in the real 2.1.226 binary,
/// P3 plan section 0.H) that `PaneAttentionSignal.applying(_:kind:at:)` and
/// `AttentionCenter.route` actually read, plus (Pane Actions slice 1)
/// `permission_mode` and `agent_type`, which only the needs-you raise
/// diagnostic reads. `effort` is still not modeled.
///
/// **Hand-written `Decodable`, never synthesized**, per the plan's explicit
/// instruction (section 2.1's table, and the "things that matter most"
/// list item 10): `session_id` decodes as `String` FIRST, then
/// `UUID(uuidString:)` - never `container.decode(UUID.self, forKey:
/// .sessionID)`, which would THROW the entire event away (taking every
/// other field with it, including `hookEventName`) the moment a future
/// Claude Code build ever sends a `session_id` that is not a bare UUID
/// string. A `nil` `sessionID` on a successfully-decoded `HookEvent` is a
/// normal, tolerated outcome; `decode(_:)` returning `nil` for the WHOLE
/// event is reserved for genuinely malformed/non-JSON bytes or a missing
/// `hook_event_name` - matrix row 10.
///
/// **P3 review F12: this tolerance is not `session_id`-only.** Every OTHER
/// optional string field below (`promptID`, `agentID`, `notificationType`,
/// `message`, `toolName`, `cwd`) goes through `decodeTolerantString(_:forKey:)`
/// for the identical reason - `decodeIfPresent(String.self, ...)` alone
/// THROWS (taking the whole event with it, same as the forbidden
/// `UUID.self` form above) the moment a field is present with a non-string
/// value, e.g. a future Claude Code build sending `"prompt_id": 42`. Only
/// `hookEventName` itself is NOT tolerant: it is the one field `decode(_:)`'s
/// own doc comment already documents as fatal to the whole event, matching
/// matrix row 10 ("malformed / non-JSON body -> 400").
nonisolated struct HookEvent: Sendable, Equatable, Decodable {
    let hookEventName: String
    let sessionID: UUID?
    let promptID: String?
    let agentID: String?
    /// Present only on a `Notification` event - the field
    /// `PaneAttentionSignal.raisingNotificationTypes` matches against
    /// (measured fact D's value list).
    let notificationType: String?
    /// Present only on a `Notification` event - human-readable text, used
    /// as `needsYouReason` when nothing more specific applies.
    let message: String?
    /// Present on `PreToolUse`/`PermissionRequest`. Not read by this phase's
    /// state machine today; carried through because it costs nothing and a
    /// future UI ("needs you: wants to run `rm -rf`") will want it.
    let toolName: String?
    let cwd: String?
    /// The CLI's own transcript path, present on every Codex payload (F5)
    /// and on Claude Code's too. **Slice A carries it and reads it
    /// nowhere**; Slice B's reviewer resolution reads it, and the reason it
    /// is carried rather than derived is that a payload-supplied path means
    /// Flightdeck never scans a rollout root guessing which file belongs to
    /// a pane.
    let transcriptPath: String?
    /// `SessionStart` only: `"startup"` on a fresh launch, `"resume"` on a
    /// resume (F5, measured against codex-cli 0.155.0).
    let source: String?
    /// Pane Actions slice 1: `permission_mode`, carried verbatim and read
    /// only by `PaneAttentionSignal.raiseDiagnostic(event:paneID:)`. Never
    /// parsed into an enum and never a raising input: a `PermissionRequest`
    /// in auto mode was measured to be a genuine escalation (plan 1.6).
    let permissionMode: String?
    /// Pane Actions slice 1: `agent_type`, present on a subagent's payload
    /// alongside `agent_id`. Read only by the raise diagnostic.
    let agentType: String?
    /// Background Agent Attention (2026-09-25): `background_tasks`, carried
    /// by Claude Code 2.1.280's `Stop` and `SubagentStop` ([V binary] and
    /// [V probe]/[V probe2], plan section 0.1 and Amendment 1 section 2) -
    /// in-flight background work registered in the session at the moment
    /// the hook fired: running subagents this app spins for, plus `shell`
    /// entries (a plain background command, OR the CLI's own Monitor tool
    /// - [V probe2] found the two indistinguishable by type) and
    /// `monitor`/`workflow` entries this app never spins for but still
    /// counts toward whether Done should wait. `PaneAttentionSignal
    /// .subagentSnapshot(_:excluding:)` is the only reader; `StopFailure`
    /// never carries this field ([V binary]).
    let backgroundTasks: [HookBackgroundTask]?
    /// Inter-Session Messaging, Slice B: `tool_use_id` on `PostToolUse`,
    /// equal to the MCP call id of the tool call it follows (plan M14) - what
    /// confirms a `receive_messages` offer. Read only by `MessageCenter`.
    ///
    /// Test-first checkpoint: carried by the memberwise initializer, not
    /// yet decoded.
    let toolUseID: String?

    private enum CodingKeys: String, CodingKey {
        case hookEventName = "hook_event_name"
        case sessionID = "session_id"
        case promptID = "prompt_id"
        case agentID = "agent_id"
        case notificationType = "notification_type"
        case message
        case toolName = "tool_name"
        case cwd
        case transcriptPath = "transcript_path"
        case source
        case permissionMode = "permission_mode"
        case agentType = "agent_type"
        case backgroundTasks = "background_tasks"
        /// Inter-Session Messaging, Slice B: `PostToolUse`'s call id, equal
        /// to the MCP call id of the tool call it follows (plan M14).
        case toolUseID = "tool_use_id"
        /// Codex's turn key. **No Codex payload carries `prompt_id`** (F6,
        /// measured): the same `turn_id` appears on `UserPromptSubmit`,
        /// `PreToolUse`, `PermissionRequest`, `PostToolUse` and `Stop`
        /// within one turn. It decodes into `promptID`, so the whole
        /// working/idle machine and the `stoppedPromptIDs` reordering
        /// defence work for a Codex pane without knowing which CLI sent
        /// the event.
        case turnID = "turn_id"
    }

    /// Plain memberwise construction for tests - `PaneAttentionSignalTests`
    /// builds `HookEvent` values directly rather than round-tripping through
    /// JSON for every case, since the state machine under test is
    /// `PaneAttentionSignal.applying(_:kind:at:)`, not this type's own decoder.
    init(
        hookEventName: String,
        sessionID: UUID? = nil,
        promptID: String? = nil,
        agentID: String? = nil,
        notificationType: String? = nil,
        message: String? = nil,
        toolName: String? = nil,
        cwd: String? = nil,
        transcriptPath: String? = nil,
        source: String? = nil,
        permissionMode: String? = nil,
        agentType: String? = nil,
        backgroundTasks: [HookBackgroundTask]? = nil,
        toolUseID: String? = nil
    ) {
        self.hookEventName = hookEventName
        self.sessionID = sessionID
        self.promptID = promptID
        self.agentID = agentID
        self.notificationType = notificationType
        self.message = message
        self.toolName = toolName
        self.cwd = cwd
        self.transcriptPath = transcriptPath
        self.source = source
        self.permissionMode = permissionMode
        self.agentType = agentType
        self.backgroundTasks = backgroundTasks
        self.toolUseID = toolUseID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hookEventName = try container.decode(String.self, forKey: .hookEventName)
        // Rule 10, restated at the point it actually matters: `String` first,
        // then `UUID(uuidString:)`. `decodeIfPresent(UUID.self, ...)` was
        // deliberately NOT used here for the same reason - `Foundation`'s
        // `UUID: Decodable` conformance still THROWS on a present-but-
        // malformed string rather than yielding `nil`, so it offers no
        // protection over the forbidden form.
        if let sessionIDString = Self.decodeTolerantString(container, forKey: .sessionID) {
            sessionID = UUID(uuidString: sessionIDString)
        } else {
            sessionID = nil
        }
        // F6: no Codex payload carries `prompt_id`, so `turn_id` is the
        // fallback - `prompt_id` wins when both are present (Claude Code
        // never sends `turn_id` at all, so this is vacuous for it), and
        // neither present still yields `nil` rather than a fabricated id.
        promptID = Self.decodeTolerantString(container, forKey: .promptID)
            ?? Self.decodeTolerantString(container, forKey: .turnID)
        agentID = Self.decodeTolerantString(container, forKey: .agentID)
        notificationType = Self.decodeTolerantString(container, forKey: .notificationType)
        message = Self.decodeTolerantString(container, forKey: .message)
        toolName = Self.decodeTolerantString(container, forKey: .toolName)
        cwd = Self.decodeTolerantString(container, forKey: .cwd)
        transcriptPath = Self.decodeTolerantString(container, forKey: .transcriptPath)
        source = Self.decodeTolerantString(container, forKey: .source)
        // Pane Actions slice 1: same F12 tolerance as every other optional
        // string field above - a non-string value is a per-field `nil`,
        // never the whole event.
        permissionMode = Self.decodeTolerantString(container, forKey: .permissionMode)
        agentType = Self.decodeTolerantString(container, forKey: .agentType)
        // P1-P5: the SAME per-field tolerance as every string field above,
        // one level up - `decodeIfPresent([HookBackgroundTask].self, ...)`
        // alone would THROW (taking the whole event with it via `decode
        // (_:)`'s own `try?`) the moment the key is present with a wrong
        // top-level shape (a string, a number, an object, P3) or an array
        // element that is not a JSON object at all (P4 - `HookBackgroundTask
        // .init(from:)` requires a keyed container, so a bare `3` in the
        // array throws while decoding THAT element, which propagates out of
        // the whole array decode). Wrapping in `try?` and re-flattening with
        // `?? nil` tells "key absent" (P1, the ordinary `nil` from
        // `decodeIfPresent` itself) apart from "key present but the wrong
        // shape" (P3/P4, the `try?` catching the throw) without losing
        // either - both end up `nil` here, and neither takes `hookEventName`
        // or any other field down with it. A malformed INDIVIDUAL entry
        // (P5: a missing or wrong-typed `id`/`type`/`status`) does not fall
        // into this path at all - `HookBackgroundTask.init(from:)` itself
        // never throws for that, so the array decodes with that one element
        // present, its bad field(s) `nil`.
        backgroundTasks = (try? container.decodeIfPresent([HookBackgroundTask].self, forKey: .backgroundTasks)) ?? nil
        toolUseID = Self.decodeTolerantString(container, forKey: .toolUseID)
    }

    /// F12's fix, factored out to one helper every optional string field
    /// above shares: `decodeIfPresent(String.self, forKey:)` alone THROWS
    /// (propagating out of `init(from:)` and taking the whole event with it
    /// via `decode(_:)`'s `try?`) when the key is present with a non-string
    /// value. Wrapping the call in `try?` and unwrapping ONE level tells the
    /// two failure shapes apart: the OUTER optional is `nil` only when the
    /// call actually threw (wrong type - tolerated as a per-field `nil`
    /// here); the INNER optional is `nil` when the key was simply absent
    /// (already the ordinary, non-throwing `decodeIfPresent` outcome, passed
    /// through unchanged).
    private static func decodeTolerantString(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> String? {
        if let value = try? container.decodeIfPresent(String.self, forKey: key) {
            return value
        }
        return nil
    }

    /// `nil` on malformed/non-JSON-object bytes, or when the one mandatory
    /// field (`hook_event_name`) is absent or not a string - matrix row 10:
    /// "malformed / non-JSON body -> 400, no state change." `HookListener`
    /// is what actually turns a `nil` here into the 400 response; this
    /// method itself has no knowledge of HTTP status codes.
    static func decode(_ data: Data) -> HookEvent? {
        try? JSONDecoder().decode(HookEvent.self, from: data)
    }
}

/// Background Agent Attention (2026-09-25): one entry of a hook payload's
/// `background_tasks` array. Only `id`, `type` and `status` are modelled;
/// `description`, `command`, `agent_type`, `server`, `tool`, `name` and the
/// rest are user content nothing reads (plan section 0.1's schema).
///
/// **Matching against these fields is byte-exact everywhere it matters**
/// (`PaneAttentionSignal.subagentSnapshot(_:excluding:)`, P7/P9) - this type
/// itself does no trimming or case-folding, so `"Subagent"` or `"running\n"`
/// decode successfully but are simply themselves, not silently normalised
/// into `"subagent"`/`"running"`.
nonisolated struct HookBackgroundTask: Sendable, Equatable, Decodable {
    let id: String?
    let type: String?
    let status: String?

    init(id: String?, type: String?, status: String?) {
        self.id = id
        self.type = type
        self.status = status
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case type
        case status
    }

    /// Hand-written, matching `HookEvent`'s own F12 tolerance: a wrong-typed
    /// `id`/`type`/`status` (P5, e.g. `"id": 5` or `"type": ["x"]`) is a
    /// per-field `nil`, keeping the rest of THIS entry (and every sibling
    /// entry in the array) intact, rather than throwing and losing the
    /// whole `background_tasks` field via `HookEvent.init(from:)`'s own
    /// `try?`. A missing keyed container at all (an array element that is
    /// not a JSON object, P4) still throws here, by design - that failure
    /// is meant to propagate out of the whole array decode, since there is
    /// no per-field shape to salvage from a bare `3` or `"x"`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = Self.decodeTolerantString(container, forKey: .id)
        type = Self.decodeTolerantString(container, forKey: .type)
        status = Self.decodeTolerantString(container, forKey: .status)
    }

    private static func decodeTolerantString(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> String? {
        if let value = try? container.decodeIfPresent(String.self, forKey: key) {
            return value
        }
        return nil
    }
}
