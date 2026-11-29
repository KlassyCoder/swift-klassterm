import Foundation

/// Pure precedence (plan section 5.3): the definitions effective for one
/// pane, most specific enabled definition winning by exact name.
nonisolated enum MCPServerResolution {
    static func isSupportedDefinition(_ record: MCPServerRecord) -> Bool {
        (record.transport == .stdio || record.transport == .http)
            && MCPServerValidation.isValidServerName(record.name)
            && !MCPServerValidation.isReservedServerName(record.name)
    }

    static func isEligible(_ record: MCPServerRecord) -> Bool {
        record.isEnabled && isSupportedDefinition(record)
    }

    static func selected(_ records: [MCPServerRecord], ids: Set<UUID>) -> Result<[MCPServerRecord], MCPServerSpawnFailure> {
        let selected = records.filter { ids.contains($0.id) && isEligible($0) }
            .sorted { $0.name < $1.name }
        for (previous, next) in zip(selected, selected.dropFirst()) where previous.name == next.name {
            return .failure(.conflictingSelectedNames(next.name))
        }
        return .success(selected)
    }

    private static func scopeRank(_ scope: MCPServerScope, projectID: UUID?, workstreamID: WorkstreamID?) -> Int? {
        switch scope {
        case .global:
            return 0
        case .projects(let ids):
            guard let projectID else { return nil }
            return ids.contains(projectID) ? 1 : nil
        case .workstream(let id):
            return id == workstreamID ? 2 : nil
        }
    }

    /// Candidates are enabled records with a supported transport and a
    /// valid name, whose scope matches `projectID`/`workstreamID` exactly
    /// (global always matches). Within one name, the highest scope rank
    /// wins (workstream > project > global); ties resolve by the earliest
    /// `createdAt`, then the lowest id string (R14). Output sorted by name.
    static func effective(_ records: [MCPServerRecord], projectID: UUID?, workstreamID: WorkstreamID?) -> [MCPServerRecord] {
        var bestByName: [String: (record: MCPServerRecord, rank: Int)] = [:]
        for record in records {
            guard isEligible(record) else { continue }
            guard let rank = scopeRank(record.scope, projectID: projectID, workstreamID: workstreamID) else { continue }

            if let existing = bestByName[record.name] {
                if rank > existing.rank {
                    bestByName[record.name] = (record, rank)
                } else if rank == existing.rank {
                    if record.createdAt < existing.record.createdAt {
                        bestByName[record.name] = (record, rank)
                    } else if record.createdAt == existing.record.createdAt,
                              record.id.uuidString < existing.record.id.uuidString {
                        bestByName[record.name] = (record, rank)
                    }
                }
            } else {
                bestByName[record.name] = (record, rank)
            }
        }
        return bestByName.values.map(\.record).sorted { $0.name < $1.name }
    }
}
