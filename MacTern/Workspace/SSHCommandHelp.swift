import SwiftUI

struct SSHCommandHelpButton<Sheet: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let sheet: () -> Sheet
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: "questionmark.circle")
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 17))
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(Text(title))
        .sheet(isPresented: $isPresented, content: sheet)
    }
}

struct SSHCommandHelpSheet: View {
    let title: LocalizedStringResource
    let groups: [(title: LocalizedStringResource, commands: String)]
    let note: LocalizedStringResource
    var width: CGFloat = 490
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                ForEach(groups.indices, id: \.self) { index in
                    let group = groups[index]
                    GridRow(alignment: .top) {
                        Text(group.title)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(verbatim: group.commands)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }

            Text(note)
                .bold()
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("OK") { dismiss() }
                    .workspaceButtonStyle(prominent: true)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: width)
    }
}
