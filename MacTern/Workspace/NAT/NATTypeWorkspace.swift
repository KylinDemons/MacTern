import SwiftUI

struct NATTypeWorkspace: View {
    private struct Request {
        let id = UUID()
        let mode: NATDetectionProtocol
        let server: STUNServer
    }

    @State private var mode = NATDetectionProtocol.rfc3489
    @State private var presets: [NATDetectionProtocol: STUNPreset] = [:]
    @State private var useCustomServer = false
    @State private var customAddress = ""
    @State private var request: Request?
    @State private var result: NATDetector.Result?
    @State private var issue: String?

    private let section = WorkspaceSection.natTypeDetector

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            content
        }
        .onChange(of: mode) { clearResult() }
        .onChange(of: presets) { clearResult() }
        .onChange(of: useCustomServer) { clearResult() }
        .onChange(of: customAddress) { clearResult() }
        .task(id: request?.id) { [request] in
            if let request { await run(request) }
        }
    }

    private var preset: Binding<STUNPreset> {
        Binding(get: { presets[mode] ?? .stuntman }, set: { presets[mode] = $0 })
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                Picker("Detection Protocol", selection: $mode) {
                    ForEach(NATDetectionProtocol.allCases) { mode in
                        Text(verbatim: mode.rawValue).tag(mode)
                    }
                }
                Picker("STUN Server", selection: preset) {
                    ForEach(STUNPreset.available(for: mode)) { server in
                        Text(server.title).tag(server)
                    }
                }
                .disabled(useCustomServer)
                Toggle("Custom STUN Server", isOn: $useCustomServer)
                if useCustomServer {
                    TextField("Server Address", text: $customAddress, prompt: Text(verbatim: "stun.example.com:3478"))
                        .autocorrectionDisabled()
                } else {
                    let address = preset.wrappedValue.server.description
                    LabeledContent("Server Address") {
                        Text(verbatim: address)
                            .monospaced()
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .help(address)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .formStyle(.columns)
            .disabled(request != nil)
            .onSubmit(start)

            Group {
                if request != nil {
                    Button {
                        request = nil
                    } label: {
                        Text("Stop Test").frame(minWidth: 104)
                    }
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button(action: start) {
                        Text("Start Test").frame(minWidth: 104)
                    }
                    .buttonStyle(.borderedProminent)
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var content: some View {
        Group {
            if let result {
                ScrollView {
                    VStack(spacing: 14) {
                        summary(result)
                        networkDetails(result)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                }
            } else if request != nil {
                ProgressView("Testing NAT Type…")
            } else if let issue {
                ContentUnavailableView {
                    Label("NAT Type Undetermined", systemImage: "exclamationmark.circle")
                } description: {
                    Text(issue).textSelection(.enabled)
                }
            } else {
                introduction
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Text("Test IPv4 UDP mapping and filtering with a STUN server.")
        }
    }

    private func summary(_ result: NATDetector.Result) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                if let type = result.type {
                    Text(type.title)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.appAccent)
                        .textSelection(.enabled)
                    Divider()
                    let platforms = platformEstimates(type)
                    Label("Console NAT Estimates", systemImage: "gamecontroller")
                        .font(.subheadline.weight(.medium))
                    HStack(alignment: .top, spacing: 16) {
                        platform("PlayStation", platforms.playStation)
                        platform("Xbox", platforms.xbox)
                        platform("Nintendo Switch", platforms.switchType)
                    }
                    .accessibilityElement(children: .contain)
                } else {
                    Text("NAT Type Undetermined")
                        .font(.title2.weight(.semibold))
                    if let issue = result.issue?.errorDescription {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("NAT Type", systemImage: "network")
        }
    }

    private func networkDetails(_ result: NATDetector.Result) -> some View {
        GroupBox {
            VStack(spacing: 11) {
                HStack(alignment: .top, spacing: 16) {
                    detail("Local IP Address", result.local.ip)
                    detail("Local UDP Port", String(result.local.port))
                }
                HStack(alignment: .top, spacing: 16) {
                    detail("Public IP Address", result.mapped.ip)
                    detail("Mapped UDP Port", String(result.mapped.port))
                }
                HStack(alignment: .top, spacing: 16) {
                    detail("STUN Endpoint", result.server.description)
                    detail("STUN Round-Trip Time", result.latency.formatted(.units(allowed: [.milliseconds], width: .abbreviated)))
                }
                if result.mapping != nil || result.filtering != nil {
                    Divider()
                    HStack(alignment: .top, spacing: 16) {
                        detail("Mapping Behavior", String(localized: result.mapping?.title ?? "Undetermined"))
                        detail("Filtering Behavior", String(localized: result.filtering?.title ?? "Undetermined"))
                    }
                }
            }
            .padding(6)
        } label: {
            Label("Network Information", systemImage: "info.circle")
        }
    }

    private func detail(_ title: LocalizedStringResource, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func platform(_ name: String, _ estimate: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: name).font(.caption).foregroundStyle(.secondary)
            Text(estimate).font(.callout.weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func platformEstimates(_ type: NATType) -> (playStation: LocalizedStringResource, xbox: LocalizedStringResource, switchType: LocalizedStringResource) {
        switch type {
        case .openInternet: ("Type 1", "Open NAT", "A")
        case .fullCone: ("Type 2", "Open NAT", "A")
        case .restrictedCone: ("Type 2", "Moderate NAT", "B")
        case .portRestrictedCone: ("Types 2–3", "Moderate to Strict NAT", "B–C")
        case .symmetric: ("Type 3", "Strict NAT", "D")
        case .udpFirewall: ("Type 3", "Strict NAT", "C–D")
        }
    }

    private func clearResult() {
        result = nil
        issue = nil
    }

    private func start() {
        guard request == nil else { return }
        clearResult()
        do {
            let server = try useCustomServer ? STUNServer(customAddress: customAddress) : preset.wrappedValue.server
            request = Request(mode: mode, server: server)
        } catch {
            issue = error.localizedDescription
        }
    }

    private func run(_ active: Request) async {
        do {
            let detected = try await NATDetector.detect(server: active.server, mode: active.mode)
            guard !Task.isCancelled, request?.id == active.id else { return }
            result = detected
        } catch {
            guard !Task.isCancelled, request?.id == active.id else { return }
            issue = error.localizedDescription
        }
        request = nil
    }
}

private enum STUNPreset: String, Identifiable {
    case cdnbye, xiaomi, douyu, douyuBackup, stuntman, sipUS, sipTrunk, voipBuster, sipnet

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .cdnbye: "CDNBye"
        case .xiaomi: "Xiaomi MiWiFi"
        case .douyu: "DouYu"
        case .douyuBackup: "DouYu (Backup)"
        case .stuntman: "STUNTMAN"
        case .sipUS: "SIP.US"
        case .sipTrunk: "SIPTRUNK"
        case .voipBuster: "VoIPBuster"
        case .sipnet: "SIPNET"
        }
    }

    var server: STUNServer {
        switch self {
        case .cdnbye: STUNServer("stun.cdnbye.com")
        case .xiaomi: STUNServer("stun.miwifi.com")
        case .douyu: STUNServer("stun.douyucdn.cn", port: 18000)
        case .douyuBackup: STUNServer("stun1.douyucdn.cn", port: 18000)
        case .stuntman: STUNServer("stunserver2025.stunprotocol.org")
        case .sipUS: STUNServer("stun.sip.us")
        case .sipTrunk: STUNServer("stun.siptrunk.com")
        case .voipBuster: STUNServer("stun.voipbuster.com")
        case .sipnet: STUNServer("stun.sipnet.net")
        }
    }

    static func available(for mode: NATDetectionProtocol) -> [Self] {
        switch mode {
        case .rfc3489: [.cdnbye, .xiaomi, .stuntman, .voipBuster, .sipnet, .sipUS, .sipTrunk]
        case .rfc5780: [.xiaomi, .douyu, .douyuBackup, .stuntman, .sipUS, .sipTrunk]
        }
    }
}
