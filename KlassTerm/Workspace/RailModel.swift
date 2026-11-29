import Foundation

nonisolated struct WorkstreamProjectChoice: Equatable, Identifiable, Sendable {
    let id: UUID
    let title: String
}

/// Background Agent Attention (2026-09-25): the one indicator a rail row's
/// badge slot shows, in precedence order needs-you > working > done - the
/// same precedence `PaneSession.attention(at:)` enforces on the underlying
/// `PaneAttention`, so this type only ever RELABELS that decision for the
/// rail, never re-derives it (`init?(attention:)` is a straight mapping,
/// with `.idle`/`.exited` carrying no indicator at all).
///
/// **Corrected (Amendment 1 F10): this doc comment used to sit directly
/// above `RailModel` below, leaving THAT type with no doc comment of its
/// own at all.** Separated back out; see `RailModel`'s own comment, just
/// above its declaration, for what it actually is.
nonisolated enum RailAttentionIndicator: Equatable, Sendable {
    case needsYou, working, done

    init?(attention: PaneAttention) {
        switch attention {
        case .needsYou: self = .needsYou
        case .working: self = .working
        case .done: self = .done
        case .idle, .exited: return nil
        }
    }

    /// Delegates to `PaneAttention`'s own wording for every case, so the
    /// text lives in exactly one place - pinned by
    /// `railIndicatorBadgeTextIsPaneAttentionsOwnBadgeText` (Amendment 1
    /// F4: this moved here from `PaneRowView.attentionBadge(for:)`'s own
    /// pin once that function was deleted for having no production caller
    /// left after `railModel` moved to this type).
    var badgeText: String {
        switch self {
        case .needsYou: return PaneAttention.needsYou.badgeText
        case .working: return PaneAttention.working.badgeText
        case .done: return PaneAttention.done.badgeText
        }
    }

    /// `nil` for `.working`: `PaneRowView` draws `WorkingSpinner` there
    /// instead of an SF Symbol (U2) - the one case where this type
    /// deliberately does NOT delegate to `PaneAttention.symbolName`
    /// (`"ellipsis.circle"`, unused here), since the rail's Working
    /// indicator is the custom spinner, not a static glyph.
    var symbolName: String? {
        switch self {
        case .needsYou: return PaneAttention.needsYou.symbolName
        case .working: return nil
        case .done: return PaneAttention.done.symbolName
        }
    }
}

/// Pane Actions slice 6: everything one window's sidebar renders, computed
/// by `PaneWorkspace.railModel(inWindow:)` so the view holds no rules of its
/// own. Sections are the workstreams the window hosts, in registry order;
/// rows are each workstream's panes in their stored order, present even
/// when the section is collapsed (a collapsed row simply holds no ordinal).
struct RailModel: Equatable {
    let sections: [RailSectionModel]
    let projectChoices: [WorkstreamProjectChoice]
    /// Inter-Session Messaging, Slice C: `queued` peer messages per visible
    /// pane, for the waiting badge; only panes with at least one appear.
    let waitingMessages: [PaneID: Int]
    /// Amendment 1, section 3.3: for a pane with messages waiting whose
    /// release gate is closed, the gate's `userFacingReason`.
    let waitingBlockedReasons: [PaneID: String]

    init(sections: [RailSectionModel], projectChoices: [WorkstreamProjectChoice] = [], waitingMessages: [PaneID: Int] = [:], waitingBlockedReasons: [PaneID: String] = [:]) {
        self.sections = sections
        self.projectChoices = projectChoices
        self.waitingMessages = waitingMessages
        self.waitingBlockedReasons = waitingBlockedReasons
    }
}

struct RailSectionModel: Equatable, Identifiable {
    let id: WorkstreamID
    /// The workstream's name plus its display-only ` #2` suffix when two
    /// hosted workstreams share a name.
    let title: String
    let isExpanded: Bool
    let paneCount: Int
    /// Terminal panes only; chat panes do not participate in Resume.
    let terminalPaneCount: Int
    /// For the header's "3 of 4 resumed" aggregate (P2 review F5).
    let runningCount: Int
    /// For the delete confirmation's worktree note.
    let worktreeCount: Int
    let needsYouCount: Int
    let hasDormantPane: Bool
    let defaultProjectID: UUID?
    /// MCP Server Definitions (row R8): definitions scoped to this
    /// workstream, named in its delete confirmation.
    let mcpServerCount: Int
    let rows: [RailRowModel]

    init(
        id: WorkstreamID,
        title: String,
        isExpanded: Bool,
        paneCount: Int,
        terminalPaneCount: Int? = nil,
        runningCount: Int,
        worktreeCount: Int,
        needsYouCount: Int,
        hasDormantPane: Bool,
        defaultProjectID: UUID? = nil,
        mcpServerCount: Int = 0,
        rows: [RailRowModel]
    ) {
        self.id = id
        self.title = title
        self.isExpanded = isExpanded
        self.paneCount = paneCount
        self.terminalPaneCount = terminalPaneCount ?? paneCount
        self.runningCount = runningCount
        self.worktreeCount = worktreeCount
        self.needsYouCount = needsYouCount
        self.hasDormantPane = hasDormantPane
        self.defaultProjectID = defaultProjectID
        self.mcpServerCount = mcpServerCount
        self.rows = rows
    }
}

struct RailPaneStatus: Equatable {
    nonisolated enum Tint: Equatable, Sendable {
        case green, yellow, red, gray
    }

    let text: String
    let tint: Tint

    static let unavailable = RailPaneStatus(text: "Unavailable", tint: .red)

