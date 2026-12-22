import SwiftUI

/// The `Settings` scene's root (Cmd-,). Pane Actions slice 4 (plan section
/// 4.4): today it hosts the Environment tab only. Slice 7's Display
/// Profiles tab is not part of this run and is not stubbed here.
///
/// **Never holds a `PaneWorkspace` reference.** `WindowScopedSelectionSourceScanTests`
/// scans every `.swift` under `UI/` (this file included) for a
/// `workspace.<property>` read that is not on its reviewed roster, and
/// `environment` is deliberately not on that roster - Settings' data is
/// EnvironmentRegistry-shaped, not workspace-shaped, and adding it to a
/// twelve-entry reviewability budget for one screen would be the wrong fix.
/// `KlassTermApp` (not scanned; it lives at the repo root, not under `UI/`)
/// resolves everything this view needs from `appDelegate.workspace` and
/// hands it down as plain parameters, so this file's own source text never
/// contains the token `workspace.` at all.
///
/// Settings is shared across workstreams and reads no app-global pane or
/// command-target selection. Matrix row P16: the Settings window is
/// never adopted as a console window (it is a separate SwiftUI `Scene`
/// kind, never routed through `ConsoleWindowRootView`/`adoptWindow(presented:)`),
/// so `frontmostWindowID` falls back to a console window while Settings is
/// key - nothing here needs to account for that; it falls out of using the
/// `Settings` scene rather than another `WindowGroup`.
struct SettingsView: View {
    let environment: EnvironmentRegistry
    let projects: ProjectRegistry
    /// Pane Actions slice 7.
    let displayProfiles: DisplayProfileRegistry
    let aiProviders: AIProviderRegistry
    /// The pane-effective, override-aware running-pane count for a scope
    /// (`nil` is global) and an optional variable name, resolved by the
    /// caller against its own live pane list rather than this view reaching
    /// for `workspace.panes` itself.
    let affectedRunningPaneCount: (UUID?, String?) -> Int
    /// MCP Server Definitions (plan section 5.11).
    let mcpServers: MCPServerRegistry
    let workstreams: WorkstreamRegistry
    let affectedRunningMCPPaneIDs: (MCPServerScope, UUID?) -> Set<PaneID>?
    /// Auto-Deliver Default Setting (plan step 6): the message center and
    /// the one write route for the global default, as values, so this file
    /// never touches the workspace (SP-AD8).
    let messages: MessageCenter
    let setAutoDeliverDefault: (Bool) -> Void
    /// Usage Threshold Preferences: the footer threshold store, passed as a
    /// value per the rule above.
    let usageThresholds: UsageThresholdSettings
    /// The Codex network access default and the live count of running Codex
    /// panes still on the previous value, as values (same rule as above).
    let codexNetworkAccess: CodexNetworkAccessSettings
    let codexPanesUsingPreviousNetworkDefault: () -> Int

    /// The selected tab, shared with the Project Settings modal's "Open MCP
    /// Servers Settings\u{2026}" button through `UserDefaults`.
    @AppStorage(SettingsTab.storageKey) private var storedTab = SettingsTab.environment.rawValue

    var body: some View {
        TabView(selection: Binding(
            get: { SettingsTab(storedValue: storedTab) },
            set: { storedTab = $0.rawValue }
        )) {
            EnvironmentSettingsView(
                environment: environment,
                affectedRunningPaneCount: affectedRunningPaneCount
            )
            .tabItem {
                Label("Environment", systemImage: "lock.shield")
            }
            .tag(SettingsTab.environment)

            DisplayProfileSettingsView(profiles: displayProfiles)
                .tabItem {
                Label("Display Profiles", systemImage: "textformat.size")
            }
            .tag(SettingsTab.displayProfiles)

            AIProviderSettingsView(registry: aiProviders)
                .tabItem { Label("AI Providers", systemImage: "bubble.left.and.bubble.right") }
                .tag(SettingsTab.aiProviders)

            MCPServerSettingsView(
                registry: mcpServers,
                projects: projects,
                workstreams: workstreams,
                affectedRunningPaneIDs: affectedRunningMCPPaneIDs
            )
            .tabItem { Label("MCP Servers", systemImage: "server.rack") }
            .tag(SettingsTab.mcpServers)

            PeerMessagingSettingsView(messages: messages, setAutoDeliverDefault: setAutoDeliverDefault)
                .tabItem { Label("Messaging", systemImage: "envelope") }
                .tag(SettingsTab.messaging)

            UsageSettingsView(settings: usageThresholds)
                .tabItem { Label("Usage", systemImage: "chart.bar") }
                .tag(SettingsTab.usage)

            CodexSettingsView(settings: codexNetworkAccess, affectedRunningPaneCount: codexPanesUsingPreviousNetworkDefault)
                .tabItem { Label("Codex", systemImage: "hexagon") }
                .tag(SettingsTab.codex)
        }
        .frame(minWidth: 560, minHeight: 420)
        .padding()
    }
}
