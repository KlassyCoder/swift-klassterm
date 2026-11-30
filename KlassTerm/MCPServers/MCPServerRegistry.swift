import Foundation
import Observation
import os

/// The app-wide MCP server definitions (plan sections 5.3 and 5.7): the
/// two-store operations (rows, then Keychain items under the
/// `"<bundle id>.mcp-server"` service), the tombstone sweep, the read-only
/// contract, and the per-spawn resolution.
///
/// **Scope liveness is not this registry's job.** `add`/`update` validate a
/// draft's OWN named scope as trivially live (this type holds no reference
/// to `ProjectRegistry`/`WorkstreamRegistry` to check otherwise) - the real
/// "is this project or workstream still live" check (R59) is the settings
/// model's job at save time, which does hold both registries.
@MainActor
@Observable
final class MCPServerRegistry {
    private(set) var servers: [MCPServerRecord] = []
    private(set) var isReadOnly: Bool
    private(set) var loadFailure: String?

    var duplicateDefinitionLabels: [UUID: String] {
        let definitionsByName = Dictionary(grouping: servers, by: \.name)
        var labels: [UUID: String] = [:]
        for definitions in definitionsByName.values where definitions.count > 1 {
            for definition in definitions {
                labels[definition.id] = "Definition ID \(definition.id.uuidString)"
            }
        }
        return labels
    }

    @ObservationIgnored private let store: any MCPServerStore
    @ObservationIgnored private let secureStore: any SecureValueStore

    private static let readOnlyMessage = "MCP server settings are read-only."

    init(store: any MCPServerStore, secureStore: any SecureValueStore, isReadOnly: Bool) {
        self.store = store
        self.secureStore = secureStore
        self.isReadOnly = isReadOnly
    }

    static func keychainService(bundleIdentifier: String) -> String {
        "\(bundleIdentifier).mcp-server"
    }

    static func account(forEntry id: UUID) -> String {
        id.uuidString.lowercased()
    }

    private static func describe(_ error: SecureValueError) -> String {
        switch error {
        case .notFound:
            return "not found"
        case .interactionRequired:
            return "requires unlocking the Keychain"
        case .denied(let status):
            return "OSStatus \(status)"
        case .unexpected(let status):
            return "OSStatus \(status)"
        }
    }

    private func liveIDs(for scope: MCPServerScope) -> (projects: Set<UUID>, workstreams: Set<WorkstreamID>) {
        switch scope {
        case .global:
            return ([], [])
        case .projects(let ids):
            return (ids, [])
        case .workstream(let id):
            return ([], [id])
        }
    }

    // MARK: - Load

    func load() {
        do {
            servers = try store.loadAll()
            loadFailure = nil
        } catch {
            servers = []
            isReadOnly = true
            loadFailure = "Could not load MCP servers."
            // Never interpolate `error` (the environment registry's own
            // precedent): a row-decoding error can quote the row it failed
            // on.
            Log.store.error("MCPServerRegistry: load failed")
        }
    }

    // MARK: - Entry diffing (shared by add/update)

    private func buildNewEntries(_ drafts: [MCPServerEntryDraft], kind: MCPEntryKind) -> (entries: [MCPServerEntry], secretsToWrite: [(id: UUID, name: String, value: String)]) {
        var entries: [MCPServerEntry] = []
        var secretsToWrite: [(id: UUID, name: String, value: String)] = []
        for (index, draft) in drafts.enumerated() {
            let entryID = draft.id
            if draft.isSecure {
                entries.append(MCPServerEntry(id: entryID, kind: kind, ordinal: index, name: draft.name, value: nil, isSecure: true, valueBytes: draft.value.utf8.count))
                secretsToWrite.append((id: entryID, name: draft.name, value: draft.value))
            } else {
                entries.append(MCPServerEntry(id: entryID, kind: kind, ordinal: index, name: draft.name, value: draft.value, isSecure: false, valueBytes: draft.value.utf8.count))
            }
        }
        return (entries, secretsToWrite)
    }

    private struct EntryDiff {
        let entries: [MCPServerEntry]
        let secretsToWrite: [(id: UUID, name: String, value: String)]
        let tombstoneAccounts: [String]
        let hadPlainToSecureSwitch: Bool
    }

