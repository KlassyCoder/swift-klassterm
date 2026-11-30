import Foundation
import Testing
@testable import KlassTerm

/// B1–B5 and C7 use the Settings presentation and production registry.
/// The only connection activity is recorded by an injected fake.
@MainActor
@Suite("MCP Settings connection editor")
struct MCPServerConnectionEditorTests {
    private typealias X = MCPFixture

    private struct Fixture {
        let settings: MCPServerSettingsModel
        let registry: MCPServerRegistry
        let store: FakeMCPServerStore
        let secrets: FakeSecureValueStore
        let tester: ConnectionEditorTester
    }

    private func makeFixture(
        _ rows: [MCPServerRecord] = [],
        secrets: [String: String] = [:],
        tester: ConnectionEditorTester = ConnectionEditorTester()
    ) -> Fixture {
        let store = FakeMCPServerStore(rows: rows)
        let secureStore = FakeSecureValueStore()
        for (account, value) in secrets {
            secureStore.seed(account: account, value: value)
        }
        let registry = MCPServerRegistry(store: store, secureStore: secureStore, isReadOnly: false)
        registry.load()
        return Fixture(settings: settings(for: registry, tester: tester), registry: registry, store: store, secrets: secureStore, tester: tester)
    }

    private func settings(for registry: MCPServerRegistry, tester: ConnectionEditorTester) -> MCPServerSettingsModel {
        let projects = ProjectRegistry(store: StubProjectRegistryStore(snapshot: ProjectRegistrySnapshot(
            schemaVersion: ProjectRegistrySnapshot.supportedSchemaVersion, projects: []
        )))
        projects.load()
        let workstreams = WorkstreamRegistry(store: FakeWorkstreamStore())
        workstreams.load()
        return MCPServerSettingsModel(registry: registry, projects: projects, workstreams: workstreams, connectionTester: tester, affectedRunningPaneIDs: { _, _ in [] })
    }

    private func add(_ draft: MCPServerDraft, in fixture: Fixture) throws -> MCPServerEditorModel {
        fixture.settings.presentAdd()
        let editor = try #require(fixture.settings.editor)
        #expect(editor.connectionTestStatus == .idle)
        editor.draft = draft
        return editor
    }

