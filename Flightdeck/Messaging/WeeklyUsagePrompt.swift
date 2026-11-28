import Foundation

nonisolated enum UsageSourceKey: Hashable, Codable, Sendable {
    case claude(configDir: String?)
    case codex(sessionsRoot: String)
}

nonisolated struct WeeklyUsageEvidence: Equatable, Sendable {
    let source: UsageSourceKey
    let usedPercent: Double
    let resetsAt: Date?
    let observedAt: Date
    let provenanceID: String?
    let after: Date?
}

nonisolated struct WeeklyUsagePromptDraft: Equatable, Sendable {
    var body: String
    var remainingPercent: String
    var removeAfterDelivery: Bool
}

nonisolated struct WeeklyUsagePromptDefinition: Equatable, Sendable {
    let body: String
    let remainingPercent: Int
    let removeAfterDelivery: Bool
    let source: UsageSourceKey
}

nonisolated struct WeeklyUsagePromptRecord: Equatable, Sendable {
    let id: PromptScheduleID
    let paneID: PaneID
    let revision: Int64
    let definition: WeeklyUsagePromptDefinition
    let cycle: Int64
    let firedCycle: Int64?
    let lastEvidence: WeeklyUsageEvidence?
    let resetFloor: Date?
    let boundMessageID: PeerMessageID?
    let rateTokens: Double
    let rateRefillAt: Date
}

nonisolated enum WeeklyUsagePromptError: Error, Equatable, Sendable {
    case invalidThreshold, invalidBody(PeerMessageRefusal), emptyPrompt
    case unsupportedPane, paneGone, sourceUnknown, staleTarget, staleRevision
    case readOnly, unavailable, persistenceFailed
}

nonisolated enum WeeklyUsagePromptStatus: Equatable, Sendable {
    case none
    case armed(record: WeeklyUsagePromptRecord, evidence: WeeklyUsageEvidence?, blockedReason: String?)
    case fired(record: WeeklyUsagePromptRecord, waitingState: PeerMessageState?)
    case unavailable(WeeklyUsagePromptError)
}

nonisolated enum WeeklyUsagePromptCommand: Equatable, Sendable {
    case save(paneID: PaneID, expected: PromptScheduleVersion?, definition: WeeklyUsagePromptDefinition)
    case remove(paneID: PaneID, expected: PromptScheduleVersion)
    case observe(version: PromptScheduleVersion, evidence: WeeklyUsageEvidence, admissionAllowed: Bool)
    case expire(paneID: PaneID)
}

nonisolated struct WeeklyUsagePromptMutation: Equatable, Sendable {
    let record: WeeklyUsagePromptRecord?
    let changedMessages: [PeerMessageRecord]
    let insertedMessage: PeerMessageRecord?
    let removedTerminalIDs: [PeerMessageID]
}

nonisolated struct WeeklyUsagePromptEditTarget: Equatable, Sendable, Identifiable {
    let id: UUID
    let paneID: PaneID
    let windowID: WindowID
    let displayName: String
    let source: UsageSourceKey
    let originalVersion: PromptScheduleVersion?
    let originalDefinition: WeeklyUsagePromptDefinition?
}

/// Candidate evidence state only; the store owns actual admission and fired state.
nonisolated struct WeeklyUsagePromptEvaluation: Equatable, Sendable {
    let acceptedEvidence: WeeklyUsageEvidence?
    let cycle: Int64
    let resetFloor: Date?
    let remainingPercent: Double?
    let shouldAdmit: Bool
}

