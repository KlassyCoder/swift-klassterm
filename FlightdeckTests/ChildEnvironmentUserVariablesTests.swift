import Darwin
import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 4: user-defined variables inside
/// `ChildEnvironment.make`'s from-scratch build (rows V1, V8; properties
/// SP-V2, SP-V3).
///
/// **The base array is the SAME function called without user variables**,
/// never a hand-built copy of SwiftTerm's entries: SwiftTerm emits
/// `LOGNAME`/`USER`/`DISPLAY`/`LC_TYPE`/`HOME` only when the host has them,
/// so a literal base would be host-dependent. What each test pins literally
/// is the part slice 4 owns: the appended suffix, its order, and what is
/// dropped. `ChildEnvironmentTests` pins the base itself and is unedited
/// (its inheritance test stays exactly as written, per property SP-V2).
@MainActor
@Suite("ChildEnvironment: user variables (Pane Actions slice 4)")
struct ChildEnvironmentUserVariablesTests {

    private static let paneID = PaneID(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE") ?? UUID())

    /// **Row V1 and V8, property SP-V3: the plan's merge literal, exact.**
    /// `make(homeDirectory: "/H", paneID: P, userVariables: [ZED=1,
    /// ALPHA=a\nb=c])` equals `make(homeDirectory: "/H", paneID: P)` +
    /// `["ALPHA=a\nb=c", "ZED=1"]`: Flightdeck's own entries first and
    /// untouched, user entries after them, sorted by name even though the
    /// input was not, and a value with a newline and an `=` passed verbatim.
    ///
    /// **Plan contradiction, resolved here:** section 5.4 says `make`
    /// "preserves its order" and yet gives this literal, whose input order
    /// (ZED before ALPHA) is not its output order. SP-V3 and row V1 both say
    /// `make` appends sorted, and SP-V3's falsifier ("append ... unsorted")
    /// is only reachable if `make` itself sorts. So `make` sorts.
    ///
    /// Production edit that makes this fail: append user entries before
    /// Flightdeck's own; append them in input order; or escape the newline.
    @Test func userVariablesAreAppendedSortedAfterFlightdecksOwnEntries() {
        let base = ChildEnvironment.make(homeDirectory: "/H", paneID: Self.paneID)
        let merged = ChildEnvironment.make(
            homeDirectory: "/H",
            paneID: Self.paneID,
            userVariables: [EnvironmentEntry("ZED", "1"), EnvironmentEntry("ALPHA", "a\nb=c")]
        )

        #expect(merged == base + ["ALPHA=a\nb=c", "ZED=1"])
    }

    /// **Property SP-V3, the other half: Flightdeck's own entries are never
    /// overridden.** A user entry whose name Flightdeck already set (`TERM`,
    /// `PATH`, `FLIGHTDECK_PANE_ID`) is dropped at merge, defence in depth
    /// behind the reserved list; the ordinary entry beside them is appended.
    /// Exact equality proves both at once: nothing replaced, nothing
    /// duplicated.
    ///
    /// Production edit that makes this fail: append without the
    /// already-present check (a second `TERM=` lands after the first and
    /// wins in most `getenv` implementations); or replace Flightdeck's
    /// entry in place.
    @Test func aUserEntryNamingOneOfFlightdecksOwnIsDropped() {
        let base = ChildEnvironment.make(homeDirectory: "/H", paneID: Self.paneID)
        let merged = ChildEnvironment.make(
            homeDirectory: "/H",
            paneID: Self.paneID,
            userVariables: [
                EnvironmentEntry("TERM", "dumb"),
                EnvironmentEntry("PATH", "/evil"),
                EnvironmentEntry("FLIGHTDECK_PANE_ID", "spoofed"),
                EnvironmentEntry("OK_VAR", "1"),
            ]
        )

        #expect(merged == base + ["OK_VAR=1"])
    }

    /// **Row V4's merge half, and the reason `SHELL` stays safe for a
    /// terminal pane.** A shell pane's `SHELL=<resolved login shell>` is
    /// Flightdeck's own entry, so a user `SHELL` is dropped there, while the
    /// pane still gets its other user variables.
    ///
    /// Production edit that makes this fail: skip user variables when
    /// `shellPath` is set; or let a user `SHELL` through.
    @Test func aShellPanesOwnShellIsNeverOverridden() {
        let merged = ChildEnvironment.make(
            homeDirectory: "/H",
            paneID: Self.paneID,
            shellPath: "/bin/zsh",
            userVariables: [EnvironmentEntry("SHELL", "/bin/bash"), EnvironmentEntry("X", "1")]
        )

        #expect(merged.filter { $0.hasPrefix("SHELL=") } == ["SHELL=/bin/zsh"])
        #expect(merged.last == "X=1")
    }

    /// **Property SP-V2: a user variable never draws on Flightdeck's own
    /// process environment.** The test host sets `FOO`; no user entry
    /// defines it; the output has no `FOO` at all, while the user entry
    /// that WAS defined is present.
    ///
    /// Production edit that makes this fail: resolve user variables by
    /// looking names up in `ProcessInfo.processInfo.environment` (for
    /// example, to fill an empty value), or merge that environment in.
    @Test func aUserVariableNeverDrawsOnFlightdecksOwnEnvironment() {
        let hostName = "FLIGHTDECK_SLICE4_HOST_ONLY_FOO"
        setenv(hostName, "host-value", 1)
        defer { unsetenv(hostName) }
        // Premise: the host really carries it, so the absence below means
        // something.
        #expect(ProcessInfo.processInfo.environment[hostName] == "host-value")

        let merged = ChildEnvironment.make(
            homeDirectory: "/H",
            paneID: Self.paneID,
            userVariables: [EnvironmentEntry("BAR", "1")]
        )

        #expect(!merged.contains { $0.hasPrefix("\(hostName)=") })
        #expect(merged.contains("BAR=1"))
    }
}
