import Foundation

/// Classifies one keystroke slice from `PaneSession.sendFromKeyboard` by
/// whether it can leave unsent text in a Claude composer. Pure: it reads
/// only the user's own bytes, never terminal output (Rule 2).
///
/// Only four exact encodings are exempt from being a draft: Return as a
/// legacy carriage return (`0x0d`) or the kitty form `ESC[13u`, and
/// Shift-Tab as legacy `ESC[Z` or the kitty form `ESC[9;2u`. Everything else
/// is a draft, including Esc and Ctrl-C by decision, Caps Lock variants,
/// Shift-Return, release events and anything unrecognised: the exemption
/// fails safe, so an unknown form keeps delivery paused rather than typing
/// over the human.
nonisolated enum ComposerKeystroke {
    nonisolated enum Kind: Equatable, Sendable, CaseIterable {
        /// Anything that can insert, remove or recall composer text.
        case draft
        /// A lone Return.
        case submit
        /// A lone Shift-Tab.
        case modeToggle
    }

    private static let carriageReturn: [UInt8] = [0x0d]
    private static let kittyReturn: [UInt8] = [0x1b, 0x5b, 0x31, 0x33, 0x75]
    private static let shiftTab: [UInt8] = [0x1b, 0x5b, 0x5a]
    private static let kittyShiftTab: [UInt8] = [0x1b, 0x5b, 0x39, 0x3b, 0x32, 0x75]

    /// Exact equality only, with the length checked first so a huge slice
    /// never reaches a comparison. A prefix, suffix or concatenation of the
    /// exempt forms is a draft.
    static func classify(_ slice: ArraySlice<UInt8>) -> Kind {
        guard slice.count <= kittyShiftTab.count else { return .draft }
        if slice.elementsEqual(carriageReturn) || slice.elementsEqual(kittyReturn) { return .submit }
        if slice.elementsEqual(shiftTab) || slice.elementsEqual(kittyShiftTab) { return .modeToggle }
        return .draft
    }

    /// Whether this slice stamps the session's draft clock. Exhaustive over
    /// `CLIKind`, no `default:`: only a Claude pane exempts any key; every
    /// Codex and shell keystroke is a draft keystroke, as before.
    static func isDraft(_ slice: ArraySlice<UInt8>, cli: CLIKind) -> Bool {
        switch cli {
        case .claude:
            return classify(slice) == .draft
        case .codex, .shell:
            return true
        case .hermes:
            // STUB (ship batch 1): wrong value until implementation.
            return false
        }
    }
}
