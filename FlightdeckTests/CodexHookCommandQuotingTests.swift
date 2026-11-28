import Foundation
import Testing
@testable import Flightdeck

/// **`HookConfigWriter.makeCodexHookTOML`'s curl command is a SHELL command
/// string, and the headers path is interpolated into it unquoted.**
///
/// Codex takes its hook configuration as `-c 'hooks.<Event>=[{hooks=[{type=
/// "command",command="<one string>",timeout=5}]}]'`. `command` is ONE
/// string, and this codebase's own author established shell tokenization as
/// the model for it by writing `--header 'Content-Type: application/json'`
/// and `--header 'Expect:'` with single quotes: those quotes are meaningless
/// under any other reading, and under a naive whitespace split they would
/// arrive as literal apostrophes in the header value. So the contract this
/// suite holds `makeCodexHookTOML` to is: **after the shell has tokenized
/// the command, curl receives the headers path as exactly one argument.**
///
/// **Why no existing test can see the defect.** In production
/// `FlightdeckDatabase.stateDirectory` is `~/Library/Application Support/
/// com.klassconcepts.Flightdeck` - a path with a space in it. Under the
/// test host that same property redirects to
/// `FileManager.default.temporaryDirectory`, which has none, and
/// `HookConfigWriterTests
/// .makeCodexHookTOMLCarriesThePortAndTheHeadersPathInCodexsOwnHookShape`
/// hardcodes `/tmp/flightdeck-hooks/headers`. Every path this slice has ever
/// tokenized has been space-free, so the one input that discriminates has
/// never been driven. `theProductionApplicationSupportPathReallyContainsASpace`
/// below is what keeps the spaced input from being dismissed as a
/// hypothetical.
///
/// **Why the obvious assertion is vacuous.** `toml.contains(headersPath)` is
/// TRUE of the broken output - the bytes are all there, just split across
/// two arguments - which is exactly why the existing test passes. The claim
/// is not presence, it is **arity**: one argument, not two. So this suite
/// tokenizes with a real `/bin/sh` rather than asserting on presence, and
/// rather than re-implementing POSIX word splitting itself (a hand-rolled
/// splitter would be a second thing to be wrong, and a test whose oracle is
/// its own author's idea of the rule proves nothing about the rule).
///
/// **Both layers, and the assertion is on the final TOML.** The command is
/// embedded in a TOML basic string, which escapes `"` as `\"` - so a fix
/// that quotes with `"` survives, but a fix that escapes the space with a
/// backslash emits a bare `\ ` into a TOML basic string, where `\ ` is not
/// a legal escape and Codex's parser rejects the whole value. Everything
/// here therefore starts from the real `makeCodexHookTOML` output and
/// decodes it, never from an intermediate the production code does not
/// actually emit. `theCodexHookTOMLContainsNoIllegalBasicStringEscape`
/// is the guard for that second layer.
///
/// **A quote or a backslash in the headers path is unreachable and is
/// deliberately not tested.** The path is
/// `<stateDirectory>/hooks/<pid>/<paneID lowercased>-<attempt>/headers`.
/// `stateDirectory` is `<Application Support>/com.klassconcepts.Flightdeck`,
/// and the macOS account short name that `Application Support` sits under
/// admits no `'`, `"`, `\`, `$` or backtick; `pid` is digits; `paneID` is a
/// lowercased UUID (hex and hyphens); `attempt` is an `Int`. Nothing
/// user-controlled reaches this string. A test for `/tmp/o'brien/headers`
/// would pin behaviour for an input that cannot occur and would push the
/// fix toward a general escaper where single-quoting is sufficient and
/// simpler. The space, by contrast, is not merely reachable: it is
/// unavoidable on every real install.
@Suite("Codex hook command shell quoting")
struct CodexHookCommandQuotingTests {

    // MARK: - Layer 1: the TOML basic string

