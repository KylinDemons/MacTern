import SwiftUI

struct TerminalCursorSettings: View {
    @Bindable var preferences: AppPreferences
    @State private var showsBlinkTiming = false

    var body: some View {
        Section("Terminal Cursor") {
            Picker("Cursor Shape", selection: $preferences.terminalCursor.shape) {
                ForEach(TerminalCursorShape.allCases) { shape in
                    Text(shape.title).tag(shape)
                }
            }
            .pickerStyle(.segmented)
            .appAccentTint()

            Toggle("Cursor Shadow", isOn: $preferences.terminalCursor.effects.castsShadow)
                .disabled(preferences.terminalCursor.shape == .block)
            Toggle("Blink Cursor", isOn: $preferences.terminalCursor.blinks)

            HStack(spacing: 8) {
                Toggle("Smooth Blink", isOn: $preferences.terminalCursor.effects.smoothBlink)
                Spacer(minLength: 0)
                Button("Configure Blink…") { showsBlinkTiming = true }
                    .disabled(!preferences.terminalCursor.effects.smoothBlink)
                    .sheet(isPresented: $showsBlinkTiming) {
                        CursorBlinkSettings(timing: $preferences.terminalCursor.effects.blinkTiming)
                    }
            }
            .padding(.leading, 20)
            .disabled(!preferences.terminalCursor.blinks)

            Toggle("Animate Large Cursor Movements", isOn: $preferences.terminalCursor.effects.animatesLargeMoves)
                .disabled(preferences.terminalCursor.shape != .block)
            Toggle("Only in Interactive Apps", isOn: $preferences.terminalCursor.effects.largeMovesOnlyInInteractiveApps)
                .padding(.leading, 20)
                .disabled(preferences.terminalCursor.shape != .block || !preferences.terminalCursor.effects.animatesLargeMoves)
            Toggle("Smooth Typing Animation", isOn: $preferences.terminalCursor.effects.smoothTyping)
                .disabled(preferences.terminalCursor.shape == .block)
            Toggle("Hide Cursor When Unfocused", isOn: $preferences.terminalCursor.effects.hidesWhenUnfocused)
        }
        .toggleStyle(.checkbox)
    }
}

private struct CursorBlinkSettings: View {
    @Binding var timing: CursorBlinkTiming
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Blink Timing") {
                    duration("Fade In", $timing.fadeIn)
                    duration("Fade Out", $timing.fadeOut)
                    duration("Visible Hold", $timing.visible)
                    duration("Hidden Hold", $timing.hidden)
                    Picker("Easing", selection: $timing.easing) {
                        ForEach(CursorBlinkTiming.Easing.allCases, id: \.self) { easing in
                            Text(title(for: easing)).tag(easing)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Restore Defaults") { timing = CursorBlinkTiming() }
                Spacer()
                Button("Done") { dismiss() }
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 16)
        }
        .frame(width: 340, height: 338)
    }

    private func duration(_ title: LocalizedStringKey, _ value: Binding<Int>) -> some View {
        HStack(spacing: 6) {
            Text(title).accessibilityHidden(true)
            Spacer()
            Text("\(value.wrappedValue) ms")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Stepper(title, value: value, in: CursorBlinkTiming.durationRange, step: 50)
                .labelsHidden()
                .accessibilityValue(Text("\(value.wrappedValue) ms"))
        }
    }

    private func title(for easing: CursorBlinkTiming.Easing) -> LocalizedStringKey {
        switch easing {
        case .linear: "Linear"
        case .easeIn: "Ease In"
        case .easeOut: "Ease Out"
        case .easeInOut: "Ease In and Out"
        }
    }
}
