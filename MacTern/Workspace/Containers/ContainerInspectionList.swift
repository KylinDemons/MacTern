import SwiftUI

struct ContainerInspectionList: View {
    let fields: [ContainerInspectionDocument.Field]

    var body: some View {
        if fields.isEmpty {
            ContentUnavailableView("No Configuration Items", systemImage: "list.bullet")
        } else {
            List(fields) { field in
                ContainerInspectionRow(field: field)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(Color(nsColor: .textBackgroundColor))
        }
    }
}

private struct ContainerInspectionRow: View {
    let field: ContainerInspectionDocument.Field
    @State private var isExpanded: Bool

    init(field: ContainerInspectionDocument.Field) {
        self.field = field
        _isExpanded = State(initialValue: field.initiallyExpanded)
    }

    var body: some View {
        switch field.value {
        case .collection(let children, _) where !children.isEmpty:
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(children) { child in
                    ContainerInspectionRow(field: child)
                }
            } label: {
                HStack {
                    title.fontWeight(.medium)
                    Spacer(minLength: 12)
                    Text("\(children.count) items")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        case .collection(_, let empty):
            property(Text(verbatim: empty), muted: true)
        case .null:
            property(Text(verbatim: "null"), muted: true)
        case .string(let value):
            property(Text(verbatim: value.isEmpty ? "\"\"" : value), muted: value.isEmpty)
        case .number(let value):
            property(Text(verbatim: value))
        case .boolean(let value):
            property(value ? Text("Yes") : Text("No"))
        }
    }

    private var title: Text {
        if let title = field.title { return Text(title) }
        switch field.name {
        case .key(let key): return Text(verbatim: key.isEmpty ? "\"\"" : key)
        case .item(let number): return Text("Item \(number)")
        }
    }

    private func property(_ value: Text, muted: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            title
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(width: 150, alignment: .leading)
            value
                .font(.callout.monospaced())
                .foregroundStyle(muted ? .secondary : .primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
