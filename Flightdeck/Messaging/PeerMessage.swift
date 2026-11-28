import Foundation

// Inter-Session Messaging, Slice A: the value types every messaging file
// shares. Plan section 9. `import GRDB` stays out of this file deliberately
// (plan section 9's closing note: GRDB appears only in
// `Store/PeerMessageStore.swift` and `FlightdeckSchema.swift`) - see that
// store file for `PeerMessageID`'s hand-written `DatabaseValueConvertible`
// conformance.

/// A peer message's identity. Minted at insert, after the body is fixed
/// (plan section 3.7), and rendered lowercase in framing.
nonisolated struct PeerMessageID: Hashable, Sendable, Codable {
    let rawValue: UUID

    init() {
        self.rawValue = UUID()
    }

    init(rawValue: UUID) {
        self.rawValue = rawValue
    }
}

/// Every state a peer message can be in (plan section 3.2). There is no
/// "read" or "acted" case, deliberately (SP-15).
nonisolated enum PeerMessageState: String, Sendable, Equatable, CaseIterable, Codable {
    case queued
    case offered
    case delivered
    case deliveredToSubagent
    case unconfirmed
    case refused
    case dismissed
    case expired
    case recipientDeleted

    /// `queued` and `offered` are the only non-terminal states (plan
    /// section 5.5): everything else is a resting place a message never
    /// leaves, which is what makes it eligible for retention purge
    /// (`PeerMessageStore.deleteTerminal`) and countable against nothing in
    /// the backlog cap (`PeerMessageLimits.maxPendingPerRecipient`).
    var isTerminal: Bool {
        switch self {
        case .queued, .offered:
            return false
        case .delivered, .deliveredToSubagent, .unconfirmed, .refused, .dismissed, .expired, .recipientDeleted:
            return true
        }
    }
}

/// Why a send was refused (plan section 3.3).
nonisolated enum PeerMessageRefusal: String, Sendable, Equatable, CaseIterable, Codable {
    case emptyBody
    case bodyTooLong
    case invalidCharacters
    case selfAddressed
    case unknownRecipient
    case unsupportedRecipient
    case hopLimit
    case recipientQueueFull
    case senderRateLimit
    case storeUnavailable
}

/// How an offer reached the recipient (plan section 3.4).
nonisolated enum PeerDeliveryVia: String, Sendable, Equatable, Codable {
    case hook
    case tool
}

/// A pane's messaging channel, as `list_sessions` reports it.
nonisolated enum PeerMessagingState: Equatable, Sendable {
    case notApplicable
    case notStarted
    case available
    case unavailable(String)
}

/// One `peerMessage` row.
nonisolated struct PeerMessageRecord: Equatable, Sendable {
    var seq: Int64?
    let id: PeerMessageID
    var senderPaneID: PaneID?
    let senderName: String
    let senderWorkstreamName: String
    var recipientPaneID: PaneID?
    let recipientName: String
    let body: String
    let hop: Int
    let inReplyTo: PeerMessageID?
    var state: PeerMessageState
    let refusal: PeerMessageRefusal?
    let createdAt: Date
    var offeredAt: Date?
    var offeredVia: PeerDeliveryVia?
    var toolUseID: String?
    var terminalAt: Date?
    /// Amendment 3 (A3-3, SP-32): the raw stored state when this build did
    /// not recognise it (the record then loads as `.unconfirmed`). Set by
    /// `GRDBPeerMessageStore.record(from:)`'s decoder; every write batch in
    /// `MessageCenter` excludes a record where this is non-`nil`
    /// (`writable(_:)`), and retention ages it from `createdAt` rather than
    /// `terminalAt` (which such a row is never actually stamped with).
    var unrecognisedRawState: String? = nil
    let origin: PeerMessageOrigin
    let scheduleID: PromptScheduleID?
    let scheduleRevision: Int64?
    let occurrenceIndex: Int64?
    let expiresAt: Date?

    /// Validate the stored envelope independently of body text and display names.
    /// Deleted peer senders remain valid; scheduled authority has no peer sender.
    var hasValidSource: Bool {
        guard unrecognisedRawState == nil else { return false }
        switch origin {
        case .peer:
            return scheduleID == nil && scheduleRevision == nil && occurrenceIndex == nil && expiresAt == nil
        case .scheduledPrompt:
            return senderPaneID == nil && scheduleID != nil
                && (scheduleRevision ?? 0) > 0 && (occurrenceIndex ?? -1) >= 0
                && expiresAt.map(PromptSchedulePolicy.validDate) == true
        case .unrecognised:
            return false
        }
    }

    init(seq: Int64?, id: PeerMessageID, senderPaneID: PaneID?, senderName: String,
         senderWorkstreamName: String, recipientPaneID: PaneID?, recipientName: String,
         body: String, hop: Int, inReplyTo: PeerMessageID?, state: PeerMessageState,
         refusal: PeerMessageRefusal?, createdAt: Date, offeredAt: Date?, offeredVia: PeerDeliveryVia?,
         toolUseID: String?, terminalAt: Date?, unrecognisedRawState: String? = nil,
         origin: PeerMessageOrigin = .peer, scheduleID: PromptScheduleID? = nil,
         scheduleRevision: Int64? = nil, occurrenceIndex: Int64? = nil, expiresAt: Date? = nil) {
        self.seq = seq
        self.id = id
        self.senderPaneID = senderPaneID
        self.senderName = senderName
        self.senderWorkstreamName = senderWorkstreamName
        self.recipientPaneID = recipientPaneID
        self.recipientName = recipientName
        self.body = body
        self.hop = hop
        self.inReplyTo = inReplyTo
        self.state = state
        self.refusal = refusal
        self.createdAt = createdAt
        self.offeredAt = offeredAt
        self.offeredVia = offeredVia
        self.toolUseID = toolUseID
        self.terminalAt = terminalAt
        self.unrecognisedRawState = unrecognisedRawState
        self.origin = origin
        self.scheduleID = scheduleID
        self.scheduleRevision = scheduleRevision
        self.occurrenceIndex = occurrenceIndex
        self.expiresAt = expiresAt
    }
}

/// A pane as the messaging layer sees it: who it is, where it lives, and
/// whether it can be addressed at all.
nonisolated struct PeerEndpoint: Equatable, Sendable {
    let paneID: PaneID
    let displayName: String
    let workstreamID: WorkstreamID
    let workstreamName: String
    let cli: CLIKind
    let isAddressable: Bool
}

/// What `send_message` reports back to the sending agent.
nonisolated struct PeerSendResult: Equatable, Sendable {
    let messageID: PeerMessageID?
    /// `"queued"` or `"refused"`.
    let status: String
    let refusal: PeerMessageRefusal?
    let recipientLifecycle: String?
    let hop: Int
}
