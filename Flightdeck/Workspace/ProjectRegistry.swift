import Foundation
import Observation
import os

/// What `addProject` refuses, named specifically so a caller's UI can show
/// the right message rather than a generic failure.
enum ProjectAddError: Error, Equatable {
    /// The path does not exist at all.
    case notFound
    /// The path exists but is a file, not a directory.
    case notADirectory
    /// The path exists and is a directory, but is not readable by this
    /// process.
    case unreadable
    /// Amendment 5, finding 1: the record could not be saved, so it was
    /// rolled back. Carries the store error's description.
    case saveFailed(String)
}

/// Workstream Close and Project Manager, slice D (plan section 5.4): what a
/// project mutation did. Every refusal leaves memory equal to disk
/// (property SP-9), and `saveFailed` means memory was rolled back.
enum ProjectMutationOutcome: Equatable {
    case applied
    case refusedReadOnly
    case refusedNotFound
    case refusedEmptyName
    case refusedFolder(ProjectAddError, path: String)
    case refusedAlreadyRegistered(existingDisplayName: String)
    case refusedWorktreeFolder(branch: String)
    /// Amendment 5, finding 3: the TARGET folder is a live worktree's.
    case refusedTargetIsWorktree(branch: String)
    case saveFailed(String)

    /// The user-facing sentence for this outcome, `nil` for `applied`.
    /// Literals pinned by `ProjectManagementTests.theOutcomeMessageLiterals`
    /// (plan section 5.4's table) - any wording change there must change
    /// this, never the other way around.
    var message: String? {
        switch self {
        case .applied:
            return nil
        case .refusedReadOnly:
            return "Flightdeck's database is read-only; projects cannot be changed right now."
        case .refusedNotFound:
            return "That project no longer exists."
        case .refusedEmptyName:
            return "A project name cannot be empty."
        case .refusedFolder(let error, let path):
            switch error {
            case .notFound:
                return "\(path) does not exist."
            case .notADirectory:
                return "\(path) is not a folder."
            case .unreadable:
                return "\(path) is not readable."
            case .saveFailed(let reason):
                return "\(path) could not be saved: \(reason)"
            }
        case .refusedAlreadyRegistered(let existingDisplayName):
            return "That folder is already registered as \u{201C}\(existingDisplayName)\u{201D}."
        case .refusedWorktreeFolder(let branch):
            return "This project is the worktree for branch \(branch). Move a worktree with git, not here."
        case .refusedTargetIsWorktree(let branch):
            return "That folder is the worktree for branch \(branch). Open it from Manage Worktrees, or register it with Add Folder\u{2026}"
        case .saveFailed(let reason):
            return "The change could not be saved: \(reason)"
        }
    }
}

/// The in-memory project list plus every recovery behaviour the P1 plan's
/// recovery matrix names for it: quarantine-on-corrupt, refuse-on-newer-
/// schema, never-auto-remove-a-missing-record, foreign-write detection.
///
/// `@MainActor @Observable`: every call site is UI-adjacent
/// (`ProjectChooserSheet`, `PaneRailView`'s missing-folder badge,
/// `PaneWorkspace.bootstrap()`), and `@Observable` is what lets those views
/// react to `projects`/`availability`/`loadFailure` changing without a
/// separate notification mechanism.
@MainActor
@Observable
final class ProjectRegistry {
    private(set) var projects: [ProjectRecord] = []

    /// Derived, never persisted (recovery matrix: "a stored 'missing' flag
    /// survives a reboot that fixed the mount and needs its own clearer" -
    /// deriving it sidesteps that clearer entirely). Absent keys read as
    /// `.available` by convention (`availability(for:)` below), matching a
    /// record that has never been rescanned yet.
    private(set) var availability: [UUID: ProjectAvailability] = [:]

    /// Set by `load()` on any of the three failure paths; `nil` on a clean
    /// load. Distinct from `lastSaveError`: this is about reading the file,
    /// that is about writing it.
    private(set) var loadFailure: String?

