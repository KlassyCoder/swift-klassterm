import Foundation
import Testing
@testable import KlassTerm

/// The sidebar's status projector supplies text and tint for every state.
@MainActor
@Suite("Pane row status and badges")
struct PaneRowViewTests {
    /// Characterization. Blanking the projected text for any state fails.
    @Test(arguments: [
        PaneSessionState.idle,
        .awaitingGeometry,
        .running,
        .terminating(intent: .close),
        .terminating(intent: .restart),
        .exited(rawWaitStatus: 0),
        .ioError,
        .preflightFailed(reason: "no claude found"),
        .closed,
        .dormant,
        .resumeFailed(sessionID: UUID(), rawWaitStatus: 1)
    ])
    func badgeIsNonEmptyForEveryState(_ state: PaneSessionState) {
        #expect(!RailPaneStatus(terminalState: state).text.isEmpty)
    }

    /// Fails if `.terminating(.close)` and `.terminating(.restart)` were
    /// ever collapsed to the same badge text (e.g. both mapped to
    /// "Terminating…") - a user watching the rail needs to tell "closing"
    /// apart from "restarting".
    @Test func closingAndRestartingRenderDistinctBadges() {
        let closing = RailPaneStatus(terminalState: .terminating(intent: .close))
        let restarting = RailPaneStatus(terminalState: .terminating(intent: .restart))
        #expect(closing.text != restarting.text)
    }

    /// P2, property P9 ("every pane state is visible to the user"): `.dormant`
    /// and `.resumeFailed` must render badges distinct from each other AND
    /// from every pre-P2 state - in particular distinct from `.idle`, which
    /// a badge text of `"Idle"` for `.dormant` would be easy to fall back to
    /// by accident since both mean roughly "no child yet."
    @Test func dormantAndResumeFailedRenderDistinctBadgesFromEachOtherAndFromIdle() {
        let dormant = RailPaneStatus(terminalState: .dormant).text
        let resumeFailed = RailPaneStatus(terminalState: .resumeFailed(sessionID: UUID(), rawWaitStatus: 1)).text
        let idle = RailPaneStatus(terminalState: .idle).text
        #expect(dormant != resumeFailed)
        #expect(dormant != idle)
        #expect(resumeFailed != idle)
    }

    /// S1. Swapping idle and running or assigning every exit the same tint
    /// fails. The raw statuses encode clean exit, exit code 1 (1 << 8), and
    /// signal 15 in the POSIX wait status layout.
    @Test(arguments: [
        (.idle, "Idle", .yellow),
        (.awaitingGeometry, "Starting…", .yellow),
        (.running, "Running", .green),
        (.terminating(intent: .restart), "Restarting…", .yellow),
        (.terminating(intent: .stop), "Stopping…", .yellow),
        (.terminating(intent: .close), "Closing…", .yellow),
        (.exited(rawWaitStatus: 0), "Exited (exited normally, status 0)", .gray),
        (.exited(rawWaitStatus: 256), "Exited (exited normally, status 1)", .red),
        (.exited(rawWaitStatus: 15), "Exited (terminated by signal 15)", .red),
        (.preflightFailed(reason: "Missing executable"), "Failed to start", .red),
        (.ioError, "IO error", .red),
        (.dormant, "Not resumed", .gray),
        (.resumeFailed(sessionID: UUID(), rawWaitStatus: 256), "Conversation not found", .red),
        (.closed, "Closed", .gray),
    ] as [(PaneSessionState, String, RailPaneStatus.Tint)])
    func terminalStatusProjectsTextAndTint(
        state: PaneSessionState,
        text: String,
        tint: RailPaneStatus.Tint
    ) {
        let status = RailPaneStatus(terminalState: state)
        #expect(status.text == text)
        #expect(status.tint == tint)
    }