    private func edit(_ record: MCPServerRecord, in fixture: Fixture) throws -> MCPServerEditorModel {
        fixture.settings.presentEdit(id: record.id)
        let editor = try #require(fixture.settings.editor)
        #expect(editor.existingServerID == record.id)
        #expect(editor.connectionTestStatus == .idle)
        return editor
    }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline && !Task.isCancelled {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func start(_ editor: MCPServerEditorModel) throws -> Task<Void, Never> {
        let task = editor.testConnection()
        try #require(editor.connectionTestStatus == .testing, "The accepted draft must start testing synchronously")
        try #require(editor.isConnectionTestInFlight)
        return try #require(task)
    }

    private func finish(_ task: Task<Void, Never>) async throws {
        var completed = false
        let observer = Task { @MainActor in
            await task.value
            completed = true
        }
        defer { observer.cancel() }
        let didFinish = await waitUntil { completed }
        try #require(didFinish, "The original editor attempt did not finish after the fixture returned")
    }

    private func run(_ editor: MCPServerEditorModel, expecting status: MCPConnectionTestStatus = .connected) async throws {
        let task = try start(editor)
        try await finish(task)
        try #require(editor.connectionTestStatus == status)
        #expect(!editor.isConnectionTestInFlight)
    }

    private func refuse(_ editor: MCPServerEditorModel, with failure: MCPConnectionTestFailure) throws {
        let task = editor.testConnection()
        try #require(editor.connectionTestStatus == .failed(failure), "Preparation must publish the specific refusal synchronously")
        #expect(task == nil)
        #expect(!editor.isConnectionTestInFlight)
    }

    private func heldAttempt(
        _ editor: MCPServerEditorModel,
        gate: EditorProbeGate,
        tester: ConnectionEditorTester,
        attemptCount: Int = 1
    ) async throws -> Task<Void, Never> {
        let task = try start(editor)
        let entered = await waitUntil {
            let callCount = await tester.calls.count
            return gate.isWaiting && callCount >= attemptCount
        }
        try #require(entered, "The fake must capture the attempt before the editor lifecycle changes")
        return task
    }

    private func requireHTTP(
        _ call: MCPConnectionTestConfiguration?,
        url: String,
        headers: [String: String]
    ) throws {
        let configuration = try #require(call)
        let actual = try #require({ () -> (url: URL, headers: [String: String])? in
            if case .http(let endpoint, let fields) = configuration {
                return (url: endpoint, headers: fields)
            }
            return nil
        }())
        #expect(actual.url.absoluteString == url)
        #expect(actual.headers == headers)
    }

    private func requireStdio(
        _ call: MCPConnectionTestConfiguration?,
        command: String,
        arguments: [String],
        path: String,
        entries: [String: String]
    ) throws {
        let configuration = try #require(call)
        let actual = try #require({ () -> (command: String, arguments: [String], environment: [String: String], directory: URL)? in
            if case .stdio(let executable, let argv, let environment, let directory) = configuration {
                return (command: executable, arguments: argv, environment: environment, directory: directory)
            }
            return nil
        }())
        let home = FileManager.default.homeDirectoryForCurrentUser
        var expected = entries
        expected["HOME"] = home.path
        expected["PATH"] = path
        #expect(actual.command == command)
        #expect(actual.arguments == arguments)
        #expect(actual.environment == expected)
        #expect(actual.directory.path == home.path)
    }

    private func expectReads(_ fixture: Fixture, accounts: [String]) {
        #expect(fixture.secrets.reads.map(\.account) == accounts)
        #expect(fixture.secrets.reads.allSatisfy { !$0.allowUserInteraction })
    }

    enum InvalidTransportInput: CaseIterable {
        case blankCommand, malformedURL, unsupportedTransport
    }

    /// B1. Starting I/O for unsupported or invalid transport input, or
    /// requiring a completed name, current scope, or enabled server to Test,
    /// changes one of these values.
    @Test(arguments: InvalidTransportInput.allCases)
    func onlyValidConnectionInputIsRequired(_ invalid: InvalidTransportInput) async throws {
        let fixture = makeFixture()
        var draft = X.stdioDraft("", scope: .workstream(WorkstreamID()), command: "  ", isEnabled: false)
        switch invalid {
        case .blankCommand: break
        case .malformedURL:
            draft.transport = .http
            draft.url = "https://"
        case .unsupportedTransport:
            draft.transport = .unsupported("fixture-legacy")
        }
        let editor = try add(draft, in: fixture)
        #expect(await fixture.tester.calls.count == 0)
        try refuse(editor, with: .invalidConfiguration)
        #expect(await fixture.tester.calls.count == 0)

        let endpoint = "https://draft.test/mcp"
        editor.draft.transport = .http
        editor.draft.url = endpoint
        try await run(editor)
        try requireHTTP(await fixture.tester.calls.first, url: endpoint, headers: [:])
        editor.draft.name = "completed-name"
        #expect(editor.connectionTestStatus == .idle)
        #expect(!editor.isConnectionTestInFlight)
        #expect(fixture.store.rows.isEmpty && fixture.store.totalWrites == 0)
        expectReads(fixture, accounts: [])
        #expect(fixture.secrets.writeCount == 0 && fixture.secrets.deleteCount == 0)
    }

    /// B1. Calling the tester from Open/Save, using the saved transport instead
    /// of the unsaved edit, or passing inactive credential rows breaks the
    /// recorded call and real store controls.
    @Test func openAndSaveAreIndependentAndTestUsesUnsavedActiveTransport() async throws {
        let oldHeader = X.secure(.header, "Authorization", valueBytes: 16)
        let row = X.http("stored", url: "https://stored.test/mcp", headers: [oldHeader])
        let account = X.account(oldHeader.id)
        let fixture = makeFixture([row], secrets: [account: "fixture-old-http"])

        let fresh = try add(X.httpDraft("save-alone", headers: [X.entryDraft("Authorization", "fixture-add", isSecure: true)]), in: fixture)
        let freshHeader = try #require(fresh.draft.headers.first)
        fixture.settings.saveEditor(ifCurrentIs: fresh.presentationID)
        let inserted = try #require(fixture.store.rows.first { $0.name == "save-alone" })
        #expect(fixture.store.insertCount == 1)
        #expect(inserted.headers.first?.id == freshHeader.id)
        #expect(fixture.secrets.items[X.account(freshHeader.id)] == "fixture-add")

        let editor = try edit(row, in: fixture)
        editor.draft.name = "save-edit-alone"
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        let edited = try #require(fixture.store.row(id: row.id))
        #expect(edited.name == "save-edit-alone")
        #expect(fixture.store.updateCount == 1)
        #expect(await fixture.tester.calls.isEmpty)

        let newEditor = try edit(edited, in: fixture)
        newEditor.draft.transport = .stdio
        newEditor.draft.command = "  /bin/echo  "
        newEditor.draft.arguments = ["", "two words", "$(fixture)"]
        newEditor.draft.environment = [
            X.entryDraft("PATH", "/usr/bin:/bin"),
            X.entryDraft("MCP_TEST_VALUE", "fixture-new-stdio", isSecure: true),
        ]
        let savedRows = fixture.store.rows
        let savedItems = fixture.secrets.items
        try await run(newEditor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 1)
        try requireStdio(calls.first, command: "/bin/echo", arguments: ["", "two words", "$(fixture)"], path: "/usr/bin:/bin", entries: ["MCP_TEST_VALUE": "fixture-new-stdio"])
        #expect(fixture.store.rows == savedRows && fixture.store.totalWrites == 2)
        #expect(fixture.secrets.items == savedItems)
        expectReads(fixture, accounts: [])
        #expect(fixture.secrets.writeCount == 1 && fixture.secrets.deleteCount == 0)
    }

    /// B5. Skipping probe-only validation forwards a typed or retained value to the tester. Applying it to Save blocks the ordinary catalog writes.
    @Test func lossyHTTPHeadersRefuseTestingAndAllowSave() async throws {
        let endpoint = "https://fixture-header-endpoint.test/mcp"
        let headerName = "X-Fixture-Header"
        let value = "fixture-漢-value"
        let ascii = "A! ~  z"
        let expectedCopy = "Use printable ASCII in HTTP header values, with spaces only between characters."

        func checkRefusal(_ editor: MCPServerEditorModel, in fixture: Fixture) async throws {
            let task = editor.testConnection()
            #expect(editor.connectionTestStatus == .failed(.unsupportedHTTPHeaderValue))
            #expect(task == nil)
            #expect(!editor.isConnectionTestInFlight)
            let message = editor.connectionTestStatus.message
            #expect(message == expectedCopy)
            #expect(message?.contains(endpoint) == false)
            #expect(message?.contains(headerName) == false)
            #expect(message?.contains(value) == false)
            if let task { try await finish(task) }
            #expect(await fixture.tester.calls.isEmpty)
            #expect(fixture.store.totalWrites == 0 && fixture.secrets.writeCount == 0)
        }

        let plain = makeFixture()
        let typedHeader = X.entryDraft(headerName, value)
        let adding = try add(X.httpDraft("typed-header", url: endpoint, headers: [typedHeader]), in: plain)
        try #require(adding.draft.headers.first?.value == value)
        try await checkRefusal(adding, in: plain)
        expectReads(plain, accounts: [])
        plain.settings.saveEditor(ifCurrentIs: adding.presentationID)
        #expect(plain.settings.editor == nil)
        #expect(plain.store.insertCount == 1)
        let inserted = try #require(plain.store.rows.first)
        #expect(inserted.headers.map(\.value) == [value])

        let stored = X.secure(.header, headerName, valueBytes: value.utf8.count)
        let account = X.account(stored.id)
        let row = X.http("retained-header", url: endpoint, headers: [stored])
        let secure = makeFixture([row], secrets: [account: value])
        let editing = try edit(row, in: secure)
        let retained = try #require(editing.draft.headers.first)
        try #require(retained.value.isEmpty && retained.isSecure && retained.existingEntryID == stored.id)
        try #require(editing.draft.url == endpoint && secure.secrets.items[account] == value)
        editing.draft.name = "renamed-retained-header"
        try await checkRefusal(editing, in: secure)
        expectReads(secure, accounts: [account])
        secure.settings.saveEditor(ifCurrentIs: editing.presentationID)
        #expect(secure.settings.editor == nil)
        #expect(secure.store.updateCount == 1)
        let saved = try #require(secure.store.row(id: row.id))
        #expect(saved.name == "renamed-retained-header" && saved.headers == [stored])
        #expect(secure.secrets.items[account] == value && secure.secrets.writeCount == 0)

        let reopened = try edit(saved, in: secure)
        let savedHeader = try #require(reopened.draft.headers.first)
        let callsBeforeReplacement = await secure.tester.calls.count
        reopened.setEntryValue(kind: .header, id: savedHeader.id, ascii)
        try await run(reopened)
        let calls = await secure.tester.calls
        #expect(calls.count == callsBeforeReplacement + 1)
        try requireHTTP(calls.last, url: endpoint, headers: [headerName: ascii])
        expectReads(secure, accounts: [account])
    }

    /// B2. Looking up retained credentials by draft UUID, name, or another
    /// definition, enabling Keychain interaction, or preferring stored bytes
    /// over typed bytes changes the read log or captured request.
    @Test func retainedHeaderUsesStoredUUIDAcrossRenameAndSameOriginEdit() async throws {
        let retained = X.secure(.header, "Authorization", valueBytes: 19)
        let nameDecoy = X.secure(.header, "X-Token", valueBytes: 18, ordinal: 1)
        let scopeDecoy = X.secure(.header, "X-Token", valueBytes: 19)
        let original = X.http("duplicate", url: "https://peer.test/old", headers: [retained, nameDecoy])
        let other = X.http("duplicate", scope: .projects([]), headers: [scopeDecoy])
        let account = X.account(retained.id)
        let fixture = makeFixture([other, original], secrets: [
            account: "fixture-right-value",
            X.account(nameDecoy.id): "fixture-name-decoy",
            X.account(scopeDecoy.id): "fixture-scope-decoy",
        ])
        let editor = try edit(original, in: fixture)
        var header = try #require(editor.draft.headers.first { $0.existingEntryID == retained.id })
        #expect(header.id != retained.id && header.value.isEmpty)
        #expect(fixture.store.rows.map(\.id) == [other.id, original.id])
        header.name = "X-Token"
        editor.draft.headers = [header]
        let editedURL = "https://peer.test:443/unsaved?mode=probe"
        editor.draft.url = editedURL
        try await run(editor)
        try requireHTTP(await fixture.tester.calls.first, url: editedURL, headers: ["X-Token": "fixture-right-value"])
        expectReads(fixture, accounts: [account])

        editor.setEntryValue(kind: .header, id: header.id, "fixture-typed-replacement")
        try await run(editor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 2)
        try requireHTTP(calls.last, url: editedURL, headers: ["X-Token": "fixture-typed-replacement"])
        expectReads(fixture, accounts: [account])
        #expect(fixture.store.row(id: original.id) == original)
        #expect(fixture.store.totalWrites == 0 && fixture.secrets.writeCount == 0 && fixture.secrets.deleteCount == 0)
    }

    enum DestinationChange: CaseIterable {
        case host, scheme, port, command, arguments, path

        var isHTTP: Bool {
            switch self {
            case .host, .scheme, .port: return true
            case .command, .arguments, .path: return false
            }
        }
    }

    /// B2. Removing one of the HTTP origin or stdio command/argv/PATH
    /// comparisons would read and forward the blank entry's stored secret.
    /// Adding those probe checks to Save would block the paired store write.
    @Test(arguments: DestinationChange.allCases)
    func changedDestinationRequiresNewTypedCredential(_ change: DestinationChange) async throws {
        let kind: MCPEntryKind = change.isHTTP ? .header : .environment
        let entryName = change.isHTTP ? "Authorization" : "TOKEN"
        let oldValue = "fixture-kept-value"
        let token = X.secure(kind, entryName, valueBytes: oldValue.utf8.count)
        let account = X.account(token.id)
        let origin = "https://peer.test/mcp"
        let path = "/usr/bin:/bin"
        let row = change.isHTTP
            ? X.http("destination", url: origin, headers: [token])
            : X.stdio("destination", command: "/bin/echo", arguments: ["original"], environment: [token, X.plain(.environment, "PATH", path, ordinal: 1)])
        let fixture = makeFixture([row], secrets: [account: oldValue])
        let editor = try edit(row, in: fixture)
        let entries = change.isHTTP ? editor.draft.headers : editor.draft.environment
        let draftToken = try #require(entries.first { $0.existingEntryID == token.id })
        if !change.isHTTP {
            editor.draft.command = "   /bin/echo "
        }
        try await run(editor)
        let compatible = await fixture.tester.calls.first
        if change.isHTTP {
            try requireHTTP(compatible, url: origin, headers: [entryName: oldValue])
        } else {
            try requireStdio(compatible, command: "/bin/echo", arguments: ["original"], path: path, entries: [entryName: oldValue])
        }
        expectReads(fixture, accounts: [account])

        switch change {
        case .host: editor.draft.url = "https://other.test/mcp"
        case .scheme: editor.draft.url = "http://peer.test:443/mcp"
        case .port: editor.draft.url = "https://peer.test:444/mcp"
        case .command: editor.draft.command = "/bin/cat"
        case .arguments: editor.draft.arguments = ["changed"]
        case .path:
            let draftPath = try #require(entries.first { $0.name == "PATH" })
            editor.setEntryValue(kind: .environment, id: draftPath.id, "/bin:/usr/bin")
        }
        try refuse(editor, with: .credentialDestinationChanged)
        #expect(await fixture.tester.calls.count == 1)
        expectReads(fixture, accounts: [account])

        let typed = "fixture-new-destination"
        editor.setEntryValue(kind: kind, id: draftToken.id, typed)
        try await run(editor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 2)
        switch change {
        case .host: try requireHTTP(calls.last, url: "https://other.test/mcp", headers: [entryName: typed])
        case .scheme: try requireHTTP(calls.last, url: "http://peer.test:443/mcp", headers: [entryName: typed])
        case .port: try requireHTTP(calls.last, url: "https://peer.test:444/mcp", headers: [entryName: typed])
        case .command: try requireStdio(calls.last, command: "/bin/cat", arguments: ["original"], path: path, entries: [entryName: typed])
        case .arguments: try requireStdio(calls.last, command: "/bin/echo", arguments: ["changed"], path: path, entries: [entryName: typed])
        case .path: try requireStdio(calls.last, command: "/bin/echo", arguments: ["original"], path: "/bin:/usr/bin", entries: [entryName: typed])
        }
        expectReads(fixture, accounts: [account])

        editor.setEntryValue(kind: kind, id: draftToken.id, "")
        try refuse(editor, with: .credentialDestinationChanged)
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        let saved = try #require(fixture.store.row(id: row.id))
        #expect(fixture.settings.editor == nil && fixture.store.updateCount == 1)
        #expect((change.isHTTP ? saved.headers : saved.environment).contains { $0.id == token.id && $0.isSecure })
        switch change {
        case .host: #expect(saved.url == "https://other.test/mcp")
        case .scheme: #expect(saved.url == "http://peer.test:443/mcp")
        case .port: #expect(saved.url == "https://peer.test:444/mcp")
        case .command: #expect(saved.command == "/bin/cat")
        case .arguments: #expect(saved.arguments == ["changed"])
        case .path: #expect(saved.environment.first { $0.name == "PATH" }?.value == "/bin:/usr/bin")
        }
        #expect(fixture.secrets.items[account] == oldValue && fixture.secrets.writeCount == 0)
        #expect(await fixture.tester.calls.count == 2)
        expectReads(fixture, accounts: [account])
    }

    enum MissingCredential: CaseIterable {
        case new, turnedSecure, wrongKind, absent, revoked
    }

    /// B2. Reading a blank new/turned-secure/wrong-kind value, treating a
    /// missing or revoked Keychain item as empty, or refusing a typed retry
    /// changes the outcome or the exact noninteractive read count.
    @Test(arguments: MissingCredential.allCases)
    func unretainedOrUnavailableCredentialsCanBeReplaced(_ missing: MissingCredential) async throws {
        let name = "Authorization"
        let stored = missing == .turnedSecure
            ? X.plain(.header, name, "fixture-old-plain")
            : X.secure(missing == .wrongKind ? .environment : .header, missing == .wrongKind ? "TOKEN" : name, valueBytes: 14)
        let row = missing == .wrongKind
            ? X.stdio("needs-value", environment: [stored])
            : X.http("needs-value", headers: missing == .new ? [] : [stored])
        let account = X.account(stored.id)
        let seeded: [String: String] = missing == .absent ? [:] : [account: "fixture-canary"]
        let fixture = makeFixture([row], secrets: seeded)
        if missing == .revoked {
            fixture.secrets.readFailures[account] = .interactionRequired
        }
        let editor = try edit(row, in: fixture)
        let endpoint = "https://x.test/mcp"
        editor.draft.transport = .http
        editor.draft.url = endpoint
        let blank = X.entryDraft(name, "", isSecure: true, existing: missing == .new ? nil : stored.id)
        editor.draft.headers = [blank]
        try refuse(editor, with: .missingCredential)
        #expect(await fixture.tester.calls.isEmpty)
        let expectedReads = missing == .absent || missing == .revoked ? [account] : []
        expectReads(fixture, accounts: expectedReads)

        editor.setEntryValue(kind: .header, id: blank.id, "fixture-typed")
        try await run(editor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 1)
        try requireHTTP(calls.first, url: endpoint, headers: [name: "fixture-typed"])
        expectReads(fixture, accounts: expectedReads)
        #expect(fixture.store.rows == [row] && fixture.store.totalWrites == 0)
        #expect(fixture.secrets.items == seeded && fixture.secrets.writeCount == 0 && fixture.secrets.deleteCount == 0)
    }

    enum DraftChange: CaseIterable {
        case url, secret, transport
    }

    /// B3. Removing the in-flight guard or dropping cancellation and stale
    /// result invalidation from a draft mutation permits a duplicate call
    /// or publishes the deliberately late success.
    @Test(arguments: DraftChange.allCases)
    func aDraftChangeCancelsTheOldAttemptUntilItFinishes(_ change: DraftChange) async throws {
        let gate = EditorProbeGate()
        defer { gate.release() }
        let fixture = makeFixture(tester: ConnectionEditorTester(gates: [gate]))
        let originalURL = "https://first.test/mcp"
        let header = X.entryDraft("Authorization", "fixture-original", isSecure: true)
        let editor = try add(X.httpDraft("draft-change", url: originalURL, headers: [header]), in: fixture)
        let old = try await heldAttempt(editor, gate: gate, tester: fixture.tester)
        try requireHTTP(await fixture.tester.calls.first, url: originalURL, headers: ["Authorization": "fixture-original"])
        #expect(!gate.isCancelled)

        let repeated = editor.testConnection()
        #expect(repeated == nil)
        #expect(editor.connectionTestStatus == .testing)
        #expect(await fixture.tester.calls.count == 1)

        switch change {
        case .url: editor.draft.url = "https://changed.test/mcp"
        case .secret: editor.setEntryValue(kind: .header, id: header.id, "fixture-changed")
        case .transport:
            editor.draft.transport = .stdio
            editor.draft.command = "/bin/echo"
            editor.draft.arguments = ["changed"]
            editor.draft.environment = [X.entryDraft("PATH", "/usr/bin:/bin"), X.entryDraft("TOKEN", "fixture-new-kind")]
        }
        #expect(editor.connectionTestStatus == .idle)
        #expect(editor.isConnectionTestInFlight)
        let duringCancellation = editor.testConnection()
        #expect(duringCancellation == nil)
        #expect(await fixture.tester.calls.count == 1)
        #expect(gate.isWaiting && gate.isCancelled)
        #expect(old.isCancelled)

        gate.release()
        try await finish(old)
        #expect(editor.connectionTestStatus == .idle)
        #expect(!editor.isConnectionTestInFlight)
        try await run(editor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 2)
        switch change {
        case .url: try requireHTTP(calls.last, url: "https://changed.test/mcp", headers: ["Authorization": "fixture-original"])
        case .secret: try requireHTTP(calls.last, url: originalURL, headers: ["Authorization": "fixture-changed"])
        case .transport: try requireStdio(calls.last, command: "/bin/echo", arguments: ["changed"], path: "/usr/bin:/bin", entries: ["TOKEN": "fixture-new-kind"])
        }
        #expect(fixture.store.totalWrites == 0 && fixture.secrets.writeCount == 0)
    }

    enum ExternalChange: CaseIterable {
        case edit, delete
    }

    /// B3. Removing the current-record check at completion would publish
    /// success after another Settings presentation changed or removed it.
    @Test(arguments: ExternalChange.allCases)
    func externalRecordChangeRejectsTheCapturedResult(_ change: ExternalChange) async throws {
        let gate = EditorProbeGate()
        defer { gate.release() }
        let originalURL = "https://first.test/mcp"
        let row = X.http("external", url: originalURL)
        let fixture = makeFixture([row], tester: ConnectionEditorTester(gates: [gate]))
        let editor = try edit(row, in: fixture)
        let attempt = try await heldAttempt(editor, gate: gate, tester: fixture.tester)
        try requireHTTP(await fixture.tester.calls.first, url: originalURL, headers: [:])

        let other = settings(for: fixture.registry, tester: fixture.tester)
        switch change {
        case .edit:
            other.presentEdit(id: row.id)
            let external = try #require(other.editor)
            external.draft.url = "https://changed.test/mcp"
            other.saveEditor(ifCurrentIs: external.presentationID)
            try #require(fixture.store.row(id: row.id)?.url == "https://changed.test/mcp")
            #expect(fixture.store.updateCount == 1)
        case .delete:
            other.requestDelete(id: row.id)
            other.confirmDelete()
            try #require(fixture.store.row(id: row.id) == nil)
            #expect(fixture.store.deleteCount == 1)
        }
        #expect(fixture.settings.editor?.presentationID == editor.presentationID)
        gate.release()
        try await finish(attempt)
        #expect(editor.connectionTestStatus == .failed(.settingsChanged))
        #expect(!editor.isConnectionTestInFlight)
        #expect(await fixture.tester.calls.count == 1)

        let corrected: MCPServerEditorModel
        switch change {
        case .edit: corrected = try edit(try #require(fixture.store.row(id: row.id)), in: fixture)
        case .delete: corrected = try add(X.httpDraft("replacement", url: "https://changed.test/mcp"), in: fixture)
        }
        try await run(corrected)
        let calls = await fixture.tester.calls
        #expect(calls.count == 2)
        try requireHTTP(calls.last, url: "https://changed.test/mcp", headers: [:])
    }

    enum PresentationEnding: CaseIterable {
        case save, cancel, replace, delete
    }

    /// B4. Omitting cancellation on a Settings close path or allowing an
    /// old presentation ID or completion to change the replacement sheet
    /// breaks the held, independent second attempt.
    @Test(arguments: PresentationEnding.allCases)
    func endingPresentationCancelsOnlyItsOwnAttempt(_ ending: PresentationEnding) async throws {
        let oldGate = EditorProbeGate()
        let newGate = EditorProbeGate()
        defer {
            oldGate.release()
            newGate.release()
        }
        let row = X.http("closing", url: "https://old.test/mcp")
        let fixture = makeFixture([row], tester: ConnectionEditorTester(gates: [oldGate, newGate]))
        let editor = try edit(row, in: fixture)
        let header = X.entryDraft("Authorization", "fixture-old-typed", isSecure: true)
        editor.draft.headers = [header]
        let old = try await heldAttempt(editor, gate: oldGate, tester: fixture.tester)
        try requireHTTP(await fixture.tester.calls.first, url: "https://old.test/mcp", headers: ["Authorization": "fixture-old-typed"])
        #expect(!oldGate.isCancelled)

        let newHeader = X.entryDraft("Authorization", "fixture-new-typed", isSecure: true)
        let newDraft = X.httpDraft("fresh", url: "https://new.test/mcp", headers: [newHeader])
        let fresh: MCPServerEditorModel
        switch ending {
        case .save:
            fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
            try #require(fixture.settings.editor == nil, "Save while testing must close the presentation")
            #expect(fixture.store.updateCount == 1)
            #expect(fixture.store.row(id: row.id)?.headers.first?.id == header.id)
            #expect(fixture.secrets.items[X.account(header.id)] == "fixture-old-typed")
            fresh = try add(newDraft, in: fixture)
        case .cancel:
            fixture.settings.dismissEditor(ifCurrentIs: editor.presentationID)
            try #require(fixture.settings.editor == nil)
            #expect(fixture.store.row(id: row.id) == row && fixture.store.totalWrites == 0)
            fresh = try add(newDraft, in: fixture)
        case .replace:
            fresh = try add(newDraft, in: fixture)
            #expect(fixture.store.row(id: row.id) == row && fixture.store.totalWrites == 0)
        case .delete:
            fixture.settings.requestDelete(id: row.id)
            fixture.settings.confirmDelete()
            try #require(fixture.settings.editor == nil)
            #expect(fixture.store.row(id: row.id) == nil && fixture.store.deleteCount == 1)
            fresh = try add(newDraft, in: fixture)
        }
        #expect(editor.isClosed)
        #expect(editor.draft.headers.first?.value == "")
        #expect(oldGate.isWaiting && oldGate.isCancelled)
        #expect(old.isCancelled)
        #expect(fresh.presentationID != editor.presentationID)

        let new = try await heldAttempt(fresh, gate: newGate, tester: fixture.tester, attemptCount: 2)
        let calls = await fixture.tester.calls
        #expect(calls.count == 2)
        try requireHTTP(calls.last, url: "https://new.test/mcp", headers: ["Authorization": "fixture-new-typed"])
        fixture.settings.dismissEditor(ifCurrentIs: editor.presentationID)
        oldGate.release()
        try await finish(old)
        #expect(editor.connectionTestStatus != .connected)
        #expect(fixture.settings.editor?.presentationID == fresh.presentationID)
        #expect(fresh.connectionTestStatus == .testing && fresh.isConnectionTestInFlight)
        #expect(fresh.draft.headers.first?.value == "fixture-new-typed")
        #expect(newGate.isWaiting && !newGate.isCancelled)
        newGate.release()
        try await finish(new)
        #expect(fresh.connectionTestStatus == .connected)
        #expect(!fresh.isConnectionTestInFlight)
    }

    /// B4. Gating Add or Edit on transport success would stop the actual
    /// store and Keychain writes after an authentication failure.
    @Test func transportFailureLeavesAddAndEditAvailable() async throws {
        let fixture = makeFixture(tester: ConnectionEditorTester(outcome: .failure(.authenticationRequired)))
        let token = X.entryDraft("Authorization", "fixture-add-secret", isSecure: true)
        let draft = X.httpDraft("advisory", url: "https://advisory.test/add", headers: [token])
        let added = try add(draft, in: fixture)
        try await run(added, expecting: .failed(.authenticationRequired))
        try requireHTTP(await fixture.tester.calls.first, url: "https://advisory.test/add", headers: ["Authorization": "fixture-add-secret"])
        #expect(fixture.store.totalWrites == 0 && fixture.secrets.writeCount == 0)
        fixture.settings.saveEditor(ifCurrentIs: added.presentationID)
        let row = try #require(fixture.store.rows.first)
        let account = X.account(token.id)
        #expect(fixture.store.insertCount == 1 && fixture.settings.editor == nil)
        #expect(fixture.secrets.items[account] == "fixture-add-secret")
        #expect(added.isClosed && added.draft.headers.first?.value == "")

        let edited = try edit(row, in: fixture)
        let retained = try #require(edited.draft.headers.first)
        edited.draft.url = "https://advisory.test/edit"
        edited.setEntryValue(kind: .header, id: retained.id, "fixture-edit-secret")
        try await run(edited, expecting: .failed(.authenticationRequired))
        let calls = await fixture.tester.calls
        try requireHTTP(calls.last, url: "https://advisory.test/edit", headers: ["Authorization": "fixture-edit-secret"])
        #expect(fixture.store.updateCount == 0 && fixture.secrets.writeCount == 1)
        fixture.settings.saveEditor(ifCurrentIs: edited.presentationID)
        #expect(fixture.store.row(id: row.id)?.url == "https://advisory.test/edit")
        #expect(fixture.store.updateCount == 1 && fixture.settings.editor == nil)
        #expect(fixture.secrets.items[account] == "fixture-edit-secret" && fixture.secrets.writeCount == 2)
        #expect(edited.isClosed && edited.draft.headers.first?.value == "")
        #expect(await fixture.tester.calls.count == 2)
        expectReads(fixture, accounts: [])
    }

    /// B4. Clearing probe feedback on an ordinary refused Save, or keeping
    /// it across a partially committed Save that changed the record, changes
    /// the outcome visible in the presentation.
    @Test func failedSavePreservesFeedbackUntilSettingsActuallyChange() async throws {
        let row = X.http("retry", url: "https://retry.test/before")
        let fixture = makeFixture([row], tester: ConnectionEditorTester(outcome: .failure(.unreachable)))
        let token = X.entryDraft("Authorization", "fixture-retry-secret", isSecure: true)
        let editor = try edit(row, in: fixture)
        editor.draft.url = "https://retry.test/after"
        editor.draft.name = ""
        editor.draft.headers = [token]
        try await run(editor, expecting: .failed(.unreachable))
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(fixture.store.row(id: row.id) == row && fixture.store.updateCount == 0)
        #expect(fixture.settings.editor?.presentationID == editor.presentationID)
        #expect(editor.saveMessage != nil)
        #expect(editor.connectionTestStatus == .failed(.unreachable))

        editor.draft.name = "retry"
        try await run(editor, expecting: .failed(.unreachable))
        fixture.secrets.writeFailuresRemaining = 1
        fixture.settings.saveEditor(ifCurrentIs: editor.presentationID)
        #expect(fixture.store.row(id: row.id)?.url == "https://retry.test/after")
        #expect(fixture.store.updateCount == 1 && fixture.secrets.writeCount == 1)
        #expect(fixture.secrets.items[X.account(token.id)] == nil)
        #expect(fixture.settings.editor?.presentationID == editor.presentationID)
        #expect(editor.connectionTestStatus == .idle)
        #expect(await fixture.tester.calls.count == 2)
    }

    enum UnsafeHTTPInput: CaseIterable {
        case userinfo, accept, contentType, contentLength, host, connection, transferEncoding, sessionID, protocolVersion, invalidHeaderName

        var header: String? {
            switch self {
            case .userinfo: return nil
            case .accept: return "aCcEpT"
            case .contentType: return "Content-Type"
            case .contentLength: return "Content-Length"
            case .host: return "Host"
            case .connection: return "Connection"
            case .transferEncoding: return "Transfer-Encoding"
            case .sessionID: return "McP-SesSion-Id"
            case .protocolVersion: return "MCP-Protocol-Version"
            case .invalidHeaderName: return "fixture header name canary"
            }
        }
    }

    /// B5. Allowing userinfo or probe-owned headers, or interpolating a
    /// validation error with raw draft data, changes refusal, transport
    /// calls, or the exact synthetic canaries visible in footer copy.
    @Test(arguments: UnsafeHTTPInput.allCases)
    func unsafeHTTPInputsNeverReachTransportOrFailureCopy(_ unsafe: UnsafeHTTPInput) async throws {
        let fixture = makeFixture()
        let credential = "fixture-header-value-canary"
        let endpoint = "https://fixture-url-canary.test/mcp"
        let userinfo = "fixture-userinfo-canary"
        let command = "/fixture-command-canary"
        let badHeaderName = "fixture header name canary"
        let valid = X.entryDraft("Authorization", credential, isSecure: true)
        var draft = X.httpDraft("unsafe-http", url: endpoint, headers: [valid])
        draft.command = command
        if let header = unsafe.header {
            draft.headers.append(X.entryDraft(header, "fixture-forbidden-value-canary"))
        } else {
            draft.url = "https://user:\(userinfo)@fixture-url-canary.test/mcp"
        }
        let editor = try add(draft, in: fixture)
        try refuse(editor, with: .invalidConfiguration)
        #expect(await fixture.tester.calls.isEmpty)
        expectReads(fixture, accounts: [])
        let message = try #require(editor.connectionTestStatus.message)
        #expect(!message.isEmpty)
        for canary in [credential, endpoint, userinfo, command, badHeaderName, "fixture-forbidden-value-canary"] {
            #expect(!message.contains(canary))
        }

        editor.draft.headers = [valid]
        editor.draft.url = endpoint
        try await run(editor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 1)
        try requireHTTP(calls.first, url: endpoint, headers: ["Authorization": credential])
        #expect(editor.connectionTestStatus.message == "Connection successful")
        #expect(fixture.store.totalWrites == 0 && fixture.secrets.writeCount == 0)
    }

    enum UnexpectedSecureValue: CaseIterable {
        case overLimit, lineBreak, nul
    }

    /// B5. Reusing stored byte metadata or skipping validation of the actual
    /// retained secret would forward an oversized value or a forbidden byte.
    @Test(arguments: UnexpectedSecureValue.allCases)
    func resolvedKeychainBytesAreRevalidated(_ unexpected: UnexpectedSecureValue) async throws {
        let endpoint = "https://fixture-url-canary.test/mcp"
        let credential = "fixture-secure-value-canary"
        let header = X.secure(.header, "Authorization", valueBytes: credential.utf8.count)
        let row = X.http("revalidate", url: endpoint, headers: [header])
        let account = X.account(header.id)
        let fixture = makeFixture([row], secrets: [account: credential])
        let editor = try edit(row, in: fixture)
        let blank = try #require(editor.draft.headers.first)
        #expect(blank.value.isEmpty)
        try await run(editor)
        try requireHTTP(await fixture.tester.calls.first, url: endpoint, headers: ["Authorization": credential])
        expectReads(fixture, accounts: [account])

        let invalid: String
        switch unexpected {
        case .overLimit: invalid = credential + String(repeating: "x", count: 32_768)
        case .lineBreak: invalid = credential + "\r\nfixture-invalid-header"
        case .nul: invalid = credential + "\u{0000}fixture-invalid-header"
        }
        fixture.secrets.seed(account: account, value: invalid)
        #expect(fixture.secrets.items[account] == invalid)
        #expect(fixture.store.row(id: row.id)?.headers.first?.valueBytes == credential.utf8.count)
        try refuse(editor, with: .invalidConfiguration)
        #expect(await fixture.tester.calls.count == 1)
        expectReads(fixture, accounts: [account, account])
        let message = try #require(editor.connectionTestStatus.message)
        #expect(!message.isEmpty)
        #expect(!message.contains(credential) && !message.contains("fixture-invalid-header") && !message.contains(endpoint))

        editor.setEntryValue(kind: .header, id: blank.id, "fixture-valid-typed")
        try await run(editor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 2)
        try requireHTTP(calls.last, url: endpoint, headers: ["Authorization": "fixture-valid-typed"])
        expectReads(fixture, accounts: [account, account])
        #expect(fixture.store.rows == [row] && fixture.store.totalWrites == 0)
        #expect(fixture.secrets.items[account] == invalid && fixture.secrets.writeCount == 0)
    }

    enum RequestKind: CaseIterable {
        case http, stdio
    }

    /// C7. An exclusive ceiling rejects the exact limit. Ignoring any used
    /// field or framing byte, or counting the final stdio é as one byte,
    /// forwards the otherwise-valid draft that exceeds the limit by exactly one.
    @Test(arguments: RequestKind.allCases)
    func requestBudgetIncludesEveryActiveFieldAndUTF8Byte(_ kind: RequestKind) async throws {
        let endpoint = "https://x.test/mcp"
        let command = "/bin/echo"
        let argv = ["", "a b", "--literal"]
        let large = String(repeating: "a", count: 32_768)
        let names = kind == .http ? ["X-A", "X-B", "X-C", "X-D"] : ["A", "B", "C", "D"]
        let exactTailBytes: Int
        switch kind {
        case .http:
            // 19 (18-byte URL + separator) + 20 (four 3-byte names and
            // two separators each) + 98,304 (three values) + 32,729.
            exactTailBytes = 32_729
            #expect(19 + 20 + 98_304 + exactTailBytes == 131_072)
            #expect(endpoint.utf8.count == 18)
        case .stdio:
            // 10 (9-byte command + separator) + 15 (0, 3, 9 argv bytes
            // and three separators) + 12 (four 1-byte names and two
            // separators each) + 98,304 (three values) + 32,731.
            exactTailBytes = 32_731
            #expect(10 + 15 + 12 + 98_304 + exactTailBytes == 131_072)
            #expect(command.utf8.count == 9 && argv.map { $0.utf8.count } == [0, 3, 9])
        }
        let tail = String(repeating: "t", count: exactTailBytes - 1)
        let exact = tail + "t"
        let over = kind == .http ? exact + "t" : tail + "é"
        #expect(exact.utf8.count == exactTailBytes && over.utf8.count == exactTailBytes + 1)
        let entries = names.enumerated().map { X.entryDraft($0.element, $0.offset == 3 ? exact : large) }
        #expect(entries.count == 4 && entries.allSatisfy { $0.value.utf8.count <= 32_768 })
        let fixture = makeFixture()
        let editor = try add(kind == .http
            ? X.httpDraft("budget", url: endpoint, headers: entries)
            : X.stdioDraft("budget", command: command, arguments: argv, environment: entries), in: fixture)
        let inactive = X.entryDraft("IGNORED", "\u{0000}fixture-unused")
        if kind == .http {
            editor.draft.environment = [inactive]
        } else {
            editor.draft.headers = [inactive]
        }
        try await run(editor)
        let calls = await fixture.tester.calls
        #expect(calls.count == 1)
        switch kind {
        case .http:
            try requireHTTP(calls.first, url: endpoint, headers: ["X-A": large, "X-B": large, "X-C": large, "X-D": exact])
        case .stdio:
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let path = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            try requireStdio(calls.first, command: command, arguments: argv, path: path, entries: ["A": large, "B": large, "C": large, "D": exact])
        }
        let last = try #require(entries.last)
        editor.setEntryValue(kind: kind == .http ? .header : .environment, id: last.id, over)
        try refuse(editor, with: .invalidConfiguration)
        #expect(await fixture.tester.calls.count == 1)
        expectReads(fixture, accounts: [])
        #expect(fixture.store.totalWrites == 0 && fixture.secrets.writeCount == 0)
    }
}

