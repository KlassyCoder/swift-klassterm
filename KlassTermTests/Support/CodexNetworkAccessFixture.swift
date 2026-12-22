import Foundation
@testable import KlassTerm

/// Codex network access fixtures. B1 (policy) needs only the refusal texts;
/// later batches add the database, panes and upgrade helper here.
@MainActor
enum CodexNetworkAccessFixture {
    /// Refusal texts copied from the plan's Signatures section, never from
    /// production, so a reworded constant fails against an independent copy.
    static let invalidPaneSettingRefusal = "This pane's saved Codex network access setting is not valid, so the pane was not started. Choose Codex Network Access… in this pane's sidebar menu and save a setting. A pane with a saved conversation restarts after you save; otherwise choose Restart Pane."
    static let invalidDefaultRefusal = "The saved default for Codex network access is not valid, so this pane was not started. Choose a default in Settings > Codex, then choose Restart Pane."
    static let readOnlyInvalidRefusal = "This pane's Codex network access setting is not valid, and KlassTerm's database is read-only because a newer KlassTerm build last wrote it. Open that build to repair the setting."
    static let readFailureRefusal = "Could not read this pane's Codex network access setting, so the pane was not started. Choose Restart Pane to try again."
}