    /// One extracted `command="..."` value from a Codex hook TOML.
    private struct ExtractedCommand {
        /// The literal bytes between the delimiting quotes, escapes intact.
        let rawLiteral: String
        /// Those bytes with TOML basic-string escapes resolved - what
        /// Codex's TOML parser would hand to the shell.
        let decoded: String
        /// Every backslash sequence that is NOT a legal TOML 1.0 basic
        /// string escape (`\b \t \n \f \r \" \\ \uXXXX \UXXXXXXXX`).
        let illegalEscapes: [String]
        /// Whether a closing `"` was actually found.
        let isTerminated: Bool
    }

    /// Pulls the `command` value out of `[{hooks=[{type="command",command=
    /// "...",timeout=5}]}]` and decodes it as a TOML basic string.
    ///
    /// The `command="` needle is disambiguated from the `type="command"`
    /// that precedes it by requiring the preceding byte to be `,` or `{`:
    /// in `type="command",command="` the earlier occurrence of the word
    /// `command` is followed by `"`, not by `="`, so it cannot match at
    /// all, and the boundary check is belt-and-braces against a future key
    /// reordering.
    private static func extractCommand(fromTOML toml: String) -> ExtractedCommand? {
        let chars = Array(toml)
        let needle = Array("command=\"")
        var contentStart: Int?
        var index = 0
        while index + needle.count <= chars.count {
            if Array(chars[index..<(index + needle.count)]) == needle {
                let previous: Character? = index > 0 ? chars[index - 1] : nil
                if previous == nil || previous == "," || previous == "{" {
                    contentStart = index + needle.count
                    break
                }
            }
            index += 1
        }
        guard let start = contentStart else { return nil }

        var rawLiteral = ""
        var decoded = ""
        var illegal: [String] = []
        var isTerminated = false
        var cursor = start
        while cursor < chars.count {
            let character = chars[cursor]
            if character == "\\" {
                guard cursor + 1 < chars.count else {
                    illegal.append("a trailing backslash with nothing after it")
                    break
                }
                let escape = chars[cursor + 1]
                rawLiteral.append(character)
                rawLiteral.append(escape)
                switch escape {
                case "b": decoded.append("\u{08}")
                case "t": decoded.append("\t")
                case "n": decoded.append("\n")
                case "f": decoded.append("\u{0C}")
                case "r": decoded.append("\r")
                case "\"": decoded.append("\"")
                case "\\": decoded.append("\\")
                case "u", "U":
                    let width = escape == "u" ? 4 : 8
                    let hexStart = cursor + 2
                    let hexEnd = hexStart + width
                    if hexEnd <= chars.count,
                       let value = UInt32(String(chars[hexStart..<hexEnd]), radix: 16),
                       let scalar = Unicode.Scalar(value) {
                        decoded.append(Character(scalar))
                        rawLiteral.append(String(chars[hexStart..<hexEnd]))
                        cursor = hexEnd
                        continue
                    }
                    illegal.append("\\\(escape) without \(width) hex digits after it")
                default:
                    // The case a backslash-escaping fix would land in: `\ `
                    // is not a TOML escape, so the value Codex parses is
                    // not the value the author wrote.
                    illegal.append("\\\(escape)")
                    decoded.append(escape)
                }
                cursor += 2
                continue
            }
            if character == "\"" {
                isTerminated = true
                break
            }
            rawLiteral.append(character)
            decoded.append(character)
            cursor += 1
        }
        return ExtractedCommand(rawLiteral: rawLiteral, decoded: decoded, illegalEscapes: illegal, isTerminated: isTerminated)
    }

    // MARK: - Layer 2: the shell, used as an oracle rather than re-implemented

    private struct ShellSplit {
        let words: [String]
        let status: Int32
        let stderr: String
    }

