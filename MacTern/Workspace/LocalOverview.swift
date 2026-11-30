import SwiftUI

struct LocalOverview: View {
    @State private var details: LocalHostDetails?

    var body: some View {
        Form {
            Section {
                row("Host Name", placeholderWidth: 110) { $0.host.name }
                row("Model Identifier", placeholderWidth: 64) { $0.model }
                row("Operating System", placeholderWidth: 134) { $0.host.system }
                row("Architecture", placeholderWidth: 48) { $0.host.architecture }
                row("CPU", placeholderWidth: 150) { $0.processorDescription }
                row("GPU", placeholderWidth: 132) {
                    $0.gpuDescriptions.isEmpty ? nil : $0.gpuDescriptions.formatted(.list(type: .and))
                }
                row("Physical Memory", placeholderWidth: 98) {
                    qualified(Int64(clamping: $0.physicalMemory).formatted(.byteCount(style: .memory)),
                              with: $0.memoryType)
                }
                row("Startup Disk", placeholderWidth: 124) {
                    qualified($0.startupDisk?.volumeName, with: $0.startupDisk?.volumeLocalizedFormatDescription)
                }
                row("System Integrity Protection", placeholderWidth: 52) { $0.systemIntegrityProtection.title }
                row("Activation Lock Status", placeholderWidth: 52) { $0.activationLock.title }
                row("Nested Virtualization", placeholderWidth: 52) {
                    $0.supportsNestedVirtualization ? String(localized: "Supported") : String(localized: "Not Supported")
                }
                row("Uptime", placeholderWidth: 76) { MetricDisplay.uptime($0.uptime) }
            } header: {
                HStack {
                    Text("Host Details")
                    Spacer(minLength: 8)
                    if details == nil {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Reading host details…")
                            Text("Reading host details…")
                                .accessibilityHidden(true)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task {
            let snapshot = await LocalHostDetails.read()
            if !Task.isCancelled { details = snapshot }
        }
    }

    private func row(_ title: LocalizedStringResource, placeholderWidth: CGFloat,
                     value: (LocalHostDetails) -> String?) -> some View {
        LabeledContent {
            if let details {
                Text(value(details) ?? "—").textSelection(.enabled)
            } else {
                Capsule()
                    .fill(.quaternary)
                    .frame(width: placeholderWidth, height: 8)
                    .accessibilityHidden(true)
            }
        } label: {
            Text(title)
        }
    }

    private func qualified(_ value: String?, with detail: String?) -> String? {
        guard let value else { return detail }
        guard let detail else { return value }
        return String(localized: "\(value) (\(detail))")
    }
}
