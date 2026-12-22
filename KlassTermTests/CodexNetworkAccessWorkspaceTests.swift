import AppKit
import Darwin
import Foundation
import Testing
@testable import KlassTerm

/// B4a: the per-pane Codex network access editor (begin and apply), the
/// Settings model, and the real-database repair paths. Every expected argv
/// element, notice and refusal is a literal written here or copied from the
/// plan into the fixtures, never read from production. Rows N34-N38 (the
/// global-change rows) are B4b.
@MainActor
@Suite("Codex network access: workspace lifecycle (B4a)")
struct CodexNetworkAccessWorkspaceTests {
    private typealias F = CodexNetworkAccessWorkspaceFixture
    private typealias N = CodexNetworkAccessFixture
    private typealias S = CodexAutoCompactionSpawnFixture
    private typealias D = ClaudeAutoCompactionFixture

    // Notice literals, copied from the plan (row N43).
    private static let inactiveNotice = "Codex network access saved for the next Resume."
    private static let firstStartNotice = "Codex network access saved for this pane's first start."
    private static let missingIDNotice = "Codex network access saved for the next start. This pane has no saved conversation ID, so it was not restarted."

    private static func launch(_ mode: CodexNetworkAccessMode, followed: Bool) -> CodexNetworkAccessLaunch? {
        CodexNetworkAccessLaunch(mode: mode, followedDefault: followed)
    }

    /// The argv value a pane setting produces when the global is Use Codex
    /// Settings, written out from the plan's effective-value table.
    private static func networkLiteral(_ setting: CodexNetworkAccessPaneSetting) -> String? {
        switch setting {
        case .useDefault: return nil
        case .on: return "true"
        case .off: return "false"
        }
    }

    // MARK: - N33 Settings model

    /// N33. Fails if CodexNetworkAccessSettings does not reload at init
    /// (exactly one read), maps a valid stored global to the wrong mode,
    /// reports a valid global as invalid or an invalid one as a mode, or if
    /// `reload()` keeps a cached value instead of re-reading the store in
    /// either direction (valid to valid, valid to invalid).
    @Test(arguments: ["codexSettings", "on", "off", "invalid"])
    func settingsReloadReadsTheStoredDefault(arm: String) throws {
        let store = F.RecordingStore(owners: FakeWorkstreamStore())
        let expected: CodexNetworkAccessMode?
        let next: CodexNetworkAccessMode
        switch arm {
        case "codexSettings":
            store.defaultValue = .valid(.codexSettings)
            (expected, next) = (.codexSettings, .off)
        case "on":
            store.defaultValue = .valid(.on)
            (expected, next) = (.on, .off)
        case "off":
            store.defaultValue = .valid(.off)
            (expected, next) = (.off, .on)
        default:
            try #require(arm == "invalid", "fixture: unknown N33 arm \(arm)")
            store.defaultValue = .invalid(storedLiteral: "'1x'")
            (expected, next) = (nil, .on)
        }

        let settings = CodexNetworkAccessSettings(store: store, isReadOnly: { false })

        #expect(store.defaultReads == 1, "the model reloads once at init")
        #expect(settings.currentDefault == expected)
        #expect(settings.storedDefaultIsInvalid == (expected == nil))
        #expect(settings.lastError == nil && !settings.isReadOnly)
        #expect(store.defaultWriteAttempts.isEmpty)

        store.defaultValue = .valid(next)
        settings.reload()
        #expect(store.defaultReads == 2)
        #expect(settings.currentDefault == next && !settings.storedDefaultIsInvalid)

        store.defaultValue = .invalid(storedLiteral: "2")
        settings.reload()
        #expect(store.defaultReads == 3)
        #expect(settings.currentDefault == nil && settings.storedDefaultIsInvalid)
    }

    /// N33, D8. Fails if CodexNetworkAccessSettings.setDefault refuses while
    /// the stored global is invalid (the Settings repair would be a dead
    /// end), writes another mode, does not update `currentDefault`, leaves
    /// `storedDefaultIsInvalid` set after a successful write, or reports an
    /// error on success.
    @Test(arguments: CodexNetworkAccessMode.allCases)
    func settingsSetDefaultRepairsAnInvalidDefault(mode: CodexNetworkAccessMode) throws {
        let store = F.RecordingStore(owners: FakeWorkstreamStore())
        store.defaultValue = .invalid(storedLiteral: "'1x'")
        let settings = CodexNetworkAccessSettings(store: store, isReadOnly: { false })
        #expect(settings.currentDefault == nil && settings.storedDefaultIsInvalid, "the invalid global is shown as invalid")

        let saved = settings.setDefault(mode)

        #expect(saved)
        #expect(settings.currentDefault == mode)
        #expect(!settings.storedDefaultIsInvalid)
        #expect(settings.lastError == nil)
        #expect(store.defaultWrites == [mode])
        #expect(store.defaultValue == .valid(mode))
    }

    /// N33, D6. Fails if CodexNetworkAccessSettings.setDefault drops its
    /// read-only guard (the store would be written while the database is
    /// read-only), returns true, or leaves `lastError` unset. Reads still
    /// work on a read-only model. The writable model over its own store is
    /// the permit that the same call writes through.
    @Test func settingsRefusesWritesWhenReadOnly() throws {
        let permitStore = F.RecordingStore(owners: FakeWorkstreamStore())
        permitStore.defaultValue = .valid(.off)
        let permit = CodexNetworkAccessSettings(store: permitStore, isReadOnly: { false })
        #expect(permit.setDefault(.on))
        #expect(permitStore.defaultWrites == [.on] && permit.currentDefault == .on)

        let store = F.RecordingStore(owners: FakeWorkstreamStore())
        store.defaultValue = .valid(.off)
        let settings = CodexNetworkAccessSettings(store: store, isReadOnly: { true })
        #expect(settings.isReadOnly)
        #expect(settings.currentDefault == .off && !settings.storedDefaultIsInvalid, "a read-only model still reads")

        let saved = settings.setDefault(.on)

        #expect(!saved)
        #expect(settings.lastError == .readOnly)
        #expect(store.defaultWriteAttempts.isEmpty)
        #expect(store.defaultValue == .valid(.off))
        #expect(settings.currentDefault == .off)
    }

    /// N33. Fails if CodexNetworkAccessSettings.setDefault swallows the
    /// store's typed error (returns true or leaves `lastError` nil),
    /// substitutes another error, or updates the cache before the write
    /// commits (`currentDefault` would show the unsaved Off).
    @Test(arguments: [CodexNetworkAccessError.persistenceFailed, .readOnly])
    func settingsReportsAStoreWriteFailure(error: CodexNetworkAccessError) throws {
        let store = F.RecordingStore(owners: FakeWorkstreamStore())
        store.defaultValue = .valid(.on)
        let settings = CodexNetworkAccessSettings(store: store, isReadOnly: { false })
        store.defaultWriteFailure = error

        let saved = settings.setDefault(.off)

        #expect(!saved)
        #expect(settings.lastError == error)
        #expect(store.defaultWriteAttempts == [.off] && store.defaultWrites.isEmpty)
        #expect(settings.currentDefault == .on && !settings.storedDefaultIsInvalid)
    }

    /// Amendment 1 row A7 (finding 2), SP17. A read failure at init. Fails if
    /// CodexNetworkAccessSettings.reload() reports a failed read through
    /// `lastError` (the Settings tab would show "The default could not be
    /// saved" when nothing was saved), does not set
    /// `storedDefaultIsUnreadable`, reports the unread value as invalid or as
    /// a mode, or writes. The recovery half fails if a later good read does
    /// not clear the unread state or does not re-read the store.
    @Test func settingsReadFailureIsItsOwnStateAndRecovers() throws {
        let store = F.RecordingStore(owners: FakeWorkstreamStore())
        store.defaultReadFailure = .persistenceFailed

        let settings = CodexNetworkAccessSettings(store: store, isReadOnly: { false })

        try #require(store.defaultReads == 1, "fixture premise: the model reads once at init")
        #expect(settings.currentDefault == nil)
        #expect(settings.storedDefaultIsInvalid == false)
        #expect(settings.storedDefaultIsUnreadable == true)
        #expect(settings.lastError == nil, "a failed read is not a failed save")
        #expect(store.defaultWriteAttempts.isEmpty)

        store.defaultReadFailure = nil
        store.defaultValue = .valid(.on)
        settings.reload()

        #expect(store.defaultReads == 2)
        #expect(settings.currentDefault == .on)
        #expect(settings.storedDefaultIsUnreadable == false)
        #expect(settings.storedDefaultIsInvalid == false)
        #expect(settings.lastError == nil)
    }

