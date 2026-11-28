import AppKit
import Foundation
import Testing
@testable import Flightdeck

/// Amendment 7 finding 11, rows R7-11a and R7-11b: the listener does only
/// an O(1) shape check on a `/statusline` body (`{` ... `}` after trimming
/// ASCII whitespace), answers 204 to anything that passes it, and leaves the
/// full parse to `UsageMonitor` AFTER `routeStatusLine`'s token, rate-limit
/// and kind checks. This inverts Amendment 6 item 7 for `{...}`-shaped
/// invalid bodies (now 204); not-JSON and `{...}junk` keep 400 (see
/// `StatusLineScriptTests.theListenerAnswersStatusLinePosts`, whose fixtures
/// were checked: none is `{...}`-shaped, so none inverts).
///
/// In `HookListenerTests`, as the amendment names, through an extension so
/// the state-machine suite's file is untouched.
extension HookListenerTests {

    /// **R7-11b**, the shape check's trailing-junk rows. Passing: `{}`,
    /// ` {"a":1} ` (whitespace trimmed), `{"a":1}` plus a newline, and
    /// `{"a":}` (invalid inside, but shaped). Failing: `{"a":1}x`, `x`,
    /// empty, whitespace only, a lone `{`, a lone `}`.
    ///
    /// Production edit that makes this fail: a full JSON parse (rejects
    /// `{"a":}`); no trim (rejects ` {"a":1} `); a prefix check only
    /// (accepts `{"a":1}x`).
    @Test func shapeCheckTrailingJunk() {
        for good in ["{}", " {\"a\":1} ", "{\"a\":1}\n", "\t{\"a\":}\r\n"] {
            #expect(HookListener.statusLineShapeOnly(Data(good.utf8)), "\(good.debugDescription) is shaped")
        }
        for bad in ["{\"a\":1}x", "x", "", "   ", "{", "}"] {
            #expect(!HookListener.statusLineShapeOnly(Data(bad.utf8)), "\(bad.debugDescription) is not shaped")
        }
    }

    /// **R7-11a.** Through a real loopback listener wired to a real
    /// `AttentionCenter`: `{"a":}` (shaped, invalid inside) gets 204 from a
    /// live Claude pane's token and is handed to `onStatusLine` unparsed;
    /// the same body from an unknown token also gets 204 (opaque) and is
    /// dropped by `routeStatusLine`; and the monitor's parse, where full
    /// validity is decided, yields no reading from it.
    ///
    /// The amendment names a "parse counter" seam; none exists in the
    /// signatures, so the observable used is the 204 itself (a listener
    /// that fully parsed would answer 400) plus the unknown token's drop.
    ///
    /// Production edit that makes this fail (M-R7-11): a full parse in the
    /// listener.
    @Test func aStatusLineBodyIsNotParsedBeforeRouting() async throws {
        let fake = FakeChildProcessPort()
        fake.startOutcomes = [.started(generation: 1, pid: 1, childFileDescriptor: 5)]
        let suiteName = "com.klassconcepts.Flightdeck.tests.shape-locator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        let locator = CLIExecutableLocator(defaults: defaults, candidatePaths: { _ in ["/bin/ls"] }, isExecutable: { _ in true })
        let pane = PaneSession(identity: PaneIdentity(folderPath: TestScratch.root.path), port: fake, spawnPermitted: true, cli: .claude, locator: locator)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pane.attach(to: container)
        pane.containerDidLayout(size: container.bounds.size)
        #expect(pane.state == .running, "premise: the Claude pane is live")

        let listener = HookListener()
        let center = AttentionCenter(listener: listener, notifier: FakeAttentionNotifier())
        center.resolvePane = { id in id == pane.id ? pane : nil }
        final class Bodies { var received: [Data] = [] }
        let bodies = Bodies()
        center.onStatusLine = { body, _, _, _ in bodies.received.append(body) }
        let token = SpawnToken.mint()
        #expect(center.register(token: token, paneID: pane.id))

        center.start()
        defer { center.stop() }
        let ready = await StatusLineScriptTests.awaitCondition {
            if case .ready = center.listenerState { return true }
            return false
        }
        try #require(ready, "premise: the loopback listener reached .ready")
        guard case .ready(let port) = center.listenerState else { return }

        let directory = TestScratch.root.appendingPathComponent("fd shape \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let known = directory.appendingPathComponent("known")
        try Data("X-Flightdeck-Token: \(token.hex)\r\n".utf8).write(to: known)
        let unknown = directory.appendingPathComponent("unknown")
        try Data("X-Flightdeck-Token: \(SpawnToken.mint().hex)\r\n".utf8).write(to: unknown)

        let invalidInside = #"{"a":}"#
        #expect((try? JSONSerialization.jsonObject(with: Data(invalidInside.utf8))) == nil, "premise: the body is not valid JSON")

        let fromPane = await StatusLineScriptTests.curlStatus(port: port, headersPath: known.path, body: invalidInside)
        #expect(fromPane.code == "204", "a shaped body is accepted without a parse: \(fromPane.diagnostic)")
        #expect(bodies.received == [Data(invalidInside.utf8)], "the shaped body reached routing unparsed")

        let fromStranger = await StatusLineScriptTests.curlStatus(port: port, headersPath: unknown.path, body: invalidInside)
        #expect(fromStranger.code == "204", "opaque to an unknown token: \(fromStranger.diagnostic)")
        #expect(bodies.received.count == 1, "routeStatusLine drops the unknown token's body")

        let monitor = UsageMonitor(codexReader: nil, installedKinds: { [.claude] }, pollingPermitted: false, wakeCenter: NotificationCenter(), activationCenter: NotificationCenter())
        monitor.ingestClaudeStatusLine(Data(invalidInside.utf8), receivedAt: Date())
        #expect(monitor.claude.isEmpty, "full validity is decided at the monitor, and this body has none")
    }
}
