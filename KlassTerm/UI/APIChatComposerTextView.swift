import AppKit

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