    /// Amendment 1 row A8 (finding 2), SP17. A read failure after a good
    /// read. Fails if CodexNetworkAccessSettings.reload() keeps the cached
    /// `.on` when the re-read fails (the picker would show a value the app
    /// could not confirm), records the failure in `lastError`, or does not
    /// set `storedDefaultIsUnreadable`.
    @Test func settingsReadFailureAfterAGoodReadDiscardsTheCache() throws {
        let store = F.RecordingStore(owners: FakeWorkstreamStore())
        store.defaultValue = .valid(.on)
        let settings = CodexNetworkAccessSettings(store: store, isReadOnly: { false })
        try #require(store.defaultReads == 1 && settings.currentDefault == .on,
                     "fixture premise: the first read succeeds with On")

        store.defaultReadFailure = .persistenceFailed
        settings.reload()

        #expect(store.defaultReads == 2)
        #expect(settings.currentDefault == nil, "a failed re-read discards the cached value")
        #expect(settings.storedDefaultIsUnreadable == true)
        #expect(settings.storedDefaultIsInvalid == false)
        #expect(settings.lastError == nil, "a failed read is not a failed save")
    }

    /// Amendment 1 row A9 (finding 2, E3), SP18. A save while the default is
    /// unread. `save` fails if CodexNetworkAccessSettings.setDefault does not
    /// clear `storedDefaultIsUnreadable` after a committed write, or refuses
    /// the write while unread (no in-app recovery). `saveFails` fails if the
    /// flag is cleared, or the cache set, before the write commits.
    /// `readOnly` fails if being unread bypasses the read-only guard (the
    /// store would see an attempt) or clears the flag. Every arm first
    /// expects the unread state the failed init read sets (row A7).
    @Test(arguments: ["save", "saveFails", "readOnly"])
    func settingsSaveWhileUnreadReplacesTheValue(arm: String) throws {
        let store = F.RecordingStore(owners: FakeWorkstreamStore())
        store.defaultReadFailure = .persistenceFailed
        let readOnly = arm == "readOnly"
        let settings = CodexNetworkAccessSettings(store: store, isReadOnly: { readOnly })
        try #require(store.defaultReads == 1, "fixture premise: the model reads once at init")
        #expect(settings.storedDefaultIsUnreadable == true, "the failed init read leaves the default unread")
        #expect(settings.currentDefault == nil)

        switch arm {
        case "save":
            let saved = settings.setDefault(.off)
            #expect(saved)
            #expect(store.defaultWrites == [.off])
            #expect(settings.currentDefault == .off)
            #expect(settings.storedDefaultIsUnreadable == false, "a committed save replaces the unread value")
            #expect(settings.lastError == nil)
        case "saveFails":
            store.defaultWriteFailure = .persistenceFailed
            let saved = settings.setDefault(.off)
            #expect(!saved)
            #expect(settings.lastError == .persistenceFailed)
            #expect(store.defaultWriteAttempts == [.off] && store.defaultWrites.isEmpty)
            #expect(settings.storedDefaultIsUnreadable == true, "a failed save leaves the default unread")
            #expect(settings.currentDefault == nil)
        default:
            try #require(arm == "readOnly", "fixture: unknown A9 arm \(arm)")
            let saved = settings.setDefault(.off)
            #expect(!saved)
            #expect(settings.lastError == .readOnly)
            #expect(store.defaultWriteAttempts.isEmpty)
            #expect(settings.storedDefaultIsUnreadable == true, "a refused save leaves the default unread")
            #expect(settings.currentDefault == nil)
        }
    }

    /// N33, D6 (real database). Fails if PaneWorkspace builds its Settings
    /// model writable over a superseded database, or the model writes the
    /// appState column anyway. The writable arm is the permit: the same
    /// call stores integer 1 through the production GRDB store.
    @Test(arguments: [false, true])
    func settingsOverARealDatabaseWriteOnlyWhenWritable(superseded: Bool) async throws {
        let r = try await N.makeRestoredWorkspace(panes: [], supersede: superseded)
        defer { F.finish(r) }
        let settings = r.workspace.codexNetworkAccessSettings
        #expect(settings.isReadOnly == superseded)
        #expect(settings.currentDefault == .codexSettings && !settings.storedDefaultIsInvalid)

        let saved = settings.setDefault(.on)

        if superseded {
            #expect(!saved)
            #expect(settings.lastError == .readOnly)
            #expect(settings.currentDefault == .codexSettings)
            #expect(try await N.globalCell(r.url) == "null|NULL")
        } else {
            #expect(saved)
            #expect(settings.lastError == nil)
            #expect(settings.currentDefault == .on)
            #expect(try await N.globalCell(r.url) == "integer|1")
        }
    }

    /// Amendment 1 row A12 (finding 2), SP17 (real database). The appState
    /// table is renamed away under the open workspace, so the production GRDB
    /// store's read throws (the premise proves it throws rather than
    /// answering `.codexSettings`). Fails if CodexNetworkAccessSettings.reload()
    /// records the failure as `lastError`, keeps the cached Use Codex
    /// Settings, or does not set `storedDefaultIsUnreadable`; or if
    /// PaneWorkspace.codexPanesUsingPreviousNetworkDefault() counts the
    /// running Default pane while the default is unread (it launched Use
    /// Codex Settings, which differs from the nil current default, so without
    /// the unread guard it counts 1). After the table is restored a reload
    /// must read Use Codex Settings again and clear the state.
    @Test func settingsOverARealDatabaseReportsAnUnreadableDefault() async throws {
        let r = try await N.makeRestoredWorkspace(panes: [N.RestoredPane(cell: .none)])
        defer { F.finish(r) }
        let record = try r.record(0)
        let pane = try r.spawn(record)
        pane.session.resume()
        _ = try S.requireRunningRequest(pane)
        try #require(pane.session.launchedCodexNetworkAccess == Self.launch(.codexSettings, followed: true),
                     "fixture premise: the Default pane launched under the NULL global")
        let settings = r.workspace.codexNetworkAccessSettings
        try #require(settings.currentDefault == .codexSettings && !settings.storedDefaultIsInvalid,
                     "fixture premise: the NULL global reads as Use Codex Settings")
        try #require(r.workspace.codexPanesUsingPreviousNetworkDefault() == 0,
                     "fixture premise: the pane launched the current default")

        try await N.execute(r.url, "ALTER TABLE appState RENAME TO appStateHidden;")
        try #require(try await N.query(r.url, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='appState';") == "0",
                     "fixture premise: the appState table is gone")
        let directRead = N.result { try r.workspace.codexNetworkAccessStore.readDefault() }
        let directReadThrew: Bool
        switch directRead {
        case .success: directReadThrew = false
        case .failure: directReadThrew = true
        }
        try #require(directReadThrew, "fixture premise: the open GRDB store sees the rename and its read throws; got \(directRead)")

        settings.reload()

        #expect(settings.storedDefaultIsUnreadable == true)
        #expect(settings.currentDefault == nil, "the cached Use Codex Settings is discarded")
        #expect(settings.storedDefaultIsInvalid == false)
        #expect(settings.lastError == nil, "a failed read is not a failed save")
        #expect(r.workspace.codexPanesUsingPreviousNetworkDefault() == 0, "an unread default counts no running pane")

        try await N.execute(r.url, "ALTER TABLE appStateHidden RENAME TO appState;")
        try #require(try await N.globalCell(r.url) == "null|NULL", "fixture premise: the restored global is NULL again")
        settings.reload()

        #expect(settings.currentDefault == .codexSettings)
        #expect(settings.storedDefaultIsUnreadable == false)
        #expect(settings.lastError == nil)
    }

    // MARK: - N39-N41 begin

    /// N39, SP14. Fails if PaneWorkspace.beginCodexNetworkAccessEdit
    /// resolves the selected pane or key window instead of the row and the
    /// requesting window, captures a stale generation, drops the
    /// conversation ID, ignores the stored pane setting, omits the global
    /// (display) or the launched record, takes the display name from
    /// anywhere but the record, reuses a presentation ID, reads the pane
    /// cell more or less than once per begin, writes, or signals.
    @Test(arguments: CodexNetworkAccessPaneSetting.allCases)
    func beginCapturesRuntimeStoredSettingDefaultAndLaunch(stored: CodexNetworkAccessPaneSetting) throws {
        let f = try F.make(running: false)
        defer { f.finish() }
        f.settings.values[f.a.id] = stored
        f.settings.defaultValue = .valid(.on)
        try f.start(f.a)
        f.workspace.selectPane(id: f.b.id)
        f.workspace.windows.noteWindowBecameKey(f.otherWindow)
        try #require(f.workspace.selectedPaneID == f.b.id)
        let expected = try f.capture()
        let reads = f.settings.reads.count
        let defaultReads = f.settings.defaultReads
        // Written from the plan's effective-value table with the global On.
        let launched: CodexNetworkAccessLaunch? = switch stored {
        case .useDefault: Self.launch(.on, followed: true)
        case .on: Self.launch(.on, followed: false)
        case .off: Self.launch(.off, followed: false)
        }

        let actual = try f.begin()
        let next = try f.begin()

        #expect(actual.paneID == expected.paneID && actual.windowID == expected.windowID)
        #expect(actual.generation == expected.generation)
        #expect(actual.sessionID == expected.sessionID && actual.sessionID != nil)
        #expect(actual.originalSetting == stored)
        #expect(actual.invalidStoredLiteral == nil, "a readable cell never flags the target")
        #expect(actual.defaultMode == .on)
        #expect(actual.launched == launched)
        #expect(actual.displayName == "Same label")
        #expect(actual.id != next.id)
        #expect(f.settings.reads.count == reads + 2)
        #expect(f.settings.reads.suffix(2).elementsEqual([f.a.id, f.a.id]))
        #expect(f.settings.defaultReads == defaultReads + 2)
        #expect(f.settings.attempts.isEmpty && f.settings.writes.isEmpty)
        #expect(f.settings.replaceAttempts.isEmpty && f.settings.defaultWriteAttempts.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
    }

    /// Amendment 1 rows A13-A15 (finding 3), SP19. The sheet's "This session
    /// started with..." line describes a live child only. `running` (A13) is
    /// the permit: begin on a running pane carries its launch record. `stopped`
    /// (A14) and `exited` (A15) fail if
    /// PaneWorkspace.beginCodexNetworkAccessEdit passes
    /// `pane.launchedCodexNetworkAccess` with no state check (the record
    /// survives stop and exit by design, for the running-pane count and row
    /// N28), and `exited` also fails if the guard is `!= .dormant` instead of
    /// `== .running`. Each stopped arm first proves the record is still set,
    /// so a nil `launched` comes from begin, not from a cleared record.
    @Test(arguments: ["running", "stopped", "exited"])
    func launchedLineOnlyForARunningPane(arm: String) async throws {
        let f = try F.make()
        defer { f.finish() }
        f.settings.defaultValue = .valid(.on)
        // a launched under the fixture's initial Use Codex Settings global.
        let recorded = Self.launch(.codexSettings, followed: true)
        try #require(f.a.launchedCodexNetworkAccess == recorded, "fixture premise: a's launch was recorded")
        switch arm {
        case "running":
            try #require(f.a.state == .running)
        case "stopped":
            f.a.stop()
            try #require(f.a.state == .terminating(intent: .stop), "fixture premise: stop signals first")
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
            await F.settle { f.a.state == .dormant }
            try #require(f.a.state == .dormant, "fixture premise: a stopped pane resolves to dormant")
        default:
            try #require(arm == "exited", "fixture: unknown A13-A15 arm \(arm)")
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
            try #require(f.a.state == .exited(rawWaitStatus: 0), "fixture premise: the child exited")
        }
        try #require(f.a.launchedCodexNetworkAccess == recorded, "fixture premise: the record survives stop and exit")

        let target = try f.begin()

        #expect(target.defaultMode == .on)
        if arm == "running" {
            #expect(target.launched == recorded)
            #expect(target.launched == f.a.launchedCodexNetworkAccess)
        } else {
            #expect(target.launched == nil, "a pane with no live child shows no launched line")
        }
    }

    /// N40, SP14. Fails if begin or apply drops the runtime CLI check
    /// (Claude), the terminal-runtime check (shell is a terminal, API chat is
    /// not), the open-window or hosting-window check, the registry read-only
    /// check, or swallows a store read failure. Refused targets never read
    /// the pane cell or the global. The production permit runs first.
    @Test(arguments: ["missingPane", "claude", "shell", "apiChat", "closedWindow", "wrongWindow",
                      "registryReadOnly", "readFailure"])
    func beginAndApplyRefuseIneligibleTargets(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let valid = try f.capture()
        var paneID = f.a.id
        var windowID = f.window
        let expected: CodexNetworkAccessError
        switch arm {
        case "missingPane":
            paneID = PaneID()
            try #require(f.workspace.runtime(id: paneID) == nil)
            expected = .paneGone
        case "claude":
            paneID = f.claude.id
            guard case .terminal(let current)? = f.workspace.runtime(id: paneID) else {
                Issue.record("fixture: the Claude pane must resolve a terminal runtime")
                return
            }
            try #require(current.cli == .claude)
            expected = .unsupportedPane
        case "shell":
            let session = f.workspace.openPane(projectID: nil, folderPath: f.a.identity.folderPath,
                displayName: "Shell runtime", workstreamID: f.workstream, cli: .shell, select: false)
            paneID = session.id
            try #require(session.state == .running && f.workspace.runtime(id: paneID)?.id == paneID)
            expected = .unsupportedPane
        case "apiChat":
            let record = PaneRecord(workstreamId: f.workstream, projectId: nil,
                folderPath: f.a.identity.folderPath, displayName: "API chat runtime",
                cli: .codex, kind: .apiChat, ordinal: 3)
            _ = try f.owners.insertPane(record)
            f.workspace.workstreams.load()
            paneID = record.id
            guard case .unavailable(let current, _)? = f.workspace.runtime(id: paneID) else {
                Issue.record("fixture: the persisted API-chat row must resolve unavailable")
                return
            }
            try #require(current.kind != .terminal && current.cli == .codex)
            expected = .unsupportedPane
        case "closedWindow":
            f.workspace.windows.closeWindow(f.window)
            try #require(!f.workspace.windows.openWindowIDs.contains(f.window))
            expected = .staleTarget
        case "wrongWindow":
            windowID = f.otherWindow
            try #require(f.workspace.windows.openWindowIDs.contains(windowID))
            try #require(f.workspace.windows.window(hosting: f.workstream) != windowID)
            expected = .staleTarget
        case "registryReadOnly":
            f.owners.nextLoadAllError = CodexNetworkAccessError.persistenceFailed
            f.workspace.workstreams.load()
            try #require(f.workspace.workstreams.isReadOnly)
            expected = .readOnly
        default:
            try #require(arm == "readFailure", "fixture: unknown N40 arm \(arm)")
            f.settings.readFailure = .persistenceFailed
            expected = .persistenceFailed
        }
        let reads = f.settings.reads.count
        let defaultReads = f.settings.defaultReads
        let target = CodexNetworkAccessEditTarget(id: UUID(), paneID: paneID, windowID: windowID,
            generation: valid.generation, sessionID: valid.sessionID,
            originalSetting: valid.originalSetting, displayName: valid.displayName)

        #expect(f.workspace.beginCodexNetworkAccessEdit(paneID: paneID, inWindow: windowID) == .failure(expected))
        // A failed read at begin is also supplied at apply's persistence
        // boundary, so a captured editor fails closed there too.
        if arm == "readFailure" { f.settings.writeFailure = expected }
        #expect(f.workspace.applyCodexNetworkAccess(target, setting: .on) == .failure(expected))

        #expect(f.settings.writes.isEmpty && f.settings.current(f.a.id) == .useDefault)
        #expect(f.settings.replacements.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        if arm != "readFailure" {
            #expect(f.settings.reads.count == reads && f.settings.attempts.isEmpty)
            #expect(f.settings.defaultReads == defaultReads)
        }
    }

    /// N40 (invalid global arm), D7. Fails if begin refuses a pane because
    /// the global is invalid or unreadable (the global is display only, and
    /// an On or Off pane never depends on it), or reports a mode it did not
    /// read. The valid arm is the permit that `defaultMode` carries the
    /// stored global.
    @Test(arguments: ["valid", "invalid", "readFailure"])
    func invalidOrUnreadableGlobalStillOpensTheEditor(arm: String) throws {
        let f = try F.make()
        defer { f.finish() }
        let expected = try f.capture()
        switch arm {
        case "valid": f.settings.defaultValue = .valid(.off)
        case "invalid": f.settings.defaultValue = .invalid(storedLiteral: "'1x'")
        default: f.settings.defaultReadFailure = .persistenceFailed
        }

        let result = f.workspace.beginCodexNetworkAccessEdit(paneID: f.a.id, inWindow: f.window)

        guard case .success(let target) = result else {
            Issue.record("begin must open the editor whatever the global holds; got \(result)")
            return
        }
        let mode: CodexNetworkAccessMode? = arm == "valid" ? .off : nil
        #expect(target.defaultMode == mode)
        #expect(target.generation == expected.generation && target.sessionID == expected.sessionID)
        #expect(target.originalSetting == .useDefault && target.invalidStoredLiteral == nil)
        #expect(target.displayName == "Same label")
        #expect(f.settings.writes.isEmpty && f.settings.defaultWriteAttempts.isEmpty)
    }

    /// N40 (database read-only arm, real database). Fails if begin omits its
    /// `database.isReadOnly` check (a superseded database would open an
    /// editor that cannot save), or if the writable arm, the permit, does
    /// not read the seeded cell through the production GRDB store.
    @Test(arguments: [false, true])
    func supersededDatabaseRefusesTheEditor(superseded: Bool) async throws {
        let r = try await N.makeRestoredWorkspace(panes: [N.RestoredPane(cell: .seeded(1))], supersede: superseded)
        defer { F.finish(r) }
        let record = try r.record(0)
        let window = F.openWindow(r)

        let result = r.workspace.beginCodexNetworkAccessEdit(paneID: record.id, inWindow: window)

        if superseded {
            #expect(result == .failure(.readOnly))
        } else {
            guard case .success(let target) = result else {
                Issue.record("a writable database must open the editor; got \(result)")
                return
            }
            #expect(target.originalSetting == .on && target.invalidStoredLiteral == nil)
            #expect(target.sessionID == record.claudeSessionId)
            #expect(target.defaultMode == .codexSettings)
            #expect(target.displayName == record.displayName)
            #expect(target.launched == nil, "a restored pane that never started has no launch record")
        }
        #expect(try await N.cell(r.url, pane: record.id) == "integer|1")
    }

    /// N41, D8. Fails if begin reads through a path that throws on an
    /// invalid cell (the editor could not open: the dead end of Claude
    /// finding 2), maps `.invalid` to an original setting, drops the cell's
    /// literal, writes, or reads more than once. The readable permit first
    /// proves an unflagged begin.
    @Test func beginFlagsAnInvalidStoredCell() throws {
        let f = try F.make()
        defer { f.finish() }
        let permit = try f.begin()
        try #require(permit.invalidStoredLiteral == nil && permit.originalSetting == .useDefault)
        f.settings.storedInvalid[f.a.id] = "2"
        let expected = try f.capture()
        try #require(expected.invalidStoredLiteral == "2", "fixture premise: the captured target is flagged")
        let reads = f.settings.reads.count

        let result = f.workspace.beginCodexNetworkAccessEdit(paneID: f.a.id, inWindow: f.window)

        guard case .success(let target) = result else {
            Issue.record("begin must open a flagged editor for an invalid stored cell; got \(result)")
            return
        }
        #expect(target.originalSetting == nil)
        #expect(target.invalidStoredLiteral == "2")
        #expect(target.paneID == f.a.id && target.windowID == f.window)
        #expect(target.generation == expected.generation && target.sessionID == expected.sessionID)
        #expect(target.displayName == "Same label")
        #expect(f.settings.reads.count == reads + 1)
        #expect(f.settings.attempts.isEmpty && f.settings.writes.isEmpty)
        #expect(f.settings.replaceAttempts.isEmpty && f.settings.replacements.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
    }

    // MARK: - N42-N46 apply

    /// N42, SP7. Fails if PaneWorkspace.applyCodexNetworkAccess calls
    /// `pane.restart()` before `setPaneSetting` (a signal is recorded before
    /// the commit), omits the restart, spawns before the child terminates,
    /// posts a notice on the restarted path, writes another window's notice,
    /// or if the respawn does not resume the same ID with the On pair.
    @Test func saveCommitsBeforeRestartAndRespawnCarriesOn() async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: nil, resumeID: id)
        let generation = f.a.generation
        f.workspace.windows.setPaneActionNotice(inWindow: f.window, to: "old local notice")
        f.workspace.windows.setPaneActionNotice(inWindow: f.otherWindow, to: "other window notice")
        let target = try f.capture()
        try #require(target.originalSetting == .useDefault && target.sessionID == id)

        try f.requireApply(target, setting: .on, outcome: .restarted)

        try #require(f.settings.writes.count == 1)
        let write = try #require(f.settings.writes.first)
        #expect(write.paneID == f.a.id && write.setting == .on && write.expected == .useDefault)
        #expect(write.sessionID == id)
        #expect(write.signalsBeforeCommit == 0 && write.startsBeforeCommit == 1)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        #expect(f.port.signals.map(\.generation) == [generation])
        #expect(f.a.state == .terminating(intent: .restart))
        #expect(f.port.startedRequests.count == 1)
        #expect(f.notice(f.window) == nil)
        #expect(f.notice(f.otherWindow) == "other window notice")

        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        try #require(f.port.startedRequests.count == 1, "termination callback must defer respawn")
        await F.settle { f.a.state == .running }
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: id)
        #expect(f.a.claudeSessionID == id)
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.on, followed: false))
    }

    /// N43 (inactive). Fails if apply restarts or resumes dormant and
    /// resume-failed panes, posts a different notice (or posts it in the
    /// key window), or if the next explicit Resume does not carry the saved
    /// Off pair.
    @Test(arguments: ["dormant", "resumeFailed"])
    func inactivePanesSaveForNextResume(arm: String) throws {
        try F.requirePermit()
        let f = try F.make(running: arm == "resumeFailed")
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        if arm == "resumeFailed" {
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 256)
            try #require(f.a.state == .resumeFailed(sessionID: id, rawWaitStatus: 256))
        } else { try #require(f.a.state == .dormant) }
        let previousState = f.a.state
        let starts = f.port.startedRequests.count
        let target = try f.capture()
        f.workspace.windows.noteWindowBecameKey(f.otherWindow)

        try f.requireApply(target, setting: .off, outcome: .savedForNextStart(.inactivePane))

        #expect(f.a.state == previousState && f.a.claudeSessionID == id)
        #expect(f.settings.current(f.a.id) == .off)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == starts)
        #expect(f.notice(f.window) == Self.inactiveNotice)
        #expect(f.notice(f.otherWindow) == nil)
        f.a.resume()
        _ = try F.codexRequest(f.a, port: f.port, count: starts + 1, network: "false", resumeID: id)
        #expect(f.a.claudeSessionID == id)
    }

    /// N43 (before first start). Fails if apply starts a pane that has not
    /// had its first layout (calling attemptSpawn or restart), posts a
    /// different notice, or if the natural first spawn (a fresh Codex launch
    /// with no `resume`) does not carry the On pair.
    @Test(arguments: ["idle", "awaitingGeometry"])
    func prestartSaveWaitsForNaturalFirstSpawn(arm: String) throws {
        try F.requirePermit()
        let f = try F.make(running: false, geometry: false)
        defer { f.finish() }
        let fresh = f.workspace.openPane(projectID: nil, folderPath: f.a.identity.folderPath,
            displayName: "Fresh", workstreamID: f.workstream, cli: .codex, select: false)
        let port = try f.fakePort(fresh)
        let container = NSView(frame: .zero)
        if arm == "awaitingGeometry" { fresh.attach(to: container) }
        try #require(fresh.state == (arm == "idle" ? .idle : .awaitingGeometry))
        try #require(port.startedRequests.isEmpty && fresh.claudeSessionID == nil)
        let target = try f.capture(fresh)

        try f.requireApply(target, setting: .on, outcome: .savedForNextStart(.beforeFirstStart))

        #expect(port.startedRequests.isEmpty && port.signals.isEmpty)
        #expect(f.settings.current(fresh.id) == .on)
        #expect(f.notice(f.window) == Self.firstStartNotice)
        f.workspace.contentSizeDidChange(windowID: f.window, size: CGSize(width: 1200, height: 720))
        _ = try F.codexRequest(fresh, port: port, count: 1, network: "true", resumeID: nil)
    }

    /// N43 (restart from a stopped state with an ID), D5. Fails if apply's
    /// restart dispatch drops exited, ioError or preflightFailed, or if the
    /// synchronous respawn does not resume the same ID with the On pair.
    @Test(arguments: ["exited", "ioError", "preflightFailed"])
    func exitedPanesRestartWithSavedID(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: arm == "ioError" ? nil : 0)
        try #require(f.a.state == (arm == "ioError" ? .ioError : .exited(rawWaitStatus: 0)))
        if arm == "preflightFailed" {
            try FileManager.default.removeItem(atPath: f.a.identity.folderPath)
            f.a.restart()
            guard case .preflightFailed = f.a.state else {
                Issue.record("fixture: removed folder must fail production preflight")
                return
            }
            try FileManager.default.createDirectory(atPath: f.a.identity.folderPath, withIntermediateDirectories: true)
        }
        let target = try f.capture()

        try f.requireApply(target, setting: .on, outcome: .restarted)

        #expect(f.a.claudeSessionID == id && f.settings.current(f.a.id) == .on)
        #expect(f.port.signals.isEmpty)
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: id)
    }

    /// N43 (preflight failed, no ID). Fails if apply restarts a
    /// preflight-failed pane that has no conversation ID, posts a different
    /// notice, or loses the value: the later Restart must launch fresh with
    /// the On pair.
    @Test func preflightFailedWithoutIDSavesForNextStart() throws {
        try F.requirePermit()
        let f = try F.make(hasSessionID: false, running: false)
        defer { f.finish() }
        try #require(f.a.claudeSessionID == nil && f.a.state == .dormant)
        try FileManager.default.removeItem(atPath: f.a.identity.folderPath)
        f.a.resume()
        guard case .preflightFailed = f.a.state else {
            Issue.record("fixture: removed folder must fail production preflight")
            return
        }
        let failedState = f.a.state
        try #require(f.a.claudeSessionID == nil && f.port.startedRequests.isEmpty)
        let target = try f.capture()
        try #require(target.sessionID == nil)

        try f.requireApply(target, setting: .on, outcome: .savedForNextStart(.missingConversationID))

        #expect(f.settings.current(f.a.id) == .on)
        #expect(f.port.startedRequests.isEmpty && f.port.signals.isEmpty)
        #expect(f.a.state == failedState && f.a.claudeSessionID == nil)
        #expect(f.notice(f.window) == Self.missingIDNotice)
        #expect(f.notice(f.otherWindow) == nil)
        try FileManager.default.createDirectory(atPath: f.a.identity.folderPath, withIntermediateDirectories: true)
        f.a.restart()
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: "true", resumeID: nil)
    }

    /// N44. The value commits, then the respawn's read fails. Fails if apply
    /// rolls the value back, retries in a loop, or the respawn starts
    /// despite the refusal; or if the refusal text is not the one for the
    /// error. The recovery restart after the failure clears is the positive:
    /// the next launch reads the saved value.
    @Test(arguments: ["readFailure", "invalidDefault"])
    func restartFailureAfterCommitKeepsTheValue(arm: String) async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        let setting: CodexNetworkAccessPaneSetting = arm == "readFailure" ? .on : .useDefault
        let target = try f.capture()

        try f.requireApply(target, setting: setting, outcome: .restarted)
        if arm == "readFailure" {
            f.settings.resolveFailure = .persistenceFailed
        } else {
            f.settings.defaultValue = .invalid(storedLiteral: "'1x'")
        }
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { D.preflightReason(f.a) != nil }

        #expect(D.preflightReason(f.a) == (arm == "readFailure" ? N.readFailureRefusal : N.invalidDefaultRefusal))
        #expect(f.port.startedRequests.count == 1)
        #expect(f.a.claudeSessionID == id)
        #expect(f.settings.current(f.a.id) == setting && f.settings.writes.count == 1)

        if arm == "readFailure" {
            f.settings.resolveFailure = nil
        } else {
            f.settings.defaultValue = .valid(.off)
        }
        f.a.restart()
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: arm == "readFailure" ? "true" : "false", resumeID: id)
    }

    /// N45, D5. Saving Default on a Default pane is how a user applies a
    /// changed global to one running pane now. Fails if apply treats an
    /// unchanged value as a no-op (no write, no restart), restarts before
    /// the write, or the respawn keeps the launch-time value instead of the
    /// current global.
    @Test func applyingDefaultToADefaultPaneStillRestartsWithTheCurrentGlobal() async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: nil, resumeID: id)
        f.settings.defaultValue = .valid(.on)
        let target = try f.capture()
        try #require(target.originalSetting == .useDefault)

        try f.requireApply(target, setting: .useDefault, outcome: .restarted)

        try #require(f.settings.writes.count == 1)
        let write = try #require(f.settings.writes.first)
        #expect(write.setting == .useDefault && write.expected == .useDefault)
        #expect(write.signalsBeforeCommit == 0)
        #expect(f.settings.values[f.a.id] == nil)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: id)
        #expect(f.a.launchedCodexNetworkAccess == Self.launch(.on, followed: true))
    }

    /// N46. Fails if apply restarts in a defer or catch, swallows the
    /// store's typed error, ignores WorkstreamRegistry.isReadOnly, or posts
    /// a notice on failure.
    @Test(arguments: ["writeFailure", "storeReadOnly", "registryReadOnly"])
    func failedSaveNeverSignals(arm: String) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        f.settings.values[f.a.id] = .off
        f.workspace.windows.setPaneActionNotice(inWindow: f.window, to: "prior notice")
        let target = try f.capture()
        let id = f.a.claudeSessionID
        let expected: CodexNetworkAccessError
        if arm == "registryReadOnly" {
            f.owners.nextLoadAllError = CodexNetworkAccessError.persistenceFailed
            f.workspace.workstreams.load()
            try #require(f.workspace.workstreams.isReadOnly)
            expected = .readOnly
        } else {
            expected = arm == "storeReadOnly" ? .readOnly : .persistenceFailed
            f.settings.writeFailure = expected
        }

        #expect(f.workspace.applyCodexNetworkAccess(target, setting: .on) == .failure(expected))

        #expect(f.settings.current(f.a.id) == .off && f.settings.writes.isEmpty)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(f.a.state == .running && f.a.claudeSessionID == id)
        #expect(f.notice(f.window) == "prior notice")
        if arm == "registryReadOnly" { #expect(f.settings.attempts.isEmpty) }
        else { #expect(f.settings.attempts == [f.a.id]) }
    }

    // MARK: - N47, N48 stale targets

    /// N47, N48, SP7, SP15. Fails if apply drops its generation, runtime
    /// conversation or durable conversation compare (the durable arm changes
    /// only the fake store's owner record, so only `expectedSessionID` at
    /// the store catches it), its open-window or hosting-window checks, its
    /// active-runtime lookup, its record lookup or CLI check, or upgrades a
    /// stop or close intent to a restart. The runtime-conversation arm is
    /// the Codex discovery path (same generation, new ID), so the generation
    /// guard cannot mask a missing conversation guard.
    @Test(arguments: ["generation", "runtimeConversation", "durableConversation", "movedWorkstream", "movedPane",
                      "closedWindow", "removedPane", "closedRuntime", "stopping", "restarting",
                      "missingOwner", "changedOwnerKind"])
    func staleTargetsRefuseWithoutEffects(arm: String) throws {
        try F.requirePermit()
        let f = try F.make(hasSessionID: arm != "runtimeConversation")
        defer { f.finish() }
        f.settings.values[f.a.id] = .off
        let target = try f.capture()
        let expected: CodexNetworkAccessError
        var reachesStore = false
        switch arm {
        case "generation":
            f.a.stop()
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
            try #require(f.a.state == .dormant)
            f.a.resume()
            try #require(f.a.state == .running && f.a.generation != target.generation)
            try #require(f.a.claudeSessionID == target.sessionID)
            expected = .staleTarget
        case "runtimeConversation":
            try #require(target.sessionID == nil)
            try #require(f.a.noteDiscoveredSessionID(UUID()))
            try #require(f.a.claudeSessionID != nil && f.a.generation == target.generation)
            expected = .staleTarget
        case "durableConversation":
            try f.owners.updatePaneSessionID(id: f.a.id, to: UUID())
            try #require(f.owners.panes.first(where: { $0.id == f.a.id })?.claudeSessionId != target.sessionID)
            try #require(f.a.claudeSessionID == target.sessionID)
            expected = .staleTarget
            reachesStore = true
        case "movedWorkstream":
            f.workspace.windows.host(workstream: f.workstream, in: f.otherWindow)
            try #require(f.workspace.windows.window(hosting: f.workstream) == f.otherWindow)
            expected = .staleTarget
        case "movedPane":
            f.workspace.movePane(id: f.a.id, toWorkstream: f.destination)
            try #require(f.a.workstreamID == f.destination)
            try #require(f.workspace.windows.window(hosting: f.destination) == f.otherWindow)
            expected = .staleTarget
        case "closedWindow":
            f.workspace.windows.closeWindow(f.window)
            try #require(!f.workspace.windows.openWindowIDs.contains(f.window))
            expected = .staleTarget
        case "removedPane":
            f.workspace.closePane(id: f.a.id)
            try #require(f.workspace.runtime(id: f.a.id) == nil)
            expected = .paneGone
        case "closedRuntime":
            f.a.close()
            f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
            try #require(f.a.state == .closed)
            expected = .paneGone
        case "stopping":
            f.a.stop()
            try #require(f.a.state == .terminating(intent: .stop))
            expected = .staleTarget
        case "restarting":
            f.a.restart()
            try #require(f.a.state == .terminating(intent: .restart))
            expected = .staleTarget
        case "missingOwner":
            try f.owners.removePane(id: f.a.id)
            f.workspace.workstreams.load()
            try #require(f.workspace.runtime(id: f.a.id)?.id == f.a.id)
            try #require(f.workspace.workstreams.panesByWorkstream[f.workstream]?.contains(where: { $0.id == f.a.id }) == false)
            expected = .paneGone
        default:
            try #require(arm == "changedOwnerKind", "fixture: unknown N47 arm \(arm)")
            let old = try #require(f.owners.panes.first(where: { $0.id == f.a.id }))
            try f.owners.removePane(id: old.id)
            let replacement = PaneRecord(id: old.id, workstreamId: old.workstreamId,
                projectId: old.projectId, folderPath: old.folderPath, displayName: old.displayName,
                claudeSessionId: old.claudeSessionId, cli: .claude, ordinal: old.ordinal)
            _ = try f.owners.insertPane(replacement)
            f.workspace.workstreams.load()
            try #require(f.a.cli == .codex && f.owners.panes.first(where: { $0.id == f.a.id })?.cli == .claude)
            expected = .unsupportedPane
        }
        let signals = f.port.signals.count
        let state = f.a.state
        let starts = f.port.startedRequests.count

        #expect(f.workspace.applyCodexNetworkAccess(target, setting: .on) == .failure(expected))

        #expect(f.settings.writes.isEmpty && f.settings.current(f.a.id) == .off)
        #expect(f.settings.attempts.count == (reachesStore ? 1 : 0))
        #expect(f.settings.replaceAttempts.isEmpty)
        #expect(f.port.signals.count == signals && f.port.startedRequests.count == starts)
        #expect(f.a.state == state)
    }

    // MARK: - N49, N50 flagged and stale-unflagged targets

    /// N49, SP11. Fails if apply ignores `invalidStoredLiteral` and calls
    /// setPaneSetting (the store refuses the unreadable cell), passes
    /// another literal or setting to replaceInvalidPaneSetting, restarts
    /// before the replace commits, or loses the value on respawn: the same
    /// conversation must resume with the chosen pair, or with none for
    /// Default under Use Codex Settings.
    @Test(arguments: CodexNetworkAccessPaneSetting.allCases)
    func applyToAFlaggedTargetReplacesThenRestarts(setting: CodexNetworkAccessPaneSetting) async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        f.settings.storedInvalid[f.a.id] = "2"
        let target = try f.capture()
        try #require(target.invalidStoredLiteral == "2" && target.originalSetting == nil)

        let result = f.workspace.applyCodexNetworkAccess(target, setting: setting)

        #expect(result == .success(.restarted))
        #expect(f.settings.attempts.isEmpty, "the compare-and-set must never run for a flagged target")
        try #require(f.settings.replacements.count == 1)
        let replacement = try #require(f.settings.replacements.first)
        #expect(replacement.paneID == f.a.id && replacement.setting == setting)
        #expect(replacement.expectedStoredLiteral == "2" && replacement.sessionID == id)
        #expect(replacement.signalsBeforeCommit == 0 && replacement.startsBeforeCommit == 1)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
        #expect(f.settings.storedInvalid[f.a.id] == nil && f.settings.current(f.a.id) == setting)

        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }
        _ = try F.codexRequest(f.a, port: f.port, count: 2, network: Self.networkLiteral(setting), resumeID: id)
        #expect(f.a.claudeSessionID == id)
    }

    /// N49 (changed cell), SP11. Between begin and apply the cell changes to
    /// `-1`, is repaired to a valid On, or is removed. Fails if apply skips
    /// the replace's literal compare, calls setPaneSetting for the flagged
    /// target (the removed arm would then write), writes, or signals. The
    /// flagged permit runs first.
    @Test(arguments: ["changed", "repaired", "removed"])
    func applyToAFlaggedTargetRefusesAChangedCell(arm: String) throws {
        try F.requireFlaggedPermit()
        let f = try F.make()
        defer { f.finish() }
        f.settings.storedInvalid[f.a.id] = "2"
        let target = try f.capture()
        try #require(target.invalidStoredLiteral == "2")
        switch arm {
        case "changed":
            f.settings.storedInvalid[f.a.id] = "-1"
        case "repaired":
            f.settings.storedInvalid[f.a.id] = nil
            f.settings.values[f.a.id] = .on
        default:
            f.settings.storedInvalid[f.a.id] = nil
        }
        let invalid = f.settings.storedInvalid[f.a.id]
        let value = f.settings.current(f.a.id)

        #expect(f.workspace.applyCodexNetworkAccess(target, setting: .off) == .failure(.staleTarget))

        #expect(f.settings.replaceAttempts == [f.a.id], "a flagged target is applied through the repair path only")
        #expect(f.settings.attempts.isEmpty)
        #expect(f.settings.replacements.isEmpty && f.settings.writes.isEmpty)
        #expect(f.settings.storedInvalid[f.a.id] == invalid && f.settings.current(f.a.id) == value)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(f.a.state == .running)
    }

    /// N50 (Claude finding 7). The editor opened unflagged, then an outside
    /// writer left the cell invalid (`2`) before apply. Fails if apply
    /// passes setPaneSetting's invalidStoredValue through (the sheet would
    /// show the repair message, yet every retry repeats the same
    /// compare-and-set and fails again), routes the unflagged target to
    /// replaceInvalidPaneSetting, writes, or signals. Mapping every
    /// setPaneSetting error to staleTarget is also wrong; failedSaveNeverSignals
    /// pins persistenceFailed and readOnly as themselves. The follow-through
    /// re-captures (now flagged) and applies, proving close and reopen
    /// recovers through the repair path. The unflagged permit runs first.
    @Test(arguments: CodexNetworkAccessPaneSetting.allCases)
    func applyToAnUnflaggedTargetWhoseCellTurnedInvalidIsStale(stored: CodexNetworkAccessPaneSetting) throws {
        try F.requirePermit()
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        f.settings.values[f.a.id] = stored
        let target = try f.capture()
        try #require(target.invalidStoredLiteral == nil, "fixture premise: the captured target is unflagged")
        try #require(target.originalSetting == stored)
        f.settings.storedInvalid[f.a.id] = "2"

        #expect(f.workspace.applyCodexNetworkAccess(target, setting: .on) == .failure(.staleTarget))

        #expect(f.settings.attempts == [f.a.id], "an unflagged target is applied through the compare-and-set only")
        #expect(f.settings.replaceAttempts.isEmpty)
        #expect(f.settings.writes.isEmpty && f.settings.replacements.isEmpty)
        #expect(f.settings.storedInvalid[f.a.id] == "2" && f.settings.current(f.a.id) == stored)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.count == 1)
        #expect(f.a.state == .running)

        let reopened = try f.capture()
        try #require(reopened.invalidStoredLiteral == "2" && reopened.originalSetting == nil)

        #expect(f.workspace.applyCodexNetworkAccess(reopened, setting: .on) == .success(.restarted))

        #expect(f.settings.attempts == [f.a.id], "the reopened flagged target must not use the compare-and-set")
        try #require(f.settings.replacements.count == 1)
        let replacement = try #require(f.settings.replacements.first)
        #expect(replacement.paneID == f.a.id && replacement.setting == .on)
        #expect(replacement.expectedStoredLiteral == "2" && replacement.sessionID == id)
        #expect(f.settings.storedInvalid[f.a.id] == nil && f.settings.current(f.a.id) == .on)
        #expect(f.port.signals.map(\.signal) == [SIGTERM])
    }

    // MARK: - N51, N52 end to end on a real database

    /// N51, D8, SP11 (end to end, real database). A restored dormant Codex
    /// pane's cell is integer 2. Fails if Resume launches (the wired read
    /// stopped failing closed), refuses with anything but the invalid-pane
    /// text, or drops the conversation ID; if begin cannot open the flagged
    /// editor; if apply does not repair the cell through
    /// replaceInvalidPaneSetting (the raw row must become `integer|0`); or if
    /// the synchronous respawn from preflight-failed does not resume the
    /// same ID with the Off pair. The sibling's row is a surviving control.
    @Test func invalidPaneCellIsRepairedInAppAndThePaneRestarts() async throws {
        let r = try await N.makeRestoredWorkspace(panes: [
            N.RestoredPane(cell: .forced(literal: "2", raw: "integer|2")), N.RestoredPane(cell: .seeded(1)),
        ])
        defer { F.finish(r) }
        let record = try r.record(0), sibling = try r.record(1)
        let window = F.openWindow(r)
        let spawn = try r.spawn(record)
        let id = try #require(record.claudeSessionId)
        S.layOut(spawn.session)
        try #require(spawn.session.state == .dormant && spawn.port.startedRequests.isEmpty)

        spawn.session.resume()

        #expect(D.preflightReason(spawn.session) == N.invalidPaneSettingRefusal)
        #expect(spawn.port.startedRequests.isEmpty && spawn.session.claudeSessionID == id)

        let begin = r.workspace.beginCodexNetworkAccessEdit(paneID: record.id, inWindow: window)
        guard case .success(let target) = begin else {
            Issue.record("begin must open the flagged editor for the invalid cell; got \(begin)")
            return
        }
        #expect(target.invalidStoredLiteral == "2" && target.originalSetting == nil)
        #expect(target.sessionID == id)

        #expect(r.workspace.applyCodexNetworkAccess(target, setting: .off) == .success(.restarted))

        #expect(try await N.cell(r.url, pane: record.id) == "integer|0")
        #expect(try await N.cell(r.url, pane: sibling.id) == "integer|1")
        _ = try F.codexRequest(spawn.session, port: spawn.port, count: 1, network: "false", resumeID: id)
        #expect(spawn.session.claudeSessionID == id)
    }

    /// N49, N50 (real-database arm, SP11). After begin, the cell is changed
    /// outside the app past the CHECK: a flagged `2` becomes `-1`, or an
    /// unflagged valid `1` becomes `2`. Fails if apply's flagged path does
    /// not compare the exact literal inside the GRDB transaction (it would
    /// overwrite `-1`), or if the unflagged path passes the store's
    /// invalidStoredValue through instead of staleTarget, or writes. The
    /// reopened begin, flagged with the current literal, then saves: the
    /// permit that close and reopen recovers.
    @Test(arguments: ["flaggedChanged", "unflaggedTurnedInvalid"])
    func cellChangedOutsideAfterBeginIsStaleOnARealDatabase(arm: String) async throws {
        let flagged = arm == "flaggedChanged"
        let initial: N.RestoredCell = flagged ? .forced(literal: "2", raw: "integer|2") : .seeded(1)
        let r = try await N.makeRestoredWorkspace(panes: [N.RestoredPane(cell: initial)])
        defer { F.finish(r) }
        let record = try r.record(0)
        let window = F.openWindow(r)
        let begin = r.workspace.beginCodexNetworkAccessEdit(paneID: record.id, inWindow: window)
        guard case .success(let target) = begin else {
            Issue.record("real-database begin must open the editor; got \(begin)")
            return
        }
        if flagged {
            try #require(target.invalidStoredLiteral == "2" && target.originalSetting == nil)
            try await N.forceCell(r.url, pane: record.id, literal: "-1", raw: "integer|-1")
        } else {
            try #require(target.invalidStoredLiteral == nil && target.originalSetting == .on)
            try await N.forceCell(r.url, pane: record.id, literal: "2", raw: "integer|2")
        }
        let changed = flagged ? "integer|-1" : "integer|2"

        #expect(r.workspace.applyCodexNetworkAccess(target, setting: .off) == .failure(.staleTarget))

        #expect(try await N.cell(r.url, pane: record.id) == changed)
        let reopenedBegin = r.workspace.beginCodexNetworkAccessEdit(paneID: record.id, inWindow: window)
        guard case .success(let reopened) = reopenedBegin else {
            Issue.record("the reopened begin must open a flagged editor; got \(reopenedBegin)")
            return
        }
        #expect(reopened.invalidStoredLiteral == (flagged ? "-1" : "2") && reopened.originalSetting == nil)
        #expect(r.workspace.applyCodexNetworkAccess(reopened, setting: .off) == .success(.savedForNextStart(.inactivePane)))
        #expect(try await N.cell(r.url, pane: record.id) == "integer|0")
    }

    /// N52, D7, D8 (end to end, real database). A running Default pane, then
    /// the global is forced to `'1x'` outside the app. Fails if begin refuses
    /// because of the global, if apply Default does not commit and restart,
    /// if the respawn under the invalid global starts (or names the pane
    /// editor instead of Settings), if Settings cannot overwrite the invalid
    /// global, or if the next Restart does not read the repaired global.
    @Test func invalidGlobalIsRepairedInSettingsAndThePaneRestarts() async throws {
        let r = try await N.makeRestoredWorkspace(panes: [N.RestoredPane(cell: .none)])
        defer { F.finish(r) }
        let record = try r.record(0)
        let window = F.openWindow(r)
        let spawn = try r.spawn(record)
        let session = spawn.session, port = spawn.port
        let id = try #require(record.claudeSessionId)
        S.layOut(session)
        session.resume()
        _ = try F.codexRequest(session, port: port, count: 1, network: nil, resumeID: id)
        try await N.forceDefault(r.url, literal: "'1x'", raw: "text|'1x'")

        let begin = r.workspace.beginCodexNetworkAccessEdit(paneID: record.id, inWindow: window)
        guard case .success(let target) = begin else {
            Issue.record("an invalid global must not refuse the pane editor; got \(begin)")
            return
        }
        #expect(target.defaultMode == nil && target.originalSetting == .useDefault)

        #expect(r.workspace.applyCodexNetworkAccess(target, setting: .useDefault) == .success(.restarted))

        #expect(try await N.cell(r.url, pane: record.id) == "")
        #expect(port.signals.map(\.signal) == [SIGTERM])
        port.simulateTermination(generation: session.generation, rawWaitStatus: 0)
        await F.settle { D.preflightReason(session) != nil }
        #expect(D.preflightReason(session) == N.invalidDefaultRefusal)
        #expect(port.startedRequests.count == 1 && session.claudeSessionID == id)

        #expect(r.workspace.codexNetworkAccessSettings.setDefault(.off))
        #expect(try await N.globalCell(r.url) == "integer|0")

        session.restart()
        _ = try F.codexRequest(session, port: port, count: 2, network: "false", resumeID: id)
        #expect(session.launchedCodexNetworkAccess == Self.launch(.off, followed: true))
    }

    // MARK: - N53-N58 lifecycle

    /// N53, SP15. Fails if the feature adds its own respawn task that ignores
    /// the current intent, or if handleTermination's deferred intent switch
    /// is bypassed: a close, stop or quit after the save-triggered
    /// termination must win, with exactly one start and the value kept. The
    /// control proves the same steps without the later action respawn with
    /// the On pair.
    @Test(arguments: ["close", "stop", "quit"])
    func laterIntentWinsInSaveRestartGap(arm: String) async throws {
        let control = try F.make()
        defer { control.finish() }
        let controlID = try #require(control.a.claudeSessionID)
        try control.requireApply(try control.capture(), setting: .on, outcome: .restarted)
        control.port.simulateTermination(generation: control.a.generation, rawWaitStatus: 0)
        await F.settle { control.a.state == .running }
        _ = try F.codexRequest(control.a, port: control.port, count: 2, network: "true", resumeID: controlID)

        let f = try F.make()
        defer { f.finish() }
        try f.requireApply(try f.capture(), setting: .on, outcome: .restarted)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        try #require(f.a.state == .terminating(intent: .restart))
        try #require(!f.port.isRunning && f.port.startedRequests.count == 1)
        switch arm {
        case "close": f.workspace.closePane(id: f.a.id)
        case "stop": f.a.stop()
        default: f.workspace.terminateAllForApplicationQuit()
        }
        let finalState: PaneSessionState = arm == "stop" ? .dormant : .closed
        await F.settle { f.a.state == finalState }
        try #require(f.a.state == finalState, "the deferred production task must resolve the newer intent")
        for _ in 0..<20 { await Task.yield() }
        #expect(f.port.startedRequests.count == 1 && !f.port.isRunning)
        #expect(f.settings.current(f.a.id) == .on)
        if arm == "close" { #expect(f.workspace.sessionForTesting(id: f.a.id) == nil) }
    }

    /// N54. Fails if begin reuses a presentation ID or caches one target,
    /// reports a launch record for a pane that never started, or if apply
    /// writes without the `expected` compare (the second presentation's
    /// stale Off would replace On), or writes during begin.
    @Test func twoPresentationsFirstSaveWins() throws {
        try F.requirePermit()
        let f = try F.make(running: false)
        defer { f.finish() }
        let first = try f.begin()
        let second = try f.begin()
        #expect(first.id != second.id && first.paneID == second.paneID)
        #expect(first.originalSetting == .useDefault && second.originalSetting == .useDefault)
        #expect(first.launched == nil, "a dormant pane that never started has no launch record")
        try #require(f.settings.writes.isEmpty && f.settings.attempts.isEmpty)
        try f.requireApply(first, setting: .on, outcome: .savedForNextStart(.inactivePane))

        #expect(f.workspace.applyCodexNetworkAccess(second, setting: .off) == .failure(.staleTarget))

        #expect(f.settings.current(f.a.id) == .on && f.settings.writes.count == 1)
        let reopened = try f.begin()
        #expect(reopened.id != first.id && reopened.id != second.id)
        #expect(reopened.originalSetting == .on)
        #expect(f.port.signals.isEmpty && f.port.startedRequests.isEmpty)
    }

    /// N55, SP2. The existing compaction editor, then the network editor,
    /// on one running pane. Fails if either apply writes the other's table,
    /// or if the final respawn repeats `--no-daemon` (Codex exits 2), drops
    /// either segment, or orders the network pair before the compaction
    /// segment or after `resume`.
    @Test func compactionThenNetworkEditorsShareOneIsolationFlag() async throws {
        let f = try F.make()
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        let compactionBegin = f.workspace.beginCodexAutoCompactionEdit(paneID: f.a.id, inWindow: f.window)
        guard case .success(let compactionTarget) = compactionBegin else {
            Issue.record("the existing compaction begin must accept the Codex pane; got \(compactionBegin)")
            return
        }
        try #require(f.workspace.applyCodexAutoCompaction(compactionTarget, tokenLimit: 3000) == .success(.restarted))
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }
        try #require(f.a.state == .running && f.port.startedRequests.count == 2)
        let afterCompaction = try #require(f.port.startedRequests.last)
        try S.expectOverride(afterCompaction.arguments, decimal: "3000")

        try f.requireApply(try f.capture(), setting: .on, outcome: .restarted)
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running }

        try #require(f.a.state == .running && f.port.startedRequests.count == 3)
        let args = try #require(f.port.startedRequests.last).arguments
        #expect(Array(args.suffix(7)) == ["--no-daemon", "-c", F.compactionValue, "-c", F.onValue, "resume", id.uuidString])
        #expect(F.isolationCount(args) == 1)
        #expect(F.networkElements(args) == [F.onValue])
        #expect(f.compaction.values == [f.a.id: 3000] && f.compaction.writes.count == 1)
        #expect(f.settings.values == [f.a.id: .on] && f.settings.writes.count == 1)
    }

    /// N56, SP12 (real database). Fails if duplicatePane copies the pane's
    /// row (the duplicate would carry On instead of following the global
    /// Off, and its row count would be 1), or if Start Fresh deletes or
    /// ignores the row (the fresh argv must carry On with no `resume` and
    /// no old ID). The sibling's Off row is a surviving control.
    @Test(arguments: ["duplicate", "samePaneFresh"])
    func duplicateFollowsTheGlobalButStartFreshKeepsTheValue(arm: String) async throws {
        let r = try await N.makeRestoredWorkspace(
            panes: [N.RestoredPane(cell: .none), N.RestoredPane(cell: .seeded(0))], global: .seeded(0)
        )
        defer { F.finish(r) }
        let record = try r.record(0), sibling = try r.record(1)
        let window = F.openWindow(r)
        let spawn = try r.spawn(record)
        let begin = r.workspace.beginCodexNetworkAccessEdit(paneID: record.id, inWindow: window)
        guard case .success(let target) = begin else {
            Issue.record("real-database begin must accept the restored Codex pane; got \(begin)")
            return
        }
        try #require(r.workspace.applyCodexNetworkAccess(target, setting: .on) == .success(.savedForNextStart(.inactivePane)))
        try #require(try await N.cell(r.url, pane: record.id) == "integer|1")

        if arm == "duplicate" {
            let duplicate = try #require(r.workspace.duplicatePane(id: record.id))
            let port = try #require(duplicate.port as? FakeChildProcessPort)
            try #require(duplicate.id != record.id)
            _ = try F.codexRequest(duplicate, port: port, count: 1, network: "false", resumeID: nil)
            #expect(duplicate.launchedCodexNetworkAccess == Self.launch(.off, followed: true))
            #expect(try await N.cell(r.url, pane: duplicate.id) == "")
        } else {
            let oldID = try #require(spawn.session.claudeSessionID)
            spawn.session.startFreshSession()
            let request = try F.codexRequest(spawn.session, port: spawn.port, count: 1, network: "true", resumeID: nil)
            #expect(spawn.session.id == record.id)
            #expect(!request.arguments.contains(oldID.uuidString))
        }
        #expect(try await N.cell(r.url, pane: record.id) == "integer|1")
        #expect(try await N.cell(r.url, pane: sibling.id) == "integer|0")
        #expect(try await N.query(r.url, "SELECT count(*) FROM paneCodexNetworkAccess;") == "2")
    }

    /// N57, rule 4. Fails if begin or spawn keys the value by display name,
    /// branch or workstream rather than PaneID: after a rename, a branch
    /// change and a move into a workstream hosted by the other window, begin
    /// there must read On (and the old window must be stale), and the next
    /// Resume must carry the On pair.
    @Test func valueFollowsPaneIDAcrossRenameBranchAndMove() throws {
        try F.requirePermit()
        let f = try F.make(running: false)
        defer { f.finish() }
        let id = try #require(f.a.claudeSessionID)
        try f.requireApply(try f.capture(), setting: .on, outcome: .savedForNextStart(.inactivePane))
        try f.workspace.workstreams.renamePanes([f.a.id: "Renamed pane"])
        f.a.observedBranch = "feature/network-renamed"
        try #require(f.a.observedBranch == "feature/network-renamed")
        f.workspace.movePane(id: f.a.id, toWorkstream: f.destination)
        try #require(f.a.workstreamID == f.destination)
        try #require(f.workspace.windows.window(hosting: f.destination) == f.otherWindow)

        let moved = f.workspace.beginCodexNetworkAccessEdit(paneID: f.a.id, inWindow: f.otherWindow)
        guard case .success(let target) = moved else {
            Issue.record("begin in the pane's new hosting window must succeed; got \(moved)")
            return
        }
        #expect(target.paneID == f.a.id && target.windowID == f.otherWindow)
        #expect(target.originalSetting == .on)
        #expect(target.displayName == "Renamed pane")
        #expect(f.workspace.beginCodexNetworkAccessEdit(paneID: f.a.id, inWindow: f.window) == .failure(.staleTarget))
        f.workspace.contentSizeDidChange(windowID: f.otherWindow, size: CGSize(width: 800, height: 600))
        f.a.resume()
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: "true", resumeID: id)
    }

    /// N58. A Codex pane's conversation ID changes only through Start Fresh
    /// followed by discovery (PaneSession.noteDiscoveredSessionID ignores a
    /// disagreeing ID for Codex). Fails if the fresh clear or the discovery
    /// persist deletes or re-keys the row, or if the next restart resumes the
    /// old ID or drops the pair.
    @Test func newConversationKeepsTheValueAndResumesTheNewID() async throws {
        let f = try F.make(running: false)
        defer { f.finish() }
        let oldID = try #require(f.a.claudeSessionID)
        try f.requireApply(try f.capture(), setting: .on, outcome: .savedForNextStart(.inactivePane))

        f.a.startFreshSession()
        try #require(f.a.claudeSessionID == nil, "premise: a Codex Start Fresh clears the conversation ID")
        _ = try F.codexRequest(f.a, port: f.port, count: 1, network: "true", resumeID: nil)
        let newID = UUID()
        try #require(newID != oldID)
        try #require(f.a.noteDiscoveredSessionID(newID), "premise: the discovered ID persisted")
        try #require(f.owners.panes.first(where: { $0.id == f.a.id })?.claudeSessionId == newID)
        #expect(f.settings.current(f.a.id) == .on)

        f.a.restart()
        f.port.simulateTermination(generation: f.a.generation, rawWaitStatus: 0)
        await F.settle { f.a.state == .running && f.port.startedRequests.count == 2 }
        let request = try F.codexRequest(f.a, port: f.port, count: 2, network: "true", resumeID: newID)
        #expect(!request.arguments.contains(oldID.uuidString))
        #expect(f.settings.current(f.a.id) == .on)
    }
}
