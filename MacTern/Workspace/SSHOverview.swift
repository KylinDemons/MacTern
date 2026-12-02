import SwiftUI

struct SSHOverview: View {
    let workspace: WorkspaceModel
    let connection: SSHWorkspaceConnection
    @State private var showsRefreshHelp = false

    private var details: HostDetails? { connection.details }
    private var linux: LinuxHostDetails? { details?.linux }
    private var showsLinuxDetails: Bool { details?.remoteKernel.map { $0 == "Linux" } ?? true }

    private var processorDescription: String? {
        if showsLinuxDetails {
            let topology = linux?.resources?.cpuTopology
            guard let details, details.processor != nil || details.logicalCores != nil || topology != nil else { return nil }
            let sockets = topology?.sockets?.formatted() ?? "-"
            let cores = topology?.physicalCores?.formatted() ?? "-"
            let threads = details.logicalCores?.formatted() ?? "-"
            let nodes = topology?.numaNodes?.formatted() ?? "-"
            let layout = String(localized: "Sockets \(sockets) · Physical cores \(cores) · Logical cores \(threads) · NUMA nodes \(nodes)")
            return [details.processor, layout].compactMap { $0 }.joined(separator: "\n")
        }
        guard let cores = details?.logicalCores else { return details?.processor }
        let coreDescription = String(localized: "\(cores) logical cores")
        guard let processor = details?.processor else { return coreDescription }
        return String(localized: "\(processor) (\(coreDescription))")
    }

    private var collectedTime: String {
        guard let collectedAt = connection.collectedAt else { return "-" }
        let locale = Bundle.main.preferredLocalizations.first.map { Locale(identifier: $0) } ?? .current
        return collectedAt.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second().locale(locale))
    }

    @ViewBuilder
    private var mountPoints: some View {
        if let mounts = linux?.resources?.mounts, !mounts.isEmpty {
            HostOverviewColumns(title: "Mount Points") {
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach(mounts.indices, id: \.self) { index in
                        let mount = mounts[index]
                        HostOverviewValueLine(value: mount.path, truncationMode: .middle,
                                              suffix: " · \(mount.spaceDescription)")
                    }
                }
            }
        } else {
            HostOverviewRow(title: "Mount Points", value: nil)
        }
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
                    Text("Last Refreshed: \(collectedTime)")
                        .lineLimit(1)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(collectedTime)
                    Button {
                        workspace.connectSSH(for: connection.host, refresh: true)
                    } label: {
                        if connection.hasRefreshedDetails {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        } else {
                            Label("Connect to Host to Refresh", systemImage: "link")
                        }
                    }
                    .workspaceButtonStyle(prominent: !connection.hasRefreshedDetails)
                    .controlSize(.small)
                    .disabled(connection.status == .running)
                    if connection.status != .idle {
                        Button("Connection Details") { workspace.showSSHDiagnostics(for: connection.host) }
                            .workspaceButtonStyle()
                            .controlSize(.small)
                    }
                    Button {
                        showsRefreshHelp = true
                    } label: {
                        Label("Unable to Get Some Information?", systemImage: "questionmark.circle")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 17))
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Unable to Get Some Information?")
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
                    mountPoints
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
                    HostOverviewRow(title: "GPU Drivers", value: linux?.gpuDriversDescription)
                    HostOverviewRow(title: "OpenGL", value: linux?.graphicsAPIs?.openGLDescription)
                    HostOverviewRow(title: "Vulkan", value: linux?.graphicsAPIs?.vulkanDescription)
                    HostOverviewRow(title: "OpenCL", value: linux?.graphicsAPIs?.openCLDescription)
                    HostOverviewRow(title: "Desktop Environment", value: linux?.desktopEnvironmentDescription)
                    HostOverviewRow(title: "Container Platforms", value: linux?.containerPlatformsDescription)
                    HostOverviewRow(title: "Swap", value: linux?.swapDescription(used: connection.swapUsed))
                }
                HostOverviewRow(title: "Uptime", value: connection.uptime.map(MetricDisplay.uptime))
            }
            if showsLinuxDetails {
                Section("Network Interfaces") {
                    if let interfaces = linux?.resources?.interfaces, !interfaces.isEmpty {
                        ForEach(interfaces, id: \.overviewRowID) { NetworkInterfaceRow(interface: $0) }
                    } else {
                        Text(verbatim: "-")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .sheet(isPresented: $showsRefreshHelp) {
            SSHOverviewRefreshHelp(kernel: details?.remoteKernel)
        }
        .onDisappear(perform: connection.clearLiveDetails)
    }
}

private struct SSHOverviewRefreshHelp: View {
    let kernel: String?
    @Environment(\.dismiss) private var dismiss

    private var commandGroups: [(title: LocalizedStringResource, commands: String)] {
        let system: [(LocalizedStringResource, String)] = [("Basic System Information", "uname, getconf")]
        switch kernel {
        case "Darwin":
            return system + [("Operating System and CPU", "sw_vers, sysctl")]
        case "Linux", nil:
            return system + [
                ("Host Type", "systemd-detect-virt"),
                ("CPU Topology", "lscpu"),
                ("Memory Type and Speed", "dmidecode"),
                ("GPU and Drivers", "lspci, nvidia-smi"),
                ("Mount Points", "df"),
                ("Secure Boot", "mokutil"),
                ("OpenGL", "glxinfo, eglinfo"),
                ("Vulkan", "vulkaninfo"),
                ("OpenCL", "clinfo"),
                ("Desktop Environment", "loginctl"),
                ("Container Platforms", "dockerd, podman, kubelet, kube-apiserver, k3s, rke2"),
                ("Network Interfaces", "ip"),
                ("Probe Timeout", "timeout")
            ]
        default:
            return system
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Unable to Get Some Information?")
                .font(.headline)

            let groups = commandGroups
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

            Text("Check that the software packages containing the commands above are installed correctly on the target host.")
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
        .frame(width: 490)
    }
}

private extension LinuxNetworkInterface {
    var overviewRowID: String {
        // Replace the form row when a refresh changes the number of lines it needs.
        let addressLineCount = max(1, ipv4.count) + max(1, ipv6Addresses.count)
        return "\(id):\(addressLineCount)"
    }
}

private struct NetworkInterfaceRow: View {
    let interface: LinuxNetworkInterface

    @ScaledMetric(relativeTo: .body) private var nameWidth = 96.0

    private var name: some View {
        HostOverviewValueLine(value: interface.name, truncationMode: .middle)
            .font(.body.weight(.semibold))
    }

    private var addresses: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
            GridRow(alignment: .top) {
                Text("MAC Address").fixedSize(horizontal: true, vertical: false)
                addressLines(interface.macAddress.map { [$0] } ?? [])
            }
            GridRow(alignment: .top) {
                Text("IPv4 Address").fixedSize(horizontal: true, vertical: false)
                addressLines(interface.ipv4)
            }
            GridRow(alignment: .top) {
                Text("IPv6 Address").fixedSize(horizontal: true, vertical: false)
                addressLines(interface.ipv6Addresses.map(\.description))
            }
        }
    }

    private func addressLines(_ values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(values.isEmpty ? ["-"] : values, id: \.self) { value in
                HostOverviewValueLine(value: value, truncationMode: .middle)
            }
        }
        .foregroundStyle(.secondary)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            name.frame(width: nameWidth, alignment: .leading)
            addresses
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .fixedSize(horizontal: false, vertical: true)
    }
}
