import Darwin
import Foundation

/// Pane Actions slice 3: the current user's login shell, read from the
/// password database (`pw_shell`, via `getpwuid_r`), never from `$SHELL`,
/// which a GUI app inherits from `launchd` rather than the user's login
/// (section 1.3's measurement: `pw_shell` and `$SHELL` happened to agree on
/// the developer's machine, but only one of them is the login shell).
nonisolated enum LoginShell {
    /// The password database's shell for `uid`, or `nil` if the lookup
    /// fails or the entry carries an empty shell. Thread-safe (`_r`),
    /// unlike `getpwuid`, which returns a pointer into shared static
    /// storage.
    ///
    /// Review finding (slice 3): `uid` makes the lookup testable against a
    /// user whose shell differs from `$SHELL` and from the test runner's
    /// own; production's one call site passes `getuid()`, the current
    /// process's real uid.
    nonisolated static func passwdShell(uid: uid_t = getuid()) -> String? {
        let sizeHint = sysconf(_SC_GETPW_R_SIZE_MAX)
        var bufferSize = sizeHint > 0 ? sizeHint : 4096

        // At most one retry: a buffer too small for the entry (`ERANGE`)
        // gets one chance at 4x the size before this gives up rather than
        // growing forever against a lookup that will never fit.
        for _ in 0..<2 {
            switch Self.lookup(uid: uid, bufferSize: bufferSize) {
            case .found(let shell):
                return shell
            case .bufferTooSmall:
                bufferSize *= 4
            }
        }
        return nil
    }

    private enum LookupResult {
        case found(String?)
        case bufferTooSmall
    }

    /// **Pointer lifetime.** The `getpwuid_r` call and the
    /// `String(cString:)` read of `entry.pw_shell` both happen inside the
    /// SAME `withUnsafeMutableBufferPointer` closure, because
    /// `entry.pw_shell` points INTO `buffer`'s storage - `getpwuid_r`
    /// writes the shell string there rather than allocating its own. The
    /// closure returns a plain `LookupResult` (a `String`, never a
    /// pointer), so nothing pointer-typed escapes this function.
    private static func lookup(uid: uid_t, bufferSize: Int) -> LookupResult {
        var buffer = [Int8](repeating: 0, count: bufferSize)
        var entry = passwd()
        var resultPointer: UnsafeMutablePointer<passwd>?

        return buffer.withUnsafeMutableBufferPointer { bufferPointer -> LookupResult in
            let code = getpwuid_r(uid, &entry, bufferPointer.baseAddress, bufferPointer.count, &resultPointer)
            if code == ERANGE {
                return .bufferTooSmall
            }
            guard code == 0, resultPointer != nil, let shellPointer = entry.pw_shell else {
                return .found(nil)
            }
            let shell = String(cString: shellPointer)
            return .found(shell.isEmpty ? nil : shell)
        }
    }
}
