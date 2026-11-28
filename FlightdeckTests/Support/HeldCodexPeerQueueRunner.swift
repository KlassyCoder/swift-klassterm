import Foundation
@testable import Flightdeck

private final class HeldCodexPeerCancellationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// Holds the first real native runner invocation until the test settles it.
/// Cancellation is observed on that leaf task without releasing its slot.
@MainActor
final class HeldCodexPeerQueueRunner {
    private let cancellations = HeldCodexPeerCancellationCount()
    private var continuation: CheckedContinuation<CodexPeerQueueOutcome, Never>?
    private var finishedBeforeEntry: CodexPeerQueueOutcome?
    private var hasHeld = false
    private(set) var enteredRequest: CodexPeerQueueRequest?
    private(set) var returned = false
    var cancellationCount: Int { cancellations.value }

    func run(_ request: CodexPeerQueueRequest) async -> CodexPeerQueueOutcome {
        guard !hasHeld else { return .queued(hasWarnings: false) }
        hasHeld = true
        enteredRequest = request
        if let finishedBeforeEntry {
            returned = true
            return finishedBeforeEntry
        }
        let cancellations = cancellations
        let result = await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }, onCancel: {
            cancellations.increment()
        })
        returned = true
        return result
    }

    /// Also used by defer, so assertion failure cannot strand a test child.
    func finish(_ outcome: CodexPeerQueueOutcome = .cancelled) {
        if !hasHeld { finishedBeforeEntry = outcome }
        let waiting = continuation
        continuation = nil
        waiting?.resume(returning: outcome)
    }
}
