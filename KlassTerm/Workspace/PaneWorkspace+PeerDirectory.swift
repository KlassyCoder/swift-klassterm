import Foundation

/// `PaneWorkspace` as the MCP tools' live directory (Rule 3: read at call
/// time, never frozen at spawn). Shell and API chat panes, and any
/// unsupported kind, are never listed and never addressable (SP-13).
///
/// A separate file so the `PaneWorkspace.swift` diff stays small for the
/// `background-agent-attention` merge (plan section 8).
extension PaneWorkspace: PeerDirectory {
    func peerEndpoint(for paneID: PaneID) -> PeerEndpoint? {
        guard let record = peerMessagingPaneRecord(for: paneID) else { return nil }
        let workstreamName = workstreams.workstreams.first { $0.id == record.workstreamId }?.name ?? ""
        let displayName: String
        if case .terminal(let session)? = runtime(id: paneID) {
            displayName = session.displayName
        } else {
            displayName = record.displayName
        }
        return PeerEndpoint(
            paneID: paneID,
            displayName: displayName,
            workstreamID: record.workstreamId,
            workstreamName: workstreamName,
            cli: record.cli,
            isAddressable: Self.isAddressable(record)
        )
    }

    func peerWorkstreams() -> [PeerWorkstreamSummary] {
        workstreams.workstreams.map { workstream in
            let count = (workstreams.panesByWorkstream[workstream.id] ?? []).filter(Self.isAddressable).count
            return PeerWorkstreamSummary(workstreamId: workstream.id.rawValue.uuidString, name: workstream.name, sessionCount: count)
        }
    }

    func peerSessions(inWorkstream id: WorkstreamID, caller: PaneID) -> [PeerSessionSummary]? {
        guard workstreams.workstreams.contains(where: { $0.id == id }) else { return nil }
        let records = workstreams.panesByWorkstream[id] ?? []
        var sessions: [PeerSessionSummary] = []
        for record in records {
            guard Self.isAddressable(record), case .terminal(let session)? = runtime(id: record.id) else { continue }
            sessions.append(PeerSessionSummary(
                paneId: record.id.rawValue.uuidString,
                displayName: session.displayName,
                sessionTitle: session.sessionTitle,
                folder: session.identity.folderPath,
                branch: session.observedBranch,
                cli: session.cli.rawValue,
                attention: String(describing: session.attention),
                lifecycle: PeerSessionSummary.lifecycle(for: session.state),
                messaging: messagingWireValue(for: session),
                isYou: record.id == caller
            ))
        }
        return sessions
    }

    func peerLifecycle(for paneID: PaneID) -> String? {
        guard case .terminal(let session)? = runtime(id: paneID) else { return nil }
        return PeerSessionSummary.lifecycle(for: session.state)
    }

    /// Slice B: what `MessageCenter.deliveryResponse` needs about a live
    /// terminal pane - its real folder and known session id (never `""`/`nil`
    /// placeholders, which would fail every main-session gate check and skip
    /// D19 outright), its CLI for the budget, and its live names for
    /// `SessionStart`'s instructions. `nil` for a pane with no live terminal
    /// session (API chat, unavailable, or unknown).
    func peerDeliveryTarget(for paneID: PaneID) -> PeerDeliveryTarget? {
        guard case .terminal(let session)? = runtime(id: paneID) else { return nil }
        guard let record = peerMessagingPaneRecord(for: paneID) else { return nil }
        let workstreamName = workstreams.workstreams.first { $0.id == record.workstreamId }?.name ?? ""
        return PeerDeliveryTarget(
            paneID: paneID,
            cli: session.cli,
            folder: session.identity.folderPath,
            knownSessionID: session.claudeSessionID,
            displayName: session.displayName,
            workstreamID: record.workstreamId,
            workstreamName: workstreamName,
            pendingClearSessionID: session.pendingClearSessionID
        )
    }

    /// Addressable (SP-13): a terminal pane whose CLI carries a
    /// conversation - never a shell, an API chat pane, or an unsupported
    /// future kind. Amendment 2 (F15): both switches exhaustive, no
    /// `default:`, so a future `PaneKind`/`CLIKind` case fails to compile
    /// here rather than silently reading as addressable or not.
    private static func isAddressable(_ record: PaneRecord) -> Bool {
        switch record.kind {
        case .terminal:
            return isAddressable(cli: record.cli)
        case .apiChat, .unsupported:
            return false
        }
    }

    private static func isAddressable(cli: CLIKind) -> Bool {
        switch cli {
        case .claude, .codex:
            return true
        case .hermes, .shell:
            // Hermes has no hook or messaging channel, so a message queued
            // for it could never be delivered.
            return false
        }
    }

    private func peerMessagingPaneRecord(for paneID: PaneID) -> PaneRecord? {
        for records in workstreams.panesByWorkstream.values {
            if let record = records.first(where: { $0.id == paneID }) { return record }
        }
        return nil
    }

    /// `available`/`unavailable`/`stale`/`notStarted`, from the pane's own
    /// `messagingState` plus, for `.available`, whether the listener is
    /// still on the port this pane's spawn named (row T13: a listener retry
    /// onto a new port leaves every already-running pane's MCP config
    /// pointed at the dead one until it respawns).
    private func messagingWireValue(for session: PaneSession) -> String {
        switch session.messagingState {
        case .notApplicable, .unavailable:
            return "unavailable"
        case .notStarted:
            return "notStarted"
        case .available:
            return peerChannelIsCurrent(session) ? "available" : "stale"
        }
    }
}
