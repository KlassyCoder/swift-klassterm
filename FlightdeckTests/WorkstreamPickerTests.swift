import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flightdeck

/// Workstream Close and Project Manager, slice A: the labels the shared
/// `WorkstreamPicker` pop-up shows. Rows A2 (two hosted workstreams share
/// a name) and A6 (the suffix matcher's trailing-junk row).
///
/// Every expected value here is a hand-written literal taken from the
/// plan's section 5.1 example and matrix rows A2/A6, never computed by
/// calling `WorkstreamRailView.disambiguationSuffix` (the function the
/// implementation is expected to reuse), so a shared bug cannot make both
/// sides agree. The one comparison against the rail
/// (`thePickerLabelsAreTheRailsSectionTitles`) also carries its literal.
///
/// **RED by design at the test-first commit:** `labels(for:)` returns
/// `["STUB"]` for every input, including the empty list.
@MainActor
@Suite("Workstream picker labels (slice A, rows A2 and A6)")
struct WorkstreamPickerTests {
    private typealias F = PerWindowWorkspaceFixture

    private static func records(_ names: [String]) -> [WorkstreamRecord] {
        names.enumerated().map { WorkstreamRecord(name: $0.element, ordinal: $0.offset) }
    }

    /// A4-R4, green characterization on the old body. Mutation A4-M2
    /// normalizes names for display; String equality alone would miss the
    /// loss of the decomposed spelling, so assert independent literal bytes.
    @Test func canonicallyEqualNamesKeepEachOriginalUTF8Spelling() throws {
        let input = Self.records(["Caf\u{E9}", "Cafe\u{301}"])
        let first = try #require(input.first), second = try #require(input.last)
        try #require(input.count == 2 && first.name == second.name)
        try #require(Array(first.name.utf8) != Array(second.name.utf8))
        let expected = ["Caf\u{E9} #1", "Cafe\u{301} #2"]
        let labels = WorkstreamPicker.labels(for: input)
        #expect(labels == expected)
        #expect(labels.map { Array($0.utf8) } == expected.map { Array($0.utf8) })
        #expect(WorkstreamPicker.choices(for: input).map { Array($0.label.utf8) } == expected.map { Array($0.utf8) })
    }

