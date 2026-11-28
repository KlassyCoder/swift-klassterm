import AppKit
import CoreFoundation
import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// Pure, SwiftTerm-free tests for `PaneDropFormatter` and `PaneDropPlanner`
/// (the File Drop Into Panes plan and its Amendment 1). No SwiftTerm import
/// here - view-level delivery, IME, registration, and the marker-drift
/// guard (T10) live in `PaneDropDeliveryTests`, which does import it.
///
/// `@MainActor`: `PaneDropPlanner` and `PaneSessionState` are declared in
/// the app target, which carries `SWIFT_DEFAULT_ACTOR_ISOLATION =
/// MainActor`; `FlightdeckTests` does not, so referencing either from a
/// test requires an explicit MainActor context (see `SendSplitTests`'s own
/// header comment for the same fact stated against `PaneSession`).
/// `PaneDropFormatter` itself is `nonisolated` and does not need this, but
/// one suite is simpler than splitting formatter-only tests out further.
@MainActor
@Suite("Pane drop formatter (File Drop Into Panes)")
struct PaneDropFormatterTests {

    // MARK: - T1: escape

    /// **T1.** Backslash-escapes exactly the 24 named punctuation
    /// characters (Terminal.app's own convention); alphanumerics, the 9
    /// safe punctuation characters, and all non-ASCII pass unchanged.
    ///
    /// Production edit that makes this fail: widen or narrow
    /// `unescapedSafePunctuation`, or change the printable-ASCII range
    /// guard in `escape(_:)`.
    @Test func escapeBackslashEscapesTerminalAppPunctuationOnly() {
        #expect(PaneDropFormatter.escape("/a b") == "/a\\ b")
        #expect(PaneDropFormatter.escape("/Users/me/My File (1).png") == "/Users/me/My\\ File\\ \\(1\\).png")
        #expect(PaneDropFormatter.escape("/x/it's $HOME!") == "/x/it\\'s\\ \\$HOME\\!")
        #expect(PaneDropFormatter.escape("/back\\slash") == "/back\\\\slash")

        // The 24 escaped characters, named individually so a mutation
        // narrowing the escaped set to any subset still reds on the
        // characters it drops.
        let escapedSet: [Character] = [
            " ", "!", "\"", "#", "$", "&", "'", "(", ")", "*", ";",
            "<", "=", ">", "?", "[", "\\", "]", "^", "`", "{", "|", "}", "~"
        ]
        #expect(escapedSet.count == 24) // premise: the plan names exactly 24
        for character in escapedSet {
            let input = "/" + String(character)
            let expected = "/\\" + String(character)
            #expect(PaneDropFormatter.escape(input) == expected, "expected '\(character)' to gain exactly one leading backslash")
        }

        let safe = "abcXYZ019/._-+,:@%"
        #expect(PaneDropFormatter.escape(safe) == safe)

        #expect(PaneDropFormatter.escape("/café/😀/\u{200D}") == "/café/😀/\u{200D}")
    }

    // MARK: - T2: Claude Code 2.1.280 compatibility

    /// Reimplements Claude Code 2.1.280's pasted-path unescaper `x()`
    /// (plan section 1.4): protect an escaped backslash (`\\`, two chars)
    /// behind a placeholder, remove every remaining `\X` pair, then restore
    /// the placeholder as a single backslash.
    private func claudeUnescape(_ escaped: String) -> String {
        let placeholder = "\u{E000}"
        let protectedDoubled = escaped.replacingOccurrences(of: "\\\\", with: placeholder)
        var out = ""
        var iterator = protectedDoubled.makeIterator()
        while let c = iterator.next() {
            if c == "\\", let next = iterator.next() {
                out.append(next)
            } else {
                out.append(c)
            }
        }
        return out.replacingOccurrences(of: placeholder, with: "\\")
    }