nonisolated enum WeeklyUsagePromptPolicy {
    static let claudeProvenOrderMargin: TimeInterval = 10

    static func validate(_ draft: WeeklyUsagePromptDraft, source: UsageSourceKey) -> Result<WeeklyUsagePromptDefinition, WeeklyUsagePromptError> {
        guard !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.emptyPrompt) }
        if let refusal = PeerMessageText.validateBody(draft.body) { return .failure(.invalidBody(refusal)) }
        let text = draft.remainingPercent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let threshold = Int(text), (0...100).contains(threshold) else { return .failure(.invalidThreshold) }
        return .success(WeeklyUsagePromptDefinition(body: draft.body, remainingPercent: threshold, removeAfterDelivery: draft.removeAfterDelivery, source: source))
    }

    static func isCurrent(_ evidence: WeeklyUsageEvidence, at now: Date) -> Bool {
        guard evidence.usedPercent.isFinite, evidence.usedPercent >= 0,
              PromptSchedulePolicy.validDate(now), PromptSchedulePolicy.validDate(evidence.observedAt),
              evidence.observedAt <= now,
              now.timeIntervalSince(evidence.observedAt) <= UsageFormatting.staleAfterSeconds else { return false }
        if let reset = evidence.resetsAt {
            guard PromptSchedulePolicy.validDate(reset), reset > now else { return false }
        }
        switch evidence.source {
        case .claude:
            guard let proof = evidence.provenanceID, !proof.isEmpty else { return false }
        case .codex: break
        }
        return true
    }

    static func evaluate(record: WeeklyUsagePromptRecord, evidence: WeeklyUsageEvidence, at now: Date) -> Result<WeeklyUsagePromptEvaluation, WeeklyUsagePromptError> {
        guard (0...100).contains(record.definition.remainingPercent), record.cycle >= 0 else { return .failure(.unavailable) }
        var accepted = record.lastEvidence
        var cycle = record.cycle
        var floor = record.resetFloor
        if evidence.source == record.definition.source, isCurrent(evidence, at: now),
           floor.map({ evidence.observedAt >= $0 }) ?? true {
            if let previous = accepted {
                // A known elapsed deadline and a dated later window establish
                // rollover even when a new Claude process has no lower bound yet.
                let rollover = previous.resetsAt.map { deadline in
                    deadline <= now && evidence.observedAt >= deadline
                        && evidence.resetsAt.map { $0 > deadline } == true
                } ?? false
                if evidence.observedAt > previous.observedAt,
                   isNewer(evidence, than: previous) || rollover {
                    if isReplenishment(evidence, after: previous) {
                        guard cycle < Int64.max else { return .failure(.unavailable) }
                        cycle += 1
                        floor = max(floor ?? evidence.observedAt, evidence.observedAt)
                    }
                    accepted = evidence
                }
            } else {
                accepted = evidence
            }
        }
        let current = accepted.flatMap { sample -> WeeklyUsageEvidence? in
            guard evidence.source == record.definition.source, sample.source == record.definition.source,
                  isCurrent(sample, at: now) else { return nil }
            return sample
        }
        let remaining = current.map { max(0, 100 - $0.usedPercent) }
        let admit = remaining.map { $0 <= Double(record.definition.remainingPercent) } == true
            && record.firedCycle != cycle
            && !(record.definition.removeAfterDelivery && record.firedCycle != nil)
        return .success(WeeklyUsagePromptEvaluation(acceptedEvidence: accepted, cycle: cycle, resetFloor: floor, remainingPercent: remaining, shouldAdmit: admit))
    }

    static func isNewer(_ incoming: WeeklyUsageEvidence, than previous: WeeklyUsageEvidence) -> Bool {
        guard incoming.source == previous.source, incoming.observedAt > previous.observedAt else { return false }
        switch incoming.source {
        case .codex: return true
        case .claude:
            guard let proof = incoming.provenanceID, !proof.isEmpty else { return false }
            if proof == previous.provenanceID { return true }
            return incoming.after.map {
                $0 <= incoming.observedAt && $0 >= previous.observedAt.addingTimeInterval(claudeProvenOrderMargin)
            } ?? false
        }
    }

    static func isReplenishment(_ incoming: WeeklyUsageEvidence, after previous: WeeklyUsageEvidence) -> Bool {
        incoming.usedPercent < previous.usedPercent
            || (incoming.resetsAt.flatMap { next in previous.resetsAt.map { next > $0 } } ?? false)
    }
}
