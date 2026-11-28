import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// P5.1: `PaneWorkspace.attentionQueue`, `attentionUnavailablePaneCount`,
/// `revealPane(id:)`, and the `.selected`/`.appBecameActive` ledger call
/// sites. Rows A1, A2, A3a/b/c, A6, A7, A8, A9, A10, A21, A22, A29, A30 and
/// property S1.7 (both directions).
///
/// Every pane is driven through `PaneWorkspace.openPane(...)` or
/// `bootstrap()`'s restore - never `PaneSession(...)` directly - using the
/// `PaneWorkspaceTests.makeWorkspace()` recipe (a scripted locator against a
/// throwaway `UserDefaults` suite, a `FakeWorkstreamStore`, a fixed
/// not-a-repository branch probe, `spawnPermittedOverride: true`, and a
/// scratch `derivedDataRootOverride` so no path in this file can ever reach
/// the developer's real DerivedData).
///
/// **Section 1.8 of the plan is the trap every count test here is built
/// around:** under the test host `attention.start()` never runs, so
/// `listenerState` stays `.idle`, so `onNeedsHookListenerPort` returns nil,
/// so EVERY pane spawned through `makeWorkspace()` reads
/// `hookChannelState == .unavailable("attention listener not ready")`. A
/// fixture expecting a count of 1 from one pane passes for the wrong reason.
/// The A3 tests are therefore a controlled comparison: three panes, one
/// variable per pane.
@MainActor
@Suite("Attention queue (P5.1)")
struct AttentionQueueTests {

    // MARK: - Fixtures (the `PaneWorkspaceTests.makeWorkspace()` recipe)

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.queue-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    private func makeTempDirectory() -> String {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-queue-tests-\(UUID().uuidString)", isDirectory: true)
        // A creation failure surfaces as `.preflightFailed` on the pane, which
        // every `openRunningPane` premise check (`state == .running`) catches.
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func makeDerivedDataRootOverride() -> URL {
        TestScratch.root
            .appendingPathComponent("flightdeck-queue-tests-derived-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeWorkspace(workstreamStore: (any WorkstreamStore)? = nil) throws -> PaneWorkspace {
        try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreamStore ?? FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: Self.succeedingLocator(),
            branchProbe: { _ in
                GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
            },
            derivedDataRootOverride: makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore()
        )
    }

    /// P5.3: geometry is per window. Claims one window (or reuses the open
    /// one), hosts every workstream not yet hosted anywhere in it, makes
    /// it KEY, and broadcasts 800x600 to it - the state production
    /// presents when one window shows the rail. Key by default because
    /// every discharge this suite asserts (`.selected` through
    /// `selectPane`/`revealPane`, `.appBecameActive` through activation)
    /// happens only in the key window while the app is active (D1/D2);
    /// under the test host nothing is key unless a test says so.
    @discardableResult
    private func layOut(_ workspace: PaneWorkspace) -> WindowID {
        let window = workspace.windows.openWindowIDs.first ?? workspace.windows.claimWindow()
        for workstream in workspace.workstreams.workstreams where workspace.windows.window(hosting: workstream.id) == nil {
            workspace.windows.host(workstream: workstream.id, in: window)
        }
        workspace.contentSizeDidChange(windowID: window, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(window)
        return window
    }

    /// A workspace with one default workstream hosted in one laid-out, key
    /// window, so every `openPane` spawns immediately.
    private func makeLaidOutWorkspace() throws -> (workspace: PaneWorkspace, workstream: WorkstreamID) {
        let workspace = try makeWorkspace()
        let workstream = try #require(workspace.createWorkstream(name: "M")?.id)
        layOut(workspace)
        return (workspace, workstream)
    }

    private func openRunningPane(_ workspace: PaneWorkspace, _ name: String, in workstream: WorkstreamID, select: Bool = false) -> PaneSession {
        let session = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: name, workstreamID: workstream, select: select)
        #expect(session.state == .running) // setup
        return session
    }

    /// `PermissionRequest` raises with the literal reason
    /// `PaneAttentionSignal.applying(_:kind:at:)` writes ("Needs your
    /// permission") - the provenance for every `reason` assertion below.
    private func raise(_ session: PaneSession, promptID: String, at now: Date? = nil) {
        let event = HookEvent(hookEventName: "PermissionRequest", promptID: promptID)
        if let now {
            session.applyHookEvent(event, at: now)
        } else {
            session.applyHookEvent(event)
        }
        #expect(session.attention == .needsYou) // setup: the raise really happened
    }

    private func queueIDs(_ workspace: PaneWorkspace) -> [PaneID] {
        workspace.attentionQueue.map(\.id)
    }

    private func isCollapsed(_ workspace: PaneWorkspace, _ workstream: WorkstreamID) -> Bool? {
        workspace.workstreams.workstreams.first(where: { $0.id == workstream })?.isCollapsed
    }

    // MARK: - Row A8: derived on every read, through the router

    /// **Row A8 / property S1.3.** The raise goes through
    /// `AttentionCenter.route` with a registered token - the production
    /// path - never `applyHookEvent` directly, so a green here proves the
    /// derivation is live, not that the test wrote the state it then read.
    /// Read before and after: an empty-then-populated pair is what a cached
    /// `attentionQueue` (S1.3's falsifying edit: store it in a property)
    /// cannot produce.
    ///
    /// Also pins the entry's shape: `reason` is the raising machine's own
    /// literal, `needsYouSince` is the signal's own timestamp,
    /// `workstreamName` is the workstream's, and - P5.3 - `windowLabel`
    /// names the window hosting the pane's workstream (the label test
    /// below pins both cases).
    @Test func aRaiseRoutedThroughTheRegisteredTokenAppearsOnTheNextRead() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let session = openRunningPane(workspace, "Router", in: workstream)
        #expect(workspace.attentionQueue.isEmpty) // setup: nothing raised yet

        let token = SpawnToken.mint()
        #expect(workspace.attention.register(token: token, paneID: session.id) == true) // setup
        workspace.attention.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p1"))
        #expect(session.attention == .needsYou) // setup: the router applied it

        let entry = try #require(workspace.attentionQueue.first)
        #expect(workspace.attentionQueue.count == 1)
        #expect(entry.id == session.id)
        #expect(entry.paneDisplayName == "Router")
        #expect(entry.workstreamName == "M")
        #expect(entry.windowLabel != nil, "a pane in a hosted workstream carries no window label")
        #expect(entry.reason == "Needs your permission")
        #expect(entry.needsYouSince == session.attentionSignal.needsYouSince)
        #expect(entry.isInCollapsedWorkstream == false)
    }

