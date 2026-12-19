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

    /// A fixed id whose `uuidString` order follows `n` (1...9). Built with
    /// the non-optional `UUID(uuid:)` tuple initialiser, so a static fixture
    /// needs neither a force-unwrap nor `#require`.
    private static func fixedID(_ n: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, n))
    }

    // Ids are fixed so the id tie-break never decides a case that a path
    // step should decide: for the `project 2` / `PROJECT 2` pair (b, e) the
    // id order (b=2 before e=5) is opposite to the expected order (e first).
    private static let a = ProjectRecord(id: fixedID(1), folderPath: "/tmp/p/b", displayName: "Project 10")
    private static let b = ProjectRecord(id: fixedID(2), folderPath: "/tmp/p/d", displayName: "project 2")
    private static let c = ProjectRecord(id: fixedID(3), folderPath: "/tmp/p/a", displayName: "Zeta")
    private static let d = ProjectRecord(id: fixedID(4), folderPath: "/tmp/p/e", displayName: "alpha")
    private static let e = ProjectRecord(id: fixedID(5), folderPath: "/tmp/p/c", displayName: "PROJECT 2")

    private static func idsAreDistinct(_ records: [ProjectRecord]) -> Bool {
        Set(records.map(\.id)).count == records.count
    }

    /// Production mutation: `displayOrdered` keeps input order, sorts
    /// lexically (`Project 10` before `project 2`), sorts by path only, or
    /// drops `.caseInsensitive` from the name compare (then `project 2` and
    /// `PROJECT 2` no longer compare equal, so the name step orders the pair
    /// instead of the path step and `[.., b, e, ..]` replaces `[.., e, b, ..]`).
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
    /// missing, so equal names follow id order (`x2`, `x1`, `y`).
    @Test func identicalNamesFallBackToPathThenBytes() throws {
        let x1 = ProjectRecord(id: Self.fixedID(2), folderPath: "/tmp/X", displayName: "Same")
        let x2 = ProjectRecord(id: Self.fixedID(1), folderPath: "/tmp/x", displayName: "Same")
        let y = ProjectRecord(id: Self.fixedID(3), folderPath: "/tmp/a", displayName: "Same")
        try #require(Self.idsAreDistinct([x1, x2, y]), "premise: fixture ids are distinct")
        let expected = [y.id, x1.id, x2.id]
        #expect(ProjectRecord.displayOrdered([x2, x1, y], locale: Self.en).map(\.id) == expected)
        #expect(ProjectRecord.displayOrdered([x1, y, x2], locale: Self.en).map(\.id) == expected)
    }

    /// Production mutation: the bytewise `folderPath <` step (the one after
    /// the case-insensitive path step) is deleted. `/tmp/X` and `/tmp/x`
    /// tie case-insensitively; bytewise puts `X` (0x58) first, but the ids
    /// are opposite (`x` has the smaller id) and the input has `x` first,
    /// so the id step or input order would put `x` first.
    @Test func bytewisePathStepOrdersCaseVariantPaths() throws {
        let upper = ProjectRecord(id: Self.fixedID(2), folderPath: "/tmp/X", displayName: "Same")
        let lower = ProjectRecord(id: Self.fixedID(1), folderPath: "/tmp/x", displayName: "Same")
        try #require(Self.idsAreDistinct([upper, lower]), "premise: fixture ids are distinct")
        let ordered = ProjectRecord.displayOrdered([lower, upper], locale: Self.en)
        #expect(ordered.map(\.id) == [upper.id, lower.id])
    }

    /// Production mutation: the case-insensitive `byPath` step is deleted.
    /// Identical names, paths `/tmp/B` and `/tmp/a`: case-insensitive puts
    /// `a` first, bytewise puts `B` (0x42) first. The ids (`B` smaller) and
    /// the input (`B` first) both agree with the bytewise answer, so only
    /// the case-insensitive step yields `[a, B]`.
    @Test func caseInsensitivePathStepOrdersBeforeBytewise() throws {
        let upper = ProjectRecord(id: Self.fixedID(1), folderPath: "/tmp/B", displayName: "Same")
        let lower = ProjectRecord(id: Self.fixedID(2), folderPath: "/tmp/a", displayName: "Same")
        try #require(Self.idsAreDistinct([upper, lower]), "premise: fixture ids are distinct")
        let ordered = ProjectRecord.displayOrdered([upper, lower], locale: Self.en)
        #expect(ordered.map(\.id) == [lower.id, upper.id])
    }

    /// Production mutation: the final `id.uuidString <` step is deleted
    /// (identical name and path; the input has the larger id first, so
    /// the stable sort would keep that order).
    @Test func identicalNameAndPathFallBackToID() throws {
        let small = ProjectRecord(id: Self.fixedID(1), folderPath: "/tmp/same", displayName: "Same")
        let large = ProjectRecord(id: Self.fixedID(2), folderPath: "/tmp/same", displayName: "Same")
        try #require(Self.idsAreDistinct([small, large]), "premise: fixture ids are distinct")
        let ordered = ProjectRecord.displayOrdered([large, small], locale: Self.en)
        #expect(ordered.map(\.id) == [small.id, large.id])
    }

    /// Production mutation: the name step is deleted or reordered below
    /// the path step. Paths and ids both favour `Beta`; only the name
    /// step puts `alpha` first.
    @Test func nameStepOutranksPathAndID() throws {
        let alpha = ProjectRecord(id: Self.fixedID(2), folderPath: "/tmp/z", displayName: "alpha")
        let beta = ProjectRecord(id: Self.fixedID(1), folderPath: "/tmp/a", displayName: "Beta")
        try #require(Self.idsAreDistinct([alpha, beta]), "premise: fixture ids are distinct")
        let ordered = ProjectRecord.displayOrdered([beta, alpha], locale: Self.en)
        #expect(ordered.map(\.id) == [alpha.id, beta.id])
    }

    /// Production mutation: the name compare passes `locale: nil` instead
    /// of `locale`. Under `en_US` collation `\u{00C9}mile` sorts as `e`,
    /// between `alpha` and `Project 10`; a locale-less compare orders by
    /// code point, where U+00C9 (folded U+00E9) falls after `Z`. Observed:
    /// that mutation turned this test, and only this test, red on
    /// ck-macmini02 (2026-12-18).
    @Test func nameCompareHonoursTheLocaleArgument() throws {
        let zeta = ProjectRecord(id: Self.fixedID(1), folderPath: "/tmp/l/1", displayName: "Zeta")
        let ten = ProjectRecord(id: Self.fixedID(2), folderPath: "/tmp/l/2", displayName: "Project 10")
        let emile = ProjectRecord(id: Self.fixedID(3), folderPath: "/tmp/l/3", displayName: "\u{00C9}mile")
        let alpha = ProjectRecord(id: Self.fixedID(4), folderPath: "/tmp/l/4", displayName: "alpha")
        try #require(Self.idsAreDistinct([zeta, ten, emile, alpha]), "premise: fixture ids are distinct")
        let ordered = ProjectRecord.displayOrdered([zeta, ten, emile, alpha], locale: Self.en)
        #expect(ordered.map(\.id) == [alpha.id, emile.id, ten.id, zeta.id])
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
/// the New Pane sheet's project list scrolls a programmatic selection into
/// view.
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
    /// (stored order) or drops the sorted iteration. In the New Pane sheet
    /// the body reads the display order once (`let projects = ...`) and the
    /// list iterates the model's filtered view of it, so iterating
    /// `projectsInDisplayOrder` directly (which would ignore the filter), or
    /// dropping the body's single read, also fails.
    @Test func everyProjectListIteratesTheDisplayOrder() throws {
        let chooserSource = try Self.strippedSource(Self.chooserPath)
        try #require(chooserSource.contains("struct ProjectChooserSheet"), "positive control: the chooser source was not read")
        let windowSource = try Self.strippedSource(Self.windowPath)
        try #require(windowSource.contains("struct ProjectsWindowView"), "positive control: the window source was not read")
        let chooser = Self.squeezed(chooserSource)
        let window = Self.squeezed(windowSource)
        let chooserBody = try #require(ProjectsWindowScanTests.block(after: "var body: some View", in: chooserSource), "the chooser body could not be isolated")
        #expect(Self.squeezed(chooserBody.body).contains("letprojects=workspace.registry.projectsInDisplayOrder"))
        #expect(Self.count(of: "ForEach(model.visibleProjects(projects))", in: chooser) == 1)
        #expect(Self.count(of: Self.sorted, in: chooser) == 0)
        #expect(Self.storedOrderReads(in: chooser) == 0)
        #expect(Self.count(of: Self.sorted, in: window) == 1)
        #expect(Self.storedOrderReads(in: window) == 0)
    }

    /// Production mutation: the `ScrollViewReader` / `.onChange ... scrollTo`
    /// block in `projectList` is removed, keyed on the selection (so a click
    /// scrolls) or on the workstream instead of `model.scrollRequest`, loses
    /// `initial: true`, tags rows with `Optional(...)` (a `List` selection
    /// takes the non-optional id), or gains a `DispatchQueue` / `Task` hop.
    @Test func projectListScrollsTheSelectionOnProgrammaticChange() throws {
        let source = try Self.strippedSource(Self.chooserPath)
        try #require(source.contains("struct ProjectChooserSheet"), "positive control: the chooser source was not read")
        #expect(source.contains("func projectList("))
        let list = try #require(ProjectsWindowScanTests.block(after: "func projectList(", in: source), "the projectList body could not be isolated")
        let body = Self.squeezed(list.body)
        try #require(!body.isEmpty, "premise: the projectList body is empty")
        #expect(body.contains("ScrollViewReader{proxyin"))
        #expect(body.contains(".tag(project.id)"))
        #expect(!body.contains(".tag(Optional("))
        #expect(body.contains(".onChange(of:model.scrollRequest,initial:true)"))
        #expect(body.contains("guardletprojectID=model.selection?.projectIDelse{return}"))
        #expect(body.contains("proxy.scrollTo(projectID,anchor:.center)"))
        #expect(!body.contains(".onChange(of:model.selection"))
        #expect(!body.contains("DispatchQueue"))
        #expect(!body.contains("Task"))
        // The list carries its accessible name (plan step 4, item 5).
        #expect(body.contains(".accessibilityLabel(\"Projects\")"))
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
