import Foundation
import Testing
@testable import Flightdeck

/// Amendment 5, race fixture 6.6: a branch probe that suspends on a
/// per-path continuation until the test resumes it, so two in-flight
/// refreshes can be finished in a chosen order with no timing at all.
/// `ProjectRegistry`'s refreshes are `async` on the main actor and their
/// only suspension point is the probe, so the order the test resumes in
/// is the order their writes happen in.
///
/// **A path is suspended at most once at a time.** A second probe of a
/// path still waiting would overwrite the first continuation, which then
/// never resumes; `suspend` records that as a test issue instead.
@MainActor
final class SuspendingBranchProbe {
    private var waiting: [String: CheckedContinuation<GitBranchProbe.Info, Never>] = [:]
    /// Every path asked, in call order.
    private(set) var pathsAsked: [String] = []

    /// Hand this to `ProjectRegistry(store:branchProbe:)`.
    var probe: (String) async -> GitBranchProbe.Info {
        { [self] path in await self.suspend(path) }
    }

    func isSuspended(on path: String) -> Bool {
        waiting[path] != nil
    }

    private func suspend(_ path: String) async -> GitBranchProbe.Info {
        pathsAsked.append(path)
        if waiting[path] != nil {
            Issue.record("SuspendingBranchProbe: a second probe of a path that is still suspended")
        }
        return await withCheckedContinuation { continuation in
            waiting[path] = continuation
        }
    }

    /// Resumes the probe suspended on `path`. `false` when nothing is
    /// suspended there, so a caller can `#require` it before awaiting the
    /// refresh's task (awaiting a task whose probe was never resumed would
    /// hang the test).
    @discardableResult
    func resume(_ path: String, with info: GitBranchProbe.Info) -> Bool {
        guard let continuation = waiting.removeValue(forKey: path) else { return false }
        continuation.resume(returning: info)
        return true
    }

    /// Yields until a refresh reaches the probe for `path`, at most
    /// `maxYields` times. Returns whether it did.
    func waitUntilSuspended(on path: String, maxYields: Int = 1000) async -> Bool {
        var yields = 0
        while waiting[path] == nil, yields < maxYields {
            await Task.yield()
            yields += 1
        }
        return waiting[path] != nil
    }
}
