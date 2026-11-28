import SwiftUI

/// Pane Actions slice 2: the values the compact header renders, derived
/// from the presented session (and, from slice 5, its session title) so
/// the text is testable below the view.
struct PaneHeaderModel: Equatable {
    let title: String
    let folderPath: String
    let statusText: String
    let sizeText: String
    let pidText: String
    let kindSymbol: String
    /// Review finding 5: the spoken name of the pane's CLI for the kind
    /// glyph - `CLIKind.displayName` (pinned as a literal in
    /// `PaneHeaderModelTests` so a rename of either is a deliberate
    /// two-place edit), or `"No pane"` with no pane.
    let kindAccessibilityLabel: String
    /// Sidebar Polish: the colour `kindSymbol` is drawn in.
    var kindTint: PaneKindTint = .neutral

    /// Amendment 8 test-first seam. The runtime-aware implementation will
    /// preserve terminal formatting and expose chat provider/model/status.
    @MainActor
    static func make(runtime: PaneRuntime?) -> PaneHeaderModel {
        switch runtime {
        case .terminal(let session):
            return make(session: session, title: session.sessionTitle)
        case .apiChat(let session):
            let provider = session.record.providerId.flatMap { id in session.providerName(for: id) } ?? "No provider"
            let status: String
            switch session.state {
            case .ready: status = session.hasUnseenReply ? "Reply ready" : "Ready"
            case .preparing: status = "Preparing…"
            case .sending: status = "Sending…"
            case .failed: status = "Failed"
            case .interrupted: status = "Interrupted"
            case .unsavedResponse: status = "Not saved"
            case .unavailable: status = "Unavailable"
            case .closed: status = "Closed"
            }
            return PaneHeaderModel(title: session.pane.displayName, folderPath: session.pane.folderPath,
                statusText: "\(provider) · \(session.record.model) · \(status)", sizeText: "-", pidText: "-",
                kindSymbol: "bubble.left.and.bubble.right", kindAccessibilityLabel: "API Chat")
        case .unavailable(let pane, let reason):
            return PaneHeaderModel(title: pane.displayName, folderPath: pane.folderPath, statusText: reason,
                sizeText: "-", pidText: "-", kindSymbol: "exclamationmark.triangle", kindAccessibilityLabel: "Unavailable pane")
        case nil:
            return make(session: nil, title: nil)
        }
    }

    /// Section 5.2's literals. `title` is the session name when one is
    /// known (slice 5), else `session.displayName`; with no pane, every
    /// text field is the "no pane" literal. `kindSymbol` is not pinned by
    /// the plan (only that it carries an accessibility label, MP-H5); it is
    /// chosen per `CLIKind` so a future third CLI fails this switch to
    /// compile rather than silently sharing a glyph.
    ///
    /// Review finding 4: `pidText` names a pid only while a live child
    /// could exist to own it - `.running` and `.terminating` (still alive,
    /// on its way out). Every other state reads `"-"`, even one whose port
    /// still reports a stale, non-zero pid from before it exited -
    /// exhaustive, no `default:`, so a new `PaneSessionState` case forces a
    /// decision here rather than silently inheriting whichever arm sorts
    /// nearest.
    static func make(session: PaneSession?, title: String?) -> PaneHeaderModel {
        guard let session else {
            return PaneHeaderModel(title: "No pane selected", folderPath: "", statusText: "-", sizeText: "-", pidText: "-", kindSymbol: "questionmark.square", kindAccessibilityLabel: "No pane")
        }
        let sizeText = session.lastWindowSize.map { "\($0.cols)x\($0.rows)" } ?? "-"
        // Falsifier M12 (coordinator decision): the glyph per CLI, now
        // owned by `CLIKind.kindSymbol`/`kindTint` (Sidebar Polish) so the
        // rail and this header can never disagree.
        let hasLiveProcess: Bool
        switch session.state {
        case .running, .terminating:
            hasLiveProcess = true
        case .idle, .awaitingGeometry, .exited, .ioError, .preflightFailed, .closed, .dormant, .resumeFailed:
            hasLiveProcess = false
        }
        return PaneHeaderModel(
            title: title ?? session.displayName,
            folderPath: session.identity.folderPath,
            statusText: session.state.displayText,
            sizeText: sizeText,
            pidText: hasLiveProcess ? "PID \(session.port.processIdentifier)" : "-",
            kindSymbol: session.cli.kindSymbol,
            kindAccessibilityLabel: session.cli.displayName,
            kindTint: session.cli.kindTint
        )
    }
}

/// Pane Actions slice 2: the one-row header above the terminal. `trailing`
/// carries the action buttons and the Needs-you control.
///
/// Plan section 1.1's defect: a `Divider()` inside an `HStack` is
/// vertically flexible, so a `VStack` holding this header above the
/// flexible terminal splits the spare height between them. `Text("·")`
/// separators plus `.fixedSize(horizontal: false, vertical: true)` are what
/// keep this row at its intrinsic (roughly 24 pt) height instead -
/// `CompactHeaderHostingProbeTests` pins the bound.
struct CompactPaneHeader<Trailing: View>: View {
    let model: PaneHeaderModel
    let trailing: Trailing

    init(model: PaneHeaderModel, @ViewBuilder trailing: () -> Trailing) {
        self.model = model
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 6) {
            // Review finding 5: speaks the CLI's own name, never a fixed
            // "CLI kind" for every pane - `CompactHeaderAccessibilityScanTests`
            // pins both halves of that.
            Image(systemName: model.kindSymbol)
                .foregroundStyle(model.kindTint.color ?? Color.primary)
                .accessibilityLabel(model.kindAccessibilityLabel)

            Text(model.title)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.folderPath)

            // Review finding 6: `.lineLimit(1)` on every text cell, not
            // only the title - `statusText` can carry an unbounded
            // pre-flight failure reason (`PaneSessionState.displayText`),
            // and under `.fixedSize(horizontal: false, vertical: true)`
            // below an unlimited `Text` wraps instead of truncating,
            // which is what grows the header past its bound
            // (`CompactHeaderHostingProbeTests
            // .aLongStatusInTheNarrowestWindowKeepsTheHeaderToOneRow`).
            // Each `·` separator carries `.accessibilityHidden(true)` in
            // its own modifier chain (review finding 5) - it is
            // decorative, and VoiceOver reading "middle dot" between every
            // field would be noise.
            Text("·")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(model.statusText)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
            Text("·")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(model.sizeText)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
            Text("·")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            // Row H14: `pidText` is not driven by an `@Observable`
            // property of its own - `PaneHeaderModel.make` reads
            // `session.port.processIdentifier` once, from whatever
            // triggered this body pass, so this cell only refreshes when
            // something else invalidates the view (`state` or
            // `lastWindowSize` changing on the same turn a spawn does,
            // which every spawn does). Carried over from the old
            // `statusBar`'s identical comment; not fixed here because it
            // works today, noted so nobody mistakes the working-by-luck
            // for a deliberate design.
            Text(model.pidText)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)

            Spacer()

            trailing
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .fixedSize(horizontal: false, vertical: true)
    }
}
