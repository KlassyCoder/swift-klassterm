import Foundation
import Testing
@testable import Flightdeck

/// A scripted `PeerDirectory` for `MessageCenter` unit tests: endpoints and
/// lifecycles are whatever the test adds, nothing else. The production
/// conformer (`PaneWorkspace`) is exercised by `MCPToolRouterTests` and
/// `MessagingWorkspaceWiringTests`, never replaced there.
@MainActor
final class FakePeerDirectory: PeerDirectory {
    private(set) var endpoints: [PaneID: PeerEndpoint] = [:]
    private var lifecycles: [PaneID: String] = [:]

    func add(_ endpoint: PeerEndpoint, lifecycle: String = "running") {
        endpoints[endpoint.paneID] = endpoint
        lifecycles[endpoint.paneID] = lifecycle
    }

    func peerEndpoint(for paneID: PaneID) -> PeerEndpoint? {
        endpoints[paneID]
    }

    func peerWorkstreams() -> [PeerWorkstreamSummary] {
        []
    }

    func peerSessions(inWorkstream id: WorkstreamID, caller: PaneID) -> [PeerSessionSummary]? {
        nil
    }

    func peerLifecycle(for paneID: PaneID) -> String? {
        lifecycles[paneID]
    }

    /// Slice B's directory addition; no `MessageCenter` path reads it, so
    /// the scripted directory has nothing to answer.
    func peerDeliveryTarget(for paneID: PaneID) -> PeerDeliveryTarget? {
        nil
    }
}

/// Usage MCP Tool and Reset Fix: a scripted `UsageReporting` for the
/// router's `get_usage` rows. Records every `(caller, now)` it is asked
/// for and answers `report` (which a test may set to `nil` for the
/// unknown-caller row). The production conformer (`PaneWorkspace`) is
/// exercised by `UsageToolWiringTests`, never replaced there.
@MainActor
final class FakeUsageReporting: UsageReporting {
    struct Call: Equatable {
        let caller: PaneID
        let now: Date
    }

    var report: UsageReport?
    private(set) var calls: [Call] = []

    init(report: UsageReport?) {
        self.report = report
    }

    func usageReport(caller: PaneID, now: Date) -> UsageReport? {
        calls.append(Call(caller: caller, now: now))
        return report
    }

    /// A fixed report built from literals by the memberwise initializers
    /// (plan section 5), naming `paneID` as the caller. One Claude account
    /// with one window, so every nested type is encoded at least once.
    static func fixedReport(paneID: PaneID) -> UsageReport {
        UsageReport(
            generatedAt: Date(timeIntervalSince1970: 1_790_000_000),
            staleAfterSeconds: 3_600,
            installedClaude: true,
            installedCodex: false,
            you: UsageReport.You(
                paneId: paneID.rawValue.uuidString.lowercased(),
                cli: "claude",
                accountId: "claude:default",
                accountUnknownReason: nil
            ),
            accounts: [
                UsageReport.Account(
                    id: "claude:default",
                    cli: "claude",
                    configDir: nil,
                    configDirRedacted: false,
                    sessionsRoot: nil,
                    isDefault: true,
                    isYou: true,
                    state: "reading",
                    observedAt: Date(timeIntervalSince1970: 1_789_999_990),
                    isStale: false,
                    windows: [
                        UsageReport.Window(
                            window: "seven_day",
                            windowMinutes: 10_080,
                            usedPercent: 18.5,
                            resetsAt: Date(timeIntervalSince1970: 1_790_500_000),
                            resetHasPassed: false
                        ),
                    ]
                ),
            ]
        )
    }
}

/// Builders shared by the Inter-Session Messaging suites. Every expected
/// value in those suites is a literal or arithmetic on literals; these
/// helpers only build inputs.
enum PeerMessagingFixtures {
    /// A whole-second instant, so a GRDB round trip (millisecond text) and
    /// an ISO 8601 seconds rendering are both exact.
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    static let sevenDays: TimeInterval = 7 * 24 * 60 * 60 // 604,800

    static func endpoint(
        _ paneID: PaneID = PaneID(),
        name: String,
        workstream: WorkstreamID = WorkstreamID(),
        workstreamName: String = "alpha",
        cli: CLIKind = .claude,
        addressable: Bool = true
    ) -> PeerEndpoint {
        PeerEndpoint(paneID: paneID, displayName: name, workstreamID: workstream, workstreamName: workstreamName, cli: cli, isAddressable: addressable)
    }