    /// S2. Treating an interrupted request as a failure, classifying an
    /// unsaved response as ready, or ignoring the unseen reply changes
    /// the projected result.
    @Test(arguments: [
        (.ready, false, "Ready", .green),
        (.ready, true, "Reply ready", .green),
        (.preparing(UUID()), false, "Preparing…", .yellow),
        (.sending(UUID()), false, "Sending…", .yellow),
        (.failed(UUID(), .timeout), false, "Failed", .red),
        (.interrupted(UUID()), false, "Interrupted", .gray),
        (.unsavedResponse(UUID(), "Reply", .persistenceFailure), false, "Not saved", .red),
        (.unsavedResponse(UUID(), "Reply", .historyLimit), false, "Not saved", .red),
        (.unavailable("Conversation is missing"), false, "Unavailable", .red),
        (.closed, false, "Closed", .gray),
    ] as [(APIChatSessionState, Bool, String, RailPaneStatus.Tint)])
    func chatStatusProjectsTextAndTint(
        state: APIChatSessionState,
        hasUnseenReply: Bool,
        text: String,
        tint: RailPaneStatus.Tint
    ) {
        let status = RailPaneStatus(chatState: state, hasUnseenReply: hasUnseenReply)
        #expect(status.text == text)
        #expect(status.tint == tint)
    }

    /// Background Agent Attention, Amendment 1 F4 (2026-09-25):
    /// `PaneRowView.attentionBadge(for:)` lost its last production caller
    /// when `railModel` moved to `RailAttentionIndicator`, so its two pins
    /// (`attentionBadgeIsNonNilForNeedsYouWorkingAndDone`,
    /// `attentionBadgeTextMatchesPaneAttentionsOwnBadgeText`) are retired
    /// with it. The second one's property moves here: the rail's badge
    /// WORDING is `PaneAttention.badgeText`'s, read through, never a second
    /// hand-written string. The literal half (and idle/exited carrying no
    /// indicator) is `BackgroundAgentAttentionTests
    /// .attentionIndicatorsCarryTheirTextSymbolAndColour`.
    ///
    /// Production edit that makes this fail: hard-code a different string
    /// in `RailAttentionIndicator.badgeText` for any case (for example
    /// "Busy" for `.working`) instead of reading `PaneAttention.badgeText`.
    /// Green on the current tree by design: a moved pin, not new behaviour.
    @Test func railIndicatorBadgeTextIsPaneAttentionsOwnBadgeText() {
        #expect(RailAttentionIndicator.needsYou.badgeText == PaneAttention.needsYou.badgeText)
        #expect(RailAttentionIndicator.working.badgeText == PaneAttention.working.badgeText)
        #expect(RailAttentionIndicator.done.badgeText == PaneAttention.done.badgeText)
    }

    /// **F1 (P3 review, the BLOCKER it exists to close):** `hookChannelBadge
    /// (for:cli:)` must read "Attention unavailable" for exactly the two cases
    /// `HookChannelState.isUnavailableToTheUser` calls `true`
    /// (`.unavailable`/`.silent`) and `nil` for the other three - falsifying
    /// edit: delete this function's call site in `PaneRowView.body` (the
    /// property this test cannot itself observe, since it drives the pure
    /// function directly - the same limitation this file's other pure
    /// badge-function tests already accept as its whole convention) or
    /// delete the `isUnavailableToTheUser` check inside this function.
    @Test func hookChannelBadgeReadsAttentionUnavailableWheneverIsUnavailableToTheUser() {
        #expect(PaneRowView.hookChannelBadge(for: .unknown, cli: .claude) == nil)
        #expect(PaneRowView.hookChannelBadge(for: .awaitingHandshake, cli: .claude) == nil)
        #expect(PaneRowView.hookChannelBadge(for: .live, cli: .claude) == nil)
        #expect(PaneRowView.hookChannelBadge(for: .unavailable("token registration refused"), cli: .claude) == "Attention unavailable")
        #expect(PaneRowView.hookChannelBadge(for: .silent, cli: .claude) == "Attention unavailable")
    }

    /// The `.unavailable(reason)` tooltip is the reason string VERBATIM -
    /// `HookChannelState.unavailable`'s own doc comment promises this.
    @Test func attentionUnavailableTooltipShowsTheUnavailableReasonVerbatim() {
        #expect(PaneRowView.attentionUnavailableTooltip(for: .unavailable("attention listener not ready")) == "attention listener not ready")
        #expect(!PaneRowView.attentionUnavailableTooltip(for: .silent).isEmpty)
    }

    // MARK: - What a Codex pane's row says (rows AT9 and RC4, property S3)

