import Foundation
import GRDB

/// The GRDB schema and migration history for `klassterm.sqlite`.
///
/// **Column names are camelCase, matching the Swift property names on
/// `WorkstreamRecord`/`PaneRecord`/`ProjectRecord` exactly.** Matching names avoids a separate `CodingKeys` mapping
/// and its silent-mismatch failure mode (a renamed Swift
/// property whose `CodingKeys` entry nobody updated silently reads/writes
/// the WRONG column instead of failing to compile). If a future reviewer
/// prefers snake_case, every record needs explicit `CodingKeys` and a test
/// asserting a round-trip through a REAL table, not just through `Codable`
/// in isolation.
///
/// **Every migration below runs inside GRDB's own single transaction, per
/// migration, together with its `grdb_migrations` identifier insert**
/// (`DatabaseMigrator`'s documented behaviour, verified against the real
/// 7.11.1 source - `Migration.run` -> `runWithImmediateForeignKeysChecks`).
/// "Migration interrupted halfway" and "migration runs twice" are therefore
/// structurally impossible, not merely unlikely (matrix rows 12, 13) - never
/// add a `UserDefaults`-flag-guarded "have we imported yet" check alongside
/// this; `apple-native-app.md` records that exact trap.
///
/// `nonisolated enum`: migration closures are plain `@Sendable (Database)
/// throws -> Void` values GRDB invokes off whatever queue `DatabaseQueue`
/// uses internally - never assume MainActor inside one.
nonisolated enum KlassTermSchema {
    /// `legacyRegistryURL` is a parameter, not a hardcoded default, so the
    /// import migration is testable against a fixture file. `importWarning`
    /// carries the "legacy file existed but could not be imported" reason
    /// back out to `KlassTermDatabase.openAndMigrate` - see
    /// `LegacyImportWarningBox`'s own doc comment for why a migration
    /// closure needs an out-of-band channel for this at all.
    static func migrator(legacyRegistryURL: URL?, importWarning: LegacyImportWarningBox) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE workstream (
                  id           TEXT    PRIMARY KEY NOT NULL,
                  name         TEXT    NOT NULL,
                  ordinal      INTEGER NOT NULL,
                  isCollapsed  INTEGER NOT NULL DEFAULT 0,
                  createdAt    TEXT    NOT NULL
                );
                CREATE INDEX idx_workstream_ordinal ON workstream(ordinal);

                CREATE TABLE project (
                  id            TEXT PRIMARY KEY NOT NULL,
                  folderPath    TEXT NOT NULL,
                  displayName   TEXT NOT NULL,
                  defaultBranch TEXT,
                  addedAt       TEXT NOT NULL
                );
                CREATE UNIQUE INDEX idx_project_folderPath ON project(folderPath);

                CREATE TABLE pane (
                  id              TEXT    PRIMARY KEY NOT NULL,
                  workstreamId       TEXT    NOT NULL REFERENCES workstream(id) ON DELETE CASCADE,
                  projectId       TEXT             REFERENCES project(id) ON DELETE SET NULL,
                  folderPath      TEXT    NOT NULL,
                  displayName     TEXT    NOT NULL,
                  claudeSessionId TEXT,
                  ordinal         INTEGER NOT NULL,
                  createdAt       TEXT    NOT NULL
                );
                CREATE INDEX idx_pane_workstream ON pane(workstreamId, ordinal);
                CREATE UNIQUE INDEX idx_pane_claudeSession
                  ON pane(claudeSessionId) WHERE claudeSessionId IS NOT NULL;

                CREATE TABLE appState (
                  id             INTEGER PRIMARY KEY CHECK (id = 1),
                  selectedPaneId TEXT REFERENCES pane(id) ON DELETE SET NULL
                );
                INSERT INTO appState (id, selectedPaneId) VALUES (1, NULL);
                """)
            // No `AFTER DELETE` triggers anywhere in this schema.
            // `system-apis-runloop-sqlite-logging.md` records that SQLite
            // fires triggers on an FK-cascaded delete only with
            // `recursive_triggers` ON (off by default) - the workstream→pane
            // cascade above would silently skip any such trigger. Having
            // none means the hazard cannot arise; a future slice adding an
            // FTS index or a side table must reproduce the effect
            // explicitly at the parent-delete site instead of relying on a
            // trigger here.
        }

        // Registered AFTER "v1" so the tables it inserts into already exist.
        // One-shot and copy-never-delete (P2 design note E.3): this NEVER
        // removes or rewrites the legacy file - `LegacyProjectRegistryFile`
        // has no delete path at all, and the rename that marks it migrated
        // happens later, outside this transaction, in
        // `KlassTermDatabase.openAndMigrate` (see that rename's own doc
        // comment for why it must stay outside).
        migrator.registerMigration("v1_import_legacy_json") { db in
            guard let legacyRegistryURL else { return }

            let snapshot: ProjectRegistrySnapshot?
            do {
                snapshot = try LegacyProjectRegistryFile.read(at: legacyRegistryURL)
            } catch {
                // Matrix rows 14/15: a corrupt or too-new legacy file must
                // NOT wedge every future launch by being retried on every
                // open. Do nothing, but let the migration finish (and so be
                // recorded as applied) anyway - only the reason travels back
                // out, for a banner.
                importWarning.warning = "The legacy project registry at \(legacyRegistryURL.path) could not be imported: \(error). Starting with no imported projects; the original file was left untouched."
                return
            }
            guard let snapshot else { return }

            // `INSERT OR IGNORE` on `idx_project_folderPath`'s UNIQUE index:
            // a legacy file that already contains a duplicate canonical path
            // imports the first and drops the rest, rather than failing the
            // whole migration over one bad record.
            for record in snapshot.projects {
                try record.insert(db, onConflict: .ignore)
            }

            // Explicit, readable success signal (matrix rows 14/15) - set
            // ONLY once the insert loop above has run without throwing, so
            // `KlassTermDatabase.openAndMigrate` can tell "the import
            // actually happened this call" apart from "a legacy file merely
            // existed at open time" and rename the legacy file aside only in
            // the former case. Previously there was no such signal, and the
            // rename ran unconditionally on file existence alone - renaming
            // a corrupt or too-new legacy file away too, in direct violation
            // of "do not rename it, do not quarantine it, import nothing."
            importWarning.importSucceeded = true
        }

        // P4: the worktree lifecycle's teardown record - design decision
        // D1, a SEPARATE table from `pane`, never columns on it (see
        // `WorktreeRecord.swift`'s header comment for why). `paneId` mirrors
        // `pane.projectId`'s `ON DELETE SET NULL` for the identical reason:
        // this record must outlive a synchronously-deleted pane row while
        // async teardown is still in flight or retryable.
        //
        // No `branch` column on `pane` - unchanged from `v1` - and no
        // triggers here either, matching `v1`'s own note about
        // `recursive_triggers` being off by default.
        migrator.registerMigration("v2_worktree") { db in
            try db.execute(sql: """
                CREATE TABLE worktree (
                  id                         TEXT    PRIMARY KEY NOT NULL,
                  paneId                     TEXT             REFERENCES pane(id) ON DELETE SET NULL,
                  repoPath                   TEXT    NOT NULL,
                  worktreePath               TEXT    NOT NULL,
                  branch                     TEXT    NOT NULL,
                  state                      TEXT    NOT NULL,
                  gitRemoved                 INTEGER NOT NULL DEFAULT 0,
                  teardownError              TEXT,
                  createdAt                  TEXT    NOT NULL,
                  lastAttemptAt              TEXT,
                  removedAt                  TEXT
                );
                CREATE UNIQUE INDEX idx_worktree_path  ON worktree(worktreePath);
                CREATE INDEX        idx_worktree_pane  ON worktree(paneId);
                CREATE INDEX        idx_worktree_state ON worktree(state);
                """)
        }

        // P4b-1: the three DerivedData/LaunchServices disk-cleanup columns
        // the P4a amendment deliberately trimmed out of `v2_worktree` (see
        // that migration's own comment) come back here, in their own
        // migration, added by plain `ALTER TABLE ... ADD COLUMN` with
        // DELIBERATELY NO `NOT NULL` and NO `DEFAULT`. Pre-existing rows -
        // every row written before this migration ever ran - read these
        // three columns back as `NULL` by ordinary SQLite behaviour for an
        // `ADD COLUMN` with no `DEFAULT`; there is no backfill statement
        // here, and there must never be one.
        //
        // `NULL` means "no disk cleanup step was ever applicable to this
        // row" - distinguishable at read time from `0` ("attempted,
        // incomplete") and `1` ("completed"), which is exactly the
        // distinction a `NOT NULL DEFAULT 0` column could never make (the
        // P4a amendment's own reason for trimming these columns the first
        // time: "P4a never ran this step" would have read identically to
        // "the step ran and failed"). Safe with no backfill precisely
        // because NOTHING in this codebase ever reads these three columns
        // to decide whether to RUN the disk step (design decision 2.3):
        // idempotence comes from re-deriving the DerivedData match set
        // fresh from the world (`DerivedDataSweeper.freeze`) every time,
        // never from a flag on this row. They exist to be DISPLAYED, never
        // branched on - `DiskCleanupFlagsAreNotAWorkQueueTests` enforces
        // the "never read to decide" half with a source scan over
        // `KlassTerm/Worktree/`.
        migrator.registerMigration("v3_worktree_disk_cleanup") { db in
            try db.execute(sql: """
                ALTER TABLE worktree ADD COLUMN derivedDataRemoved INTEGER;
                ALTER TABLE worktree ADD COLUMN launchServicesUnregistered INTEGER;
                ALTER TABLE worktree ADD COLUMN derivedDataMatchCount INTEGER;
                """)
        }

        // P5.3: the `window` table (plan section 6, correction 2.6 drops
        // `frameAutosaveName` - derived, never stored; correction 2.5 drops
        // `tabOrdinal` - unread until P5.4) plus the two FK columns
        // `v4_window` adds to `workstream`. No `frameAutosaveName`, no
        // `tabOrdinal`.
        //
        // Both `ALTER TABLE ... ADD COLUMN ... REFERENCES ...` statements
        // carry NO `NOT NULL` and NO `DEFAULT`, so every pre-existing
        // `workstream` row reads both new columns back as `NULL` - "not
        // currently hosted" / "no remembered pane", a legitimate state
        // (row C8), never backfilled to a default window. Settled at step
        // 0 (S0.4, addendum): this survives GRDB's immediate foreign-key
        // checks as an ordinary migration - `foreignKeyChecks: .deferred`
        // is deliberately NOT used here.
        //
        // `window` is created BEFORE the `ALTER TABLE workstream ADD COLUMN
        // windowId ... REFERENCES window(id)` statement, since the
        // referenced table must already exist; `window.selectedWorkstreamId
        // REFERENCES workstream(id)` is fine immediately since `workstream`
        // has existed since `v1`.
        migrator.registerMigration("v4_window") { db in
            try db.execute(sql: """
                CREATE TABLE window (
                  id                   TEXT    PRIMARY KEY NOT NULL,
                  ordinal              INTEGER NOT NULL,
                  selectedWorkstreamId TEXT             REFERENCES workstream(id) ON DELETE SET NULL,
                  createdAt            TEXT    NOT NULL
                );
                CREATE INDEX idx_window_ordinal ON window(ordinal);

                ALTER TABLE workstream ADD COLUMN windowId TEXT REFERENCES window(id) ON DELETE SET NULL;
                ALTER TABLE workstream ADD COLUMN selectedPaneId TEXT REFERENCES pane(id) ON DELETE SET NULL;
                """)
        }

        // Codex CLI Support slice, `v5_pane_cli`: one column, backfilling
        // every pane row that existed before it to `'claude'`.
        //
        // `NOT NULL DEFAULT 'claude'`, UNLIKE `v3_worktree_disk_cleanup`'s
        // deliberate bare `ADD COLUMN` two migrations up. Do NOT apply v3's
        // reasoning mechanically: there, NULL meant "this step was never
        // applicable" and had to stay distinguishable from 0. Here NULL
        // would mean nothing at all - every pane row predating this
        // migration genuinely IS a Claude pane as a matter of fact, so a
        // backfilled default is the correct reading of an old row rather
        // than a guess about one.
        //
        // No index on `cli` (read once per pane at restore, never filtered
        // on) and no `CHECK` constraint (matrix row ST3 requires a tolerant
        // READ anyway, and a `CHECK` would turn a future build's third CLI
        // into a failed write rather than a degraded read).
        migrator.registerMigration("v5_pane_cli") { db in
            try db.execute(sql: """
                ALTER TABLE pane ADD COLUMN cli TEXT NOT NULL DEFAULT 'claude';
                """)
        }

        // Pane Actions slice 4: global and per-project environment
        // variables (plan section 4.4). `projectId REFERENCES project(id)
        // ON DELETE CASCADE` - UNLIKE `pane.projectId`'s `SET NULL` - a
        // removed project's variables must not silently become global
        // (row V21). The `CHECK` makes a value on a secure row
        // structurally impossible (row V28): a secure row's value lives
        // only in the secure store. `idx_envvar_scope_name`'s
        // `IFNULL(projectId, '')` makes the global scope ONE scope for
        // uniqueness purposes (row V10) - a plain `UNIQUE(projectId, name)`
        // would let SQLite treat two NULL `projectId` rows as distinct.
        //
        // **Edited in place at Pane Actions slice 4 review (unreleased, so
        // no separate v7): `valueBytes` (review finding 4) and
        // `environment_secret_tombstone` (the data-loss review defect).**
        // `valueBytes` is the UTF-8 byte length of a secure row's value -
        // the only record of its size once the value itself lives only in
        // the Keychain, which the pane-effective total cap must still count
        // against. Nullable (a legacy row, or a plain row, carries none) and
        // refuses a negative value.
        //
        // `environment_secret_tombstone` is the coordinator's fix for the
        // shipped sweep's data-loss defect: KlassTerm never deletes a
        // Keychain item it did not explicitly mark for deletion first. Every
        // secure-item removal path records a tombstone (in the SAME
        // transaction as the row change where one exists) before it ever
        // calls into the Keychain, and the orphan sweep visits only
        // tombstoned accounts - it never enumerates the Keychain (row V22
        // rewritten; `SecureValueStore.allAccounts()` is gone).
        migrator.registerMigration("v6_environment_variable") { db in
            try db.execute(sql: """
                CREATE TABLE environmentVariable (
                  id        TEXT    PRIMARY KEY NOT NULL,
                  projectId TEXT             REFERENCES project(id) ON DELETE CASCADE,
                  name      TEXT    NOT NULL,
                  value     TEXT,
                  isSecure  INTEGER NOT NULL DEFAULT 0,
                  createdAt TEXT    NOT NULL,
                  valueBytes INTEGER,
                  CHECK ((isSecure = 1 AND value IS NULL) OR (isSecure = 0 AND value IS NOT NULL)),
                  CHECK (valueBytes IS NULL OR valueBytes >= 0)
                );
                CREATE UNIQUE INDEX idx_envvar_scope_name ON environmentVariable(IFNULL(projectId, ''), name);

                CREATE TABLE environment_secret_tombstone (
                  account   TEXT     PRIMARY KEY NOT NULL,
                  createdAt DATETIME NOT NULL
                );
                """)
        }

        // Pane Actions slice 5: `pane.sessionTitle`, the last known session
        // name (plan section 4.5). Nullable, NO default - unlike
        // `v5_pane_cli`'s backfilled `'claude'`, there is no fact-of-the-
        // matter fallback here: a pane that predates this migration simply
        // has no known title yet, and a fabricated default would show a
        // name nobody chose. The rail/header fall back to `displayName`
        // for exactly that case (row N15).
        migrator.registerMigration("v7_pane_session_title") { db in
            try db.execute(sql: """
                ALTER TABLE pane ADD COLUMN sessionTitle TEXT;
                """)
        }

        // Pane Actions slice 7: console display profiles (plan section 4.7).
        // Every assignment lives in its own table, never as a column on
        // `project` or `window` (SP-X1: a new `ProjectRecord` property would
        // break `v1_import_legacy_json`'s `Codable` insert against the v1
        // schema). Foreign keys do the cleanup: a deleted profile takes its
        // assignments with it and nulls the global reference (row P3); a
        // removed project takes its assignment (row P4); a rename is an
        // in-place update and keeps it (row P5).
        migrator.registerMigration("v8_display_profile") { db in
            try db.execute(sql: """
                CREATE TABLE displayProfile (
                  id        TEXT PRIMARY KEY NOT NULL,
                  name      TEXT NOT NULL,
                  fontName  TEXT,
                  fontSize  REAL NOT NULL,
                  createdAt DATETIME NOT NULL
                );
                CREATE TABLE projectDisplayProfile (
                  projectId TEXT PRIMARY KEY NOT NULL REFERENCES project(id) ON DELETE CASCADE,
                  profileId TEXT NOT NULL REFERENCES displayProfile(id) ON DELETE CASCADE
                );
                CREATE TABLE windowDisplayProfile (
                  windowId  TEXT PRIMARY KEY NOT NULL REFERENCES window(id) ON DELETE CASCADE,
                  profileId TEXT NOT NULL REFERENCES displayProfile(id) ON DELETE CASCADE
                );
                ALTER TABLE appState ADD COLUMN globalDisplayProfileId TEXT REFERENCES displayProfile(id) ON DELETE SET NULL;
                """)
        }

        // Workstream Close slice C: the durable "closed" marker (plan
        // section 4.3). A closed workstream is unhosted AND excluded from the
        // adoption chooser, so an unhosted-only close cannot come back on the
        // next Cmd-N or relaunch (plan section 0, item 2).
        //
        // `NOT NULL DEFAULT 0` backfills every pre-existing row as open,
        // which is the fact of the matter: nothing could be closed before
        // this column existed. The `CHECK` makes "closed and hosted" a
        // schema-level impossibility (SP-2, row C14): every path that hosts a
        // workstream must clear `isClosed` in the same `UPDATE`, or SQLite
        // refuses the write rather than letting the two columns disagree.
        //
        // A raw column, read and written only by `GRDBWindowStore`, exactly
        // as `windowId` and `selectedPaneId` are. `WorkstreamRecord` gains no
        // property for it, so its `Codable` insert is unaffected.
        //
        // Whether the app's linked SQLite accepts a column CHECK naming
        // another column on `ALTER TABLE ... ADD COLUMN`, and applies it to
        // existing rows without failing, is U-2, settled by V-1
        // (`WorkstreamClosedMigrationTests.aV8DatabaseUpgradesWithEveryWorkstreamOpen`).
        migrator.registerMigration("v9_workstream_closed") { db in
            try db.execute(sql: """
                ALTER TABLE workstream ADD COLUMN isClosed INTEGER NOT NULL DEFAULT 0
                  CHECK (isClosed IN (0, 1) AND (isClosed = 0 OR windowId IS NULL));
                """)
        }

        // A workstream default is a reference to a registered project, not a
        // copied folder path: project rename and folder changes therefore
        // follow the project row, and deleting that row clears this optional
        // association without deleting its workstream. This remains a raw
        // column owned by `GRDBWorkstreamStore`; adding it to
        // `WorkstreamRecord` would make Codable writes fail against pre-v10
        // historical schemas.
        migrator.registerMigration("v10_workstream_default_project") { db in
            try db.execute(sql: """
                ALTER TABLE workstream ADD COLUMN defaultProjectId TEXT REFERENCES project(id) ON DELETE SET NULL;
                """)
        }

        // API chat is a child of the existing pane row. Keeping the base row
        // means ordering, selection, projects, and deletion stay owned by the
        // established workstream store.
        // v10_workstream_default_project is already on main. API chat must be
        // a later migration so a database upgraded by either path keeps both.
        migrator.registerMigration("v11_api_chat") { db in
            try db.execute(sql: """
                ALTER TABLE pane ADD COLUMN kind TEXT NOT NULL DEFAULT 'terminal';

                CREATE TABLE aiProvider (
                  id TEXT PRIMARY KEY NOT NULL,
                  name TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  baseURL TEXT NOT NULL,
                  defaultModel TEXT NOT NULL,
                  maxOutputTokens INTEGER,
                  isEnabled INTEGER NOT NULL DEFAULT 1 CHECK (isEnabled IN (0, 1)),
                  createdAt TEXT NOT NULL
                );
                CREATE UNIQUE INDEX idx_aiProvider_normalizedName
                  ON aiProvider (lower(trim(name)));

                CREATE TABLE ai_provider_secret_tombstone (
                  account TEXT PRIMARY KEY NOT NULL,
                  createdAt TEXT NOT NULL
                );

                CREATE TABLE apiChatPane (
                  paneId TEXT PRIMARY KEY NOT NULL REFERENCES pane(id) ON DELETE CASCADE,
                  providerId TEXT REFERENCES aiProvider(id) ON DELETE SET NULL,
                  model TEXT NOT NULL CHECK (length(model) > 0),
                  systemPrompt TEXT,
                  historyBytes INTEGER NOT NULL DEFAULT 0 CHECK (historyBytes >= 0)
                );

                CREATE TABLE apiChatTurn (
                  id TEXT PRIMARY KEY NOT NULL,
                  paneId TEXT NOT NULL REFERENCES apiChatPane(paneId) ON DELETE CASCADE,
                  ordinal INTEGER NOT NULL,
                  userText TEXT NOT NULL CHECK (length(userText) > 0),
                  userBytes INTEGER NOT NULL CHECK (userBytes >= 0),
                  assistantText TEXT,
                  assistantBytes INTEGER,
                  state TEXT NOT NULL,
                  failureCode TEXT,
                  providerIdAtSend TEXT,
                  providerNameAtSend TEXT NOT NULL,
                  modelAtSend TEXT NOT NULL,
                  createdAt TEXT NOT NULL,
                  completedAt TEXT,
                  UNIQUE (paneId, ordinal)
                );
                CREATE INDEX idx_apiChatTurn_paneOrdinal ON apiChatTurn(paneId, ordinal);
                """)
        }

        // MCP Server Definitions, plan section 5.9. `transport` carries no
        // CHECK, matching the `pane.cli` ST3 precedent: degrade on read
        // (`.unsupported(raw)`), never fail on write, so a future build's
        // new transport value never turns an older build's read into a
        // failure. Header-name case-insensitive uniqueness is enforced in
        // `MCPServerValidation`, not the index. `idx_mcpServer_scope_name`'s
        // `IFNULL` makes the global scope one scope for uniqueness purposes,
        // the same technique `idx_envvar_scope_name` and
        // `idx_project_folderPath` already use. Every UUID column is
        // lowercase text (`databaseUUIDEncodingStrategy` `.lowercaseString`;
        // `WorkstreamID` hand-writes its own conformance).
        //
        // Rename rule (plan section 5.9), resolved 2026-09-25: this branch
        // merged first, so it keeps `v12_mcp_server` and
        // `inter-session-messaging`'s migration was renamed to
        // `v13_peer_message` at its merge - both unreleased, so a rename,
        // never a coexistence problem.
        migrator.registerMigration("v12_mcp_server") { db in
            try db.execute(sql: """
                CREATE TABLE mcpServer (
                  id           TEXT PRIMARY KEY NOT NULL,
                  projectId    TEXT REFERENCES project(id) ON DELETE CASCADE,
                  workstreamId TEXT REFERENCES workstream(id) ON DELETE CASCADE,
                  name         TEXT NOT NULL,
                  transport    TEXT NOT NULL,
                  isEnabled    INTEGER NOT NULL DEFAULT 1 CHECK (isEnabled IN (0, 1)),
                  command      TEXT,
                  argumentsJSON TEXT NOT NULL DEFAULT '[]',
                  url          TEXT,
                  createdAt    TEXT NOT NULL,
                  updatedAt    TEXT NOT NULL,
                  CHECK (projectId IS NULL OR workstreamId IS NULL)
                );
                CREATE UNIQUE INDEX idx_mcpServer_scope_name
                  ON mcpServer (IFNULL(projectId, ''), IFNULL(workstreamId, ''), name);
                CREATE TABLE mcpServerEntry (
                  id         TEXT PRIMARY KEY NOT NULL,
                  serverId   TEXT NOT NULL REFERENCES mcpServer(id) ON DELETE CASCADE,
                  kind       TEXT NOT NULL CHECK (kind IN ('env', 'header')),
                  ordinal    INTEGER NOT NULL,
                  name       TEXT NOT NULL,
                  value      TEXT,
                  isSecure   INTEGER NOT NULL DEFAULT 0 CHECK (isSecure IN (0, 1)),
                  valueBytes INTEGER CHECK (valueBytes IS NULL OR valueBytes >= 0),
                  CHECK ((isSecure = 1 AND value IS NULL) OR (isSecure = 0 AND value IS NOT NULL)),
                  UNIQUE (serverId, kind, name)
                );
                CREATE TABLE mcp_secret_tombstone (
                  account   TEXT PRIMARY KEY NOT NULL,
                  createdAt TEXT NOT NULL
                );
                """)
        }

        // Inter-Session Messaging Slice A (plan section 8's exact DDL,
        // registered as `v13_peer_message`: renamed from the branch's
        // `v12_peer_message` at merge because `v12_mcp_server` landed on
        // main first - both unreleased, so a rename, never a coexistence),
        // copied verbatim - never edit a shipped migration). Both message
        // pane columns are `SET NULL` (a deleted pane leaves the row and its
        // name snapshots, row M8/M9); the per-pane setting `CASCADE`s (S8).
        // A refused over-long body's stored preview is always <= 200 UTF-16
        // units, so the `length(body) <= 4000` CHECK (S11: a backstop only,
        // since SQLite's `length()` counts code points and Swift's cap
        // counts UTF-16 units) never rejects it.
        migrator.registerMigration("v13_peer_message") { db in
            try db.execute(sql: """
                CREATE TABLE peerMessage (
                  seq INTEGER PRIMARY KEY AUTOINCREMENT,
                  id TEXT NOT NULL UNIQUE,
                  senderPaneId TEXT REFERENCES pane(id) ON DELETE SET NULL,
                  senderName TEXT NOT NULL,
                  senderWorkstreamName TEXT NOT NULL,
                  recipientPaneId TEXT REFERENCES pane(id) ON DELETE SET NULL,
                  recipientName TEXT NOT NULL,
                  body TEXT NOT NULL CHECK (length(body) <= 4000),
                  hop INTEGER NOT NULL CHECK (hop >= 1),
                  inReplyTo TEXT,
                  state TEXT NOT NULL,
                  refusal TEXT,
                  createdAt TEXT NOT NULL,
                  offeredAt TEXT, offeredVia TEXT, toolUseID TEXT,
                  terminalAt TEXT
                );
                CREATE INDEX idx_peerMessage_recipient ON peerMessage(recipientPaneId, state, seq);
                CREATE INDEX idx_peerMessage_sender ON peerMessage(senderPaneId, seq);
                CREATE TABLE panePeerMessaging (
                  paneId TEXT PRIMARY KEY NOT NULL REFERENCES pane(id) ON DELETE CASCADE,
                  autoDeliverWhenIdle INTEGER NOT NULL DEFAULT 0 CHECK (autoDeliverWhenIdle IN (0, 1))
                );
                """)
        }

        // Auto-Deliver Default Setting (plan step 1): the global default
        // for the per-pane auto-deliver toggle, on `appState`'s single row
        // (the `v8_display_profile` `globalDisplayProfileId` precedent).
        // `DEFAULT 0` keeps auto-deliver off for every existing install; a
        // `panePeerMessaging` row (0 or 1) is now an explicit per-pane
        // override and a pane with no row follows this column. Existing
        // rows are left alone.
        migrator.registerMigration("v14_peer_auto_deliver_default") { db in
            try db.execute(sql: "ALTER TABLE appState ADD COLUMN autoDeliverWhenIdleDefault INTEGER NOT NULL DEFAULT 0 CHECK (autoDeliverWhenIdleDefault IN (0, 1))")
        }

        // MCP Multi-Project Assignments (2026-10-01). Registered AFTER
        // v14_peer_auto_deliver_default and deliberately keeps its
        // branch-era identifier: KlassTermDatabase checks
        // hasBeenSuperseded before migrate, and GRDB's known set excludes
        // merging: ids, so a renamed migration would leave any database
        // that already applied this one permanently read-only.
        // Keep server and entry identities intact while moving project scope
        // into an explicit discriminator and a normalized assignment table.
        migrator.registerMigration("v14_mcp_server_projects") { db in
            try db.execute(sql: """
                ALTER TABLE mcpServer ADD COLUMN scopeKind TEXT NOT NULL DEFAULT 'global'
                  CHECK (scopeKind IN ('global', 'projects', 'workstream'));
                CREATE TABLE mcpServerProject (
                  serverId TEXT NOT NULL REFERENCES mcpServer(id) ON DELETE CASCADE,
                  projectId TEXT NOT NULL REFERENCES project(id) ON DELETE CASCADE,
                  PRIMARY KEY (serverId, projectId)
                );
                CREATE INDEX idx_mcpServerProject_project ON mcpServerProject(projectId, serverId);
                DROP INDEX idx_mcpServer_scope_name;
                UPDATE mcpServer SET scopeKind = CASE
                  WHEN workstreamId IS NOT NULL THEN 'workstream'
                  WHEN projectId IS NOT NULL THEN 'projects'
                  ELSE 'global' END;
                INSERT INTO mcpServerProject (serverId, projectId)
                  SELECT id, projectId FROM mcpServer WHERE projectId IS NOT NULL;
                UPDATE mcpServer SET projectId = NULL;
                CREATE UNIQUE INDEX idx_mcpServer_global_name ON mcpServer(name)
                  WHERE scopeKind = 'global';
                CREATE UNIQUE INDEX idx_mcpServer_workstream_name ON mcpServer(workstreamId, name)
                  WHERE scopeKind = 'workstream';

                CREATE TRIGGER mcp_scope_shape_insert BEFORE INSERT ON mcpServer
                WHEN NEW.projectId IS NOT NULL
                  OR (NEW.scopeKind = 'workstream' AND NEW.workstreamId IS NULL)
                  OR (NEW.scopeKind != 'workstream' AND NEW.workstreamId IS NOT NULL)
                BEGIN
                  SELECT RAISE(ABORT, 'invalid MCP scope shape');
                END;
                CREATE TRIGGER mcp_scope_shape_update BEFORE UPDATE ON mcpServer
                WHEN NEW.projectId IS NOT NULL
                  OR (NEW.scopeKind = 'workstream' AND NEW.workstreamId IS NULL)
                  OR (NEW.scopeKind != 'workstream' AND NEW.workstreamId IS NOT NULL)
                  OR (NEW.scopeKind != 'projects' AND EXISTS (
                    SELECT 1 FROM mcpServerProject WHERE serverId = OLD.id))
                BEGIN
                  SELECT RAISE(ABORT, 'invalid MCP scope shape');
                END;
                CREATE TRIGGER mcp_assignment_insert BEFORE INSERT ON mcpServerProject
                BEGIN
                  SELECT RAISE(ABORT, 'MCP assignment requires project scope')
                    WHERE (SELECT scopeKind FROM mcpServer WHERE id = NEW.serverId) != 'projects';
                  SELECT RAISE(ABORT, 'overlapping MCP server name') WHERE EXISTS (
                    SELECT 1 FROM mcpServerProject assignment
                    JOIN mcpServer other ON other.id = assignment.serverId
                    JOIN mcpServer owner ON owner.id = NEW.serverId
                    WHERE assignment.projectId = NEW.projectId
                      AND other.id != NEW.serverId AND other.name = owner.name);
                END;
                CREATE TRIGGER mcp_assignment_update BEFORE UPDATE ON mcpServerProject
                BEGIN
                  SELECT RAISE(ABORT, 'MCP assignment requires project scope')
                    WHERE (SELECT scopeKind FROM mcpServer WHERE id = NEW.serverId) != 'projects';
                  SELECT RAISE(ABORT, 'overlapping MCP server name') WHERE EXISTS (
                    SELECT 1 FROM mcpServerProject assignment
                    JOIN mcpServer other ON other.id = assignment.serverId
                    JOIN mcpServer owner ON owner.id = NEW.serverId
                    WHERE assignment.projectId = NEW.projectId
                      AND NOT (assignment.serverId = OLD.serverId AND assignment.projectId = OLD.projectId)
                      AND other.id != NEW.serverId AND other.name = owner.name);
                END;
                CREATE TRIGGER mcp_project_name_update BEFORE UPDATE OF name, scopeKind ON mcpServer
                WHEN NEW.scopeKind = 'projects'
                BEGIN
                  SELECT RAISE(ABORT, 'overlapping MCP server name') WHERE EXISTS (
                    SELECT 1 FROM mcpServerProject ownAssignment
                    JOIN mcpServerProject otherAssignment
                      ON otherAssignment.projectId = ownAssignment.projectId
                    JOIN mcpServer other ON other.id = otherAssignment.serverId
                    WHERE ownAssignment.serverId = OLD.id
                      AND other.id != OLD.id AND other.name = NEW.name);
                END;

                CREATE TRIGGER mcp_project_cleanup BEFORE DELETE ON project
                BEGIN
                  INSERT OR IGNORE INTO mcp_secret_tombstone (account, createdAt)
                    SELECT entry.id, strftime('%Y-%m-%d %H:%M:%f', 'now')
                    FROM mcpServerEntry entry JOIN mcpServer server ON server.id = entry.serverId
                    WHERE entry.isSecure = 1 AND server.scopeKind = 'projects'
                      AND EXISTS (SELECT 1 FROM mcpServerProject assignment
                        WHERE assignment.serverId = server.id AND assignment.projectId = OLD.id)
                      AND NOT EXISTS (SELECT 1 FROM mcpServerProject assignment
                        WHERE assignment.serverId = server.id AND assignment.projectId != OLD.id);
                  DELETE FROM mcpServer WHERE scopeKind = 'projects'
                    AND EXISTS (SELECT 1 FROM mcpServerProject assignment
                      WHERE assignment.serverId = mcpServer.id AND assignment.projectId = OLD.id)
                    AND NOT EXISTS (SELECT 1 FROM mcpServerProject assignment
                      WHERE assignment.serverId = mcpServer.id AND assignment.projectId != OLD.id);
                END;
                """)
        }

        // Per-pane Codex threshold overrides. Absence follows Codex's default;
        // deleting the pane also deletes its override through the foreign key.
        migrator.registerMigration("v15_codex_auto_compaction") { db in
            try db.execute(sql: """
                CREATE TABLE paneCodexAutoCompaction (
                  paneId TEXT PRIMARY KEY NOT NULL
                    REFERENCES pane(id) ON DELETE CASCADE,
                  tokenLimit INTEGER NOT NULL
                    CHECK (typeof(tokenLimit) = 'integer' AND tokenLimit > 0)
                );
                """)
        }

        migrator.registerMigration("v16_session_prompt_schedule") { db in
            try db.execute(sql: """
                CREATE TABLE panePromptSchedule (
                  id TEXT PRIMARY KEY NOT NULL,
                  paneId TEXT NOT NULL UNIQUE REFERENCES pane(id) ON DELETE CASCADE,
                  revision INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0),
                  body TEXT NOT NULL CHECK (length(body) BETWEEN 1 AND 4000),
                  startAt TEXT NOT NULL,
                  endAt TEXT CHECK (endAt IS NULL OR endAt > startAt),
                  intervalSeconds INTEGER NOT NULL CHECK (typeof(intervalSeconds) = 'integer' AND intervalSeconds BETWEEN 1 AND 31536000),
                  lastAdmittedOrdinal INTEGER CHECK (lastAdmittedOrdinal IS NULL OR (typeof(lastAdmittedOrdinal) = 'integer' AND lastAdmittedOrdinal >= 0)),
                  rateTokens DOUBLE NOT NULL CHECK (rateTokens >= 0 AND rateTokens <= 6),
                  rateRefillAt TEXT NOT NULL
                );
                ALTER TABLE peerMessage ADD COLUMN origin TEXT NOT NULL DEFAULT 'peer';
                ALTER TABLE peerMessage ADD COLUMN scheduleId TEXT;
                ALTER TABLE peerMessage ADD COLUMN scheduleRevision INTEGER;
                ALTER TABLE peerMessage ADD COLUMN occurrenceIndex INTEGER;
                ALTER TABLE peerMessage ADD COLUMN expiresAt TEXT;
                CREATE UNIQUE INDEX idx_peerMessage_scheduleOccurrence
                  ON peerMessage(scheduleId, scheduleRevision, occurrenceIndex) WHERE origin = 'scheduledPrompt';
                CREATE UNIQUE INDEX idx_peerMessage_scheduleOutstanding
                  ON peerMessage(scheduleId) WHERE origin = 'scheduledPrompt' AND state IN ('queued', 'offered');
                CREATE TRIGGER peerMessage_source_shape BEFORE INSERT ON peerMessage
                WHEN (NEW.origin = 'peer' AND (NEW.scheduleId IS NOT NULL OR NEW.scheduleRevision IS NOT NULL OR NEW.occurrenceIndex IS NOT NULL OR NEW.expiresAt IS NOT NULL))
                  OR (NEW.origin = 'scheduledPrompt' AND (NEW.senderPaneId IS NOT NULL OR NEW.scheduleId IS NULL OR NEW.scheduleRevision IS NULL OR NEW.scheduleRevision <= 0 OR typeof(NEW.scheduleRevision) != 'integer' OR NEW.occurrenceIndex IS NULL OR NEW.occurrenceIndex < 0 OR typeof(NEW.occurrenceIndex) != 'integer' OR NEW.expiresAt IS NULL))
                BEGIN SELECT RAISE(ABORT, 'invalid message provenance'); END;
                CREATE TRIGGER peerMessage_immutable_source BEFORE UPDATE OF body, origin, scheduleId, scheduleRevision, occurrenceIndex, expiresAt ON peerMessage
                WHEN NEW.body IS NOT OLD.body OR NEW.origin IS NOT OLD.origin OR NEW.scheduleId IS NOT OLD.scheduleId
                  OR NEW.scheduleRevision IS NOT OLD.scheduleRevision OR NEW.occurrenceIndex IS NOT OLD.occurrenceIndex OR NEW.expiresAt IS NOT OLD.expiresAt
                BEGIN SELECT RAISE(ABORT, 'immutable message provenance'); END;
                """)
        }

        // Weekly consent is independent of v16 interval schedules and shares
        // only their immutable message provenance and occurrence indexes.
        // These REAL dates use reference-date seconds; their bounds match
        // PromptSchedulePolicy.validDate's Unix range after subtracting 978307200.
        migrator.registerMigration("v17_weekly_usage_prompt_trigger") { db in
            try db.execute(sql: """
                CREATE TABLE paneUsagePromptTrigger (
                  id TEXT PRIMARY KEY NOT NULL,
                  paneId TEXT NOT NULL UNIQUE REFERENCES pane(id) ON DELETE CASCADE,
                  revision INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0),
                  body TEXT NOT NULL CHECK (length(body) BETWEEN 1 AND 4000),
                  remainingPercent INTEGER NOT NULL CHECK (typeof(remainingPercent) = 'integer' AND remainingPercent BETWEEN 0 AND 100),
                  removeAfterDelivery INTEGER NOT NULL CHECK (typeof(removeAfterDelivery) = 'integer' AND removeAfterDelivery IN (0, 1)),
                  source TEXT NOT NULL,
                  cycle INTEGER NOT NULL CHECK (typeof(cycle) = 'integer' AND cycle >= 0),
                  firedCycle INTEGER CHECK (firedCycle IS NULL OR (typeof(firedCycle) = 'integer' AND firedCycle >= 0 AND firedCycle <= cycle)),
                  evidenceUsed DOUBLE,
                  evidenceResetAt REAL CHECK (evidenceResetAt IS NULL OR (typeof(evidenceResetAt) IN ('real', 'integer') AND evidenceResetAt >= -978307200 AND evidenceResetAt < 252423993600)),
                  evidenceObservedAt REAL CHECK (evidenceObservedAt IS NULL OR (typeof(evidenceObservedAt) IN ('real', 'integer') AND evidenceObservedAt >= -978307200 AND evidenceObservedAt < 252423993600)),
                  evidenceProvenance TEXT,
                  evidenceAfter REAL CHECK (evidenceAfter IS NULL OR (typeof(evidenceAfter) IN ('real', 'integer') AND evidenceAfter >= -978307200 AND evidenceAfter < 252423993600)),
                  resetFloor REAL CHECK (resetFloor IS NULL OR (typeof(resetFloor) IN ('real', 'integer') AND resetFloor >= -978307200 AND resetFloor < 252423993600)),
                  boundMessageId TEXT,
                  rateTokens DOUBLE NOT NULL CHECK (typeof(rateTokens) IN ('real', 'integer') AND rateTokens >= 0 AND rateTokens <= 6),
                  rateRefillAt REAL NOT NULL CHECK (typeof(rateRefillAt) IN ('real', 'integer') AND rateRefillAt >= -978307200 AND rateRefillAt < 252423993600)
                );
                """)
        }

        // A marker with no links preserves a deliberate empty selection.
        migrator.registerMigration("v18_pane_mcp_selection") { db in
            try db.execute(sql: """
                CREATE TABLE paneMCPSelection (
                  paneId TEXT PRIMARY KEY NOT NULL REFERENCES pane(id) ON DELETE CASCADE
                );
                CREATE TABLE paneMCPServer (
                  paneId TEXT NOT NULL REFERENCES paneMCPSelection(paneId) ON DELETE CASCADE,
                  serverId TEXT NOT NULL REFERENCES mcpServer(id) ON DELETE CASCADE,
                  PRIMARY KEY (paneId, serverId)
                );
                CREATE INDEX idx_paneMCPServer_server ON paneMCPServer(serverId, paneId);
                """)
        }

        // Panes without a marker used inheritance in v18, including those
        // that deliberately returned to it. Convert that state once.
        migrator.registerMigration("v19_default_session_mcp_selection_empty") { db in
            try db.execute(sql: """
                INSERT INTO paneMCPSelection (paneId)
                SELECT p.id
                FROM pane AS p
                WHERE p.kind = 'terminal' AND p.cli IN (?, ?)
                  AND NOT EXISTS (
                      SELECT 1 FROM paneMCPSelection AS s WHERE s.paneId = p.id
                  )
                """, arguments: [CLIKind.claude.rawValue, CLIKind.codex.rawValue])
        }

        // Per-pane Claude auto-compact window overrides. Absence follows
        // Claude Code's own settings; deleting the pane deletes its override
        // through the foreign key. The 100000...1000000 range lives in Swift.
        migrator.registerMigration("v20_claude_auto_compaction") { db in
            try db.execute(sql: """
                CREATE TABLE paneClaudeAutoCompaction (
                  paneId TEXT PRIMARY KEY NOT NULL
                    REFERENCES pane(id) ON DELETE CASCADE,
                  windowTokens INTEGER NOT NULL
                    CHECK (typeof(windowTokens) = 'integer' AND windowTokens > 0)
                );
                """)
        }

        // Per-pane Codex sandbox network access (absence follows the global)
        // and the global default (NULL means Use Codex Settings). Unlike a
        // token range, the 0/1 domain cannot drift, so the CHECKs are strict.
        // Deleting the pane deletes its value through the foreign key.
        migrator.registerMigration("v21_codex_network_access") { db in
            try db.execute(sql: """
                CREATE TABLE paneCodexNetworkAccess (
                  paneId TEXT PRIMARY KEY NOT NULL
                    REFERENCES pane(id) ON DELETE CASCADE,
                  networkAccess INTEGER NOT NULL
                    CHECK (typeof(networkAccess) = 'integer' AND networkAccess IN (0, 1))
                );
                ALTER TABLE appState ADD COLUMN codexNetworkAccessDefault INTEGER
                  CHECK (codexNetworkAccessDefault IS NULL
                    OR (typeof(codexNetworkAccessDefault) = 'integer' AND codexNetworkAccessDefault IN (0, 1)));
                """)
        }

        // A standing "Always Allow for This Provider" approval for sending a
        // conversation to a custom origin, one row per provider. It lives in
        // its own table because the provider row is rewritten whole from
        // in-memory copies, which would revive a revoked approval. `kind` has
        // no CHECK so an unknown value degrades on read instead of failing the
        // load. Deleting the provider deletes its approval.
        migrator.registerMigration("v22_ai_provider_conversation_approval") { db in
            try db.execute(sql: """
                CREATE TABLE aiProviderConversationApproval (
                  providerId TEXT PRIMARY KEY NOT NULL
                    REFERENCES aiProvider(id) ON DELETE CASCADE,
                  kind TEXT NOT NULL,
                  scheme TEXT NOT NULL CHECK (scheme IN ('http', 'https')),
                  host TEXT NOT NULL CHECK (length(host) > 0),
                  effectivePort INTEGER NOT NULL
                    CHECK (typeof(effectivePort) = 'integer' AND effectivePort BETWEEN 1 AND 65535),
                  approvedAt TEXT NOT NULL
                );
                """)
        }

        return migrator
    }

    /// Test-only, unconditionally compiled (matching this codebase's
    /// existing `...ForTesting` convention rather than a `#if DEBUG` gate -
    /// see `PaneWorkspace.awaitTeardownsForTesting()` for the precedent).
    /// Migrates a fresh database at `fileURL` up to and including
    /// `"v2_worktree"` ONLY, deliberately stopping short of
    /// `"v3_worktree_disk_cleanup"`, and returns a ready `GRDBWorktreeStore`
    /// over it - lets a test insert a genuinely v2-era row, then re-open
    /// the SAME file through `KlassTermDatabase
    /// .open(fileURL:legacyRegistryURL:)` to run the REST of the real
    /// migrator, proving GRDB's own resumable-migration bookkeeping (not a
    /// hand-rolled substitute) carries that row forward with its three new
    /// columns reading `NULL`, never a backfilled default.
    ///
    /// **GRDB-free at the CALL SITE**, even though the return type
    /// (`GRDBWorktreeStore`) itself wraps a `DatabaseQueue` internally: a
    /// caller can hold and pass around a `GRDBWorktreeStore` value without
    /// ever writing `import GRDB`, since it only needs the `KlassTerm`
    /// module (already visible via `@testable import`) to name the type -
    /// this is what lets `KlassTermSchemaTests` use this helper while
    /// keeping its own stated "no file in this suite writes `import GRDB`"
    /// preference.
    ///
    /// `@MainActor`: `KlassTermDatabase.makeConfiguration()` and
    /// `GRDBWorktreeStore`'s own initializer are both main-actor isolated
    /// (the app target's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`
    /// default), so this helper - which is itself `nonisolated` only by
    /// virtue of sitting on a `nonisolated enum` - must say so explicitly.
    @MainActor
    static func worktreeStoreForTestingAtV2(fileURL: URL) throws -> GRDBWorktreeStore {
        let queue = try DatabaseQueue(path: fileURL.path, configuration: KlassTermDatabase.makeConfiguration())
        let migrator = KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox())
        try migrator.migrate(queue, upTo: "v2_worktree")
        return GRDBWorktreeStore(queue: queue)
    }

    /// P5.3, test-only, the `v3` sibling of `worktreeStoreForTestingAtV2`:
    /// migrates a fresh database at `fileURL` up to and including
    /// `"v3_worktree_disk_cleanup"` ONLY, stopping short of `"v4_window"`,
    /// and returns a ready `GRDBWorkstreamStore` over it - so a test can
    /// write genuinely v3-era `workstream` rows (no `windowId`, no
    /// `selectedPaneId` column yet), then re-open the SAME file through
    /// `KlassTermDatabase.open(...)` to run the rest of the real migrator
    /// and prove every pre-existing row reads both new columns as `NULL`
    /// (rows C8/W29). Same GRDB-free-at-the-call-site and `@MainActor`
    /// reasoning as the `v2` helper above.
    @MainActor
    static func workstreamStoreForTestingAtV3(fileURL: URL) throws -> GRDBWorkstreamStore {
        let queue = try DatabaseQueue(path: fileURL.path, configuration: KlassTermDatabase.makeConfiguration())
        let migrator = KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox())
        try migrator.migrate(queue, upTo: "v3_worktree_disk_cleanup")
        return GRDBWorkstreamStore(queue: queue)
    }

    /// Pane Actions slice 4, test seam: migrates the database at `fileURL`
    /// up to and including `migration` and no further, then closes it. Used
    /// to build a genuinely v5-era database before re-opening it through
    /// `KlassTermDatabase.open` (the `v6_environment_variable` upgrade
    /// test).
    @MainActor
    static func migrateForTesting(fileURL: URL, upTo migration: String) throws {
        let queue = try DatabaseQueue(path: fileURL.path, configuration: KlassTermDatabase.makeConfiguration())
        let migrator = KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox())
        try migrator.migrate(queue, upTo: migration)
    }

    /// Pane Actions slice 4, test seam for the V18 byte scan's positive
    /// control: a fully migrated database at `fileURL`, opened with the
    /// app's own configuration, and, when `secureDelete` is `false`, with
    /// `PRAGMA secure_delete = OFF` appended after it for every connection.
    /// The control proves the byte scan can see a residue at all; the
    /// production configuration is only ever the `secureDelete: true` one.
    @MainActor
    static func environmentVariableStoreForTesting(fileURL: URL, secureDelete: Bool) throws -> GRDBEnvironmentVariableStore {
        var configuration = KlassTermDatabase.makeConfiguration()
        if !secureDelete {
            configuration.prepareDatabase { db in
                try db.execute(sql: "PRAGMA secure_delete = OFF")
            }
        }
        let queue = try DatabaseQueue(path: fileURL.path, configuration: configuration)
        let migrator = KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox())
        try migrator.migrate(queue)
        return GRDBEnvironmentVariableStore(queue: queue)
    }

    /// Codex CLI Support (Slice A), test-only, the `v4` sibling of
    /// `workstreamStoreForTestingAtV3` above: migrates a fresh database at
    /// `fileURL` up to and including `"v4_window"` ONLY, stopping short of
    /// `v5_pane_cli`, and returns a ready `GRDBWorkstreamStore` over it - so
    /// a test can write genuinely v4-era `pane` rows (no `cli` column yet,
    /// necessarily by raw SQL, since `PaneRecord`'s `PersistableRecord`
    /// conformance now encodes `cli` into every INSERT's column list and a
    /// v4-schema table has no such column to receive it), then re-open the
    /// SAME file through `KlassTermDatabase.open(...)` to run the rest of
    /// the real migrator and prove `v5_pane_cli` backfills every one of them
    /// to `'claude'` (matrix row ST1). Same GRDB-free-at-the-call-site and
    /// `@MainActor` reasoning as the `v2` and `v3` helpers above.
    ///
    /// **Written faithfully rather than stubbed, deliberately.** It is test
    /// scaffolding, not the behaviour under test: every sentinel available
    /// to it (stopping at v3, returning a different store) would redden the
    /// PREMISE checks of the tests that use it rather than their outcome
    /// assertions, which is exactly the attribution the stub discipline
    /// exists to preserve. The behaviour under test lives in `v5_pane_cli`
    /// itself and in `CLIKind`'s raw values instead.
    @MainActor
    static func workstreamStoreForTestingAtV4(fileURL: URL) throws -> GRDBWorkstreamStore {
        let queue = try DatabaseQueue(path: fileURL.path, configuration: KlassTermDatabase.makeConfiguration())
        let migrator = KlassTermSchema.migrator(legacyRegistryURL: nil, importWarning: LegacyImportWarningBox())
        try migrator.migrate(queue, upTo: "v4_window")
        return GRDBWorkstreamStore(queue: queue)
    }
}
