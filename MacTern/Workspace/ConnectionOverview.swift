import SwiftUI

struct ConnectionOverview: View {
    let workspace: WorkspaceModel
    let host: HostProfile
    @State private var devicePresent: Bool?

    var body: some View {
        ScrollView {
            connectionCard
                .frame(maxWidth: 1060)
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .task {
            if host.kind == .serial { await watchSerialDevice() }
        }
    }

    private var connectionCard: some View {
        overviewCard(String(localized: "Connection"), icon: "link") {
            HStack(spacing: 8) {
                Circle().fill(status.color).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(status.title).font(.callout.weight(.medium))
                Spacer()
            }

            detailRows(connectionRows)

            if host.kind == .telnet,
               !workspace.terminals(for: host).contains(where: { $0.state.isOpen }) {
                Button("Connect", action: workspace.openCurrentTerminal)
                    .workspaceButtonStyle(prominent: true)
            }
        }
    }

    private var connectionRows: [(String, String?)] {
        switch host.kind {
        case .local, .ssh:
            return []
        case .telnet:
            return [
                (String(localized: "Connection type"), host.kind.title),
                (String(localized: "Host"), host.address),
                (String(localized: "Port"), String(host.telnetPort))
            ]
        case .serial:
            return [
                (String(localized: "Connection type"), host.kind.title),
                (String(localized: "Device"), host.serial.device),
                (String(localized: "Baud rate"), String(host.serial.baud)),
                (String(localized: "Data bits"), String(host.serial.dataBits)),
                (String(localized: "Parity"), host.serial.parity.title),
                (String(localized: "Stop bits"), String(host.serial.stopBits)),
                (String(localized: "Hardware flow control (RTS/CTS)"),
                 host.serial.hardwareFlow ? String(localized: "On") : String(localized: "Off"))
            ]
        }
    }

    private var status: (title: String, color: Color) {
        switch host.kind {
        case .local, .ssh:
            return (host.kind.title, .secondary)
        case .telnet:
            let sessions = workspace.terminals(for: host)
            if sessions.contains(where: { $0.state == .running }) {
                return (String(localized: "Connected"), .green)
            }
            if sessions.contains(where: { $0.state == .connecting }) {
                return (String(localized: "Connecting…"), .secondary)
            }
            return (String(localized: "Disconnected"), .secondary)
        case .serial:
            guard let devicePresent else { return (String(localized: "Checking…"), .secondary) }
            if !devicePresent { return (String(localized: "Device unavailable"), .orange) }
            if workspace.terminals(for: host).contains(where: { $0.state == .running }) {
                return (String(localized: "Console open"), .green)
            }
            return (String(localized: "Device detected"), .green)
        }
    }

    private func overviewCard<Content: View>(_ title: String, icon: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
        .workspaceCard()
    }

    private func detailRows(_ rows: [(String, String?)]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            ForEach(rows.indices, id: \.self) { index in
                if let value = rows[index].1 {
                    GridRow(alignment: .firstTextBaseline) {
                        Text(rows[index].0)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(value)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .font(.callout)
    }

    private func watchSerialDevice() async {
        while !Task.isCancelled {
            devicePresent = SerialDevice.available().contains { $0.path == host.serial.device }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
        }
    }
}
