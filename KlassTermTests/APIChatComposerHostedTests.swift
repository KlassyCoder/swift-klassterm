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
    /// override.
    @Test func heldCommandReturnSubmitsOnceAndConsumesRepeats() async throws {
        let s = try await Self.standalone()
        defer { s.close() }
        let first = try Self.event(s.host.window, flags: .command)
        let repeated = try Self.event(s.host.window, flags: .command, isARepeat: true)

        Self.dispatch(first, to: s.textView)
        #expect(s.box.firstSubmits == 1, "the first chord submits")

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
    /// edits, with the same yield, on a plain `NSTextView` in a scroll view
    /// of the same width and height: AppKit's cost alone. The difference is
    /// the composer's own overhead.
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
        let control = try Self.plainControl(font: try #require(s.textView.font, "premise: the composer has a font"),
            width: 360, height: s.box.height)
        defer { control.window.close() }
        control.textView.insertText(paste, replacementRange: NSRange(location: 0, length: 0))
        try await Self.settle(window: control.window)
        try #require(control.textView.string.utf8.count == 262_144, "premise: the control received the whole paste")
        try #require(control.textView.delegate == nil, "premise: the control has no delegate")
        let controlTiming = try await Self.timeEdits(on: control.textView)
        print("API_CHAT_COMPOSER_BASELINE bytes=262144 edits=50 medianMs=\(controlTiming.median) maxMs=\(controlTiming.maximum)")
        #expect(s.box.textWrites - writesBefore == 50, "each edit went through textDidChange")
        #expect(s.box.text.utf8.count == 262_144)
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

    /// A delegate-less `NSTextView` in a scroll view inside a window set up
    /// like `Host` (titled, offscreen, 600 x 400).
    private static func plainControl(
        font: NSFont,
        width: CGFloat,
        height: CGFloat
    ) throws -> (window: NSWindow, textView: NSTextView) {
        let scroll = NSTextView.scrollableTextView()
        let textView = try #require(scroll.documentView as? NSTextView, "premise: the control has a text view")
        textView.font = font
        scroll.hasVerticalScroller = true
        scroll.frame = NSRect(x: 0, y: 0, width: width, height: height)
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
