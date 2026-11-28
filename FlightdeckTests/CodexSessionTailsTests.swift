import Foundation
import Testing
@testable import Flightdeck

/// Amendment 6 item 5, revised by Amendment 7 findings 1, 2 and 8:
/// `CodexSessionTails`, the production walk over Codex's session files.
/// Rows T5-T13 (T1-T4, the day-directory rows, are DELETED with
/// `dayDirectories`: Amendment 7 finding 2 bounds the walk by modification
/// time and an entry count instead of by folder date), R7-1e and R7-2a-c.
///
/// T9 and T11 are rewritten against `resultForPoll`, which parses once per
/// read (finding 8 removes `hasRecord`); the widening rules they pin are
/// unchanged.
///
/// Every fixture is a synthetic file in a fresh temporary root (never the
/// real `~/.codex`). Modification dates are set with
/// `FileManager.setAttributes` and read back as a premise, because an mtime
/// that did not stick would make every ordering assertion meaningless.
@Suite("Codex session tails (Amendment 6 item 5)")
struct CodexSessionTailsTests {

    // MARK: - Fixtures

    /// 2026-03-02T12:00:00Z, the `now` every walk uses.
    static let march2 = Date(timeIntervalSince1970: 1_772_452_800)

    final class Root {
        let url: URL
        init() throws {
            url = TestScratch.root.appendingPathComponent("fd-codex-tails-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: url) }

        func dir(_ relative: String) -> URL {
            url.appendingPathComponent(relative, isDirectory: true)
        }

        /// Writes `data` at `relative` and sets its mtime; returns the URL.
        @discardableResult
        func file(_ relative: String, _ data: Data = Data("{}\n".utf8), mtime: Date) throws -> URL {
            let fileURL = url.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: fileURL.path)
            let readBack = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date
            let drift = abs((readBack ?? .distantPast).timeIntervalSince(mtime))
            try #require(drift < 1, "premise: the mtime of \(relative) stuck")
            return fileURL
        }
    }

    static func paths(_ urls: [URL]) -> [String] {
        urls.map { $0.standardizedFileURL.path }
    }

    static func expected(_ root: Root, _ relatives: [String]) -> [String] {
        paths(relatives.map { root.url.appendingPathComponent($0) })
    }

    static func windowFiles(_ root: Root, now: Date = march2) -> [URL] {
        CodexSessionTails.newestFiles(sessionsRoot: root.url, now: now, fileManager: .default, limit: CodexSessionTails.fileLimit, entryLimit: CodexSessionTails.entryLimit).files
    }

    // MARK: - T5-T7: newestFiles

    /// T5: newest by mtime across directories, at most three. The newest
    /// file (t4) sits in the OLDER directory: a long session keeps writing
    /// into its start-date folder.
    ///
    /// Names are chosen so neither name order matches mtime order (ascending
    /// name gives a-t4, b-t2, c-t3; descending gives d-t1, c-t3, b-t2).
    ///
    /// Production edit that makes this fail (M-R6-5b): sort by name or by
    /// directory date; return all four.
    @Test func t5NewestByModificationDateAcrossDirectories() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let base = Self.march2.addingTimeInterval(-10_000)
        try root.file("2026/02/25/d-t1.jsonl", mtime: base)
        let t2 = try root.file("2026/03/02/b-t2.jsonl", mtime: base.addingTimeInterval(100))
        let t3 = try root.file("2026/03/02/c-t3.jsonl", mtime: base.addingTimeInterval(200))
        let t4 = try root.file("2026/02/25/a-t4.jsonl", mtime: base.addingTimeInterval(300))
        #expect(Self.paths(Self.windowFiles(root)) == Self.paths([t4, t3, t2]))
    }

