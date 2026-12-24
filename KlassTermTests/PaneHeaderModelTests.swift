import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import KlassTerm

/// Pane Actions slice 2: the compact header's text, below the view. Plan
/// section 5.2's literals. What the header looks like, and that its PID
/// cell refreshes (row H14, accepted as refreshing by luck), are manual:
/// MP-H1 and MP-H2.
///
/// `kindSymbol` is not pinned: the plan names no glyph per CLI, only that
/// the glyph carries an accessibility label (MP-H5).
@MainActor
@Suite("Compact header model (Pane Actions slice 2)")
struct PaneHeaderModelTests {

    private static func succeedingLocator() throws -> CLIExecutableLocator {
        try PerWindowWorkspaceFixture.succeedingLocator()
    }

    /// A standalone running session: pid 4242 from its fake port, a grid
    /// of exactly 120x40 recorded through production's own
    /// `applyWindowSize`, and display name "swift-klassterm". Each value
    /// is premise-checked, so the expected literals below are the
    /// fixture's, not the model's.
    private func makeRunningSession() throws -> (session: PaneSession, folder: String) {
        let folder = PerWindowWorkspaceFixture.makeTempDirectory()
        let port = FakeChildProcessPort()
        port.startOutcomes = [.started(generation: 1, pid: 4242, childFileDescriptor: 5)]
        let session = try PaneSession(
            identity: PaneIdentity(folderPath: folder),
            port: port,
            spawnPermitted: true,
            displayName: "swift-klassterm",
            locator: Self.succeedingLocator()
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        try #require(session.state == .running, "fixture premise: the session did not reach .running")
        try #require(session.port.processIdentifier == 4242, "fixture premise: the port reports pid 4242")

        session.terminalView.getTerminal().resize(cols: 120, rows: 40)
        session.applyWindowSize(context: "PaneHeaderModelTests", force: true)
        try #require(session.lastWindowSize?.cols == 120 && session.lastWindowSize?.rows == 40, "fixture premise: the recorded grid is 120x40, got \(String(describing: session.lastWindowSize))")
        try #require(session.identity.folderPath == folder, "fixture premise: the canonical folder is the path the test created")
        return (session, folder)
    }

    /// Section 5.2, first literal: a running pane shows its display name
    /// as the title, `"120x40"`, `"PID 4242"`, `"Running"`, and its full
    /// folder path (the title's `.help`).
    ///
    /// Production edit that makes it fail: keep the old status-bar
    /// formats (`"Size: 120x40"`, a bare `"4242"`), or show the folder's
    /// last component as the path. **RED at the stub**: every field is
    /// `"STUB"`.
    @Test func aRunningPaneRendersItsNameSizePIDAndStatus() throws {
        let (session, folder) = try makeRunningSession()

        let model = PaneHeaderModel.make(session: session, title: nil)

        #expect(model.title == "swift-klassterm")
        #expect(model.sizeText == "120x40")
        #expect(model.pidText == "PID 4242")
        #expect(model.statusText == "Running")
        #expect(model.folderPath == folder)
    }

    /// Section 4.2: the title is the session name when one is known (slice
    /// 5), else the display name. The paired positive for the fallback is
    /// the test above.
    ///
    /// Production edit that makes it fail: ignore `title` and always show
    /// `displayName`. **RED at the stub**: `title` is `"STUB"`.
    @Test func aKnownSessionTitleWinsOverTheDisplayName() throws {
        let (session, _) = try makeRunningSession()

        let model = PaneHeaderModel.make(session: session, title: "Refactor the rail")

        #expect(model.title == "Refactor the rail")
        #expect(model.sizeText == "120x40", "a title must not change the other fields")
    }

    /// Section 5.2, second literal: with no pane, the title reads
    /// `"No pane selected"` and size and PID read `"-"`.
    ///
    /// Production edit that makes it fail: render `"unknown"` for the
    /// size (the old status bar's text), or an empty title. **RED at the
    /// stub**: every field is `"STUB"`.
    @Test func noPaneRendersTheEmptyLiterals() {
        let model = PaneHeaderModel.make(session: nil, title: nil)

        #expect(model.title == "No pane selected")
        #expect(model.sizeText == "-")
        #expect(model.pidText == "-")
    }

    // MARK: - Review finding 4: no live process, no PID

    /// **Review finding 4.** The PID cell reads `"-"` whenever there is no
    /// live child to name: a restored `.dormant` pane (pid 0), a pane that
    /// has never spawned (`.idle`, pid 0), a pane whose child has exited
    /// (the fake port zeroes its pid on termination, the real one does
    /// too), and an exited pane whose port still reports a stale non-zero
    /// pid (set by hand on the fake, so the state rule is exercised apart
    /// from the pid-0 rule). The permits, in the same body: a running pane
    /// with pid 4242 still reads `"PID 4242"`, and so does a pane that has
    /// been sent SIGTERM for a restart and is `.terminating`, whose child
    /// is still alive until its termination is delivered (coordinator
    /// decision).
    ///
    /// Production edit that makes it fail: render `"PID \(pid)"`
    /// unconditionally (every arm reads `"PID 0"` or `"PID 4242"`); or
    /// test only `pid != 0` (the stale-pid arm reads `"PID 4242"`); or
    /// drop `.terminating` from `make`'s live arm (the terminating permit
    /// reads `"-"`).
    /// **RED at f8df46a (predicted)**: the dormant arm reads `"PID 0"`.
    @Test func aPaneWithNoLiveProcessShowsNoPID() throws {
        let (running, _) = try makeRunningSession()
        #expect(PaneHeaderModel.make(session: running, title: nil).pidText == "PID 4242", "permit: a running pane names its pid")

        let (terminating, _) = try makeRunningSession()
        terminating.restart()
        try #require(terminating.state == .terminating(intent: .restart), "fixture premise: the restart left the pane .terminating before any termination is delivered, got \(terminating.state)")
        try #require(terminating.port.processIdentifier == 4242, "fixture premise: the fake still reports the live child's pid")
        #expect(PaneHeaderModel.make(session: terminating, title: nil).pidText == "PID 4242", "permit: a terminating pane's child is still alive")

        let dormant = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            claudeSessionID: UUID(),
            initialState: .dormant,
            locator: Self.succeedingLocator()
        )
        try #require(dormant.state == .dormant && dormant.port.processIdentifier == 0, "fixture premise: a dormant pane with pid 0")
        #expect(PaneHeaderModel.make(session: dormant, title: nil).pidText == "-", "dormant")

        let neverSpawned = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            locator: Self.succeedingLocator()
        )
        try #require(neverSpawned.state == .idle && neverSpawned.port.processIdentifier == 0, "fixture premise: an idle, never-spawned pane with pid 0")
        #expect(PaneHeaderModel.make(session: neverSpawned, title: nil).pidText == "-", "never spawned")

