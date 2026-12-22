import AppKit
import Foundation
import Testing
@testable import KlassTerm

/// Inter-Session Messaging, Slice B: the synchronous `/deliver` hooks in
/// `HookConfigWriter` (SP-9, plan section 8 Slice B) and their wiring at
/// spawn. With `deliverHooks: true`: `SessionStart`, `UserPromptSubmit`,
/// `Stop` and (Idle Reconcile Delivery, D4) `StopFailure` gain a second hook
/// object in the SAME matcher entry (curl
/// `--connect-timeout 1 --max-time 2` to `/deliver`, `timeout: 3`, no
/// `async` key; the M13 measured shape), and `PostToolUse` carries that
/// hook alone. With the default `false`, today's bytes and argv.
///
/// Settings JSON is decoded through `JSONSerialization` (it escapes `/`,
/// so a raw-text match would fail for the wrong reason, as
/// `HookConfigWriterTests` records).
@MainActor
@Suite("Deliver hooks (Slice B)")
struct DeliverHookConfigTests {
    private typealias F = PeerMessagingFixtures
    private typealias W = PerWindowWorkspaceFixture

    private func hooks(_ data: Data) throws -> [String: Any] {
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any], "settings are a JSON object")
        return try #require(object["hooks"] as? [String: Any], "settings have a hooks section")
    }

    /// The hook objects of an event's single matcher entry.
    private func hookObjects(_ section: [String: Any], _ event: String) throws -> [[String: Any]] {
        let entries = try #require(section[event] as? [[String: Any]], "\(event) has matcher entries")
        #expect(entries.count == 1, "\(event): one matcher entry")
        let first = try #require(entries.first, "\(event): an entry")
        return try #require(first["hooks"] as? [[String: Any]], "\(event): a hooks array")
    }

    private func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag) else { return nil }
        return F.element(args, index + 1)
    }

    /// Checks one deliver hook object's exact shape.
    private func expectDeliverHook(_ hook: [String: Any], port: UInt16, headersPath: String, _ label: String) throws {
        #expect(hook["type"] as? String == "command", "\(label)")
        #expect(hook["command"] as? String == "/usr/bin/curl", "\(label)")
        #expect(hook["timeout"] as? Int == 3, "\(label): hook timeout 3")
        #expect(hook["async"] == nil, "\(label): no async key (synchronous)")
        let args = try #require(hook["args"] as? [String], "\(label): args")
        #expect(value(after: "--max-time", in: args) == "2", "\(label): curl ceiling 2 s")
        #expect(value(after: "--connect-timeout", in: args) == "1", "\(label)")
        #expect(args.contains("http://127.0.0.1:\(port)/deliver"), "\(label): the /deliver route")
        #expect(!args.contains("http://127.0.0.1:\(port)/hook"), "\(label): not the attention route")
        #expect(args.contains("@\(headersPath)"), "\(label): the headers file, never the token")
        #expect(value(after: "--data-binary", in: args) == "@-", "\(label): the event body from stdin")
    }

    // MARK: - Claude settings

    /// **SP-9, and row IR38 (rewritten for Idle Reconcile Delivery).** With
    /// deliver hooks, each of `SessionStart`, `UserPromptSubmit`, `Stop` and
    /// `StopFailure` has two hook objects in one entry: the unchanged async
    /// attention hook, then the synchronous deliver hook; `PostToolUse` has
    /// the deliver hook alone; `PreToolUse`, `PermissionRequest` and
    /// `Notification` keep only their async hook. (Before this run
    /// `StopFailure` was in the untouched list.)
    ///
    /// Production edit that makes this fail: reuse the attention curl's
    /// `--max-time 4` (the SP-9 falsifier); mark the deliver hook async; a
    /// second matcher entry instead of a second hook object; leave
    /// `StopFailure` out of `deliverEvents` (D4).
    @Test func deliverHooksAreSyncWithATwoSecondCurlCeiling() throws {
        let section = try hooks(HookConfigWriter.makeSettingsJSON(port: 4242, headersPath: "/tmp/fd-headers", deliverHooks: true))
        for event in ["SessionStart", "UserPromptSubmit", "Stop", "StopFailure"] {
            let objects = try hookObjects(section, event)
            #expect(objects.count == 2, "\(event): attention hook plus deliver hook")
            let attention = try #require(objects.first, "\(event)")
            #expect(attention["async"] as? Bool == true, "\(event): the attention hook stays async")
            let deliver = try #require(F.element(objects, 1), "\(event): a second hook object")
            try expectDeliverHook(deliver, port: 4242, headersPath: "/tmp/fd-headers", event)
        }
        let postToolUse = try hookObjects(section, "PostToolUse")
        #expect(postToolUse.count == 1)
        let only = try #require(postToolUse.first, "PostToolUse has a hook")
        try expectDeliverHook(only, port: 4242, headersPath: "/tmp/fd-headers", "PostToolUse")
        for event in ["PreToolUse", "PermissionRequest", "Notification"] {
            let objects = try hookObjects(section, event)
            #expect(objects.count == 1, "\(event): untouched")
            #expect(objects.first?["async"] as? Bool == true, "\(event)")
        }
    }

    /// Default `false` is today's bytes (every existing
    /// `HookConfigWriterTests` pin rests on it): identical to the call
    /// without the parameter, no `PostToolUse`, one hook per event. And it
    /// differs from `true`, so the flag is not ignored.
    ///
    /// Production edit that makes this fail: emit the deliver hooks by
    /// default; ignore the flag.
    @Test func withoutDeliverHooksTheSettingsAreTodaysBytes() throws {
        let today = HookConfigWriter.makeSettingsJSON(port: 4242, headersPath: "/tmp/fd-headers")
        let off = HookConfigWriter.makeSettingsJSON(port: 4242, headersPath: "/tmp/fd-headers", deliverHooks: false)
        let on = HookConfigWriter.makeSettingsJSON(port: 4242, headersPath: "/tmp/fd-headers", deliverHooks: true)
        #expect(off == today)
        #expect(on != off)
        let section = try hooks(off)
        #expect(section["PostToolUse"] == nil)
        for event in HookConfigWriter.registeredEvents {
            #expect(try hookObjects(section, event).count == 1, "\(event)")
        }
    }

    /// The five deliver events, exactly, `StopFailure` last (Idle Reconcile
    /// Delivery D4, row IR38; renamed from `deliverEventsAreTheFourPlannedEvents`).
    ///
    /// Production edit that makes this fail: omit `PostToolUse` (no
    /// mid-turn delivery) or add `PreToolUse`; leave `StopFailure` out.
    @Test func deliverEventsAreTheFivePlannedEvents() {
        #expect(HookConfigWriter.deliverEvents == ["SessionStart", "UserPromptSubmit", "PostToolUse", "Stop", "StopFailure"])
    }

    /// **Row IR38, the Codex half (characterisation, green by design).**
    /// `StopFailure` is not a Codex event (`codexRegisteredEvents`), so with
    /// deliver hooks the Codex argv carries no `hooks.StopFailure=` pair,
    /// with or without the flag, and still grows by exactly one `-c` pair.
    /// Paired positive: the Claude settings for the same flag do carry a
    /// `StopFailure` deliver hook (red until D4 is implemented).
    ///
    /// Production edit that makes this fail: add `StopFailure` to
    /// `codexRegisteredEvents` or emit a `hooks.StopFailure=` pair from
    /// `codexArguments`; or (positive) leave it out of `deliverEvents`.
    @Test func theStopFailureDeliverHookIsClaudeOnly() throws {
        let pane = PaneID()
        let token = SpawnToken.mint()
        let today = try HookConfigWriter.codexArguments(paneID: pane, attempt: 1, token: token, port: 4747)
        let with = try HookConfigWriter.codexArguments(paneID: pane, attempt: 1, token: token, port: 4747, deliverHooks: true)
        #expect(with.count == today.count + 2, "the Codex argv grew by other than one -c pair")
        #expect(!with.contains { $0.hasPrefix("hooks.StopFailure=") }, "the Codex argv registers StopFailure")
        #expect(!today.contains { $0.hasPrefix("hooks.StopFailure=") })

        let section = try hooks(HookConfigWriter.makeSettingsJSON(port: 4747, headersPath: "/tmp/fd-headers", deliverHooks: true))
        let objects = try hookObjects(section, "StopFailure")
        #expect(objects.count == 2, "positive: the Claude StopFailure entry has no deliver hook")
        let deliver = try #require(F.element(objects, 1), "positive: the Claude StopFailure entry has no second hook object")
        try expectDeliverHook(deliver, port: 4747, headersPath: "/tmp/fd-headers", "StopFailure")
    }

    /// **Row IR42 (characterisation, green by design).** A `/deliver`
    /// `StopFailure` body with trailing junk after the JSON object does not
    /// decode (`HookEvent.decode` is `nil`, which the listener answers 400).
    /// Paired positive: the same object without the junk decodes, with its
    /// event name and `prompt_id`.
    ///
    /// Production edit that makes this fail: decode the first JSON value and
    /// ignore what follows (a lenient or streaming parser in
    /// `HookEvent.decode`); or (positive) stop decoding `prompt_id`.
    @Test func aStopFailureBodyWithTrailingJunkDoesNotDecode() throws {
        let object = #"{"hook_event_name":"StopFailure","prompt_id":"p-fail"}"#
        let clean = try #require(HookEvent.decode(Data(object.utf8)), "positive: the clean StopFailure body did not decode")
        #expect(clean.hookEventName == "StopFailure")
        #expect(clean.promptID == "p-fail")
        #expect(HookEvent.decode(Data((object + "junk").utf8)) == nil, "a StopFailure body with trailing junk decoded")
    }

    /// `write(..., deliverHooks: true)` writes those settings to disk.
    ///
    /// Production edit that makes this fail: forget to pass the flag from
    /// `write` to `makeSettingsJSON`.
    @Test func writeWithDeliverHooksWritesTheSyncHooks() throws {
        let url = try HookConfigWriter.write(paneID: PaneID(), attempt: 1, token: SpawnToken.mint(), port: 4343, deliverHooks: true)
        let section = try hooks(try Data(contentsOf: url))
        let postToolUse = try hookObjects(section, "PostToolUse")
        let only = try #require(postToolUse.first, "PostToolUse was written")
        let headers = url.deletingLastPathComponent().appendingPathComponent("headers").path
        try expectDeliverHook(only, port: 4343, headersPath: headers, "written PostToolUse")
    }

    // MARK: - Codex argv

    /// **SP-9 for Codex.** With deliver hooks, the `SessionStart`,
    /// `UserPromptSubmit` and `Stop` groups each carry both commands (the
    /// `/hook` one and a `/deliver` one with `--max-time 2`, `timeout=3`),
    /// and one extra `-c hooks.PostToolUse=` carries only `/deliver`;
    /// `PreToolUse` and `PermissionRequest` are untouched. The argv grows
    /// by exactly one `-c` pair.
    ///
    /// Production edit that makes this fail: a separate `-c` per event for
    /// the deliver hook (TOML would replace, not add); `--max-time 4`.
    @Test func codexDeliverHooksRideAlongsideTheAttentionHooks() throws {
        let pane = PaneID()
        let token = SpawnToken.mint()
        let today = try HookConfigWriter.codexArguments(paneID: pane, attempt: 1, token: token, port: 4444)
        let with = try HookConfigWriter.codexArguments(paneID: pane, attempt: 1, token: token, port: 4444, deliverHooks: true)
        #expect(with.count == today.count + 2)
        for event in ["SessionStart", "UserPromptSubmit", "Stop"] {
            let group = try #require(with.first { $0.hasPrefix("hooks.\(event)=") }, "\(event) group")
            #expect(group.contains("http://127.0.0.1:4444/hook"), "\(event): attention hook kept")
            #expect(group.contains("http://127.0.0.1:4444/deliver"), "\(event): deliver hook added")
            #expect(group.contains("--max-time 2"), "\(event)")
            #expect(group.contains("timeout=3"), "\(event)")
        }
        let postToolUse = with.filter { $0.hasPrefix("hooks.PostToolUse=") }
        #expect(postToolUse.count == 1)
        // Routes are matched qualified by host and port: the headers-file
        // path lives under `<stateDirectory>/hooks/<pid>/`, so a bare
        // "/hook" matches the path, not a route.
        #expect(postToolUse.first?.contains("http://127.0.0.1:4444/deliver") == true)
        #expect(postToolUse.first?.contains("http://127.0.0.1:4444/hook") == false)
        for event in ["PreToolUse", "PermissionRequest"] {
            let group = with.first { $0.hasPrefix("hooks.\(event)=") }
            #expect(group?.contains("http://127.0.0.1:4444/hook") == true, "\(event) keeps its attention route")
            #expect(group?.contains("http://127.0.0.1:4444/deliver") == false, "\(event) untouched")
        }
        #expect(!with.contains { $0.contains(token.hex) }, "SP-10 still holds")
    }

    /// Default `false` is today's Codex argv, and `true` differs.
    ///
    /// Production edit that makes this fail: add deliver hooks by default.
    @Test func codexWithoutDeliverHooksIsTodaysArgv() throws {
        let pane = PaneID()
        let token = SpawnToken.mint()
        let today = try HookConfigWriter.codexArguments(paneID: pane, attempt: 1, token: token, port: 4545)
        let off = try HookConfigWriter.codexArguments(paneID: pane, attempt: 1, token: token, port: 4545, deliverHooks: false)
        let on = try HookConfigWriter.codexArguments(paneID: pane, attempt: 1, token: token, port: 4545, deliverHooks: true)
        #expect(off == today)
        #expect(on != off)
    }

    // MARK: - At spawn

    private static func locator() throws -> CLIExecutableLocator {
        let suiteName = "com.klassconcepts.KlassTerm.tests.deliver-hooks-locator.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/fixture/agent/bin/agent"] }, isExecutable: { _ in true })
    }

    private func spawn(_ cli: CLIKind, port: FakeChildProcessPort) throws -> PaneSession {
        let session = PaneSession(identity: PaneIdentity(folderPath: W.makeTempDirectory()), port: port, spawnPermitted: true, cli: cli, locator: try Self.locator())
        session.onNeedsHookListenerPort = { 4646 }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        session.attach(to: container)
        session.containerDidLayout(size: container.bounds.size)
        return session
    }

    /// A Claude spawn's `--settings` file carries the deliver hooks
    /// (`PaneSession` passes `deliverHooks: true`).
    ///
    /// Production edit that makes this fail: leave `PaneSession`'s
    /// `write(...)` calls at the default.
    @Test func aClaudeSpawnRegistersTheDeliverHooks() throws {
        let port = FakeChildProcessPort()
        let session = try spawn(.claude, port: port)
        #expect(session.state == .running)
        let arguments = try #require(port.startedRequests.first?.arguments, "spawned")
        let settingsPath = try #require(value(after: "--settings", in: arguments), "hooks are wired")
        let section = try hooks(try Data(contentsOf: URL(fileURLWithPath: settingsPath)))
        #expect(section["PostToolUse"] != nil)
        #expect(try hookObjects(section, "Stop").count == 2)
    }

    /// A Codex spawn's argv carries `hooks.PostToolUse=` (`PaneSession`
    /// passes `deliverHooks: true` to `codexArguments`).
    ///
    /// Production edit that makes this fail: leave the Codex call at the
    /// default.
    @Test func aCodexSpawnRegistersTheDeliverHooks() throws {
        let port = FakeChildProcessPort()
        let session = try spawn(.codex, port: port)
        #expect(session.state == .running)
        let arguments = try #require(port.startedRequests.first?.arguments, "spawned")
        #expect(arguments.contains { $0.hasPrefix("hooks.PostToolUse=") && $0.contains("http://127.0.0.1:4646/deliver") })
    }
}
