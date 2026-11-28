import AppKit
import Foundation
import os
import SwiftTerm

/// `PaneSession`'s `TerminalViewDelegate` conformance - the load-bearing
/// four wired here are keystrokes out (`send`), geometry (`sizeChanged`),
/// title (`setTerminalTitle`), and reported cwd (`hostCurrentDirectoryUpdate`).
///
/// **All 11 methods are implemented explicitly, even though 5 have macOS
/// defaults** (`Mac/MacTerminalView.swift:3580` in the SwiftTerm v1.20.0
/// checkout: `requestOpenLink`, `bell`, `iTermContent`, `clipboardCopy`,
/// `clipboardRead`). That default extension is a hazard, not a saving: a
/// mistyped signature on any of those 5 compiles silently and falls back to
/// the library's own behavior instead of failing to build - `bell` beeps
/// through `NSSound.beep()`, `requestOpenLink` opens the URL directly. If
/// this app's behavior on any of those five ever looks wrong, "the library
/// default silently fired" is the first thing to check.
///
/// `nonisolated`, hopping via `MainActor.assumeIsolated`: `TerminalViewDelegate`
/// is a plain, non-actor-isolated protocol from a `swiftLanguageModes: [.v5]`
/// package, but `TerminalView`'s own delivery of these callbacks always
/// happens on the main thread (it is an `NSView`), so the isolation
/// assertion is legitimate rather than a workaround.
extension PaneSession: TerminalViewDelegate {
    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        MainActor.assumeIsolated {
            // `force: false` explicitly - `applyWindowSize`'s default is
            // `true` (see its own doc comment). This callback can fire
            // repeatedly for the same resolved grid size during a live
            // window drag; skipping a no-op ioctl here is safe since
            // nothing about the pty changes when the grid doesn't.
            self.applyWindowSize(context: "sizeChanged(\(newCols)x\(newRows))", force: false)
        }
    }

    nonisolated func setTerminalTitle(source: TerminalView, title: String) {
        MainActor.assumeIsolated {
            self.lastTitle = title
        }
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        MainActor.assumeIsolated {
            self.lastReportedDirectory = directory
        }
    }

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        MainActor.assumeIsolated {
            // P5.1: this callback is the emulator's ENTIRE outbound channel,
            // not a keystroke callback. User input reaches it through
            // `AppleTerminalView.send(data:)`; the emulator's own reports
            // (focus, mouse, device responses) reach it through
            // `MacTerminalView.send(source:data:)`, which
            // `FlightdeckTerminalView` overrides and routes to
            // `sendEmulatorReport` INSTEAD of here. So by the time this runs,
            // only the user-input funnel is left. Forwards to
            // `sendFromKeyboard(_:)` rather than calling `port.send(data:)`
            // directly, purely so the keystroke path can be tested - see
            // that method's doc comment.
            self.sendFromKeyboard(data)
        }
    }

    // Deliberate no-ops, not omissions: P1 has no scroll-position indicator,
    // no visual-change tracking, and no iTerm2-proprietary content handler
    // to feed. Implemented explicitly anyway, per the delegate-default trap
    // documented above - an accidental typo here must fail to compile, not
    // silently fall back to a default that happens to also be a no-op.

    nonisolated func scrolled(source: TerminalView, position: Double) {
        // Deliberate no-op.
    }

    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        // Deliberate no-op.
    }

    nonisolated func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
        // Deliberate no-op.
    }

    nonisolated func bell(source: TerminalView) {
        MainActor.assumeIsolated {
            // Does NOT call `NSSound.beep()` - see `hasPendingBell`'s doc
            // comment on `PaneSession`.
            self.hasPendingBell = true
        }
    }

    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        MainActor.assumeIsolated {
            guard let url = URL(string: link) else {
                Log.session.info("PaneSession: requestOpenLink received an unparseable link: \(link, privacy: .public)")
                return
            }
            NSWorkspace.shared.open(url)
        }
    }

    // Clipboard handling follows `MacLocalTerminalView.swift`'s own
    // `LocalProcessTerminalView` implementation (lines 113-127 in the
    // SwiftTerm v1.20.0 checkout) verbatim in shape, since that is the
    // proven behavior P1 is replacing the convenience class with.

    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        MainActor.assumeIsolated {
            guard let string = String(bytes: content, encoding: .utf8) else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([string as NSString])
        }
    }

    nonisolated func clipboardRead(source: TerminalView) -> Data? {
        MainActor.assumeIsolated {
            guard let string = NSPasteboard.general.string(forType: .string) else {
                return nil
            }
            return string.data(using: .utf8)
        }
    }
}
