import SwiftUI

/// Usage Threshold Preferences: the Settings tab that edits the usage
/// footer's warning and critical thresholds. Takes the settings store as a
/// value and reads no other app state.
///
/// Each stepper's range is computed from the other threshold, so an invalid
/// pair cannot be entered; the store's setters refuse one regardless.
struct UsageSettingsView: View {
    let settings: UsageThresholdSettings

    var body: some View {
        Form {
            Section("Usage Footer Bars") {
                Stepper(
                    value: Binding(
                        get: { settings.current.warning },
                        set: { _ = settings.setWarning($0) }
                    ),
                    in: settings.current.warningStepperRange,
                    step: 1
                ) {
                    HStack {
                        swatch(.warning)
                        Text(settings.current.warningText)
                    }
                }
                .accessibilityLabel("Warning threshold")
                .accessibilityValue(settings.current.warningAccessibilityValue)

                Stepper(
                    value: Binding(
                        get: { settings.current.critical },
                        set: { _ = settings.setCritical($0) }
                    ),
                    in: settings.current.criticalStepperRange,
                    step: 1
                ) {
                    HStack {
                        swatch(.critical)
                        Text(settings.current.criticalText)
                    }
                }
                .accessibilityLabel("Critical threshold")
                .accessibilityValue(settings.current.criticalAccessibilityValue)

                Text("Each footer bar is judged on the whole percent it shows. The warning threshold always stays below the critical threshold.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settings.storedValuesWereInvalid {
                    Text("Some saved thresholds could not be used, so defaults are in use in their place. Change a threshold or restore the defaults to replace them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button("Restore Defaults") {
                    settings.restoreDefaults()
                }
                .disabled(!settings.canRestoreDefaults)
            }
        }
        .formStyle(.grouped)
    }

    /// A small dot in the colour a bar at `level` is drawn in. Silent to
    /// VoiceOver; the stepper's label and value already say everything.
    private func swatch(_ level: UsageLevel) -> some View {
        Circle().fill(level.barColor)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}
