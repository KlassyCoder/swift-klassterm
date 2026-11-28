import Foundation

/// The Codex name-clash scanner (plan section 2 rows R28 to R34, user
/// decision Q1; Amendment 1 finding 5): which MCP server names a Codex
/// `config.toml` already defines, and which files a Codex pane's spawn must
/// look at.
nonisolated enum CodexConfigServerNames {
    static let maxFileBytes = 1_048_576, maxTotalBytes = 4_194_304, maxDepth = 64

    /// Which table a line belongs to, tracked across the whole file so a
    /// bare `KEY = ...` line is read correctly: at the implicit root table
    /// (before any `[header]` line), inside the exact `[mcp_servers]`
    /// table, or inside anything else (including a `[mcp_servers.X]`
    /// subtable, which is NOT the aggregate `[mcp_servers]` table).
    private enum Table {
        case root
        case mcpServers
        case other
    }

    private static func isBareKeyScalar(_ scalar: Unicode.Scalar) -> Bool {
        ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "_" || scalar == "-"
    }

    private static func skipSpaces(_ scalars: [Unicode.Scalar], _ index: inout Int) {
        while index < scalars.count, scalars[index] == " " || scalars[index] == "\t" { index += 1 }
    }

    /// Parses one key segment at `index` (after leading whitespace has
    /// already been skipped by the caller is NOT assumed - this skips it
    /// too): a bare `[A-Za-z0-9_-]+` run, or a `"..."`/`'...'` quoted key
    /// (content up to the matching closing quote, no escape handling, per
    /// the amendment's own grammar). Advances `index` past the key. `nil`
    /// when nothing valid starts there (an unterminated quote included).
    private static func parseKey(_ scalars: [Unicode.Scalar], _ index: inout Int) -> String? {
        skipSpaces(scalars, &index)
        guard index < scalars.count else { return nil }
        let quote = scalars[index]
        if quote == "\"" || quote == "'" {
            index += 1
            var content = ""
            while index < scalars.count, scalars[index] != quote {
                content.unicodeScalars.append(scalars[index])
                index += 1
            }
            guard index < scalars.count else { return nil }
            index += 1
            return content.isEmpty ? nil : content
        }
        var content = ""
        while index < scalars.count, isBareKeyScalar(scalars[index]) {
            content.unicodeScalars.append(scalars[index])
            index += 1
        }
        return content.isEmpty ? nil : content
    }

    /// A `[` ... `]` table header line (leading `[` already confirmed by the
    /// caller). Recognises `[` ws `mcp_servers` ws `.` ws KEY ws (`.` or
    /// `]`) - defining KEY and leaving the table as `.other` (a subtable,
    /// never the aggregate `[mcp_servers]` table) - and the exact `[` ws
    /// `mcp_servers` ws `]` header, which sets the table to `.mcpServers`
    /// with no name of its own. Anything else sets `.other`. Trailing text
    /// after the header's own content (R29: junk after `]`) is ignored.
    private static func processHeader(_ line: String, names: inout Set<String>) -> Table {
        let scalars = Array(line.unicodeScalars)
        var index = 1 // past the leading "["
        guard let first = parseKey(scalars, &index) else { return .other }
        guard first == "mcp_servers" else { return .other }
        skipSpaces(scalars, &index)
        guard index < scalars.count else { return .other }
        if scalars[index] == "]" { return .mcpServers }
        guard scalars[index] == "." else { return .other }
        index += 1
        guard let name = parseKey(scalars, &index) else { return .other }
        names.insert(name)
        return .other
    }

    /// At the root table: `mcp_servers` ws `.` ws KEY ws (`.` or `=`).
    private static func rootDottedKeyName(_ line: String) -> String? {
        let scalars = Array(line.unicodeScalars)
        var index = 0
        guard let first = parseKey(scalars, &index) else { return nil }
        guard first == "mcp_servers" else { return nil }
        skipSpaces(scalars, &index)
        guard index < scalars.count, scalars[index] == "." else { return nil }
        index += 1
        guard let name = parseKey(scalars, &index) else { return nil }
        skipSpaces(scalars, &index)
        guard index < scalars.count, scalars[index] == "." || scalars[index] == "=" else { return nil }
        return name
    }

    /// Inside `[mcp_servers]`: `KEY` ws (`.` or `=`).
    private static func bareKeyName(_ line: String) -> String? {
        let scalars = Array(line.unicodeScalars)
        var index = 0
        guard let name = parseKey(scalars, &index) else { return nil }
        skipSpaces(scalars, &index)
        guard index < scalars.count, scalars[index] == "." || scalars[index] == "=" else { return nil }
        return name
    }

    /// Every name a Codex `config.toml` defines for `mcp_servers`, one line
    /// at a time, ignoring TOML string context (R30: a header-shaped line
    /// inside a multi-line string still counts - accepted, the refusal
    /// names the file). Recognised forms (Amendment 1 finding 5, A1-R12):
    /// a table header (spaced, bare/quoted, single- or multi-segment); at
    /// the root table, a dotted `mcp_servers.KEY` key or value assignment;
    /// inside `[mcp_servers]`, a bare `KEY` assignment. A whole-line comment
    /// (`#`, after trimming) defines nothing. Known misses, pinned
    /// (A1-R13): an inline `mcp_servers = { x = {...} }`, and multi-line
    /// inline tables.
    static func definedNames(inTOML text: String) -> Set<String> {
        var currentTable: Table = .root
        var names: Set<String> = []
        // Line splitting is `String.enumerateLines`, not `split(separator:
        // "\n")` - measured: Swift groups a "\r\n" pair into ONE extended
        // grapheme cluster, a single `Character` that is never equal to the
        // lone `Character` "\n", so `split(separator: "\n")` never matches
        // inside it and a whole CRLF file scans as one unsplit line.
        // `enumerateLines` splits on Unicode's line boundaries instead - LF,
        // CRLF, and a lone CR alike, each stripped from the returned line -
        // so all three line-ending styles scan the same way. (Measured: a
        // lone CR alone, with no following LF, is also treated as a line
        // boundary by `enumerateLines`, matching old-style Mac line endings
        // as well as the CRLF and LF this scanner actually needs to handle.)
        text.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return }

            if line.hasPrefix("[") {
                currentTable = processHeader(line, names: &names)
                return
            }

            switch currentTable {
            case .root:
                if let name = rootDottedKeyName(line) { names.insert(name) }
            case .mcpServers:
                if let name = bareKeyName(line) { names.insert(name) }
            case .other:
                break
            }
        }
        return names
    }

    /// Appends `component` to `directory`, without doubling the slash when
    /// `directory` is the filesystem root itself (`"/"` + `"/x"` must join
    /// to `"/x"`, never `"//x"`).
    private static func joined(_ directory: String, _ component: String) -> String {
        directory == "/" ? component : directory + component
    }

    /// Every ancestor of `folderPath`, from the folder itself up to and
    /// including `/`, bounded at `maxDepth` entries.
    private static func ancestorPaths(from folderPath: String) -> [String] {
        var result: [String] = []
        var current = folderPath
        while true {
            result.append(current)
            if current == "/" { break }
            if result.count >= maxDepth { break }
            let parent = URL(fileURLWithPath: current).deletingLastPathComponent().path
            if parent == current { break }
            current = parent
        }
        return result
    }

    /// The files a Codex spawn's clash scan reads, in order, with duplicates
    /// removed (first occurrence kept): the user-level file (skippable via
    /// `includeUserLevel`, R33) plus `.codex/config.toml` in `folderPath`
    /// and every ancestor to `/` (R34), EXCLUDING `<homeDirectory>/.codex/
    /// config.toml` from the ancestor walk (Amendment 1 finding 5, A1-R10
    /// and A1-R11): measured against codex-cli 0.157.0, Codex does not read
    /// the home file as a project-layer config when `CODEX_HOME` points
    /// elsewhere, so treating it as an ancestor made a secure or
    /// elsewhere-pointed `CODEX_HOME` read it anyway, defeating R33.
    ///
    /// The user-level file is `<codexHome>/config.toml` when `codexHome` is
    /// a non-empty, absolute path; `<homeDirectory>/.codex/config.toml` when
    /// `codexHome` is `nil` or empty (unset, default); and absent entirely
    /// when `codexHome` is non-empty but relative (no user-level file at
    /// all, R33).
    static func candidateFiles(codexHome: String?, folderPath: String, homeDirectory: String, includeUserLevel: Bool = true) -> [String] {
        let homeFile = joined(homeDirectory, "/.codex/config.toml")
        var result: [String] = []
        var seen: Set<String> = []
        func add(_ path: String) {
            guard seen.insert(path).inserted else { return }
            result.append(path)
        }

        if includeUserLevel {
            if let codexHome, !codexHome.isEmpty {
                if codexHome.hasPrefix("/") {
                    add(joined(codexHome, "/config.toml"))
                }
            } else {
                add(homeFile)
            }
        }
        for ancestor in ancestorPaths(from: folderPath) {
            let path = joined(ancestor, "/.codex/config.toml")
            guard path != homeFile else { continue }
            add(path)
        }
        return result
    }
}
