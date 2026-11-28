import Foundation
@testable import Flightdeck

/// Shared REAL-`git` fixture helpers for `WorktreeTeardownCoordinatorTests`/
/// `WorktreeReconcilerTests` - both predate `GitWorktreeRunning` (P4a's
/// injection seam over `GitWorktreeService`, see that protocol's own doc
/// comment) and drive the actual production `GitWorktreeService`/
/// `WorktreeTeardownCoordinator`/`WorktreeReconciler` against real,
/// throwaway git repositories instead, exactly the same `/usr/bin/env git`
/// fixture resolution `ProjectRegistryTests.runGit` already uses and for
/// the identical reason: this is fixture SETUP, never the code under test.
enum GitFixture {
    struct CommandFailed: Error, CustomStringConvertible {
        let arguments: [String]
        let status: Int32
        let stderr: String
        var description: String { "fixture command `git \(arguments.joined(separator: " "))` failed with status \(status): \(stderr)" }
    }

    @discardableResult
    static func run(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = directory
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        let outText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw CommandFailed(arguments: arguments, status: process.terminationStatus, stderr: errText)
        }
        return outText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A real, initialized git repository with one commit on `main` - the
    /// minimum `git worktree add` needs a base ref to branch from.
    @discardableResult
    static func makeRepo(named name: String = "repo", in parent: URL) throws -> URL {
        let repoDir = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try run(["init", "-q", "-b", "main"], in: repoDir)
        try run(["config", "user.email", "test@example.com"], in: repoDir)
        try run(["config", "user.name", "Flightdeck Tests"], in: repoDir)
        try Data("hello".utf8).write(to: repoDir.appendingPathComponent("file.txt"))
        try run(["add", "."], in: repoDir)
        try run(["commit", "-q", "-m", "initial"], in: repoDir)
        return repoDir
    }

    /// Resolves the real, installed `git` the same way `GitBranchProbe`/
    /// `GitWorktreeService`'s own production callers do (`GitExecutableLocator`),
    /// through a throwaway `UserDefaults` suite so no override set on this
    /// machine's real `com.klassconcepts.Flightdeck` domain can leak in.
    /// `@MainActor` because `GitExecutableLocator` is an unannotated type in
    /// the app target, which carries `SWIFT_DEFAULT_ACTOR_ISOLATION =
    /// MainActor`.
    @MainActor
    static func resolveGitPath() -> String? {
        let suiteName = "com.klassconcepts.Flightdeck.tests.git-fixture.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        defaults.removePersistentDomain(forName: suiteName)
        return GitExecutableLocator(defaults: defaults, candidatePaths: GitExecutableLocator.defaultCandidatePaths()).resolve()
    }
}
