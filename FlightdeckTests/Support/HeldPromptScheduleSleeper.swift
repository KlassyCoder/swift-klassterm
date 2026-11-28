import Foundation
import Testing
@testable import Flightdeck

/// Records entry before suspension. Each wait races the owned task's actual
/// completion, so a missing sleep fails a premise instead of hanging a test.
@MainActor
final class HeldPromptScheduleSleeper {
    struct Entry {
        let id: UUID
        let request: PromptScheduleSleepRequest
    }
    private(set) var entries: [Entry] = []
    private var pending: [UUID: CheckedContinuation<Void, Never>] = [:]
    private struct Observer {
        let count: Int
        let timerID: UUID?
        let purpose: PromptScheduleSleepRequest.Purpose?
        let continuation: CheckedContinuation<Entry?, Never>

        func matches(_ entry: Entry) -> Bool {
            (timerID == nil || timerID == entry.request.timerID)
                && (purpose == nil || purpose == entry.request.purpose)
        }
    }
    private var observers: [UUID: Observer] = [:]
    private var draining = false

    func sleep(_ request: PromptScheduleSleepRequest) async throws {
        guard !draining else { throw CancellationError() }
        guard entries.count < 32 else {
            Issue.record("schedule sleeper exceeded 32 entries; a stale due cursor is spinning")
            throw CancellationError()
        }
        let entry = Entry(id: UUID(), request: request)
        // Deliberately ignore cancellation. Identity and consent checks must
        // independently reject the continuation when the test releases it.
        await withCheckedContinuation { continuation in
            pending[entry.id] = continuation
            entries.append(entry)
            let ready = observers.filter { waiter in
                entries.dropFirst(waiter.value.count).contains { pending[$0.id] != nil && waiter.value.matches($0) }
            }
            for (id, waiter) in ready {
                observers[id] = nil
                waiter.continuation.resume(returning: entries.dropFirst(waiter.count).first { pending[$0.id] != nil && waiter.matches($0) })
            }
        }
    }

    func entered(after count: Int, task: Task<Void, Never>, timerID: UUID? = nil,
                 purpose: PromptScheduleSleepRequest.Purpose? = nil) async -> Entry? {
        if let entry = entries.dropFirst(count).first(where: {
            pending[$0.id] != nil && (timerID == nil || $0.request.timerID == timerID) && (purpose == nil || $0.request.purpose == purpose)
        }) { return entry }
        let id = UUID()
        let completion = Task { [weak self] in
            await task.value
            self?.completed(observer: id)
        }
        defer { completion.cancel() }
        return await withCheckedContinuation {
            observers[id] = Observer(count: count, timerID: timerID, purpose: purpose, continuation: $0)
        }
    }

    private func completed(observer id: UUID) {
        observers.removeValue(forKey: id)?.continuation.resume(returning: nil)
    }

    func release(_ entry: Entry) {
        pending.removeValue(forKey: entry.id)?.resume()
    }

    func finish() {
        draining = true
        let waits = Array(pending.values)
        pending.removeAll()
        for continuation in waits { continuation.resume() }
        let readers = Array(observers.values)
        observers.removeAll()
        for reader in readers { reader.continuation.resume(returning: nil) }
    }
}

/// Holds the real runner span and signals exact entry, without polling.
@MainActor
final class PromptScheduleHeldRunner {
    let held = HeldCodexPeerQueueRunner()
    var holdFirst = true
    private(set) var requests: [CodexPeerQueueRequest] = []
    private var observers: [UUID: CheckedContinuation<CodexPeerQueueRequest?, Never>] = [:]

    func run(_ request: CodexPeerQueueRequest) async -> CodexPeerQueueOutcome {
        requests.append(request)
        let readers = Array(observers.values)
        observers.removeAll()
        for reader in readers { reader.resume(returning: request) }
        if holdFirst { return await held.run(request) }
        return .queued(hasWarnings: false)
    }

    func entered(task: Task<Void, Never>) async -> CodexPeerQueueRequest? {
        if let request = requests.first { return request }
        let id = UUID()
        let completion = Task { [weak self] in
            await task.value
            self?.completed(observer: id)
        }
        defer { completion.cancel() }
        return await withCheckedContinuation { observers[id] = $0 }
    }

    private func completed(observer id: UUID) {
        observers.removeValue(forKey: id)?.resume(returning: nil)
    }

    func finish(_ outcome: CodexPeerQueueOutcome = .cancelled) { held.finish(outcome) }
}
