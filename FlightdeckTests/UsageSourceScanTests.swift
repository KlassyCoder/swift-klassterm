import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Slice F (Amendment 2): the source-level properties no behavioural test
/// can observe.
///
/// - **SP-F1**: Flightdeck never reads a credential or calls a usage
///   endpoint. No `Flightdeck/` source names Codex's `auth.json`, Claude
///   Code's `.credentials.json` or its Keychain service, or the known usage
///   paths (`oauth/usage`, ChatGPT's `backend-api` and `wham/usage`). The
///   Anthropic API host is also a reviewed provider preset, so a separate
///   positive ownership scan below pins its one literal and consumers.
///   `SecItem` outside `KeychainSecureValueStore` is already
///   `KeychainCallSiteScanTests`' property and is not repeated.
/// - **SP-F6's call-site half**: `UsageMonitor.start()` is called once,
///   from `PaneWorkspace.bootstrap()`, and `UsageMonitor` is constructed
///   only in `PaneWorkspace.swift` (one poller, never one per window).
/// - **Decision 8 (Rule 1)**: `UsageStatusBar` holds no workspace and reads
///   no selection, key window or command target; the rail renders it from
///   `workspace.usageRows(now:)` inside a one-minute periodic timeline.
///
/// SP-F1 and the "only in PaneWorkspace" halves assert ABSENCE, so they are
/// green before implementation by design; their non-vacuity comes from the
/// matcher self-tests and the walk check.
@Suite("Usage source scans (slice F)")
struct UsageSourceScanTests {

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private static func repoRoot() -> URL {
        // #filePath -> .../FlightdeckTests/UsageSourceScanTests.swift
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func scanFlightdeck() throws -> [ScannedFile] {
        let directory = Self.repoRoot().appendingPathComponent("Flightdeck", isDirectory: true)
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

    // MARK: - SP-F1 matcher

    /// Assembled so this file's own source never contains a needle whole.
    static let credentialNeedles: [String] = [
        "auth" + ".json",
        ".credentials" + ".json",
        "Claude Code" + "-credentials",
        "oauth" + "/usage",
        "backend" + "-api",
        "wham" + "/usage",
    ]

    static func credentialReferences(_ stripped: String) -> [String] {
        credentialNeedles.filter { stripped.localizedCaseInsensitiveContains($0) }
    }

    /// The matcher fires on each needle in code and stays quiet on a needle
    /// that only a comment carries, so the property below cannot pass
    /// because the matcher never matches.
    @Test func theCredentialMatcherFiresOnlyOnCode() {
        for needle in Self.credentialNeedles {
            let code = "let path = home + \"/.codex/\" + \"x\"; let bad = \"" + needle + "\""
            let found = Self.credentialReferences(code)
            #expect(found == [needle])
            let commented = LaunchWiringSourceScanTests.strippingComments("// reads " + needle + "\nlet x = 1")
            let quiet = Self.credentialReferences(commented)
            #expect(quiet.isEmpty)
        }
    }

    /// Anti-vacuity: the walk reaches the whole tree, including the files
    /// this slice adds.
    @Test func theWalkReachesTheSliceFiles() throws {
        let paths = Set(try scanFlightdeck().map(\.relativePath))
        #expect(paths.count >= 30, "expected the whole Flightdeck/ tree, found \(paths.count) files")
        #expect(paths.contains("Workspace/UsageMonitor.swift"))
        #expect(paths.contains("Workspace/UsageStatus.swift"))
        #expect(paths.contains("UI/UsageStatusBar.swift"))
        #expect(paths.contains("Attention/HookConfigWriter.swift"))
    }

    /// **SP-F1.** No `Flightdeck/` source names a credential file, the
    /// Claude Code Keychain service, or a known usage-only path.
    ///
    /// Production edit that makes this fail (M-F1): read
    /// `~/.codex/auth.json` in the Codex reader; call the OAuth usage
    /// endpoint.
    @Test func noCredentialOrUsagePathLiteral() throws {
        var offenders: [String] = []
        for file in try scanFlightdeck() {
            for needle in Self.credentialReferences(file.stripped) {
                offenders.append("\(file.relativePath): \(needle)")
            }
        }
        #expect(offenders.isEmpty, "credential or usage-path references: \(offenders)")
    }

    /// **SP-F1 Anthropic provider correction.** The host has one canonical
    /// literal owned by `AIProviderPreset`; only Settings and destination
    /// policy may consume that preset. Production edit that makes this fail:
    /// hard-code the host in UsageMonitor, add a second literal, or consume
    /// the preset from an unreviewed source file.
    @Test func anthropicHostIsOneCanonicalProviderPresetWithReviewedConsumers() throws {
        let files = try scanFlightdeck()
        let literal = "https://api.anthropic.com"
        let literalCount = files.reduce(0) { total, file in
            total + Self.occurrences(of: literal, in: file.stripped)
        }
        #expect(literalCount == 1)

        let record = try #require(files.first(where: { $0.relativePath == "AIProviders/AIProviderRecord.swift" }))
        #expect(record.stripped.contains("static let anthropicBaseURL = \"https://api.anthropic.com\""))

        let consumers = Set(files
            .filter { $0.stripped.contains("AIProviderPreset.anthropicBaseURL") }
            .map(\.relativePath))
        let reviewedConsumers: Set<String> = [
            "UI/AIProviderSettingsView.swift",
            "APIChat/APIChatDestinationPolicy.swift",
        ]
        #expect(consumers.contains("UI/AIProviderSettingsView.swift"), "premise: the Anthropic preset is reachable from Settings")
        #expect(consumers.isSubset(of: reviewedConsumers), "unreviewed Anthropic preset consumers: \(consumers.subtracting(reviewedConsumers).sorted())")
        #expect(!consumers.contains("Workspace/UsageMonitor.swift"))
    }

    // MARK: - SP-F6: one poller, started from bootstrap only

    /// A call to `start()` on a receiver named `usageMonitor` (optionally
    /// through a workspace or an optional chain).
    static let startCallPattern = #"(?<![A-Za-z0-9_])usageMonitor\??\.start\s*\(\s*\)"#

    static func startCallOffsets(_ stripped: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: startCallPattern) else { return [] }
        let range = NSRange(location: 0, length: (stripped as NSString).length)
        return regex.matches(in: stripped, range: range).map { $0.range.location }
    }

    /// The `[start, end)` UTF-16 range of `func bootstrap()`'s body: from its
    /// declaration to the next member declared at the class's own indent.
    static func bootstrapRange(_ stripped: String) -> Range<Int>? {
        let text = stripped as NSString
        let start = text.range(of: "func bootstrap() {")
        guard start.location != NSNotFound else { return nil }
        let after = start.location + start.length
        guard let next = try? NSRegularExpression(pattern: #"\n    (?:[A-Za-z@][^\n]*\s)?(?:func|var|let|init|deinit)[\s(]"#) else { return nil }
        let rest = NSRange(location: after, length: text.length - after)
        let end = next.firstMatch(in: stripped, range: rest)?.range.location ?? text.length
        return start.location..<end
    }

    @Test func theStartMatcherSelfTest() {
        #expect(Self.startCallOffsets("usageMonitor.start()").count == 1)
        #expect(Self.startCallOffsets("workspace.usageMonitor.start()").count == 1)
        #expect(Self.startCallOffsets("self?.usageMonitor.start( )").count == 1)
        #expect(Self.startCallOffsets("attention.start()").isEmpty)
        #expect(Self.startCallOffsets("myusageMonitor.start()").isEmpty)
        let sample = "class A {\n    func bootstrap() {\n        usageMonitor.start()\n    }\n\n    func other() {\n        usageMonitor.start()\n    }\n}"
        let range = Self.bootstrapRange(sample)
        let offsets = Self.startCallOffsets(sample)
        #expect(offsets.count == 2, "premise: two calls in the sample")
        let inside = offsets.filter { range?.contains($0) ?? false }
        #expect(inside.count == 1, "exactly one call sits inside bootstrap()")
    }

    /// **SP-F6.** Across `Flightdeck/`, `usageMonitor.start()` is called
    /// exactly once, inside `PaneWorkspace.bootstrap()`.
    ///
    /// Production edit that makes this fail (M-F6): call it from
    /// `WorkstreamRailView`'s `.task` or `ConsoleRootView.onAppear`; never
    /// call it.
    @Test func theMonitorIsStartedOnlyFromBootstrap() throws {
        let files = try scanFlightdeck()
        var callers: [String] = []
        for file in files {
            for _ in Self.startCallOffsets(file.stripped) {
                callers.append(file.relativePath)
            }
        }
        #expect(callers == ["Workspace/PaneWorkspace.swift"], "usageMonitor.start() call sites: \(callers)")
        let workspaceFile = files.first { $0.relativePath == "Workspace/PaneWorkspace.swift" }
        let workspace = try #require(workspaceFile, "PaneWorkspace.swift not found")
        let range = try #require(Self.bootstrapRange(workspace.stripped), "func bootstrap() not found")
        let offsets = Self.startCallOffsets(workspace.stripped)
        let insideBootstrap = offsets.filter { range.contains($0) }
        #expect(insideBootstrap.count == 1, "the one call must be inside bootstrap()")
    }

    /// **F24 / SP-F6.** `UsageMonitor` is constructed only in
    /// `PaneWorkspace.swift`, so a window can never bring its own poller.
    ///
    /// Production edit that makes this fail: construct a monitor in a view
    /// (`@State private var usage = UsageMonitor(...)`).
    @Test func theMonitorIsConstructedOnlyByTheWorkspace() throws {
        let constructors = try scanFlightdeck()
            .filter { $0.stripped.range(of: #"(?<![A-Za-z0-9_])UsageMonitor\s*\("#, options: .regularExpression) != nil }
            .map(\.relativePath)
        #expect(constructors == ["Workspace/PaneWorkspace.swift"])
    }

    // MARK: - Decision 8: the footer view and its placement

    /// **Rule 1.** `UsageStatusBar` takes rows by value: it names no
    /// workspace, selection, key window or command target. Paired positive
    /// (corrected - review finding): it does visibly render each row's
    /// split `label`/`detail` fields and styles a stale row. The paired
    /// positive used to check `.stripped.contains(".text")`, which passes
    /// on `.accessibilityLabel(row.text)` alone - `row.text` is never
    /// rendered on screen, only attached as an accessibility label, so that
    /// assertion could not tell "renders visibly" from "names it for
    /// VoiceOver only". Checking for the actual `Text(Self.summary(label:
    /// row.label, detail: row.detail))` call closes that gap.
    ///
    /// Production edit that makes this fail: give the bar a
    /// `PaneWorkspace`, or read `selectedPaneID`/`keyWindowID` in it; render
    /// a constant; drop the visible `Text` and rely on `row.text` as only an
    /// accessibility label.
    @Test func theFooterViewHoldsNoWorkspace() throws {
        let barFile = try scanFlightdeck().first { $0.relativePath == "UI/UsageStatusBar.swift" }
        let file = try #require(barFile, "UI/UsageStatusBar.swift not found")
        let forbidden = ["PaneWorkspace", "workspace", "selectedPane", "presentedPane", "keyWindow", "commandTarget", "UsageMonitor"]
        let found = forbidden.filter { file.stripped.contains($0) }
        #expect(found.isEmpty, "UsageStatusBar reads shared state: \(found)")
        #expect(file.stripped.contains("let rows: [UsageRowModel]"))
        #expect(
            file.stripped.contains("Text(Self.summary(label: row.label, detail: row.detail))"),
            "the bar does not visibly render both row.label and row.detail (an accessibility-only row.text would not satisfy this)"
        )
        #expect(file.stripped.contains("isStale"), "the bar styles a stale row")
    }

    /// **Decision 8 and section 3, as corrected by Amendment 6 item 2.** The
    /// rail renders the footer from `workspace.usageRows(now:)` inside
    /// `TimelineView(.periodic(from: .now, by: 60))` (the real API; the
    /// amendment's `.periodic(by: 60)` does not exist).
    ///
    /// Production edit that makes this fail: never add the footer; read a
    /// property instead of calling `usageRows(now:)`; tick every second.
    @Test func theRailRendersTheFooterFromOneMinuteTimeline() throws {
        let railFile = try scanFlightdeck().first { $0.relativePath == "UI/WorkstreamRailView.swift" }
        let file = try #require(railFile, "UI/WorkstreamRailView.swift not found")
        #expect(file.stripped.contains("UsageStatusBar(rows:"))
        #expect(file.stripped.contains("workspace.usageRows(now:"))
        let squeezed = Self.squeezed(file.stripped)
        #expect(squeezed.contains("TimelineView(.periodic(from:.now,by:60))"), "the footer's timeline is exactly .periodic(from: .now, by: 60)")
    }

    // MARK: - Amendment 6 item 1: the rail ticker wraps only the footer

    /// `text` with every whitespace character removed.
    static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }

    /// What the scan learns about the one `TimelineView(` in a file.
    struct RailTicker: Equatable {
        /// The schedule argument, whitespace removed.
        let schedule: String
        /// The trailing closure's body, between its braces.
        let body: String
        /// The closure's parameter name (`context` in `{ context in`).
        let parameter: String?
    }

    /// Finds the first `TimelineView(`, its balanced argument list, and the
    /// balanced `{ ... }` that follows. `nil` if any part is missing.
    static func railTicker(in stripped: String) -> RailTicker? {
        let characters = Array(stripped)
        let needle = Array("TimelineView(")
        guard let start = (0...max(0, characters.count - needle.count)).first(where: { index in
            index + needle.count <= characters.count && Array(characters[index..<(index + needle.count)]) == needle
        }) else { return nil }
        var index = start + needle.count
        var depth = 1
        var argument: [Character] = []
        while index < characters.count, depth > 0 {
            let character = characters[index]
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if depth > 0 { argument.append(character) }
            index += 1
        }
        guard depth == 0 else { return nil }
        while index < characters.count, characters[index].isWhitespace { index += 1 }
        guard index < characters.count, characters[index] == "{" else { return nil }
        index += 1
        depth = 1
        var body: [Character] = []
        while index < characters.count, depth > 0 {
            let character = characters[index]
            if character == "{" { depth += 1 }
            if character == "}" { depth -= 1 }
            if depth > 0 { body.append(character) }
            index += 1
        }
        guard depth == 0 else { return nil }
        let bodyText = String(body)
        var parameter: String?
        if let match = bodyText.range(of: #"^\s*[A-Za-z_][A-Za-z0-9_]*\s+in\b"#, options: .regularExpression) {
            parameter = bodyText[match].split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        }
        return RailTicker(schedule: squeezed(String(argument)), body: bodyText, parameter: parameter)
    }

    static func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// Whether `stripped` satisfies Amendment 6 item 1's three constraints.
    /// Returns the list of broken ones (empty means all hold).
    static func railTickerViolations(_ stripped: String) -> [String] {
        guard let ticker = railTicker(in: stripped) else { return ["no TimelineView with a trailing closure"] }
        var broken: [String] = []
        if occurrences(of: "TimelineView(", in: stripped) != 1 { broken.append("not exactly one TimelineView") }
        if ticker.schedule != ".periodic(from:.now,by:60)" { broken.append("schedule is \(ticker.schedule)") }
        if !ticker.body.contains("UsageStatusBar(") { broken.append("closure lacks UsageStatusBar(") }
        if ticker.body.range(of: #"(?<![A-Za-z0-9_])List\s*[({]"#, options: .regularExpression) != nil { broken.append("closure contains a List") }
        if ticker.body.contains("ForEach(model.sections") { broken.append("closure contains ForEach(model.sections") }
        if occurrences(of: "usageRows(now:", in: stripped) != 1 { broken.append("usageRows(now:) is not called exactly once in the file") }
        let squeezedBody = squeezed(ticker.body)
        if let parameter = ticker.parameter {
            if !squeezedBody.contains("usageRows(now:\(parameter).date)") { broken.append("usageRows is not called with \(parameter).date inside the closure") }
        } else {
            broken.append("closure has no named parameter")
        }
        return broken
    }

    /// The matcher over literal text, including the trailing-junk rows the
    /// amendment names: `by: 600` and `by: 6` are not 60, and a `List(`
    /// anywhere inside the closure fails; so does wrapping the whole rail
    /// (`ForEach(model.sections`), a `usageRows` call outside the closure,
    /// and a call not fed the closure's own date.
    @Test func theRailTickerMatcherSelfTest() {
        let good = """
            VStack {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    UsageStatusBar(rows: workspace.usageRows(now: context.date))
                }
            }
            """
        let goodViolations = Self.railTickerViolations(good)
        #expect(goodViolations.isEmpty, "the good sample should pass: \(goodViolations)")

        for bad in [
            good.replacingOccurrences(of: "by: 60", with: "by: 600"),
            good.replacingOccurrences(of: "by: 60", with: "by: 6"),
            good.replacingOccurrences(of: "by: 60", with: "by: 1"),
            good.replacingOccurrences(of: "UsageStatusBar(rows:", with: "List(rows) { _ in Text(\"x\") }\n UsageStatusBar(rows:"),
            good.replacingOccurrences(of: "UsageStatusBar(rows:", with: "ForEach(model.sections) { _ in EmptyView() }\n UsageStatusBar(rows:"),
            good.replacingOccurrences(of: "context.date", with: "Date()"),
            good + "\nlet extra = workspace.usageRows(now: Date())",
            good.replacingOccurrences(of: "UsageStatusBar(rows: workspace.usageRows(now: context.date))", with: "Text(\"x\")") + "\nUsageStatusBar(rows: workspace.usageRows(now: .now))",
        ] {
            let violations = Self.railTickerViolations(bad)
            #expect(!violations.isEmpty, "a bad sample passed: \(bad)")
        }
    }

    /// **Amendment 6 item 1.** The rail's `TimelineView` is exactly
    /// `.periodic(from: .now, by: 60)`, its closure contains
    /// `UsageStatusBar(` and neither a `List` nor `ForEach(model.sections`,
    /// and `usageRows(now:)` is called only there, with the closure's
    /// `context.date` (whatever the parameter is named).
    ///
    /// Production edit that makes this fail (M-R6-1a, M-R6-1b): an interval
    /// of 1; the `TimelineView` wrapping the whole rail `Group`; calling
    /// `usageRows(now: Date())` or outside the closure.
    @Test func theRailTickerWrapsOnlyTheFooter() throws {
        let railFile = try scanFlightdeck().first { $0.relativePath == "UI/WorkstreamRailView.swift" }
        let file = try #require(railFile, "UI/WorkstreamRailView.swift not found")
        let violations = Self.railTickerViolations(file.stripped)
        #expect(violations.isEmpty, "rail ticker constraints broken: \(violations)")
    }

    // MARK: - Amendment 7 finding 9: named defaults (R7-9a, R7-9b)

    /// **R7-9a.** Each production default is a named factory with the
    /// value the amendment fixes: the sessions root is
    /// `<home>/.codex/sessions`, or `<CODEX_HOME>/sessions`; the wake centre
    /// is `NSWorkspace.shared.notificationCenter` and the activation centre
    /// `NotificationCenter.default` (identity, not equality); the scope read
    /// returns a file's bytes and `nil` for a missing path.
    ///
    /// Production edit that makes this fail (M-R7-9a, M-R7-9b, M-R7-9c):
    /// misspell the root; make the wake centre `.default`; make the read
    /// return `nil`.
    @MainActor
    @Test func defaultsAreTheNamedFactories() throws {
        #expect(CodexSessionTails.defaultSessionsRoot(homeDirectory: "/h", codexHome: nil).path == "/h/.codex/sessions")
        #expect(CodexSessionTails.defaultSessionsRoot(homeDirectory: "/h", codexHome: "/c").path == "/c/sessions")
        #expect(UsageMonitor.defaultWakeCenter === NSWorkspace.shared.notificationCenter)
        #expect(UsageMonitor.defaultActivationCenter === NotificationCenter.default)

        let file = TestScratch.root.appendingPathComponent("fd-scope-read-\(UUID().uuidString).json")
        let bytes = Data(#"{"statusLine":{"type":"command","command":"x"}}"#.utf8)
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(HookConfigWriter.defaultScopeRead(file.path) == bytes)
        let missing = TestScratch.root.appendingPathComponent("fd-scope-missing-\(UUID().uuidString).json").path
        #expect(!FileManager.default.fileExists(atPath: missing), "premise: the path is missing")
        #expect(HookConfigWriter.defaultScopeRead(missing) == nil)
    }

    /// The literals R7-9b forbids at the wiring sites.
    static let inlineDefaultLiterals = [".codex/sessions", "NSWorkspace.shared.notificationCenter", "Data(contentsOf:"]

    /// **R7-9b.** `PaneWorkspace.swift` and `UsageMonitor.swift` reach the
    /// defaults only through the named factories: `PaneWorkspace.swift` names
    /// `CodexSessionTails.defaultSessionsRoot(` (or `sessionsRoots(`, which
    /// is built on it) and `HookConfigWriter.defaultScopeRead`;
    /// `UsageMonitor.swift` names `defaultWakeCenter` and
    /// `defaultActivationCenter`; and neither file carries an inline
    /// `.codex/sessions`, `NSWorkspace.shared.notificationCenter` or
    /// `Data(contentsOf:`.
    ///
    /// Production edit that makes this fail: spell a default inline at a
    /// wiring site again.
    @Test func theWiringSitesUseTheNamedFactories() throws {
        let files = try scanFlightdeck()
        let workspaceFile = files.first { $0.relativePath == "Workspace/PaneWorkspace.swift" }
        let monitorFile = files.first { $0.relativePath == "Workspace/UsageMonitor.swift" }
        let workspace = try #require(workspaceFile, "PaneWorkspace.swift not found")
        let monitor = try #require(monitorFile, "UsageMonitor.swift not found")

        let namesRoot = workspace.stripped.contains("CodexSessionTails.defaultSessionsRoot(") || workspace.stripped.contains("CodexSessionTails.sessionsRoots(")
        #expect(namesRoot, "the Codex reader's root comes from the named factory")
        #expect(workspace.stripped.contains("HookConfigWriter.defaultScopeRead"))
        #expect(monitor.stripped.contains("defaultWakeCenter"))
        #expect(monitor.stripped.contains("defaultActivationCenter"))

        for file in [workspace, monitor] {
            let inline = Self.inlineDefaultLiterals.filter { file.stripped.contains($0) }
            #expect(inline.isEmpty, "\(file.relativePath) spells a default inline: \(inline)")
        }
    }
}
