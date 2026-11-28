import Foundation
import Testing
@testable import Flightdeck

/// Auto-Deliver Default Setting, Batch C: source scans over `Flightdeck/`,
/// comment-stripped via `LaunchWiringSourceScanTests.strippingComments`
/// (string literals kept). Rows AD15 (scan half, SP-AD6), AD27 (SP-AD7),
/// AD28 (SP-AD8) and the Settings render scan, as plan section 8's Batch C
/// items (1)-(4) list them.
///
/// Every scan has a vacuity guard: the walk must see the real tree (more
/// than 100 Swift files), each named file must be found, and each
/// extracted function body must be found and hold a token it is known to
/// contain, so no assertion here can pass by scanning nothing.
@Suite("Auto-deliver default: source scans (Batch C)")
struct AutoDeliverDefaultSourceScanTests {
    private struct ScannedFile {
        let path: String
        let stripped: String
    }

    private func flightdeckFiles() throws -> [ScannedFile] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Flightdeck", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil), "could not enumerate Flightdeck/")
        var files: [ScannedFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            files.append(ScannedFile(path: relative, stripped: LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))))
        }
        try #require(files.count > 100, "the walk found too few files to be the real tree")
        return files
    }

    private func file(_ path: String, in files: [ScannedFile]) throws -> ScannedFile {
        try #require(files.first { $0.path == path }, "\(path) exists")
    }

    /// The brace-balanced body (from the first `{` after `start`).
    private static func body(in text: String, from start: String.Index) -> Substring? {
        guard let open = text[start...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < text.endIndex {
            let character = text[index]
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 { return text[open...index] }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// The body of the one `func <name>(` declared across the
    /// `Workspace/PaneWorkspace*` files. Requires exactly one declaration.
    private func workspaceFunctionBody(_ name: String, in files: [ScannedFile]) throws -> Substring {
        let needle = "func \(name)("
        let declaring = files.filter { $0.path.hasPrefix("Workspace/PaneWorkspace") && $0.stripped.contains(needle) }
        try #require(declaring.count == 1, "\(needle) is declared in exactly one PaneWorkspace file: \(declaring.map(\.path))")
        let scanned = try #require(declaring.first, "\(needle) has a declaring file")
        let start = try #require(scanned.stripped.range(of: needle), "\(needle) is found")
        return try #require(Self.body(in: scanned.stripped, from: start.lowerBound), "\(needle) has a body")
    }

    // MARK: - AD15 (SP-AD6)

    /// **Row AD15, scan half, SP-AD6.** The bodies of
    /// `scheduleAutoDeliverIfNeeded` and `runScheduledAutoDeliver` each ask
    /// `autoDeliverMayNudge(` (which folds in the read-only refusal) and
    /// neither asks `autoDeliverWhenIdle(` directly. Vacuity: each body is
    /// found, in one `PaneWorkspace` file, and holds `waitingCounts(`, which
    /// both bodies are known to call.
    ///
    /// Production edit that makes this fail: either call site reverting to
    /// `messages.autoDeliverWhenIdle(paneID:)`.
    @Test func theSchedulerAndContinuationAskMayNudge() throws {
        let files = try flightdeckFiles()
        for name in ["scheduleAutoDeliverIfNeeded", "runScheduledAutoDeliver"] {
            let body = try workspaceFunctionBody(name, in: files)
            try #require(body.contains("waitingCounts("), "vacuity: \(name)'s extracted body does not hold its known waitingCounts( call")
            #expect(body.contains("autoDeliverMayNudge("), "\(name) does not ask autoDeliverMayNudge(")
            #expect(!body.contains("autoDeliverWhenIdle("), "\(name) still asks autoDeliverWhenIdle( directly")
        }
    }

    // MARK: - AD27 (SP-AD7)

    /// **Row AD27, SP-AD7.** (1) The store's `.setAutoDeliverDefault(` is
    /// called, outside `Store/PeerMessageStore.swift`, only from
    /// `Messaging/MessageCenter.swift` (and is called there). (2) The
    /// center's `.setAutoDeliverWhenIdleDefault(` is called at least once,
    /// and only from `Workspace/PaneWorkspace*` files, so the default always
    /// reaches the store through the workspace setter that runs the
    /// schedule sweep. Vacuity: the store file declares
    /// `func setAutoDeliverDefault(` and the center file declares
    /// `func setAutoDeliverWhenIdleDefault(`, so the tokens are the real
    /// names.
    ///
    /// Production edit that makes this fail: a view (or `FlightdeckApp`)
    /// calling `messages.setAutoDeliverWhenIdleDefault` directly; a load
    /// path writing the default through the store.
    @Test func onlyTheWorkspaceWritesTheDefault() throws {
        let files = try flightdeckFiles()
        let store = try file("Store/PeerMessageStore.swift", in: files)
        try #require(store.stripped.contains("func setAutoDeliverDefault("), "vacuity: the store declares setAutoDeliverDefault(")
        let center = try file("Messaging/MessageCenter.swift", in: files)
        try #require(center.stripped.contains("func setAutoDeliverWhenIdleDefault("), "vacuity: the center declares setAutoDeliverWhenIdleDefault(")

        let storeWriters = files.filter { scanned in
            scanned.path != "Store/PeerMessageStore.swift" && scanned.stripped.contains(".setAutoDeliverDefault(")
        }.map(\.path).sorted()
        #expect(storeWriters == ["Messaging/MessageCenter.swift"], "store default writers: \(storeWriters)")

        let centerWriters = files.filter { $0.stripped.contains(".setAutoDeliverWhenIdleDefault(") }.map(\.path).sorted()
        #expect(!centerWriters.isEmpty, "nothing calls setAutoDeliverWhenIdleDefault")
        #expect(centerWriters.allSatisfy { $0.hasPrefix("Workspace/PaneWorkspace") }, "setAutoDeliverWhenIdleDefault callers: \(centerWriters)")
    }

    // MARK: - AD28 (SP-AD8, Rule 1)

    /// **Row AD28, SP-AD8.** `UI/PeerMessagingSettingsView.swift` contains
    /// no `workspace` in any case, and `UI/SettingsView.swift` contains no
    /// `workspace.` token, while `SettingsView` does render
    /// `PeerMessagingSettingsView(` (the paired positive: the view the
    /// absence is asserted of is actually the one Settings shows).
    /// Vacuity: the view file declares `struct PeerMessagingSettingsView`
    /// and `SettingsView` declares `struct SettingsView`.
    ///
    /// Production edit that makes this fail: `PeerMessagingSettingsView`
    /// taking a `PaneWorkspace` (or `SettingsView` reading `workspace.` to
    /// feed it).
    @Test func theMessagingSettingsViewHoldsNoWorkspace() throws {
        let files = try flightdeckFiles()
        let view = try file("UI/PeerMessagingSettingsView.swift", in: files)
        try #require(view.stripped.contains("struct PeerMessagingSettingsView"), "vacuity: the view is declared")
        let settings = try file("UI/SettingsView.swift", in: files)
        try #require(settings.stripped.contains("struct SettingsView"), "vacuity: SettingsView is declared")

        #expect(!view.stripped.lowercased().contains("workspace"), "PeerMessagingSettingsView mentions a workspace")
        #expect(!settings.stripped.contains("workspace."), "SettingsView reads workspace.")
        #expect(settings.stripped.contains("PeerMessagingSettingsView("), "SettingsView does not render PeerMessagingSettingsView")
    }

    // MARK: - Settings render scan (step 6, AD14's view half)

    /// **Plan step 6, AD14's Settings half.** `PeerMessagingSettingsView`
    /// renders a `Toggle(` and disables it with `.disabled(` on the
    /// center's `isReadOnly`, and `SettingsView` renders the view. Vacuity:
    /// the view file is found and declares its `body`.
    ///
    /// Production edit that makes this fail: drop the toggle; drop
    /// `.disabled(messages.isReadOnly)` (a read-only database would offer a
    /// switch whose writes are refused); leave the tab out of `SettingsView`.
    @Test func theSettingsTabRendersTheDefaultToggle() throws {
        let files = try flightdeckFiles()
        let view = try file("UI/PeerMessagingSettingsView.swift", in: files)
        try #require(view.stripped.contains("var body"), "vacuity: the view declares its body")
        let settings = try file("UI/SettingsView.swift", in: files)

        #expect(view.stripped.contains("Toggle("), "no Toggle( in PeerMessagingSettingsView")
        #expect(view.stripped.contains(".disabled("), "no .disabled( in PeerMessagingSettingsView")
        #expect(view.stripped.contains("isReadOnly"), "the toggle is not disabled on isReadOnly")
        #expect(settings.stripped.contains("PeerMessagingSettingsView("), "SettingsView does not render PeerMessagingSettingsView")
    }

    // MARK: - Plan Amendment 1: the unreadable-choices caption

    /// **Plan Amendment 1, section 6 (SP-AD11's Settings half).**
    /// `PeerMessagingSettingsView` reads `autoDeliverOverridesUnavailable`,
    /// so Settings can say that some panes' own choices could not be read.
    /// A presence pin only; the caption text is not pinned. Vacuity: the
    /// view file is found and declares its `body` and `struct
    /// PeerMessagingSettingsView`.
    ///
    /// Production edit that makes this fail: dropping the caption's
    /// condition from the view (the user sees the default ON while every
    /// pane silently reads OFF, with no reason given).
    @Test func theSettingsTabExplainsUnreadableChoices() throws {
        let files = try flightdeckFiles()
        let view = try file("UI/PeerMessagingSettingsView.swift", in: files)
        try #require(view.stripped.contains("struct PeerMessagingSettingsView"), "vacuity: the view is declared")
        try #require(view.stripped.contains("var body"), "vacuity: the view declares its body")
        #expect(view.stripped.contains("autoDeliverOverridesUnavailable"), "PeerMessagingSettingsView does not read autoDeliverOverridesUnavailable")
    }
}
