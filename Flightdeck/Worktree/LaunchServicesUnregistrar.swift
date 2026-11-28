import Foundation
import os

/// Unregisters `.app`/`.appex` bundles from LaunchServices before their
/// DerivedData folder is deleted - best effort, argv-only via
/// `ProcessRunner`, never a shell string.
///
/// F4 (P4 plan, re-confirmed at the P4b-1 review): `lsregister` exists at
/// `/System/Library/Frameworks/CoreServices.framework/Frameworks/
/// LaunchServices.framework/Support/lsregister` (root:wheel, 0755) on this
/// machine.
///
/// `protocol LaunchServicesUnregistering` + `LiveLaunchServicesUnregistrar`
/// is the injection seam `WorktreeTeardownCoordinator.init` holds
/// (`launchServicesUnregistrar`, defaulted to `LiveLaunchServicesUnregistrar()`)
/// - `FlightdeckTests/Support/ScriptedLaunchServicesUnregistrar.swift` is
/// the test double, recording `(bundlePath, candidateStillExistedAtCallTime)`
/// per call so property D5 ("`lsregister -u` runs for a candidate's bundles
/// BEFORE that candidate is deleted") is falsifiable rather than merely
/// asserted.
protocol LaunchServicesUnregistering {
    func unregister(bundlePaths: [URL]) async -> [LaunchServicesUnregistrar.Outcome]
}

nonisolated enum LaunchServicesUnregistrar {
    private static let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    enum Outcome: Equatable {
        case unregistered
        /// Row 32: `lsregister -u` returned non-zero for a path - logged,
        /// treated as done for that path anyway. Best effort.
        case reportedFailure(String)
        /// Row 31: `lsregister` missing/non-executable - the same
        /// preflight-naming-the-tool shape `HookConfigWriter.write` uses
        /// for `curl`, never blocks the git removal or the DerivedData
        /// delete.
        case toolUnavailable(String)
    }

    /// One `lsregister -u <path>` invocation per bundle - never a single
    /// invocation with every path, so one bad path cannot fail the whole
    /// batch. Never blocks git removal or DerivedData deletion (row 31);
    /// every outcome is logged, never thrown.
    static func unregister(bundlePaths: [URL]) async -> [Outcome] {
        guard FileManager.default.isExecutableFile(atPath: lsregisterPath) else {
            let reason = "lsregister is not executable at \(lsregisterPath); LaunchServices entries will not be cleaned up"
            Log.worktree.notice("LaunchServicesUnregistrar: \(reason, privacy: .public)")
            return bundlePaths.map { _ in .toolUnavailable(reason) }
        }

        var outcomes: [Outcome] = []
        for bundlePath in bundlePaths {
            let invocation = ProcessRunner.Invocation(
                executableURL: URL(fileURLWithPath: lsregisterPath),
                arguments: ["-u", bundlePath.path]
            )
            do {
                let result = try await ProcessRunner.run(invocation)
                if result.succeeded {
                    outcomes.append(.unregistered)
                } else {
                    let message = "lsregister -u \(bundlePath.path) exited \(result.exitCode)"
                    Log.worktree.notice("LaunchServicesUnregistrar: \(message, privacy: .public)")
                    outcomes.append(.reportedFailure(message))
                }
            } catch {
                let message = "lsregister -u \(bundlePath.path) failed to launch: \(error)"
                Log.worktree.notice("LaunchServicesUnregistrar: \(message, privacy: .public)")
                outcomes.append(.reportedFailure(message))
            }
        }
        return outcomes
    }
}

/// The one production conformer of `LaunchServicesUnregistering` - forwards
/// straight to `LaunchServicesUnregistrar.unregister`, keeping every bit of
/// the real `lsregister` logic in that one home.
struct LiveLaunchServicesUnregistrar: LaunchServicesUnregistering {
    func unregister(bundlePaths: [URL]) async -> [LaunchServicesUnregistrar.Outcome] {
        await LaunchServicesUnregistrar.unregister(bundlePaths: bundlePaths)
    }
}
