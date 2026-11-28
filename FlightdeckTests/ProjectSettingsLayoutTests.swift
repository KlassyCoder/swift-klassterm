import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flightdeck

/// Hosts the actual sheet and measures native AppKit controls. SwiftUI virtual
/// accessibility content is not reliably exposed by this offscreen host; body
/// semantics, footer placement, keyboard focus and VoiceOver remain manual.
/// The offscreen native hierarchy exposes the selector, text fields, scrollers
/// and outline list, but no Secure toggle bridge (zero NSButton/NSSwitch
/// candidates). Secure add-toggle behavior requires real GUI evidence; it is
/// not automated coverage in this suite.
/// No copied production layout, selection seam or private SwiftUI class names.
@MainActor
@Suite("Project settings rendered layout (B1)", .serialized)
struct ProjectSettingsLayoutTests {
    private static let titles = ["General", "Environment", "Display", "MCP Servers"]
    private static let minimumSize = NSSize(width: 640, height: 560)
    private static let textPadding: CGFloat = 8
    private static let roundingTolerance: CGFloat = 1

    @MainActor
    private final class Rig {
        let defaultsFixture: DefaultsFixture
        let folder: URL
        let projectID: UUID
        let projectStore: StubProjectRegistryStore
        let projects: ProjectRegistry
        let environmentStore: FakeEnvironmentVariableStore
        let secureStore: FakeSecureValueStore
        let environment: EnvironmentRegistry
        let display: DisplayProfileRegistry
        let mcp: MCPServerRegistry
        let workstreams: WorkstreamRegistry

        init(readOnly: Bool = false) throws {
            defaultsFixture = try DefaultsFixture()
            folder = TestScratch.root.appendingPathComponent("project-settings-layout-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let record = ProjectRecord(folderPath: folder.path, displayName: "Layout fixture project")
            projectID = record.id
            projectStore = StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(
                schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: [record]
            ))
            projects = ProjectRegistry(store: projectStore, isReadOnly: readOnly)
            environmentStore = FakeEnvironmentVariableStore()
            secureStore = FakeSecureValueStore()
            environment = EnvironmentRegistry(store: environmentStore, secureStore: secureStore, isReadOnly: false, sweepPermitted: false)
            display = DisplayProfileRegistry(store: InMemoryDisplayProfileStore(), isReadOnly: readOnly)
            mcp = MCPServerRegistry(store: FakeMCPServerStore(), secureStore: FakeSecureValueStore(), isReadOnly: false)
            workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
            projects.load()
            environment.load()
            display.load()
            mcp.load()
            workstreams.load()
        }

        func makeModel() -> ProjectSettingsModel {
            ProjectSettingsModel(
                projectID: projectID, projects: projects,
                services: ProjectSettingsServices(
                    environment: environment, displayProfiles: display, mcpServers: mcp,
                    workstreams: workstreams, affectedRunningPaneCount: { _, _ in 0 },
                    affectedRunningMCPPaneIDs: { _ in [] }
                ),
                rename: { [projects] in projects.rename(id: $0, to: $1) },
                changeFolder: { [projects] in projects.changeFolder(id: $0, to: $1) }
            )
        }
    }

