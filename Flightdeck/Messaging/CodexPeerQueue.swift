import Foundation
import os

/// Snapshot of the confirmed Codex child, retained only for its live generation.
nonisolated struct CodexPeerQueueContext: Equatable, Sendable {
    let executablePath: String
    let workingDirectory: String
    let environment: [String: String]
}

nonisolated struct CodexPeerQueueRequest: Equatable, Sendable {
    let paneID: PaneID
    let generation: Int
    let threadID: UUID
    let context: CodexPeerQueueContext
    let wakeReason: PeerWakeReason

    init(paneID: PaneID, generation: Int, threadID: UUID, context: CodexPeerQueueContext,
         wakeReason: PeerWakeReason = .peerMessages) {
        self.paneID = paneID
        self.generation = generation
        self.threadID = threadID
        self.context = context
        self.wakeReason = wakeReason
    }
}

nonisolated enum CodexPeerQueueOutcome: Equatable, Sendable {
    case queued(hasWarnings: Bool)
    case failed
    case cancelled
}

nonisolated enum CodexPeerQueueTransport {
    static func invocation(for request: CodexPeerQueueRequest) -> ProcessRunner.Invocation {
        var invocation = ProcessRunner.Invocation(
            executableURL: URL(fileURLWithPath: request.context.executablePath),
            arguments: ["queue", "--thread", request.threadID.uuidString,
                        "--message", PeerMessageText.releaseNudge(for: request.wakeReason), "--resume"]
        )
        invocation.workingDirectory = URL(fileURLWithPath: request.context.workingDirectory)
        // A non-nil environment replaces the parent's entire environment.
        invocation.environment = request.context.environment
        invocation.timeout = 10
        invocation.killGracePeriod = 1
        invocation.diagnostics = .sensitive
        return invocation
    }

    static func run(
        _ request: CodexPeerQueueRequest,
        terminationScope: ProcessRunner.TerminationScope? = nil,
        runner: @Sendable (ProcessRunner.Invocation) async throws -> ProcessRunner.Result
    ) async -> CodexPeerQueueOutcome {
        guard !Task.isCancelled else { return .cancelled }
        let outcome: CodexPeerQueueOutcome
        do {
            var invocation = invocation(for: request)
            invocation.terminationScope = terminationScope
            let result = try await runner(invocation)
            if Task.isCancelled {
                outcome = .cancelled
            } else if result.succeeded && !result.timedOut {
                outcome = .queued(hasWarnings: !result.standardError.isEmpty)
            } else {
                outcome = .failed
            }
        } catch {
            outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
        }
        // Neither output nor the launch environment belongs in the log. A
        // successful queue command is not a hook or message receipt.
        let category: String
        switch outcome {
        case .queued(hasWarnings: true): category = "queued; resume may still be pending"
        case .queued(hasWarnings: false): category = "queued"
        case .failed: category = "failed"
        case .cancelled: category = "cancelled"
        }
        Log.attention.info("Codex peer queue pane \(request.paneID.rawValue.uuidString, privacy: .public) generation \(request.generation, privacy: .public) thread \(request.threadID.uuidString, privacy: .public): \(category, privacy: .public)")
        return outcome
    }
}
