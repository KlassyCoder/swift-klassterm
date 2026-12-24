import Foundation

/// Decides what session flags a spawn passes, and is the ENTIRE enforcement
/// point for property P6 ("a pane never re-passes a used id to
/// `--session-id`"): `Mode.fresh` is constructible ONLY from a `nil` stored
/// session id, via `plan(kind:existingSessionID:)` below - there is no other
/// way to produce a `.fresh` case, so a caller cannot accidentally pass an
/// already-minted id to `--session-id` without going through this gate.
///
/// **F8 (P2 review): this is a STRUCTURAL claim, not prose.** `Mode.fresh`
/// carries a `MintToken` associated value whose initializer is `fileprivate`
/// to this file - nothing outside `CLILaunchPlan.swift` (including a
/// `@testable import KlassTerm` test target, which sees every `internal`
/// declaration but NOT a `fileprivate` one from another file) can construct
/// a `MintToken`, and therefore nothing outside this file can construct
/// `.fresh` at all, scripted id or not. `plan(kind:existingSessionID:)` is
/// the only call in the file that ever builds one.
///
/// **The memberwise initializer is deliberately INTERNAL and SYNTHESIZED**
/// (ruled 2026-09-19). Do not write an explicit `private init`, and do not
/// write an explicit `init` at all unless it is `internal`.
/// `ClaudeLaunchPlanTests` constructs a `.resume` plan directly, and a
/// `private init` would leave it no way to do so, since
/// `plan(kind:existingSessionID:)` is the only other constructor and it is
/// the thing under test. P6 is NOT weakened: an internal memberwise init on
/// this OUTER struct hands a caller no way to produce the inner `MintToken`,
/// so `CLILaunchPlan(kind: .codex, mode: .fresh(...))` is still
/// uncompilable from the test target. `.resume` was always freely
/// constructible and deliberately so.
///
/// **Why this distinction exists at all** (P2 plan section 0.1, verified
/// against the real Claude Code 2.1.226 on this machine, do not re-derive):
/// - `--session-id <uuid>` with an ALREADY-USED id fails hard
///   (`Error: Session ID <id> is already in use.`) from the SAME working
///   directory, and from a DIFFERENT directory silently creates a SECOND
///   transcript under the identical uuid, making every future `--resume`
///   of that id ambiguous. A minted id is therefore single-use for
///   `--session-id`.
/// - Plain `--resume <id>` continues the SAME session id (verified: the
///   `sessionId` field never changes across a resume, from any cwd) - so
///   the persisted id never goes stale across arbitrarily many relaunches,
///   and there is no re-persist window to get wrong.
///
/// Consequence: mint once (`.fresh`), then ALWAYS `--resume` afterward,
/// including a pane restart after its child exited normally (matrix row 18)
/// - never re-mint, never re-use `--session-id`.
///
/// **Codex inverts the minting half and leaves the resuming half alone**
/// (measured against codex-cli 0.155.0, 2026-09-19). There is no
/// `--session-id` and no session-name flag of any kind: Codex mints its own
/// id and only reports it afterward, through the `SessionStart` hook
/// payload (F11). So a `.codex` fresh plan carries NO id to persist, which
/// is what `sessionIDToPersistBeforeSpawn` returning `nil` means, and it is
/// why that property exists at all rather than the non-optional `sessionID`
/// this type used to expose. Resume is measured to preserve the id and
/// append to the same transcript exactly as Claude Code's does (F10), so
/// the persisted-id-never-goes-stale half carries over unchanged.
///
/// **Hermes mints like Claude, but the id names a title.** `hermes chat -c
/// <title> --create-if-missing` creates (or attaches to) the session with
/// that title; `hermes chat -c <title>` resumes it. The minted UUID is
/// persisted before spawn and `HermesSessionHandle.title(for:)` turns it
/// into the title, so a Hermes session id is never captured.
///
/// `nonisolated struct`: pure data, constructed and compared without any
/// actor hop.
nonisolated struct CLILaunchPlan: Equatable {
    /// F8: an empty, stateless marker whose initializer is `fileprivate` -
    /// see this type's own header comment for why that is what makes
    /// `Mode.fresh` structurally unconstructible outside this file.
    /// Trivially `Equatable` (Swift synthesizes an always-`true` `==` for a
    /// struct with zero stored properties), so it does not disturb `Mode`'s
    /// own synthesized conformance.
    ///
    /// `nonisolated`, explicit and not merely inherited from the enclosing
    /// declaration - matching this codebase's own convention
    /// (`PaneID`/`WorkstreamID`) of never relying on isolation propagation
    /// into a nested declaration under `SWIFT_DEFAULT_ACTOR_ISOLATION =
    /// MainActor`.
    nonisolated struct MintToken: Equatable {
        fileprivate init() {}
    }

    nonisolated enum Mode: Equatable {
        /// `.claude` carries a freshly minted id; `.codex` carries `nil`,
        /// because Codex mints its own and only reports it afterward (F11).
        case fresh(sessionID: UUID?, mintToken: MintToken)
        case resume(sessionID: UUID)
    }

    let kind: CLIKind
    let mode: Mode

    /// The arguments `attemptSpawn()` appends to the spawn request.
    ///
    /// `.claude` fresh: `["--session-id", <uuid>]`.
    /// `.claude` resume: `["--resume", <uuid>]`.
    /// `.codex` fresh: `[]`.
    /// `.codex` resume: `["resume", <uuid>]` - a SUBCOMMAND, not a flag, and
    /// every global option must precede it (F12: `codex exec resume <id>
    /// --sandbox read-only` fails with `unexpected argument`). The
    /// subcommand must therefore be the FIRST element this property
    /// contributes, since `attemptSpawn` builds the argv as
    /// `hookArguments + plan.arguments`.
    var arguments: [String] {
        switch (kind, mode) {
        case (.claude, .fresh(let sessionID, _)):
            // Unreachable with `nil` for `.claude`: `plan` always mints one,
            // and `.fresh` is unconstructible from outside this file.
            guard let sessionID else { return [] }
            return ["--session-id", sessionID.uuidString]
        case (.claude, .resume(let sessionID)):
            return ["--resume", sessionID.uuidString]
        case (.codex, .fresh):
            // No session flags at all: F11 measured no `--session-id` or
            // equivalent, and there is nothing to resume yet either.
            return []
        case (.codex, .resume(let sessionID)):
            // A SUBCOMMAND, not a flag - must be the first element this
            // property contributes, since `attemptSpawn` builds the argv as
            // `hookArguments + plan.arguments` and F12 measured that every
            // global option must precede `resume`.
            return ["resume", sessionID.uuidString]
        case (.hermes, .fresh(let sessionID, _)):
            // Unreachable with `nil`: `plan` always mints one for `.hermes`.
            guard let sessionID else { return [] }
            return ["chat", "-c", HermesSessionHandle.title(for: sessionID), "--create-if-missing"]
        case (.hermes, .resume(let sessionID)):
            // Never `--create-if-missing` on a resume: a renamed or deleted
            // session must miss, not silently open an empty conversation.
            return ["chat", "-c", HermesSessionHandle.title(for: sessionID)]
        case (.shell, _):
            // Row T2: a terminal pane always execs its login shell with
            // `-l`, regardless of `mode` (which `plan` always makes
            // `.fresh(nil, _)` for `.shell` - see below).
            return ["-l"]
        }
    }

    /// The id `attemptSpawn` must persist BEFORE spawning, or `nil` when
    /// there is none to persist - `nil` exactly for `.codex` + `.fresh`
    /// (row LP3). Replaces the non-optional `sessionID` this type used to
    /// expose, whose "always present, both cases" premise Codex falsifies.
    ///
    /// A pure projection of `mode`, deliberately: the CLI-specific decision
    /// lives in `plan(kind:existingSessionID:)`, which is the one place
    /// that knows a `.codex` fresh launch has no id at all.
    var sessionIDToPersistBeforeSpawn: UUID? {
        switch mode {
        case .fresh(let sessionID, _):
            return sessionID
        case .resume(let sessionID):
            return sessionID
        }
    }

    /// The ONLY way to construct a `Mode.fresh` case (`.resume` remains an
    /// ordinary, freely-constructible case - only `.fresh` is gated, since
    /// property P6 is specifically about never re-passing an already-minted
    /// id to `--session-id`). `existingSessionID == nil` is the ONLY path to
    /// `.fresh`; anything else - a previously minted id, a resume-failed id
    /// being retried - produces `.resume`, for BOTH CLIs. There is
    /// deliberately no separate "retry fresh with the same id" branch:
    /// property P6 depends on that non-existence, not on a runtime check
    /// that could later be relaxed.
    static func plan(kind: CLIKind, existingSessionID: UUID?) -> CLILaunchPlan {
        // Pane Actions slice 3, property SP-T1: a terminal pane never
        // mints, persists or resumes an id, so `.shell` never takes the
        // shared resume guard below - not even with a stale stored id
        // (row T12's downgrade-then-upgrade path).
        guard kind != .shell else {
            return CLILaunchPlan(kind: kind, mode: .fresh(sessionID: nil, mintToken: MintToken()))
        }
        if let existingSessionID {
            return CLILaunchPlan(kind: kind, mode: .resume(sessionID: existingSessionID))
        }
        switch kind {
        case .claude, .hermes:
            // Hermes mints like Claude, but the id names a Hermes session
            // title (`HermesSessionHandle`), not a Hermes session id.
            return CLILaunchPlan(kind: kind, mode: .fresh(sessionID: UUID(), mintToken: MintToken()))
        case .codex:
            // `nil`, not a minted id: Codex mints its own and only reports
            // it through `SessionStart` (F11), so there is nothing to carry
            // and nothing to persist yet. Minting one anyway is exactly row
            // LP3's defect: an id that names no conversation, written into
            // `claudeSessionId` where the partial unique index then
            // permanently shadows the real one once `SessionStart` arrives.
            return CLILaunchPlan(kind: kind, mode: .fresh(sessionID: nil, mintToken: MintToken()))
        case .shell:
            // Unreachable: handled by the guard above.
            return CLILaunchPlan(kind: kind, mode: .fresh(sessionID: nil, mintToken: MintToken()))
        }
    }
}
