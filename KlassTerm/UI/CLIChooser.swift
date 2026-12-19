import SwiftUI

/// The shared "which CLI does this pane run" control, plus the hook-trust
/// disclosure that must never be offered without it.
///
/// **Amendment 2, safety property S5 as rewritten.** KlassTerm never
/// offers the Codex choice without the hook-trust disclosure beside it.
/// The plan named a disclosure in a safety property and in one matrix row
/// and never said where it renders, what it says, or which view owns it -
/// an implementer following the plan built the flag and no disclosure. The
/// fix here is structural rather than remembered: the picker and the
/// disclosure are ONE view, so the choice cannot be offered without the
/// disclosure because they are the same thing. `CLIChooserReachabilityScanTests`
/// is what keeps this from being quietly dismantled - it asserts
/// `CLIKind.allCases` appears in exactly one file under `KlassTerm/`, and
/// that this is that file.
///
/// The picker moved here verbatim from `ProjectChooserSheet.cliPicker`,
/// including the visible "CLI:" label and the explicit
/// `.accessibilityLabel("CLI")` a `.pickerStyle(.segmented)` control needs
/// on macOS - CLAUDE.md's cross-cutting rule: a segmented picker renders no
/// label at all on this SDK.
///
/// The disclosure renders only when the current selection has one
/// (`CLIKind.hookTrustDisclosure`, non-nil only for `.codex`), so it is not
/// permanent chrome that trains blindness - it appears exactly when the
/// choice it is about is the live selection, and disappears when the user
/// picks Claude Code.
struct CLIChooser: View {
    @Binding var selection: CLIKind

    /// **STUB (New Pane sheet layout, step 1):** stored and never read. The
    /// body still offers the three CLI segments only.
    private var paneTypeSelection: Binding<NewPaneType>?
    private var includesAPIChat = false

    /// The CLI-only chooser with the visible "CLI:" label, used where an
    /// API Chat pane is not an option (`NewWorktreeSheet`).
    init(selection: Binding<CLIKind>) {
        self._selection = selection
    }

    /// The pane-type chooser: every CLI plus API Chat, labelled "Type:".
    ///
    /// **STUB (New Pane sheet layout, step 1):** stores the binding with
    /// `includesAPIChat = false` and renders the CLI-only picker against a
    /// constant selection.
    init(paneType: Binding<NewPaneType>) {
        self._selection = .constant(.claude)
        self.paneTypeSelection = paneType
        self.includesAPIChat = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("CLI:")
                Picker("CLI", selection: $selection) {
                    ForEach(CLIKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("CLI")
                .labelsHidden()
            }

            if let disclosure = selection.hookTrustDisclosure {
                Text(disclosure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// What a new pane runs: one of the CLIs, or an API Chat pane. The New Pane
/// sheet's "Type:" segments are `options(includingAPIChat: true)`.
///
/// **STUB (New Pane sheet layout, step 1):** every member returns a sentinel
/// no correct implementation produces.
nonisolated enum NewPaneType: Hashable, Sendable {
    case cli(CLIKind)
    case apiChat

    var cli: CLIKind? { nil }

    var carriesConversation: Bool { false }

    var displayName: String { "STUB" }

    var hookTrustDisclosure: String? { "STUB" }

    static func options(includingAPIChat: Bool) -> [NewPaneType] { [] }
}
