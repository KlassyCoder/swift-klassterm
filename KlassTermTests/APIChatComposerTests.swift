import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Pure tests for the API chat composer: the Cmd+Return key policy, the
/// draft submittability check, the consent-confirmation marker, the
/// composer height metrics, and the transcript scroll revision.
///
/// Expected values are literals. Key codes come from Carbon's
/// `kVK_Return` (0x24 = 36) and `kVK_ANSI_KeypadEnter` (0x4C = 76).
/// Heights use min = 3L + 2i, max = 8L + 2i, result = clamp(content + 2i,
/// min, max), with the arithmetic written beside each literal.
@MainActor
@Suite("API chat composer")
struct APIChatComposerTests {
    // MARK: - Fixtures

    private static let returnKey: UInt16 = 36       // kVK_Return 0x24
    private static let keypadEnterKey: UInt16 = 76  // kVK_ANSI_KeypadEnter 0x4C
    private static let letterAKey: UInt16 = 0       // kVK_ANSI_A 0x00

    private static func consent() -> APIChatDestinationConsent {
        APIChatDestinationConsent(
            id: UUID(),
            origin: APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443),
            payloadClass: .conversationHistoryAndConfiguredCredential
        )
    }

    private static func key(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags, marked: Bool = false) -> APIChatComposerKeyAction {
        APIChatComposerKeyPolicy.action(keyCode: keyCode, modifierFlags: flags, hasMarkedText: marked)
    }

    private static func height(_ content: CGFloat, lineHeight: CGFloat, inset: CGFloat) -> CGFloat {
        APIChatComposerMetrics.height(contentHeight: content, lineHeight: lineHeight, verticalInset: inset)
    }

    /// Modifier combinations on Return that are not exactly Command.
    nonisolated enum NonCommandChord: CaseIterable, Sendable, CustomTestStringConvertible {
        case plain
        case shift
        case option
        case control
        case commandShift
        case controlCommand
        case commandOption

        var flags: NSEvent.ModifierFlags {
            switch self {
            case .plain: []
            case .shift: [.shift]
            case .option: [.option]
            case .control: [.control]
            case .commandShift: [.command, .shift]
            case .controlCommand: [.control, .command]
            case .commandOption: [.command, .option]
            }
        }

        var testDescription: String { "\(self)" }
    }

    /// Command plus bits outside shift, control, option, and command.
    nonisolated enum CommandWithIgnoredBits: CaseIterable, Sendable, CustomTestStringConvertible {
        case returnWithCapsLock
        case returnWithLeftCommandDeviceBit
        case keypadEnterWithNumericPadAndFunction
        case keypadEnterWithCapsLockAndNumericPad

        var keyCode: UInt16 {
            switch self {
            case .returnWithCapsLock, .returnWithLeftCommandDeviceBit: 36
            case .keypadEnterWithNumericPadAndFunction, .keypadEnterWithCapsLockAndNumericPad: 76
            }
        }

        var flags: NSEvent.ModifierFlags {
            switch self {
            case .returnWithCapsLock: [.command, .capsLock]
            // 0x8 is NX_DEVICELCMDKEYMASK, the device-dependent left-Command
            // bit real Cmd+Return events carry below the device-independent mask.
            case .returnWithLeftCommandDeviceBit: NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x8)
            case .keypadEnterWithNumericPadAndFunction: [.command, .numericPad, .function]
            case .keypadEnterWithCapsLockAndNumericPad: [.command, .capsLock, .numericPad]
            }
        }

        var testDescription: String { "\(self)" }
    }

    // MARK: - Key policy (A2-A6)

    /// A2 and the A1 policy half. Production edit that makes this fail:
    /// recognise only keyCode 36 (dropping keypad Enter 76), or return
    /// `.passThrough` for exactly-Command Return. Also pins the declared key
    /// code constants to the Carbon values.
    @Test func commandReturnAndCommandKeypadEnterSubmit() {
        #expect(APIChatComposerKeyPolicy.returnKeyCode == 36)
        #expect(APIChatComposerKeyPolicy.keypadEnterKeyCode == 76)
        #expect(Self.key(Self.returnKey, [.command]) == .submit)
        #expect(Self.key(Self.keypadEnterKey, [.command]) == .submit)
    }

    /// A3. Production edit that makes this fail: submit on plain Return (no
    /// modifiers), which would steal newline entry; or stop submitting on
    /// Cmd+Return (the paired positive on the same key).
    @Test func plainReturnPassesThroughWhileCommandReturnSubmits() {
        #expect(Self.key(Self.returnKey, []) == .passThrough)
        #expect(Self.key(Self.keypadEnterKey, []) == .passThrough)
        #expect(Self.key(Self.returnKey, [.command]) == .submit)
    }

    /// A4. Production edit that makes this fail: test `contains(.command)`
    /// instead of exact equality with `.command` after masking, so
    /// Cmd+Shift, Ctrl+Cmd, or Cmd+Option Return would submit; or treat
    /// Shift, Option, or Control Return as the chord. Each arm also asserts
    /// the exactly-Command chord on the same key submits, so the arm cannot
    /// pass on a policy that never submits.
    @Test(arguments: NonCommandChord.allCases)
    func onlyExactlyCommandReturnSubmits(chord: NonCommandChord) {
        #expect(Self.key(Self.returnKey, chord.flags) == .passThrough)
        #expect(Self.key(Self.keypadEnterKey, chord.flags) == .passThrough)
        #expect(Self.key(Self.returnKey, [.command]) == .submit)
    }

    /// A4 (key half). Production edit that makes this fail: ignore the key
    /// code and submit on any Command chord, so Cmd+A (select all) would
    /// send. Paired positive: Cmd+Return submits.
    @Test func commandWithAnotherKeyPassesThrough() {
        #expect(Self.key(Self.letterAKey, [.command]) == .passThrough)
        #expect(Self.key(Self.returnKey, [.command]) == .submit)
    }

    /// A5. Production edit that makes this fail: compare the raw modifier
    /// flags (or the device-independent mask) with `.command` instead of
    /// masking to shift, control, option, and command first, so Caps Lock,
    /// `.numericPad`, `.function`, or the device-dependent left-Command bit
    /// would block the submit.
    @Test(arguments: CommandWithIgnoredBits.allCases)
    func commandChordSubmitsDespiteBitsOutsideTheComparedMask(chord: CommandWithIgnoredBits) {
        #expect(Self.key(chord.keyCode, chord.flags) == .submit)
    }

    /// A6 (SP5). Production edit that makes this fail: drop the
    /// `hasMarkedText` input, so Cmd+Return during IME composition submits
    /// with the uncommitted marked text missing. Paired positive: the same
    /// chord with no marked text submits, for both Return and keypad Enter.
    @Test func commandReturnDuringMarkedTextPassesThrough() {
        #expect(Self.key(Self.returnKey, [.command], marked: true) == .passThrough)
        #expect(Self.key(Self.keypadEnterKey, [.command], marked: true) == .passThrough)
        #expect(Self.key(Self.returnKey, [.command], marked: false) == .submit)
        #expect(Self.key(Self.keypadEnterKey, [.command], marked: false) == .submit)
    }

    /// A17 (Amendment 1, 3.2). Production edit that makes this fail: submit
    /// on a key repeat (holding Cmd+Return sends twice), pass a repeat
    /// through (inserting a newline), check `isARepeat` before the marked
    /// text check (a held chord during IME composition would be swallowed),
    /// or consume a repeated plain Return. Paired positive: the same chord
    /// without the repeat flag submits.
    @Test func repeatedCommandReturnIsConsumed() {
        #expect(APIChatComposerKeyPolicy.action(keyCode: Self.returnKey, modifierFlags: [.command], hasMarkedText: false, isARepeat: true) == .consume)
        #expect(APIChatComposerKeyPolicy.action(keyCode: Self.keypadEnterKey, modifierFlags: [.command], hasMarkedText: false, isARepeat: true) == .consume)
        #expect(APIChatComposerKeyPolicy.action(keyCode: Self.returnKey, modifierFlags: [.command], hasMarkedText: true, isARepeat: true) == .passThrough)
        #expect(APIChatComposerKeyPolicy.action(keyCode: Self.returnKey, modifierFlags: [], hasMarkedText: false, isARepeat: true) == .passThrough)
        #expect(APIChatComposerKeyPolicy.action(keyCode: Self.returnKey, modifierFlags: [.command], hasMarkedText: false, isARepeat: false) == .submit)
    }

    // MARK: - Submittability (A7)

    /// A7. Production edit that makes this fail: check `isEmpty` without
    /// trimming whitespace and newlines (so a whitespace-only draft is sent),
    /// or trim the text so non-whitespace text is refused. The permit arms
    /// prove the refusals are about the trimmed content.
    @Test func onlyTextWithNonWhitespaceContentIsSubmittable() {
        #expect(APIChatComposerState.isSubmittable("") == false)
        #expect(APIChatComposerState.isSubmittable("   ") == false)
        #expect(APIChatComposerState.isSubmittable(" \n\t\r\n ") == false)
        #expect(APIChatComposerState.isSubmittable("hello") == true)
        #expect(APIChatComposerState.isSubmittable("  hi  \n") == true)
        #expect(APIChatComposerState.isSubmittable("\n.\n") == true)
    }

    /// A18 (Amendment 1, 3.7). The cap is the UTF-8 byte count, 262,144
    /// (`APIChatLimits.userMessageBytes`, verified at the premise).
    /// Production edit that makes this fail: count characters or UTF-16
    /// units instead of UTF-8 bytes (87,382 "€" are 87,382 characters but
    /// 3 * 87,382 = 262,146 bytes), use `>=` (refusing exactly the cap), or
    /// fold the check into `isSubmittable`.
    @Test func messageLimitIsTheUTF8ByteCap() throws {
        try #require(APIChatLimits.userMessageBytes == 262_144)
        let atCap = String(repeating: "a", count: 262_144)
        let overCap = String(repeating: "a", count: 262_145)
        let euroOver = String(repeating: "\u{20AC}", count: 87_382)
        let euroUnder = String(repeating: "\u{20AC}", count: 87_381)
        try #require(atCap.utf8.count == 262_144)
        try #require(overCap.utf8.count == 262_145)
        try #require(euroOver.utf8.count == 262_146)   // 3 * 87,382
        try #require(euroUnder.utf8.count == 262_143)  // 3 * 87,381
        try #require(euroOver.count == 87_382)

        #expect(APIChatComposerState.exceedsMessageLimit(atCap) == false)
        #expect(APIChatComposerState.exceedsMessageLimit(overCap) == true)
        #expect(APIChatComposerState.exceedsMessageLimit(euroOver) == true)
        #expect(APIChatComposerState.exceedsMessageLimit(euroUnder) == false)
        #expect(APIChatComposerState.exceedsMessageLimit("") == false)
    }

    // MARK: - Consent confirmation marker (B2, B3, B6, B7)

    /// Amendment 1, 3.1: the draft locks while a Send consent is pending or
    /// confirming, so the visible draft is what will be sent; a Retry
    /// consent never locks the unrelated draft. Production edit that makes
    /// this fail: lock for Retry markers, unlock on `beginConsentConfirmation`,
    /// stay locked after the confirmation result or after `synchronize(nil)`
    /// drops a pending Send marker, or lock with no marker at all.
    @Test func sendMarkersLockTheDraftButRetryMarkersDoNot() {
        let none = APIChatComposerState(text: "draft")
        #expect(none.locksDraftForPendingSend == false)

        let sendConsent = Self.consent()
        var send = APIChatComposerState(text: "send draft")
        send.applySendRequest(capturedText: "send draft", result: .consentRequired(sendConsent))
        #expect(send.pendingConsentID == sendConsent.id)
        #expect(send.locksDraftForPendingSend == true)
        let start = send.beginConsentConfirmation(id: sendConsent.id)
        #expect(start == .begin)
        #expect(send.locksDraftForPendingSend == true)
        send.applyConsentConfirmation(id: sendConsent.id, result: .started)
        #expect(send.locksDraftForPendingSend == false)

        let retryConsent = Self.consent()
        var retry = APIChatComposerState(text: "retry draft")
        retry.applyRetryRequest(result: .consentRequired(retryConsent))
        #expect(retry.pendingConsentID == retryConsent.id)
        #expect(retry.locksDraftForPendingSend == false)

        let droppedConsent = Self.consent()
        var dropped = APIChatComposerState(text: "dropped draft")
        dropped.applySendRequest(capturedText: "dropped draft", result: .consentRequired(droppedConsent))
        dropped.synchronize(activeConsentID: nil)
        #expect(dropped.pendingConsentID == nil)
        #expect(dropped.locksDraftForPendingSend == false)
    }

    /// B3 permit and state baseline. Production edit that makes this fail:
    /// report a fresh or merely pending composer as confirming (which would
    /// disable the consent buttons before any click), or refuse to begin when
    /// no marker matches (the session is authoritative; nothing clears).
    @Test func beginWithoutAMatchingMarkerReturnsBeginAndChangesNothing() {
        var fresh = APIChatComposerState(text: "draft")
        #expect(fresh.isConfirmingConsent == false)
        let start1 = fresh.beginConsentConfirmation(id: UUID())
        #expect(start1 == .begin)
        #expect(fresh.isConfirmingConsent == false)
        #expect(fresh.pendingConsentID == nil)
        #expect(fresh.text == "draft")

        let consent = Self.consent()
        var pending = APIChatComposerState(text: "pending draft")
        pending.applySendRequest(capturedText: "pending draft", result: .consentRequired(consent))
        #expect(pending.pendingConsentID == consent.id)
        #expect(pending.isConfirmingConsent == false)
    }

    /// B3. Production edit that makes this fail: let a second
    /// `beginConsentConfirmation` for an already-confirming marker return
    /// `.begin` (a double-clicked Allow would start a second Task whose
    /// immediate `.refused` clears the marker), or fail to clear the draft
    /// when the first confirmation returns `.started`.
    @Test func secondBeginWhileConfirmingIsAlreadyInFlightAndFirstStartedClears() throws {
        let consent = Self.consent()
        var composer = APIChatComposerState(text: "captured")
        composer.applySendRequest(capturedText: "captured", result: .consentRequired(consent))
        try #require(composer.pendingConsentID == consent.id)

        let start2 = composer.beginConsentConfirmation(id: consent.id)
        try #require(start2 == .begin)
        #expect(composer.isConfirmingConsent == true)
        let start3 = composer.beginConsentConfirmation(id: consent.id)
        #expect(start3 == .alreadyInFlight)
        #expect(composer.isConfirmingConsent == true)
        #expect(composer.pendingConsentID == consent.id)

        composer.applyConsentConfirmation(id: consent.id, result: .started)
        #expect(composer.text == "")
        #expect(composer.pendingConsentID == nil)
        #expect(composer.isConfirmingConsent == false)
    }

    /// B2. Production edit that makes this fail: have
    /// `applyConsentConfirmation` or `applyConsentDecline` ignore a marker in
    /// the confirming state (leaving the consent buttons disabled forever),
    /// or clear the draft on a refusal or decline.
    @Test func refusedOrDeclinedConfirmationClearsTheConfirmingMarkerAndKeepsTheDraft() throws {
        let refusedConsent = Self.consent()
        var refused = APIChatComposerState(text: "refused draft")
        refused.applySendRequest(capturedText: "refused draft", result: .consentRequired(refusedConsent))
        let start4 = refused.beginConsentConfirmation(id: refusedConsent.id)
        try #require(start4 == .begin)
        try #require(refused.isConfirmingConsent)
        refused.applyConsentConfirmation(id: refusedConsent.id, result: .refused)
        #expect(refused.text == "refused draft")
        #expect(refused.pendingConsentID == nil)
        #expect(refused.isConfirmingConsent == false)

        let declinedConsent = Self.consent()
        var declined = APIChatComposerState(text: "declined draft")
        declined.applySendRequest(capturedText: "declined draft", result: .consentRequired(declinedConsent))
        let start5 = declined.beginConsentConfirmation(id: declinedConsent.id)
        try #require(start5 == .begin)
        try #require(declined.isConfirmingConsent)
        declined.applyConsentDecline(id: declinedConsent.id)
        #expect(declined.text == "declined draft")
        #expect(declined.pendingConsentID == nil)
        #expect(declined.isConfirmingConsent == false)
    }

    /// B6 and the pure half of SP7. Production edit that makes this fail:
    /// make `synchronize` keep pending (not confirming) markers when the
    /// consent is withdrawn (the pending arm), or make it drop confirming
    /// markers when the consent clears at confirm start (the confirming arm,
    /// which is the item 2 defect: the started send would leave its draft).
    @Test func synchronizeDropsPendingMarkersButKeepsConfirmingMarkers() throws {
        let pendingConsent = Self.consent()
        var pending = APIChatComposerState(text: "pending draft")
        pending.applySendRequest(capturedText: "pending draft", result: .consentRequired(pendingConsent))
        #expect(pending.pendingConsentID == pendingConsent.id)
        #expect(pending.isConfirmingConsent == false)
        pending.synchronize(activeConsentID: nil)
        #expect(pending.pendingConsentID == nil)
        pending.applyConsentConfirmation(id: pendingConsent.id, result: .started)
        #expect(pending.text == "pending draft")

        let confirmingConsent = Self.consent()
        var confirming = APIChatComposerState(text: "confirming draft")
        confirming.applySendRequest(capturedText: "confirming draft", result: .consentRequired(confirmingConsent))
        let start6 = confirming.beginConsentConfirmation(id: confirmingConsent.id)
        try #require(start6 == .begin)
        confirming.synchronize(activeConsentID: nil)
        #expect(confirming.pendingConsentID == confirmingConsent.id)
        #expect(confirming.isConfirmingConsent == true)
        confirming.synchronize(activeConsentID: UUID())
        #expect(confirming.pendingConsentID == confirmingConsent.id)
        confirming.applyConsentConfirmation(id: confirmingConsent.id, result: .started)
        #expect(confirming.text == "")
        #expect(confirming.pendingConsentID == nil)
    }

    /// B7. Production edit that makes this fail: let a confirming Retry
    /// marker clear the composer draft on `.started` (Retry never owns the
    /// draft). Paired positive: a confirming Send marker with the same text
    /// does clear, so the Retry arm's kept text is discriminating.
    @Test func confirmingRetryStartedKeepsTheDraftWhileConfirmingSendClears() throws {
        let retryConsent = Self.consent()
        var retry = APIChatComposerState(text: "same text")
        retry.applyRetryRequest(result: .consentRequired(retryConsent))
        try #require(retry.pendingConsentID == retryConsent.id)
        let start7 = retry.beginConsentConfirmation(id: retryConsent.id)
        try #require(start7 == .begin)
        #expect(retry.isConfirmingConsent == true)
        retry.applyConsentConfirmation(id: retryConsent.id, result: .started)
        #expect(retry.text == "same text")
        #expect(retry.pendingConsentID == nil)
        #expect(retry.isConfirmingConsent == false)

        let sendConsent = Self.consent()
        var send = APIChatComposerState(text: "same text")
        send.applySendRequest(capturedText: "same text", result: .consentRequired(sendConsent))
        let start8 = send.beginConsentConfirmation(id: sendConsent.id)
        try #require(start8 == .begin)
        send.applyConsentConfirmation(id: sendConsent.id, result: .started)
        #expect(send.text == "")
    }

    // MARK: - Height metrics (C1-C7)

    /// C1. Production edit that makes this fail: drop the 3-line floor or
    /// the inset from it. Expected 3*16 + 2*5 = 58. Also pins the declared
    /// line-count and fallback constants.
    @Test func emptyContentGetsTheThreeLineFloor() {
        #expect(APIChatComposerMetrics.minimumLines == 3)
        #expect(APIChatComposerMetrics.maximumLines == 8)
        #expect(APIChatComposerMetrics.fallbackLineHeight == 17)
        #expect(Self.height(0, lineHeight: 16, inset: 5) == 58)
    }

    /// C2. Production edit that makes this fail: omit the inset from the
    /// content height, or clamp in-range content. Expected 80 + 2*5 = 90,
    /// inside [58, 138].
    @Test func inRangeContentAddsTheInsetOnBothSides() {
        #expect(Self.height(80, lineHeight: 16, inset: 5) == 90)
    }

    /// C3. Production edit that makes this fail: drop the 8-line cap, use 7
    /// or 9 lines, or clamp one point early. Max = 8*16 + 2*5 = 138;
    /// 127 + 10 = 137 (below); 128 + 10 = 138 (at); 129 + 10 = 139 and
    /// 500 + 10 = 510 clamp to 138.
    @Test func contentPastEightLinesClampsAtTheCap() {
        #expect(Self.height(127, lineHeight: 16, inset: 5) == 137)
        #expect(Self.height(128, lineHeight: 16, inset: 5) == 138)
        #expect(Self.height(129, lineHeight: 16, inset: 5) == 138)
        #expect(Self.height(500, lineHeight: 16, inset: 5) == 138)
    }

    /// C4 (with the Amendment 1 rule: NaN and +inf give max; any negative,
    /// including -inf, gives min). Production edit that makes this fail:
    /// pass NaN through the clamp (`min`/`max` with NaN yields an
    /// order-dependent result), return infinity for infinite content, treat
    /// -inf as non-finite and give it the max, or let negative content go
    /// below the floor. NaN and +inf give max 138; -5 + 10 = 5 clamps up to
    /// 58; -inf gives min 58.
    @Test func nonFiniteAndNegativeContentStayInsideTheBounds() {
        #expect(Self.height(.nan, lineHeight: 16, inset: 5) == 138)
        #expect(Self.height(.infinity, lineHeight: 16, inset: 5) == 138)
        #expect(Self.height(-5, lineHeight: 16, inset: 5) == 58)
        #expect(Self.height(-.infinity, lineHeight: 16, inset: 5) == 58)
    }

    /// C5. Production edit that makes this fail: accept a line height
    /// outside (0, 200], so 0 collapses the bounds, NaN poisons them, 201 is
    /// used as is, or `.greatestFiniteMagnitude` overflows 8L to infinity.
    /// Fallback L = 17: min 3*17 + 10 = 61, max 8*17 + 10 = 146, content
    /// 80 + 10 = 90 (L = 201 used as is would give min 3*201 + 10 = 613).
    /// The other arms pin both fallback bounds: 140 + 10 = 150 clamps to
    /// 146, and 0 + 10 clamps up to 61.
    @Test(arguments: [CGFloat(0), .nan, -1, 201, .greatestFiniteMagnitude])
    func invalidLineHeightFallsBackToSeventeen(lineHeight: CGFloat) {
        #expect(Self.height(80, lineHeight: lineHeight, inset: 5) == 90)
        #expect(Self.height(140, lineHeight: lineHeight, inset: 5) == 146)
        #expect(Self.height(0, lineHeight: lineHeight, inset: 5) == 61)
    }

    /// C6. Production edit that makes this fail: reject the inclusive
    /// upper bounds L = 200 or i = 100, or let `.greatestFiniteMagnitude`
    /// content escape the cap. At L = 200, i = 100: min 3*200 + 200 = 800,
    /// max 8*200 + 200 = 1800. 1595 + 200 = 1795; 1601 + 200 = 1801 clamps
    /// to 1800; `.greatestFiniteMagnitude` + 200 clamps to 1800.
    @Test func inclusiveUpperBoundsAndHugeContentStayFinite() {
        #expect(Self.height(1595, lineHeight: 200, inset: 100) == 1795)
        #expect(Self.height(1601, lineHeight: 200, inset: 100) == 1800)
        #expect(Self.height(.greatestFiniteMagnitude, lineHeight: 200, inset: 100) == 1800)
    }

    /// C7. Production edit that makes this fail: accept an inset outside
    /// [0, 100], so -3 shrinks the bounds, 101 is used as is, or NaN
    /// poisons the result. Fallback i = 0 at L = 16: min 48, max 128;
    /// 80 + 0 = 80; 0 + 0 clamps to 48; 200 clamps to 128. Permit: the
    /// inclusive bound i = 0 gives the same 80.
    @Test(arguments: [CGFloat(-3), 101, .nan])
    func invalidInsetFallsBackToZero(inset: CGFloat) {
        #expect(Self.height(80, lineHeight: 16, inset: inset) == 80)
        #expect(Self.height(0, lineHeight: 16, inset: inset) == 48)
        #expect(Self.height(200, lineHeight: 16, inset: inset) == 128)
        #expect(Self.height(80, lineHeight: 16, inset: 0) == 80)
    }

    // MARK: - Transcript revision (C9)

    private static let paneID = PaneID(UUID(uuidString: "6F1D2C3B-0000-4000-8000-000000000001") ?? UUID())

    private static func turn(_ id: UUID, ordinal: Int, state: APIChatTurnState, assistant: String?) -> APIChatTurnRecord {
        APIChatTurnRecord(
            id: id,
            paneId: paneID,
            ordinal: ordinal,
            userText: "user \(ordinal)",
            assistantText: assistant,
            assistantBytes: assistant?.utf8.count,
            state: state,
            providerNameAtSend: "Custom",
            modelAtSend: "model",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            completedAt: nil
        )
    }

    private static let firstID = UUID(uuidString: "6F1D2C3B-0000-4000-8000-0000000000A1") ?? UUID()
    private static let secondID = UUID(uuidString: "6F1D2C3B-0000-4000-8000-0000000000A2") ?? UUID()

    /// C9 (append). Production edit that makes this fail: derive the
    /// revision from something that does not change when a turn is appended
    /// (so the transcript does not scroll to a new turn), or from a value
    /// that differs between two equal transcripts (so it scrolls on every
    /// render). Premise: the fixture ids are distinct, so the append is real.
    @Test func revisionChangesWhenATurnIsAppendedAndIsStableOtherwise() throws {
        try #require(Self.firstID != Self.secondID)
        let one = [Self.turn(Self.firstID, ordinal: 0, state: .complete, assistant: "reply")]
        let two = one + [Self.turn(Self.secondID, ordinal: 1, state: .pending, assistant: nil)]
        try #require(one.count == 1 && two.count == 2)

        #expect(APIChatTranscriptRevision.make(turns: []) != APIChatTranscriptRevision.make(turns: one))
        #expect(APIChatTranscriptRevision.make(turns: one) != APIChatTranscriptRevision.make(turns: two))
        #expect(APIChatTranscriptRevision.make(turns: []) == APIChatTranscriptRevision.make(turns: []))
        #expect(APIChatTranscriptRevision.make(turns: two) == APIChatTranscriptRevision.make(turns: two))
        let rebuilt = [
            Self.turn(Self.firstID, ordinal: 0, state: .complete, assistant: "reply"),
            Self.turn(Self.secondID, ordinal: 1, state: .pending, assistant: nil),
        ]
        #expect(rebuilt == two)
        #expect(APIChatTranscriptRevision.make(turns: rebuilt) == APIChatTranscriptRevision.make(turns: two))
    }

    /// C9 (state). Production edit that makes this fail: leave the last
    /// turn's state out of the revision, so a pending turn that fails (no
    /// assistant text, same count) does not scroll its failure row into
    /// view. Premise: only the state differs between the two transcripts.
    @Test func revisionChangesWhenTheLastTurnChangesStateOnly() throws {
        let pending = [Self.turn(Self.firstID, ordinal: 0, state: .pending, assistant: nil)]
        var failed = pending
        let last = try #require(failed.indices.last)
        failed[last].state = .failed
        try #require(failed[last].assistantText == pending[last].assistantText)
        try #require(failed[last].id == pending[last].id)
        try #require(failed != pending)

        #expect(APIChatTranscriptRevision.make(turns: pending) != APIChatTranscriptRevision.make(turns: failed))
        #expect(APIChatTranscriptRevision.make(turns: failed) == APIChatTranscriptRevision.make(turns: failed))
    }

    /// C9 (assistant text). Production edit that makes this fail: leave the
    /// last turn's assistant text (and byte count) out of the revision, so
    /// a reply that changes with the state already `.complete` does not
    /// scroll. Premise: only the assistant text and bytes differ.
    @Test func revisionChangesWhenTheLastTurnAssistantTextChangesOnly() throws {
        let short = [
            Self.turn(Self.secondID, ordinal: 0, state: .complete, assistant: "a"),
            Self.turn(Self.firstID, ordinal: 1, state: .complete, assistant: "short"),
        ]
        var long = short
        let last = try #require(long.indices.last)
        long[last].assistantText = "a much longer reply"
        long[last].assistantBytes = "a much longer reply".utf8.count
        try #require(long[last].state == short[last].state)
        try #require(long[last].id == short[last].id)
        try #require(long.count == short.count)

        #expect(APIChatTranscriptRevision.make(turns: short) != APIChatTranscriptRevision.make(turns: long))
        #expect(APIChatTranscriptRevision.make(turns: long) == APIChatTranscriptRevision.make(turns: long))
    }
}
