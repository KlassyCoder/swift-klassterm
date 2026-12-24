import Foundation

/// Every cap and budget the messaging feature enforces, in one place (plan
/// section 7, and section 3.3 for the reasoning behind each number).
nonisolated enum PeerMessageLimits {
    static let maxBodyUTF16 = 4_000
    static let claudeContextBudgetUTF16 = 8_000
    static let codexContextBudgetUTF16 = 6_000
    static let sessionStartMaxUTF16 = 1_500
    static let maxNameUTF16 = 64
    static let senderBurst = 6
    static let senderRefillInterval: TimeInterval = 20
    static let maxPendingPerRecipient = 50
    static let queuedExpiry: TimeInterval = 604_800
    static let terminalRetention: TimeInterval = 604_800
    static let maxRetainedTerminalRows = 2_000
    static let deliveryResponseBudget: TimeInterval = 1.0
    static let deliverCurlMaxTime = 2
    static let deliverHookTimeout = 3
    static let releaseReturnDelay: Duration = .milliseconds(150)
    static let nudgePendingWindow: TimeInterval = 30
    static let autoDeliverDelay: Duration = .seconds(2)
    static let autoDeliverQuietPeriod: TimeInterval = 10
    /// The re-evaluation delays after a refused Claude peer-message wake,
    /// indexed by `PeerAutoDeliverRetry.delay(forAttempt:)`: five
    /// re-evaluations, 230 s in all.
    static let autoDeliverRetryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(120)]
    static let receiptsPerCall = 50

    /// The whole `additionalContext` budget for one response to a pane of
    /// this CLI: `.claude` 8,000, `.codex` 6,000, `.shell` 0 (a shell pane
    /// never carries a conversation, so it never has a budget to spend).
    static func contextBudget(for cli: CLIKind) -> Int {
        switch cli {
        case .claude: return claudeContextBudgetUTF16
        case .codex: return codexContextBudgetUTF16
        case .hermes: return Int.max // STUB (ship batch 1)
        case .shell: return 0
        }
    }
}
