import Foundation
import GRDB
import os

/// Owns the one GRDB `DatabaseQueue` this app writes workstreams and panes
/// through - `Application Support/com.klassconcepts.Flightdeck/flightdeck.sqlite`.
/// `DatabaseQueue`, never `DatabasePool` (P2 design note E.1): every caller
/// is main-actor UI code, the data is tens of rows, and introducing `async`
/// into `WorkstreamRegistry`/`ProjectRegistry`'s mutation methods would open
/// reentrancy windows in exactly the ordering-sensitive paths P1's recovery
/// matrix depends on.
///
/// `@MainActor final class`, matching `ProjectRegistryStore`'s existing
/// shape - not a domain type named `Database`, `Configuration`, `Row`, or
/// `Table`, all of which `import GRDB` exports and would shadow (CLAUDE.md's
/// name-shadowing rule, same family as the `Section`/SwiftTerm rules).
@MainActor
final class FlightdeckDatabase {
    let queue: DatabaseQueue

    /// Fail-closed, mirroring `ProjectRegistry.isReadOnly`'s existing
    /// contract exactly (CLAUDE.md's R11): `true` when this database was
    /// written by a schema newer than this build's migrator knows about
    /// (`hasBeenSuperseded`, checked BEFORE `migrate` ever runs - matrix row
    /// 11), or when `open(...)` could not open a real file at all and
    /// `openOrDegrade` fell back to a throwaway in-memory database. `false`
    /// otherwise, including the ordinary corrupt-quarantine-and-retry path
    /// (matrix row 9): a freshly quarantined, freshly migrated database is
    /// fully writable, it's just empty.
    let isReadOnly: Bool

    /// Non-`nil` exactly when there is something the user should be told
    /// about how this database came to be open - corrupt-and-quarantined,
    /// superseded-schema-refusing-writes, or degraded-to-in-memory. `nil` on
    /// the ordinary path. Surfaced by `PaneWorkspace.registryBanners`
    /// alongside `registry.loadFailure`/`workstreams.loadFailure`, per P2
    /// design note D.2's `ConsoleRootView` row - deliberately a SEPARATE
    /// banner source, not folded into either registry's own `loadFailure`,
    /// since this is about the DATABASE, not either registry's own load.
    let openWarning: String?

    /// `true` exactly when a legacy `project-registry.json` file EXISTED at
    /// the moment this open attempted its migration - a proxy for "the
    /// import migration likely just ran for the first time," used ONLY by
    /// `PaneWorkspace.bootstrap()` to decide whether to run one full
    /// `ProjectRegistry.refreshBranches()` sweep (P2 plan step 13: "after
    /// the import migration runs, run one full `refreshBranches()` and
    /// persist, so the null `defaultBranch` values the P1 bug produced are
    /// filled in rather than migrated forward"). Not a precise "did an
    /// import actually happen this call" signal - if `markMigrated`'s
    /// rename was interrupted on a PRIOR launch, the legacy file can still
    /// exist even though `grdb_migrations` already recorded the import as
    /// applied (a no-op `migrate()` this time) - but the corrective action
    /// this drives (`refreshBranches()`) is idempotent and harmless to run
    /// redundantly, so a false positive here costs one extra git-probe
    /// sweep, never a second import (that's `grdb_migrations`' job, not
    /// this field's).
    let didImportLegacyProjects: Bool

    init(queue: DatabaseQueue, isReadOnly: Bool, openWarning: String?, didImportLegacyProjects: Bool = false) {
        self.queue = queue
        self.isReadOnly = isReadOnly
        self.openWarning = openWarning
        self.didImportLegacyProjects = didImportLegacyProjects
    }

    // MARK: - Location