    /// T6: equal mtimes are ordered by path, ascending.
    ///
    /// Production edit that makes this fail: descending path on ties; an
    /// unstable sort that follows directory listing order.
    @Test func t6TiesAreOrderedByPath() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let same = Self.march2.addingTimeInterval(-500)
        let newest = try root.file("2026/03/02/z.jsonl", mtime: Self.march2.addingTimeInterval(-10))
        let b = try root.file("2026/03/02/b.jsonl", mtime: same)
        let a = try root.file("2026/03/02/a.jsonl", mtime: same)
        #expect(Self.paths(Self.windowFiles(root)) == Self.paths([newest, a, b]))
    }

    /// T7: a `.jsonl` symlink, a directory named `x.jsonl`, and `x.json` are
    /// not session files. Paired positive: the one regular `.jsonl` file is.
    ///
    /// Production edit that makes this fail: filter on the extension alone;
    /// follow symlinks.
    @Test func t7OnlyRegularJSONLFilesCount() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let real = try root.file("2026/03/02/real.jsonl", mtime: Self.march2.addingTimeInterval(-900))
        let target = try root.file("elsewhere/target.jsonl", mtime: Self.march2.addingTimeInterval(-10))
        try FileManager.default.createSymbolicLink(at: root.url.appendingPathComponent("2026/03/02/link.jsonl"), withDestinationURL: target)
        try FileManager.default.createDirectory(at: root.dir("2026/03/02/x.jsonl"), withIntermediateDirectories: true)
        try root.file("2026/03/02/x.json", mtime: Self.march2.addingTimeInterval(-20))
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.dir("2026/03/02").path)
        #expect(Set(entries) == ["real.jsonl", "link.jsonl", "x.jsonl", "x.json"], "premise: all four entries exist")
        #expect(Self.paths(Self.windowFiles(root)) == Self.paths([real]))
    }

    // MARK: - T8, T10: tail's range guards

    static func bytes(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 % 251) })
    }

    /// T8: exactly 262 144 bytes is read whole with `dropFirstLine: false`;
    /// 262 145 bytes is read from offset 1 with `dropFirstLine: true`.
    ///
    /// Production edit that makes this fail (M-R6-5c): `<` instead of `<=`
    /// for the whole-file read; read the head instead of the tail.
    @Test func t8TheTailBoundary() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let exactData = Self.bytes(262_144)
        let exact = try root.file("exact.jsonl", exactData, mtime: Self.march2)
        let overData = Self.bytes(262_145)
        let over = try root.file("over.jsonl", overData, mtime: Self.march2)

        let exactTail = try #require(CodexSessionTails.tail(of: exact, maxBytes: CodexSessionTails.tailBytes, fileManager: .default), "a readable file has a tail")
        #expect(exactTail.data == exactData)
        #expect(exactTail.dropFirstLine == false)

        let overTail = try #require(CodexSessionTails.tail(of: over, maxBytes: CodexSessionTails.tailBytes, fileManager: .default), "a readable file has a tail")
        #expect(overTail.data == overData.subdata(in: 1..<262_145))
        #expect(overTail.dropFirstLine == true)
    }

    /// T10: the widened read's boundary, 2 097 152 bytes whole and
    /// 2 097 153 from offset 1.
    ///
    /// Production edit that makes this fail (M-R6-5c): `<` instead of `<=`.
    @Test func t10TheWidenedTailBoundary() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let exactData = Self.bytes(2_097_152)
        let exact = try root.file("exact.jsonl", exactData, mtime: Self.march2)
        let overData = Self.bytes(2_097_153)
        let over = try root.file("over.jsonl", overData, mtime: Self.march2)

        let exactTail = try #require(CodexSessionTails.tail(of: exact, maxBytes: CodexSessionTails.widenedTailBytes, fileManager: .default), "a readable file has a tail")
        #expect(exactTail.data.count == 2_097_152)
        #expect(exactTail.data == exactData)
        #expect(exactTail.dropFirstLine == false)

        let overTail = try #require(CodexSessionTails.tail(of: over, maxBytes: CodexSessionTails.widenedTailBytes, fileManager: .default), "a readable file has a tail")
        #expect(overTail.data.count == 2_097_152)
        #expect(overTail.data == overData.subdata(in: 1..<2_097_153))
        #expect(overTail.dropFirstLine == true)
    }

    // MARK: - T9, T11: widening (rewritten against resultForPoll)

    /// Wraps the real parser, counting calls and keeping every tail list it
    /// saw. From the third call on it answers `.unrecognised`, so a
    /// widen-until-found mutation stops rather than hanging the host.
    final class CountingParse {
        var calls = 0
        var seen: [[UsageMonitor.CodexTail]] = []
        let answer: (([UsageMonitor.CodexTail]) -> CodexUsageResult)?
        init(answer: (([UsageMonitor.CodexTail]) -> CodexUsageResult)? = nil) { self.answer = answer }
        func parse(_ tails: [UsageMonitor.CodexTail]) -> CodexUsageResult {
            calls += 1
            seen.append(tails)
            if calls > 2 { return .unrecognised }
            return answer?(tails) ?? UsageParsers.codexResult(fromTails: tails)
        }
    }

    static let recordLine = UsageParsersTests.pinnedCodexLine
    static let fillerLine = #"{"timestamp":"2026-03-02T11:00:00.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[]}}"#

    /// The record first, then filler, sized so the 256 KiB tail starts 10
    /// bytes before the record line's end: the record straddles the cut.
    static func straddlingFile() -> Data {
        var data = Data((recordLine + "\n").utf8)
        let recordEnd = data.count
        let filler = Data((fillerLine + "\n").utf8)
        let target = recordEnd - 10 + 262_144
        while data.count + filler.count <= target - 1 { data.append(filler) }
        data.append(Data(repeating: UInt8(ascii: " "), count: target - data.count - 1))
        data.append(UInt8(ascii: "\n"))
        return data
    }

    static func percents(_ result: CodexUsageResult) -> [Double]? {
        guard case .reading(let reading) = result else { return nil }
        return reading.windows.map { $0.usedPercent }
    }

    /// T9, the combine-past-range input: a record straddling the 256 KiB
    /// boundary is cut by the first tail, the first parse finds nothing, and
    /// the second parse is given the whole file (under 2 MiB) and reads the
    /// record. Paired positive: a record wholly inside the tail is found by
    /// the first parse, which is the only one.
    ///
    /// Production edit that makes this fail (M-R6-5d): never widen; widen
    /// without re-reading.
    @Test func t9AStraddlingRecordWidens() throws {
        let straddle = Self.straddlingFile()
        #expect(straddle.count == Self.recordLine.utf8.count + 1 - 10 + 262_144, "premise: the tail cut lands 10 bytes before the record's newline")
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        try root.file("2026/03/02/straddle.jsonl", straddle, mtime: Self.march2.addingTimeInterval(-60))
        let counting = CountingParse()
        let result = CodexSessionTails.resultForPoll(sessionsRoot: root.url, now: Self.march2, fileManager: .default, entryLimit: CodexSessionTails.entryLimit, parse: { counting.parse($0) })
        #expect(Self.percents(result) == [35.0])
        #expect(counting.calls == 2)
        let widened = try #require(counting.seen.last?.first, "the second parse saw a tail")
        #expect(widened.data == straddle, "the widened tail is the whole file")
        #expect(widened.dropFirstLine == false)

        // Paired positive: the record at the END is inside the first tail.
        let found = try Root()
        defer { withExtendedLifetime(found) {} }
        var tailRecord = Data(repeating: UInt8(ascii: " "), count: 300_000)
        tailRecord.append(UInt8(ascii: "\n"))
        tailRecord.append(Data((Self.recordLine + "\n").utf8))
        try found.file("2026/03/02/found.jsonl", tailRecord, mtime: Self.march2.addingTimeInterval(-60))
        let foundCounting = CountingParse()
        let foundResult = CodexSessionTails.resultForPoll(sessionsRoot: found.url, now: Self.march2, fileManager: .default, entryLimit: CodexSessionTails.entryLimit, parse: { foundCounting.parse($0) })
        #expect(Self.percents(foundResult) == [35.0])
        #expect(foundCounting.calls == 1, "found at 256 KiB, so no widening")
        let firstTail = try #require(foundCounting.seen.first?.first, "the parse saw a tail")
        #expect(firstTail.data.count == 262_144)
        #expect(firstTail.dropFirstLine == true)
    }

    /// T11: no record in 2 MiB either: the result is `.none`, the parse ran
    /// exactly twice (the second over the widened, whole file), and there is
    /// no third read.
    ///
    /// Production edit that makes this fail (M-R6-5e): widen until found
    /// (the counting parse answers `.unrecognised` on its third call, so
    /// this reds on the count and the result rather than hanging); never
    /// widen (count 1).
    @Test func t11NoRecordAnywhereReadsTwiceOnly() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let content = Data((Self.fillerLine + "\n").utf8)
        try root.file("2026/03/02/none.jsonl", content, mtime: Self.march2.addingTimeInterval(-60))
        let counting = CountingParse()
        let result = CodexSessionTails.resultForPoll(sessionsRoot: root.url, now: Self.march2, fileManager: .default, entryLimit: CodexSessionTails.entryLimit, parse: { counting.parse($0) })
        #expect(counting.calls == 2)
        #expect(result == .none)
        let widened = try #require(counting.seen.last?.first, "the second parse saw a tail")
        #expect(widened.data == content)
        #expect(widened.dropFirstLine == false)
    }

    // MARK: - T12, T13: vanished files and a missing root

    /// T12: a file listed and then deleted before it is read yields no tail;
    /// the other files still do.
    ///
    /// Production edit that makes this fail: return an empty tail for a
    /// missing file; let one failure abort the read.
    @Test func t12AVanishedFileIsSkipped() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        try root.file("2026/03/02/a.jsonl", Data("a\n".utf8), mtime: Self.march2.addingTimeInterval(-300))
        try root.file("2026/03/02/b.jsonl", Data("b\n".utf8), mtime: Self.march2.addingTimeInterval(-200))
        let doomed = try root.file("2026/03/02/c.jsonl", Data("c\n".utf8), mtime: Self.march2.addingTimeInterval(-100))
        let listed = Self.windowFiles(root)
        #expect(Self.paths(listed).count == 3, "premise: all three were listed")
        try FileManager.default.removeItem(at: doomed)

        let tails = listed.compactMap { CodexSessionTails.tail(of: $0, maxBytes: CodexSessionTails.tailBytes, fileManager: .default) }
        let contents = tails.map { String(decoding: $0.data, as: UTF8.self) }
        #expect(contents == ["b\n", "a\n"])
        #expect(CodexSessionTails.tail(of: doomed, maxBytes: CodexSessionTails.tailBytes, fileManager: .default) == nil)
    }

    /// T13: a missing `sessions` root finds no files and parses to `.none`
    /// (the parse, if called at all, is only ever given no tails).
    ///
    /// Production edit that makes this fail: fall back to another root;
    /// return a placeholder result.
    @Test func t13AMissingRootGivesNothing() {
        let missing = TestScratch.root.appendingPathComponent("fd-codex-missing-\(UUID().uuidString)", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: missing.path), "premise: the root does not exist")
        let walk = CodexSessionTails.newestFiles(sessionsRoot: missing, now: Self.march2, fileManager: .default, limit: CodexSessionTails.fileLimit, entryLimit: CodexSessionTails.entryLimit)
        #expect(walk.files.isEmpty)
        let counting = CountingParse()
        let result = CodexSessionTails.resultForPoll(sessionsRoot: missing, now: Self.march2, fileManager: .default, entryLimit: CodexSessionTails.entryLimit, parse: { counting.parse($0) })
        #expect(result == .none)
        let everyTailListEmpty = counting.seen.allSatisfy { $0.isEmpty }
        #expect(everyTailListEmpty)
    }

    // MARK: - Amendment 7 finding 2: the mtime-bounded walk (R7-2a-c)

    /// **R7-2a.** A file in an OLD date folder with the newest mtime (a
    /// resumed long-lived session) is found, and first. The day-window walk
    /// would never have enumerated `2026/08/01`.
    ///
    /// Production edit that makes this fail (M-R7-2a): restore the day
    /// window.
    @Test func anOldFolderWithANewFileIsFound() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let old = try root.file("2026/08/01/resumed.jsonl", mtime: Self.march2)
        let recent = try root.file("2026/09/24/recent.jsonl", mtime: Self.march2.addingTimeInterval(-3600))
        #expect(Self.paths(Self.windowFiles(root)) == Self.paths([old, recent]))
    }

    /// **R7-2b**, the range guard and its boundary: with 12 files and an
    /// entry limit of 10 the walk visits exactly 10 entries; with the limit
    /// equal to the entry count (12), all 12. Files sit directly in the
    /// root, so entries and files are the same 12.
    ///
    /// Production edit that makes this fail (M-R7-2b): drop the entry
    /// bound; stop one short (`<` for `<=`).
    @Test func theEntryBoundStopsTheWalk() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        for index in 0..<12 {
            try root.file(String(format: "f%02d.jsonl", index), mtime: Self.march2.addingTimeInterval(Double(-index)))
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.url.path)
        #expect(entries.count == 12, "premise: exactly 12 entries in the root")

        let bounded = CodexSessionTails.newestFiles(sessionsRoot: root.url, now: Self.march2, fileManager: .default, limit: CodexSessionTails.fileLimit, entryLimit: 10)
        #expect(bounded.visitedEntries == 10)
        #expect(bounded.files.count == 3)

        let exact = CodexSessionTails.newestFiles(sessionsRoot: root.url, now: Self.march2, fileManager: .default, limit: CodexSessionTails.fileLimit, entryLimit: 12)
        #expect(exact.visitedEntries == 12)
        let exactNames = exact.files.map { $0.lastPathComponent }
        #expect(exactNames == ["f00.jsonl", "f01.jsonl", "f02.jsonl"], "with every entry visited, the three newest win")
    }

    /// **R7-2c.** An mtime later than `now + 5 min` sorts as `now`: a file a
    /// day in the future does not outrank one at `now` (the tie then goes to
    /// the path, `a` before `b`). Paired positive: a file 4 minutes in the
    /// future is inside the tolerance and does outrank it.
    ///
    /// Production edit that makes this fail: sort by raw mtime; clamp at
    /// `now` rather than `now + 5 min`.
    @Test func aFutureMtimeSortsAsNow() throws {
        let root = try Root()
        defer { withExtendedLifetime(root) {} }
        let atNow = try root.file("a.jsonl", mtime: Self.march2)
        let dayAhead = try root.file("b.jsonl", mtime: Self.march2.addingTimeInterval(86_400))
        #expect(Self.paths(Self.windowFiles(root)) == Self.paths([atNow, dayAhead]))

        let slightlyAhead = try root.file("c.jsonl", mtime: Self.march2.addingTimeInterval(240))
        #expect(Self.paths(Self.windowFiles(root)) == Self.paths([slightlyAhead, atNow, dayAhead]))
    }

    // MARK: - Amendment 7 finding 1: roots follow CODEX_HOME (R7-1e)

    static func variable(_ name: String, _ value: String?, project: UUID?, secure: Bool = false) -> EnvironmentVariableRecord {
        EnvironmentVariableRecord(projectId: project, name: name, value: secure ? nil : value, isSecure: secure)
    }

    static func rootPaths(_ variables: [EnvironmentVariableRecord]) -> Set<String> {
        Set(CodexSessionTails.sessionsRoots(homeDirectory: "/h", variables: variables).map { $0.standardizedFileURL.path })
    }

    /// **R7-1e.** The poll's roots are `$CODEX_HOME/sessions` over the
    /// global scope and each project's effective, non-secure `CODEX_HOME`,
    /// plus `~/.codex/sessions` when any scope leaves it unset:
    /// - global unset, project P `/c`: the default and `/c/sessions`;
    /// - a SECURE `CODEX_HOME` adds no root (the Keychain is never read);
    /// - global `/g` and project P `/c`: every scope is set, so no default;
    /// - global `/g`, a project that sets nothing inherits `/g`.
    ///
    /// Production edit that makes this fail (M-R7-1c): only the default
    /// root; read a secure value; add the default unconditionally.
    @Test func rootsFollowCodexHome() {
        let projectP = UUID()
        let projectQ = UUID()
        #expect(Self.rootPaths([Self.variable("CODEX_HOME", "/c", project: projectP)]) == ["/h/.codex/sessions", "/c/sessions"])
        #expect(Self.rootPaths([Self.variable("CODEX_HOME", "/s", project: projectQ, secure: true)]) == ["/h/.codex/sessions"])
        #expect(Self.rootPaths([Self.variable("CODEX_HOME", "/g", project: nil), Self.variable("CODEX_HOME", "/c", project: projectP)]) == ["/g/sessions", "/c/sessions"])
        #expect(Self.rootPaths([Self.variable("CODEX_HOME", "/g", project: nil), Self.variable("OTHER", "x", project: projectQ)]) == ["/g/sessions"])
        #expect(Self.rootPaths([]) == ["/h/.codex/sessions"])
    }

    // MARK: - Usage MCP Tool and Reset Fix: one scope's own root (R-C1, R-C2)

    /// One scope's own root as a standardized path, or `nil`.
    static func ownRoot(_ project: UUID?, _ variables: [EnvironmentVariableRecord]) -> String? {
        CodexSessionTails.sessionsRoot(forProject: project, homeDirectory: "/h", variables: variables)?.standardizedFileURL.path
    }

    static let projectP = UUID(uuid: (0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01))
    static let projectQ = UUID(uuid: (0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02))

    /// R-C1's fixture sets, named for the failure text.
    static func ownRootFixtures() -> [(name: String, variables: [EnvironmentVariableRecord])] {
        [
            ("no records", []),
            ("global /x/codex", [variable("CODEX_HOME", "/x/codex", project: nil)]),
            ("project P over global", [variable("CODEX_HOME", "/x/codex", project: nil), variable("CODEX_HOME", "/p/codex", project: projectP)]),
            ("empty global", [variable("CODEX_HOME", "", project: nil)]),
            ("secure global", [variable("CODEX_HOME", "/s", project: nil, secure: true)]),
            ("secure P over global", [variable("CODEX_HOME", "/x/codex", project: nil), variable("CODEX_HOME", "/s", project: projectP, secure: true)]),
        ]
    }

    /// **R-C1** (row B10, B14; SP-U10). With home `/h`, the root one scope
    /// resolves to:
    /// - no records: `/h/.codex/sessions`;
    /// - global `/x/codex`: `/x/codex/sessions`, for the global scope and
    ///   for a project that sets nothing;
    /// - project P `/p/codex` over global `/x/codex`: `/p/codex/sessions` for
    ///   P, `/x/codex/sessions` for Q and for the global scope;
    /// - an empty value: the default;
    /// - a secure global: `nil`, for the global scope and for P (inherits);
    /// - a secure P over a non-secure global: `nil` for P, and (paired
    ///   positive) `/x/codex/sessions` for the global scope and Q.
    ///
    /// Production edit that makes this fail: M-B7, fall back to the default
    /// root for a secure value; ignore the project scope; treat an empty
    /// value as a root of its own (`/sessions`).
    @Test func aScopesOwnRootIsTheRootThePollReads() {
        let p = Self.projectP
        let q = Self.projectQ
        let global = [Self.variable("CODEX_HOME", "/x/codex", project: nil)]
        let overP = global + [Self.variable("CODEX_HOME", "/p/codex", project: p)]
        let secureGlobal = [Self.variable("CODEX_HOME", "/s", project: nil, secure: true)]
        let secureP = global + [Self.variable("CODEX_HOME", "/s", project: p, secure: true)]

        #expect(Self.ownRoot(nil, []) == "/h/.codex/sessions")
        #expect(Self.ownRoot(nil, global) == "/x/codex/sessions")
        #expect(Self.ownRoot(q, global) == "/x/codex/sessions", "a project that sets nothing inherits the global value")
        #expect(Self.ownRoot(p, overP) == "/p/codex/sessions")
        #expect(Self.ownRoot(q, overP) == "/x/codex/sessions")
        #expect(Self.ownRoot(nil, overP) == "/x/codex/sessions")
        #expect(Self.ownRoot(nil, [Self.variable("CODEX_HOME", "", project: nil)]) == "/h/.codex/sessions")
        #expect(Self.ownRoot(nil, secureGlobal) == nil)
        #expect(Self.ownRoot(p, secureGlobal) == nil, "P inherits the secure global value")
        #expect(Self.ownRoot(p, secureP) == nil)
        #expect(Self.ownRoot(nil, secureP) == "/x/codex/sessions", "paired positive: the non-secure global scope still resolves")
        #expect(Self.ownRoot(q, secureP) == "/x/codex/sessions", "paired positive: another project inherits the non-secure global")
    }

    /// **R-C2** (row B14). For every R-C1 fixture set, and for the global
    /// scope, P, and Q, a non-`nil` own root is one of the roots the poll
    /// reads (`sessionsRoots`, compared as `rootPaths` compares them), so a
    /// caller can be marked `isYou` only on an account the footer can show.
    /// Anti-vacuity: the check runs on exactly the 14 non-`nil` cases
    /// (no records 3, global 3, over P 3, empty 3, secure global 0, secure
    /// P 2), so a function returning `nil` everywhere, or a root for a
    /// secure scope, cannot pass.
    ///
    /// Production edit that makes this fail: compute the own root by a rule
    /// of its own that disagrees with `sessionsRoots` (for instance, read
    /// the project record without the global fallback, or append something
    /// other than `sessions`); return `nil` for every scope.
    @Test func everyKnownOwnRootIsAPolledRoot() {
        var checked = 0
        for fixture in Self.ownRootFixtures() {
            let polled = Self.rootPaths(fixture.variables)
            for project in [nil, Self.projectP, Self.projectQ] as [UUID?] {
                guard let own = Self.ownRoot(project, fixture.variables) else { continue }
                checked += 1
                #expect(polled.contains(own), "\(fixture.name), project \(project?.uuidString ?? "global"): \(own) is not polled (\(polled.sorted()))")
            }
        }
        #expect(checked == 14)
    }
}
