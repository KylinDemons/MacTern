import AppKit
import SwiftUI

struct SubnetWorkspace: View {
    private enum Mode {
        case calculator, ula
    }

    private struct Row: Identifiable {
        let title: LocalizedStringResource
        let value: String

        var id: String { title.key }
    }

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var mode = Mode.calculator
    @State private var address = ""
    @State private var prefixOrMask = ""
    @State private var rows: [Row] = []
    @State private var selection: Row.ID?
    @State private var issue: String?
    @State private var ula: IPv6ULAPrefix?

    private let section = WorkspaceSection.subnetCalculator

    init(initialAddress: String = "") {
        _address = State(initialValue: initialAddress)
    }

    private var usesIPv6: Bool {
        address.prefix(while: { $0 != "/" }).contains(":")
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Subnet Tool", selection: $mode) {
                Text("Subnet Calculation").tag(Mode.calculator)
                Text("ULA Generator").tag(Mode.ula)
            }
            .pickerStyle(.segmented)
            .appAccentTint()
            .labelsHidden()
            .fixedSize()
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            Divider()
            switch mode {
            case .calculator:
                controls
                Divider()
                if rows.isEmpty {
                    introduction
                } else {
                    results(for: rows, wideValues: usesIPv6)
                }
            case .ula:
                ulaControls
                Divider()
                if let ula {
                    results(for: resultRows(for: ula))
                }
            }
        }
        .onChange(of: address) { clearResults() }
        .onChange(of: prefixOrMask) { clearResults() }
        .onChange(of: mode) {
            selection = nil
            if mode == .ula, ula == nil { generateULA() }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                TextField("IP Address", text: $address, prompt: Text("192.168.1.42/24 or 2001:db8::42/64"))
                TextField(text: $prefixOrMask, prompt: usesIPv6 ? Text(verbatim: "/64") : Text("/24 or 255.255.255.0")) {
                    usesIPv6 ? Text("CIDR Prefix") : Text("CIDR Prefix or Subnet Mask")
                }
            }
            .formStyle(.columns)
            .autocorrectionDisabled()
            .onSubmit(calculate)

            Button(action: calculate) {
                Text("Calculate").frame(minWidth: 104)
            }
            .buttonStyle(.borderedProminent)
            .appAccentTint()
            .keyboardShortcut(.defaultAction)
            .controlSize(.large)
            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .frame(maxWidth: .infinity)

            if let issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var introduction: some View {
        ContentUnavailableView {
            Label {
                Text(section.title)
            } icon: {
                Image(systemName: section.icon)
                    .font(.system(size: 56))
                    .foregroundStyle(.appAccent)
            }
        } description: {
            Text("Enter an IPv4 or IPv6 address with a CIDR prefix to calculate its subnet. You can also enter a dotted subnet mask for IPv4.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var ulaControls: some View {
        VStack(spacing: 10) {
            Text("Generate a local IPv6 /48 prefix from fd00::/8. Each prefix contains 65,536 /64 subnets.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(action: generateULA) {
                Text("Regenerate Prefix").frame(minWidth: 104)
            }
            .buttonStyle(.borderedProminent)
            .appAccentTint()
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func resultRows(for subnet: IPv4Subnet) -> [Row] {
        let first = subnet.firstUsableAddress
        let last = subnet.lastUsableAddress
        return [
            Row(title: "Network Address", value: subnet.networkAddress),
            Row(title: "CIDR Block", value: subnet.cidr),
            Row(title: "Subnet Mask", value: subnet.subnetMask),
            Row(title: "Wildcard Mask", value: subnet.wildcardMask),
            Row(title: "Broadcast Address", value: subnet.broadcastAddress ?? String(localized: "Not Applicable")),
            Row(title: "Usable Address Range", value: first == last ? first : "\(first) – \(last)"),
            Row(title: "Total Addresses", value: subnet.addressCount.formatted()),
            Row(title: subnet.prefixLength == 31 ? "Usable Hosts (Point-to-Point)" : "Usable Hosts",
                value: subnet.usableHostCount.formatted()),
        ]
    }

    private func resultRows(for subnet: IPv6Subnet) -> [Row] {
        [
            Row(title: "CIDR Block", value: subnet.cidr),
            Row(title: "First Address", value: subnet.firstAddress),
            Row(title: "Last Address", value: subnet.lastAddress),
            Row(title: "Total Addresses", value: subnet.addressCount),
        ]
    }

    private func resultRows(for ula: IPv6ULAPrefix) -> [Row] {
        [
            Row(title: "ULA Prefix", value: ula.cidr),
            Row(title: "First Subnet", value: ula.firstSubnet),
            Row(title: "Last Subnet", value: ula.lastSubnet),
        ]
    }

    private func results(for rows: [Row], wideValues: Bool = false) -> some View {
        Table(rows, selection: $selection) {
            TableColumn("Property") { row in
                Text(row.title)
            }
            .width(min: 180, ideal: 230)

            TableColumn("Value") { row in
                Text(verbatim: row.value)
                    .monospacedDigit()
            }
            .width(min: wideValues ? 310 : 205, ideal: wideValues ? 340 : 300)
        }
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
        .contextMenu(forSelectionType: Row.ID.self) { ids in
            if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                Button("Copy Value") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.value, forType: .string)
                }
            }
        }
        .onCopyCommand {
            guard let selection, let row = rows.first(where: { $0.id == selection }) else { return [] }
            return [NSItemProvider(object: row.value as NSString)]
        }
    }

    private func clearResults() {
        rows = []
        selection = nil
        issue = nil
    }

    private func generateULA() {
        selection = nil
        ula = IPv6ULAPrefix()
    }

    private func calculate() {
        clearResults()
        do {
            if usesIPv6 {
                rows = resultRows(for: try IPv6Subnet(address: address, prefix: prefixOrMask))
            } else {
                rows = resultRows(for: try IPv4Subnet(address: address, prefixOrMask: prefixOrMask))
            }
        } catch {
            issue = error.localizedDescription
        }
    }
}
