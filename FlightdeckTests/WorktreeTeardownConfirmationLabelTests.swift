import Foundation
import Testing
@testable import Flightdeck

/// The pure, `static`, non-`private` functions the teardown sheet renders
/// and acts through - `title(for:)`, `nonDestructiveLabel(for:)`,
/// `destructiveLabel(for:)`, `message(for:)`, `actions(for:now:)`,
/// `statusRow(for:graceElapsed:)`, `host(for:isWorktreesSheetPresented:)`,
/// and the two extracted action bodies. Every value the sheet shows or
/// gates on flows through one of these over a `WorktreeTeardownPrompt`
/// value, which is what makes the async prompt (P4b-1 follow-up, 2026-09-11
/// ship run) reachable from `FlightdeckTests` at all: `FlightdeckUITests`
/// cannot run on the headless build server.
///
/// Rewritten at the async-teardown-prompt slice from the P4b-1 file of the
/// same name: the prompt no longer carries `uncommittedChangeCount`/
/// `uncommittedChangeCountWasMeasured`/`derivedData` as flat fields but a
/// `measurements: TeardownMeasurements` that is `.pending` first, and the
/// separate `WorktreeChangeCountReconfirmation` type is gone (merged into
/// this one prompt via `changeCountMismatch`).
///
/// `@MainActor`: `PaneWorkspace.WorktreeTeardownPrompt` is nested inside
/// `PaneWorkspace`, a `@MainActor final class`, and the app target (unlike
/// `FlightdeckTests`) sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so
/// constructing it needs the main actor.
@MainActor
@Suite("WorktreeTeardownConfirmation labels, messages, actions, status row, host")
struct WorktreeTeardownConfirmationLabelTests {
    private static let worktreePath = "/tmp/repo-worktrees/feature"

    private func record(state: WorktreeState = .active) -> WorktreeRecord {
        WorktreeRecord(repoPath: "/tmp/repo", worktreePath: Self.worktreePath, branch: "feature", state: state)
    }

    /// `rootWasReadable: true`, no matches, by default - the ordinary case
    /// where `message(for:)` adds no DerivedData sentence at all.
    private func emptyDerivedData(rootWasReadable: Bool = true) -> DerivedDataSweeper.DerivedDataMatchSet {
        DerivedDataSweeper.DerivedDataMatchSet(
            worktreePath: Self.worktreePath,
            matches: [],
            rootWasReadable: rootWasReadable,
            totalSizeBytes: 0,
            totalSizeIsLowerBound: false,
            frozenAt: Date()
        )
    }

    private func oneMatch(totalSizeBytes: Int64 = 1_000_000, isLowerBound: Bool = false) -> DerivedDataSweeper.DerivedDataMatchSet {
        let match = DerivedDataSweeper.Match(
            candidate: URL(fileURLWithPath: "/tmp/DerivedData/Flightdeck-abc"),
            canonicalCandidatePath: "/tmp/DerivedData/Flightdeck-abc",
            workspacePath: Self.worktreePath + "/Flightdeck.xcodeproj",
            bundlePaths: []
        )
        return DerivedDataSweeper.DerivedDataMatchSet(
            worktreePath: Self.worktreePath,
            matches: [match],
            rootWasReadable: true,
            totalSizeBytes: totalSizeBytes,
            totalSizeIsLowerBound: isLowerBound,
            frozenAt: Date()
        )
    }

    private func pendingPrompt(
        paneID: PaneID? = PaneID(),
        mismatch: PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch? = nil
    ) -> PaneWorkspace.WorktreeTeardownPrompt {
        // P5.3 Amendment 2 (A2-P4's signature half): a prompt cannot be
        // constructed without naming its window. These cases never read it.
        PaneWorkspace.WorktreeTeardownPrompt(paneID: paneID, worktreeRecord: record(), measurements: .pending, changeCountMismatch: mismatch, owningWindowID: WindowID())
    }