    @MainActor
    private final class DefaultsFixture {
        let suiteName = "ProjectSettingsLayoutTests.\(UUID().uuidString)"
        let defaults: UserDefaults

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suiteName))
        }

        deinit {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
    }

    @MainActor
    private final class Sheet {
        let rig: Rig
        let model: ProjectSettingsModel
        let window: NSWindow
        let host: NSHostingView<AnyView>

        init(rig: Rig, size: NSSize = ProjectSettingsLayoutTests.minimumSize) {
            self.rig = rig
            model = rig.makeModel()
            host = NSHostingView(rootView: AnyView(ProjectSettingsView(model: model).defaultAppStorage(rig.defaultsFixture.defaults)))
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setContentSize(size)
            host.frame = NSRect(origin: .zero, size: size)
        }

        func resize(_ size: NSSize) async throws {
            window.setContentSize(size)
            host.frame = NSRect(origin: .zero, size: size)
            try await settle()
        }

        func settle() async throws {
            // Yield the main actor so observation and deferred AppKit layout
            // can advance without pumping a nested run loop.
            for _ in 0..<3 {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            host.layoutSubtreeIfNeeded()
        }

        var nodes: [any NSAccessibilityProtocol] { ProjectSettingsLayoutTests.accessibilityNodes(in: host) }
        var views: [NSView] { ProjectSettingsLayoutTests.descendants(of: host) }

        func nativeSelector() throws -> NSSegmentedControl {
            let controls = views.compactMap { $0 as? NSSegmentedControl }.filter { $0.segmentCount == 4 }
            try #require(controls.count == 1, "R1 rendered selector count=\(controls.count), expected one four-segment control; native views=\(views.map { String(describing: type(of: $0)) }); AX=\(ProjectSettingsLayoutTests.describe(nodes))")
            return try #require(controls.first)
        }

        func navigate(to index: Int) async throws {
            try #require((0..<4).contains(index))
            let control = try nativeSelector()
            try #require(control.isEnabled, "native navigation disabled")
            try #require(control.isEnabled(forSegment: index), "destination segment disabled")
            let title = ProjectSettingsLayoutTests.titles[index]
            _ = try #require(ProjectSettingsLayoutTests.segmentNodes(in: control).first(where: { $0.accessibilityLabel() == title }), "no native AX segment for \(title)")
            let action = try #require(control.action, "native navigation has no action for \(title)")
            // AX children supply labels and geometry, but refuse press in the
            // test host. Dispatch the rendered control's native binding action.
            control.selectedSegment = index
            try #require(control.sendAction(action, to: control.target), "native action refused for \(title)")
            try await settle()
            #expect(control.selectedSegment == index, "selectedSegment=\(control.selectedSegment), expected \(index)")
        }

        func generalField(value: String = "Layout fixture project") throws -> NSTextField {
            let fields = views.compactMap { $0 as? NSTextField }.filter {
                $0.stringValue == value && ($0.isEditable || !$0.isEnabled)
            }
            try #require(fields.count == 1, "General fixture must identify exactly one native name field")
            return try #require(fields.first, "actual native General field missing value \(value); fields=\(views.compactMap { $0 as? NSTextField }.map { "\($0.stringValue) [\($0.placeholderString ?? "")] enabled=\($0.isEnabled)" })")
        }

        func environmentFields() throws -> (name: NSTextField, value: NSTextField) {
            let fields = views.compactMap { $0 as? NSTextField }
            let name = try #require(fields.first { $0.placeholderString == "Name" && $0.isEditable })
            let value = try #require(fields.first { $0.placeholderString == "Value" && $0.isEditable })
            try #require(name.isEnabled && !name.isHiddenOrHasHiddenAncestor, "Environment name input inactive")
            try #require(value.isEnabled && !value.isHiddenOrHasHiddenAncestor, "Environment value input inactive")
            return (name, value)
        }

        func existingEnvironmentRowField() throws -> NSTextField {
            let fields = views.compactMap { $0 as? NSTextField }
            let names = fields.filter { $0.placeholderString == "Name" && $0.isEditable }
            try #require(names.count == 1, "fixture requires one native add-name field")
            let name = try #require(names.first)
            let nameRect = name.convert(name.bounds, to: host)
            // The single seeded List row is above the add row. Identify its
            // Value editor independently of its current draft text by its
            // separate native row, excluding the Value beside add-name.
            let candidates = fields.filter {
                guard $0.placeholderString == "Value", $0.isEditable else { return false }
                let rect = $0.convert($0.bounds, to: host)
                return abs(rect.midY - nameRect.midY) > max(rect.height, nameRect.height)
            }
            try #require(candidates.count == 1, "seeded plain row has no unique native editor outside the add row; fields=\(fields.map { "\($0.stringValue) [\($0.placeholderString ?? "")] rect=\($0.convert($0.bounds, to: host))" })")
            return try #require(candidates.first)
        }

        /// Dispatch the native text-change callback used by SwiftUI's field
        /// binding. This changes no model or private SwiftUI state directly.
        func enter(_ text: String, in field: NSTextField) async throws {
            try #require(field.isEditable && field.isEnabled && !field.isHiddenOrHasHiddenAncestor)
            let delegate = try #require(field.delegate, "native field has no editing delegate")
            field.stringValue = text
            delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            try await settle()
            #expect(field.stringValue == text)
        }
    }

    private struct Region {
        let title: String
        let rect: NSRect
    }

    private struct Measurement {
        let host: NSRect
        let selector: NSRect
        let font: NSFont
        let regions: [Region]
        let nativeFrame: NSRect

        var diagnostic: String {
            "font=\(font.fontName) \(font.pointSize)pt, host=\(host), selectorAX=\(selector), nativeFrame=\(nativeFrame), regions=\(regions.map { "\($0.title):\($0.rect)" })"
        }
    }

    private static func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private static func accessibilityNodes(in root: Any) -> [any NSAccessibilityProtocol] {
        var found: [any NSAccessibilityProtocol] = []
        var seen: Set<ObjectIdentifier> = []
        func visit(_ object: Any, depth: Int) {
            guard depth < 40, let node = object as? any NSAccessibilityProtocol else { return }
            guard seen.insert(ObjectIdentifier(node as AnyObject)).inserted else { return }
            found.append(node)
            for child in node.accessibilityChildren() ?? [] { visit(child, depth: depth + 1) }
        }
        visit(root, depth: 0)
        // SwiftUI can expose virtual AX children beneath a native view which
        // its hosting AX group omits. Visit the real hierarchy as well.
        if let view = root as? NSView {
            for child in descendants(of: view) { visit(child, depth: 0) }
        }
        return found
    }

    private static func strings(of node: any NSAccessibilityProtocol) -> [String] {
        [node.accessibilityLabel(), node.accessibilityTitle(), node.accessibilityValue() as? String].compactMap { $0 }
    }

    private static func describe(_ nodes: [any NSAccessibilityProtocol]) -> String {
        nodes.prefix(60).map { "\($0.accessibilityRole()?.rawValue ?? "?") \(strings(of: $0)) \($0.accessibilityFrame())" }.joined(separator: "; ")
    }

    private static func segmentNodes(in control: NSSegmentedControl) -> [any NSAccessibilityProtocol] {
        accessibilityNodes(in: control).filter {
            ($0.accessibilityRole() == .radioButton || $0.accessibilityRole() == .button)
                && $0.accessibilityLabel() != nil
        }
    }

    private static func measurement(of control: NSSegmentedControl, in host: NSView, window: NSWindow) -> Measurement {
        func inHost(_ rect: NSRect) -> NSRect { host.convert(window.convertFromScreen(rect), from: nil) }
        let regions = segmentNodes(in: control).map {
            Region(title: $0.accessibilityLabel() ?? "", rect: inHost($0.accessibilityFrame()))
        }
        return Measurement(
            host: host.bounds, selector: inHost(control.accessibilityFrame()),
            font: control.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize(for: control.controlSize)),
            regions: regions, nativeFrame: control.convert(control.bounds, to: host)
        )
    }

    /// The identical predicate judges production and BOTH native controls.
    /// AX supplies actual segment frames even when width(forSegment:) == 0.
    /// No inferred nominal widths, screenshots, or absent-candidate success.
    private static func readabilityFailures(_ value: Measurement?) -> [String] {
        guard let value else { return ["no selector candidate"] }
        func positiveFinite(_ rect: NSRect) -> Bool {
            [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height].allSatisfy { $0.isFinite }
                && rect.width > 0 && rect.height > 0
        }
        func contains(_ outer: NSRect, _ inner: NSRect) -> Bool {
            outer.insetBy(dx: -roundingTolerance, dy: -roundingTolerance).contains(inner)
        }
        var failures: [String] = []
        if !positiveFinite(value.host) { failures.append("host has no finite positive bounds") }
        if !positiveFinite(value.selector) { failures.append("selector has no finite positive bounds") }
        if !contains(value.host, value.selector) { failures.append("selector outside host") }
        if value.regions.map(\.title) != titles { failures.append("expected exactly four ordered full titles, got \(value.regions.map(\.title))") }
        for (index, region) in value.regions.enumerated() {
            if !positiveFinite(region.rect) { failures.append("\(region.title) has no finite positive hit region") }
            if !contains(value.selector, region.rect) { failures.append("\(region.title) outside selector") }
            if !contains(value.host, region.rect) { failures.append("\(region.title) outside host") }
            let textWidth = ceil((region.title as NSString).size(withAttributes: [.font: value.font]).width)
            if region.rect.width + roundingTolerance < textWidth + 2 * textPadding {
                failures.append("\(region.title) width \(region.rect.width) < measured text \(textWidth) + 16pt padding")
            }
            for previous in value.regions.prefix(index) {
                let intersection = previous.rect.intersection(region.rect)
                if !intersection.isNull && intersection.width > roundingTolerance && intersection.height > roundingTolerance {
                    failures.append("\(previous.title) and \(region.title) hit regions overlap")
                }
            }
        }
        return failures
    }

    /// Mandatory host preflight, run before every production measurement.
    /// Good and 24pt controls differ only in their actual allotted width.
    private func validateOracle() throws {
        let size = Self.minimumSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(origin: .zero, size: size))
        window.contentView = host
        func control(width: CGFloat, y: CGFloat) -> NSSegmentedControl {
            let control = NSSegmentedControl(labels: Self.titles, trackingMode: .selectOne, target: nil, action: nil)
            control.font = NSFont.systemFont(ofSize: 13)
            control.frame = NSRect(x: 16, y: y, width: width, height: 28)
            control.selectedSegment = 0
            host.addSubview(control)
            return control
        }
        let good = control(width: 608, y: 400)
        let bad = control(width: 24, y: 300)
        host.layoutSubtreeIfNeeded()
        let goodValue = Self.measurement(of: good, in: host, window: window)
        let badValue = Self.measurement(of: bad, in: host, window: window)
        let goodFailures = Self.readabilityFailures(goodValue)
        try #require(goodFailures.isEmpty, "PREFLIGHT INVALID: known-good native control fails \(goodFailures); \(goodValue.diagnostic); AX=\(Self.describe(Self.accessibilityNodes(in: good)))")
        try #require(!Self.readabilityFailures(badValue).isEmpty, "PREFLIGHT INVALID: 24pt control passes the same predicate; \(badValue.diagnostic)")

        // Once-per-preflight fixture mutations prove each vacuity guard.
        #expect(!Self.readabilityFailures(nil).isEmpty, "missing candidate passed")
        let zeroHost = Measurement(host: .zero, selector: goodValue.selector, font: goodValue.font, regions: goodValue.regions, nativeFrame: goodValue.nativeFrame)
        #expect(!Self.readabilityFailures(zeroHost).isEmpty, "zero-size host passed")
        good.setLabel("", forSegment: 2)
        let missingTitle = Self.measurement(of: good, in: host, window: window)
        #expect(!Self.readabilityFailures(missingTitle).isEmpty, "missing rendered title passed")
    }

    private func makeSheet(readOnly: Bool = false) async throws -> Sheet {
        try validateOracle()
        let sheet = Sheet(rig: try Rig(readOnly: readOnly))
        try await sheet.settle()
        try #require(sheet.host.bounds.size == Self.minimumSize, "fixture did not retain literal 640x560 content bounds")
        let field = try sheet.generalField()
        try #require((field.isEditable || readOnly) && !field.isHiddenOrHasHiddenAncestor, "PREFLIGHT INVALID: native General field is not presented")
        try #require(field.isEnabled == !readOnly, "PREFLIGHT INVALID: native General field has unexpected read-only state")
        return sheet
    }

    private func assertReadable(_ sheet: Sheet) throws {
        let selector = try sheet.nativeSelector()
        let value = Self.measurement(of: selector, in: sheet.host, window: sheet.window)
        #expect(Self.readabilityFailures(value).isEmpty, "R1/R2 unreadable rendered selector: \(Self.readabilityFailures(value)); \(value.diagnostic)")
    }

    private func assertInsideHost(_ view: NSView, sheet: Sheet) {
        let rect = view.convert(view.bounds, to: sheet.host)
        #expect(rect.width > 0 && rect.height > 0)
        #expect(sheet.host.bounds.insetBy(dx: -1, dy: -1).contains(rect), "native control outside host: \(rect), host=\(sheet.host.bounds)")
    }

    private func assertNoEnvironmentWrites(_ rig: Rig) {
        #expect(rig.environmentStore.insertCount == 0)
        #expect(rig.environmentStore.updateCount == 0)
        #expect(rig.environmentStore.deleteCount == 0)
        #expect(rig.secureStore.writeCount == 0)
        #expect(rig.secureStore.deleteCount == 0)
    }

    @Test func nativeControlsValidateTheRenderedOracle() throws { try validateOracle() }

    /// R1: old TabView is the red stub. A missing selector fails only after
    /// known-good, narrow and invalid-fixture controls have separated and a
    /// real General text field has established the hosted production body.
    @Test func minimumPresentationShowsFourReadableSectionsAndGeneral() async throws {
        let sheet = try await makeSheet()
        try assertReadable(sheet)
        #expect(try sheet.nativeSelector().selectedSegment == 0)
        assertInsideHost(try sheet.generalField(), sheet: sheet)
    }

    /// R2: literal dimensions, including return to the minimum.
    @Test func resizingAndReturningKeepsSelectorAndGeneralInside() async throws {
        let sheet = try await makeSheet()
        for size in [NSSize(width: 800, height: 640), Self.minimumSize] {
            try await sheet.resize(size)
            #expect(sheet.host.bounds.size == size)
            try assertReadable(sheet)
            assertInsideHost(try sheet.generalField(), sheet: sheet)
        }
    }

    /// Native action and selection for all four destinations; native General
    /// and Environment inputs also prove those two rendered switch branches.
    /// Display/MCP content semantics and inactive virtual AX remain manual.
    @Test func pressingSegmentsChangesNativeSelectionAndPresentsNativeForms() async throws {
        let sheet = try await makeSheet()
        for index in [1, 2, 3, 0] {
            try await sheet.navigate(to: index)
            if index == 1 { _ = try sheet.environmentFields() }
            if index == 0 { assertInsideHost(try sheet.generalField(), sheet: sheet) }
        }
    }

    @Test func generalDraftSurvivesNavigationWithoutWritingTheStore() async throws {
        let sheet = try await makeSheet()
        let initialSaveCount = sheet.rig.projectStore.saveCallCount
        let draft = "A distinct uncommitted layout draft"
        let field = try sheet.generalField()
        try await sheet.enter(draft, in: field)
        // Proves that native editing reached the binding before navigation.
        try #require(sheet.model.nameDraft == draft)
        for index in [1, 2, 3, 0] { try await sheet.navigate(to: index) }
        try #require(sheet.views.contains { $0 === field }, "General native field was replaced")
        #expect(field.stringValue == draft)
        #expect(sheet.model.hasUnsavedName)
        #expect(sheet.rig.projects.record(id: sheet.rig.projectID)?.displayName == "Layout fixture project")
        #expect(sheet.rig.projectStore.saveCallCount == initialSaveCount)
    }

    /// Environment owns local @State. Recreating it on every switch must fail
    /// this round trip even though the externally owned General model survives.
    @Test func environmentDraftSurvivesAndInactiveNativeInputsCannotEdit() async throws {
        let sheet = try await makeSheet()
        try await sheet.navigate(to: 1)
        let fields = try sheet.environmentFields()
        try await sheet.enter("LAYOUT_UNSAVED_VARIABLE", in: fields.name)
        try await sheet.enter("Unsaved environment draft", in: fields.value)
        for index in [2, 3, 0] {
            try await sheet.navigate(to: index)
            let inactive = sheet.views.compactMap { $0 as? NSTextField }.filter {
                $0.placeholderString == "Name" || $0.placeholderString == "Value"
            }
            for field in inactive {
                #expect(field.isHiddenOrHasHiddenAncestor || !field.isEnabled, "inactive Environment field remains editable")
            }
        }
        try await sheet.navigate(to: 1)
        let restored = try sheet.environmentFields()
        #expect(restored.name.stringValue == "LAYOUT_UNSAVED_VARIABLE")
        #expect(restored.value.stringValue == "Unsaved environment draft")
        #expect(sheet.rig.environment.variables.isEmpty)
        assertNoEnvironmentWrites(sheet.rig)
    }

    @Test func existingPlainEnvironmentRowDraftSurvivesNavigationWithoutWriting() async throws {
        try validateOracle()
        let rig = try Rig()
        let record = EnvironmentVariableRecord(projectId: rig.projectID, name: "LAYOUT_EXISTING_ROW", value: "Seeded existing plain value", isSecure: false)
        rig.environmentStore.seed(record)
        rig.environment.load()
        let sheet = Sheet(rig: rig)
        try await sheet.settle()
        _ = try sheet.generalField()
        try await sheet.navigate(to: 1)
        let field = try sheet.existingEnvironmentRowField()
        try #require(field.stringValue == record.value, "native row did not expose independently seeded plain value")
        try #require(!(field is NSSecureTextField))
        try await sheet.enter("Unsubmitted existing row draft", in: field)
        try #require(field.stringValue == "Unsubmitted existing row draft")
        for index in [2, 0] { try await sheet.navigate(to: index) }
        try await sheet.navigate(to: 1)
        // Re-identify by native row geometry, never the expected draft value.
        // A recreated editor therefore fails by its actual reset value.
        let restored = try sheet.existingEnvironmentRowField()
        #expect(restored.isEnabled && restored.isEditable && !restored.isHiddenOrHasHiddenAncestor)
        #expect(restored.stringValue == "Unsubmitted existing row draft")
        #expect(rig.environment.variables == [record])
        #expect(rig.environmentStore.rows == [record])
        assertNoEnvironmentWrites(rig)
    }

    @Test func liveRenameKeepsNonGeneralSelectionAndUpdatesRegistry() async throws {
        let sheet = try await makeSheet()
        try await sheet.navigate(to: 2)
        let initialSaveCount = sheet.rig.projectStore.saveCallCount
        let renamed = "Externally renamed layout fixture"
        try #require(sheet.rig.projects.rename(id: sheet.rig.projectID, to: renamed) == .applied)
        try await sheet.settle()
        #expect(try sheet.nativeSelector().selectedSegment == 2)
        #expect(sheet.rig.projects.record(id: sheet.rig.projectID)?.displayName == renamed)
        #expect(sheet.model.project?.displayName == renamed)
        #expect(sheet.rig.projectStore.saveCallCount == initialSaveCount + 1)
        // The header's virtual text is manual; native navigation must remain
        // operable in this same live presentation after the external change.
        try await sheet.navigate(to: 1)
        _ = try sheet.environmentFields()
    }

    @Test func liveDeletionRemovesPreviouslyProvenNativeNavigationAndEditors() async throws {
        let sheet = try await makeSheet()
        _ = try sheet.nativeSelector()
        let general = try sheet.generalField()
        try #require(general.isEditable && general.isEnabled)
        try await sheet.navigate(to: 1)
        let environment = try sheet.environmentFields()
        try await sheet.enter("LAYOUT_DELETE_DRAFT", in: environment.name)
        try #require(environment.name.stringValue == "LAYOUT_DELETE_DRAFT")
        try #require(sheet.rig.projects.remove(id: sheet.rig.projectID) == .applied)
        try await sheet.settle()
        #expect(sheet.model.isProjectDeleted)
        #expect(sheet.rig.projects.record(id: sheet.rig.projectID) == nil)
        #expect(sheet.views.compactMap { $0 as? NSSegmentedControl }.isEmpty)
        #expect(sheet.views.compactMap { $0 as? NSTextField }.filter { $0.isEditable }.isEmpty,
                "deleted project still exposes native editors")
        assertNoEnvironmentWrites(sheet.rig)
    }

    @Test func readOnlyGeneralStillPermitsNativeSectionNavigation() async throws {
        let sheet = try await makeSheet(readOnly: true)
        #expect(try !sheet.generalField().isEnabled)
        for index in [1, 2, 3, 0] { try await sheet.navigate(to: index) }
        #expect(try !sheet.generalField().isEnabled)
    }

    @Test func freshPresentationStartsAtGeneralWithoutWritingGlobalSettings() async throws {
        let rig = try Rig()
        let defaults = rig.defaultsFixture.defaults
        let before = SettingsTab.displayProfiles.rawValue
        defaults.set(before, forKey: SettingsTab.storageKey)
        let first = Sheet(rig: rig)
        try await first.settle()
        #expect(try first.nativeSelector().selectedSegment == 0)
        #expect(try first.generalField().stringValue == "Layout fixture project")
        try await first.navigate(to: 3)
        #expect(defaults.object(forKey: SettingsTab.storageKey) as? String == before)
        let reopened = Sheet(rig: first.rig)
        try await reopened.settle()
        #expect(try reopened.nativeSelector().selectedSegment == 0)
        #expect(try reopened.generalField().stringValue == "Layout fixture project")
        #expect(defaults.object(forKey: SettingsTab.storageKey) as? String == before)
    }
}
