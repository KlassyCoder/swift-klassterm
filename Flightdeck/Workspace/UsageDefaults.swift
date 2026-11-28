import AppKit
import Foundation

// Amendment 7 finding 9: the production defaults the usage feature wires,
// as named factories so each is tested and a scan can hold the wiring sites
// to them.

nonisolated extension CodexSessionTails {
    /// `<homeDirectory>/.codex/sessions`, or `<codexHome>/sessions` when
    /// `codexHome` is set (non-empty).
    static func defaultSessionsRoot(homeDirectory: String, codexHome: String?) -> URL {
        if let codexHome, !codexHome.isEmpty {
            return URL(fileURLWithPath: codexHome).appendingPathComponent("sessions", isDirectory: true)
        }
        return URL(fileURLWithPath: homeDirectory).appendingPathComponent(".codex/sessions", isDirectory: true)
    }
}

extension UsageMonitor {
    /// `NSWorkspace.shared.notificationCenter`, where the wake notification
    /// is posted.
    static var defaultWakeCenter: NotificationCenter {
        NSWorkspace.shared.notificationCenter
    }

    /// `NotificationCenter.default`, where app activation is posted.
    static var defaultActivationCenter: NotificationCenter {
        NotificationCenter.default
    }
}

nonisolated extension HookConfigWriter {
    /// Reads one settings scope's bytes (`try? Data(contentsOf:)`); `nil`
    /// when the file cannot be read.
    static func defaultScopeRead(_ path: String) -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath: path))
    }
}
