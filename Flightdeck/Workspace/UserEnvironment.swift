import Foundation

/// One user-defined environment variable, resolved for a single spawn:
/// a name and its effective value (a secure value already read from the
/// secure store). Pane Actions slice 4.
///
/// Never log `value`. Logs carry names and scopes only (property SP-V10,
/// `EnvironmentLogScanTests`).
nonisolated struct EnvironmentEntry: Equatable, Sendable {
    let name: String
    let value: String

    init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    init(_ name: String, _ value: String) {
        self.init(name: name, value: value)
    }
}

/// Why a spawn could not assemble its user environment. Pane Actions
/// slice 4, rows V14/V15: a secure variable that cannot be read refuses the
/// spawn rather than launching without it (property SP-V5).
///
/// `Error` as well as `Equatable`: it is the failure type of the `Result`
/// `EnvironmentRegistry.resolvedEntries(forProject:)` and
/// `PaneSession.onNeedsUserEnvironment` return, and `Result` requires it.
nonisolated enum UserEnvironmentFailure: Error, Equatable, Sendable {
    case secureValueUnavailable(name: String, scope: String, status: String)
}

/// Pure validation and precedence for user-defined environment variables.
/// Pane Actions slice 4 (plan section 5.4).
nonisolated enum UserEnvironment {
    /// Name to the reason shown to the user when it is refused. Built from
    /// the plan's section 5.4 literal text, not derived from any other
    /// source (`ChildEnvironment`'s own entries are checked separately, at
    /// merge, in `ChildEnvironment.make`).
    static let reservedNames: [String: String] = {
        let nestedMarkerReason = "set by Claude Code or Codex inside their own children; passing it makes a pane think it is nested, and CLAUDE_CODE_CHILD_SESSION turns off transcript saving so the pane can never be resumed."
        let flightdeckSetsReason = "Flightdeck sets this for every pane."
        // Corrected at Pane Actions slice 4 review: slice 3 made "Flightdeck
        // sets this for every pane" false for SHELL specifically - only a
        // terminal pane gets it. The reservation stands; the reason shown is
        // the true one.
        let shellReason = "Flightdeck sets this to the login shell for terminal panes."
        let shellBookkeepingReason = "maintained by the shell itself."

        var result: [String: String] = [:]
        let nestedMarkerNames = [
            "CLAUDECODE", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_EXECPATH",
            "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDE_CODE_SESSION_ATTENDED",
            "CLAUDE_CODE_SESSION_ID", "CLAUDE_EFFORT", "CLAUDE_PID",
            "CODEX_CI", "CODEX_MANAGED_BY_NPM", "CODEX_MANAGED_PACKAGE_ROOT", "CODEX_SANDBOX",
            "CODEX_SANDBOX_NETWORK_DISABLED", "CODEX_SESSION_ID", "CODEX_THREAD_ID", "CODEX_VERSION",
        ]
        for name in nestedMarkerNames { result[name] = nestedMarkerReason }
        let flightdeckSetsNames = ["PATH", "TERM", "COLORTERM", "LANG", "HOME", "USER", "LOGNAME", "FLIGHTDECK_PANE_ID"]
        for name in flightdeckSetsNames { result[name] = flightdeckSetsReason }
        result["SHELL"] = shellReason
        let shellBookkeepingNames = ["PWD", "OLDPWD"]
        for name in shellBookkeepingNames { result[name] = shellBookkeepingReason }
        return result
    }()

    /// MCP Server Definitions (row R46, property SP-M19): name prefixes a
    /// user variable may not start with, to the reason shown. Reserved so a
    /// user variable can never shadow one of Flightdeck's own
    /// `FLIGHTDECK_MCP_SECRET_<n>` entries (property SP-M19).
    static let reservedPrefixes: [String: String] = [
        "FLIGHTDECK_MCP_": "reserved for Flightdeck's own MCP server secrets.",
    ]

    /// A single value's cap, in UTF-8 bytes.
    static let maxValueBytes = 32_768

    /// A pane's user variables' cap, in UTF-8 bytes of `NAME=value`.
    static let maxTotalBytes = 262_144

    enum Refusal: Equatable, Sendable {
        case invalidName
        case reserved(String)
        case valueContainsNUL
        case valueTooLarge(Int)
        case totalTooLarge(Int)
        case duplicateInScope
        /// The registry is read-only (R11): no edit is stored.
        case readOnly
        /// A store write (the database row, or the secure store item) failed;
        /// nothing was kept.
        case saveFailed(String)
    }

    /// `^[A-Za-z_][A-Za-z0-9_]*$`, checked scalar-by-scalar rather than
    /// through `NSRegularExpression` - a value can carry a NUL byte (row
    /// V7/V9), and this must reject it as cleanly as every other
    /// out-of-range scalar rather than routing it through a regex engine.
    static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        guard isValidNameStart(first) else { return false }
        for scalar in name.unicodeScalars.dropFirst() where !isValidNameContinuation(scalar) {
            return false
        }
        return true
    }

    private static func isValidNameStart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar)
    }

    private static func isValidNameContinuation(_ scalar: Unicode.Scalar) -> Bool {
        isValidNameStart(scalar) || ("0"..."9").contains(scalar)
    }

    /// The reserved reason for `name` - an exact match in `reservedNames`,
    /// or `name` starting with one of `reservedPrefixes` - or `nil` when it
    /// is not reserved at all.
    static func reservedReason(for name: String) -> String? {
        if let reason = reservedNames[name] { return reason }
        for (prefix, reason) in reservedPrefixes where name.hasPrefix(prefix) {
            return reason
        }
        return nil
    }

    static func validate(name: String, value: String, existingInScope: [String], currentTotalBytes: Int) -> Refusal? {
        guard isValidName(name) else { return .invalidName }
        if let reason = reservedReason(for: name) { return .reserved(reason) }
        if value.unicodeScalars.contains(where: { $0.value == 0 }) { return .valueContainsNUL }
        if value.utf8.count > maxValueBytes { return .valueTooLarge(maxValueBytes) }
        if existingInScope.contains(name) { return .duplicateInScope }
        let entryBytes = name.utf8.count + 1 + value.utf8.count
        if currentTotalBytes + entryBytes > maxTotalBytes {
            return .totalTooLarge(maxTotalBytes - currentTotalBytes)
        }
        return nil
    }

    /// Project wins over global; reserved and invalid names dropped; sorted
    /// by name.
    static func effective(global: [EnvironmentVariableRecord], project: [EnvironmentVariableRecord]) -> [EnvironmentVariableRecord] {
        var byName: [String: EnvironmentVariableRecord] = [:]
        for record in global where isValidName(record.name) && reservedReason(for: record.name) == nil {
            byName[record.name] = record
        }
        for record in project where isValidName(record.name) && reservedReason(for: record.name) == nil {
            byName[record.name] = record
        }
        return byName.values.sorted { $0.name < $1.name }
    }

    /// The warning Settings shows beside a name that is allowed but has a
    /// known consequence (row V29), or `nil`.
    static func warning(for name: String) -> String? {
        switch name {
        case "CLAUDE_CONFIG_DIR":
            return "Changing this may prevent existing Claude Code sessions from resuming."
        case "CODEX_HOME":
            return "Changing this may prevent existing Codex sessions from resuming."
        default:
            return nil
        }
    }
}
