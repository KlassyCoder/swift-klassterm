import Foundation
import Testing
@testable import Flightdeck

/// P5.3 (falsifier survivor, 2026-09-13): `WindowRegistry.raiseWindow(_:)`
/// must reach `NSApp.activate()` only after a real, adopted `NSWindow` has
/// resolved - an unconditional activation would activate the developer's
/// own Mac in the middle of a test run, and no fixture can observe it.
/// The runnable half lives in `WindowRegistryAmendmentTests` through the
/// injected `windowRaiser`; that seam's closure takes the resolved window,
/// so the SEAM cannot be called ahead of the guard. What it cannot see is
/// a bare `NSApp.activate()` typed directly above the guard. This scan
/// pins that: `Workspace/WindowRegistry.swift`'s CODE names
/// `NSApp.activate` exactly once, inside `activateAndOrderFront` (the
/// production raiser), and `raiseWindow(_:)`'s own body touches `NSApp`
/// not at all.
///
/// Reuses `LaunchWiringSourceScanTests.strippingComments` and
/// `.nsAppChains(in:)` (its matcher self-test lives there); the doc
/// comments in the registry name `NSApp.activate()` in prose, which a raw
/// scan would misfire on.
struct WindowRaiseActivationScanTests {

    private struct Registry {
        let raw: String
        let stripped: String
    }

    private func readRegistry() throws -> Registry {
        // #filePath -> .../FlightdeckTests/WindowRaiseActivationScanTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FlightdeckTests/
            .deletingLastPathComponent() // repo root
        let url = repoRoot
            .appendingPathComponent("Flightdeck", isDirectory: true)
            .appendingPathComponent("Workspace", isDirectory: true)
            .appendingPathComponent("WindowRegistry.swift")
        try #require(FileManager.default.fileExists(atPath: url.path), "Workspace/WindowRegistry.swift not found at \(url.path) - #filePath layout assumption is stale")
        let raw = try String(contentsOf: url, encoding: .utf8)
        return Registry(raw: raw, stripped: LaunchWiringSourceScanTests.strippingComments(raw))
    }

    /// The text of the method whose declaration contains `signature`, from
    /// that declaration to the first line consisting of exactly four spaces
    /// and `}` (a member-level close in this file's indentation).
    private static func methodBody(containing signature: String, in stripped: String) -> String? {
        guard let start = stripped.range(of: signature) else { return nil }
        let rest = stripped[start.lowerBound...]
        guard let close = rest.range(of: "\n    }\n") else { return nil }
        return String(rest[..<close.upperBound])
    }

    /// **The property.** Anti-vacuity is built into each assertion: the
    /// activate chain must be found exactly once (a rename or move empties
    /// the scan loudly rather than silently), and both method bodies must
    /// be found and must contain the lines that identify them, so the scan
    /// is proven to be reading the two functions it is about.
    ///
    /// Production edit that makes it fail: add `NSApp.activate()` above the
    /// `guard let window = adoptedWindows[id]?.window` in `raiseWindow(_:)`
    /// (the count reads 2 and `raiseWindow`'s body gains the chain); move
    /// the activation out of `activateAndOrderFront` into `raiseWindow`
    /// (the raiser body loses it, `raiseWindow`'s gains it).
    @Test func theRegistryActivatesTheAppOnlyInsideTheProductionRaiserNeverInRaiseWindow() throws {
        let registry = try readRegistry()
        try #require(registry.raw.contains("NSApp.activate()"), "WindowRegistry.swift no longer mentions NSApp.activate() at all - the activation moved out of this file and this scan is reading the wrong place")

        let chains = LaunchWiringSourceScanTests.nsAppChains(in: registry.stripped)
        let activations = chains.filter { $0 == "NSApp.activate" }
        #expect(activations.count == 1, "WindowRegistry.swift's code names NSApp.activate \(activations.count) time(s), not exactly once: \(chains)")
        #expect(Set(chains) == ["NSApp.activate", "NSApp.windows"], "WindowRegistry.swift touches NSApp beyond the production raiser and startObservingWindows()'s one-shot sweep: \(chains)")

        let raiser = try #require(Self.methodBody(containing: "func activateAndOrderFront(", in: registry.stripped), "activateAndOrderFront not found - the production raiser was renamed or moved")
        try #require(raiser.contains("makeKeyAndOrderFront"), "the extracted raiser body does not order the window front - the body extraction read the wrong method")
        #expect(LaunchWiringSourceScanTests.nsAppChains(in: raiser) == ["NSApp.activate"], "the production raiser no longer holds the one NSApp.activate: \(LaunchWiringSourceScanTests.nsAppChains(in: raiser))")

        let raise = try #require(Self.methodBody(containing: "func raiseWindow(", in: registry.stripped), "raiseWindow(_:) not found")
        try #require(raise.contains("adoptedWindows[id]"), "the extracted raiseWindow body has no resolution guard - the body extraction read the wrong method")
        try #require(raise.contains("windowRaiser(window)"), "raiseWindow no longer goes through the windowRaiser seam")
        #expect(LaunchWiringSourceScanTests.nsAppChains(in: raise).isEmpty, "raiseWindow(_:) touches NSApp directly, outside the resolution-gated seam: \(LaunchWiringSourceScanTests.nsAppChains(in: raise))")
    }
}
