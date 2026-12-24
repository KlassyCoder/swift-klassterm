import Darwin
import Foundation
import os

/// Which CLI a pane runs. Immutable for the pane's whole life (safety
/// property S2): `claudeSessionId` holds whichever CLI's session id this
/// names, so flipping it would hand a Codex id to `claude --resume`, which is
/// a silent wrong-conversation resume rather than a failure.
///
/// **The raw values are the on-disk `pane.cli` column values**, so they are
/// load-bearing, not cosmetic: `v5_pane_cli`'s `DEFAULT 'claude'` and every
/// backfilled row depend on `CLIKind.claude.rawValue == "claude"`.
nonisolated enum CLIKind: String, CaseIterable, Codable, Equatable, Sendable {
    case claude = "claude"
    case codex = "codex"
    /// Hermes Agent Support: a pane running `hermes chat`. Its sessions run
    /// in a shared gateway, so it takes none of the per-spawn channels (see
    /// `supportsPerSpawnChannels`).
    case hermes = "hermes"
    /// Pane Actions slice 3: a terminal pane running the user's login
    /// shell.
    case shell = "shell"

    /// Display name for the chooser and the rail.
    var displayName: String {
        switch self {
        case .claude:
            return "Claude Code"
        case .codex:
            return "Codex"
        case .hermes:
            return "Hermes Agent"
        case .shell:
            return "Terminal"
        }
    }

    /// The SF Symbol the rail row and the compact header show for this
    /// CLI's panes. Sidebar Polish (2026-10-14, user decision "tinted
    /// glyph"): the old `sparkle` / `chevron.left.forwardslash.chevron.right`
    /// pair did not say which provider a pane used, so each agent now gets
    /// a glyph shaped like its provider's mark - Claude's starburst as an
    /// asterisk, Codex's hexagonal mark as a hexagon - drawn in that
    /// provider's colour (`kindTint`). Exhaustive, no `default:`: a fourth
    /// CLI must fail to compile here rather than share a glyph.
    var kindSymbol: String {
        switch self {
        case .claude:
            return "asterisk"
        case .codex:
            return "hexagon"
        case .hermes:
            return "paperplane"
        case .shell:
            return "terminal"
        }
    }

    /// The colour `kindSymbol` is drawn in; see `PaneKindTint`.
    var kindTint: PaneKindTint {
        switch self {
        case .claude:
            return .claude
        case .codex:
            return .codex
        case .hermes:
            return .neutral
        case .shell:
            return .neutral
        }
    }

    /// Pane Actions slice 3: whether this CLI's panes carry a conversation
    /// (a session id, a resume). Only the terminal kind does not: a shell
    /// pane never mints or resumes an id. A Hermes pane carries one, but
    /// not the hook or MCP channels; those gate on
    /// `supportsPerSpawnChannels`.
    var carriesConversation: Bool {
        switch self {
        case .claude, .codex, .hermes:
            return true
        case .shell:
            return false
        }
    }

    /// Hermes Agent Support: whether KlassTerm can hand this CLI per-pane
    /// hooks and MCP servers at launch. It gates the hook, messaging, MCP
    /// and discovered-session-id paths. Hermes cannot take them: its
    /// sessions run in a shared gateway that KlassTerm cannot configure per
    /// pane.
    var supportsPerSpawnChannels: Bool {
        switch self {
        case .claude, .codex:
            return true
        case .hermes, .shell:
            return false
        }
    }

    /// Hermes Agent Support: whether a pane of this CLI receives KlassTerm's
    /// environment (user variables and `KLASSTERM_PANE_ID`). A Hermes client
    /// can start a shared gateway that freezes its environment, so a Hermes
    /// child gets the base environment only. Exhaustive, no `default:`.
    var receivesKlassTermEnvironment: Bool {
        switch self {
        case .claude, .codex, .shell:
            return true
        case .hermes:
            return false
        }
    }

    /// Hermes Agent Support: what this CLI's panes lack, rendered by
    /// `CLIChooser`. `nil` for every CLI that takes the full channel set.
    var capabilityLimitsDisclosure: String? {
        switch self {
        case .claude, .codex, .shell:
            return nil
        case .hermes:
            return "Hermes Agent runs its sessions in a shared background gateway that KlassTerm cannot configure per pane, so Hermes panes have no attention status, no peer messaging, and no KlassTerm MCP servers; they use your Hermes configuration and do not receive KlassTerm's environment variables. Closing a pane disconnects it from the session and may leave a running turn going."
        }
    }

    /// Pane Actions slice 3: the signal close, restart and quit phase 1
    /// send this CLI's process group. Agents keep SIGTERM; a terminal pane
    /// closes on SIGHUP, which the plan measured an interactive login
    /// shell to honour where it ignores SIGTERM (section 1.3).
    var closeSignal: Int32 {
        switch self {
        case .claude, .codex:
            return SIGTERM
        case .hermes:
            return SIGTERM
        case .shell:
            return SIGHUP
        }
    }

    /// Non-nil exactly when this CLI's panes launch with a flag that widens
    /// what runs on the user's machine, rendered by `CLIChooser` next to
    /// the picker that offers the choice (Amendment 2, safety property S5
    /// as rewritten).
    ///
    /// The `.codex` text names the flag verbatim so that
    /// `CLIHookTrustDisclosureTests` can hold this string and
    /// `HookConfigWriter.codexArguments`'s output to the same literal, and
    /// deliberately does not enumerate hook sources: the `project` hook
    /// source (V-CX2) is narrowed, not closed, so "any other hook Codex
    /// loads for that session" is the claim this text can actually make.
    ///
    /// Exhaustive switch, no `default:` (row DS7): a new CLI case must fail to
    /// compile here until someone decides what it discloses, rather than
    /// silently defaulting to "nothing".
    var hookTrustDisclosure: String? {
        switch self {
        case .claude:
            return nil
        case .codex:
            return "Codex panes launch with --dangerously-bypass-hook-trust. KlassTerm's attention and resume depend on it, and it also lets any other hook Codex loads for that session run without asking you to trust it first."
        case .hermes:
            // KlassTerm passes Hermes no trust-widening flag.
            return nil
        case .shell:
            return nil
        }
    }

    /// Tolerant decode for matrix rows ST3/ST4: never throws, never guesses.
    /// An unrecognised, empty, whitespace-padded, or differently-cased raw
    /// value returns `nil`; the caller (`init(from:)` below) logs and
    /// substitutes `.claude`.
    ///
    /// Exact match only, via the synthesized `init?(rawValue:)` every
    /// `String`-backed enum gets for free - no `trimmingCharacters`, no
    /// `lowercased()`, no `hasPrefix`. Row ST4 exists precisely because each
    /// of those would wrongly accept a near-miss spelling (`"codex "`,
    /// `"codexX"`, `"CODEX"`) that must degrade instead.
    static func recognised(_ rawValue: String?) -> CLIKind? {
        guard let rawValue else { return nil }
        return CLIKind(rawValue: rawValue)
    }

    /// Tolerant decode, rows ST3 and ST4: an unrecognised `pane.cli` value
    /// must degrade ONE FIELD to `.claude`, never throw and take the whole
    /// `loadAll()` snapshot with it. `GRDBWorkstreamStore.loadAll` fetches
    /// every pane in one `fetchAll`, so a single hand-edited row, a
    /// downgrade from a build with a newer CLI case, or any future value would
    /// otherwise lose every pane the user has.
    ///
    /// Modelled on `HookEvent`'s "never throw the whole thing away for one
    /// field" rule, which this codebase already applies to every tolerant
    /// string field on a hook payload.
    ///
    /// **Placement deviates from the plan and the deviation is deliberate.**
    /// Section 5 says the CALLER (`PaneRecord`) substitutes `.claude`. That
    /// would mean hand-writing a nine-property `init(from:)` for a GRDB
    /// record, putting every other column's decoding at risk for one
    /// column's tolerance, and `workstreams-and-resume.md`'s two recorded
    /// GRDB silent-failure classes are precisely about hand-rolled
    /// encode/decode paths. The tests assert the BEHAVIOUR through
    /// `loadAll()` and do not care where it lives, so an implementer who
    /// prefers the plan's placement can move it without touching them.
    ///
    /// Encoding stays synthesized: a `String`-raw-value enum encodes
    /// through a single-value container to bare TEXT, which is what
    /// `aPanesCliIsStoredAsBareTextNeverAJSONWrappedValue` pins.
    init(from decoder: any Decoder) throws {
        let raw = try? decoder.singleValueContainer().decode(String.self)
        let recognised = Self.recognised(raw)
        if recognised == nil {
            Log.store.error("pane.cli held an unrecognised value, degrading this row's cli to .claude: \(raw ?? "<non-string>", privacy: .public)")
        }
        self = recognised ?? .claude
    }
}

/// Sidebar Polish (2026-10-14): which colour a pane's kind glyph is drawn
/// in. A value here rather than a SwiftUI `Color`, so `CLIKind` and
/// `RailRowModel` stay SwiftUI-free; `PaneKindTint.color` (in
/// `PaneRowView.swift`) is the one mapping to a real colour. `.neutral` keeps
/// the glyph's ordinary primary/secondary styling (a terminal pane, an API
/// chat pane, an unavailable pane).
nonisolated enum PaneKindTint: Equatable, Sendable {
    case claude
    case codex
    case neutral
}