    private func resolvedPrompt(
        paneID: PaneID? = PaneID(),
        count: Int = 0,
        measured: Bool = true,
        derivedData: DerivedDataSweeper.DerivedDataMatchSet? = nil,
        mismatch: PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch? = nil
    ) -> PaneWorkspace.WorktreeTeardownPrompt {
        PaneWorkspace.WorktreeTeardownPrompt(
            paneID: paneID,
            worktreeRecord: record(),
            measurements: .resolved(uncommittedChangeCount: count, uncommittedChangeCountWasMeasured: measured, derivedData: derivedData ?? emptyDerivedData()),
            changeCountMismatch: mismatch,
            owningWindowID: WindowID()
        )
    }

    // MARK: - title(for:)

    /// Falsifying edit: hardcode `"Close Pane"` into `title(for:)`
    /// regardless of `paneID`.
    @Test func paneClosePathTitleNamesClosingThePane() {
        #expect(WorktreeTeardownConfirmation.title(for: pendingPrompt(paneID: PaneID())) == "Close Pane")
    }

    @Test func sheetPathTitleNamesRemovingTheWorktreeNotClosingAPane() {
        #expect(WorktreeTeardownConfirmation.title(for: pendingPrompt(paneID: nil)) == "Remove Worktree")
    }

    // MARK: - nonDestructiveLabel(for:) - D7's default button (row T9's label half)

    /// Falsifying edit: return `"Leave Worktree in Place"` from
    /// `nonDestructiveLabel(for:)` for every prompt.
    @Test func paneClosePathNonDestructiveLabelIsClosePaneOnly() {
        #expect(WorktreeTeardownConfirmation.nonDestructiveLabel(for: resolvedPrompt(paneID: PaneID())) == "Close Pane Only")
    }

    /// Falsifying edit: return `"Close Pane Only"` from
    /// `nonDestructiveLabel(for:)` for every prompt.
    @Test func sheetPathNonDestructiveLabelIsLeaveWorktreeInPlace() {
        #expect(WorktreeTeardownConfirmation.nonDestructiveLabel(for: resolvedPrompt(paneID: nil)) == "Leave Worktree in Place")
    }

    /// The label does not depend on the measurements - the button exists,
    /// disabled, from frame 1 (row T1). Falsifying edit: make
    /// `nonDestructiveLabel(for:)` return `""` while `.pending`.
    @Test func nonDestructiveLabelIsTheSameWhilePending() {
        #expect(WorktreeTeardownConfirmation.nonDestructiveLabel(for: pendingPrompt(paneID: PaneID())) == "Close Pane Only")
    }

    // MARK: - destructiveLabel(for:) - P4b-1 F5, carried across the reshape

    @Test func paneClosePathWithNoChangesKeepsClosePaneVerb() {
        let label = WorktreeTeardownConfirmation.destructiveLabel(for: resolvedPrompt(paneID: PaneID(), count: 0))
        #expect(label == "Close Pane and Remove Worktree")
    }

    @Test func sheetPathWithNoChangesUsesRemoveWorktreeVerb() {
        let label = WorktreeTeardownConfirmation.destructiveLabel(for: resolvedPrompt(paneID: nil, count: 0))
        #expect(label == "Remove Worktree")
    }

    /// F5's falsifying edit, still live: make the `count > 0` branch of
    /// `destructiveLabel(for:)` return a bare `"Remove Worktree (discards
    /// ...)"` regardless of `paneID`, dropping "Close Pane and ".
    @Test func paneClosePathWithChangesKeepsClosePaneAndRemoveWorktreeVerb() {
        let label = WorktreeTeardownConfirmation.destructiveLabel(for: resolvedPrompt(paneID: PaneID(), count: 3))
        #expect(label == "Close Pane and Remove Worktree (discards 3 uncommitted changes)")
    }

    @Test func sheetPathWithChangesUsesRemoveWorktreeVerb() {
        let label = WorktreeTeardownConfirmation.destructiveLabel(for: resolvedPrompt(paneID: nil, count: 3))
        #expect(label == "Remove Worktree (discards 3 uncommitted changes)")
    }

    @Test func singularChangeCountIsNotPluralized() {
        let label = WorktreeTeardownConfirmation.destructiveLabel(for: resolvedPrompt(paneID: nil, count: 1))
        #expect(label == "Remove Worktree (discards 1 uncommitted change)")
    }