    /// **P5.3 (plan section 7, inverted test 10): `windowLabel`, BOTH
    /// cases.** A pane whose workstream is hosted carries the label of
    /// that window - the routed decision is `"Window N"` where N is the
    /// window row's `ordinal + 1`, so the first-ever window reads
    /// `"Window 1"` and a second claimed window `"Window 2"`; a pane whose
    /// workstream is hosted nowhere carries `nil`. Read at derivation time:
    /// moving the workstream between windows changes the label on the next
    /// read, and unhosting clears it. Production edit that makes it fail:
    /// leave `windowLabel: nil` in the entry construction (the state
    /// before implementation); label by open-window order rather than the
    /// row ordinal; cache the label at raise time.
    @Test func aQueueEntryNamesTheWindowHostingItsWorkstreamOrNilWhenUnhosted() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let first = try #require(workspace.windows.openWindowIDs.first)
        try #require(workspace.windows.windows.first(where: { $0.id == first })?.ordinal == 0, "premise: the fixture's window is the ordinal-0 row")
        let session = openRunningPane(workspace, "Labelled", in: workstream)
        raise(session, promptID: "p1")

        let hosted = try #require(workspace.attentionQueue.first)
        #expect(hosted.windowLabel == "Window 1")

        let second = workspace.windows.claimWindow()
        try #require(workspace.windows.windows.first(where: { $0.id == second })?.ordinal == 1, "premise: the second claim is the ordinal-1 row")
        workspace.windows.host(workstream: workstream, in: second)
        #expect(workspace.attentionQueue.first?.windowLabel == "Window 2", "the label did not follow the workstream to its new window")

