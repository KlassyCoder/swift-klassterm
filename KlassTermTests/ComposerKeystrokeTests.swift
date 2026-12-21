import Foundation
import Testing
@testable import KlassTerm

/// Peer draft stall, pure half: `ComposerKeystroke` (which keystroke slices
/// can leave unsent text in a Claude composer) and `PeerAutoDeliverRetry`
/// with `PeerMessageLimits.autoDeliverRetryDelays` (the bounded retry
/// policy).
///
/// Every input is a literal byte array written out here, never produced by
/// the classifier or by SwiftTerm. The four exempt forms are the encodings
/// SwiftTerm sends: a lone Return is legacy `0x0d`, or `ESC [ 1 3 u` under
/// the kitty "report all keys" flag; a lone Shift-Tab is legacy `ESC [ Z`,
/// or `ESC [ 9 ; 2 u` once any kitty flag is on (shift is bit 1, and the
/// modifier field is bits + 1 = 2). Everything else is a draft keystroke.
@Suite("Composer keystroke classification and retry policy")
struct ComposerKeystrokeTests {

    /// One named slice and the kind the classifier must return for it.
    struct KeyCase: Sendable, CustomTestStringConvertible {
        let name: String
        let bytes: [UInt8]
        let expected: ComposerKeystroke.Kind
        var testDescription: String { name }
    }

    /// Legacy Return.
    static let cr: [UInt8] = [0x0d]
    /// Legacy Shift-Tab, `ESC [ Z`.
    static let st: [UInt8] = [0x1b, 0x5b, 0x5a]
    /// Kitty Return, `ESC [ 1 3 u`.
    static let crk: [UInt8] = [0x1b, 0x5b, 0x31, 0x33, 0x75]
    /// Kitty Shift-Tab, `ESC [ 9 ; 2 u`.
    static let stk: [UInt8] = [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75]

    // MARK: - R1

    /// **Row R1.** A lone Return classifies `.submit`, and on a Claude pane
    /// it is not a draft keystroke.
    ///
    /// Production edit that makes this fail: drop `[0x0d]` from the
    /// `.submit` forms (every Return then reads as a possible draft and the
    /// stall returns).
    @Test func aLoneReturnSubmits() {
        #expect(ComposerKeystroke.classify(Self.cr[...]) == .submit)
        #expect(ComposerKeystroke.isDraft(Self.cr[...], cli: .claude) == false)
    }

    // MARK: - R2, R3

    /// **Rows R2 and R3.** A lone Esc (`0x1b`) and a lone Ctrl-C (`0x03`)
    /// are draft keystrokes (Esc Esc can restore an old prompt, and the
    /// interrupt trigger is deferred).
    ///
    /// Production edit that makes this fail: recognise `0x1b` or `0x03` as a
    /// non-draft kind.
    @Test(arguments: [
        KeyCase(name: "Esc 0x1b", bytes: [0x1b], expected: .draft),
        KeyCase(name: "Ctrl-C 0x03", bytes: [0x03], expected: .draft),
    ])
    func escAndCtrlCAreDrafts(_ key: KeyCase) {
        #expect(ComposerKeystroke.classify(key.bytes[...]) == key.expected)
        #expect(ComposerKeystroke.isDraft(key.bytes[...], cli: .claude) == true)
    }

    // MARK: - R4

    /// **Row R4.** Legacy Shift-Tab `ESC [ Z` classifies `.modeToggle` and
    /// is not a draft keystroke on a Claude pane.
    ///
    /// Production edit that makes this fail: drop `ESC [ Z` from the
    /// `.modeToggle` forms.
    @Test func legacyShiftTabTogglesTheMode() {
        #expect(ComposerKeystroke.classify(Self.st[...]) == .modeToggle)
        #expect(ComposerKeystroke.isDraft(Self.st[...], cli: .claude) == false)
    }

    // MARK: - R5

