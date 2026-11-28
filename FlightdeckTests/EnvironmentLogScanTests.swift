import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 4, row V27 and property SP-V10: no code path logs an
/// environment variable's value. Logs carry names and scopes only.
///
/// **What the scan reads.** Every log call in `Flightdeck/` (`Log.<channel>.
/// <level>(`, `print(`, `debugPrint(`, `NSLog(`, `os_log(`), and inside it
/// every string interpolation `\( ... )`. An interpolation that mentions
/// the identifier `value`, `values`, `entries` or `userVariables` (as a
/// bare name or a member, `entry.value`) is a finding, whatever its
/// `privacy:` argument: `.private` is redacted in a release log but not in
/// a debug capture or under a logging profile.
///
/// **Blind spots, stated rather than hidden (the plan's SP-V10 names the
/// first):** a value bound to another identifier first (`let s =
/// entry.value; Log...(\(s))`) escapes; so does `String(describing:)` of a
/// whole record or entry, and a log call split across lines (guarded below
/// by requiring every log call to close on its own line). These are left to
/// review.
///
/// **Green before implementation, by design:** this asserts an absence,
/// and the stubs log nothing. It becomes load-bearing once the
/// implementation adds its logging.
@Suite("Environment log scan (Pane Actions slice 4)")
struct EnvironmentLogScanTests {

