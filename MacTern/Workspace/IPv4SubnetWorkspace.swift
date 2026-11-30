import AppKit
import SwiftUI

struct IPv4SubnetWorkspace: View {
    private struct Row: Identifiable {
        let title: LocalizedStringResource
        let value: String

        var id: String { title.key }
    }

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var address = ""
    @State private var prefixOrMask = ""
    @State private var subnet: IPv4Subnet?
    @State private var selection: Row.ID?
    @State private var issue: String?

    private let section = WorkspaceSection.ipv4SubnetCalculator

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if let subnet {
                results(for: subnet)
            } else {
                introduction
            }
        }
        .onChange(of: address) { clearResults() }
        .onChange(of: prefixOrMask) { clearResults() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                TextField("IPv4 Address", text: $address, prompt: Text("192.168.1.42 or 192.168.1.42/24"))
                TextField("CIDR Prefix or Subnet Mask", text: $prefixOrMask, prompt: Text("/24 or 255.255.255.0"))
            }
            .formStyle(.columns)
            .autocorrectionDisabled()
            .onSubmit(calculate)

            Button(action: calculate) {
                Text("Calculate").frame(minWidth: 104)
            }
            .buttonStyle(.borderedProminent)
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
                    .foregroundStyle(Color.accentColor)
            }
        } description: {
            Text("Enter an IPv4 address with a CIDR prefix or subnet mask to find the network address, broadcast address, and usable host range.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func results(for subnet: IPv4Subnet) -> some View {
        let first = subnet.firstUsableAddress
        let last = subnet.lastUsableAddress
        let rows: [Row] = [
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

        return Table(rows, selection: $selection) {
            TableColumn("Property") { row in
                Text(row.title)
            }
            .width(min: 180, ideal: 230)

            TableColumn("Value") { row in
                Text(verbatim: row.value)
                    .monospacedDigit()
            }
            .width(min: 205, ideal: 300)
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
        subnet = nil
        selection = nil
        issue = nil
    }

    private func calculate() {
        clearResults()
        do {
            subnet = try IPv4Subnet(address: address, prefixOrMask: prefixOrMask)
        } catch {
            issue = error.localizedDescription
        }
    }
}