        workspace.windows.host(workstream: workstream, in: nil)
        #expect(workspace.attentionQueue.count == 1, "unhosting removed the pane from the queue: an unhosted pane must stay in the global queue")
        #expect(workspace.attentionQueue.first?.windowLabel == nil, "an unhosted workstream's pane still carries a window label")
    }

    // MARK: - Review item 3: the entry carries the pane's ledger

    /// The popover's ledger line reads the ENTRY, so the entry must carry
    /// the session's own `lastDischargeReason`/`lastDischargedAt` - a pane
    /// cleared once by selection and then raised again reports `.selected`
    /// and the selection's own instant; a pane never cleared reports
    /// `nil`/`nil` (the paired absence). Falsifying edits: pass `nil` for
    /// both when building the entry (the stub); pass the raise instant
    /// instead of the clear instant.
    @Test func aQueueEntryCarriesThePanesOwnDischargeLedger() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let clearedOnce = openRunningPane(workspace, "ClearedOnce", in: workstream)
        let neverCleared = openRunningPane(workspace, "NeverCleared", in: workstream)

        raise(clearedOnce, promptID: "p1")
        workspace.selectPane(id: clearedOnce.id)
        #expect(clearedOnce.attention != .needsYou) // setup: the clear really happened
        let clearedAt = try #require(clearedOnce.lastDischargedAt)
        #expect(clearedOnce.lastDischargeReason == .selected) // setup
        raise(clearedOnce, promptID: "p2")
        raise(neverCleared, promptID: "p3")
        #expect(neverCleared.lastDischargeReason == nil) // setup

        let entries = workspace.attentionQueue
        let clearedEntry = try #require(entries.first(where: { $0.id == clearedOnce.id }))
        let neverEntry = try #require(entries.first(where: { $0.id == neverCleared.id }))

        #expect(clearedEntry.lastDischargeReason == .selected)
        #expect(clearedEntry.lastDischargedAt == clearedAt)
        #expect(neverEntry.lastDischargeReason == nil)
        #expect(neverEntry.lastDischargedAt == nil)
    }

    // MARK: - Row A1: rename

    /// **Row A1.** The entry is keyed by `PaneID`, so a rename re-renders
    /// the SAME row with the new title. `renameProject` writes
    /// `session.displayName` (rewritten for slice D, which deleted
    /// `projectDidRename`) and the entry is rebuilt from it on the next
    /// read. Falsifying edits: key the entry on the display name (identity
    /// changes); snapshot the name at raise time (title stays "Old Name").
    @Test func renamingAPaneInTheQueueKeepsItsRowIdentityAndUpdatesItsTitle() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        guard case .success(let project) = workspace.registry.addProject(folderPath: makeTempDirectory(), displayName: "Old Name") else {
            Issue.record("setup: addProject failed")
            return
        }
        let session = workspace.openPane(record: project, workstreamID: workstream, select: false)
        #expect(session.state == .running) // setup
        raise(session, promptID: "p1")

        let before = try #require(workspace.attentionQueue.first)
        #expect(before.id == session.id)
        #expect(before.paneDisplayName == "Old Name")

        let renamed = workspace.renameProject(id: project.id, to: "New Name")
        #expect(renamed == .applied) // setup: the rename was applied
        #expect(session.displayName == "New Name") // setup: the rename really propagated

        let after = try #require(workspace.attentionQueue.first)
        #expect(workspace.attentionQueue.count == 1)
        #expect(after.id == before.id)
        #expect(after.paneDisplayName == "New Name")
        #expect(after.needsYouSince == before.needsYouSince)
    }

    // MARK: - Row A2: closed

    /// **Row A2.** A closed pane disappears at the next read. Positive
    /// first (both in the queue), then `closePane(id:)` on one. Falsifying
    /// edit: derive the queue from a list that is not `panes` (e.g. a set
    /// of ids appended at raise time).
    @Test func closingAPaneRemovesItFromTheQueueOnTheNextRead() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let a = openRunningPane(workspace, "A", in: workstream)
        let b = openRunningPane(workspace, "B", in: workstream)
        raise(a, promptID: "p1")
        raise(b, promptID: "p2")
        #expect(queueIDs(workspace) == [a.id, b.id])

        workspace.closePane(id: a.id)
        #expect(workspace.panes.contains(where: { $0.id == a.id }) == false) // setup: the row really left

        #expect(queueIDs(workspace) == [b.id])
    }

    // MARK: - Row A3: the unavailable count, a controlled comparison

    /// Three panes opened BEFORE geometry (so none has spawned), one of
    /// which gets the hook wiring `PaneWorkspace.wire(_:)` would give it
    /// with a `.ready` listener; then one geometry broadcast spawns all
    /// three. Result: `silent` reads `.awaitingHandshake`, the other two
    /// read `.unavailable("attention listener not ready")` (section 1.8).
    /// Then `silent` is driven to `.silent` by the handshake deadline and
    /// `live` to `.live` by an event. One variable differs per pane.
    private func makeControlledComparison() throws -> (workspace: PaneWorkspace, live: PaneSession, silent: PaneSession, unavailable: PaneSession) {
        let workspace = try makeWorkspace()
        let workstream = try #require(workspace.createWorkstream(name: "M")?.id)
        try #require(workspace.windows.openWindowIDs.isEmpty, "fixture premise: this fixture needs zero windows open - the three panes below must open into an UNHOSTED workstream so they stay .idle until layOut; with a window open, AM-6's hostIfUnhosted would host the workstream in it at openPane and the geometry seed would spawn them immediately")
        let live = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Live", workstreamID: workstream, select: false)
        let silent = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Silent", workstreamID: workstream, select: false)
        let unavailable = workspace.openPane(projectID: nil, folderPath: makeTempDirectory(), displayName: "Unavailable", workstreamID: workstream, select: false)
        #expect(live.state == .idle) // setup: no geometry yet, no spawn yet
        #expect(silent.state == .idle)
        #expect(unavailable.state == .idle)

        // The one pane that spawns WITH `--settings`: the same two closures
        // `PaneWorkspace.wire(_:)` set, answered as a `.ready` listener would.
        silent.onNeedsHookListenerPort = { 55_100 }
        silent.onTokenMinted = { _, _ in true }

        layOut(workspace)
        #expect(live.state == .running) // setup
        #expect(silent.state == .running)
        #expect(unavailable.state == .running)
        #expect(silent.hookChannelState == .awaitingHandshake) // setup: the wiring took
        #expect(live.hookChannelState == .unavailable("attention listener not ready")) // setup: section 1.8
        #expect(unavailable.hookChannelState == .unavailable("attention listener not ready"))

        silent.hookHandshakeDeadlineFired()
        #expect(silent.hookChannelState == .silent) // setup
        live.applyHookEvent(HookEvent(hookEventName: "SessionStart"))
        #expect(live.hookChannelState == .live) // setup

        return (workspace, live, silent, unavailable)
    }

    /// **Row A3a / property S1.8.** `.silent` (the untrusted-folder case)
    /// IS counted. Count is exactly 2 of 3, and flipping the `.silent` pane
    /// to `.live` drops it to 1 - which names `.silent` as one of the two.
    /// Falsifying edit (S1.8's own): change the predicate to
    /// `hookChannelState == .unavailable` - the count reads 1 before the
    /// flip, not 2.
    @Test func aSilentPaneIsCountedAsUnableToReportAttention() throws {
        let (workspace, _, silent, _) = try makeControlledComparison()

        #expect(workspace.attentionUnavailablePaneCount == 2)

        silent.applyHookEvent(HookEvent(hookEventName: "SessionStart"))
        #expect(silent.hookChannelState == .live) // setup: the flip took

        #expect(workspace.attentionUnavailablePaneCount == 1)
    }

    /// **Row A3b.** `.unavailable` (fail-open: listener not ready, config
    /// write threw, token collision) IS counted. Flipping THAT pane to
    /// `.live` drops the count to 1, naming it as the other of the two.
    /// Falsifying edit: change the predicate to `== .silent` alone - the
    /// count reads 1 before the flip, not 2.
    @Test func anUnavailablePaneIsCountedAsUnableToReportAttention() throws {
        let (workspace, _, _, unavailable) = try makeControlledComparison()

        #expect(workspace.attentionUnavailablePaneCount == 2)

        unavailable.applyHookEvent(HookEvent(hookEventName: "SessionStart"))
        #expect(unavailable.hookChannelState == .live) // setup: the flip took

        #expect(workspace.attentionUnavailablePaneCount == 1)
    }

    /// **Row A3c.** A `.live` pane is NOT counted: with one `.live` pane
    /// among three the count is 2, never 3. Falsifying edit: count every
    /// live pane regardless of channel state (reads 3).
    @Test func aLivePaneIsNotCountedAsUnableToReportAttention() throws {
        let (workspace, live, _, _) = try makeControlledComparison()
        #expect(live.hookChannelState == .live) // setup

        #expect(workspace.attentionUnavailablePaneCount == 2)
    }

    // MARK: - Row A29: a dormant pane is not counted

    /// **Row A29.** Restored through `bootstrap()` from a persisted row, so
    /// the pane is genuinely `.dormant` with `hookChannelState == .unknown`
    /// the way production presents it - a pane with no child cannot have a
    /// broken hook channel. Positive control: a fresh `openPane` in the
    /// same workspace reads `.unavailable` (section 1.8) and IS counted, so
    /// the count is exactly 1, not 0 (stub) and not 2 (a predicate such as
    /// `!= .live` that sweeps `.unknown` in). Falsifying edit: change the
    /// predicate to `hookChannelState != .live`.
    @Test func aDormantRestoredPaneIsNotCountedWhileAFreshUnavailablePaneIs() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Restored")
        try store.insertPane(PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: makeTempDirectory(), displayName: "Dormant", claudeSessionId: UUID(), ordinal: 0))
        let workspace = try makeWorkspace(workstreamStore: store)

        workspace.bootstrap()
        let dormant = try #require(workspace.panes.first(where: { $0.displayName == "Dormant" }))
        #expect(dormant.state == .dormant) // setup
        #expect(dormant.hookChannelState == .unknown) // setup
        #expect(workspace.attentionUnavailablePaneCount == 0)

        layOut(workspace)
        #expect(dormant.state == .dormant) // setup: geometry never spawns a dormant pane (D3)
        let fresh = openRunningPane(workspace, "Fresh", in: workstream.id)
        #expect(fresh.hookChannelState == .unavailable("attention listener not ready")) // setup: section 1.8

        #expect(workspace.attentionUnavailablePaneCount == 1)
    }

    // MARK: - Row A6: restore

    /// **Row A6.** The queue is empty at launch: `needsYouSince` is
    /// in-memory only and restored panes are `.dormant`, so `attention`
    /// reads `.idle` regardless. Positive control: resuming the workstream
    /// (through the fake port) and raising puts exactly that pane in the
    /// queue. Falsifying edits: persist and restore a raise; build the
    /// queue from `.dormant` panes.
    @Test func theQueueIsEmptyAfterRestoreUntilAResumedPaneRaises() throws {
        let store = FakeWorkstreamStore()
        let workstream = try store.createWorkstream(name: "Restored")
        try store.insertPane(PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: makeTempDirectory(), displayName: "R1", claudeSessionId: UUID(), ordinal: 0))
        try store.insertPane(PaneRecord(workstreamId: workstream.id, projectId: nil, folderPath: makeTempDirectory(), displayName: "R2", claudeSessionId: UUID(), ordinal: 1))
        let workspace = try makeWorkspace(workstreamStore: store)

        workspace.bootstrap()
        #expect(workspace.panes.count == 2) // setup
        #expect(workspace.panes.allSatisfy { $0.state == .dormant }) // setup
        #expect(workspace.attentionQueue.isEmpty)

        layOut(workspace)
        workspace.resumeWorkstream(id: workstream.id)
        let r2 = try #require(workspace.panes.first(where: { $0.displayName == "R2" }))
        #expect(r2.state == .running) // setup: resume spawned through the fake port
        raise(r2, promptID: "p1")

        #expect(queueIDs(workspace) == [r2.id])
    }

    // MARK: - Row A7: no cap

    /// **Row A7.** Twenty needs-you panes yield twenty entries. The only
    /// bounded quantity is the popover's rendered height, never the row
    /// count. Falsifying edit: `prefix(N)` anywhere in the derivation.
    @Test func twentyPanesNeedingAttentionYieldTwentyEntries() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        var opened: [PaneID] = []
        for index in 1...20 {
            let session = openRunningPane(workspace, "P\(index)", in: workstream)
            raise(session, promptID: "p\(index)")
            opened.append(session.id)
        }
        #expect(workspace.panesNeedingAttention.count == 20) // setup

        #expect(workspace.attentionQueue.count == 20)
        #expect(Set(queueIDs(workspace)) == Set(opened))
    }

    // MARK: - Row A9: identical instants, deterministic tiebreak by rail index

    /// **Row A9.** Three panes raised at the IDENTICAL instant (injected
    /// through `applyHookEvent(_:at:)`, which `Date()` read internally could
    /// never produce). Display names run in REVERSE alphabetical order of
    /// the rail so a tiebreak by name would read `[Alpha, Mid, Zed]`, and a
    /// tiebreak by `PaneID` would be arbitrary; the required order is the
    /// rail's, `[Zed, Mid, Alpha]`, on every one of ten reads.
    ///
    /// Falsifying edits: tiebreak by display name or by `PaneID`. Honest
    /// limit: DROPPING the tiebreak entirely is not caught on the current
    /// stdlib, whose `sort` is a merge-based algorithm that is stable in
    /// practice (though not by contract) - the input to the sort is already
    /// in rail order, so a missing tiebreak happens to produce the right
    /// answer today. This test pins the CONTRACT (rail index, nothing else)
    /// rather than the stdlib's undocumented stability.
    @Test func identicalNeedsYouInstantsBreakTiesByRailIndexOnEveryRead() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let zed = openRunningPane(workspace, "Zed", in: workstream)
        let mid = openRunningPane(workspace, "Mid", in: workstream)
        let alpha = openRunningPane(workspace, "Alpha", in: workstream)
        #expect(workspace.visiblePanes.map(\.id) == [zed.id, mid.id, alpha.id]) // setup: rail order

        let instant = Date(timeIntervalSinceReferenceDate: 800_000_000)
        raise(alpha, promptID: "p1", at: instant)
        raise(zed, promptID: "p2", at: instant)
        raise(mid, promptID: "p3", at: instant)
        // Premise: all three really share one instant.
        #expect(zed.attentionSignal.needsYouSince == instant)
        #expect(mid.attentionSignal.needsYouSince == instant)
        #expect(alpha.attentionSignal.needsYouSince == instant)

        let expected = [zed.id, mid.id, alpha.id]
        for read in 1...10 {
            #expect(queueIDs(workspace) == expected, "read \(read) disagreed with rail order")
        }
    }

    // MARK: - Property S1.7: rail order and queue order are separately observable

    /// **S1.7 direction (a): the rail-ordered list is never sorted by
    /// time.** `c` is raised BEFORE `a` (premise checked on the signals'
    /// own timestamps), so a time sort would read `[c, a]`; the rail-ordered
    /// `panesNeedingAttention` must read `[a, c]` and `visiblePanes` must be
    /// untouched. Green before implementation by design - a
    /// characterisation of existing behaviour that the existing
    /// `railOrderIsInvariantWhenAPaneRaisesNeedsYou` does NOT pin (it reads
    /// `visiblePanes`, which S1.7(a)'s falsifying edit never touches, and
    /// raises only one pane, which no sort can reorder). Falsifying edit:
    /// sort `panesNeedingAttention` by `needsYouSince`. That edit must NOT
    /// redden the test below, and vice versa - that is the property.
    @Test func theRailOrderedNeedsYouListIgnoresRaiseTime() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let a = openRunningPane(workspace, "A", in: workstream)
        let b = openRunningPane(workspace, "B", in: workstream)
        let c = openRunningPane(workspace, "C", in: workstream)
        let earlier = Date(timeIntervalSinceReferenceDate: 800_000_000)
        raise(c, promptID: "p1", at: earlier)
        raise(a, promptID: "p2", at: earlier.addingTimeInterval(10))
        let cSince = try #require(c.attentionSignal.needsYouSince)
        let aSince = try #require(a.attentionSignal.needsYouSince)
        #expect(cSince < aSince) // premise: c really was raised first

        #expect(workspace.panesNeedingAttention.map(\.id) == [a.id, c.id])
        #expect(workspace.visiblePanes.map(\.id) == [a.id, b.id, c.id])
    }

    /// **S1.7 direction (b): the queue is ordered by time, oldest first,
    /// never by the rail.** Same fixture: `c` raised before `a`, so the
    /// queue reads `[c, a]`. Falsifying edit: return rail order from
    /// `attentionQueue` (reads `[a, c]`). Sorting `panesNeedingAttention`
    /// by time (direction (a)'s edit) leaves this green.
    @Test func theQueueIsOrderedByRaiseTimeOldestFirstNeverByTheRail() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let a = openRunningPane(workspace, "A", in: workstream)
        _ = openRunningPane(workspace, "B", in: workstream)
        let c = openRunningPane(workspace, "C", in: workstream)
        let earlier = Date(timeIntervalSinceReferenceDate: 800_000_000)
        raise(c, promptID: "p1", at: earlier)
        raise(a, promptID: "p2", at: earlier.addingTimeInterval(10))
        let cSince = try #require(c.attentionSignal.needsYouSince)
        let aSince = try #require(a.attentionSignal.needsYouSince)
        #expect(cSince < aSince) // premise
        #expect(workspace.visiblePanes.map(\.id).firstIndex(of: a.id) == 0) // premise: a is first on the rail

        #expect(queueIDs(workspace) == [c.id, a.id])
    }

    // MARK: - Row A30: the rail moves under an open popover

    /// **Row A30, primary order.** With DISTINCT instants, moving the
    /// older pane to the end of the rail changes the rail order and the
    /// entry's `workstreamName`, and does NOT change the queue's order.
    /// Falsifying edit: order the queue by rail index first.
    @Test func movingAPaneOnTheRailDoesNotReorderAQueueWithDistinctInstants() throws {
        let (workspace, one) = try makeLaidOutWorkspace()
        let two = try #require(workspace.createWorkstream(name: "Two")?.id)
        let a = openRunningPane(workspace, "A", in: one)
        let b = openRunningPane(workspace, "B", in: one)
        let c = openRunningPane(workspace, "C", in: one)
        let earlier = Date(timeIntervalSinceReferenceDate: 800_000_000)
        raise(a, promptID: "p1", at: earlier)
        raise(c, promptID: "p2", at: earlier.addingTimeInterval(10))
        #expect(queueIDs(workspace) == [a.id, c.id])
        #expect(workspace.attentionQueue.first?.workstreamName == "M")

        workspace.movePane(id: a.id, toWorkstream: two)
        #expect(workspace.visiblePanes.map(\.id) == [b.id, c.id, a.id]) // setup: the rail really moved

        #expect(queueIDs(workspace) == [a.id, c.id])
        #expect(workspace.attentionQueue.first?.workstreamName == "Two")
    }

    /// **Row A30, the tiebreak.** With IDENTICAL instants the tiebreak is
    /// the rail index READ AT DERIVATION TIME, so it moves with the rail:
    /// `[a, b, c]` becomes `[b, c, a]` after `a` moves to the end.
    /// Falsifying edits: tiebreak by a rail index captured at raise time,
    /// by `PaneID`, or by display name (`[a, b, c]` survives the move).
    @Test func movingAPaneOnTheRailMovesTheQueuesTiebreakWithIt() throws {
        let (workspace, one) = try makeLaidOutWorkspace()
        let two = try #require(workspace.createWorkstream(name: "Two")?.id)
        let a = openRunningPane(workspace, "A", in: one)
        let b = openRunningPane(workspace, "B", in: one)
        let c = openRunningPane(workspace, "C", in: one)
        let instant = Date(timeIntervalSinceReferenceDate: 800_000_000)
        raise(a, promptID: "p1", at: instant)
        raise(b, promptID: "p2", at: instant)
        raise(c, promptID: "p3", at: instant)
        #expect(queueIDs(workspace) == [a.id, b.id, c.id])

        workspace.movePane(id: a.id, toWorkstream: two)
        #expect(workspace.visiblePanes.map(\.id) == [b.id, c.id, a.id]) // setup: the rail really moved

        #expect(queueIDs(workspace) == [b.id, c.id, a.id])
    }

    // MARK: - Row A22: workstream deleted

    /// **Row A22.** Deleting a workstream closes its panes through the
    /// ordinary `closePane` path, and the entry disappears with its pane
    /// because it is rebuilt from live sessions on every read. The other
    /// workstream's entry is untouched. Built through the real registry
    /// path, never by mutating `panes`. Falsifying edit: hold entries in a
    /// cache keyed by pane id that `deleteWorkstream` never clears.
    @Test func deletingAWorkstreamRemovesItsPanesFromTheQueueAndLeavesTheOthers() throws {
        let (workspace, one) = try makeLaidOutWorkspace()
        let two = try #require(workspace.createWorkstream(name: "Two")?.id)
        let a = openRunningPane(workspace, "A", in: one)
        let b = openRunningPane(workspace, "B", in: two)
        raise(a, promptID: "p1")
        raise(b, promptID: "p2")
        #expect(queueIDs(workspace) == [a.id, b.id])

        workspace.deleteWorkstream(id: two)
        #expect(workspace.workstreams.workstreams.contains(where: { $0.id == two }) == false) // setup
        #expect(workspace.panes.contains(where: { $0.id == b.id }) == false) // setup

        #expect(queueIDs(workspace) == [a.id])
    }

    // MARK: - Rows A10 and A21: revealPane

    /// **Row A10.** `revealPane(id:)` for a KNOWN pane selects it (the
    /// positive, which the stub's empty body fails); for an id that no
    /// longer resolves it is a guarded no-op, mirroring `selectPane`'s own
    /// guard: selection and collapse state both unchanged. Falsifying
    /// edits: drop the guard (`selectedPaneID` becomes the ghost id, which
    /// no session in `panes` carries); never select (selection stays `a`).
    @Test func revealPaneSelectsAKnownPaneAndIsAGuardedNoOpForAnUnknownOne() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let a = openRunningPane(workspace, "A", in: workstream, select: true)
        let b = openRunningPane(workspace, "B", in: workstream)
        #expect(workspace.selectedPaneID == a.id) // setup

        workspace.revealPane(id: b.id)
        #expect(workspace.selectedPaneID == b.id)

        let ghost = PaneID()
        workspace.revealPane(id: ghost)
        #expect(workspace.selectedPaneID == b.id)
        #expect(workspace.selectedPaneID != ghost, "revealPane selected an id no session carries")
        #expect(isCollapsed(workspace, workstream) == false)
    }

    /// **Row A21.** A pane inside a COLLAPSED workstream is in the queue
    /// (`panesNeedingAttention` reads the unfiltered order, plan section
    /// 1.2) with `isInCollapsedWorkstream == true`; revealing it expands the
    /// workstream FIRST, then selects, so the selection is visible. Plain
    /// `selectPane` would leave it invisible. Falsifying edits: make
    /// `revealPane` an alias of `selectPane` (workstream stays collapsed);
    /// filter collapsed panes out of the queue (entry missing).
    @Test func revealPaneExpandsACollapsedWorkstreamThenSelectsThePane() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let a = openRunningPane(workspace, "A", in: workstream)
        raise(a, promptID: "p1")
        workspace.toggleCollapse(id: workstream)
        #expect(isCollapsed(workspace, workstream) == true) // setup
        #expect(workspace.visiblePanes.isEmpty) // setup: the rail hides it
        #expect(workspace.selectedPaneID == nil) // setup

        let entry = try #require(workspace.attentionQueue.first)
        #expect(entry.id == a.id)
        #expect(entry.isInCollapsedWorkstream == true)

        workspace.revealPane(id: a.id)

        #expect(isCollapsed(workspace, workstream) == false)
        #expect(workspace.selectedPaneID == a.id)
        #expect(workspace.visiblePanes.map(\.id) == [a.id])
        // Revealing selected the pane, which discharged it - so the queue
        // no longer lists it, and the ledger names the clearer.
        #expect(a.attention != .needsYou)
        #expect(a.lastDischargeReason == .selected)
        #expect(workspace.attentionQueue.isEmpty)
    }

    // MARK: - Ledger call sites owned by `PaneWorkspace`

    /// The `.selected` call site (`setSelectedPaneID`). Every selection path
    /// (rail click, Cmd-N, Cmd-]/[, jump-to-next) funnels through it, so
    /// one test covers them. Falsifying edits: pass a different reason
    /// there; never write the ledger.
    @Test func selectingARaisedPaneRecordsSelected() throws {
        let (workspace, workstream) = try makeLaidOutWorkspace()
        let session = openRunningPane(workspace, "A", in: workstream)
        raise(session, promptID: "p1")
        #expect(session.lastDischargeReason == nil) // setup: nothing has cleared it yet

        workspace.selectPane(id: session.id)

        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .selected)
        #expect(session.lastDischargedAt != nil)
    }

    /// The `.appBecameActive` call site (the `didBecomeActive` observer
    /// inside `bootstrap()`). The pane is raised AFTER being selected, so
    /// `.selected` cannot be what clears it; the activation is. Delivery
    /// through `queue: .main` is asynchronous relative to `post`, so this
    /// polls with a bounded `Task.yield()` loop exactly as
    /// `PaneWorkspaceTests.becomingActiveDischargesTheCurrentlySelectedPanesNeedsYou`
    /// does. Falsifying edits: pass `.selected` there; never write the
    /// ledger.
    @Test func returningToTheAppWithARaisedPaneSelectedRecordsAppBecameActive() async throws {
        let workspace = try makeWorkspace()
        workspace.bootstrap()
        // P5.3: the workstream must exist BEFORE `layOut` hosts it in the
        // key window - activation (D2) discharges the key window's
        // presented pane, and an unhosted workstream's pane is presented
        // by no window.
        let workstream = try #require(workspace.createWorkstream(name: "M")?.id)
        layOut(workspace)
        let session = openRunningPane(workspace, "A", in: workstream, select: true)
        #expect(workspace.selectedPaneID == session.id) // setup
        raise(session, promptID: "p1")
        #expect(session.lastDischargeReason == nil) // setup: selection happened BEFORE the raise

        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        for _ in 0..<200 {
            if session.attention != .needsYou { break }
            await Task.yield()
        }

        #expect(session.attention != .needsYou)
        #expect(session.lastDischargeReason == .appBecameActive)
    }
}
