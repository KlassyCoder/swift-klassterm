import SwiftUI

/// The content-area view for a selected pane in `.dormant` or
/// `.resumeFailed` state - D3's Phase 2 UI, replacing `PaneTerminalAttachment`
/// for exactly these two states (`ConsoleRootView` branches before it).
///
/// Shows the folder path, the persisted session id (or "no session yet" for
/// a restored-but-never-spawned pane), and exactly ONE action per state:
/// `Resume` when `.dormant`, `Start fresh session` when `.resumeFailed`.
/// `PaneSession.resume()` itself stays a valid, non-no-op call for BOTH
/// states (matrix row 16 - the workstream-level "Resume Workstream" action relies
/// on that) - this view deliberately surfaces only the single more useful
/// per-state action rather than exposing both everywhere, per D.1's
/// "the ONE action" wording.
struct DormantPaneView: View {
    let session: PaneSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.displayName)
                .font(.title2)
            Text(session.identity.folderPath)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)

            sessionIDLine

            stateContent

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var sessionIDLine: some View {
        Text(Self.sessionLineText(cli: session.cli, sessionID: session.claudeSessionID))
            .font(.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    /// The session line's text: `"Session: <uuid>"` when the pane holds an
    /// id, else `noSessionText(cli:)`. Review finding (slice 3, row T12's
    /// residue): a terminal pane never shows a session id, even one a
    /// downgraded build left in its row (`PaneWorkspace.restorePanes()`
    /// clears that stale id before this view ever sees it, but this check
    /// is the belt to that suspenders - `.shell` never shows a session id
    /// regardless of what `sessionID` carries).
    static func sessionLineText(cli: CLIKind, sessionID: UUID?) -> String {
        guard cli != .shell, let sessionID else {
            return noSessionText(cli: cli)
        }
        // Hermes Agent Support: a Hermes pane names the session title it
        // resumes (lowercase handle), the string to look for in Hermes.
        if cli == .hermes {
            return "Hermes session: " + HermesSessionHandle.title(for: sessionID)
        }
        return "Session: \(sessionID.uuidString)"
    }

    /// Row RC4: what a pane with no session id yet says, which differs by
    /// CLI because the REASON differs. A Claude pane has no id because it
    /// has not spawned; a Codex pane has no id because Codex mints its own
    /// and only reports it once the session is running (F11), so "no
    /// session yet" understates it - the id genuinely cannot exist before
    /// the child starts, and the user should not read its absence as
    /// something they can fix.
    ///
    /// `static` and returning a `String` for the same reason
    /// `PaneRowView.hookChannelBadge(for:cli:)` is: a SwiftUI `body` is not
    /// directly assertable in this test target, so the wording lives in a
    /// pure function the tests can drive. The body above is its only
    /// caller.
    ///
    static func noSessionText(cli: CLIKind) -> String {
        switch cli {
        case .claude:
            return "No session yet"
        case .codex:
            return "No session ID until Codex starts"
        case .hermes:
            return "No session yet"
        case .shell:
            return "Terminal panes start a new shell"
        }
    }

    /// Pane Actions slice 3, row T11: the title of the one action a
    /// `.dormant` pane offers. A terminal pane never resumes a stored
    /// session (property SP-T1), so its button reads "Start Shell" rather
    /// than "Resume" even though it calls the same `session.resume()`.
    static func dormantActionTitle(cli: CLIKind) -> String {
        switch cli {
        case .claude, .codex, .hermes:
            return "Resume"
        case .shell:
            return "Start Shell"
        }
    }

    /// Hermes Agent Support: the `.resumeFailed` detail line. Claude and
    /// Codex keep the literal that was inline in `stateContent`; `.shell`
    /// never reaches `.resumeFailed` and shares it. The Hermes text names
    /// the session title in curly quotes and hedges, because a miss can
    /// also mean the gateway failed to start (not only that the session is
    /// gone), and `hermes sessions list` truncates titles so the text does
    /// not send the user there.
    static func resumeFailedDetailText(cli: CLIKind, sessionID: UUID, exitReason: String) -> String {
        switch cli {
        case .claude, .codex, .shell:
            return "Session \(sessionID.uuidString) could not be resumed (\(exitReason))."
        case .hermes:
            return "Hermes could not resume the session titled \u{201C}\(HermesSessionHandle.title(for: sessionID))\u{201D} (\(exitReason)). If that session still exists under another title, renaming it back to this title in Hermes can reconnect this pane. Start fresh session creates a new Hermes session for this pane."
        }
    }

    /// Deliberately NOT an exhaustive switch over `PaneSessionState` (unlike
    /// `PaneRowView.badge(for:)`) - this view is reachable ONLY for
    /// `.dormant`/`.resumeFailed` (`ConsoleRootView`'s own branch decides
    /// that), so a `default: EmptyView()` here is not a silently-missing
    /// case, just "this view has nothing to show for a state it should never
    /// actually be asked to render."
    @ViewBuilder
    private var stateContent: some View {
        switch session.state {
        case .dormant:
            Button(Self.dormantActionTitle(cli: session.cli)) {
                session.resume()
            }
            .keyboardShortcut(.defaultAction)
        case .resumeFailed(let sessionID, let rawWaitStatus):
            VStack(alignment: .leading, spacing: 4) {
                Text("Conversation not found")
                    .font(.headline)
                Text(Self.resumeFailedDetailText(cli: session.cli, sessionID: sessionID, exitReason: Self.describeExitReason(rawWaitStatus)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(8)
            .background(Color.red.opacity(0.15))

            Button("Start fresh session") {
                session.startFreshSession()
            }
            .keyboardShortcut(.defaultAction)
        default:
            EmptyView()
        }
    }

    /// `rawWaitStatus` is `Int32?` on `.resumeFailed` (a `nil` wait status
    /// is an IO error, same distinction `WaitStatus`'s own header comment
    /// makes) - `WaitStatus.describe` itself only takes the non-optional
    /// case.
    private static func describeExitReason(_ rawWaitStatus: Int32?) -> String {
        guard let rawWaitStatus else { return "IO error - no wait status" }
        return WaitStatus.describe(rawWaitStatus)
    }
}
