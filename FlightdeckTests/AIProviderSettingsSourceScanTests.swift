import Foundation
import Testing
@testable import Flightdeck

/// Source scans for the rendering-only properties of the AI Providers
/// settings redesign (plan section 7, S1-S4). Used only where no behavioural
/// test can see a SwiftUI body; every behavioural property lives in
/// `AIProviderSettingsModelTests`. Each scan runs over
/// `LaunchWiringSourceScanTests.strippingComments`'s output, carries an
/// anti-vacuity `#require` that its anchor exists, and first exercises its
/// own matcher against a known-bad and a known-good synthetic sample so a
/// matcher that matches nothing cannot pass.
@Suite("AI provider settings source scans")
struct AIProviderSettingsSourceScanTests {

    /// S1 / cross-cutting label rule / macos-ui-gotchas "emptied placeholder
    /// drops the VoiceOver label". Production edit that makes this fail:
    /// give a sheet field a placeholder (placeholder-only layout), or empty
    /// the placeholder without adding `.accessibilityLabel(` to that field.
    @Test func everyTextAndSecureFieldHasAnEmptyPlaceholderAndAnExplicitAccessibilityLabel() throws {
        let bad = "TextField(\"Name\", text: $x)\nToggle(\"On\", isOn: $y).accessibilityLabel(\"On\")"
        let good = "TextField(\"\", text: $x)\n    .accessibilityLabel(\"Name\")\nSecureField(\"\", text: $k).accessibilityLabel(\"API key\")\nToggle(\"On\", isOn: $y)"
        try #require(Self.fieldViolations(in: bad).count == 1, "anti-vacuity: the matcher must flag a placeholder field whose only label belongs to the next control")
        try #require(Self.fieldViolations(in: good).isEmpty, "anti-vacuity: the matcher must accept empty-placeholder fields with their own labels")

        let source = try Self.strippedSettingsSource()
        let fieldCount = Self.tokenOffsets("TextField(", in: source).count + Self.tokenOffsets("SecureField(", in: source).count
        try #require(fieldCount >= 5, "anti-vacuity: expected at least the Name, Base URL, Default model, API key and Maximum output tokens fields")

        let violations = Self.fieldViolations(in: source)
        #expect(violations.isEmpty, "fields without an empty placeholder and their own .accessibilityLabel: \(violations)")
    }

    /// S2 / SP4 / PS20. Production edit that makes this fail: bind the row
    /// switch to anything but `settings.setEnabled(id:`, route the switch
    /// (or any other path) through `registry.update(` outside
    /// `AIProviderEditorModel.save`, or implement the list model's
    /// `setEnabled` without `registry.setEnabled(id:`.
    @Test func rowSwitchWritesThroughSetEnabledAndUpdateIsCalledOnlyFromEditorSave() throws {
        let sample = "func save() -> AIProviderEditorSaveResult { registry.update(id: x) { \"}\" } }\nlet y = registry.update(z)"
        let sampleSave = try #require(Self.bracedBody(after: "func save() -> AIProviderEditorSaveResult", in: sample), "anti-vacuity: the brace matcher must find the sample body")
        try #require(sampleSave.body.contains("registry.update(id: x)"), "anti-vacuity: the sample body holds its update call")
        try #require(sampleSave.remainder.contains("registry.update(z)") && !sampleSave.remainder.contains("registry.update(id: x)"), "anti-vacuity: removing the body must leave only the outside call")
        try #require(Self.balancedArguments(of: "Toggle(", in: "Toggle(isOn: Binding(get: { a }, set: { settings.setEnabled(id: r, $0) }))").first?.contains("settings.setEnabled(id:") == true, "anti-vacuity: the paren matcher must capture a nested binding")

        let source = try Self.strippedSettingsSource()
        let save = try #require(Self.bracedBody(after: "func save() -> AIProviderEditorSaveResult", in: source), "anti-vacuity: AIProviderEditorModel.save() is declared")
        let toggles = Self.balancedArguments(of: "Toggle(", in: source)
        try #require(!toggles.isEmpty, "anti-vacuity: at least one Toggle is rendered")

        #expect(toggles.contains { $0.contains("settings.setEnabled(id:") }, "no Toggle binding writes through settings.setEnabled(id:)")
        #expect(!save.remainder.contains("registry.update("), "registry.update( is called outside AIProviderEditorModel.save")
        #expect(source.contains("registry.setEnabled(id:"), "the list model never calls registry.setEnabled(id:)")
    }

