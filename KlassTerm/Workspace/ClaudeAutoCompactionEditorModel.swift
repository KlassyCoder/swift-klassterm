import Foundation
import Observation

// I1 STUB (Claude auto-compaction plan, Step 6). save and useClaudeDefault
// return true without calling apply; increment I5 replaces these bodies.

/// One draft and immutable target for each window's sheet presentation.
@MainActor
@Observable
final class ClaudeAutoCompactionEditorModel: Identifiable {
    let id: UUID
    let target: ClaudeAutoCompactionEditTarget
    var tokenText: String
    private(set) var error: ClaudeAutoCompactionError?
    @ObservationIgnored private let apply: (Int64?) -> Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError>

    /// STUB: a fresh id rather than the target's, and a sentinel draft.
    init(
        target: ClaudeAutoCompactionEditTarget,
        apply: @escaping (Int64?) -> Result<ClaudeAutoCompactionApplyOutcome, ClaudeAutoCompactionError>
    ) {
        self.id = UUID()
        self.target = target
        self.tokenText = "STUB"
        self.apply = apply
    }

    /// STUB.
    func save() -> Bool {
        true
    }

    /// STUB.
    func useClaudeDefault() -> Bool {
        true
    }
}

extension ClaudeAutoCompactionError {
    /// STUB.
    var editorMessage: String {
        "STUB"
    }
}
