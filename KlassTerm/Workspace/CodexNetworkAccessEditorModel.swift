import Foundation
import Observation

/// One draft and immutable target for each window's sheet presentation.
///
/// STUB (I1): the selection starts at `.on` whatever the target holds, the
/// flagged init sets no error, `currentSessionLine` is `"STUB"`, and `save()`
/// returns `true` without calling `apply`. I5 replaces them.
@MainActor
@Observable
final class CodexNetworkAccessEditorModel: Identifiable {
    let id: UUID
    let target: CodexNetworkAccessEditTarget
    var selection: CodexNetworkAccessPaneSetting
    private(set) var error: CodexNetworkAccessError?
    @ObservationIgnored private let apply: (CodexNetworkAccessPaneSetting) -> Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError>

    init(
        target: CodexNetworkAccessEditTarget,
        apply: @escaping (CodexNetworkAccessPaneSetting) -> Result<CodexNetworkAccessApplyOutcome, CodexNetworkAccessError>
    ) {
        self.id = target.id
        self.target = target
        self.selection = .on
        self.error = nil
        self.apply = apply
    }

    /// STUB: `"STUB"` for every target.
    var currentSessionLine: String? {
        "STUB"
    }

    /// STUB: returns `true` without applying.
    func save() -> Bool {
        true
    }
}

extension CodexNetworkAccessError {
    /// STUB: `"STUB"` for every error.
    var editorMessage: String {
        "STUB"
    }
}
