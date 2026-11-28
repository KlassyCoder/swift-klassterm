import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Slice F (Amendment 2 decisions 1-3): whether and how a Claude pane gets
/// Flightdeck's status line. Rows F19-F21, F26's injection half, and
/// property SP-F2 at all three layers it can break at:
/// `HookConfigWriter.definesStatusLine` (the scope read),
/// `HookConfigWriter.makeSettingsJSON`/`write` (the settings file), the
/// spawn (`PaneSession.shouldInjectStatusLine`), and the workspace wiring
/// (`PaneWorkspace.shouldInjectStatusLine(folderPath:claudeConfigDir:)`).
///
/// Amendment 7 adds findings 1, 4 and 10: the pane's own
/// `CLAUDE_CONFIG_DIR` is a user scope (R7-1a, R7-1b, and a secure value is
/// never read), `HookConfigWriter.definingScope` names WHICH scope defines
/// one so a project-scope yield leaves usage alone (R7-4a, R7-4b), and a
/// failed script write keeps the hooks (R7-10). The existing workspace and
/// spawn tests are rewritten to the two-argument decision.
///
/// No test reads the real `~/.claude`: the scope read is driven through
/// its `fileExists`/`read` closures over an in-memory map, and the
/// workspace through its `statusLineScopeCheck` seam.
@MainActor
@Suite("Status-line injection (slice F)")
struct StatusLineInjectionTests {

    // MARK: - definesStatusLine fixtures

    static let home = "/Users/fixture"
    static let folder = "/work/proj"
    static let userScope = "/Users/fixture/.claude/settings.json"
    static let projectScope = "/work/proj/.claude/settings.json"
    static let localScope = "/work/proj/.claude/settings.local.json"
    /// [I] in the plan: the managed-policy path.
    static let managedScope = "/Library/Application Support/ClaudeCode/managed-settings.json"
    static let allScopes = [userScope, projectScope, localScope, managedScope]