    /// Diffs `drafts` (of `kind`) against `oldEntries` (the stored
    /// record's own entries of that kind): kept entries keep their id;
    /// removed secure entries and secure-to-plain switches are tombstoned;
    /// new secure entries and re-typed existing ones are queued to write.
    private func diffEntries(_ drafts: [MCPServerEntryDraft], kind: MCPEntryKind, oldEntries: [MCPServerEntry]) -> EntryDiff {
        var entries: [MCPServerEntry] = []
        var secretsToWrite: [(id: UUID, name: String, value: String)] = []
        var tombstones: [String] = []
        var hadSwitch = false
        let oldByID = Dictionary(uniqueKeysWithValues: oldEntries.map { ($0.id, $0) })
        var keptIDs: Set<UUID> = []

        for (index, draft) in drafts.enumerated() {
            // Amendment 1 finding 1: identity is the STORED id, however the
            // draft carries it - a fresh `add` stores each entry under
            // `draft.id` (never assigning `existingEntryID`), so a retry
            // that resubmits the same drafts must still find its own
            // already-persisted entry by `draft.id` alone. Looking this up
            // ONLY through `existingEntryID` treated every such entry as
            // removed and tombstoned its own just-written Keychain item.
            let entryID = draft.existingEntryID ?? draft.id
            let oldEntry = oldByID[entryID]
            if oldEntry != nil { keptIDs.insert(entryID) }

            if draft.isSecure {
                if draft.value.isEmpty, let oldEntry {
                    // Plan 5.2: an existing secure entry left blank keeps
                    // its stored value - no write, no tombstone.
                    entries.append(MCPServerEntry(id: entryID, kind: kind, ordinal: index, name: draft.name, value: nil, isSecure: true, valueBytes: oldEntry.valueBytes))
                } else {
                    entries.append(MCPServerEntry(id: entryID, kind: kind, ordinal: index, name: draft.name, value: nil, isSecure: true, valueBytes: draft.value.utf8.count))
                    secretsToWrite.append((id: entryID, name: draft.name, value: draft.value))
                    if let oldEntry, !oldEntry.isSecure {
                        hadSwitch = true
                    }
                }
            } else {
                entries.append(MCPServerEntry(id: entryID, kind: kind, ordinal: index, name: draft.name, value: draft.value, isSecure: false, valueBytes: draft.value.utf8.count))
                if let oldEntry, oldEntry.isSecure {
                    // Secure to plain: tombstone the old account.
                    tombstones.append(Self.account(forEntry: oldEntry.id))
                }
            }
        }

        for oldEntry in oldEntries where oldEntry.isSecure && !keptIDs.contains(oldEntry.id) {
            tombstones.append(Self.account(forEntry: oldEntry.id))
        }

        return EntryDiff(entries: entries, secretsToWrite: secretsToWrite, tombstoneAccounts: tombstones, hadPlainToSecureSwitch: hadSwitch)
    }

    /// Writes `value` under `entryID`'s account, clearing any pending
    /// tombstone for it on success (an account that becomes secure again
    /// must not stay marked for deletion). Returns whether it succeeded.
    private func writeSecureValue(entryID: UUID, name: String, recordName: String, value: String) -> Bool {
        let account = Self.account(forEntry: entryID)
        do {
            try secureStore.write(account: account, value: value, label: "KlassTerm: \(recordName) \(name)")
            try? store.deleteTombstone(account: account)
            return true
        } catch {
            return false
        }
    }

    /// Deletes `account`'s Keychain item, treating `.notFound` as resolved
    /// (the item is already gone). Returns whether the caller may now clear
    /// the tombstone protecting `account`.
    private func deleteSecureItem(account: String) -> Bool {
        do {
            try secureStore.delete(account: account)
            return true
        } catch SecureValueError.notFound {
            return true
        } catch {
            return false
        }
    }

