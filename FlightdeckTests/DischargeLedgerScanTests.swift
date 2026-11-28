import Foundation
import Testing
@testable import Flightdeck

/// P5.1 property S1.10: the discharge ledger (`PaneSession.lastDischargedAt`
/// / `lastDischargeReason`) is DIAGNOSTIC, never control flow. It exists to
/// answer "what cleared this badge" after the fact - read over a week of
/// ordinary use, it settles amendment rows A31/A32 empirically - and the
/// moment any `if`/`guard`/`switch` reads it, a diagnostic record becomes
/// a gate whose staleness policy nobody designed (the
/// `DiskCleanupFlagsAreNotAWorkQueueTests` lesson, one property over).
///
/// **Comment-stripped, identifier-bounded, then classified by shape.**
/// Both property names appear many times in doc comments under
/// `Flightdeck/` (the plan requires the ledger's rule to be documented at
/// its declaration and at every call site), so a raw scan would match its
/// own prose - the shape `DiskCleanupFlagsAreNotAWorkQueueTests` avoided by
/// matching dot-prefixed access. Dot-prefixing alone is NOT enough here:
/// S1.10's own falsifying edit, gating a discharge on
/// `lastDischargeReason == nil` INSIDE `PaneSession.dischargeAttention`,
/// is a bare, un-dotted read. So this scan strips comments first (reusing
/// `LaunchWiringSourceScanTests.strippingComments`), matches the bare
/// identifier with identifier boundaries on both sides (which also matches
/// every `.lastDischargeReason`/`self.lastDischargeReason` form), and then
/// classifies each surviving CODE line as a declaration, an assignment, or
/// a read. The allowlist is the set of `(file, identifier, kind)` keys, and
/// equality is asserted in both directions.
///
/// **Two separate mechanisms, deliberately.** Read them as two, not one:
///
/// 1. **WHERE the identifiers may appear** - the allowlist, asserted equal
///    in both directions by `theLedgerIsDeclaredInTwoPlacesWrittenInOneAndReadOnlyByTheRenderer`.
///    Since review item 3 (the ledger gets a reader) it no longer means
///    "declared and written in one file, read nowhere". It now means:
///    declared on `PaneSession` (the ledger itself) and on
///    `PaneWorkspace.AttentionQueueEntry` (the carrier); WRITTEN in exactly
///    one place, `PaneSession.dischargeAttention(reason:)`'s
///    clearing-condition guard; PASSED THROUGH as keyword arguments in
///    exactly one place, `PaneWorkspace.attentionQueue`'s entry
///    construction (the `argument` kind, a label line
///    `lastDischargeReason: session.lastDischargeReason` - a pass-through,
///    not a branch); and READ in exactly one file,
///    `UI/AttentionQueuePopover.swift`, the renderer. Ten entries. A read
///    of any shape anywhere else - including a local rebinding such as
///    `let lastDischargeReason = session.lastDischargeReason`, which the
///    classifier deliberately does NOT count as a declaration (a real
///    declaration carries a type annotation, `var <id>:`) - is an
///    unexpected key. The plan's "one log statement" is still not listed:
///    the `.notice` that shipped interpolates the `reason` parameter, not
///    the ledger property, so it is not a reader.
/// 2. **WHAT may branch on them** - `noControlFlowStatementReadsTheLedger`,
///    the property itself. A control-flow keyword and a ledger read on the
///    same line is forbidden in every file EXCEPT the renderer, which is
///    exempt BY FILE (see the precision decision below).
///
/// **Precision decision and residual limits** (review item 2). The matcher
/// is line-based and fails closed; it cannot tell a render-only null
/// check (`guard let reason = entry.lastDischargeReason else { return nil }`
/// in a formatter) from a behavioural gate
/// (`guard lastDischargeReason == nil else { return }` in
/// `dischargeAttention`). The implementer first satisfied it by putting
/// the renderer's `guard` conditions on their own lines, a formatting
/// choice made for the scan that would have tripped the next editor who
/// reformatted it. **Exempting a `guard let`-binding SHAPE was considered
/// and rejected**: `if let _ = lastDischargeReason { return }` inside
/// `PaneSession` is a gate written as a binding, and a shape exemption
/// would let exactly the hazard through. The distinction that actually
/// separates the two cases is not syntax but LOCATION - the renderer is
/// pure over an entry it was handed and can only affect presentation,
/// while `Session/` and `Workspace/` decide discharge, queue membership
/// and order - and location is something a line scanner CAN see. So the
/// renderer file is exempt from mechanism 2 entirely, and mechanism 1
/// still pins that it is the ONLY file with reads. Consequences, named:
/// (a) reformatting the renderer's `guard` onto one line no longer trips
/// anything; (b) a display-only branch on the ledger inside the popover's
/// own body (hiding or restyling a row by its ledger) is permitted and
/// unguarded here - bounded because membership and order are decided in
/// `PaneWorkspace.attentionQueue`, where any read at all is an unexpected
/// key; (c) in a forbidden file, a multi-line statement whose keyword and
/// identifier sit on different lines evades mechanism 2, but not
/// mechanism 1, since any `read` key there is unexpected regardless of
/// which line it sits on - so mechanism 2's job is to NAME the rule in the
/// failure text, and mechanism 1's is to make the evasion impossible.
@Suite("Discharge ledger is not control flow (S1.10)")
struct DischargeLedgerScanTests {
    private static let identifiers = ["lastDischargedAt", "lastDischargeReason"]

