import Foundation
import Testing
@testable import Flightdeck

/// MCP Server Definitions, plan section 5.3: pure precedence (rows R2,
/// R14 to R16, R20; properties SP-M2, SP-M3; user decision Q4).
///
/// Each record carries a distinct command, so which definition won is
/// read off `command` and never inferred from a count.
@Suite("MCP server resolution (MCP Server Definitions)")
struct MCPServerResolutionTests {
    private typealias X = MCPFixture

    private func commands(_ records: [MCPServerRecord]) -> [String] {
        records.map { $0.command ?? "nil" }
    }

    /// **SP-M2, R15.** Global `x` (`/g`), project P `x` (`/p`), workstream
    /// W `x` (`/w`): a pane in (P, W) gets `/w`; in (P, another workstream)
    /// gets `/p`; with no project and no workstream gets `/g`; in (another
    /// project, W) gets `/w`. Exactly one `x` each time.
    ///
    /// Production edit that makes this fail (the plan's falsifier): apply
    /// the scopes in the order workstream, project, global with overwrite.
    @Test func theMostSpecificEnabledDefinitionWinsByName() {
        let p = UUID()
        let w = WorkstreamID()
        let records = [
            X.stdio("x", scope: .workstream(w), command: "/w"),
            X.stdio("x", scope: .global, command: "/g"),
            X.stdio("x", scope: .project(p), command: "/p"),
        ]
        #expect(commands(MCPServerResolution.effective(records, projectID: p, workstreamID: w)) == ["/w"])
        #expect(commands(MCPServerResolution.effective(records, projectID: p, workstreamID: WorkstreamID())) == ["/p"])
        #expect(commands(MCPServerResolution.effective(records, projectID: nil, workstreamID: nil)) == ["/g"])
        #expect(commands(MCPServerResolution.effective(records, projectID: UUID(), workstreamID: w)) == ["/w"])
    }

    /// **SP-M3, R2, Q4.** A disabled workstream `x` is absent and does not
    /// shadow the enabled global `x`. Paired positive in the same body: the
    /// same workstream `x` enabled does win.
    ///
    /// Production edit that makes this fail (the plan's falsifier): filter
    /// `isEnabled` after the merge instead of before it.
    @Test func aDisabledNarrowerDefinitionIsAbsentAndNeverShadows() {
        let w = WorkstreamID()
        let global = X.stdio("x", command: "/g")
        let disabled = X.stdio("x", scope: .workstream(w), command: "/w", isEnabled: false)
        #expect(commands(MCPServerResolution.effective([global, disabled], projectID: nil, workstreamID: w)) == ["/g"])

        let enabled = X.stdio("x", scope: .workstream(w), command: "/w")
        #expect(commands(MCPServerResolution.effective([global, enabled], projectID: nil, workstreamID: w)) == ["/w"])
    }

    /// **SP-M3, R16, R20.** An unsupported-transport definition and an
    /// invalid-name definition (hand edits) are absent and never shadow a
    /// broader valid definition of the same name. Paired positive: the
    /// valid ones are present.
    ///
    /// Production edit that makes this fail: resolve any enabled row
    /// regardless of transport or name.
    @Test func unsupportedAndInvalidNameDefinitionsAreAbsent() {
        let w = WorkstreamID()
        var unsupported = X.stdio("x", scope: .workstream(w), command: "/sse")
        unsupported.transport = .unsupported("sse")
        let global = X.stdio("x", command: "/g")
        let badName = X.stdio("a.b", command: "/bad")
        let good = X.stdio("ok", command: "/ok")

        #expect(commands(MCPServerResolution.effective([unsupported, global, badName, good], projectID: nil, workstreamID: w)) == ["/ok", "/g"])
    }

    /// **Plan 5.3: output sorted by name, and scope matching is exact.** A
    /// definition scoped to another project or another workstream is never
    /// included.
    ///
    /// Production edit that makes this fail: return in insertion order; or
    /// include every project-scoped row when the pane has a project.
    @Test func outputIsSortedByNameAndForeignScopesAreExcluded() {
        let p = UUID()
        let w = WorkstreamID()
        let records = [
            X.stdio("zeta", command: "/z"),
            X.stdio("alpha", scope: .project(p), command: "/a"),
            X.stdio("beta", scope: .project(UUID()), command: "/foreign-project"),
            X.stdio("gamma", scope: .workstream(WorkstreamID()), command: "/foreign-workstream"),
            X.stdio("mid", scope: .workstream(w), command: "/m"),
        ]
        let effective = MCPServerResolution.effective(records, projectID: p, workstreamID: w)
        #expect(effective.map(\.name) == ["alpha", "mid", "zeta"])
    }

    /// **R14.** Two definitions of one name at one scope (a hand edit that
    /// dropped the unique index): the earliest `createdAt` wins; on equal
    /// `createdAt`, the lowest id string wins. Deterministic regardless of
    /// input order.
    ///
    /// Production edit that makes this fail: keep the last row seen.
    @Test func sameScopeDuplicatesResolveDeterministically() throws {
        let early = X.stdio("x", command: "/early", createdAt: Date(timeIntervalSince1970: 1_000))
        let late = X.stdio("x", command: "/late", createdAt: Date(timeIntervalSince1970: 2_000))
        #expect(commands(MCPServerResolution.effective([late, early], projectID: nil, workstreamID: nil)) == ["/early"])
        #expect(commands(MCPServerResolution.effective([early, late], projectID: nil, workstreamID: nil)) == ["/early"])

        let lowID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let highID = try #require(UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000001"))
        let low = X.stdio("y", command: "/low", id: lowID)
        let high = X.stdio("y", command: "/high", id: highID)
        #expect(commands(MCPServerResolution.effective([high, low], projectID: nil, workstreamID: nil)) == ["/low"])
        #expect(commands(MCPServerResolution.effective([low, high], projectID: nil, workstreamID: nil)) == ["/low"])
    }

    /// **Amendment 1 finding 6, A1-R14.** An enabled hand-edited row named
    /// `FlightDeck` never reaches a spawn: `effective` is empty. Paired
    /// control: a valid name at the same scope is returned.
    ///
    /// Production edit that makes this fail: skip only invalid names, not
    /// the reserved one (the code at 288695b).
    @Test func aReservedNameIsAbsentFromEffective() {
        #expect(MCPServerResolution.effective([X.stdio("FlightDeck", command: "/bin/true")], projectID: nil, workstreamID: nil) == [])
        #expect(commands(MCPServerResolution.effective([X.stdio("gh", command: "/bin/true")], projectID: nil, workstreamID: nil)) == ["/bin/true"])
    }
}
