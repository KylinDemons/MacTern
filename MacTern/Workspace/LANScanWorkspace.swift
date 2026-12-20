import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LANScanWorkspace: View {
    private let assignments = LANDeviceAssignments.shared
    @State private var interfaces: [LANScanInterface] = []
    @State private var selectedID = ""
    @State private var cidr = ""
    @State private var search = ""
    @State private var scanTask: Task<Void, Never>?
    @State private var hosts: [UInt32: LANScanner.Host] = [:]
    @State private var selection: UInt32?
    @State private var device: DeviceSelection?
    @State private var checked = 0
    @State private var total = 0
    @State private var targets: [UInt32] = []
    @State private var stopped = false
    @State private var issue: String?
    @State private var csv: LANScanCSV?
    @State private var exporting = false

    private struct DeviceSelection: Identifiable {
        let id: UInt32
    }

    private var selectedInterface: LANScanInterface? { interfaces.first { $0.id == selectedID } }
    private var isScanning: Bool { scanTask != nil }
    private var sortedHosts: [LANScanner.Host] { hosts.values.sorted { $0.id < $1.id } }

    private var visibleHosts: [LANScanner.Host] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sortedHosts }
        return sortedHosts.filter { host in
            let info = host.info
            let fields = [deviceName(host), host.address, info.macAddress, manufacturer(for: host), info.dnsName, info.netBIOSName,
                          info.llmnrName, info.workgroup, info.snmpName, info.upnpName, info.upnpManufacturer].compactMap { $0 }
            return (fields + info.ipv6 + info.mdnsNames + host.evidence.map(\.label) + info.bonjour.map(\.name))
                .contains { $0.localizedStandardContains(query) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if total > 0 {
                resultsBar
                Divider()
                results
                Divider()
                status
            } else {
                ContentUnavailableView {
                    Label {
                        Text("LAN Scan")
                    } icon: {
                        Image(systemName: WorkspaceSection.lanScanner.icon)
                            .font(.system(size: 56))
                            .foregroundStyle(.appAccent)
                    }
                } description: {
                    Text("Choose a network interface and an IPv4 subnet to discover hosts.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear(perform: refreshInterfaces)
        .onChange(of: cidr) { clearResults() }
        .onDisappear { scanTask?.cancel() }
        .sheet(item: $device) { item in
            if let host = hosts[item.id], let interface = selectedInterface {
                LANDeviceDetails(host: host, interface: interface, customName: alias(for: host),
                                 manufacturer: manufacturer(for: host),
                                 saveName: { saveName($0, for: host) },
                                 updateInfo: { hosts[item.id]?.info.merge($0) })
            }
        }
        .fileExporter(isPresented: $exporting, document: csv, contentType: .commaSeparatedText,
                      defaultFilename: "MacTern-LAN") { result in
            csv = nil
            if case .failure(let error) = result { issue = error.localizedDescription }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Form {
                LabeledContent("Network Interface") {
                    HStack(spacing: 8) {
                        if interfaces.isEmpty {
                            Text("No active IPv4 interface")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Network Interface", selection: Binding(get: { selectedID }, set: selectInterface)) {
                                ForEach(interfaces) { interface in
                                    Text(verbatim: interface.label).tag(interface.id)
                                }
                            }
                            .labelsHidden()
                        }
                        Button("Refresh network interfaces", systemImage: "arrow.clockwise", action: refreshInterfaces)
                            .labelStyle(.iconOnly)
                            .fixedSize()
                            .help(Text("Refresh network interfaces"))
                    }
                }
                TextField("IPv4 Subnet", text: $cidr, prompt: Text(verbatim: "192.168.1.0/24"))
            }
            .formStyle(.columns)
            .disabled(isScanning)
            .onSubmit(startScan)

            if isScanning {
                Button("Stop Scan") { scanTask?.cancel() }
                    .keyboardShortcut(.cancelAction)
            } else {
                Button("Scan", action: startScan)
                    .buttonStyle(.borderedProminent)
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedInterface == nil)
            }

            if let issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var resultsBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search Devices", text: $search)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !search.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { search = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            Spacer()
            Button("Device Details", systemImage: "info.circle") {
                if let selection { device = DeviceSelection(id: selection) }
            }
            .disabled(selection == nil || !visibleHosts.contains { $0.id == selection })
            Button("Export CSV…", systemImage: "square.and.arrow.up") { exportHosts() }
                .disabled(hosts.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var results: some View {
        Table(visibleHosts, selection: $selection) {
            TableColumn("Device Name") { host in
                HStack(spacing: 6) {
                    if host.id == selectedInterface?.gateway {
                        Image(systemName: "wifi.router").foregroundStyle(.secondary).help(Text("Default Gateway"))
                    }
                    Text(verbatim: deviceName(host) ?? "—")
                }
            }
            .width(min: 115, ideal: 180)
            TableColumn("IPv4 Address") { host in
                Text(verbatim: host.address).monospacedDigit()
            }
            .width(min: 100, ideal: 130)
            TableColumn("MAC Address") { host in
                Text(verbatim: host.info.macAddress ?? "—").monospacedDigit()
            }
            .width(min: 124, ideal: 145)
            TableColumn("Manufacturer") { host in
                Text(verbatim: manufacturer(for: host) ?? "—")
            }
            .width(min: 100, ideal: 135)
            TableColumn("Discovered By") { host in
                Text(verbatim: evidence(host)).foregroundStyle(.secondary)
            }
            .width(min: 100, ideal: 135)
        }
        .alternatingRowBackgrounds(.disabled)
        .workspaceScrollContentBackground()
        .contextMenu(forSelectionType: UInt32.self) { ids in
            if let id = ids.first, let host = hosts[id] {
                Button("Device Details") { device = DeviceSelection(id: id) }
                Button("Copy IP Address") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(host.address, forType: .string) }
            }
        } primaryAction: { ids in
            if let id = ids.first { device = DeviceSelection(id: id) }
        }
        .overlay {
            if !isScanning, !stopped, issue == nil, hosts.isEmpty {
                ContentUnavailableView("No Hosts Found", systemImage: WorkspaceSection.lanScanner.icon)
            } else if !search.isEmpty, visibleHosts.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
    }

    private var status: some View {
        VStack(spacing: 6) {
            if isScanning {
                ProgressView(value: Double(checked), total: Double(total))
                    .appAccentTint()
                    .accessibilityLabel("Scan Progress")
            }
            HStack {
                if stopped { Text("Scan Stopped") }
                Text("Checked \(checked) of \(total) addresses")
                if isScanning, targets.indices.contains(checked) {
                    Text("Batch starts at \(IPv4Subnet.formatAddress(targets[checked]))")
                }
                Spacer()
                Text("Hosts found: \(hosts.count)")
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func alias(for host: LANScanner.Host) -> String? {
        if let mac = host.info.macAddress, let saved = assignments.name(for: mac) { return saved }
        guard let interface = selectedInterface else { return nil }
        return assignments.name(for: "\(interface.name)/\(interface.subnet.cidr)/\(host.address)")
    }

    private func deviceName(_ host: LANScanner.Host) -> String? {
        alias(for: host) ?? host.info.name ?? (host.id == selectedInterface?.gateway ? String(localized: "Default Gateway") : nil)
    }

    private func saveName(_ value: String, for host: LANScanner.Host) {
        guard let interface = selectedInterface else { return }
        let locationKey = "\(interface.name)/\(interface.subnet.cidr)/\(host.address)"
        if let mac = host.info.macAddress {
            assignments.setName(value, for: mac, replacing: locationKey)
        } else {
            assignments.setName(value, for: locationKey)
        }
    }

    private func manufacturer(for host: LANScanner.Host) -> String? {
        guard let mac = host.info.macAddress else { return host.info.manufacturer }
        if let customVendor = assignments.vendor(for: mac) { return customVendor }
        guard host.info.manufacturer != nil, let address = MACAddress(mac),
              let registry = MACVendorRegistryStore.shared.snapshot?.registry else { return host.info.manufacturer }
        // A vendor already looked up for this device follows the current registry.
        return registry.registration(for: address)?.organization
    }

    private func evidence(_ host: LANScanner.Host) -> String {
        LANScanner.Host.Evidence.allCases.filter { host.evidence.contains($0) }.map(\.label).joined(separator: ", ")
    }

    private func exportHosts() {
        let columns = ["Name", "IPv4", "IPv6", "MAC", "Manufacturer", "Discovery", "mDNS", "DNS", "LLMNR",
                       "NetBIOS", "Workgroup", "SNMP", "Bonjour", "UPnP", "UPnP Device Name", "UPnP Manufacturer"]
        let rows = sortedHosts.map { host in
            [deviceName(host) ?? "", host.address, host.info.ipv6.sorted().joined(separator: " "),
             host.info.macAddress ?? "", manufacturer(for: host) ?? "", evidence(host),
             host.info.mdnsNames.sorted().joined(separator: " "), host.info.dnsName ?? "", host.info.llmnrName ?? "",
             host.info.netBIOSName ?? "", host.info.workgroup ?? "", host.info.snmpName ?? "",
             host.info.bonjour.map(\.type).sorted().joined(separator: " "),
             host.info.upnp.map { $0.location.absoluteString }.sorted().joined(separator: " "),
             host.info.upnpName ?? "", host.info.upnpManufacturer ?? ""]
        }
        csv = LANScanCSV(rows: [columns] + rows)
        exporting = true
    }

    private func refreshInterfaces() {
        let previousDefault = selectedInterface?.subnet.cidr
        interfaces = LANScanInterface.read()
        if let selectedInterface {
            if cidr == previousDefault { cidr = selectedInterface.subnet.cidr }
        } else {
            selectInterface(interfaces.first?.id ?? "")
        }
    }

    private func selectInterface(_ id: String) {
        selectedID = id
        cidr = selectedInterface?.subnet.cidr ?? ""
        clearResults()
    }

    private func clearResults() {
        guard !isScanning else { return }
        hosts = [:]
        selection = nil
        checked = 0
        total = 0
        targets = []
        stopped = false
        issue = nil
    }

    private func merge(_ found: [LANScanner.Host]) {
        for host in found {
            hosts[host.id, default: LANScanner.Host(id: host.id)].merge(host)
        }
    }

    private func startScan() {
        guard !isScanning, let selectedInterface else { return }
        clearResults()
        do {
            let request = try LANScanRequest(interface: selectedInterface, cidr: cidr)
            total = request.targets.count
            targets = request.targets
            scanTask = Task {
                defer { scanTask = nil }
                let announcements = Task {
                    let found = await LANDeviceDiscovery.advertisedHosts(request)
                    if !Task.isCancelled { merge(found) }
                }
                defer { announcements.cancel() }
                do {
                    try await withTaskCancellationHandler {
                        try await LANScanner.scan(request) { completed, discovered in
                            checked = completed
                            merge(discovered)
                        }
                        await announcements.value
                        try Task.checkCancellation()
                    } onCancel: {
                        announcements.cancel()
                    }
                } catch is CancellationError {
                    stopped = true
                } catch {
                    issue = error.localizedDescription
                }
            }
        } catch {
            issue = error.localizedDescription
        }
    }
}

private struct LANScanCSV: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]

    private let contents: Data

    init(rows: [[String]]) {
        let lines = rows.map { row in row.map(Self.field).joined(separator: ",") }
        contents = Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    init(configuration: ReadConfiguration) throws {
        contents = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: contents)
    }

    private static func field(_ value: String) -> String {
        let start = value.trimmingCharacters(in: .whitespacesAndNewlines).first
        let prefix = start.map { "=+-@".contains($0) } == true ? "'" : ""
        return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