private nonisolated final class ConnectionEditorTester: MCPServerConnectionTesting, @unchecked Sendable {
    private let outcome: Result<Void, MCPConnectionTestFailure>
    private let gates: [EditorProbeGate]
    private let lock = NSLock()
    private var recordedCalls: [MCPConnectionTestConfiguration] = []

    var calls: [MCPConnectionTestConfiguration] {
        get async { lock.withLock { recordedCalls } }
    }

    init(outcome: Result<Void, MCPConnectionTestFailure> = .success(()), gates: [EditorProbeGate] = []) {
        self.outcome = outcome
        self.gates = gates
    }

    func test(_ configuration: MCPConnectionTestConfiguration) async -> Result<Void, MCPConnectionTestFailure> {
        let gate = lock.withLock {
            let gate = gates.dropFirst(recordedCalls.count).first
            recordedCalls.append(configuration)
            return gate
        }
        await gate?.wait()
        return outcome
    }
}

/// Intentionally returns success even if cancelled. The fixture can observe
/// cancellation and release the held call independently, in either order.
private final class EditorProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private var cancelled = false

    var isWaiting: Bool { lock.withLock { continuation != nil } }
    var isCancelled: Bool { lock.withLock { cancelled } }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let released = lock.withLock {
                    if self.released { return true }
                    self.continuation = continuation
                    return false
                }
                if released { continuation.resume() }
            }
        } onCancel: {
            self.lock.withLock { self.cancelled = true }
        }
    }

    func release() {
        let waiting = lock.withLock {
            released = true
            let waiting = continuation
            continuation = nil
            return waiting
        }
        waiting?.resume()
    }
}