    /// Row T6. Falsifying edit: drop the `uncommittedChangeCountWasMeasured`
    /// guard in `destructiveLabel(for:)` so an unmeasured prompt renders
    /// the bare verb (or "discards 0").
    @Test func unmeasuredPaneClosePathNamesThatMeasurementFailedAndKeepsClosePaneVerb() {
        let label = WorktreeTeardownConfirmation.destructiveLabel(for: resolvedPrompt(paneID: PaneID(), count: 0, measured: false))
        #expect(label == "Close Pane and Remove Worktree (uncommitted changes could not be measured)")
    }

    @Test func unmeasuredSheetPathNamesThatMeasurementFailed() {
        let label = WorktreeTeardownConfirmation.destructiveLabel(for: resolvedPrompt(paneID: nil, count: 0, measured: false))
        #expect(label == "Remove Worktree (uncommitted changes could not be measured)")
    }

    /// Row T1: the destructive button exists (disabled) from frame 1, with
    /// the bare verb - no count suffix can be shown before one is known.
    /// Falsifying edit: make `destructiveLabel(for:)` render "(discards 0
    /// uncommitted changes)" for `.pending`, or fall through to the
    /// unmeasured branch's "could not be measured" (which claims a
    /// measurement FAILED when it has merely not finished).
    @Test func pendingDestructiveLabelIsTheBareVerbWithNoCountClaim() {
        #expect(WorktreeTeardownConfirmation.destructiveLabel(for: pendingPrompt(paneID: PaneID())) == "Close Pane and Remove Worktree")
        #expect(WorktreeTeardownConfirmation.destructiveLabel(for: pendingPrompt(paneID: nil)) == "Remove Worktree")
    }

    // MARK: - message(for:) while .pending (row T1)

    /// Row T1: the sheet's message is correct from frame 1 - path, branch,
    /// "cannot be undone" - and claims NOTHING it does not yet know (no
    /// change count, no DerivedData sentence, no "could not"). Falsifying
    /// edit: have `message(for:)` treat `.pending` like an unmeasured
    /// `.resolved` (rendering "could not read this worktree's current git
    /// status") or like an empty one (rendering "could not inspect").
    @Test func pendingMessageNamesPathBranchAndIrreversibilityAndNothingUnknown() {
        let text = WorktreeTeardownConfirmation.message(for: pendingPrompt())
        #expect(text.contains(Self.worktreePath))
        #expect(text.contains("Branch: feature"))
        #expect(text.contains("This cannot be undone."))
        #expect(text.contains("The branch itself is left in place"))
        #expect(!text.contains("uncommitted change"))
        #expect(!text.contains("could not"))
        #expect(!text.contains("DerivedData"))
    }

    // MARK: - message(for:) once .resolved (rows T2-T6)

