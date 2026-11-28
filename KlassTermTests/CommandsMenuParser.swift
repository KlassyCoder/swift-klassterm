import Foundation

/// A source-text reader for a `Commands` body (slice E, Amendment 1
/// section 12.4). It reads the comment-stripped text of a `var body: some
/// Commands { ... }` and yields, per top-level menu in declaration order,
/// the ordered rows of that menu.
///
/// **It reads result-builder statements, not tokens anywhere.** At every
/// builder level (the body itself, a `CommandMenu`/`CommandGroup` body, a
/// `Menu` body, a `ForEach` body) each statement must be one of the forms
/// it models:
/// - `CommandMenu("<literal>") { ... }` and `CommandGroup(<args>) { ... }`;
/// - `Button(<title>) { <action> }` or `Button(<title>, action: ...)`,
///   then a modifier chain;
/// - `Menu(<title>) { ... }` (a submenu, whose own body is read the same
///   way into `Entry.children`), then a modifier chain;
/// - `Divider()`;
/// - `ForEach(<args>) { <param> in ... }`, whose body's rows join the
///   enclosing list after a `forEach` row.
///
/// **Anything else at a builder level reads as an `unrecognised` row**,
/// never silently: `if`, `switch`, `#if`, `let`, `Toggle(`, `Picker(`,
/// `Link(`, `Section(`, `Group {`, the label forms `Button { } label: { }`
/// and `Menu { } label: { }`, a name that merely starts like a modelled
/// one (`ButtonRow(`), a modifier line with nothing to attach to, and a
/// modifier on a `ForEach`. A test that wants a clean tree asserts there
/// are none (`MenuStructureScanTests.noMenuHoldsAnUnrecognisedConstruct`).
/// An action closure is not a builder level: an `if` inside a `Button`'s
/// action is the action's business and is not flagged.
///
/// Foundation-only and free of the app module, so it can be checked
/// against the real file outside the test host.
///
/// Real limits, none reached by `App/PaneCommands.swift`:
/// - a title must be a single string literal to be compared; any other
///   expression reads as `<non-literal ...>` (legitimate only for a
///   submenu's per-workstream `Button(workstream.name)`);
/// - string literals are skipped when matching brackets, but a literal
///   whose interpolation itself holds a quote, and a multi-line `"""`
///   literal, are not;
/// - an unrecognised statement's extent runs to the first newline at
///   bracket depth zero, so one construct can read as several
///   unrecognised rows (`#if` / `#endif` read as two, with the rows
///   between them read normally). Every such construct still yields at
///   least one unrecognised row, which is the property the tests rely on.
enum CommandsMenuParser {

    enum Kind: String, Sendable {
        case button
        case submenu
        case divider
        case forEach
        case unrecognised
    }

    /// One row of a menu, without its action. `key` is the shortcut's key
    /// (a literal's content, or the collapsed expression text when it is
    /// not a literal); `modifiers` is the sorted modifier-name set, which
    /// is `["command"]` for a `.keyboardShortcut` with no `modifiers:`
    /// argument (SwiftUI's default) and `[]` for no shortcut at all. For
    /// an `unrecognised` row, `title` is the statement's collapsed text.
    struct Row: Equatable, Sendable, CustomStringConvertible {
        let kind: Kind
        let title: String
        let key: String?
        let modifiers: [String]

        var description: String {
            switch kind {
            case .divider:
                return "/"
            case .forEach:
                return "ForEach(\(title))"
            case .unrecognised:
                return "<unrecognised: \(title)>"
            case .button, .submenu:
                let marker = kind == .submenu ? " >" : ""
                guard let key else { return "\(title)\(marker)" }
                return "\(title)\(marker) [\(modifiers.joined(separator: "+"))+\(key)]"
            }
        }
    }

    struct Entry: Sendable {
        let row: Row
        /// Every `workspace.<path>(...)`, `Self.openConsoleWindow(...)`
        /// (`PaneCommands.` normalised to `Self.`) and `openWindow(...)`
        /// call in the item's action, in source order, whitespace
        /// collapsed. For a submenu, the calls anywhere in its body.
        let calls: [String]
        /// A submenu's own rows, read as a builder level; `[]` otherwise.
        let children: [Entry]
        /// A submenu's raw body text; `""` otherwise.
        let bodyText: String
    }

