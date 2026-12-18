import Foundation
import Testing
@testable import KlassTerm

/// Pins `ProjectRecord.displayOrdered(_:locale:)` and
/// `ProjectRegistry.projectsInDisplayOrder`: the order every project list a
/// person reads uses. Expected orders are literal id lists; none is computed
/// by the function under test.
@Suite("Project display order")
struct ProjectDisplayOrderTests {
    private static let en = Locale(identifier: "en_US")

    private static let a = ProjectRecord(folderPath: "/tmp/p/b", displayName: "Project 10")
    private static let b = ProjectRecord(folderPath: "/tmp/p/d", displayName: "project 2")
    private static let c = ProjectRecord(folderPath: "/tmp/p/a", displayName: "Zeta")
    private static let d = ProjectRecord(folderPath: "/tmp/p/e", displayName: "alpha")
    private static let e = ProjectRecord(folderPath: "/tmp/p/c", displayName: "PROJECT 2")

    private static func idsAreDistinct(_ records: [ProjectRecord]) -> Bool {
        Set(records.map(\.id)).count == records.count
    }

    /// Production mutation: `displayOrdered` keeps input order, sorts
    /// lexically (`Project 10` before `project 2`), compares case-sensitively
    /// (`PROJECT`/`Project` before `alpha`), or sorts by path only.
    @Test func sortsByNameIgnoringCaseAndComparingNumbers() throws {
        let all = [Self.a, Self.b, Self.c, Self.d, Self.e]
        try #require(Self.idsAreDistinct(all), "premise: fixture ids are distinct")
        let ordered = ProjectRecord.displayOrdered(all, locale: Self.en)
        #expect(ordered.map(\.id) == [Self.d.id, Self.e.id, Self.b.id, Self.a.id, Self.c.id])
    }

    /// Production mutation: the tie between `project 2` and `PROJECT 2`
    /// falls back to input order (stable sort) instead of `folderPath`.
    @Test func orderIsIndependentOfStoredOrder() throws {
        let forward = [Self.e, Self.c, Self.a, Self.d, Self.b]
        let reverse = [Self.b, Self.d, Self.a, Self.c, Self.e]
        try #require(Self.idsAreDistinct(forward), "premise: fixture ids are distinct")
        try #require(Set(forward.map(\.id)) == Set(reverse.map(\.id)), "premise: both inputs hold the same records")
        let expected = [Self.d.id, Self.e.id, Self.b.id, Self.a.id, Self.c.id]
        #expect(ProjectRecord.displayOrdered(forward, locale: Self.en).map(\.id) == expected)
        #expect(ProjectRecord.displayOrdered(reverse, locale: Self.en).map(\.id) == expected)
    }

    /// Production mutation: `.numeric` is dropped from the compare options,
    /// so `Build 10` sorts before `Build 9`.
    @Test func numericRunsCompareAsNumbers() throws {
        let ten = ProjectRecord(folderPath: "/tmp/n/1", displayName: "Build 10")
        let one = ProjectRecord(folderPath: "/tmp/n/2", displayName: "build 1")
        let nine = ProjectRecord(folderPath: "/tmp/n/3", displayName: "Build 9")
        try #require(Self.idsAreDistinct([ten, one, nine]), "premise: fixture ids are distinct")
        let ordered = ProjectRecord.displayOrdered([ten, one, nine], locale: Self.en)
        #expect(ordered.map(\.displayName) == ["build 1", "Build 9", "Build 10"])
    }

    /// Production mutation: the `folderPath` or bytewise tie-break is
    /// missing, so equal names follow input order.
    @Test func identicalNamesFallBackToPathThenBytes() throws {
        let x1 = ProjectRecord(folderPath: "/tmp/X", displayName: "Same")
        let x2 = ProjectRecord(folderPath: "/tmp/x", displayName: "Same")
        let y = ProjectRecord(folderPath: "/tmp/a", displayName: "Same")
        try #require(Self.idsAreDistinct([x1, x2, y]), "premise: fixture ids are distinct")
        let expected = [y.id, x1.id, x2.id]
        #expect(ProjectRecord.displayOrdered([x2, x1, y], locale: Self.en).map(\.id) == expected)
        #expect(ProjectRecord.displayOrdered([x1, y, x2], locale: Self.en).map(\.id) == expected)
    }

    /// Characterisation row, green against a stub: empty input stays empty.
    /// Production mutation: `displayOrdered` returns a non-empty list for
    /// empty input.
    @Test func emptyInputIsEmpty() {
        #expect(ProjectRecord.displayOrdered([], locale: Self.en).isEmpty)
    }

    /// Production mutation: `projectsInDisplayOrder` returns stored order,
    /// or sorts `projects` in place so the stored order changes.
    @MainActor
    @Test func registryDisplayOrderLeavesStoredOrderUnchanged() throws {
        let stored = [Self.c, Self.a, Self.d]
        try #require(Self.idsAreDistinct(stored), "premise: fixture ids are distinct")
        let registry = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: stored)))
        registry.load()
        try #require(registry.projects.map(\.id) == [Self.c.id, Self.a.id, Self.d.id], "premise: stored order loaded")
        #expect(registry.projectsInDisplayOrder.map(\.id) == [Self.d.id, Self.a.id, Self.c.id])
        #expect(registry.projects.map(\.id) == [Self.c.id, Self.a.id, Self.d.id])
    }
}