    /// **Row R5.** The kitty forms: Return `ESC[13u` is `.submit`, Shift-Tab
    /// `ESC[9;2u` is `.modeToggle`, and every other kitty form is a draft:
    /// Esc `ESC[27u`, Ctrl-C `ESC[99;5u` (Ctrl is bit 4, field 5), Caps
    /// Lock Return `ESC[13;65u` (Caps Lock is bit 64, field 65), Caps Lock
    /// Shift-Tab `ESC[9;66u` (64 + 1 + 1), Shift-Return `ESC[13;2u`, and a
    /// Return release event `ESC[13;1:3u`.
    ///
    /// Production edit that makes this fail: drop either kitty exempt form;
    /// a prefix or suffix match (`ESC[13` or `u`) that exempts the Caps
    /// Lock, Shift-Return or release variants; recognising `ESC[27u`.
    @Test(arguments: [
        KeyCase(name: "kitty Return ESC[13u", bytes: [0x1b, 0x5b, 0x31, 0x33, 0x75], expected: .submit),
        KeyCase(name: "kitty Shift-Tab ESC[9;2u", bytes: [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75], expected: .modeToggle),
        KeyCase(name: "kitty Esc ESC[27u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x75], expected: .draft),
        KeyCase(name: "kitty Ctrl-C ESC[99;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x35, 0x75], expected: .draft),
        KeyCase(name: "Caps Lock Return ESC[13;65u", bytes: [0x1b, 0x5b, 0x31, 0x33, 0x3b, 0x36, 0x35, 0x75], expected: .draft),
        KeyCase(name: "Caps Lock Shift-Tab ESC[9;66u", bytes: [0x1b, 0x5b, 0x39, 0x3b, 0x36, 0x36, 0x75], expected: .draft),
        KeyCase(name: "Shift-Return ESC[13;2u", bytes: [0x1b, 0x5b, 0x31, 0x33, 0x3b, 0x32, 0x75], expected: .draft),
        KeyCase(name: "Return release ESC[13;1:3u", bytes: [0x1b, 0x5b, 0x31, 0x33, 0x3b, 0x31, 0x3a, 0x33, 0x75], expected: .draft),
    ])
    func kittyForms(_ key: KeyCase) {
        #expect(ComposerKeystroke.classify(key.bytes[...]) == key.expected)
    }

    // MARK: - R6, R11

    /// **Rows R6 and R11.** A printable letter and Backspace (`0x7f`) are
    /// drafts (typed-then-deleted text stays a draft).
    ///
    /// Production edit that makes this fail: a default arm that returns
    /// `.submit` or `.modeToggle`; exempting Backspace.
    @Test(arguments: [
        KeyCase(name: "letter a", bytes: [0x61], expected: .draft),
        KeyCase(name: "Backspace 0x7f", bytes: [0x7f], expected: .draft),
    ])
    func printableAndBackspaceAreDrafts(_ key: KeyCase) {
        #expect(ComposerKeystroke.classify(key.bytes[...]) == key.expected)
    }

    // MARK: - R7

    /// **Row R7, the parser rule for trailing bytes.** An exempt form
    /// followed by anything is a draft: two Returns, Shift-Tab plus a
    /// letter, kitty Return plus a space, kitty Shift-Tab plus a Return
    /// (seven bytes, past the six-byte bound), Return plus NUL.
    ///
    /// Production edit that makes this fail: a prefix match (`starts(with:)`)
    /// for any exempt form.
    @Test(arguments: [
        KeyCase(name: "CR CR", bytes: [0x0d, 0x0d], expected: .draft),
        KeyCase(name: "ST + a", bytes: [0x1b, 0x5b, 0x5a, 0x61], expected: .draft),
        KeyCase(name: "CRk + space", bytes: [0x1b, 0x5b, 0x31, 0x33, 0x75, 0x20], expected: .draft),
        KeyCase(name: "STk + CR", bytes: [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75, 0x0d], expected: .draft),
        KeyCase(name: "CR NUL", bytes: [0x0d, 0x00], expected: .draft),
    ])
    func trailingBytesMakeADraft(_ key: KeyCase) {
        #expect(ComposerKeystroke.classify(key.bytes[...]) == key.expected)
    }

    // MARK: - R8

    /// **Row R8, leading bytes and odd shapes.** A letter then Return; CR LF;
    /// the empty slice; NUL then Return; Shift-Tab without its ESC;
    /// Alt-Return `ESC CR`; Ctrl-J `0x0a`. All drafts.
    ///
    /// Production edit that makes this fail: a suffix match (`hasSuffix`)
    /// for Return or Shift-Tab; treating LF as Return; an empty slice
    /// classified as anything but a draft. The two `ESC [ Z`-suffixed rows
    /// (4 and 6 bytes, inside the length guard) fail only under a suffix
    /// match of Shift-Tab: `slice.suffix(shiftTab.count).elementsEqual(shiftTab)`
    /// in place of `slice.elementsEqual(shiftTab)` (mutation P03); each reads
    /// `.modeToggle` there instead of `.draft`.
    @Test(arguments: [
        KeyCase(name: "a CR", bytes: [0x61, 0x0d], expected: .draft),
        KeyCase(name: "CR LF", bytes: [0x0d, 0x0a], expected: .draft),
        KeyCase(name: "empty", bytes: [], expected: .draft),
        KeyCase(name: "NUL CR", bytes: [0x00, 0x0d], expected: .draft),
        KeyCase(name: "[ Z without ESC", bytes: [0x5b, 0x5a], expected: .draft),
        KeyCase(name: "Alt-Return ESC CR", bytes: [0x1b, 0x0d], expected: .draft),
        KeyCase(name: "Ctrl-J LF", bytes: [0x0a], expected: .draft),
        KeyCase(name: "a then ESC [ Z (4 bytes, Shift-Tab suffix)", bytes: [0x61, 0x1b, 0x5b, 0x5a], expected: .draft),
        KeyCase(name: "abc then ESC [ Z (6 bytes, Shift-Tab suffix)", bytes: [0x61, 0x62, 0x63, 0x1b, 0x5b, 0x5a], expected: .draft),
    ])
    func leadingBytesAndOddShapesAreDrafts(_ key: KeyCase) {
        #expect(ComposerKeystroke.classify(key.bytes[...]) == key.expected)
    }

    // MARK: - R9, R10

    /// **Rows R9 and R10.** Arrow keys (CSI and SS3 Up, CSI Down) and digits
    /// are drafts: Up recalls history into the composer, and permission
    /// answers by digit stay a recorded residual.
    ///
    /// Production edit that makes this fail: recognising arrows or digits
    /// as dialog answers.
    @Test(arguments: [
        KeyCase(name: "Up CSI", bytes: [0x1b, 0x5b, 0x41], expected: .draft),
        KeyCase(name: "Up SS3", bytes: [0x1b, 0x4f, 0x41], expected: .draft),
        KeyCase(name: "Down CSI", bytes: [0x1b, 0x5b, 0x42], expected: .draft),
        KeyCase(name: "digit 1", bytes: [0x31], expected: .draft),
        KeyCase(name: "digit 2", bytes: [0x32], expected: .draft),
        KeyCase(name: "digit 0", bytes: [0x30], expected: .draft),
    ])
    func arrowsAndDigitsAreDrafts(_ key: KeyCase) {
        #expect(ComposerKeystroke.classify(key.bytes[...]) == key.expected)
    }

    // MARK: - R13

    /// **Row R13.** On Codex and shell panes every keystroke is a draft
    /// keystroke, including the four forms a Claude pane exempts: 4 slices
    /// times 2 CLIs = 8 checks, all `true`. The Claude half of the same
    /// slices is the positive: two of them (`CR`, `ST`) are not drafts
    /// there, so the CLI argument is what decides.
    ///
    /// Production edit that makes this fail: drop the switch on `cli` and
    /// return `classify(slice) == .draft` for every CLI.
    @Test func codexAndShellKeystrokesAreAllDrafts() {
        let exempt = [Self.cr, Self.st, Self.crk, Self.stk]
        for cli in [CLIKind.codex, CLIKind.shell] {
            for bytes in exempt {
                #expect(ComposerKeystroke.isDraft(bytes[...], cli: cli) == true, "a Codex or shell keystroke must stamp the draft clock")
            }
        }
        #expect(ComposerKeystroke.isDraft(Self.cr[...], cli: .claude) == false, "positive: a Claude Return is exempt")
        #expect(ComposerKeystroke.isDraft(Self.st[...], cli: .claude) == false, "positive: a Claude Shift-Tab is exempt")
    }

    // MARK: - R14

    /// **Row R14.** A 100,000-byte slice of `0x61` is a draft (the count is
    /// checked before any comparison, so a huge paste costs one check).
    ///
    /// Production edit that makes this fail: a default that is not
    /// `.draft`; an unbounded scan that treats a long slice specially.
    @Test func aHugeSliceIsADraft() {
        let huge = [UInt8](repeating: 0x61, count: 100_000)
        #expect(huge.count == 100_000, "premise: the slice is 100,000 bytes")
        #expect(ComposerKeystroke.classify(huge[...]) == .draft)
    }

    // MARK: - R48

    /// **Row R48.** Over all ten `PeerReleaseBlock` cases, only `.working`
    /// and `.needsYou` are retryable. `.possibleDraft` and `.nudgeUnsent`
    /// lift only on a human act; `.nudgePending` is excluded so a lost
    /// `UserPromptSubmit` cannot be followed by a second nudge.
    ///
    /// Production edit that makes this fail: `isRetryable(.nudgePending)`
    /// or `isRetryable(.possibleDraft)` true; either transient block false.
    @Test func onlyWorkingAndNeedsYouAreRetryable() throws {
        try #require(PeerReleaseBlock.allCases.count == 10, "premise: the table below covers every block")
        let retryable: Set<PeerReleaseBlock> = [.working, .needsYou]
        for block in PeerReleaseBlock.allCases {
            #expect(PeerAutoDeliverRetry.isRetryable(block) == retryable.contains(block), "\(block)")
        }
    }

    // MARK: - R49

    /// **Row R49.** Attempts 1-5 wait 5, 15, 30, 60 and 120 s (5 + 15 + 30
    /// + 60 + 120 = 230 s in all); attempt 0, 6, -1, `Int.max` and `Int.min`
    /// have no delay; the table holds exactly those five entries.
    ///
    /// Production edit that makes this fail: a zero-based index (attempt 1
    /// reads 15 s); `attempt <= count` off by one (attempt 6 reads a
    /// value or traps); a missing lower bound (attempt 0 or -1 indexes).
    @Test func theRetryDelayTable() {
        let expected: [Int: Duration] = [1: .seconds(5), 2: .seconds(15), 3: .seconds(30), 4: .seconds(60), 5: .seconds(120)]
        for attempt in 1...5 {
            #expect(PeerAutoDeliverRetry.delay(forAttempt: attempt) == expected[attempt], "attempt \(attempt)")
        }
        for attempt in [0, 6, -1, Int.max, Int.min] {
            #expect(PeerAutoDeliverRetry.delay(forAttempt: attempt) == nil, "attempt \(attempt) has no delay")
        }
        #expect(PeerMessageLimits.autoDeliverRetryDelays == [.seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(120)])
        #expect(PeerMessageLimits.autoDeliverRetryDelays.count == 5)
    }
}
