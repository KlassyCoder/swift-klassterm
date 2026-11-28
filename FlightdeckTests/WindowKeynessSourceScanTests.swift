import Foundation
import Testing
@testable import Flightdeck

/// P5.3 property S3.4 (plan correction 2.7): there is exactly ONE
/// key-window fact in this app, `WindowRegistry.keyWindowID`, and no rule
/// anywhere reads AppKit's. A scan over comment-stripped `Flightdeck/`
/// forbids `NSApp.keyWindow`, `NSApplication.shared.keyWindow`, and the
/// `.isKeyWindow` PROPERTY read (`window.isKeyWindow`) in every file but
/// `Workspace/WindowRegistry.swift`. The registry's own `isKeyWindow(_:)`
/// METHOD is a different token - the matcher requires the byte after
/// `.isKeyWindow` to be neither an identifier byte nor `(`, so
/// `windows.isKeyWindow(a)` never matches while `window.isKeyWindow` does.
///
/// **Why the anti-vacuity guard is a matcher self-test rather than a
/// required match in the tree.** The property is an ABSENCE: after
/// implementation the matched set is legitimately empty (even the
/// registry has no reason to read AppKit's flag), and an empty set
/// asserted equal to an empty allowlist is the vacuous shape this
/// project's scan precedents exist to avoid. So the guard runs the matcher
/// over literal text containing every token shape it must and must not
/// catch, and separately requires the walk to have found a non-empty file
/// list, `Workspace/WindowRegistry.swift`, and `keyWindowID` in that
/// file's CODE (so the walk read the file the property is about). The
/// matched set is then asserted to be a SUBSET of the one-entry allowlist,
/// not equal to it.
///
/// Comment stripping reuses `LaunchWiringSourceScanTests.strippingComments`;
/// the registry's own doc comment names `NSApp.keyWindow` in prose, and a
/// raw scan would misfire on exactly that (the premise below requires that
/// prose to still be there). Same whole-tree-walk technique as
/// `DeleteCallSiteScanTests`, duplicated per this suite's precedent.
@Suite("Window keyness source scan (S3.4)")
struct WindowKeynessSourceScanTests {
    /// The one file allowed to contain any of the tokens.
    static let allowlist: Set<String> = [
        "Workspace/WindowRegistry.swift",
    ]

    private static let appKeyWindowTokens = ["NSApp.keyWindow", "NSApplication.shared.keyWindow"]
    private static let isKeyWindowToken = ".isKeyWindow"

    private struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/WindowKeynessSourceScanTests.swift
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let flightdeckDir = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: flightdeckDir.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(flightdeckDir.path) - #filePath layout assumption is stale")

