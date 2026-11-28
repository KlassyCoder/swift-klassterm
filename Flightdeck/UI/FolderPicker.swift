import AppKit
import Foundation

/// `NSOpenPanel` wrapper for picking a project folder.
///
/// **No security-scoped bookmarks.** The sandbox is off (CLAUDE.md's
/// "Distribution" section - sandbox-off is forced, not chosen, since a
/// sandboxed process cannot fork a PTY and exec `claude`), so bookmarks buy
/// nothing here; a plain resolved path is all `ProjectRegistry` needs, and
/// `PaneSession.attemptSpawn()` re-resolves that path fresh on every spawn
/// anyway rather than trusting anything cached at pick time.
enum FolderPicker {
    private static let lastUsedDirectoryDefaultsKey = "FlightdeckLastFolderPickerDirectory"

    /// Presents a directory-only open panel, modally. Returns the chosen
    /// path, or `nil` if the user cancelled. Remembers the chosen folder's
    /// PARENT directory in `defaults` so the next pick starts nearby.
    static func chooseFolder(defaults: UserDefaults = .standard) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.prompt = "Add"
        panel.message = "Choose a project folder"

        if let lastUsed = defaults.string(forKey: lastUsedDirectoryDefaultsKey), !lastUsed.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: lastUsed)
        }

        guard panel.runModal() == .OK, let url = panel.url else { return nil }

        defaults.set(url.deletingLastPathComponent().path, forKey: lastUsedDirectoryDefaultsKey)
        return url.path
    }
}
