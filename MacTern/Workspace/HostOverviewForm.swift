import SwiftUI

struct HostOverviewForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form(content: content)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
    }
}

struct HostOverviewColumns<Content: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title)
                .fixedSize(horizontal: true, vertical: false)
            content()
                .frame(maxWidth: .infinity, alignment: .trailing)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
    }
}

struct HostOverviewRow: View {
    let title: LocalizedStringResource
    let value: String?
    var placeholderWidth: CGFloat? = nil

    private var displayedValue: String {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value != "—" else { return "-" }
        return value
    }

    var body: some View {
        HostOverviewColumns(title: title) {
            if let placeholderWidth {
                Capsule()
                    .fill(.quaternary)
                    .frame(width: placeholderWidth, height: 8)
                    .accessibilityHidden(true)
            } else {
                let lines = displayedValue.split(whereSeparator: \.isNewline)
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach(lines.indices, id: \.self) { index in
                        HostOverviewValueLine(value: String(lines[index]))
                    }
                }
            }
        }
    }
}

struct HostOverviewValueLine: View {
    let value: String
    var truncationMode: Text.TruncationMode = .tail
    var suffix: String? = nil

    private var text: some View {
        Text(verbatim: value)
            .lineLimit(1)
            .truncationMode(truncationMode)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                text.fixedSize(horizontal: true, vertical: false)
                text.help(Text(verbatim: value))
            }
            if let suffix {
                Text(verbatim: suffix)
                    .fixedSize()
            }
        }
        .textSelection(.enabled)
    }
}
