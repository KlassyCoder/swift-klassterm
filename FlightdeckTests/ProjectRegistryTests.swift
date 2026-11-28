import Foundation
import Testing
@testable import Flightdeck

/// `ProjectRegistry`'s in-memory behaviour, driven through
/// `StubProjectRegistryStore` so no test here touches a real database -
/// `GRDBProjectRegistryStore` itself (the real GRDB read/save path) is
/// `FlightdeckSchemaTests`'s job, and the legacy JSON read path it migrates
/// from is `LegacyProjectRegistryFileTests`'s (F10, P2 review: this comment
/// used to name `JSONProjectRegistryStore`/`ProjectRegistryStoreTests`, both
/// deleted at P2 - the JSON store's write path is gone entirely, replaced by
/// GRDB). Every test still uses REAL directories on disk for `addProject`'s
/// existence/directory/readability checks and `rescanAvailability()`'s
/// filesystem probe, since those two methods take a real `FileManager` by
/// default and this suite never overrides it - only the persistence layer
/// is faked.
///
/// **No test in this suite forks `git`, as of T-3 and T-4 (2026-09-20
/// Flaky Suite Repair).** Both branch tests drove the real
/// `GitBranchProbe.probe` through twelve real subprocesses between them,
/// and both were among the five observed flakes: their reds read "expected
/// a branch, got nil", which is an inconclusive probe rather than a defect
/// in anything `ProjectRegistry` does. They now drive P-5's `branchProbe:`
/// seam through `ProbeRecorder`, so their failure rate is structurally
/// zero. `ProjectRegistry`'s own behaviour must not be hostage to a
/// subprocess; `GitBranchProbe`'s necessarily is, and that coverage lives
/// in `GitBranchProbeTests` (SP-F8, as restated by Amendment 1 A-3).
@MainActor
@Suite("ProjectRegistry")
struct ProjectRegistryTests {
    private func makeTempDirectory() -> URL {
        let url = TestScratch.root
            .appendingPathComponent("flightdeck-registry-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeLoadedRegistry() -> ProjectRegistry {
        let registry = ProjectRegistry(store: StubProjectRegistryStore())
        registry.load()
        return registry
    }

    /// P-5's seam (2026-09-20 Flaky Suite Repair): the registry's branch
    /// probing driven by whoever constructs it. Every branch test below
    /// uses this and forks no `git` at all.
    private func makeLoadedRegistry(probe: ProbeRecorder) -> ProjectRegistry {
        let registry = ProjectRegistry(store: StubProjectRegistryStore(), branchProbe: probe.probe)
        registry.load()
        return registry
    }

    private func repository(currentBranch: String?, defaultBranch: String? = nil) -> GitBranchProbe.Info {
        GitBranchProbe.Info(isRepository: true, currentBranch: currentBranch, defaultBranch: defaultBranch, probeFailed: false)
    }

    /// A POSITIVE "this folder exists and `git` confirms it is not a
    /// repository" answer - `probeFailed: false` is what makes it positive,
    /// and what makes it safe to clear a stale branch on.
    private let confirmedNotARepository = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)

