import Foundation
import Testing
@testable import Flightdeck

/// **Main-Actor Test Load, Amendment 3, section C-1 (defect D1).** K8
/// (`PaneWorkspaceDiskCleanupWiringTests
/// .theFreezeAndSizeMeasurementDoNotStarveTheMainActor`) always installs
/// `PaneWorkspace.init`'s `derivedDataFreezeOverride` as a gate, so no test
/// runs `resolveTeardownMeasurements` with the override `nil` under a thread
/// or turn check. A production edit that makes the probe behave differently
/// when the override is absent (`if let o = derivedDataFreezeOverride` with
/// an on-main `else`) would leave K8 green. This scan is the guard for that
/// shape, and for two probe-shape properties K8's gate relies on:
///
/// - the identifier is named, comment-stripped, in exactly four places, all
///   in `Workspace/PaneWorkspace.swift`: the stored property, the `init`
///   parameter, the `init` assignment, and the ONE read, the `??` fallback
///   expression in the probe. Any branch on the override's presence has to
///   name it again, so it adds a fifth line;
/// - inside `resolveTeardownMeasurements`, the resolved `freeze` is called
///   exactly once, inside the probe's one `Task.detached(priority:
///   .utility)`; `DerivedDataSweeper.freeze(` appears exactly once, inside
///   the `??` fallback closure, and that closure is, whitespace-normalised,
///   exactly the bare walk (K8 installs the override and so never runs the
///   fallback: an on-main hop written inside it, such as a
///   `DispatchQueue.main.sync` wrap, is visible only here); and the git
///   read (`statusPorcelain(`) precedes `await freezeHandle.value` (P4b-1's
///   fifth defect and SP-7b's cost property, statically).
///
/// Each line naming the identifier must name it exactly as often as its
/// known site does (once; twice for the `init` assignment), so a second
/// read appended to a known line is not hidden by its prefix.
///
/// **Blind spot (recorded, not guarded; a source scan is blind to
/// indirection it does not read).** A branch on some OTHER test-only
/// signal (`derivedDataRootOverride`, `spawnPermittedOverride`,
/// `gitPathResolver`, an environment variable, `NSClassFromString`), a
/// branch through a helper this scan does not follow, a read through
/// `Mirror` or a key path, and a synchronous wait on the main actor in the
/// probe body (M-2's shape; K8 catches that one, but only in the probe
/// body, never inside the fallback closure, which K8 does not run). K8
/// cannot see the first group either, because K8 sets several of those
/// signals itself. Resolving the override once in `init`, so the probe has
/// no `Optional` in scope, would close the named shape structurally; that
/// is a production edit, deferred.
///
/// **Two limits of the probe-shape checks themselves.** Finding 4 compares
/// TEXT positions, not execution order: a git read moved into an
/// un-awaited `Task` that still appears first in the text, or an earlier,
/// unrelated `statusPorcelain(` mention, escapes it. Finding 2 matches the
/// exact spelling `freeze(root, worktreePath)`: a respelled call (other
/// argument names, a local alias of `freeze`) escapes the scan, and only
/// K8's call count covers it, on the gated path.
///
/// Brace matching does not model braces inside string or character
/// literals. The probe has none today; a false match there could only
/// shorten or lengthen a matched region into a visible red, and the
/// self-test pins the matchers against the shipped text.
///
/// Same whole-tree walk as `TeardownAuthorizationConstructionScanTests`
/// (`#filePath` resolved back to the real checkout), duplicated per this
/// suite's precedent of one self-contained walk per scan file.
@Suite("Within the probe, the DerivedData freeze seam has one reader and one call site (Main-Actor Test Load, Amendment 3)")
struct DerivedDataFreezeSeamScanTests {
    enum Site: String, CaseIterable {
        case declaration
        case initParameter
        case assignment
        case fallbackRead
    }

    struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    static let identifier = "derivedDataFreezeOverride"
    static let probeFile = "Workspace/PaneWorkspace.swift"
    /// 78 Swift files under `Flightdeck/` at `71c3315`.
    static let minimumFileCount = 60

