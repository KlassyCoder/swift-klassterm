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
/// - AR18 (Amendment 1, D11): every `block=`/`gate=` log line in
///   `PaneWorkspace+PeerRelease.swift` appends the `workingCause(` helper.
///
/// IR60 and IR62 read red on the plan's test-first stubs: the five call
/// sites still passed `attention(at:` and the stub `releaseAttention` body
/// was `attention(at: now)`. AR18 reads red on Amendment 1's stubs: no log
/// line appends the helper yet.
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

    /// **Row AR18 (D11), Amendment 1 batch B9.** In the comment-stripped
    /// `Workspace/PaneWorkspace+PeerRelease.swift`, every
    /// `Log.attention.notice(` argument list that carries `block=` or `gate=`
    /// also calls `workingCause(` (the step A5 helper that appends
    /// ` cause=<clause> age=<s>`); at least eight such lines exist (two in the
    /// CR and resume paths, six in `deferClaudePeerWake`); and the helper's
    /// body reads `releaseWorkingCause(at:` and carries the ` cause=` literal.
    ///
    /// This pins the helper call rather than the literal `cause=` in each log
    /// line: under step A5 the ` cause=` text lives in the helper's return
    /// value, not in the log literal, so the amendment's "also has `cause=`"
    /// wording would fail a correct implementation.
    ///
    /// Production edit that makes this fail: leave any one of the eight log
    /// lines without the helper (the stub leaves all eight); delete the
    /// helper; or have it build the cause without `releaseWorkingCause(at:`.
    @Test func everyWorkingRefusalLogNamesItsCause() throws {
        let file = try #require(try klasstermFiles().first { $0.path == "Workspace/PaneWorkspace+PeerRelease.swift" }, "Workspace/PaneWorkspace+PeerRelease.swift exists")
        let text = file.stripped
        var sites: [Substring] = []
        var searchStart = text.startIndex
        while let range = text.range(of: "Log.attention.notice(", range: searchStart..<text.endIndex) {
            let open = text.index(before: range.upperBound)
            let arguments = try #require(Self.balanced(text, open: open, opener: "(", closer: ")"), "a Log.attention.notice( call has no closing parenthesis")
            if arguments.contains("block=") || arguments.contains("gate=") {
                sites.append(arguments)
            }
            searchStart = range.upperBound
        }
        #expect(sites.count >= 8, "fewer than eight block= or gate= log lines were found in PaneWorkspace+PeerRelease.swift")
        for site in sites {
            #expect(Self.containsToken("workingCause(", in: site), "a block= or gate= log line does not append workingCause(")
        }
        let signature = try #require(text.range(of: "func workingCause("), "the workingCause( helper is not declared")
        let open = try #require(text[signature.upperBound...].firstIndex(of: "{"), "workingCause( has no body")
        let body = try #require(Self.balanced(text, open: open, opener: "{", closer: "}"), "workingCause('s body is not balanced")
        #expect(body.contains("releaseWorkingCause(at:"), "workingCause( does not read releaseWorkingCause(at:)")
        #expect(body.contains(" cause="), "workingCause( does not carry the cause= literal")
    }
}