    private func recordFromDraft(id: UUID, draft: MCPServerDraft, environment: [MCPServerEntry], headers: [MCPServerEntry], createdAt: Date, updatedAt: Date) -> MCPServerRecord {
        MCPServerRecord(
            id: id,
            scope: draft.scope,
            name: draft.name,
            transport: draft.transport,
            isEnabled: draft.isEnabled,
            command: draft.transport == .stdio ? draft.command : nil,
            arguments: draft.transport == .stdio ? draft.arguments : [],
            url: draft.transport == .http ? draft.url : nil,
            environment: environment,
            headers: headers,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    // MARK: - Test Connection

    private static let probeOwnedHeaders: Set<String> = [
        "accept", "connection", "content-length", "content-type", "expect", "host",
        "keep-alive", "mcp-protocol-version", "mcp-session-id", "proxy-connection",
        "te", "trailer", "transfer-encoding", "upgrade",
    ]

    func connectionTestConfiguration(
        for draft: MCPServerDraft,
        editingID: UUID?,
        baseline: MCPServerRecord?
    ) -> Result<MCPConnectionTestConfiguration, MCPConnectionTestFailure> {
        if let editingID {
            guard baseline?.id == editingID, servers.first(where: { $0.id == editingID }) == baseline else {
                return .failure(.settingsChanged)
            }
        }
        guard let kind = draft.transport.usedEntryKind else { return .failure(.invalidConfiguration) }
        let entries = kind == .environment ? draft.environment : draft.headers
        let oldRecord = editingID != nil && baseline?.transport == draft.transport ? baseline : nil
        if let error = MCPServerValidation.validateConnection(draft, oldRecord: oldRecord) {
            if case .missingValue(let name) = error, entries.contains(where: { $0.name == name && $0.isSecure }) {
                return .failure(.missingCredential)
            }
            return .failure(.invalidConfiguration)
        }

        let endpoint: URL?
        let command: String
        var requestBytes: Int
        if draft.transport == .http {
            guard let components = URLComponents(string: draft.url), components.user == nil, components.password == nil,
                  let url = components.url,
                  !entries.contains(where: { Self.probeOwnedHeaders.contains($0.name.lowercased()) })
            else { return .failure(.invalidConfiguration) }
            endpoint = url
            command = ""
            requestBytes = draft.url.utf8.count + 1
        } else {
            endpoint = nil
            command = draft.command.trimmingCharacters(in: .whitespacesAndNewlines)
            requestBytes = draft.command.utf8.count + 1
            for argument in draft.arguments {
                requestBytes += argument.utf8.count + 1
            }
        }
        // Each configured name/value includes a separator and a terminator.
        // Blanks contribute their actual UTF-8 byte count once resolved below.
        for entry in entries {
            requestBytes += entry.name.utf8.count + entry.value.utf8.count + 2
        }
        guard requestBytes <= MCPServerLimits.maxSpawnBytes else { return .failure(.invalidConfiguration) }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultPath = ChildEnvironment.pathEntries(homeDirectory: home.path).joined(separator: ":")
        var resolved = entries
        if entries.contains(where: { $0.value.isEmpty }) {
            guard let oldRecord else { return .failure(.missingCredential) }
            let oldEntries = kind == .environment ? oldRecord.environment : oldRecord.headers
            let retainedIDs = entries.filter { $0.value.isEmpty }.map { $0.existingEntryID ?? $0.id }
            guard retainedIDs.allSatisfy({ id in oldEntries.contains { $0.id == id && $0.kind == kind && $0.isSecure } })
            else { return .failure(.missingCredential) }
            guard Self.probeDestinationMatches(draft, command: command, stored: oldRecord, defaultPath: defaultPath) else {
                return .failure(.credentialDestinationChanged)
            }

            var retainedValues: [UUID: String] = [:]
            for index in resolved.indices where resolved[index].value.isEmpty {
                let entry = resolved[index]
                let id = entry.existingEntryID ?? entry.id
                let value: String
                if let cached = retainedValues[id] {
                    value = cached
                } else {
                    guard case .success(let storedValue) = secureStore.read(account: Self.account(forEntry: id), allowUserInteraction: false),
                          !storedValue.isEmpty
                    else { return .failure(.missingCredential) }
                    guard MCPServerValidation.validateEntryValue(storedValue, name: entry.name, kind: kind) == nil else {
                        return .failure(.invalidConfiguration)
                    }
                    value = storedValue
                    retainedValues[id] = value
                }
                requestBytes += value.utf8.count
                guard requestBytes <= MCPServerLimits.maxSpawnBytes else { return .failure(.invalidConfiguration) }
                resolved[index].value = value
            }
        }

        let values = Dictionary(uniqueKeysWithValues: resolved.map { ($0.name, $0.value) })
        if let endpoint { return .success(.http(url: endpoint, headers: values)) }
        let environment = ["HOME": home.path, "PATH": defaultPath].merging(values) { _, configured in configured }
        return .success(.stdio(command: command, arguments: draft.arguments, environment: environment, workingDirectory: home))
    }

    private static func probeDestinationMatches(_ draft: MCPServerDraft, command: String, stored: MCPServerRecord, defaultPath: String) -> Bool {
        if draft.transport == .http {
            guard let storedURL = stored.url, let old = URLComponents(string: storedURL),
                  let new = URLComponents(string: draft.url), let scheme = old.scheme?.lowercased(),
                  scheme == new.scheme?.lowercased(), old.host?.lowercased() == new.host?.lowercased()
            else { return false }
            let defaultPort = scheme == "https" ? 443 : 80
            return (old.port ?? defaultPort) == (new.port ?? defaultPort)
        }

        guard let oldCommand = stored.command?.trimmingCharacters(in: .whitespacesAndNewlines),
              command.utf8.elementsEqual(oldCommand.utf8),
              draft.arguments.elementsEqual(stored.arguments, by: { $0.utf8.elementsEqual($1.utf8) })
        else { return false }

        let oldPath = stored.environment.first { $0.name == "PATH" }
        let newPath = draft.environment.first { $0.name == "PATH" }
        if oldPath?.isSecure == true {
            // The same retained PATH is compatible without reading any
            // Keychain item before the destination decision.
            guard let newPath, newPath.isSecure, newPath.value.isEmpty else { return false }
            return (newPath.existingEntryID ?? newPath.id) == oldPath?.id
        }
        let oldValue = oldPath?.value ?? defaultPath
        if newPath?.isSecure == true, newPath?.value.isEmpty == true { return false }
        return (newPath?.value ?? defaultPath).utf8.elementsEqual(oldValue.utf8)
    }

    // MARK: - Mutations

    func add(_ draft: MCPServerDraft) -> MCPServerMutationOutcome {
        guard !isReadOnly else { return .saveFailed(Self.readOnlyMessage) }
        let live = liveIDs(for: draft.scope)
        if let error = MCPServerValidation.validate(draft, editingID: nil, existing: servers, liveProjectIDs: live.projects, liveWorkstreamIDs: live.workstreams) {
            return .refused(error)
        }

        // Amendment 1 finding 3: the unused kind (whatever it carries, e.g.
        // a stale editor draft from before a transport switch) is never
        // stored.
        let usedKind = draft.transport.usedEntryKind
        let environment = buildNewEntries(usedKind == .environment ? draft.environment : [], kind: .environment)
        let headers = buildNewEntries(usedKind == .header ? draft.headers : [], kind: .header)
        let now = Date()
        let record = recordFromDraft(id: UUID(), draft: draft, environment: environment.entries, headers: headers.entries, createdAt: now, updatedAt: now)

        do {
            try store.insert(record)
        } catch {
            return .saveFailed("could not save the server")
        }
        servers.append(record)

        var failedNames: [String] = []
        for secret in environment.secretsToWrite + headers.secretsToWrite {
            if !writeSecureValue(entryID: secret.id, name: secret.name, recordName: record.name, value: secret.value) {
                failedNames.append(secret.name)
            }
        }
        return failedNames.isEmpty ? .saved(record) : .savedWithoutSecrets(record, names: failedNames)
    }

    func update(id: UUID, draft: MCPServerDraft) -> MCPServerMutationOutcome {
        guard !isReadOnly else { return .saveFailed(Self.readOnlyMessage) }
        guard let index = servers.firstIndex(where: { $0.id == id }) else {
            return .saveFailed("this server no longer exists")
        }
        let oldRecord = servers[index]
        let live = liveIDs(for: draft.scope)
        if let error = MCPServerValidation.validate(draft, editingID: id, existing: servers, liveProjectIDs: live.projects, liveWorkstreamIDs: live.workstreams) {
            return .refused(error)
        }

        // Amendment 1 finding 3: the unused kind is diffed against an EMPTY
        // draft list, so every stored entry of that kind (a stdio server
        // switched to HTTP, say) is dropped, its secure ones tombstoned then
        // deleted - regardless of what the draft still carries for it.
        let usedKind = draft.transport.usedEntryKind
        let environmentDiff = diffEntries(usedKind == .environment ? draft.environment : [], kind: .environment, oldEntries: oldRecord.environment)
        let headerDiff = diffEntries(usedKind == .header ? draft.headers : [], kind: .header, oldEntries: oldRecord.headers)
        // Amendment 1 finding 1, the second guard: an account never
        // appears in both lists - a save can never write and then tombstone
        // (and delete) the very item it just wrote.
        let secretsToWriteAccounts = Set((environmentDiff.secretsToWrite + headerDiff.secretsToWrite).map { Self.account(forEntry: $0.id) })
        let tombstoneAccounts = (environmentDiff.tombstoneAccounts + headerDiff.tombstoneAccounts).filter { !secretsToWriteAccounts.contains($0) }
        let checkpointWAL = environmentDiff.hadPlainToSecureSwitch || headerDiff.hadPlainToSecureSwitch
        let updatedRecord = recordFromDraft(id: id, draft: draft, environment: environmentDiff.entries, headers: headerDiff.entries, createdAt: oldRecord.createdAt, updatedAt: Date())

        do {
            try store.update(updatedRecord, tombstoning: tombstoneAccounts, checkpointWAL: checkpointWAL)
        } catch {
            return .saveFailed("could not save the server")
        }
        servers[index] = updatedRecord

        var failedNames: [String] = []
        for secret in environmentDiff.secretsToWrite + headerDiff.secretsToWrite {
            if !writeSecureValue(entryID: secret.id, name: secret.name, recordName: updatedRecord.name, value: secret.value) {
                failedNames.append(secret.name)
            }
        }
        for account in tombstoneAccounts where deleteSecureItem(account: account) {
            try? store.deleteTombstone(account: account)
        }
        return failedNames.isEmpty ? .saved(updatedRecord) : .savedWithoutSecrets(updatedRecord, names: failedNames)
    }

    func setEnabled(id: UUID, _ enabled: Bool) -> MCPServerMutationOutcome {
        guard !isReadOnly else { return .saveFailed(Self.readOnlyMessage) }
        guard let index = servers.firstIndex(where: { $0.id == id }) else {
            return .saveFailed("this server no longer exists")
        }
        var record = servers[index]
        if enabled {
            if case .unsupported = record.transport { return .refused(.unsupportedTransport) }
            var candidate = record
            candidate.isEnabled = true
            let candidateServers = servers.map { $0.id == id ? candidate : $0 }
            let measured = MCPServerValidation.saveTimeBytes(candidateServers)
            if measured > MCPServerLimits.maxSpawnBytes {
                return .refused(.totalTooLarge(limit: MCPServerLimits.maxSpawnBytes, measured: measured))
            }
        }
        record.isEnabled = enabled
        record.updatedAt = Date()
        do {
            try store.update(record, tombstoning: [], checkpointWAL: false)
        } catch {
            return .saveFailed("could not save the server")
        }
        servers[index] = record
        return .saved(record)
    }

    /// Project Settings Modal (plan step 8, Amendment 1 D1): adds or
    /// removes one project from a project-scoped server's set, changing
    /// nothing but `scope` and `updatedAt`; an empty result is saved like
    /// any other. Membership only: no secure-store call, no tombstone, so
    /// entry ids and Keychain accounts survive. Transport is checked before
    /// scope (a corrupt row decodes as `.projects([])` and must never be
    /// written). Liveness of `projectID` is the caller's job.
    func setProjectAssignment(serverID: UUID, projectID: UUID, assigned: Bool) -> MCPServerMutationOutcome {
        guard !isReadOnly else { return .saveFailed(Self.readOnlyMessage) }
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else {
            return .saveFailed("this server no longer exists")
        }
        var record = servers[index]
        if case .unsupported = record.transport { return .refused(.unsupportedTransport) }
        if MCPServerValidation.isReservedServerName(record.name) { return .refused(.reservedName) }
        if !MCPServerValidation.isValidServerName(record.name) { return .refused(.invalidName) }
        guard case .projects(let ids) = record.scope else { return .refused(.notProjectScoped) }
        var newIDs = ids
        if assigned { newIDs.insert(projectID) } else { newIDs.remove(projectID) }
        if newIDs == ids { return .saved(record) }
        if assigned,
           MCPServerValidation.wouldConflict(serverID: serverID, name: record.name, addingProject: projectID, in: servers) {
            return .refused(.duplicateNameInScope)
        }
        record.scope = .projects(newIDs)
        record.updatedAt = Date()
        do {
            try store.update(record, tombstoning: [], checkpointWAL: false)
        } catch {
            return .saveFailed("could not save the server")
        }
        servers[index] = record
        return .saved(record)
    }

    func remove(id: UUID) -> MCPServerMutationOutcome {
        guard !isReadOnly else { return .saveFailed(Self.readOnlyMessage) }
        guard let record = servers.first(where: { $0.id == id }) else {
            return .saveFailed("this server no longer exists")
        }
        let tombstoneAccounts = (record.environment + record.headers).filter(\.isSecure).map { Self.account(forEntry: $0.id) }
        do {
            try store.delete(id: id, tombstoning: tombstoneAccounts)
        } catch {
            return .saveFailed("could not delete the server")
        }
        servers.removeAll { $0.id == id }
        for account in tombstoneAccounts where deleteSecureItem(account: account) {
            try? store.deleteTombstone(account: account)
        }
        return .saved(record)
    }

    func prepareForProjectRemoval(projectID: UUID) {
        // Compatibility preparation for stores without database-owned cleanup.
        // GRDB defers tombstones to the project-delete transaction.
        guard !isReadOnly else { return }
        try? store.tombstoneSecureAccounts(projectID: projectID)
    }

    func prepareForWorkstreamRemoval(workstreamID: WorkstreamID) {
        guard !isReadOnly else { return }
        try? store.tombstoneSecureAccounts(workstreamID: workstreamID)
    }

    /// Re-reads the tombstones and every row fresh from the store, then
    /// deletes each tombstoned account no fresh row still references. A
    /// failed reload sweeps nothing (row R64) - treating "could not read" as
    /// "nothing to protect" would delete every secret behind an account
    /// this build once wrote to.
    func sweepTombstonedSecrets() {
        guard !isReadOnly, loadFailure == nil else { return }
        guard let tombstones = try? store.loadTombstones() else { return }
        guard let freshRows = try? store.loadAll() else { return }
        servers = freshRows
        let referencedAccounts = Set(freshRows.flatMap { $0.environment + $0.headers }.filter(\.isSecure).map { Self.account(forEntry: $0.id) })
        for account in tombstones where !referencedAccounts.contains(account) {
            if deleteSecureItem(account: account) {
                try? store.deleteTombstone(account: account)
            }
        }
    }

    /// Why a stored definition is not applied to new panes, or `nil` when
    /// it is (row R16, R20).
    func notAppliedReason(for id: UUID) -> String? {
        guard let record = servers.first(where: { $0.id == id }) else { return nil }
        return Self.notAppliedReason(for: record)
    }

    /// Project Settings Modal (plan step 8 (a)): the reason above, computed
    /// from a record rather than looked up by id, so the modal's pure row
    /// model reads the same answer Settings does. The single source of truth;
    /// the instance method delegates here.
    nonisolated static func notAppliedReason(for record: MCPServerRecord) -> String? {
        if case .unsupported = record.transport {
            return "This server was created by a newer version of KlassTerm and cannot be edited here."
        }
        // Amendment 1 finding 6: checked after unsupported, before invalid.
        if MCPServerValidation.isReservedServerName(record.name) {
            return "reserved name, not applied"
        }
        if !MCPServerValidation.isValidServerName(record.name) {
            return "invalid name, not applied"
        }
        return nil
    }

    // MARK: - Resolve at spawn

    func resolveForSpawn(
        projectID: UUID?,
        workstreamID: WorkstreamID?,
        selection: PaneMCPSelection = .inherited,
        describeScope: (MCPServerScope) -> String
    ) -> Result<MCPSpawnInputs, MCPServerSpawnFailure> {
        let effective: [MCPServerRecord]
        switch selection {
        case .inherited:
            // An inherited pane can still start when the catalog is unavailable.
            guard loadFailure == nil else { return .success(.empty) }
            effective = MCPServerResolution.effective(servers, projectID: projectID, workstreamID: workstreamID)
        case .explicit(let ids):
            guard !ids.isEmpty else { return .success(.empty) }
            guard loadFailure == nil else { return .failure(.selectionCatalogUnavailable) }
            switch MCPServerResolution.selected(servers, ids: ids) {
            case .success(let selected): effective = selected
            case .failure(let failure): return .failure(failure)
            }
        }
        var secretEntries: [EnvironmentEntry] = []
        var ordinal = 0

        func resolve(_ entries: [MCPServerEntry], server: MCPServerRecord) -> Result<[MCPResolvedEntry], MCPServerSpawnFailure> {
            var result: [MCPResolvedEntry] = []
            for entry in entries.sorted(by: { $0.ordinal < $1.ordinal }) {
                if entry.isSecure {
                    switch secureStore.read(account: Self.account(forEntry: entry.id), allowUserInteraction: false) {
                    case .success(let value):
                        ordinal += 1
                        let variableName = MCPLaunchConfig.secretVariableName(ordinal: ordinal)
                        secretEntries.append(EnvironmentEntry(variableName, value))
                        result.append(MCPResolvedEntry(name: entry.name, value: .environmentVariable(variableName)))
                    case .failure(let error):
                        return .failure(.secureValueUnavailable(server: server.name, kind: entry.kind, entry: entry.name, scope: describeScope(server.scope), status: Self.describe(error)))
                    }
                } else {
                    result.append(MCPResolvedEntry(name: entry.name, value: .literal(entry.value ?? "")))
                }
            }
            return .success(result)
        }

        var resolvedServers: [MCPResolvedServer] = []
        for record in effective {
            // Amendment 1 finding 3: only the transport's own kind is ever
            // resolved - a hidden entry in the other kind (a hand-edited
            // row) is never read from the Keychain and can never block a
            // spawn.
            let usedKind = record.transport.usedEntryKind
            let environmentEntries: [MCPResolvedEntry]
            switch resolve(usedKind == .environment ? record.environment : [], server: record) {
            case .success(let entries): environmentEntries = entries
            case .failure(let failure): return .failure(failure)
            }
            let headerEntries: [MCPResolvedEntry]
            switch resolve(usedKind == .header ? record.headers : [], server: record) {
            case .success(let entries): headerEntries = entries
            case .failure(let failure): return .failure(failure)
            }
            resolvedServers.append(MCPResolvedServer(
                name: record.name,
                transport: record.transport,
                command: record.command,
                arguments: record.arguments,
                url: record.url,
                environment: environmentEntries,
                headers: headerEntries
            ))
        }

        // R35, SP-M13 at spawn: measured on the pane's ACTUAL inputs (real
        // secret byte counts, R72), not the stored `valueBytes`.
        let codexArguments = MCPLaunchConfig.codexArguments(resolvedServers)
        let measured = MCPLaunchConfig.spawnBytes(codexArguments: codexArguments, secretEntries: secretEntries)
        guard measured <= MCPServerLimits.maxSpawnBytes else {
            return .failure(.tooLarge(limit: MCPServerLimits.maxSpawnBytes, measured: measured))
        }

        return .success(MCPSpawnInputs(servers: resolvedServers, secretEntries: secretEntries))
    }

    func affectedRunningPaneIDs(
        scope: MCPServerScope,
        livePanes: [PaneSession],
        selectionImpact: (customized: Set<PaneID>, assigned: Set<PaneID>) = ([], [])
    ) -> Set<PaneID> {
        Set(livePanes.compactMap { session -> PaneID? in
            guard session.state == .running, session.cli == .claude || session.cli == .codex else { return nil }
            if selectionImpact.customized.contains(session.id) {
                return selectionImpact.assigned.contains(session.id) ? session.id : nil
            }
            switch scope {
            case .global:
                return session.id
            case .projects(let ids):
                guard let projectID = session.projectID else { return nil }
                return ids.contains(projectID) ? session.id : nil
            case .workstream(let id):
                return session.workstreamID == id ? session.id : nil
            }
        })
    }
}