    static let withStatusLine = Data(#"{"statusLine":{"type":"command","command":"~/bin/line.sh"},"hooks":{}}"#.utf8)
    static let withoutStatusLine = Data(#"{"hooks":{},"permissions":{"allow":[]}}"#.utf8)

    /// `files[path]` present means the file exists; a `nil` value means it
    /// exists but cannot be read.
    static func defines(_ files: [String: Data?], folderPath: String = folder) -> Bool {
        HookConfigWriter.definesStatusLine(
            folderPath: folderPath,
            homeDirectory: home,
            fileExists: { files[$0] != nil },
            read: { path in files[path] ?? nil }
        )
    }

    // MARK: - F19: any scope that defines one yields

    /// Row F19, each of the four scopes: the same file with a `statusLine`
    /// yields and without one does not. No file at all does not yield.
    ///
    /// Production edit that makes this fail: skip a scope (for example the
    /// managed policy or `settings.local.json`); build the project scopes
    /// from something other than `folderPath`; return a constant.
    @Test func aDefinedStatusLineInAnyScopeYields() {
        #expect(Set(Self.allScopes).count == 4, "premise: the four scope paths are distinct")
        #expect(Self.defines([:]) == false, "no settings file anywhere: nothing to yield to")
        for scope in Self.allScopes {
            #expect(Self.defines([scope: Self.withStatusLine]) == true, "a statusLine in \(scope) must yield")
            #expect(Self.defines([scope: Self.withoutStatusLine]) == false, "\(scope) without a statusLine must not yield")
        }
    }

    /// The project scopes belong to THIS pane's folder: a `statusLine` in
    /// another folder's `.claude/settings.json` does not make this pane
    /// yield.
    ///
    /// Production edit that makes this fail: read a fixed or cached project
    /// folder.
    @Test func anotherFoldersStatusLineDoesNotYield() {
        #expect(Self.defines(["/work/other/.claude/settings.json": Self.withStatusLine]) == false)
        #expect(Self.defines(["/work/other/.claude/settings.json": Self.withStatusLine], folderPath: "/work/other") == true, "paired positive: the same file yields for its own folder")
    }

    // MARK: - F20: unreadable or unparseable scopes yield (fail toward yielding)

    /// Row F20: a scope file that exists but cannot be read, is not JSON,
    /// carries trailing junk after its object, or is JSON but not an object,
    /// counts as defined. The trailing-junk row: `{...}junk`. Paired
    /// positive: the same object without the junk does not yield.
    ///
    /// Production edit that makes this fail: treat an unreadable or
    /// unparseable file as absent (`try?` then "no statusLine").
    @Test func anUnreadableScopeYields() {
        #expect(Self.defines([Self.projectScope: nil]) == true, "exists but unreadable")
        #expect(Self.defines([Self.projectScope: Data("{{".utf8)]) == true, "not JSON")
        #expect(Self.defines([Self.projectScope: Data((String(decoding: Self.withoutStatusLine, as: UTF8.self) + "junk").utf8)]) == true, "trailing junk")
        #expect(Self.defines([Self.projectScope: Data("[1]".utf8)]) == true, "JSON but not an object")
        #expect(Self.defines([Self.projectScope: Self.withoutStatusLine]) == false, "paired positive: the clean object does not yield")
    }

    /// **R6-7a** (Amendment 6 item 7): `"statusLine": null` is NOT defined
    /// (a null cannot render anything, so injecting displaces nothing), in
    /// every scope. Any other non-object value (a string) and an empty object
    /// ARE defined (fail toward yielding).
    ///
    /// Production edit that makes this fail (M-R6-7a): treat a present key
    /// as defined whatever its value; treat only a non-empty object with
    /// `command` as defined.
    @Test func aNullStatusLineIsNotDefined() {
        for scope in Self.allScopes {
            #expect(Self.defines([scope: Data(#"{"statusLine": null}"#.utf8)]) == false, "a null statusLine in \(scope) must not yield")
            #expect(Self.defines([scope: Data(#"{"statusLine": "x"}"#.utf8)]) == true, "a string statusLine in \(scope) must yield")
            #expect(Self.defines([scope: Data(#"{"statusLine": {}}"#.utf8)]) == true, "an empty-object statusLine in \(scope) must yield")
        }
    }

    // MARK: - makeSettingsJSON (SP-F2, the file)

    /// Characterisation, green before implementation by design: omitting the
    /// new parameter and passing `nil` emit the same bytes, so every existing
    /// spawn's `--settings` file is byte-identical to today's (the plan's
    /// section 7 claim about `HookConfigWriterTests`).
    ///
    /// Production edit that makes this fail: default `statusLineScriptPath`
    /// to anything but `nil`, or emit a `statusLine` key for `nil`.
    @Test func noScriptPathIsTodaysBytes() throws {
        let omitted = HookConfigWriter.makeSettingsJSON(port: 55_400, headersPath: "/tmp/h")
        let explicitNil = HookConfigWriter.makeSettingsJSON(port: 55_400, headersPath: "/tmp/h", statusLineScriptPath: nil)
        #expect(omitted == explicitNil)
        let object = try #require(try JSONSerialization.jsonObject(with: omitted) as? [String: Any], "the settings file is a JSON object")
        #expect(object["statusLine"] == nil)
    }

    /// With a script path, the settings carry `statusLine` of type
    /// `command`, and the hooks section is exactly what it is without one.
    ///
    /// Production edit that makes this fail: ignore `statusLineScriptPath`;
    /// let adding the status line change the hooks.
    @Test func aScriptPathAddsACommandStatusLine() throws {
        let with = HookConfigWriter.makeSettingsJSON(port: 55_400, headersPath: "/tmp/h", statusLineScriptPath: "/tmp/fd/statusline.sh")
        let without = HookConfigWriter.makeSettingsJSON(port: 55_400, headersPath: "/tmp/h")
        let withObject = try #require(try JSONSerialization.jsonObject(with: with) as? [String: Any], "JSON object")
        let withoutObject = try #require(try JSONSerialization.jsonObject(with: without) as? [String: Any], "JSON object")
        let statusLine = try #require(withObject["statusLine"] as? [String: Any], "a statusLine object")
        #expect(statusLine["type"] as? String == "command")
        let command = try #require(statusLine["command"] as? String, "a command string")
        #expect(command.contains("/tmp/fd/statusline.sh"))
        let withHooks = try JSONSerialization.data(withJSONObject: withObject["hooks"] ?? [:], options: [.sortedKeys])
        let withoutHooks = try JSONSerialization.data(withJSONObject: withoutObject["hooks"] ?? [:], options: [.sortedKeys])
        #expect(withHooks == withoutHooks)
    }

    /// The emitted command runs the script through a shell even when the
    /// path contains spaces (the real state directory sits under
    /// "Application Support").
    ///
    /// Production edit that makes this fail: put the bare, unquoted path in
    /// `command`.
    @Test func theCommandRunsAScriptWhosePathHasSpaces() async throws {
        let directory = TestScratch.root.appendingPathComponent("fd status line \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("status line.sh")
        let marker = directory.appendingPathComponent("ran")
        try Data("#!/bin/sh\ntouch \"$(dirname \"$0\")/ran\"\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        #expect(script.path.contains(" "), "premise: the path has spaces")

        let settings = HookConfigWriter.makeSettingsJSON(port: 55_400, headersPath: "/tmp/h", statusLineScriptPath: script.path)
        let object = try #require(try JSONSerialization.jsonObject(with: settings) as? [String: Any], "JSON object")
        let statusLine = try #require(object["statusLine"] as? [String: Any], "a statusLine object")
        let command = try #require(statusLine["command"] as? String, "a command string")

        let result = await StatusLineScriptTests.runShell(command, stdin: Data("{}".utf8))
        #expect(result.status == 0)
        #expect(FileManager.default.fileExists(atPath: marker.path), "the command did not run the script")
    }

    /// `write(...injectStatusLine: true)` writes one `0700` script beside
    /// `settings.json`, and the settings name it. The script is the real
    /// generator's output (it names `/statusline` and this spawn's headers
    /// file), and its throttle stamp lives in the same attempt directory, so
    /// `remove(paneID:attempt:)` cleans it up. Paired: without the flag the
    /// directory holds exactly `headers` and `settings.json`, and the
    /// settings have no `statusLine`.
    ///
    /// Production edit that makes this fail: ignore `injectStatusLine`;
    /// write the script `0600` or `0755`; stamp in `$TMPDIR`.
    @Test func writeWithInjectionWritesTheScriptBesideTheSettings() throws {
        let paneID = PaneID()
        defer {
            HookConfigWriter.remove(paneID: paneID, attempt: 1)
            HookConfigWriter.remove(paneID: paneID, attempt: 2)
        }
        let token = SpawnToken.mint()

        let plainURL = try HookConfigWriter.write(paneID: paneID, attempt: 1, token: token, port: 55_401)
        let plainListing = try FileManager.default.contentsOfDirectory(atPath: plainURL.deletingLastPathComponent().path).sorted()
        #expect(plainListing == ["headers", "settings.json"])
        let plainObject = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: plainURL)) as? [String: Any], "JSON object")
        #expect(plainObject["statusLine"] == nil)

        let injectedURL = try HookConfigWriter.write(paneID: paneID, attempt: 2, token: token, port: 55_401, injectStatusLine: true)
        let directory = injectedURL.deletingLastPathComponent()
        let extras = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0 != "headers" && $0 != "settings.json" }
        #expect(extras.count == 1, "exactly one script beside the settings, found \(extras)")
        let scriptName = try #require(extras.first, "a script file")
        let scriptPath = directory.appendingPathComponent(scriptName).path
        let permissions = try #require(try FileManager.default.attributesOfItem(atPath: scriptPath)[.posixPermissions] as? NSNumber, "permissions readable")
        #expect(permissions.intValue == 0o700)

        let script = try String(contentsOfFile: scriptPath, encoding: .utf8)
        #expect(script.hasPrefix("#!/bin/sh"))
        #expect(script.contains("/statusline"))
        #expect(script.contains(directory.appendingPathComponent("headers").path))
        #expect(script.contains(directory.path), "the throttle stamp lives in the attempt directory")

        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: injectedURL)) as? [String: Any], "JSON object")
        let statusLine = try #require(object["statusLine"] as? [String: Any], "a statusLine object")
        let command = try #require(statusLine["command"] as? String, "a command string")
        #expect(command.contains(scriptName))
    }

    // MARK: - The spawn (SP-F2, F21, F26)

    private static func succeedingLocator() -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.Flightdeck.tests.statusline-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
    }

    /// Counts calls to the injection question and records its arguments.
    final class InjectionProbe {
        var folders: [String] = []
        var configDirs: [String?] = []
        let answer: Bool
        init(answer: Bool) { self.answer = answer }
    }

    private func spawnedSession(cli: CLIKind = .claude, port: UInt16?, probe: InjectionProbe?, environment: [EnvironmentEntry] = []) -> PaneSession {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, cli: cli, locator: Self.succeedingLocator())
        session.onNeedsHookListenerPort = { port }
        session.onTokenMinted = { _, _ in true }
        session.onTokenRetired = { _ in }
        session.onNeedsUserEnvironment = { .success(environment) }
        if let probe {
            session.shouldInjectStatusLine = { folder, configDir in
                probe.folders.append(folder)
                probe.configDirs.append(configDir)
                return probe.answer
            }
        }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        return session
    }

    private static func settingsHaveStatusLine(_ session: PaneSession) -> Bool? {
        guard let url = session.hookSettingsURL,
              let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return object["statusLine"] != nil
    }

    /// SP-F2 at the spawn: a Claude pane with a listener port injects
    /// exactly when `shouldInjectStatusLine` says so, asking with its own
    /// folder; `false` and an unwired closure (F26) inject nothing.
    ///
    /// Production edit that makes this fail (M-F2): always pass
    /// `injectStatusLine: true`; never consult the closure; pass another
    /// folder.
    @Test func theSpawnInjectsExactlyWhenAsked() throws {
        let yes = InjectionProbe(answer: true)
        let injected = spawnedSession(port: 55_402, probe: yes)
        defer { HookConfigWriter.remove(paneID: injected.id, attempt: 1) }
        #expect(injected.state == .running, "premise: the pane spawned")
        #expect(yes.folders == [injected.identity.folderPath])
        #expect(yes.configDirs == [nil], "no CLAUDE_CONFIG_DIR resolved, so none is passed")
        #expect(Self.settingsHaveStatusLine(injected) == true)

        let no = InjectionProbe(answer: false)
        let declined = spawnedSession(port: 55_403, probe: no)
        defer { HookConfigWriter.remove(paneID: declined.id, attempt: 1) }
        #expect(no.folders.count == 1, "the declined pane was asked once")
        #expect(Self.settingsHaveStatusLine(declined) == false)

        let unwired = spawnedSession(port: 55_404, probe: nil)
        defer { HookConfigWriter.remove(paneID: unwired.id, attempt: 1) }
        #expect(Self.settingsHaveStatusLine(unwired) == false)
    }

    /// Row F21: with no listener port there is no settings file and so no
    /// status line (the existing fail-open rule), even when injection would
    /// be allowed. Paired positive: the same pane shape with a port injects.
    ///
    /// Production edit that makes this fail: write a status-line script (or
    /// settings) when the listener is not ready.
    @Test func noListenerNoStatusLine() {
        let noPort = spawnedSession(port: nil, probe: InjectionProbe(answer: true))
        defer { HookConfigWriter.remove(paneID: noPort.id, attempt: 1) }
        #expect(noPort.hookSettingsURL == nil)
        let directory = HookConfigWriter.attemptDirectory(paneID: noPort.id, attempt: 1)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        let withPort = spawnedSession(port: 55_405, probe: InjectionProbe(answer: true))
        defer { HookConfigWriter.remove(paneID: withPort.id, attempt: 1) }
        #expect(Self.settingsHaveStatusLine(withPort) == true, "paired positive: with a port the status line is injected")
    }

    /// Only a Claude pane is ever asked: Codex has no status line and a
    /// shell no hooks. Paired positive: the Claude pane is asked once.
    ///
    /// Production edit that makes this fail: consult the closure for every
    /// CLI.
    @Test func onlyAClaudeSpawnIsAsked() {
        let codexProbe = InjectionProbe(answer: true)
        let codex = spawnedSession(cli: .codex, port: 55_406, probe: codexProbe)
        defer { HookConfigWriter.remove(paneID: codex.id, attempt: 1) }
        let shellProbe = InjectionProbe(answer: true)
        let shell = spawnedSession(cli: .shell, port: 55_407, probe: shellProbe)
        defer { HookConfigWriter.remove(paneID: shell.id, attempt: 1) }
        let claudeProbe = InjectionProbe(answer: true)
        let claude = spawnedSession(cli: .claude, port: 55_408, probe: claudeProbe)
        defer { HookConfigWriter.remove(paneID: claude.id, attempt: 1) }

        #expect(codexProbe.folders.isEmpty)
        #expect(shellProbe.folders.isEmpty)
        #expect(claudeProbe.folders.count == 1, "paired positive: the Claude pane is asked")
    }

    // MARK: - The workspace (SP-F2, F19)

    private static func makeWorkspace(scopeCheck: ((String, String?) -> StatusLineScope?)?, monitor: UsageMonitor? = nil, home: String? = nil) -> PaneWorkspace {
        PaneWorkspace(
            registryStore: StubProjectRegistryStore(),
            workstreamStore: FakeWorkstreamStore(),
            portFactory: { FakeChildProcessPort() },
            locator: succeedingLocator(),
            branchProbe: { _ in GitBranchProbe.Info(isRepository: false, currentBranch: nil, defaultBranch: nil, probeFailed: false) },
            spawnPermittedOverride: false,
            windowStore: FakeWindowStore(),
            usageMonitor: monitor,
            statusLineScopeCheck: scopeCheck,
            statusLineHomeDirectory: home
        )
    }

    /// SP-F2 and F19 at the workspace: no scope defines one, so inject; a
    /// scope defines one, so do not, and the monitor records the yield (the
    /// row then reads "your own status line is set"). The scope check is
    /// asked about the pane's folder.
    ///
    /// Production edit that makes this fail (M-F2): return `true`
    /// regardless of the scope check; skip `noteClaudeYielded()`.
    /// (Rewritten for Amendment 7: the scope seam returns a
    /// `StatusLineScope?` and is asked with the pane's config dir too.)
    @Test func theWorkspaceYieldsWhenAScopeDefinesOne() {
        var asked: [String] = []
        let free = Self.makeWorkspace(scopeCheck: { folder, _ in asked.append(folder); return nil })
        #expect(free.shouldInjectStatusLine(folderPath: "/work/a", claudeConfigDir: nil) == true)
        #expect(asked == ["/work/a"])
        #expect(free.usageMonitor.claude[nil] == nil)

        let taken = Self.makeWorkspace(scopeCheck: { _, _ in .user })
        #expect(taken.shouldInjectStatusLine(folderPath: "/work/b", claudeConfigDir: nil) == false)
        #expect(taken.usageMonitor.claude[nil] == .yielding)
    }

    /// The wiring: a pane the workspace opens carries a
    /// `shouldInjectStatusLine` closure that answers through the workspace.
    ///
    /// Production edit that makes this fail: forget the assignment in
    /// `wire(_:)`.
    @Test func aWorkspaceOpenedPaneIsWiredToTheDecision() throws {
        let workspace = Self.makeWorkspace(scopeCheck: { _, _ in nil })
        let workstream = try #require(workspace.createWorkstream(name: "U"), "premise: a workstream")
        let pane = workspace.openPane(projectID: nil, folderPath: TestScratch.root.path, displayName: "p", workstreamID: workstream.id)
        let decision = pane.shouldInjectStatusLine?(pane.identity.folderPath, nil)
        #expect(decision == true)
    }

    // MARK: - Amendment 7 finding 1 and 4: definingScope (the writer)

    static func scope(_ files: [String: Data?], claudeConfigDir: String?, folderPath: String = folder) -> StatusLineScope? {
        HookConfigWriter.definingScope(
            folderPath: folderPath,
            homeDirectory: home,
            claudeConfigDir: claudeConfigDir,
            fileExists: { files[$0] != nil },
            read: { path in files[path] ?? nil }
        )
    }

    /// Findings 1 and 4 at the writer: `definingScope` names the scope.
    /// No file: `nil`. User file: `.user`; managed: `.managed`; project or
    /// local: `.project`. `<claudeConfigDir>/settings.json` is a user scope,
    /// but only for a pane that resolved that dir (the same file with no dir
    /// is `nil`); a dir with no file is `nil`; an empty dir is unset. A
    /// relative or `~` dir is unknown and defines. When a user scope and a
    /// project scope both define one, `.user` is returned, since that is the
    /// one that must mark the usage state (an interpretation; the amendment
    /// does not rank scopes).
    ///
    /// Production edit that makes this fail (M-R7-1a): ignore
    /// `claudeConfigDir`; return `.project` for a user file; treat an unset
    /// dir as unknown.
    @Test func definingScopeNamesTheScope() {
        let configDir = "/cfg/d"
        let configFile = "/cfg/d/settings.json"
        #expect(Self.scope([:], claudeConfigDir: nil) == nil)
        #expect(Self.scope([Self.userScope: Self.withStatusLine], claudeConfigDir: nil) == .user)
        #expect(Self.scope([Self.managedScope: Self.withStatusLine], claudeConfigDir: nil) == .managed)
        #expect(Self.scope([Self.projectScope: Self.withStatusLine], claudeConfigDir: nil) == .project)
        #expect(Self.scope([Self.localScope: Self.withStatusLine], claudeConfigDir: nil) == .project)
        #expect(Self.scope([configFile: Self.withStatusLine], claudeConfigDir: configDir) == .user)
        #expect(Self.scope([configFile: Self.withStatusLine], claudeConfigDir: nil) == nil, "the dir's file counts only for a pane that resolved the dir")
        #expect(Self.scope([:], claudeConfigDir: configDir) == nil)
        #expect(Self.scope([:], claudeConfigDir: "") == nil, "an empty value is unset")
        #expect(Self.scope([:], claudeConfigDir: "~/x") != nil)
        #expect(Self.scope([:], claudeConfigDir: "rel/x") != nil)
        #expect(Self.scope([Self.userScope: Self.withStatusLine, Self.projectScope: Self.withStatusLine], claudeConfigDir: nil) == .user)
    }

    // MARK: - Amendment 7 finding 1 at the workspace (R7-1a, R7-1b, secure)

    /// A fresh temporary directory, removed when the value is released.
    final class TempDirectory {
        let url: URL
        init(_ label: String) throws {
            url = TestScratch.root.appendingPathComponent("fd-\(label)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    static let managedPath = "/Library/Application Support/ClaudeCode/managed-settings.json"

    /// **R7-1a.** Real files, never the real `~/.claude`: an empty temp home,
    /// an empty project folder, and a temp config dir `D` whose
    /// `settings.json` defines `statusLine`. With `claudeConfigDir: D` the
    /// workspace yields; with `nil` it injects (the discriminating pair).
    ///
    /// Production edit that makes this fail (M-R7-1a): ignore
    /// `claudeConfigDir`.
    @Test func aStatusLineInTheConfigDirYields() throws {
        try #require(!FileManager.default.fileExists(atPath: Self.managedPath), "premise: this machine has no managed Claude Code settings file, which would make every row yield")
        let home = try TempDirectory("home")
        let project = try TempDirectory("project")
        let configDir = try TempDirectory("config")
        defer { withExtendedLifetime([home, project, configDir]) {} }
        try Self.withStatusLine.write(to: configDir.url.appendingPathComponent("settings.json"))

        let workspace = Self.makeWorkspace(scopeCheck: nil, home: home.url.path)
        #expect(workspace.shouldInjectStatusLine(folderPath: project.url.path, claudeConfigDir: configDir.url.path) == false)
        #expect(workspace.shouldInjectStatusLine(folderPath: project.url.path, claudeConfigDir: nil) == true, "paired positive: without the dir nothing defines one")
    }

    /// **R7-1b.** A config dir that is not an absolute path (`~/x`, which
    /// exec does not expand, or `rel/x`) is unknown and yields. Paired
    /// positive: `nil` injects.
    ///
    /// Production edit that makes this fail: check only absolute dirs and
    /// treat the rest as unset.
    @Test func aRelativeOrTildeConfigDirYields() throws {
        try #require(!FileManager.default.fileExists(atPath: Self.managedPath), "premise: no managed settings file")
        let home = try TempDirectory("home")
        let project = try TempDirectory("project")
        defer { withExtendedLifetime([home, project]) {} }
        let workspace = Self.makeWorkspace(scopeCheck: nil, home: home.url.path)
        #expect(workspace.shouldInjectStatusLine(folderPath: project.url.path, claudeConfigDir: "~/x") == false)
        #expect(workspace.shouldInjectStatusLine(folderPath: project.url.path, claudeConfigDir: "rel/x") == false)
        #expect(workspace.shouldInjectStatusLine(folderPath: project.url.path, claudeConfigDir: nil) == true, "paired positive")
    }

    /// Finding 1, decision 1's last rule: a SECURE `CLAUDE_CONFIG_DIR` in
    /// the pane's effective scope is never read for this check and yields,
    /// through the workspace's wiring. Paired positive: the same variable,
    /// not secure, pointing at an empty dir, injects.
    ///
    /// Production edit that makes this fail: consult only the value the
    /// spawn passes, ignoring whether the variable is secure.
    @Test func aSecureConfigDirYields() throws {
        try #require(!FileManager.default.fileExists(atPath: Self.managedPath), "premise: no managed settings file")
        let home = try TempDirectory("home")
        let project = try TempDirectory("project")
        let configDir = try TempDirectory("config")
        defer { withExtendedLifetime([home, project, configDir]) {} }

        let secure = Self.makeWorkspace(scopeCheck: nil, home: home.url.path)
        let secureRefusal = secure.environment.add(name: "CLAUDE_CONFIG_DIR", value: configDir.url.path, isSecure: true, projectID: nil)
        try #require(secureRefusal == nil, "premise: the secure variable was added")
        let secureStream = try #require(secure.createWorkstream(name: "S"), "premise: a workstream")
        let securePane = secure.openPane(projectID: nil, folderPath: project.url.path, displayName: "s", workstreamID: secureStream.id)
        #expect(securePane.shouldInjectStatusLine?(project.url.path, configDir.url.path) == false)

        let plain = Self.makeWorkspace(scopeCheck: nil, home: home.url.path)
        let plainRefusal = plain.environment.add(name: "CLAUDE_CONFIG_DIR", value: configDir.url.path, isSecure: false, projectID: nil)
        try #require(plainRefusal == nil, "premise: the plain variable was added")
        let plainStream = try #require(plain.createWorkstream(name: "P"), "premise: a workstream")
        let plainPane = plain.openPane(projectID: nil, folderPath: project.url.path, displayName: "p", workstreamID: plainStream.id)
        #expect(plainPane.shouldInjectStatusLine?(project.url.path, configDir.url.path) == true, "paired positive: a readable, empty dir injects")
    }

    /// Finding 1, the spawn half: the spawn passes the `CLAUDE_CONFIG_DIR`
    /// it resolved from its user variables and records it on the pane; an
    /// empty value is unset.
    ///
    /// Production edit that makes this fail: pass `nil` always; record the
    /// dir from `ProcessInfo` rather than the pane's variables.
    @Test func theSpawnPassesItsResolvedConfigDir() {
        let probe = InjectionProbe(answer: false)
        let session = spawnedSession(port: 55_409, probe: probe, environment: [EnvironmentEntry("CLAUDE_CONFIG_DIR", "/cfg/x")])
        defer { HookConfigWriter.remove(paneID: session.id, attempt: 1) }
        #expect(session.state == .running, "premise: the pane spawned")
        #expect(probe.configDirs == ["/cfg/x"])
        #expect(session.claudeConfigDir == "/cfg/x")

        let emptyProbe = InjectionProbe(answer: false)
        let empty = spawnedSession(port: 55_410, probe: emptyProbe, environment: [EnvironmentEntry("CLAUDE_CONFIG_DIR", "")])
        defer { HookConfigWriter.remove(paneID: empty.id, attempt: 1) }
        #expect(emptyProbe.configDirs == [nil])
        #expect(empty.claudeConfigDir == nil)
    }

    // MARK: - Amendment 7 finding 4 (R7-4a, R7-4b)

    static func claudeMonitor() -> UsageMonitor {
        UsageMonitor(codexReader: nil, installedKinds: { [.claude] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
    }

    static func isReading(_ state: ClaudeUsageState?) -> Bool {
        if case .reading? = state { return true }
        return false
    }

    /// **R7-4a.** A project-scope yield returns `false` (the repo's own
    /// status line stands) but leaves the app-wide reading alone: other
    /// repositories' panes still report.
    ///
    /// Production edit that makes this fail (M-R7-4): mark yielding on any
    /// scope.
    @Test func aProjectScopeYieldKeepsTheReading() {
        let monitor = Self.claudeMonitor()
        monitor.ingestClaudeStatusLine(Data(UsageParsersTests.pinnedClaudeBody.utf8), receivedAt: Date(timeIntervalSince1970: 1_790_690_000))
        #expect(Self.isReading(monitor.claude[nil]), "premise: a reading exists")
        let workspace = Self.makeWorkspace(scopeCheck: { _, _ in .project }, monitor: monitor)
        #expect(workspace.shouldInjectStatusLine(folderPath: "/repo", claudeConfigDir: nil) == false)
        #expect(Self.isReading(monitor.claude[nil]))
    }

    /// **R7-4b.** A user or managed yield marks yielding, for that pane's
    /// config-dir key only: the default key's reading is untouched.
    ///
    /// Production edit that makes this fail: mark the default key whatever
    /// the pane's dir; never mark.
    @Test func aUserScopeYieldMarksYielding() {
        for scope in [StatusLineScope.user, .managed] {
            let monitor = Self.claudeMonitor()
            monitor.ingestClaudeStatusLine(Data(UsageParsersTests.pinnedClaudeBody.utf8), receivedAt: Date(timeIntervalSince1970: 1_790_690_000))
            let workspace = Self.makeWorkspace(scopeCheck: { _, _ in scope }, monitor: monitor)
            #expect(workspace.shouldInjectStatusLine(folderPath: "/repo", claudeConfigDir: "/cfg/d") == false)
            #expect(monitor.claude["/cfg/d"] == .yielding, "a \(scope) yield marks the pane's own key")
            #expect(Self.isReading(monitor.claude[nil]), "the default key's reading is untouched")
        }
    }

    // MARK: - Amendment 7 finding 10 (R7-10)

    /// **R7-10.** A directory planted at the attempt's script path makes the
    /// script write fail; the spawn retries without the status line, so the
    /// pane still gets `--settings` with its hooks, no `statusLine`, and an
    /// attention channel that is not `.unavailable`.
    ///
    /// Production edit that makes this fail (M-R7-10): no retry, so the
    /// whole hook config fails open.
    @Test func aScriptWriteFailureKeepsTheHooks() throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let identity = PaneIdentity(folderPath: TestScratch.root.path)
        let session = PaneSession(identity: identity, port: fake, spawnPermitted: true, cli: .claude, locator: Self.succeedingLocator())
        defer { HookConfigWriter.remove(paneID: session.id, attempt: 1) }
        session.onNeedsHookListenerPort = { 55_411 }
        session.onTokenMinted = { _, _ in true }
        session.onTokenRetired = { _ in }
        session.shouldInjectStatusLine = { _, _ in true }

        let attempt = HookConfigWriter.attemptDirectory(paneID: session.id, attempt: 1)
        let scriptPath = attempt.appendingPathComponent("statusline.sh")
        try FileManager.default.createDirectory(at: scriptPath, withIntermediateDirectories: true)
        var isDirectory: ObjCBool = false
        let planted = FileManager.default.fileExists(atPath: scriptPath.path, isDirectory: &isDirectory)
        try #require(planted && isDirectory.boolValue, "premise: a directory sits where the script would go")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)

        let request = try #require(fake.startedRequests.first, "premise: the pane spawned")
        let settingsIndex = try #require(request.arguments.firstIndex(of: "--settings"), "the argv lost --settings: \(request.arguments)")
        let pathIndex = settingsIndex + 1
        try #require(request.arguments.indices.contains(pathIndex), "--settings has no path")
        let settingsPath = request.arguments[pathIndex]
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: settingsPath))) as? [String: Any], "the settings file is a JSON object")
        #expect(object["hooks"] != nil)
        #expect(object["statusLine"] == nil)
        if case .unavailable = session.hookChannelState {
            Issue.record("the retry should have kept the attention channel")
        }
    }
}
