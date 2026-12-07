import SwiftUI

struct SSHAlgorithmPicker: View {
    let category: SSHAlgorithmCategory
    let available: [String]
    @Binding var selected: [String]
    @State private var isPresented = false

    var body: some View {
        LabeledContent(category.title) {
            Button {
                isPresented.toggle()
            } label: {
                HStack(spacing: 6) {
                    if let first = selected.first {
                        Text(verbatim: first).lineLimit(1).truncationMode(.middle)
                        if selected.count > 1 { Text(verbatim: "+\(selected.count - 1)") }
                    } else {
                        Text("Follow SSH Configuration")
                    }
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .frame(maxWidth: 238)
            }
            .buttonStyle(.bordered)
            .disabled(available.isEmpty && selected.isEmpty)
            .accessibilityLabel(category.title)
            .accessibilityValue(selected.isEmpty ? String(localized: "Follow SSH Configuration") : selected.joined(separator: ", "))
            .popover(isPresented: $isPresented) { choices }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(category.title).font(.headline)
                Spacer()
                Button("Reset to Default") { selected = [] }.disabled(selected.isEmpty)
            }
            List {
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
            .listStyle(.inset)
            .font(.system(.body, design: .monospaced))
        }
        .padding(14)
        .frame(width: 440, height: 335)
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
