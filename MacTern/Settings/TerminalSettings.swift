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
            renderingPicker("Terminal Rendering", selection: $preferences.terminalRenderingMode)
            renderingPicker("X11 Window Rendering Mode", selection: $preferences.x11RenderingMode)
        } footer: {
            Text("Changes apply immediately. Automatic tries Metal first on Apple silicon and OpenGL first on Intel. MacTern uses software rendering if the selected GPU backends fail.")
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

    private func renderingPicker(_ title: LocalizedStringKey, selection: Binding<RenderingMode>) -> some View {
        Picker(title, selection: selection) {
            Text("Automatic (Recommended)").tag(RenderingMode.automatic)
            Text("GPU (Metal)").tag(RenderingMode.metal)
                .disabled(!GPUBackend.isMetalAvailable)
            Text("GPU (OpenGL)").tag(RenderingMode.openGL)
                .disabled(!OpenGLFrameView.isSupported)
            Text("CPU (Software Rendering)").tag(RenderingMode.software)
        }
        .pickerStyle(.menu)
    }
}
