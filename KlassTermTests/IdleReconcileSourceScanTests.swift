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
///   Amendment 2 (D14(a)) raises its floor from 8 to 10.
/// - AL3 (Amendment 2, D14(a)): `releasePeerMessages` and
///   `runScheduledAutoDeliver` each log their refusal with the block and the
///   cause.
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
    /// ` cause=<clause> age=<s>`); at least ten such lines exist (two in the
    /// CR and resume paths, six in `deferClaudePeerWake`, and Amendment 2's
    /// two D14(a) refusal lines; at 551ee4f there are eight, so the raised
    /// floor is red until step B4); and the helper's body reads
    /// `releaseWorkingCause(at:` and carries the ` cause=` literal.
    ///
    /// This pins the helper call rather than the literal `cause=` in each log
    /// line: under step A5 the ` cause=` text lives in the helper's return
    /// value, not in the log literal, so the amendment's "also has `cause=`"
    /// wording would fail a correct implementation.
    ///
    /// Production edit that makes this fail: leave any one of the ten log
    /// lines without the helper; drop either D14(a) refusal line (the floor,
    /// value 8 at the I10 stub); delete the helper; or have it build the
    /// cause without `releaseWorkingCause(at:`.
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
        #expect(sites.count >= 10, "fewer than ten block= or gate= log lines were found in PaneWorkspace+PeerRelease.swift")
        for site in sites {
            #expect(Self.containsToken("workingCause(", in: site), "a block= or gate= log line does not append workingCause(")
        }
        let signature = try #require(text.range(of: "func workingCause("), "the workingCause( helper is not declared")
        let open = try #require(text[signature.upperBound...].firstIndex(of: "{"), "workingCause( has no body")
        let body = try #require(Self.balanced(text, open: open, opener: "{", closer: "}"), "workingCause('s body is not balanced")
        #expect(body.contains("releaseWorkingCause(at:"), "workingCause( does not read releaseWorkingCause(at:)")
        #expect(body.contains(" cause="), "workingCause( does not carry the cause= literal")
    }

    /// The `Log.attention.notice(` argument lists inside the body of the
    /// function whose declaration starts with `declaration`. Premise: the body
    /// is found, balanced, and holds a literal `PeerReleaseGate.evaluate(`
    /// call, so the scan reads the real gate function and not an empty span.
    private static func noticeArguments(inBodyOf declaration: String, in text: String) throws -> [Substring] {
        let signature = try #require(text.range(of: declaration), "the function is not declared with the expected signature")
        let open = try #require(text[signature.upperBound...].firstIndex(of: "{"), "the function has no body")
        let body = try #require(balanced(text, open: open, opener: "{", closer: "}"), "the function's body is not balanced")
        try #require(body.contains("PeerReleaseGate.evaluate("), "premise: the scanned body holds the gate call")
        var sites: [Substring] = []
        var searchStart = body.startIndex
        while let range = body.range(of: "Log.attention.notice(", range: searchStart..<body.endIndex) {
            let callOpen = body.index(before: range.upperBound)
            let arguments = try #require(balanced(text, open: callOpen, opener: "(", closer: ")"), "a Log.attention.notice( call has no closing parenthesis")
            sites.append(arguments)
            searchStart = range.upperBound
        }
        return sites
    }

    /// **Row AL3 (D14(a), finding 16).** In the comment-stripped
    /// `Workspace/PaneWorkspace+PeerRelease.swift`, the body of
    /// `releasePeerMessages(to:inWindow:at:)` has a `Log.attention.notice(`
    /// whose arguments contain `deliver now refused`, `block=` and a
    /// `workingCause(` call; the body of `runScheduledAutoDeliver(paneID:
    /// scheduleID:)` has one containing `scheduled refused`, `block=` and
    /// `workingCause(`. Red at the I10 stub: neither body logs a refusal.
    ///
    /// Production edit that makes this fail: return `.blocked(block)` from
    /// Deliver now without logging, or return silently from a scheduled
    /// prompt's closed gate (today's code); log without the block or without
    /// the cause helper.
    @Test func bothRefusalsLogTheBlockAndItsCause() throws {
        let file = try #require(try klasstermFiles().first { $0.path == "Workspace/PaneWorkspace+PeerRelease.swift" }, "Workspace/PaneWorkspace+PeerRelease.swift exists")
        let human = try Self.noticeArguments(inBodyOf: "func releasePeerMessages(to paneID: PaneID", in: file.stripped)
        #expect(human.contains { $0.contains("deliver now refused") && $0.contains("block=") && Self.containsToken("workingCause(", in: $0) }, "Deliver now's refusal is not logged with its block and cause")
        let scheduled = try Self.noticeArguments(inBodyOf: "func runScheduledAutoDeliver(paneID: PaneID", in: file.stripped)
        #expect(scheduled.contains { $0.contains("scheduled refused") && $0.contains("block=") && Self.containsToken("workingCause(", in: $0) }, "the scheduled prompt's refusal is not logged with its block and cause")
    }

    /// The AL3 scanner's own guard: it finds the one notice in a body that
    /// has one, and none in a body that has none even when the next function
    /// (`c`) has one.
    ///
    /// Production edit that makes this fail: none (a test-helper guard); it
    /// fails if `noticeArguments` scans outside the body or returns nothing,
    /// which would make AL3 vacuous in either direction.
    @Test func theRefusalScannerReadsTheBodyOnly() throws {
        let sample = """
        func a(x: Int) { let g = PeerReleaseGate.evaluate(state: 1); Log.attention.notice("deliver now refused block=\\(g)\\(self.workingCause(s, b, at: n))") }
        func b(x: Int) { let g = PeerReleaseGate.evaluate(state: 1) }
        func c() { Log.attention.notice("scheduled refused block=") }
        """
        let inA = try Self.noticeArguments(inBodyOf: "func a(x: Int", in: sample)
        #expect(inA.count == 1, "the scanner did not find the one notice in a body")
        #expect(inA.first?.contains("deliver now refused") == true, "the scanner returned the wrong span")
        let inB = try Self.noticeArguments(inBodyOf: "func b(x: Int", in: sample)
        #expect(inB.isEmpty, "the scanner read a notice outside the body")
    }

    /// The comment-stripped `Session/PaneSession.swift` text and the
    /// balanced `{...}` body of the function whose declaration starts with
    /// `declaration` (a slice of that text, so its indices are the text's).
    /// Premise: the body is found, balanced and longer than the braces.
    private func paneSessionBody(of declaration: String) throws -> (text: String, body: Substring) {
        let file = try #require(try klasstermFiles().first { $0.path == "Session/PaneSession.swift" }, "Session/PaneSession.swift exists")
        let text = file.stripped
        let signature = try #require(text.range(of: declaration), "the function is not declared with the expected signature")
        let open = try #require(text[signature.upperBound...].firstIndex(of: "{"), "the function has no body")
        let body = try #require(Self.balanced(text, open: open, opener: "{", closer: "}"), "the function's body is not balanced")
        try #require(body.count > 2, "the function's body is empty")
        return (text, body)
    }

    /// The balanced `(...)` or `{...}` span that opens at the first
    /// `marker` (whose last character is the opener) inside `body`.
    private static func span(after marker: String, in body: Substring, of text: String, opener: Character, closer: Character) throws -> Substring {
        let range = try #require(body.range(of: marker), "the marker is not in the body")
        let open = text.index(before: range.upperBound)
        return try #require(balanced(text, open: open, opener: opener, closer: closer), "the span is not balanced")
    }

    /// **Row 24 (review finding 24), in the AL3 shape.** In comment-stripped
    /// `Session/PaneSession.swift`: the body of `applyHookEvent(_:at:)` calls
    /// `logIdlePromptEndedTurn()` inside the block that the `idleEnded`
    /// condition (`if let idleEnded`) opens; the body of
    /// `logIdlePromptEndedTurn()` has a `.notice(` whose arguments contain
    /// `turn ended for delivery by idle notification`; the body of
    /// `noteInterruptKeystroke(_:)` has a `.debug(` whose arguments contain
    /// `interrupt form`. Green by design at e2fe576 (a guard on the three
    /// operator-visible diagnostics, which no behavioural test observes).
    ///
    /// Production edit that makes this fail: delete the
    /// `logIdlePromptEndedTurn()` call in `applyHookEvent` (or move it out of
    /// the `if let idleEnded` block); change the helper's `.notice` to
    /// `.info` or reword its literal; change the interrupt-form `.debug` to
    /// another level or reword its literal.
    @Test func theThreeDiagnosticsAreLogged() throws {
        let apply = try paneSessionBody(of: "func applyHookEvent(_ event: HookEvent, at now: Date)")
        let conditionStart = try #require(apply.body.range(of: "if let idleEnded"), "applyHookEvent has no idleEnded condition")
        let conditionOpen = try #require(apply.text[conditionStart.upperBound...].firstIndex(of: "{"), "the idleEnded condition has no block")
        let conditionBlock = try #require(Self.balanced(apply.text, open: conditionOpen, opener: "{", closer: "}"), "the idleEnded block is not balanced")
        #expect(conditionBlock.contains("logIdlePromptEndedTurn()"), "applyHookEvent does not call logIdlePromptEndedTurn() under the idleEnded condition")

        let helper = try paneSessionBody(of: "func logIdlePromptEndedTurn()")
        let notice = try Self.span(after: ".notice(", in: helper.body, of: helper.text, opener: "(", closer: ")")
        #expect(notice.contains("turn ended for delivery by idle notification"), "the helper's notice does not carry the idle notification literal")

        let note = try paneSessionBody(of: "func noteInterruptKeystroke(_ slice: ArraySlice<UInt8>)")
        let debug = try Self.span(after: ".debug(", in: note.body, of: note.text, opener: "(", closer: ")")
        #expect(debug.contains("interrupt form"), "the interrupt debug line does not carry the interrupt form literal")
    }
}
