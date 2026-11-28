import Foundation

/// MCP Server Definitions (plan sections 5.1 and 6): the value types every
/// other MCP server file shares.

/// Where a definition applies. Precedence at spawn is workstream, then
/// project, then global, by exact server name (plan section 5.3).
nonisolated enum MCPServerScope: Hashable, Sendable {
    case global
    case projects(Set<UUID>)
    case workstream(WorkstreamID)

    static func project(_ id: UUID) -> MCPServerScope { .projects([id]) }

    /// Names are reserved within a scope, including every shared project.
    func conflicts(with other: MCPServerScope) -> Bool {
        switch (self, other) {
        case (.global, .global):
            return true
        case (.projects(let ids), .projects(let otherIDs)):
            return !ids.isDisjoint(with: otherIDs)
        case (.workstream(let id), .workstream(let otherID)):
            return id == otherID
        default:
            return false
        }
    }
}

/// `stdio` or streamable `http`. Anything else read from a row (a newer
/// build's value, a hand edit) decodes to `.unsupported(raw)` rather than
/// failing the load (row R20).
///
/// `Hashable` (added at Settings, plan section 5.11): `MCPServerEditorSheet`'s
/// Transport `Picker` needs it for its selection binding - `Hashable`
/// requires nothing beyond the `Equatable` conformance this type already
/// had, so this is additive only.
nonisolated enum MCPTransport: Hashable, Sendable {
    case stdio
    case http
    case unsupported(String)

    /// `"stdio"`/`"http"` round-trip; anything else (a newer build's value,
    /// a hand edit) decodes to `.unsupported(raw)` rather than failing the
    /// load (row R20).
    init(rawValue: String) {
        switch rawValue {
        case "stdio": self = .stdio
        case "http": self = .http
        default: self = .unsupported(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .stdio: return "stdio"
        case .http: return "http"
        case .unsupported(let raw): return raw
        }
    }

    /// Amendment 1 finding 3: the ONE `MCPEntryKind` this transport actually
    /// carries - `.stdio` uses `.environment`; `.http` uses `.header`. `nil`
    /// for `.unsupported` (neither kind is ever stored, validated, measured,
    /// or resolved for it). The OTHER kind's entries, however they got onto
    /// a row (a stale editor draft, a hand edit), are never validated,
    /// stored, counted, or read from the Keychain - they do not exist as far
    /// as this transport is concerned.
    var usedEntryKind: MCPEntryKind? {
        switch self {
        case .stdio: return .environment
        case .http: return .header
        case .unsupported: return nil
        }
    }
}

nonisolated enum MCPEntryKind: String, Sendable, CaseIterable {
    case environment = "env"
    case header = "header"
}

/// One environment variable or header row of a definition. A secure entry
/// has `value == nil` (the value lives in the Keychain) and records its
/// byte length in `valueBytes` for the save-time cap.
nonisolated struct MCPServerEntry: Equatable, Sendable, Identifiable {
    let id: UUID
    var kind: MCPEntryKind
    var ordinal: Int
    var name: String
    var value: String?
    var isSecure: Bool
    var valueBytes: Int?
}

nonisolated struct MCPServerRecord: Equatable, Sendable, Identifiable {
    let id: UUID
    var scope: MCPServerScope
    var name: String
    var transport: MCPTransport
    var isEnabled: Bool
    var command: String?
    var arguments: [String]
    var url: String?
    var environment: [MCPServerEntry]
    var headers: [MCPServerEntry]
    let createdAt: Date
    var updatedAt: Date
}

/// One editable entry row. `existingEntryID` names the stored entry this
/// row edits (nil for a new row); a secure row with a blank `value` keeps
/// the stored value.
nonisolated struct MCPServerEntryDraft: Equatable, Sendable, Identifiable {
    var id: UUID
    var existingEntryID: UUID?
    var name: String
    var isSecure: Bool
    var value: String
}

nonisolated struct MCPServerDraft: Equatable, Sendable {
    var name: String
    var scope: MCPServerScope
    var transport: MCPTransport
    var isEnabled: Bool
    var command: String
    var arguments: [String]
    var url: String
    var environment: [MCPServerEntryDraft]
    var headers: [MCPServerEntryDraft]
}

nonisolated enum MCPServerValidationError: Error, Equatable, Sendable {
    case invalidName, reservedName, duplicateNameInScope, scopeNoLongerExists, serverLimitReached
    case missingCommand, commandTooLong, tooManyArguments, argumentTooLarge, containsNUL
    case invalidURL, urlTooLong
    case invalidEntryName(MCPEntryKind, String), duplicateEntryName(MCPEntryKind, String)
    case headerValueNotAllowed(String), valueTooLarge(String), tooManyEntries(MCPEntryKind)
    case missingValue(String), tooManySecureEntries
    case totalTooLarge(limit: Int, measured: Int)
    case unsupportedTransport
    /// Project Settings Modal (plan step 6): the membership verb was asked
    /// to change a global or workstream server for one project.
    case notProjectScoped
}

nonisolated enum MCPServerMutationOutcome: Equatable, Sendable {
    case saved(MCPServerRecord)
    case savedWithoutSecrets(MCPServerRecord, names: [String])
    case refused(MCPServerValidationError)
    case saveFailed(String)
}

/// The caps in plan section 3's table. Declarations, not behaviour.
nonisolated enum MCPServerLimits {
    static let maxServers = 64, maxNameBytes = 32, maxCommandBytes = 1_024, maxArguments = 64
    static let maxArgumentBytes = 32_768, maxEntriesPerKind = 32, maxSecureEntriesTotal = 64
    static let maxValueBytes = 32_768, maxURLBytes = 2_048, maxHeaderNameBytes = 256
    static let maxSpawnBytes = 131_072
}
