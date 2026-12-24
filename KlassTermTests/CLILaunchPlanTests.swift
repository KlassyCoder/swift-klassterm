import Foundation
import Testing
@testable import KlassTerm

/// Pure-function coverage for `CLILaunchPlan` - property P6's enforcement
/// point ("`.fresh` is constructible only from a `nil` stored session id").
///
/// **What this file does NOT prove**, per the pure-function trap this
/// project's test discipline names explicitly: calling
/// `CLILaunchPlan.plan(kind:existingSessionID:)` directly with hand-built
/// inputs proves only that the FUNCTION computes the right case for those
/// inputs. It says nothing about whether `PaneSession.attemptSpawn()`
/// actually calls it (as opposed to, say, building `--session-id` arguments
/// by hand and skipping this type entirely). That wiring is proven
/// separately, through the production path: `PaneSessionLifecycleTests
/// .restartAfterExitUsesResumeWithTheSameIdNeverSessionIdAgain` drives a
/// REAL spawn -> exit -> restart cycle and asserts the actual arguments
/// `port.start(_:)` received, which is the only way to catch a caller that
/// stopped going through `CLILaunchPlan` at all.
///
/// **The same split applies to Codex's argv ORDER (row LP5), and the half
/// this file can honestly hold is the smaller one.** F12 measured that
/// `codex exec resume <id> --sandbox read-only` fails with `unexpected
/// argument`, so every global option must precede the `resume` subcommand.
/// What THIS type owns is that `resume` is the first element `arguments`
/// contributes, which `aCodexResumePutsTheSubcommandFirstNotAFlag` below
/// pins. What it cannot own is that `attemptSpawn` concatenates in the
/// order `hookArguments + plan.arguments` rather than the reverse; that
/// needs a real spawn observed through `FakeChildProcessPort`. **That
/// half now exists**: `PaneSessionLifecycleTests
/// .aCodexSpawnPassesCodexsHookFlagsAndPutsThePlansArgumentsLast` and
/// `.everyCodexHookFlagPrecedesTheResumeSubcommand`. Neither test is
/// sufficient alone and this comment exists so nobody mistakes the first
/// for both.
///
/// **Row LP3 splits the same way, and only the pure half is here.**
/// `sessionIDToPersistBeforeSpawnIsNilForAFreshCodexPlan` proves the plan
/// carries no id to persist. It does not prove `attemptSpawn` then SKIPS
/// the persist rather than calling `onSessionIDMinted` with something: that
/// needs a real `.codex` spawn with a scripted persist closure, observed
/// through `FakeChildProcessPort`. **That half now exists**:
/// `PaneSessionLifecycleTests.aFreshCodexSpawnNeverCallsThePersistClosureAtAll`,
/// which asserts the closure was never CALLED rather than that nothing was
/// persisted, because a caller that unwrapped the `nil` into a fresh
/// `UUID()` would pass the weaker check.
///
/// **Renamed at the documentation pass, 2026-09-19**, from
/// `ClaudeLaunchPlanTests` in a file of the same name, to match the type
/// under test after it became `CLILaunchPlan`.
///
/// The lag was deliberate and is worth keeping as a technique rather than
/// reading as neglect: holding the test-node names byte-identical across
/// the rename commits is what let each run's observed red be matched per
/// assertion instead of by guesswork. A test node that changes its own
/// name in the same commit that changes behaviour cannot be compared
/// against the previous run, and this slice leaned on that comparison
/// repeatedly - once to catch a fixture that had never exercised its own
/// claim, and once to attribute a mutation's red set correctly when four
/// tests failed on a shared premise that named the wrong cause.
@Suite("CLILaunchPlan")
struct CLILaunchPlanTests {
    /// Fails if `plan(kind:existingSessionID:)` ever returned `.resume` for
    /// a `nil` input, or built the `.fresh` case's id from anything other
    /// than a fresh `UUID()` (e.g. a fixed/zero id, which would collide
    /// across every first-time pane).
    ///
    /// **Ported unchanged in value from the pre-Codex suite.** Every
    /// expected value here is what it was before this slice; only the
    /// `kind:` argument and the `.mode` indirection are new. A changed
    /// expected value would mean the restructure was done wrong.
    @Test func nilExistingIDProducesFreshWithAFreshlyMintedID() throws {
        let plan = CLILaunchPlan.plan(kind: .claude, existingSessionID: nil)

        guard case .fresh(let sessionID, _) = plan.mode else {
            Issue.record("expected .fresh, got \(plan.mode)")
            return
        }
        // `Mode.fresh` now carries `UUID?` rather than `UUID`, because a
        // `.codex` fresh plan genuinely has no id. `try #require` rather
        // than a force-unwrap: an unexpected `nil` must fail this test, not
        // kill the test host and take every other test with it.
        let mintedID = try #require(sessionID, "a .claude fresh plan must always carry a minted id")
        #expect(plan.arguments == ["--session-id", mintedID.uuidString])
        #expect(plan.sessionIDToPersistBeforeSpawn == mintedID)
    }

