import AppKit
import Foundation
import Observation
import SwiftUI
import Testing
@testable import KlassTerm

/// Hosted AppKit tests for the API chat composer (batch B3h of the API Chat
/// Composer plan, with Amendment 1).
///
/// What these tests prove: the composer's own `NSTextView` subclass, hosted
/// in a real `NSHostingView` inside an offscreen `NSWindow`, handles a
/// synthesized Cmd+Return through its own `performKeyEquivalent(with:)` and
/// `keyDown(with:)` overrides, honours the first-responder guard and IME
/// marked text, writes its SwiftUI bindings, reports its height, recovers
/// on teardown, and keeps each chat session's draft across view swaps.
///
/// What they cannot prove: the `Host` window is never made key and no event
/// goes through `NSApplication.sendEvent` or `NSWindow.sendEvent`, so the
/// app-level dispatch order (menu key equivalents, SwiftUI's own shortcut
/// handling, and anything else that could consume Cmd+Return before the
/// composer sees it) is not exercised. `dispatch(_:to:)` only imitates the
/// order AppKit uses for one view: `performKeyEquivalent` first, then
/// `keyDown` when the equivalent is not handled. A real input method's
/// candidate window is not exercised either; `setMarkedText` stands in for
/// it. Manual checks M1 (Cmd+Return sends in the built app), M2 (Japanese
/// IME with the candidate window open does not send), and M3 (a held chord
/// sends once) cover what this harness cannot.
///
/// Height expectations come from AppKit, not from `APIChatComposerMetrics`:
/// L is `NSLayoutManager().defaultLineHeight(for:)` of the text view's own
/// font (a fresh layout manager, so reading it does not switch the composer
/// off TextKit 2), i is `textContainerInset.height`, min = 3L + 2i and
/// max = 8L + 2i. The tolerance is max(2 pt, 6 percent), which admits a
/// different but reasonable line-height source while still separating 3
/// from 4 lines and 8 from 7 or 9.
@MainActor
@Suite("API chat composer hosted (B3h)", .serialized)
struct APIChatComposerHostedTests {
    private static let returnKey: UInt16 = 36       // kVK_Return 0x24
    private static let customBaseURL = "https://custom.example/v1"

    // MARK: - A1, A3, A6, A10, A16, A17, A20: key handling in the view

    /// Row A1 (standalone half). Production edit that makes this fail:
    /// drop the `performKeyEquivalent(with:)` override, return `false` or
    /// call `super` on `.submit`, call `onSubmit` twice, or insert the
    /// Return before submitting.
    @Test func commandReturnOnTheFirstResponderComposerSubmitsExactlyOnce() async throws {
        let s = try await Self.standalone(text: "hello")
        defer { s.close() }
        let chord = try Self.event(s.host.window, flags: .command)

        let handled = s.textView.performKeyEquivalent(with: chord)

        #expect(handled, "the composer handles its own Cmd+Return")
        #expect(s.box.firstSubmits == 1)
        #expect(!s.textView.string.contains("\n") && !s.textView.string.contains("\r"), "the chord inserted a line break")
    }

    /// Row A1 (full pane half). Production edit that makes this fail: keep
    /// the `TextEditor` composer, wire `onSubmit` to anything but
    /// `session.submitComposer()`, or leave the text view editable while a
    /// send consent is pending (Amendment 1, 3.1: the visible draft must be
    /// what will be sent).
    @Test func commandReturnInTheHostedPaneOffersConsentForTheComposerDraft() async throws {
        let f = Self.paneFixture(baseURL: Self.customBaseURL)
        f.session.composer.text = "hello"
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()
        let textView = try Self.composer(in: host)
        try #require(textView.string == "hello", "premise: the composer shows the session draft")
        try #require(host.window.makeFirstResponder(textView), "premise: the composer accepts first responder")
        try #require(host.window.firstResponder === textView, "premise: the composer is first responder")
        try #require(f.session.pendingDestinationConsent == nil, "premise: no consent before the chord")

        let handled = textView.performKeyEquivalent(with: try Self.event(host.window, flags: .command))
        let offered = await host.waitUntil { f.session.pendingDestinationConsent != nil }

        #expect(handled)
        #expect(offered, "the chord reached requestSend, which offers consent for a custom origin")
        let consent = try #require(f.session.pendingDestinationConsent)
        #expect(consent.origin.host == "custom.example")
        #expect(f.session.composer.pendingConsentID == consent.id, "the composer recorded the pending send marker")
        #expect(f.session.composer.text == "hello", "the draft is kept while consent is pending")
        #expect(textView.string == "hello", "the chord inserted nothing")
        #expect(await f.transport.callCount() == 0, "nothing is sent before consent")
        try await host.settle()
        #expect(!textView.isEditable, "a pending send consent locks the draft")
    }

    /// Row A3. Production edit that makes this fail: submit on plain Return,
    /// swallow plain Return without calling `super` (no newline), or treat
    /// any Return as the chord. The Cmd+Return arm is the paired positive.
    @Test func plainReturnInsertsANewlineAndOnlyCommandReturnSubmits() async throws {
        try Self.requireHarnessInsertsNewlines()
        let s = try await Self.standalone()
        defer { s.close() }

        Self.dispatch(try Self.event(s.host.window, flags: []), to: s.textView)

        #expect(s.textView.string == "\n", "plain Return inserts a newline")
        #expect(s.box.firstSubmits == 0, "plain Return never submits")

        let handled = s.textView.performKeyEquivalent(with: try Self.event(s.host.window, flags: .command))
        #expect(handled)
        #expect(s.box.firstSubmits == 1, "Cmd+Return submits")
        #expect(s.textView.string == "\n", "the chord inserted no second newline")
    }

    /// Row A6 (SP5). Production edit that makes this fail: drop the
    /// `hasMarkedText()` input from the policy call in either override, or
    /// submit first and check marked text after. Unmarking and submitting
    /// is the paired positive.
    @Test func commandReturnDuringMarkedTextDoesNotSubmit() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        Self.mark(s.textView)
        try #require(s.textView.hasMarkedText(), "premise: setMarkedText started a composition")
        let chord = try Self.event(s.host.window, flags: .command)

        let handled = s.textView.performKeyEquivalent(with: chord)

        #expect(!handled, "a chord during composition is left to the input method")
        #expect(s.box.firstSubmits == 0)
        #expect(s.textView.hasMarkedText(), "the composition continues")
        s.textView.keyDown(with: chord)
        #expect(s.box.firstSubmits == 0, "the keyDown fallback also leaves a composition alone")