    enum Kind: String {
        /// `var <id>:` / `let <id>:` - a stored property WITH a type
        /// annotation. A local rebinding (`let <id> = ...`) is a read.
        case declaration
        /// A line starting `<id> =` (after an optional `self.`), not `==`.
        case assignment
        /// A keyword-argument label line starting `<id>:` - a pass-through
        /// into a call or memberwise initializer, not a branch.
        case argument
        /// Anything else naming the identifier in code.
        case read
    }

    /// `"<relativePath>|<identifier>|<kind>"`. Ten entries; see the header
    /// for what each group means.
    static let allowlist: Set<String> = [
        "Session/PaneSession.swift|lastDischargedAt|declaration",
        "Session/PaneSession.swift|lastDischargeReason|declaration",
        "Session/PaneSession.swift|lastDischargedAt|assignment",
        "Session/PaneSession.swift|lastDischargeReason|assignment",
        "Workspace/PaneWorkspace.swift|lastDischargedAt|declaration",
        "Workspace/PaneWorkspace.swift|lastDischargeReason|declaration",
        "Workspace/PaneWorkspace.swift|lastDischargedAt|argument",
        "Workspace/PaneWorkspace.swift|lastDischargeReason|argument",
        "UI/AttentionQueuePopover.swift|lastDischargedAt|read",
        "UI/AttentionQueuePopover.swift|lastDischargeReason|read",
    ]

    /// The one file whose reads are exempt from mechanism 2 (the
    /// control-flow rule): the renderer. Mechanism 1 above still requires
    /// that it be the ONLY file with `read` entries.
    static let renderAllowlist: Set<String> = [
        "UI/AttentionQueuePopover.swift",
    ]

    private struct Occurrence: Hashable {
        let relativePath: String
        let line: Int
        let identifier: String
        let kind: Kind
        let text: String
        var key: String { "\(relativePath)|\(identifier)|\(kind.rawValue)" }
    }

    private struct ScannedFile {
        let relativePath: String
        let raw: String
        let stripped: String
    }