    struct ParsedMenu: Sendable {
        /// A `CommandMenu`'s literal title; `"File"` for
        /// `CommandGroup(replacing: .newItem)`; `"CommandGroup(<args>)"`
        /// for any other command group; `"<outside any menu>"` for rows
        /// found in the body outside every menu.
        let name: String
        let isCommandMenu: Bool
        let entries: [Entry]

        var rows: [Row] { entries.map { $0.row } }
    }

    static let divider = Row(kind: .divider, title: "", key: nil, modifiers: [])

    static func item(_ title: String, key: String? = nil, _ modifiers: [String] = []) -> Row {
        Row(kind: .button, title: title, key: key, modifiers: key == nil ? [] : modifiers.sorted())
    }

    static func submenu(_ title: String) -> Row {
        Row(kind: .submenu, title: title, key: nil, modifiers: [])
    }

    static func forEach(_ args: String) -> Row {
        Row(kind: .forEach, title: args, key: nil, modifiers: [])
    }

    // MARK: - Reading

    /// The menus declared in `body` (the text inside `var body: some
    /// Commands { ... }`), in declaration order. Rows outside any menu
    /// are collected under `<outside any menu>` so they cannot vanish.
    static func parseMenus(inBody body: String) -> [ParsedMenu] {
        var menus: [ParsedMenu] = []
        let loose = parseBuilder(body, from: body.startIndex, to: body.endIndex, menus: &menus)
        if !loose.isEmpty {
            menus.append(ParsedMenu(name: "<outside any menu>", isCommandMenu: false, entries: loose))
        }
        return menus
    }

    /// The titles of the buttons and submenus of the one menu named
    /// `name`, or `[]` when no menu, or more than one, has that name.
    static func itemTitles(inMenu name: String, of menus: [ParsedMenu]) -> [String] {
        let named = menus.filter { $0.name == name }
        guard named.count == 1, let menu = named.first else { return [] }
        return menu.entries.filter { $0.row.kind == .button || $0.row.kind == .submenu }.map { $0.row.title }
    }

    /// Every entry in `entries` and, recursively, in each submenu's
    /// children.
    static func flattened(_ entries: [Entry]) -> [Entry] {
        var result: [Entry] = []
        for entry in entries {
            result.append(entry)
            result.append(contentsOf: flattened(entry.children))
        }
        return result
    }

    /// Reads the statements of one builder level, `s[start..<end]`.
    private static func parseBuilder(_ s: String, from start: String.Index, to end: String.Index, menus: inout [ParsedMenu]) -> [Entry] {
        var entries: [Entry] = []
        var position = start
        while true {
            position = skipSeparators(s, from: position, to: end)
            guard position < end else { return entries }
            let rest = s[position..<end]

            if rest.hasPrefix("Divider()") {
                entries.append(Entry(row: divider, calls: [], children: [], bodyText: ""))
                position = s.index(position, offsetBy: "Divider()".count)
                continue
            }

            if let token = ["CommandMenu(", "CommandGroup(", "Menu(", "Button(", "ForEach("].first(where: { rest.hasPrefix($0) }),
               let read = readModelled(token, in: s, at: position, to: end, into: &entries, menus: &menus) {
                position = read
                continue
            }

            // Not a modelled statement: one unrecognised row, carrying any
            // shortcut in its own text or its trailing modifier chain.
            let extentEnd = statementExtent(s, from: position, to: end)
            let chain = modifierChain(in: s, from: extentEnd, to: end)
            let text = String(s[position..<chain.end])
            let shortcutArgs = chain.modifiers.first(where: { $0.name == "keyboardShortcut" })?.args ?? inlineShortcutArgs(in: text)
            var key: String?
            var modifiers: [String] = []
            if let shortcutArgs {
                let parsed = shortcut(shortcutArgs)
                key = parsed.key
                modifiers = parsed.modifiers
            }
            entries.append(Entry(row: Row(kind: .unrecognised, title: collapsed(text), key: key, modifiers: modifiers), calls: calls(in: text), children: [], bodyText: ""))
            position = chain.end > position ? chain.end : s.index(after: position)
        }
    }

