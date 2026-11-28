import Foundation

/// Resolves an absolute path to `git`. Mirrors `CLIExecutableLocator`'s
/// shape exactly - same override-then-candidate-list resolution, same
/// "does not `resolveSymlinksInPath`" reasoning - so read that type's doc
/// comment for the parts not repeated here.
///
/// **`/usr/bin/git` is deliberately the LAST candidate.** It is the Command
/// Line Tools shim: running it when the CLT are not installed raises macOS's
/// own "install Command Line Tools?" dialog, an unexpected modal a project
/// probe must never trigger as a side effect. Every other candidate is tried
/// first; this only runs if none of them exist.
struct GitExecutableLocator {
    let defaults: UserDefaults
    let candidatePaths: [String]
    let isExecutable: (String) -> Bool

    /// The `UserDefaults` key an operator can set to force a specific `git`
    /// path, bypassing `candidatePaths` entirely - same override pattern as
    /// `CLIExecutableLocator.overrideDefaultsKey(for:)`.
    static let overrideDefaultsKey = "FlightdeckGitPath"

    init(
        defaults: UserDefaults,
        candidatePaths: [String],
        isExecutable: @escaping (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.defaults = defaults
        self.candidatePaths = candidatePaths
        self.isExecutable = isExecutable
    }

    /// `/usr/bin/git` LAST - see this type's header comment.
    static func defaultCandidatePaths() -> [String] {
        [
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/usr/bin/git",
        ]
    }

    /// Same override-first, then-first-executable-candidate resolution as
    /// `CLIExecutableLocator.resolve(kind:)`, including the "a set-but-non-
    /// executable override fails loudly rather than silently falling
    /// through" behavior - see that method's doc comment.
    func resolve() -> String? {
        if let override = defaults.string(forKey: Self.overrideDefaultsKey), !override.isEmpty {
            return isExecutable(override) ? override : nil
        }
        return candidatePaths.first(where: isExecutable)
    }
}
