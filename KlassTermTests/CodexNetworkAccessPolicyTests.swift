import Foundation
import Testing
@testable import KlassTerm

/// B1: the pure Codex network access policy (rows N1-N5). Every expected
/// value is a literal from the plan's tables, never the policy's own output.
@MainActor
@Suite("Codex network access: policy (B1)")
struct CodexNetworkAccessPolicyTests {
    private typealias F = CodexNetworkAccessFixture

    // MARK: - N1 effective(pane:global:)

    /// The nine (pane, global) pairs of the plan's "Effective value" table.
    nonisolated enum EffectiveArm: String, CaseIterable, Sendable {
        case defaultCodexSettings, defaultOn, defaultOff
        case onCodexSettings, onOn, onOff
        case offCodexSettings, offOn, offOff

        var pane: CodexNetworkAccessPaneSetting {
            switch self {
            case .defaultCodexSettings, .defaultOn, .defaultOff: return .useDefault
            case .onCodexSettings, .onOn, .onOff: return .on
            case .offCodexSettings, .offOn, .offOff: return .off
            }
        }

        var global: CodexNetworkAccessMode {
            switch self {
            case .defaultCodexSettings, .onCodexSettings, .offCodexSettings: return .codexSettings
            case .defaultOn, .onOn, .offOn: return .on
            case .defaultOff, .onOff, .offOff: return .off
            }
        }

        /// Literal from the table: Default follows the global; On and Off
        /// win over any global.
        var expected: CodexNetworkAccessMode {
            switch self {
            case .defaultCodexSettings: return .codexSettings
            case .defaultOn: return .on
            case .defaultOff: return .off
            case .onCodexSettings, .onOn, .onOff: return .on
            case .offCodexSettings, .offOn, .offOff: return .off
            }
        }
    }

    /// N1, D1-D3. Fails if CodexNetworkAccessPolicy.effective ignores the
    /// pane value (returns the global, so On over a Codex Settings global
    /// gives .codexSettings), ignores the global for Default (returns a fixed
    /// value), maps Default to .codexSettings regardless of the global, or
    /// lets the global beat an explicit pane value (Off over an On global
    /// gives .on). Each arm also runs two permits: On over an Off global is
    /// .on (so a constant .off cannot pass the Off arms) and Default over a
    /// Codex Settings global is .codexSettings (so a constant .on cannot pass
    /// the On arms).
    @Test(arguments: EffectiveArm.allCases)
    func effectiveValueMatchesThePlanTable(arm: EffectiveArm) {
        // Premise: the arms are exactly the 3 x 3 = 9 distinct pairs, and
        // each enum has the three cases the table is written for.
        #expect(CodexNetworkAccessPaneSetting.allCases.count == 3)
        #expect(CodexNetworkAccessMode.allCases.count == 3)
        #expect(EffectiveArm.allCases.count == 9)
        #expect(Set(EffectiveArm.allCases.map { "\($0.pane)|\($0.global)" }).count == 9)

        #expect(CodexNetworkAccessPolicy.effective(pane: .on, global: .off) == .on)
        #expect(CodexNetworkAccessPolicy.effective(pane: .useDefault, global: .codexSettings) == .codexSettings)
        #expect(CodexNetworkAccessPolicy.effective(pane: arm.pane, global: arm.global) == arm.expected)
    }

    // MARK: - N2 arguments(mode:isolationAlreadyPresent:)

    nonisolated enum ArgumentsArm: String, CaseIterable, Sendable {
        case codexSettingsAlone, codexSettingsIsolated
        case onAlone, offAlone, onIsolated, offIsolated

        var mode: CodexNetworkAccessMode {
            switch self {
            case .codexSettingsAlone, .codexSettingsIsolated: return .codexSettings
            case .onAlone, .onIsolated: return .on
            case .offAlone, .offIsolated: return .off
            }
        }

        var isolationAlreadyPresent: Bool {
            switch self {
            case .codexSettingsAlone, .onAlone, .offAlone: return false
            case .codexSettingsIsolated, .onIsolated, .offIsolated: return true
            }
        }

        /// Literals from row N2. The value is the bare TOML boolean `true`
        /// or `false`; Codex 0.179.0 refuses `"true"`, `1` and `truex`.
        var expected: [String] {
            switch self {
            case .codexSettingsAlone, .codexSettingsIsolated:
                return []
            case .onAlone:
                return ["--no-daemon", "-c", "sandbox_workspace_write.network_access=true"]
            case .offAlone:
                return ["--no-daemon", "-c", "sandbox_workspace_write.network_access=false"]
            case .onIsolated:
                return ["-c", "sandbox_workspace_write.network_access=true"]
            case .offIsolated:
                return ["-c", "sandbox_workspace_write.network_access=false"]
            }
        }
    }

