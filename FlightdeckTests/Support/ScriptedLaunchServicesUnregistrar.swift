import Foundation
@testable import Flightdeck

/// A scripted `LaunchServicesUnregistering` used to drive
/// `WorktreeTeardownCoordinator`'s disk cleanup step without forking a real
/// `lsregister` process.
///
/// `calls` is an ORDERED log recording, per call, whether the CANDIDATE
/// DIRECTORY that owns `bundlePaths` still existed on disk AT THE MOMENT
/// this was invoked - what makes property D5 ("`lsregister -u` runs for a
/// candidate's bundles BEFORE that candidate is deleted") falsifiable
/// rather than merely asserted: a delete-first version of
/// `WorktreeTeardownCoordinator.runSteps` would record `false` here and
/// redden, since by the time `unregister` ran the candidate would already
/// be gone.
///
/// `@MainActor`, matching `LaunchServicesUnregistering`'s own isolation (an
/// unannotated protocol in the app target, which carries
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`) - `FlightdeckTests` does
/// not carry that default, so this must be explicit, matching
/// `ScriptedGitWorktreeService`'s identical precedent.
@MainActor
final class ScriptedLaunchServicesUnregistrar: LaunchServicesUnregistering {
    struct Call: Equatable {
        let bundlePaths: [URL]
        /// Whether every bundle path in THIS call still existed on disk at
        /// the moment this call was made - `unregister(bundlePaths:)`
        /// checks each bundle path directly (`FileManager.default
        /// .fileExists`), not its DerivedData candidate ancestor.
        ///
        /// **F8 correction (P4b-1 review):** an earlier version of this
        /// comment claimed the check walked up to the candidate directory
        /// (the "parent" of each bundle path) instead - that was never
        /// implemented; the code below has always checked the bundle paths
        /// themselves. The two are equivalent for D5's purpose at every
        /// call site this type has today, because every bundle path lives
        /// INSIDE its candidate directory, so the candidate being gone
        /// implies each bundle path is gone too, and `WorktreeTeardownCoordinator
        /// .runSteps` only calls `unregister` when `bundlePaths` is
        /// non-empty. **The one case where they would diverge: a candidate
        /// with ZERO bundle paths.** `allSatisfy` on an empty array is
        /// vacuously `true`, so a hypothetical future call site passing an
        /// empty `bundlePaths` (production's own call site never does)
        /// would record `candidateStillExistedAtCallTime == true`
        /// regardless of whether the candidate itself still exists -
        /// documented rather than silently relied upon, since fixing the
        /// doc rather than reimplementing the parent-walk is the choice
        /// made here, not an oversight.
        let candidateStillExistedAtCallTime: Bool
    }

    private(set) var calls: [Call] = []
    var scriptedOutcome: LaunchServicesUnregistrar.Outcome = .unregistered
    /// Fired SYNCHRONOUSLY, at call time, before this returns its scripted
    /// outcome - lets a test mutate on-disk state (e.g. rewrite a
    /// candidate's `info.plist`) at the exact point between
    /// `WorktreeTeardownCoordinator.runSteps`' own recompute and its call
    /// to `DerivedDataSweeper.remove` for that same candidate, which is
    /// what row 54's test needs: `remove`'s OWN third guard re-reads
    /// `info.plist` immediately before deleting, so the mutation must land
    /// strictly between recompute and that re-read to prove the guard
    /// fires on ITS OWN re-read, not merely on a stale value carried
    /// forward from recompute.
    var onUnregisterCall: (() -> Void)?

    init() {}

    func unregister(bundlePaths: [URL]) async -> [LaunchServicesUnregistrar.Outcome] {
        let stillExisted = bundlePaths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        calls.append(Call(bundlePaths: bundlePaths, candidateStillExistedAtCallTime: stillExisted))
        onUnregisterCall?()
        return bundlePaths.map { _ in scriptedOutcome }
    }
}
