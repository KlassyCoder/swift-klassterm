import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, Amendment 1 section 11: "Move to
/// New Window" from a workstream header (rows MV1-MV3, MV6-MV10, MV12,
/// safety properties SP-M1 to SP-M3, defect M1). Row MV4 (SP-M4, defect M2)
/// is in `PaneContainerViewTests`, beside the container it constrains.
///
/// **The path under test is production's own two halves.** The header calls
/// `requestMoveToNewWindow(_:fromWindow:)`, then `PaneCommands
/// .openConsoleWindow`; the window that opens runs
/// `adoptWindow(presented:)` from `ConsoleWindowRootView.task`. A test
/// cannot open a SwiftUI window, so every test here stands in for the
/// second half by calling `adoptWindow(presented: nil)` directly, exactly
/// as the per-window fixture's doc comment requires wherever the adoption
/// decision itself is under test.
///
/// `import SwiftTerm`: row MV10 feeds an escape sequence through
/// `terminalView.feed(text:)`, a SwiftTerm member (CLAUDE.md's
/// member-import-visibility rule).
@MainActor
@Suite("Move to New Window (Amendment 1 section 11)")
struct MoveToNewWindowTests {
    private typealias F = PerWindowWorkspaceFixture

    // MARK: - MV1 / SP-M1: nothing is signalled

