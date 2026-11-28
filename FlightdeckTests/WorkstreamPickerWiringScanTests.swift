import Foundation
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, slice A, added after
/// implementation: the wiring of the shared `WorkstreamPicker` that
/// `WorkstreamPickerScanTests` (whole-file token presence) cannot see. The
/// review and both falsifiers found five compiling edits that ship with
/// every earlier test green:
///
/// 1. the rows render `workstream.name` instead of the computed labels, so
///    two same-named workstreams read identically again (row A2);
/// 2. a sheet passes the unfiltered registry instead of `hostedWorkstreams`,
///    so the picker offers another window's workstream (defect D3, row A1);
/// 3. `.labelsHidden()` or `.accessibilityLabel("Workstream")` moves off the
///    `Picker` onto the `HStack` or the `Text`;
/// 4. the row tag loses its `Optional(...)`, which compiles but never
///    matches the `WorkstreamID?` selection;
/// 5. a sheet's binding reads `selectedWorkstreamID` instead of the clamped
///    `effectiveSelection` (row A3).
///
/// **Every assertion is scoped to a span**, found by bracket matching in
/// comment-stripped source (`LaunchWiringSourceScanTests.strippingComments`),
/// never a whole-file `contains`: `effectiveSelection` and
/// `hostedWorkstreams` occur many times in each sheet, and `.name` occurs in
/// `labels(for:)` legitimately, so a whole-file check would be satisfied by
/// a token somewhere else. Every span lookup is a `#require` that the span
/// was found and is non-empty, so a renamed anchor fails loudly rather than
/// scanning nothing.
///
/// **What this cannot do.** It reads source text; it does not evaluate a
/// SwiftUI `body`. A semantically equivalent rewrite (a different local
/// name for the labels, a helper view for the row) reddens it, and the
/// expected text is then updated with the rewrite. That is the intended
/// trade: the edits above are silent at runtime and only text can see them.
@Suite("Workstream picker wiring scan (slice A, post-implementation)")
struct WorkstreamPickerWiringScanTests {

    static let pickerPath = "UI/WorkstreamPicker.swift"
    static let sheetPaths = ["UI/ProjectChooserSheet.swift", "UI/NewWorktreeSheet.swift"]

    // MARK: - Reading

