import Foundation
import GRDB

/// One row in the `pane` table. `folderPath` is duplicated from
/// `project.folderPath` on purpose: `projectId` goes NULL via
/// `ON DELETE SET NULL` when its project record is removed (matrix row 7),
/// and a restored pane must still know where to spawn - the duplication is
/// safe rather than a second source of truth precisely because of that
/// `ON DELETE SET NULL`, never an `ON DELETE CASCADE`.
///
/// No branch column here - design decision D1: `PaneIdentity.branch` stays
/// `nil` throughout this slice, and workstream membership is never re-keyed by
/// a branch change. Property P8 (`p2-plan.md` section B) is therefore a
/// structural fact about this type's column set, not a tested one.
///
/// `claudeSessionId` is an ATTRIBUTE, never a key (D2) - the partial UNIQUE
/// index on this column (`idx_pane_claudeSession`, `KlassTermSchema.swift`)
/// exists solely to make "two panes resume the same conversation" a hard
/// write failure instead of a silent alias.
nonisolated struct PaneRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pane"

    let id: PaneID
    var workstreamId: WorkstreamID
    var projectId: UUID?
    var folderPath: String
    var displayName: String
    /// Holds whichever CLI's session id `cli` names - a Claude Code v4 uuid
    /// for a `.claude` pane, a Codex UUIDv7 for a `.codex` pane, and for a
    /// `.hermes` pane a UUID that KlassTerm mints itself and that is not a
    /// Hermes session id: `HermesSessionHandle.title(for:)` turns it into
    /// the title of the Hermes session the pane resumes. The column
    /// name stays `claudeSessionId` deliberately (Codex plan section 4.2): a
    /// mildly misleading name that everything already points at is cheaper
    /// than a mechanical rename buried inside the slice that introduces
    /// Codex.
    var claudeSessionId: UUID?
    /// Which CLI this pane runs (safety property S2: fixed for the pane's
    /// whole life). Backed by `pane.cli` (`v5_pane_cli`), `NOT NULL DEFAULT
    /// 'claude'`.
    var cli: CLIKind
    /// The durable runtime family. Terminal remains the default for every
    /// pre-v10 row and every existing terminal construction call site.
    var kind: PaneKind
    var ordinal: Int
    var createdAt: Date

    /// Pane Actions slice 5: `pane.sessionTitle` (migration
    /// `v7_pane_session_title`), the last known session name. A stored
    /// property, encoded into `INSERT`/`UPDATE` and decoded on `SELECT` like
    /// every other column here - the migration landed in the same change as
    /// this, so no pre-migration row is ever read through this type.
    var sessionTitle: String?

    init(
        id: PaneID = PaneID(),
        workstreamId: WorkstreamID,
        projectId: UUID?,
        folderPath: String,
        displayName: String,
        claudeSessionId: UUID? = nil,
        cli: CLIKind = .claude,
        kind: PaneKind = .terminal,
        ordinal: Int,
        createdAt: Date = Date(),
        sessionTitle: String? = nil
    ) {
        self.id = id
        self.workstreamId = workstreamId
        self.projectId = projectId
        self.folderPath = folderPath
        self.displayName = displayName
        self.claudeSessionId = claudeSessionId
        self.cli = cli
        self.kind = kind
        self.ordinal = ordinal
        self.createdAt = createdAt
        self.sessionTitle = sessionTitle
    }

    /// R3: `projectId` and `claudeSessionId` are raw `UUID?` columns (unlike
    /// `id`/`workstreamId`, which are `PaneID`/`WorkstreamID` and carry their own
    /// `DatabaseValueConvertible` conformance) - THESE are the properties
    /// this override actually protects. Without it, both would silently
    /// encode as 16-byte BLOBs (`.deferredToUUID`, GRDB's default) while
    /// `project.id` (via `ProjectRecord`, below) and the legacy-import
    /// migration's raw-SQL `INSERT` both write TEXT - one logical id living
    /// in one column in two incompatible representations, matching on
    /// neither `ON DELETE SET NULL`'s foreign key nor a `WHERE
    /// claudeSessionId = ?` lookup ever again.
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}
