import AppKit
import SwiftUI

/// Pane Actions slice 7: Settings > Display Profiles. Create, rename,
/// delete and edit profiles (a fixed-pitch family or System Monospaced,
/// 8 to 32 pt), and choose the global profile. A project's own profile is
/// chosen in its Project Settings (Project Settings Modal, plan step 16).
/// Changes apply live to every hosted pane through the registry's change
/// hook.
///
/// Takes its registries as parameters, never a `PaneWorkspace` (the same
/// Rule 1 roster shape `EnvironmentSettingsView` follows).
struct DisplayProfileSettingsView: View {
    let profiles: DisplayProfileRegistry

    @Environment(\.openWindow) private var openWindow

    @State private var newName = ""
    @State private var message: String?

    /// The installed fixed-pitch families, by PostScript name of their
    /// regular face, plus `nil` for System Monospaced (which the font
    /// manager's fixed-pitch list does not include, plan section 1.4).
    private static let fontChoices: [String] = {
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        return names.sorted()
    }()

    var body: some View {
        Form {
            Section("Profiles") {
                if profiles.profiles.isEmpty {
                    Text("No display profiles yet. Every pane uses System Monospaced 12 pt.")
                        .foregroundStyle(.secondary)
                }
                ForEach(profiles.profiles) { profile in
                    ProfileEditorRow(profile: profile, fontChoices: Self.fontChoices, registry: profiles, message: $message)
                }
                HStack {
                    Text("New profile:")
                    TextField("", text: $newName)
                        .accessibilityLabel("New profile name")
                        .onSubmit(addProfile)
                    Button("Add", action: addProfile)
                        .disabled(profiles.isReadOnly)
                }
            }

            Section("Defaults") {
                Picker("Every pane", selection: Binding(
                    get: { profiles.snapshot.globalProfileID },
                    set: { report(profiles.setGlobal($0)) }
                )) {
                    Text("System Monospaced 12 pt").tag(DisplayProfileID?.none)
                    ForEach(profiles.profiles) { profile in
                        Text(profile.name).tag(Optional(profile.id))
                    }
                }
                .disabled(profiles.isReadOnly)

                Text("A project's own profile is set in its Project Settings, in the Projects window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Manage Projects\u{2026}") { openWindow(id: "projects") }
                Text("A window's own profile, chosen from the Aa menu in its header, beats this default.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if profiles.isReadOnly {
                Text("Display profiles are read-only because Flightdeck's database is read-only.")
                    .foregroundStyle(.secondary)
            }
            if let message {
                Text(message)
                    .foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
    }

    private func addProfile() {
        switch profiles.create(name: newName, fontName: nil, fontSize: 12) {
        case .success:
            newName = ""
            message = nil
        case .failure(let refusal):
            message = Self.text(for: refusal)
        }
    }

    private func report(_ refusal: DisplayProfileRegistry.Refusal?) {
        message = refusal.map(Self.text(for:))
    }

    static func text(for refusal: DisplayProfileRegistry.Refusal) -> String {
        switch refusal {
        case .readOnly: return "Display profiles cannot be changed while the database is read-only."
        case .emptyName: return "A display profile needs a name."
        case .saveFailed(let reason): return reason
        }
    }
}

/// One profile's editor: name, font, size, and delete. Flags a font that is
/// not installed (it falls back to System Monospaced at the same size, row
/// P7) or not fixed-pitch (row P12).
private struct ProfileEditorRow: View {
    let profile: DisplayProfileRecord
    let fontChoices: [String]
    let registry: DisplayProfileRegistry
    @Binding var message: String?

    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Name:")
                TextField("", text: $name)
                    .accessibilityLabel("Profile name")
                    .onSubmit { save(name: name) }
                Button("Delete", role: .destructive) {
                    message = registry.delete(id: profile.id).map(DisplayProfileSettingsView.text(for:))
                }
            }
            HStack {
                Picker("Font", selection: Binding(
                    get: { profile.fontName },
                    set: { save(fontName: $0) }
                )) {
                    Text("System Monospaced").tag(String?.none)
                    ForEach(fontChoices, id: \.self) { name in
                        Text(name).tag(Optional(name))
                    }
                    if let current = profile.fontName, !fontChoices.contains(current) {
                        Text(current + " (not installed)").tag(Optional(current))
                    }
                }
                Stepper(value: Binding(
                    get: { profile.fontSize },
                    set: { save(fontSize: $0) }
                ), in: DisplayProfileRecord.sizeRange, step: 1) {
                    Text("Size: \(Int(profile.fontSize)) pt")
                }
            }
            if let warning {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .disabled(registry.isReadOnly)
        .onAppear { name = profile.name }
    }

    private var warning: String? {
        guard let fontName = profile.fontName else { return nil }
        guard let font = NSFont(name: fontName, size: CGFloat(profile.fontSize)) else {
            return "\(fontName) is not installed; panes use System Monospaced at this size."
        }
        return DisplayProfileResolver.isFixedPitch(font) ? nil : "\(fontName) is not fixed-pitch; the terminal will look uneven."
    }

    private func save(name: String? = nil, fontName: String?? = nil, fontSize: Double? = nil) {
        var updated = profile
        if let name { updated.name = name }
        if let fontName { updated.fontName = fontName }
        if let fontSize { updated.fontSize = fontSize }
        message = registry.update(updated).map(DisplayProfileSettingsView.text(for:))
    }
}
