import SwiftUI

struct PortScanWorkspace: View {
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var host = ""
    @State private var portRange = ""
    @State private var scanTask: Task<Void, Never>?
    @State private var checked = 0
    @State private var total = 0
    @State private var openPorts: [PortScanner.OpenPort] = []
    @State private var stopped = false
    @State private var issue: String?

    init(initialHost: String = "") {
        _host = State(initialValue: initialHost)
    }

    private var isScanning: Bool { scanTask != nil }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if total > 0 {
                results
                Divider()
                status
            } else {
                introduction
            }
        }
        .onChange(of: host) { clearResults() }
        .onChange(of: portRange) { clearResults() }
        .onDisappear { scanTask?.cancel() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                TextField("Host", text: $host, prompt: Text("Hostname or IP address"))
                TextField("Port Range", text: $portRange, prompt: Text(verbatim: "1-1024, 8888, 8889, 12345-23456"))
            }
            .formStyle(.columns)
            .disabled(isScanning)
            .onSubmit(startScan)

            Group {
                if isScanning {
                    Button {
                        scanTask?.cancel()
                    } label: {
                        Text("Stop Scan").frame(minWidth: 104)
                    }
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button(action: startScan) {
                        Text("Scan").frame(minWidth: 104)
                    }
                    .buttonStyle(.borderedProminent)
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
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
                Text("Port Scan")
            } icon: {
                Image(systemName: WorkspaceSection.portScanner.icon)
                    .font(.system(size: 56))
                    .foregroundStyle(.appAccent)
            }
        } description: {
            Text("Enter a host and port range to find open TCP ports and see their common service names.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var results: some View {
        Table(openPorts) {
            TableColumn("Open TCP Ports") { port in
                Text(port.number, format: .number.grouping(.never))
                    .monospacedDigit()
            }
            .width(min: 120, ideal: 150, max: 220)

            TableColumn("Common Service") { port in
                Text(verbatim: port.commonService ?? "")
            }
        }
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
        .overlay {
            if !isScanning, !stopped, issue == nil, openPorts.isEmpty {
                ContentUnavailableView("No Open TCP Ports Found", systemImage: WorkspaceSection.portScanner.icon)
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
                Text("Checked \(checked) of \(total) ports")
                    .monospacedDigit()
                Spacer()
                Text("\(openPorts.count) open")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func clearResults() {
        guard !isScanning else { return }
        checked = 0
        total = 0
        openPorts = []
        stopped = false
        issue = nil
    }

    private func startScan() {
        guard !isScanning else { return }
        clearResults()
        do {
            let request = try PortScanRequest(host: host, portRange: portRange)
            total = request.ports.count
            scanTask = Task {
                defer { scanTask = nil }
                do {
                    try await PortScanner.scan(request) { completed, ports in
                        checked = completed
                        openPorts = ports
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
