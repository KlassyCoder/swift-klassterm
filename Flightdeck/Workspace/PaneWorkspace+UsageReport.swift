import Foundation

// Usage MCP Tool and Reset Fix: `PaneWorkspace`'s `UsageReporting`
// conformance, the production reader behind `get_usage`. Read-only over
// in-memory state (R11 does not apply); computed at call time (Rule 3).

extension PaneWorkspace: UsageReporting {
    /// `nil` when `caller` has no live terminal pane. A Codex caller's own
    /// root is computed from the live environment (the pane does not record
    /// it), the way the poll computes the roots it reads; `nil` when its
    /// effective `CODEX_HOME` is secure. The public config-dir set is the
    /// non-secure `CLAUDE_CONFIG_DIR` values of every scope, so a secure
    /// path is never named in the report (SP-U7). Codex accounts are limited
    /// to the roots the poll reads now (`sessionsRoots` over the same
    /// variables), so a root whose `CODEX_HOME` turned secure or changed is
    /// not named while its frozen reading lingers (SP-U16).
    func usageReport(caller: PaneID, now: Date) -> UsageReport? {
        guard case .terminal(let session)? = runtime(id: caller) else { return nil }
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser.path
        let variables = environment.variables
        let codexRoot: String? = session.cli == .codex
            ? CodexSessionTails.sessionsRoot(forProject: session.projectID, homeDirectory: homeDirectory, variables: variables)?.path
            : nil
        let publicDirs = Set(variables.filter { $0.name == "CLAUDE_CONFIG_DIR" && !$0.isSecure }.compactMap(\.value).filter { !$0.isEmpty })
        return UsageReport.make(
            installed: usageMonitor.installed,
            claude: usageMonitor.claude,
            codex: usageMonitor.codex,
            caller: UsageCaller(paneID: caller, cli: session.cli, claudeConfigDir: session.claudeConfigDir, codexSessionsRoot: codexRoot),
            publicClaudeConfigDirs: publicDirs,
            publicCodexRoots: Set(CodexSessionTails.sessionsRoots(homeDirectory: homeDirectory, variables: variables).map(\.path)),
            defaultCodexRoot: CodexSessionTails.defaultSessionsRoot(homeDirectory: homeDirectory, codexHome: nil).path,
            now: now
        )
    }
}
