import Foundation

/// The one way a test may read, clear or restore a CLI path override
/// (`KlassTermClaudePath`, `KlassTermCodexPath`, `KlassTermHermesPath`) in
/// the test host's own `UserDefaults.standard` domain (review round 2,
/// row 20).
///
/// **Why the standard domain is touched at all (F9).** A throwaway
/// `UserDefaults(suiteName:)` is folded into the process's shared
/// CFPreferences search list, so a real override an operator left in the
/// host app's domain could be read instead of the suite's value. The tests
/// that care clear the real key for their duration and put the operator's
/// value back afterwards.
///
/// **Why no two such tests can overlap, across suites.** Swift Testing runs
/// suites and their tests in parallel, and `.serialized` orders tests only
/// within one suite, so a per-test save/clear/restore `defer` is not
/// enough: two interleaved tests can each save the other's cleared state
/// and the last restore writes `nil` over the operator's value. Here:
///
/// 1. `withCleared` is `@MainActor`, and its `body` is synchronous (no
///    `async` in its type), so save, clear, body and restore run as ONE
///    main-actor job with no suspension point. The main actor is a single
///    process-wide serial executor, so no other main-actor work (any other
///    test's `withCleared`, in any suite) can run in between.
/// 2. The compiler enforces the caller side: a nonisolated synchronous
///    test cannot call it at all, and an async one must `await` it, which
///    hops onto the main actor and still runs the whole closure as one job.
/// 3. `StandardDomainCLIOverrideIsolationTests.noTestTouchesTheOverrideKeysInTheStandardDomainOutsideTheHelper`
///    fails if any test file other than this one and its own tests
///    mentions one of the keys (or `overrideDefaultsKey(`) and also touches
///    `UserDefaults.standard` directly.
///
/// The production readers of these keys (`CLIExecutableLocator`,
/// `CLILaunchPreflight.resolve`, `PaneWorkspace`, `PaneSession`) are
/// main-actor isolated by the app target's default, so they cannot observe
/// the cleared state mid-body either.
@MainActor
enum StandardDomainCLIOverrides {
    /// The guarded keys, spelled as operators type them (independent of
    /// `CLIExecutableLocator.overrideDefaultsKey(for:)`).
    enum Key: String, CaseIterable {
        case claude = "KlassTermClaudePath"
        case codex = "KlassTermCodexPath"
        case hermes = "KlassTermHermesPath"
    }

    /// Clears `keys` in `UserDefaults.standard`, runs `body`, then puts each
    /// key's prior value back (or removes it if it had none), even when
    /// `body` throws.
    static func withCleared(_ keys: [Key], _ body: () throws -> Void) rethrows {
        let priors: [(key: String, value: Any?)] = keys.map { key in
            (key: key.rawValue, value: UserDefaults.standard.object(forKey: key.rawValue))
        }
        defer {
            for prior in priors.reversed() {
                if let value = prior.value {
                    UserDefaults.standard.set(value, forKey: prior.key)
                } else {
                    UserDefaults.standard.removeObject(forKey: prior.key)
                }
            }
        }
        for prior in priors {
            UserDefaults.standard.removeObject(forKey: prior.key)
        }
        try body()
    }
}