    private func scanFlightdeckDirectory() throws -> [ScannedFile] {
        // #filePath -> .../FlightdeckTests/DischargeLedgerScanTests.swift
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

    /// Whether `identifier` occurs in `line` bounded by non-identifier
    /// bytes on both sides (so `lastDischargedAt` never matches
    /// `lastDischargedAtForTesting`, and a `.`/`self.` prefix is fine).
    private static func containsIdentifier(_ identifier: String, in line: String) -> Bool {
        let hay = Array(line.utf8)
        let needle = Array(identifier.utf8)
        guard !needle.isEmpty, hay.count >= needle.count else { return false }
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let beforeOK = i == 0 || !isIdentifierByte(hay[i - 1])
                let after = i + needle.count
                let afterOK = after >= hay.count || !isIdentifierByte(hay[after])
                if beforeOK && afterOK { return true }
            }
            i += 1
        }
        return false
    }

    /// See `Kind`. Order matters: a declaration line (`var <id>:`) also
    /// starts with neither `<id> =` nor `<id>:`, and an argument label line
    /// (`<id>: session.<id>`) contains no `var`/`let`, so the three
    /// shapes are disjoint; everything else is a read.
    private static func classify(_ trimmedLine: String, identifier: String) -> Kind {
        if trimmedLine.contains("var \(identifier):") || trimmedLine.contains("let \(identifier):") {
            return .declaration
        }
        var candidate = trimmedLine
        if candidate.hasPrefix("self.") { candidate = String(candidate.dropFirst("self.".count)) }
        if candidate.hasPrefix("\(identifier) =") && !candidate.hasPrefix("\(identifier) ==") {
            return .assignment
        }
        if candidate.hasPrefix("\(identifier):") {
            return .argument
        }
        return .read
    }

    private func occurrences(in files: [ScannedFile]) -> [Occurrence] {
        var found: [Occurrence] = []
        for file in files {
            for (index, rawLine) in file.stripped.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                for identifier in Self.identifiers where Self.containsIdentifier(identifier, in: trimmed) {
                    found.append(Occurrence(relativePath: file.relativePath, line: index + 1, identifier: identifier, kind: Self.classify(trimmed, identifier: identifier), text: trimmed))
                }
            }
        }
        return found
    }

    private static let controlFlowKeywords = ["if ", "guard ", "switch ", "while ", "case ", "? ", "&&", "||", "=="]

    // MARK: - Anti-vacuity

    /// Fails if the walk finds zero files, if either identifier no longer
    /// appears anywhere in CODE (a typo would let every negative below
    /// pass by matching nothing), or if the stripper has no prose to
    /// ignore - `PaneSession.swift` must still name both properties in doc
    /// comments, since that prose is what a raw scan would misfire on.
    @Test func theScanFindsTheLedgerInCodeAndProseToIgnore() throws {
        let files = try scanFlightdeckDirectory()
        try #require(!files.isEmpty, "scanned zero files - every guard in this suite would pass vacuously")
        #expect(files.contains(where: { $0.relativePath.hasPrefix("Session/") }), "scanned zero Session/ files - the walk is not recursive")

        let found = occurrences(in: files)
        for identifier in Self.identifiers {
            #expect(found.contains(where: { $0.identifier == identifier }), "\(identifier) appears nowhere in code under Flightdeck/ - the token searched for may be a typo")
        }

        let paneSession = try #require(files.first(where: { $0.relativePath == "Session/PaneSession.swift" }), "Session/PaneSession.swift not found by the scan")
        let proseMentions = paneSession.raw.split(separator: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("///") && Self.identifiers.contains(where: { trimmed.contains($0) })
        }
        #expect(!proseMentions.isEmpty, "PaneSession.swift no longer names the ledger in a doc comment - the comment-insensitivity premise has nothing to check")
        // And the stripper really removed them: no surviving occurrence
        // sits on a line that still starts with a comment marker.
        #expect(found.allSatisfy { !$0.text.hasPrefix("///") && !$0.text.hasPrefix("//") }, "an occurrence survived on a comment line - the stripper is not being applied")
    }

    // MARK: - The property

    /// **S1.10, mechanism 2.** No control-flow statement in any file but
    /// the renderer reads the ledger. Falsifying edit: add `guard
    /// lastDischargeReason == nil else { return }` at the top of
    /// `PaneSession.dischargeAttention(reason:)` - reddens naming
    /// `Session/PaneSession.swift` and the line, with the offending text in
    /// the failure message (and mechanism 1 reddens too, with an unexpected
    /// `Session/PaneSession.swift|lastDischargeReason|read` key). The
    /// renderer's exemption is exercised, not vacuous: the premise below
    /// requires it to actually contain reads.
    @Test func noControlFlowStatementReadsTheLedger() throws {
        let files = try scanFlightdeckDirectory()
        let found = occurrences(in: files)
        try #require(!found.isEmpty, "found zero ledger occurrences in code - this guard would pass vacuously")
        let rendererReads = found.filter { Self.renderAllowlist.contains($0.relativePath) && $0.kind == .read }
        try #require(!rendererReads.isEmpty, "the render-exempt file has no ledger reads - the exemption would be exercising nothing")

        let gates = found.filter { occurrence in
            !Self.renderAllowlist.contains(occurrence.relativePath)
                && occurrence.kind == .read
                && Self.controlFlowKeywords.contains(where: { occurrence.text.contains($0) })
        }
        let described = gates.map { "\($0.relativePath):\($0.line): \($0.text)" }
        #expect(gates.isEmpty, "the discharge ledger is read by control flow, which makes a diagnostic record into an undesigned gate: \(described)")
    }

    /// **S1.10, mechanism 1.** Every code occurrence of either ledger
    /// property is one of the ten allowlisted `(file, identifier, kind)`
    /// keys, in both directions: a read of ANY shape in any file but the
    /// renderer (including a `let gated = session.lastDischargeReason !=
    /// nil` that no control-flow keyword sits on, or a multi-line `if`
    /// whose keyword is on the previous line) appears as an unexpected key,
    /// and an allowlist entry whose writer, carrier or reader was deleted
    /// appears as stale. Also pins, independently of the allowlist, that
    /// the renderer is the ONLY file with reads - the property mechanism
    /// 2's file exemption rests on. The allowlist growing by a `read`
    /// entry in a new file is the moment someone has to think about
    /// whether that read is display-only.
    @Test func theLedgerIsDeclaredInTwoPlacesWrittenInOneAndReadOnlyByTheRenderer() throws {
        let files = try scanFlightdeckDirectory()
        let found = occurrences(in: files)
        let keys = Set(found.map(\.key))

        let unexpected = keys.subtracting(Self.allowlist)
        let stale = Self.allowlist.subtracting(keys)
        let readers = Set(found.filter { $0.kind == .read }.map(\.relativePath))
        let reads = found.filter { $0.kind == .read }.map { "\($0.relativePath):\($0.line): \($0.text)" }

        #expect(unexpected.isEmpty, "ledger occurrence(s) not on the allowlist: \(unexpected); reads: \(reads)")
        #expect(stale.isEmpty, "allowlist entry with no matching code left: \(stale)")
        #expect(readers == Self.renderAllowlist, "the ledger is read outside the renderer, where a read can become control flow: \(readers.subtracting(Self.renderAllowlist))")
    }
}
