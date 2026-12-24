import SwiftUI

/// The shared "what does this pane run" control, plus the hook-trust
/// disclosure that must never be offered without it. It offers every CLI,
/// and an API Chat segment where the caller asks for one.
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
/// that this is that file. The API Chat segment is offered by the same
/// control, so the one place that lists the choices stays the one place.
///
/// The picker moved here verbatim from `ProjectChooserSheet.cliPicker`,
/// including the visible label and the explicit `.accessibilityLabel` a
/// `.pickerStyle(.segmented)` control needs on macOS - CLAUDE.md's
/// cross-cutting rule: a segmented picker renders no label at all on this
/// SDK. The CLI-only form is labelled "CLI", the pane-type form "Type".
///
/// The disclosure renders only when the current selection has one
/// (`NewPaneType.hookTrustDisclosure`, which forwards
/// `CLIKind.hookTrustDisclosure`, non-nil only for `.codex`), so it is not
/// permanent chrome that trains blindness - it appears exactly when the
/// choice it is about is the live selection, and disappears when the user
/// picks Claude Code.
struct CLIChooser: View {
    @Binding private var selection: NewPaneType
    private let includesAPIChat: Bool
    private let label: String

    /// The CLI-only chooser with the visible "CLI:" label, used where an
    /// API Chat pane is not an option (`NewWorktreeSheet`).
    init(selection: Binding<CLIKind>) {
        self._selection = Binding(
            get: { .cli(selection.wrappedValue) },
            set: { newValue in
                if let kind = newValue.cli {
                    selection.wrappedValue = kind
                }
            }
        )
        self.includesAPIChat = false
        self.label = "CLI"
    }

    /// The pane-type chooser: every CLI plus API Chat, labelled "Type:".
    init(paneType: Binding<NewPaneType>) {
        self._selection = paneType
        self.includesAPIChat = true
        self.label = "Type"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label + ":")
                Picker(label, selection: $selection) {
                    ForEach(NewPaneType.options(includingAPIChat: includesAPIChat), id: \.self) { type in
                        Text(type.displayName).tag(type)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel(label)
                .labelsHidden()
            }

            if let disclosure = selection.hookTrustDisclosure {
                Text(disclosure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let limits = selection.capabilityLimitsDisclosure {
                Text(limits)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// What a new pane runs: one of the CLIs, or an API Chat pane. The New Pane
/// sheet's "Type:" segments are `options(includingAPIChat: true)`.
nonisolated enum NewPaneType: Hashable, Sendable {
    case cli(CLIKind)
    case apiChat

    /// The CLI this pane runs, or nil for an API Chat pane.
    var cli: CLIKind? {
        switch self {
        case .cli(let kind): kind
        case .apiChat: nil
        }
    }

    /// Whether the pane keeps a conversation that session MCP servers
    /// apply to. API Chat panes never read an MCP selection.
    var carriesConversation: Bool {
        switch self {
        case .cli(let kind): kind.carriesConversation
        case .apiChat: false
        }
    }

    var displayName: String {
        switch self {
        case .cli(let kind): kind.displayName
        case .apiChat: "API Chat"
        }
    }

    /// The CLI's hook-trust disclosure, so the Codex choice is never offered
    /// without it; nil for every other type.
    var hookTrustDisclosure: String? { cli?.hookTrustDisclosure }

    /// Hermes Agent Support: what the selected CLI's panes lack, rendered
    /// by `CLIChooser.body` beside the picker; nil for every other type.
    var capabilityLimitsDisclosure: String? { cli?.capabilityLimitsDisclosure }

    /// Hermes Agent Support: whether this pane type reads a session MCP
    /// selection. Exhaustive, no `default:`: a new type must decide.
    var usesSessionMCPServers: Bool {
        switch self {
        case .cli(.claude), .cli(.codex):
            return true
        case .cli(.hermes), .cli(.shell), .apiChat:
            return false
        }
    }

    /// Every CLI in `CLIKind.allCases` order, then API Chat when asked.
    static func options(includingAPIChat: Bool) -> [NewPaneType] {
        let clis = CLIKind.allCases.map { NewPaneType.cli($0) }
        return includingAPIChat ? clis + [.apiChat] : clis
    }
}