/// Source scans pinning that the views iterate the display order and that
/// the targeted picker scrolls the selected project into view.
@Suite("Project display order wiring")
struct ProjectDisplayOrderWiringScanTests {
    private static let chooserPath = "UI/ProjectChooserSheet.swift"
    private static let windowPath = "UI/ProjectsWindowView.swift"
    static let sorted = "ForEach(workspace.registry.projectsInDisplayOrder)"
    static let storedPrefix = "ForEach(workspace.registry.projects"

    private static var klasstermDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KlassTermTests/
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("KlassTerm", isDirectory: true)
    }

    private static func strippedSource(_ relativePath: String) throws -> String {
        let url = klasstermDirectory.appendingPathComponent(relativePath)
        try #require(FileManager.default.fileExists(atPath: url.path), "the file does not exist under KlassTerm/")
        let stripped = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        try #require(!stripped.isEmpty, "scan premise: the scanned source file is empty")
        return stripped
    }

    /// All whitespace removed, so spellings compare independent of layout.
    static func squeezed(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    static func count(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// `ForEach(workspace.registry.projects` reads that are not the sorted
    /// property (the sorted spelling shares the prefix).
    static func storedOrderReads(in squeezedSource: String) -> Int {
        count(of: storedPrefix, in: squeezedSource) - count(of: storedPrefix + "InDisplayOrder", in: squeezedSource)
    }

    /// Production mutation: a view keeps `ForEach(workspace.registry.projects)`
    /// (stored order) or drops one of the sorted iterations.
    @Test func everyProjectListIteratesTheDisplayOrder() throws {
        let chooserSource = try Self.strippedSource(Self.chooserPath)
        try #require(chooserSource.contains("struct ProjectChooserSheet"), "positive control: the chooser source was not read")
        let windowSource = try Self.strippedSource(Self.windowPath)
        try #require(windowSource.contains("struct ProjectsWindowView"), "positive control: the window source was not read")
        let chooser = Self.squeezed(chooserSource)
        let window = Self.squeezed(windowSource)
        #expect(Self.count(of: Self.sorted, in: chooser) == 2)
        #expect(Self.storedOrderReads(in: chooser) == 0)
        #expect(Self.count(of: Self.sorted, in: window) == 1)
        #expect(Self.storedOrderReads(in: window) == 0)
    }

    /// Production mutation: the `ScrollViewReader` / `.onChange ... scrollTo`
    /// block is removed, keyed on other state, loses `initial: true`, has
    /// `.tag` before `.id`, or gains a `DispatchQueue` / `Task` hop.
    @Test func targetedPickerScrollsTheSelectedProjectOnWorkstreamChange() throws {
        let source = try Self.strippedSource(Self.chooserPath)
        try #require(source.contains("struct ProjectChooserSheet"), "positive control: the chooser source was not read")
        let picker = try #require(ProjectsWindowScanTests.block(after: "func projectPicker(", in: source), "the projectPicker body could not be isolated")
        let body = Self.squeezed(picker.body)
        try #require(!body.isEmpty, "premise: the projectPicker body is empty")
        #expect(body.contains("ScrollViewReader{proxyin"))
        #expect(body.contains(".id(project.id).tag(Optional(project.id))"))
        #expect(body.contains(".onChange(of:selectedWorkstreamID,initial:true)"))
        #expect(body.contains("guardletprojectID=currentProject?.idelse{return}"))
        #expect(body.contains("proxy.scrollTo(projectID,anchor:.center)"))
        #expect(!body.contains("DispatchQueue"))
        #expect(!body.contains("Task"))
        // Positive controls: the radio group spellings are kept.
        #expect(body.contains(".pickerStyle(.radioGroup)"))
        #expect(body.contains(".accessibilityLabel(\"Project\")"))
    }

    /// Guards the matcher itself, not production: trailing junk after the
    /// sorted property must not count as the sorted spelling, and a chained
    /// stored-order read must count as stored. Fails only if the helpers
    /// above are edited.
    @Test func matcherRejectsTrailingJunkAndCountsStoredChains() {
        let junk = Self.squeezed("ForEach(workspace.registry.projectsInDisplayOrderX) { p in }")
        #expect(Self.count(of: Self.sorted, in: junk) == 0)
        let chained = Self.squeezed("ForEach(workspace.registry.projects.filter { $0.isOpen }) { p in }")
        #expect(Self.storedOrderReads(in: chained) == 1)
        let plain = Self.squeezed("ForEach(workspace.registry.projects) { p in }")
        #expect(Self.storedOrderReads(in: plain) == 1)
        let good = Self.squeezed("ForEach(workspace.registry.projectsInDisplayOrder) { p in }")
        #expect(Self.count(of: Self.sorted, in: good) == 1)
        #expect(Self.storedOrderReads(in: good) == 0)
    }
}