    static func target(for endpoint: PeerEndpoint, folder: String = "/tmp/flightdeck-peer-fixture") -> PeerDeliveryTarget {
        PeerDeliveryTarget(
            paneID: endpoint.paneID,
            cli: endpoint.cli,
            folder: folder,
            knownSessionID: nil,
            displayName: endpoint.displayName,
            workstreamID: endpoint.workstreamID,
            workstreamName: endpoint.workstreamName
        )
    }

    static func record(
        id: PeerMessageID = PeerMessageID(),
        seq: Int64? = nil,
        from sender: PaneID?,
        senderName: String = "alice",
        senderWorkstreamName: String = "alpha",
        to recipient: PaneID?,
        recipientName: String = "bert",
        body: String = "hello",
        hop: Int = 1,
        inReplyTo: PeerMessageID? = nil,
        state: PeerMessageState = .queued,
        refusal: PeerMessageRefusal? = nil,
        createdAt: Date = PeerMessagingFixtures.t0,
        offeredAt: Date? = nil,
        offeredVia: PeerDeliveryVia? = nil,
        toolUseID: String? = nil,
        terminalAt: Date? = nil
    ) -> PeerMessageRecord {
        PeerMessageRecord(
            seq: seq,
            id: id,
            senderPaneID: sender,
            senderName: senderName,
            senderWorkstreamName: senderWorkstreamName,
            recipientPaneID: recipient,
            recipientName: recipientName,
            body: body,
            hop: hop,
            inReplyTo: inReplyTo,
            state: state,
            refusal: refusal,
            createdAt: createdAt,
            offeredAt: offeredAt,
            offeredVia: offeredVia,
            toolUseID: toolUseID,
            terminalAt: terminalAt
        )
    }

    /// Bounds-checked element access, so no test force-indexes.
    static func element<T>(_ array: [T], _ index: Int) -> T? {
        array.indices.contains(index) ? array[index] : nil
    }

    /// The lowercase text form a peer message id is framed with.
    static func lower(_ id: PeerMessageID) -> String {
        id.rawValue.uuidString.lowercased()
    }

    static func lower(_ id: PaneID) -> String {
        id.rawValue.uuidString.lowercased()
    }

    /// `n` copies of U+1F600: `2 * n` UTF-16 units, `n` Characters.
    static func emoji(_ n: Int) -> String {
        String(repeating: "\u{1F600}", count: n)
    }

    /// The `X-Flightdeck-Token` value inside a Claude `mcp.json`, read by
    /// walking the plan's documented shape
    /// (`mcpServers.flightdeck.headers["X-Flightdeck-Token"]`).
    static func claudeMCPToken(at url: URL) throws -> String {
        let object = try JSONSerialization.jsonObject(with: try Data(contentsOf: url))
        let root = try #require(object as? [String: Any], "mcp.json is a JSON object")
        let servers = try #require(root["mcpServers"] as? [String: Any], "mcp.json has mcpServers")
        let server = try #require(servers["flightdeck"] as? [String: Any], "mcpServers has flightdeck")
        let headers = try #require(server["headers"] as? [String: Any], "flightdeck has headers")
        return try #require(headers["X-Flightdeck-Token"] as? String, "headers carry X-Flightdeck-Token")
    }

    /// The low nine permission bits of a file.
    static func mode(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let permissions = try #require(attributes[.posixPermissions] as? NSNumber, "a POSIX mode is readable")
        return permissions.intValue & 0o777
    }

    /// The token a spawn wrote into its attempt directory's `headers` file.
    static func tokenFromHeadersFile(paneID: PaneID, attempt: Int) throws -> SpawnToken {
        let url = HookConfigWriter.attemptDirectory(paneID: paneID, attempt: attempt).appendingPathComponent("headers")
        let text = try String(contentsOf: url, encoding: .utf8)
        let prefix = "X-Flightdeck-Token: "
        try #require(text.hasPrefix(prefix), "fixture premise: the headers file has its documented shape")
        let hex = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(hex.count == 64, "fixture premise: the token is 64 hex characters")
        return SpawnToken(hex: hex)
    }
}
