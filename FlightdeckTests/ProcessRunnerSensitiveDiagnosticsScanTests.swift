import Foundation
import Testing
@testable import Flightdeck

/// D2-D6/S10: source enforcement over the actual shared runner, not a
/// runtime log capture. The scan pins the current single-line logging
/// shape. A new logging API/helper still requires a reviewer audit.
@Suite("ProcessRunner sensitive diagnostics source enforcement")
struct ProcessRunnerSensitiveDiagnosticsScanTests {
    static let sourcePath = "Flightdeck/Support/ProcessRunner.swift"
    static let runGuard = "if invocation.diagnostics == .standard {"
    static let readerGuard = "if diagnostics == .standard {"
    static let runIdentities = ["launch", "timeoutWarning", "timeoutDetail", "stdin", "completion"]
    static let readerIdentities = ["head.pipeRead", "tail.pipeRead"]

    struct LogSite: Equatable, CustomStringConvertible {
        let identity: String
        let line: Int
        let isGuarded: Bool

        var description: String { "\(identity) at line \(line), guarded=\(isGuarded)" }
    }

    struct Source {
        let url: URL
        let raw: String
        let stripped: String
        let run: String
        let reader: String
    }

    /// Read one exact production path; a missing file throws rather than
    /// turning the input into an empty string/collection.
    static func actualSource() throws -> Source {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(sourcePath)
        try #require(url.path.hasSuffix("/Flightdeck/Support/ProcessRunner.swift"), "D6: source path changed")
        let raw = try String(contentsOf: url, encoding: .utf8)
        try #require(!raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "D6: actual ProcessRunner source is empty")
        let stripped = LaunchWiringSourceScanTests.strippingComments(raw)
        let run = try region(in: stripped, from: "static func run(_ invocation: Invocation)", to: "private static let maxCapturedOutputBytes")
        let reader = try region(in: stripped, from: "private static func readToEnd(", to: "private final class TimedOutFlag")
        return Source(url: url, raw: raw, stripped: stripped, run: run, reader: reader)
    }

    static func region(in source: String, from start: String, to end: String) throws -> String {
        try #require(source.components(separatedBy: start).count == 2, "D6: runner declaration anchor must occur exactly once")
        try #require(source.components(separatedBy: end).count == 2, "D6: runner region end anchor must occur exactly once")
        let startRange = try #require(source.range(of: start))
        let endRange = try #require(source.range(of: end))
        try #require(startRange.upperBound < endRange.lowerBound, "D6: runner declaration region is empty or reversed")
        return String(source[startRange.lowerBound..<endRange.lowerBound])
    }

