import SwiftUI

struct TerminalSettings: View {
    @Bindable var preferences: AppPreferences

    var body: some View {
        Section {
            Picker("Character Encoding", selection: $preferences.terminalEncoding) {
                ForEach(TerminalEncoding.allCases, id: \.self) { encoding in
                    Text(encoding.title).tag(encoding)
                }
            }
            .pickerStyle(.menu)

            Picker("Report Terminal Type", selection: $preferences.terminalType) {
                ForEach(TerminalType.allCases, id: \.self) { type in
                    Text(type.name).tag(type)
                }
            }
            .pickerStyle(.menu)
        } footer: {
            Text("Changes apply to new and reconnected sessions.")
        }

        Section {
            LabeledContent("Scrollback Lines") {
                Group {
                    if preferences.terminalScrollback.usesAvailableMemory {
                        TextField("Scrollback Lines", text: .constant(String(localized: "Maximum")))
                            .disabled(true)
                    } else {
                        TextField("Scrollback Lines", value: $preferences.terminalScrollback.lines,
                                  format: .number.grouping(.never))
                    }
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .frame(width: 96)
            }
            Toggle("Based on Available Memory", isOn: $preferences.terminalScrollback.usesAvailableMemory)
                .toggleStyle(.checkbox)
            Toggle("Backspace Sends ^H", isOn: $preferences.terminalBackspaceSendsControlH)
                .toggleStyle(.checkbox)
        }

        TerminalThemeSettings(preferences: preferences)
        TerminalFontSettings(preferences: preferences)
        TerminalCursorSettings(preferences: preferences)
    }
}