        s.textView.unmarkText()
        try #require(!s.textView.hasMarkedText(), "premise: the composition ended")
        #expect(s.textView.performKeyEquivalent(with: chord), "permit: the chord works once composition ends")
        #expect(s.box.firstSubmits == 1)
    }

    /// Row A10 (SP6). Production edit that makes this fail: remove the
    /// `window?.firstResponder === self` guard from `performKeyEquivalent`,
    /// so Cmd+Return anywhere in the window (a settings field, the
    /// transcript) submits the draft. Focusing the composer is the positive.
    @Test func commandReturnOnAComposerThatIsNotFirstResponderIsNotHandled() async throws {
        let s = try await Self.standalone(firstResponder: false)
        defer { s.close() }
        try Self.focusOtherField(s)
        let chord = try Self.event(s.host.window, flags: .command)

        let handled = s.textView.performKeyEquivalent(with: chord)

        #expect(!handled)
        #expect(s.box.firstSubmits == 0)
        #expect(s.textView.string.isEmpty, "nothing was inserted into the unfocused composer")

        try #require(s.host.window.makeFirstResponder(s.textView), "premise: the composer accepts focus")
        #expect(s.textView.performKeyEquivalent(with: chord), "permit: the focused composer handles the chord")
        #expect(s.box.firstSubmits == 1)
    }

    /// Row A20. Production edit that makes this fail: drop the explicit
    /// first-responder guard from the `keyDown(with:)` fallback, or drop the
    /// fallback (the positive arm, when `performKeyEquivalent` was skipped,
    /// must still submit).
    @Test func keyDownFallbackSubmitsOnlyForTheFirstResponder() async throws {
        let s = try await Self.standalone(firstResponder: false)
        defer { s.close() }
        try Self.focusOtherField(s)
        let chord = try Self.event(s.host.window, flags: .command)

        s.textView.keyDown(with: chord)
        #expect(s.box.firstSubmits == 0, "keyDown on an unfocused composer never submits")

        try #require(s.host.window.makeFirstResponder(s.textView), "premise: the composer accepts focus")
        s.textView.keyDown(with: chord)
        #expect(s.box.firstSubmits == 1, "permit: the focused composer's keyDown fallback submits")
    }

    /// Row A16. Production edit that makes this fail: assign
    /// `textView.onSubmit` only in `makeNSView` (or capture the first
    /// closure in the coordinator) instead of re-assigning it in every
    /// `updateNSView`, so a chord after a re-render runs a stale closure.
    @Test func chordAfterAReRenderRunsTheLatestSubmitClosure() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let chord = try Self.event(s.host.window, flags: .command)
        #expect(s.textView.performKeyEquivalent(with: chord))
        #expect(s.box.firstSubmits == 1, "the first render's closure runs before the re-render")

        s.box.usesSecondSubmit = true
        try await s.host.settle()
        #expect(s.textView.performKeyEquivalent(with: chord))

        #expect(s.box.secondSubmits == 1, "the re-rendered closure runs")
        #expect(s.box.firstSubmits == 1, "the stale closure does not run again")
    }

    /// Row A17. Production edit that makes this fail: ignore `isARepeat`
    /// (a held chord submits repeatedly), or pass a repeat through to
    /// `super` (it inserts newlines) instead of consuming it, in either
    /// override. Review finding 13 (Codex 31): `dispatch` falls back to
    /// `keyDown` when the key equivalent returns `false`, and that fallback
    /// also consumes a repeat, so the direct `performKeyEquivalent` result is
    /// asserted too. Returning `false` (or calling `super`) for `.consume` in
    /// `performKeyEquivalent` fails that assertion even though the fallback
    /// keeps the submit count and text unchanged.
    @Test func heldCommandReturnSubmitsOnceAndConsumesRepeats() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let first = try Self.event(s.host.window, flags: .command)
        let repeated = try Self.event(s.host.window, flags: .command, isARepeat: true)

        Self.dispatch(first, to: s.textView)
        #expect(s.box.firstSubmits == 1, "the first chord submits")

        #expect(s.textView.performKeyEquivalent(with: repeated), "the key equivalent itself consumes a held repeat, without the keyDown fallback")
        #expect(s.box.firstSubmits == 1, "the consumed repeat did not submit")
        Self.dispatch(repeated, to: s.textView)
        Self.dispatch(repeated, to: s.textView)
        s.textView.keyDown(with: repeated)

        #expect(s.box.firstSubmits == 1, "held repeats did not submit again")
        #expect(s.textView.string.isEmpty, "held repeats inserted nothing")
    }

    // MARK: - A11, A19, C15: marked text and the handle

    /// Row A11. Production edit that makes this fail: write `string` in
    /// `updateNSView` without checking `hasMarkedText()` (the binding
    /// update destroys the composition). The first arm, a binding write
    /// with no composition, is the paired positive.
    @Test func bindingUpdateDuringMarkedTextLeavesTheCompositionAlone() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        s.box.text = "from the binding"
        try await s.host.settle()
        #expect(s.textView.string == "from the binding", "permit: with no composition the binding write reaches the view")

        let end = (s.textView.string as NSString).length
        s.textView.setSelectedRange(NSRange(location: end, length: 0))
        Self.mark(s.textView)
        try #require(s.textView.hasMarkedText(), "premise: setMarkedText started a composition")
        let composing = s.textView.string
        let marked = s.textView.markedRange()

        s.box.text = "replaced while composing"
        try await s.host.settle()

        #expect(s.textView.string == composing, "the binding update did not replace the composing text")
        #expect(s.textView.hasMarkedText())
        #expect(s.textView.markedRange() == marked)
    }

    /// Row A19 (hosted half; the B2 scan pins the Send guard and
    /// `handle: composerHandle`). Production edit that makes this fail:
    /// skip registering the text view with the handle in `makeNSView`,
    /// register a different view, or make `hasMarkedText` anything but the
    /// live text view's `hasMarkedText()`.
    @Test func composerHandleReportsTheLiveTextViewsMarkedText() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        #expect(s.handle.textView === s.textView, "the handle holds the text view the representable created")
        #expect(!s.handle.hasMarkedText, "no composition, so Send is not blocked")

        Self.mark(s.textView)
        try #require(s.textView.hasMarkedText(), "premise: setMarkedText started a composition")
        #expect(s.handle.hasMarkedText, "Send sees the composition")

        s.textView.unmarkText()
        try #require(!s.textView.hasMarkedText(), "premise: the composition ended")
        #expect(!s.handle.hasMarkedText, "Send is unblocked once the composition ends")
    }

    /// Row C15. Production edit that makes this fail: apply a clear that
    /// arrives during composition (the composition is lost), or stop
    /// writing the view's string back on the next text change (the session
    /// draft stays empty while the view shows text).
    @Test func clearDuringMarkedTextIsDroppedAndTheViewStringIsWrittenBack() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        s.textView.insertText("draft", replacementRange: NSRange(location: 0, length: 0))
        try await s.host.settle()
        try #require(s.textView.string == "draft", "premise: AppKit inserted the typed text")
        #expect(s.box.text == "draft", "typing reaches the binding")
        Self.mark(s.textView)
        try #require(s.textView.hasMarkedText(), "premise: setMarkedText started a composition")
        let composing = s.textView.string

        s.box.text = ""
        try await s.host.settle()
        #expect(s.textView.string == composing, "the clear was dropped while composing")
        #expect(s.textView.hasMarkedText())

        s.textView.unmarkText()
        s.textView.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await s.host.settle()
        #expect(!s.textView.string.isEmpty)
        #expect(s.box.text == s.textView.string, "the next change wrote the view string back to the draft")
    }

    // MARK: - A13, A14, C10-C14: height and teardown

    /// Row A13 (full pane, official provider). Production edit that makes
    /// this fail: leave the old string in the view after the draft clears,
    /// or skip the height recompute after a programmatic write (the
    /// composer stays tall after the send).
    @Test func startedSendInThePaneClearsTheComposerAndReturnsItToThreeLines() async throws {
        let f = Self.paneFixture(baseURL: AIProviderPreset.openAIBaseURL)
        let tall = (1...10).map { "line \($0)" }.joined(separator: "\n")
        f.session.composer.text = tall
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()
        let textView = try Self.composer(in: host)
        try #require(textView.string == tall, "premise: the composer shows the session draft")
        let bounds = try Self.expectedBounds(textView)
        let scroll = try #require(textView.enclosingScrollView, "premise: the composer sits in its scroll view")
        try #require(scroll.frame.height > bounds.min + bounds.line / 2, "premise: a ten-line draft raised the composer above three lines")
        try #require(host.window.makeFirstResponder(textView), "premise: the composer accepts first responder")

        #expect(textView.performKeyEquivalent(with: try Self.event(host.window, flags: .command)))
        let cleared = await host.waitUntil { f.session.composer.text.isEmpty && f.store.turns.count == 1 }

        #expect(cleared, "an official send starts and clears the unchanged draft")
        #expect(f.store.turns.first?.userText == tall, "the turn carries the draft that was shown")
        try await host.settle()
        #expect(textView.string.isEmpty, "the view shows the cleared draft")
        #expect(Self.approximately(scroll.frame.height, bounds.min), "the composer returned to three lines")
    }

    /// Row A14 (replaced by Amendment 1; UNMEASURED cost). Production edit
    /// that makes this fail: drop the 8-line clamp (the composer grows with
    /// the paste), drop the vertical scroller, or stop writing the binding
    /// from `textDidChange`. Prints `API_CHAT_COMPOSER_COST` with the median
    /// and max of 50 single-character edits on the capped paste; the
    /// coordinator records it against the plan's 8 ms median budget. The
    /// timing is reported, not asserted. `API_CHAT_COMPOSER_COST` times each
    /// edit from the `insertText` call through the main-actor turn the
    /// composer coalesces its height measurement onto (`await Task.yield()`
    /// inside the span), so it is the full cost a user waits for: AppKit text
    /// storage and layout, `textDidChange`, the binding write, and the
    /// deferred `reportHeight`. `API_CHAT_COMPOSER_BASELINE` times the same
    /// edits, with the same yield, on a plain `NSTextView` configured like
    /// the composer (review finding 1, Codex 30: same font, container inset,
    /// `allowsUndo`, rich text and substitutions off) in a scroll view with
    /// the composer scroll view's own frame size (the harness frames it at
    /// 200 pt, not at the reported height): AppKit's cost alone. The
    /// difference is the standalone composer's overhead. It excludes the
    /// pane (session write, body re-evaluation, `updateNSView`); that is
    /// `API_CHAT_COMPOSER_PANE_COST` in `paneLevelEditCostOnACappedPaste`.
    @Test func pasteAtTheMessageCapClampsToEightLinesWithAnInnerScroller() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let line = String(repeating: "a", count: 79) + "\n"           // 80 bytes
        let paste = String(repeating: line, count: 3_276) + String(repeating: "a", count: 64)
        try #require(paste.utf8.count == 262_144, "premise: 3,276 * 80 + 64 = 262,144 bytes")

        s.textView.insertText(paste, replacementRange: NSRange(location: 0, length: 0))
        try await s.host.settle()
        try #require(s.textView.string.utf8.count == 262_144, "premise: AppKit inserted the whole paste")
        let bounds = try Self.expectedBounds(s.textView)
        let scroll = try #require(s.textView.enclosingScrollView, "premise: the composer sits in its scroll view")

        #expect(s.box.text.utf8.count == 262_144, "the binding carries the whole paste")
        #expect(Self.approximately(s.box.height, bounds.max), "the height clamps at eight lines")
        #expect(scroll.hasVerticalScroller)
        #expect(s.textView.frame.height > scroll.contentView.bounds.height, "the paste scrolls inside the composer")

        let writesBefore = s.box.textWrites
        let composerTiming = try await Self.timeEdits(on: s.textView)
        print("API_CHAT_COMPOSER_COST bytes=262144 edits=50 medianMs=\(composerTiming.median) maxMs=\(composerTiming.maximum)")

        // Control: a plain NSTextView (no delegate, same font, same paste,
        // same edits, same window and timed span), so the cost can be read
        // against what AppKit itself charges for the same edits.
        let control = try Self.plainControl(like: s.textView, size: scroll.frame.size)
        defer { control.window.close() }
        control.textView.insertText(paste, replacementRange: NSRange(location: 0, length: 0))
        try await Self.settle(window: control.window)
        try #require(control.textView.string.utf8.count == 262_144, "premise: the control received the whole paste")
        try #require(control.textView.delegate == nil, "premise: the control has no delegate")
        try #require(control.textView.allowsUndo == s.textView.allowsUndo, "premise: the control records undo like the composer")
        try #require(control.textView.textContainerInset == s.textView.textContainerInset, "premise: the control has the composer's inset")
        let controlScroll = try #require(control.textView.enclosingScrollView, "premise: the control sits in a scroll view")
        try #require(abs(controlScroll.frame.height - scroll.frame.height) <= 0.5 && abs(controlScroll.frame.width - scroll.frame.width) <= 0.5,
            "premise: the control's scroll view has the composer scroll view's frame size")
        let controlTiming = try await Self.timeEdits(on: control.textView)
        print("API_CHAT_COMPOSER_BASELINE bytes=262144 edits=50 medianMs=\(controlTiming.median) maxMs=\(controlTiming.maximum)")
        #expect(s.box.textWrites - writesBefore == 50, "each edit went through textDidChange")
        #expect(s.box.text.utf8.count == 262_144)
    }

    /// Review finding 2 (single-paragraph arm; UNMEASURED cost). TextKit 2
    /// lays text out in paragraph fragments, so the eight-line `limit` in
    /// `measuredContentHeight(limit:)` can only stop between paragraphs; a
    /// 262,144-byte draft with no line break is one fragment. Prints
    /// `API_CHAT_COMPOSER_PARAGRAPH_COST` (median and max of 50
    /// single-character edits, timed exactly like `API_CHAT_COMPOSER_COST`)
    /// for the coordinator to read against the 8 ms median budget; the
    /// timing is reported, not asserted. The premises pin that the arm runs
    /// on TextKit 2 before the paste, after the height reports, and after the
    /// timed edits. Production edit that makes this fail: touch the
    /// composer's `layoutManager` (which switches an `NSTextView` to TextKit
    /// 1 for good, so the premise goes red), drop the eight-line clamp (the
    /// height assertion), or stop writing the binding from `textDidChange`.
    @Test func singleParagraphPasteAtTheMessageCapClampsAndReportsItsCost() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        try #require(s.textView.textLayoutManager != nil, "premise: the composer runs on TextKit 2, whose fragment granularity this arm measures")
        let paste = String(repeating: "abcdefg ", count: 32_768)
        try #require(paste.utf8.count == 262_144, "premise: 32,768 * 8 = 262,144 bytes")
        try #require(!paste.contains("\n") && !paste.contains("\r"), "premise: the paste is a single paragraph")

        s.textView.insertText(paste, replacementRange: NSRange(location: 0, length: 0))
        try await s.host.settle()
        try #require(s.textView.string.utf8.count == 262_144, "premise: AppKit inserted the whole paste")
        try #require(s.textView.textLayoutManager != nil, "premise: still TextKit 2 after the paste and its height reports")
        let bounds = try Self.expectedBounds(s.textView)

        #expect(s.box.text.utf8.count == 262_144, "the binding carries the whole paste")
        #expect(Self.approximately(s.box.height, bounds.max), "a one-paragraph paste clamps at eight lines")

        let writesBefore = s.box.textWrites
        let timing = try await Self.timeEdits(on: s.textView)
        print("API_CHAT_COMPOSER_PARAGRAPH_COST bytes=262144 edits=50 medianMs=\(timing.median) maxMs=\(timing.maximum)")
        try #require(s.textView.textLayoutManager != nil, "premise: the timed edits ran on TextKit 2")
        #expect(s.box.textWrites - writesBefore == 50, "each edit went through textDidChange")
        #expect(s.box.text.utf8.count == 262_144)
    }

    /// Review finding 2 (single-paragraph baseline; UNMEASURED cost). A plain
    /// delegate-less `NSTextView` configured like the composer, with the same
    /// 262,144-byte single paragraph, the same 50 edits and the same timed
    /// span as `singleParagraphPasteAtTheMessageCapClampsAndReportsItsCost`.
    /// Prints `API_CHAT_COMPOSER_PARAGRAPH_BASELINE`; read it against
    /// `API_CHAT_COMPOSER_PARAGRAPH_COST` to tell AppKit's own layout cost
    /// from the composer's. Timing is reported, not asserted. Production edit
    /// that makes this fail: none in the composer; it fails only if the
    /// control stops receiving the paste or the edits (the premises).
    @Test func singleParagraphPlainTextViewBaselineReportsItsCost() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let scroll = try #require(s.textView.enclosingScrollView, "premise: the composer sits in its scroll view")
        let paste = String(repeating: "abcdefg ", count: 32_768)
        try #require(paste.utf8.count == 262_144, "premise: 32,768 * 8 = 262,144 bytes")
        try #require(!paste.contains("\n") && !paste.contains("\r"), "premise: the paste is a single paragraph")

        let control = try Self.plainControl(like: s.textView, size: scroll.frame.size)
        defer { control.window.close() }
        control.textView.insertText(paste, replacementRange: NSRange(location: 0, length: 0))
        try await Self.settle(window: control.window)
        try #require(control.textView.string.utf8.count == 262_144, "premise: the control received the whole paste")
        try #require(control.textView.delegate == nil, "premise: the control has no delegate")
        try #require(control.textView.textLayoutManager != nil, "premise: the control runs on TextKit 2 like the composer")

        let timing = try await Self.timeEdits(on: control.textView)
        print("API_CHAT_COMPOSER_PARAGRAPH_BASELINE bytes=262144 edits=50 medianMs=\(timing.median) maxMs=\(timing.maximum)")
        #expect(control.textView.string.utf8.count == 262_144, "the edits replaced single characters")
    }

    /// Review finding 1 (pane-level arm; UNMEASURED cost). Hosts the real
    /// `APIChatPaneView` (official provider, so nothing is sent) beside a
    /// probe view whose body reads `session.composer`. Each of 50
    /// single-character edits on a 262,144-byte paste is timed from
    /// `insertText` until the hosting view has re-evaluated the views that
    /// read the draft and laid out again: `textDidChange` and the session
    /// write, the pane's body (trimming and the byte-limit check for Send),
    /// the composer's `updateNSView` string compare, and the deferred height
    /// report all fall inside the span. The probe's body count is how the
    /// span knows the SwiftUI update ran (an inference: the probe and the
    /// pane read the same observed property, so they update in one pass).
    /// Rounds of yield plus layout are tried first; only if those do not run
    /// the update does the span nap 1 ms at a time (`sleptSamples` counts
    /// those). Prints `API_CHAT_COMPOSER_PANE_COST`; the timing is reported,
    /// not asserted. Production edit that makes this fail: stop writing the
    /// session draft from `textDidChange` (the probe never updates, so the
    /// premise goes red, and the draft no longer follows the view), or bind
    /// the composer to anything but `$session.composer.text`.
    @Test func paneLevelEditCostOnACappedPaste() async throws {
        let f = Self.paneFixture(baseURL: AIProviderPreset.openAIBaseURL)
        let probe = BodyProbe()
        let host = Host(PaneTimingHarness(session: f.session, providers: f.providers, probe: probe), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()
        let textView = try Self.composer(in: host)
        let line = String(repeating: "a", count: 79) + "\n"           // 80 bytes
        let paste = String(repeating: line, count: 3_276) + String(repeating: "a", count: 64)
        try #require(paste.utf8.count == 262_144, "premise: 3,276 * 80 + 64 = 262,144 bytes")

        textView.insertText(paste, replacementRange: NSRange(location: 0, length: 0))
        try await host.settle()
        try #require(f.session.composer.text.utf8.count == 262_144, "premise: the paste reached the session draft")
        try #require(probe.evaluations > 0, "premise: the probe view is rendered")

        let clock = ContinuousClock()
        var samples: [Double] = []
        var synced = 0
        var slept = 0
        for index in 0..<50 {
            let evaluationsBefore = probe.evaluations
            let length = (textView.string as NSString).length
            let start = clock.now
            textView.insertText(index.isMultiple(of: 2) ? "y" : "z", replacementRange: NSRange(location: length - 1, length: 1))
            var rounds = 0
            while probe.evaluations == evaluationsBefore && rounds < 20 {
                await Task.yield()
                host.view.needsLayout = true
                host.view.layoutSubtreeIfNeeded()
                rounds += 1
            }
            var naps = 0
            while probe.evaluations == evaluationsBefore && naps < 50 {
                try await Task.sleep(for: .milliseconds(1))
                host.view.needsLayout = true
                host.view.layoutSubtreeIfNeeded()
                naps += 1
            }
            await Task.yield()
            host.view.layoutSubtreeIfNeeded()
            samples.append(Self.milliseconds(clock.now - start))
            if probe.evaluations != evaluationsBefore { synced += 1 }
            if naps > 0 { slept += 1 }
        }
        samples.sort()
        try #require(samples.count == 50, "premise: fifty timed edits")
        let lowerMiddle = try #require(samples.dropFirst(24).first)
        let upperMiddle = try #require(samples.dropFirst(25).first)
        let maximum = try #require(samples.last)
        print("API_CHAT_COMPOSER_PANE_COST bytes=262144 edits=50 medianMs=\((lowerMiddle + upperMiddle) / 2) maxMs=\(maximum) sleptSamples=\(slept)")
        try #require(synced == 50, "premise: every timed span included a SwiftUI update of the views that read the draft")
        #expect(f.session.composer.text.utf8.count == 262_144)
        #expect(textView.string == f.session.composer.text, "the session draft followed every edit")
    }

    /// Review finding 3 (opus 4). `updateNSView` writes `textView.string`
    /// for a programmatic clear while `allowsUndo` is on; `NSTextView` does
    /// not register that write, so typing records made before it still name
    /// ranges in the cleared draft. Any undo action left on the stack after
    /// the clear can only replay one of those stale records, so the
    /// discriminating observation is an empty undo stack right after the
    /// clear; the "abc" arm then proves undo still works for what is typed
    /// afterwards and never reaches the cleared draft. If stale actions
    /// remain, the test stops on the recorded failure instead of undoing,
    /// because replaying a stale range over an empty string raises an
    /// Objective-C range exception that would end the whole test host.
    /// Production edit that makes this fail: write `textView.string = text`
    /// in `updateNSView` without removing the text view's undo actions
    /// (current code), or turn `allowsUndo` off (the "abc" permit cannot
    /// undo).
    @Test func undoAfterAProgrammaticClearNeverReachesTheClearedDraft() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        try #require(s.textView.allowsUndo, "premise: the composer allows undo")
        let undoManager = try #require(s.textView.undoManager, "premise: the hosted composer has an undo manager")
        s.textView.insertText("hello world", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await s.host.settle()
        try #require(s.textView.string == "hello world", "premise: AppKit inserted the typed text")
        try #require(s.box.text == "hello world", "premise: typing reached the draft")
        try #require(undoManager.canUndo, "premise: typing registered an undo action")

        s.box.text = ""
        try await s.host.settle()
        try #require(s.textView.string.isEmpty, "premise: the programmatic clear reached the view")

        let staleActionsRemain = undoManager.canUndo
        #expect(!staleActionsRemain, "the programmatic clear left undo actions that point into the cleared draft")
        if staleActionsRemain { return }

        s.textView.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await s.host.settle()
        try #require(s.textView.string == "abc", "premise: AppKit inserted the text typed after the clear")
        #expect(undoManager.canUndo, "permit: typing after the clear is undoable")

        var seen: [String] = []
        var rounds = 0
        while undoManager.canUndo && rounds < 20 {
            undoManager.undo()
            seen.append(s.textView.string)
            rounds += 1
        }
        try await s.host.settle()

        #expect(rounds > 0 && rounds < 20, "undo ran and reached the end of the stack")
        #expect(s.textView.string.isEmpty, "undoing to the end returns to the cleared, empty draft")
        #expect(!seen.contains { $0.contains("hello") || $0.contains("world") }, "undo never resurrects the cleared draft")
        #expect(seen.allSatisfy { "abc".hasPrefix($0) }, "every undo step is a prefix of what was typed after the clear")
        #expect(s.box.text == s.textView.string, "the undo reached the draft")
    }

    /// Review finding 33 (opus N1, Codex 1; plan row C-undo). Two composers
    /// in one window can share the window's undo manager (the control in
    /// `requireWindowSharesOneUndoManager` shows plain text views do), so
    /// clearing one composer's draft programmatically, which the pane does on
    /// every successful send, must not wipe the other composer's undo
    /// history. Sequence: type in A, type in B (each in its own run-loop
    /// turn, so they are separate undo groups), clear A programmatically.
    /// Then B's typing must still be undoable and undoing it empties B and
    /// leaves A empty. Whether the two composers share one manager is
    /// reported in the failure text, not required: a composer-owned manager
    /// also satisfies the test. The test never undoes more than once and
    /// never undoes when B's history is gone, so no stale range is replayed.
    /// An ordinary text view in the same window, with typed history from
    /// before the composers were touched, must also still undo after A is
    /// cleared (finding 53): clearing the window's manager as well as the
    /// composer's would wipe it.
    /// Production edit that makes this fail: fall back to
    /// `removeAllActions()` on a window-shared manager in `updateNSView`
    /// (current code), or clear the manager of the wrong composer.
    @Test func clearingOneComposersDraftKeepsTheOtherComposersUndoHistory() async throws {
        try Self.requireWindowSharesOneUndoManager()
        let first = ComposerBox(text: "")
        let second = ComposerBox(text: "")
        let host = Host(TwinComposerHarness(first: first, second: second), width: 600, height: 400)
        defer { host.window.close() }
        try await host.settle()
        let (a, b) = try Self.twin(in: host)
        let shared = a.undoManager === b.undoManager
        let bUndo = try #require(b.undoManager, "premise: composer B has an undo manager")
        try #require(a.undoManager != nil, "premise: composer A has an undo manager")
        let plain = try Self.ordinary(in: host)
        let plainUndo = try #require(plain.undoManager, "premise: the ordinary text view has an undo manager")

        try #require(host.window.makeFirstResponder(plain), "premise: the ordinary text view accepts first responder")
        plain.insertText("ppp", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await host.settle()
        try #require(plain.string == "ppp", "premise: typing reached the ordinary text view")
        try #require(plainUndo.canUndo, "premise: typing in the ordinary view registered an undo action")
        try #require(host.window.makeFirstResponder(a), "premise: A accepts first responder")
        a.insertText("aaa", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await host.settle()
        try #require(host.window.makeFirstResponder(b), "premise: B accepts first responder")
        b.insertText("bbb", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await host.settle()
        try #require(a.string == "aaa" && first.text == "aaa", "premise: typing in A reached its draft")
        try #require(b.string == "bbb" && second.text == "bbb", "premise: typing in B reached its draft")
        try #require(bUndo.canUndo, "premise: typing in B registered an undo action")

        first.text = ""
        try await host.settle()
        try #require(a.string.isEmpty, "premise: the programmatic clear reached A")
        #expect(b.string == "bbb", "clearing A leaves B's text alone")

        let survives = bUndo.canUndo
        #expect(survives, "clearing A wiped B's undo history (managers shared: \(shared))")
        if !survives { return }
        bUndo.undo()
        try await host.settle()
        #expect(b.string.isEmpty, "undo in B undoes B's typing")
        #expect(second.text.isEmpty, "the undo reached B's draft")
        #expect(a.string.isEmpty && first.text.isEmpty, "undo in B does not bring back A's cleared draft")

        let plainSurvives = plainUndo.canUndo
        #expect(plainSurvives, "clearing composer A wiped the ordinary text view's undo history (managers shared with it: \(plainUndo === a.undoManager))")
        if !plainSurvives { return }
        plainUndo.undo()
        try await host.settle()
        #expect(plain.string.isEmpty, "undo in the ordinary view undoes its own typing")
        #expect(a.string.isEmpty && b.string.isEmpty, "that undo leaves both composers alone")
    }

    /// Review finding 33 (Codex 2; redo-only stack). After an undo the manager
    /// holds only a redo entry whose range points into the draft as it was.
    /// A programmatic clear must not leave that entry reachable: redo would
    /// replay a range into the cleared draft. Sequence: restored draft
    /// (programmatic), insert at the end, undo the insert (redo-only), clear.
    /// Then redo must be unavailable; the test stops there instead of
    /// redoing when it is not, because replaying the stale range raises an
    /// Objective-C range exception. The paired positive types again after
    /// the clear, undoes, and redoes that typing (a valid range), so a fix
    /// that kills redo altogether fails. Production edit that makes this
    /// fail: clear only when `canUndo` (current code), or leave the redo
    /// stack of the composer's own manager in place when the draft is
    /// replaced.
    @Test func programmaticClearAfterAnUndoLeavesNoRedoIntoTheClearedDraft() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let undoManager = try #require(s.textView.undoManager, "premise: the hosted composer has an undo manager")
        s.box.text = "restored draft"
        try await s.host.settle()
        try #require(s.textView.string == "restored draft", "premise: the restored draft reached the view")
        s.textView.setSelectedRange(NSRange(location: ("restored draft" as NSString).length, length: 0))
        s.textView.insertText(" more", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await s.host.settle()
        try #require(s.textView.string == "restored draft more", "premise: AppKit inserted at the end")
        try #require(undoManager.canUndo, "premise: the insert registered an undo action")
        undoManager.undo()
        try await s.host.settle()
        try #require(s.textView.string == "restored draft", "premise: undo removed the insert")
        try #require(undoManager.canRedo, "premise: the undo left a redo entry")
        try #require(!undoManager.canUndo, "premise: the stack is redo-only, the case the finding names")

        s.box.text = ""
        try await s.host.settle()
        try #require(s.textView.string.isEmpty, "premise: the programmatic clear reached the view")

        let staleRedo = undoManager.canRedo
        #expect(!staleRedo, "the programmatic clear left a redo entry that points into the cleared draft")
        if staleRedo { return }

        s.textView.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await s.host.settle()
        try #require(s.textView.string == "abc", "premise: AppKit inserted the text typed after the clear")
        try #require(undoManager.canUndo, "permit: typing after the clear is undoable")
        undoManager.undo()
        try await s.host.settle()
        #expect(s.textView.string.isEmpty, "permit: undo removes the typing after the clear")
        try #require(undoManager.canRedo, "permit: that undo leaves a redo entry")
        undoManager.redo()
        try await s.host.settle()
        #expect(s.textView.string == "abc", "permit: redo restores the typing after the clear")
        #expect(s.box.text == "abc", "permit: the redo reached the draft")
    }

    // MARK: - Finding 7: an unsaved reply after a completion-write failure

    /// Review finding 7 (scroll half; Codex 20). A completion-write failure
    /// moves the session to `.unsavedResponse` without changing the last
    /// turn, so `APIChatTranscriptRevision.make(turns:)` does not change and
    /// the transcript stays where the user left it, above the reply. The
    /// observation is the transcript's own scroll position, so the fix may
    /// change the revision or anything else that scrolls. Production edit
    /// that makes this fail: derive the scroll trigger from `session.turns`
    /// alone (current code). The premises prove the transcript can be
    /// scrolled away from the bottom and stays there before the reply.
    @Test func unsavedReplyAfterACompletionWriteFailureScrollsTheTranscriptToIt() async throws {
        let filler = (1...30).map { "earlier line \($0)" }.joined(separator: "\n")
        let f = Self.heldPaneFixture { paneID in
            (0..<6).map { ordinal in
                APIChatTurnRecord(
                    paneId: paneID,
                    ordinal: ordinal,
                    userText: "question \(ordinal)",
                    assistantText: filler,
                    assistantBytes: filler.utf8.count,
                    state: .complete,
                    providerNameAtSend: "Official OpenAI",
                    modelAtSend: "model"
                )
            }
        }
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()
        let transcript = try Self.transcriptScroll(in: host)

        try #require(await f.session.requestSend(text: "question 6") == .started, "premise: the official send starts")
        try #require(await Self.waitForCalls(f.transport, count: 1, host: host), "premise: the request is held at the transport")
        try await host.settle()
        let document = try #require(transcript.documentView, "premise: the transcript scroll view has a document view")
        try #require(document.frame.height > 2 * transcript.contentView.bounds.height, "premise: the transcript is more than two screens tall")
        Self.scrollToTop(transcript)
        try await host.settle()
        try #require(!Self.isAtBottom(transcript), "premise: the transcript stays scrolled away from its bottom")

        f.store.completeError = HostedFixtureError.storeWrite
        let reply = (1...40).map { "reply line \($0)" }.joined(separator: "\n")
        await f.transport.resumeNext(with: Self.okResponse(reply))
        let unsaved = await host.waitUntil {
            if case .unsavedResponse(_, _, .persistenceFailure) = f.session.state { return true }
            return false
        }
        try #require(unsaved, "premise: the completion write failed and the reply is held unsaved")
        try await host.settle()
        try await host.settle()

        #expect(Self.isAtBottom(transcript), "the transcript scrolled to the unsaved reply")
    }

    /// Review finding 7 (status half; Codex 20). While the reply is shown
    /// unsaved, the last turn's state is still `.pending`; the transcript
    /// must not draw "Sending…" for it under a reply that already arrived.
    /// SwiftUI text in an offscreen hosting view is not observable through
    /// accessibility, so this is two halves. (a) Session state: after the
    /// completion write fails, `session.state` is `.unsavedResponse` for the
    /// pending turn's id and that turn is still `.pending`, so the condition
    /// the view keys on exists. (b) Source scan: the pane draws the pending
    /// caption only when `turn.id != unsavedReplyTurnID`, and that helper
    /// returns the `.unsavedResponse` turn id. Production edit that makes
    /// this fail: draw "Sending…" for every `.pending` turn regardless of the
    /// session state (drop or loosen the `turn.id != unsavedReplyTurnID`
    /// guard), or make `unsavedReplyTurnID` return `nil` for
    /// `.unsavedResponse`.
    @Test func unsavedReplyAfterACompletionWriteFailureNoLongerShowsSending() async throws {
        let f = Self.heldPaneFixture()
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()

        try #require(await f.session.requestSend(text: "question") == .started, "premise: the official send starts")
        try #require(await Self.waitForCalls(f.transport, count: 1, host: host), "premise: the request is held at the transport")
        f.store.completeError = HostedFixtureError.storeWrite
        await f.transport.resumeNext(with: Self.okResponse("short reply"))
        let unsaved = await host.waitUntil {
            if case .unsavedResponse(_, _, .persistenceFailure) = f.session.state { return true }
            return false
        }
        try #require(unsaved, "premise: the completion write failed and the reply is held unsaved")
        try await host.settle()

        guard case .unsavedResponse(let unsavedID, _, .persistenceFailure) = f.session.state else {
            Issue.record("state is not .unsavedResponse(persistenceFailure)")
            return
        }
        let turn = try #require(f.session.turns.first { $0.id == unsavedID }, "the unsaved reply belongs to a turn in the transcript")
        #expect(turn.state == .pending, "that turn is still pending, so the view must key its caption on the unsaved state")

        let source = LaunchWiringSourceScanTests.strippingComments(try Self.productionSource("UI/APIChatPaneView.swift"))
        let compact = source.filter { !$0.isWhitespace }
        #expect(compact.contains("case.pending:ifturn.id!=unsavedReplyTurnID{Text(\"Sending\u{2026}\")"),
            "the pending caption is drawn only for a turn that is not the unsaved-reply turn")
        #expect(compact.contains("letunsavedReplyTurnID=Self.unsavedReplyTurnID(session.state)"),
            "the guard reads the unsaved-reply turn from the session state")
        #expect(compact.contains("ifcase.unsavedResponse(letid,_,_)=state{returnid}"),
            "the helper returns the unsaved response's turn id")
    }

    /// Row C10. Production edit that makes this fail: measure only in
    /// `textDidChange` (no `layout()` override), so a width change that
    /// rewraps the draft leaves the old height.
    @Test func narrowingTheComposerRewrapsAndRaisesItsHeight() async throws {
        let s = try await Self.standalone(width: 600)
        defer { s.close() }
        s.box.text = String(repeating: "wrap ", count: 30)
        try await s.host.settle()
        try #require(s.textView.string == String(repeating: "wrap ", count: 30), "the binding write reached the view")
        let bounds = try Self.expectedBounds(s.textView)
        #expect(Self.approximately(s.box.height, bounds.min), "150 characters fit in three lines at 600 pt")
        let wide = s.box.height

        s.box.width = 150
        try await s.host.settle()

        #expect(s.box.height > wide + bounds.line / 2, "the rewrapped draft is taller")
        #expect(s.box.height <= bounds.max + max(2, bounds.max * 0.06), "and never above eight lines")
    }

    /// Row C11. Production edit that makes this fail: delete the
    /// usable-width guard in `reportHeight` (the first report then measures a
    /// view whose every character wraps and writes the eight-line maximum, so
    /// `heightWrites == 0` and the unreported sentinel assertions go red), or
    /// never report after the width arrives (the positive arm goes red). The
    /// premise states what the row needs: AppKit may clamp the zero-width
    /// frame to 1 pt, so it requires no usable text width (the guard's own
    /// formula, read from the live view), not a literal width <= 0.
    @Test func zeroWidthFirstLayoutReportsNoHeightUntilTheComposerHasWidth() async throws {
        let s = try await Self.standalone(text: "hello", width: 0, firstResponder: false)
        defer { s.close() }
        let padding = s.textView.textContainer?.lineFragmentPadding ?? 0
        let usableWidth = s.textView.bounds.width - 2 * s.textView.textContainerInset.width - 2 * padding
        try #require(usableWidth <= 0, "premise: the composer has no usable text width at first layout (bounds \(s.textView.bounds.width))")
        #expect(s.box.heightWrites == 0, "no height is reported at zero width")
        #expect(s.box.height == ComposerBox.unreported)

        s.box.width = 360
        try await s.host.settle()
        let bounds = try Self.expectedBounds(s.textView)

        #expect(s.box.heightWrites > 0, "the first real layout reports")
        #expect(Self.approximately(s.box.height, bounds.min), "one line reports the three-line floor")
    }

    /// Row C12. Production edit that makes this fail: skip the height
    /// recompute after a programmatic `string` write in `updateNSView`
    /// (`textDidChange` does not run for programmatic changes), or skip the
    /// write itself.
    @Test func programmaticDraftReplacementRecomputesTheHeight() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let tall = (1...12).map { "row \($0)" }.joined(separator: "\n")

        s.box.text = tall
        try await s.host.settle()
        #expect(s.textView.string == tall, "the binding replaced the view string")
        let bounds = try Self.expectedBounds(s.textView)
        #expect(Self.approximately(s.box.height, bounds.max), "twelve lines report the eight-line cap")

        s.box.text = ""
        try await s.host.settle()
        #expect(s.textView.string.isEmpty, "the clear reached the view")
        #expect(Self.approximately(s.box.height, bounds.min), "the cleared draft reports three lines")
    }

    /// Row C13. Production edit that makes this fail: only ever grow the
    /// reported height (cache the maximum), or stop reporting from
    /// `textDidChange`, so deleting a large paste leaves a tall composer.
    @Test func deletingALargePasteShrinksTheHeight() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let tall = (1...20).map { "pasted \($0)" }.joined(separator: "\n")
        s.textView.insertText(tall, replacementRange: NSRange(location: 0, length: 0))
        try await s.host.settle()
        try #require(s.textView.string == tall, "premise: AppKit inserted the paste")
        let bounds = try Self.expectedBounds(s.textView)
        #expect(s.box.text == tall)
        #expect(Self.approximately(s.box.height, bounds.max), "twenty lines report the eight-line cap")

        s.textView.selectAll(nil)
        s.textView.delete(nil)
        try await s.host.settle()
        try #require(s.textView.string.isEmpty, "premise: AppKit deleted the selection")

        #expect(s.box.text.isEmpty, "the deletion reached the draft")
        #expect(Self.approximately(s.box.height, bounds.min), "the empty composer reports three lines")
    }

    /// Row C14. Production edit that makes this fail: omit
    /// `dismantleNSView`, or leave any of `handle.textView`, the delegate,
    /// or `onSubmit` set in it. The test keeps a strong reference to the
    /// text view, so the handle's `weak` reference alone cannot pass it.
    @Test func teardownClearsTheHandleTheDelegateAndTheSubmitClosure() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let textView = s.textView
        let chord = try Self.event(s.host.window, flags: .command)
        try #require(s.handle.textView === textView, "the representable registered its text view")
        try #require(textView.onSubmit != nil, "the text view received a submit closure")
        try #require(textView.delegate != nil, "the text view has its coordinator as delegate")

        s.box.showsComposer = false
        try await s.host.settle()
        try #require(s.host.views.compactMap { $0 as? APIChatComposerNSTextView }.isEmpty, "premise: the composer left the hierarchy")

        #expect(s.handle.textView == nil)
        #expect(!s.handle.hasMarkedText)
        #expect(textView.onSubmit == nil)
        #expect(textView.delegate == nil)
        _ = textView.performKeyEquivalent(with: chord)
        #expect(s.box.firstSubmits == 0, "no submit after teardown")
    }

    /// Plan 4.2 step 3 configuration and Amendment 1, 3.1 (the lock).
    /// Production edit that makes this fail: ignore the `isEditable`
    /// parameter (a pending send consent would leave the draft editable),
    /// leave rich text or smart quotes and dashes on (the sent text would
    /// differ from what was typed), or skip the accessibility label.
    @Test func composerAppliesItsParametersToTheTextView() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let scroll = try #require(s.textView.enclosingScrollView, "premise: the composer sits in its scroll view")

        #expect(s.textView.accessibilityLabel() == "Message")
        #expect(!s.textView.isRichText)
        #expect(!s.textView.isAutomaticQuoteSubstitutionEnabled)
        #expect(!s.textView.isAutomaticDashSubstitutionEnabled)
        #expect(scroll.hasVerticalScroller)
        #expect(s.textView.isEditable)

        s.box.isEditable = false
        try await s.host.settle()
        #expect(!s.textView.isEditable, "a locked draft is read-only")

        s.box.isEditable = true
        try await s.host.settle()
        #expect(s.textView.isEditable, "an unlocked draft is editable again")
    }

    // MARK: - C8: minimum pane with a large unsaved reply

    /// Row C8 (replaced by Amendment 1, 3.6). The pane is hosted at
    /// 460 x 360: the console minimum is 720 x 420 including the rail
    /// (`ConsoleRootView` `.frame(minWidth: 720, minHeight: 420)`), the
    /// rail's ideal width is 260 (`WorkstreamRailView`), and up to 60 pt is
    /// allowed for the compact header. The derivation is code-reading, not
    /// a measurement. Production edit that makes this fail: leave the
    /// unsaved reply outside the transcript `ScrollView` (an incompressible
    /// sibling squeezes the transcript or pushes the composer out of the
    /// pane), drop the transcript's `minHeight: 80`, or give the composer
    /// `fixedSize`.
    @Test func minimumPaneWithALargeUnsavedReplyKeepsTranscriptAndComposerVisible() async throws {
        let reply = String(repeating: String(repeating: "r", count: 99) + "\n", count: 10_000)
        try #require(reply.utf8.count == 1_000_000, "premise: 10,000 * 100 = 1,000,000 bytes")
        let f = Self.paneFixture(baseURL: AIProviderPreset.openAIBaseURL, reply: reply)
        f.store.completeError = HostedFixtureError.storeWrite
        try #require(await f.session.requestSend(text: "hello") == .started, "premise: the official send starts")
        let unsaved = await Self.waitUntil {
            if case .unsavedResponse(_, let text, .persistenceFailure) = f.session.state { return text.utf8.count == 1_000_000 }
            return false
        }
        try #require(unsaved, "premise: the reply is held unsaved after the completion write failed")

        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 460, height: 360)
        defer { host.window.close() }
        try await host.settle()
        try await host.settle()
        let textView = try Self.composer(in: host)
        let composerScroll = try #require(textView.enclosingScrollView, "premise: the composer sits in its scroll view")
        let scrolls = host.views.compactMap { $0 as? NSScrollView }.filter {
            $0 !== composerScroll && !$0.isDescendant(of: composerScroll)
        }
        let outermost = scrolls.filter { candidate in !scrolls.contains { $0 !== candidate && candidate.isDescendant(of: $0) } }
        try #require(outermost.count == 1, "premise: SwiftUI's transcript ScrollView is backed by exactly one NSScrollView in this SDK")
        let transcript = try #require(outermost.first)
        let hostBounds = host.view.bounds
        let transcriptRect = transcript.convert(transcript.bounds, to: host.view)
        let composerRect = composerScroll.convert(composerScroll.bounds, to: host.view)
        for value in [transcriptRect.minY, transcriptRect.height, composerRect.minY, composerRect.height] {
            try #require(value.isFinite, "pane geometry must be finite")
        }
        let bounds = try Self.expectedBounds(textView)

        #expect(transcriptRect.height >= 79, "the transcript keeps its 80 pt floor")
        #expect(composerRect.height >= bounds.min - max(2, bounds.min * 0.06), "the composer keeps three lines")
        #expect(hostBounds.insetBy(dx: -1, dy: -1).contains(transcriptRect), "the transcript stays inside the pane")
        #expect(hostBounds.insetBy(dx: -1, dy: -1).contains(composerRect), "the composer stays inside the pane")
        #expect(!composerRect.intersects(transcriptRect.insetBy(dx: 0, dy: 1)), "the composer and transcript do not overlap")
        let document = try #require(transcript.documentView, "premise: the transcript scroll view has a document view")
        #expect(document.frame.height > 2 * hostBounds.height, "the unsaved reply is laid out inside the transcript scroll content")
    }

    /// Review finding 12 (Codex 22, 33; plan row C8). The pane at the same
    /// 460 x 360 minimum as C8, with an eight-line composer and the
    /// custom-destination consent block (three buttons, wrapped prompt)
    /// visible together. SwiftUI buttons are not observable through
    /// accessibility in an offscreen host, so the observation is the hosting
    /// view's `fittingSize` height, which must not exceed the 360 pt pane
    /// (ideal width is not a criterion; frame checks cover width). The roomy
    /// 520 x 900 host is the harness premise: there the composer is at eight
    /// lines and the consent is pending in session state, so the
    /// configuration rendered. The composer and transcript scroll-view
    /// frames are also required inside the pane. Production edit that makes
    /// this fail: add a fixed floor to the transcript while consent is
    /// pending (or wider spacing, or `fixedSize` on the composer or consent
    /// block), so the pane's ideal height exceeds 360. The buttons themselves
    /// are not observable here (button visibility stays a manual check), so
    /// the claim is only that the pane fits. The three-line floor is pinned
    /// by `minimumPaneStarvedOfHeightKeepsTheComposerAtThreeLinesPlusItsInset`.
    @Test func minimumPaneWithATallComposerAndTheConsentBlockFits() async throws {
        let tall = (1...10).map { "line \($0)" }.joined(separator: "\n")

        let roomy = Self.paneFixture(baseURL: Self.customBaseURL)
        roomy.session.composer.text = tall
        try #require(Self.isConsentRequest(await roomy.session.submitComposer()), "premise: the custom send asks for consent")
        try #require(roomy.session.pendingDestinationConsent != nil, "premise: the consent block is visible by session state")
        let big = Host(APIChatPaneView(session: roomy.session, providers: roomy.providers), width: 520, height: 900)
        defer { big.window.close() }
        try await big.settle()
        try await big.settle()
        let bigText = try Self.composer(in: big)
        let bigScroll = try #require(bigText.enclosingScrollView, "premise: the composer sits in its scroll view")
        let bigBounds = try Self.expectedBounds(bigText)
        try #require(Self.approximately(bigScroll.frame.height, bigBounds.max), "premise: the roomy pane holds the composer at eight lines")
        let roomyFit = big.view.fittingSize
        try #require(roomyFit.width.isFinite && roomyFit.height.isFinite && roomyFit.height > 0, "premise: the roomy pane reports a finite, positive fitting size")

        let f = Self.paneFixture(baseURL: Self.customBaseURL)
        f.session.composer.text = tall
        try #require(Self.isConsentRequest(await f.session.submitComposer()), "premise: the custom send asks for consent")
        try #require(f.session.canRememberDestinationApproval, "premise: Always Allow is offered, so the consent block has three buttons")
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 460, height: 360)
        defer { host.window.close() }
        try await host.settle()
        try await host.settle()
        let textView = try Self.composer(in: host)
        let composerScroll = try #require(textView.enclosingScrollView, "premise: the composer sits in its scroll view")
        let bounds = try Self.expectedBounds(textView)
        try #require(Self.approximately(composerScroll.frame.height, bounds.max), "premise: the ten-line draft holds the composer at eight lines")

        let fit = host.view.fittingSize
        // The ideal width is not a fit criterion (the hosting view reports the
        // widest unwrapped line); the frame checks below prove the width.
        #expect(fit.height <= 360, "the pane's ideal height \(fit.height) fits 360 (fitting size \(fit), roomy host reported \(roomyFit))")
        let hostBounds = host.view.bounds.insetBy(dx: -1, dy: -1)
        let composerRect = composerScroll.convert(composerScroll.bounds, to: host.view)
        #expect(hostBounds.contains(composerRect), "the composer stays inside the pane")
        let scrolls = host.views.compactMap { $0 as? NSScrollView }.filter {
            $0 !== composerScroll && !$0.isDescendant(of: composerScroll)
        }
        try #require(!scrolls.isEmpty, "premise: at least one transcript scroll view is found, so the loop below checks something")
        for scroll in scrolls {
            let rect = scroll.convert(scroll.bounds, to: host.view)
            #expect(hostBounds.contains(rect), "a transcript scroll view stays inside the pane")
            #expect(!composerRect.intersects(rect.insetBy(dx: 0, dy: 1)), "the composer and transcript do not overlap")
        }
    }

    /// Review finding 36 (opus N5, Codex 12; row C8 floor). The composer's
    /// minimum is three lines plus the text view's own vertical inset on both
    /// sides, in the text view's own font. A pane too short for everything
    /// gives the composer its minimum and no less, so the composer frame must
    /// be at least `3 * line + 2 * inset`, both read from the live text view.
    /// The roomy 520 x 900 pane is the harness premise (eight lines there)
    /// and the paired positive: the composer is not forced down to the floor
    /// when there is room. Production edit that makes this fail: compute the
    /// composer's minimum height (`APIChatComposerHandle.minimumHeight`) from
    /// lines alone, without the 2 x inset, or drop the floor.
    @Test func minimumPaneStarvedOfHeightKeepsTheComposerAtThreeLinesPlusItsInset() async throws {
        let tall = (1...10).map { "line \($0)" }.joined(separator: "\n")

        let roomy = Self.paneFixture(baseURL: Self.customBaseURL)
        roomy.session.composer.text = tall
        let big = Host(APIChatPaneView(session: roomy.session, providers: roomy.providers), width: 520, height: 900)
        defer { big.window.close() }
        try await big.settle()
        try await big.settle()
        let bigText = try Self.composer(in: big)
        let bigScroll = try #require(bigText.enclosingScrollView, "premise: the composer sits in its scroll view")
        let bigBounds = try Self.expectedBounds(bigText)
        try #require(Self.approximately(bigScroll.frame.height, bigBounds.max), "premise: the roomy pane holds the ten-line draft at eight lines")

        let f = Self.paneFixture(baseURL: Self.customBaseURL)
        f.session.composer.text = tall
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 460, height: 200)
        defer { host.window.close() }
        try await host.settle()
        try await host.settle()
        let textView = try Self.composer(in: host)
        let composerScroll = try #require(textView.enclosingScrollView, "premise: the composer sits in its scroll view")
        let bounds = try Self.expectedBounds(textView)
        try #require(composerScroll.frame.height.isFinite, "premise: the composer frame is finite")
        try #require(bounds.max > bounds.min + 10, "premise: eight lines are taller than three lines plus slack")

        #expect(composerScroll.frame.height >= bounds.min - 1,
            "the starved composer is \(composerScroll.frame.height) pt, below three lines plus the inset (\(bounds.min))")
        #expect(composerScroll.frame.height < bigBounds.max - 1, "the 200 pt pane really squeezed the composer below its eight-line height")
    }

    // MARK: - Finding 38: submit right after an edit that bypasses textDidChange

    /// Review finding 38 (Codex 3). An edit made straight to the text storage
    /// (the path an undo or redo takes) sends no `textDidChange`; the
    /// composer notices it through the storage notification and syncs one
    /// turn later. A submit in the same main-actor turn must still send the
    /// edited text, not the previous binding value. The edit is a direct
    /// `NSTextStorage` replacement (deterministic; the same observer path as
    /// undo) and the submit is the composer's own `onSubmit` closure, which
    /// is what Cmd+Return calls. Premises: the view shows the edit and the
    /// session draft is still the old text at that instant. The decisive
    /// assertion is synchronous: right after `submit()` returns, with no
    /// await, the session draft must already be the edited text. Awaiting
    /// first would let the deferred sync run and hide a missing flush (the
    /// send itself reads the draft only when its Task starts, after the
    /// deferred sync, so the final `userText` check alone passes without the
    /// flush). Production edit that makes this fail: drop
    /// `composerHandle.flushPendingEdits()` from the composer's `onSubmit`.
    @Test func submitInTheSameTurnAsAStorageEditSendsTheEditedText() async throws {
        let f = Self.paneFixture(baseURL: AIProviderPreset.openAIBaseURL)
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()
        let textView = try Self.composer(in: host)
        try #require(host.window.makeFirstResponder(textView), "premise: the composer accepts first responder")
        textView.insertText("original", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await host.settle()
        try #require(f.session.composer.text == "original", "premise: typing reached the session draft")
        try #require(f.session.turns.isEmpty, "premise: nothing has been sent")
        let submit = try #require(textView.onSubmit, "premise: the composer has a submit closure")
        let storage = try #require(textView.textStorage, "premise: the text view has a storage")

        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "edited")
        try #require(textView.string == "edited", "premise: the storage edit shows in the view")
        try #require(f.session.composer.text == "original", "premise: no sync has run yet, so the draft is the old text")
        submit()
        #expect(f.session.composer.text == "edited", "the submit flushed the view's text into the draft before returning")

        let sent = await host.waitUntil { !f.session.turns.isEmpty }
        try #require(sent, "the submit started a send")
        #expect(f.session.turns.first?.userText == "edited", "the send carried \(String(describing: f.session.turns.first?.userText))")
    }

    /// Review finding 38 (paired positive). A typed edit syncs the draft
    /// before the submit in the same turn, so it already sends the typed
    /// text; the fix for the storage-edit arm must keep that. Production
    /// edit that makes this fail: flush the wrong string, or submit a stale
    /// copy captured before the flush.
    @Test func submitInTheSameTurnAsTypingSendsTheTypedText() async throws {
        let f = Self.paneFixture(baseURL: AIProviderPreset.openAIBaseURL)
        let host = Host(APIChatPaneView(session: f.session, providers: f.providers), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()
        let textView = try Self.composer(in: host)
        try #require(host.window.makeFirstResponder(textView), "premise: the composer accepts first responder")
        let submit = try #require(textView.onSubmit, "premise: the composer has a submit closure")
        try #require(f.session.turns.isEmpty, "premise: nothing has been sent")

        textView.insertText("typed", replacementRange: NSRange(location: NSNotFound, length: 0))
        submit()

        let sent = await host.waitUntil { !f.session.turns.isEmpty }
        try #require(sent, "the submit started a send")
        #expect(f.session.turns.first?.userText == "typed", "the send carried \(String(describing: f.session.turns.first?.userText))")
    }

    /// Review finding 51 (Codex 7). The Send button, like the key chord,
    /// flushes pending view edits into the draft before it starts the send
    /// Task. A SwiftUI button has no NSView, so this is a source scan of the
    /// `Button("Send")` closure: it calls `composerHandle.flushPendingEdits()`
    /// and that call comes before `Task`. Production edit that makes this
    /// fail: drop the flush from the Send action or move it after the Task.
    @Test func sendButtonFlushesPendingEditsBeforeStartingTheSend() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(try Self.productionSource("UI/APIChatPaneView.swift"))
        let send = try #require(Self.region(from: "Button(\"Send\")", to: ".disabled(", in: chat), "anti-vacuity: the Send action precedes its disabled modifier")
        let flush = try #require(send.range(of: "composerHandle.flushPendingEdits()"), "the Send action flushes pending edits")
        let task = try #require(send.range(of: "Task"), "the Send action starts a Task")
        #expect(flush.upperBound <= task.lowerBound, "the flush comes before the Task")
        let guardRange = try #require(send.range(of: "guard !composerHandle.hasMarkedText"), "permit: the marked-text guard stays")
        #expect(guardRange.upperBound <= flush.lowerBound, "the marked-text guard comes first, so a composition is not flushed")
    }

    // MARK: - B10, B11: drafts across view swaps

    /// Row B10 (hosted swap; SP9). The harness applies `.id(session.id)` as
    /// `ConsoleRootView` does (the A15 scan pins that link). Production edit
    /// that makes this fail: keep the draft in view `@State` (with the
    /// `.id`, returning to A loses A's draft; without it, B shows A's
    /// draft), or bind the composer to anything but `$session.composer.text`.
    @Test func switchingBetweenTwoChatPanesKeepsEachDraft() async throws {
        let a = Self.paneFixture(baseURL: Self.customBaseURL)
        let b = Self.paneFixture(baseURL: Self.customBaseURL)
        let selection = PaneSelection(current: a)
        let host = Host(SwapHarness(selection: selection), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()

        var textView = try Self.composer(in: host)
        textView.insertText("draft A", replacementRange: NSRange(location: 0, length: 0))
        try await host.settle()
        #expect(a.session.composer.text == "draft A", "typing in A reaches A's session draft")

        selection.current = b
        try await host.settle()
        textView = try Self.composer(in: host)
        #expect(textView.string.isEmpty, "B shows its own empty draft")
        textView.insertText("draft B", replacementRange: NSRange(location: 0, length: 0))
        try await host.settle()
        #expect(b.session.composer.text == "draft B")
        #expect(a.session.composer.text == "draft A", "typing in B leaves A's draft alone")

        selection.current = a
        try await host.settle()
        textView = try Self.composer(in: host)
        #expect(textView.string == "draft A", "returning to A shows A's draft")
        #expect(a.session.composer.text == "draft A")
        #expect(b.session.composer.text == "draft B")
    }

    /// Row B11. Production edit that makes this fail: keep the draft in
    /// view `@State`, so replacing the chat with a terminal pane and coming
    /// back starts an empty composer.
    @Test func switchingToATerminalPaneAndBackKeepsTheDraft() async throws {
        let a = Self.paneFixture(baseURL: Self.customBaseURL)
        let selection = PaneSelection(current: a)
        let host = Host(SwapHarness(selection: selection), width: 520, height: 600)
        defer { host.window.close() }
        try await host.settle()
        let first = try Self.composer(in: host)
        first.insertText("draft A", replacementRange: NSRange(location: 0, length: 0))
        try await host.settle()
        #expect(a.session.composer.text == "draft A")

        selection.current = nil
        try await host.settle()
        try #require(host.views.compactMap { $0 as? APIChatComposerNSTextView }.isEmpty, "premise: the placeholder replaced the chat")

        selection.current = a
        try await host.settle()
        let returned = try Self.composer(in: host)
        #expect(returned.string == "draft A", "the draft survives a trip through another pane")
        #expect(a.session.composer.text == "draft A")
    }

    // MARK: - A18 caption (scan; no NSView handle exists for a SwiftUI Text)

    /// Row A18 (caption and Send-disabled half; the session arm is in B2 and
    /// the cap is in B1). A SwiftUI `Text` has no `NSView` the harness can
    /// find, so this is a source scan. Production edit that makes this
    /// fail: drop the caption, put it above the composer, or stop
    /// disabling Send for an oversized draft.
    @Test func oversizedDraftCaptionIsRenderedUnderTheComposerAndDisablesSend() throws {
        let chat = LaunchWiringSourceScanTests.strippingComments(try Self.productionSource("UI/APIChatPaneView.swift"))
        let composer = try #require(chat.range(of: "APIChatComposerTextView("), "anti-vacuity: the pane renders the composer")
        let caption = try #require(
            chat.range(of: "\"This message is longer than 262,144 bytes and cannot be sent.\""),
            "the oversized-draft caption is rendered"
        )
        #expect(composer.upperBound <= caption.lowerBound, "the caption sits under the composer")
        let send = try #require(Self.region(from: "Button(\"Send\")", to: "Button(\"Retry\")", in: chat), "premise: Send precedes Retry")
        #expect(send.contains("exceedsMessageLimit(session.composer.text)"), "Send is disabled for an oversized draft")
    }

    // MARK: - Harness

    @MainActor
    private final class Host {
        let window: NSWindow
        let view: NSHostingView<AnyView>

        init<V: View>(_ content: V, width: CGFloat, height: CGFloat) {
            view = NSHostingView(rootView: AnyView(content))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }

        func settle() async throws {
            for _ in 0..<3 {
                view.needsLayout = true
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            view.layoutSubtreeIfNeeded()
        }

        /// Bounded: 300 rounds of 10 ms with a layout pass each.
        func waitUntil(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<300 {
                if condition() { return true }
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        var views: [NSView] {
            func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
            return descendants(view)
        }
    }

    private struct Standalone {
        let host: Host
        let box: ComposerBox
        let handle: APIChatComposerHandle
        let textView: APIChatComposerNSTextView

        func close() { host.window.close() }
    }

    private static func standalone(
        text: String = "",
        width: CGFloat = 360,
        firstResponder: Bool = true
    ) async throws -> Standalone {
        let box = ComposerBox(text: text)
        box.width = width
        let handle = APIChatComposerHandle()
        let host = Host(ComposerHarness(box: box, handle: handle), width: 600, height: 400)
        try await host.settle()
        let textView: APIChatComposerNSTextView
        do {
            textView = try composer(in: host)
        } catch {
            host.window.close()
            throw error
        }
        if firstResponder {
            try #require(host.window.makeFirstResponder(textView), "premise: the composer accepts first responder")
            try #require(host.window.firstResponder === textView, "premise: the composer is first responder")
        }
        return Standalone(host: host, box: box, handle: handle, textView: textView)
    }

    private static func composer(in host: Host) throws -> APIChatComposerNSTextView {
        let textViews = host.views.compactMap { $0 as? APIChatComposerNSTextView }
        try #require(textViews.count == 1, "exactly one APIChatComposerNSTextView is hosted")
        return try #require(textViews.first)
    }

    /// Control for finding 33: two plain text views in one window report the
    /// same undo manager (the window's), independent of the composer. If
    /// this fails, the two-composer arm cannot show the shared-manager hazard.
    private static func requireWindowSharesOneUndoManager() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let a = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 90))
        let b = NSTextView(frame: NSRect(x: 0, y: 100, width: 300, height: 90))
        a.allowsUndo = true
        b.allowsUndo = true
        container.addSubview(a)
        container.addSubview(b)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.close() }
        let first = try #require(a.undoManager, "premise: a plain text view in a window has an undo manager")
        try #require(first === b.undoManager, "premise: two plain text views in one window share its undo manager")
    }

    /// The two composers of `TwinComposerHarness`, told apart by label.
    private static func ordinary(in host: Host) throws -> NSTextView {
        let plain = host.views.compactMap { $0 as? NSTextView }.filter { !($0 is APIChatComposerNSTextView) && $0.accessibilityLabel() == "Ordinary" }
        try #require(plain.count == 1, "exactly one ordinary text view is hosted")
        return try #require(plain.first)
    }

    private static func twin(in host: Host) throws -> (APIChatComposerNSTextView, APIChatComposerNSTextView) {
        let textViews = host.views.compactMap { $0 as? APIChatComposerNSTextView }
        try #require(textViews.count == 2, "exactly two composers are hosted")
        let first = try #require(textViews.first { $0.accessibilityLabel() == "First" }, "the first composer is hosted")
        let second = try #require(textViews.first { $0.accessibilityLabel() == "Second" }, "the second composer is hosted")
        return (first, second)
    }

    private static func focusOtherField(_ s: Standalone) throws {
        let field = try #require(
            s.host.views.compactMap { $0 as? NSTextField }.first { $0.isEditable },
            "premise: the harness has another editable field"
        )
        try #require(s.host.window.makeFirstResponder(field), "premise: focus moved to the other field")
        try #require(s.host.window.firstResponder !== s.textView, "premise: the composer is not first responder")
    }

    private static func event(
        _ window: NSWindow,
        keyCode: UInt16 = returnKey,
        flags: NSEvent.ModifierFlags,
        isARepeat: Bool = false
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: isARepeat,
            keyCode: keyCode
        ), "premise: AppKit built the key event")
    }

    /// One view's share of AppKit's order: a key equivalent first, then
    /// `keyDown` when it was not handled.
    private static func dispatch(_ event: NSEvent, to textView: NSTextView) {
        if !textView.performKeyEquivalent(with: event) {
            textView.keyDown(with: event)
        }
    }

    private static func mark(_ textView: NSTextView) {
        textView.setMarkedText(
            "か",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    /// Premise for A3: a plain `NSTextView` that is first responder in an
    /// offscreen, non-key window turns a plain Return `keyDown` into a
    /// newline. If this fails, the harness cannot observe A3 at all.
    private static func requireHarnessInsertsNewlines() throws {
        let control = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = control
        defer { window.close() }
        try #require(window.makeFirstResponder(control), "premise: the control text view accepts first responder")
        control.keyDown(with: try event(window, flags: []))
        try #require(control.string == "\n", "premise: AppKit inserts a newline for a plain text view in this harness")
    }

    private struct Bounds {
        let line: CGFloat
        let min: CGFloat
        let max: CGFloat
    }

    private static func expectedBounds(_ textView: NSTextView) throws -> Bounds {
        let font = try #require(textView.font, "premise: the composer has a font")
        let line = NSLayoutManager().defaultLineHeight(for: font)
        let inset = textView.textContainerInset.height
        try #require(line > 0 && line.isFinite && inset >= 0, "premise: AppKit line metrics are usable")
        return Bounds(line: line, min: 3 * line + 2 * inset, max: 8 * line + 2 * inset)
    }

    private static func approximately(_ value: CGFloat, _ expected: CGFloat) -> Bool {
        value.isFinite && abs(value - expected) <= Swift.max(2, expected * 0.06)
    }

    /// Times 50 single-character edits at the end of the text, each measured
    /// from `insertText` through one main-actor yield (the turn a composer
    /// coalesces its deferred height report onto). Bounded: 50 iterations.
    private static func timeEdits(on textView: NSTextView) async throws -> (median: Double, maximum: Double) {
        let clock = ContinuousClock()
        var samples: [Double] = []
        for index in 0..<50 {
            let length = (textView.string as NSString).length
            let start = clock.now
            textView.insertText(index.isMultiple(of: 2) ? "y" : "z", replacementRange: NSRange(location: length - 1, length: 1))
            await Task.yield()
            samples.append(milliseconds(clock.now - start))
        }
        samples.sort()
        try #require(samples.count == 50, "premise: fifty timed edits")
        let lowerMiddle = try #require(samples.dropFirst(24).first)
        let upperMiddle = try #require(samples.dropFirst(25).first)
        let maximum = try #require(samples.last)
        return ((lowerMiddle + upperMiddle) / 2, maximum)
    }

    /// A delegate-less `NSTextView` configured like `composer` (font,
    /// container inset, undo, rich text, substitutions) in a scroll view of
    /// `size`, inside a window set up like `Host` (titled, offscreen,
    /// 600 x 400).
    private static func plainControl(
        like composer: NSTextView,
        size: NSSize
    ) throws -> (window: NSWindow, textView: NSTextView) {
        let scroll = NSTextView.scrollableTextView()
        let textView = try #require(scroll.documentView as? NSTextView, "premise: the control has a text view")
        textView.font = composer.font
        textView.textContainerInset = composer.textContainerInset
        textView.allowsUndo = composer.allowsUndo
        textView.isRichText = composer.isRichText
        textView.isAutomaticQuoteSubstitutionEnabled = composer.isAutomaticQuoteSubstitutionEnabled
        textView.isAutomaticDashSubstitutionEnabled = composer.isAutomaticDashSubstitutionEnabled
        scroll.hasVerticalScroller = true
        scroll.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        content.addSubview(scroll)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        return (window, textView)
    }

    private static func settle(window: NSWindow) async throws {
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    /// Bounded: 300 rounds of 10 ms.
    private static func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// A keyed provider at `baseURL` (custom or official), a fake chat
    /// store with no turns (state `.ready`), and a transport that answers
    /// every request with `reply`.
    private static func paneFixture(baseURL: String, reply: String = "answer") -> HostedPaneFixture {
        let provider = AIProviderRecord(
            name: baseURL == AIProviderPreset.openAIBaseURL ? "Official OpenAI" : "Custom",
            kind: .openAICompatible,
            baseURL: baseURL,
            defaultModel: "model"
        )
        let account = AIProviderRegistry.account(for: provider.id)
        let providers = AIProviderRegistry(
            store: HostedProviderStore(rows: [provider]),
            secureStore: RecordingSecureValueStore(items: [account: "key"])
        )
        providers.load()
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/composer-hosted",
            displayName: "Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let record = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        let store = FakeAPIChatStore(pane: record)
        let transport = HostedChatTransport(reply: reply)
        let session = APIChatSession(
            pane: pane,
            record: record,
            turns: [],
            providers: providers,
            store: store,
            client: APIChatClient(transport: transport)
        )
        return HostedPaneFixture(session: session, providers: providers, store: store, transport: transport)
    }

    private static let sendingLabel = "Sending\u{2026}"

    private static func isConsentRequest(_ result: APIChatActionResult?) -> Bool {
        if case .consentRequired? = result { return true }
        return false
    }

    /// The official provider of `paneFixture`, a fake chat store holding
    /// `turns`, and a transport that holds every request until the test
    /// resumes it.
    private static func heldPaneFixture(
        turns makeTurns: (PaneID) -> [APIChatTurnRecord] = { _ in [] }
    ) -> HeldPaneFixture {
        let provider = AIProviderRecord(
            name: "Official OpenAI",
            kind: .openAICompatible,
            baseURL: AIProviderPreset.openAIBaseURL,
            defaultModel: "model"
        )
        let account = AIProviderRegistry.account(for: provider.id)
        let providers = AIProviderRegistry(
            store: HostedProviderStore(rows: [provider]),
            secureStore: RecordingSecureValueStore(items: [account: "key"])
        )
        providers.load()
        let pane = PaneRecord(
            workstreamId: WorkstreamID(),
            projectId: nil,
            folderPath: "/private/composer-hosted",
            displayName: "Chat",
            cli: .claude,
            kind: .apiChat,
            ordinal: 0
        )
        let turns = makeTurns(pane.id)
        let record = APIChatPaneRecord(paneId: pane.id, providerId: provider.id, model: "model")
        let store = FakeAPIChatStore(pane: record, turns: turns)
        let transport = SuspendingAPIChatTransport()
        let session = APIChatSession(
            pane: pane,
            record: record,
            turns: turns,
            providers: providers,
            store: store,
            client: APIChatClient(transport: transport)
        )
        return HeldPaneFixture(session: session, providers: providers, store: store, transport: transport)
    }

    private static func okResponse(_ reply: String) -> APIChatHTTPResponse {
        let object: [String: Any] = ["choices": [["message": ["content": reply]]]]
        return APIChatHTTPResponse(statusCode: 200, data: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    /// Bounded: 300 rounds of 10 ms with a layout pass each.
    private static func waitForCalls(_ transport: SuspendingAPIChatTransport, count: Int, host: Host) async -> Bool {
        for _ in 0..<300 {
            if await transport.recordedCalls().count >= count { return true }
            host.view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await transport.recordedCalls().count >= count
    }

    /// The transcript's `NSScrollView`: the one outermost scroll view that
    /// is not the composer's (the C8 premise).
    private static func transcriptScroll(in host: Host) throws -> NSScrollView {
        let textView = try composer(in: host)
        let composerScroll = try #require(textView.enclosingScrollView, "premise: the composer sits in its scroll view")
        let scrolls = host.views.compactMap { $0 as? NSScrollView }.filter {
            $0 !== composerScroll && !$0.isDescendant(of: composerScroll)
        }
        let outermost = scrolls.filter { candidate in !scrolls.contains { $0 !== candidate && candidate.isDescendant(of: $0) } }
        try #require(outermost.count == 1, "premise: SwiftUI's transcript ScrollView is backed by exactly one NSScrollView in this SDK")
        return try #require(outermost.first)
    }

    private static func scrollToTop(_ scroll: NSScrollView) {
        guard let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let y = document.isFlipped ? 0 : Swift.max(0, document.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// True when the visible part of the document reaches its bottom edge
    /// (within 2 pt), in either document orientation.
    private static func isAtBottom(_ scroll: NSScrollView) -> Bool {
        guard let document = scroll.documentView else { return false }
        let visible = scroll.contentView.bounds
        if document.isFlipped { return visible.maxY >= document.frame.height - 2 }
        return visible.minY <= 2
    }

    private static func productionSource(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("KlassTerm/\(relativePath)"), encoding: .utf8)
    }

    private static func region(from startNeedle: String, to nextNeedle: String, in source: String) -> String? {
        guard let start = source.range(of: startNeedle) else { return nil }
        let tail = source[start.lowerBound...]
        guard let next = tail.range(of: nextNeedle, range: start.upperBound..<tail.endIndex) else {
            return String(tail)
        }
        return String(tail[..<next.lowerBound])
    }
}

private struct HostedPaneFixture {
    let session: APIChatSession
    let providers: AIProviderRegistry
    let store: FakeAPIChatStore
    let transport: HostedChatTransport
}

private struct HeldPaneFixture {
    let session: APIChatSession
    let providers: AIProviderRegistry
    let store: FakeAPIChatStore
    let transport: SuspendingAPIChatTransport
}

/// Counts body evaluations of `DraftReadingProbe`. Not observable, so
/// counting never schedules another update.
@MainActor
private final class BodyProbe {
    private(set) var evaluations = 0

    func record() { evaluations += 1 }
}

/// A one-point view whose body reads `session.composer`, so it is
/// re-evaluated in the same SwiftUI update as the pane's body after a draft
/// write.
private struct DraftReadingProbe: View {
    let session: APIChatSession
    let probe: BodyProbe

    var body: some View {
        let _ = probe.record()
        Color.clear.frame(width: 1, height: session.composer.text.isEmpty ? 1 : 2)
    }
}

/// The real pane under the draft-reading probe (finding 1's pane-level
/// timing arm).
private struct PaneTimingHarness: View {
    let session: APIChatSession
    let providers: AIProviderRegistry
    let probe: BodyProbe

    var body: some View {
        VStack(spacing: 0) {
            DraftReadingProbe(session: session, probe: probe)
            APIChatPaneView(session: session, providers: providers)
        }
    }
}

@MainActor
@Observable
private final class PaneSelection {
    var current: HostedPaneFixture?

    init(current: HostedPaneFixture?) {
        self.current = current
    }
}

/// Mirrors the `.apiChat` case of `ConsoleRootView`: the pane view with
/// `.id(session.id)`, or a placeholder standing in for a terminal pane.
private struct SwapHarness: View {
    let selection: PaneSelection

    var body: some View {
        if let current = selection.current {
            APIChatPaneView(session: current.session, providers: current.providers)
                .id(current.session.id)
        } else {
            Text("Terminal pane placeholder")
        }
    }
}

@MainActor
@Observable
private final class ComposerBox {
    static let unreported: CGFloat = -7

    var text: String
    var height: CGFloat = ComposerBox.unreported
    var textWrites = 0
    var heightWrites = 0
    var width: CGFloat = 360
    var isEditable = true
    var showsComposer = true
    var usesSecondSubmit = false
    var firstSubmits = 0
    var secondSubmits = 0
    var other = ""

    init(text: String) {
        self.text = text
    }
}

/// A standalone composer under test with a second, ordinary text field (so
/// focus can sit elsewhere) and observable bindings that count writes.
private struct ComposerHarness: View {
    let box: ComposerBox
    let handle: APIChatComposerHandle

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Other field", text: Binding(get: { box.other }, set: { box.other = $0 }))
                .frame(width: 200)
            if box.showsComposer {
                APIChatComposerTextView(
                    text: Binding(get: { box.text }, set: { box.text = $0; box.textWrites += 1 }),
                    height: Binding(get: { box.height }, set: { box.height = $0; box.heightWrites += 1 }),
                    accessibilityLabel: "Message",
                    isEditable: box.isEditable,
                    handle: handle,
                    onSubmit: box.usesSecondSubmit ? { box.secondSubmits += 1 } : { box.firstSubmits += 1 }
                )
                .frame(width: box.width, height: 200)
            }
            Spacer(minLength: 0)
        }
    }
}

/// An ordinary text view with undo enabled and no delegate, so its undo
/// manager is whatever the window supplies. It stands for any other field in
/// the window that has its own typed history.
private struct OrdinaryUndoTextView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSTextView {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 60))
        textView.allowsUndo = true
        textView.isRichText = false
        textView.setAccessibilityLabel("Ordinary")
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {}
}

/// Two composers in one window, each with its own draft binding, and an
/// ordinary text view with its own undo history.
private struct TwinComposerHarness: View {
    let first: ComposerBox
    let second: ComposerBox
    private let firstHandle = APIChatComposerHandle()
    private let secondHandle = APIChatComposerHandle()

    init(first: ComposerBox, second: ComposerBox) {
        self.first = first
        self.second = second
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            composer(first, label: "First", handle: firstHandle)
            composer(second, label: "Second", handle: secondHandle)
            OrdinaryUndoTextView().frame(width: 360, height: 60)
        }
    }

    private func composer(_ box: ComposerBox, label: String, handle: APIChatComposerHandle) -> some View {
        APIChatComposerTextView(
            text: Binding(get: { box.text }, set: { box.text = $0; box.textWrites += 1 }),
            height: Binding(get: { box.height }, set: { box.height = $0; box.heightWrites += 1 }),
            accessibilityLabel: label,
            isEditable: true,
            handle: handle,
            onSubmit: {}
        )
        .frame(width: 360, height: 120)
    }
}

private enum HostedFixtureError: Error {
    case storeWrite
}

@MainActor
private final class HostedProviderStore: AIProviderStore {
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

private actor HostedChatTransport: APIChatTransport {
    private let replyData: Data
    private var requests = 0

    init(reply: String) {
        let object: [String: Any] = ["choices": [["message": ["content": reply]]]]
        replyData = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        requests += 1
        return APIChatHTTPResponse(statusCode: 200, data: replyData)
    }

    func callCount() -> Int { requests }
}
