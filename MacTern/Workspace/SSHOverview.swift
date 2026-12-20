import SwiftUI

struct SSHOverview: View {
    let workspace: WorkspaceModel
    let connection: SSHWorkspaceConnection
    @State private var endpointEngine: ContainerEngine?

    private var details: HostDetails? { connection.details }
    private var linux: LinuxHostDetails? { details?.linux }
    private var platform: SSHPlatform { details?.remotePlatform ?? connection.capabilities?.platform ?? .unknown }
    private var showsLinuxDetails: Bool { platform == .linux }
    private var platformOverview: SSHPlatformOverview? { details?.platformOverview }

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
        let coreGroups: [String] = [
            platformOverview?.superCores.map { String(localized: "\($0) super cores") },
            platformOverview?.performanceCores.map { String(localized: "\($0) performance cores") },
            platformOverview?.efficiencyCores.map { String(localized: "\($0) efficiency cores") }
        ].compactMap { $0 }
        guard let cores = details?.logicalCores else { return details?.processor }
        let coreDescription = coreGroups.isEmpty
            ? String(localized: "\(cores) logical cores") : coreGroups.formatted(.list(type: .and))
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
            HostOverviewRow(title: "Mount Points", value: linux?.resources?.mountsAbsent == true ? HostInventory.none : nil)
        }
    }

    var body: some View {
        HostOverviewForm {
            Section {
                HostOverviewRow(title: "Host Name", value: details?.name)
                if showsLinuxDetails {
                    HostOverviewRow(title: "Host Type", value: linux?.virtualizationDescription)
                }
                if platform == .macOS {
                    macOverview
                }
                if connection.isConnected, let issue = connection.detailsIssue {
                    Label(issue, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                if let capabilities = connection.capabilities,
                   capabilities.reachableContainerEngines.isEmpty, !capabilities.containerEngines.isEmpty {
                    Menu("Configure Container Engine…") {
                        ForEach(ContainerEngine.allCases.filter(capabilities.containerEngines.contains)) { engine in
                            Button(engine.title) { endpointEngine = engine }
                        }
                    }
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
                        if connection.isConnected {
                            connection.refreshDetailsInBackground(using: workspace.ssh)
                        } else {
                            workspace.connectSSH(for: connection.host)
                        }
                    } label: {
                        if connection.isConnected {
                            Label {
                                Text("Refresh")
                            } icon: {
                                Group {
                                    if connection.isRefreshingDetails {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                    }
                                }
                                .frame(width: 12, height: 12)
                            }
                            .accessibilityLabel(connection.isRefreshingDetails ? Text("Checking available host features…") : Text("Refresh"))
                        } else {
                            Label("Connect to Host to Refresh", systemImage: "link")
                        }
                    }
                    .workspaceButtonStyle(prominent: !connection.hasRefreshedDetails)
                    .controlSize(.small)
                    .disabled(connection.status == .running || connection.isRefreshingDetails)
                    if connection.status != .idle {
                        Button("Connection Details") { workspace.showSSHDiagnostics(for: connection.host) }
                            .workspaceButtonStyle()
                            .controlSize(.small)
                    }
                    SSHCommandHelpButton(title: "Unable to Get Some Information?") {
                        SSHCommandHelpSheet(
                            title: "Unable to Get Some Information?",
                            groups: refreshCommandGroups,
                            note: "Check that the software packages containing the commands above are installed correctly on the target host."
                        )
                    }
                }
            }
            if platform != .macOS {
                nonMacOverview
            }
        }
        .sheet(item: $endpointEngine) { engine in
            if let capabilities = connection.capabilities {
                let host = connection.host
                let endpoint = ContainerWorkspaceModel.savedEndpoints(for: host.id)[engine.rawValue] ?? ""
                ContainerEndpointSheet(target: ContainerTarget(engine: engine, endpoint: endpoint, platform: capabilities.platform)) {
                    workspace.containerWorkspace(for: host, capabilities: capabilities).setEndpoint($0, for: engine)
                    connection.refreshDetailsInBackground(using: workspace.ssh)
                }
            }
        }
    }

    @ViewBuilder private var macOverview: some View {
        HostOverviewRow(title: "Model Identifier", value: platformOverview?.model)
        HostOverviewRow(title: "Operating System", value: details?.system)
        HostOverviewRow(title: "Architecture", value: details?.architecture)
        HostOverviewRow(title: "CPU", value: processorDescription)
        HostOverviewRow(title: "GPU", value: platformOverview.flatMap { list($0.gpus) })
        HostOverviewRow(title: "Physical Memory", value: platformOverview.flatMap { overview in
            overview.memory.map { capacity in
                let size = Int64(clamping: capacity).formatted(.byteCount(style: .memory))
                return overview.memoryType.map { "\(size) · \($0)" } ?? size
            }
        })
        HostOverviewRow(title: "Startup Disk", value: platformOverview?.startupDisk)
        HostOverviewRow(title: "System Integrity Protection", value: platformOverview?.sipEnabled.map {
            $0 ? String(localized: "Enabled") : String(localized: "Disabled")
        })
        HostOverviewRow(title: "Activation Lock Status", value: platformOverview?.activationLockEnabled.map {
            $0 ? String(localized: "Enabled") : String(localized: "Disabled")
        })
        HostOverviewRow(title: "Uptime", value: connection.uptime.map(MetricDisplay.uptime))
    }

    @ViewBuilder private var nonMacOverview: some View {
        Section("Hardware") {
            if platform == .windows {
                HostOverviewRow(title: "Device Model", value: platformOverview?.model)
            }
            HostOverviewRow(title: "Architecture", value: details?.architecture)
            HostOverviewRow(title: "CPU", value: processorDescription)
            if showsLinuxDetails {
                HostOverviewRow(title: "Physical Memory", value: linux?.memoryDescription)
                HostOverviewRow(title: "Motherboard", value: linux?.motherboardDescription)
                HostOverviewRow(title: "GPU", value: linux?.gpuDescription)
                HostOverviewRow(title: "Disks", value: linux?.diskDescription)
                mountPoints
            }
            if platform == .windows {
                HostOverviewRow(title: "Physical Memory", value: platformOverview?.memory.map(MetricDisplay.bytes))
                HostOverviewRow(title: "GPU", value: platformOverview.flatMap { list($0.gpus) })
                HostOverviewRow(title: "Disks", value: platformOverview.flatMap { list($0.disks) })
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
                HostOverviewRow(title: "SELinux Status", value: linux?.selinuxDescription)
                HostOverviewRow(title: "GPU Drivers", value: linux?.gpuDriversDescription)
                HostOverviewRow(title: "OpenGL", value: linux?.graphicsAPIs?.openGLDescription)
                HostOverviewRow(title: "Vulkan", value: linux?.graphicsAPIs?.vulkanDescription)
                HostOverviewRow(title: "OpenCL", value: linux?.graphicsAPIs?.openCLDescription)
                HostOverviewRow(title: "Desktop Environment", value: linux?.desktopEnvironmentDescription)
                HostOverviewRow(title: "Container Platforms", value: linux?.containerPlatformsDescription)
                HostOverviewRow(title: "Swap", value: linux?.swapDescription(used: connection.swapUsed))
            }
            if platform == .windows {
                HostOverviewRow(title: "System Drive", value: platformOverview?.startupDisk)
            }
            HostOverviewRow(title: "Uptime", value: connection.uptime.map(MetricDisplay.uptime))
        }
        if showsLinuxDetails {
            Section("Network Interfaces") {
                if let resources = linux?.resources, !resources.interfaces.isEmpty {
                    ForEach(resources.interfaces, id: \.overviewRowID) { interface in
                        NetworkInterfaceRow(interface: interface, addressesRead: resources.addressesRead == true)
                    }
                } else {
                    Text(verbatim: linux?.resources?.interfacesAbsent == true ? HostInventory.none : "-")
                        .foregroundStyle(.secondary)
                }
            }
        }
        if platform == .windows {
            Section("Network Interfaces") {
                HostOverviewRow(title: "Network Adapters", value: platformOverview.flatMap { list($0.interfaces) })
            }
        }
    }

    private func list(_ items: [String]) -> String? {
        items.isEmpty ? nil : items.joined(separator: "\n")
    }

    private var refreshCommandGroups: [(title: LocalizedStringResource, commands: String)] {
        let system: [(LocalizedStringResource, String)] = [("Basic System Information", "uname, getconf")]
        switch platform {
        case .macOS:
            return system + [
                ("Operating System and CPU", "sw_vers, sysctl"),
                ("Hardware", "system_profiler, plutil"),
                ("Startup Disk", "diskutil"),
                ("System Integrity Protection", "csrutil")
            ]
        case .windows:
            return [
                ("Basic System Information", "PowerShell, Get-ItemProperty"),
                ("Hardware", "Windows Registry, ComputerInfo"),
                ("Disks", "DriveInfo"),
                ("Network Interfaces", "NetworkInterface")
            ]
        case .linux:
            return system + [
                ("Host Type", "systemd-detect-virt"),
                ("CPU Topology", "lscpu"),
                ("Memory Type and Speed", "dmidecode"),
                ("GPU and Drivers", "lspci, nvidia-smi"),
                ("Mount Points", "df"),
                ("Secure Boot", "mokutil"),
                ("SELinux Status", "getenforce"),
                ("OpenGL", "glxinfo, eglinfo"),
                ("Vulkan", "vulkaninfo"),
                ("OpenCL", "clinfo"),
                ("Desktop Environment", "loginctl"),
                ("Container Platforms", "dockerd, podman, kubelet, kube-apiserver, k3s, rke2"),
                ("Network Interfaces", "ip"),
                ("Probe Timeout", "timeout")
            ]
        case .unknown:
            return system
        }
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
    let addressesRead: Bool

    @ScaledMetric(relativeTo: .body) private var nameWidth = 96.0

    private var name: some View {
        HostOverviewValueLine(value: interface.name, truncationMode: .middle)
            .font(.body.weight(.semibold))
    }

    private var addresses: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
            GridRow(alignment: .top) {
                Text("MAC Address").fixedSize(horizontal: true, vertical: false)
                addressLines(interface.macAddress.map { [$0] } ?? [], absenceConfirmed: interface.macAbsent == true)
            }
            GridRow(alignment: .top) {
                Text("IPv4 Address").fixedSize(horizontal: true, vertical: false)
                addressLines(interface.ipv4, absenceConfirmed: addressesRead)
            }
            GridRow(alignment: .top) {
                Text("IPv6 Address").fixedSize(horizontal: true, vertical: false)
                addressLines(interface.ipv6Addresses.map(\.description), absenceConfirmed: addressesRead)
            }
        }
    }

    private func addressLines(_ values: [String], absenceConfirmed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            let placeholder = absenceConfirmed ? HostInventory.none : "-"
            ForEach(values.isEmpty ? [placeholder] : values, id: \.self) { value in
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
