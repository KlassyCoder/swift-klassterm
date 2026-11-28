import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flightdeck

/// Pane Actions slice 2, rows H16 and U-2: the compact header takes a
/// fixed, small height and leaves the rest of the window to the terminal.
///
/// **The defect this pins (plan section 1.1, measured).** A `Divider()`
/// inside an `HStack` is vertically flexible, so a `VStack` holding that
/// header above a flexible `NSViewRepresentable` splits the spare height
/// between them: at 900x600 the old layout left the terminal 280 pt.
///
/// **The composition is the console's, reduced to what decides the
/// split.** `ConsoleRootView` stacks the header above
/// `PaneTerminalAttachment`, an `NSViewRepresentable` that takes all the
/// space it is offered. `ExpandingProbe` stands in for it and records the
/// frame AppKit gave its view. The header's trailing content here is four
/// borderless icon buttons and one labelled button, the shape section 4.2
/// names; the real trailing views need a live workspace and are MP-H1's.
///
/// **U-2: does `NSHostingView` lay out under the xctest host at all?**
/// Measured yes in a standalone `swiftc` process, unknown under the test
/// host. So every measurement runs beside two controls in the same body:
/// the known-tall shape (Dividers, no `fixedSize`) must measure tall and
/// the known-fixed shape must measure short. If either control fails,
/// the host is not laying out the way the measurement assumes, and the
/// plan's instruction is to DELETE this probe, not skip it or loosen it;
/// the header is then covered by MP-H1 alone.
///
/// **The bound.** Section 4.2 asks for "about 24 pt". The probe allows a
/// header up to 36 pt (terminal at least 564 of 600), which is far from
/// the defect's roughly 300 pt split and leaves room for control
/// metrics to differ between macOS releases, and requires at least 12 pt
/// so an empty header cannot pass.
@MainActor
@Suite("Compact header hosting probe (Pane Actions slice 2, H16/U-2)")
struct CompactHeaderHostingProbeTests {
    static let windowSize = CGSize(width: 900, height: 600)
    static let maximumHeaderHeight: CGFloat = 36
    static let minimumHeaderHeight: CGFloat = 12
    /// The tall control must leave the terminal less than this. The
    /// measured defect left 280 pt of 600 with a footer; without one it is
    /// still about half.
    static let tallControlTerminalCeiling: CGFloat = 450

    /// Records the frame AppKit assigned to the representable's view.
    @MainActor
    final class FrameRecorder {
        weak var view: NSView?
        var height: CGFloat { view?.frame.height ?? -1 }
    }

    /// Takes every point it is offered, like `PaneTerminalAttachment`.
    struct ExpandingProbe: NSViewRepresentable {
        let recorder: FrameRecorder

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            recorder.view = view
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    /// Lays `header` out above an `ExpandingProbe` in a never-shown window
    /// of `windowSize`, and returns the probe's height.
    private func terminalHeight<Header: View>(below header: Header, in size: CGSize = CompactHeaderHostingProbeTests.windowSize) throws -> CGFloat {
        let recorder = FrameRecorder()
        let root = VStack(spacing: 0) {
            header
            ExpandingProbe(recorder: recorder)
        }
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        // Never shown and never closed by AppKit: held for this call and
        // released by ARC (`macos-ui-gotchas.md`'s NSWindow double-free rule).
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        try #require(recorder.view != nil, "the representable's view was never made - the hosting view did not build its body")
        return recorder.height
    }

    private func tallControl() -> some View {
        HStack {
            Text("cwd: /tmp/probe")
            Divider()
            Text("Size: 120x40")
            Divider()
            Text("PID: 4242")
            Divider()
            Text("Status: Running")
            Spacer()
        }
        .font(.caption)
        .padding(6)
    }

    private var sampleModel: PaneHeaderModel {
        sampleModel(statusText: "Running")
    }

    private func sampleModel(statusText: String) -> PaneHeaderModel {
        PaneHeaderModel(title: "swift-flightdeck", folderPath: "/tmp/probe/swift-flightdeck", statusText: statusText, sizeText: "120x40", pidText: "PID 4242", kindSymbol: "asterisk", kindAccessibilityLabel: "Claude Code")
    }

