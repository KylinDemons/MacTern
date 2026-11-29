import SwiftUI

struct LocalOverview: View {
    @State private var details: LocalHostDetails?

    var body: some View {
        Form {
            if let details {
                Section("Host Details") {
                    row("Host Name", details.host.name)
                    row("Model Identifier", details.model)
                    row("Operating System", details.host.system)
                    row("Architecture", details.host.architecture)
                    row("CPU", details.processorDescription)
                    row("GPU", details.gpuDescriptions.isEmpty ? nil : details.gpuDescriptions.formatted(.list(type: .and)))
                    row("Uptime", MetricDisplay.uptime(details.uptime))
                }
                Section("Memory") {
                    row("Physical Memory", memorySize(details.physicalMemory))
                    row("Swap", details.swap.map { swap in
                        String(localized: "\(memorySize(swap.xsu_used)) used · \(memorySize(swap.xsu_total)) allocated")
                    })
                }
                Section("Startup Disk") {
                    row("Volume Name", details.startupDisk?.volumeName)
                    row("Format", details.startupDisk?.volumeLocalizedFormatDescription)
                    row("Capacity", diskCapacity(details.startupDisk?.volumeTotalCapacity))
                    row("Available Space", diskCapacity(details.startupDisk?.volumeAvailableCapacity))
                }
            } else {
                ProgressView("Reading host details…").controlSize(.small)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task {
            let snapshot = await LocalHostDetails.read()
            if !Task.isCancelled { details = snapshot }
        }
    }

    private func row(_ title: LocalizedStringResource, _ value: String?) -> some View {
        LabeledContent {
            Text(value ?? "—").textSelection(.enabled)
        } label: {
            Text(title)
        }
    }

    private func memorySize(_ bytes: UInt64) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .memory))
    }

    private func diskCapacity(_ bytes: Int?) -> String? {
        guard let bytes, bytes >= 0 else { return nil }
        return MetricDisplay.bytes(UInt64(bytes))
    }
}
