import SwiftUI

struct TerminalFontSettings: View {
    @Bindable var preferences: AppPreferences
    @State private var families: [TerminalFontFamily] = [.system]

    private var family: TerminalFontFamily {
        families.first { $0.id == preferences.terminalFont.family } ?? .system
    }

    var body: some View {
        Section("Terminal Font") {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    familyControl
                    faceControl
                    sizeControl
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 8) {
                    familyControl
                    HStack(spacing: 12) {
                        faceControl
                        Spacer(minLength: 0)
                        sizeControl
                    }
                }
            }
            .onAppear { families = [.system] + TerminalFontFamily.installedFamilies() }

            Toggle("Use Ligatures", isOn: $preferences.terminalFont.usesLigatures)
                .toggleStyle(.checkbox)
            Toggle("Antialiasing", isOn: $preferences.terminalFont.antialiasesText)
                .toggleStyle(.checkbox)
        }
    }

    private var familyControl: some View {
        let picker = Picker("Font Family", selection: Binding(
            get: { family.id },
            set: { id in
                guard let selected = families.first(where: { $0.id == id }) else { return }
                preferences.terminalFont.select(selected)
            }
        )) {
            ForEach(families) { family in
                Text(family.title).tag(family.id)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()

        return labeled("Font Family", picker)
    }

    private var faceControl: some View {
        let family = family
        let picker = Picker("Font Style", selection: Binding(
            get: { family.faces.first { $0.id == preferences.terminalFont.face }?.id ?? family.defaultFace.id },
            set: { id in
                guard let selected = family.faces.first(where: { $0.id == id }) else { return }
                preferences.terminalFont.select(selected, in: family)
            }
        )) {
            ForEach(family.faces) { face in
                Text(face.title).tag(face.id)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()

        return labeled("Font Style", picker)
    }

    private var sizeControl: some View {
        let editor = HStack(spacing: 4) {
            TextField("Font Size", value: $preferences.terminalFont.size, format: .number.grouping(.never))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .frame(width: 38)
            Stepper("Font Size", value: $preferences.terminalFont.size, in: TerminalFontPreferences.sizeRange)
                .labelsHidden()
        }

        return labeled("Font Size", editor).fixedSize()
    }

    private func labeled<Control: View>(_ title: LocalizedStringKey, _ control: Control) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .fixedSize()
                .accessibilityHidden(true)
            control
        }
    }
}
