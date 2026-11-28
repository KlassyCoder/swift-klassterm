import Foundation
import GRDB

/// One entry in the project registry: a folder the user has added, available
/// to open panes against. `id` is the stable key panes hold onto
/// (`PaneSession.projectID`) - never the folder path or the display name,
/// both of which can change under a live pane (recovery matrix: "project
/// record renamed", "registered folder renamed or moved").
///
/// `nonisolated`: pure data, `Codable` for the legacy JSON import format
/// (`LegacyProjectRegistryFile`), and constructed off the main actor by
/// `GitBranchProbe`/`ProjectRegistryStore` conformers without needing a hop.
///
/// P2: also `FetchableRecord`/`PersistableRecord` - `GRDBProjectRegistryStore`
/// reads and writes this type directly against the `project` table, whose
/// columns are camelCase and match these property names exactly (P2 design
/// note E.2). `id` is a raw `UUID` (unlike `WorkstreamRecord.id`/`PaneRecord.id`,
/// which are `WorkstreamID`/`PaneID` and carry their own
/// `DatabaseValueConvertible` conformance), so `databaseUUIDEncodingStrategy`
/// below is what actually protects THIS type's id column from silently
/// encoding as a 16-byte BLOB (R3) while the legacy-import migration's
/// raw-SQL `INSERT` writes TEXT.
nonisolated struct ProjectRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "project"

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }

    let id: UUID

    /// Canonicalised the way `PaneIdentity.folderPath` is - via
    /// `URL(fileURLWithPath:).standardizedFileURL.path` - never a raw string,
    /// so `/a/b` and `/a/b/` and `/a/./b` compare and dedupe correctly.
    var folderPath: String

    /// A label, not an identity. Renaming this never re-keys anything; live
    /// panes snapshot it at open time into `PaneSession.displayName` and only
    /// refresh that snapshot when `PaneWorkspace.renameProject(id:to:)`
    /// (slice D; replaced `ProjectRegistry.projectDidRename(id:)`)
    /// explicitly says to.
    var displayName: String

    /// The branch `git symbolic-ref refs/remotes/origin/HEAD` reports, or the
    /// current branch when there is no such ref - a project-level attribute,
    /// refreshed by `ProjectRegistry.refreshBranches()`. Distinct from
    /// `PaneSession.observedBranch`, which is live per-pane state, and from
    /// `PaneIdentity.branch`, which stays `nil` throughout this slice (design
    /// note 5.3).
    var defaultBranch: String?

    var addedAt: Date

    init(id: UUID = UUID(), folderPath: String, displayName: String, defaultBranch: String? = nil, addedAt: Date = Date()) {
        self.id = id
        self.folderPath = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        self.displayName = displayName
        self.defaultBranch = defaultBranch
        self.addedAt = addedAt
    }
}

/// Whether a registered project's folder currently exists on disk. Derived at
/// load and on every rescan, never persisted (recovery matrix: "a stored
/// 'missing' flag survives a reboot that fixed the mount and needs its own
/// clearer" - deriving it sidesteps that clearer entirely).
enum ProjectAvailability: Equatable {
    case available
    case missing
}
