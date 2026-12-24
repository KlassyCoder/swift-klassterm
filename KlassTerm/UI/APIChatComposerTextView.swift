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

    /// STUB (test-first): sentinel `true` whatever the text view holds.
    var hasMarkedText: Bool { true }
}

/// STUB (test-first): no key-equivalent or keyDown handling, no height
/// reporting. `onSubmit` is stored and never called.
final class APIChatComposerNSTextView: NSTextView {
    var onSubmit: (() -> Void)?
}

struct APIChatComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let accessibilityLabel: String
    let isEditable: Bool
    let handle: APIChatComposerHandle
    let onSubmit: () -> Void

    /// STUB (test-first): a plain scroll view around an
    /// `APIChatComposerNSTextView` with no delegate, no binding writes, no
    /// handle registration, and no configuration from the parameters.
    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let textView = APIChatComposerNSTextView(frame: .zero)
        textView.autoresizingMask = [.width]
        scrollView.documentView = textView
        return scrollView
    }

    /// STUB (test-first): writes nothing.
    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
