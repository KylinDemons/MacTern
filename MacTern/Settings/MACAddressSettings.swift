import SwiftUI

struct MACAddressSettings: View {
    private let registryStore = MACVendorRegistryStore.shared

    var body: some View {
        Section("MAC Address Analysis") {
            LabeledContent("IEEE Registry Data") {
                VStack(alignment: .trailing, spacing: 4) {
                    if let snapshot = registryStore.snapshot {
                        if let downloadedAt = snapshot.downloadedAt {
                            Text("Last downloaded \(downloadedAt, format: .dateTime.year().month().day().hour().minute())")
                        } else {
                            Text("Built-in Snapshot")
                        }
                        Text("\(snapshot.registry.count, format: .number) prefixes")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if registryStore.isUnavailable {
                        Text("IEEE Registry Unavailable")
                    } else {
                        Text("Loading IEEE Registry")
                    }
                }
                .multilineTextAlignment(.trailing)
            }
            .task { _ = try? await registryStore.load() }

            HStack {
                Button("Update IEEE Registry", systemImage: "arrow.clockwise") {
                    Task { await registryStore.refresh() }
                }
                .disabled(registryStore.isUpdating)

                if registryStore.isUpdating {
                    Spacer()
                    ProgressView(value: Double(registryStore.downloadedTables),
                                 total: Double(MACVendorRegistry.Block.allCases.count))
                        .appAccentTint()
                        .controlSize(.small)
                        .frame(width: 72)
                        .accessibilityLabel("Updating IEEE Registry")
                }
            }

            if let error = registryStore.updateFailure {
                let message: LocalizedStringKey = registryStore.snapshot == nil ? "Could not update the IEEE registry."
                    : "Could not update the IEEE registry. The current data is still available."
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help(error)
            }
        }
    }
}