    /// Reads one modelled statement starting at `position`, appending its
    /// rows; returns where it ends, or `nil` when it is malformed (the
    /// caller then reads it as unrecognised).
    private static func readModelled(_ token: String, in s: String, at position: String.Index, to end: String.Index, into entries: inout [Entry], menus: inout [ParsedMenu]) -> String.Index? {
        let openParen = s.index(position, offsetBy: token.count - 1)
        guard let closeParen = matchingClose(in: s, open: openParen), closeParen < end else { return nil }
        let args = String(s[s.index(after: openParen)..<closeParen])
        let afterArgs = s.index(after: closeParen)
        let open = skipWhitespace(s, from: afterArgs, to: end)
        let hasClosure = open < end && s[open] == "{"
        let close: String.Index? = hasClosure ? matchingClose(in: s, open: open) : nil

        switch token {
        case "CommandMenu(", "CommandGroup(":
            guard let close, close < end else { return nil }
            let isCommandMenu = token == "CommandMenu("
            let name: String
            if isCommandMenu {
                name = leadingLiteral(args) ?? "<non-literal \(collapsed(args))>"
            } else {
                name = collapsed(args) == "replacing: .newItem" ? "File" : "CommandGroup(\(collapsed(args)))"
            }
            let inner = parseBuilder(s, from: s.index(after: open), to: close, menus: &menus)
            menus.append(ParsedMenu(name: name, isCommandMenu: isCommandMenu, entries: inner))
            return s.index(after: close)

        case "ForEach(":
            guard let close, close < end else { return nil }
            entries.append(Entry(row: forEach(collapsed(args)), calls: [], children: [], bodyText: ""))
            let bodyStart = skipClosureParameters(s, from: s.index(after: open), to: close)
            entries.append(contentsOf: parseBuilder(s, from: bodyStart, to: close, menus: &menus))
            let afterBody = s.index(after: close)
            let chain = modifierChain(in: s, from: afterBody, to: end)
            if !chain.modifiers.isEmpty {
                let text = String(s[afterBody..<chain.end])
                entries.append(Entry(row: Row(kind: .unrecognised, title: "ForEach modifier " + collapsed(text), key: nil, modifiers: []), calls: [], children: [], bodyText: ""))
            }
            return chain.end

        case "Menu(":
            guard let close, close < end else { return nil }
            let title = leadingLiteral(args) ?? "<non-literal \(collapsed(args))>"
            let bodyText = String(s[s.index(after: open)..<close])
            let children = parseBuilder(s, from: s.index(after: open), to: close, menus: &menus)
            let chain = modifierChain(in: s, from: s.index(after: close), to: end)
            let (key, modifiers) = shortcutOf(chain.modifiers)
            entries.append(Entry(row: Row(kind: .submenu, title: title, key: key, modifiers: modifiers), calls: calls(in: bodyText), children: children, bodyText: bodyText))
            return chain.end

        default: // "Button("
            let title = leadingLiteral(args) ?? "<non-literal \(collapsed(args))>"
            var action = args
            var itemEnd = afterArgs
            if let close, close < end {
                action = String(s[s.index(after: open)..<close])
                itemEnd = s.index(after: close)
            }
            let chain = modifierChain(in: s, from: itemEnd, to: end)
            let (key, modifiers) = shortcutOf(chain.modifiers)
            entries.append(Entry(row: Row(kind: .button, title: title, key: key, modifiers: modifiers), calls: calls(in: action), children: [], bodyText: ""))
            return chain.end
        }
    }

    private static func shortcutOf(_ modifiers: [Modifier]) -> (String?, [String]) {
        guard let found = modifiers.first(where: { $0.name == "keyboardShortcut" }) else { return (nil, []) }
        let parsed = shortcut(found.args)
        return (parsed.key, parsed.modifiers)
    }