    static func significantLines(_ source: String) -> [String] {
        source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func identity(of call: String, captureArm: String) -> String {
        if call.hasPrefix("Log.git.error(\"ProcessRunner: launch FAILED for ") { return "launch" }
        if call.hasPrefix("Log.git.warning(\"Process timed out after ") { return "timeoutWarning" }
        if call.hasPrefix("Log.git.notice(\"ProcessRunner: timeout fired after ") { return "timeoutDetail" }
        if call.hasPrefix("Log.git.warning(\"ProcessRunner: stdin write failed: ") { return "stdin" }
        if call.hasPrefix("Log.git.notice(\"ProcessRunner: "), call.contains("launchToContinuation="), call.contains("stderr=") { return "completion" }
        if call.hasPrefix("Log.git.warning(\"ProcessRunner: pipe read failed, stopping early: ") { return captureArm + ".pipeRead" }
        return "unknown: " + call
    }

    /// Exact ownership: the significant line immediately before each call
    /// must be its positive policy guard, and the following line closes it.
    /// Safe prefix/drop operations avoid indexing a malformed fixture.
    static func logSites(in source: String, expectedGuard: String) -> [LogSite] {
        let lines = significantLines(source)
        var result: [LogSite] = []
        var captureArm = "unknownArm"
        for (offset, line) in lines.enumerated() {
            if line == "case .head:" { captureArm = "head" }
            if line == "case .tail(let maxBytes):" { captureArm = "tail" }
            guard let call = EnvironmentLogScanTests.logCallTail(in: line) else { continue }
            let previous = lines.prefix(offset).last
            let next = lines.dropFirst(offset + 1).first
            let isGuarded = previous == expectedGuard && next == "}" && line == call && call.hasSuffix(")")
            result.append(LogSite(identity: identity(of: call, captureArm: captureArm), line: offset + 1, isGuarded: isGuarded))
        }
        return result
    }

    static func requireInventory(_ source: Source) throws -> (run: [LogSite], reader: [LogSite]) {
        let run = logSites(in: source.run, expectedGuard: runGuard)
        let reader = logSites(in: source.reader, expectedGuard: readerGuard)
        let all = logSites(in: source.stripped, expectedGuard: runGuard)
        try #require(all.count == 7, "D6: actual ProcessRunner must contain exactly seven known log calls")
        try #require(run.count == 5, "D6: actual run body must contain five log calls")
        try #require(reader.count == 2, "D6: actual reader body must contain two log calls")
        try #require(run.map(\.identity) == runIdentities, "D6: run log identities changed")
        try #require(reader.map(\.identity) == readerIdentities, "D6: both capture arms must retain their known warning identities")
        return (run, reader)
    }

    static func policyRebindings(in source: String) -> [String] {
        let pattern = #"\b(?:let|var)\s+(?:diagnostics|invocation)\b|\binvocation\s*\.\s*diagnostics\s*=(?!=)|(?<![A-Za-z0-9_.])diagnostics\s*=(?!=)"#
        return significantLines(source).filter { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    /// D2, declared green characterization: changing the default to
    /// sensitive or sharing mutable policy between invocations fails.
    @Test func d2OldCallersKeepIndependentStandardDiagnostics() {
        let existing = ProcessRunner.Invocation(executableURL: URL(fileURLWithPath: "/fixture/git"))
        var queue = ProcessRunner.Invocation(executableURL: URL(fileURLWithPath: "/fixture/codex"))
        #expect(existing.diagnostics == .standard)
        #expect(queue.diagnostics == .standard)
        queue.diagnostics = .sensitive
        #expect(queue.diagnostics == .sensitive)
        #expect(existing.diagnostics == .standard)
        let later = ProcessRunner.Invocation(executableURL: URL(fileURLWithPath: "/fixture/later-git"))
        #expect(later.diagnostics == .standard)
    }

    /// D3: removing or changing any single run/capture-arm logging guard
    /// yields that exact identity in the unguarded values from REAL source.
    @Test func d3AllSevenActualLogSitesRequireStandardDiagnostics() throws {
        let source = try Self.actualSource()
        let inventory = try Self.requireInventory(source)
        let unguarded = (inventory.run + inventory.reader).filter { !$0.isGuarded }
        #expect(unguarded.isEmpty, "D3: unguarded actual ProcessRunner log sites: \(unguarded)")
    }

    /// D4: hard-coding either reader argument to standard, giving the
    /// helper a default, or rebinding captured policy fails the real scan.
    @Test func d4BothReadersReceiveTheInvocationPolicyWithoutRebinding() throws {
        let source = try Self.actualSource()
        _ = try Self.requireInventory(source)
        let calls = Self.significantLines(source.run).filter { $0.contains("readToEnd(") }
        try #require(calls.count == 2, "D4: exactly stdoutData and stderrData reader calls must be present")
        let expectedCalls = [
            "async let stdoutData = readToEnd(stdoutPipe, captureMode: invocation.captureMode, diagnostics: invocation.diagnostics)",
            "async let stderrData = readToEnd(stderrPipe, captureMode: invocation.captureMode, diagnostics: invocation.diagnostics)"
        ]
        #expect(calls == expectedCalls, "D4: both actual reader arguments must carry invocation.diagnostics")
        let openingBrace = try #require(source.reader.firstIndex(of: "{"))
        let declaration = String(source.reader[..<openingBrace]).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        #expect(declaration == "private static func readToEnd(_ pipe: Pipe, captureMode: CaptureMode, diagnostics: Diagnostics) async -> Data", "D4: helper requires a diagnostics argument without a default")
        #expect(Self.policyRebindings(in: source.run).isEmpty, "D4: invocation policy must not be reset or shadowed in run")
        #expect(Self.policyRebindings(in: source.reader).isEmpty, "D4: reader policy must remain its explicit method parameter")
    }

    /// D5, declared green matcher characterization: rejecting the exact
    /// positive guard would falsely flag the required production shape.
    @Test(arguments: ["if invocation.diagnostics == .standard {", "if diagnostics == .standard {"])
    func d5MatcherAcceptsTheExactPositiveGuard(guardLine: String) throws {
        let fixture = "\(guardLine)\nLog.git.error(\"ProcessRunner: launch FAILED for fixture\")\n}"
        let sites = Self.logSites(in: fixture, expectedGuard: guardLine)
        try #require(sites.count == 1, "D5: positive matcher fixture must contain one logging call")
        let site = try #require(sites.first)
        #expect(site.identity == "launch")
        #expect(site.isGuarded)
    }

    /// D5, declared green matcher characterization: an always-guarded
    /// matcher must fail every negative arm, each with its own result node.
    @Test(arguments: ["unguarded", "true", "inverted", "after", "outer"])
    func d5MatcherRejectsFalseGuardShapes(shape: String) throws {
        let call = "Log.git.error(\"ProcessRunner: launch FAILED for fixture\")"
        let fixture: String
        switch shape {
        case "unguarded": fixture = call
        case "true": fixture = "if true {\n\(call)\n}"
        case "inverted": fixture = "if invocation.diagnostics == .sensitive {\n\(call)\n}"
        case "after": fixture = "\(call)\n\(Self.runGuard)\n}"
        default: fixture = "\(Self.runGuard)\nif unrelatedCondition {\n\(call)\n}\n}"
        }
        let sites = Self.logSites(in: fixture, expectedGuard: Self.runGuard)
        try #require(sites.count == 1, "D5: negative matcher fixture must contain one logging call")
        let site = try #require(sites.first)
        #expect(site.identity == "launch")
        #expect(site.isGuarded == false, "D5: false guard shape was accepted")
    }

    /// D4, declared green matcher characterization: removing shadow/reset detection lets
    /// a same-spelled local substitute standard for the captured policy.
    @Test(arguments: ["let diagnostics = Diagnostics.standard", "var diagnostics: Diagnostics = .standard", "let invocation = replacement", "invocation.diagnostics = .standard", "diagnostics = .standard"])
    func d4ProvenanceMatcherRejectsLocalPolicyReplacement(binding: String) {
        #expect(Self.policyRebindings(in: binding) == [binding])
        #expect(Self.policyRebindings(in: Self.runGuard + "\n" + Self.readerGuard).isEmpty)
    }

    /// D6, declared green characterization over REAL input: redirecting
    /// source, erasing declarations, dropping a call, or matching nothing
    /// fails premises before the guard property can pass vacuously.
    @Test func d6ScanReadsTheExactRunnerAndAllKnownLoggingIdentities() throws {
        let source = try Self.actualSource()
        #expect(source.url.lastPathComponent == "ProcessRunner.swift")
        try #require(source.raw.contains("nonisolated enum ProcessRunner {"), "D6: source must be the actual runner declaration")
        let inventory = try Self.requireInventory(source)
        #expect(inventory.run.map(\.identity) == Self.runIdentities)
        #expect(inventory.reader.map(\.identity) == Self.readerIdentities)
    }
}
