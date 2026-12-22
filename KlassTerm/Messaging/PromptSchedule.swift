import Foundation

nonisolated struct PromptScheduleID: Hashable, Sendable, Codable {
    let rawValue: UUID
    init() { rawValue = UUID() }
    init(rawValue: UUID) { self.rawValue = rawValue }
}

nonisolated enum PromptIntervalUnit: String, CaseIterable, Sendable {
    case seconds, minutes, hours
}

nonisolated struct PromptScheduleDraft: Equatable, Sendable {
    var body: String
    var startAt: Date
    var endAt: Date?
    var intervalValue: String
    var intervalUnit: PromptIntervalUnit
}

nonisolated struct PromptScheduleDefinition: Equatable, Sendable {
    let body: String
    let startAt: Date
    let endAt: Date?
    let intervalSeconds: Int64
}

nonisolated struct PromptScheduleVersion: Equatable, Sendable {
    let scheduleID: PromptScheduleID
    let revision: Int64
}

nonisolated struct PromptScheduleRecord: Equatable, Sendable {
    let id: PromptScheduleID
    let paneID: PaneID
    let revision: Int64
    let definition: PromptScheduleDefinition
    let lastAdmittedOrdinal: Int64?
    let rateTokens: Double
    let rateRefillAt: Date
}

nonisolated enum PromptScheduleError: Error, Equatable, Sendable {
    case emptyPrompt
    case invalidBody(PeerMessageRefusal)
    case invalidInterval, intervalOutOfRange, invalidDates
    case unsupportedPane, paneGone, staleTarget, staleRevision
    case readOnly, unavailable, persistenceFailed
}

nonisolated enum PromptScheduleStatus: Equatable, Sendable {
    case none
    case active(record: PromptScheduleRecord, nextDueAt: Date?, waitingState: PeerMessageState?, blockedReason: String?)
    case ended(PromptScheduleRecord)
    case unavailable(PromptScheduleError)
}

nonisolated struct PromptScheduleCancellation: Equatable, Sendable {
    let dismissedQueuedCount: Int
    let alreadyOfferedCount: Int
}

nonisolated struct PromptScheduleMutation: Equatable, Sendable {
    let schedule: PromptScheduleRecord?
    let changedMessages: [PeerMessageRecord]
    let insertedMessage: PeerMessageRecord?
    let removedTerminalIDs: [PeerMessageID]
}

nonisolated enum PromptScheduleCommand: Equatable, Sendable {
    case save(paneID: PaneID, expected: PromptScheduleVersion?, definition: PromptScheduleDefinition)
    case cancel(paneID: PaneID, expected: PromptScheduleVersion)
    case admit(version: PromptScheduleVersion)
    case expire(paneID: PaneID)
}

/// Elapsed-time scheduling anchored to the original start, with bounded arithmetic.
nonisolated enum PromptSchedulePolicy {
    static let maximumInterval: Int64 = 31_536_000
    static func validDate(_ date: Date) -> Bool {
        let value = date.timeIntervalSince1970
        return value.isFinite && value >= 0 && value < 253_402_300_800
    }

    static func validate(_ draft: PromptScheduleDraft) -> Result<PromptScheduleDefinition, PromptScheduleError> {
        guard !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.emptyPrompt) }
        if let refusal = PeerMessageText.validateBody(draft.body) { return .failure(.invalidBody(refusal)) }
        let text = draft.intervalValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return .failure(.invalidInterval) }
        guard let value = Int64(text) else { return .failure(.intervalOutOfRange) }
        guard value > 0 else { return .failure(.invalidInterval) }
        let multiplier: Int64
        switch draft.intervalUnit {
        case .seconds: multiplier = 1
        case .minutes: multiplier = 60
        case .hours: multiplier = 3_600
        }
        guard value <= maximumInterval / multiplier else { return .failure(.intervalOutOfRange) }
        guard validDate(draft.startAt), draft.endAt.map({ validDate($0) && $0 > draft.startAt }) ?? true else { return .failure(.invalidDates) }
        return .success(PromptScheduleDefinition(body: draft.body, startAt: draft.startAt, endAt: draft.endAt, intervalSeconds: value * multiplier))
    }

    static func latestDueOrdinal(startAt: Date, intervalSeconds: Int64, at now: Date) -> Int64? {
        guard validDate(startAt), validDate(now), (1...maximumInterval).contains(intervalSeconds), now >= startAt else { return nil }
        return Int64(floor(now.timeIntervalSince(startAt) / Double(intervalSeconds)))
    }

    static func nextSlot(startAt: Date, intervalSeconds: Int64, after now: Date) -> Date? {
        guard validDate(startAt), validDate(now), (1...maximumInterval).contains(intervalSeconds) else { return nil }
        if now < startAt { return startAt }
        guard let ordinal = latestDueOrdinal(startAt: startAt, intervalSeconds: intervalSeconds, at: now) else { return nil }
        let next = startAt.addingTimeInterval(Double(ordinal + 1) * Double(intervalSeconds))
        return validDate(next) ? next : nil
    }
}

/// Only the new throwing store declarations use this test-first failure.
nonisolated struct PromptScheduleStubNotImplemented: Error {}

nonisolated enum PeerMessageOrigin: Equatable, Sendable {
    case peer
    case scheduledPrompt
    case unrecognised(String)
}

nonisolated enum PeerWakeReason: Equatable, Sendable {
    case peerMessages
    case scheduledPrompt(messageID: PeerMessageID, scheduleID: PromptScheduleID, revision: Int64)
}

nonisolated struct PromptScheduleEditTarget: Equatable, Sendable, Identifiable {
    let id: UUID
    let paneID: PaneID
    let windowID: WindowID
    let displayName: String
    let originalVersion: PromptScheduleVersion?
    let originalDefinition: PromptScheduleDefinition?
}

nonisolated struct PromptScheduleSleepRequest: Sendable, Equatable {
    enum Purpose: Sendable, Equatable { case timer, wake, returnKey, resumeReturn }
    let paneID: PaneID
    let timerID: UUID
    let purpose: Purpose
    let duration: Duration
}
