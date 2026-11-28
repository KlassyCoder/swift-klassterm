import Foundation
import Testing
@testable import Flightdeck

/// Pure tests for the AI Providers list's row model and preset tag (AI
/// Provider Settings Redesign plan, sections 4.3 and 7). Every expected
/// value is a literal derived by hand from `AIProviderEndpoint.parse` and
/// `APIChatDestinationPolicy.classify`, never from the function under test.
@Suite("AI provider row summary")
struct AIProviderRowSummaryTests {
    /// PS29 / SP8. One non-parameterised table so the `nil`-returning stub
    /// cannot turn the `unsupported` row green on its own. Production edit
    /// that makes this fail: restore the substring heuristic
    /// (`baseURL.contains("localhost")` as LM Studio, anything else as
    /// OpenAI), compare hosts case-sensitively, compare raw strings instead
    /// of the normalised endpoint, or tag an unsupported kind.
    @Test func presetTagNamesAPresetOnlyForAnExactEndpointMatch() {
        let table: [(kind: AIProviderKind, baseURL: String, expected: AIProviderPresetTag?)] = [
            (.openAICompatible, "https://api.openai.com/v1", .openAI),
            // parse appends /v1 when the path does not end in it
            (.openAICompatible, "https://api.openai.com", .openAI),
            // host lowercased by normalizedHost; trailing slash dropped by split
            (.openAICompatible, "https://API.OpenAI.com/v1/", .openAI),
            // path becomes /v1/chat/v1, not exactly [v1]
            (.openAICompatible, "https://api.openai.com/v1/chat", .custom),
            (.openAICompatible, "https://api.openai.com.evil.example/v1", .custom),
            (.openAICompatible, "https://api.openai.com:8443/v1", .custom),
            (.openAICompatible, "http://api.openai.com/v1", .custom),
            // parse refuses a query or fragment
            (.openAICompatible, "https://api.openai.com/v1?x=1", .custom),
            (.openAICompatible, "https://api.openai.com/v1#f", .custom),
            // rejected or percent-encoded; either way not exactly [v1]
            (.openAICompatible, "https://api.openai.com/v1 ", .custom),
            (.openAICompatible, "http://localhost:1234/v1", .lmStudio),
            (.openAICompatible, "http://localhost:1234", .lmStudio),
            (.openAICompatible, "http://LOCALHOST:1234/v1/", .lmStudio),
            (.openAICompatible, "http://localhost:1234/v1junk", .custom),
            (.openAICompatible, "http://127.0.0.1:1234/v1", .custom),
            (.openAICompatible, "http://localhost:11434/v1", .custom),
            (.openAICompatible, "https://api.anthropic.com", .custom),
            (.openAICompatible, "not a url", .custom),
            (.anthropic, "https://api.anthropic.com", .anthropic),
            (.anthropic, "https://api.anthropic.com/", .anthropic),
            (.anthropic, "https://api.anthropic.com/v1", .custom),
            (.anthropic, "https://api.openai.com/v1", .custom),
            (.unsupported("future-wire"), "https://api.openai.com/v1", nil),
        ]
        #expect(table.count == 23, "premise: the plan's section 4.3 table has 23 rows")
        for row in table {
            #expect(
                AIProviderPresetTag.match(kind: row.kind, baseURL: row.baseURL) == row.expected,
                "preset tag for \(row.kind) \(row.baseURL)"
            )
        }
    }

    /// Row tags per kind and preset (section 4.3). Production edit that
    /// makes this fail: omit the kind tag, repeat "Anthropic" for the
    /// official Anthropic preset, drop the Custom tag, or compute the flags
    /// from anything but read-only and kind. Whole-struct comparison, so the
    /// stub's `false` flags cannot pass a field-only check.
    @Test func writableRowsCarryKindThenPresetTagsAndEveryAction() {
        let openAI = Self.record("OpenAI Main", .openAICompatible, "https://api.openai.com/v1", "gpt-x")
        let lmStudio = Self.record("Local", .openAICompatible, "http://localhost:1234/v1", "qwen")
        let customOpenAI = Self.record("Other Local", .openAICompatible, "http://localhost:11434/v1", "llama")
        let customAnthropic = Self.record("Proxy", .anthropic, "https://anthropic-proxy.example", "claude-y", tokens: 4096)

        #expect(AIProviderRowSummary.make(record: openAI, isReadOnly: false) == AIProviderRowSummary(
            id: openAI.id, name: "OpenAI Main", tags: ["OpenAI-compatible", "OpenAI"],
            detail: "https://api.openai.com/v1 \u{00B7} Default model: gpt-x",
            isEnabled: true, canToggleEnabled: true, canEdit: true, canDelete: true
        ))
        #expect(AIProviderRowSummary.make(record: lmStudio, isReadOnly: false) == AIProviderRowSummary(
            id: lmStudio.id, name: "Local", tags: ["OpenAI-compatible", "LM Studio"],
            detail: "http://localhost:1234/v1 \u{00B7} Default model: qwen",
            isEnabled: true, canToggleEnabled: true, canEdit: true, canDelete: true
        ))
        #expect(AIProviderRowSummary.make(record: customOpenAI, isReadOnly: false) == AIProviderRowSummary(
            id: customOpenAI.id, name: "Other Local", tags: ["OpenAI-compatible", "Custom"],
            detail: "http://localhost:11434/v1 \u{00B7} Default model: llama",
            isEnabled: true, canToggleEnabled: true, canEdit: true, canDelete: true
        ))
        #expect(AIProviderRowSummary.make(record: customAnthropic, isReadOnly: false) == AIProviderRowSummary(
            id: customAnthropic.id, name: "Proxy", tags: ["Anthropic", "Custom"],
            detail: "https://anthropic-proxy.example \u{00B7} Default model: claude-y \u{00B7} Max output tokens: 4096",
            isEnabled: true, canToggleEnabled: true, canEdit: true, canDelete: true
        ))
    }

    /// PS40 plus the official Anthropic tag. Production edit that makes
    /// this fail: render the token count with grouping separators
    /// ("1,000,000", the `Text` Int interpolation gotcha carried into a
    /// formatter) or tag the official Anthropic preset twice.
    @Test func officialAnthropicRowRendersTheCapWithoutGroupingSeparators() {
        let anthropic = Self.record("Claude", .anthropic, "https://api.anthropic.com", "claude-x", tokens: 1_000_000)
        #expect(AIProviderRowSummary.make(record: anthropic, isReadOnly: false) == AIProviderRowSummary(
            id: anthropic.id, name: "Claude", tags: ["Anthropic"],
            detail: "https://api.anthropic.com \u{00B7} Default model: claude-x \u{00B7} Max output tokens: 1000000",
            isEnabled: true, canToggleEnabled: true, canEdit: true, canDelete: true
        ))
    }

    /// PS21 / PS22 / PS31 row flags. Production edit that makes this fail:
    /// enable the switch or Edit for an unsupported kind, disable Delete for
    /// it, or leave any action enabled while the registry is read-only.
    @Test func readOnlyAndUnsupportedRowsDisableExactlyTheRightActions() {
        let future = Self.record("Future", .unsupported("future-wire"), "https://api.openai.com/v1", "m", enabled: false)
        let openAI = Self.record("OpenAI Main", .openAICompatible, "https://api.openai.com/v1", "gpt-x")

        #expect(AIProviderRowSummary.make(record: future, isReadOnly: false) == AIProviderRowSummary(
            id: future.id, name: "Future", tags: ["Unsupported"],
            detail: "https://api.openai.com/v1 \u{00B7} Default model: m",
            isEnabled: false, canToggleEnabled: false, canEdit: false, canDelete: true
        ))
        #expect(AIProviderRowSummary.make(record: openAI, isReadOnly: true) == AIProviderRowSummary(
            id: openAI.id, name: "OpenAI Main", tags: ["OpenAI-compatible", "OpenAI"],
            detail: "https://api.openai.com/v1 \u{00B7} Default model: gpt-x",
            isEnabled: true, canToggleEnabled: false, canEdit: false, canDelete: false
        ))
        #expect(AIProviderRowSummary.make(record: future, isReadOnly: true) == AIProviderRowSummary(
            id: future.id, name: "Future", tags: ["Unsupported"],
            detail: "https://api.openai.com/v1 \u{00B7} Default model: m",
            isEnabled: false, canToggleEnabled: false, canEdit: false, canDelete: false
        ))
    }

    /// Q1 Provider type labels. Production edit that makes this fail:
    /// rename or reorder a Provider type option, or add an unapproved one.
    @Test func typeChoiceLabelsAreTheApprovedFiveInOrder() {
        #expect(AIProviderTypeChoice.allCases.map(\.label) == [
            "OpenAI",
            "LM Studio",
            "Anthropic",
            "Custom OpenAI-compatible",
            "Custom Anthropic-compatible",
        ])
    }

    private static func record(
        _ name: String,
        _ kind: AIProviderKind,
        _ baseURL: String,
        _ model: String,
        tokens: Int? = nil,
        enabled: Bool = true
    ) -> AIProviderRecord {
        AIProviderRecord(name: name, kind: kind, baseURL: baseURL, defaultModel: model, maxOutputTokens: tokens, isEnabled: enabled)
    }
}
