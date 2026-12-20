import SwiftUI

struct FirewallWorkspace: View {
    let manager: FirewallManager
    let capabilities: SSHHostCapabilities
    let workspace: WorkspaceModel

    @MainActor private static var changingHosts: Set<HostProfile.ID> = []

    @State private var detection: FirewallDetection?
    @State private var inventory: FirewallInventory?
    @State private var backend: FirewallBackend?
    @State private var scope = FirewalldScope.runtime
    @State private var selectedGroup: FirewallGroup.ID?
    @State private var administrator: SSHAdministratorMode?
    @State private var refreshID = UUID()
    @State private var isRefreshing = true
    @State private var isAuthorizing = false
    @State private var isApplying = false
    @State private var issue: String?
    @State private var actionIssue: String?
    @State private var query = ""
    @State private var editor: RuleEditor?
    @State private var removal: RuleRemoval?
    @State private var showsNativeOutput = false

    private struct RuleEditor: Identifiable {
        let backend: FirewallBackend
        let target: FirewallGroup.ID
        let scope: FirewalldScope

        var id: FirewallGroup.ID { target }
    }

    private struct RuleRemoval {
        let rule: FirewallRule
        let target: FirewallGroup.ID
        let scope: FirewalldScope
        let operation: FirewallRule.Removal
    }

    private var isPrivileged: Bool { capabilities.isRoot || administrator != nil }
    private var isBusy: Bool { isRefreshing || isAuthorizing || isApplying }
    private var requiresAdministrator: Bool { backend == .ufw || backend == .nftables }

    private var group: FirewallGroup? {
        inventory?.groups.first { $0.id == selectedGroup } ?? inventory?.groups.first
    }

