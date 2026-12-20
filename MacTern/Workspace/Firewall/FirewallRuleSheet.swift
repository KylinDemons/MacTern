import SwiftUI

struct FirewallRuleSheet: View {
    let backend: FirewallBackend
    let target: FirewallGroup.ID
    let scope: FirewalldScope
    let services: [String]
    let sshPort: Int?
    let add: (FirewallRuleInput) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var usesService = false
    @State private var service = ""
    @State private var port = ""
    @State private var peer = ""
    @State private var transport = FirewallPortRule.Transport.tcp
    @State private var action = FirewallPortRule.Action.allow
    @State private var direction = FirewallPortRule.Direction.inbound
    @State private var insertAtStart = false

    private var serviceName: String { service.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var peerAddress: String { peer.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var input: FirewallRuleInput? {
        if usesService { return services.contains(serviceName) ? .service(serviceName) : nil }
        guard let ports = FirewallPortRange(port) else { return nil }
        let source = FirewallSource(peerAddress)
        guard peerAddress.isEmpty || source != nil else { return nil }
        return .port(FirewallPortRule(ports: ports, transport: transport, source: source, action: action,
                                      direction: direction, insertAtStart: insertAtStart))
    }

    private var validation: String? {
        if !usesService, !port.isEmpty, FirewallPortRange(port) == nil {
            return String(localized: "Enter a port or an ascending range between 1 and 65535.")
        }
        if !usesService, !peerAddress.isEmpty, FirewallSource(peerAddress) == nil {
            return String(localized: "Enter an IPv4 or IPv6 address or CIDR range.")
        }
        if case .port(let rule) = input {
            if case .chain(let chain) = target, let source = rule.source, chain.family != "inet",
               chain.family != (source.family == .ipv4 ? "ip" : "ip6") {
                return String(localized: "The source address family does not match the selected chain.")
            }
            do { try rule.validateSSH(port: sshPort) } catch { return error.localizedDescription }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Add Firewall Rule").font(.headline)
                Text(verbatim: target.title).font(.callout).foregroundStyle(.secondary)
            }
            Form {
                if backend == .firewalld, !services.isEmpty {
                    Picker("Rule Type", selection: $usesService) {
                        Text("Port").tag(false)
                        Text("Service").tag(true)
                    }
                }
                if usesService {
                    serviceFields
                } else {
                    portFields
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)

            if let validation {
                Label(validation, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red)
            } else if let note {
                Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Add Rule") {
                    guard let input, validation == nil else { return }
                    dismiss()
                    add(input)
                }
                .workspaceButtonStyle(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(input == nil || validation != nil)
                .accessibilityIdentifier("firewallSubmitRule")
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var serviceFields: some View {
        let choices = services.filter { serviceName.isEmpty || $0.localizedCaseInsensitiveContains(serviceName) }
        return LabeledContent("Service") {
            TextField("Service name", text: $service)
                .labelsHidden()
                .accessibilityIdentifier("firewallServiceName")
            Menu("Choose Service") {
                ForEach(choices.prefix(12), id: \.self) { name in
                    Button(name) { service = name }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(choices.isEmpty)
        }
    }

    private var portFields: some View {
        Group {
            Picker("Action", selection: $action) {
                ForEach(FirewallPortRule.Action.allCases) { Text($0.title).tag($0) }
            }
            if backend == .ufw {
                Picker("Direction", selection: $direction) {
                    ForEach(FirewallPortRule.Direction.allCases) { Text($0.title).tag($0) }
                }
            }
            LabeledContent("Destination Port") {
                TextField("443 or 8000-8010", text: $port)
                    .labelsHidden()
                    .accessibilityIdentifier("firewallRulePort")
            }
            Picker("Protocol", selection: $transport) {
                ForEach(FirewallPortRule.Transport.allCases) { Text(verbatim: $0.rawValue.uppercased()).tag($0) }
            }
            LabeledContent(direction == .inbound ? "Source" : "Destination") {
                TextField("Any IP or CIDR", text: $peer)
                    .labelsHidden()
                    .accessibilityIdentifier("firewallRulePeer")
            }
            if backend != .firewalld {
                Toggle("Insert at beginning", isOn: $insertAtStart)
            }
        }
    }

    private var note: LocalizedStringResource? {
        switch backend {
        case .firewalld:
            scope == .runtime
                ? "Runtime rules take effect immediately and are lost when firewalld reloads."
                : "Permanent rules take effect after firewalld reloads."
        case .ufw:
            "UFW saves this rule and applies it immediately when active."
        case .nftables:
            target == .newInputChain
                ? "Creates the inet mactern input chain with an accept policy. nftables changes apply to the running ruleset."
                : "Applies to the running ruleset. Save it on the host to keep it after a restart."
        }
    }
}
