import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import Flightdeck

/// Pane Actions slice 7 (display profiles), plan section 2.7. Written by the
/// coordinator: the test-writer agent was stopped by the account's weekly
/// usage limit.
@MainActor
@Suite("Display profile resolution (Pane Actions slice 7)")
struct DisplayProfileResolverTests {
    private static func profile(_ name: String, _ font: String?, _ size: Double) -> DisplayProfileRecord {
        DisplayProfileRecord(name: name, fontName: font, fontSize: size)
    }

    /// **Row P1 / SP-P1.** Window, then project, then global, then the
    /// built-in font (system monospaced 12, today's font).
    ///
    /// Production edit that makes this fail: swap any two levels.
    @Test func resolutionOrderIsWindowProjectGlobalBuiltIn() {
        let window = Self.profile("W", "Menlo-Regular", 18)
        let project = Self.profile("P", "Courier", 14)
        let global = Self.profile("G", "Monaco", 10)
        #expect(DisplayProfileResolver.resolve(window: window, project: project, global: global) == ResolvedDisplayFont(fontName: "Menlo-Regular", size: 18, source: .window))
        #expect(DisplayProfileResolver.resolve(window: nil, project: project, global: global) == ResolvedDisplayFont(fontName: "Courier", size: 14, source: .project))
        #expect(DisplayProfileResolver.resolve(window: nil, project: nil, global: global) == ResolvedDisplayFont(fontName: "Monaco", size: 10, source: .global))
        #expect(DisplayProfileResolver.resolve(window: nil, project: nil, global: nil) == ResolvedDisplayFont(fontName: nil, size: 12, source: .builtIn))
    }

    /// **Row P10 / SP-P4.** A stored size outside 8...32 clamps into it, and
    /// NaN becomes 12; resolution applies the clamp.
    ///
    /// Production edit that makes this fail: widen or drop the clamp.
    @Test func outOfRangeSizesClampOnDecode() {
        #expect(DisplayProfileResolver.clampedSize(4) == 8)
        #expect(DisplayProfileResolver.clampedSize(40) == 32)
        #expect(DisplayProfileResolver.clampedSize(.nan) == 12)
        #expect(DisplayProfileResolver.clampedSize(13) == 13)
        let huge = DisplayProfileResolver.resolve(window: nil, project: nil, global: Self.profile("G", nil, 99))
        #expect(huge.size == 32)
    }

    /// **Row P7.** A font that is not installed falls back to the system
    /// monospaced font at the same size and says so; an installed one is
    /// used as named.
    ///
    /// Production edit that makes this fail: fall back to size 12, or fall
    /// back silently.
    @Test func aMissingFontFallsBackToSystemMonospacedAtTheSameSize() {
        let lookup: (String, CGFloat) -> NSFont? = { NSFont(name: $0, size: $1) }
        let missing = DisplayProfileResolver.makeFont(ResolvedDisplayFont(fontName: "NoSuchFont-Regular", size: 18, source: .global), lookup: lookup)
        let system18 = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        #expect(missing.fellBack)
        #expect(missing.font.fontName == system18.fontName)
        #expect(missing.font.pointSize == 18)

        let menlo = DisplayProfileResolver.makeFont(ResolvedDisplayFont(fontName: "Menlo-Regular", size: 15, source: .project), lookup: lookup)
        #expect(!menlo.fellBack)
        #expect(menlo.font.fontName == "Menlo-Regular")
        #expect(menlo.font.pointSize == 15)

        let builtIn = DisplayProfileResolver.makeFont(.builtIn, lookup: lookup)
        #expect(!builtIn.fellBack)
        #expect(builtIn.font.fontName == NSFont.monospacedSystemFont(ofSize: 12, weight: .regular).fontName)
        #expect(builtIn.font.pointSize == 12)
    }

    /// **Row P12.** The editor flags a font that is not fixed-pitch.
    ///
    /// Production edit that makes this fail: report every font as
    /// fixed-pitch.
    @Test func aNonFixedPitchFontIsFlagged() throws {
        let helvetica = try #require(NSFont(name: "Helvetica", size: 12), "premise: Helvetica is installed")
        let menlo = try #require(NSFont(name: "Menlo-Regular", size: 12), "premise: Menlo is installed")
        #expect(!DisplayProfileResolver.isFixedPitch(helvetica))
        #expect(DisplayProfileResolver.isFixedPitch(menlo))
        #expect(DisplayProfileResolver.isFixedPitch(NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)))
    }
}

