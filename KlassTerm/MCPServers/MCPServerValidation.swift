import Foundation

/// Pure validation for MCP server definitions and the save-time byte total
/// (plan sections 5.2 and 5.8).
nonisolated enum MCPServerValidation {
    static let reservedServerName = "klassterm"

    /// Amendment 1 finding 6: whether `name` is the reserved server name
    /// (`klassterm`, the sibling messaging server), in any case.
    static func isReservedServerName(_ name: String) -> Bool {
        name.lowercased() == reservedServerName
    }

    /// `[A-Za-z0-9_-]{1,32}`, counted in bytes - the intersection both CLIs
    /// accept (plan section 5.2, SP-M10).
    static func isValidServerName(_ name: String) -> Bool {
        let byteCount = name.utf8.count
        guard byteCount >= 1, byteCount <= MCPServerLimits.maxNameBytes else { return false }
        for scalar in name.unicodeScalars {
            let isValid = ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "-" || scalar == "_"
            if !isValid { return false }
        }
        return true
    }

    /// `UserEnvironment`'s name syntax, minus the pane's reserved list (a
    /// server may need its own `PATH`), plus the `KLASSTERM_MCP_` prefix
    /// ban (KlassTerm's own secret variables).
    static func isValidEnvironmentName(_ name: String) -> Bool {
        UserEnvironment.isValidName(name) && !name.hasPrefix("KLASSTERM_MCP_")
    }

    private static let headerTokenExtras: Set<Unicode.Scalar> = Set("!#$%&'*+-.^_`|~".unicodeScalars)

    /// RFC 7230 `tchar`, 1 to 256 bytes.
    static func isValidHeaderName(_ name: String) -> Bool {
        let byteCount = name.utf8.count
        guard byteCount >= 1, byteCount <= MCPServerLimits.maxHeaderNameBytes else { return false }
        for scalar in name.unicodeScalars {
            guard scalar.isASCII else { return false }
            let isAlnum = ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
            guard isAlnum || headerTokenExtras.contains(scalar) else { return false }
        }
        return true
    }

    private static func containsNUL(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value == 0 }
    }

    /// `oldEntries` is the stored record's own entries of this `kind`
    /// (Amendment 1 finding 2): a blank secure entry is allowed only when
    /// its stored counterpart - matched by `existingEntryID ?? id`, the same
    /// identity rule finding 1 requires of `diffEntries` - exists and is
    /// itself secure. A plain-to-Secure switch with a cleared value is
    /// therefore refused rather than silently moving the stored plain value
    /// into the Keychain.
    private static func validateEntries(_ entries: [MCPServerEntryDraft], kind: MCPEntryKind, oldEntries: [MCPServerEntry]) -> MCPServerValidationError? {
        guard entries.count <= MCPServerLimits.maxEntriesPerKind else { return .tooManyEntries(kind) }
        let oldByID = Dictionary(uniqueKeysWithValues: oldEntries.map { ($0.id, $0) })
        var seenNames: Set<String> = []
        for entry in entries {
            let nameIsValid = kind == .environment ? isValidEnvironmentName(entry.name) : isValidHeaderName(entry.name)
            guard nameIsValid else { return .invalidEntryName(kind, entry.name) }
            let comparableName = kind == .header ? entry.name.lowercased() : entry.name
            guard !seenNames.contains(comparableName) else { return .duplicateEntryName(kind, entry.name) }
            seenNames.insert(comparableName)

            if entry.value.isEmpty {
                // Plan 5.2, amended: an existing entry that is ALREADY
                // secure in storage may be left blank to keep its stored
                // value. Every other blank (a new secure entry, or a plain
                // entry switched to Secure) is missing its value.
                let matchID = entry.existingEntryID ?? entry.id
                if entry.isSecure, oldByID[matchID]?.isSecure == true { continue }
                return .missingValue(entry.name)
            }
            if let error = validateEntryValue(entry.value, name: entry.name, kind: kind) { return error }
        }
        return nil
    }

    static func validateEntryValue(_ value: String, name: String, kind: MCPEntryKind) -> MCPServerValidationError? {
        guard !value.isEmpty else { return .missingValue(name) }
        if containsNUL(value) { return .containsNUL }
        guard value.utf8.count <= MCPServerLimits.maxValueBytes else { return .valueTooLarge(name) }
        if kind == .header {
            for scalar in value.unicodeScalars {
                if scalar == "\t" { continue }
                if scalar.value < 0x20 || scalar.value == 0x7F { return .headerValueNotAllowed(name) }
            }
        }
        return nil
    }

    /// Amendment 1 finding 3: only the transport's OWN kind ever counts.
    private static func secureEntryCount(in record: MCPServerRecord) -> Int {
        switch record.transport.usedEntryKind {
        case .environment: return record.environment.filter(\.isSecure).count
        case .header: return record.headers.filter(\.isSecure).count
        case nil: return 0
        }
    }

    private static func secureEntryCount(in draft: MCPServerDraft) -> Int {
        switch draft.transport.usedEntryKind {
        case .environment: return draft.environment.filter(\.isSecure).count
        case .header: return draft.headers.filter(\.isSecure).count
        case nil: return 0
        }
    }

    /// Builds the `MCPServerEntry` rows a save of `drafts` (of `kind`) would
    /// produce, for the save-time byte measure only - an existing secure
    /// entry left blank keeps `oldRecord`'s stored `valueBytes`, matched by
    /// `existingEntryID ?? id` (finding 1's identity rule).
    private static func measurementEntries(_ drafts: [MCPServerEntryDraft], kind: MCPEntryKind, oldRecord: MCPServerRecord?) -> [MCPServerEntry] {
        drafts.enumerated().map { index, draft in
            let matchID = draft.existingEntryID ?? draft.id
            let bytes: Int
            let value: String?
            if draft.isSecure {
                value = nil
                if draft.value.isEmpty {
                    let pool = kind == .environment ? (oldRecord?.environment ?? []) : (oldRecord?.headers ?? [])
                    bytes = pool.first(where: { $0.id == matchID })?.valueBytes ?? 0
                } else {
                    bytes = draft.value.utf8.count
                }
            } else {
                value = draft.value
                bytes = draft.value.utf8.count
            }
            return MCPServerEntry(id: matchID, kind: kind, ordinal: index, name: draft.name, value: value, isSecure: draft.isSecure, valueBytes: bytes)
        }
    }

    /// Amendment 1 finding 3: the draft's UNUSED kind (whatever it carries
    /// while the editor is open) is never measured, matching what `add`/
    /// `update` actually store for it (nothing).
    private static func measurementRecord(_ draft: MCPServerDraft, editingID: UUID?, oldRecord: MCPServerRecord?) -> MCPServerRecord {
        let now = Date()
        let usedKind = draft.transport.usedEntryKind
        return MCPServerRecord(
            id: editingID ?? UUID(),
            scope: draft.scope,
            name: draft.name,
            transport: draft.transport,
            isEnabled: draft.isEnabled,
            command: draft.transport == .stdio ? draft.command : nil,
            arguments: draft.transport == .stdio ? draft.arguments : [],
            url: draft.transport == .http ? draft.url : nil,
            environment: measurementEntries(usedKind == .environment ? draft.environment : [], kind: .environment, oldRecord: oldRecord),
            headers: measurementEntries(usedKind == .header ? draft.headers : [], kind: .header, oldRecord: oldRecord),
            createdAt: oldRecord?.createdAt ?? now,
            updatedAt: now
        )
    }

    /// Project Settings Modal (plan step 8, SP4): whether adding
    /// `projectID` to server `serverID` (named `name`) would give that
    /// project two servers with one name. The one gate the membership verb
    /// and the modal's row model share. An unassigned server (empty set)
    /// conflicts with nothing.
    static func wouldConflict(serverID: UUID, name: String, addingProject projectID: UUID, in servers: [MCPServerRecord]) -> Bool {
        servers.contains { $0.id != serverID && $0.name == name && $0.scope.conflicts(with: .projects([projectID])) }
    }

    static func validate(
        _ draft: MCPServerDraft,
        editingID: UUID?,
        existing: [MCPServerRecord],
        liveProjectIDs: Set<UUID>,
        liveWorkstreamIDs: Set<WorkstreamID>
    ) -> MCPServerValidationError? {
        // R17: checked BEFORE the character rule.
        if isReservedServerName(draft.name) { return .reservedName }
        guard isValidServerName(draft.name) else { return .invalidName }

        switch draft.scope {
        case .global:
            break
        case .projects(let ids):
            guard ids.isSubset(of: liveProjectIDs) else { return .scopeNoLongerExists }
        case .workstream(let id):
            guard liveWorkstreamIDs.contains(id) else { return .scopeNoLongerExists }
        }

        if existing.contains(where: { $0.id != editingID && $0.name == draft.name && $0.scope.conflicts(with: draft.scope) }) {
            return .duplicateNameInScope
        }

        let oldRecord = editingID.flatMap { id in existing.first(where: { $0.id == id }) }

        if editingID == nil, existing.count >= MCPServerLimits.maxServers {
            return .serverLimitReached
        }

        if let error = validateConnection(draft, oldRecord: oldRecord) { return error }

        let existingSecureCount = existing.filter { $0.id != editingID }.reduce(0) { $0 + secureEntryCount(in: $1) }
        if existingSecureCount + secureEntryCount(in: draft) > MCPServerLimits.maxSecureEntriesTotal {
            return .tooManySecureEntries
        }

        let measured = measurementRecord(draft, editingID: editingID, oldRecord: oldRecord)
        let afterRecords = existing.filter { $0.id != editingID } + [measured]
        let total = saveTimeBytes(afterRecords)
        if total > MCPServerLimits.maxSpawnBytes {
            return .totalTooLarge(limit: MCPServerLimits.maxSpawnBytes, measured: total)
        }

        return nil
    }

    static func validateConnection(_ draft: MCPServerDraft, oldRecord: MCPServerRecord?) -> MCPServerValidationError? {
        switch draft.transport {
        case .stdio:
            let trimmedCommand = draft.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCommand.isEmpty else { return .missingCommand }
            if containsNUL(draft.command) { return .containsNUL }
            guard draft.command.utf8.count <= MCPServerLimits.maxCommandBytes else { return .commandTooLong }
            guard draft.arguments.count <= MCPServerLimits.maxArguments else { return .tooManyArguments }
            for argument in draft.arguments {
                if containsNUL(argument) { return .containsNUL }
                guard argument.utf8.count <= MCPServerLimits.maxArgumentBytes else { return .argumentTooLarge }
            }
        case .http:
            guard !draft.url.isEmpty else { return .invalidURL }
            guard draft.url.utf8.count <= MCPServerLimits.maxURLBytes else { return .urlTooLong }
            for scalar in draft.url.unicodeScalars where scalar.value <= 0x20 || scalar.value == 0x7F {
                return .invalidURL
            }
            guard let components = URLComponents(string: draft.url),
                  let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = components.host, !host.isEmpty
            else {
                return .invalidURL
            }
        case .unsupported:
            return .unsupportedTransport
        }

        // Amendment 1 finding 3: only the kind this draft's OWN transport
        // uses is ever validated; whatever the other kind carries (a stale
        // editor draft kept while switching transports) is invisible here.
        let usedKind = draft.transport.usedEntryKind
        if let error = validateEntries(usedKind == .environment ? draft.environment : [], kind: .environment, oldEntries: oldRecord?.environment ?? []) { return error }
        if let error = validateEntries(usedKind == .header ? draft.headers : [], kind: .header, oldEntries: oldRecord?.headers ?? []) { return error }

        return nil
    }

    /// The Codex `-c` argv plus MCP secret environment entries every ENABLED
    /// definition in `records` would cost (plan section 5.8) - reuses
    /// `MCPLaunchConfig`'s own encoders so this measure can never drift from
    /// what a real spawn actually emits. Secret ordinals are assigned in the
    /// same deterministic order `resolveForSpawn` uses (by server name, then
    /// environment entries then headers, each in ordinal order), over every
    /// enabled record regardless of scope.
    static func saveTimeBytes(_ records: [MCPServerRecord]) -> Int {
        let enabled = records.filter(\.isEnabled).sorted { $0.name < $1.name }
        var secretEntries: [EnvironmentEntry] = []
        var ordinal = 0

        func resolve(_ entries: [MCPServerEntry]) -> [MCPResolvedEntry] {
            entries.sorted { $0.ordinal < $1.ordinal }.map { entry in
                if entry.isSecure {
                    ordinal += 1
                    let variableName = MCPLaunchConfig.secretVariableName(ordinal: ordinal)
                    secretEntries.append(EnvironmentEntry(variableName, String(repeating: "x", count: entry.valueBytes ?? 0)))
                    return MCPResolvedEntry(name: entry.name, value: .environmentVariable(variableName))
                } else {
                    return MCPResolvedEntry(name: entry.name, value: .literal(entry.value ?? ""))
                }
            }
        }

        let servers = enabled.map { record -> MCPResolvedServer in
            // Amendment 1 finding 3: only the transport's own kind is ever
            // measured - a hidden entry in the other kind (however it got
            // there) costs nothing.
            let usedKind = record.transport.usedEntryKind
            return MCPResolvedServer(
                name: record.name,
                transport: record.transport,
                command: record.command,
                arguments: record.arguments,
                url: record.url,
                environment: resolve(usedKind == .environment ? record.environment : []),
                headers: resolve(usedKind == .header ? record.headers : [])
            )
        }
        let codexArguments = MCPLaunchConfig.codexArguments(servers)
        return MCPLaunchConfig.spawnBytes(codexArguments: codexArguments, secretEntries: secretEntries)
    }
}
