import Foundation
import Testing
@testable import KlassTerm

/// Peer draft stall, session half: how `PaneSession.sendFromKeyboard`
/// feeds the draft clock (`draftKeystrokeAt`) and the keystroke counter
/// (`keystrokeCount`), beside the existing quiet-period clock
/// (`lastKeystrokeAt`).
///
/// Each session is built directly over a `FakeChildProcessPort` with
/// spawning off, the same construction
/// `PeerReleaseGateTests.onlyAKeystrokeStampsLastKeystrokeAt` uses, so the
/// keystroke path runs exactly as the terminal view's delegate drives it.
/// Expected values are read back from `lastKeystrokeAt` (a different
/// property from the one under test) or are literals.
@MainActor
@Suite("Composer draft clock and keystroke counter on the session")
struct ComposerDraftSessionTests {

    private func session(_ cli: CLIKind) -> PaneSession {
        PaneSession(identity: PaneIdentity(folderPath: TestScratch.root.path), port: FakeChildProcessPort(), spawnPermitted: false, cli: cli)
    }

    private func port(_ session: PaneSession) throws -> FakeChildProcessPort {
        try #require(session.port as? FakeChildProcessPort, "premise: the session holds the fake port")
    }

    // MARK: - R12

    /// **Row R12.** On a Claude pane an Esc stamps the draft clock with the
    /// same instant as `lastKeystrokeAt`; a Return after it moves
    /// `lastKeystrokeAt` (the quiet period) but leaves the draft clock at
    /// the Esc's instant, so the Esc still reads as a draft.
    ///
    /// Production edit that makes this fail: stamp the draft clock on every
    /// keystroke (the Return moves it); clear it on `.submit`; take two
    /// separate `Date()` reads for the two clocks.
    @Test func escThenReturnKeepsTheEscAsTheDraft() throws {
        let bert = session(.claude)
        bert.sendFromKeyboard([0x1b])
        let afterEsc = try #require(bert.lastKeystrokeAt, "premise: the Esc stamped lastKeystrokeAt")
        let draftAtEsc = bert.draftKeystrokeAt
        #expect(draftAtEsc == afterEsc, "the Esc is a draft keystroke, stamped with the keystroke's own instant")
        bert.sendFromKeyboard([0x0d])
        let afterReturn = try #require(bert.lastKeystrokeAt, "premise: the Return stamped lastKeystrokeAt")
        #expect(afterReturn >= afterEsc, "positive: the Return reached the keystroke path")
        #expect(bert.draftKeystrokeAt == afterEsc, "the Return does not move the draft clock")
        #expect(try port(bert).sentData == [[0x1b], [0x0d]], "positive: both keys were written to the child")
    }

    // MARK: - R31

    /// **Row R31.** A fresh Claude session; one Return. `lastKeystrokeAt` is
    /// set, the draft clock stays `nil`, and the counter reads 1 (0 + 1).
    ///
    /// Production edit that makes this fail: stamp the draft clock for a
    /// Return; forget to increment the counter; start the counter at
    /// anything but 0.
    @Test func aClaudeReturnStampsOnlyTheQuietClock() throws {
        let bert = session(.claude)
        #expect(bert.lastKeystrokeAt == nil, "premise: never typed")
        bert.sendFromKeyboard([0x0d])
        #expect(bert.lastKeystrokeAt != nil, "positive: the keystroke was seen")
        #expect(bert.draftKeystrokeAt == nil)
        #expect(bert.keystrokeCount == 1)
        #expect(try port(bert).sentData == [[0x0d]])
    }

    // MARK: - R32

    /// **Row R32.** A Codex Return stamps the draft clock with exactly the
    /// `lastKeystrokeAt` instant (one `Date()` read for both).
    ///
    /// Production edit that makes this fail: exempt Return for every CLI;
    /// take a second `Date()` for the draft clock.
    @Test func aCodexReturnStampsTheDraftClock() throws {
        let codex = session(.codex)
        codex.sendFromKeyboard([0x0d])
        let stamped = try #require(codex.lastKeystrokeAt, "premise: the Return stamped lastKeystrokeAt")
        #expect(codex.draftKeystrokeAt == stamped)
    }

    // MARK: - R94

    /// **Row R94.** The counter starts at 0; a programmatic write and an
    /// emulator report do not count (still 0); three keyboard slices make 3
    /// (0 + 3). The port records all five writes (1 + 1 + 3), so each send
    /// really ran.
    ///
    /// Production edit that makes this fail: count in
    /// `sendProgrammatically` or `sendEmulatorReport` (a nudge would cancel
    /// its own CR); never count; count only draft keystrokes.
    @Test func onlyKeyboardSlicesAreCounted() throws {
        let bert = session(.claude)
        #expect(bert.keystrokeCount == 0)
        bert.sendProgrammatically([0x61])
        bert.sendEmulatorReport([0x1b, 0x5b, 0x49])
        #expect(bert.keystrokeCount == 0, "a programmatic write and an emulator report are not keystrokes")
        bert.sendFromKeyboard([0x61])
        bert.sendFromKeyboard([0x0d])
        bert.sendFromKeyboard([0x1b, 0x5b, 0x5a])
        #expect(bert.keystrokeCount == 3)
        #expect(try port(bert).sentData.count == 5, "positive: all five writes reached the port")
    }

    // MARK: - R95

    /// **Row R95.** A Shift-Tab split across two slices (`ESC`, then
    /// `[ Z`) is two draft keystrokes: after the second slice the draft
    /// clock equals `lastKeystrokeAt`.
    ///
    /// Production edit that makes this fail: buffer slices and classify the
    /// joined sequence; suffix-match `[ Z` as Shift-Tab.
    @Test func aSplitShiftTabIsADraft() throws {
        let bert = session(.claude)
        bert.sendFromKeyboard([0x1b])
        bert.sendFromKeyboard([0x5b, 0x5a])
        let stamped = try #require(bert.lastKeystrokeAt, "premise: the slices stamped lastKeystrokeAt")
        #expect(bert.draftKeystrokeAt == stamped)
        #expect(try port(bert).sentData == [[0x1b], [0x5b, 0x5a]], "positive: both halves reached the child")
    }
}
