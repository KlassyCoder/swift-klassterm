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

    /// STUB (test-first): sentinel `.passThrough` for every input.
    static func action(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags,
                       hasMarkedText: Bool, isARepeat: Bool = false) -> APIChatComposerKeyAction {
        .passThrough
    }
}

nonisolated enum APIChatComposerMetrics {
    static let minimumLines = 3
    static let maximumLines = 8
    static let fallbackLineHeight: CGFloat = 17

    /// STUB (test-first): sentinel `-1`, which no clamp to a positive range produces.
    static func height(contentHeight: CGFloat, lineHeight: CGFloat,
                       verticalInset: CGFloat) -> CGFloat {
        -1
    }
}

nonisolated struct APIChatTranscriptRevision: Equatable, Sendable {
    private let stubToken: Int

    /// STUB (test-first): sentinel constant value for every transcript.
    static func make(turns: [APIChatTurnRecord]) -> APIChatTranscriptRevision {
        APIChatTranscriptRevision(stubToken: 0)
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