    private var scopeSelection: Binding<FirewalldScope> {
        Binding(get: { scope }, set: {
            scope = $0
            requestRefresh(clear: true)
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: refreshID) { await refresh() }
        .sheet(item: $editor) { context in
            FirewallRuleSheet(backend: context.backend, target: context.target, scope: context.scope,
                              services: inventory?.services ?? [], sshPort: detection?.sshPort) { input in
                let sshPort = detection?.sshPort
                apply { mode in
                    try await manager.add(input, to: context.target, scope: context.scope,
                                          sshPort: sshPort, administrator: mode)
                }
            }
        }
        .sheet(isPresented: $showsNativeOutput) {
            if let inventory {
                FirewallNativeOutput(output: inventory.nativeOutput)
            }
        }
        .alert("Remove Firewall Rule?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { request in
            Button("Cancel", role: .cancel) {}
            Button("Remove Rule", role: .destructive) {
                apply { mode in
                    try await manager.remove(request.operation, from: request.target, scope: request.scope,
                                             administrator: mode)
                }
            }
        } message: { request in
            Text("\(request.rule.title)\n\nRemoving a rule can affect new SSH connections. Review the rule before continuing.")
        }
    }

    @ViewBuilder private var content: some View {
        if let inventory {
            inventoryContent(inventory)
        } else if let issue {
            ContentUnavailableView {
                Label("Couldn’t Read Firewall", systemImage: "exclamationmark.triangle")
            } description: {
                Text(issue).textSelection(.enabled)
            }
        } else if isRefreshing {
            ProgressView("Reading firewall…")
        } else if detection?.installed.isEmpty == true {
            ContentUnavailableView("No Supported Firewall Tools", systemImage: "shield",
                                   description: Text("Install firewalld, UFW, or nftables on the Linux host, then refresh."))
        } else if requiresAdministrator && !isPrivileged {
            ContentUnavailableView {
                Label("Administrator Access Required", systemImage: "lock.shield")
            } description: {
                Text("Use sudo to read and manage this firewall.")
            } actions: {
                Button("Use sudo", action: authorize)
                    .workspaceButtonStyle(prominent: true)
                    .disabled(isBusy)
                if let actionIssue {
                    Text(actionIssue).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }

    private var header: some View {
        WorkspaceControlGroup {
            HStack(spacing: 10) {
                Label("Firewall", systemImage: "shield.lefthalf.filled")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize()
                Spacer(minLength: 0)
                if let detection, !detection.installed.isEmpty {
                    Picker("Firewall Backend", selection: Binding(get: { backend }, set: {
                        backend = $0
                        selectedGroup = nil
                        scope = .runtime
                        query = ""
                        requestRefresh(clear: true)
                    })) {
                        ForEach(detection.installed) { backend in
                            Text(verbatim: backend.name).tag(Optional(backend))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(isBusy)
                    .accessibilityIdentifier("firewallBackend")
                }
                if backend == .firewalld {
                    Picker("Configuration", selection: scopeSelection) {
                        ForEach(FirewalldScope.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(isBusy)
                }
                if !capabilities.isRoot, backend == .firewalld || administrator != nil {
                    Button(administrator == nil ? "Use sudo" : "Stop Using sudo",
                           systemImage: administrator == nil ? "lock" : "lock.open") {
                        if administrator == nil {
                            authorize()
                        } else {
                            administrator = nil
                            requestRefresh(clear: true)
                        }
                    }
                    .workspaceButtonStyle()
                    .disabled(isBusy)
                }
                Button {
                    requestRefresh()
                } label: {
                    if isBusy {
                        ProgressView().controlSize(.small).frame(width: 15, height: 15)
                    } else {
                        Image(systemName: "arrow.clockwise").frame(width: 15, height: 15)
                    }
                }
                .workspaceButtonStyle()
                .disabled(isBusy)
                .help("Refresh Firewall")
                .accessibilityLabel("Refresh Firewall")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func inventoryContent(_ inventory: FirewallInventory) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Circle().fill(inventory.status.isActive ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(inventory.status.title).font(.callout.weight(.medium))
                    if let port = detection?.sshPort {
                        Text("SSH port \(port, format: .number.grouping(.never))")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Native Output", systemImage: "doc.plaintext") { showsNativeOutput = true }
                        .workspaceButtonStyle()
                }

                if let notice = inventory.notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
                if let summary = inventory.summary, !summary.isEmpty {
                    Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let issue = actionIssue ?? issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let group {
                    groupControls(group, in: inventory)
                    if !group.facts.isEmpty {
                        HStack(spacing: 16) {
                            ForEach(Array(group.facts.enumerated()), id: \.offset) { _, fact in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fact.title).font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: fact.value).font(.callout).lineLimit(1).help(fact.value)
                                }
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            if let group {
                ruleList(group)
            } else if backend == .firewalld {
                ContentUnavailableView("firewalld Is Inactive", systemImage: "shield")
            } else {
                ContentUnavailableView("No Chains", systemImage: "shield")
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func groupControls(_ group: FirewallGroup, in inventory: FirewallInventory) -> some View {
        HStack(spacing: 8) {
            if backend == .firewalld {
                Picker("Zone", selection: groupSelection(group)) {
                    ForEach(inventory.groups) { zone in Text(verbatim: zone.id.title).tag(zone.id) }
                }
                .fixedSize()
            } else if backend == .nftables {
                Picker("Chain", selection: groupSelection(group)) {
                    ForEach(inventory.groups) { chain in Text(verbatim: chain.id.title).tag(chain.id) }
                }
                .accessibilityIdentifier("firewallChain")
            }
            Spacer(minLength: 0)
            if group.acceptsRules {
                Button("Add Rule", systemImage: "plus") {
                    if let backend { editor = RuleEditor(backend: backend, target: group.id, scope: scope) }
                }
                .workspaceButtonStyle(prominent: true)
                .disabled(!isPrivileged || issue != nil)
                .help(isPrivileged ? "" : String(localized: "Use sudo to change firewall rules."))
                .accessibilityIdentifier("firewallAddRule")
            }
        }
        .disabled(isBusy)
    }

    private func groupSelection(_ group: FirewallGroup) -> Binding<FirewallGroup.ID> {
        Binding(get: { group.id }, set: { selectedGroup = $0 })
    }

    private func ruleList(_ group: FirewallGroup) -> some View {
        let visible = group.rules.filter { rule in
            query.isEmpty || rule.title.localizedStandardContains(query) || rule.detail?.localizedStandardContains(query) == true
        }
        return VStack(spacing: 0) {
            if !group.rules.isEmpty {
                TextField("Search firewall rules", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            if visible.isEmpty {
                ContentUnavailableView(group.rules.isEmpty ? "No Rules" : "No Matching Rules", systemImage: "shield")
            } else {
                List(visible) { rule in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: rule.title)
                                .font(.system(.body, design: .monospaced))
                                .lineLimit(3)
                                .help(rule.title)
                            if let detail = rule.detail {
                                Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).help(detail)
                            }
                        }
                        .textSelection(.enabled)
                        Spacer()
                        Text(rule.kind).font(.caption).foregroundStyle(.secondary).fixedSize()
                        if let operation = rule.removal {
                            Button("Remove Rule", systemImage: "trash") {
                                removal = RuleRemoval(rule: rule, target: group.id, scope: scope, operation: operation)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(!isPrivileged || isBusy || issue != nil)
                            .help("Remove Rule")
                            .accessibilityLabel(Text("Remove \(rule.title)"))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.plain)
                .workspaceScrollContentBackground()
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func requestRefresh(clear: Bool = false) {
        if clear { inventory = nil }
        actionIssue = nil
        issue = nil
        isRefreshing = true
        refreshID = UUID()
    }

    private func refresh() async {
        isRefreshing = true
        issue = nil
        defer { if !Task.isCancelled { isRefreshing = false } }
        do {
            let detection = try await manager.detect()
            try Task.checkCancellation()
            self.detection = detection
            if let backend, !detection.installed.contains(backend) { inventory = nil }
            let selected = backend.flatMap { detection.installed.contains($0) ? $0 : nil } ?? detection.preferred
            backend = selected
            guard let selected, isPrivileged || !requiresAdministrator else {
                inventory = nil
                return
            }
            let fresh = try await manager.read(selected, scope: scope, administrator: administrator)
            try Task.checkCancellation()
            inventory = fresh
            if !fresh.groups.contains(where: { $0.id == selectedGroup }) {
                selectedGroup = fresh.preferredGroup ?? fresh.groups.first?.id
            }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func authorize() {
        guard !isBusy else { return }
        actionIssue = nil
        isAuthorizing = true
        Task {
            do {
                try workspace.checkSSHCredentialStorage()
                administrator = try await manager.shell.verifyAdministrator()
                requestRefresh()
                isAuthorizing = false
            } catch CredentialVaultError.locked {
                isAuthorizing = false
                workspace.requestCredentialUnlock { authorize() }
            } catch {
                isAuthorizing = false
                actionIssue = error.localizedDescription
                if inventory == nil, backend == .firewalld {
                    issue = actionIssue
                }
            }
        }
    }

    private func apply(_ change: @escaping (SSHAdministratorMode?) async throws -> Void) {
        guard !isBusy, isPrivileged else { return }
        let host = manager.shell.host.id
        guard Self.changingHosts.insert(host).inserted else {
            actionIssue = String(localized: "Another firewall change is in progress for this connection.")
            return
        }
        isApplying = true
        actionIssue = nil
        Task {
            defer {
                Self.changingHosts.remove(host)
                isApplying = false
            }
            do {
                if administrator != nil { try workspace.checkSSHCredentialStorage() }
                try await change(administrator)
            } catch {
                actionIssue = error.localizedDescription
            }
            await refresh()
        }
    }
}

private struct FirewallNativeOutput: View {
    let output: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Native Firewall Output").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()
            LogTextView(output: output, startsAtEnd: false, wrapsLines: true)
        }
        .frame(minWidth: 560, minHeight: 340)
    }
}