    static let declarationPrefix = "private let derivedDataFreezeOverride: (@Sendable"
    static let initParameterPrefix = "derivedDataFreezeOverride: (@Sendable"
    static let assignmentLine = "self.derivedDataFreezeOverride = derivedDataFreezeOverride"
    static let fallbackReadPrefix = "let freeze: @Sendable (URL, String) -> DerivedDataSweeper.DerivedDataMatchSet = derivedDataFreezeOverride ?? {"
    static let fallbackOpener = "= derivedDataFreezeOverride ?? {"
    static let detachedOpener = "Task.detached(priority: .utility) {"
    static let resolvedCall = "freeze(root, worktreePath)"
    static let fallbackCall = "DerivedDataSweeper.freeze("
    static let gitRead = "statusPorcelain("
    static let handleAwait = "await freezeHandle.value"
    /// The `??` fallback closure's interior, whitespace-normalised.
    static let fallbackInteriorNormalised = "root, worktreePath in DerivedDataSweeper.freeze(root: root, worktreePath: worktreePath)"

    // MARK: - The walk

    static func productionRoot() throws -> URL {
        // #filePath -> .../FlightdeckTests/DerivedDataFreezeSeamScanTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let root = repoRoot.appendingPathComponent("Flightdeck", isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "Flightdeck/ not found at \(root.path) - #filePath layout assumption is stale")
        return root
    }