    /// `secretEntries` added by MCP Server Definitions (property SP-M20):
    /// `MCPSpawnInputs.secretEntries` carries every MCP secure value a spawn
    /// resolved.
    ///
    /// Amendment 1 finding 11 adds `mcpSecretEntries`, `inputs`,
    /// `secretsToWrite`, `secret`, `draft`, `drafts` and `environment`: each
    /// names something holding a secret in the MCP spawn, registry or
    /// editor path.
    static let forbiddenIdentifiers: Set<String> = ["value", "values", "entries", "userVariables", "secretEntries", "mcpSecretEntries", "inputs", "secretsToWrite", "secret", "draft", "drafts", "environment"]

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private func scanFlightdeck() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/EnvironmentLogScanTests.swift
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Flightdeck", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(directory.path) - the #filePath layout assumption is stale")
        let enumerator = try #require(
            FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not enumerate \(directory.path)"
        )
        var results: [ScannedFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relativePath = String(url.path.dropFirst(directory.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: - The matchers

    static let logCallPattern = #"(?<![A-Za-z0-9_.])(Log\.[A-Za-z]+\.[A-Za-z]+|print|debugPrint|NSLog|os_log)\("#

    /// The text of each log call's line from the call onward, or `nil` when
    /// the line holds no log call.
    static func logCallTail(in line: String) -> String? {
        guard let range = line.range(of: logCallPattern, options: .regularExpression) else { return nil }
        return String(line[range.lowerBound...])
    }

    /// The contents of every `\( ... )` interpolation in `text`, balanced on
    /// parentheses.
    static func interpolations(in text: String) -> [String] {
        let characters = Array(text)
        var result: [String] = []
        var i = 0
        while i + 1 < characters.count {
            if characters[i] == "\\", characters[i + 1] == "(" {
                var depth = 1
                var j = i + 2
                var segment = ""
                while j < characters.count {
                    let c = characters[j]
                    if c == "(" { depth += 1 }
                    if c == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    segment.append(c)
                    j += 1
                }
                result.append(segment)
                i = j
            }
            i += 1
        }
        return result
    }

    static func identifiers(in text: String) -> Set<String> {
        var result: Set<String> = []
        var current = ""
        for c in text {
            if c.isLetter || c.isNumber || c == "_" {
                current.append(c)
            } else {
                if !current.isEmpty { result.insert(current) }
                current = ""
            }
        }
        if !current.isEmpty { result.insert(current) }
        return result
    }

    /// Whether one source line logs something the forbidden set names.
    static func leaksAValue(_ line: String) -> Bool {
        guard let tail = logCallTail(in: line) else { return false }
        return interpolations(in: tail).contains { !identifiers(in: $0).isDisjoint(with: forbiddenIdentifiers) }
    }

    /// Files whose errors come from GRDB over the `environmentVariable`
    /// table (coordinator decision 1: no name or value in any log).
    /// MCP Server Definitions (SP-M20) adds the MCP registry and store: a
    /// GRDB decoding error over `mcpServerEntry` can quote a plain value.
    static let databaseErrorFiles = ["Workspace/EnvironmentRegistry.swift", "Store/EnvironmentVariableStore.swift", "MCPServers/MCPServerRegistry.swift", "MCPServers/MCPServerStore.swift"]

    /// Whether one source line's log call interpolates an `error` (bare,
    /// or through `String(describing: error)` / `error.localizedDescription`).
    static func logsAnError(_ line: String) -> Bool {
        guard let tail = logCallTail(in: line) else { return false }
        return interpolations(in: tail).contains { identifiers(in: $0).contains("error") }
    }

    // MARK: - Matcher self-tests

    /// Known leaks are found; name-only, id-only, prose and non-log lines
    /// are not.
    @Test func theMatcherFindsValueInterpolationsInLogCallsOnly() {
        // Positives.
        #expect(Self.leaksAValue(#"Log.store.notice("EnvironmentRegistry: skipped \(record.name, privacy: .public) = \(record.value ?? "", privacy: .private)")"#))
        #expect(Self.leaksAValue(#"print("value is \(value)")"#))
        #expect(Self.leaksAValue(#"        Log.session.info("spawned with \(entries)")"#))
        #expect(Self.leaksAValue(#"NSLog("%@", "\(String(describing: userVariables))")"#))
        // MCP Server Definitions, SP-M20: the spawn inputs' secret entries.
        #expect(Self.leaksAValue(#"Log.session.info("mcp secrets \(inputs.secretEntries)")"#))
        // Amendment 1 finding 11: the whole inputs, and a deliberate
        // over-match on a secret's name.
        #expect(Self.leaksAValue(#"Log.session.info("\(inputs)")"#))
        #expect(Self.leaksAValue(#"Log.store.error("\(secret.name)")"#))
        #expect(Self.leaksAValue(#"Log.session.info("spawning with \(environment)")"#))
        // Negatives.
        #expect(!Self.leaksAValue(#"Log.store.notice("EnvironmentRegistry: skipped \(record.name, privacy: .public)")"#))
        #expect(!Self.leaksAValue(#"Log.session.info("pane \(id.rawValue.uuidString, privacy: .public)")"#))
        #expect(!Self.leaksAValue(#"let v = "\(value)""#))
        #expect(!Self.leaksAValue(#"Log.store.error("could not read the value for \(name, privacy: .public)")"#))
        #expect(!Self.leaksAValue(#"let blueprint = reprint("\(value)")"#))
    }

    /// The error matcher fires on the three shapes and not on a name-only
    /// log or on the word "error" in prose.
    @Test func theErrorMatcherFindsInterpolatedErrorsOnly() {
        #expect(Self.logsAnError(#"Log.store.error("EnvironmentRegistry: load failed: \(error)")"#))
        #expect(Self.logsAnError(#"Log.store.error("load failed: \(String(describing: error), privacy: .public)")"#))
        #expect(Self.logsAnError(#"Log.store.error("load failed: \(error.localizedDescription)")"#))
        #expect(!Self.logsAnError(#"Log.store.error("EnvironmentRegistry: load failed; error withheld")"#))
        #expect(!Self.logsAnError(#"Log.store.notice("could not delete \(name, privacy: .public)")"#))
    }

    // MARK: - Walk non-vacuity

    /// The walk sees the whole tree, the slice-4 files among it, and a
    /// realistic number of log calls, so an empty result below is not an
    /// empty walk.
    @Test func theWalkSeesTheTreeAndItsLogCalls() throws {
        let files = try scanFlightdeck()
        #expect(files.count >= 30, "expected the whole Flightdeck/ tree, found \(files.count) files")
        let paths = Set(files.map(\.relativePath))
        for expected in ["Workspace/EnvironmentRegistry.swift", "Workspace/UserEnvironment.swift", "Support/KeychainSecureValueStore.swift", "Session/PaneSession.swift"] {
            #expect(paths.contains(expected), "the walk did not reach \(expected)")
        }
        let logLines = files.flatMap { $0.stripped.split(separator: "\n").map(String.init) }.filter { Self.logCallTail(in: $0) != nil }
        #expect(logLines.count >= 100, "only \(logLines.count) log-call lines found; the matcher has drifted")
    }

    // MARK: - The properties

    /// **Every log call closes on its own line**, so the per-line scan
    /// below sees every argument. A multi-line log call is reported here
    /// rather than silently skipped.
    ///
    /// Production edit that makes this fail: split a `Log` call's
    /// arguments across lines.
    @Test func everyLogCallClosesOnItsOwnLine() throws {
        var unbalanced: [String] = []
        for file in try scanFlightdeck() {
            for (index, line) in file.stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                guard let tail = Self.logCallTail(in: String(line)) else { continue }
                if tail.filter({ $0 == "(" }).count != tail.filter({ $0 == ")" }).count {
                    unbalanced.append("\(file.relativePath):\(index + 1)")
                }
            }
        }
        #expect(unbalanced.isEmpty, "log calls spanning lines, which this scan cannot read: \(unbalanced)")
    }

    /// **Coordinator decision 1: no variable name or value in any log, on
    /// the load-failure path too.** GRDB's row-decoding errors describe the
    /// row they failed on, values included, so the environment registry and
    /// its GRDB store never interpolate an error into a log call. They log
    /// what failed, not the error's text. Both files must exist (the walk
    /// guard), so an empty result is not an empty scan.
    ///
    /// **Green before implementation, by design** (absence; the stubs log
    /// nothing).
    ///
    /// Production edit that makes this fail: `Log.store.error("...:
    /// \(String(describing: error), privacy: .public)")` in either file,
    /// the codebase's usual shape elsewhere.
    @Test func theEnvironmentStoresNeverLogAnErrorsText() throws {
        let files = try scanFlightdeck()
        var findings: [String] = []
        for path in Self.databaseErrorFiles {
            let file = try #require(files.first { $0.relativePath == path }, "\(path) not found by the walk")
            for (index, line) in file.stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where Self.logsAnError(String(line)) {
                findings.append("\(path):\(index + 1)")
            }
        }
        #expect(findings.isEmpty, "environment log calls interpolating an error: \(findings)")
    }

    // MARK: - Re-review finding G2: the skipped-reserved notice

    /// Lines of `stripped` that write `skippedReservedNotices` (`=`, `+=`
    /// or `.append(`), excluding its declaration.
    static func noticeWriteLines(in stripped: String) -> [Int] {
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result: [Int] = []
        for (index, line) in lines.enumerated() where !line.contains("var skippedReservedNotices") {
            if line.range(of: #"skippedReservedNotices\s*(\+?=[^=]|\.append\()"#, options: .regularExpression) != nil {
                result.append(index)
            }
        }
        return result
    }

    /// The block around a write: from the write line back and forward over
    /// every contiguous line indented at least as deeply (blank lines
    /// included), which is the statement list the write sits in.
    static func enclosingBlock(of lineIndex: Int, in stripped: String) -> [String] {
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
        let depth = indent(lines[lineIndex])
        func inBlock(_ line: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces).isEmpty || indent(line) >= depth
        }
        var start = lineIndex
        while start > 0, inBlock(lines[start - 1]) { start -= 1 }
        var end = lineIndex
        while end + 1 < lines.count, inBlock(lines[end + 1]) { end += 1 }
        return Array(lines[start...end])
    }

    /// Whether `block` holds a `Log.<channel>.notice(` call whose
    /// interpolation names `name` (bare or as a member) and never `value`.
    static func blockLogsANoticeNamingOnlyTheName(_ block: [String]) -> Bool {
        block.contains { line in
            guard line.range(of: #"(?<![A-Za-z0-9_.])Log\.[A-Za-z]+\.notice\("#, options: .regularExpression) != nil,
                  let tail = logCallTail(in: line) else { return false }
            let ids = interpolations(in: tail).reduce(into: Set<String>()) { $0.formUnion(identifiers(in: $1)) }
            return ids.contains("name") && ids.isDisjoint(with: forbiddenIdentifiers)
        }
    }

    /// The block matcher, over literal text: a notice naming `record.name`
    /// passes; one interpolating a pre-built message, one naming the value
    /// too, and an `.error(` instead of `.notice(` do not.
    @Test func theNoticeBlockMatcherAcceptsOnlyANameOnlyNotice() throws {
        let good = """
                    for record in skipped {
                        skippedReservedNotices.append("x")
                        Log.store.notice("EnvironmentRegistry: \\(record.name, privacy: .public) is reserved")
                    }
            """
        let goodWrite = try #require(Self.noticeWriteLines(in: good).first, "the matcher missed a known write")
        #expect(goodWrite == 1)
        #expect(Self.blockLogsANoticeNamingOnlyTheName(Self.enclosingBlock(of: goodWrite, in: good)))

        #expect(!Self.blockLogsANoticeNamingOnlyTheName(["    Log.store.notice(\"EnvironmentRegistry: \\(notice, privacy: .public)\")"]))
        #expect(!Self.blockLogsANoticeNamingOnlyTheName(["    Log.store.notice(\"\\(record.name) = \\(record.value ?? \"\")\")"]))
        #expect(!Self.blockLogsANoticeNamingOnlyTheName(["    Log.store.error(\"\\(record.name, privacy: .public)\")"]))
        #expect(Self.noticeWriteLines(in: "    @ObservationIgnored private(set) var skippedReservedNotices: [String] = []").isEmpty)
        #expect(Self.noticeWriteLines(in: "    if skippedReservedNotices == [] {}").isEmpty)
    }

    /// **Re-review finding G2 (row V6's `.notice`).** Every write to
    /// `skippedReservedNotices` in `EnvironmentRegistry.swift` sits in a
    /// block that also logs a `.notice(` interpolating the variable's
    /// `name`, and never its value, so the observable the tests read and
    /// the log line the user sees cannot drift apart.
    ///
    /// Production edit that makes this fail: record the notice without
    /// logging it; log a pre-built message string (`\(notice)`) rather than
    /// the name; or log at `.error`/`.info`.
    @Test func theSkippedReservedNoticeIsLoggedWithTheNameOnly() throws {
        let file = try #require(try scanFlightdeck().first { $0.relativePath == "Workspace/EnvironmentRegistry.swift" }, "EnvironmentRegistry.swift not found")
        let writes = Self.noticeWriteLines(in: file.stripped)
        try #require(!writes.isEmpty, "premise: EnvironmentRegistry writes skippedReservedNotices somewhere")
        for write in writes {
            #expect(Self.blockLogsANoticeNamingOnlyTheName(Self.enclosingBlock(of: write, in: file.stripped)), "no name-only .notice beside the write at line \(write + 1)")
        }
    }

    /// **Row V27, property SP-V10.** No log call anywhere interpolates a
    /// variable's value.
    ///
    /// Production edit that makes this fail: a `Log` call interpolating
    /// `value`, `entry.value`, `entries` or `userVariables`, in any file.
    @Test func noLogCallInterpolatesAVariableValue() throws {
        var findings: [String] = []
        for file in try scanFlightdeck() {
            for (index, line) in file.stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where Self.leaksAValue(String(line)) {
                findings.append("\(file.relativePath):\(index + 1)")
            }
        }
        #expect(findings.isEmpty, "log calls interpolating a value: \(findings)")
    }
}