    /// Reimplements Claude Code 2.1.280's multi-path splitter (plan section
    /// 1.4): split on a space immediately followed by `/` (the Windows
    /// `[A-Za-z]:\` branch of its regex is not exercised - these fixtures
    /// are POSIX paths only), then split each piece on `\n` and drop blanks.
    private func claudeSplit(_ text: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i] == " ", i + 1 < chars.count, chars[i + 1] == "/" {
                pieces.append(current)
                current = ""
                i += 1
                continue
            }
            current.append(chars[i])
            i += 1
        }
        pieces.append(current)

        var result: [String] = []
        for piece in pieces {
            for line in piece.split(separator: "\n", omittingEmptySubsequences: false) {
                let s = String(line)
                if !s.isEmpty { result.append(s) }
            }
        }
        return result
    }

    /// **T2.** `escape(_:)` round-trips through Claude Code's own
    /// unescaper for every fixture path, and its splitter recovers exactly
    /// one piece per dropped file from the formatter's joined output.
    ///
    /// Production edit that makes this fail: switch `content(for:)`'s file
    /// join to single-quoting (the split row then yields one piece, not
    /// two), or drop `\` from `escape`'s escaped set (the backslash-path
    /// round trip fails).
    @Test func claudeCodeCanUnescapeAndSplitTheFormatterOutput() throws {
        let paths = ["/tmp/a b.png", "/tmp/it's.jpg", "/tmp/back\\slash.gif", "/tmp/end\\", "/tmp/$x!*?~.webp"]
        for p in paths {
            #expect(claudeUnescape(PaneDropFormatter.escape(p)) == p)
        }

        let aURL = URL(fileURLWithPath: "/tmp/a.png").absoluteString
        let bURL = URL(fileURLWithPath: "/tmp/b c.png").absoluteString
        let content = try #require(
            PaneDropFormatter.content(for: [PaneDropItem(fileURLString: aURL), PaneDropItem(fileURLString: bURL)], bracketedPaste: true).successValue
        )
        let pieces = claudeSplit(content)
        #expect(pieces.count == 2)
        for piece in pieces {
            let unescaped = claudeUnescape(piece.trimmingCharacters(in: .whitespaces))
            let lower = unescaped.lowercased()
            #expect(
                lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
                    || lower.hasSuffix(".gif") || lower.hasSuffix(".webp"),
                "expected an image extension, got \(unescaped)"
            )
        }
    }

    // MARK: - T3: forbidden scalars (mandatory)

    /// **T3, mandatory.** The forbidden set is the explicit list
    /// U+0000-U+001F, U+007F, U+0080-U+009F - never a Unicode category
    /// (`general/unicode-category-sweeps-are-the-wrong-granularity.md`).
    ///
    /// Production edit that makes this fail: narrow the set to `\n` only
    /// (an escape route stays open), or widen it to a Unicode category such
    /// as `CharacterSet.controlCharacters` (ZWJ/ZWNJ would then wrongly
    /// refuse Persian/Indic filenames).
    @Test func forbiddenScalarsAreExactlyTheNamedControlRanges() {
        let forbidden: [Unicode.Scalar] = ["\u{0}", "\u{9}", "\u{A}", "\u{D}", "\u{1B}", "\u{1F}", "\u{7F}", "\u{80}", "\u{85}", "\u{9F}"]
        for scalar in forbidden {
            #expect(PaneDropFormatter.isForbiddenScalar(scalar), "expected U+\(String(format: "%04X", scalar.value)) to be forbidden")
        }
        let allowed: [Unicode.Scalar] = ["\u{20}", "\u{7E}", "\u{A0}", "\u{200C}", "\u{200D}", "\u{202E}"]
        for scalar in allowed {
            #expect(!PaneDropFormatter.isForbiddenScalar(scalar), "expected U+\(String(format: "%04X", scalar.value)) to be allowed")
        }
    }

    // MARK: - TF1: path(fromFileURLString:) (mandatory, = plan's T4)

    /// **TF1, mandatory.** The full file-URL-string recovery matrix
    /// (plan rows R17-R22, R28-R29; Amendment 1's AR11).
    ///
    /// The `file://localhost/...` row was carried from the plan/amendment as
    /// UNVERIFIED (Amendment 1 section 2 never re-measured `host()` for
    /// `localhost` specifically); **resolved, not still open**: measured
    /// with a scratch probe on this toolchain, `host(percentEncoded:
    /// false)` for that URL returns `"localhost"`, which the production
    /// code's case-insensitive comparison accepts, so the row succeeding
    /// with `"/tmp/a.png"` is confirmed correct rather than merely hoped
    /// for.
    ///
    /// **Corrected: dropping the `NSURL(...).filePathURL` fallback reds
    /// NEITHER this row nor the live-reference test below.** For the dead
    /// reference here, the natural minimal-diff version of that mutation
    /// (always return `.notALocalFileURL` immediately when
    /// `!url.isFileURL`, never attempting the fallback call at all)
    /// produces the SAME `.failure(.notALocalFileURL)` as attempting the
    /// fallback and having it fail to `nil` - observably identical. For the
    /// LIVE reference in
    /// `pathFromFileURLStringResolvesALiveFileReferenceURLLikeFinderProvides`,
    /// it is even more direct: measured with a scratch probe,
    /// `URL(string:)` on a genuinely live reference URL string parses with
    /// `isFileURL == true` directly, so `path(fromFileURLString:)` never
    /// even ENTERS the `if !url.isFileURL` branch the fallback lives in -
    /// nothing in either test can red on removing it. **Accepted gap:**
    /// the fallback's SUCCESS path (a non-`isFileURL` string that
    /// `NSURL(string:)?.filePathURL` nonetheless resolves) is unmeasured on
    /// this macOS version and untested by this suite.
    ///
    /// Production edit that makes this fail: read `.path` instead of
    /// `.path(percentEncoded: false)` (the NUL/newline rows stop refusing);
    /// drop the host check (the `otherhost` row delivers).
    @Test func pathFromFileURLStringCoversTheFullRecoveryMatrix() throws {
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/a.png?junk=1#frag").successValue == "/tmp/a.png")
        #expect(PaneDropFormatter.path(fromFileURLString: "file://otherhost/tmp/a.png").failureValue == .notALocalFileURL)
        #expect(PaneDropFormatter.path(fromFileURLString: "file://localhost/tmp/a.png").successValue == "/tmp/a.png") // measured: host() == "localhost", verified (see doc comment above)
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/a%00b.png").failureValue == .controlCharacter)
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/a%0Ab.png").failureValue == .controlCharacter)
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/a%1B%5B201~b.png").failureValue == .controlCharacter)
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/a%FFb.png").failureValue == .unrepresentablePath)
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/dir/").successValue == "/tmp/dir")
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///").successValue == "/")
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/../etc/x").successValue == "/tmp/../etc/x")
        #expect(PaneDropFormatter.path(fromFileURLString: "file:tmp/rel.png").failureValue == .notALocalFileURL)
        #expect(PaneDropFormatter.path(fromFileURLString: "https://example.com/x.png").failureValue == .notALocalFileURL)
        #expect(PaneDropFormatter.path(fromFileURLString: "file:///tmp/caf%C3%A9.png").successValue == "/tmp/café.png")

        // AR11: a dead file-reference URL. Premise (amendment section 2's
        // measured fact): this string does not parse as a file URL at all,
        // so the function must fall through to the `NSURL(...).filePathURL`
        // resolution and find IT nil too, rather than succeeding some other
        // way.
        let referenceURLString = "file:///.file/id=6571367.99999999"
        #expect(URL(string: referenceURLString)?.isFileURL == false, "premise: a reference URL string parses with isFileURL == false")
        #expect(PaneDropFormatter.path(fromFileURLString: referenceURLString).failureValue == .notALocalFileURL)
    }

    /// **TF1's live-reference-URL row (AR10, resolved).** Amendment 1
    /// named this UNVERIFIED - no live reference URL was constructed. This
    /// test builds a REAL one: a temp file whose name carries a space and
    /// an apostrophe (also exercising `escape(_:)`), with its reference-URL
    /// string built via `CFURLCreateFileReferenceURL` +
    /// `CFURLGetString` - never `(url as URL).absoluteString`, which,
    /// measured with a scratch probe, returns an ALREADY-RESOLVED path for
    /// a bridged `CFURL` rather than the `file:///.file/id=...` form Finder
    /// actually writes to `public.file-url`; only `CFURLGetString` gives
    /// that literal string.
    ///
    /// **The expected path is POSIX `realpath(3)`, not
    /// `URL.resolvingSymlinksInPath()`.** The reviewer's own suggested
    /// expectation (`resolvingSymlinksInPath()`) does NOT hold: measured
    /// with a scratch probe, `resolvingSymlinksInPath()` leaves `/tmp` (and
    /// `/var`) unresolved - a long-standing Foundation quirk that special-
    /// cases those top-level compatibility symlinks and does not walk them
    /// to their `/private/...` targets - while a live reference URL's
    /// resolution goes through the real kernel-level path and DOES return
    /// `/private/tmp/...` (or `/private/var/...` under
    /// `FileManager.default.temporaryDirectory`, which is itself under
    /// `/var`). Using `resolvingSymlinksInPath()` here would fail this row
    /// on every real Mac; `realpath(3)` is independent of both `URL`'s own
    /// resolution and the reference-URL machinery under test, and matched
    /// the decoded path exactly when probed.
    ///
    /// **Corrected: neither "read `.path` instead of `.path(percentEncoded:
    /// false)`" nor "drop the `NSURL(...).filePathURL` fallback" reds this
    /// test - verified with a scratch probe, not merely asserted.** On the
    /// parsed reference URL, `.path` and `.path(percentEncoded: false)`
    /// returned byte-identical strings (both already fully resolved by the
    /// time either accessor runs), and `isFileURL == true` means
    /// `path(fromFileURLString:)` never enters the fallback branch at all
    /// for this fixture (see the sibling test's doc comment for the same
    /// finding). Both were accepted as an unmeasured gap there rather than
    /// claimed as red-making here.
    ///
    /// **A falsifying edit that DOES work, also verified:** deriving the
    /// path via `URLComponents(string:).path` (or hand percent-decoding the
    /// raw string) instead of `URL.path(percentEncoded: false)` - measured
    /// with the same probe, `URLComponents(string: referenceURLString).path`
    /// returns the LITERAL, unresolved `"/.file/id=<numbers>"`, not the
    /// canonical path, because `URLComponents` never triggers whatever
    /// OS-level resolution `URL.path(percentEncoded:)` performs on a
    /// reference URL.
    @Test func pathFromFileURLStringResolvesALiveFileReferenceURLLikeFinderProvides() throws {
        let directory = TestScratch.root
            .appendingPathComponent("panedrop-tf1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("a b's file.png")
        try Data("x".utf8).write(to: fileURL)

        guard let referenceCFURL = CFURLCreateFileReferenceURL(kCFAllocatorDefault, fileURL as CFURL, nil)?.takeRetainedValue() else {
            Issue.record("premise: could not create a file reference URL for the fixture")
            return
        }
        guard let referenceURLString = CFURLGetString(referenceCFURL) as String? else {
            Issue.record("premise: could not read the reference URL's string form")
            return
        }
        #expect(referenceURLString.hasPrefix("file:///.file/id="), "premise: this is really a live reference URL string, Finder's own shape")

        guard let realpathPointer = realpath(fileURL.path, nil) else {
            Issue.record("premise: realpath(3) could not resolve the fixture file")
            return
        }
        let canonicalPath = String(cString: realpathPointer)
        free(realpathPointer)

        // `escape(decoded) == escape(canonicalPath)` is deliberately not
        // asserted here: `escape` is a pure, deterministic function, so
        // once `decoded == canonicalPath` holds, that equality follows for
        // free and can never fail independently - it would only ever "red"
        // in lockstep with the line above, adding no discriminating power.
        let decoded = try #require(PaneDropFormatter.path(fromFileURLString: referenceURLString).successValue)
        #expect(decoded == canonicalPath)
    }

    // MARK: - T6: caps (files)

    /// **T6, item cap.** 1000 file items succeed with exactly the arithmetic
    /// text length; 1001 refuse `.tooManyItems`, checked before content
    /// even when the 1001st drag is itself mixed (a link plus 1000 files).
    ///
    /// Production edit that makes this fail: change `maxItemCount`, or move
    /// the count check in `kind(of:)` after the mixed-content check.
    @Test func fileItemCapAcceptsOneThousandAndRefusesOneThousandOne() throws {
        let oneItem = PaneDropItem(fileURLString: URL(fileURLWithPath: "/a").absoluteString)
        let thousand = Array(repeating: oneItem, count: 1000)
        let text = try #require(PaneDropFormatter.content(for: thousand, bracketedPaste: false).successValue)
        // Arithmetic: 1000 x "/a" (2 bytes each) + 999 separators + 1 trailing space.
        #expect(text.utf8.count == 1000 * 2 + 999 + 1)
        #expect(text.utf8.count == 3000)

        let thousandOne = Array(repeating: oneItem, count: 1001)
        #expect(PaneDropFormatter.content(for: thousandOne, bracketedPaste: false).failureValue == .tooManyItems(count: 1001))

        var mixedThousandOne: [PaneDropItem] = [PaneDropItem(urlString: "https://example.com/")]
        mixedThousandOne.append(contentsOf: Array(repeating: oneItem, count: 1000))
        #expect(
            PaneDropFormatter.content(for: mixedThousandOne, bracketedPaste: false).failureValue == .tooManyItems(count: 1001),
            "the count is checked before mixed-content, so a mixed drag past the cap still reports .tooManyItems"
        )
    }

    /// **T6, byte boundary.** A 262,143-byte path (plus one trailing space)
    /// lands exactly at the 262,144-byte cap; one byte more refuses.
    ///
    /// Production edit that makes this fail: change `maxByteCount`, or use
    /// `>=` instead of `>` in the byte-cap check.
    @Test func fileByteCapBoundaryIsExactlyAtTheLimit() throws {
        let path262143 = "/" + String(repeating: "a", count: 262_142) // 1 + 262,142 = 262,143 bytes
        let path262144 = "/" + String(repeating: "a", count: 262_143) // 1 + 262,143 = 262,144 bytes

        let underCap = try #require(
            PaneDropFormatter.content(for: [PaneDropItem(fileURLString: URL(fileURLWithPath: path262143).absoluteString)], bracketedPaste: false).successValue
        )
        #expect(underCap.utf8.count == 262_144) // 262,143 + 1 trailing space

        let overCap = PaneDropFormatter.content(for: [PaneDropItem(fileURLString: URL(fileURLWithPath: path262144).absoluteString)], bracketedPaste: false)
        #expect(overCap.failureValue == .tooLarge(byteCount: 262_145)) // 262,144 + 1 trailing space
    }

    /// **T6, escape inflation.** The cap counts ESCAPED bytes: a path of
    /// spaces doubles in length once escaped, so the byte-count math must
    /// run on the escaped text, not the raw path.
    ///
    /// Production edit that makes this fail: compute the byte cap against
    /// the unescaped path length.
    @Test func fileByteCapCountsEscapedBytesNotRawCharacters() throws {
        let underCap = "/" + String(repeating: " ", count: 131_071) // escaped: 1 + 2*131,071 = 262,143
        let overCap = "/" + String(repeating: " ", count: 131_072) // escaped: 1 + 2*131,072 = 262,145

        let underText = try #require(
            PaneDropFormatter.content(for: [PaneDropItem(fileURLString: URL(fileURLWithPath: underCap).absoluteString)], bracketedPaste: false).successValue
        )
        #expect(underText.utf8.count == 262_144) // 262,143 escaped bytes + 1 trailing space

        let overResult = PaneDropFormatter.content(for: [PaneDropItem(fileURLString: URL(fileURLWithPath: overCap).absoluteString)], bracketedPaste: false)
        #expect(overResult.failureValue == .tooLarge(byteCount: 262_146)) // 262,145 escaped bytes + 1 trailing space
    }

    /// **T6, UTF-8 bytes not Characters.** A path of 131,071 two-byte
    /// scalars (unescaped, non-ASCII) lands at the byte cap even though its
    /// `Character` count is far under it.
    ///
    /// The file-URL string is built as a literal, already-percent-encoded
    /// string (`%C3%A9` repeated), NOT via `URL(fileURLWithPath:)`.
    /// Measured with a scratch probe: `URL(fileURLWithPath: "/é").absoluteString`
    /// is `"file:///e%CC%81"` - `URL(fileURLWithPath:)` silently renormalises
    /// a precomposed "é" (U+00E9, 2 UTF-8 bytes) to decomposed NFD ("e" +
    /// U+0301 combining acute, 3 UTF-8 bytes), which is a property of THAT
    /// constructor, not of `PaneDropFormatter`. Swift's `String.==` treats
    /// the two forms as canonically equal, which is exactly why the
    /// tripled byte count went unnoticed until `.utf8.count` (the thing
    /// this test exists to pin) caught it. Building the percent-encoded
    /// string directly bypasses that renormalisation and is also the more
    /// faithful shape for this seam: a real `public.file-url` pasteboard
    /// string arrives already percent-encoded, never re-run through
    /// `URL(fileURLWithPath:)` a second time.
    ///
    /// Production edit that makes this fail: count `Character`s (or
    /// `unicodeScalars`) instead of `utf8`.
    @Test func fileByteCapCountsUTF8BytesNotCharacters() throws {
        // 131,071 x precomposed "é" (%C3%A9, 2 UTF-8 bytes each) + the
        // leading "/" = 1 + 131,071*2 = 262,143 UTF-8 bytes once decoded.
        let fileURLString = "file:///" + String(repeating: "%C3%A9", count: 131_071)
        let text = try #require(
            PaneDropFormatter.content(for: [PaneDropItem(fileURLString: fileURLString)], bracketedPaste: false).successValue
        )
        #expect(text.utf8.count == 262_144) // 262,143 + 1 trailing space

        // The over-cap row: without it, a mutation that counts `Character`s
        // (or `unicodeScalars`) instead of `utf8` bytes cannot be caught -
        // the under-cap row above has only 131,073 Characters (well under
        // any plausible cap either way), so it passes identically whether
        // the code counts bytes or Characters. One more "é" pushes the
        // BYTE count over 262,144 while the Character count (131,074) stays
        // trivially small - verified with a scratch reimplementation: a
        // Character-counting mutant computes 131,074 <= 262,144 and would
        // wrongly report success here.
        let overFileURLString = "file:///" + String(repeating: "%C3%A9", count: 131_072) // 1 + 131,072*2 = 262,145 decoded bytes
        let overResult = PaneDropFormatter.content(for: [PaneDropItem(fileURLString: overFileURLString)], bracketedPaste: false)
        #expect(overResult.failureValue == .tooLarge(byteCount: 262_146)) // 262,145 + 1 trailing space
    }

    /// **T6, combined.** 999 paths under the item cap but over the byte cap.
    ///
    /// Production edit that makes this fail: check the item cap and treat
    /// that as sufficient (skip the byte cap when under 1000 items).
    @Test func fileByteCapCombinedUnderItemCapButOverByteCap() {
        let path262 = "/" + String(repeating: "a", count: 261) // 1 + 261 = 262 bytes
        let items = Array(repeating: PaneDropItem(fileURLString: URL(fileURLWithPath: path262).absoluteString), count: 999)
        let result = PaneDropFormatter.content(for: items, bracketedPaste: false)
        #expect(result.failureValue == .tooLarge(byteCount: 262_737)) // 999*262 + 998 separators + 1 trailing space
    }

    // MARK: - T7: payload

    /// **T7.** Bracketed wraps the UTF-8 payload in the two 6-byte markers;
    /// unbracketed is the bare UTF-8 bytes.
    ///
    /// Production edit that makes this fail: swap the marker bytes, or emit
    /// markers regardless of `bracketedPaste`.
    @Test func payloadWrapsInBracketsOnlyWhenRequested() {
        let bracketed = PaneDropFormatter.payload(text: "/a ", bracketedPaste: true)
        let expectedBracketed: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E, 0x2F, 0x61, 0x20, 0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]
        #expect(bracketed == expectedBracketed)
        #expect(bracketed.count == 15)

        let unbracketed = PaneDropFormatter.payload(text: "/a ", bracketedPaste: false)
        #expect(unbracketed == [0x2F, 0x61, 0x20])
    }

    // MARK: - T8: decide (mandatory)

    /// **T8, mandatory.** State precedes content in `PaneDropPlanner.decide`:
    /// every non-`.running` state refuses `.paneNotRunning` regardless of
    /// what the drag contains, `nil` refuses `.paneUnavailable`, and only
    /// `.running` ever reaches content evaluation.
    ///
    /// **Corrected:** `decide`'s state gate is `guard state == .running else
    /// { return .refuse(.paneNotRunning) }` - a plain equality check
    /// against the ONE case that is not refused, not a `switch` over
    /// `PaneSessionState`'s cases. So a future `PaneSessionState` case
    /// needs no corresponding edit here at all to stay refused by
    /// default - unlike a `switch`, which would either force a new case
    /// (Swift's exhaustiveness check) or silently fall into a `default:`
    /// this code does not have. The exhaustive enumeration in this test
    /// (every named case) is what actually catches a case this equality
    /// check treats wrongly - not "a case this switch does not cover",
    /// since there is no switch to fail to cover it.
    ///
    /// Production edit that makes this fail: check content before state
    /// (an `.exited` pane with an empty drop would then read
    /// `.noUsableContent` instead of `.paneNotRunning`); widen the gate to
    /// `state == .running || state == .terminating(...)` for some intent.
    @Test func decidePrecedesStateBeforeContentAndCoversEveryNonRunningState() {
        let items = [PaneDropItem(fileURLString: URL(fileURLWithPath: "/tmp/a.png").absoluteString)]

        let delivered = PaneDropPlanner.decide(items: items, state: .running, bracketedPasteMode: true)
        // Independent arithmetic: escape("/tmp/a.png") is unchanged (no
        // special characters), plus one trailing space, wrapped in the
        // literal marker bytes (ESC [ 2 0 0 ~ / ESC [ 2 0 1 ~) - literal
        // bytes, not `PaneDropFormatter`'s own constants, so a mutation to
        // those constants cannot hide behind this test using them too (see
        // `PaneDropDeliveryTests.bracketMarkersMatchSwiftTermExactly`, T10,
        // for the constants' own drift guard).
        let start: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]
        let end: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]
        let expectedPayload = start + Array("/tmp/a.png ".utf8) + end
        #expect(delivered == .deliver(payload: expectedPayload))

        let nonRunningStates: [PaneSessionState] = [
            .idle,
            .awaitingGeometry,
            .terminating(intent: .close),
            .terminating(intent: .restart),
            .terminating(intent: .stop),
            .exited(rawWaitStatus: 0),
            .ioError,
            .preflightFailed(reason: "x"),
            .closed,
            .dormant,
            .resumeFailed(sessionID: UUID(), rawWaitStatus: 256)
        ]
        for state in nonRunningStates {
            #expect(PaneDropPlanner.decide(items: items, state: state, bracketedPasteMode: false) == .refuse(.paneNotRunning), "expected .paneNotRunning for \(state)")
        }

        #expect(PaneDropPlanner.decide(items: items, state: nil, bracketedPasteMode: false) == .refuse(.paneUnavailable))
        #expect(PaneDropPlanner.decide(items: [], state: .exited(rawWaitStatus: 0), bracketedPasteMode: false) == .refuse(.paneNotRunning))
        #expect(PaneDropPlanner.decide(items: [], state: .running, bracketedPasteMode: false) == .refuse(.noUsableContent))
    }

    // MARK: - T9: dragOperation

    /// **T9.** Picks the first of `.copy`, `.generic`, `.link` the source
    /// mask allows; a refusal always yields `[]` regardless of the mask.
    ///
    /// Production edit that makes this fail: reorder the precedence, or
    /// return a non-empty operation for a `.refuse` decision.
    @Test func dragOperationPicksTheFirstAllowedOperationInPrecedenceOrder() {
        let deliverDecision = PaneDropDecision.deliver(payload: [0x01])
        #expect(PaneDropPlanner.dragOperation(for: deliverDecision, sourceMask: .every) == .copy)
        #expect(PaneDropPlanner.dragOperation(for: deliverDecision, sourceMask: .generic) == .generic)
        #expect(PaneDropPlanner.dragOperation(for: deliverDecision, sourceMask: .link) == .link)
        #expect(PaneDropPlanner.dragOperation(for: deliverDecision, sourceMask: [.copy, .move]) == .copy)
        #expect(PaneDropPlanner.dragOperation(for: deliverDecision, sourceMask: .move) == [])
        #expect(PaneDropPlanner.dragOperation(for: .refuse(.noUsableContent), sourceMask: .every) == [])
    }

    // MARK: - TA1: kind precedence (mandatory)

    /// **TA1, mandatory / SP-10.** The drag's kind is decided once, over
    /// every item, by precedence: files, then links, then text - never per
    /// item, and never by which representation happens to come first
    /// within one item.
    ///
    /// Production edit that makes this fail: check text or links before
    /// files (a browser-link item's title string would then win, or a
    /// Finder item's stray string would); resolve the kind per item instead
    /// of once over the whole drag.
    @Test func kindPrecedenceIsFilesThenLinksThenText() throws {
        let fileURL = URL(fileURLWithPath: "/tmp/a.png").absoluteString

        #expect(PaneDropFormatter.kind(of: [PaneDropItem(fileURLString: fileURL, text: "a.png")]).successValue == .files)
        let filesContent = try #require(
            PaneDropFormatter.content(for: [PaneDropItem(fileURLString: fileURL, text: "a.png")], bracketedPaste: false).successValue
        )
        #expect(filesContent == "/tmp/a.png ")

        #expect(PaneDropFormatter.kind(of: [PaneDropItem(urlString: "https://example.com/x", text: "Example title")]).successValue == .links)
        let linksContent = try #require(
            PaneDropFormatter.content(for: [PaneDropItem(urlString: "https://example.com/x", text: "Example title")], bracketedPaste: false).successValue
        )
        #expect(linksContent == "https://example.com/x ", "expected the URL, never the title string")

        #expect(PaneDropFormatter.kind(of: [PaneDropItem(fileURLString: fileURL, urlString: "https://example.com/")]).successValue == .files)

        #expect(PaneDropFormatter.kind(of: [PaneDropItem(text: "hi")]).successValue == .text)
    }

    // MARK: - TA2: refusals and mixing (mandatory)

    /// **TA2, mandatory / SP-3, SP-4.** Empty and unsupported-content
    /// refusals precede the mixed-content check, an item lacking the
    /// drag's own kind refuses the whole drop (never silently degrades to
    /// a lesser kind), and the state gate precedes content evaluation even
    /// through `decide`.
    ///
    /// Production edit that makes this fail: fall back to a lesser kind
    /// per item instead of refusing (the file-plus-link row would then
    /// deliver the file alone); check mixing before the unsupported-item
    /// check.
    @Test func refusalsAndMixingPrecedeContent() {
        let fileURL = URL(fileURLWithPath: "/tmp/a.png").absoluteString

        #expect(PaneDropFormatter.kind(of: []).failureValue == .noUsableContent)
        #expect(PaneDropFormatter.kind(of: [PaneDropItem()]).failureValue == .unsupportedContent)
        #expect(
            PaneDropFormatter.kind(of: [PaneDropItem(fileURLString: fileURL), PaneDropItem()]).failureValue == .unsupportedContent,
            "an item with none of the three representations refuses before mixing is even considered"
        )
        #expect(PaneDropFormatter.kind(of: [PaneDropItem(fileURLString: fileURL), PaneDropItem(urlString: "https://example.com/")]).failureValue == .mixedContent)
        #expect(PaneDropFormatter.kind(of: [PaneDropItem(urlString: "https://example.com/"), PaneDropItem(text: "t")]).failureValue == .mixedContent)

        #expect(PaneDropPlanner.decide(items: [PaneDropItem(text: "t")], state: .exited(rawWaitStatus: 0), bracketedPasteMode: true) == .refuse(.paneNotRunning))

        let tooMany = Array(repeating: PaneDropItem(text: "a"), count: 1001)
        #expect(PaneDropFormatter.kind(of: tooMany).failureValue == .tooManyItems(count: 1001))
    }

    // MARK: - TA3: multiple text items

    /// **TA3.** Several text-only items are not "mixed" - they join with a
    /// newline and then follow the ordinary text rules (so joining moves a
    /// single-line drag into the multi-line, bracketed-only case).
    ///
    /// Production edit that makes this fail: refuse multiple text items as
    /// `.mixedContent`, or join them with a space instead of `\n`.
    @Test func multipleTextItemsJoinWithNewlineThenFollowTextRules() {
        let items = [PaneDropItem(text: "a"), PaneDropItem(text: "b")]
        #expect(PaneDropFormatter.content(for: items, bracketedPaste: true).successValue == "a\nb")
        #expect(PaneDropFormatter.content(for: items, bracketedPaste: false).failureValue == .needsBracketedPaste)
    }

    /// **AR30.** The item cap applies to a text-kind drag too, not only to
    /// files.
    ///
    /// Production edit that makes this fail: apply `maxItemCount` only when
    /// the resolved kind is `.files`.
    @Test func textItemCapAppliesToTextDragsToo() {
        let items = Array(repeating: PaneDropItem(text: "a"), count: 1001)
        #expect(PaneDropFormatter.content(for: items, bracketedPaste: true).failureValue == .tooManyItems(count: 1001))
    }

    // MARK: - TL1: links accepted (mandatory)

    /// **TL1, mandatory.** `URL(string:)`'s own percent-encoding is the
    /// primary guard (Amendment 1 section 2's measured facts): spaces,
    /// control characters, and non-ASCII in a link all come back
    /// percent-encoded and therefore free of anything forbidden.
    ///
    /// Production edit that makes this fail: insert the raw (untrimmed,
    /// un-percent-encoded) string instead of `absoluteString`; drop the
    /// trim before parsing (the leading/trailing-whitespace row fails to
    /// parse and refuses instead of succeeding); run the join through
    /// `escape(_:)` (the file escaper) before joining links (the two-link
    /// row's `?`/`&`/`'`/`;` characters come back backslash-escaped).
    @Test func linksAcceptedAndFormattedAsAbsoluteString() throws {
        #expect(PaneDropFormatter.link(fromURLString: "https://example.com/a b").successValue == "https://example.com/a%20b")
        #expect(PaneDropFormatter.link(fromURLString: "https://example.com/a%20b?q=1&r=2#f").successValue == "https://example.com/a%20b?q=1&r=2#f")
        #expect(PaneDropFormatter.link(fromURLString: "HTTP://EXAMPLE.COM/x").successValue == "HTTP://EXAMPLE.COM/x")
        #expect(PaneDropFormatter.link(fromURLString: "  https://example.com/x\n").successValue == "https://example.com/x")
        #expect(PaneDropFormatter.link(fromURLString: "https://ex.com/\u{1b}[201~").successValue == "https://ex.com/%1B%5B201~")
        #expect(PaneDropFormatter.link(fromURLString: "https://ex.com/a\nb").successValue == "https://ex.com/a%0Ab")
        #expect(PaneDropFormatter.link(fromURLString: "https://例え.jp/パス").successValue == "https://xn--r8jz45g.jp/%E3%83%91%E3%82%B9")

        // The join row deliberately uses `?`, `&`, `=`, `'`, and `;` -
        // characters `escape(_:)` (the FILE escaper) backslash-escapes.
        // `URL(string:)` leaves both strings byte-identical (verified with
        // a scratch probe: neither needs percent-encoding at these
        // positions), so a mutation that ran `content(for:)`'s links branch
        // through `escape(_:)` before joining - fixtures using only
        // `:/.`+alnum can never see - reds here: the join would then read
        // `"https://example.com/a\\?q\\=1\\&r\\=2 https://example.com/o\\'brien\\;x\\=1 "`.
        let twoLinks = try #require(
            PaneDropFormatter.content(
                for: [PaneDropItem(urlString: "https://example.com/a?q=1&r=2"), PaneDropItem(urlString: "https://example.com/o'brien;x=1")],
                bracketedPaste: false
            ).successValue
        )
        #expect(twoLinks == "https://example.com/a?q=1&r=2 https://example.com/o'brien;x=1 ")

        // Payload check: the only two 0x1B bytes in the bracketed payload
        // for the ESC row are the markers themselves - the link's own ESC
        // must already be percent-encoded away by `link(fromURLString:)`.
        let escRow = try #require(PaneDropFormatter.link(fromURLString: "https://ex.com/\u{1b}[201~").successValue)
        let payload = PaneDropFormatter.payload(text: escRow, bracketedPaste: true)
        #expect(payload.filter { $0 == 0x1B }.count == 2)
    }

    // MARK: - TL2: links refused (mandatory)

    /// **TL2, mandatory / SP-3.** Only `http`/`https` with a non-empty host
    /// is accepted; every other scheme and every malformed string refuses.
    ///
    /// Production edit that makes this fail: drop or widen the scheme
    /// allowlist (the `javascript:`/`file:` rows would then deliver).
    @Test func linksRefusedForDisallowedSchemesAndMalformedStrings() {
        let disallowedSchemes = [
            "javascript:alert(1)", "mailto:a@b.c", "data:text/plain,hi",
            "file:///tmp/a.png", "ftp://example.com/x", "ssh://host", "x-custom://thing"
        ]
        for s in disallowedSchemes {
            #expect(PaneDropFormatter.link(fromURLString: s).failureValue == .unsupportedLinkScheme, "expected .unsupportedLinkScheme for \(s)")
        }

        #expect(PaneDropFormatter.link(fromURLString: "https://").failureValue == .malformedLink)
        #expect(PaneDropFormatter.link(fromURLString: "https:///nohost").failureValue == .malformedLink)

        // The implementer's own measured unparseable fixture (stage brief):
        // premise-checked here rather than assumed, since a toolchain
        // change could make it parse.
        let unparseable = "http://[::1"
        #expect(URL(string: unparseable) == nil, "premise: this fixture must still fail URL(string:) parsing on this toolchain")
        #expect(PaneDropFormatter.link(fromURLString: unparseable).failureValue == .malformedLink)
    }

    // MARK: - Link byte cap (SP-5, the `.links` branch of `content(for:)`)

    /// **The `.links` branch's own byte cap, previously unexercised.**
    /// Every other cap test in this file (T6) drives `content(for:)`'s
    /// `.files` branch; nothing drove the byte-count check inside the
    /// `.links` branch itself. Arithmetic (verified with a scratch
    /// reimplementation of `content(for:)`'s links branch): the OVER case
    /// is 1000 links of `"https://example.com/" + 243 x "a"` (263 bytes
    /// each, unescaped - `URL(string:)` needs no percent-encoding for plain
    /// letters) -> `1000*263 + 999 separators + 1 trailing space =
    /// 264,000` bytes, over the 262,144 cap. The permit is the same shape
    /// at 261 bytes each (`"https://example.com/" + 241 x "a"`) ->
    /// `1000*261 + 1000 = 262,000` bytes, under the cap.
    ///
    /// Production edit that makes this fail: delete or widen the byte-cap
    /// check inside `content(for:)`'s `.links` case (the permit already
    /// passes either way; only the refusal row distinguishes a missing
    /// check).
    @Test func linkByteCapAppliesJustAsTheFileByteCapDoes() throws {
        let overLink = "https://example.com/" + String(repeating: "a", count: 243) // 20 + 243 = 263 bytes
        let overLinks = Array(repeating: PaneDropItem(urlString: overLink), count: 1000)
        #expect(PaneDropFormatter.content(for: overLinks, bracketedPaste: false).failureValue == .tooLarge(byteCount: 264_000))

        let underLink = "https://example.com/" + String(repeating: "a", count: 241) // 20 + 241 = 261 bytes
        let underLinks = Array(repeating: PaneDropItem(urlString: underLink), count: 1000)
        let underText = try #require(PaneDropFormatter.content(for: underLinks, bracketedPaste: false).successValue)
        #expect(underText.utf8.count == 262_000) // 1000*261 + 999 separators + 1 trailing space
    }

    // MARK: - TX1: text normalisation (mandatory)

    /// **TX1, mandatory / SP-4.** Line-ending normalisation runs before
    /// anything else; a trailing run of `LF` is trimmed; text empty after
    /// trimming refuses (never an empty paste); spaces-only text is kept
    /// (it is content, not whitespace to discard).
    ///
    /// Production edit that makes this fail: normalise CR but not lone CR
    /// after CRLF removal; trim leading (not just trailing) newlines; treat
    /// whitespace-only text as empty.
    @Test func textNormalisationHandlesLineEndingsAndTrimsTrailingNewlines() {
        #expect(PaneDropFormatter.normalizedText("a\r\nb\rc", bracketedPaste: true).successValue == "a\nb\nc")
        #expect(PaneDropFormatter.normalizedText("line\n\n", bracketedPaste: false).successValue == "line")
        #expect(PaneDropFormatter.normalizedText("\n\n", bracketedPaste: true).failureValue == .noUsableContent)
        #expect(PaneDropFormatter.normalizedText("   ", bracketedPaste: false).successValue == "   ")
        #expect(PaneDropFormatter.normalizedText("hi", bracketedPaste: false).successValue == "hi")
    }

    // MARK: - TX2: text control characters (mandatory)

    /// **TX2, mandatory / SP-2.** Every named control scalar refuses, with
    /// no stripped variant ever succeeding - including the exact
    /// bracketed-paste-end break-out (`ESC[201~`) and a bare ANSI escape.
    /// Bidi, ZWJ, and the Unicode line separator pass unchanged.
    ///
    /// Production edit that makes this fail: strip the forbidden scalar
    /// instead of refusing (the `ESC[201~` row would then deliver a payload
    /// containing the break-out sequence, mid-paste).
    @Test func controlCharactersAreRefusedNeverStripped() {
        let refused = [
            "a\u{1b}[201~b", "a\u{1b}[31mred",
            "a\u{0}b", "a\u{7}b", "a\u{8}b", "a\u{b}b", "a\u{c}b",
            "a\u{7f}b", "a\u{85}b", "a\u{9b}b"
        ]
        for s in refused {
            #expect(PaneDropFormatter.normalizedText(s, bracketedPaste: true).failureValue == .controlCharacter, "expected .controlCharacter (bracketed) for \(s.debugDescription)")
            #expect(PaneDropFormatter.normalizedText(s, bracketedPaste: false).failureValue == .controlCharacter, "expected .controlCharacter (unbracketed) for \(s.debugDescription)")
        }

        #expect(PaneDropFormatter.normalizedText("a\u{200D}b", bracketedPaste: true).successValue == "a\u{200D}b")
        #expect(PaneDropFormatter.normalizedText("a\u{202E}b", bracketedPaste: true).successValue == "a\u{202E}b")
        #expect(PaneDropFormatter.normalizedText("a\u{2028}b", bracketedPaste: true).successValue == "a\u{2028}b")
    }

    // MARK: - TX3: bracketed-mode gate (mandatory)

    /// **TX3, mandatory / SP-2.** Off the bracket, a line feed or tab in
    /// text refuses rather than being typed as a literal keystroke; single-
    /// line, tab-free text is unaffected. On the bracket, both pass through
    /// intact and land inside the markers.
    ///
    /// Production edit that makes this fail: allow LF/TAB through
    /// regardless of `bracketedPaste` (a multi-line drop onto bash 3.2
    /// would then submit every line as it types).
    @Test func bracketedModeGatesLineFeedsAndTabsInText() {
        #expect(PaneDropFormatter.normalizedText("a\nb", bracketedPaste: false).failureValue == .needsBracketedPaste)
        #expect(PaneDropFormatter.normalizedText("a\tb", bracketedPaste: false).failureValue == .needsBracketedPaste)
        #expect(PaneDropFormatter.normalizedText("a b", bracketedPaste: false).successValue == "a b")

        #expect(PaneDropFormatter.normalizedText("a\nb", bracketedPaste: true).successValue == "a\nb")
        #expect(PaneDropFormatter.normalizedText("a\tb", bracketedPaste: true).successValue == "a\tb")

        let payload = PaneDropFormatter.payload(text: "a\nb", bracketedPaste: true)
        let expected = PaneDropFormatter.bracketedPasteStart + [0x61, 0x0A, 0x62] + PaneDropFormatter.bracketedPasteEnd
        #expect(payload == expected)
    }

    // MARK: - TX4: text caps

    /// **TX4, byte boundary.** 262,144 UTF-8 bytes of text succeed; one
    /// more refuses with the correct byte count.
    ///
    /// Production edit that makes this fail: change `maxByteCount`, or use
    /// `>=` instead of `>`.
    @Test func textByteCapBoundaryIsExactlyAtTheLimit() {
        let atCap = String(repeating: "x", count: 262_144)
        #expect(PaneDropFormatter.normalizedText(atCap, bracketedPaste: true).successValue?.utf8.count == 262_144)

        let overCap = String(repeating: "x", count: 262_145)
        #expect(PaneDropFormatter.normalizedText(overCap, bracketedPaste: true).failureValue == .tooLarge(byteCount: 262_145))
    }

    /// **TX4.** The cap is measured AFTER normalising: raw text with a
    /// trailing CRLF that trims away can still land exactly at the cap.
    ///
    /// Production edit that makes this fail: measure the raw byte count
    /// instead of the normalised one for the final cap check.
    @Test func textByteCapIsMeasuredAfterNormalising() {
        let raw = String(repeating: "x", count: 262_144) + "\r\n" // 262,146 raw bytes
        let result = PaneDropFormatter.normalizedText(raw, bracketedPaste: true)
        #expect(result.successValue?.utf8.count == 262_144)
    }

    /// **TX4.** A raw text far larger than the final cap refuses BEFORE
    /// normalising is even attempted, bounding the cost of a pathological
    /// drag.
    ///
    /// **The fixture must not be pure "x": a run of un-normalised text that
    /// stays the same size after normalising cannot distinguish "the
    /// pre-check fired" from "the FINAL byte-cap check fired instead"** -
    /// verified with a scratch reimplementation of `normalizedText`:
    /// 524,289 x "x" produces `.tooLarge(byteCount: 524289)` identically
    /// whether the pre-check runs or not, since nothing shrinks during
    /// normalising. `"x" + 262,144 x "\r\n"` is 1 + 2*262,144 = 524,289 raw
    /// bytes (same total, so it still exercises the pre-check's own
    /// boundary), but normalising collapses every `\r\n` to `\n` and then
    /// trims the resulting all-trailing run of `\n` down to nothing,
    /// leaving just `"x"` - so deleting the pre-check changes the OUTCOME,
    /// not just which branch produces the same number.
    ///
    /// **Corrected: "lower `maxRawTextByteCount`" does not, by itself, red
    /// the refusal row above** - the 524,289-byte fixture is already over
    /// any smaller threshold too, so it refuses with the same
    /// `tooLarge(byteCount: 524289)` either way. Only RAISING (or dropping)
    /// the pre-check changes that row's outcome. The permit row below is
    /// what a LOWERED cap actually falsifies: verified with a scratch
    /// reimplementation, `"xx" + 262,143 x "\r\n"` is exactly 2 +
    /// 2*262,143 = 524,288 raw bytes - AT the real cap's boundary, not over
    /// it - so it passes the pre-check, normalises (every `\r\n` becomes
    /// `\n`, then the resulting all-trailing run of `\n` is trimmed away
    /// entirely) down to `"xx"`, and succeeds; lowering
    /// `maxRawTextByteCount` by even one byte turns this exact fixture into
    /// a refusal instead.
    ///
    /// Production edit that makes this fail: drop the raw pre-check (the
    /// refusal row then normalises to `.success("x")` instead of
    /// refusing), or raise `maxRawTextByteCount` (same effect at a higher
    /// threshold), or lower it (the permit row below then refuses).
    @Test func textRawPreCheckRefusesBeforeNormalising() {
        let raw = "x" + String(repeating: "\r\n", count: 262_144) // 1 + 2*262,144 = 524,289 raw bytes
        #expect(raw.utf8.count == 524_289) // premise: the fixture is exactly one byte over the pre-check's own boundary
        #expect(PaneDropFormatter.normalizedText(raw, bracketedPaste: true).failureValue == .tooLarge(byteCount: 524_289))

        let permitRaw = "xx" + String(repeating: "\r\n", count: 262_143) // 2 + 2*262,143 = 524,288 raw bytes, exactly at the boundary
        #expect(permitRaw.utf8.count == 524_288) // premise: exactly at maxRawTextByteCount, not over it
        #expect(PaneDropFormatter.normalizedText(permitRaw, bracketedPaste: true).successValue == "xx")
    }

    /// **TX4, UTF-8 bytes not Characters.** 131,072 two-byte scalars land
    /// exactly at the byte cap although their `Character` count is half
    /// that.
    ///
    /// Production edit that makes this fail: count `Character`s instead of
    /// `utf8` for the final byte cap.
    @Test func textByteCapCountsUTF8BytesNotCharacters() {
        let underCap = String(repeating: "é", count: 131_072) // 262,144 UTF-8 bytes
        #expect(PaneDropFormatter.normalizedText(underCap, bracketedPaste: true).successValue?.utf8.count == 262_144)

        let overCap = String(repeating: "é", count: 131_073) // 262,146 UTF-8 bytes
        #expect(PaneDropFormatter.normalizedText(overCap, bracketedPaste: true).failureValue == .tooLarge(byteCount: 262_146))
    }
}

// MARK: - Result introspection

/// Same shape as `APIChatLimitsTests`'s private `Result` extension - `Result`
/// is not `Equatable` in the standard library, so a test extracts each case's
/// payload to compare directly. `private` at file scope is restricted to
/// this file, so it does not collide with the same-named extension in
/// `APIChatLimitsTests.swift` or elsewhere.
private extension Result {
    var successValue: Success? {
        guard case .success(let value) = self else { return nil }
        return value
    }

    var failureValue: Failure? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}
