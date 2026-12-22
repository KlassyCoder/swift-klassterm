import Foundation
import Testing
@testable import KlassTerm

/// Worktree Main Session Delivery, Batch A (rows W1, W2, W4-W11): the pure
/// `DeliveryGate.isMain` decision once the gate checks identity first.
///
/// The rule under test (plan section 2, point 1): an event with `agent_id`
/// is never main; an event with no `agent_id` whose `session_id` is in the
/// accepted set is main whatever its `cwd`, and the containment check is not
/// consulted for it; an event with no `session_id`, or any event on a pane
/// with an empty accepted set, is decided by placement exactly as before,
/// worktree exclusion included; an id outside a non-empty accepted set is
/// not main.
///
/// The containment closure is a component-wise prefix check on literal
/// paths written in this file, and it counts its own invocations, so these
/// rows test the gate's order apart from the filesystem. The
/// real-directory path is Batch B and C.
@Suite("Worktree main session gate (identity first)")
struct WorktreeMainSessionGateTests {
    private static let folder = "/work/pane"
    private static let worktrees = "/work/pane/.claude/worktrees"
    private static let worktreeCWD = "/work/pane/.claude/worktrees/wt-1/KlassCRM"
    private static let folderCWD = "/work/pane/src"
    private static let elsewhereCWD = "/elsewhere"

    /// Synthetic ids: K is the pane's known id, P its pending `/clear` id,
    /// F a fresh id the pane has never accepted.
    private static let knownText = "0000000a-0000-4000-8000-00000000000a"
    private static let pendingText = "0000000b-0000-4000-8000-00000000000b"
    private static let freshText = "0000000f-0000-4000-8000-00000000000f"

    private struct IDs {
        let known: UUID
        let pending: UUID
        let fresh: UUID
    }

    private func makeIDs() throws -> IDs {
        let known = try #require(UUID(uuidString: Self.knownText))
        let pending = try #require(UUID(uuidString: Self.pendingText))
        let fresh = try #require(UUID(uuidString: Self.freshText))
        try #require(known != pending && known != fresh && pending != fresh, "fixture premise: the three ids are distinct")
        return IDs(known: known, pending: pending, fresh: fresh)
    }

    /// Test-local containment: `candidate` is `ancestor` or below it, by
    /// whole path components.
    private static func contained(_ candidate: String, _ ancestor: String) -> Bool? {
        candidate == ancestor || candidate.hasPrefix(ancestor + "/")
    }

    /// Fixture premise for every row that uses the literal paths: the
    /// worktree cwd is inside the folder AND inside its worktrees directory
    /// (so placement excludes it on an explicit `true`), the folder cwd is
    /// inside the folder and not under worktrees, and `/elsewhere` is
    /// outside the folder.
    private func requirePathPremises() throws {
        try #require(Self.contained(Self.worktreeCWD, Self.folder) == true, "fixture premise: the worktree cwd is inside the pane folder")
        try #require(Self.contained(Self.worktreeCWD, Self.worktrees) == true, "fixture premise: the worktree cwd is under .claude/worktrees")
        try #require(Self.contained(Self.folderCWD, Self.folder) == true, "fixture premise: the folder cwd is inside the pane folder")
        try #require(Self.contained(Self.folderCWD, Self.worktrees) == false, "fixture premise: the folder cwd is not under .claude/worktrees")
        try #require(Self.contained(Self.elsewhereCWD, Self.folder) == false, "fixture premise: /elsewhere is outside the pane folder")
    }

    private struct Verdict {
        let isMain: Bool
        let containmentCalls: Int
    }

    /// Runs the production gate once, counting containment calls. The
    /// closure is non-escaping, so the counter is a plain local.
    private func gate(
        _ eventName: String,
        sessionID: UUID?,
        agentID: String? = nil,
        cwd: String?,
        accepted: Set<UUID>,
        unresolvable: Bool = false
    ) -> Verdict {
        let event = HookEvent(hookEventName: eventName, sessionID: sessionID, agentID: agentID, cwd: cwd)
        var calls = 0
        let result = DeliveryGate.isMain(event, paneFolder: Self.folder, acceptedSessionIDs: accepted, isContained: { candidate, ancestor in
            calls += 1
            return unresolvable ? nil : Self.contained(candidate, ancestor)
        })
        return Verdict(isMain: result, containmentCalls: calls)
    }

    // MARK: - Accepted id in a worktree cwd (M1, M2)