    /// S3 / SP7 / PS14 / macos-ui-gotchas "a Menu content closure cannot
    /// present". Production edit that makes this fail: attach the delete
    /// `.confirmationDialog(` (or a `.sheet(`/`.alert(`) inside the row
    /// ellipsis `Menu { }` content, drop the dialog, or present the editor
    /// with `.sheet(isPresented:` instead of a per-presentation `.sheet(item:`.
    @Test func deleteConfirmationAndEditorSheetAreAttachedOutsideTheRowMenu() throws {
        let sample = "HStack { Menu { Button(\"Delete\") {}.confirmationDialog(\"t\", isPresented: $p) {} } label: { Image(systemName: \"ellipsis.circle\") } }\n.contextMenu { Button(\"x\") {} }"
        let sampleMenus = Self.menuContentClosures(in: sample)
        try #require(sampleMenus.count == 1, "anti-vacuity: the matcher must find exactly the one Menu and skip .contextMenu")
        try #require(sampleMenus.first?.contains(".confirmationDialog(") == true, "anti-vacuity: the matcher must see a dialog inside a Menu")

        let source = try Self.strippedSettingsSource()
        let menus = Self.menuContentClosures(in: source)
        try #require(!menus.isEmpty, "anti-vacuity: the row ellipsis Menu is rendered")

        for menu in menus {
            for forbidden in [".confirmationDialog(", ".sheet(", ".alert("] {
                #expect(!menu.contains(forbidden), "a Menu content closure contains \(forbidden)")
            }
        }
        #expect(source.contains(".confirmationDialog("), "the delete confirmation is not attached anywhere")
        #expect(source.contains(".sheet(item:"), "the editor is not presented per presentation with .sheet(item:)")
        #expect(!source.contains(".sheet(isPresented:"), "the editor is presented with .sheet(isPresented:)")
    }

    /// S4 / Rule 1 (Settings views take registries as parameters). Absence
    /// scan, green before implementation by design: its subject is the
    /// absence of a `workspace.` reach from this file. Production edit that
    /// makes this fail: read `workspace.` (selection, key window, a
    /// `PaneWorkspace` member) from the provider settings file.
    @Test func providerSettingsNeverReachesAPaneWorkspace() throws {
        try #require(Self.tokenOffsets("workspace.", in: "let r = self.workspace.registry").count == 1, "anti-vacuity: the matcher must flag a workspace. reach")
        try #require(Self.tokenOffsets("workspace.", in: "PaneWorkspace.x; myworkspace.y").isEmpty, "anti-vacuity: the matcher must not flag a longer identifier")

        let source = try Self.strippedSettingsSource()
        try #require(source.contains("struct AIProviderSettingsView"), "anti-vacuity: the provider settings view is declared in the scanned file")
        #expect(Self.tokenOffsets("workspace.", in: source).isEmpty, "the provider settings file reaches a PaneWorkspace through workspace.")
    }

