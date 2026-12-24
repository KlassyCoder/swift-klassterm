import AppKit
import SwiftUI

nonisolated enum APIChatComposerKeyAction: Equatable, Sendable {
    case submit
    case passThrough
    case consume
}

nonisolated enum APIChatComposerKeyPolicy {
    static let returnKeyCode: UInt16 = 36
    static let keypadEnterKeyCode: UInt16 = 76

    /// Only exactly Command plus Return or keypad Enter submits. Caps Lock,
    /// numeric-pad, function, and device-dependent bits are ignored. Marked
    /// text (IME composition) passes through so the composition continues,
    /// and a held chord is consumed after its first event.
    static func action(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags,
                       hasMarkedText: Bool, isARepeat: Bool = false) -> APIChatComposerKeyAction {
        guard keyCode == returnKeyCode || keyCode == keypadEnterKeyCode else { return .passThrough }
        let compared: NSEvent.ModifierFlags = [.shift, .control, .option, .command]
        guard modifierFlags.intersection(compared) == [.command] else { return .passThrough }
        if hasMarkedText { return .passThrough }
        return isARepeat ? .consume : .submit
    }
}

nonisolated enum APIChatComposerMetrics {
    static let minimumLines = 3
    static let maximumLines = 8
    static let fallbackLineHeight: CGFloat = 17

    /// The composer's height: content plus the inset on both sides, clamped
    /// to three through eight lines. A line height outside (0, 200] falls
    /// back to 17 and an inset outside [0, 100] to 0, so the result is always
    /// finite. NaN and positive-infinite content give the maximum; negative
    /// content, including negative infinity, gives the minimum.
    static func height(contentHeight: CGFloat, lineHeight: CGFloat,
                       verticalInset: CGFloat) -> CGFloat {
        let line = (lineHeight > 0 && lineHeight <= 200) ? lineHeight : fallbackLineHeight
        let inset = (verticalInset >= 0 && verticalInset <= 100) ? verticalInset : 0
        let floor = CGFloat(minimumLines) * line + 2 * inset
        let ceiling = CGFloat(maximumLines) * line + 2 * inset
        if contentHeight.isNaN { return ceiling }
        return Swift.min(Swift.max(contentHeight + 2 * inset, floor), ceiling)
    }
}

/// Changes whenever the transcript should scroll to its latest turn: a turn
/// is appended, or the last turn's state, failure, or assistant text changes.
nonisolated struct APIChatTranscriptRevision: Equatable, Sendable {
    private let count: Int
    private let lastID: UUID?
    private let lastState: APIChatTurnState?
    private let lastFailureCode: APIChatFailureCode?
    private let lastAssistantBytes: Int?

    static func make(turns: [APIChatTurnRecord]) -> APIChatTranscriptRevision {
        let last = turns.last
        return APIChatTranscriptRevision(
            count: turns.count,
            lastID: last?.id,
            lastState: last?.state,
            lastFailureCode: last?.failureCode,
            lastAssistantBytes: last?.assistantBytes
        )
    }
}

/// Reports whether the composer's live text view holds IME marked text, so
/// the Send button can refuse while a composition is in progress.
@MainActor
final class APIChatComposerHandle {
    weak var textView: NSTextView?

    var hasMarkedText: Bool { textView?.hasMarkedText() ?? false }
}

