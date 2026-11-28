import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Background Agent Attention (plan 2026-09-25), the wired half: the rows
/// whose subject is `PaneSession.attention(at:)`, `dischargeAttention`,
/// the respawn reset, `AttentionCenter.route` from probe-shaped JSON, the
/// workspace's needs-you surfaces, the rail model, and the registered hook
/// events. Sessions run against `FakeChildProcessPort`; nothing sleeps.
///
/// **Clock.** Tests that call `applyHookEvent(_:at:)` read back with
/// `attention(at:)` on the same explicit clock. Tests that go through
/// `AttentionCenter.route` (which applies with `Date()`) read `attention`
/// on the wall clock; every such sequence completes in well under the
/// 10 s grace and the 60 s refresh granularity, so neither bound is in
/// play there.
@MainActor
@Suite("Background agent attention (session, router, rail)")
struct BackgroundAgentAttentionSessionTests {
    typealias Fx = BackgroundAgentFixture
    typealias F = PerWindowWorkspaceFixture

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.background-agent-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// A `.running` session. `generations` start outcomes are scripted so a
    /// test can respawn.
    private func makeRunningSession(cli: CLIKind = .claude, generations: Int = 1) throws -> (session: PaneSession, port: FakeChildProcessPort) {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = (1...generations).map { ChildStartOutcome.started(generation: $0, pid: pid_t($0), childFileDescriptor: Int32(4 + $0)) }
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, cli: cli, locator: try Self.succeedingLocator())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        try #require(session.state == .running, "fixture premise: the session did not reach .running")
        return (session, fake)
    }

    /// A bare center resolving only `session`, with a registered token.
    private func makeCenter(for session: PaneSession, notifier: FakeAttentionNotifier) throws -> (center: AttentionCenter, token: SpawnToken) {
        let center = AttentionCenter(listener: HookListener(), notifier: notifier)
        center.resolvePane = { id in id == session.id ? session : nil }
        let token = SpawnToken.mint()
        try #require(center.register(token: token, paneID: session.id), "fixture premise: the token registered")
        return (center, token)
    }

    /// A Claude pane reaching Done on the explicit clock: a turn, then its
    /// `[]` Stop.
    private func finishATurn(_ session: PaneSession, at start: Date) {
        session.applyHookEvent(Fx.ups("p1"), at: start)
        session.applyHookEvent(Fx.stop("p1", []), at: start.addingTimeInterval(1))
    }

    // MARK: - D5, D6, D9: Done and the visit clearers

    /// **Row D5, SP6.** Every discharge reason clears Done: the pane reads
    /// `.done` after its `Stop`, and `.idle` after one discharge.
    ///
    /// Production edit that makes this fail: omit the
    /// `acknowledgingDone()` step from `dischargeAttention(reason:)`; or
    /// never return `.done` from `attention(at:)`.
    @Test(arguments: [DischargeReason.selected, .appBecameActive, .keystroke, .windowBecameKey])
    func everyDischargeReasonClearsDone(reason: DischargeReason) throws {
        let (session, _) = try makeRunningSession()
        let start = Date()
        finishATurn(session, at: start)
        let later = start.addingTimeInterval(2)
        #expect(session.attention(at: later) == .done, "premise: the Stop made the pane Done")

        session.dischargeAttention(reason: reason)

        #expect(session.attention(at: later) == .idle, "\(String(describing: reason)) did not clear Done")
        #expect(session.attentionSignal.doneSince == nil)
    }

    /// **Row D6, SP6.** Clearing Done alone never writes the P5.1 ledger
    /// (it records needs-you clears only). Paired positive: a needs-you
    /// clear on the same pane afterwards does write it.
    ///
    /// Production edit that makes this fail: fold `acknowledgingDone()`
    /// into `discharged()` (the ledger branch then sees a change and
    /// records `.selected`, SP6's named falsifier).
    @Test func clearingDoneAloneNeverWritesTheLedger() throws {
        let (session, _) = try makeRunningSession()
        let start = Date()
        finishATurn(session, at: start)
        let later = start.addingTimeInterval(2)
        #expect(session.attention(at: later) == .done, "premise: the pane is Done")

        session.dischargeAttention(reason: .selected)
        #expect(session.attention(at: later) == .idle)
        #expect(session.lastDischargeReason == nil, "a Done-only clear wrote the needs-you ledger")
        #expect(session.lastDischargedAt == nil)

        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p2"), at: later)
        session.dischargeAttention(reason: .keystroke)
        #expect(session.lastDischargeReason == .keystroke, "positive: a needs-you clear writes the ledger")
    }

    /// **Row D9.** Needs-you raised in a turn, then its `Stop`: both are
    /// set, needs-you outranks Done, and one visit clears both.
    ///
    /// Production edit that makes this fail: check `doneSince` before
    /// `needsYouSince` in `attention(at:)`; or clear only needs-you on a
    /// visit.
    @Test func needsYouOutranksDoneAndOneVisitClearsBoth() throws {
        let (session, _) = try makeRunningSession()
        let start = Date()
        session.applyHookEvent(Fx.ups("p1"), at: start)
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p1", toolName: "Bash"), at: start.addingTimeInterval(1))
        session.applyHookEvent(Fx.stop("p1", []), at: start.addingTimeInterval(2))
        let later = start.addingTimeInterval(3)
        #expect(session.attentionSignal.doneSince != nil, "premise: the Stop set Done under the raise")
        #expect(session.attention(at: later) == .needsYou, "Done outranked needs-you")

        session.dischargeAttention(reason: .selected)
        #expect(session.attention(at: later) == .idle, "one visit did not clear both")
        #expect(session.attentionSignal.doneSince == nil)
    }

    // MARK: - D10, D11: Done raises nothing, and stays on the selected pane

    /// **Row D10, SP1.** Done while the app is inactive posts no
    /// notification and appears in no needs-you surface:
    /// `panesNeedingAttention`, `attentionQueue`, the section's
    /// `needsYouCount`. Paired positive: a real raise on the same pane,
    /// same state, posts one notification and appears in all three.
    ///
    /// Production edit that makes this fail: widen any of those surfaces,
    /// or `AttentionCenter.route`'s notification gate, from `== .needsYou`
    /// to `!= .idle` (SP1's named falsifier); or return `.needsYou` when
    /// `doneSince != nil`.
    @Test func doneNeverRaisesAnything() throws {
        let notifier = FakeAttentionNotifier()
        let workspace = try F.makeWorkspace(attentionNotifier: notifier)
        let a = try F.createWorkstream(workspace, "A")
        let window = F.openWindow(workspace, hosting: [a], key: true)
        let pane = try F.openRunningPane(workspace, "finisher", in: a)
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: pane.id), "fixture premise: the token registered")
        workspace.attention.isAppActive = false

        workspace.attention.route(token: token, event: Fx.ups("p1"))
        workspace.attention.route(token: token, event: Fx.stop("p1", []))

        #expect(pane.attention == .done, "premise: the routed Stop made the pane Done")
        #expect(notifier.posts.isEmpty, "Done posted a notification")
        #expect(workspace.panesNeedingAttention.isEmpty)
        #expect(workspace.attentionQueue.isEmpty)
        let section = try #require(workspace.railModel(inWindow: window).sections.first, "premise: the window's section")
        #expect(section.needsYouCount == 0)

        workspace.attention.route(token: token, event: HookEvent(hookEventName: "PermissionRequest", promptID: "p2", toolName: "Bash"))
        #expect(notifier.posts.count == 1, "positive: a real raise posts")
        #expect(workspace.panesNeedingAttention.map(\.id) == [pane.id])
        #expect(workspace.attentionQueue.count == 1)
        let raisedSection = try #require(workspace.railModel(inWindow: window).sections.first, "premise: the window's section")
        #expect(raisedSection.needsYouCount == 1)
    }

    /// **Row D11 (Q4).** Done shows on the SELECTED pane in the ACTIVE app
    /// (being selected is not a visit) and clears on the next keystroke.
    ///
    /// Production edit that makes this fail: discharge in
    /// `AttentionCenter.route` for a selected pane; or leave Done set
    /// across `sendFromKeyboard`.
    @Test func doneOnTheSelectedPaneStaysUntilAKeystroke() throws {
        let workspace = try F.makeWorkspace(attentionNotifier: FakeAttentionNotifier())
        let a = try F.createWorkstream(workspace, "A")
        let window = F.openWindow(workspace, hosting: [a], key: true)
        let pane = try F.openRunningPane(workspace, "focused", in: a, select: true)
        try #require(workspace.presentedPane(inWindow: window)?.id == pane.id, "fixture premise: the pane is the presented one")
        let token = SpawnToken.mint()
        try #require(workspace.attention.register(token: token, paneID: pane.id), "fixture premise: the token registered")
        workspace.attention.isAppActive = true

        workspace.attention.route(token: token, event: Fx.ups("p1"))
        workspace.attention.route(token: token, event: Fx.stop("p1", []))
        #expect(pane.attention == .done, "Done did not show on the selected pane")

        pane.sendFromKeyboard([0x61][...])
        #expect(pane.attention == .idle, "a keystroke did not clear Done")
    }

    // MARK: - A16, A17/D16: exit and respawn

    /// **Row A16.** A child that exits with an agent tracked reads
    /// `.exited` from state alone; the signal still holds the agent.
    ///
    /// Production edit that makes this fail: check `isWorking(at:)` before
    /// the state switch in `attention(at:)`; or clear agents on exit (the
    /// premise then fails, which the plan's 0.4 says not to add).
    @Test func anExitWithAgentsTrackedReadsExited() throws {
        let (session, port) = try makeRunningSession()
        let start = Date()
        session.applyHookEvent(Fx.start(Fx.a), at: start)
        #expect(session.attention(at: start) == .working, "premise: the agent makes the pane Working")

        port.simulateTermination(generation: 1, rawWaitStatus: 9)

        #expect(session.attention(at: start) == .exited)
        #expect(session.attentionSignal.runningAgentIDs(at: start) == [Fx.a], "the signal was cleared on exit")
    }

    /// **Rows A17, D16, SP11.** A Done pane with a tracked agent exits
    /// (`.exited`), then restarts: the respawn resets the signal, so the
    /// new generation reads `.idle`, with no Done and no agents.
    ///
    /// Production edit that makes this fail: delete the
    /// `attentionSignal = PaneAttentionSignal()` reset at the top of
    /// `attemptSpawn()` (SP11's named falsifier).
    @Test func aRespawnForgetsTrackedAgentsAndDone() throws {
        let (session, port) = try makeRunningSession(generations: 2)
        let start = Date()
        session.applyHookEvent(Fx.start(Fx.a), at: start)
        session.applyHookEvent(Fx.agentStop(Fx.a, nil), at: start.addingTimeInterval(1))
        let later = start.addingTimeInterval(2)
        #expect(session.attention(at: later) == .done, "premise: the last agent's stop made the pane Done")
        #expect(!session.attentionSignal.agents.isEmpty, "premise: the agent's record is held")

        port.simulateTermination(generation: 1, rawWaitStatus: 9)
        #expect(session.attention(at: later) == .exited)

        session.restart()
        try #require(session.state == .running, "fixture premise: the restart respawned")
        #expect(session.attention(at: later) == .idle, "Done survived the respawn")
        #expect(session.attentionSignal.doneSince == nil)
        #expect(session.attentionSignal.agents.isEmpty)
        #expect(session.attentionSignal.runningAgentIDs(at: later) == [])
    }

    // MARK: - A21, A22: interrupts

    /// **Rows A21 and A22 (A21 UNVERIFIED survival, [I]).** A lone Esc with
    /// the main turn open and an agent running ends the main turn but keeps
    /// the agent, so the pane stays Working; a second lone Esc with only the
    /// agent running changes nothing.
    ///
    /// Production edit that makes this fail: have `interrupted()` clear the
    /// agent map; or have `attention(at:)` read the main turn alone.
    @Test func anInterruptKeepsTrackedAgents() throws {
        let (session, _) = try makeRunningSession()
        let start = Date()
        session.applyHookEvent(Fx.ups("p1"), at: start)
        session.applyHookEvent(Fx.start(Fx.a), at: start)
        try #require(session.attentionSignal.activePromptID == "p1", "premise: the main turn is open")

        session.sendFromKeyboard([0x1b][...])
        #expect(session.attentionSignal.activePromptID == nil, "premise: Esc ended the main turn")
        #expect(session.attention(at: start) == .working, "the interrupt dropped the running agent")
        #expect(session.attentionSignal.runningAgentIDs(at: start) == [Fx.a])

        session.sendFromKeyboard([0x1b][...])
        #expect(session.attention(at: start) == .working, "a second Esc with only the agent running changed the state")
        #expect(session.attentionSignal.runningAgentIDs(at: start) == [Fx.a])
    }

    // MARK: - N1, N5: raising through the session and the router

    /// **Row N1, SP7.** An `idle_prompt` routed while the app is inactive
    /// posts nothing, logs no raise diagnostic and raises nothing. Paired
    /// positive: `permission_prompt` on the same pane posts once.
    ///
    /// Production edit that makes this fail: leave `idle_prompt` raising.
    @Test func idlePromptNoLongerRaisesThroughTheRouter() throws {
        let (session, _) = try makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let (center, token) = try makeCenter(for: session, notifier: notifier)
        center.isAppActive = false

        center.route(token: token, event: HookEvent(hookEventName: "Notification", notificationType: "idle_prompt", message: "Claude is waiting for your input"))
        #expect(notifier.posts.isEmpty, "idle_prompt posted a notification")
        #expect(session.lastNeedsYouRaiseDiagnostic == nil, "idle_prompt logged a raise diagnostic")
        #expect(session.attention != .needsYou)

        center.route(token: token, event: HookEvent(hookEventName: "Notification", notificationType: "permission_prompt", message: "Claude needs your permission"))
        #expect(notifier.posts.count == 1, "positive: permission_prompt still posts")
        #expect(session.attention == .needsYou)
    }

    /// **Row N5.** A background agent's `PermissionRequest` still raises
    /// needs-you (with its type in the diagnostic) but does not open the
    /// main turn: after the visit the pane is idle, not Working on a
    /// phantom turn.
    ///
    /// Production edit that makes this fail: remove the `A == nil` gate on
    /// the adopt branch (the agent's `prompt_id` becomes the main turn); or
    /// skip the raise block for agent events.
    @Test func anAgentPermissionRequestRaisesButDoesNotOpenTheMainTurn() throws {
        let (session, _) = try makeRunningSession()
        let start = Date()
        session.applyHookEvent(HookEvent(hookEventName: "PermissionRequest", promptID: "p7", agentID: Fx.a, toolName: "Write", agentType: "general-purpose"), at: start)

        #expect(session.attention(at: start) == .needsYou, "an agent's PermissionRequest did not raise")
        #expect(session.lastNeedsYouRaiseDiagnostic?.contains("agent=present(general-purpose)") == true)
        #expect(session.attentionSignal.activePromptID == nil, "an agent's PermissionRequest opened the main turn")

        session.dischargeAttention(reason: .selected)
        #expect(session.attention(at: start) == .idle)
    }

    // MARK: - R10 end to end through the router

    /// **Fixture R10 on the wire (A4, A36, A37, P8).** The probe's exact
    /// sequence as JSON bodies with the real payload keys, decoded by
    /// `HookEvent.decode` and routed through `AttentionCenter.route` with a
    /// registered token: Working through A's stop, Done at B's. A
    /// trailing-junk copy of B's stop is rejected by the decoder (a 400 in
    /// production), so it cannot reach the pane; the valid copy then does.
    /// The app is inactive throughout and nothing is posted (D10 holds the
    /// positive control for posting).
    ///
    /// Production edit that makes this fail: leave `background_tasks`
    /// undecoded (the main Stop then ends Working); or pass `excluding:
    /// nil` in the `SubagentStop` case (B's own stop withholds Done).
    @Test func theProbeShapedPayloadsDriveWorkingThenDoneThroughTheRouter() throws {
        let (session, _) = try makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let (center, token) = try makeCenter(for: session, notifier: notifier)
        center.isAppActive = false
        let sessionID = session.claudeSessionID?.uuidString.lowercased() ?? Fx.probeSessionID
        let cwd = session.identity.folderPath

        func route(_ json: String) throws {
            let event = try #require(HookEvent.decode(Data(json.utf8)), "premise: the probe-shaped body decodes")
            center.route(token: token, event: event)
        }

        try route(Fx.userPromptSubmitBody(promptID: "p1", sessionID: sessionID, cwd: cwd))
        try route(Fx.subagentStartBody(agentID: Fx.a, sessionID: sessionID, cwd: cwd))
        try route(Fx.subagentStartBody(agentID: Fx.b, sessionID: sessionID, cwd: cwd))
        try route(Fx.mainStopBody(promptID: "p1", tasks: [Fx.a, Fx.b], sessionID: sessionID, cwd: cwd))
        #expect(session.attention == .working, "the launching turn's Stop ended Working with two agents running")
        #expect(session.attentionSignal.runningAgentIDs(at: Date()) == [Fx.a, Fx.b])

        try route(Fx.subagentStopBody(agentID: Fx.a, agentType: "general-purpose", tasks: [Fx.a, Fx.b], sessionID: sessionID, cwd: cwd))
        #expect(session.attention == .working, "A's stop ended Working with B running")
        #expect(session.attentionSignal.runningAgentIDs(at: Date()) == [Fx.b])
        #expect(session.attentionSignal.doneSince == nil)

        let bStop = Fx.subagentStopBody(agentID: Fx.b, agentType: "general-purpose", tasks: [Fx.b], sessionID: sessionID, cwd: cwd)
        #expect(HookEvent.decode(Data((bStop + " trailing-junk").utf8)) == nil, "a junk-suffixed body decoded")
        #expect(session.attention == .working, "premise: nothing reached the pane from the junk body")

        try route(bStop)
        #expect(session.attention == .done, "the last agent's stop, listing itself, did not make the pane Done")
        #expect(session.attentionSignal.runningAgentIDs(at: Date()) == [])
        #expect(notifier.posts.isEmpty, "Done posted a notification")
    }

    // MARK: - Amendment 1: R13 on the wire, and D5 through the workspace

    /// **Row A41 (accepted residual), fixture R13 on the wire.** Probe2's
    /// thirteen logged events as JSON bodies with the real payload keys
    /// (shell entries included), decoded by `HookEvent.decode`. Steps 1-8
    /// go through `AttentionCenter.route` with a registered token. Steps
    /// 9-13 are applied with `applyHookEvent(_:at:)` on a clock 22.6 s past
    /// step 8, because `route` applies with `Date()` and has no clock seam:
    /// the wake's 26 s gap after A's stop (past the 10 s grace) cannot be
    /// reproduced through `route` without sleeping.
    ///
    /// Green on the current tree: the shipped code already ignores `shell`
    /// entries and admits a `SubagentStart` past the grace, so this pins
    /// the measured residual rather than new behaviour (the amendment's
    /// falsifiers are future regressions).
    ///
    /// Production edit that makes this fail: count `shell` entries (step 5
    /// and 7 not Done); drop the own-id exclusion (step 5 not Done); let
    /// the A42 adoption refusal also block `SubagentStart` (step 9 not
    /// Working); leave `background_tasks` undecoded (step 3 not Working).
    @Test func aMonitorWaitShowsDoneAndTheWakeReturnsToWorkingOnTheWire() throws {
        let (session, _) = try makeRunningSession()
        let notifier = FakeAttentionNotifier()
        let (center, token) = try makeCenter(for: session, notifier: notifier)
        center.isAppActive = false
        let sessionID = session.claudeSessionID?.uuidString.lowercased() ?? Fx.probeSessionID
        let steps = Fx.R13.steps(sessionID: sessionID, cwd: session.identity.folderPath)
        try #require(steps.count == 13, "premise: probe2's thirteen logged events")

        func decoded(_ step: Fx.R13.Step) throws -> HookEvent {
            let event = try #require(HookEvent.decode(Data(step.json.utf8)), "premise: the probe2-shaped body decodes")
            #expect(event.hookEventName == step.event.hookEventName)
            #expect(event.promptID == step.event.promptID, "prompt id disagrees for \(step.event.hookEventName)")
            #expect(event.agentID == step.event.agentID, "agent id disagrees for \(step.event.hookEventName)")
            #expect(event.agentType == step.event.agentType, "agent type disagrees for \(step.event.hookEventName)")
            #expect(event.backgroundTasks == step.event.backgroundTasks, "the wire snapshot and the value fixture disagree for \(step.event.hookEventName)")
            return event
        }

        for (index, step) in steps.prefix(8).enumerated() {
            center.route(token: token, event: try decoded(step))
            switch index + 1 {
            case 1, 2, 3, 4:
                #expect(session.attention == .working, "step \(index + 1) is not Working")
            case 5:
                #expect(session.attention == .done, "step 5: A's stop entering the Monitor wait is not Done")
            case 6:
                #expect(session.attention == .working, "step 6: the notification turn is not Working")
            case 7:
                #expect(session.attention == .done, "step 7: two shell entries withheld Done")
            default:
                break
            }
        }
        let doneAtSeven = session.attentionSignal.doneSince
        #expect(doneAtSeven != nil, "premise: Done after step 7")
        #expect(session.attention == .done, "step 8: a helper's stop changed the state")

        let twelfth = try #require(steps.dropFirst(11).first, "premise: step 12 exists")
        let base = Date()
        func when(_ step: Fx.R13.Step) -> Date { base.addingTimeInterval(step.offset - 13.363) }
        for (index, step) in steps.enumerated().dropFirst(8) {
            let now = when(step)
            session.applyHookEvent(try decoded(step), at: now)
            switch index + 1 {
            case 9:
                #expect(session.attention(at: now) == .working, "step 9: the wake is not Working")
                #expect(session.attentionSignal.runningAgentIDs(at: now) == [Fx.R13.a])
            case 10:
                #expect(session.attentionSignal.doneSince == now, "step 10: the final stop is not Done")
            case 11:
                #expect(session.attention(at: now) == .working, "step 11")
            case 12:
                #expect(session.attentionSignal.doneSince == now, "step 12: the final notification turn is not Done")
            case 13:
                #expect(session.attentionSignal.doneSince == when(twelfth), "step 13: a helper's stop changed Done")
                #expect(session.attention(at: now) == .done)
            default:
                break
            }
        }
        #expect(notifier.posts.isEmpty, "Done posted a notification")
    }

    /// **Row D5 through the workspace (Amendment 1 F11).** The real window
    /// clearers, not `dischargeAttention` called directly:
    /// `dischargeForKeyWindow(reason: .appBecameActive)` and
    /// `dischargeForWindow(_:reason: .windowBecameKey)` clear Done on the
    /// window's presented pane, while an inactive app's activation does
    /// not (the existing `isAppActive` gate, the paired negative). Neither
    /// Done-only clear writes the ledger.
    ///
    /// Characterisation, green by design on the current tree: it guards a
    /// future `guard attention == .needsYou` (or similar) added to the
    /// workspace clearers.
    ///
    /// Production edit that makes this fail: gate `dischargeForWindow` (or
    /// `dischargeForKeyWindow`) on the presented pane being `.needsYou`;
    /// or stop resolving the presented pane there.
    @Test func theWorkspaceWindowClearersClearDone() throws {
        let workspace = try F.makeWorkspace(attentionNotifier: FakeAttentionNotifier())
        let a = try F.createWorkstream(workspace, "A")
        let window = F.openWindow(workspace, hosting: [a], key: true)
        let pane = try F.openRunningPane(workspace, "finisher", in: a, select: true)
        try #require(workspace.presentedPane(inWindow: window)?.id == pane.id, "fixture premise: the pane is the window's presented pane")
        try #require(workspace.windows.keyWindowID == window, "fixture premise: the window is key")
        func finishATurn(_ prompt: String) {
            pane.applyHookEvent(Fx.ups(prompt))
            pane.applyHookEvent(Fx.stop(prompt, []))
        }

        finishATurn("p1")
        #expect(pane.attention == .done, "premise: the pane is Done")
        workspace.attention.isAppActive = false
        workspace.dischargeForKeyWindow(reason: .appBecameActive)
        #expect(pane.attention == .done, "an inactive app's activation cleared Done")

        workspace.attention.isAppActive = true
        workspace.dischargeForKeyWindow(reason: .appBecameActive)
        #expect(pane.attention == .idle, "activation did not clear Done on the key window's pane")

        finishATurn("p2")
        #expect(pane.attention == .done, "premise: the pane is Done again")
        workspace.dischargeForWindow(window, reason: .windowBecameKey)
        #expect(pane.attention == .idle, "a window becoming key did not clear Done on its pane")
        #expect(pane.lastDischargeReason == nil, "a Done-only clear wrote the needs-you ledger")
    }

    // MARK: - U1, U3: the rail model

    /// **Row U1 (model half; the view half is the source scan in
    /// `BackgroundAgentAttentionTests` and MP2).** A working terminal row
    /// keeps its kind glyph (`asterisk`, the Claude glyph `RailModelTests`
    /// pins) and carries the Working indicator with its text; a Done row
    /// does the same with Done.
    ///
    /// Production edit that makes this fail: drop the indicator's text for
    /// Working or Done; or swap `kindSymbol` while working.
    @Test func railRowsKeepTheirKindGlyphWhileWorking() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        let window = F.openWindow(workspace, hosting: [a], key: true)
        let pane = try F.openRunningPane(workspace, "busy", in: a)
        func row() throws -> RailRowModel {
            try #require(workspace.railModel(inWindow: window).sections.flatMap(\.rows).first { $0.id == pane.id }, "premise: the pane's row")
        }

        pane.applyHookEvent(Fx.ups("p1"))
        let working = try row()
        #expect(working.kindSymbol == "asterisk")
        #expect(working.attentionIndicator == .working)
        #expect(working.isWorking)
        #expect(working.attentionBadge == "Working")
        #expect(working.attentionSymbolName == nil, "the Working indicator carries a symbol; it draws the spinner")

        pane.applyHookEvent(Fx.stop("p1", []))
        let done = try row()
        #expect(done.kindSymbol == "asterisk")
        #expect(done.attentionIndicator == .done)
        #expect(done.isDone)
        #expect(done.attentionBadge == "Done")
        #expect(done.attentionSymbolName == "checkmark.circle.fill")
    }

    /// **Row U3 (Q1).** An API chat row shows the same Working indicator
    /// in the badge slot while its request is in flight, and none while
    /// ready.
    ///
    /// Production edit that makes this fail: leave chat rows without an
    /// indicator (or only `isWorking`, with no badge text).
    @Test func chatRowsShowWorkingInTheBadgeSlot() async throws {
        let workstreamStore = FakeWorkstreamStore()
        let workstream = try workstreamStore.createWorkstream(name: "Chat")
        let chatPane = PaneRecord(
            workstreamId: workstream.id,
            projectId: nil,
            folderPath: "/private/background-agent-chat",
            displayName: "Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        try workstreamStore.insertPane(chatPane)
        let provider = AIProviderRecord(
            name: "Official OpenAI",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.openAIBaseURL,
            defaultModel: "model"
        )
        let chatStore = FakeAPIChatStore(pane: APIChatPaneRecord(paneId: chatPane.id, providerId: provider.id, model: "model"))
        let transport = SuspendingAPIChatTransport()
        let workspace = try PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: workstreamStore,
            portFactory: { FakeChildProcessPort() },
            locator: F.succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            derivedDataRootOverride: F.makeDerivedDataRootOverride(),
            spawnPermittedOverride: true,
            quitDrainDuration: 0.05,
            windowStore: FakeWindowStore(),
            providerSecureValueStore: InMemorySecureValueStore(),
            aiProviderStore: BackgroundAgentProviderStore(rows: [provider]),
            apiChatStore: chatStore,
            apiChatTransport: transport
        )
        workspace.loadPersistedState()
        let window = F.openWindow(workspace, hosting: [workstream.id], key: true)
        guard case .apiChat(let chat)? = workspace.runtime(id: chatPane.id) else {
            Issue.record("fixture premise: the chat pane did not restore as an API chat runtime")
            return
        }
        func row() throws -> RailRowModel {
            try #require(workspace.railModel(inWindow: window).sections.flatMap(\.rows).first { $0.id == chatPane.id }, "premise: the chat row")
        }

        #expect(try row().attentionIndicator == nil, "a ready chat row carries an indicator")

        try #require(await chat.requestSend(text: "background agent attention") == .started, "fixture premise: the send started")
        var sending = false
        for _ in 0..<200 {
            if case .sending = chat.state { sending = true; break }
            await Task.yield()
        }
        try #require(sending, "fixture premise: the chat reached .sending")

        let inFlight = try row()
        #expect(inFlight.attentionIndicator == .working)
        #expect(inFlight.isWorking)
        #expect(inFlight.attentionBadge == "Working", "the chat row's badge slot does not read Working")
        #expect(inFlight.kindSymbol == "bubble.left.and.bubble.right")

        chat.cancel()
    }

    // MARK: - G1: registration

    /// **Row G1 (and G2).** Claude's `--settings` registers
    /// `SubagentStart` and `SubagentStop` (nine events); Codex's argv
    /// registers neither.
    ///
    /// Production edit that makes this fail: leave the pair out of
    /// `registeredEvents`; or add it to `codexRegisteredEvents`.
    @Test func claudeRegistersSubagentLifecycleEvents() throws {
        let data = HookConfigWriter.makeSettingsJSON(port: 54321, headersPath: "/tmp/headers")
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any], "premise: the settings JSON parses")
        let hooks = try #require(object["hooks"] as? [String: Any], "premise: the hooks section")
        #expect(hooks["SubagentStart"] != nil, "SubagentStart is not registered")
        #expect(hooks["SubagentStop"] != nil, "SubagentStop is not registered")
        #expect(hooks["Stop"] != nil, "premise: the scan reads registered events")
        #expect(HookConfigWriter.registeredEvents.count == 9)

        let paneID = PaneID()
        defer { HookConfigWriter.remove(paneID: paneID, attempt: 1) }
        let argv = try HookConfigWriter.codexArguments(paneID: paneID, attempt: 1, token: .mint(), port: 51_234)
        #expect(argv.contains { $0.hasPrefix("hooks.Stop=") }, "premise: the Codex argv carries hook flags")
        #expect(!argv.contains { $0.hasPrefix("hooks.SubagentStart=") })
        #expect(!argv.contains { $0.hasPrefix("hooks.SubagentStop=") })
    }
}

/// An in-memory `AIProviderStore` for `chatRowsShowWorkingInTheBadgeSlot`,
/// the same shape as `APIChatPaneIntegrationTests`' file-private one.
private final class BackgroundAgentProviderStore: AIProviderStore {
    private var rows: [AIProviderRecord]
    private var tombstones: [String] = []

    init(rows: [AIProviderRecord]) {
        self.rows = rows
    }

    func loadAll() throws -> [AIProviderRecord] { rows }
    func insert(_ record: AIProviderRecord) throws { rows.append(record) }
    func update(_ record: AIProviderRecord) throws {
        guard let index = rows.firstIndex(where: { $0.id == record.id }) else { return }
        rows[index] = record
    }
    func delete(id: UUID, tombstoningAccount account: String) throws {
        rows.removeAll { $0.id == id }
        if !tombstones.contains(account) { tombstones.append(account) }
    }
    func insertTombstone(account: String) throws {
        if !tombstones.contains(account) { tombstones.append(account) }
    }
    func deleteTombstone(account: String) throws { tombstones.removeAll { $0 == account } }
    func loadTombstones() throws -> [String] { tombstones }
}
