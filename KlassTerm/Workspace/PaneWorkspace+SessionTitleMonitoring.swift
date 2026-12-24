import Foundation
import Darwin

nonisolated struct SessionTitleFileRevision: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let byteCount: UInt64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
}

nonisolated enum SessionTitleRefreshOutcome: Equatable, Sendable {
    case settled
    case retryableFailure
    case superseded
}

/// File identity is independent of the mutable name rendered by the rail.
nonisolated struct SessionTitleSource: Equatable, Sendable {
    let cli: CLIKind
    let sessionID: UUID
    let path: String
}

extension PaneWorkspace {
    func sessionTitleSource(for pane: PaneSession) -> SessionTitleSource? {
        switch pane.cli {
        case .claude:
            guard let sessionID = pane.mainSessionTranscriptSessionID,
                  let path = pane.mainSessionTranscriptPath else { return nil }
            return SessionTitleSource(cli: .claude, sessionID: sessionID, path: path)
        case .codex:
            guard let sessionID = pane.claudeSessionID else { return nil }
            let path = pane.generation == 0
                ? prospectiveCodexSessionIndexPath(for: pane)
                : pane.codexSessionIndexPath
            guard let path else { return nil }
            return SessionTitleSource(cli: .codex, sessionID: sessionID, path: path)
        case .hermes:
            // STUB (ship batch 1): as `.shell`.
            return nil
        case .shell:
            return nil
        }
    }

    /// The same public account-root resolver used by usage polling. Secure
    /// records return nil before any Keychain value or file path is read.
    func prospectiveCodexSessionIndexPath(for pane: PaneSession) -> String? {
        CodexSessionTails.sessionsRoot(
            forProject: pane.projectID,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            variables: environment.variables
        )?.deletingLastPathComponent().appendingPathComponent("session_index.jsonl").path
    }

    /// One sequential loop per presented console pane. Unchanged files
    /// incur metadata only; failed reads or writes get one retry per revision.
    func monitorSessionTitle(
        for paneID: PaneID,
        inWindow windowID: WindowID,
        fileRevision: (@Sendable (String) async -> SessionTitleFileRevision?)? = nil,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) async {
        guard fileRevision != nil || !AppRuntimeConfig.isRunningUnderTestHost else { return }
        var source: SessionTitleSource?
        var revision: SessionTitleFileRevision?
        var attempts = 0
        var settled = false

        while !Task.isCancelled {
            do {
                if let sleep { try await sleep(.seconds(2)) }
                else { try await Task.sleep(for: .seconds(2)) }
            } catch { return }

            guard !Task.isCancelled,
                  windows.openWindowIDs.contains(windowID),
                  let pane = presentedPane(inWindow: windowID), pane.id == paneID else { return }
            guard pane.state == .running, let currentSource = sessionTitleSource(for: pane) else {
                source = nil
                revision = nil
                attempts = 0
                settled = false
                continue
            }
            if source != currentSource {
                source = currentSource
                revision = nil
                attempts = 0
                settled = false
            }

            let observedRevision: SessionTitleFileRevision?
            if let fileRevision {
                observedRevision = await fileRevision(currentSource.path)
            } else {
                observedRevision = await Self.readSessionTitleFileRevision(path: currentSource.path)
            }
            guard !Task.isCancelled,
                  windows.openWindowIDs.contains(windowID),
                  presentedPane(inWindow: windowID) === pane else { return }
            guard pane.state == .running,
                  sessionTitleSource(for: pane) == currentSource else { continue }
            guard let observedRevision else {
                // Reappearance with the same tuple must still be read.
                revision = nil
                attempts = 0
                settled = false
                continue
            }
            if revision != observedRevision {
                revision = observedRevision
                attempts = 0
                settled = false
            }
            guard !settled, attempts < 2 else { continue }
            attempts += 1
            let outcome = await refreshSessionTitle(for: paneID, whilePresentedIn: windowID)
            guard !Task.isCancelled else { return }
            settled = outcome == .settled
        }
    }

    /// lstat refuses symlinks and non-regular files without opening them.
    /// Nanosecond ctime and inode distinguish rewrites and atomic replacement.
    nonisolated static func readSessionTitleFileRevision(path: String) async -> SessionTitleFileRevision? {
        await Task.detached(priority: .utility) {
            var metadata = stat()
            guard lstat(path, &metadata) == 0,
                  metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  metadata.st_size >= 0 else { return nil }
            return SessionTitleFileRevision(
                device: UInt64(bitPattern: Int64(metadata.st_dev)),
                inode: UInt64(metadata.st_ino),
                byteCount: UInt64(metadata.st_size),
                modifiedSeconds: Int64(metadata.st_mtimespec.tv_sec),
                modifiedNanoseconds: Int64(metadata.st_mtimespec.tv_nsec),
                changedSeconds: Int64(metadata.st_ctimespec.tv_sec),
                changedNanoseconds: Int64(metadata.st_ctimespec.tv_nsec))
        }.value
    }
}
