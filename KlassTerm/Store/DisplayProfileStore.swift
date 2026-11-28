import Foundation
import GRDB

/// Pane Actions slice 7: everything the display-profile registry persists.
struct DisplayProfileSnapshot: Equatable, Sendable {
    var profiles: [DisplayProfileRecord]
    var globalProfileID: DisplayProfileID?
    var projectAssignments: [UUID: DisplayProfileID]
    var windowAssignments: [WindowID: DisplayProfileID]

    static let empty = DisplayProfileSnapshot(profiles: [], globalProfileID: nil, projectAssignments: [:], windowAssignments: [:])
}

@MainActor
protocol DisplayProfileStore {
    func loadAll() throws -> DisplayProfileSnapshot
    func upsert(_ profile: DisplayProfileRecord) throws
    /// Deleting a profile cascades its project and window assignments and
    /// sets the global reference to null (row P3).
    func delete(id: DisplayProfileID) throws
    func setGlobal(_ id: DisplayProfileID?) throws
    func setProject(_ projectID: UUID, to id: DisplayProfileID?) throws
    func setWindow(_ windowID: WindowID, to id: DisplayProfileID?) throws
}

/// The GRDB store over migration `v8_display_profile`'s tables. Foreign keys
/// do the cross-table cleanup: a removed project or a deleted profile takes
/// its assignment rows with it, which is why this is GRDB and not SwiftData
/// (plan section 4.7).
@MainActor
struct GRDBDisplayProfileStore: DisplayProfileStore {
    let queue: DatabaseQueue

    func loadAll() throws -> DisplayProfileSnapshot {
        try queue.read { db in
            let profiles = try DisplayProfileRecord.order(Column("createdAt"), Column("id")).fetchAll(db)
            let global: DisplayProfileID? = try DisplayProfileID.fetchOne(db, sql: "SELECT globalDisplayProfileId FROM appState WHERE id = 1")
            var projects: [UUID: DisplayProfileID] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT projectId, profileId FROM projectDisplayProfile") {
                if let projectID = UUID.fromDatabaseValue(row["projectId"]), let profileID = DisplayProfileID.fromDatabaseValue(row["profileId"]) {
                    projects[projectID] = profileID
                }
            }
            var windows: [WindowID: DisplayProfileID] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT windowId, profileId FROM windowDisplayProfile") {
                if let windowID = WindowID.fromDatabaseValue(row["windowId"]), let profileID = DisplayProfileID.fromDatabaseValue(row["profileId"]) {
                    windows[windowID] = profileID
                }
            }
            return DisplayProfileSnapshot(profiles: profiles, globalProfileID: global, projectAssignments: projects, windowAssignments: windows)
        }
    }

    func upsert(_ profile: DisplayProfileRecord) throws {
        try queue.write { db in
            try profile.save(db)
        }
    }

    func delete(id: DisplayProfileID) throws {
        try queue.write { db in
            _ = try DisplayProfileRecord.deleteOne(db, key: id.databaseValue)
        }
    }

    func setGlobal(_ id: DisplayProfileID?) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE appState SET globalDisplayProfileId = ? WHERE id = 1", arguments: [id])
        }
    }

    func setProject(_ projectID: UUID, to id: DisplayProfileID?) throws {
        try queue.write { db in
            let key = projectID.uuidString.lowercased()
            if let id {
                try db.execute(sql: "INSERT INTO projectDisplayProfile (projectId, profileId) VALUES (?, ?) ON CONFLICT(projectId) DO UPDATE SET profileId = excluded.profileId", arguments: [key, id])
            } else {
                try db.execute(sql: "DELETE FROM projectDisplayProfile WHERE projectId = ?", arguments: [key])
            }
        }
    }

    func setWindow(_ windowID: WindowID, to id: DisplayProfileID?) throws {
        try queue.write { db in
            if let id {
                try db.execute(sql: "INSERT INTO windowDisplayProfile (windowId, profileId) VALUES (?, ?) ON CONFLICT(windowId) DO UPDATE SET profileId = excluded.profileId", arguments: [windowID, id])
            } else {
                try db.execute(sql: "DELETE FROM windowDisplayProfile WHERE windowId = ?", arguments: [windowID])
            }
        }
    }
}

/// For a workspace over the in-memory placeholder database, which has no
/// tables (the same reason `InMemoryEnvironmentVariableStore` exists).
@MainActor
final class InMemoryDisplayProfileStore: DisplayProfileStore {
    private var snapshot = DisplayProfileSnapshot.empty

    init() {}

    func loadAll() throws -> DisplayProfileSnapshot {
        snapshot
    }

    func upsert(_ profile: DisplayProfileRecord) throws {
        if let index = snapshot.profiles.firstIndex(where: { $0.id == profile.id }) {
            snapshot.profiles[index] = profile
        } else {
            snapshot.profiles.append(profile)
        }
    }

    func delete(id: DisplayProfileID) throws {
        snapshot.profiles.removeAll { $0.id == id }
        snapshot.projectAssignments = snapshot.projectAssignments.filter { $0.value != id }
        snapshot.windowAssignments = snapshot.windowAssignments.filter { $0.value != id }
        if snapshot.globalProfileID == id {
            snapshot.globalProfileID = nil
        }
    }

    func setGlobal(_ id: DisplayProfileID?) throws {
        snapshot.globalProfileID = id
    }

    func setProject(_ projectID: UUID, to id: DisplayProfileID?) throws {
        snapshot.projectAssignments[projectID] = id
    }

    func setWindow(_ windowID: WindowID, to id: DisplayProfileID?) throws {
        snapshot.windowAssignments[windowID] = id
    }
}
