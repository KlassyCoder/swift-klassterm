import Foundation
import Security

/// The join key between a spawned pane and the hooks it fires - P3 plan
/// section 1.1's design decision. NOT the environment variable
/// (`FLIGHTDECK_PANE_ID`, advisory only, never read by the router) and NOT
/// the payload `session_id` (a corroborating cross-check, not the key): a
/// per-spawn token baked into the hook command's `args` inside the
/// per-pane `--settings` file. `--settings` is a per-invocation flag, not an
/// environment variable, so a nested `claude` launched inside a pane does
/// not inherit it and fires no Flightdeck hooks at all - the nested-session
/// hazard closes STRUCTURALLY. Being per-SPAWN (not per-pane) also means a
/// hook from a superseded generation is dropped by the same mechanism that
/// retires the token, mirroring `PaneSession.generation`.
///
/// **Loopback is not authentication** (plan section 1.4's honest limit,
/// falsifiability property P5's permanent gap): any local process running as
/// this uid can read the `0600` file this token is written into and forge a
/// request. This token defends against "a request arrived on the loopback
/// port that did not come from one of our own minted hook configs" - it does
/// NOT defend against another process on this machine reading that file.
/// Nothing in this codebase claims otherwise; do not let a reviewer read the
/// existence of a token as closing that gap.
///
/// 32 bytes from `SecRandomCopyBytes`, hex-encoded (64 hex characters) - the
/// plan's exact wire contract (`X-Flightdeck-Token: <64 hex chars>`).
/// `nonisolated`, `Hashable`, `Sendable`: pure data, compared as a dictionary
/// key (`AttentionCenter.tokens`) from both the main actor (registration/
/// retirement) and `HookListener`'s connection-handling code (validation)
/// before any main-actor hop.
nonisolated struct SpawnToken: Hashable, Sendable {
    let hex: String

    /// `SecRandomCopyBytes`, never `Int.random`/`UUID` - this token has to
    /// resist guessing, not just collision, even though the honest-limit
    /// comment above means guessing was never the weak point.
    static func mint() -> SpawnToken {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        // `SecRandomCopyBytes` failing at all is not a documented real-world
        // occurrence on macOS (no entropy-exhaustion mode exists the way it
        // once did on embedded platforms) - but silently falling back to a
        // weaker source would be worse than a loud, rare crash here, and
        // `errSecSuccess` is the only status this code path is designed to
        // handle. `precondition`, not `try!`/`fatalError` with a bespoke
        // message: this keeps the failure visible in a crash report with
        // the real OSStatus attached.
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return SpawnToken(hex: hex)
    }
}
