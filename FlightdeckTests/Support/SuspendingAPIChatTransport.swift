import Foundation
@testable import Flightdeck

actor SuspendingAPIChatTransport: APIChatTransport {
    struct RecordedCall: Equatable, Sendable {
        let request: URLRequest
        let responseByteLimit: Int
        let timeoutSeconds: TimeInterval
    }

    private var calls: [RecordedCall] = []
    private var continuations: [CheckedContinuation<APIChatHTTPResponse, any Error>] = []
    private let cancellations = CancellationRecorder()

    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        let cancellations = cancellations
        calls.append(RecordedCall(request: request, responseByteLimit: responseByteLimit, timeoutSeconds: timeoutSeconds))
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                continuations.append(continuation)
            }
        }, onCancel: {
            cancellations.increment()
        })
    }

    func recordedCalls() -> [RecordedCall] { calls }

    func cancellationCount() -> Int { cancellations.value }

    func resumeNext(with response: APIChatHTTPResponse) {
        guard !continuations.isEmpty else { return }
        let continuation = continuations.removeFirst()
        continuation.resume(returning: response)
    }

    func failNext(with error: any Error) {
        guard !continuations.isEmpty else { return }
        let continuation = continuations.removeFirst()
        continuation.resume(throwing: error)
    }
}

private final class CancellationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int { lock.withLock { storage } }

    func increment() {
        lock.withLock { storage += 1 }
    }
}
