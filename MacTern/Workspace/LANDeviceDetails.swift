import AppKit
import SwiftUI

struct LANDeviceDetails: View {
    let host: LANScanner.Host
    let interface: LANScanInterface
    let assignedName: String?
    let manufacturer: String?
    let saveName: (String) -> Void
    let updateInfo: (LANDeviceInfo) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var customName: String
    @State private var macForWake = ""
    @State private var manualMAC = ""
    @State private var showsWake = false
    @State private var showsMACEditor = false
    @State private var showsSNMP = false
    @State private var community = ""
    @State private var tool: Tool?
    @State private var loading = false
    @State private var lookingUpVendor = false
    @State private var lookingUpSNMP = false
    @State private var notice: String?
    @State private var vendorTask: Task<Void, Never>?
    @State private var snmpTask: Task<Void, Never>?

    private enum Tool: Identifiable {
        case ports(String), subnet(String), macAddress(String)

        var id: String {
            switch self {
            case .ports(let address): "ports/\(address)"
            case .subnet(let address): "subnet/\(address)"
            case .macAddress(let address): "mac/\(address)"
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .ports: "Port Scan"
            case .subnet: "Subnet Calculator"
            case .macAddress: "MAC Address Analysis"
            }
        }
    }

    init(host: LANScanner.Host, interface: LANScanInterface, customName: String?, manufacturer: String?,
         saveName: @escaping (String) -> Void, updateInfo: @escaping (LANDeviceInfo) -> Void) {
        self.host = host
        self.interface = interface
        self.assignedName = customName
        self.manufacturer = manufacturer
        self.saveName = saveName
        self.updateInfo = updateInfo
        _customName = State(initialValue: customName ?? "")
    }