    /// A4-R5, green characterization. Mutation A4-M3 reuses the first
    /// occurrence number by ID; sorting by ordinal or deduplicating also
    /// loses these independently specified positional labels and choice IDs.
    @Test func duplicateIdentitiesAreCountedByInputPositionRatherThanOrdinal() throws {
        let a = WorkstreamID(try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000001")))
        let b = WorkstreamID(try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000002")))
        let input = [
            WorkstreamRecord(id: a, name: "Alpha", ordinal: 9),
            WorkstreamRecord(id: b, name: "Beta", ordinal: 1),
            WorkstreamRecord(id: a, name: "Alpha", ordinal: 3)
        ]
        try #require(a != b && input.map(\.id) == [a, b, a])
        try #require(input.map(\.name) == ["Alpha", "Beta", "Alpha"] && input.map(\.ordinal) == [9, 1, 3])
        #expect(WorkstreamPicker.labels(for: input) == ["Alpha #1", "Beta", "Alpha #2"])
        #expect(WorkstreamPicker.choices(for: input).map(\.id) == [a, b, a])
        #expect(WorkstreamPicker.choices(for: input).map(\.label) == ["Alpha #1", "Beta", "Alpha #2"])
        let distinctNames = [WorkstreamRecord(id: a, name: "Alpha", ordinal: 9), WorkstreamRecord(id: a, name: "Beta", ordinal: 1)]
        try #require(distinctNames.map(\.id) == [a, a] && distinctNames.map(\.name) == ["Alpha", "Beta"])
        #expect(WorkstreamPicker.labels(for: distinctNames) == ["Alpha", "Beta"])
        #expect(WorkstreamPicker.choices(for: distinctNames).map(\.id) == [a, a])
    }

    /// A4-R6, green characterization. A semantic production mutation that
    /// skips empty names, parses an existing suffix, or enforces final-label
    /// uniqueness loses these literal collisions, which existing behavior permits.
    @Test func emptyNamesAndLiteralSuffixCollisionsKeepTheirExistingLabels() throws {
        let input = Self.records(["", "", "Alpha", "Alpha #1", "Alpha"])
        try #require(input.map(\.name) == ["", "", "Alpha", "Alpha #1", "Alpha"])
        #expect(WorkstreamPicker.labels(for: input) == [" #1", " #2", "Alpha #1", "Alpha #1", "Alpha #2"])
        #expect(WorkstreamPicker.choices(for: input).map(\.label) == [" #1", " #2", "Alpha #1", "Alpha #1", "Alpha #2"])
        #expect(WorkstreamPicker.labels(for: []).isEmpty)
    }

    /// A4-R7, green characterization. Caching labels by ID or count makes
    /// the rename stale; sorting or retaining cached order loses the reverse.
    @Test func labelsRecomputeAfterRenameAndInputOrderChanges() throws {
        let a = WorkstreamID(try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000011")))
        let b = WorkstreamID(try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000012")))
        let original = [WorkstreamRecord(id: a, name: "Alpha", ordinal: 9), WorkstreamRecord(id: b, name: "Alpha", ordinal: 1)]
        let renamed = [WorkstreamRecord(id: a, name: "Alpha", ordinal: 9), WorkstreamRecord(id: b, name: "Beta", ordinal: 1)]
        let reversed = Array(renamed.reversed())
        try #require(a != b && original.map(\.id) == [a, b] && original.map(\.name) == ["Alpha", "Alpha"])
        try #require(renamed.map(\.id) == [a, b] && renamed.map(\.name) == ["Alpha", "Beta"])
        try #require(reversed.map(\.id) == [b, a] && reversed.map(\.name) == ["Beta", "Alpha"])
        #expect(WorkstreamPicker.labels(for: original) == ["Alpha #1", "Alpha #2"])
        #expect(WorkstreamPicker.labels(for: renamed) == ["Alpha", "Beta"])
        #expect(WorkstreamPicker.choices(for: renamed).map(\.id) == [a, b])
        #expect(WorkstreamPicker.labels(for: reversed) == ["Beta", "Alpha"])
        #expect(WorkstreamPicker.choices(for: reversed).map(\.id) == [b, a])
    }

    /// A3-R2. Production mutation A3-M8: return no choices, reverse IDs, or
    /// bypass the existing rail label algorithm with raw names.
    @Test func valueChoicesKeepRegistryOrderAndDisambiguatedLabels() throws {
        let input = Self.records(["Alpha", "Alpha", "Beta"])
        try #require(input.count == 3 && Set(input.map(\.id)).count == 3)
        let choices = WorkstreamPicker.choices(for: input)
        #expect(choices.map(\.id) == input.map(\.id))
        #expect(choices.map(\.label) == ["Alpha #1", "Alpha #2", "Beta"])
        #expect(WorkstreamPicker.choices(for: []).isEmpty)
    }

    /// A3-R2, post-implementation coverage. Semantic mutation A3-M8:
    /// replace the legacy adapter's derived choices with []; changing either
    /// total-count hint also fails its independent literal assertion.
    @Test func legacyInitializerRetainsDisambiguatedChoicesAndTheExactZeroHostedHints() throws {
        let input = Self.records(["Alpha", "Alpha", "Beta"])
        try #require(input.count == 3 && Set(input.map(\.id)).count == 3)
        let picker = WorkstreamPicker(
            workstreams: input,
            selection: .constant(nil),
            totalWorkstreamCount: 3
        )
        #expect(picker.choices.map(\.id) == input.map(\.id))
        #expect(picker.choices.map(\.label) == ["Alpha #1", "Alpha #2", "Beta"])

        let noWorkstreams = WorkstreamPicker(
            workstreams: [],
            selection: .constant(nil),
            totalWorkstreamCount: 0
        )
        #expect(noWorkstreams.choices.isEmpty)
        #expect(noWorkstreams.emptyMessage == "Create a workstream first (toolbar: \u{201C}New Workstream\u{201D}, the + button).")

        let noneHosted = WorkstreamPicker(
            workstreams: [],
            selection: .constant(nil),
            totalWorkstreamCount: 3
        )
        #expect(noneHosted.choices.isEmpty)
        #expect(noneHosted.emptyMessage == "No workstreams in this window. Use \u{201C}Open Workstream\u{201D} in the toolbar (the arrow button) or \u{201C}Show Workstream in This Window\u{201D} in the Workstream menu, or create one with the toolbar\u{2019}s \u{201C}New Workstream\u{201D} (+) button.")
    }

    /// A3-R2, post-implementation coverage. Semantic mutations: replace the
    /// supplied binding with .constant(selection.wrappedValue), losing live
    /// reads and writeback; replace the supplied emptyMessage with ""; or
    /// discard/reorder the supplied choices. Each loses an asserted value.
    @Test func valueInitializerRetainsTheSuppliedChoicesSelectionAndEmptyMessage() throws {
        let firstID = WorkstreamID()
        let secondID = WorkstreamID()
        try #require(firstID != secondID)
        let suppliedChoices = [
            WorkstreamPickerChoice(id: secondID, label: "Deleted workstream"),
            WorkstreamPickerChoice(id: firstID, label: "Custom Alpha")
        ]
        var selectedID: WorkstreamID? = secondID
        let selection = Binding<WorkstreamID?>(
            get: { selectedID },
            set: { selectedID = $0 }
        )
        let picker = WorkstreamPicker(
            choices: suppliedChoices,
            selection: selection,
            emptyMessage: "No workstreams available."
        )
        #expect(picker.choices == suppliedChoices)
        #expect(picker.emptyMessage == "No workstreams available.")
        #expect(picker.selection == secondID)

        selectedID = firstID
        #expect(picker.selection == firstID)
        selectedID = nil
        #expect(picker.selection == nil)

        picker.selection = secondID
        #expect(selectedID == secondID)
        picker.selection = nil
        #expect(selectedID == nil)

        let emptyPicker = WorkstreamPicker(
            choices: [],
            selection: selection,
            emptyMessage: "No workstreams available."
        )
        #expect(emptyPicker.choices.isEmpty)
        #expect(emptyPicker.emptyMessage == "No workstreams available.")
        #expect(emptyPicker.selection == nil)
    }

    /// **Row A2.** Same-named workstreams get the rail's ` #1`/` #2`
    /// suffix, numbered in list order; a uniquely named one is untouched
    /// (the positive control that the suffix is not applied to every
    /// label); three of one name count to ` #3`; an empty list yields no
    /// labels.
    ///
    /// Production edit that makes it fail: implement `labels(for:)` as
    /// `workstreams.map(\.name)` (the segmented pickers' behaviour today,
    /// which renders two same-named workstreams identically), or number the
    /// suffix from 0.
    @Test func duplicateNamesGetTheRailSuffix() throws {
        let input = Self.records(["Alpha", "Alpha", "Beta"])
        try #require(input.map(\.name) == ["Alpha", "Alpha", "Beta"], "premise: the fixture holds two same-named records")

        #expect(WorkstreamPicker.labels(for: input) == ["Alpha #1", "Alpha #2", "Beta"], "two same-named workstreams are not distinguished in the picker")
        #expect(WorkstreamPicker.labels(for: Self.records(["Alpha", "Beta", "Alpha"])) == ["Alpha #1", "Beta", "Alpha #2"], "the suffix does not follow list order across an interleaved name")
        #expect(WorkstreamPicker.labels(for: Self.records(["X", "X", "X"])) == ["X #1", "X #2", "X #3"])
        #expect(WorkstreamPicker.labels(for: Self.records(["Alpha", "Beta"])) == ["Alpha", "Beta"], "the positive control: unique names were suffixed")
        #expect(WorkstreamPicker.labels(for: []) == [], "an empty list produced labels")
    }

    /// **Row A6, the matcher's trailing-junk row.** "Alpha" and "Alpha "
    /// (a trailing space, a distinct stored name) are NOT the same name,
    /// so neither is suffixed; nor are "Alpha" and "alpha" (the match is
    /// case-sensitive). The plan's own section 5.1 example is asserted
    /// verbatim: `["Alpha", "Beta", "Alpha", "Alpha "]` gives
    /// `["Alpha #1", "Beta", "Alpha #2", "Alpha "]`.
    ///
    /// The paired positive, in the same body: two names that differ in
    /// bytes but are canonically equivalent Unicode (precomposed "Café"
    /// and "Cafe" + combining acute) render identically, and the rail's
    /// `==` treats them as one name, so they ARE suffixed. This is the
    /// distinction the matcher must draw: it suffixes what renders the
    /// same, and nothing that renders differently.
    ///
    /// Production edit that makes it fail: compare names after
    /// `trimmingCharacters(in: .whitespaces)` or case-insensitively (the
    /// first two assertions go red), or compare `name.utf8` byte arrays
    /// (the last one does).
    @Test func aTrailingSpaceIsADifferentNameAndIsNotSuffixed() throws {
        #expect(WorkstreamPicker.labels(for: Self.records(["Alpha", "Alpha "])) == ["Alpha", "Alpha "], "a trailing space was treated as the same name")
        #expect(WorkstreamPicker.labels(for: Self.records(["Alpha", "alpha"])) == ["Alpha", "alpha"], "names differing only in case were treated as the same name")
        #expect(WorkstreamPicker.labels(for: Self.records(["Alpha", "Beta", "Alpha", "Alpha "])) == ["Alpha #1", "Beta", "Alpha #2", "Alpha "], "the plan's section 5.1 example")

        let precomposed = "Caf\u{E9}"
        let decomposed = "Cafe\u{301}"
        try #require(Array(precomposed.utf8) != Array(decomposed.utf8), "premise: the two spellings differ in bytes")
        try #require(precomposed == decomposed, "premise: String equality, which the rail's suffix uses, treats them as one name")
        #expect(WorkstreamPicker.labels(for: Self.records([precomposed, decomposed])) == ["Caf\u{E9} #1", "Cafe\u{301} #2"], "two names that render identically were not distinguished")
    }

    /// **Rows A1/A2 through the production path.** The picker is fed
    /// `chooserWorkstreams(inWindow:)` (what both sheets pass), and its
    /// labels must equal the rail's section titles for the same window, so
    /// the sheet and the sidebar name a workstream the same way. Window A
    /// hosts "Alpha", "Beta", "Alpha"; window B hosts a third "Alpha",
    /// which appears in neither A's list nor A's numbering.
    ///
    /// Production edit that makes it fail: build `labels(for:)` with a
    /// suffix format of its own (" (2)") or suffix only the second
    /// occurrence (leaving the first bare, where the rail says " #1").
    @Test func thePickerLabelsAreTheRailsSectionTitles() throws {
        let workspace = try F.makeWorkspace()
        let alpha1 = try F.createWorkstream(workspace, "Alpha")
        let beta = try F.createWorkstream(workspace, "Beta")
        let alpha2 = try F.createWorkstream(workspace, "Alpha")
        let alphaElsewhere = try F.createWorkstream(workspace, "Alpha")
        let a = F.openWindow(workspace, hosting: [alpha1, beta, alpha2])
        _ = F.openWindow(workspace, hosting: [alphaElsewhere])

        let list = workspace.chooserWorkstreams(inWindow: a)
        try #require(list.map(\.id) == [alpha1, beta, alpha2], "premise: A's chooser list is its three hosted workstreams in registry order, without B's")
        let railTitles = workspace.railModel(inWindow: a).sections.map(\.title)
        try #require(railTitles == ["Alpha #1", "Beta", "Alpha #2"], "premise: the rail titles A's sections this way")

        #expect(WorkstreamPicker.labels(for: list) == railTitles, "the picker names A's workstreams differently from A's rail")
    }
}
