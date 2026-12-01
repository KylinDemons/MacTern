import SwiftUI

struct SSHOverview: View {
    let workspace: WorkspaceModel
    let connection: SSHWorkspaceConnection

    private var details: HostDetails? { connection.details }
    private var linux: LinuxHostDetails? { details?.linux }
    private var showsLinuxDetails: Bool { details?.remoteKernel.map { $0 == "Linux" } ?? true }

    private var processorDescription: String? {
        guard let cores = details?.logicalCores else { return details?.processor }
        let coreDescription = String(localized: "\(cores) logical cores")
        guard let processor = details?.processor else { return coreDescription }
        return String(localized: "\(processor) (\(coreDescription))")
    }

    var body: some View {
        HostOverviewForm {
            Section {
                HostOverviewRow(title: "Host Name", value: details?.name)
                if showsLinuxDetails {
                    HostOverviewRow(title: "Host Type", value: linux?.virtualizationDescription)
                }
            } header: {
                HStack {
                    Text("Host Details")
                    Spacer(minLength: 8)
                    Button("Connect to Host to Refresh", systemImage: "link") {
                        workspace.connectSSH(for: connection.host, refresh: true)
                    }
                    .workspaceButtonStyle(prominent: true)
                    .controlSize(.small)
                    .disabled(connection.status == .running)
                    if connection.status != .idle {
                        Button("Connection Details") { workspace.showSSHDiagnostics(for: connection.host) }
                            .workspaceButtonStyle()
                            .controlSize(.small)
                    }
                }
            }
            Section("Hardware") {
                HostOverviewRow(title: "Architecture", value: details?.architecture)
                HostOverviewRow(title: "CPU", value: processorDescription)
                if showsLinuxDetails {
                    HostOverviewRow(title: "Physical Memory", value: linux?.memoryDescription)
                    HostOverviewRow(title: "Motherboard", value: linux?.motherboardDescription)
                    HostOverviewRow(title: "GPU", value: linux?.gpuDescription)
                    HostOverviewRow(title: "Disks", value: linux?.diskDescription)
                }
            }
            if showsLinuxDetails {
                Section("Firmware and Security") {
                    HostOverviewRow(title: "UEFI Firmware", value: linux?.firmwareDescription)
                    HostOverviewRow(title: "Secure Boot", value: linux?.secureBootDescription)
                    HostOverviewRow(title: "TPM", value: linux?.tpmDescription)
                    HostOverviewRow(title: "CPU Virtualization", value: linux?.virtualizationDetails?.cpuDescription)
                    HostOverviewRow(title: "Nested Virtualization", value: linux?.virtualizationDetails?.nestedDescription)
                    HostOverviewRow(title: "KVM Acceleration", value: linux?.virtualizationDetails?.kvmDescription)
                    HostOverviewRow(title: "IOMMU", value: linux?.virtualizationDetails?.iommuDescription)
                }
            }
            Section("System") {
                HostOverviewRow(title: "Operating System", value: details?.system)
                if showsLinuxDetails {
                    HostOverviewRow(title: "Linux Kernel", value: linux?.release)
                    HostOverviewRow(title: "Desktop Environment", value: linux?.desktopEnvironmentDescription)
                    HostOverviewRow(title: "Docker Engine", value: linux?.dockerEngineDescription)
                    HostOverviewRow(title: "Swap", value: linux?.swapDescription(used: connection.swapUsed))
                }
                HostOverviewRow(title: "Uptime", value: connection.uptime.map(MetricDisplay.uptime))
            }
        }
        .onDisappear(perform: connection.clearLiveDetails)
    }
}