    /// **The single line that IS property P6's whole enforcement**: a
    /// non-nil existing id NEVER produces `.fresh`, under any input,
    /// including an id that has already failed to resume once. There is no
    /// "retry fresh with the same id" branch to test for its ABSENCE other
    /// than exhaustively trying inputs that might plausibly tempt one - a
    /// freshly minted id, and an all-zero id, both behave identically.
    ///
    /// **Extended to both CLIs at the Codex slice, and that is not
    /// decoration.** `plan(kind:existingSessionID:)` now branches on `kind`
    /// internally, so the shared `if let existingSessionID` guard is one
    /// restructure away from being moved inside the `.claude` arm. If that
    /// happened, a Codex pane holding a stored id would start a FRESH
    /// conversation and silently orphan the one the user was in, which is
    /// the more expensive half of this property rather than the cheaper
    /// one: Codex has no `--session-id` to collide on, so nothing would
    /// fail loudly.
    ///
    /// **Inverted at Pane Actions slice 3 (plan section 7).** The loop now
    /// runs over the CLIs that carry a conversation, `.claude` and `.codex`,
    /// and no longer over every case: a terminal pane never resumes
    /// (property SP-T1), which `TerminalPaneModelTests
    /// .aShellPlanIsAlwaysFreshAndNeverCarriesAnID` pins. The premise below
    /// states the exact filtered list, three since Hermes Agent Support.
    ///
    /// Production edit that makes this fail: move the `existingSessionID`
    /// check inside `plan`'s `.claude` case; or mark `.codex` as not
    /// carrying a conversation. **RED at the slice 3 stub (predicted)**:
    /// `carriesConversation` is `true` for `.shell` too, so the filtered
    /// list is `[.claude, .codex, .shell]` and the premise reds; the loop
    /// itself passes, since the stub still resumes a shell with an id.
    @Test func anyNonNilExistingIDAlwaysProducesResumeNeverFresh() {
        let ids = [UUID(), UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))]
        let conversationKinds = CLIKind.allCases.filter(\.carriesConversation)
        for kind in conversationKinds {
            for existingID in ids {
                let plan = CLILaunchPlan.plan(kind: kind, existingSessionID: existingID)
                guard case .resume(let sessionID) = plan.mode else {
                    Issue.record("expected .resume for \(kind) with existing id \(existingID), got \(plan.mode)")
                    continue
                }
                #expect(sessionID == existingID)
                #expect(!plan.arguments.contains("--session-id"), "\(kind) re-passed a mint flag for an existing id")
            }
        }
        // Paired positive for the `!contains` above: the loop really did
        // run over both conversation CLIs and both ids, so a `contains`
        // that reads false because the loop body never executed is ruled
        // out.
        // Hermes Agent Support: a Hermes pane carries a resumable handle,
        // so it is a conversation CLI too and resumes with an existing id.
        // **Predicted RED before the Hermes implementation** on this
        // premise: the stub's `carriesConversation` is `false` for
        // `.hermes`, so the filtered list is `[.claude, .codex]`.
        #expect(conversationKinds == [.claude, .codex, .hermes], "premise: exactly the three conversation CLIs were exercised above")
    }

    /// The `.claude` half of the split that replaced
    /// `sessionIDPropertyReadsTheWrappedIDForBothCases`. That test pinned
    /// "`sessionID` is non-optional and present for BOTH cases", a claim
    /// Codex falsifies: a `.codex` fresh plan has no id at all. The claim
    /// was not renamed, it was split, because merely adding `kind: .claude`
    /// to the old body would have preserved a statement the type no longer
    /// makes.
    ///
    /// **Expected values unchanged from the pre-Codex suite**, which is the
    /// point of keeping this half: `sessionIDToPersistBeforeSpawn` must
    /// read the same id whichever case wraps it, because `attemptSpawn`
    /// depends on that to persist without re-switching on the case.
    ///
    /// Production edit that makes this fail: have
    /// `sessionIDToPersistBeforeSpawn` return `nil` for `.claude` + `.fresh`
    /// (which would stop every first-ever Claude pane from persisting its
    /// minted id, matrix row 20's unresumable-but-healthy-looking pane), or
    /// add an explicit `private init` to `CLILaunchPlan` (the direct
    /// construction below stops compiling, which is the ruling this test
    /// also holds in place).
    @Test func sessionIDToPersistBeforeSpawnIsTheMintedIDForAFreshClaudePlan() throws {
        let existingID = UUID()
        let resumePlan = CLILaunchPlan(kind: .claude, mode: .resume(sessionID: existingID))
        #expect(resumePlan.sessionIDToPersistBeforeSpawn == existingID)

        let freshPlan = CLILaunchPlan.plan(kind: .claude, existingSessionID: nil)
        guard case .fresh(let mintedID, _) = freshPlan.mode else {
            Issue.record("expected .fresh from a nil existingSessionID")
            return
        }
        let id = try #require(mintedID, "a .claude fresh plan must always carry a minted id")
        #expect(freshPlan.sessionIDToPersistBeforeSpawn == id)
        // Paired positive: the two halves really are different ids, so the
        // two assertions above cannot both be reading one value.
        #expect(id != existingID)
    }

    /// **Row LP3, and the reason this property replaced `sessionID`.**
    /// Codex mints its own session id and reports it only afterward, in the
    /// `SessionStart` hook payload (F11: `codex --help`, `codex resume
    /// --help` and `codex exec --help` were read in full and carry no
    /// `--session-id`, `--session-name` or equivalent). So a fresh Codex
    /// launch has nothing to persist before spawning, and `attemptSpawn`
    /// must SKIP the persist step rather than call it with a fabricated
    /// placeholder.
    ///
    /// What a placeholder would cost, which is why `nil` and not a
    /// convenient UUID: the fabricated id goes into `pane.claudeSessionId`,
    /// whose partial unique index `idx_pane_claudeSession` then permanently
    /// shadows the REAL id when `SessionStart` finally delivers it. The
    /// pane looks healthy and can never resume.
    ///
    /// Production edit that makes this fail: mint a UUID in
    /// `plan(kind:existingSessionID:)`'s `.codex` case the way the
    /// `.claude` case does.
    @Test func sessionIDToPersistBeforeSpawnIsNilForAFreshCodexPlan() {
        let plan = CLILaunchPlan.plan(kind: .codex, existingSessionID: nil)

        #expect(plan.sessionIDToPersistBeforeSpawn == nil)
        guard case .fresh(let sessionID, _) = plan.mode else {
            Issue.record("expected .fresh from a nil existingSessionID, got \(plan.mode)")
            return
        }
        #expect(sessionID == nil, "a .codex fresh plan carries no session id at all")
        // Paired positive proving the fixture reaches a plan that exists
        // and is Codex's, so the two `nil` assertions above are about the
        // session id and not about a plan that was never built.
        #expect(plan.kind == .codex)

        // The second paired positive, and the one that makes the two `nil`
        // assertions mean something: only the FRESH case has nothing to
        // persist. A Codex pane that ALREADY holds an id must still persist
        // it, so the id survives a spawn that never reaches `SessionStart`.
        // Without this, an implementation returning `nil` for every
        // `.codex` plan would pass everything above while silently
        // discarding the id of every Codex pane that ever resumed.
        let existingID = UUID()
        let resumePlan = CLILaunchPlan.plan(kind: .codex, existingSessionID: existingID)
        #expect(resumePlan.sessionIDToPersistBeforeSpawn == existingID)
    }

    /// **A fresh Codex launch passes no session flags at all** - not
    /// `--session-id` (F11: it does not exist), not `resume` (there is
    /// nothing to resume), not a fabricated placeholder.
    ///
    /// Production edit that makes this fail: emit `--session-id` for
    /// `.codex` the way the `.claude` case does, or emit the `resume`
    /// subcommand unconditionally for Codex.
    @Test func aFreshCodexPlanPassesNoSessionFlagsAtAll() {
        let plan = CLILaunchPlan.plan(kind: .codex, existingSessionID: nil)

        #expect(plan.arguments == [])
        // Paired positives for the empty-array assertion: a `.claude` fresh
        // plan built the same way is NOT empty, so an implementation that
        // returned `[]` for everything would fail here rather than pass
        // both.
        #expect(!CLILaunchPlan.plan(kind: .claude, existingSessionID: nil).arguments.isEmpty)
    }

    /// **Row LP5, the half this type owns.** Codex resumes by SUBCOMMAND,
    /// `codex resume <id>`, not by flag, and F12 measured that every global
    /// option must precede it: `codex exec resume <id> --sandbox read-only`
    /// fails with `error: unexpected argument '--sandbox' found`, while
    /// `codex exec --sandbox read-only ... resume <id>` works. Since
    /// `attemptSpawn` builds the argv as `hookArguments + plan.arguments`,
    /// the subcommand being the FIRST element this property contributes is
    /// what keeps the `-c` hook flags ahead of it.
    ///
    /// The order is asserted explicitly, not just the membership: an
    /// implementation returning `[<uuid>, "resume"]` satisfies a
    /// set-equality or a `contains` check and produces an argv Codex
    /// rejects outright.
    ///
    /// Production edit that makes this fail: emit `["--resume", <uuid>]`
    /// for `.codex` (Claude's flag form), or reverse the two elements.
    @Test func aCodexResumePutsTheSubcommandFirstNotAFlag() throws {
        let existingID = UUID()
        let plan = CLILaunchPlan.plan(kind: .codex, existingSessionID: existingID)

        #expect(plan.arguments == ["resume", existingID.uuidString])
        let first = try #require(plan.arguments.first, "a codex resume must contribute at least one argument")
        #expect(first == "resume", "a global option placed before plan.arguments would land after the subcommand")
        // Negatives, each paired with the positive above: Claude's two flag
        // forms must not appear, and the assertion that they do not is only
        // meaningful because the array was just proven non-empty and
        // subcommand-led.
        #expect(!plan.arguments.contains("--resume"))
        #expect(!plan.arguments.contains("--session-id"))
    }
}