    /// P2: seeded from `FlightdeckDatabase.isReadOnly` at construction
    /// (`PaneWorkspace.init`), in addition to still being set by `load()`'s
    /// own fail-closed catch below - the same "can only become MORE
    /// restrictive, never less" contract `WorkstreamRegistry.isReadOnly`
    /// documents. A database superseded by a newer schema, or degraded to an
    /// in-memory fallback, must refuse every write from the moment this
    /// registry exists, not just after its first `load()` happens to notice
    /// a problem.
    private(set) var isReadOnly: Bool

    /// Set whenever a `persist()` call fails (permissions, full disk, a
    /// locked database past `Configuration.busyMode`'s timeout, ...).
    /// In-memory state stands regardless; this is surfaced as a persistent
    /// banner and retried on the next mutation, never treated as fatal.
    private(set) var lastSaveError: String?

    private let store: any ProjectRegistryStore
    private let fileManager: FileManager

    /// `store` has no default here even though a trivial default would
    /// compile: `PaneWorkspace` is the only production caller and always
    /// passes one explicitly, so a default would exist purely to be
    /// silently unused - see CLAUDE.md's isolation note on default argument
    /// expressions for why a MainActor-isolated default here would also be
    /// a trap waiting for a future type that isn't `nonisolated`.
    ///
    /// `isReadOnly` IS a safe plain-value default (a `Bool` literal is not a
    /// MainActor-isolated construction, unlike `store`), matching
    /// `PaneWorkspace.quitDrainDuration`'s own precedent for why a plain
    /// value type can default directly while a constructed object cannot.
    /// **P-5 (2026-09-20 Flaky Suite Repair).** Consulted by `resolvedBranchProbe(folderPath:)`,
    /// which `refreshBranches()` and `refreshBranch(for:)` call in place of
    /// a direct `GitBranchProbe.probe(folderPath:)` call, so the registry's
    /// branch probing can be driven by whoever constructs it - and so
    /// `PaneWorkspace`'s own `branchProbe`/`gitPathResolver` become the
    /// app's single git-resolution story (`PaneWorkspace.init` passes its
    /// own `branchProbe` through here).
    private let branchProbe: ((String) async -> GitBranchProbe.Info)?

    init(
        store: any ProjectRegistryStore,
        fileManager: FileManager = .default,
        isReadOnly: Bool = false,
        branchProbe: ((String) async -> GitBranchProbe.Info)? = nil
    ) {
        self.store = store
        self.fileManager = fileManager
        self.isReadOnly = isReadOnly
        self.branchProbe = branchProbe
    }

    // MARK: - Load

    /// Idempotent to call more than once (a manual "reload" affordance would
    /// just call this again). Every failure path leaves `projects` in a
    /// well-defined, non-crashing state.
    ///
    /// F10 (P2 review): a successful load also clears `lastSaveError` - P1's
    /// contract, dropped during the P2 port and restored here. `loadFailure`
    /// and `lastSaveError` are about two different failures (reading versus
    /// writing), but a fresh, successful `load()` is good evidence that
    /// whatever previously made writes fail (a lock, a transient I/O error)
    /// has cleared too, and there is no OTHER path that ever clears a stale
    /// `lastSaveError` - without this, a banner about a save failure from
    /// three minutes ago could outlive the problem it was reporting.
    ///
    /// P2: simplified to one catch-all, fail-closed path.
    /// The specific JSON-store failure shapes (`.corrupt`, `.newerSchema`,
    /// `.unreadable`) this used to distinguish are now resolved one layer
    /// up, at `FlightdeckDatabase.open(...)`, BEFORE this registry ever gets
    /// a `GRDBProjectRegistryStore` to call `load()` on - `isReadOnly`'s
    /// constructor parameter is what carries a superseded-schema or
    /// degraded-to-in-memory database's read-only-ness into this registry
    /// from that point. What this `catch` guards against now is a LATER
    /// failure: a lock-timeout past `Configuration.busyMode`, a transient
    /// I/O error, or anything else GRDB itself might throw on read.
    func load() {
        do {
            projects = try store.load().projects
            loadFailure = nil
            lastSaveError = nil
        } catch {
            projects = []
            isReadOnly = true
            loadFailure = "Could not read the project registry: \(error). Refusing to write until this is resolved, to avoid overwriting data we cannot read."
            Log.registry.error("ProjectRegistry: load failed: \(String(describing: error), privacy: .public)")
        }
        rescanAvailability()
    }