@MainActor
@Suite("Display profile registry and storage (Pane Actions slice 7)")
struct DisplayProfileRegistryTests {
    private func openFresh() throws -> FlightdeckDatabase {
        let directory = TestScratch.root.appendingPathComponent("flightdeck-profile-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try FlightdeckDatabase.open(fileURL: directory.appendingPathComponent("flightdeck.sqlite"), legacyRegistryURL: nil)
    }

    private func projects(_ database: FlightdeckDatabase) -> ProjectRegistry {
        let registry = ProjectRegistry(store: GRDBProjectRegistryStore(queue: database.queue), isReadOnly: false, branchProbe: { _ in
            GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        })
        registry.load()
        return registry
    }

    private func makeFolder() throws -> String {
        let url = TestScratch.root.appendingPathComponent("flightdeck-profile-project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// The migration exists and a created profile round-trips through the
    /// store with its size clamped (row P10 at the edit).
    ///
    /// Production edit that makes this fail: skip `v8_display_profile`, or
    /// store the unclamped size.
    @Test func aCreatedProfileRoundTripsWithItsSizeClamped() throws {
        let database = try openFresh()
        let registry = DisplayProfileRegistry(store: GRDBDisplayProfileStore(queue: database.queue), isReadOnly: false)
        registry.load()
        guard case .success(let created) = registry.create(name: "Big", fontName: "Menlo-Regular", fontSize: 40) else {
            Issue.record("create was refused")
            return
        }
        let reloaded = DisplayProfileRegistry(store: GRDBDisplayProfileStore(queue: database.queue), isReadOnly: false)
        reloaded.load()
        let stored = try #require(reloaded.profile(id: created.id))
        #expect(stored.name == "Big")
        #expect(stored.fontName == "Menlo-Regular")
        #expect(stored.fontSize == 32)
    }

    /// **Row P3 / SP-P3, the delete half.** Deleting a profile removes its
    /// project and window assignments and clears the global reference, so
    /// every level falls through.
    ///
    /// Production edit that makes this fail: drop a cascade, or leave the
    /// global reference dangling.
    @Test func deletingAProfileFallsThroughEveryLevel() throws {
        let database = try openFresh()
        let projectRegistry = projects(database)
        guard case .success(let project) = projectRegistry.addProject(folderPath: try makeFolder(), displayName: "P") else {
            Issue.record("setup: could not add a project")
            return
        }
        let windowStore = GRDBWindowStore(queue: database.queue)
        let window = try windowStore.createWindow()

        let registry = DisplayProfileRegistry(store: GRDBDisplayProfileStore(queue: database.queue), isReadOnly: false)
        registry.load()
        guard case .success(let doomed) = registry.create(name: "Doomed", fontName: nil, fontSize: 14),
              case .success(let kept) = registry.create(name: "Kept", fontName: nil, fontSize: 16) else {
            Issue.record("setup: create was refused")
            return
        }
        #expect(registry.setGlobal(doomed.id) == nil)
        #expect(registry.setProject(project.id, to: doomed.id) == nil)
        #expect(registry.setWindow(window.id, to: doomed.id) == nil)
        try #require(registry.snapshot.globalProfileID == doomed.id, "premise: the assignments took")

        #expect(registry.delete(id: doomed.id) == nil)
        let reloaded = DisplayProfileRegistry(store: GRDBDisplayProfileStore(queue: database.queue), isReadOnly: false)
        reloaded.load()
        #expect(reloaded.snapshot.globalProfileID == nil)
        #expect(reloaded.snapshot.projectAssignments[project.id] == nil)
        #expect(reloaded.snapshot.windowAssignments[window.id] == nil)
        #expect(reloaded.profiles.map { $0.id } == [kept.id])
    }

    /// **Row P4.** Removing a project removes its assignment.
    /// **Row P5 / SP-P3, the rename half.** Renaming a project keeps it.
    ///
    /// Production edit that makes this fail: store the assignment on the
    /// project row; or a `.replace` project save that deletes and re-inserts.
    @Test func removingAProjectDropsItsAssignmentAndRenamingKeepsIt() throws {
        let database = try openFresh()
        let projectRegistry = projects(database)
        guard case .success(let renamed) = projectRegistry.addProject(folderPath: try makeFolder(), displayName: "Renamed"),
              case .success(let removed) = projectRegistry.addProject(folderPath: try makeFolder(), displayName: "Removed") else {
            Issue.record("setup: could not add projects")
            return
        }
        let registry = DisplayProfileRegistry(store: GRDBDisplayProfileStore(queue: database.queue), isReadOnly: false)
        registry.load()
        guard case .success(let profile) = registry.create(name: "Mine", fontName: nil, fontSize: 13) else {
            Issue.record("setup: create was refused")
            return
        }
        #expect(registry.setProject(renamed.id, to: profile.id) == nil)
        #expect(registry.setProject(removed.id, to: profile.id) == nil)

        projectRegistry.rename(id: renamed.id, to: "Renamed Again")
        projectRegistry.remove(id: removed.id)

        let reloaded = DisplayProfileRegistry(store: GRDBDisplayProfileStore(queue: database.queue), isReadOnly: false)
        reloaded.load()
        #expect(reloaded.snapshot.projectAssignments[renamed.id] == profile.id)
        #expect(reloaded.snapshot.projectAssignments[removed.id] == nil)
    }

    /// **Row P13.** A read-only registry refuses every edit.
    ///
    /// Production edit that makes this fail: drop the read-only guard.
    @Test func aReadOnlyProfileRegistryRefusesEdits() {
        let registry = DisplayProfileRegistry(store: InMemoryDisplayProfileStore(), isReadOnly: true)
        registry.load()
        guard case .failure(let refusal) = registry.create(name: "X", fontName: nil, fontSize: 12) else {
            Issue.record("a read-only registry created a profile")
            return
        }
        #expect(refusal == .readOnly)
        #expect(registry.setGlobal(nil) == .readOnly)
        #expect(registry.setProject(UUID(), to: nil) == .readOnly)
        #expect(registry.setWindow(WindowID(), to: nil) == .readOnly)

        let writable = DisplayProfileRegistry(store: InMemoryDisplayProfileStore(), isReadOnly: false)
        writable.load()
        guard case .success = writable.create(name: "X", fontName: nil, fontSize: 12) else {
            Issue.record("permit: a writable registry refused a create")
            return
        }
    }

    /// A blank name is refused (the editor always shows a name).
    ///
    /// Production edit that makes this fail: accept an empty name.
    @Test func aBlankProfileNameIsRefused() {
        let registry = DisplayProfileRegistry(store: InMemoryDisplayProfileStore(), isReadOnly: false)
        registry.load()
        guard case .failure(let refusal) = registry.create(name: "   ", fontName: nil, fontSize: 12) else {
            Issue.record("a blank name was accepted")
            return
        }
        #expect(refusal == .emptyName)
    }
}

@MainActor
@Suite("Display profiles on live panes (Pane Actions slice 7)")
struct DisplayProfilePaneTests {
    private typealias F = PerWindowWorkspaceFixture

    private func runningSession(size: NSSize = NSSize(width: 800, height: 600)) throws -> (PaneSession, FakeChildProcessPort, PaneContainerView) {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let session = PaneSession(identity: PaneIdentity(folderPath: TestScratch.root.path), port: fake, spawnPermitted: true, locator: try F.succeedingLocator())
        let container = PaneContainerView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        container.attach(session)
        container.setFrameSize(size)
        container.layoutSubtreeIfNeeded()
        try #require(session.state == .running, "premise: the session is running")
        return (session, fake, container)
    }

    /// **Row P8 / SP-P2.** Re-applying the font a pane already has changes
    /// nothing: the setter is skipped, so SwiftTerm's `softReset()` never
    /// clears application-cursor mode. The permit: a different font is
    /// applied.
    ///
    /// Production edit that makes this fail: remove the equality guard.
    @Test func reapplyingAnUnchangedProfileNeverSoftResetsTheTerminal() throws {
        let (session, _, _) = try runningSession()
        session.terminalView.feed(text: "\u{1b}[?1h")
        try #require(session.applicationCursorForTesting, "premise: application-cursor mode is on")

        let current = session.terminalView.font
        #expect(session.applyDisplayFont(current) == false)
        #expect(session.applicationCursorForTesting, "an unchanged font soft-reset the terminal")

        let menlo = try #require(NSFont(name: "Menlo-Regular", size: 16))
        #expect(session.applyDisplayFont(menlo) == true)
        let applied = session.appliedFontForTesting
        #expect(applied.name == "Menlo-Regular")
        #expect(applied.size == 16)
    }

    /// **Row P9.** A live font change re-grids the terminal and reaches the
    /// PTY: a bigger font in the same frame gives fewer columns, and a new
    /// window size is sent.
    ///
    /// Production edit that makes this fail: set the font without letting
    /// SwiftTerm re-grid (for example, assigning a stored property that is
    /// not the terminal view's font).
    @Test func aLiveFontChangeReassertsTheWindowSize() throws {
        let (session, fake, _) = try runningSession()
        let before = try #require(fake.windowSizes.last, "premise: a window size was sent at spawn")
        let big = try #require(NSFont(name: "Menlo-Regular", size: 24))
        #expect(session.applyDisplayFont(big))
        let after = try #require(fake.windowSizes.last)
        #expect(fake.windowSizes.count >= 2)
        #expect(after.ws_col < before.ws_col)
    }

    /// **Row P11 / SP-P4.** At 32 pt in the smallest window the app allows
    /// (720x420, less the 200 pt rail and the header), the grid stays above
    /// SwiftTerm's 2x1 floor.
    ///
    /// Production edit that makes this fail: raise the size cap past what
    /// the minimum window can hold.
    @Test func theLargestSizeInTheSmallestWindowStaysAboveTheGridFloor() throws {
        let (session, fake, _) = try runningSession(size: NSSize(width: 520, height: 368))
        let largest = NSFont.monospacedSystemFont(ofSize: CGFloat(DisplayProfileRecord.sizeRange.upperBound), weight: .regular)
        #expect(session.applyDisplayFont(largest))
        let size = try #require(fake.windowSizes.last)
        #expect(size.ws_col >= 2)
        #expect(size.ws_row >= 1)
    }

    /// **Row P14.** A new pane is constructed with its resolved font, so no
    /// font change (and no soft reset) happens after it starts.
    ///
    /// Production edit that makes this fail: open with the built-in font
    /// and rely on a later re-apply.
    @Test func openPanePassesTheResolvedFontAtConstruction() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        F.openWindow(workspace, hosting: [a], key: true)
        guard case .success(let profile) = workspace.displayProfiles.create(name: "Menlo 16", fontName: "Menlo-Regular", fontSize: 16) else {
            Issue.record("setup: create was refused")
            return
        }
        #expect(workspace.displayProfiles.setGlobal(profile.id) == nil)
        let session = try F.openRunningPane(workspace, "p", in: a)
        let applied = session.appliedFontForTesting
        #expect(applied.name == "Menlo-Regular")
        #expect(applied.size == 16)
    }

    /// **Rows P2 and P15.** A pane whose workstream no window hosts keeps
    /// its last font (no soft reset of a TUI nobody can see); hosting it in
    /// a window with its own override re-applies that window's profile.
    ///
    /// Production edit that makes this fail: resolve unhosted panes (to the
    /// global profile); or skip the re-apply when hosting changes.
    @Test func anUnhostedPaneKeepsItsLastFontAndAMoveReappliesTheNewWindowsProfile() throws {
        let workspace = try F.makeWorkspace()
        let a = try F.createWorkstream(workspace, "A")
        let w1 = F.openWindow(workspace, hosting: [a], key: true)
        let w2 = F.openWindow(workspace, hosting: [])
        guard case .success(let small) = workspace.displayProfiles.create(name: "Small", fontName: "Menlo-Regular", fontSize: 13),
              case .success(let large) = workspace.displayProfiles.create(name: "Large", fontName: "Menlo-Regular", fontSize: 19),
              case .success(let global) = workspace.displayProfiles.create(name: "Global", fontName: "Menlo-Regular", fontSize: 22) else {
            Issue.record("setup: create was refused")
            return
        }
        workspace.setDisplayProfile(inWindow: w1, to: small.id)
        workspace.setDisplayProfile(inWindow: w2, to: large.id)
        let session = try F.openRunningPane(workspace, "p", in: a)
        #expect(session.appliedFontForTesting.size == 13)
        #expect(workspace.displayProfileID(inWindow: w1) == small.id)

        workspace.windows.host(workstream: a, in: w2)
        #expect(session.appliedFontForTesting.size == 19, "a move did not re-apply the new window's profile")

        workspace.windows.host(workstream: a, in: nil)
        #expect(workspace.displayProfiles.setGlobal(global.id) == nil)
        workspace.reapplyDisplayProfiles()
        #expect(session.appliedFontForTesting.size == 19, "an unhosted pane was re-resolved")
        #expect(workspace.resolvedDisplayFont(for: session).size == 22, "premise: resolution itself sees the global profile")
    }

    /// **Row P6.** A window's override stays with its slot: close the
    /// window, claim a window again, and the same slot comes back with its
    /// override.
    ///
    /// Production edit that makes this fail: clear the assignment when a
    /// window closes.
    @Test func aClaimedWindowSlotKeepsItsOverride() throws {
        let workspace = try F.makeWorkspace()
        let window = workspace.windows.claimWindow()
        guard case .success(let profile) = workspace.displayProfiles.create(name: "Slot", fontName: nil, fontSize: 15) else {
            Issue.record("setup: create was refused")
            return
        }
        workspace.setDisplayProfile(inWindow: window, to: profile.id)
        workspace.windows.closeWindow(window)
        let reclaimed = workspace.windows.claimWindow()
        try #require(reclaimed == window, "premise: the closed slot is claimed again")
        #expect(workspace.displayProfileID(inWindow: reclaimed) == profile.id)
    }
}
