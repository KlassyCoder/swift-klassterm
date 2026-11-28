import Foundation
import Testing
@testable import Flightdeck

@Suite("Peer session exact name lookup")
struct PeerSessionNameLookupTests {
    private static let firstID = "11111111-1111-1111-1111-111111111111"
    private static let secondID = "22222222-2222-2222-2222-222222222222"

    /// N1: deriving name from displayName or discarding sessionTitle fails
    /// for both CLI kinds, even though their project displayName is shared.
    @Test(arguments: ["claude", "codex"])
    func titleIsTheEffectiveNameAndOldFieldsArePreserved(cli: String) {
        let title = cli == "claude" ? "Investigate Claude" : "Investigate Codex"
        let summary = PeerSessionSummary(
            paneId: Self.firstID, displayName: "Flightdeck", sessionTitle: title,
            folder: "/fixture/project", branch: "topic", cli: cli,
            attention: "working", lifecycle: "running", messaging: "available", isYou: true
        )
        #expect(summary.paneId == "11111111-1111-1111-1111-111111111111")
        #expect(summary.displayName == "Flightdeck")
        #expect(summary.folder == "/fixture/project")
        #expect(summary.branch == "topic")
        #expect(summary.cli == cli)
        #expect(summary.attention == "working")
        #expect(summary.lifecycle == "running")
        #expect(summary.messaging == "available")
        #expect(summary.isYou)
        #expect(summary.name == title)
        #expect(summary.sessionTitle == title)
    }

    /// N2: requiring a title or replacing the displayName fallback with an
    /// empty label fails. The nil title is a paired characterization.
    @Test func absentTitleUsesDisplayNameWithCompatibleInitializer() {
        let summary = PeerSessionSummary(
            paneId: Self.firstID, displayName: "Untitled project",
            folder: "/fixture/project", branch: nil, cli: "codex",
            attention: "none", lifecycle: "dormant", messaging: "notStarted", isYou: false
        )
        #expect(summary.displayName == "Untitled project")
        #expect(summary.sessionTitle == nil)
        #expect(summary.branch == nil)
        #expect(summary.lifecycle == "dormant")
        #expect(summary.messaging == "notStarted")
        #expect(!summary.isYou)
        #expect(summary.name == "Untitled project")
    }

    /// N1/N11: dropping either new field from Codable, or escaping a title
    /// into its literal JSON spelling before storing it, fails this wire pin.
    @Test func summaryEncodingCarriesNameTitleAndLegacyIdentity() throws {
        let title = "Repair \"quoted\"\nnext line"
        let summary = PeerSessionSummary(
            paneId: Self.firstID, displayName: "Project", sessionTitle: title,
            folder: "/fixture/project", branch: nil, cli: "claude",
            attention: "none", lifecycle: "running", messaging: "available", isYou: false
        )
        let encoded = try JSONEncoder().encode(summary)
        let wire = try JSONDecoder().decode(SummaryWire.self, from: encoded)
        #expect(wire.paneId == "11111111-1111-1111-1111-111111111111")
        #expect(wire.displayName == "Project")
        #expect(wire.name == "Repair \"quoted\"\nnext line")
        #expect(wire.sessionTitle == "Repair \"quoted\"\nnext line")
        #expect(try JSONDecoder().decode(PeerSessionSummary.self, from: encoded) == summary)
    }