    /// **Row AT9 and safety property S3.** A pane whose hook channel never
    /// came up loses attention on Claude Code; on Codex it additionally
    /// loses RESUMABILITY, permanently, because `SessionStart` is the only
    /// way a Codex pane ever learns its own session id (F11: there is no
    /// `--session-id`). The existing wording understates that by an order
    /// of magnitude, so the text must differ and must name what is lost.
    ///
    /// **S3 is only satisfied if the Codex text is new AND the Claude text
    /// is untouched**, so both halves are asserted here, on the same two
    /// states, rather than in separate tests where one could drift.
    ///
    /// The `contains("resume")` assertion is deliberately a substring
    /// rather than a full-string equality: pinning the exact sentence would
    /// make every future copy edit a test failure, while the one thing that
    /// must survive a copy edit is that the user is told the session will
    /// not come back.
    ///
    /// Production edit that makes this fail: return the same string for
    /// both CLIs, or drop the `cli:` parameter and revert to the
    /// one-argument form.
    @Test func aCodexPaneWithNoHookChannelIsToldItsSessionWillNotBeResumable() {
        for state in [HookChannelState.unavailable("token registration refused"), .silent] {
            let codex = PaneRowView.hookChannelBadge(for: state, cli: .codex)
            let claude = PaneRowView.hookChannelBadge(for: state, cli: .claude)

            #expect(claude == "Attention unavailable", "the Claude wording must be untouched, byte for byte")
            #expect(codex != claude, "a Codex pane with no hook channel says the same thing as a Claude one")
            #expect(codex?.lowercased().contains("resume") == true, "the Codex badge does not say the session will not resume: \(codex ?? "<nil>")")
        }

        // Paired positive on the OTHER three states: the badge stays `nil`
        // for both CLIs when the channel is fine. Without this, an
        // implementation returning a Codex-specific string unconditionally
        // passes every assertion above while badging every healthy Codex
        // pane as broken.
        for healthy in [HookChannelState.unknown, .awaitingHandshake, .live] {
            #expect(PaneRowView.hookChannelBadge(for: healthy, cli: .codex) == nil)
            #expect(PaneRowView.hookChannelBadge(for: healthy, cli: .claude) == nil)
        }
    }

    /// **Row RC4.** "Start fresh session" and a restored-but-never-spawned
    /// pane both reach `DormantPaneView` with no session id. For Claude
    /// Code "No session yet" is accurate: the id would have been minted at
    /// spawn. For Codex it is misleading, because the id cannot exist
    /// before the child starts no matter what the user does (F11), and a
    /// user reading "not yet" reasonably looks for something to click.
    ///
    /// Asserted as "differs from the Claude wording" plus a substring,
    /// rather than a full sentence, for the same copy-edit reason as the
    /// badge above.
    ///
    /// Production edit that makes this fail: ignore `cli` in
    /// `DormantPaneView.noSessionText(cli:)`.
    @Test func aCodexPaneWithNoSessionIDSaysTheIDOnlyExistsOnceItStarts() {
        let claude = DormantPaneView.noSessionText(cli: .claude)
        let codex = DormantPaneView.noSessionText(cli: .codex)

        #expect(claude == "No session yet", "the Claude wording must be untouched, byte for byte")
        #expect(codex != claude)
        #expect(codex.lowercased().contains("start"), "the Codex wording does not say the id appears once the session starts: \(codex)")
        // Paired positive: neither is empty, so "differs" cannot be
        // satisfied by returning "" for Codex.
        #expect(!codex.isEmpty)
    }

    /// **Hermes row S11 (Q5).** A Hermes pane registers no hook token, so
    /// its row shows no hook-channel badge in ANY channel state; it would
    /// otherwise sit on every Hermes pane forever. The Claude and Codex
    /// strings for the same unavailable states are the paired positives
    /// and stay byte-identical.
    ///
    /// Production edit that makes this fail: give `.hermes` Claude's
    /// "Attention unavailable" arm, or drop it from the early guard.
    /// **Predicted RED**: `"STUB"` for `.unavailable` and `.silent`.
    @Test func aHermesPaneShowsNoHookChannelBadgeInAnyState() {
        let all: [HookChannelState] = [.unknown, .awaitingHandshake, .live, .unavailable("token registration refused"), .silent]
        for state in all {
            #expect(PaneRowView.hookChannelBadge(for: state, cli: .hermes) == nil, "a Hermes pane was badged in \(state)")
        }
        for state in [HookChannelState.unavailable("token registration refused"), .silent] {
            #expect(PaneRowView.hookChannelBadge(for: state, cli: .claude) == "Attention unavailable")
            #expect(PaneRowView.hookChannelBadge(for: state, cli: .codex) == "Attention unavailable - session will not resume")
        }
    }
}
