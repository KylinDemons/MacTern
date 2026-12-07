import SwiftUI

struct SSHAlgorithmPicker: View {
    let category: SSHAlgorithmCategory
    let available: [String]
    let usesLegacyPreset: Bool
    @Binding var selected: [String]
    @State private var isPresented = false
    @FocusState private var triggerFocused: Bool

    var body: some View {
        LabeledContent(category.title) {
            Button {
                // Keep focus at the trigger so dismissing the popover preserves the form's scroll position.
                triggerFocused = true
                isPresented.toggle()
            } label: {
                HStack(spacing: 6) {
                    if usesLegacyPreset {
                        Text("Legacy Device Algorithms")
                    } else if let first = selected.first {
                        Text(verbatim: first).lineLimit(1).truncationMode(.middle)
                        if selected.count > 1 { Text(verbatim: "+\(selected.count - 1)") }
                    } else {
                        Text("Use Defaults (Recommended)")
                    }
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .frame(maxWidth: 238)
            }
            .buttonStyle(.bordered)
            .focusable()
            .focused($triggerFocused)
            .disabled(!usesLegacyPreset && available.isEmpty && selected.isEmpty)
            .accessibilityLabel(category.title)
            .accessibilityValue(selectionDescription)
            .popover(isPresented: $isPresented) { choices }
        }
    }

    private var selectionDescription: String {
        if usesLegacyPreset { return String(localized: "Legacy Device Algorithms") }
        return selected.isEmpty ? String(localized: "Use Defaults (Recommended)") : selected.joined(separator: ", ")
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(category.title).font(.headline)
                Spacer()
                if !usesLegacyPreset {
                    Button("Reset to Default") { selected = [] }.disabled(selected.isEmpty)
                }
            }
            List {
                if usesLegacyPreset {
                    legacyChoices
                } else {
                    editableChoices
                }
            }
            .listStyle(.inset)
            .font(.system(.body, design: .monospaced))
        }
        .padding(14)
        .frame(width: 440, height: usesLegacyPreset ? min(335, 105 + CGFloat(selected.count) * 25) : 335)
    }

    @ViewBuilder
    private var legacyChoices: some View {
        if selected.isEmpty {
            Text("No supported legacy algorithms in this category.")
        } else {
            Section("Selected in Preference Order") {
                ForEach(selected, id: \.self) { name in
                    Label {
                        Text(verbatim: name)
                    } icon: {
                        Image(systemName: "checkmark.square.fill").foregroundStyle(Color.accentColor)
                    }
                    .accessibilityAddTraits(.isSelected)
                }
            }
        }
    }

    @ViewBuilder
    private var editableChoices: some View {
        if !selected.isEmpty {
            Section("Selected in Preference Order") {
                ForEach(Array(selected.enumerated()), id: \.element) { index, name in
                    HStack {
                        Toggle(isOn: binding(for: name)) { Text(verbatim: name) }
                        Spacer()
                        orderButton("Move up", image: "chevron.up", from: index, to: index - 1)
                        orderButton("Move down", image: "chevron.down", from: index, to: index + 1)
                    }
                }
            }
        }
        Section("Available Algorithms") {
            ForEach(available.filter { !selected.contains($0) }, id: \.self) { name in
                Toggle(isOn: binding(for: name)) { Text(verbatim: name) }
            }
        }
    }

    private func binding(for name: String) -> Binding<Bool> {
        Binding(get: { selected.contains(name) }, set: { enabled in
            if enabled { selected.append(name) }
            else { selected.removeAll { $0 == name } }
        })
    }

    private func orderButton(_ title: LocalizedStringKey, image: String, from: Int, to: Int) -> some View {
        Button(title, systemImage: image) {
            if selected.indices.contains(from), selected.indices.contains(to) { selected.swapAt(from, to) }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .disabled(!selected.indices.contains(to))
        .help(Text(title))
    }
}
