import Foundation
import os

/// Amendment 6 item 5, revised by Amendment 7 findings 2 and 8: the
/// production Codex session-file walk behind `UsageMonitor`'s default
/// reader. Pure over an injected `FileManager`; runs inside `Task.detached`
/// in production. At most `fileLimit` files, each read at `tailBytes` and,
/// only if the parse finds nothing, once more at `widenedTailBytes` (6 MiB
/// per poll at most).
nonisolated enum CodexSessionTails {
    static let fileLimit = 3
    /// 256 KiB.
    static let tailBytes = 262_144
    /// 2 MiB.
    static let widenedTailBytes = 2_097_152
    /// Amendment 7 finding 2: at most this many enumerated entries per root
    /// per poll; past it the walk stops and logs once at `.notice`.
    static let entryLimit = 50_000

    /// What one walk of a sessions root found: the newest `.jsonl` files,
    /// and how many directory entries the enumerator visited (R7-2b's
    /// observable).
    struct Walk: Equatable, Sendable {
        let files: [URL]
        let visitedEntries: Int
    }

    /// Amendment 7 finding 2 (replaces the day-directory walk): enumerates
    /// the whole `sessionsRoot`, stopping after `entryLimit` entries, and
    /// keeps the `limit` newest regular `.jsonl` files by modification date,
    /// newest first, ties by path ascending. A modification date later than
    /// `now + 5 min` sorts as `now`, so clock skew can never pin a file to
    /// the top. A missing root finds nothing.
    ///
    /// **Never follows a symlink.** Type is decided from `isRegularFileKey`/
    /// `isSymbolicLinkKey` on the enumerated URL ITSELF, never a resolved
    /// path - a symlinked directory is excluded from descent
    /// (`skipDescendants()`) rather than walked through, and a symlinked
    /// `.jsonl` is excluded outright. A regular file that is ALSO some
    /// symlink's own target (reachable two ways: directly, and by an alias
    /// elsewhere in the root) is excluded too, on the same "never trust
    /// anything a symlink points at" ground - a real Codex install has no
    /// legitimate reason to alias a session file, so a symlink anywhere in
    /// the tree marks its target as untrusted rather than merely
    /// unreachable through that one alias.
    static func newestFiles(sessionsRoot: URL, now: Date, fileManager: FileManager, limit: Int, entryLimit: Int) -> Walk {
        guard let enumerator = fileManager.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return Walk(files: [], visitedEntries: 0)
        }

        let cutoff = now.addingTimeInterval(300)
        var visited = 0
        var candidates: [(url: URL, sortDate: Date)] = []
        var symlinkTargets: Set<String> = []

        for case let url as URL in enumerator {
            visited += 1
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                // A symlinked directory must never be descended into - a
                // subdirectory reached only by following an alias is not
                // part of this root in any sense the walk should trust.
                enumerator.skipDescendants()
                if let destination = try? fileManager.destinationOfSymbolicLink(atPath: url.path) {
                    let resolved = destination.hasPrefix("/")
                        ? URL(fileURLWithPath: destination)
                        : url.deletingLastPathComponent().appendingPathComponent(destination)
                    symlinkTargets.insert(resolved.standardizedFileURL.path)
                }
            } else if url.pathExtension == "jsonl", values?.isRegularFile == true,
                      let attributes = try? fileManager.attributesOfItem(atPath: url.path) {
                let modified = attributes[.modificationDate] as? Date ?? .distantPast
                let sortDate = modified > cutoff ? now : modified
                candidates.append((url: url, sortDate: sortDate))
            }
            if visited >= entryLimit {
                Log.attention.notice("CodexSessionTails: walk of \(sessionsRoot.path, privacy: .public) stopped at the \(entryLimit, privacy: .public)-entry bound")
                break
            }
        }

        let trusted = candidates.filter { !symlinkTargets.contains($0.url.standardizedFileURL.path) }
        var sorted = trusted
        sorted.sort { lhs, rhs in
            if lhs.sortDate != rhs.sortDate { return lhs.sortDate > rhs.sortDate }
            return lhs.url.path < rhs.url.path
        }
        return Walk(files: Array(sorted.prefix(limit).map(\.url)), visitedEntries: visited)
    }

    /// Amendment 7 findings 1 and 3: the sessions roots one poll reads, from
    /// the user-environment rows: `$CODEX_HOME/sessions` for the global
    /// scope and for every project scope's effective, non-secure
    /// `CODEX_HOME`, plus the default root when any scope leaves it unset. A
    /// secure value is never read (`isSecure` alone decides) and adds no
    /// root of its own - only its ABSENCE (a scope with no effective
    /// `CODEX_HOME` at all) can trigger the default root fallback.
    static func sessionsRoots(homeDirectory: String, variables: [EnvironmentVariableRecord]) -> [URL] {
        let globalRecords = variables.filter { $0.projectId == nil }
        let projectIDs = Set(variables.compactMap(\.projectId))

        var roots: Set<URL> = []
        var anyScopeUnset = false

        func considerScope(_ projectRecords: [EnvironmentVariableRecord]) {
            switch scopeRoot(homeDirectory: homeDirectory, globalRecords: globalRecords, projectRecords: projectRecords) {
            case .unset: anyScopeUnset = true
            case .secure: break
            case .root(let root): roots.insert(root)
            }
        }

        considerScope([])
        for projectID in projectIDs {
            considerScope(variables.filter { $0.projectId == projectID })
        }

        if anyScopeUnset {
            roots.insert(defaultSessionsRoot(homeDirectory: homeDirectory, codexHome: nil))
        }
        return Array(roots)
    }

    /// What one scope's effective `CODEX_HOME` resolves to: nothing set (or
    /// an empty value), a secure value (never read, no root), or a root.
    private enum ScopeRoot {
        case unset
        case secure
        case root(URL)
    }

    /// The one per-scope decision `sessionsRoots` and `sessionsRoot(forProject:...)`
    /// share, so a caller's own root can never disagree with a polled one.
    private static func scopeRoot(homeDirectory: String, globalRecords: [EnvironmentVariableRecord], projectRecords: [EnvironmentVariableRecord]) -> ScopeRoot {
        let effective = UserEnvironment.effective(global: globalRecords, project: projectRecords)
        guard let record = effective.first(where: { $0.name == "CODEX_HOME" }) else { return .unset }
        guard !record.isSecure else { return .secure }
        let value = record.value ?? ""
        guard !value.isEmpty else { return .unset }
        return .root(defaultSessionsRoot(homeDirectory: homeDirectory, codexHome: value))
    }

    /// Usage MCP Tool and Reset Fix: the one sessions root `projectID`'s
    /// scope (`nil` is the global scope) resolves to - the default root when
    /// nothing is set there, `nil` when that scope's effective `CODEX_HOME`
    /// is secure.
    static func sessionsRoot(forProject projectID: UUID?, homeDirectory: String, variables: [EnvironmentVariableRecord]) -> URL? {
        let globalRecords = variables.filter { $0.projectId == nil }
        let projectRecords = projectID.map { id in variables.filter { $0.projectId == id } } ?? []
        switch scopeRoot(homeDirectory: homeDirectory, globalRecords: globalRecords, projectRecords: projectRecords) {
        case .unset: return defaultSessionsRoot(homeDirectory: homeDirectory, codexHome: nil)
        case .secure: return nil
        case .root(let root): return root
        }
    }

    /// The whole file when it is at most `maxBytes` (`dropFirstLine: false`),
    /// else its last `maxBytes` (`dropFirstLine: true`); `nil` when it has
    /// vanished or cannot be read.
    static func tail(of file: URL, maxBytes: Int, fileManager: FileManager) -> UsageMonitor.CodexTail? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: file.path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        do {
            if size <= maxBytes {
                let data = try handle.readToEnd() ?? Data()
                return (data: data, dropFirstLine: false)
            }
            try handle.seek(toOffset: UInt64(size - maxBytes))
            let data = try handle.readToEnd() ?? Data()
            return (data: data, dropFirstLine: true)
        } catch {
            return nil
        }
    }

    /// Amendment 7 finding 8 (replaces `tailsForPoll`/`hasRecord`): the
    /// newest files' 256 KiB tails, parsed ONCE by `parse`; only when that
    /// gives `.none`, the same files read once more at 2 MiB and parsed
    /// again - never a third read, whatever the second parse gives. Runs off
    /// the main actor in production.
    static func resultForPoll(sessionsRoot: URL, now: Date, fileManager: FileManager, entryLimit: Int, parse: ([UsageMonitor.CodexTail]) -> CodexUsageResult) -> CodexUsageResult {
        let walk = newestFiles(sessionsRoot: sessionsRoot, now: now, fileManager: fileManager, limit: fileLimit, entryLimit: entryLimit)
        guard !walk.files.isEmpty else { return .none }

        let firstPass = walk.files.compactMap { tail(of: $0, maxBytes: tailBytes, fileManager: fileManager) }
        let firstResult = parse(firstPass)
        guard firstResult == .none else { return firstResult }

        let widened = walk.files.compactMap { tail(of: $0, maxBytes: widenedTailBytes, fileManager: fileManager) }
        return parse(widened)
    }
}
