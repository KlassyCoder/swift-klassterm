import Foundation
import Testing
@testable import Flightdeck

/// Regression pin for a defect that shipped and was caught by accident.
///
/// `CLIKind.displayName` returned the literal string `"STUB"` for both
/// `.claude` and `.codex` through five implementation increments of the
/// Codex CLI Support slice. The plan (`2026-09-19 Codex CLI Support -
/// Plan.md`, section 5, the doc comment on `displayName`) names this
/// property "Display name for the chooser and the rail" and gives the exact
/// values `"Claude Code"` / `"Codex"` - so the moment `ProjectChooserSheet`'s
/// CLI picker (`Text(kind.displayName).tag(kind)`) is wired to it, `"STUB"`
/// becomes user-visible text in the running app. No test pinned the value;
/// an implementer noticed it in passing while working on an unrelated part
/// of the same file and fixed it unprompted. This file exists so the next
/// regression of the same shape is caught by the suite instead of by luck.
@Suite("CLIKind.displayName")
struct CLIKindDisplayNameTests {

    /// Fails if `CLIKind.claude.displayName`'s `case .claude: return "Claude
    /// Code"` arm in `Flightdeck/Workspace/CLIKind.swift` is changed to
    /// return anything else - including, concretely, back to `"STUB"`.
    @Test func claudeDisplayNameIsClaudeCode() {
        #expect(CLIKind.claude.displayName == "Claude Code")
    }

    /// Fails if `CLIKind.codex.displayName`'s `case .codex: return "Codex"`
    /// arm in `Flightdeck/Workspace/CLIKind.swift` is changed to return
    /// anything else - including, concretely, back to `"STUB"`.
    @Test func codexDisplayNameIsCodex() {
        #expect(CLIKind.codex.displayName == "Codex")
    }

    /// Independent-provenance guard: the two display names must differ from
    /// each other. A stub that returns the SAME literal for both cases
    /// (`"STUB"` being exactly that case) would pass a naive "is non-empty"
    /// check but still show the wrong CLI name in the chooser and the rail.
    /// Fails if either case's return value is changed to equal the other's.
    @Test func theTwoDisplayNamesAreDistinct() {
        #expect(CLIKind.claude.displayName != CLIKind.codex.displayName)
    }
}