        let enumerator = try #require(
            FileManager.default.enumerator(at: flightdeckDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(flightdeckDir.path)"
        )

        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(flightdeckDir.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, raw: raw, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results
    }

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
            || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
            || b == UInt8(ascii: "_")
    }

    /// 1-based line numbers of every occurrence of `token` in `text` whose
    /// following byte is not an identifier byte and not `(` - so
    /// `.isKeyWindow` matches the property read `w.isKeyWindow` and never
    /// the method call `windows.isKeyWindow(a)`, and `NSApp.keyWindow`
    /// never matches `NSApp.keyWindowID` (a hypothetical).
    static func lines(of token: String, in text: String) -> [Int] {
        let hay = Array(text.utf8)
        let needle = Array(token.utf8)
        guard !needle.isEmpty, hay.count >= needle.count else { return [] }
        var found: [Int] = []
        var line = 1
        var i = 0
        let last = hay.count - needle.count
        let paren = UInt8(ascii: "(")
        while i < hay.count {
            if hay[i] == UInt8(ascii: "\n") { line += 1 }
            if i <= last, hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let afterIndex = i + needle.count
                let afterOK = afterIndex >= hay.count || (!isIdentifierByte(hay[afterIndex]) && hay[afterIndex] != paren)
                if afterOK { found.append(line) }
            }
            i += 1
        }
        return found
    }

    private func offenders(in files: [ScannedFile]) -> [String] {
        var result: [String] = []
        for f in files {
            for token in Self.appKeyWindowTokens + [Self.isKeyWindowToken] {
                for line in Self.lines(of: token, in: f.stripped) {
                    result.append("\(f.relativePath):\(line): \(token)")
                }
            }
        }
        return result
    }

    // MARK: - Anti-vacuity

    /// The walk found files, descended into `Workspace/`, found the
    /// registry, and read `keyWindowID` in its CODE (not only in prose).
    /// And the stripper has prose to ignore: the registry's doc comment
    /// still names `NSApp.keyWindow`, which a raw scan would misfire on.
    @Test func theScanFindsTheRegistryAndTheOneKeyWindowFactInCode() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        #expect(files.contains(where: { $0.relativePath.hasPrefix("Workspace/") }), "scanned zero Workspace/ files")
        #expect(files.contains(where: { $0.relativePath.hasPrefix("App/") }), "scanned zero App/ files - the walk is not recursive")

        let registry = try #require(files.first(where: { $0.relativePath == "Workspace/WindowRegistry.swift" }), "Workspace/WindowRegistry.swift not found by the scan")
        #expect(registry.stripped.contains("keyWindowID"), "the registry's CODE no longer names keyWindowID - the one key-window fact has moved or been renamed")
        #expect(registry.raw.contains("NSApp.keyWindow"), "WindowRegistry.swift no longer names NSApp.keyWindow in prose - the comment-insensitivity premise has nothing to check")
    }

    /// The matcher itself, over literal text: catches the property read and
    /// both `NSApp` spellings, and does NOT catch the registry's method
    /// call, an identifier that merely starts with the token, or a comment.
    /// This is the guard that keeps an empty matched set from being
    /// vacuous: a matcher that matched nothing would fail here first.
    @Test func theMatcherCatchesThePropertyReadAndNotTheRegistrysMethodCall() {
        let sample = LaunchWiringSourceScanTests.strippingComments("""
            let a = NSApp.keyWindow
            let b = NSApplication.shared.keyWindow
            if window.isKeyWindow { }
            if windows.isKeyWindow(id) { }
            let c = registry.isKeyWindowFact
            // NSApp.keyWindow in a comment
            let d = NSApp.keyWindowID
            """)
        #expect(Self.lines(of: "NSApp.keyWindow", in: sample) == [1], "NSApp.keyWindow matched the wrong lines")
        #expect(Self.lines(of: "NSApplication.shared.keyWindow", in: sample) == [2])
        #expect(Self.lines(of: ".isKeyWindow", in: sample) == [3], ".isKeyWindow matched the method call or the prefixed identifier")
    }

    // MARK: - The property

    /// **T-S3.4.** No file under `Flightdeck/` outside the allowlist reads
    /// AppKit's key-window state in CODE. Falsifying edit: add `if let key
    /// = NSApp.keyWindow { ... }` or `window.isKeyWindow` to
    /// `Workspace/PaneWorkspace.swift` (or any other file) - `offenders`
    /// gains that `file:line`. Expected green before implementation: this
    /// pins an absence, and the stub adds no such read.
    @Test func noRuleOutsideTheRegistryReadsAppKitsKeyWindowState() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this guard would pass vacuously")
        let found = offenders(in: files)
        let outside = found.filter { offender in
            !Self.allowlist.contains(where: { offender.hasPrefix($0 + ":") })
        }
        #expect(outside.isEmpty, "a rule outside WindowRegistry reads AppKit's key-window state, a second key-window fact that can disagree with keyWindowID: \(outside)")
    }

    /// **S3.4 amended at P5.3 Amendment 1 (AM-2): subset becomes EQUALITY.**
    /// The subset form above was the correct call while the matched set was
    /// legitimately empty. AM-2 introduces exactly one legitimate reader:
    /// `WindowRegistry.swift` itself reads `window.isKeyWindow` to seed
    /// keyness at adoption (`adopt(_:as:)` -> `seedKeyness(id:isKeyNow:)`),
    /// after a raise (`raiseWindow(_:)`), and in `startObservingWindows()`'s
    /// one-shot sweep. So the set of FILES with any match must now equal
    /// the allowlist in both directions: the test above keeps `unexpected`
    /// empty; this one keeps `stale` empty. Red at `7420ada` by design (the
    /// registry seeds nothing and reads no `isKeyWindow`). Production edit
    /// that makes it fail after the fix: seed keyness from something other
    /// than the window's own `isKeyWindow` (a `keyWindowID == nil`
    /// presumption alone, with no OS read) - the registry drops out of the
    /// matched set.
    @Test func theRegistryItselfReadsTheWindowsOwnIsKeyWindowToSeedKeyness() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - this guard would pass vacuously")
        let found = offenders(in: files)
        let matchedFiles = Set(found.map { offender in
            String(offender[..<(offender.firstIndex(of: ":") ?? offender.endIndex)])
        })
        let stale = Self.allowlist.subtracting(matchedFiles)
        #expect(stale.isEmpty, "the one file allowed to read AppKit's key-window state no longer does - keyness is seeded from nothing the OS said: \(stale)")
        #expect(found.contains(where: { $0.hasPrefix("Workspace/WindowRegistry.swift:") && $0.hasSuffix(".isKeyWindow") }), "WindowRegistry.swift reads no `.isKeyWindow` property in code: \(found)")
    }
}
