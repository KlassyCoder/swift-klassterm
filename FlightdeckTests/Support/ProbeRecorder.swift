import Foundation
@testable import Flightdeck

/// The test double behind `ProjectRegistry`'s `branchProbe:` seam (P-5,
/// 2026-09-20 Flaky Suite Repair) - a canned `GitBranchProbe.Info` per
/// folder path, plus an ORDERED log of which paths were asked and which
/// answers were returned.
///
/// **The log is the point, not the canned answers.** `T-3`'s property is
/// SCOPING: `refreshBranch(for:)` probes exactly one project. Today's test
/// infers that from the untouched project's `defaultBranch` staying `nil` -
/// which is equally consistent with a probe that ran against it and found
/// nothing, so it cannot tell "never asked" from "asked and got nothing".
/// The recorder can, and the assertion `pathsAsked == [theOneFolder]` is
/// strictly stronger than the absence it replaces.
///
/// The returned-`Info` log exists for the recorder-premise shape
/// (Amendment 1, section 3.2): a test that drives a REAL probe through this
/// seam can `#require` that no recorded answer had `probeFailed == true`,
/// so an inconclusive `git` halts as a named fixture failure instead of
/// reporting a wrong branch. No test uses that shape today - Amendment 1
/// A-1/A-2 moved the real-binary coverage down to `GitBranchProbeTests`
/// instead - and it is kept because the seam is the only place that
/// distinction can be made at all.
///
/// `@unchecked Sendable` over an `NSLock`, not `@MainActor`: the seam's
/// closure type is a plain `(String) async -> GitBranchProbe.Info`, so it
/// carries no isolation and may resume anywhere.
final class ProbeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPaths: [String] = []
    private var recordedAnswers: [GitBranchProbe.Info] = []
    private var answersByPath: [String: GitBranchProbe.Info] = [:]
    private let fallback: GitBranchProbe.Info

    /// `fallback` is what an unregistered path gets. It defaults to the
    /// POSITIVE "this folder exists and git confirms it is not a
    /// repository" answer (`isRepository: false, probeFailed: false`),
    /// which is what a real probe returns for a plain temp directory - so a
    /// test that forgets to register a path gets the realistic answer
    /// rather than an inconclusive one it did not ask for.
    init(fallback: GitBranchProbe.Info = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)) {
        self.fallback = fallback
    }

    func answer(_ info: GitBranchProbe.Info, for folderPath: String) {
        lock.withLock { answersByPath[folderPath] = info }
    }

    /// Every path asked, in call order. Duplicates are kept: "asked twice"
    /// is a different fact from "asked once".
    var pathsAsked: [String] {
        lock.withLock { recordedPaths }
    }

    /// Every `Info` returned, in call order.
    var answersReturned: [GitBranchProbe.Info] {
        lock.withLock { recordedAnswers }
    }

    /// The recorder premise: no probe this registry made came back
    /// inconclusive. `true` when nothing was asked at all, so a caller must
    /// assert on `pathsAsked` separately rather than reading this as proof
    /// that any probing happened.
    var everyAnswerWasConclusive: Bool {
        lock.withLock { recordedAnswers.allSatisfy { !$0.probeFailed } }
    }

    /// Hand this to `ProjectRegistry(store:branchProbe:)`.
    var probe: (String) async -> GitBranchProbe.Info {
        { [self] folderPath in
            lock.withLock { () -> GitBranchProbe.Info in
                let info = answersByPath[folderPath] ?? fallback
                recordedPaths.append(folderPath)
                recordedAnswers.append(info)
                return info
            }
        }
    }
}
