import SwiftUI

struct HostOverviewForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form(content: content)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
    }
}

struct HostOverviewRow: View {
    let title: LocalizedStringResource
    let value: String?
    var placeholderWidth: CGFloat? = nil

    var body: some View {
        LabeledContent {
            if let placeholderWidth {
                Capsule()
                    .fill(.quaternary)
                    .frame(width: placeholderWidth, height: 8)
                    .accessibilityHidden(true)
            } else {
                Text(value ?? "—")
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
        } label: {
            Text(title)
        }
    }
}
