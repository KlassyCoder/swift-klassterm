import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, the Codex clash scanner (rows R28 to R34, user
/// decision Q1): which names a `config.toml` defines, pinned including the
/// scanner's two accepted limits (R30's false positive and R31's false
/// negative), and which files a Codex pane's spawn looks at.
@Suite("Codex config server names (MCP Server Definitions)")
struct CodexConfigServerNamesTests {

    /// **R28, measured M10/M11.** A `[mcp_servers.<name>]` table header
    /// defines `<name>`; a sub-table (`[mcp_servers.a.env]`) defines only
    /// `a`; a table outside `mcp_servers` defines nothing.
    ///
    /// Production edit that makes this fail: match only the first header;
    /// or report `a.env` as a name.
    @Test func tableHeadersDefineServerNames() {
        #expect(CodexConfigServerNames.definedNames(inTOML: "[mcp_servers.dup]\nurl = \"https://x\"\n") == ["dup"])
        let text = """
            model = "o4"

            [mcp_servers.alpha]
            command = "/bin/a"

            [mcp_servers.alpha.env]
            K = "v"

            [mcp_servers.beta-2]
            url = "https://b"

            [profiles.work]
            model = "x"
            """
        #expect(CodexConfigServerNames.definedNames(inTOML: text) == ["alpha", "beta-2"])
        #expect(CodexConfigServerNames.definedNames(inTOML: "[profiles.work]\nmodel = \"x\"\n") == [])
    }

    /// **R29.** Trailing junk after a table header still counts the name
    /// (prefix match). **R30, pinned false positive:** a header-shaped line
    /// inside a multi-line string counts too. Accepted in the plan: the
    /// refusal names the file, so the user can see it.
    ///
    /// Production edit that makes this fail: require the header to end the
    /// line (misses R29), or add a TOML string parser (changes R30, which
    /// this test pins so the change is deliberate).
    @Test func junkAfterAHeaderAndAHeaderInsideAStringBothCount() {
        #expect(CodexConfigServerNames.definedNames(inTOML: "[mcp_servers.x] junk\n") == ["x"])
        let multiline = "notes = \"\"\"\n[mcp_servers.y]\n\"\"\"\n"
        #expect(CodexConfigServerNames.definedNames(inTOML: multiline) == ["y"])
    }

    /// **R31, pinned false negative, paired with a positive in the same
    /// body.** An inline `mcp_servers = { z = {...} }` is not detected (a
    /// documented limit); a table-header `z` in the same text is.
    ///
    /// Production edit that makes this fail: none that a correct scanner
    /// would make without also updating this pin; the positive half fails
    /// on a scanner that detects nothing.
    @Test func anInlineTableIsAKnownMissAndAHeaderIsNot() {
        #expect(!CodexConfigServerNames.definedNames(inTOML: "mcp_servers = { z = { command = \"c\" } }\n").contains("z"))
        #expect(CodexConfigServerNames.definedNames(inTOML: "mcp_servers = { z = { command = \"c\" } }\n[mcp_servers.w]\n") == ["w"])
    }

    /// **R33, R34: the candidate files.** With no `CODEX_HOME`, the
    /// user-level file is `<home>/.codex/config.toml`; with an absolute
    /// `CODEX_HOME` it is `<CODEX_HOME>/config.toml` instead; an empty one
    /// is unset (default); a relative one is skipped (no user-level file at
    /// all). The project layer is `.codex/config.toml` in the pane folder
    /// and every ancestor up to `/`.
    ///
    /// Production edit that makes this fail: resolve a relative
    /// `CODEX_HOME` against the working directory; read both the default
    /// and `CODEX_HOME`; or stop the ancestor walk at the folder.
    @Test func candidateFilesFollowCodexHomeAndEveryAncestor() {
        let folder = "/fixture/repo/sub"
        let projectLayer = ["/fixture/repo/sub/.codex/config.toml", "/fixture/repo/.codex/config.toml", "/fixture/.codex/config.toml", "/.codex/config.toml"]

        let defaulted = CodexConfigServerNames.candidateFiles(codexHome: nil, folderPath: folder, homeDirectory: "/Users/u")
        #expect(Set(defaulted) == Set(["/Users/u/.codex/config.toml"] + projectLayer))
        #expect(defaulted.count == 5)

        let custom = CodexConfigServerNames.candidateFiles(codexHome: "/opt/codex-home", folderPath: folder, homeDirectory: "/Users/u")
        #expect(Set(custom) == Set(["/opt/codex-home/config.toml"] + projectLayer))

        let empty = CodexConfigServerNames.candidateFiles(codexHome: "", folderPath: folder, homeDirectory: "/Users/u")
        #expect(Set(empty) == Set(defaulted))

        let relative = CodexConfigServerNames.candidateFiles(codexHome: "rel/codex", folderPath: folder, homeDirectory: "/Users/u")
        #expect(Set(relative) == Set(projectLayer))
    }

    /// **R34, the depth bound.** A folder 70 levels deep yields at most 64
    /// project-layer candidates, the deepest (the folder's own) included.
    ///
    /// Production edit that makes this fail: walk without the bound; or
    /// start the walk above the folder.
    @Test func theAncestorWalkIsBoundedAt64() {
        let folder = "/" + (1...70).map { "d\($0)" }.joined(separator: "/")
        let files = CodexConfigServerNames.candidateFiles(codexHome: "/ch", folderPath: folder, homeDirectory: "/Users/u")
        let projectLayer = files.filter { $0 != "/ch/config.toml" }
        #expect(files.contains("/ch/config.toml"))
        #expect(projectLayer.contains(folder + "/.codex/config.toml"))
        #expect(projectLayer.count <= CodexConfigServerNames.maxDepth)
        #expect(CodexConfigServerNames.maxDepth == 64)
    }

    // MARK: - Amendment 1 finding 5

    /// **Amendment 1 finding 5, A1-R10 and A1-R11, the amendment's literal
    /// lists.** Home `/Users/fake`, folder `/Users/fake/proj`: the user-level
    /// file comes first (only when included), then the folder and its
    /// ancestors, and `<home>/.codex/config.toml` is NEVER emitted as an
    /// ancestor (measured: Codex does not read it as a project layer when
    /// `CODEX_HOME` points elsewhere), with no duplicate.
    ///
    /// Production edit that makes this fail: append every ancestor's
    /// `.codex/config.toml` without excluding the home one (the code at
    /// 288695b), which reads the home file under a secure or elsewhere
    /// `CODEX_HOME`.
    @Test func candidateFilesNeverTreatTheHomeFileAsAnAncestor() {
        #expect(CodexConfigServerNames.candidateFiles(codexHome: "/elsewhere/ch", folderPath: "/Users/fake/proj", homeDirectory: "/Users/fake")
            == ["/elsewhere/ch/config.toml", "/Users/fake/proj/.codex/config.toml", "/Users/.codex/config.toml", "/.codex/config.toml"])
        #expect(CodexConfigServerNames.candidateFiles(codexHome: nil, folderPath: "/Users/fake/proj", homeDirectory: "/Users/fake")
            == ["/Users/fake/.codex/config.toml", "/Users/fake/proj/.codex/config.toml", "/Users/.codex/config.toml", "/.codex/config.toml"])
        #expect(CodexConfigServerNames.candidateFiles(codexHome: nil, folderPath: "/Users/fake/proj", homeDirectory: "/Users/fake", includeUserLevel: false)
            == ["/Users/fake/proj/.codex/config.toml", "/Users/.codex/config.toml", "/.codex/config.toml"])
    }

    /// **Amendment 1 finding 5, A1-R12 and A1-R13: the scanner's literal
    /// table.** Spaced, double- and single-quoted, dotted-subtable, root
    /// dotted-key, root inline-value, and `[mcp_servers]`-table forms are
    /// detected; a dotted key under another table, a comment, and the
    /// root inline `mcp_servers = { ... }` (the pinned known miss) are not.
    ///
    /// Production edit that makes this fail: match only the unspaced
    /// `[mcp_servers.` prefix (the code at 288695b).
    @Test func definedNamesCoverTheAmendmentsForms() {
        let table: [(text: String, names: Set<String>)] = [
            ("[ mcp_servers.x ]\n", ["x"]),
            ("[mcp_servers.\"x\"]\n", ["x"]),
            ("[mcp_servers.'x']\n", ["x"]),
            ("[mcp_servers . x . env]\n", ["x"]),
            ("mcp_servers.x.command = \"a\"\n", ["x"]),
            ("mcp_servers.x = { command = \"a\" }\n", ["x"]),
            ("[mcp_servers]\nx = { command = \"a\" }\n", ["x"]),
            ("[mcp_servers]\ny.command = \"a\"\n", ["y"]),
            ("[other]\nmcp_servers.z.command = \"a\"\n", []),
            ("mcp_servers = { w = { command = \"a\" } }\n", []),
            ("[mcp_servers.x] junk\n", ["x"]),
            ("# [mcp_servers.c]\n", []),
        ]
        for row in table {
            #expect(CodexConfigServerNames.definedNames(inTOML: row.text) == row.names, "input: \(row.text)")
        }
    }

    /// **Re-review N1: CRLF files.** In Swift `"\r\n"` is ONE `Character`,
    /// so splitting on `"\n"` leaves a CRLF file as one line (measured by
    /// the reviewer: the three-line sample below splits into 1). Each row's
    /// expected names are literal: a comment line then a header; two
    /// headers; and a `[mcp_servers]` table (whose `]` is followed by `\r`
    /// if the line is not split correctly) with a bare key.
    ///
    /// A lone `\r` or mixed-ending row is deliberately NOT pinned: TOML 1.0
    /// defines a newline as LF or CRLF only, and what codex-cli itself does
    /// with a bare CR was not measured, so no expected value has
    /// independent provenance.
    ///
    /// Production edit that makes this fail: split the text with
    /// `split(separator: "\n")` (the code at a3d78c5) instead of on line
    /// boundaries that include CRLF.
    @Test func crlfLineEndingsSplitIntoLines() {
        let table: [(text: String, names: Set<String>)] = [
            ("# c\r\n[mcp_servers.x]\r\n", ["x"]),
            ("[mcp_servers.a]\r\nurl = 1\r\n[mcp_servers.b]\r\n", ["a", "b"]),
            ("[mcp_servers]\r\n y = {}\r\n", ["y"]),
        ]
        for row in table {
            #expect(CodexConfigServerNames.definedNames(inTOML: row.text) == row.names, "input: \(row.text.debugDescription)")
        }
        // Paired control: the same rows with LF endings already scan right,
        // so a red above is the line ending, not the forms.
        for row in table {
            let lf = row.text.replacingOccurrences(of: "\r\n", with: "\n")
            #expect(CodexConfigServerNames.definedNames(inTOML: lf) == row.names, "LF control: \(lf.debugDescription)")
        }
    }
}