    private init(text: String, tint: Tint) {
        self.text = text
        self.tint = tint
    }

    init(terminalState: PaneSessionState) {
        switch terminalState {
        case .idle:
            self.init(text: "Idle", tint: .yellow)
        case .awaitingGeometry:
            self.init(text: "Starting…", tint: .yellow)
        case .running:
            self.init(text: "Running", tint: .green)
        case .terminating(let intent):
            switch intent {
            case .close: self.init(text: "Closing…", tint: .yellow)
            case .restart: self.init(text: "Restarting…", tint: .yellow)
            case .stop: self.init(text: "Stopping…", tint: .yellow)
            }
        case .exited(let rawWaitStatus):
            let tint: Tint = WaitStatus.outcome(rawWaitStatus) == .exited(code: 0) ? .gray : .red
            self.init(text: "Exited (\(WaitStatus.describe(rawWaitStatus)))", tint: tint)
        case .ioError:
            self.init(text: "IO error", tint: .red)
        case .preflightFailed:
            self.init(text: "Failed to start", tint: .red)
        case .closed:
            self.init(text: "Closed", tint: .gray)
        case .dormant:
            self.init(text: "Not resumed", tint: .gray)
        case .resumeFailed:
            self.init(text: "Conversation not found", tint: .red)
        }
    }

    init(chatState: APIChatSessionState, hasUnseenReply: Bool) {
        switch chatState {
        case .ready: self.init(text: hasUnseenReply ? "Reply ready" : "Ready", tint: .green)
        case .preparing: self.init(text: "Preparing…", tint: .yellow)
        case .sending: self.init(text: "Sending…", tint: .yellow)
        case .failed: self.init(text: "Failed", tint: .red)
        case .interrupted: self.init(text: "Interrupted", tint: .gray)
        case .unsavedResponse: self.init(text: "Not saved", tint: .red)
        case .unavailable: self = Self.unavailable
        case .closed: self.init(text: "Closed", tint: .gray)
        }
    }
}

struct RailRowModel: Equatable, Identifiable {
    let id: PaneID
    /// This window's Cmd-1...Cmd-9 ordinal, or 0 when the pane holds none
    /// (its workstream is collapsed).
    let ordinal: Int
    /// The session title when one is known, else the display name; either
    /// way with the display-only disambiguation suffix.
    let title: String
    /// The display name beneath the title, only when a session title is
    /// shown above it.
    let subtitle: String?
    let status: RailPaneStatus
    var stateBadge: String { status.text }
    /// Background Agent Attention (2026-09-25): the one indicator the row's
    /// badge slot shows, if any. The four names below are derived from it.
    let attentionIndicator: RailAttentionIndicator?
    var attentionBadge: String? { attentionIndicator?.badgeText }
    /// The SF Symbol shown beside `attentionBadge`.
    var attentionSymbolName: String? { attentionIndicator?.symbolName }
    /// Whether the attention badge is the orange needs-you one.
    var needsYou: Bool { attentionIndicator == .needsYou }
    /// The pane is working: its main turn is open or a subagent it launched
    /// is running (or, for an API chat row, a request is in flight).
    var isWorking: Bool { attentionIndicator == .working }
    /// The pane's work ended and nobody has looked since.
    var isDone: Bool { attentionIndicator == .done }
    let hookChannelBadge: String?
    let hookChannelTooltip: String?
    /// Only while the pane is running (a child that could be blocked).
    let needsYouAvailabilityBadge: String?
    let branch: String?
    let isMissing: Bool
    let isSelected: Bool
    let kindSymbol: String
    /// Sidebar Polish: the colour `kindSymbol` is drawn in.
    var kindTint: PaneKindTint = .neutral

    /// Row R6 (user answer Q10): the session title first, the display name
    /// beneath it; with no session title, the display name alone and no
    /// subtitle. `suffix` is the display-only disambiguation suffix.
    static func title(sessionTitle: String?, displayName: String, suffix: String) -> String {
        (sessionTitle ?? displayName) + suffix
    }

    static func subtitle(sessionTitle: String?, displayName: String, suffix: String) -> String? {
        sessionTitle == nil ? nil : displayName + suffix
    }
}

nonisolated struct WorkstreamDropTarget: Equatable, Sendable {
    enum Position: Equatable, Sendable {
        case before
        case after
    }

    let id: WorkstreamID
    let position: Position
}

/// Sidebar Polish (2026-10-14): the pure offset arithmetic behind
/// drag-to-reorder, `PaneWorkspace.movePanes(inWorkstream:fromOffsets:toOffset:)`.
nonisolated enum PaneOrder {
    /// `MutableCollection.move(fromOffsets:toOffset:)`'s semantics (moved
    /// elements keep their relative order and are placed before whatever sat at
    /// `destination` in the ORIGINAL list), written out here because that
    /// method is SwiftUI's and the workspace layer does not import SwiftUI.
    /// `nil` for an empty source or any offset outside `0...ids.count`.
    static func reordered<Element>(_ ids: [Element], fromOffsets source: IndexSet, toOffset destination: Int) -> [Element]? {
        guard !source.isEmpty, let last = source.last, last < ids.count, destination >= 0, destination <= ids.count else { return nil }
        let moving = source.map { ids[$0] }
        var remaining: [Element] = []
        var insertAt = 0
        for (index, element) in ids.enumerated() where !source.contains(index) {
            if index < destination { insertAt += 1 }
            remaining.append(element)
        }
        remaining.insert(contentsOf: moving, at: insertAt)
        return remaining
    }
}