    /// Redirects the WHOLE state root under the test host, not just this one
    /// file - identical reasoning and identical directory
    /// `JSONProjectRegistryStore.defaultFileURL` used to redirect under
    /// (P1's precedent): `FlightdeckTests` is hosted by the real app
    /// (`AppRuntimeConfig.isRunningUnderTestHost`), so a test run that opened
    /// the real user's `flightdeck.sqlite` would read and write their actual
    /// workstreams. Keyed by pid so concurrent test runs never collide.
    /// `internal`, not `private`, so `LegacyProjectRegistryFile
    /// .defaultFileURL` can share the SAME directory - the legacy JSON file
    /// and the database it migrates into have always lived side by side.
    /// `nonisolated`: pure path computation, no actor-isolated state - and
    /// `LegacyProjectRegistryFile` (a `nonisolated enum`, constructed inside
    /// GRDB's non-isolated migration closures) needs to call this without a
    /// MainActor hop it cannot take.
    nonisolated static var stateDirectory: URL {
        if AppRuntimeConfig.isRunningUnderTestHost {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("com.klassconcepts.Flightdeck.test-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return stateDirectory(appSupport: appSupport, bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    /// The per-build-identity state directory: `<appSupport>/<bundle id>`.
    ///
    /// Debug and Release carry different bundle ids
    /// (`com.klassconcepts.Flightdeck.debug` and `com.klassconcepts.Flightdeck`),
    /// so each gets its own database and hook files and a Debug run can never
    /// migrate or read the data of the build the user works in. The Release id
    /// resolves to exactly the directory every install used before this split,
    /// which is what keeps upgrading from looking like data loss. A process
    /// with no bundle id, never the app itself, falls back to that same
    /// directory.
    nonisolated static func stateDirectory(appSupport: URL, bundleIdentifier: String?) -> URL {
        appSupport.appendingPathComponent(bundleIdentifier ?? "com.klassconcepts.Flightdeck", isDirectory: true)
    }

    static var defaultFileURL: URL {
        stateDirectory.appendingPathComponent("flightdeck.sqlite")
    }

    // MARK: - Configuration

    static func makeConfiguration() -> Configuration {
        var configuration = Configuration()
        configuration.journalMode = .wal
        configuration.busyMode = .timeout(5)
        // `foreignKeysEnabled` left at its `true` default (matrix rows 2, 7):
        // `ON DELETE CASCADE`/`ON DELETE SET NULL` must really fire.
        // Pane Actions slice 4 (plan section 4.4): without `secure_delete`,
        // SQLite leaves an overwritten value's bytes in free pages (and in
        // WAL frames until a checkpoint) - load-bearing for row V18, "no
        // copy left in the database files" once a value is toggled secure.
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA secure_delete = ON")
        }
        return configuration
    }

    // MARK: - Open

    /// The real open-or-migrate path (matrix rows 8-13). Throws only when
    /// even a FRESH, freshly-quarantined database could not be opened - see
    /// `openOrDegrade` for the non-throwing wrapper `PaneWorkspace.init()`
    /// actually calls.
    static func open(fileURL: URL, legacyRegistryURL: URL?) throws -> FlightdeckDatabase {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        do {
            return try openAndMigrate(fileURL: fileURL, legacyRegistryURL: legacyRegistryURL, quarantineNote: nil)
        } catch {
            // Matrix row 9: open-or-migrate throws → quarantine `.sqlite` +
            // `-wal` + `-shm` TOGETHER, open fresh, set the banner. Moving
            // only the main file would leave a `-wal` a fresh database at
            // the same path could try to replay against the wrong base file.
            Log.store.error("FlightdeckDatabase: open/migrate failed at \(fileURL.path, privacy: .public); quarantining and retrying fresh: \(String(describing: error), privacy: .public)")
            let quarantinedPath = try quarantineTogether(fileURL: fileURL)
            return try openAndMigrate(
                fileURL: fileURL,
                legacyRegistryURL: legacyRegistryURL,
                quarantineNote: "The workstream database was corrupt and has been moved aside to \(quarantinedPath). Starting with an empty database."
            )
        }
    }

    /// Non-throwing convenience for `PaneWorkspace.init()`, which cannot
    /// propagate a throw: `FlightdeckAppDelegate`'s `override convenience
    /// init() { self.init(workspace: PaneWorkspace()) }` (P5.1's replacement
    /// for `FlightdeckApp`'s old `@State private var workspace =
    /// PaneWorkspace()`) requires a non-throwing initial-value expression
    /// just the same, and `init` must stay cheap and side-effect-tolerant
    /// regardless, because SwiftUI's `@NSApplicationDelegateAdaptor` is not
    /// documented to construct the delegate exactly once, discarding every
    /// result but the first (see
    /// `PaneWorkspace.init`'s own doc comment).
    /// Falls back to a throwaway, permanently read-only, in-memory database
    /// with `openWarning` set, rather than crashing the app or leaving
    /// `PaneWorkspace` half-constructed - the logical last resort past
    /// `open(...)`'s own quarantine-and-retry: if a FRESH database at the
    /// real path still can't be opened (full disk, a permissions error),
    /// there is nothing left on-disk to retry, and the user still needs a
    /// usable, if non-persistent, app for this run.
    static func openOrDegrade(fileURL: URL, legacyRegistryURL: URL?) -> FlightdeckDatabase {
        do {
            return try open(fileURL: fileURL, legacyRegistryURL: legacyRegistryURL)
        } catch {
            Log.store.error("FlightdeckDatabase: could not open \(fileURL.path, privacy: .public) even after quarantine-and-retry; falling back to an in-memory database for this run: \(String(describing: error), privacy: .public)")
            // An in-memory `DatabaseQueue()` (no path) cannot realistically
            // fail - there is no further fallback if it somehow does, so a
            // `try!` here is the honest last resort rather than another
            // silently-swallowed optional layer.
            let fallbackQueue = try! DatabaseQueue()
            return FlightdeckDatabase(
                queue: fallbackQueue,
                isReadOnly: true,
                openWarning: "Could not open the workstream database at \(fileURL.path): \(error). Working in-memory for this session only - nothing will be saved."
            )
        }
    }

    /// A cheap, in-memory, fully-writable placeholder. The ONE production
    /// use is `PaneWorkspace.init` when a caller (a test) has supplied BOTH
    /// `registryStore` and `workstreamStore` overrides - in that shape neither
    /// override ever reads from or writes to `self.database`, but
    /// `PaneWorkspace.database` still needs a real, non-optional value to
    /// hold, and this avoids the cost (and, for a real file, the side
    /// effect) of `openOrDegrade`'s full open-or-quarantine-and-retry path
    /// for a value nothing will ever touch. An in-memory `DatabaseQueue()`
    /// cannot realistically fail, matching `openOrDegrade`'s own last-resort
    /// fallback reasoning.
    static func inMemoryPlaceholder() -> FlightdeckDatabase {
        FlightdeckDatabase(queue: try! DatabaseQueue(), isReadOnly: false, openWarning: nil)
    }

    private static func openAndMigrate(fileURL: URL, legacyRegistryURL: URL?, quarantineNote: String?) throws -> FlightdeckDatabase {
        let queue = try DatabaseQueue(path: fileURL.path, configuration: makeConfiguration())
        let importWarning = LegacyImportWarningBox()
        let migrator = FlightdeckSchema.migrator(legacyRegistryURL: legacyRegistryURL, importWarning: importWarning)

        // Matrix row 11, checked BEFORE `migrate` on every launch, per P2
        // design note E.4: `true` means this database was written by a
        // schema newer than this build's migrator knows about. Refuse to
        // write at all rather than risk an older build silently dropping
        // columns a newer build already wrote.
        let superseded = try queue.read { db in try migrator.hasBeenSuperseded(db) }
        if superseded {
            let warning = "This workstream database was written by a newer version of Flightdeck and cannot be safely modified by this build. Refusing to write; use a newer build, or back up and remove the database file at \(fileURL.path)."
            return FlightdeckDatabase(queue: queue, isReadOnly: true, openWarning: quarantineNote ?? warning)
        }

        // Captured BEFORE `migrate`/`markMigrated` run - see
        // `didImportLegacyProjects`'s own doc comment for exactly what this
        // proxies for and why it does not need to be more precise.
        let legacyFileExisted = legacyRegistryURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        try migrator.migrate(queue)

        // Matrix row 13: cosmetic, not load-bearing - see
        // `LegacyProjectRegistryFile.markMigrated`'s own doc comment for why
        // this runs AFTER `migrate` returns and why a failure here does not
        // need to roll anything back.
        //
        // Matrix rows 14/15: gated on `importWarning.importSucceeded`, NOT
        // merely on the file existing - a corrupt or too-new legacy file
        // still exists on disk after a refused import, and renaming it
        // anyway ("do not rename it, do not quarantine it, import nothing")
        // was a real, verified defect: this file used to rename on
        // `FileManager.default.fileExists` alone, which fired regardless of
        // whether `v1_import_legacy_json`'s insert loop actually ran.
        // `importSucceeded` is the explicit "did an import actually happen
        // this call" signal `didImportLegacyProjects`'s own doc comment
        // above referred to without wiring one up.
        if let legacyRegistryURL, importWarning.importSucceeded, FileManager.default.fileExists(atPath: legacyRegistryURL.path) {
            do {
                _ = try LegacyProjectRegistryFile.markMigrated(at: legacyRegistryURL)
            } catch {
                // Not load-bearing (matrix row 13) - `grdb_migrations`, not
                // this rename, is what prevents a re-import, so a failure
                // here must not turn a successful migration into a
                // thrown-and-quarantined database. It still deserves a log
                // line rather than silence: a successful import that leaves
                // the legacy file in place will have that file re-read (and
                // ignored, harmlessly) on every future launch.
                Log.store.error("FlightdeckDatabase: import succeeded but could not rename the legacy file at \(legacyRegistryURL.path, privacy: .public) aside: \(String(describing: error), privacy: .public)")
            }
        }

        let warning = quarantineNote ?? importWarning.warning
        return FlightdeckDatabase(queue: queue, isReadOnly: false, openWarning: warning, didImportLegacyProjects: legacyFileExisted)
    }

    /// Matrix row 9's three-file move, as one named helper. Moves whichever
    /// of `<fileURL>`, `<fileURL>-wal`, `<fileURL>-shm` actually exist to
    /// `flightdeck.corrupt-<timestamp>.sqlite[-wal|-shm]` in the same
    /// directory. The MAIN file's move is load-bearing - if it fails, this
    /// throws and `open(...)` never attempts a fresh open at the same path
    /// (there would be nothing safe to open fresh over). A `-wal`/`-shm`
    /// move failure is logged but does not abort the quarantine: those are
    /// secondary artifacts of the corrupt file being moved away, not a
    /// second source of truth.
    ///
    /// F3 (P2 review): `internal`, not `private` - deliberately test-visible
    /// so `FlightdeckDatabaseTests
    /// .quarantineTogetherMovesMainWalAndShmToTheQuarantinedNameWithBytesIntact`
    /// can call this DIRECTLY rather than only through `open(...)`'s full
    /// corrupt-then-retry path. That indirection is what made the
    /// sidecar-move branch effectively untested: SQLite's own
    /// connection-opening sequence touches a `-wal` sidecar (even a garbage
    /// one) before the main file's corruption is ever detected, so by the
    /// time this method actually runs, the ORIGINAL garbage `-wal`/`-shm`
    /// bytes this test plants can already have been consumed/replaced by
    /// SQLite itself - nondeterministic, and no proof this method's own
    /// move logic is correct either way. Calling this method directly
    /// sidesteps that nondeterminism entirely.
    static func quarantineTogether(fileURL: URL) throws -> String {
        let fileManager = FileManager.default
        let timestamp = quarantineTimestampFormatter.string(from: Date())
        let quarantinedBase = fileURL.deletingLastPathComponent()
            .appendingPathComponent("flightdeck.corrupt-\(timestamp).sqlite")

        if fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.moveItem(at: fileURL, to: quarantinedBase)
        }
        for suffix in ["-wal", "-shm"] {
            let source = URL(fileURLWithPath: fileURL.path + suffix)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            let destination = URL(fileURLWithPath: quarantinedBase.path + suffix)
            do {
                try fileManager.moveItem(at: source, to: destination)
            } catch {
                Log.store.error("FlightdeckDatabase: could not move \(source.path, privacy: .public) aside during quarantine: \(String(describing: error), privacy: .public)")
            }
        }
        return quarantinedBase.path
    }

    private static let quarantineTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss-SSS'Z'"
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}

/// Carries two things the legacy-import migration cannot return directly out
/// of `DatabaseMigrator.migrate(_:)`, whose migration closures have no return
/// channel of their own: the "could not import, but the migration is
/// recorded anyway" reason (`warning`), and whether the import actually
/// completed (`importSucceeded`, matrix rows 14/15's rename gate). Same
/// lock-protected box shape as `ProcessRunner.TimedOutFlag` - written once,
/// synchronously, from inside the migration closure before `migrate(_:)`
/// returns; read once, after, by `FlightdeckDatabase.openAndMigrate`. The
/// lock is what makes this safe regardless of which queue GRDB happens to
/// run migrations on - migration closures are plain `@Sendable` closures,
/// unrelated to this app's own actor isolation, so nothing here may assume
/// MainActor.
///
/// `nonisolated`: CLAUDE.md's R5 again - without this, `warning`'s setter
/// (mutated from inside `FlightdeckSchema`'s nonisolated migration closure)
/// warns in Debug ("main actor-isolated property 'warning' can not be
/// mutated from a Sendable closure") and would error under Release's
/// whole-module pass.
nonisolated final class LegacyImportWarningBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _warning: String?
    private var _importSucceeded = false

    var warning: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _warning
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _warning = newValue
        }
    }

    /// The explicit "did an import actually happen this call" signal matrix
    /// rows 14/15 need: `true` only on the path where
    /// `v1_import_legacy_json` read a legacy file and ran its insert loop
    /// without error. `false` on every other path - no legacy file
    /// configured, the file absent, corrupt, or a newer `schemaVersion` -
    /// which is exactly when `FlightdeckDatabase.openAndMigrate` must leave
    /// the legacy file untouched at its original path rather than renaming
    /// it away. Written once, synchronously, from inside the migration
    /// closure before `migrate(_:)` returns; read once, after, by
    /// `openAndMigrate` - same lock discipline as `warning` above, for the
    /// same reason (see this class's header comment).
    var importSucceeded: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _importSucceeded
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _importSucceeded = newValue
        }
    }
}
