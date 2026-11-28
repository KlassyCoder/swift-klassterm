import AppKit
import Foundation
import GRDB
import os

/// Pane Actions slice 7: a named console font (family and point size) a
/// window, a project, or the whole app can use. Colours are out of scope
/// (row P17). Stored in its own `displayProfile` table, with assignments in
/// their own tables, so `ProjectRecord` and `WindowRecord` gain no property
/// (SP-X1: a new `ProjectRecord` column would break the v1 legacy import's
/// `Codable` insert against the v1 schema).
nonisolated struct DisplayProfileID: Hashable, Codable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// Same shape as `WindowID`'s: lowercase text, matching every other UUID
/// column.
nonisolated extension DisplayProfileID: DatabaseValueConvertible {
    var databaseValue: DatabaseValue {
        rawValue.uuidString.lowercased().databaseValue
    }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> DisplayProfileID? {
        guard let uuid = UUID.fromDatabaseValue(dbValue) else { return nil }
        return DisplayProfileID(uuid)
    }
}

nonisolated struct DisplayProfileRecord: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "displayProfile"

    /// Row P10 / SP-P4: the only point sizes a profile may hold.
    static let sizeRange: ClosedRange<Double> = 8...32

    let id: DisplayProfileID
    var name: String
    /// A PostScript font name, or `nil` for the system monospaced font.
    var fontName: String?
    var fontSize: Double
    var createdAt: Date

    init(id: DisplayProfileID = DisplayProfileID(), name: String, fontName: String?, fontSize: Double, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.fontName = fontName
        self.fontSize = fontSize
        self.createdAt = createdAt
    }

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .lowercaseString
    }
}

/// What a pane's font resolves to, and which level supplied it.
nonisolated struct ResolvedDisplayFont: Equatable, Sendable {
    let fontName: String?
    let size: Double
    let source: Source

    enum Source: Equatable, Sendable {
        case window, project, global, builtIn
    }

    /// Identical to the font every pane used before slice 7.
    static let builtIn = ResolvedDisplayFont(fontName: nil, size: 12, source: .builtIn)
}

nonisolated enum DisplayProfileResolver {
    /// Row P1 / SP-P1: window, then project, then global, then built-in.
    /// The size is clamped (row P10).
    static func resolve(window: DisplayProfileRecord?, project: DisplayProfileRecord?, global: DisplayProfileRecord?) -> ResolvedDisplayFont {
        if let window {
            return ResolvedDisplayFont(fontName: window.fontName, size: clampedSize(window.fontSize), source: .window)
        }
        if let project {
            return ResolvedDisplayFont(fontName: project.fontName, size: clampedSize(project.fontSize), source: .project)
        }
        if let global {
            return ResolvedDisplayFont(fontName: global.fontName, size: clampedSize(global.fontSize), source: .global)
        }
        return .builtIn
    }

    /// Row P10: a stored size outside 8...32 clamps into it; NaN becomes 12.
    static func clampedSize(_ size: Double) -> Double {
        guard !size.isNaN else { return ResolvedDisplayFont.builtIn.size }
        return min(max(size, DisplayProfileRecord.sizeRange.lowerBound), DisplayProfileRecord.sizeRange.upperBound)
    }

    /// Row P7: a font that is not installed falls back to the system
    /// monospaced font at the same size, and says so.
    @MainActor
    static func makeFont(_ resolved: ResolvedDisplayFont, lookup: (String, CGFloat) -> NSFont?) -> (font: NSFont, fellBack: Bool) {
        let size = CGFloat(clampedSize(resolved.size))
        let system = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        guard let name = resolved.fontName else { return (system, false) }
        guard let font = lookup(name, size) else {
            Log.store.notice("DisplayProfileResolver: font \(name, privacy: .public) is not installed; using the system monospaced font at \(Double(size), privacy: .public) pt")
            return (system, true)
        }
        return (font, false)
    }

    /// Row P12: whether a font is fixed-pitch (the editor flags one that
    /// is not).
    @MainActor
    static func isFixedPitch(_ font: NSFont) -> Bool {
        font.isFixedPitch || font.fontDescriptor.symbolicTraits.contains(.monoSpace)
    }
}
