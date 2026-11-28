import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, plan section 5.8's combined `ARG_MAX` bound
/// (row R35, property SP-M13). The existing
/// `UserEnvironmentTests.theLargestAllowedTotalStaysUnderArgMax` is left
/// unchanged (plan section 7); this is the separate bound with this
/// feature's share added.
@MainActor
@Suite("MCP spawn budget (MCP Server Definitions)")
struct MCPSpawnBudgetTests {

    /// **Plan 5.8, the combined bound.** 262,144 (user variables) + 4,096
    /// (Flightdeck's own entries) + 8,192 (hook argv) + 131,072 (this
    /// feature) = 405,504, leaving 643,072 = 628 KiB of the measured
    /// 1,048,576. And a Claude pane's full non-server argv at its worst
    /// (`--settings <p> --mcp-config <p> --resume <uuid>`, with the longest
    /// attempt number) stays inside the existing 8,192 allowance, using the
    /// real attempt directory and the real flag builder.
    ///
    /// Production edit that makes this fail: raise `maxSpawnBytes`; or a
    /// `claudeArguments` that emits more than the flag and its path.
    @Test func theCombinedWorstCaseStaysUnderArgMax() {
        #expect(MCPServerLimits.maxSpawnBytes == 131_072)
        let worstCase = UserEnvironment.maxTotalBytes + 4_096 + 8_192 + MCPServerLimits.maxSpawnBytes
        #expect(worstCase == 405_504)
        #expect(1_048_576 - worstCase == 628 * 1_024)

        let directory = HookConfigWriter.attemptDirectory(paneID: PaneID(), attempt: Int.max)
        let mcpArguments = MCPLaunchConfig.claudeArguments(configPath: directory.appendingPathComponent("mcp-servers.json").path)
        #expect(mcpArguments.count == 2)
        let argv = ["--settings", directory.appendingPathComponent("settings.json").path] + mcpArguments + ["--resume", UUID().uuidString.lowercased()]
        let bytes = argv.reduce(0) { $0 + $1.utf8.count + 1 }
        #expect(bytes < 8_192, "the Claude argv measured \(bytes) bytes")
    }

    /// **SP-M13's boundary through the real measure.** One `-c` pair whose
    /// value is sized so the total is exactly 131,072 bytes (allowed by
    /// `<=`), and one byte more. The measure is computed by hand: 3 for
    /// `-c` plus the value's bytes plus 1.
    ///
    /// Production edit that makes this fail: drop the `+ 1` per element.
    @Test func theMeasureHitsTheCapExactly() {
        let atCap = String(repeating: "v", count: 131_072 - 3 - 1)
        #expect(MCPLaunchConfig.spawnBytes(codexArguments: ["-c", atCap], secretEntries: []) == MCPServerLimits.maxSpawnBytes)
        #expect(MCPLaunchConfig.spawnBytes(codexArguments: ["-c", atCap + "v"], secretEntries: []) == MCPServerLimits.maxSpawnBytes + 1)
    }
}
