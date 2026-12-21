import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Slice C: source scans (comment-stripped, via
/// `LaunchWiringSourceScanTests.strippingComments`).
///
/// - RG10: `PeerReleaseGate.classify` has no `default` and no `@unknown`, so
///   a new `PaneAttention` case fails to compile until it is classified
///   (the compiler is the primary guard; this catches the obvious "fix").
/// - SP-2 / SP-19: every production `sendProgrammatically(` call sits in a
///   `PaneWorkspace` file, inside a function that also calls
///   `PeerReleaseGate.evaluate(`, and that function writes only the nudge
///   line or a CR.
/// - SP-17: only `MessageCenter` writes the toggle to the store, and only
///   the workspace's own setter calls `setAutoDeliverWhenIdle`.
/// - SP-16: the two new views hold no `PaneWorkspace` reference. The Rule 1
///   roster itself stays pinned by `WindowScopedSelectionSourceScanTests`,
///   unchanged.
/// - Peer draft stall R75 and R106: the retry policy is an exhaustive switch,
///   and the refusal log names no peer content. Both read red until the
///   retry is implemented.
///
/// The `classify` and view scans assert absence and read green on the
/// test-first stubs (declared); the call-site scans require at least one
/// call site and read red until release is implemented.
@Suite("Peer release source scans (Slice C)")
struct PeerReleaseSourceScanTests {
    private struct ScannedFile {
        let path: String
        let stripped: String
    }

    private func klasstermFiles() throws -> [ScannedFile] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("KlassTerm", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil), "could not enumerate KlassTerm/")
        var files: [ScannedFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            files.append(ScannedFile(path: relative, stripped: LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))))
        }
        try #require(files.count > 100, "the walk found too few files to be the real tree")
        return files
    }

    private func file(_ path: String) throws -> ScannedFile {
        try #require(try klasstermFiles().first { $0.path == path }, "\(path) exists")
    }

    /// The brace-balanced body (from the first `{` after `start`) that
    /// begins at `start` in `text`.
    private static func body(in text: String, from start: String.Index) -> Range<String.Index>? {
        guard let open = text[start...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < text.endIndex {
            let character = text[index]
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 { return open..<text.index(after: index) }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// The innermost `func` whose body contains `position`.
    private static func enclosingFunction(in text: String, containing position: String.Index) -> Substring? {
        var searchEnd = position
        while let funcRange = text.range(of: "func ", options: .backwards, range: text.startIndex..<searchEnd) {
            if let bodyRange = body(in: text, from: funcRange.lowerBound), bodyRange.contains(position) {
                return text[funcRange.lowerBound..<bodyRange.upperBound]
            }
            searchEnd = funcRange.lowerBound
        }
        return nil
    }

    // MARK: - RG10

    /// **RG10.** `classify`'s body has no `default` and no `@unknown`.
    /// Non-vacuity: the body is found and names `.idle`.
    ///
    /// Production edit that makes this fail: `default: return
    /// .atInputPrompt`.
    @Test func classifyHasNoDefaultArm() throws {
        let gate = try file("Messaging/PeerReleaseGate.swift")
        let start = try #require(gate.stripped.range(of: "static func classify("), "classify is declared")
        let range = try #require(Self.body(in: gate.stripped, from: start.lowerBound), "classify has a body")
        let classifyBody = gate.stripped[range]
        #expect(classifyBody.contains("case .idle"))
        #expect(!classifyBody.contains("default"))
        #expect(!classifyBody.contains("@unknown"))
    }

    // MARK: - Peer draft stall: R75 (SP9), R106 (SP16)

    /// **Row R75, SP9.** `PeerAutoDeliverRetry.isRetryable`'s body switches
    /// on the block with no `default` and no `@unknown`, so a new
    /// `PeerReleaseBlock` case fails to compile until it is classified, and
    /// names the four blocks that decide the policy: `.working` and
    /// `.needsYou` (retried) and `.possibleDraft` and `.nudgePending` (never
    /// retried). The switch subject is pinned as `switch block {`, so a
    /// stray `.working` elsewhere cannot satisfy it. Non-vacuity: the body
    /// is found and contains the pinned switch.
    ///
    /// Production edit that makes this fail: `default: return false`;
    /// `return block == .working || block == .needsYou` (no switch).
    @Test func theRetryPolicyIsAnExhaustiveSwitch() throws {
        let gate = try file("Messaging/PeerReleaseGate.swift")
        let start = try #require(gate.stripped.range(of: "static func isRetryable("), "isRetryable is declared")
        let range = try #require(Self.body(in: gate.stripped, from: start.lowerBound), "isRetryable has a body")
        let policy = gate.stripped[range]
        #expect(policy.contains("switch block {"))
        for name in [".working", ".needsYou", ".possibleDraft", ".nudgePending"] {
            #expect(policy.contains(name), "isRetryable names \(name)")
        }
        #expect(!policy.contains("default"))
        #expect(!policy.contains("@unknown"))
    }

    /// **Row R106, SP16.** The refusal logger `deferClaudePeerWake` logs
    /// through `Log.attention.notice(` and its body names no peer content:
    /// no `.body`, `preview`, `prompt` or `releaseNudge`. Non-vacuity: the
    /// function is found and contains the log call.
    ///
    /// Production edit that makes this fail: interpolate a message body,
    /// preview or prompt into the refusal line; log at another level or
    /// through another category.
    @Test func theRefusalLogCarriesNoPeerContent() throws {
        let release = try file("Workspace/PaneWorkspace+PeerRelease.swift")
        let start = try #require(release.stripped.range(of: "func deferClaudePeerWake("), "deferClaudePeerWake is declared")
        let range = try #require(Self.body(in: release.stripped, from: start.lowerBound), "deferClaudePeerWake has a body")
        let helper = release.stripped[range]
        #expect(helper.contains("Log.attention.notice("))
        for forbidden in [".body", "preview", "prompt", "releaseNudge"] {
            #expect(!helper.contains(forbidden), "deferClaudePeerWake names \(forbidden)")
        }
    }

    // MARK: - SP-2, SP-19

    /// **SP-2 and SP-19 by name.** Every production `sendProgrammatically(`
    /// call (there is at least one) is in a `Workspace/PaneWorkspace` file,
    /// inside a function that also calls `PeerReleaseGate.evaluate(` and
    /// writes the nudge line or a CR (`releaseNudge`, `0x0d`/`0x0D`, or
    /// `"\r"`).
    ///
    /// Production edit that makes this fail: a new, un-gated call site; a
    /// call site outside the workspace (a view pasting text).
    @Test func sendProgrammaticallyCallersAreGatedAndCarryNoPeerText() throws {
        var callSites = 0
        for scanned in try klasstermFiles() {
            var searchStart = scanned.stripped.startIndex
            while let hit = scanned.stripped.range(of: "sendProgrammatically(", range: searchStart..<scanned.stripped.endIndex) {
                searchStart = hit.upperBound
                let lineStart = scanned.stripped[..<hit.lowerBound].lastIndex(of: "\n") ?? scanned.stripped.startIndex
                if scanned.stripped[lineStart..<hit.lowerBound].contains("func ") { continue }
                callSites += 1
                #expect(scanned.path.hasPrefix("Workspace/PaneWorkspace"), "sendProgrammatically is called from \(scanned.path)")
                let function = Self.enclosingFunction(in: scanned.stripped, containing: hit.lowerBound)
                #expect(function?.contains("PeerReleaseGate.evaluate(") == true, "an un-gated sendProgrammatically call in \(scanned.path)")
                let writesOnlyNudgeOrReturn = function.map { $0.contains("releaseNudge") || $0.contains("0x0d") || $0.contains("0x0D") || $0.contains("\"\\r\"") } ?? false
                #expect(writesOnlyNudgeOrReturn, "a sendProgrammatically call in \(scanned.path) writes neither the nudge nor a CR")
            }
        }
        #expect(callSites >= 1, "no production call site: release is not implemented")
    }

    // MARK: - SP-17

    /// **SP-17's write path.** The store's `setAutoDeliver(` is called only
    /// from `Messaging/MessageCenter.swift`, and `setAutoDeliverWhenIdle(`
    /// only from `Workspace/PaneWorkspace` files (the one setter the toggle
    /// UI reaches). Each has at least one call.
    ///
    /// Production edit that makes this fail: a view or a load path writing
    /// the toggle directly.
    @Test func onlyTheWorkspaceSetterWritesTheToggle() throws {
        let files = try klasstermFiles()
        let storeWriters = files.filter { scanned in
            scanned.path != "Store/PeerMessageStore.swift" && scanned.stripped.contains(".setAutoDeliver(")
        }.map(\.path)
        #expect(storeWriters == ["Messaging/MessageCenter.swift"], "store toggle writers: \(storeWriters)")
        let centerWriters = files.filter { scanned in
            scanned.stripped.contains(".setAutoDeliverWhenIdle(")
        }.map(\.path)
        #expect(!centerWriters.isEmpty, "nothing calls setAutoDeliverWhenIdle")
        #expect(centerWriters.allSatisfy { $0.hasPrefix("Workspace/PaneWorkspace") }, "setAutoDeliverWhenIdle callers: \(centerWriters)")
    }

    // MARK: - SP-16

    /// **SP-16.** `MessageLogPopover` and `PeerWaitingBadge` take values: no
    /// `PaneWorkspace` and no `workspace` reference in their code.
    ///
    /// Production edit that makes this fail: read `workspace.messages` in
    /// the popover.
    @Test func theMessagingViewsHoldNoWorkspaceReference() throws {
        for path in ["UI/MessageLogPopover.swift", "UI/PeerWaitingBadge.swift"] {
            let view = try file(path)
            #expect(view.stripped.contains("struct "), "\(path) declares its view")
            #expect(!view.stripped.contains("PaneWorkspace"), "\(path)")
            #expect(!view.stripped.lowercased().contains("workspace"), "\(path)")
        }
    }
}