    private var title: String {
        LANDeviceDiscovery.text(customName) ?? host.info.name ?? host.address
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title).font(.title2.bold())
                    Text(verbatim: interface.label).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView().controlSize(.small).accessibilityLabel("Looking Up Device Details") }
                Button("Done") {
                    saveName(customName)
                    dismiss()
                }
                .appAccentTint()
                .keyboardShortcut(.defaultAction)
            }
            .padding(18)
            Divider()
            Form {
                actions
                device
                names
                services
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 620, height: 630)
        .task(id: host.info.upnp) {
            loading = true
            defer { loading = false }
            let details = await LANDeviceDiscovery.details(for: host, on: interface)
            if !Task.isCancelled { updateInfo(details) }
        }
        .onDisappear {
            vendorTask?.cancel()
            snmpTask?.cancel()
        }
        .onChange(of: assignedName) { oldValue, newValue in
            if LANDeviceDiscovery.text(customName) == oldValue { customName = newValue ?? "" }
        }
        .sheet(isPresented: $showsWake) { wakeForm }
        .sheet(isPresented: $showsMACEditor) { macForm }
        .sheet(isPresented: $showsSNMP) { snmpForm }
        .sheet(item: $tool) { tool in
            VStack(spacing: 0) {
                HStack {
                    Text(tool.title).font(.headline)
                    Spacer()
                    Button("Close") { self.tool = nil }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(16)
                Divider()
                switch tool {
                case .ports(let address): PortScanWorkspace(initialHost: address)
                case .subnet(let address): SubnetWorkspace(initialAddress: address)
                case .macAddress(let address): MACAddressWorkspace(initialAddress: address)
                }
            }
            .frame(width: 560, height: 480)
        }
        .alert("Device Details", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: notice ?? "")
        }
    }

    private var actions: some View {
        Section("Actions") {
            HStack {
                Button("Copy IP Address") { copy(host.address) }
                Button("Port Scan") { tool = .ports(host.address) }
                Button("Subnet Calculator") {
                    let address = interface.subnet.usableAddresses.contains(host.id)
                        ? "\(host.address)/\(interface.subnet.prefixLength)" : host.address
                    tool = .subnet(address)
                }
                if let mac = host.info.macAddress {
                    Button("MAC Address Analysis") { tool = .macAddress(mac) }
                }
            }
            if !host.info.ipv6.isEmpty {
                Menu("IPv6 Tools") {
                    ForEach(host.info.ipv6.sorted(), id: \.self) { address in
                        Menu(address) {
                            Button("Copy IP Address") { copy(address) }
                            Button("Port Scan") { tool = .ports(address) }
                            Button("Subnet Calculator") {
                                tool = .subnet(String(address.prefix(while: { $0 != "%" })))
                            }
                        }
                    }
                }
            }
            if interface.subnet.broadcastAddress != nil, interface.subnet.usableAddresses.contains(host.id),
               !host.evidence.contains(.local) {
                Button("Wake on LAN…", systemImage: "power") {
                    macForWake = host.info.macAddress ?? ""
                    showsWake = true
                }
            }
        }
    }

    private var device: some View {
        Section("Device") {
            value("IPv4 Address", host.address)
            value("IPv6 Addresses", host.info.ipv6.isEmpty ? nil : host.info.ipv6.sorted().joined(separator: "\n"))
            LabeledContent("MAC Address") {
                if let mac = host.info.macAddress {
                    Text(verbatim: mac).textSelection(.enabled)
                } else {
                    Button("Enter MAC Address…") {
                        manualMAC = ""
                        showsMACEditor = true
                    }
                }
            }
            LabeledContent("Manufacturer") {
                if let manufacturer {
                    Text(verbatim: manufacturer).textSelection(.enabled)
                } else if lookingUpVendor {
                    ProgressView().controlSize(.small)
                } else if let mac = host.info.macAddress.flatMap(MACAddress.init),
                          MACVendorRegistry.supportsLookup(for: mac) {
                    Button("Look Up MAC Vendor") { lookupVendor(mac) }
                } else {
                    Text(verbatim: "—").foregroundStyle(.secondary)
                }
            }
            LabeledContent("Ping Response") {
                if let latency = host.latency {
                    let milliseconds = Double(latency.components.seconds) * 1_000
                        + Double(latency.components.attoseconds) / 1e15
                    Text("\(milliseconds, format: .number.precision(.fractionLength(0...1))) ms")
                } else if host.evidence.contains(.local) {
                    Text("This Mac")
                } else {
                    Text("No Response").foregroundStyle(.secondary)
                }
            }
            value("Discovered By", LANScanner.Host.Evidence.allCases
                .filter { host.evidence.contains($0) }.map(\.label).joined(separator: ", "))
        }
    }

    private var names: some View {
        Section("Device Names") {
            TextField("Custom Name", text: $customName, prompt: Text("Optional"))
                .onSubmit { saveName(customName) }
                .onChange(of: customName) { saveName(customName) }
            value("mDNS Name", host.info.mdnsNames.isEmpty ? nil : host.info.mdnsNames.sorted().joined(separator: "\n"))
            value("DNS Name", host.info.dnsName)
            value("LLMNR Name", host.info.llmnrName)
            value("NetBIOS Name", host.info.netBIOSName)
            value("NetBIOS Workgroup", host.info.workgroup)
            LabeledContent("SNMP Name") {
                if lookingUpSNMP {
                    ProgressView().controlSize(.small)
                } else {
                    if let snmpName = host.info.snmpName { Text(verbatim: snmpName).textSelection(.enabled) }
                    Button("Query SNMP…") {
                        community = ""
                        showsSNMP = true
                    }
                }
            }
        }
    }

    private var services: some View {
        Section("Services") {
            if host.info.bonjour.isEmpty {
                value("Bonjour Services", nil)
            } else {
                LabeledContent("Bonjour Services") {
                    VStack(alignment: .trailing, spacing: 3) {
                        ForEach(bonjourServices, id: \.self) { service in
                            Text(verbatim: "\(service.name) · \(service.type) · \(service.port)")
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            if host.info.upnp.isEmpty {
                value("UPnP Services", nil)
            } else {
                LabeledContent("UPnP Services") {
                    VStack(alignment: .trailing, spacing: 3) {
                        ForEach(upnpServices, id: \.self) { service in
                            Link(service.server ?? service.location.absoluteString, destination: service.location)
                        }
                    }
                }
                if let name = host.info.upnpName { value("UPnP Device Name", name) }
                if let manufacturer = host.info.upnpManufacturer { value("UPnP Manufacturer", manufacturer) }
            }
            LabeledContent("Web Interface") {
                if webEndpoints.isEmpty {
                    Text(verbatim: "—").foregroundStyle(.secondary)
                } else {
                    ForEach(webEndpoints, id: \.self) { endpoint in
                        Link(endpoint.scheme?.uppercased() ?? endpoint.absoluteString, destination: endpoint)
                            .help(endpoint.absoluteString)
                    }
                }
            }
        }
    }

    private var bonjourServices: [LANDeviceInfo.BonjourService] {
        host.info.bonjour.sorted { ($0.type, $0.name, $0.port) < ($1.type, $1.name, $1.port) }
    }

    private var upnpServices: [LANDeviceInfo.UPnPService] {
        host.info.upnp.sorted { $0.location.absoluteString < $1.location.absoluteString }
    }

    private var webEndpoints: [URL] {
        var endpoints: Set<URL> = []
        for port in host.info.webPorts {
            if let url = webURL(scheme: port == 443 ? "https" : "http", port: port) { endpoints.insert(url) }
        }
        for service in host.info.bonjour {
            let type = service.type.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard ["_http._tcp", "_https._tcp"].contains(type), service.port != 0 else { continue }
            if let url = webURL(scheme: type == "_https._tcp" ? "https" : "http", port: service.port) { endpoints.insert(url) }
        }
        return endpoints.sorted { $0.absoluteString < $1.absoluteString }
    }

    private func webURL(scheme: String, port: UInt16) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host.address
        components.port = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? nil : Int(port)
        return components.url
    }

    private func value(_ label: LocalizedStringKey, _ value: String?) -> some View {
        LabeledContent(label) {
            if let value {
                Text(verbatim: value).multilineTextAlignment(.trailing).textSelection(.enabled)
            } else {
                Text(verbatim: "—").foregroundStyle(.secondary)
            }
        }
    }

    private var wakeForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Wake on LAN").font(.headline)
            TextField("MAC Address", text: $macForWake, prompt: Text(verbatim: "aa:bb:cc:dd:ee:ff"))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { showsWake = false }
                Button("Send Wake Packet") {
                    showsWake = false
                    do {
                        try LANDeviceDiscovery.wake(macForWake, on: interface)
                        notice = String(localized: "Wake packet sent.")
                    } catch {
                        notice = error.localizedDescription
                    }
                }
                .appAccentTint()
                .keyboardShortcut(.defaultAction)
                .disabled(LANDeviceDiscovery.validMAC(macForWake) == nil)
            }
        }
        .padding(20)
        .frame(width: 390)
    }

    private var macForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Enter MAC Address…").font(.headline)
            TextField("MAC Address", text: $manualMAC, prompt: Text(verbatim: "aa:bb:cc:dd:ee:ff"))
                .autocorrectionDisabled()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { showsMACEditor = false }
                Button("Save") {
                    var info = LANDeviceInfo()
                    info.macAddress = LANDeviceDiscovery.validMAC(manualMAC)
                    updateInfo(info)
                    showsMACEditor = false
                }
                .appAccentTint()
                .keyboardShortcut(.defaultAction)
                .disabled(LANDeviceDiscovery.validMAC(manualMAC) == nil)
            }
        }
        .padding(20)
        .frame(width: 390)
    }

    private var snmpForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Query SNMP").font(.headline)
            SecureField("SNMP v2c Community", text: $community)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { showsSNMP = false; community = "" }
                Button("Query") {
                    let credential = community
                    community = ""
                    showsSNMP = false
                    lookingUpSNMP = true
                    snmpTask = Task {
                        defer { lookingUpSNMP = false }
                        let value = await LANDeviceDiscovery.snmpName(for: host.id, community: credential, on: interface)
                        guard !Task.isCancelled else { return }
                        if let value {
                            var info = LANDeviceInfo()
                            info.snmpName = value
                            updateInfo(info)
                        } else {
                            notice = String(localized: "No SNMP name was returned.")
                        }
                    }
                }
                .appAccentTint()
                .keyboardShortcut(.defaultAction)
                .disabled(community.isEmpty || community.utf8.count > 64)
            }
        }
        .padding(20)
        .frame(width: 390)
    }

    private func lookupVendor(_ mac: MACAddress) {
        lookingUpVendor = true
        vendorTask = Task {
            defer { lookingUpVendor = false }
            do {
                let snapshot = try await MACVendorRegistryStore.shared.load()
                let name = snapshot.registry.registration(for: mac)?.organization
                guard !Task.isCancelled else { return }
                if let name {
                    var info = LANDeviceInfo()
                    info.manufacturer = name
                    updateInfo(info)
                } else {
                    notice = String(localized: "No registered vendor was found for this MAC address.")
                }
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
        }
    }

    private func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}