    static func scan(root: URL) throws -> [ScannedFile] {
        let enumerator = try #require(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not create an enumerator for \(root.path)"
        )
        var results: [ScannedFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            let relativePath = String(url.path.dropFirst(root.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results
    }

    // MARK: - Matchers

    private static func isIdentifierCharacter(_ c: Character) -> Bool {
        c == "_" || c.isLetter || c.isNumber
    }

    /// How many times `text` names `identifier` at a word boundary on both
    /// sides.
    static func identifierCount(in text: String) -> Int {
        var count = 0
        var searchStart = text.startIndex
        while let found = text.range(of: identifier, range: searchStart..<text.endIndex) {
            let boundedBefore = found.lowerBound == text.startIndex || !isIdentifierCharacter(text[text.index(before: found.lowerBound)])
            let boundedAfter = found.upperBound == text.endIndex || !isIdentifierCharacter(text[found.upperBound])
            if boundedBefore && boundedAfter { count += 1 }
            searchStart = found.upperBound
        }
        return count
    }

    static func containsIdentifier(_ text: String) -> Bool {
        identifierCount(in: text) > 0
    }

    static func whitespaceNormalised(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Every line of `stripped` naming the identifier, 1-based line numbers
    /// matching the file (empty lines are kept).
    static func freezeOverrideReadLines(in stripped: String) -> [(line: Int, text: String)] {
        var hits: [(line: Int, text: String)] = []
        for (offset, line) in stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let text = String(line)
            if containsIdentifier(text) { hits.append((line: offset + 1, text: text)) }
        }
        return hits
    }

    /// The known site `text` is, or `nil`. A line matching a site's prefix
    /// but naming the identifier more often than that site does (a second
    /// read appended to the line) is `nil`.
    static func classify(_ text: String) -> Site? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let site: Site
        if trimmed.hasPrefix(declarationPrefix) {
            site = .declaration
        } else if trimmed.hasPrefix(initParameterPrefix) {
            site = .initParameter
        } else if trimmed == assignmentLine {
            site = .assignment
        } else if trimmed.hasPrefix(fallbackReadPrefix) {
            site = .fallbackRead
        } else {
            return nil
        }
        let expectedCount = site == .assignment ? 2 : 1
        return identifierCount(in: trimmed) == expectedCount ? site : nil
    }

    static func ranges(of needle: String, in text: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while let range = text.range(of: needle, range: searchStart..<text.endIndex) {
            found.append(range)
            searchStart = range.upperBound
        }
        return found
    }

    /// The index of the `}` closing the `{` at `open`.
    static func closingBrace(in text: String, from open: String.Index) -> String.Index? {
        var depth = 0
        var index = open
        while index < text.endIndex {
            let c = text[index]
            if c == "{" { depth += 1 }
            if c == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// The region strictly inside the braces opened by `opener`'s last
    /// character, when `opener` ends in `{`.
    private static func closureInterior(of opener: Range<String.Index>, in text: String) -> Range<String.Index>? {
        let open = text.index(before: opener.upperBound)
        guard text[open] == "{", let close = closingBrace(in: text, from: open) else { return nil }
        return opener.upperBound..<close
    }

    private static func lies(_ inner: Range<String.Index>, inside outer: Range<String.Index>) -> Bool {
        outer.lowerBound <= inner.lowerBound && inner.upperBound <= outer.upperBound
    }

    static func probeBody(in stripped: String) -> String? {
        guard let signature = stripped.range(of: "func resolveTeardownMeasurements("),
              let open = stripped.range(of: "{", range: signature.upperBound..<stripped.endIndex),
              let close = closingBrace(in: stripped, from: open.lowerBound) else { return nil }
        return String(stripped[open.upperBound..<close])
    }

    /// Empty when `body` has the shipped shape. Each finding starts with
    /// `finding N:` so the self-test can tell which check fired.
    static func probeFindings(in body: String) -> [String] {
        var findings: [String] = []

        // 1. Exactly one detached task.
        let detached = ranges(of: detachedOpener, in: body)
        var detachedInterior: Range<String.Index>?
        if detached.count == 1, let only = detached.first {
            detachedInterior = closureInterior(of: only, in: body)
            if detachedInterior == nil { findings.append("finding 1: the probe's Task.detached closure never closes") }
        } else {
            findings.append("finding 1: expected exactly one Task.detached(priority: .utility) in the probe, found \(detached.count)")
        }

        // 2. The resolved freeze is called once, inside that task.
        let calls = ranges(of: resolvedCall, in: body)
        if calls.count != 1 {
            findings.append("finding 2: expected exactly one call of the resolved freeze(root, worktreePath), found \(calls.count)")
        } else if let call = calls.first, let interior = detachedInterior, lies(call, inside: interior) {
            // Shipped shape.
        } else {
            findings.append("finding 2: the resolved freeze(root, worktreePath) is not called inside the probe's Task.detached")
        }

        // 3. The real freeze is named once, inside the ?? fallback closure.
        let fallbackCalls = ranges(of: fallbackCall, in: body)
        let fallbackInterior = body.range(of: fallbackOpener).flatMap { closureInterior(of: $0, in: body) }
        if fallbackCalls.count != 1 {
            findings.append("finding 3: expected exactly one DerivedDataSweeper.freeze( in the probe, found \(fallbackCalls.count)")
        } else if let call = fallbackCalls.first, let interior = fallbackInterior, lies(call, inside: interior) {
            let normalised = whitespaceNormalised(String(body[interior]))
            if normalised != fallbackInteriorNormalised {
                findings.append("finding 3: the derivedDataFreezeOverride ?? fallback closure is not exactly the bare walk - K8 never runs it, so anything added there is unobserved: \(normalised)")
            }
        } else {
            findings.append("finding 3: DerivedDataSweeper.freeze( is not inside the derivedDataFreezeOverride ?? fallback closure")
        }

        // 4. The git read precedes the await on the handle.
        if let git = body.range(of: gitRead), let wait = body.range(of: handleAwait) {
            if wait.lowerBound < git.lowerBound {
                findings.append("finding 4: the probe awaits freezeHandle.value BEFORE its git read - the walk and the git read are serialised (P4b-1's fifth defect, SP-7b)")
            }
        } else {
            findings.append("finding 4: the probe has no statusPorcelain( read or no await freezeHandle.value, so the start-order cannot be checked")
        }
        return findings
    }

    // MARK: - The tree

    /// Vacuity floor for the three tree tests below: the walk read a
    /// plausible number of files, including the probe's file, and found a
    /// non-empty probe body with a `Task.detached(` in it. Falsifying edit:
    /// point `productionRoot()` at an empty directory (MS-V), or rename
    /// `resolveTeardownMeasurements` without updating this scan.
    @Test func theWalkReadsTheWholeProductionTreeAndFindsTheProbe() throws {
        let files = try Self.scan(root: Self.productionRoot())
        #expect(files.count >= Self.minimumFileCount, "the walk read only \(files.count) Swift files under Flightdeck/ - the tree scans below would pass vacuously")
        let probeSource = files.first(where: { $0.relativePath == Self.probeFile })
        #expect(probeSource != nil, "\(Self.probeFile) was not read by the walk")
        let body = probeSource.flatMap { Self.probeBody(in: $0.stripped) }
        #expect(body?.isEmpty == false, "resolveTeardownMeasurements was not found, or its body is empty")
        #expect(body?.contains("Task.detached(") == true, "resolveTeardownMeasurements has no Task.detached( - the probe-shape scan would be checking the wrong function")
    }

    /// The identifier is read only through the one `??` fallback. Falsifying
    /// production edit (MF-5, review's D1 example): in
    /// `resolveTeardownMeasurements`, branch on `derivedDataFreezeOverride
    /// != nil` and run the freeze on the main actor in the `else` - K8 stays
    /// green, this reddens naming the new line.
    @Test func theFreezeOverrideIsReadOnlyThroughTheFallbackExpression() throws {
        let files = try Self.scan(root: Self.productionRoot())
        var sites: [String] = []
        var unexpected: [String] = []
        for file in files {
            for hit in Self.freezeOverrideReadLines(in: file.stripped) {
                if file.relativePath == Self.probeFile, let site = Self.classify(hit.text) {
                    sites.append(site.rawValue)
                } else {
                    unexpected.append("\(file.relativePath):\(hit.line): \(hit.text.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        let expected = Site.allCases.map(\.rawValue).sorted()
        #expect(unexpected.isEmpty, "derivedDataFreezeOverride is read outside its one fallback expression, so the probe can behave differently when K8's gate is not installed: \(unexpected)")
        #expect(sites.sorted() == expected, "derivedDataFreezeOverride's known sites in \(Self.probeFile) changed: expected each of \(expected) exactly once, found \(sites.sorted())")
    }

    /// The probe's shape K8's gate relies on. Falsifying production edits:
    /// M-1 (un-detach the freeze; findings 1, 2 and 4), MF-3 (a second
    /// `freeze(root, worktreePath)` call ahead of the detached one; finding
    /// 2), MF-4 (move `let derivedData = await freezeHandle.value` to
    /// directly after the `Task.detached` block, P4b-1's fifth defect;
    /// finding 4), MF-6 (wrap the `??` fallback's walk in
    /// `DispatchQueue.main.sync`; finding 3, and K8 stays green because it
    /// never runs the fallback).
    @Test func theProbeCallsTheResolvedFreezeOnlyInsideItsDetachedTaskAndAwaitsItAfterTheGitRead() throws {
        let files = try Self.scan(root: Self.productionRoot())
        let source = try #require(files.first(where: { $0.relativePath == Self.probeFile }), "\(Self.probeFile) was not read by the walk")
        let body = try #require(Self.probeBody(in: source.stripped), "resolveTeardownMeasurements not found in \(Self.probeFile)")
        let findings = Self.probeFindings(in: body)
        #expect(findings.isEmpty, "resolveTeardownMeasurements no longer has the shape K8's gate relies on: \(findings)")
    }

    // MARK: - Self-test

    /// `resolveTeardownMeasurements` at `71c3315`, lines 2397-2412, verbatim.
    static let shippedProbe = #"""
        let freeze: @Sendable (URL, String) -> DerivedDataSweeper.DerivedDataMatchSet = derivedDataFreezeOverride ?? { root, worktreePath in
            DerivedDataSweeper.freeze(root: root, worktreePath: worktreePath)
        }
        let freezeHandle = Task.detached(priority: .utility) {
            freeze(root, worktreePath)
        }

        var changeCount = 0
        var wasMeasured = false
        if let gitPath = resolveGitPath(),
           case .success(let output) = await gitService.statusPorcelain(gitPath: gitPath, folderPath: record.worktreePath) {
            changeCount = output.split(separator: "\n", omittingEmptySubsequences: true).count
            wasMeasured = true
        }

        let derivedData = await freezeHandle.value
    """#

    /// The four shipped lines naming the identifier, verbatim at `71c3315`.
    static let shippedReadLines: [(text: String, site: Site)] = [
        (#"    private let derivedDataFreezeOverride: (@Sendable (_ root: URL, _ worktreePath: String) -> DerivedDataSweeper.DerivedDataMatchSet)?"#, .declaration),
        (#"        derivedDataFreezeOverride: (@Sendable (_ root: URL, _ worktreePath: String) -> DerivedDataSweeper.DerivedDataMatchSet)? = nil,"#, .initParameter),
        (#"        self.derivedDataFreezeOverride = derivedDataFreezeOverride"#, .assignment),
        (#"        let freeze: @Sendable (URL, String) -> DerivedDataSweeper.DerivedDataMatchSet = derivedDataFreezeOverride ?? { root, worktreePath in"#, .fallbackRead),
    ]

    /// Review's D1 example (Amendment 3, C-1), verbatim.
    static let reviewBranchExample = #"""
    if let o = derivedDataFreezeOverride {
        freezeHandle = Task.detached { o(root, worktreePath) }
    } else {
        derivedData = DerivedDataSweeper.freeze(...)   // on main
    }
    """#

    /// Pins every matcher against named known positives and negatives, so
    /// the tree tests above cannot pass because a matcher went blind.
    /// Falsifying edits: make `classify` return a site for any line naming
    /// the identifier, drop the word-boundary check, stop comment-stripping,
    /// or make `probeFindings` return `[]`.
    @Test func theSeamMatchersCatchTheKnownShapesAndPassTheShippedOne() throws {
        // Read matcher, known negative: each shipped line classifies to its own site.
        for line in Self.shippedReadLines {
            #expect(Self.containsIdentifier(line.text), "shipped line not matched: \(line.text)")
            #expect(Self.classify(line.text) == line.site, "shipped line misclassified: \(line.text)")
        }

        // Read matcher, known positive: a second read appended to a known
        // line. Each derived line matches its site's prefix and names the
        // identifier twice, so it must classify to nil.
        for line in Self.shippedReadLines where line.site == .fallbackRead || line.site == .initParameter {
            let doubled = line.text + " let gated = derivedDataFreezeOverride != nil"
            try #require(Self.identifierCount(in: doubled) == 2, "premise: the doubled line names the identifier twice")
            #expect(Self.classify(doubled) == nil, "a second read on a known \(line.site.rawValue) line was hidden by its prefix: \(doubled)")
        }

        // Read matcher, known positive: review's branch is a hit that classifies to nil.
        let branchHits = Self.freezeOverrideReadLines(in: LaunchWiringSourceScanTests.strippingComments(Self.reviewBranchExample))
        let branchLine = try #require(branchHits.first(where: { $0.text.contains("if let o = derivedDataFreezeOverride") }), "review's branch line was not matched as a read")
        #expect(Self.classify(branchLine.text) == nil, "review's branch line was classified as a known site: \(branchLine.text)")

        // Word boundary: a longer identifier containing the name is not a hit.
        #expect(Self.freezeOverrideReadLines(in: "let myderivedDataFreezeOverride = derivedDataFreezeOverrideX").isEmpty, "the matcher ignores word boundaries")

        // Comment-stripping control: one hit raw, none after stripping.
        let commentOnly = "// derivedDataFreezeOverride"
        #expect(Self.freezeOverrideReadLines(in: commentOnly).count == 1, "premise: the raw comment line names the identifier")
        #expect(Self.freezeOverrideReadLines(in: LaunchWiringSourceScanTests.strippingComments(commentOnly)).isEmpty, "a commented mention survived stripping")

        // Probe shape, known negative: the shipped text has no findings.
        #expect(Self.probeFindings(in: Self.shippedProbe).isEmpty, "the shipped probe text produced findings: \(Self.probeFindings(in: Self.shippedProbe))")

        // Probe shape, known positive: M-1's un-detached shape.
        // `shippedProbe`'s closing delimiter strips four columns, so its
        // lines sit at four and eight spaces.
        let detachedBlock = "    let freezeHandle = Task.detached(priority: .utility) " + "{\n        freeze(root, worktreePath)\n    " + "}\n"
        let awaitLine = "    let derivedData = await freezeHandle.value"
        try #require(Self.shippedProbe.contains(detachedBlock) && Self.shippedProbe.contains(awaitLine), "premise: the fixture anchors do not match shippedProbe's indentation")
        let m1Shape = Self.shippedProbe
            .replacingOccurrences(of: detachedBlock, with: "    let derivedData = freeze(root, worktreePath)\n")
            .replacingOccurrences(of: awaitLine, with: "")
        try #require(m1Shape != Self.shippedProbe && !m1Shape.contains("Task.detached"), "premise: the M-1 fixture was not derived from the shipped text")
        let m1Findings = Self.probeFindings(in: m1Shape)
        #expect(m1Findings.contains(where: { $0.hasPrefix("finding 1:") }), "M-1's shape did not fire finding 1: \(m1Findings)")
        #expect(m1Findings.contains(where: { $0.hasPrefix("finding 2:") }), "M-1's shape did not fire finding 2: \(m1Findings)")

        // Probe shape, known positive: D2's shape, the handle awaited before the git read.
        let d2Shape = Self.shippedProbe
            .replacingOccurrences(of: awaitLine, with: "")
            .replacingOccurrences(of: detachedBlock, with: detachedBlock + awaitLine + "\n")
        try #require(d2Shape != Self.shippedProbe, "premise: the D2 fixture was not derived from the shipped text")
        let d2Findings = Self.probeFindings(in: d2Shape)
        #expect(!d2Findings.isEmpty && d2Findings.allSatisfy { $0.hasPrefix("finding 4:") }, "D2's shape should fire finding 4 and nothing else: \(d2Findings)")

        // Probe shape, known positive: MF-6, the fallback's walk wrapped in
        // an on-main hop. The call is still inside the fallback, so only the
        // exact-interior check can see it.
        let bareWalk = "        DerivedDataSweeper.freeze(root: root, worktreePath: worktreePath)\n"
        let mf6Shape = Self.shippedProbe.replacingOccurrences(of: bareWalk, with: "        DispatchQueue.main.sync " + "{ DerivedDataSweeper.freeze(root: root, worktreePath: worktreePath) " + "}\n")
        try #require(mf6Shape != Self.shippedProbe && mf6Shape.contains("DispatchQueue.main.sync"), "premise: the MF-6 fixture was not derived from the shipped text")
        let mf6Findings = Self.probeFindings(in: mf6Shape)
        #expect(!mf6Findings.isEmpty && mf6Findings.allSatisfy { $0.hasPrefix("finding 3:") }, "MF-6's shape should fire finding 3 and nothing else: \(mf6Findings)")

        // Probe shape, known positive: MF-3's second call ahead of the detached one.
        let mf3Shape = Self.shippedProbe.replacingOccurrences(of: detachedBlock, with: "    _ = freeze(root, worktreePath)\n" + detachedBlock)
        try #require(mf3Shape != Self.shippedProbe, "premise: the MF-3 fixture was not derived from the shipped text")
        let mf3Findings = Self.probeFindings(in: mf3Shape)
        #expect(!mf3Findings.isEmpty && mf3Findings.allSatisfy { $0.hasPrefix("finding 2:") }, "MF-3's shape should fire finding 2 and nothing else: \(mf3Findings)")
    }
}