    /// N1/N2: ignoring the effective name or selecting an unrelated row
    /// fails; the target is deliberately after the distractor.
    @Test func uniqueEffectiveNameReturnsTheMatchingSummary() throws {
        let other = try Self.fixture(paneID: Self.firstID, name: "Other", title: "Other")
        let target = try Self.fixture(paneID: Self.secondID, name: "Repair", title: "Repair")
        #expect(other.name == "Other")
        #expect(target.name == "Repair")
        #expect(other.paneId != target.paneId)
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [other, target]) == .matched(target))
    }

    /// N2: adding displayName as an alias while sessionTitle exists fails.
    /// A fallback-only peer with the same displayName is independently legal.
    @Test func titleReplacesDisplayNameAliasButUntitledFallbackMatches() throws {
        let titled = try Self.fixture(paneID: Self.firstID, name: "Repair", title: "Repair", displayName: "Project")
        let untitled = try Self.fixture(paneID: Self.secondID, name: "Project", title: nil, displayName: "Project")
        #expect(titled.displayName == "Project")
        #expect(titled.sessionTitle == "Repair")
        #expect(untitled.sessionTitle == nil)
        #expect(untitled.name == "Project")
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [titled]) == .matched(titled))
        #expect(PeerSessionNameLookup.resolve(name: "Project", sessions: [titled]) == .notFound)
        #expect(PeerSessionNameLookup.resolve(name: "Project", sessions: [titled, untitled]) == .matched(untitled))
    }

    /// N5: choosing the first or last duplicate, sorting candidates, or
    /// filtering a dormant/unavailable duplicate fails in either roster order.
    @Test(arguments: [false, true])
    func duplicateNamesReturnEveryCandidateInRosterOrder(reversed: Bool) throws {
        let first = try Self.fixture(paneID: Self.firstID, name: "Repair", title: "Repair")
        let second = try Self.fixture(
            paneID: Self.secondID, name: "Repair", title: "Repair",
            cli: "codex", lifecycle: "dormant", messaging: "unavailable"
        )
        let roster = reversed ? [second, first] : [first, second]
        #expect(first.paneId != second.paneId)
        #expect(first.name == "Repair")
        #expect(second.name == "Repair")
        #expect(second.lifecycle == "dormant")
        #expect(second.messaging == "unavailable")
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: roster) == .ambiguous(roster))
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [first]) == .matched(first))
    }

    /// N6: excluding isYou to break a duplicate-name tie fails.
    @Test func callerAndPeerWithSameNameAreAmbiguous() throws {
        let caller = try Self.fixture(paneID: Self.firstID, name: "Repair", title: "Repair", isYou: true)
        let peer = try Self.fixture(paneID: Self.secondID, name: "Repair", title: "Repair")
        #expect(caller.isYou)
        #expect(!peer.isYou)
        #expect(caller.paneId != peer.paneId)
        #expect(caller.name == peer.name)
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [caller, peer]) == .ambiguous([caller, peer]))
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [peer]) == .matched(peer))
    }

    /// N6: filtering out the sole caller match fails. MessageCenter owns
    /// the subsequent selfAddressed refusal, not this pure resolver.
    @Test func soleCallerMatchRemainsAUniqueMatch() throws {
        let caller = try Self.fixture(paneID: Self.firstID, name: "Repair", title: "Repair", isYou: true)
        #expect(caller.isYou)
        #expect(caller.name == "Repair")
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [caller]) == .matched(caller))
    }

    /// N11: case-folding, prefix/substring matching, trimming a selector,
    /// or recognizing sidebar suffixes fails each paired exact-match case.
    @Test(arguments: ["repair", "Repair extra", "Repair #1", "Rep", "pair", "Repair "])
    func nonExactSelectorsDoNotMatch(nearMiss: String) throws {
        let target = try Self.fixture(paneID: Self.firstID, name: "Repair", title: "Repair")
        #expect(target.name == "Repair")
        #expect(nearMiss != "Repair")
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [target]) == .matched(target))
        #expect(PeerSessionNameLookup.resolve(name: nearMiss, sessions: [target]) == .notFound)
    }

    /// N11: comparing UTF-8 bytes instead of Swift String equality fails
    /// for canonically equivalent names with distinct scalar encodings.
    @Test func canonicalUnicodeEquivalenceUsesSwiftEquality() throws {
        let composed = "Caf\u{00E9}"
        let decomposed = "Cafe\u{0301}"
        #expect(Array(composed.utf8) != Array(decomposed.utf8))
        #expect(composed == decomposed)
        let target = try Self.fixture(paneID: Self.firstID, name: composed, title: composed)
        #expect(Array(target.name.utf8) == [67, 97, 102, 195, 169])
        #expect(PeerSessionNameLookup.resolve(name: decomposed, sessions: [target]) == .matched(target))
    }

    /// N11/N15: trimming a valid stored name or selector fails. A literal
    /// unpadded selector must not match a name whose spaces are meaningful.
    @Test(arguments: [" Repair", "Repair ", " Repair "])
    func validNamesKeepLeadingAndTrailingSpaces(name: String) throws {
        let target = try Self.fixture(paneID: Self.firstID, name: name, title: name)
        #expect(target.name == name)
        #expect(name != "Repair")
        #expect(PeerSessionNameLookup.resolve(name: name, sessions: [target]) == .matched(target))
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [target]) == .notFound)
    }

    /// N11: stripping quotes, backslashes, or an internal newline before
    /// comparing names fails; JSON escaping belongs only to the encoder.
    @Test(arguments: ["Repair \"quoted\"", "Repair\nmultiline", "Repair\\path"])
    func escapedJSONNamesRoundTripAndMatchExactly(name: String) throws {
        let target = try Self.fixture(paneID: Self.firstID, name: name, title: name)
        #expect(target.name == name)
        #expect(target.sessionTitle == name)
        let encoded = try JSONEncoder().encode(target)
        let decoded = try JSONDecoder().decode(PeerSessionSummary.self, from: encoded)
        #expect(decoded.name == name)
        #expect(decoded.sessionTitle == name)
        #expect(PeerSessionNameLookup.resolve(name: name, sessions: [decoded]) == .matched(decoded))
    }

    /// N11: returning the first row on a miss or fabricating a match for
    /// an empty roster fails. The valid permit rejects a constant notFound.
    @Test func missingNameAndEmptyRosterReturnNotFoundWithPairedPermit() throws {
        let target = try Self.fixture(paneID: Self.firstID, name: "Repair", title: "Repair")
        #expect(target.name == "Repair")
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [target]) == .matched(target))
        #expect(PeerSessionNameLookup.resolve(name: "Missing", sessions: [target]) == .notFound)
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: []) == .notFound)
    }

    /// N15: accepting blank selectors, or classifying them as notFound
    /// instead of invalidName, fails alongside an independent valid permit.
    @Test(arguments: ["", " ", "\t", "\n", "\r\n", "\u{00A0}"])
    func emptyOrWhitespaceOnlyNamesAreInvalid(name: String) throws {
        let target = try Self.fixture(paneID: Self.firstID, name: "Repair", title: "Repair")
        #expect(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(target.name == "Repair")
        #expect(PeerSessionNameLookup.resolve(name: "Repair", sessions: [target]) == .matched(target))
        #expect(PeerSessionNameLookup.resolve(name: name, sessions: [target]) == .invalidName)
        #expect(PeerSessionNameLookup.resolve(name: name, sessions: []) == .invalidName)
    }

    /// N23 decoding premise: hiding or rewriting a malformed roster UUID
    /// inside pure name lookup fails. The router must validate the matched
    /// identity explicitly; its refusal is covered by batch 2.
    @Test func matchedSummaryKeepsMalformedPaneIDForRouterValidation() throws {
        let malformed = try Self.fixture(paneID: "not-a-pane-id", name: "Malformed", title: "Malformed")
        let valid = try Self.fixture(paneID: Self.firstID, name: "Valid", title: "Valid")
        #expect(malformed.paneId == "not-a-pane-id")
        #expect(UUID(uuidString: malformed.paneId) == nil)
        _ = try #require(UUID(uuidString: valid.paneId))
        #expect(malformed.name == "Malformed")
        #expect(valid.name == "Valid")
        #expect(PeerSessionNameLookup.resolve(name: "Malformed", sessions: [malformed, valid]) == .matched(malformed))
        #expect(PeerSessionNameLookup.resolve(name: "Valid", sessions: [malformed, valid]) == .matched(valid))
    }

    /// Independent wire fixtures let resolver assertions reach its stub
    /// without first depending on the summary initializer under test.
    private struct SummaryWire: Codable {
        let paneId: String
        let displayName: String
        let name: String
        let sessionTitle: String?
        let folder: String
        let branch: String?
        let cli: String
        let attention: String
        let lifecycle: String
        let messaging: String
        let isYou: Bool
    }

    private static func fixture(
        paneID: String, name: String, title: String?, displayName: String = "Project",
        cli: String = "claude", lifecycle: String = "running",
        messaging: String = "available", isYou: Bool = false
    ) throws -> PeerSessionSummary {
        let wire = SummaryWire(
            paneId: paneID, displayName: displayName, name: name, sessionTitle: title,
            folder: "/fixture/project", branch: nil, cli: cli, attention: "none",
            lifecycle: lifecycle, messaging: messaging, isYou: isYou
        )
        return try JSONDecoder().decode(PeerSessionSummary.self, from: JSONEncoder().encode(wire))
    }
}