    /// **Row W1 (M1, WSP2).** The pane's own main session has `cd`ed under
    /// `<folder>/.claude/worktrees/wt-1` and keeps its known id K: its
    /// `UserPromptSubmit` is main. This is the reported symptom.
    ///
    /// Production edit that makes this fail: restore the base gate body,
    /// running `MainSessionPredicate.isMainSession` before the accepted-id
    /// check (positive control P1).
    @Test func w1AcceptedKnownIDInAWorktreeCWDIsMain() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let verdict = gate("UserPromptSubmit", sessionID: ids.known, cwd: Self.worktreeCWD, accepted: [ids.known])
        #expect(verdict.isMain, "W1: an accepted id with no agent_id is main whatever its cwd")
    }

    /// **Row W2 (M2, WSP2).** Same shape with the pane's pending `/clear`
    /// id P (accepted {K, P}) on a `Stop`: main.
    ///
    /// Production edit that makes this fail: restore placement ahead of the
    /// id check (P1). Not caught here: dropping the pending `/clear` id from
    /// the accepted set, because this gate receives the set already built.
    /// That edit lives in `MessageCenter.isMainDelivery` and is caught by
    /// `Amendment3ReleaseTests.isMainDeliveryIsTheUnionOfTheThreeSources`
    /// and the held arm of RD5,
    /// `Amendment2DeliveryTests.aClearedConversationStillGetsInstructionsAndDelivery`.
    @Test func w2AcceptedPendingClearIDInAWorktreeCWDIsMain() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let accepted: Set<UUID> = [ids.known, ids.pending]
        try #require(accepted.count == 2, "fixture premise: the accepted set holds K and P")
        let verdict = gate("Stop", sessionID: ids.pending, cwd: Self.worktreeCWD, accepted: accepted)
        #expect(verdict.isMain, "W2: the pending /clear id is accepted, so its worktree-cwd Stop is main")
    }

    // MARK: - agent_id is never main (M6, WSP1)

    /// **Row W4 (M6, WSP1).** An event carrying `agent_id` "a1" with the
    /// known id K is not main, from the folder and from a worktree cwd.
    /// Paired positive for the folder arm: the same event without
    /// `agent_id` is main (in this body). The paired positive for the
    /// worktree arm is W1 (the same event without `agent_id`), which is red
    /// until the fix.
    ///
    /// Green on base by design (plan section 9: the `agent_id` guard is
    /// already first). Production edit that makes this fail: check the
    /// accepted id before `agent_id` (positive control P4).
    @Test func w4AnAgentIDIsNeverMainEvenWithTheKnownID() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let folderPositive = gate("PostToolUse", sessionID: ids.known, cwd: Self.folderCWD, accepted: [ids.known])
        #expect(folderPositive.isMain, "W4 paired positive: the same folder event without agent_id is main")
        let folderSubagent = gate("PostToolUse", sessionID: ids.known, agentID: "a1", cwd: Self.folderCWD, accepted: [ids.known])
        #expect(!folderSubagent.isMain, "W4: known id plus agent_id from the folder is not main")
        let worktreeSubagent = gate("PostToolUse", sessionID: ids.known, agentID: "a1", cwd: Self.worktreeCWD, accepted: [ids.known])
        #expect(!worktreeSubagent.isMain, "W4: known id plus agent_id from a worktree cwd is not main")
    }

    // MARK: - Ids outside a non-empty accepted set (M7, M13, WSP3)

    /// **Row W5 (M7, WSP3).** A 2.1.257-shape worktree sub-session: fresh
    /// id F, no `agent_id`, worktree cwd, `PostToolUse`, on a pane that
    /// knows K. Not main. Paired positive: W1 (the accepted id in the same
    /// cwd), red until the fix.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: accept any id whose event has no `agent_id`; treat a
    /// worktree cwd as main without consulting the id.
    @Test func w5AFreshIDInAWorktreeCWDIsNotMain() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let verdict = gate("PostToolUse", sessionID: ids.fresh, cwd: Self.worktreeCWD, accepted: [ids.known])
        #expect(!verdict.isMain, "W5: a fresh id from a worktree cwd is not main when the pane knows its id")
    }

    /// **Row W6 (M13, WSP3, D19 unchanged).** A foreign id F from the
    /// folder cwd on a pane that knows K: not main. Paired positive in this
    /// body: K from the same cwd is main.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: let a placement-passing event with an unknown id through
    /// (WSP3 falsifier).
    @Test func w6AForeignIDInTheFolderIsNotMain() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let positive = gate("UserPromptSubmit", sessionID: ids.known, cwd: Self.folderCWD, accepted: [ids.known])
        #expect(positive.isMain, "W6 paired positive: the known id from the folder is main")
        let foreign = gate("UserPromptSubmit", sessionID: ids.fresh, cwd: Self.folderCWD, accepted: [ids.known])
        #expect(!foreign.isMain, "W6: a foreign id from the folder is not main")
    }

    // MARK: - No session id: placement decides (M10, M11, WSP5)

    /// **Row W7 (M10, WSP5).** An event with no `session_id` from a
    /// worktree cwd on a pane that knows K: placement decides and the
    /// worktree exclusion applies, so not main. Paired positive: W8.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: treat a missing `session_id` as accepted before placement;
    /// drop the worktree exclusion from `MainSessionPredicate`.
    @Test func w7NoSessionIDInAWorktreeCWDIsNotMain() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let verdict = gate("UserPromptSubmit", sessionID: nil, cwd: Self.worktreeCWD, accepted: [ids.known])
        #expect(!verdict.isMain, "W7: no session id from a worktree cwd is decided by placement and excluded")
    }

    /// **Row W8 (M11, D19 unchanged).** An event with no `session_id` from
    /// the folder cwd on a pane that knows K is main. Positive pair for W7.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: refuse an event with no `session_id` when the accepted set
    /// is non-empty.
    @Test func w8NoSessionIDInTheFolderIsMain() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let verdict = gate("UserPromptSubmit", sessionID: nil, cwd: Self.folderCWD, accepted: [ids.known])
        #expect(verdict.isMain, "W8: no session id from the folder passes placement and is main")
    }

    // MARK: - Empty accepted set: placement decides (M12, WSP5)

    /// **Row W9 (M12, WSP5).** A pane that knows no id (empty set): id F
    /// from a worktree cwd is not main; id F from the folder is main (the
    /// paired positive).
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: add `acceptedSessionIDs.isEmpty ||` to the id-first branch
    /// (positive control P7), which accepts the worktree arm.
    @Test func w9AnEmptyAcceptedSetFallsBackToPlacement() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let folderArm = gate("UserPromptSubmit", sessionID: ids.fresh, cwd: Self.folderCWD, accepted: [])
        #expect(folderArm.isMain, "W9 paired positive: empty set, folder cwd, any id is main")
        let worktreeArm = gate("UserPromptSubmit", sessionID: ids.fresh, cwd: Self.worktreeCWD, accepted: [])
        #expect(!worktreeArm.isMain, "W9: empty set, worktree cwd is not main")
    }

    // MARK: - Accepted id, no filesystem resolution (M4, M5, WSP2, WSP9)

    /// **Row W10 (M4, M5, WSP2, WSP9).** The known id K with no `agent_id`
    /// is main with `cwd` absent, with `cwd` outside the pane folder, and
    /// with a `cwd` the containment check cannot resolve (the worktree
    /// directory deleted while the session sits in it); in every arm the
    /// containment closure is called 0 times.
    ///
    /// Production edit that makes this fail: evaluate placement before the
    /// accepted id (P1, which also makes the count positive in the
    /// `/elsewhere` and unresolvable arms); require a `cwd` for an accepted
    /// id; read a `nil` containment answer as a refusal for an accepted id.
    @Test(arguments: ["absent", "elsewhere", "unresolvable"])
    func w10AnAcceptedIDIsMainWithoutConsultingContainment(_ arm: String) throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let verdict: Verdict
        switch arm {
        case "absent":
            verdict = gate("Stop", sessionID: ids.known, cwd: nil, accepted: [ids.known])
        case "elsewhere":
            verdict = gate("Stop", sessionID: ids.known, cwd: Self.elsewhereCWD, accepted: [ids.known])
        default:
            verdict = gate("Stop", sessionID: ids.known, cwd: Self.worktreeCWD, accepted: [ids.known], unresolvable: true)
        }
        #expect(verdict.isMain, "W10 \(arm): an accepted id is main whatever its cwd")
        #expect(verdict.containmentCalls == 0, "W10 \(arm): an accepted-id event does no containment resolution")
    }

    /// **Row W11 (WSP3, WSP5).** A fresh id F on a pane that knows K, with
    /// a `cwd` the containment check cannot resolve: not main (placement
    /// fails closed, and the id is not accepted anyway). Paired positive:
    /// W10's unresolvable arm (the accepted id in the same shape), red until
    /// the fix.
    ///
    /// Green on base by design (plan section 9). Production edit that makes
    /// this fail: skip the id check when containment cannot be resolved
    /// (answer main on a `nil` containment result before the accepted-id
    /// test). Not caught here: reading a `nil` containment answer as inside
    /// in `MainSessionPredicate.isMainSession`, because the id check still
    /// refuses F; row N41,
    /// `SessionTitleReadersTests.anEventWithNoCWDIsNeverTheMainSession`,
    /// catches that edit.
    @Test func w11AFreshIDWithAnUnresolvableCWDIsNotMain() throws {
        try requirePathPremises()
        let ids = try makeIDs()
        let verdict = gate("Stop", sessionID: ids.fresh, cwd: Self.worktreeCWD, accepted: [ids.known], unresolvable: true)
        #expect(!verdict.isMain, "W11: a fresh id with an unresolvable cwd is not main")
    }
}