    /// Tokenizes `command` with the real `/bin/sh`, **without executing
    /// it**: `set -- <command>` performs exactly the word splitting, quote
    /// removal and pathname expansion a command invocation would, and then
    /// the loop prints the resulting positional parameters one per line.
    /// Nothing is exec'd, so `/usr/bin/curl` is never actually run and
    /// `--data-binary @-` never reads stdin.
    ///
    /// The command string is passed through byte-for-byte. Substituting a
    /// recorder for the program name would have been the other way to do
    /// this; `set --` is preferred because it modifies nothing at all, and
    /// because the program name itself then shows up as `$1`, which is a
    /// free premise check that the split happened.
    private static func shellSplit(_ command: String) throws -> ShellSplit {
        let script = """
            set -- \(command)
            for a in "$@"; do printf '%s\\n' "$a"; done
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // Drained before `waitUntilExit`, matching every other Process
        // helper in this suite: waiting first deadlocks on a full pipe.
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var lines = String(decoding: outData, as: UTF8.self).components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return ShellSplit(
            words: lines,
            status: process.terminationStatus,
            stderr: String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// The full pipeline one test actually asserts against: real production
    /// TOML in, shell words out.
    private static func shellWordsOfCodexHookCommand(port: UInt16, headersPath: String) throws -> [String] {
        let toml = HookConfigWriter.makeCodexHookTOML(port: port, headersPath: headersPath)
        let extracted = try #require(Self.extractCommand(fromTOML: toml), "no command=\"...\" value in the emitted hook TOML: \(toml)")
        try #require(extracted.isTerminated, "the command TOML string is unterminated: \(toml)")
        let split = try Self.shellSplit(extracted.decoded)
        try #require(split.status == 0, "the shell rejected the emitted command: \(split.stderr)\ncommand was: \(extracted.decoded)")
        return split.words
    }

    // MARK: - Fixtures

    /// A headers path shaped exactly like the one production builds, space
    /// and all: `<Application Support>/com.klassconcepts.Flightdeck/hooks/
    /// <pid>/<paneID>-<attempt>/headers`.
    private static let spacedHeadersPath =
        "/Users/tester/Library/Application Support/com.klassconcepts.Flightdeck/hooks/4242/9d4a1c2e-0b77-4f31-9a55-6c1e2f3a4b5c-1/headers"

    /// The same shape with every space removed - the input every existing
    /// test in this slice uses, kept here as the paired negative.
    private static let spaceFreeHeadersPath =
        "/private/var/folders/t7/flightdeck-test/hooks/4242/9d4a1c2e-0b77-4f31-9a55-6c1e2f3a4b5c-1/headers"

    // MARK: - Premise: the spaced path is what production actually builds

    /// **Premise, not a behaviour claim.** `spacedHeadersPath` above is only
    /// worth testing if the real one has a space, and it does:
    /// `FlightdeckDatabase.stateDirectory`'s production branch (the one the
    /// test host redirects away from) is
    /// `FileManager.urls(for: .applicationSupportDirectory, ...)` plus
    /// `com.klassconcepts.Flightdeck`, and `Application Support` has a space
    /// in its name on every macOS install, sandboxed or not.
    ///
    /// This is deliberately asserted against `FileManager`'s own answer
    /// rather than against a string literal copied out of
    /// `FlightdeckDatabase`: a literal would still read "true" if Apple
    /// renamed the directory, and the whole point is that this input is a
    /// fact about the machine rather than about this test file.
    ///
    /// Production edit that makes this fail: move `stateDirectory` off
    /// `Application Support` (to `~/.flightdeck`, say). That would also
    /// retire the defect, and this premise going red is the correct signal
    /// that the tests below no longer describe production.
    @Test func theProductionApplicationSupportPathReallyContainsASpace() throws {
        let applicationSupport = try #require(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            "no Application Support directory for the user domain"
        )
        #expect(applicationSupport.lastPathComponent == "Application Support")
        #expect(applicationSupport.path.contains(" "), "premise: the production state directory's parent really does contain a space, so the spaced fixture below is not hypothetical: \(applicationSupport.path)")
        #expect(Self.spacedHeadersPath.contains(" "), "premise: the fixture path kept its space - a tidy-up that removes it silently removes the only discriminating property this suite has")
        #expect(!Self.spacedHeadersPath.contains("\n"), "premise: no newline in the fixture, because the shell oracle below is newline-delimited")
        #expect(!Self.spaceFreeHeadersPath.contains(" "), "premise: the paired-negative fixture really has no space")
    }

    // MARK: - Oracle self-test

    /// The oracle's own self-test, over handcrafted strings rather than
    /// production output, so that a red below reads as "the production
    /// command lacks quoting" and never as "the splitter is broken."
    ///
    /// Covers all three quoting forms a fix might reach for, because the
    /// assertions in the real tests are deliberately fix-agnostic: they say
    /// "one argument", not "single quotes".
    ///
    /// No production edit makes this fail; a regression here is a defect in
    /// `shellSplit` itself, the same standing this suite's peers give their
    /// own matcher self-tests.
    @Test func theShellOracleSplitsOnUnquotedSpacesAndHonoursAllThreeQuotingForms() throws {
        let unquoted = try Self.shellSplit("/bin/echo a b")
        try #require(unquoted.status == 0, "the shell rejected the sample: \(unquoted.stderr)")
        #expect(unquoted.words == ["/bin/echo", "a", "b"], "split \(unquoted.words)")

        let singleQuoted = try Self.shellSplit("/bin/echo 'a b'")
        #expect(singleQuoted.words == ["/bin/echo", "a b"], "split \(singleQuoted.words)")

        let doubleQuoted = try Self.shellSplit("/bin/echo \"a b\"")
        #expect(doubleQuoted.words == ["/bin/echo", "a b"], "split \(doubleQuoted.words)")

        let backslashEscaped = try Self.shellSplit("/bin/echo a\\ b")
        #expect(backslashEscaped.words == ["/bin/echo", "a b"], "split \(backslashEscaped.words)")

        // The exact failure the production command has, reduced: an
        // unquoted space in an `@`-prefixed value becomes two arguments.
        let theDefectReduced = try Self.shellSplit("/bin/echo --header @/a b/c")
        #expect(theDefectReduced.words == ["/bin/echo", "--header", "@/a", "b/c"], "split \(theDefectReduced.words)")
    }

    // MARK: - The defect

    /// **The defect.** A headers path containing a space must reach curl as
    /// ONE argument.
    ///
    /// What the broken build does: the shell splits
    /// `--header @/Users/tester/Library/Application Support/.../headers`
    /// into `--header`, `@/Users/tester/Library/Application` and
    /// `Support/.../headers`. curl then reads a nonexistent headers file,
    /// sends no `X-Flightdeck-Token`, `HookListener` rejects the POST, no
    /// `SessionStart` ever arrives, the pane never learns its session id,
    /// and every Codex pane on every real install is permanently
    /// unresumable and badged "Attention unavailable".
    ///
    /// **Three assertions, and each is load-bearing:**
    ///
    /// 1. Exactly one word equals `@<headersPath>`. This is the arity claim.
    ///    `toml.contains(headersPath)` is true of the broken build and is
    ///    what the existing test asserts; this is not.
    /// 2. The word before it is `--header`. Without this, a path that
    ///    survived as one argument in the wrong position would pass.
    /// 3. The word count does not depend on whether the path has a space,
    ///    compared against the space-free fixture. This is what catches a
    ///    fix that quotes the path but leaves a stray extra token behind,
    ///    and it needs no hardcoded count that a later added curl flag
    ///    would falsify.
    ///
    /// The positive control is in the same command and is why a red here
    /// cannot be blamed on the oracle: `Content-Type: application/json`
    /// also contains a space, is also interpolated into the same string,
    /// IS single-quoted, and is asserted to survive as one word. Same
    /// shell, same command, one quoted space-bearing value survives and
    /// one unquoted one does not.
    ///
    /// **Production edit that makes this pass** (`HookConfigWriter.swift`,
    /// `makeCodexHookTOML`), single-quoting being the correct form here
    /// because nothing reachable in this path contains a `'`:
    ///
    /// ```diff
    /// -    --header @\(headersPath) --header 'Content-Type: ...
    /// +    --header '@\(headersPath)' --header 'Content-Type: ...
    /// ```
    ///
    /// Backslash-escaping the spaces satisfies this test too, but only if
    /// the TOML layer learns to escape `\` as `\\` at the same time - see
    /// `theCodexHookTOMLContainsNoIllegalBasicStringEscape`.
    @Test func aSpaceBearingHeadersPathReachesCurlAsExactlyOneArgument() throws {
        let headersPath = Self.spacedHeadersPath
        try #require(headersPath.contains(" "), "premise: this test's whole discriminating power is the space in this path")
        try #require(!headersPath.contains("\n"), "premise: no newline, so the newline-delimited oracle is faithful")

        let words = try Self.shellWordsOfCodexHookCommand(port: 51_234, headersPath: headersPath)
        try #require(words.first == "/usr/bin/curl", "premise: the shell split produced a curl invocation at all: \(words)")

        // Positive control, and the reason a red below is about quoting and
        // not about the oracle: a space-bearing value in the SAME command
        // that IS quoted survives as one word.
        #expect(
            words.filter { $0 == "Content-Type: application/json" }.count == 1,
            "control: the already-quoted space-bearing header did not survive as one word, so the oracle is suspect rather than the production string: \(words)"
        )

        let expectedArgument = "@\(headersPath)"
        #expect(
            words.filter { $0 == expectedArgument }.count == 1,
            "the headers path did not survive shell tokenization as one argument; curl gets a truncated path and sends no token. words: \(words)"
        )

        let indexOfPath = words.firstIndex(of: expectedArgument)
        if let indexOfPath, indexOfPath > 0 {
            #expect(words[indexOfPath - 1] == "--header", "the headers-file reference is not the value of a --header flag: \(words)")
        } else {
            #expect(Bool(false), "no `@<headersPath>` argument to check the preceding flag of: \(words)")
        }

        let spaceFreeWords = try Self.shellWordsOfCodexHookCommand(port: 51_234, headersPath: Self.spaceFreeHeadersPath)
        #expect(
            words.count == spaceFreeWords.count,
            "the number of arguments curl receives depends on whether the headers path contains a space: \(words.count) vs \(spaceFreeWords.count)"
        )
    }

    /// **The paired negative: the fix must not break the space-free case.**
    /// A space-free path must arrive as exactly one argument whose bytes are
    /// the path and nothing else - no acquired quote characters, no
    /// percent-encoding, no backslashes. `words.filter { $0 == ... }` is an
    /// equality check on the post-tokenization value, so any of those
    /// leaking INTO the argument (rather than being consumed by the shell)
    /// fails here even though they would pass a `contains` check.
    ///
    /// **This is green today and is a characterisation pin**, not a
    /// red-by-design row: the current build already gets the space-free
    /// case right, and that is precisely why nobody noticed the spaced one.
    /// Its job is to stay green across the fix.
    ///
    /// Production edit that makes this fail: a fix that escapes by
    /// substitution rather than by quoting, e.g. replacing `" "` with
    /// `"%20"` or wrapping the value so curl sees `@"<path>"` - the first
    /// is a no-op here and the second changes the argument's bytes.
    @Test func aSpaceFreeHeadersPathAcquiresNoSpuriousQuotingFromTheFix() throws {
        let headersPath = Self.spaceFreeHeadersPath
        try #require(!headersPath.contains(" "), "premise: this fixture is the space-free one")

        let words = try Self.shellWordsOfCodexHookCommand(port: 51_234, headersPath: headersPath)
        try #require(words.first == "/usr/bin/curl", "premise: the shell split produced a curl invocation at all: \(words)")

        let expectedArgument = "@\(headersPath)"
        #expect(
            words.filter { $0 == expectedArgument }.count == 1,
            "a space-free headers path no longer arrives as exactly its own bytes - the quoting fix leaked characters into the argument: \(words)"
        )
        let indexOfPath = words.firstIndex(of: expectedArgument)
        if let indexOfPath, indexOfPath > 0 {
            #expect(words[indexOfPath - 1] == "--header", "the headers-file reference is not the value of a --header flag: \(words)")
        } else {
            #expect(Bool(false), "no `@<headersPath>` argument to check the preceding flag of: \(words)")
        }
        // The other two headers are unchanged too, so a fix cannot buy the
        // path's correctness by disturbing the rest of the command.
        #expect(words.contains("Content-Type: application/json"), "the content-type header stopped arriving as one argument: \(words)")
        #expect(words.contains("Expect:"), "the Expect-suppressing header stopped arriving as one argument: \(words)")
        #expect(words.contains("http://127.0.0.1:51234/hook"), "the listener URL stopped arriving as one argument: \(words)")
    }

    /// **The second layer.** Whatever quoting the fix adds has to be legal
    /// inside a TOML basic string, because that is where the command
    /// physically lives. `makeCodexHookTOML` escapes `"` today and nothing
    /// else, so a fix that escapes the space as `\ ` would emit a basic
    /// string containing `\ `, which TOML 1.0 does not define - Codex's
    /// parser rejects the whole `-c` value and the hook is not merely
    /// mis-quoted, it is absent.
    ///
    /// Asserted against the final TOML output rather than an intermediate,
    /// which is the only level at which this is visible at all.
    ///
    /// **Green today and a characterisation pin**: the current command
    /// contains no backslash, so there is nothing to mis-escape yet. It is
    /// here to catch the wrong fix, not the current defect.
    ///
    /// Production edit that makes this fail: escape the space with a
    /// backslash in `makeCodexHookTOML`'s `command` without also adding
    /// `.replacingOccurrences(of: "\\", with: "\\\\")` to the TOML escaping
    /// step above it.
    @Test func theCodexHookTOMLContainsNoIllegalBasicStringEscape() throws {
        for headersPath in [Self.spacedHeadersPath, Self.spaceFreeHeadersPath] {
            let toml = HookConfigWriter.makeCodexHookTOML(port: 51_234, headersPath: headersPath)
            let extracted = try #require(Self.extractCommand(fromTOML: toml), "no command=\"...\" value in the emitted hook TOML: \(toml)")
            #expect(extracted.isTerminated, "the command TOML string is unterminated, so a `\"` reached the value unescaped: \(toml)")
            #expect(
                extracted.illegalEscapes.isEmpty,
                "the command value contains escape sequences TOML basic strings do not define, so Codex rejects the whole hook: \(extracted.illegalEscapes) in \(extracted.rawLiteral)"
            )
        }
    }

    /// The extractor's own self-test, over literal TOML rather than
    /// production output - same standing as the oracle self-test above.
    /// Without it, "no illegal escapes" and "one argument" could both be
    /// passing because the extractor silently returned the wrong span.
    ///
    /// No production edit makes this fail; a regression here is a defect in
    /// `extractCommand(fromTOML:)` itself.
    @Test func theExtractorFindsTheCommandValueAndNotTheTypeCommandKey() throws {
        let sample = #"[{hooks=[{type="command",command="/usr/bin/curl --header 'a b'",timeout=5}]}]"#
        let extracted = try #require(Self.extractCommand(fromTOML: sample))
        #expect(extracted.decoded == "/usr/bin/curl --header 'a b'", "extracted \(extracted.decoded)")
        #expect(extracted.isTerminated)
        #expect(extracted.illegalEscapes.isEmpty)

        // An escaped quote is decoded, not treated as the terminator.
        let escaped = #"[{hooks=[{type="command",command="/bin/echo \"x y\"",timeout=5}]}]"#
        let decodedEscaped = try #require(Self.extractCommand(fromTOML: escaped))
        #expect(decodedEscaped.decoded == "/bin/echo \"x y\"", "extracted \(decodedEscaped.decoded)")
        #expect(decodedEscaped.isTerminated)
        #expect(decodedEscaped.illegalEscapes.isEmpty)

        // Known positive for the illegal-escape detector: `\ ` is exactly
        // what a backslash-escaping fix would emit through today's
        // quote-only TOML escaper.
        let illegal = #"[{hooks=[{type="command",command="/bin/echo a\ b",timeout=5}]}]"#
        let flagged = try #require(Self.extractCommand(fromTOML: illegal))
        #expect(flagged.illegalEscapes == ["\\ "], "flagged \(flagged.illegalEscapes)")

        // And a legal `\\`, which is what the CORRECT version of that fix
        // emits, must not be flagged.
        let legal = #"[{hooks=[{type="command",command="/bin/echo a\\ b",timeout=5}]}]"#
        let notFlagged = try #require(Self.extractCommand(fromTOML: legal))
        #expect(notFlagged.illegalEscapes.isEmpty, "flagged \(notFlagged.illegalEscapes)")
        #expect(notFlagged.decoded == #"/bin/echo a\ b"#, "extracted \(notFlagged.decoded)")
    }
}