    @Test func messageNamesPathAndBranch() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt())
        #expect(text.contains(Self.worktreePath))
        #expect(text.contains("Branch: feature"))
        #expect(text.contains("This cannot be undone."))
        #expect(text.contains("The branch itself is left in place"))
    }

    /// Row T6 / P4a review finding 9: never claims a fact it does not have.
    /// Falsifying edit: drop the `uncommittedChangeCountWasMeasured` guard
    /// in `message(for:)` and always render the "N uncommitted change(s)"
    /// line.
    @Test func unmeasuredMessageNamesThatStatusCouldNotBeRead() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(count: 0, measured: false))
        #expect(text.contains("could not read this worktree's current git status"))
        #expect(!text.contains("0 uncommitted change"))
    }

    /// Row T2's change-count sentence. Falsifying edit: drop the
    /// `uncommittedChangeCount > 0` branch of `message(for:)`.
    @Test func measuredMessageWithChangesNamesTheCount() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(count: 2, measured: true))
        #expect(text.contains("2 uncommitted change(s) will be discarded"))
    }

    /// Negative with its positive premise: the message is a real one (it
    /// names the branch), and still omits the discard line for a clean,
    /// measured tree. Falsifying edit: render the discard line for
    /// `count == 0`.
    @Test func measuredMessageWithNoChangesOmitsTheDiscardLine() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(count: 0, measured: true))
        #expect(text.contains("Branch: feature"), "premise: a rendered message, not a placeholder")
        #expect(!text.contains("uncommitted change(s) will be discarded"))
    }

    /// Rows T3 and T4 (prompt-side row 26, NOT the execution-side row 62):
    /// `rootWasReadable == false` - which `DerivedDataSweeper.candidates`
    /// reports identically for an ABSENT and an UNREADABLE root - renders
    /// "could not inspect," never silence and never "0 folders". Falsifying
    /// edit: drop the `rootWasReadable` guard in `derivedDataLine(for:)`
    /// and fall straight through to the empty-matches branch.
    @Test func theMessageNeverClaimsZeroFoldersWhenTheRootWasUnreadable() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(derivedData: emptyDerivedData(rootWasReadable: false)))
        #expect(!text.contains("0"), "the message must not contain \"0\" anywhere when the root could not be inspected")
        #expect(text.contains("could not inspect"))
    }

    /// Row T5: a readable root with genuinely zero matches produces NO
    /// sentence at all - not "0 folders", and not "could not inspect".
    /// Falsifying edit: return the "could not inspect" sentence from
    /// `derivedDataLine(for:)` whenever `matches.isEmpty`.
    @Test func theMessageIsSilentAboutDerivedDataWhenThereAreGenuinelyZeroMatches() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(derivedData: emptyDerivedData(rootWasReadable: true)))
        #expect(text.contains("Branch: feature"), "premise: a rendered message, not a placeholder")
        #expect(!text.contains("DerivedData"))
        #expect(!text.contains("could not inspect"))
    }

    /// Row T2: N folders, a formatted size, "at least" ONLY when the walk
    /// was bounded (row 57 / SP-8). Falsifying edit: prefix "at least "
    /// unconditionally in `derivedDataLine(for:)`.
    @Test func theMessageNamesTheFolderCountAndSizeWhenMatchesExist() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(derivedData: oneMatch()))
        #expect(text.contains("1 Xcode DerivedData folder"))
        #expect(!text.contains("at least"))
    }

    @Test func theMessageSaysAtLeastOnlyWhenTheSizeWalkWasBounded() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(derivedData: oneMatch(isLowerBound: true)))
        #expect(text.contains("at least"))
    }

    // MARK: - message(for:) with a change-count mismatch (row T23, the merged reconfirmation)

    /// The old `WorktreeChangeCountReconfirmationPrompt.message(for:)`
    /// text, now rendered by the ONE `message(for:)` when
    /// `changeCountMismatch != nil`: both counts, "Nothing was removed.",
    /// and (P4a review finding 6) that this is the only re-confirmation
    /// Flightdeck will offer, unconditionally. Rendered while `.pending`
    /// too - the mismatch is known before the probe lands (row T23).
    /// Falsifying edit: drop the `changeCountMismatch` branch from
    /// `message(for:)`, or the trailing "only re-confirmation" sentence.
    @Test func mismatchMessageNamesBothCountsAndThatThisIsTheOnlyReprompt() {
        let mismatch = PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch(expectedCount: 1, foundCount: 4)
        let text = WorktreeTeardownConfirmation.message(for: pendingPrompt(paneID: nil, mismatch: mismatch))
        #expect(text.contains("You confirmed 1 uncommitted change(s)"))
        #expect(text.contains("this worktree now has 4"))
        #expect(text.contains("Nothing was removed."))
        #expect(text.contains("only re-confirmation Flightdeck will offer"))
        #expect(text.contains(Self.worktreePath))
        #expect(text.contains("Branch: feature"))
    }

    /// Positive companion: an ordinary prompt (no mismatch) never renders
    /// the reconfirmation sentences. Falsifying edit: render the "only
    /// re-confirmation" sentence unconditionally.
    @Test func ordinaryMessageDoesNotMentionAReconfirmation() {
        let text = WorktreeTeardownConfirmation.message(for: resolvedPrompt(count: 2))
        #expect(!text.contains("You confirmed"))
        #expect(!text.contains("re-confirmation"))
    }

    // MARK: - actions(for:now:) - SP-2, and the ONE TeardownAuthorization construction

    /// **SP-2 / rows T1, T8.** While `.pending` there is NO authorization
    /// and the buttons are disabled. Falsifying edit: make the `.pending`
    /// branch of `actions(for:now:)` return an enabled placeholder with an
    /// empty match set.
    @Test func pendingPromptHasNoAuthorizationAndIsDisabled() {
        let actions = WorktreeTeardownConfirmation.actions(for: pendingPrompt(), now: Date())
        #expect(actions.isEnabled == false)
        #expect(actions.authorization == nil)
    }

    /// The positive companion, row T2: once `.resolved`, the ONE
    /// `TeardownAuthorization` construction carries the measured count,
    /// `allowsForce` only because `count > 0`, `alsoDeleteBranch: false`
    /// (no UI affordance exists), `confirmedAt: now`, and the EXACT frozen
    /// set the user was shown (D-B). Falsifying edits, one per assertion:
    /// return `isEnabled: false` for `.resolved`; pass a literal `0` as
    /// `uncommittedChangeCount`; compute `allowsForce` from `wasMeasured`
    /// alone; pass `alsoDeleteBranch: true`; pass `Date()` instead of
    /// `now`; freeze a fresh set instead of carrying the resolved one.
    @Test func resolvedPromptWithChangesIsEnabledAndAuthorizesWithTheMeasuredValues() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let frozen = oneMatch(totalSizeBytes: 42)
        let actions = WorktreeTeardownConfirmation.actions(for: resolvedPrompt(count: 2, measured: true, derivedData: frozen), now: now)
        #expect(actions.isEnabled == true)
        let authorization = try #require(actions.authorization)
        #expect(authorization.uncommittedChangeCount == 2)
        #expect(authorization.allowsForce == true)
        #expect(authorization.alsoDeleteBranch == false)
        #expect(authorization.confirmedAt == now)
        #expect(authorization.derivedData == frozen)
    }

    /// `allowsForce` is `false` for a clean, measured worktree - `-f` is
    /// only ever passed when there is something to discard or when the
    /// count is unknown. Falsifying edit: hardcode `allowsForce: true`.
    @Test func resolvedCleanMeasuredPromptDoesNotAllowForce() throws {
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: resolvedPrompt(count: 0, measured: true), now: Date()).authorization)
        #expect(authorization.allowsForce == false)
        #expect(authorization.uncommittedChangeCount == 0)
    }

    /// Row T6: an unmeasured count authorizes with `allowsForce: true`
    /// (the count is a placeholder `0`, so `count > 0` alone would refuse
    /// force and then `git worktree remove` would fail on the dirty tree
    /// the dialog warned about). Falsifying edit: compute `allowsForce`
    /// from `count > 0` alone.
    @Test func resolvedUnmeasuredPromptAllowsForce() throws {
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: resolvedPrompt(count: 0, measured: false), now: Date()).authorization)
        #expect(authorization.allowsForce == true)
    }

    // MARK: - runDestructiveAction / runNonDestructiveAction - SP-3 (row T8 guard (b)), SP-11 (rows T9, T27, T28, T30)

    /// **SP-3 / row T8, and SP-11 / row T28 together.** While `.pending`
    /// BOTH action bodies refuse and call NEITHER callback - not the
    /// consequence, and not `onDismiss`. The ordered log is what makes
    /// the second half discriminating: "dismiss unconditionally at the
    /// top of the body" passes every happy-path test and ships a stray
    /// `.defaultAction` keystroke at a disabled button closing the sheet
    /// having done nothing. Falsifying edits: delete either body's guard
    /// (the consequence is logged); move `onDismiss()` ABOVE the guard in
    /// either body (`"dismiss"` is logged while the result is still
    /// `.refusedWhilePending`).
    @Test func aRefusedActionBodyDismissesNothing() {
        var log: [String] = []
        let destructive = WorktreeTeardownConfirmation.runDestructiveAction(for: pendingPrompt(), now: Date(), onDismiss: { log.append("dismiss") }) { _, _ in
            log.append("removed")
        }
        #expect(destructive == .refusedWhilePending)
        #expect(log == [], "a refused destructive body must neither dismiss nor act")

        let nonDestructive = WorktreeTeardownConfirmation.runNonDestructiveAction(for: pendingPrompt(paneID: PaneID()), now: Date(), onDismiss: { log.append("dismiss") }) { _ in
            log.append("closed")
        }
        #expect(nonDestructive == .refusedWhilePending)
        #expect(log == [], "a refused non-destructive body must neither dismiss nor act")
    }

    /// **SP-11 / rows T9, T27, positive companion.** Once `.resolved` the
    /// destructive body dismisses exactly once and THEN acts, handing the
    /// callback the prompt and the `actions(for:now:)` authorization. The
    /// log is ORDERED, so "dismiss before the callback" is pinned, not
    /// merely "dismiss happened". Falsifying edits: delete `onDismiss()`
    /// (log `["removed"]`); call it after the callback (`["removed",
    /// "dismiss"]`); return `.acted` without the callback; hand the
    /// callback a freshly built authorization instead of the gate's.
    @Test func destructiveActionBodyDismissesOnceThenActsWithTheGatesAuthorization() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let prompt = resolvedPrompt(count: 3, measured: true, derivedData: oneMatch(totalSizeBytes: 7))
        var log: [String] = []
        var received: (PaneWorkspace.WorktreeTeardownPrompt, WorktreeTeardownCoordinator.TeardownAuthorization)?
        let result = WorktreeTeardownConfirmation.runDestructiveAction(for: prompt, now: now, onDismiss: { log.append("dismiss") }) { prompt, authorization in
            log.append("removed")
            received = (prompt, authorization)
        }
        #expect(result == .acted)
        #expect(log == ["dismiss", "removed"])
        let (receivedPrompt, authorization) = try #require(received)
        #expect(receivedPrompt.id == prompt.id)
        #expect(authorization == WorktreeTeardownConfirmation.actions(for: prompt, now: now).authorization)
        #expect(authorization.uncommittedChangeCount == 3)
    }

    /// **SP-11 / rows T9, T27**, the non-destructive (default, Return)
    /// button: once `.resolved` it dismisses exactly once and THEN closes
    /// exactly the prompt's pane. Falsifying edits: delete `onDismiss()`
    /// (`["closed"]`); call it after (`["closed", "dismiss"]`); return
    /// `.acted` without `onCloseOnly`.
    @Test func nonDestructiveActionBodyDismissesOnceThenClosesThePromptsPane() {
        let paneID = PaneID()
        var log: [String] = []
        var closed: [PaneID] = []
        let result = WorktreeTeardownConfirmation.runNonDestructiveAction(for: resolvedPrompt(paneID: paneID), now: Date(), onDismiss: { log.append("dismiss") }) { id in
            log.append("closed")
            closed.append(id)
        }
        #expect(result == .acted)
        #expect(log == ["dismiss", "closed"])
        #expect(closed == [paneID])
    }

    /// **Row T30's dismiss half.** A sheet-initiated (`paneID == nil`)
    /// prompt has no pane to close, so "Leave Worktree in Place" IS the
    /// dismissal - exactly one `onDismiss()`, no `onCloseOnly`. Before
    /// AM-1 this body called neither, so that button did nothing at all
    /// on the sheet-initiated path (the earlier version of this test's
    /// doc comment claimed the sheet was dismissable by this button; it
    /// was not, and the log below is what makes the claim checkable).
    /// Falsifying edits: delete `onDismiss()` (log `[]` with `.acted`,
    /// the pre-AM-1 state); return `.refusedWhilePending` for a `nil`
    /// `paneID`.
    @Test func nonDestructiveActionBodyDismissesWithoutClosingForASheetInitiatedPrompt() {
        var log: [String] = []
        let result = WorktreeTeardownConfirmation.runNonDestructiveAction(for: resolvedPrompt(paneID: nil), now: Date(), onDismiss: { log.append("dismiss") }) { _ in
            log.append("closed")
        }
        #expect(result == .acted)
        #expect(log == ["dismiss"])
    }

    // MARK: - message(for:) with a mismatch AND a resolved match set - AM-3 / SP-10 / row T29

    /// **Row T29 / SP-10, the pure half.** A mismatch prompt whose own probe
    /// has resolved with a non-empty match set names BOTH the mismatch and
    /// the DerivedData folder. Blind-falsifier mutation 8 swapped the
    /// branch priority in `message(for:)` and 102 tests stayed green
    /// because no fixture built this state; the end-to-end half
    /// (`AsyncTeardownPromptTests.aResolvedMismatchPromptNamesItsDerivedDataEndToEnd`)
    /// is what proves production reaches it. Falsifying edit: restore the
    /// `else if` so the mismatch section suppresses the DerivedData
    /// sentence.
    @Test func aResolvedMismatchPromptNamesBothTheMismatchAndItsDerivedData() throws {
        let mismatch = PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch(expectedCount: 0, foundCount: 3)
        let prompt = resolvedPrompt(paneID: nil, count: 3, measured: true, derivedData: oneMatch(), mismatch: mismatch)
        let text = WorktreeTeardownConfirmation.message(for: prompt)
        #expect(text.contains("You confirmed 0 uncommitted change(s); this worktree now has 3."))
        #expect(text.contains("1 Xcode DerivedData folder"))
        // The mismatch still replaces the ordinary change-count sentence.
        #expect(!text.contains("3 uncommitted change(s) will be discarded"))
    }

    /// **SP-10 stated as a theory:** every `DerivedDataMatchSet` that
    /// `actions(for:now:)` turns into an authorization is named, verbatim
    /// via `derivedDataLine(for:)`, by the SAME prompt's `message(for:)` -
    /// D-B on the UI side ("the dialog named what it will delete"). Rows:
    /// an ordinary resolved prompt, a resolved mismatch prompt, and an
    /// unreadable-root prompt (whose sentence is "could not inspect").
    /// Falsifying edit: same as above; or drop `derivedDataLine` from the
    /// ordinary branch.
    @Test(arguments: [
        (mismatch: false, readable: true, label: "ordinary resolved prompt"),
        (mismatch: true, readable: true, label: "resolved mismatch prompt"),
        (mismatch: true, readable: false, label: "resolved mismatch prompt, unreadable root"),
    ])
    func whateverTheAuthorizationWouldDeleteTheMessageNames(mismatch: Bool, readable: Bool, label: String) throws {
        let set = readable ? oneMatch() : emptyDerivedData(rootWasReadable: false)
        let mismatchValue = mismatch ? PaneWorkspace.WorktreeTeardownPrompt.ChangeCountMismatch(expectedCount: 0, foundCount: 1) : nil
        let prompt = resolvedPrompt(paneID: nil, count: 1, measured: true, derivedData: set, mismatch: mismatchValue)
        let authorization = try #require(WorktreeTeardownConfirmation.actions(for: prompt, now: Date()).authorization, "premise: resolved prompts authorize")
        let sentence = try #require(WorktreeTeardownConfirmation.derivedDataLine(for: authorization.derivedData), "premise: this set has a sentence")
        #expect(WorktreeTeardownConfirmation.message(for: prompt).contains(sentence), "\(label)")
    }

    // MARK: - buttonOrder - AM-6 / SP-13

    /// **SP-13.** Leading to trailing: Cancel, destructive, non-destructive
    /// default - the safe default in the trailing slot under both the
    /// pointer and Return, the destructive button never trailing (NSAlert's
    /// own layout). Each slot exactly once. Falsifying edit: reorder the
    /// constant. ("Declared and ignored by the view" has no unit falsifier;
    /// manual check M10.)
    @Test func buttonOrderIsCancelThenDestructiveThenTheDefault() {
        #expect(WorktreeTeardownConfirmation.buttonOrder == [.cancel, .destructive, .nonDestructiveDefault])
        #expect(Set(WorktreeTeardownConfirmation.buttonOrder) == Set(WorktreeTeardownConfirmation.ButtonSlot.allCases))
        #expect(WorktreeTeardownConfirmation.buttonOrder.last == .nonDestructiveDefault)
        #expect(WorktreeTeardownConfirmation.buttonOrder.last != .destructive)
    }

    // MARK: - statusRow(for:graceElapsed:) - rows T19/T20

    /// Row T19: the measured common case resolves in ~0.10 s, under the
    /// grace, so the spinner never appears - but the row's height is
    /// reserved from frame 1. Falsifying edit: return `.checking(...)` from
    /// `statusRow` for every `.pending` prompt regardless of `graceElapsed`.
    @Test func pendingBeforeTheGraceReservesSpaceWithoutASpinner() {
        #expect(WorktreeTeardownConfirmation.statusRow(for: pendingPrompt(), graceElapsed: false) == .reservedSpace)
    }

    /// Row T20: past the grace, a spinner and this exact text until
    /// resolved. Falsifying edit: return `.reservedSpace` for every
    /// `.pending` prompt (the spinner never appears), or change the text.
    @Test func pendingAfterTheGraceShowsTheSpinnerAndTheCheckingText() {
        let row = WorktreeTeardownConfirmation.statusRow(for: pendingPrompt(), graceElapsed: true)
        #expect(row == .checking("Checking this worktree for uncommitted changes and Xcode build data..."))
    }

    /// Once `.resolved` the row is `.resolved` whether or not the grace
    /// elapsed - the same reserved height, no spinner, no jump at
    /// resolution. Falsifying edit: return `.checking(...)` for a
    /// `.resolved` prompt when `graceElapsed` (a spinner that never
    /// stops).
    @Test(arguments: [false, true])
    func resolvedIsResolvedRegardlessOfTheGrace(graceElapsed: Bool) {
        #expect(WorktreeTeardownConfirmation.statusRow(for: resolvedPrompt(), graceElapsed: graceElapsed) == .resolved)
    }

    /// Plan section 3.4, with the arithmetic: measured common case 0.10 s;
    /// 0.25 s / 0.10 s = 2.5x margin before a spinner would flash; slow
    /// case 3.0 s (the `SizeBudget.default.maxDuration` wall-clock bound),
    /// so the spinner is visible from 0.25 s to 3.0 s. Falsifying edit:
    /// change `spinnerGrace`.
    @Test func theSpinnerGraceIsAQuarterSecond() {
        #expect(WorktreeTeardownConfirmation.spinnerGrace == 0.25)
        #expect(WorktreeTeardownConfirmation.spinnerGrace / 0.10 == 2.5)
        #expect(WorktreeTeardownConfirmation.spinnerGrace < DerivedDataSweeper.SizeBudget.default.maxDuration)
    }

    // MARK: - host(for:isWorktreesSheetPresented:) - row T26 (and the row T25 orphan)

    /// **Row T26: both hosts evaluate the binding for one prompt; exactly
    /// one presents.** Deviates from the plan's stated discriminator
    /// (`paneID != nil` -> console, `nil` -> WorktreesSheet) deliberately:
    /// under that rule the row 22 reconfirmation for a RAIL-driven pane
    /// close (`paneID == nil`, since the pane is already gone, and NO sheet
    /// open) would be presented by nobody - exactly the row T25 orphan,
    /// and a silent regression of "re-presents exactly once". The rule
    /// pinned here: a pane-close prompt is always the console's; a
    /// `paneID == nil` prompt is the Worktrees sheet's only while that
    /// sheet is up, and the console's otherwise. Falsifying edit: restore
    /// the plan's bare `paneID` test (the third row reddens), or return
    /// `.console` unconditionally (the second row reddens).
    @Test(arguments: [
        (hasPane: true, sheetOpen: false, host: TeardownPromptHost.console),
        (hasPane: false, sheetOpen: true, host: TeardownPromptHost.worktreesSheet),
        (hasPane: false, sheetOpen: false, host: TeardownPromptHost.console),
        (hasPane: true, sheetOpen: true, host: TeardownPromptHost.console),
    ])
    func exactlyOneHostPresentsEachPrompt(hasPane: Bool, sheetOpen: Bool, host: TeardownPromptHost) {
        let prompt = pendingPrompt(paneID: hasPane ? PaneID() : nil)
        #expect(WorktreeTeardownConfirmation.host(for: prompt, isWorktreesSheetPresented: sheetOpen) == host)
    }
}
