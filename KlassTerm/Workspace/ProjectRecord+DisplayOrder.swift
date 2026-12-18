import Foundation

extension ProjectRecord {
    /// Display order for the New Pane sheet and the Projects window:
    /// `displayName` compared case-insensitively with digit runs as
    /// numbers in `locale` (the primary key
    /// `PaneWorkspace.railProjectChoices(for:)` uses),
    /// then `folderPath` the same way, then `folderPath` and `id` bytewise,
    /// so the result never depends on stored order. Never written back:
    /// `ProjectRegistry.projects` keeps its stored (`addedAt`, `id`) order.
    nonisolated static func displayOrdered(
        _ projects: [ProjectRecord],
        locale: Locale = .current
    ) -> [ProjectRecord] {
        let options: String.CompareOptions = [.caseInsensitive, .numeric]
        return projects.sorted { lhs, rhs in
            let byName = lhs.displayName.compare(rhs.displayName, options: options, locale: locale)
            if byName != .orderedSame { return byName == .orderedAscending }
            let byPath = lhs.folderPath.compare(rhs.folderPath, options: options, locale: locale)
            if byPath != .orderedSame { return byPath == .orderedAscending }
            if lhs.folderPath != rhs.folderPath { return lhs.folderPath < rhs.folderPath }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

extension ProjectRegistry {
    /// `projects` in `ProjectRecord.displayOrdered(_:)` order, for views.
    var projectsInDisplayOrder: [ProjectRecord] {
        ProjectRecord.displayOrdered(projects)
    }
}