    /// Section 4.2's trailing controls: four borderless icon buttons and
    /// the labelled Needs-you button.
    private func sampleHeader(statusText: String) -> some View {
        CompactPaneHeader(model: sampleModel(statusText: statusText)) {
            ForEach(PaneAction.allCases) { action in
                Button {} label: { Image(systemName: "square") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(action.rawValue)
            }
            Button {} label: { Label("Needs you: 0", systemImage: "exclamationmark.triangle.fill") }
        }
    }

    /// **Rows H16 and U-2.** The real `CompactPaneHeader`, with section
    /// 4.2's trailing controls, leaves the terminal at least 564 of 600
    /// pt, and is itself at least 12 pt tall; the two controls in the same
    /// body prove the host lays out and can see the defect.
    ///
    /// Production edit that makes it fail: put a `Divider()` back into
    /// the header's `HStack` without `.fixedSize(horizontal: false,
    /// vertical: true)`. **RED at the stub**: the stub's body is the old
    /// Divider-separated shape, so the terminal gets about half the window.
    @Test func theCompactHeaderLeavesTheTerminalAllButAboutTwentyFourPoints() throws {
        let tall = try terminalHeight(below: tallControl())
        let fixed = try terminalHeight(below: tallControl().fixedSize(horizontal: false, vertical: true))
        try #require(tall < Self.tallControlTerminalCeiling, "U-2 anti-vacuity: the known-tall header left the terminal \(tall) pt of \(Self.windowSize.height); the host is not reproducing the defect, so this probe cannot see it - delete the probe (plan row U-2)")
        try #require(fixed >= Self.windowSize.height - Self.maximumHeaderHeight, "U-2 anti-vacuity: the known-fixed header left the terminal only \(fixed) pt; the bound is unreachable under this host - delete the probe (plan row U-2)")

        let header = CompactPaneHeader(model: sampleModel) {
            ForEach(PaneAction.allCases) { action in
                Button {} label: { Image(systemName: "square") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(action.rawValue)
            }
            Button {} label: { Label("Needs you: 0", systemImage: "exclamationmark.triangle.fill") }
        }
        let terminal = try terminalHeight(below: header)
        let headerHeight = Self.windowSize.height - terminal

        #expect(headerHeight <= Self.maximumHeaderHeight, "the compact header took \(headerHeight) pt; the terminal got \(terminal) of \(Self.windowSize.height)")
        #expect(headerHeight >= Self.minimumHeaderHeight, "the compact header is \(headerHeight) pt, too short to hold its text")
    }

    /// The narrowest content area the app allows: `ConsoleRootView`'s
    /// `.frame(minWidth: 720, minHeight: 420)` less the rail's
    /// `.frame(minWidth: 200, ...)` in `WorkstreamRailView`. The
    /// `HSplitView` divider (about 1 pt) is ignored, which only makes this
    /// width 1 pt more generous than the real one.
    static let minimumContentSize = CGSize(width: 720 - 200, height: 420)

    /// **Review finding 6 (rows H16/MP-H1 at the edge).** A long status,
    /// here a 300-character pre-flight failure in
    /// `PaneSessionState.preflightFailed`'s own `"Pre-flight failed: "`
    /// shape, in the narrowest content area the app allows, must not grow
    /// the header past 36 pt: the status truncates on one line rather than
    /// wrapping. Anti-vacuity in the same body: the known-fixed control
    /// still measures under the bound at this size, and the short status
    /// header does too, so a red here is the long text and nothing else.
    ///
    /// Production edit that makes it fail: drop `.lineLimit(1)` from the
    /// status `Text` (or never add it). **RED at f8df46a (predicted)**:
    /// the status `Text` has no line limit, so under
    /// `.fixedSize(horizontal: false, vertical: true)` it wraps to many
    /// lines and the header measures far above 36 pt.
    @Test func aLongStatusInTheNarrowestWindowKeepsTheHeaderToOneRow() throws {
        let size = Self.minimumContentSize
        let fixed = try terminalHeight(below: tallControl().fixedSize(horizontal: false, vertical: true), in: size)
        try #require(fixed >= size.height - Self.maximumHeaderHeight, "anti-vacuity: the known-fixed header left only \(fixed) pt of \(size.height) at the minimum size; the bound is unreachable here")
        let short = try terminalHeight(below: sampleHeader(statusText: "Running"), in: size)
        try #require(size.height - short <= Self.maximumHeaderHeight, "premise: the short-status header already exceeds the bound at the minimum size (\(size.height - short) pt), so the long-status assertion would not isolate the status text")

        let longStatus = "Pre-flight failed: " + String(repeating: "x", count: 300)
        let terminal = try terminalHeight(below: sampleHeader(statusText: longStatus), in: size)
        let headerHeight = size.height - terminal

        #expect(headerHeight <= Self.maximumHeaderHeight, "a 319-character status grew the header to \(headerHeight) pt at \(size.width) pt wide")
        #expect(headerHeight >= Self.minimumHeaderHeight, "the header is \(headerHeight) pt, too short to hold its text")
    }
}
