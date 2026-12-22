import Foundation

/// The Settings window's tabs, in display order. Project Settings Modal
/// plan section 6: the selected tab is stored in `UserDefaults` under
/// `storageKey` (through `@AppStorage`) so Settings reopens on its last tab
/// and the project modal's "Open MCP Servers Settings…" button can choose
/// the MCP Servers tab before opening the window. The raw values are the
/// persisted format.
nonisolated enum SettingsTab: String, CaseIterable, Sendable {
    case environment, displayProfiles, aiProviders, mcpServers, messaging, usage, codex

    static let storageKey = "settings.selectedTab"

    /// An unknown stored value never selects nothing (SP11): it falls
    /// back to `.environment`.
    init(storedValue: String) {
        self = SettingsTab(rawValue: storedValue) ?? .environment
    }
}