    /// **Row MV1 / SP-M1.** W, with two running panes, moves from A to the
    /// newly adopted window: W is hosted there and no longer in A (which
    /// keeps its other workstream), and neither pane is signalled,
    /// respawned, closed or re-stored.
    ///
    /// Production edit that makes this fail: `pane.restart()` for W's panes
    /// in `requestMoveToNewWindow` or in adoption (mutation M-M1: `signals`
    /// and `startedRequests` grow); a stub that refuses (W stays in A).
    @Test func movingKeepsEveryPaneRunning() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let other = try F.createWorkstream(workspace, "Other")
        let a = F.openWindow(workspace, hosting: [w, other], key: true)
        let one = try F.openRunningPane(workspace, "one", in: w)
        let two = try F.openRunningPane(workspace, "two", in: w)
        let ports = try [F.port(for: one), F.port(for: two)]
        let rowsBefore = workspace.workstreams.panesByWorkstream[w] ?? []
        let mappedIDs1 = rowsBefore.map(\.id)
        try #require(mappedIDs1 == [one.id, two.id], "premise: W stores both panes")
        let nothingSignalledBefore = ports.allSatisfy { port in port.signals.isEmpty }
        try #require(nothingSignalledBefore, "premise: nothing signalled yet")
        let startsBefore = ports.map { $0.startedRequests.count }

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: a), "a move from the hosting window was refused")
        let b = workspace.adoptWindow(presented: nil)
        try #require(b != a, "premise: adoption opened a second window")

        #expect(workspace.windows.window(hosting: w) == b, "W is not hosted by the new window")
        #expect(workspace.windows.hostedWorkstreams(in: a) == [other], "the source window did not keep exactly its other workstream")
        for session in [one, two] {
            #expect(session.state == .running, "a moved pane left .running")
            let stillInWorkspace = workspace.panes.contains { pane in pane === session }
            #expect(stillInWorkspace, "a moved pane left the workspace")
        }
        let nothingSignalledAfter = ports.allSatisfy { port in port.signals.isEmpty }
        let startsAfter = ports.map { port in port.startedRequests.count }
        #expect(nothingSignalledAfter, "a move signalled a pane")
        #expect(startsAfter == startsBefore, "a move respawned a pane")
        #expect((workspace.workstreams.panesByWorkstream[w] ?? []) == rowsBefore, "a move changed W's stored pane rows")
    }

    // MARK: - MV2: the emptied source stays open

    /// **Row MV2.** Moving a window's only workstream leaves that window
    /// open, hosting nothing, with an empty rail and nothing presented; the
    /// new window's rail shows W.
    ///
    /// Production edit that makes this fail: close the source window when
    /// its last workstream leaves (A drops out of `openWindowIDs`); a stub
    /// that refuses (A still hosts W).
    @Test func movingTheLastWorkstreamLeavesTheSourceOpenAndEmpty() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.openWindow(workspace, hosting: [w], key: true)
        let mappedIDs2 = workspace.railModel(inWindow: a).sections.map(\.id)
        try #require(mappedIDs2 == [w], "premise: A's rail shows W")

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: a), "a move of the only workstream was refused")
        let b = workspace.adoptWindow(presented: nil)

        #expect(workspace.windows.openWindowIDs.contains(a), "the emptied source window was closed")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty, "the source still hosts something")
        #expect(workspace.railModel(inWindow: a).sections.isEmpty, "the source's rail is not empty")
        #expect(workspace.presentedWorkstream(inWindow: a) == nil, "the emptied source still presents a workstream")
        let mappedIDs3 = workspace.railModel(inWindow: b).sections.map(\.id)
        #expect(mappedIDs3 == [w], "the new window's rail does not show W")
    }

    // MARK: - MV3: the new window presents the remembered pane

    /// **Row MV3.** The request carries W's remembered pane; adoption
    /// selects it, so the new window presents it and remembers W as its
    /// workstream, and the source falls to its next workstream's
    /// remembered pane. The remembered pane is W's SECOND pane, so a
    /// "first pane" fallback cannot pass.
    ///
    /// Production edit that makes this fail: record the request with
    /// `paneID: nil` (the request comparison fails, and adoption selects
    /// nothing, so the new window's `selectedWorkstreamId` stays `nil`);
    /// select W's first pane (the new window presents `first`).
    @Test func theNewWindowPresentsTheWorkstreamsRememberedPane() throws {
        let workspace = try F.makeWorkspace()
        let v = try F.createWorkstream(workspace, "V")
        let w = try F.createWorkstream(workspace, "W")
        let a = F.openWindow(workspace, hosting: [v, w], key: true)
        let q = try F.openRunningPane(workspace, "q", in: v)
        let first = try F.openRunningPane(workspace, "first", in: w)
        let remembered = try F.openRunningPane(workspace, "remembered", in: w)
        workspace.selectPane(id: q.id)
        workspace.selectPane(id: remembered.id)
        let mappedIDs4 = (workspace.workstreams.panesByWorkstream[w] ?? []).map(\.id)
        try #require(mappedIDs4 == [first.id, remembered.id], "premise: the remembered pane is W's second")
        try #require(workspace.presentedPane(inWindow: a)?.id == remembered.id, "premise: A presents W's remembered pane")

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: a), "the move was refused")
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: remembered.id), "the request does not carry W and its remembered pane")

        let b = workspace.adoptWindow(presented: nil)

        #expect(workspace.presentedPane(inWindow: b)?.id == remembered.id, "the new window does not present W's remembered pane")
        let newWindowRecord = workspace.windows.windows.first { record in record.id == b }
        #expect(newWindowRecord?.selectedWorkstreamId == w, "the new window does not remember W as its workstream")
        #expect(workspace.windows.selectedPane(inWorkstream: w) == remembered.id, "W's remembered pane changed")
        #expect(workspace.presentedWorkstream(inWindow: a) == v, "the source did not fall to its next workstream")
        #expect(workspace.presentedPane(inWindow: a)?.id == q.id, "the source does not present its next workstream's remembered pane")
    }

    /// **Row MV3's "if live".** A remembered pane id that names no live
    /// pane is not carried: the request names W with `paneID: nil`.
    ///
    /// Production edit that makes this fail: copy
    /// `windows.selectedPane(inWorkstream:)` into the request unchecked.
    @Test func aRememberedPaneThatIsNotLiveIsNotCarried() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.openWindow(workspace, hosting: [w], key: true)
        let notLive = PaneID()
        workspace.windows.setSelectedPane(inWorkstream: w, to: notLive)
        try #require(workspace.windows.selectedPane(inWorkstream: w) == notLive, "premise: W remembers a pane id")
        let notLiveIsLive = workspace.panes.contains { pane in pane.id == notLive }
        try #require(notLiveIsLive == false, "premise: that pane id is not live")

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: a), "the move was refused")
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: nil), "a pane that is not live was carried in the request")
    }

    // MARK: - MV6: read-only

    /// **Row MV6.** Under a read-only window registry the move applies in
    /// memory (the new window hosts W for this session) and writes nothing
    /// to the store (row C16's rule). The registry is made read-only the
    /// way production gets there, a failed window load.
    ///
    /// Production edit that makes this fail: refuse the move when the
    /// registry is read-only (W stays in A); a stub that refuses.
    @Test func aReadOnlyMoveAppliesInMemory() throws {
        let store = FakeWindowStore()
        store.loadAllError = StubStoreError("window table unreadable")
        let workspace = try F.makeWorkspace(windowStore: store)
        let w = try F.createWorkstream(workspace, "W")
        let a = F.adoptWindow(workspace, key: true)
        try #require(workspace.windows.isReadOnly, "premise: the failed load left the window registry read-only")
        try #require(workspace.windows.window(hosting: w) == a, "premise: A hosts W in memory")
        let hostWritesBefore = store.hostCallCount

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: a), "a read-only move was refused")
        let b = workspace.adoptWindow(presented: nil)

        #expect(workspace.windows.window(hosting: w) == b, "the read-only move did not apply in memory")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty, "the source still hosts W in memory")
        #expect(store.hostCallCount == hostWritesBefore, "a read-only move wrote to the window store")
    }

    // MARK: - MV7 / MV8: the single-valued seam

    /// **Row MV7.** Until a window adopts, nothing moves: W stays in A and
    /// the request waits. The next adoption, whatever opened it, consumes
    /// it (the accepted, stated behaviour of a single-valued seam).
    ///
    /// Production edit that makes this fail: host W somewhere at request
    /// time rather than at adoption (W leaves A before any window adopts).
    @Test func anUnconsumedRequestMovesNothing() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.openWindow(workspace, hosting: [w], key: true)

        try #require(workspace.requestMoveToNewWindow(w, fromWindow: a), "premise: the move was accepted")

        #expect(workspace.windows.window(hosting: w) == a, "W moved before any window adopted")
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: nil), "the request is not waiting")

        let later = workspace.adoptWindow(presented: nil)
        #expect(workspace.windows.window(hosting: w) == later, "the next adoption did not consume the waiting request")
        #expect(workspace.pendingWindowOpen == nil, "the request was not consumed")
    }

    /// **Row MV8.** Two moves before either window adopts: the last wins,
    /// the first workstream stays in the source, and nothing lingers.
    ///
    /// Production edit that makes this fail: queue requests (or keep the
    /// first), so the adopting window takes W1.
    @Test func twoRapidMovesLastWins() throws {
        let workspace = try F.makeWorkspace()
        let w1 = try F.createWorkstream(workspace, "W1")
        let w2 = try F.createWorkstream(workspace, "W2")
        let a = F.openWindow(workspace, hosting: [w1, w2], key: true)

        try #require(workspace.requestMoveToNewWindow(w1, fromWindow: a), "premise: the first move was accepted")
        try #require(workspace.requestMoveToNewWindow(w2, fromWindow: a), "premise: the second move was accepted")
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w2, paneID: nil), "the last request did not win")

        let b = workspace.adoptWindow(presented: nil)

        #expect(workspace.windows.hostedWorkstreams(in: b) == [w2], "the adopting window did not take the last-requested workstream")
        #expect(workspace.windows.window(hosting: w1) == a, "the first-requested workstream left the source")
        #expect(workspace.pendingWindowOpen == nil, "a request lingered")
    }

    // MARK: - MV9 / SP-M3 / defect M1: a claimed row with persisted hosting

    /// A relaunched workspace: rows A (ordinal 0) and R (ordinal 1) are on
    /// disk, A hosting W and R hosting X; A is re-adopted and laid out, R
    /// is not open. The next `adoptWindow(presented: nil)` claims R, the
    /// lowest-ordinal row not open, which is defect M1's shape.
    /// `rRemembersX` (Amendment 3, row R3-2): R's persisted
    /// `selectedWorkstreamId` names X, as it would for a window that was
    /// showing X at quit. R is seeded after the workstreams exist, so the
    /// id is real; its ordinal still places it after A.
    private func relaunchedWithAPersistedRow(rRemembersX: Bool = false) throws -> (workspace: PaneWorkspace, a: WindowID, r: WindowID, w: WorkstreamID, x: WorkstreamID) {
        let store = FakeWindowStore()
        let rowA = store.seedWindow(ordinal: 0)
        let workspace = try F.makeWorkspace(windowStore: store)
        let w = try F.createWorkstream(workspace, "W")
        let x = try F.createWorkstream(workspace, "X")
        let rowR = store.seedWindow(ordinal: 1, selectedWorkstreamId: rRemembersX ? x : nil)
        store.seedHosting(workstream: w, in: rowA.id)
        store.seedHosting(workstream: x, in: rowR.id)
        workspace.windows.load()
        let a = workspace.adoptWindow(presented: rowA.id)
        workspace.contentSizeDidChange(windowID: a, size: CGSize(width: 800, height: 600))
        workspace.windows.noteWindowBecameKey(a)
        try #require(a == rowA.id, "premise: A re-adopted its own row")
        try #require(workspace.windows.hostedWorkstreams(in: a) == [w], "premise: A hosts W")
        try #require(workspace.windows.window(hosting: x) == rowR.id, "premise: R's persisted hosting of X loaded")
        try #require(!workspace.windows.openWindowIDs.contains(rowR.id), "premise: R is not open")
        return (workspace, a, rowR.id, w, x)
    }

    /// **Row MV9 / SP-M3.** The new window claims a row that already hosts X
    /// (persisted): W is still hosted in it, alongside X, the request is
    /// consumed, and the remembered pane is presented there.
    ///
    /// Production edit that makes this fail: restore the early return
    /// ahead of `consumePendingWindowOpen()` in `adoptWindow(presented:)`
    /// (mutation M-M3): W stays in A and the request lingers.
    @Test func aRowWithPersistedHostingStillReceivesTheMovedWorkstream() throws {
        let (workspace, a, r, w, x) = try relaunchedWithAPersistedRow()
        let pane = try F.openRunningPane(workspace, "p", in: w)
        workspace.selectPane(id: pane.id)
        try #require(workspace.windows.selectedPane(inWorkstream: w) == pane.id, "premise: W remembers its pane")

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: a), "the move was refused")
        let adopted = workspace.adoptWindow(presented: nil)
        try #require(adopted == r, "premise: the new window claimed the persisted row R")

        #expect(Set(workspace.windows.hostedWorkstreams(in: r)) == [w, x], "R does not host W alongside its persisted X")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty, "W stayed in the source")
        #expect(workspace.pendingWindowOpen == nil, "the request lingered for the next adoption")
        #expect(workspace.presentedPane(inWindow: r)?.id == pane.id, "R does not present W's remembered pane")
    }

    /// **Defect M1 through the existing path.** "Open Workstream in New
    /// Window" (`openWorkstreamInNewWindow`, which needs no slice B stub)
    /// carries the same defect: its request is not consumed when the
    /// claimed row already hosts something. Red at the stub commit on its
    /// own, so SP-M3 is not proven only through a stubbed function.
    ///
    /// Production edit that makes this fail: mutation M-M3, as above.
    @Test func anOpenInNewWindowRequestReachesARowThatAlreadyHosts() throws {
        let (workspace, a, r, w, x) = try relaunchedWithAPersistedRow()

        workspace.openWorkstreamInNewWindow(w)
        let adopted = workspace.adoptWindow(presented: nil)
        try #require(adopted == r, "premise: the new window claimed the persisted row R")

        #expect(Set(workspace.windows.hostedWorkstreams(in: r)) == [w, x], "R does not host the requested workstream alongside its persisted one")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty, "the requested workstream stayed in the source")
        #expect(workspace.pendingWindowOpen == nil, "the request lingered for the next adoption")
    }

    // MARK: - MV10: display profiles

    /// A window A hosting W, and a closed slot S whose display profile is
    /// set, so the next adoption re-claims S with its override (Pane
    /// Actions row P6). One running pane in W, at A's font, in
    /// application-cursor mode (which SwiftTerm's `softReset()` clears).
    private func fontFixture(sourceSize: Double, destinationSize: Double) throws -> (workspace: PaneWorkspace, a: WindowID, s: WindowID, w: WorkstreamID, pane: PaneSession) {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.openWindow(workspace, hosting: [w], key: true)
        let s = workspace.windows.claimWindow()
        guard case .success(let source) = workspace.displayProfiles.create(name: "Source", fontName: "Menlo-Regular", fontSize: sourceSize),
              case .success(let destination) = workspace.displayProfiles.create(name: "Destination", fontName: "Menlo-Regular", fontSize: destinationSize) else {
            Issue.record("fixture: a display profile was refused")
            throw StubStoreError("fixture: a display profile was refused")
        }
        workspace.setDisplayProfile(inWindow: a, to: source.id)
        workspace.setDisplayProfile(inWindow: s, to: destination.id)
        workspace.windows.closeWindow(s)
        let pane = try F.openRunningPane(workspace, "p", in: w)
        try #require(pane.appliedFontForTesting.size == CGFloat(sourceSize), "premise: the pane opened at A's font")
        pane.terminalView.feed(text: "\u{1b}[?1h")
        try #require(pane.applicationCursorForTesting, "premise: application-cursor mode is on")
        return (workspace, a, s, w, pane)
    }

    /// **Row MV10.** A move re-applies fonts through `onHostingChanged`:
    /// into a window whose profile differs, the pane takes the new
    /// window's font; into one whose profile has the same font, nothing is
    /// set, so the terminal is never soft-reset (application-cursor mode
    /// survives). "At most once" is the existing equality guard's job,
    /// pinned by `DisplayProfileTests.reapplyingAnUnchangedProfileNeverSoftResetsTheTerminal`.
    ///
    /// Production edit that makes this fail: host W in the new window
    /// without going through `windows.host` (no `onHostingChanged`, so the
    /// font stays 13); a stub that refuses (W never moves).
    @Test func movingReappliesFontsOnceAndOnlyWhenTheyDiffer() throws {
        let differ = try fontFixture(sourceSize: 13, destinationSize: 19)
        #expect(differ.workspace.requestMoveToNewWindow(differ.w, fromWindow: differ.a), "the move was refused")
        let adoptedDiffer = differ.workspace.adoptWindow(presented: nil)
        try #require(adoptedDiffer == differ.s, "premise: the new window re-claimed slot S")
        #expect(differ.workspace.windows.window(hosting: differ.w) == differ.s, "W did not move into S")
        #expect(differ.pane.appliedFontForTesting.size == 19, "the moved pane did not take the new window's font")

        let same = try fontFixture(sourceSize: 13, destinationSize: 13)
        #expect(same.workspace.requestMoveToNewWindow(same.w, fromWindow: same.a), "the move was refused")
        let adoptedSame = same.workspace.adoptWindow(presented: nil)
        try #require(adoptedSame == same.s, "premise: the new window re-claimed slot S")
        #expect(same.workspace.windows.window(hosting: same.w) == same.s, "W did not move into S")
        #expect(same.pane.appliedFontForTesting.size == 13, "the moved pane's font changed between equal profiles")
        #expect(same.pane.applicationCursorForTesting, "a move between equal fonts soft-reset the terminal")
    }

    // MARK: - MV12 / SP-M2: the stale header menu

    /// **Row MV12 / SP-M2, fixture 6.5.** A's header menu was built while A
    /// hosted W; W then moved to B; the click in A asks to move W from A.
    /// Refused: `false`, nothing recorded, W stays in B, no window is
    /// opened (the header opens one only on `true`). The permit, in the
    /// same body: the same request from B, which does host W, is accepted.
    ///
    /// Production edit that makes this fail: delete the hosted-here guard
    /// in `requestMoveToNewWindow` (mutation M-M2): the refusal returns
    /// `true` and records a request.
    @Test func aMoveFromAWindowThatNoLongerHostsItDoesNothing() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.adoptWindow(workspace)
        let b = F.adoptWindow(workspace)
        try #require(workspace.windows.window(hosting: w) == a, "premise: A adopted W")
        workspace.windows.host(workstream: w, in: b)
        try #require(workspace.windows.window(hosting: w) == b, "premise: W moved to B after A's menu was built")
        let openBefore = workspace.windows.openWindowIDs

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: a) == false, "a move from a window that no longer hosts W was accepted")
        #expect(workspace.pendingWindowOpen == nil, "the refused move recorded a request")
        #expect(workspace.windows.window(hosting: w) == b, "the refused move changed W's hosting")
        #expect(workspace.windows.openWindowIDs == openBefore, "the refused move changed the open windows")

        #expect(workspace.requestMoveToNewWindow(w, fromWindow: b), "the permit: a move from the hosting window was refused")
        #expect(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: nil), "the permit did not record its request")
    }

    // MARK: - Amendment 3, finding 2 (R3-2): a reused row presents the request

    /// **Row R3-2.** "Open Workstream in New Window" (a request with no
    /// pane) lands in a relaunch's reused row R, whose persisted
    /// `selectedWorkstreamId` names X. The new window presents W, the
    /// workstream the user asked for, not the row's old X; R hosts both.
    /// The premise shows R presenting X before, so the fixture
    /// distinguishes.
    ///
    /// Production edit that makes this fail: drop the
    /// `windows.setSelectedWorkstream(windowID:to:)` call from
    /// `adoptWindow`'s request arm (mutation M-R3-2: R still presents X).
    @Test func anOpenInNewWindowRequestPresentsTheRequestedWorkstreamInAReusedRow() throws {
        let (workspace, a, r, w, x) = try relaunchedWithAPersistedRow(rRemembersX: true)
        try #require(workspace.presentedWorkstream(inWindow: r) == x, "premise: R presents its persisted X before the request")

        workspace.openWorkstreamInNewWindow(w)
        let adopted = workspace.adoptWindow(presented: nil)
        try #require(adopted == r, "premise: the new window claimed the persisted row R")

        #expect(workspace.presentedWorkstream(inWindow: r) == w, "the reused row presents its old workstream instead of the requested one")
        #expect(Set(workspace.windows.hostedWorkstreams(in: r)) == [w, x], "R does not host the requested workstream alongside its persisted one")
        #expect(workspace.windows.hostedWorkstreams(in: a).isEmpty, "the requested workstream stayed in the source")
    }

    // MARK: - Amendment 3, finding 7 (MV13): a requested pane that closed first

    /// **Row MV13 (Amendment 3, finding 7).** A move request carries a live
    /// P; P then closes before any window adopts; adoption does not select
    /// P, and the new window presents W's fallback, Q (the neighbour
    /// `closePane` leaves in W's memory).
    ///
    /// **Declared green before implementation (a characterisation row).**
    /// Current code already skips P. The mutation Amendment 3 names for it
    /// (M-R3-7, drop `adoptWindow`'s `panes.contains` guard) cannot turn it
    /// red either: `selectPane(id:)` repeats the same guard.
    ///
    /// Production edit that makes this fail: select the request's pane
    /// through a path that does not check `panes` (for example,
    /// `setSelectedPaneID` directly, or `windows.setSelectedPane` from the
    /// request unchecked).
    @Test func aRequestedPaneThatClosedBeforeAdoptionIsNotSelected() throws {
        let workspace = try F.makeWorkspace()
        let w = try F.createWorkstream(workspace, "W")
        let a = F.openWindow(workspace, hosting: [w], key: true)
        let p = try F.openRunningPane(workspace, "p", in: w)
        let q = try F.openRunningPane(workspace, "q", in: w)
        workspace.selectPane(id: p.id)
        try #require(workspace.windows.selectedPane(inWorkstream: w) == p.id, "premise: W remembers P")
        try #require(workspace.requestMoveToNewWindow(w, fromWindow: a), "premise: the move was accepted")
        try #require(workspace.pendingWindowOpen == PaneWorkspace.WindowOpenRequest(workstreamID: w, paneID: p.id), "premise: the request carries P")

        workspace.closePane(id: p.id)
        let pIsLive = workspace.panes.contains { pane in pane.id == p.id }
        try #require(pIsLive == false, "premise: P left the live pane list")

        let b = workspace.adoptWindow(presented: nil)

        #expect(workspace.windows.window(hosting: w) == b, "the request did not move W")
        #expect(workspace.selectedPaneID != p.id, "a closed pane was selected")
        #expect(workspace.windows.selectedPane(inWorkstream: w) == q.id, "W's memory does not name its remaining pane")
        #expect(workspace.presentedPane(inWindow: b)?.id == q.id, "the new window does not present W's fallback")
    }

    // MARK: - Amendment 3, finding 6: the header opens a window only on an accepted move

    /// `true` when `source` contains exactly one `PaneCommands.openConsoleWindow(`
    /// call and it sits inside the body of an `if onMoveToNewWindow() { }`
    /// block (never after its closing brace, never in an `else`).
    nonisolated static func openIsGuardedByAcceptedMove(in source: String) -> Bool {
        let call = "PaneCommands.openConsoleWindow("
        guard NewWorktreeTargetTests.occurrences(of: call, in: source) == 1 else { return false }
        guard let condition = source.range(of: "if onMoveToNewWindow()") else { return false }
        let afterCondition = String(source[condition.upperBound...])
        let trimmed = afterCondition.drop { character in character == " " || character == "\n" || character == "\t" }
        guard trimmed.first == "{" else { return false }
        guard let body = NewWorktreeTargetTests.closureBody(after: "if onMoveToNewWindow()", in: source) else { return false }
        return body.contains(call)
    }

    /// **Finding 6's trailing-junk row: the matcher itself.** The guarded
    /// shape passes; a call after the block's closing brace, a call in an
    /// `else`, an unconditional call, and a second call beside the guarded
    /// one are each flagged.
    ///
    /// Production edit that makes this fail: none; this pins the matcher
    /// the next test relies on. It is green before implementation by
    /// construction.
    @Test func theGuardedOpenMatcherRejectsItsNeighbours() {
        let guarded = "Button(action.title) {\n    if onMoveToNewWindow() {\n        PaneCommands.openConsoleWindow(openWindow)\n    }\n}"
        let afterBlock = "Button(action.title) {\n    if onMoveToNewWindow() {\n    }\n    PaneCommands.openConsoleWindow(openWindow)\n}"
        let inElse = "Button(action.title) {\n    if onMoveToNewWindow() {\n    } else {\n        PaneCommands.openConsoleWindow(openWindow)\n    }\n}"
        let unconditional = "Button(action.title) {\n    _ = onMoveToNewWindow()\n    PaneCommands.openConsoleWindow(openWindow)\n}"
        let twice = "Button(action.title) {\n    if onMoveToNewWindow() {\n        PaneCommands.openConsoleWindow(openWindow)\n    }\n    PaneCommands.openConsoleWindow(openWindow)\n}"

        #expect(Self.openIsGuardedByAcceptedMove(in: guarded), "the permit: the guarded shape was flagged")
        #expect(Self.openIsGuardedByAcceptedMove(in: afterBlock) == false, "a call after the if block was accepted")
        #expect(Self.openIsGuardedByAcceptedMove(in: inElse) == false, "a call in an else was accepted")
        #expect(Self.openIsGuardedByAcceptedMove(in: unconditional) == false, "an unconditional call was accepted")
        #expect(Self.openIsGuardedByAcceptedMove(in: twice) == false, "a second, unguarded call was accepted")
    }

    /// **Amendment 3, finding 6.** In `UI/WorkstreamHeaderRowView.swift` the
    /// only `PaneCommands.openConsoleWindow(` call sits inside an
    /// `if onMoveToNewWindow() { }` block, so a refused move (the stale
    /// menu, row MV12) opens no window.
    ///
    /// **Declared green before implementation:** the header already has
    /// this shape at `e5b410a`. Only mutation M-R3-6 proves it.
    ///
    /// Production edit that makes this fail: make the open unconditional
    /// (mutation M-R3-6).
    @Test func theHeaderOpensAWindowOnlyWhenTheRequestWasAccepted() throws {
        let header = try NewWorktreeTargetTests.strippedSource("UI/WorkstreamHeaderRowView.swift")
        try #require(header.contains("struct WorkstreamHeaderRowView"), "scan premise: this is the header's source")
        #expect(Self.openIsGuardedByAcceptedMove(in: header), "the header opens a window without an accepted move")
    }
}