    /// Amendment 1 A1-T4 (findings 3 and 6). Part (a), green by design at
    /// `c4419d2`: every `Task {` in the file is handed to `model.track(` so
    /// `close()` can cancel it (PS2). Part (b): every `SecureField` writes
    /// the key through the guarded `model.setReplacementCredential(` seam,
    /// never by assigning `model.draft.replacementCredential` directly.
    /// Production edit that makes this fail: remove `model.track(` from the
    /// Allow model discovery (or Test Connection) button, or bind the API
    /// key field's setter to `model.draft.replacementCredential = $0`.
    @Test func sheetTasksAreTrackedAndTheKeyFieldWritesThroughTheGuardedSeam() throws {
        let untracked = "Button(\"x\") { Task { await m() } }"
        let tracked = "Button(\"x\") { model.track(Task { await m() }) }"
        try #require(Self.tokenOffsets("Task {", in: untracked).count == 1 && Self.tokenOffsets("model.track(Task {", in: untracked).isEmpty, "anti-vacuity: the matcher must see an untracked Task")
        try #require(Self.tokenOffsets("Task {", in: tracked).count == 1 && Self.tokenOffsets("model.track(Task {", in: tracked).count == 1, "anti-vacuity: the matcher must pair a tracked Task")
        let directKey = "SecureField(\"\", text: Binding(get: { k }, set: { model.draft.replacementCredential = $0 }))"
        let guardedKey = "SecureField(\"\", text: Binding(get: { k }, set: { model.setReplacementCredential($0) }))"
        try #require(Self.balancedArguments(of: "SecureField(", in: directKey).first?.contains("model.draft.replacementCredential =") == true, "anti-vacuity: the matcher must capture a direct key write")
        try #require(Self.balancedArguments(of: "SecureField(", in: guardedKey).first?.contains("model.setReplacementCredential(") == true, "anti-vacuity: the matcher must capture the guarded seam")

        let source = try Self.strippedSettingsSource()

        let taskCount = Self.tokenOffsets("Task {", in: source).count
        try #require(taskCount >= 2, "anti-vacuity: expected the Test Connection and Allow model discovery Tasks")
        #expect(taskCount == Self.tokenOffsets("model.track(Task {", in: source).count, "a Task { in the settings file is not handed to model.track(")

        let secureFields = Self.balancedArguments(of: "SecureField(", in: source)
        try #require(!secureFields.isEmpty, "anti-vacuity: the API key SecureField is rendered")
        #expect(secureFields.allSatisfy { $0.contains("model.setReplacementCredential(") }, "a SecureField does not write through model.setReplacementCredential(")
        #expect(!secureFields.contains { $0.contains("model.draft.replacementCredential =") }, "SecureField writes model.draft.replacementCredential directly")
    }

    // MARK: - Source

