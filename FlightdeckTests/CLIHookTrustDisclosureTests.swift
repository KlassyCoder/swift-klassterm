import Foundation
import Testing
@testable import Flightdeck

/// **T-A2-1 and T-A2-3 (Amendment 2, safety property S5 as rewritten).**
///
/// Every Codex spawn's argv carries `--dangerously-bypass-hook-trust`
/// (`HookConfigWriter.codexArguments`). It is load-bearing rather than
/// convenient: measured both ways, without it the hook silently does not
/// run - no warning, no log line, exit 0, output otherwise identical - so
/// no flag means no hooks, no `SessionStart`, no session id, therefore no
/// resume and no attention. It is also the only thing in this slice that
/// changes what runs on the user's machine outside Flightdeck's own
/// process, and the user whose approval covers it is the only user of this
/// app who was told about it.
///
/// **Why the plan's `T-LP7` biconditional was struck rather than
/// implemented.** It said the flag is emitted if and only if the
/// disclosure is presented, and it cannot be built in a form that is both
/// safe and non-vacuous:
///
/// - Made LITERAL, `codexArguments` would take the disclosure and emit the
///   flag only when it is non-nil. That invents a failure strictly worse
///   than the one it guards: a copy edit that nils a UI string silently
///   drops the flag, and every Codex pane then loses its hooks, its
///   session id, its resume and its attention with no observable
///   difference. Nothing about a UI string should be able to do that.
/// - Made as a COMPARISON OF TWO CONSTANTS it is satisfied by a string no
///   view renders - which is precisely the defect class this slice has
///   already shipped twice (`CLIKind.displayName` returned `"STUB"`
///   through five increments; the needs-you availability marker rendered
///   nowhere at `3187d4f`). A disclosure test that cannot tell "disclosed"
///   from "a string exists in a file" guards the wrong seam.
///
/// **So the discrimination is moved to where it actually bites: the flag
/// literal is written out TWICE in this file and read from no production
/// symbol on either side.** Renaming the flag in production reddens this
/// test on both halves at once and forces the disclosure text and the
/// emitted argv to move together (matrix row DS6). Compare
/// `PaneSupportTests:244`, which reads the same production constant on
/// both sides and therefore holds for any value at all.
///
/// **What this file cannot do, stated so it is not over-trusted.** It
/// proves the disclosure string exists and says the right thing. That it
/// RENDERS is row DS5: no test in this project can evaluate a SwiftUI
/// `body`, and `FlightdeckUITests` cannot run on the headless build host.
/// `CLIChooserReachabilityScanTests` covers the structural half (the one
/// view offering the choice also names the disclosure); manual pass row 13
/// is the rest, and safety property S5 must not be read as
/// suite-enforced.
@Suite("CLIKind.hookTrustDisclosure")
struct CLIHookTrustDisclosureTests {

    /// **T-A2-1.** The disclosure names the exact flag the argv carries.
    ///
    /// Both occurrences of `--dangerously-bypass-hook-trust` below are
    /// literals written here. That is the whole point: neither side reads
    /// a production constant, so a one-sided production edit cannot keep
    /// them agreeing with each other while disagreeing with the user.
    ///
    /// The `.claude` arm is `nil` rather than an empty string, and the
    /// assertion says so: an empty string would render as an empty `Text`,
    /// the `isFinal` shape this project has already removed once, and
    /// would make "is there a disclosure" unanswerable from the value.
    ///
    /// Production edit that makes this fail: rename or drop the flag in
    /// `HookConfigWriter.codexArguments`; change the flag named in
    /// `CLIKind.codex.hookTrustDisclosure`; or give `.claude` a non-nil
    /// disclosure (Claude panes launch with no such flag, so a disclosure
    /// there would be a claim about the product that is not true).
    @Test func theCodexDisclosureNamesTheExactFlagTheArgvCarries() throws {
        #expect(CLIKind.claude.hookTrustDisclosure == nil, "a Claude pane launches with no hook-trust flag, so it has nothing to disclose")

        let disclosure = try #require(CLIKind.codex.hookTrustDisclosure, "Codex panes launch with a flag that widens what runs on the user's machine and nothing disclosed it")
        #expect(disclosure.contains("--dangerously-bypass-hook-trust"), "the disclosure does not name the flag verbatim, so a user cannot search for it or read codex's own documentation for it: \(disclosure)")

        let paneID = PaneID()
        defer { HookConfigWriter.remove(paneID: paneID, attempt: 1) }
        let argv = try HookConfigWriter.codexArguments(paneID: paneID, attempt: 1, token: .mint(), port: 51_234)

        #expect(argv.contains("--dangerously-bypass-hook-trust"), "the argv no longer carries the flag the disclosure warns about: \(argv)")
    }