    private func strippedSource(_ relativePath: String) throws -> String {
        // #filePath -> .../FlightdeckTests/WorkstreamPickerWiringScanTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let url = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true).appendingPathComponent(relativePath)
        try #require(FileManager.default.fileExists(atPath: url.path), "\(relativePath) not found at \(url.path) - the #filePath layout assumption is stale")
        let raw = try String(contentsOf: url, encoding: .utf8)
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)
        try #require(!stripped.isEmpty, "\(relativePath) is empty after comment stripping")
        return stripped
    }

    // MARK: - Span helpers (bracket matching outside string literals)

    /// Index of the first occurrence of `token` in `chars` at or after
    /// `start`, or `nil`.
    static func index(of token: String, in chars: [Character], from start: Int = 0) -> Int? {
        let needle = Array(token)
        guard !needle.isEmpty, chars.count >= needle.count, start <= chars.count - needle.count else { return nil }
        var i = start
        while i <= chars.count - needle.count {
            if Array(chars[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }

    /// Index of the bracket closing the one at `openIndex`, skipping
    /// brackets inside string literals; `nil` when unbalanced.
    static func matchingClose(in chars: [Character], openAt openIndex: Int) -> Int? {
        guard openIndex < chars.count else { return nil }
        let open = chars[openIndex]
        let close: Character
        switch open {
        case "(": close = ")"
        case "{": close = "}"
        case "[": close = "]"
        default: return nil
        }
        var depth = 0
        var inString = false
        var i = openIndex
        while i < chars.count {
            let c = chars[i]
            if inString {
                if c == "\\" { i += 2; continue }
                if c == "\"" { inString = false }
            } else if c == "\"" {
                inString = true
            } else if c == open {
                depth += 1
            } else if c == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    /// The text from `token` through the bracket matching the first
    /// `(`/`{` at or after the token's start. `token` normally ends with
    /// that bracket.
    static func span(of token: String, in chars: [Character], from start: Int = 0) -> (start: Int, end: Int)? {
        guard let tokenStart = index(of: token, in: chars, from: start) else { return nil }
        var openIndex = tokenStart
        while openIndex < chars.count, chars[openIndex] != "(", chars[openIndex] != "{" {
            openIndex += 1
        }
        guard let end = matchingClose(in: chars, openAt: openIndex) else { return nil }
        return (tokenStart, end)
    }

    static func text(_ chars: [Character], _ range: ClosedRange<Int>) -> String {
        String(chars[range])
    }

    static func squeezed(_ s: String) -> String {
        s.filter { !$0.isWhitespace }
    }

    /// A4's bounded source diagnostic, not a Swift parser or complexity proof.
    /// Supports this helper's static array signature with ordinary whitespace,
    /// nested balanced delimiters, quoted and triple-quoted strings, and escapes.
    /// Comments use the existing stripper. Strings, including interpolation,
    /// are opaque; raw strings are unsupported and return nil. A hidden or
    /// inlined rescan requires source review independently of this name guard.
    static func perRecordRailSuffixCallCount(in source: String) -> Int? {
        let stripped = LaunchWiringSourceScanTests.strippingComments(source)
        let chars = Array(stripped)
        func character(at position: Int) -> Character? {
            guard chars.indices.contains(position) else { return nil }
            return chars[position]
        }
        let quote: Character = "\""
        var masked: [Character] = []
        var position = 0
        while let current = character(at: position) {
            guard current == quote else {
                if current == "#", character(at: position + 1) == .some(quote) { return nil }
                masked.append(current)
                position += 1
                continue
            }
            let triple = character(at: position + 1) == .some(quote) && character(at: position + 2) == .some(quote)
            let width = triple ? 3 : 1
            masked.append(contentsOf: Array(repeating: " ", count: width))
            position += width
            var closed = false
            while let next = character(at: position) {
                if next == "\\" {
                    guard character(at: position + 1) != nil else { return nil }
                    masked.append(contentsOf: [" ", " "])
                    position += 2
                } else if next == quote, !triple || (character(at: position + 1) == .some(quote) && character(at: position + 2) == .some(quote)) {
                    masked.append(contentsOf: Array(repeating: " ", count: width))
                    position += width
                    closed = true
                    break
                } else {
                    if !triple && next.isNewline { return nil }
                    masked.append(next.isNewline ? next : " ")
                    position += 1
                }
            }
            guard closed else { return nil }
        }
        let code = String(masked)
        let fullRange = NSRange(code.startIndex..<code.endIndex, in: code)
        guard let declarations = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])static\s+func\s+labels\s*\(\s*for\b"#),
              declarations.numberOfMatches(in: code, range: fullRange) == 1,
              let signature = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])static\s+func\s+labels\s*\(\s*for\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*\[\s*WorkstreamRecord\s*\]\s*\)\s*->\s*\[\s*String\s*\]\s*\{"#),
              let match = signature.firstMatch(in: code, range: fullRange),
              let range = Range(match.range, in: code) else { return nil }
        let open = code.distance(from: code.startIndex, to: range.upperBound) - 1
        guard let close = matchingClose(in: masked, openAt: open), close > open else { return nil }
        let body = String(masked[(open + 1)..<close])
        var stack: [Character] = []
        for character in body {
            switch character {
            case "(", "[", "{": stack.append(character)
            case ")": guard stack.popLast() == "(" else { return nil }
            case "]": guard stack.popLast() == "[" else { return nil }
            case "}": guard stack.popLast() == "{" else { return nil }
            default: break
            }
        }
        guard stack.isEmpty,
              let calls = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])disambiguationSuffix\s*\("#) else { return nil }
        return calls.numberOfMatches(in: body, range: NSRange(body.startIndex..<body.endIndex, in: body))
    }

    /// A4-R2, test-infrastructure characterization, green by construction.
    /// Returning zero unconditionally loses the literal 1; accepting absent
    /// or malformed spans as zero loses the literal nil refusal fixtures.
    @Test func theRailRescanDiagnosticIsScopedAndRejectsMalformedSpans() throws {
        let harmless = "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { return [] }"
        let oldBody = "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { workstreams.indices.map { index in workstreams[index].name + WorkstreamRailView.disambiguationSuffix(for: index, in: workstreams) } }"
        try #require(harmless.contains("static func labels(for") && oldBody.contains("WorkstreamRailView.disambiguationSuffix("))
        #expect(Self.perRecordRailSuffixCallCount(in: harmless) == 0)
        #expect(Self.perRecordRailSuffixCallCount(in: oldBody) == 1)
        #expect(Self.perRecordRailSuffixCallCount(in: harmless + " func other() { WorkstreamRailView.disambiguationSuffix(for: 0, in: []) }") == 0)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { /* WorkstreamRailView.disambiguationSuffix(for: 0, in: workstreams) */ // disambiguationSuffix(\n return [] }") == 0)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { let text = \"disambiguationSuffix( static func labels(for fake: [WorkstreamRecord]) -> [String] { }\"; return [text] }") == 0)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { let text = \"\\\"disambiguationSuffix(\\\"\"; return [text] }") == 0)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { let text = \"\"\"\n disambiguationSuffix( { }\n \"\"\"; return [text] }") == 0)
        #expect(Self.perRecordRailSuffixCallCount(in: "static \n func labels ( for workstreams : [ WorkstreamRecord ] ) -> [ String ] { return [ WorkstreamRailView . disambiguationSuffix \n (for: 0, in: workstreams) ] }") == 1)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { let suffix = disambiguationSuffix; let longer = otherdisambiguationSuffix(); let extended = disambiguationSuffixExtra(); return [] }") == 0)
        #expect(Self.perRecordRailSuffixCallCount(in: "") == nil)
        #expect(Self.perRecordRailSuffixCallCount(in: "func other() { disambiguationSuffix() }") == nil)
        #expect(Self.perRecordRailSuffixCallCount(in: harmless + harmless) == nil)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { return []") == nil)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { return [broken(] }") == nil)
        #expect(Self.perRecordRailSuffixCallCount(in: "static func labels(for workstreams: [WorkstreamRecord]) -> [String] { let text = #\"raw\"#; return [text] }") == nil)
    }

    /// A4-R1. Production mutation A4-M1 restores the per-record rail helper
    /// call in labels. The actual old body has 1 call; permitted count is 0.
    /// This guards that known rescan dependency, not arbitrary nonlinear code.
    @Test func bulkLabelsDoNotCallThePerRecordRailRescan() throws {
        let source = try strippedSource(Self.pickerPath)
        let count = try #require(Self.perRecordRailSuffixCallCount(in: source), "The real labels declaration must have one valid balanced span")
        #expect(count == 0, "Bulk labels still invoke the rail helper that rescans the entire input per record")
    }

    /// The helper's own premise check, so a broken matcher cannot make the
    /// scans below vacuous: a paren inside a string literal is not counted,
    /// nested braces are matched, and an absent token yields `nil`.
    ///
    /// Production edit that makes it fail: none; it fails only if the
    /// helper itself is broken (for instance, counting brackets inside
    /// string literals). Green at every commit by construction.
    @Test func theSpanHelperMatchesBracketsOutsideStringLiterals() throws {
        let chars = Array("a { Text(\"(\") { b } } tail")
        let found = try #require(Self.span(of: "a {", in: chars), "the helper found no span for a present token")
        #expect(Self.text(chars, found.start...found.end) == "a { Text(\"(\") { b } }")
        #expect(Self.span(of: "absent {", in: chars) == nil, "the helper found a span for an absent token")
        let unbalanced = Array("x { (")
        #expect(Self.span(of: "x {", in: unbalanced) == nil, "the helper matched an unbalanced span")
    }

    // MARK: - WorkstreamPicker's own body

    /// `body`'s braces, and inside them the `ForEach` row closure.
    private func pickerBodyAndRow() throws -> (chars: [Character], body: (start: Int, end: Int), row: String) {
        let chars = Array(try strippedSource(Self.pickerPath))
        let body = try #require(Self.span(of: "var body: some View {", in: chars), "WorkstreamPicker's `var body: some View {` was not found")
        try #require(body.end > body.start + 1, "WorkstreamPicker's body span is empty")
        let forEach = try #require(Self.span(of: "ForEach(", in: chars, from: body.start), "no ForEach( in WorkstreamPicker's body")
        try #require(forEach.end < body.end, "the ForEach found lies outside body")
        let rowOpen = try #require(Self.index(of: "{", in: chars, from: forEach.end + 1), "the ForEach has no row closure")
        let rowClose = try #require(Self.matchingClose(in: chars, openAt: rowOpen), "the ForEach row closure is unbalanced")
        try #require(rowClose < body.end, "the row closure lies outside body")
        let row = Self.text(chars, rowOpen...rowClose)
        try #require(Self.squeezed(row).count > 2, "the ForEach row closure is empty")
        return (chars, body, row)
    }

    /// A3-R2: the shared value row renders its precomputed label. Nothing
    /// in body reads a name directly; the adapter owns disambiguation.
    ///
    /// Production edit that makes it fail: in `UI/WorkstreamPicker.swift`,
    /// `Text(choice.label)` becomes a raw record name - the first and
    /// third assertions go red.
    @Test func thePickerRowsRenderTheComputedLabels() throws {
        let (chars, body, row) = try pickerBodyAndRow()
        let bodyText = Self.squeezed(Self.text(chars, body.start...body.end))

        #expect(Self.squeezed(row).contains("Text(choice.label)"), "the row does not render the value choice label")
        #expect(bodyText.contains("ForEach(choices)"), "body does not enumerate the supplied value choices")
        #expect(!bodyText.contains(".name"), "body reads a name directly instead of through labels(for:)")
    }

    /// **Edit 4: tag type mismatch.** The row's tag is
    /// `.tag(Optional(choice.id))`, the `WorkstreamID?` the selection
    /// binding carries; a bare `.tag(workstream.id)` compiles but never
    /// matches, so the pop-up shows no selection.
    ///
    /// Production mutation A3-M7: `.tag(Optional(choice.id))`
    /// becomes `.tag(choice.id)` in `UI/WorkstreamPicker.swift`.
    @Test func theRowTagIsOptionalToMatchTheSelection() throws {
        let (_, _, row) = try pickerBodyAndRow()
        #expect(Self.squeezed(row).contains(".tag(Optional(choice.id))"), "the row's tag is not Optional(choice.id)")
    }

    /// A3-R2. Mutation A3-M8: leave the legacy initializer returning empty
    /// choices, raw labels, or replace its existing empty-state hint.
    /// Initializers are inspected only once their declaration exists; their
    /// stored-value behavior needs the deferred post-implementation tests.
    @Test func theLegacyInitializerAdaptsToSharedChoicesAndTheExistingHint() throws {
        let source = try strippedSource(Self.pickerPath)
        let legacy = AIProviderSettingsSourceScanTests.bracedBody(after: "init(workstreams:", in: source)
        #expect(legacy != nil, "The source-compatible adapter initializer must be explicit")
        guard let legacy else { return }
        let adapter = Self.squeezed(legacy.body)
        #expect(adapter.contains("Self.choices(for:workstreams)"))
        #expect(adapter.contains("ProjectChooserSheet.workstreamPickerMessage(totalCount:totalWorkstreamCount)"))
        let choices = try #require(AIProviderSettingsSourceScanTests.bracedBody(after: "static func choices(for", in: source))
        #expect(Self.squeezed(choices.body).contains("labels(for:workstreams)"), "The value adapter must use the existing label algorithm")
    }

    /// **Edit 3: modifiers land on the wrong view.** Inside `body`'s
    /// `HStack { ... }`: the only thing before the `Picker` is the bare
    /// `Text("Workstream:")` (no modifiers on it); the `Picker("Workstream"`
    /// call and its content closure are followed by exactly
    /// `.pickerStyle(.menu).labelsHidden().accessibilityLabel("Workstream")`
    /// up to the `HStack`'s close; and nothing but closing braces follows
    /// the `HStack` inside `body`. Exact equality on the chain, so an added
    /// modifier is a deliberate edit to this test too.
    ///
    /// Production edit that makes it fail: move `.accessibilityLabel(
    /// "Workstream")` or `.labelsHidden()` from the `Picker` to after the
    /// `HStack`'s closing brace (the chain and the after-`HStack` assertions
    /// go red) or onto `Text("Workstream:")` (the chain and the lead
    /// assertions go red).
    @Test func thePickersModifiersApplyToThePickerInOrder() throws {
        let (chars, body, _) = try pickerBodyAndRow()
        let hstack = try #require(Self.span(of: "HStack {", in: chars, from: body.start), "no `HStack {` in WorkstreamPicker's body")
        try #require(hstack.end < body.end, "the HStack found lies outside body")
        let hstackOpen = try #require(Self.index(of: "{", in: chars, from: hstack.start), "the HStack has no brace")

        let picker = try #require(Self.span(of: "Picker(\"Workstream\"", in: chars, from: hstackOpen), "no Picker(\"Workstream\" inside the HStack")
        try #require(picker.end < hstack.end, "the Picker found lies outside the HStack")
        let contentOpen = try #require(Self.index(of: "{", in: chars, from: picker.end + 1), "the Picker has no content closure")
        let contentClose = try #require(Self.matchingClose(in: chars, openAt: contentOpen), "the Picker's content closure is unbalanced")
        try #require(contentClose < hstack.end, "the Picker's content closure lies outside the HStack")

        let lead = hstackOpen + 1 < picker.start ? Self.squeezed(Self.text(chars, (hstackOpen + 1)...(picker.start - 1))) : ""
        #expect(lead == "Text(\"Workstream:\")", "the HStack's content before the Picker is not a bare visible label: \(lead)")

        let chain = contentClose + 1 < hstack.end ? Self.squeezed(Self.text(chars, (contentClose + 1)...(hstack.end - 1))) : ""
        #expect(chain == ".pickerStyle(.menu).labelsHidden().accessibilityLabel(\"Workstream\")", "the Picker's modifier chain is not exactly menu style, hidden label, accessibility label: \(chain)")

        let after = hstack.end + 1 < body.end ? Self.squeezed(Self.text(chars, (hstack.end + 1)...(body.end - 1))) : ""
        #expect(after.allSatisfy { $0 == "}" }, "a modifier follows the HStack's close: \(after)")
    }

    // MARK: - The two sheets' call sites

    /// Each sheet's one `WorkstreamPicker(...)` call, whitespace-squeezed,
    /// plus the squeezed bodies of its `hostedWorkstreams` and
    /// `effectiveSelection` properties.
    private func sheetCallSite(_ path: String) throws -> (call: String, hosted: String, effective: String) {
        let chars = Array(try strippedSource(path))
        let source = String(chars)
        #expect(source.components(separatedBy: "WorkstreamPicker(").count - 1 == 1, "\(path) should call WorkstreamPicker( exactly once")
        let call = try #require(Self.span(of: "WorkstreamPicker(", in: chars), "\(path) has no WorkstreamPicker( call")
        let callText = Self.squeezed(Self.text(chars, call.start...call.end))
        try #require(callText.count > "WorkstreamPicker()".count, "\(path)'s WorkstreamPicker( call is empty")
        let hosted = try #require(Self.span(of: "var hostedWorkstreams: [WorkstreamRecord] {", in: chars), "\(path) has no hostedWorkstreams property")
        let effective = try #require(Self.span(of: "var effectiveSelection: WorkstreamID? {", in: chars), "\(path) has no effectiveSelection property")
        return (
            callText,
            Self.squeezed(Self.text(chars, hosted.start...hosted.end)),
            Self.squeezed(Self.text(chars, effective.start...effective.end))
        )
    }

    /// **Edit 2: a sheet passes the wrong list.** In each sheet, the
    /// `WorkstreamPicker(` call's first argument is exactly
    /// `workstreams: hostedWorkstreams`, and `hostedWorkstreams` is the
    /// window's list, `workspace.chooserWorkstreams(inWindow: windowID)`.
    /// The accessor itself is pinned by `PaneWorkspaceChooserWorkstreamsTests`;
    /// this pins that the sheets use it.
    ///
    /// Production edit that makes it fail: either sheet passes
    /// `workstreams: workspace.workstreams.workstreams` (the first
    /// assertion goes red for that sheet), or redefines `hostedWorkstreams`
    /// as the unfiltered registry (the second does).
    @Test func bothSheetsPassTheWindowsHostedList() throws {
        for path in Self.sheetPaths {
            let site = try sheetCallSite(path)
            #expect(site.call.hasPrefix("WorkstreamPicker(workstreams:hostedWorkstreams,"), "\(path) does not pass hostedWorkstreams as the picker's list")
            #expect(site.hosted.contains("workspace.chooserWorkstreams(inWindow:windowID)"), "\(path)'s hostedWorkstreams is not the window's chooser list")
        }
    }

    /// **Edit 5: the picker's get closure skips the clamp.** In each sheet,
    /// the call's selection binding reads `get: { effectiveSelection }`, and
    /// `effectiveSelection` clamps `selectedWorkstreamID` to
    /// `hostedWorkstreams` through `clampedSelection(_:in:)`.
    ///
    /// Production edit that makes it fail: in either sheet, the binding's
    /// `get: { effectiveSelection }` becomes `get: { selectedWorkstreamID }`
    /// (the first assertion goes red for that sheet); or `effectiveSelection`
    /// stops clamping (the second does).
    @Test func bothSheetsBindTheClampedSelection() throws {
        for path in Self.sheetPaths {
            let site = try sheetCallSite(path)
            #expect(site.call.contains("selection:Binding(get:{effectiveSelection},"), "\(path)'s picker binding does not read the clamped effectiveSelection")
            #expect(site.effective.contains("clampedSelection(selectedWorkstreamID,in:hostedWorkstreams)"), "\(path)'s effectiveSelection does not clamp to hostedWorkstreams")
        }
    }
}