        let (exited, _) = try makeRunningSession()
        let exitedPort = try #require(exited.port as? FakeChildProcessPort, "fixture premise: the session's port is the fake")
        exitedPort.simulateTermination(generation: exitedPort.currentGeneration, rawWaitStatus: 0)
        try #require(exited.state == .exited(rawWaitStatus: 0), "fixture premise: the child exited, got \(exited.state)")
        try #require(exitedPort.processIdentifier == 0, "fixture premise: the port cleared its pid on exit")
        #expect(PaneHeaderModel.make(session: exited, title: nil).pidText == "-", "exited")

        exitedPort.processIdentifier = 4242
        try #require(exited.port.processIdentifier == 4242 && exited.state != .running, "fixture premise: a stale pid on a pane that is not running")
        #expect(PaneHeaderModel.make(session: exited, title: nil).pidText == "-", "a stale pid on an exited pane")
    }

    // MARK: - Review finding 5: the kind glyph's spoken name

    /// **Review finding 5.** `kindAccessibilityLabel` is what VoiceOver
    /// reads for the kind glyph: `"Claude Code"` for a Claude pane,
    /// `"Codex"` for a Codex pane (the same strings as
    /// `CLIKind.displayName` at f8df46a, pinned here as literals so a
    /// rename of either is a deliberate two-place edit), and `"No pane"`
    /// with no pane.
    ///
    /// Slice 3: a terminal pane's glyph is spoken `"Terminal"`, its
    /// `CLIKind.displayName` (section 5.3).
    ///
    /// Production edit that makes it fail: a single fixed label (the view
    /// at f8df46a says `"CLI kind"` for every pane), or the SF Symbol name.
    /// **RED at the stub**: every arm is `""`. **RED at the slice 3 stub
    /// (predicted)**: `CLIKind.shell.displayName` is `""`, not
    /// `"Terminal"`; the Claude, Codex and no-pane arms pass.
    @Test func theKindGlyphIsSpokenAsItsCLIName() throws {
        let (claude, _) = try makeRunningSession()
        try #require(claude.cli == .claude, "fixture premise: the running fixture is a Claude pane")
        #expect(PaneHeaderModel.make(session: claude, title: nil).kindAccessibilityLabel == "Claude Code")

        let codex = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            cli: .codex,
            locator: Self.succeedingLocator()
        )
        try #require(codex.cli == .codex, "fixture premise: a Codex pane")
        #expect(PaneHeaderModel.make(session: codex, title: nil).kindAccessibilityLabel == "Codex")

        let shell = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            cli: .shell,
            locator: Self.succeedingLocator()
        )
        try #require(shell.cli == .shell, "fixture premise: a terminal pane")
        #expect(PaneHeaderModel.make(session: shell, title: nil).kindAccessibilityLabel == "Terminal")

        #expect(PaneHeaderModel.make(session: nil, title: nil).kindAccessibilityLabel == "No pane")
    }

    // MARK: - M12: the kind glyph per CLI

    /// **Falsifier survivor M12 (coordinator decision).** The kind glyph's
    /// SF Symbol per CLI: Claude `"asterisk"`, Codex `"hexagon"` (both
    /// changed from `"sparkle"` / `"chevron.left.forwardslash.chevron.right"`
    /// by Sidebar Polish, 2026-10-14; slice 3's shell kind
    /// takes `"terminal"`), and no pane `"questionmark.square"`, the
    /// value `make` already uses for that case at f8df46a.
    ///
    /// Slice 3 pins the shell arm, `"terminal"`, on a real `.shell` pane.
    ///
    /// Production edit that makes it fail: change any of the four, or
    /// give two CLIs the same glyph. **RED at 933e187 (predicted)**: the
    /// Codex arm is `"terminal"`; the Claude and no-pane arms pass. **RED
    /// at the slice 3 stub (predicted)**: the shell arm is `""`, not
    /// `"terminal"`; the other three pass.
    @Test func eachCLIHasItsDecidedKindSymbol() throws {
        let (claude, _) = try makeRunningSession()
        try #require(claude.cli == .claude, "fixture premise: the running fixture is a Claude pane")
        #expect(PaneHeaderModel.make(session: claude, title: nil).kindSymbol == "asterisk")

        let codex = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            cli: .codex,
            locator: Self.succeedingLocator()
        )
        try #require(codex.cli == .codex, "fixture premise: a Codex pane")
        #expect(PaneHeaderModel.make(session: codex, title: nil).kindSymbol == "hexagon")

        let shell = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            cli: .shell,
            locator: Self.succeedingLocator()
        )
        try #require(shell.cli == .shell, "fixture premise: a terminal pane")
        #expect(PaneHeaderModel.make(session: shell, title: nil).kindSymbol == "terminal")

        #expect(PaneHeaderModel.make(session: nil, title: nil).kindSymbol == "questionmark.square")
    }

    /// **Hermes row U-5.** A Hermes pane's header glyph is `"paperplane"`
    /// (Q3) and is spoken as "Hermes Agent". The Codex pane built the same
    /// way is the paired control: its glyph and label are different.
    ///
    /// Production edit that makes this fail: give `.hermes` another glyph
    /// in `CLIKind.kindSymbol`, or have `PaneHeaderModel.make` map an
    /// unknown CLI to a fixed glyph. **Predicted RED**: `"STUB"` for both.
    @Test func aHermesPaneShowsThePaperplaneGlyph() throws {
        let hermes = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            cli: .hermes,
            locator: Self.succeedingLocator()
        )
        try #require(hermes.cli == .hermes, "fixture premise: a Hermes pane")
        let model = PaneHeaderModel.make(session: hermes, title: nil)
        #expect(model.kindSymbol == "paperplane")
        #expect(model.kindAccessibilityLabel == "Hermes Agent")

        let codex = try PaneSession(
            identity: PaneIdentity(folderPath: PerWindowWorkspaceFixture.makeTempDirectory()),
            port: FakeChildProcessPort(),
            spawnPermitted: true,
            cli: .codex,
            locator: Self.succeedingLocator()
        )
        #expect(PaneHeaderModel.make(session: codex, title: nil).kindSymbol == "hexagon", "paired control: a Codex pane keeps its own glyph")
    }
}
