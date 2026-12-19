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
    /// The four pane types in segment order, written out by hand.
    private static let allTypes: [NewPaneType] = [.cli(.claude), .cli(.codex), .cli(.shell), .apiChat]

    /// Row A1. Production mutation: `options` ignores `includingAPIChat`
    /// (always or never appends `.apiChat`), puts `.apiChat` first, or
    /// builds the CLI part from a hand-written list that drops `.shell`.
    @Test func optionsListEveryCLIThenAPIChat() throws {
        try #require(
            Set(CLIKind.allCases) == [.claude, .codex, .shell],
            "premise: the literal option lists below name every CLIKind case"
        )
        #expect(NewPaneType.options(includingAPIChat: true) == [.cli(.claude), .cli(.codex), .cli(.shell), .apiChat])
        #expect(NewPaneType.options(includingAPIChat: false) == [.cli(.claude), .cli(.codex), .cli(.shell)])
    }

    /// Row A2. Production mutation: `displayName` returns something other
    /// than the CLI's own name for a CLI case (its `rawValue`, say), or a
    /// different label for `.apiChat` ("API", "Chat"). The second
    /// expectation is what the segments render: a wrong order in `options`
    /// also fails it.
    @Test func displayNamesMatchTheSegments() {
        #expect(Self.allTypes.map(\.displayName) == ["Claude Code", "Codex", "Terminal", "API Chat"])
        #expect(NewPaneType.options(includingAPIChat: true).map(\.displayName) == ["Claude Code", "Codex", "Terminal", "API Chat"])
    }

    /// Row A3. Production mutation: `carriesConversation` returns true for
    /// `.apiChat` or for `.cli(.shell)`, or false for a conversation CLI;
    /// `cli` returns `.claude` (or any CLI) for `.apiChat`, or drops the
    /// associated value of a CLI case.
    @Test func conversationAndCLIMapping() {
        #expect(Self.allTypes.map(\.carriesConversation) == [true, true, false, false])
        let expectedCLI: [CLIKind?] = [.claude, .codex, .shell, nil]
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
    }
}
