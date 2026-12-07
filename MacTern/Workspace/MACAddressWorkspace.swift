import AppKit
import SwiftUI

struct MACAddressWorkspace: View {
    private let registryStore = MACVendorRegistryStore.shared
    @State private var input: String

    init(initialAddress: String = "00:00:00:00:00:00") {
        _input = State(initialValue: initialAddress)
    }

    private var address: MACAddress? { MACAddress(input) }

    var body: some View {
        Form {
            Section("MAC Address") {
                HStack {
                    TextField("MAC Address", text: $input, prompt: Text(verbatim: "00:00:5E:00:53:01"))
                        .font(.system(.body, design: .monospaced))
                        .labelsHidden()
                        .autocorrectionDisabled()
                        .onSubmit {
                            if let address { input = address.formatted }
                        }
                    Button("Copy MAC Address", systemImage: "document.on.document") {
                        guard let address else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(address.formatted, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .help("Copy MAC Address")
                    .disabled(address == nil)
                }
                if let address {
                    HStack(spacing: 12) {
                        ForEach(Array(address.bytes.enumerated()), id: \.offset) { index, byte in
                            HStack(spacing: 4) {
                                Text(verbatim: String(format: "%02X", byte))
                                    .font(.system(.body, design: .monospaced))
                                    .accessibilityHidden(true)
                                Stepper("MAC byte \(index + 1)", onIncrement: {
                                    input = address.steppingByte(index, by: 1).formatted
                                }, onDecrement: {
                                    input = address.steppingByte(index, by: -1).formatted
                                })
                                .labelsHidden()
                                .accessibilityValue(Text(verbatim: String(format: "%02X", byte)))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text("Enter 12 hexadecimal digits. Colons, hyphens, and Cisco dotted notation are supported.")
                        .font(.callout)
                        .foregroundStyle(input.isEmpty ? Color.secondary : Color.red)
                }
            }

            if let address {
                analysis(for: address)
                if address.kind == .unicast, !address.isNull {
                    MACAssignmentEditor(key: address.storageKey)
                        .id(address)
                }
            }
        }
        .formStyle(.grouped)
        .scrollBounceBehavior(.basedOnSize)
        .task { _ = try? await registryStore.load() }
    }

    private func analysis(for address: MACAddress) -> some View {
        let registry = registryStore.snapshot?.registry
        let match = registry?.registration(for: address)
        let notApplicable = String(localized: "Not Applicable")
        let vendor = address.kind == .unicast ? match?.organization : nil
        let baseVendor = address.kind == .multicast ? match?.organization : nil
        let registryDescription = match.map { "\($0.block.rawValue) · \($0.prefix)" }
        let administration = address.isNull || address.kind == .broadcast ? notApplicable :
            (address.isLocal ? String(localized: "Locally Administered") : String(localized: "Universally Administered"))
        return Section("MAC Address Information") {
            row("Address Type", String(localized: address.kind.label))
            row("Administration", administration)
            row("SLAP Quadrant", address.slapQuadrant.map { String(localized: $0.label) } ?? notApplicable)
                .help("SLAP describes the address bits when the network uses the Structured Local Address Plan.")
            row("Known Use", address.knownUse.map { String(localized: $0) } ?? "—")
            row("Multicast Group", address.multicastMapping ?? (address.kind == .multicast ? "—" : notApplicable))
            row("IPv6 Link-Local (EUI-64)", address.linkLocalAddress ?? notApplicable)
                .help("Calculated from the MAC address. A device may use a different IPv6 link-local address.")
            row("Registered Organization", vendor ?? "—")
                .help("Organization listed for the matching IEEE prefix.")
            row("Base Vendor", baseVendor ?? "—")
                .help("For multicast addresses, the organization registered for the prefix with the group bit cleared.")
            LabeledContent("IEEE Registry") {
                if let registryDescription {
                    Text(verbatim: registryDescription).monospacedDigit().textSelection(.enabled)
                } else if !MACVendorRegistry.supportsLookup(for: address) {
                    Text("Not Applicable").foregroundStyle(.secondary)
                } else if registryStore.isUnavailable {
                    Text("IEEE Registry Unavailable").foregroundStyle(.secondary)
                } else if registry == nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading IEEE Registry")
                } else {
                    Text("No Matching Prefix").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ label: LocalizedStringResource, _ value: String) -> some View {
        LabeledContent {
            Text(verbatim: value)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
        } label: {
            Text(label)
        }
    }
}

private struct MACAssignmentEditor: View {
    let key: String
    private let assignments = LANDeviceAssignments.shared
    @State private var name: String
    @State private var vendor: String

    init(key: String) {
        self.key = key
        _name = State(initialValue: assignments.name(for: key) ?? "")
        _vendor = State(initialValue: assignments.vendor(for: key) ?? "")
    }

    var body: some View {
        let savedName = assignments.name(for: key) ?? ""
        let savedVendor = assignments.vendor(for: key) ?? ""
        Section("Custom Assignment") {
            TextField("Custom Name", text: $name, prompt: Text("Optional"))
                .onChange(of: savedName) { oldValue, newValue in
                    if name == oldValue { name = newValue }
                }
            TextField("Custom Vendor", text: $vendor, prompt: Text("Optional"))
                .onChange(of: savedVendor) { oldValue, newValue in
                    if vendor == oldValue { vendor = newValue }
                }
            HStack {
                Button("Save") {
                    if name != savedName { assignments.setName(name, for: key) }
                    if vendor != savedVendor { assignments.setVendor(vendor, for: key) }
                    name = assignments.name(for: key) ?? ""
                    vendor = assignments.vendor(for: key) ?? ""
                }
                .disabled(name == savedName && vendor == savedVendor)

                Button("Remove Assignment", role: .destructive) {
                    assignments.setName("", for: key)
                    assignments.setVendor("", for: key)
                    name = ""
                    vendor = ""
                }
                .disabled(savedName.isEmpty && savedVendor.isEmpty)
            }
        }
    }
}