    /// An INCONCLUSIVE answer: no `git` executable, a timeout, a spawn
    /// failure, or (after P-4) a signal-killed child. `isRepository` is
    /// `false` here too, which is the whole reason `probeFailed` exists.
    private let inconclusiveProbe = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: true)

    /// **F10 (P2 review): `load()` restores P1's contract of clearing
    /// `lastSaveError` on a successful load** - dropped during the P2 GRDB
    /// port, restored here. Falsifying edit: remove the `lastSaveError =
    /// nil` line from `load()`'s success branch - a save-failure banner from
    /// minutes earlier would then outlive the problem it reported, staying
    /// on screen after a `load()` that proves the store is readable again.
    @Test func loadClearsAStaleLastSaveErrorOnSuccess() {
        let store = StubProjectRegistryStore()
        let registry = ProjectRegistry(store: store)
        registry.load()
        store.saveError = StubStoreError("write refused")
        _ = registry.addProject(folderPath: makeTempDirectory().path, displayName: "Triggers a failed persist")
        #expect(registry.lastSaveError != nil) // setup: a save really failed first

        store.saveError = nil
        registry.load()

        #expect(registry.lastSaveError == nil)
    }

    /// Fails if `addProject`'s `if let existing = projects.first(where: ...)
    /// { return .success(existing) }` early return were deleted (a second
    /// call on the same canonical path would then append a SECOND record,
    /// and `registry.projects.count` would read 2), or if that branch were
    /// changed to overwrite the existing record's `displayName` from the
    /// duplicate call's argument (display-name duplicates are allowed, but
    /// only as labels on NEW records, never as a silent rename of an
    /// existing one).
    @Test func duplicatePathReturnsTheExistingRecordRatherThanCreatingASecondOne() throws {
        let dir = makeTempDirectory()
        let registry = makeLoadedRegistry()

        let first = registry.addProject(folderPath: dir.path, displayName: "First")
        guard case .success(let firstRecord) = first else {
            Issue.record("expected the first add to succeed, got \(first)")
            return
        }
        // Positive proof the first add really landed before the duplicate
        // is attempted.
        #expect(registry.projects.count == 1)

        let second = registry.addProject(folderPath: dir.path, displayName: "Second Label")
        guard case .success(let secondRecord) = second else {
            Issue.record("expected the duplicate add to succeed (returning the existing record), got \(second)")
            return
        }

        #expect(secondRecord.id == firstRecord.id)
        #expect(registry.projects.count == 1)
        let firstProject = try #require(registry.projects.first, "premise: exactly one project was recorded")
        #expect(firstProject.displayName == "First")
    }

    /// Fails if `addProject`'s `guard exists else { return .failure(.notFound) }`
    /// were dropped or weakened, e.g. changed to accept a nonexistent path
    /// and create a record for it anyway.
    @Test func nonExistentPathIsRejectedAndCreatesNoRecord() {
        let missing = TestScratch.root
            .appendingPathComponent("flightdeck-missing-\(UUID().uuidString)")
        let registry = makeLoadedRegistry()

        let result = registry.addProject(folderPath: missing.path, displayName: "Ghost")

        guard case .failure(let error) = result else {
            Issue.record("expected .failure(.notFound), got \(result)")
            return
        }
        #expect(error == .notFound)
        #expect(registry.projects.isEmpty)
    }

    /// Fails if `addProject` grew a git-repository check that rejects a
    /// plain, non-repo folder - the recovery matrix is explicit that this
    /// must be ACCEPTED ("Claude Code runs anywhere"), with `defaultBranch`
    /// simply staying `nil` rather than the add failing.
    @Test func nonRepoFolderIsAcceptedWithNoDefaultBranch() {
        let dir = makeTempDirectory()
        let registry = makeLoadedRegistry()

        let result = registry.addProject(folderPath: dir.path, displayName: "Plain Folder")

        guard case .success(let record) = result else {
            Issue.record("expected a plain, non-repo folder to be accepted, got \(result)")
            return
        }
        #expect(record.defaultBranch == nil)
        #expect(registry.projects.count == 1)
    }

    /// Fails if `record(id:)` stopped returning `nil` for a removed id -
    /// e.g. if it were changed to force-unwrap or crash, or if `remove(id:)`
    /// stopped actually removing the entry from `projects` (in which case
    /// `record(id:)` would keep finding it instead of returning `nil`).
    @Test func recordReturnsNilForARemovedRecordRatherThanThrowingOrCrashing() {
        let dir = makeTempDirectory()
        let registry = makeLoadedRegistry()
        guard case .success(let record) = registry.addProject(folderPath: dir.path, displayName: "Doomed") else {
            Issue.record("setup: addProject failed")
            return
        }
        // Positive proof the record really existed before removal.
        #expect(registry.record(id: record.id) != nil)

        registry.remove(id: record.id)

        #expect(registry.projects.isEmpty)
        #expect(registry.record(id: record.id) == nil)
    }

    /// Fails if `rename(id:to:)` stopped looking the record up by `id` (e.g.
    /// matched by `displayName` instead, which would silently do nothing
    /// here since the old name is only known to the caller), or if it
    /// mutated the record's `id` as a side effect of the rename.
    @Test func renamePropagatesByIdAndLeavesTheIdUnchanged() {
        let dir = makeTempDirectory()
        let registry = makeLoadedRegistry()
        guard case .success(let record) = registry.addProject(folderPath: dir.path, displayName: "Old Name") else {
            Issue.record("setup: addProject failed")
            return
        }
        // Positive proof of the starting name before the rename.
        #expect(registry.record(id: record.id)?.displayName == "Old Name")

        registry.rename(id: record.id, to: "New Name")

        #expect(registry.record(id: record.id)?.displayName == "New Name")
        #expect(registry.record(id: record.id)?.id == record.id)
    }

    /// Fails if `rescanAvailability()` stopped actually re-probing the
    /// filesystem (e.g. if it were changed to only run once at `load()` and
    /// never again), or if a missing folder's record were auto-removed
    /// instead of merely marked `.missing` (the recovery matrix's "NEVER
    /// auto-remove a row").
    @Test func availabilityMarksMissingOnDeletionAndClearsWhenTheFolderReappears() {
        let dir = makeTempDirectory()
        let registry = makeLoadedRegistry()
        guard case .success(let record) = registry.addProject(folderPath: dir.path, displayName: "Here Now") else {
            Issue.record("setup: addProject failed")
            return
        }
        // Positive proof: newly added, so optimistically available.
        #expect(registry.availability(for: record.id) == .available)

        try! FileManager.default.removeItem(at: dir)
        registry.rescanAvailability()

        #expect(registry.availability(for: record.id) == .missing)
        // Never auto-removed - the row survives a missing folder.
        #expect(registry.projects.count == 1)

        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        registry.rescanAvailability()

        #expect(registry.availability(for: record.id) == .available)
    }

    /// F8/L2: the test above calls `rescanAvailability()` DIRECTLY, so it
    /// reddens nothing if the `rescanAvailability()` calls L2 added inside
    /// `addProject`/`rename`/`remove` themselves were deleted - this test
    /// goes through a MUTATION (`rename`) instead, on a project OTHER than
    /// the one whose availability actually changed, so it only passes if a
    /// mutation really does rescan every project's availability, not just
    /// the one it directly touches.
    @Test func renameRescansAvailabilityForEveryProjectNotJustTheOneMutated() {
        let dirA = makeTempDirectory()
        let dirB = makeTempDirectory()
        let registry = makeLoadedRegistry()
        guard case .success(let recordA) = registry.addProject(folderPath: dirA.path, displayName: "A") else {
            Issue.record("setup: addProject A failed")
            return
        }
        guard case .success(let recordB) = registry.addProject(folderPath: dirB.path, displayName: "B") else {
            Issue.record("setup: addProject B failed")
            return
        }
        // Positive proof: A starts out available.
        #expect(registry.availability(for: recordA.id) == .available)

        // A's folder disappears out from under it. Nothing has re-probed
        // the filesystem yet, so `availability` is still stale until some
        // mutation (or an explicit rescan) triggers a fresh check.
        try! FileManager.default.removeItem(at: dirA)

        // Mutate B, never mentioning A at all.
        registry.rename(id: recordB.id, to: "B Renamed")

        #expect(registry.availability(for: recordA.id) == .missing)
    }

    // MARK: - P2 §0.5 fix: branch clearing (matrix row 29)

    /// **Falsifying edit: `refreshBranches()` reverting to the P1 shape
    /// `guard info.isRepository else { continue }`** (recorded as the
    /// original bug in this file's own header comment) - that never cleared
    /// a stale branch on ANY negative answer, repository-check-failed or
    /// not. This test proves the POSITIVE half: a folder that genuinely
    /// stops being a repository (a plain, git-confirmed "not a repository"
    /// answer, `probeFailed: false`) must have its stale `defaultBranch`
    /// cleared.
    ///
    /// **T-4, as amended by Amendment 1 A-2 (2026-09-20 Flaky Suite
    /// Repair): fully seam-driven, zero subprocesses.** This test used to
    /// fork six real `git` processes and was one of the observed flakes -
    /// not a bystander to it, a member of it. It failed reading `expected
    /// "main", got nil`, which is an inconclusive probe, not a wrong
    /// clearing decision. The plan's first answer was to keep it on real
    /// `git` and add a premise `#require` naming that cause; A-1 rejects
    /// that, because a premise `#require` still reds roughly one run in
    /// three and calling that a fix is not one. The real-binary coverage it
    /// carried moves down a layer to `GitBranchProbeTests`, where a
    /// subprocess is the subject rather than an accident of the fixture
    /// (SP-F8, as restated by A-3).
    ///
    /// The behaviour under test is entirely expressible through the seam:
    /// clear on a positive negative answer, and (the other half, `T-NEW-8`)
    /// do not clear on a probe failure.
    ///
    /// **RED by design at the stub**: `branchProbe` is stored and never
    /// read, so the injected answers are never asked for, the real probe
    /// runs against a plain temp folder, and `defaultBranch` stays `nil`
    /// through the positive half.
    @Test func refreshBranchesClearsDefaultBranchOnAPositiveNonRepositoryAnswer() async throws {
        let dir = makeTempDirectory()
        let probe = ProbeRecorder()
        let registry = makeLoadedRegistry(probe: probe)
        guard case .success(let record) = registry.addProject(folderPath: dir.path, displayName: "Was A Repo") else {
            Issue.record("setup: addProject failed")
            return
        }
        #expect(record.defaultBranch == nil) // setup: no branch yet

        // The folder is a repository on `main`.
        probe.answer(repository(currentBranch: "main", defaultBranch: "main"), for: record.folderPath)
        await registry.refreshBranches()
        // Positive proof: the probe really found a repository and set a
        // branch before the negative half of this test removes it. Without
        // this, "the branch is nil at the end" would be satisfied by a
        // branch that was never set.
        try #require(registry.record(id: record.id)?.defaultBranch == "main", "premise: the positive half set a branch to clear; it is \(registry.record(id: record.id)?.defaultBranch ?? "nil")")

        // The folder stops being a repository, and `git` says so
        // conclusively.
        probe.answer(confirmedNotARepository, for: record.folderPath)
        await registry.refreshBranches()

        #expect(registry.record(id: record.id)?.defaultBranch == nil, "a POSITIVE 'not a repository' answer must clear the stale branch")
        #expect(probe.pathsAsked == [record.folderPath, record.folderPath], "the registry asked about \(probe.pathsAsked) rather than about its one project, twice")
        #expect(probe.everyAnswerWasConclusive, "the recorder premise: no probe in this test was inconclusive, so the clearing decision was made on real answers")
    }

    /// **T-NEW-8, the other half of matrix row 29, and R-7/R-8's fix.** An
    /// INCONCLUSIVE probe (`probeFailed: true` - `git` missing, a timeout,
    /// a spawn failure, or a signal-killed child once P-4 lands) must leave
    /// an existing `defaultBranch` exactly as it was. `isRepository` is
    /// `false` in both this case and the positive one above, which is
    /// precisely why `probeFailed` had to exist: before it, a transient
    /// `git` hang blanked a perfectly correct branch.
    ///
    /// Asserted for BOTH mutations, because they are two functions with two
    /// copies of the same guard and a fix applied to one would leave the
    /// other wrong.
    ///
    /// **RED by design at the stub**, for the same reason as the row above:
    /// the injected probe is never consulted, so the premise that a branch
    /// exists to preserve is never established.
    ///
    /// Production edit that makes it fail: delete `guard !info.probeFailed
    /// else { continue }` from `refreshBranches()`, or `guard
    /// !info.probeFailed else { return }` from `refreshBranch(for:)`.
    @Test func anInconclusiveProbeNeverClearsAnExistingDefaultBranch() async throws {
        let dir = makeTempDirectory()
        let probe = ProbeRecorder()
        let registry = makeLoadedRegistry(probe: probe)
        guard case .success(let record) = registry.addProject(folderPath: dir.path, displayName: "A Repo") else {
            Issue.record("setup: addProject failed")
            return
        }

        probe.answer(repository(currentBranch: "main", defaultBranch: "main"), for: record.folderPath)
        await registry.refreshBranches()
        try #require(registry.record(id: record.id)?.defaultBranch == "main", "premise: there is a correct branch to preserve; it is \(registry.record(id: record.id)?.defaultBranch ?? "nil")")

        probe.answer(inconclusiveProbe, for: record.folderPath)

        await registry.refreshBranches()
        #expect(registry.record(id: record.id)?.defaultBranch == "main", "refreshBranches() cleared a correct branch on a probe that never reached a conclusion")

        await registry.refreshBranch(for: record.id)
        #expect(registry.record(id: record.id)?.defaultBranch == "main", "refreshBranch(for:) cleared a correct branch on a probe that never reached a conclusion")

        #expect(probe.pathsAsked.count == 3, "premise: all three refreshes really did probe; they made \(probe.pathsAsked.count) calls")
        #expect(!probe.everyAnswerWasConclusive, "premise: this test's whole subject is an inconclusive answer, and none was returned")
    }

    /// The other half of matrix row 29: `GitBranchProbe.Info.probeFailed ==
    /// true` (no `git` executable, a timeout, a spawn failure) must NOT
    /// clear a correct existing `defaultBranch` - only a POSITIVE
    /// "confirmed not a repository" answer may. Since `refreshBranches()`
    /// always goes through the real `GitBranchProbe.probe` (no injection
    /// seam), this is proven at the `GitBranchProbe.Info` level directly:
    /// a probe result with `probeFailed: true` and `isRepository: false`
    /// is exactly what a transient `git` hang produces, and this asserts
    /// that shape on its own terms - `refreshBranches()`'s `guard
    /// !info.probeFailed else { continue }` is what makes this test's
    /// premise (a probe failure existing at all, distinct from a genuine
    /// "not a repository" answer) meaningful; without `probeFailed`, the two
    /// were the SAME value and this distinction could not be expressed.
    @Test func probeFailedIsDistinguishableFromAGenuineNonRepositoryAnswer() {
        let confirmedNotARepo = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false)
        let transientFailure = GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: true)
        // Both report `isRepository == false` - the exact P1 confusion this
        // field exists to resolve - but only one is safe to clear a stale
        // branch on.
        #expect(confirmedNotARepo.isRepository == transientFailure.isRepository)
        #expect(confirmedNotARepo.probeFailed != transientFailure.probeFailed)
    }

    // MARK: - refreshBranch(for:) - the P1 bug's actual fix (§0.5)

    /// `refreshBranch(for:)` probes and updates exactly ONE project, without
    /// requiring every OTHER project to be probed too - the direct fix for
    /// "the most recently added project never gets a branch" (this file's
    /// header comment / P2 plan §0.5), with a SECOND, untouched project
    /// present to prove the call is scoped to the one id given.
    ///
    /// **T-3 (2026-09-20 Flaky Suite Repair): moved onto P-5's seam, and
    /// made strictly stronger in the process.** The property here is
    /// SCOPING, never "the real git binary works", and the six real `git`
    /// spawns it used to make were what put it among the five observed
    /// flakes - its red read `expected "feature", got nil`, which is an
    /// inconclusive probe rather than a scoping defect.
    ///
    /// The strengthening matters as much as the determinism. The old body
    /// inferred scoping from the untouched project's `defaultBranch`
    /// staying `nil` - which a probe that DID run against it and found
    /// nothing would produce equally well, so it could not tell "never
    /// asked" from "asked and got nothing". `pathsAsked` can.
    ///
    /// **RED by design at the stub**: `branchProbe` is stored and never
    /// read, so `pathsAsked` is empty and the target's branch stays `nil`.
    ///
    /// Production edit that makes it fail once implemented: have
    /// `refreshBranch(for:)` loop over `projects` the way
    /// `refreshBranches()` does - `pathsAsked` then holds two paths.
    @Test func refreshBranchForUpdatesOnlyTheTargetedProject() async throws {
        let repoDir = makeTempDirectory()
        let plainDir = makeTempDirectory()
        let probe = ProbeRecorder()
        let registry = makeLoadedRegistry(probe: probe)
        guard case .success(let repoRecord) = registry.addProject(folderPath: repoDir.path, displayName: "Repo") else {
            Issue.record("setup: addProject repo failed")
            return
        }
        guard case .success(let plainRecord) = registry.addProject(folderPath: plainDir.path, displayName: "Plain") else {
            Issue.record("setup: addProject plain failed")
            return
        }
        #expect(registry.record(id: repoRecord.id)?.defaultBranch == nil) // setup
        try #require(repoRecord.folderPath != plainRecord.folderPath, "premise: two genuinely distinct projects")

        probe.answer(repository(currentBranch: "feature"), for: repoRecord.folderPath)
        // The second project would answer too, if it were ever asked. That
        // it is not asked is the property.
        probe.answer(repository(currentBranch: "other"), for: plainRecord.folderPath)

        await registry.refreshBranch(for: repoRecord.id)

        #expect(registry.record(id: repoRecord.id)?.defaultBranch == "feature")
        #expect(registry.record(id: plainRecord.id)?.defaultBranch == nil, "the untouched project's branch changed")
        #expect(probe.pathsAsked == [repoRecord.folderPath], "refreshBranch(for:) probed \(probe.pathsAsked) rather than exactly the one project it was given")
        #expect(probe.everyAnswerWasConclusive, "the recorder premise: nothing in this test was answered inconclusively, so a wrong branch here is a scoping defect and not a probe failure")
    }

    // MARK: - Amendment 5 (slice D review), findings 1 and 2

    private static let diskFullText = "fixture: disk full"

    private func makeSeededRegistry(with projects: [ProjectRecord], store: StubProjectRegistryStore? = nil, branchProbe: ((String) async -> GitBranchProbe.Info)? = nil) -> (registry: ProjectRegistry, store: StubProjectRegistryStore) {
        let store = store ?? StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: projects))
        let registry = ProjectRegistry(store: store, branchProbe: branchProbe)
        registry.load()
        return (registry, store)
    }

    /// **Row R5-1b (Amendment 5, finding 1).** `addProject` under a failing
    /// save rolls the appended record and its availability entry back and
    /// returns `.failure(.saveFailed(<store error>))`, leaving
    /// `lastSaveError` set for the banner. Before the fix it returned
    /// `.success` for a record that existed in memory only and was gone at
    /// relaunch. Paired permit in the same body: with the save working
    /// again, the same folder registers.
    ///
    /// Production edit that makes this fail (mutation M-R5-1): no rollback
    /// in `addProject` (the record stays and `.success` is returned); or
    /// carrying `lastSaveError` instead of the store error.
    @Test func addProjectUnderAFailingSaveReturnsSaveFailedAndLeavesNoRecord() {
        let existing = ProjectRecord(folderPath: makeTempDirectory().path, displayName: "Existing")
        let (registry, store) = makeSeededRegistry(with: [existing])
        let folder = makeTempDirectory().path
        let idsBefore = registry.projects.map { $0.id }
        let availabilityKeysBefore = Set(registry.availability.keys)
        #expect(idsBefore == [existing.id], "fixture premise: one seeded project")
        store.saveError = StubStoreError(Self.diskFullText)

        let result = registry.addProject(folderPath: folder, displayName: "New")

        #expect(result == .failure(.saveFailed(Self.diskFullText)))
        let idsAfter = registry.projects.map { $0.id }
        #expect(idsAfter == idsBefore)
        #expect(Set(registry.availability.keys) == availabilityKeysBefore)
        #expect(registry.lastSaveError != nil)

        store.saveError = nil
        let permitted = registry.addProject(folderPath: folder, displayName: "New")
        guard case .success(let record) = permitted else {
            Issue.record("the permit: addProject with a working save returned \(permitted), not .success")
            return
        }
        #expect(registry.record(id: record.id)?.displayName == "New")
    }

    /// Race fixture 6.6: waits for a refresh to reach the suspending probe
    /// for `path`, or fails the test naming the premise.
    private func requireSuspended(_ probe: SuspendingBranchProbe, on path: String) async throws {
        let reached = await probe.waitUntilSuspended(on: path)
        try #require(reached, "fixture premise: the refresh never reached the probe for this folder")
    }

    /// **Row R5-2a (Amendment 5, finding 2, race fixture 6.6).** A project
    /// moves A to B, a refresh probes B and suspends; it moves B to C, a
    /// second refresh probes C and suspends. C resolves first (`c-main`),
    /// then B (`b-main`). The late B answer is for a folder the project no
    /// longer has, so it must not be written: memory and the last saved
    /// snapshot both keep `c-main`. Before the fix B's answer won.
    ///
    /// Production edit that makes this fail (mutation M-R5-2a, SOLO: async):
    /// dropping `refreshBranch(for:)`'s "folder unchanged since the probe
    /// started" guard.
    @Test func aProbeForAnOldFolderNeverWritesTheNewFoldersBranch() async throws {
        let project = ProjectRecord(folderPath: makeTempDirectory().path, displayName: "App")
        let b = makeTempDirectory().path
        let c = makeTempDirectory().path
        let probe = SuspendingBranchProbe()
        let (registry, store) = makeSeededRegistry(with: [project], branchProbe: probe.probe)

        try #require(registry.changeFolder(id: project.id, to: b) == .applied, "fixture premise: the move to B applied")
        let first = Task { await registry.refreshBranch(for: project.id) }
        try await requireSuspended(probe, on: b)
        try #require(registry.changeFolder(id: project.id, to: c) == .applied, "fixture premise: the move to C applied")
        let second = Task { await registry.refreshBranch(for: project.id) }
        try await requireSuspended(probe, on: c)

        try #require(probe.resume(c, with: repository(currentBranch: "c-main")), "fixture premise: C's probe was suspended")
        await second.value
        try #require(registry.record(id: project.id)?.defaultBranch == "c-main", "fixture premise: C's own answer was written")
        try #require(probe.resume(b, with: repository(currentBranch: "b-main")), "fixture premise: B's probe was still suspended")
        await first.value

        #expect(registry.record(id: project.id)?.defaultBranch == "c-main")
        #expect(store.snapshot.projects.first?.defaultBranch == "c-main")
    }

    /// **R5-2a's paired permit.** One move, one refresh, resolved for the
    /// folder the project still has: its answer IS written. Green before
    /// the fix by design; it is what stops the folder guard from being
    /// "never write after a move".
    ///
    /// Production edit that makes this fail: a guard comparing against the
    /// folder at load time rather than at probe start.
    @Test func aProbeForTheCurrentFolderStillWritesItsBranch() async throws {
        let project = ProjectRecord(folderPath: makeTempDirectory().path, displayName: "App")
        let b = makeTempDirectory().path
        let probe = SuspendingBranchProbe()
        let (registry, store) = makeSeededRegistry(with: [project], branchProbe: probe.probe)

        try #require(registry.changeFolder(id: project.id, to: b) == .applied, "fixture premise: the move to B applied")
        let refresh = Task { await registry.refreshBranch(for: project.id) }
        try await requireSuspended(probe, on: b)
        try #require(probe.resume(b, with: repository(currentBranch: "b-main")), "fixture premise: B's probe was suspended")
        await refresh.value

        #expect(registry.record(id: project.id)?.defaultBranch == "b-main")
        #expect(store.snapshot.projects.first?.defaultBranch == "b-main")
    }

    /// **Row R5-2d (Amendment 5, finding 2).** R5-2a's shape through
    /// `refreshBranches()`: the whole-registry refresh must apply the same
    /// "folder unchanged since the probe started" guard.
    ///
    /// Production edit that makes this fail (mutation M-R5-2c, SOLO:
    /// async): dropping the guard in `refreshBranches()`.
    @Test func refreshBranchesAlsoSkipsAMovedFolder() async throws {
        let project = ProjectRecord(folderPath: makeTempDirectory().path, displayName: "App")
        let b = makeTempDirectory().path
        let c = makeTempDirectory().path
        let probe = SuspendingBranchProbe()
        let (registry, store) = makeSeededRegistry(with: [project], branchProbe: probe.probe)

        try #require(registry.changeFolder(id: project.id, to: b) == .applied, "fixture premise: the move to B applied")
        let first = Task { await registry.refreshBranches() }
        try await requireSuspended(probe, on: b)
        try #require(registry.changeFolder(id: project.id, to: c) == .applied, "fixture premise: the move to C applied")
        let second = Task { await registry.refreshBranches() }
        try await requireSuspended(probe, on: c)

        try #require(probe.resume(c, with: repository(currentBranch: "c-main")), "fixture premise: C's probe was suspended")
        await second.value
        try #require(registry.record(id: project.id)?.defaultBranch == "c-main", "fixture premise: C's own answer was written")
        try #require(probe.resume(b, with: repository(currentBranch: "b-main")), "fixture premise: B's probe was still suspended")
        await first.value

        #expect(registry.record(id: project.id)?.defaultBranch == "c-main")
        #expect(store.snapshot.projects.first?.defaultBranch == "c-main")
    }

    /// **Row R5-2b (Amendment 5, finding 2).** A folder change clears the
    /// old folder's branch in the same save, so an inconclusive probe of the
    /// new folder leaves NO branch rather than a wrong one (row 29's
    /// "unknown beats wrong"). Before the fix `a-main` survived both the
    /// change and the failed probe.
    ///
    /// Production edit that makes this fail (mutation M-R5-2b): dropping
    /// the `defaultBranch = nil` from `changeFolder`.
    @Test func changingTheFolderClearsTheOldBranch() async throws {
        let project = ProjectRecord(folderPath: makeTempDirectory().path, displayName: "App", defaultBranch: "a-main")
        let recorder = ProbeRecorder(fallback: inconclusiveProbe)
        let (registry, store) = makeSeededRegistry(with: [project], branchProbe: recorder.probe)
        try #require(registry.record(id: project.id)?.defaultBranch == "a-main", "fixture premise: the seeded branch loaded")
        let b = makeTempDirectory().path

        #expect(registry.changeFolder(id: project.id, to: b) == .applied)
        #expect(registry.record(id: project.id)?.defaultBranch == nil)
        #expect(store.snapshot.projects.first?.defaultBranch == nil)

        await registry.refreshBranch(for: project.id)
        #expect(recorder.pathsAsked == [b], "the refresh did not probe the new folder, so the inconclusive answer was never exercised")
        #expect(registry.record(id: project.id)?.defaultBranch == nil)
    }

    /// **Row R5-2c (Amendment 5, finding 2).** A folder change whose save
    /// fails restores the folder AND the branch together. Green before the
    /// fix by construction (nothing clears the branch yet); it is what
    /// makes M-R5-2b's clear safe, since a clear without a matching
    /// rollback would leave the branch blank for a project that never
    /// moved.
    ///
    /// Production edit that makes this fail: clearing `defaultBranch` after
    /// the rollback snapshot is taken, or restoring only `folderPath`.
    @Test func aFailedFolderChangeRestoresTheBranchToo() {
        let folder = makeTempDirectory().path
        let project = ProjectRecord(folderPath: folder, displayName: "App", defaultBranch: "a-main")
        let (registry, store) = makeSeededRegistry(with: [project])
        store.saveError = StubStoreError(Self.diskFullText)

        let outcome = registry.changeFolder(id: project.id, to: makeTempDirectory().path)
        if case .saveFailed = outcome {
        } else {
            Issue.record("changeFolder under a failing save returned \(outcome), not .saveFailed")
        }
        #expect(registry.record(id: project.id)?.folderPath == folder)
        #expect(registry.record(id: project.id)?.defaultBranch == "a-main")
    }
}