    // MARK: - Mutations

    /// Rejects a nonexistent, non-directory, or unreadable path before ever
    /// creating a record - "folder picked that does not exist / is a file /
    /// unreadable" in the recovery matrix. A duplicate add of an
    /// already-canonicalised path returns the EXISTING record rather than
    /// creating a second one; display-name duplicates are allowed since
    /// names are labels, not keys.
    @discardableResult
    func addProject(folderPath: String, displayName: String) -> Result<ProjectRecord, ProjectAddError> {
        let canonicalPath = URL(fileURLWithPath: folderPath).standardizedFileURL.path

        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: canonicalPath, isDirectory: &isDirectory)
        guard exists else { return .failure(.notFound) }
        guard isDirectory.boolValue else { return .failure(.notADirectory) }
        guard fileManager.isReadableFile(atPath: canonicalPath) else { return .failure(.unreadable) }

        if let existing = projects.first(where: { $0.folderPath == canonicalPath }) {
            return .success(existing)
        }

        let previousProjects = projects
        let previousAvailability = availability
        let record = ProjectRecord(folderPath: canonicalPath, displayName: displayName)
        projects.append(record)
        availability[record.id] = .available
        // Amendment 5, finding 1: a failed save is rolled back rather than
        // left standing in memory only - before this fix, a create whose
        // save failed reported `.success` for a record that was gone at
        // the next relaunch (SP-9 violation), and every caller of this
        // (the Projects window, `ProjectChooserSheet.addFolder`,
        // `createWorktreePane` step e) built on that false `.success`.
        if let reason = persist() {
            projects = previousProjects
            availability = previousAvailability
            return .failure(.saveFailed(reason))
        }
        // Matches `rescanAvailability()`'s own doc comment ("after every
        // mutation via `persist()`'s callers above") - previously only
        // true in prose. Redundant with the direct `.available` set above
        // for THIS record (its existence was just confirmed), but keeps
        // every other project's availability current too, the same as a
        // `didBecomeActive` rescan would.
        rescanAvailability()
        return .success(record)
    }

    /// A rename is a label change only - `record(id:)` continues to resolve
    /// by `id`, never by name, so nothing keyed on this project is disturbed.
    /// Refuses a missing id (`.refusedNotFound`) rather than doing nothing
    /// silently; the caller (`PaneWorkspace.renameProject`) is responsible
    /// for also renaming any matching panes' rows and live sessions.
    ///
    /// D1's fix: refuses on read-only or an empty/whitespace name BEFORE
    /// mutating memory (property SP-9), and rolls memory back to its
    /// pre-mutation snapshot when the save itself fails - before this slice,
    /// both mutated memory first and let `persist()` fail silently, so a
    /// read-only or failed-save rename reverted at the next relaunch with
    /// no indication anything had gone wrong (defect D1).
    @discardableResult
    func rename(id: UUID, to newDisplayName: String) -> ProjectMutationOutcome {
        guard !isReadOnly else {
            lastSaveError = ProjectMutationOutcome.refusedReadOnly.message
            return .refusedReadOnly
        }
        let trimmed = newDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .refusedEmptyName }
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return .refusedNotFound }

        let previous = projects
        projects[index].displayName = trimmed
        if let reason = persist() {
            projects = previous
            return .saveFailed(reason)
        }
        rescanAvailability()
        return .applied
    }

    /// Removes a project record. **Never called automatically** - a missing
    /// folder is reported via `availability`, not deleted from the registry,
    /// because auto-removal would be indistinguishable from the user's own
    /// intentional removal and would also orphan any live pane's
    /// `projectID`. This is the explicit, user-initiated path only.
    /// Pane Actions slice 4, row V21: called with the removed project's id
    /// after `remove(id:)`, so the environment registry can sweep that
    /// project's secure values. `PaneWorkspace` wires it.
    var onDidRemoveProject: ((UUID) -> Void)?

    /// Coordinator decision (tombstones): called with the project's id
    /// BEFORE `remove(id:)` persists the removal, so the environment
    /// registry can tombstone that project's secure accounts while its rows
    /// still exist. `PaneWorkspace` wires it.
    var onWillRemoveProject: ((UUID) -> Void)?

    /// D1's fix (rows P25, P26; safety property SP-9): refuses on read-only
    /// or a missing id BEFORE calling `onWillRemoveProject` or mutating
    /// anything, and rolls memory back - firing neither hook - when the
    /// save itself fails. `onWillRemoveProject` fires only once mutation is
    /// certain to proceed, BEFORE the row goes (secure accounts are
    /// tombstoned while they still exist); `onDidRemoveProject` fires only
    /// AFTER the save commits (live panes are detached only once the
    /// removal is durable), never on a rolled-back failure.
    @discardableResult
    func remove(id: UUID) -> ProjectMutationOutcome {
        guard !isReadOnly else {
            lastSaveError = ProjectMutationOutcome.refusedReadOnly.message
            return .refusedReadOnly
        }
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return .refusedNotFound }

        onWillRemoveProject?(id)
        let previousProjects = projects
        let previousAvailability = availability
        projects.remove(at: index)
        availability.removeValue(forKey: id)
        if let reason = persist() {
            projects = previousProjects
            availability = previousAvailability
            return .saveFailed(reason)
        }
        rescanAvailability()
        onDidRemoveProject?(id)
        return .applied
    }

    /// Slice D (rows P13-P18): points a project at a different folder.
    /// Panes keep their own folder (Rule 4). Refuses read-only, a missing
    /// id, an invalid folder (`addProject`'s own three checks), or another
    /// project's canonical folder (safety property SP-11 - the stub store
    /// used by `ProjectManagementTests.changingToAnotherProjectsFolderIsRefused`
    /// enforces no uniqueness of its own, so this in-memory check is the
    /// only thing between a folder edit and two records with one path). The
    /// project's OWN folder in any canonical spelling is a no-op
    /// (`.applied`, no write) - checked before validity, so a project whose
    /// folder has since gone missing can still be pointed at itself. The
    /// worktree guard (row P17, `.refusedWorktreeFolder`) is enforced one
    /// layer up, in `PaneWorkspace.changeProjectFolder` - this registry has
    /// no knowledge of `WorktreeRegistry`.
    func changeFolder(id: UUID, to folderPath: String) -> ProjectMutationOutcome {
        guard !isReadOnly else {
            lastSaveError = ProjectMutationOutcome.refusedReadOnly.message
            return .refusedReadOnly
        }
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return .refusedNotFound }

        let canonicalPath = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        if canonicalPath == projects[index].folderPath {
            return .applied
        }
        if let duplicate = projects.first(where: { $0.id != id && $0.folderPath == canonicalPath }) {
            return .refusedAlreadyRegistered(existingDisplayName: duplicate.displayName)
        }

        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: canonicalPath, isDirectory: &isDirectory)
        guard exists else { return .refusedFolder(.notFound, path: canonicalPath) }
        guard isDirectory.boolValue else { return .refusedFolder(.notADirectory, path: canonicalPath) }
        guard fileManager.isReadableFile(atPath: canonicalPath) else { return .refusedFolder(.unreadable, path: canonicalPath) }

        let previous = projects
        projects[index].folderPath = canonicalPath
        // Amendment 5, finding 2: the OLD folder's branch is cleared in the
        // same save as the folder change, not left to a later probe -
        // otherwise a project moved from A to B, whose probe of B never
        // resolves (a transient `git` failure, an inconclusive answer),
        // keeps showing A's branch as though it were B's (row 29's
        // "unknown beats wrong"). Rolled back together with `folderPath`
        // below, so a failed save never blanks the branch of a project
        // that never actually moved.
        projects[index].defaultBranch = nil
        if let reason = persist() {
            projects = previous
            return .saveFailed(reason)
        }
        rescanAvailability()
        return .applied
    }

    // MARK: - Lookup

    /// Returns `nil` for a removed or never-existing id - NEVER throws and
    /// NEVER crashes. A live pane's `projectID` can outlive its registry
    /// record (recovery matrix: "project record removed while panes live"),
    /// so every caller of this must already treat `nil` as an ordinary,
    /// expected outcome rather than a programmer error.
    func record(id: UUID) -> ProjectRecord? {
        projects.first { $0.id == id }
    }

    /// `.available` for an id this registry has never scanned (a record
    /// added this run, before the next rescan) - optimistic by default,
    /// since it was just proven to exist at `addProject` time.
    func availability(for id: UUID) -> ProjectAvailability {
        availability[id] ?? .available
    }

    // MARK: - Availability

    /// Recomputes `availability` for every project from the real filesystem.
    /// Called from `load()`, from `NSApplication.didBecomeActiveNotification`
    /// (wired in `PaneWorkspace.bootstrap()`), and after every mutation via
    /// `persist()`'s callers above - never stored, always derived fresh, so a
    /// mount that comes back after a reboot clears `.missing` on its own with
    /// no separate "un-missing" affordance needed.
    func rescanAvailability() {
        var updated: [UUID: ProjectAvailability] = [:]
        for project in projects {
            var isDirectory: ObjCBool = false
            let exists = fileManager.fileExists(atPath: project.folderPath, isDirectory: &isDirectory)
            updated[project.id] = (exists && isDirectory.boolValue) ? .available : .missing
        }
        availability = updated
    }

    // MARK: - Branches

    /// Probes every project's git state and updates `defaultBranch` where it
    /// changed. Deliberately does NOT touch `PaneIdentity.branch` (which
    /// stays `nil` throughout this slice, design note 5.3) or any live
    /// pane's `observedBranch` - those are pane-level state `PaneWorkspace`
    /// owns, this only refreshes the project-level attribute.
    ///
    /// P2 §0.5 fix: `defaultBranch` is cleared ONLY on a POSITIVE
    /// "this folder exists and is not a repository" answer
    /// (`!info.isRepository && !info.probeFailed`), never on a probe
    /// FAILURE (`git` missing, timed out, or any other inconclusive
    /// outcome) - `GitBranchProbe.Info.probeFailed` is what makes those two
    /// cases distinguishable at all (matrix row 29). The OLD code's `guard
    /// info.isRepository else { continue }` never cleared a stale branch at
    /// all (P1 bug, recorded in this file's own former comment) - fixed
    /// here, not by re-adding an unconditional clear, which would blank a
    /// correct branch on every transient `git` hang.
    func refreshBranches() async {
        var changed = false
        for project in projects {
            let info = await resolvedBranchProbe(folderPath: project.folderPath)
            guard let index = projects.firstIndex(where: { $0.id == project.id }) else { continue }
            // Amendment 5, finding 2: the folder may have moved WHILE this
            // probe was in flight (the only suspension point in this loop).
            // A late answer for a folder the project no longer has must
            // never be written - it names a place, not this project's
            // CURRENT place - so this compares against the folder AS OF
            // NOW, not as of when the probe started.
            guard projects[index].folderPath == project.folderPath else { continue }
            guard !info.probeFailed else { continue }
            let branch = info.isRepository ? (info.defaultBranch ?? info.currentBranch) : nil
            if projects[index].defaultBranch != branch {
                projects[index].defaultBranch = branch
                changed = true
            }
        }
        if changed {
            persist()
        }
    }

    /// Probes and updates exactly ONE project's `defaultBranch` - the actual
    /// fix for the reported "the fourth added project never gets a branch"
    /// symptom (P2 design note §0.5). `refreshBranches()` above has exactly
    /// one caller, `ProjectChooserSheet.onAppear`, and `addFolder()` calls
    /// `dismiss()` immediately after a successful add - so the MOST
    /// RECENTLY ADDED project was never probed by that path at all.
    /// `ProjectChooserSheet.addFolder()` calls this directly for the record
    /// it just added, instead of waiting for the sheet to be reopened.
    func refreshBranch(for id: UUID) async {
        guard let project = projects.first(where: { $0.id == id }) else { return }
        let info = await resolvedBranchProbe(folderPath: project.folderPath)
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        // Amendment 5, finding 2, race fixture 6.6: the same "folder
        // unchanged since the probe started" guard as `refreshBranches()`
        // above - the actual fix for a project moved A to B to C while a
        // probe of B is still in flight, whose late answer must not
        // overwrite C's own already-written branch.
        guard projects[index].folderPath == project.folderPath else { return }
        guard !info.probeFailed else { return }
        let branch = info.isRepository ? (info.defaultBranch ?? info.currentBranch) : nil
        guard projects[index].defaultBranch != branch else { return }
        projects[index].defaultBranch = branch
        persist()
    }

    /// **P-5.** The injected `branchProbe`, or the real
    /// `GitBranchProbe.probe(folderPath:)` when none was supplied - the
    /// single call `refreshBranches()`/`refreshBranch(for:)` both go
    /// through, so a test seam and production share one path.
    private func resolvedBranchProbe(folderPath: String) async -> GitBranchProbe.Info {
        if let branchProbe {
            return await branchProbe(folderPath)
        }
        return await GitBranchProbe.probe(folderPath: folderPath)
    }

    // MARK: - Persistence

    /// Every write goes through here, and every write is gated on
    /// `isReadOnly`. In-memory state is authoritative regardless of whether
    /// this succeeds - a failed write is surfaced via `lastSaveError`, never
    /// thrown back at a mutation's caller, since none of the mutations above
    /// are meaningfully "undo-able" from the UI's point of view (see the
    /// recovery matrix: "in-memory state stands; persistent banner ...
    /// retried on next mutation").
    ///
    /// P2: no more `knownModificationDate` dance. That existed to detect a
    /// FOREIGN write to the JSON file between this process's last load/save
    /// and now - a mtime-based stand-in for a real transaction, because a
    /// flat JSON file has no other way to guard against two writers
    /// stomping each other's whole snapshot. GRDB's `DatabaseQueue` gives
    /// every `save(_:)` call a REAL transaction (WAL + `busyMode: .timeout`,
    /// `FlightdeckDatabase.makeConfiguration()`), so there is no longer a
    /// "foreign write since I last looked" window to detect - the dance was
    /// a JSON stand-in for a mechanism GRDB already has, not dead
    /// protection this drops carelessly.
    /// Slice D: returns whether the write actually landed, so a mutation
    /// that needs to roll memory back on failure (SP-9) can tell the
    /// difference - every pre-slice caller (`addProject`,
    /// `refreshBranches`, `refreshBranch(for:)`) already discards a plain
    /// statement's result and needs no change.
    ///
    /// **Amendment 5, finding 9: returns the RAW failure text, `nil` on
    /// success**, rather than a `Bool`. Before this fix, every `.saveFailed`
    /// call site carried `lastSaveError`, whose own text already reads
    /// "changes are not being saved: <error>" - wrapped again by
    /// `ProjectMutationOutcome.saveFailed`'s "The change could not be
    /// saved: " prefix, a window message doubled the reason
    /// ("...saved: changes are not being saved: ..."). `lastSaveError`
    /// itself keeps its own wording unchanged - it is the persistent
    /// banner, a different reader than a single mutation's returned
    /// outcome - so this return value and `lastSaveError` now carry two
    /// different strings for the same failure on purpose.
    @discardableResult
    private func persist() -> String? {
        guard !isReadOnly else { return "the workstream database is read-only" }
        let snapshot = ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion,
            projects: projects
        )
        do {
            try store.save(snapshot)
            lastSaveError = nil
            return nil
        } catch {
            let reason = String(describing: error)
            lastSaveError = "changes are not being saved: \(reason)"
            Log.registry.error("ProjectRegistry: save failed: \(String(describing: error), privacy: .public)")
            return reason
        }
    }
}
