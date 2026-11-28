import SwiftUI

nonisolated struct WorkstreamPickerChoice: Identifiable, Equatable, Sendable {
    let id: WorkstreamID
    let label: String
}

/// Workstream Close and Project Manager, slice A: the ONE workstream picker
/// `ProjectChooserSheet`, `NewWorktreeSheet`, and MCP Settings render as a pop-up
/// (`.pickerStyle(.menu)`) rather than a segmented row.
///
/// Takes value choices and an optional selection binding, never a workspace.
/// Hosted callers adapt their clamped selection and existing empty-state hint;
/// Settings supplies all live choices and can retain a deleted selection.
struct WorkstreamPicker: View {
    let choices: [WorkstreamPickerChoice]
    @Binding var selection: WorkstreamID?
    let emptyMessage: String

    init(choices: [WorkstreamPickerChoice], selection: Binding<WorkstreamID?>, emptyMessage: String) {
        self.choices = choices
        _selection = selection
        self.emptyMessage = emptyMessage
    }

    init(workstreams: [WorkstreamRecord], selection: Binding<WorkstreamID?>, totalWorkstreamCount: Int) {
        self.init(
            choices: Self.choices(for: workstreams),
            selection: selection,
            emptyMessage: ProjectChooserSheet.workstreamPickerMessage(totalCount: totalWorkstreamCount)
        )
    }

    /// Preserve the established label disambiguation and supplied record order.
    static func choices(for workstreams: [WorkstreamRecord]) -> [WorkstreamPickerChoice] {
        let labels = Self.labels(for: workstreams)
        return zip(workstreams, labels).map { WorkstreamPickerChoice(id: $0.0.id, label: $0.1) }
    }

    /// Empty choices render the caller's hint instead of an empty pop-up.
    /// Hosted callers retain the Row A4/A5 copy owned by
    /// `ProjectChooserSheet.workstreamPickerMessage(totalCount:)`.
    var body: some View {
        if choices.isEmpty {
            Text(emptyMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack {
                Text("Workstream:")
                Picker("Workstream", selection: $selection) {
                    ForEach(choices) { choice in
                        Text(choice.label).tag(Optional(choice.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel("Workstream")
            }
        }
    }

    /// Match the rail's display-only suffix semantics in two input passes.
    /// Count equal String names by row position and keep each original spelling.
    static func labels(for workstreams: [WorkstreamRecord]) -> [String] {
        var totals: [String: Int] = [:]
        for workstream in workstreams {
            totals[workstream.name, default: 0] += 1
        }

        var occurrences: [String: Int] = [:]
        var labels: [String] = []
        labels.reserveCapacity(workstreams.count)
        for workstream in workstreams {
            occurrences[workstream.name, default: 0] += 1
            if totals[workstream.name, default: 0] > 1 {
                labels.append(workstream.name + " #\(occurrences[workstream.name, default: 0])")
            } else {
                labels.append(workstream.name)
            }
        }
        return labels
    }
}