    private static func strippedSettingsSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Flightdeck/UI/AIProviderSettingsView.swift")
        let raw = try String(contentsOf: url, encoding: .utf8)
        try #require(raw.utf8.count > 1_000, "premise: the settings source was read, not an empty file")
        return LaunchWiringSourceScanTests.strippingComments(raw)
    }

    // MARK: - Matchers

    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let newline = UInt8(ascii: "\n")
    private static let openParen = UInt8(ascii: "(")
    private static let closeParen = UInt8(ascii: ")")
    private static let openBrace = UInt8(ascii: "{")
    private static let closeBrace = UInt8(ascii: "}")

    private static let controlTokens = ["TextField(", "SecureField(", "Toggle(", "Picker(", "Button("]

    private static func byte(_ bytes: [UInt8], _ index: Int) -> UInt8? {
        bytes.indices.contains(index) ? bytes[index] : nil
    }

    private static func isIdentifierByte(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) || value == 95
    }

    /// Byte offsets of `needle` whose preceding byte is not an identifier
    /// byte, so `workspace.` does not match inside `PaneWorkspace.` and
    /// `Toggle(` does not match inside a longer name. A preceding `.` is
    /// allowed (`self.workspace.` is a reach).
    static func tokenOffsets(_ needle: String, in text: String) -> [Int] {
        let bytes = Array(text.utf8)
        let target = Array(needle.utf8)
        guard !target.isEmpty, bytes.count >= target.count else { return [] }
        var result: [Int] = []
        for start in 0...(bytes.count - target.count) where bytes[start..<(start + target.count)].elementsEqual(target) {
            if let previous = byte(bytes, start - 1), isIdentifierByte(previous) { continue }
            result.append(start)
        }
        return result
    }

    /// Offset just past the string literal whose opening quote is at
    /// `start`, following `\( ... )` interpolations so a quote nested inside
    /// one does not end the literal early.
    private static func skipString(_ bytes: [UInt8], from start: Int) -> Int {
        let isMultiline = byte(bytes, start + 1) == quote && byte(bytes, start + 2) == quote
        var index = isMultiline ? start + 3 : start + 1
        while index < bytes.count {
            let current = bytes[index]
            if current == backslash {
                if byte(bytes, index + 1) == openParen {
                    index = skipBalanced(bytes, from: index + 1, open: openParen, close: closeParen)
                } else {
                    index += 2
                }
                continue
            }
            if isMultiline {
                if current == quote, byte(bytes, index + 1) == quote, byte(bytes, index + 2) == quote { return index + 3 }
            } else if current == quote || current == newline {
                return index + 1
            }
            index += 1
        }
        return bytes.count
    }

    /// Offset just past the bracket matching the `open` byte at `start`,
    /// skipping string literals.
    private static func skipBalanced(_ bytes: [UInt8], from start: Int, open: UInt8, close: UInt8) -> Int {
        var depth = 0
        var index = start
        while index < bytes.count {
            let current = bytes[index]
            if current == quote {
                index = skipString(bytes, from: index)
                continue
            }
            if current == open {
                depth += 1
            } else if current == close {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return bytes.count
    }

    private static func text(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        let clamped = range.clamped(to: 0..<bytes.count)
        return String(decoding: bytes[clamped], as: UTF8.self)
    }

    /// The parenthesised argument text of every `token` (which ends in `(`).
    static func balancedArguments(of token: String, in source: String) -> [String] {
        let bytes = Array(source.utf8)
        let length = token.utf8.count
        return tokenOffsets(token, in: source).map { offset in
            let open = offset + length - 1
            let end = skipBalanced(bytes, from: open, open: openParen, close: closeParen)
            return text(bytes, (open + 1)..<max(open + 1, end - 1))
        }
    }

    /// The body of the first `{ }` after `anchor`, and the source with that
    /// braced block removed.
    static func bracedBody(after anchor: String, in source: String) -> (body: String, remainder: String)? {
        let bytes = Array(source.utf8)
        guard let anchorOffset = tokenOffsets(anchor, in: source).first else { return nil }
        var open = anchorOffset + anchor.utf8.count
        while open < bytes.count, bytes[open] != openBrace { open += 1 }
        guard open < bytes.count else { return nil }
        let end = skipBalanced(bytes, from: open, open: openBrace, close: closeBrace)
        let body = text(bytes, (open + 1)..<max(open + 1, end - 1))
        let remainder = text(bytes, 0..<open) + text(bytes, end..<bytes.count)
        return (body, remainder)
    }

    /// Content closures of every `Menu {` (a `Menu` token with a word
    /// boundary before it, so `.contextMenu {` and `CommandMenu {` are not
    /// counted, followed by optional spaces and `{`).
    static func menuContentClosures(in source: String) -> [String] {
        let bytes = Array(source.utf8)
        var closures: [String] = []
        for offset in tokenOffsets("Menu", in: source) {
            var open = offset + 4
            while let current = byte(bytes, open), current == UInt8(ascii: " ") { open += 1 }
            guard byte(bytes, open) == openBrace else { continue }
            let end = skipBalanced(bytes, from: open, open: openBrace, close: closeBrace)
            closures.append(text(bytes, (open + 1)..<max(open + 1, end - 1)))
        }
        return closures
    }

    /// Every `TextField(`/`SecureField(` whose first argument is not the
    /// empty literal `""`, or whose modifier chain (the text from its
    /// closing paren to the next control) has no `.accessibilityLabel(`.
    static func fieldViolations(in source: String) -> [String] {
        let bytes = Array(source.utf8)
        let controlStarts = controlTokens.flatMap { tokenOffsets($0, in: source) }.sorted()
        var violations: [String] = []
        for token in ["TextField(", "SecureField("] {
            for offset in tokenOffsets(token, in: source) {
                let open = offset + token.utf8.count - 1
                var first = open + 1
                while let current = byte(bytes, first), current == UInt8(ascii: " ") || current == newline { first += 1 }
                let emptyPlaceholder = byte(bytes, first) == quote && byte(bytes, first + 1) == quote && byte(bytes, first + 2) != quote
                let end = skipBalanced(bytes, from: open, open: openParen, close: closeParen)
                let next = controlStarts.first { $0 >= end } ?? bytes.count
                let chain = text(bytes, end..<max(end, next))
                if !emptyPlaceholder || !chain.contains(".accessibilityLabel(") {
                    violations.append(text(bytes, offset..<min(bytes.count, offset + 60)))
                }
            }
        }
        return violations
    }
}