    /// **The full disclosure text, pinned.** Every clause here is load
    /// bearing and was argued for in Amendment 2 section 2.1:
    ///
    /// - It names the flag verbatim, so it is searchable and actionable.
    /// - It states the dependency ("attention and resume depend on it"),
    ///   so the user is not left thinking Flightdeck turned it on for
    ///   convenience.
    /// - It deliberately does NOT enumerate hook sources. Amendment 1
    ///   narrowed V-CX2 without closing it: the `project` source is still
    ///   in the binary's enum and the trust key is keyed on a source path,
    ///   so a project-scoped hook may exist in a form nobody has
    ///   described. "Any other hook Codex loads for that session" is true
    ///   under every version of that residual; "including hooks from the
    ///   repo you are opening" would be a claim we cannot make. The
    ///   assertion that the text does NOT mention the repo is what keeps a
    ///   later copy edit from quietly making that claim (matrix row DS8).
    ///
    /// Production edit that makes this fail: any change to the `.codex`
    /// arm's literal in `Flightdeck/Workspace/CLIKind.swift`. That is
    /// intended - this is a claim made to a user about what the app does
    /// to their machine, and it should not be reworded silently.
    @Test func theCodexDisclosureIsTheExactApprovedWording() throws {
        let disclosure = try #require(CLIKind.codex.hookTrustDisclosure)

        #expect(disclosure == "Codex panes launch with --dangerously-bypass-hook-trust. Flightdeck's attention and resume depend on it, and it also lets any other hook Codex loads for that session run without asking you to trust it first.")

        // Row DS8, asserted separately from the equality above so the
        // reason survives a future reword: the text must stay
        // source-agnostic, because the project-hook residual is narrowed
        // and not closed.
        #expect(!disclosure.contains("repo"), "the disclosure enumerates a hook source (the repo), which V-CX2 does not support claiming")
        #expect(!disclosure.contains("repository"), "the disclosure enumerates a hook source (the repository), which V-CX2 does not support claiming")
    }

    /// **T-A2-3, the paired negative.** The flag belongs to exactly one
    /// CLI's launch configuration.
    ///
    /// Without a negative, "the flag is on the Codex argv" is compatible
    /// with a build that puts it on both, and `claude` rejects an unknown
    /// flag - which reads as a dead pane, not as a flag defect, and would
    /// be diagnosed for a long time as a PTY or preflight problem.
    ///
    /// **This is the function-level half only.** The Claude path's actual
    /// argv contribution (`["--settings", <url>.path]`) is assembled at
    /// `PaneSession.attemptSpawn`'s `.claude` branch, not inside
    /// `HookConfigWriter`, so the reachable version of this claim is
    /// `PaneSessionLifecycleTests
    /// .aClaudeSpawnFromHomebrewLeavesTheStandardPathOrderUntouched`'s own
    /// bypass-flag assertion, which reads a real spawn request. The two
    /// are complementary: this one catches the flag leaking into the
    /// emitted settings JSON, that one catches it leaking onto the argv.
    ///
    /// **Declared green at the time of writing**, as a paired negative
    /// should be: no production code puts the flag on the Claude path
    /// today, and this exists so that stays true.
    ///
    /// **Never assert against how `JSONSerialization` RENDERS this
    /// document; assert against the decoded value, or against a needle it
    /// cannot touch.** This has now bitten twice in this slice. The first
    /// time, an argv assertion encoded the serializer's decode-back-into-
    /// discrete-array-elements behaviour as the rule, which made it
    /// unsatisfiable for Codex (whose `-c` value is one string with no
    /// analogous step) - see `HookConfigWriter.codexArguments`' own doc
    /// comment. The second time was this very test's original premise,
    /// `text.contains("/usr/bin/curl")`, which is **permanently false**:
    /// `JSONSerialization` escapes forward slashes, so the emitted bytes
    /// read `\/usr\/bin\/curl` and `"@\/tmp\/flightdeck-hooks\/headers"`.
    /// Both were assumptions about rendering promoted to assertions. The
    /// premise below now decodes, which is immune to any future change in
    /// escaping.
    ///
    /// **The negative deliberately stays on the raw text, and that is
    /// sound rather than inconsistent.** It must hold over the WHOLE
    /// document - keys, values, nested args, anything a future edit adds -
    /// and a decoded walk would only reach the shapes this test knows to
    /// look in. It is safe on raw bytes for a reason specific to the
    /// needle: `--dangerously-bypass-hook-trust` and `bypass` contain no
    /// character `JSONSerialization` escapes (no solidus, no quote, no
    /// control byte, nothing non-ASCII), so no rendering choice can hide
    /// them. Apply that test before adding any further raw-text assertion
    /// here; if the needle contains a slash, decode instead.
    ///
    /// Production edit that makes this fail: add the bypass flag to
    /// `HookConfigWriter.makeSettingsJSON`'s emitted curl args or hook
    /// command.
    @Test func theClaudeSettingsJSONCarriesNoCodexFlag() throws {
        let data = HookConfigWriter.makeSettingsJSON(port: 51_234, headersPath: "/tmp/flightdeck-hooks/headers")
        let text = try #require(String(data: data, encoding: .utf8), "the settings JSON is not UTF-8")

        // Premise, decoded, so the absence assertions below cannot pass
        // over an empty or degenerate blob - and so the premise itself
        // cannot be falsified by how the serializer escapes what it
        // emits. `#require`, not `#expect`: if this fixture is not the
        // real hook configuration, the negatives below prove nothing and
        // the test should stop rather than report a reassuring green.
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any], "premise: the emitted settings JSON is not a JSON object")
        let hooksSection = try #require(object["hooks"] as? [String: Any], "premise: the settings JSON has no hooks section")
        let eventName = try #require(HookConfigWriter.registeredEvents.first, "premise: no hook events are registered, so there is no configuration to inspect")
        let matcherEntries = try #require(hooksSection[eventName] as? [[String: Any]], "premise: no matcher entries for \(eventName)")
        let hooks = try #require(matcherEntries.first?["hooks"] as? [[String: Any]], "premise: no hooks array for \(eventName)")
        let hook = try #require(hooks.first, "premise: no hook entry for \(eventName)")
        #expect(hook["command"] as? String == "/usr/bin/curl", "premise: the emitted settings JSON is the real curl hook configuration")

        #expect(!text.contains("--dangerously-bypass-hook-trust"), "Codex's hook-trust flag reached the Claude settings file: \(text)")
        #expect(!text.contains("bypass"), "something bypass-shaped reached the Claude settings file: \(text)")
    }
}