    /// The argument text of the first `.keyboardShortcut(...)` anywhere in
    /// `text`, for an unrecognised statement that carries one inline.
    private static func inlineShortcutArgs(in text: String) -> String? {
        guard let range = text.range(of: ".keyboardShortcut(") else { return nil }
        let open = text.index(before: range.upperBound)
        guard let close = matchingClose(in: text, open: open) else { return nil }
        return String(text[text.index(after: open)..<close])
    }

    // MARK: - Statements

    /// Skips whitespace and `;`.
    private static func skipSeparators(_ s: String, from: String.Index, to end: String.Index) -> String.Index {
        var i = from
        while i < end, s[i].isWhitespace || s[i] == ";" { i = s.index(after: i) }
        return i
    }

    /// Skips a closure's `name in` / `_ in` / `(a, b) in` parameter clause.
    private static func skipClosureParameters(_ s: String, from: String.Index, to end: String.Index) -> String.Index {
        let text = s[from..<end]
        guard let inRange = text.range(of: " in") else { return from }
        let clause = text[text.startIndex..<inRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let afterIn = inRange.upperBound
        let bounded = afterIn == end || s[afterIn].isWhitespace
        let isParameters = !clause.isEmpty && clause.allSatisfy { isIdentifierCharacter($0) || $0 == "," || $0 == " " || $0 == "(" || $0 == ")" }
        return bounded && isParameters ? afterIn : from
    }

    /// The end of the statement starting at `from`: the first newline at
    /// bracket depth zero, or the `}`/`)`/`]` closing the enclosing
    /// level, or `end`.
    private static func statementExtent(_ s: String, from: String.Index, to end: String.Index) -> String.Index {
        var depth = 0
        var i = from
        while i < end {
            let c = s[i]
            if c == "\"" {
                guard let after = endOfLiteral(in: s, quote: i) else { return end }
                i = after
                continue
            }
            if c == "(" || c == "[" || c == "{" {
                depth += 1
            } else if c == ")" || c == "]" || c == "}" {
                depth -= 1
                if depth < 0 { return i }
            } else if c == "\n", depth == 0, i > from {
                return i
            }
            i = s.index(after: i)
        }
        return end
    }

    // MARK: - Tokens and matching

    static func isIdentifierCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    /// The index just past the closing quote of the single-line string
    /// literal whose opening quote is at `quote`, or `nil`.
    static func endOfLiteral(in s: String, quote: String.Index) -> String.Index? {
        var i = s.index(after: quote)
        while i < s.endIndex {
            let c = s[i]
            if c == "\\" {
                i = s.index(after: i)
                if i < s.endIndex { i = s.index(after: i) }
                continue
            }
            if c == "\"" { return s.index(after: i) }
            if c == "\n" { return nil }
            i = s.index(after: i)
        }
        return nil
    }

    /// The index of the bracket closing the `(`, `{` or `[` at `open`,
    /// skipping string literals, or `nil`.
    static func matchingClose(in s: String, open: String.Index) -> String.Index? {
        let opener = s[open]
        let closer: Character
        switch opener {
        case "(": closer = ")"
        case "{": closer = "}"
        case "[": closer = "]"
        default: return nil
        }
        var depth = 0
        var i = open
        while i < s.endIndex {
            let c = s[i]
            if c == "\"" {
                guard let after = endOfLiteral(in: s, quote: i) else { return nil }
                i = after
                continue
            }
            if c == opener {
                depth += 1
            } else if c == closer {
                depth -= 1
                if depth == 0 { return i }
            }
            i = s.index(after: i)
        }
        return nil
    }

    static func skipWhitespace(_ s: String, from: String.Index, to end: String.Index) -> String.Index {
        var i = from
        while i < end, s[i].isWhitespace { i = s.index(after: i) }
        return i
    }

    static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// The content of `text`'s leading string literal when that literal is
    /// the whole first argument (followed by nothing or a `,`), with a
    /// written `\u{2026}` read as the ellipsis it spells. `nil` otherwise.
    static func leadingLiteral(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.indices.first, trimmed[first] == "\"", let after = endOfLiteral(in: trimmed, quote: first) else { return nil }
        let rest = trimmed[after...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard rest.isEmpty || rest.hasPrefix(",") else { return nil }
        let content = String(trimmed[trimmed.index(after: first)..<trimmed.index(before: after)])
        return content.replacingOccurrences(of: "\\u{2026}", with: "\u{2026}")
    }

    struct Modifier: Sendable {
        let name: String
        let args: String
    }

    /// The `.name(args)` / `.name` chain following an item, and where it
    /// ends.
    static func modifierChain(in s: String, from: String.Index, to end: String.Index) -> (modifiers: [Modifier], end: String.Index) {
        var i = from
        var modifiers: [Modifier] = []
        while true {
            let dot = skipWhitespace(s, from: i, to: end)
            guard dot < end, s[dot] == "." else { return (modifiers, i) }
            var j = s.index(after: dot)
            let nameStart = j
            while j < end, isIdentifierCharacter(s[j]) { j = s.index(after: j) }
            let name = String(s[nameStart..<j])
            guard !name.isEmpty else { return (modifiers, i) }
            if j < end, s[j] == "(", let close = matchingClose(in: s, open: j), close < end {
                modifiers.append(Modifier(name: name, args: String(s[s.index(after: j)..<close])))
                i = s.index(after: close)
            } else {
                modifiers.append(Modifier(name: name, args: ""))
                i = j
            }
        }
    }

    /// A `.keyboardShortcut(...)` argument list read as (key, sorted
    /// modifier names). No `modifiers:` argument reads as `["command"]`.
    static func shortcut(_ args: String) -> (key: String, modifiers: [String]) {
        var depth = 0
        var split = args.endIndex
        var i = args.startIndex
        while i < args.endIndex {
            let c = args[i]
            if c == "\"" {
                guard let after = endOfLiteral(in: args, quote: i) else { break }
                i = after
                continue
            }
            if c == "(" || c == "[" { depth += 1 }
            if c == ")" || c == "]" { depth -= 1 }
            if c == ",", depth == 0 {
                split = i
                break
            }
            i = args.index(after: i)
        }
        let keyPart = String(args[args.startIndex..<split]).trimmingCharacters(in: .whitespacesAndNewlines)
        let key = leadingLiteral(keyPart) ?? collapsed(keyPart)
        let rest = split < args.endIndex ? String(args[args.index(after: split)...]) : ""
        guard let label = rest.range(of: "modifiers:") else { return (key, ["command"]) }
        var names: [String] = []
        var j = label.upperBound
        while j < rest.endIndex {
            if rest[j] == "." {
                var k = rest.index(after: j)
                let start = k
                while k < rest.endIndex, isIdentifierCharacter(rest[k]) { k = rest.index(after: k) }
                if k > start { names.append(String(rest[start..<k])) }
                j = k
                continue
            }
            j = rest.index(after: j)
        }
        return (key, names.sorted())
    }

    private static let callPattern = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_.])(workspace(?:\.[A-Za-z_][A-Za-z0-9_]*)+|Self\.openConsoleWindow|PaneCommands\.openConsoleWindow|openWindow)\("#
    )

    /// The calls `action` makes, in source order (see `Entry.calls`).
    /// `["<call pattern did not compile>"]` if the pattern is unusable, so
    /// no comparison can pass vacuously.
    static func calls(in action: String) -> [String] {
        guard let pattern = callPattern else { return ["<call pattern did not compile>"] }
        var result: [String] = []
        var searchStart = action.startIndex
        while searchStart < action.endIndex,
              let match = pattern.firstMatch(in: action, options: [], range: NSRange(searchStart..<action.endIndex, in: action)),
              let range = Range(match.range, in: action) {
            let openParen = action.index(before: range.upperBound)
            guard let close = matchingClose(in: action, open: openParen) else {
                result.append("<unbalanced call>")
                break
            }
            let call = collapsed(String(action[range.lowerBound...close]))
            result.append(call.hasPrefix("PaneCommands.") ? "Self." + call.dropFirst("PaneCommands.".count) : call)
            searchStart = action.index(after: close)
        }
        return result
    }
}
