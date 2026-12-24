import Foundation
import Testing
@testable import KlassTerm

/// Pins `NewPaneType`, the value behind the New Pane sheet's "Type:"
/// segments: which options it offers, what each is called, and which carry
/// a conversation or the Codex hook-trust disclosure. Every expected value
/// is a literal; none is computed by `NewPaneType` itself.
///
/// The per-property tests read a literal case list rather than `options`,
/// so a wrong property reddens its own test even when `options` is also
/// wrong.
@Suite("New Pane type")
struct NewPaneTypeTests {
    /// The five pane types in segment order, written out by hand (Hermes
    /// Agent Support added `.cli(.hermes)` between Codex and Terminal).
    private static let allTypes: [NewPaneType] = [.cli(.claude), .cli(.codex), .cli(.hermes), .cli(.shell), .apiChat]

    /// "Hermes Agent Support - Amendment 1", step 1, verbatim.
    private static let hermesCapabilityLimits = "Hermes Agent runs its sessions in a shared background gateway that KlassTerm cannot configure per pane, so Hermes panes have no attention status, no peer messaging, and no KlassTerm MCP servers; they use your Hermes configuration and do not receive KlassTerm's environment variables. Closing a pane disconnects it from the session and may leave a running turn going."

    /// Row A1. Production mutation: `options` ignores `includingAPIChat`
    /// (always or never appends `.apiChat`), puts `.apiChat` first, or
    /// builds the CLI part from a hand-written list that drops `.shell` or
    /// `.hermes`. Hermes row U-1. **Predicted GREEN before the Hermes
    /// implementation**: `options` reads `CLIKind.allCases`, and the
    /// `.hermes` case declaration is the stub.
    @Test func optionsListEveryCLIThenAPIChat() throws {
        try #require(
            Set(CLIKind.allCases) == [.claude, .codex, .hermes, .shell],
            "premise: the literal option lists below name every CLIKind case"
        )
        #expect(NewPaneType.options(includingAPIChat: true) == [.cli(.claude), .cli(.codex), .cli(.hermes), .cli(.shell), .apiChat])
        #expect(NewPaneType.options(includingAPIChat: false) == [.cli(.claude), .cli(.codex), .cli(.hermes), .cli(.shell)])
    }

    /// Row A2. Production mutation: `displayName` returns something other
    /// than the CLI's own name for a CLI case (its `rawValue`, say), or a
    /// different label for `.apiChat` ("API", "Chat"). The second
    /// expectation is what the segments render: a wrong order in `options`
    /// also fails it. Hermes row U-1: **predicted RED** on
    /// `CLIKind.hermes.displayName == "STUB"`.
    @Test func displayNamesMatchTheSegments() {
        #expect(Self.allTypes.map(\.displayName) == ["Claude Code", "Codex", "Hermes Agent", "Terminal", "API Chat"])
        #expect(NewPaneType.options(includingAPIChat: true).map(\.displayName) == ["Claude Code", "Codex", "Hermes Agent", "Terminal", "API Chat"])
    }

    /// Row A3. Production mutation: `carriesConversation` returns true for
    /// `.apiChat` or for `.cli(.shell)`, or false for a conversation CLI;
    /// `cli` returns `.claude` (or any CLI) for `.apiChat`, or drops the
    /// associated value of a CLI case. Hermes: a Hermes pane carries a
    /// resumable handle, so it carries a conversation (row K4); **predicted
    /// RED** on the stubbed `false`.
    @Test func conversationAndCLIMapping() {
        #expect(Self.allTypes.map(\.carriesConversation) == [true, true, true, false, false])
        let expectedCLI: [CLIKind?] = [.claude, .codex, .hermes, .shell, nil]
        #expect(Self.allTypes.map(\.cli) == expectedCLI)
    }

    /// Row A4. The positive control is the Codex arm: the stub's and a
    /// hard-coded `nil` both fail it, so the three `nil` expectations
    /// cannot pass vacuously.
    ///
    /// Production mutation: `hookTrustDisclosure` returns `nil` for every
    /// case (the Codex choice offered with no disclosure beside it), or
    /// returns the Codex text for `.apiChat` or another CLI.
    @Test func onlyCodexCarriesTheDisclosure() throws {
        let codexText = try #require(
            CLIKind.codex.hookTrustDisclosure,
            "premise: CLIKind.codex has a hook-trust disclosure to forward"
        )
        try #require(
            codexText.contains("--dangerously-bypass-hook-trust"),
            "premise: the expected text is the real Codex disclosure"
        )
        #expect(NewPaneType.cli(.codex).hookTrustDisclosure == codexText)
        #expect(NewPaneType.cli(.claude).hookTrustDisclosure == nil)
        #expect(NewPaneType.cli(.shell).hookTrustDisclosure == nil)
        #expect(NewPaneType.apiChat.hookTrustDisclosure == nil)
        // Hermes Agent Support (W11): no trust flag, so no disclosure.
        // **Predicted RED** on the stubbed `"STUB"`.
        #expect(NewPaneType.cli(.hermes).hookTrustDisclosure == nil)
    }

    /// **Hermes row U-1, the capability disclosure.** `.cli(.hermes)`
    /// forwards the plan's step 1 literal; every other type has none.
    ///
    /// Production edit that makes this fail: return a constant (or `nil`)
    /// from `NewPaneType.capabilityLimitsDisclosure` instead of forwarding
    /// `cli?.capabilityLimitsDisclosure`, or forward it for `.apiChat`.
    /// **Predicted RED**: every type returns `"STUB"`.
    @Test func onlyHermesCarriesTheCapabilityLimitsDisclosure() {
        #expect(NewPaneType.cli(.hermes).capabilityLimitsDisclosure == Self.hermesCapabilityLimits)
        #expect(NewPaneType.cli(.claude).capabilityLimitsDisclosure == nil)
        #expect(NewPaneType.cli(.codex).capabilityLimitsDisclosure == nil)
        #expect(NewPaneType.cli(.shell).capabilityLimitsDisclosure == nil)
        #expect(NewPaneType.apiChat.capabilityLimitsDisclosure == nil)
    }

    /// **Hermes row U-1, session MCP servers.** Only Claude and Codex
    /// panes read a session MCP selection; a Hermes pane carries a
    /// conversation but takes no per-pane MCP servers (SP-H3), which is
    /// exactly why this is not `carriesConversation`.
    ///
    /// Production edit that makes this fail: define
    /// `usesSessionMCPServers` as `carriesConversation` (true for Hermes),
    /// or return true for `.apiChat`. **Predicted RED**: the stub inverts
    /// every arm.
    @Test func onlyClaudeAndCodexUseSessionMCPServers() {
        #expect(Self.allTypes.map(\.usesSessionMCPServers) == [true, true, false, false, false])
    }
}
