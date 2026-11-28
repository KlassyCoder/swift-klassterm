import SwiftUI

/// Shown in the content area when no pane is selected - zero panes open, or
/// the last one just closed. Recovery matrix: "last pane closed |
/// `selectedPaneID = nil`, empty-state view with a New Pane button and
/// shortcut hints. Shortcuts remain no-ops. App does not quit."
///
/// The New Pane button here is a plain mouse-click affordance, deliberately
/// with NO `.keyboardShortcut` of its own - CLAUDE.md's shortcut rule is
/// "menu key equivalents only," and Cmd-T already reaches
/// `PaneWorkspace` through `PaneCommands`'s "New Pane…" menu item
/// regardless of whether this view is ever on screen. A second shortcut
/// registration here would be redundant at best and a second, harder-to-audit
/// path into the same action at worst.
struct EmptyPaneView: View {
    let onNewPane: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.split.2x1")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No pane selected")
                .font(.headline)
            Text("Open a pane against a project folder to start a Claude Code session.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button("New Pane…", action: onNewPane)
            Text("⌘T New Pane   ⌘1–⌘9 Select Pane   ⇧⌘] / ⇧⌘[ Cycle Panes")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}
