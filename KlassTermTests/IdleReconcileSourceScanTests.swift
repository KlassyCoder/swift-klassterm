import Foundation
import Testing
@testable import KlassTerm

/// Idle Reconcile Delivery (plan 2026-12-22), batch B4: source scans,
/// comment-stripped through `LaunchWiringSourceScanTests.strippingComments`.
///
/// - IR60, SP7: every production `PeerReleaseGate.evaluate(` call passes the
///   release read (`releaseAttention(at:`) and none passes the rail read
///   (`attention(at:`); at least six sites (the five of today plus the
///   withheld-Return resume).
/// - IR62, the positive control's second line: `PaneSession
///   .releaseAttention(at:)` reads the main turn (`isMainTurnWorking(`),
///   never `isWorking(` (main turn OR a fresh running agent).
///
/// Both read red on the test-first stubs: the five call sites still pass
/// `attention(at:` and the stub `releaseAttention` body is `attention(at:
/// now)`.
@Suite("Idle reconcile delivery source scans")
struct IdleReconcileSourceScanTests {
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

    /// The text from the `(` at `open` through its matching `)`.
    private static func balanced(_ text: String, open: String.Index, opener: Character, closer: Character) -> Substring? {
        var depth = 0
        var index = open
        while index < text.endIndex {
            let character = text[index]
            if character == opener { depth += 1 }
            if character == closer {
                depth -= 1
                if depth == 0 { return text[open...index] }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    /// Whether `needle` occurs in `text` with no identifier character
    /// immediately before it (so `attention(at:` does not match inside
    /// `releaseAttention(at:`, and `isWorking(` does not match inside
    /// `isMainTurnWorking(`).
    static func containsToken(_ needle: String, in text: Substring) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: needle, range: searchStart..<text.endIndex) {
            if range.lowerBound == text.startIndex || !isIdentifierCharacter(text[text.index(before: range.lowerBound)]) {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    /// The scanner's own guard: the token match is boundary-aware in both
    /// directions the two scans rely on.
    ///
    /// Production edit that makes this fail: none (a test-helper guard);
    /// it fails if `containsToken` matches inside a longer identifier or
    /// misses a member access, which would make IR60 or IR62 vacuous.
    @Test func theTokenMatchIsBoundaryAware() {
        #expect(Self.containsToken("attention(at:", in: "session.attention(at: now)"[...]))
        #expect(Self.containsToken("attention(at:", in: "attention(at: now)"[...]))
        #expect(!Self.containsToken("attention(at:", in: "session.releaseAttention(at: now)"[...]))
        #expect(Self.containsToken("isWorking(", in: "attentionSignal.isWorking(at: now)"[...]))
        #expect(!Self.containsToken("isWorking(", in: "attentionSignal.isMainTurnWorking(at: now)"[...]))
    }

    /// **Row IR60, SP7.** Every `PeerReleaseGate.evaluate(` argument list in
    /// `KlassTerm/` contains `releaseAttention(at:` and no `attention(at:`;
    /// at least six such calls exist, and each argument list carries the
    /// `attention:` label (so the extraction read real arguments).
    ///
    /// Production edit that makes this fail: revert any one gate call site
    /// (Deliver now, the log row, the CR continuation, the scheduled wake,
    /// the Codex re-check, or the resume) to `session.attention(at: now)`
    /// (SP7's named falsifier); or inline the resume's gate through a helper
    /// so fewer than six literal calls remain.
    @Test func everyGateCallPassesTheReleaseRead() throws {
        var sites: [(path: String, arguments: Substring)] = []
        for file in try klasstermFiles() {
            let text = file.stripped
            var searchStart = text.startIndex
            while let range = text.range(of: "PeerReleaseGate.evaluate(", range: searchStart..<text.endIndex) {
                let open = text.index(before: range.upperBound)
                let arguments = try #require(Self.balanced(text, open: open, opener: "(", closer: ")"), "an evaluate( call in \(file.path) has no closing parenthesis")
                sites.append((file.path, arguments))
                searchStart = range.upperBound
            }
        }
        #expect(sites.count >= 6, "fewer than six PeerReleaseGate.evaluate( calls: the resume's inline gate is missing")
        for site in sites {
            #expect(site.arguments.contains("attention:"), "an evaluate( argument list has no attention: label in \(site.path)")
            #expect(site.arguments.contains("releaseAttention(at:"), "a gate call does not pass releaseAttention(at:) in \(site.path)")
            #expect(!Self.containsToken("attention(at:", in: site.arguments), "a gate call passes attention(at:) in \(site.path)")
        }
    }

    /// **Row IR62.** The body of `PaneSession.releaseAttention(at:)` calls
    /// `isMainTurnWorking(` and never `isWorking(`.
    ///
    /// Production edit that makes this fail: the plan's positive-control
    /// mutation, replacing `attentionSignal.isMainTurnWorking(at: now)` with
    /// `attentionSignal.isWorking(at: now)` in `releaseAttention(at:)`.
    @Test func theReleaseReadUsesTheMainTurnOnly() throws {
        let file = try #require(try klasstermFiles().first { $0.path == "Session/PaneSession.swift" }, "Session/PaneSession.swift exists")
        let text = file.stripped
        let signature = try #require(text.range(of: "func releaseAttention(at now: Date) -> PaneAttention"), "releaseAttention(at:) is declared with the planned signature")
        let open = try #require(text[signature.upperBound...].firstIndex(of: "{"), "releaseAttention(at:) has a body")
        let body = try #require(Self.balanced(text, open: open, opener: "{", closer: "}"), "releaseAttention(at:)'s body is balanced")
        try #require(body.count > 2, "releaseAttention(at:)'s body is empty")
        #expect(Self.containsToken("isMainTurnWorking(", in: body), "releaseAttention(at:) does not read the main turn")
        #expect(!Self.containsToken("isWorking(", in: body), "releaseAttention(at:) reads isWorking(, which includes running background agents")
    }
}