/// The message field's text view. Cmd+Return (and Cmd+keypad Enter) submits
/// through `onSubmit`, but only while this view is the first responder and
/// not composing marked text; every other key goes to `NSTextView`.
final class APIChatComposerNSTextView: NSTextView {
    var onSubmit: (() -> Void)?
    /// Called when the width changes or the view lays out, so the owner can
    /// re-measure the content height.
    var onLayout: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }
        switch APIChatComposerKeyPolicy.action(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            hasMarkedText: hasMarkedText(),
            isARepeat: event.isARepeat
        ) {
        case .submit:
            onSubmit?()
            return true
        case .consume:
            return true
        case .passThrough:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard window?.firstResponder === self else {
            super.keyDown(with: event)
            return
        }
        switch APIChatComposerKeyPolicy.action(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            hasMarkedText: hasMarkedText(),
            isARepeat: event.isARepeat
        ) {
        case .submit: onSubmit?()
        case .consume: break
        case .passThrough: super.keyDown(with: event)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged { onLayout?() }
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    /// The laid-out text height, without the container inset. Layout stops
    /// once the text is taller than `limit`, so a draft of many paragraphs
    /// costs no more than the visible paragraphs. TextKit 2 lays out a whole
    /// paragraph at a time, so one very long paragraph is laid out in full;
    /// that is the same layout the text view itself performs to draw it.
    func measuredContentHeight(limit: CGFloat) -> CGFloat {
        if let layoutManager = textLayoutManager {
            var bottom: CGFloat = 0
            layoutManager.enumerateTextLayoutFragments(
                from: layoutManager.documentRange.location,
                options: [.ensuresLayout]
            ) { fragment in
                bottom = max(bottom, fragment.layoutFragmentFrame.maxY)
                return bottom <= limit
            }
            return bottom
        }
        guard let layoutManager, let container = textContainer else { return 0 }
        layoutManager.ensureLayout(for: container)
        return layoutManager.usedRect(for: container).height
    }
}

struct APIChatComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let accessibilityLabel: String
    let isEditable: Bool
    let handle: APIChatComposerHandle
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .bezelBorder

        let textView = APIChatComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 0, height: 0))
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 4, height: 5)
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isEditable = isEditable
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.string = text
        context.coordinator.syncedText = text
        textView.delegate = context.coordinator
        textView.onSubmit = onSubmit
        textView.onLayout = { [weak coordinator = context.coordinator] in coordinator?.scheduleHeightReport() }
        scrollView.documentView = textView
        context.coordinator.textView = textView
        handle.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? APIChatComposerNSTextView else { return }
        textView.onSubmit = onSubmit
        textView.isEditable = isEditable
        textView.setAccessibilityLabel(accessibilityLabel)
        // An edit made in the view is written to the binding with the very
        // string recorded in `syncedText`, so the common update (the echo of
        // that edit) is identical storage and compares in constant time. Only
        // a binding change from elsewhere reaches the full compare.
        let coordinator = context.coordinator
        guard text != coordinator.syncedText, !textView.hasMarkedText() else { return }
        coordinator.syncedText = text
        guard textView.string != text else { return }
        textView.string = text
        // A programmatic write is not recorded for undo, so the earlier
        // typing records would replay against text that is no longer there.
        if let undoManager = textView.undoManager {
            undoManager.removeAllActions(withTarget: textView)
            if let storage = textView.textStorage { undoManager.removeAllActions(withTarget: storage) }
            if undoManager.canUndo { undoManager.removeAllActions() }
        }
        coordinator.scheduleHeightReport()
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        guard let textView = scrollView.documentView as? APIChatComposerNSTextView else { return }
        textView.delegate = nil
        textView.onSubmit = nil
        textView.onLayout = nil
        if coordinator.parent.handle.textView === textView {
            coordinator.parent.handle.textView = nil
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: APIChatComposerTextView
        weak var textView: APIChatComposerNSTextView?
        /// The draft as last synchronized between the view and the binding.
        var syncedText = ""
        private var reportScheduled = false
        private var cachedLineHeight: (font: NSFont, height: CGFloat)?

        init(parent: APIChatComposerTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? APIChatComposerNSTextView else { return }
            // The edit came from the view, so the text differs from the binding
            // and no compare is needed. The storage string is bridged once and
            // made contiguous UTF-8, so the byte counts the pane takes are
            // stored lengths rather than a walk of the text.
            var string = textView.string
            string.makeContiguousUTF8()
            syncedText = string
            parent.text = string
            scheduleHeightReport()
        }

        /// Measures after the current layout or update pass, so the height
        /// binding is never written from inside either.
        func scheduleHeightReport() {
            guard !reportScheduled else { return }
            reportScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reportScheduled = false
                if let textView = self.textView { self.reportHeight(of: textView) }
            }
        }

        private func lineHeight(for font: NSFont) -> CGFloat {
            if let cached = cachedLineHeight, cached.font == font { return cached.height }
            let height = NSLayoutManager().defaultLineHeight(for: font)
            cachedLineHeight = (font, height)
            return height
        }

        /// Reports nothing while the view has no usable text width (every
        /// character would wrap; AppKit may clamp a zero-width frame to 1 pt) and writes the binding only when the height changed.
        private func reportHeight(of textView: APIChatComposerNSTextView) {
            let padding = textView.textContainer?.lineFragmentPadding ?? 0
            let usableWidth = textView.bounds.width - 2 * textView.textContainerInset.width - 2 * padding
            guard usableWidth > 0 else { return }
            let font = textView.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let line = lineHeight(for: font)
            let inset = textView.textContainerInset.height
            let limit = CGFloat(APIChatComposerMetrics.maximumLines + 1) * line
            let height = APIChatComposerMetrics.height(
                contentHeight: textView.measuredContentHeight(limit: limit),
                lineHeight: line,
                verticalInset: inset
            )
            if abs(parent.height - height) > 0.5 { parent.height = height }
        }
    }
}