    /// N2, SP1, SP3. Fails if CodexNetworkAccessPolicy.arguments emits
    /// anything for .codexSettings (an `=false` or a bare `--no-daemon`
    /// would change every launch argv, SP1), interpolates the enum name
    /// (`=on`) or an integer (`=1`), quotes the value (`="true"`), joins the
    /// pair into one element (`-c=...`), misspells the key, drops
    /// `--no-daemon` when no compaction segment carries it, or emits it when
    /// one already does. Each arm first permits the On pair without
    /// isolation, so an arguments that returns `[]` for everything cannot
    /// pass the Codex Settings arms.
    @Test(arguments: ArgumentsArm.allCases)
    func argumentsEmitTheExactPairOrNothing(arm: ArgumentsArm) {
        // Premise: the key literal is the one Codex reads, spelled
        // independently here (`sandbox_workspace_write` + `.` +
        // `network_access`).
        #expect(CodexNetworkAccessPolicy.configKey == "sandbox_workspace_write.network_access")

        #expect(CodexNetworkAccessPolicy.arguments(mode: .on, isolationAlreadyPresent: false)
            == ["--no-daemon", "-c", "sandbox_workspace_write.network_access=true"])
        #expect(CodexNetworkAccessPolicy.arguments(mode: arm.mode, isolationAlreadyPresent: arm.isolationAlreadyPresent)
            == arm.expected)
    }

    // MARK: - N3 combine past Codex's once-only --no-daemon

    nonisolated enum CombineArm: String, CaseIterable, Sendable {
        case compactionThenOn, compactionThenOff, compactionThenCodexSettings
        case noCompactionThenOn

        var tokenLimit: Int64? {
            switch self {
            case .compactionThenOn, .compactionThenOff, .compactionThenCodexSettings: return 3000
            case .noCompactionThenOn: return nil
            }
        }

        var mode: CodexNetworkAccessMode {
            switch self {
            case .compactionThenOn, .noCompactionThenOn: return .on
            case .compactionThenOff: return .off
            case .compactionThenCodexSettings: return .codexSettings
            }
        }

        /// Literals from rows N3 and N23: one `--no-daemon`, compaction
        /// triple first, network pair after it.
        var expected: [String] {
            switch self {
            case .compactionThenOn:
                return ["--no-daemon", "-c", "model_auto_compact_token_limit=3000",
                        "-c", "sandbox_workspace_write.network_access=true"]
            case .compactionThenOff:
                return ["--no-daemon", "-c", "model_auto_compact_token_limit=3000",
                        "-c", "sandbox_workspace_write.network_access=false"]
            case .compactionThenCodexSettings:
                return ["--no-daemon", "-c", "model_auto_compact_token_limit=3000"]
            case .noCompactionThenOn:
                return ["--no-daemon", "-c", "sandbox_workspace_write.network_access=true"]
            }
        }

        /// Codex exits 2 on a second `--no-daemon`; any explicit override
        /// needs exactly one.
        var expectedNoDaemonCount: Int { 1 }
    }

    /// N3, SP2 (policy arm; the spawn arm is N23 in B3). Composes the two
    /// segments the way attemptSpawn's plan says it will: compaction
    /// arguments, then network arguments with `isolationAlreadyPresent`
    /// taken from whether the compaction segment contains `--no-daemon`.
    /// Fails if CodexNetworkAccessPolicy.arguments ignores
    /// `isolationAlreadyPresent` and always prepends `--no-daemon` (count 2,
    /// which Codex refuses with exit 2), inverts it (the no-compaction arm
    /// loses its only `--no-daemon`), or drops the `-c` with isolation
    /// present. This does not prove attemptSpawn passes the flag; N23 does.
    @Test(arguments: CombineArm.allCases)
    func compactionAndNetworkSegmentsComposeWithOneNoDaemon(arm: CombineArm) throws {
        let compaction = try CodexAutoCompactionPolicy.arguments(tokenLimit: arm.tokenLimit)
        // Premise: the compaction segment is the shipped triple when a limit
        // is set and empty otherwise, so the isolation flag below takes both
        // values across the arms and the fixture can discriminate.
        if arm.tokenLimit != nil {
            try #require(compaction == ["--no-daemon", "-c", "model_auto_compact_token_limit=3000"])
        } else {
            try #require(compaction == [])
        }

        let network = CodexNetworkAccessPolicy.arguments(
            mode: arm.mode,
            isolationAlreadyPresent: compaction.contains("--no-daemon")
        )
        let combined = compaction + network
        #expect(combined == arm.expected)
        #expect(combined.filter { $0 == "--no-daemon" }.count == arm.expectedNoDaemonCount)
        // Paired positive for the count: the pair itself is present on the
        // explicit arms, so an arguments returning `[]` cannot satisfy the
        // count by emitting nothing.
        if arm.mode != .codexSettings {
            #expect(combined.contains { $0.hasPrefix("sandbox_workspace_write.network_access=") })
        } else {
            #expect(!combined.contains { $0.contains("sandbox_workspace_write") })
        }
    }

    // MARK: - N4 ownsSetting(rawCLI:rawKind:)

    nonisolated struct OwnerArm: Sendable, CustomTestStringConvertible {
        let cli: String?
        let kind: String?
        let owns: Bool
        var testDescription: String { "\(cli.debugDescription), \(kind.debugDescription) -> \(owns)" }
    }

    /// N4, D9, SP10. Literal truth table from row N4 plus trailing-junk
    /// arms. Fails if CodexNetworkAccessPolicy.ownsSetting trims or
    /// lowercases the cli (`"codex "`, `"CODEX"` and `"codex\n"` would be
    /// owned, though CLIKind's exact decoder degrades them to Claude and they
    /// launch Claude), accepts a prefix (`"codexX"`), accepts any non-Claude
    /// cli (`"shell"` would be owned), copies Claude's degrade-to-owner rule
    /// (`nil` and `""` would be owned), or trims or case-folds `kind`
    /// (`"terminal "`, `"Terminal"`). Each arm first permits the one owner,
    /// so an always-false cannot pass a refusal arm, and refuses `"CODEX"`,
    /// so an always-true cannot pass either.
    @Test(arguments: [
        OwnerArm(cli: "codex", kind: "terminal", owns: true),
        OwnerArm(cli: "CODEX", kind: "terminal", owns: false),
        OwnerArm(cli: "codex ", kind: "terminal", owns: false),
        OwnerArm(cli: " codex", kind: "terminal", owns: false),
        OwnerArm(cli: "codex\n", kind: "terminal", owns: false),
        OwnerArm(cli: "codexX", kind: "terminal", owns: false),
        OwnerArm(cli: "", kind: "terminal", owns: false),
        OwnerArm(cli: nil, kind: "terminal", owns: false),
        OwnerArm(cli: "claude", kind: "terminal", owns: false),
        OwnerArm(cli: "shell", kind: "terminal", owns: false),
        OwnerArm(cli: "codex", kind: "apiChat", owns: false),
        OwnerArm(cli: "codex", kind: "terminal ", owns: false),
        OwnerArm(cli: "codex", kind: "terminalx", owns: false),
        OwnerArm(cli: "codex", kind: "Terminal", owns: false),
        OwnerArm(cli: "codex", kind: nil, owns: false),
    ])
    func ownershipIsExactCodexTerminal(arm: OwnerArm) {
        #expect(CodexNetworkAccessPolicy.ownsSetting(rawCLI: "codex", rawKind: "terminal"))
        #expect(!CodexNetworkAccessPolicy.ownsSetting(rawCLI: "CODEX", rawKind: "terminal"))
        #expect(CodexNetworkAccessPolicy.ownsSetting(rawCLI: arm.cli, rawKind: arm.kind) == arm.owns)
    }

    // MARK: - N5 spawnRefusalReason(for:)

    nonisolated enum ExpectedRefusal: Sendable {
        case invalidPane, invalidDefault, readOnlyInvalid, readFailure
        /// Amendment 1 row A3.
        case readOnlyInvalidDefault
    }

    nonisolated struct RefusalArm: Sendable, CustomTestStringConvertible {
        let make: @Sendable () -> any Error
        let expected: ExpectedRefusal
        let label: String
        var testDescription: String { label }
    }

    /// N5, SP6. Literal texts from the plan's Signatures, held in the
    /// fixture. Fails if CodexNetworkAccessPolicy.spawnRefusalReason returns
    /// one text for every error, sends `.invalidDefaultValue` to the pane
    /// editor text (the remedy is Settings > Codex), sends `.readOnly` to the
    /// editor text (an editor that cannot save), maps `.persistenceFailed`,
    /// `.paneGone`, `.unsupportedPane`, `.staleTarget` or a foreign error to
    /// anything but the read-failure text, or matches by description:
    /// Claude's and Codex compaction's own `.invalidStoredValue` are other
    /// types and must give the read-failure text. Also fails if any of the
    /// constants' wording changes. Amendment 1 row A3 (finding 1): the
    /// `readOnlyInvalidDefault` arm fails if `spawnRefusalReason(for:)` has
    /// no case for `.readOnlyInvalidDefault` (today it falls to the
    /// read-failure text) or maps it to `readOnlyInvalidRefusal`, which names
    /// the pane's own setting instead of the default; the distinct count of
    /// five fails if the new text duplicates any other.
    @Test(arguments: [
        RefusalArm(make: { CodexNetworkAccessError.invalidStoredValue }, expected: .invalidPane, label: "invalidStoredValue"),
        RefusalArm(make: { CodexNetworkAccessError.invalidDefaultValue }, expected: .invalidDefault, label: "invalidDefaultValue"),
        RefusalArm(make: { CodexNetworkAccessError.readOnly }, expected: .readOnlyInvalid, label: "readOnly"),
        RefusalArm(make: { CodexNetworkAccessError.readOnlyInvalidDefault }, expected: .readOnlyInvalidDefault, label: "readOnlyInvalidDefault"),
        RefusalArm(make: { CodexNetworkAccessError.persistenceFailed }, expected: .readFailure, label: "persistenceFailed"),
        RefusalArm(make: { CodexNetworkAccessError.paneGone }, expected: .readFailure, label: "paneGone"),
        RefusalArm(make: { CodexNetworkAccessError.unsupportedPane }, expected: .readFailure, label: "unsupportedPane"),
        RefusalArm(make: { CodexNetworkAccessError.staleTarget }, expected: .readFailure, label: "staleTarget"),
        RefusalArm(make: { CocoaError(.fileReadUnknown) }, expected: .readFailure, label: "CocoaError"),
        RefusalArm(make: { ClaudeAutoCompactionError.invalidStoredValue }, expected: .readFailure, label: "Claude invalidStoredValue"),
        RefusalArm(make: { CodexAutoCompactionError.invalidStoredValue }, expected: .readFailure, label: "Codex compaction invalidStoredValue"),
    ])
    func spawnRefusalTextNamesAWorkingRemedy(arm: RefusalArm) {
        #expect(CodexNetworkAccessPolicy.invalidPaneSettingRefusal == F.invalidPaneSettingRefusal)
        #expect(CodexNetworkAccessPolicy.invalidDefaultRefusal == F.invalidDefaultRefusal)
        #expect(CodexNetworkAccessPolicy.readOnlyInvalidRefusal == F.readOnlyInvalidRefusal)
        #expect(CodexNetworkAccessPolicy.readFailureRefusal == F.readFailureRefusal)
        #expect(CodexNetworkAccessPolicy.readOnlyInvalidDefaultRefusal == F.readOnlyInvalidDefaultRefusal)
        // Premise: the five texts are distinct, so a wrong mapping cannot
        // compare equal by accident.
        #expect(Set([F.invalidPaneSettingRefusal, F.invalidDefaultRefusal,
                     F.readOnlyInvalidRefusal, F.readFailureRefusal,
                     F.readOnlyInvalidDefaultRefusal]).count == 5)

        let expected: String
        switch arm.expected {
        case .invalidPane: expected = F.invalidPaneSettingRefusal
        case .invalidDefault: expected = F.invalidDefaultRefusal
        case .readOnlyInvalid: expected = F.readOnlyInvalidRefusal
        case .readFailure: expected = F.readFailureRefusal
        case .readOnlyInvalidDefault: expected = F.readOnlyInvalidDefaultRefusal
        }
        #expect(CodexNetworkAccessPolicy.spawnRefusalReason(for: arm.make()) == expected)
    }
}
