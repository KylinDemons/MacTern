import AppKit
import SwiftUI

struct ConnectionEditor: View {
    private struct JumpRow: Identifiable {
        let id = UUID()
        var hop: SSHJumpHop?
    }

    private enum PasswordField {
        case login, sudo
    }

    let draft: ConnectionDraft
    let store: HostStore
    let save: (HostProfile, String?, String?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var profile: HostProfile
    @State private var authentication: SSHAuthentication
    @State private var forwardsX11: Bool
    @State private var x11Mode: SSHX11Mode
    @State private var port: String
    @State private var password = ""
    @State private var sudoPassword = ""
    @State private var removeSavedPassword = false
    @State private var removeSavedSudoPassword = false
    @FocusState private var focusedPassword: PasswordField?
    @State private var isUnlockingWithTouchID = false
    @State private var showsVaultUnlock = false
    @State private var vaultUnlockNotice: String?
    @State private var resumeSaveAfterUnlock = false
    @State private var devices: [SerialDevice] = []
    @State private var error: String?
    @State private var jumpRows: [JumpRow]
    @State private var algorithmsByClient: [SSHClientMode: [SSHAlgorithmCategory: [String]]] = [:]
    @State private var showsKeyGenerator = false

    init(draft: ConnectionDraft, store: HostStore, save: @escaping (HostProfile, String?, String?) throws -> Void) {
        self.draft = draft
        self.store = store
        self.save = save
        _profile = State(initialValue: draft.profile)
        _authentication = State(initialValue: draft.profile.authentication)
        _forwardsX11 = State(initialValue: draft.profile.sshX11Mode != nil)
        _x11Mode = State(initialValue: draft.profile.sshX11Mode ?? (draft.isNew ? .automatic : .untrusted))
        _port = State(initialValue: draft.profile.port.map(String.init) ?? "")
        _jumpRows = State(initialValue: draft.profile.jumpChain.map { JumpRow(hop: $0) })
    }

    private var profiles: [HostProfile] { store.profiles }
    private var savedProfile: HostProfile? { profiles.first { $0.id == draft.profile.id } }

    private var preparedProfile: HostProfile {
        var edited = profile
        edited.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.address = profile.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if edited.address.hasPrefix("["), edited.address.hasSuffix("]") {
            edited.address = String(edited.address.dropFirst().dropLast())
        }
        edited.user = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.jumpChain = edited.kind == .ssh ? jumpRows.compactMap(\.hop) : []
        edited.port = port.isEmpty ? nil : Int(port)
        edited.sshAuthentication = edited.kind == .ssh ? authentication : nil
        edited.sshX11Mode = edited.kind == .ssh && forwardsX11 ? x11Mode : nil
        edited.sshAddressFamily = edited.effectiveSSHAddressFamily
        if edited.kind == .ssh {
            if edited.forceLegacySSHAlgorithms {
                edited.sshAlgorithms = SSHAlgorithms()
            } else if let availableAlgorithms, availableAlgorithms.values.contains(where: { !$0.isEmpty }) {
                edited.sshAlgorithms = edited.sshAlgorithms.keepingSupported(availableAlgorithms)
            }
            edited.mosh.udpHost = edited.mosh.udpHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if edited.mosh.udpHost.hasPrefix("["), edited.mosh.udpHost.hasSuffix("]") {
                edited.mosh.udpHost = String(edited.mosh.udpHost.dropFirst().dropLast())
            }
            edited.mosh.udpPorts = edited.mosh.udpPorts.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            edited.sshFileProtocol = .sftp
            edited.sshClientMode = .bundled
            edited.sshAlgorithms = SSHAlgorithms()
            edited.forceLegacySSHAlgorithms = false
            edited.sshTerminalTransport = .ssh
            edited.mosh = MoshSettings()
        }
        let sameTarget = savedProfile.map { edited.hasSameSSHTarget(as: $0) } == true
        edited.sshAuthentication?.passwordID = sameTarget && !removeSavedPassword ? savedProfile?.sshPasswordID : nil
        edited.sudoPasswordID = sameTarget && !removeSavedSudoPassword ? savedProfile?.sudoPasswordID : nil
        return edited
    }

    private var passwordToSave: String? {
        guard profile.kind == .ssh, authentication.method == .password, !password.isEmpty else { return nil }
        return password
    }

    private var sudoPasswordToSave: String? {
        profile.kind == .ssh && !sudoPassword.isEmpty ? sudoPassword : nil
    }

    private var needsVaultUnlock: Bool {
        guard store.storageMode == .encryptedVault, !store.vaultUnlocked else { return false }
        if passwordToSave != nil || sudoPasswordToSave != nil { return true }
        let previous = savedProfile
        let edited = preparedProfile
        return (previous?.sshPasswordID != nil && previous?.sshPasswordID != edited.sshPasswordID)
            || (previous?.sudoPasswordID != nil && previous?.sudoPasswordID != edited.sudoPasswordID)
    }

    private func submit() {
        guard !store.isCredentialStorageBusy, !isUnlockingWithTouchID, validation == nil else { return }
        error = nil
        guard needsVaultUnlock else {
            do { try save(preparedProfile, passwordToSave, sudoPasswordToSave) }
            catch { self.error = error.localizedDescription }
            return
        }

        vaultUnlockNotice = nil
        guard store.vaultTouchIDEnabled else {
            showsVaultUnlock = true
            return
        }
        isUnlockingWithTouchID = true
        Task {
            do {
                try await store.unlockCredentialVaultWithTouchID()
                isUnlockingWithTouchID = false
                submit()
            } catch is CancellationError {
                isUnlockingWithTouchID = false
            } catch {
                isUnlockingWithTouchID = false
                vaultUnlockNotice = error.localizedDescription
                showsVaultUnlock = true
            }
        }
    }

    private var validation: String? {
        if !port.isEmpty, Int(port) == nil {
            switch profile.kind {
            case .ssh: return String(localized: "Enter a numeric SSH port.")
            case .telnet: return String(localized: "Enter a port from 1 to 65535.")
            case .local, .serial: break
            }
        }
        if let passwordToSave, !SSHPasswordKeychain.isValid(passwordToSave) {
            return String(localized: "Enter an SSH password under 1,023 UTF-8 bytes with no line breaks or null characters.")
        }
        if let sudoPasswordToSave, !SSHPasswordKeychain.isValid(sudoPasswordToSave) {
            return String(localized: "Enter a sudo password under 1,023 UTF-8 bytes with no line breaks or null characters.")
        }
        if profile.kind == .ssh, let index = jumpRows.firstIndex(where: { $0.hop == nil }) {
            return String(localized: "Select an available SSH connection for hop \(index + 1).")
        }
        return preparedProfile.resolvingJumpProfiles(in: profiles).validationMessage
    }

    private var validationHint: String? {
        guard !preparedProfile.name.isEmpty, let validation, validation != HostProfile.invalidSSHAddressMessage else {
            return nil
        }
        return validation
    }

    private var height: CGFloat {
        switch profile.kind {
        case .local: 463
        case .ssh: 620
        case .telnet: 350
        case .serial: 520
        }
    }

    private var namePrompt: LocalizedStringKey {
        switch profile.kind {
        case .ssh, .telnet: "Server name"
        case .serial: "Switch console"
        case .local: "Production server"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(draft.isNew ? LocalizedStringKey("New Connection") : "Edit Connection")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(20)

            Divider()
            Form {
                Section {
                    if draft.isNew {
                        Picker("Connection type", selection: $profile.kind) {
                            Text("SSH").tag(HostKind.ssh)
                            Text("Telnet").tag(HostKind.telnet)
                            Text("Serial").tag(HostKind.serial)
                        }
                    }
                    TextField("Name", text: $profile.name, prompt: Text(namePrompt))
                }

                switch profile.kind {
                case .local:
                    EmptyView()
                case .ssh:
                    Section("SSH") {
                        TextField("Host", text: $profile.address, prompt: Text("Hostname, IP address"))
                        if profile.canChooseSSHAddressFamily {
                            Picker("IP Protocol", selection: $profile.sshAddressFamily) {
                                ForEach(SSHAddressFamily.allCases) { family in
                                    Text(family.title).tag(family)
                                }
                            }
                        }
                        TextField("Port", text: $port, prompt: Text(verbatim: "22"))
                        Picker("Terminal Transport", selection: $profile.sshTerminalTransport) {
                            ForEach(SSHTerminalTransport.allCases) { transport in
                                Text(verbatim: transport.title).tag(transport)
                            }
                        }
                        Picker("File Protocol", selection: $profile.sshFileProtocol) {
                            ForEach(SSHFileProtocol.allCases) { fileProtocol in
                                Text(verbatim: fileProtocol.title).tag(fileProtocol)
                            }
                        }
                        .help("Use SCP for hosts without an SFTP subsystem. SCP requires a remote shell and the scp command.")
                    }
                    if profile.sshTerminalTransport == .mosh { moshSettings }
                    sshAuthentication
                    sshAlgorithms
                    jumpChain
                    x11Forwarding
                case .telnet:
                    Section("Telnet") {
                        TextField("Host", text: $profile.address, prompt: Text("Hostname or IP address"))
                        TextField("Port", text: $port, prompt: Text(String(HostProfile.defaultTelnetPort)))
                    }
                case .serial:
                    Section("Serial Port") {
                        Picker("Device", selection: $profile.serial.device) {
                            Text("Select a device").tag("")
                            if !profile.serial.device.isEmpty, !devices.contains(where: { $0.path == profile.serial.device }) {
                                Text("\(profile.serial.device) (disconnected)").tag(profile.serial.device)
                            }
                            ForEach(devices) { device in Text(device.name).tag(device.path) }
                        }
                        Picker("Baud rate", selection: $profile.serial.baud) {
                            ForEach(SerialSettings.rates, id: \.self) { Text(String($0)).tag($0) }
                        }
                        Picker("Data bits", selection: $profile.serial.dataBits) {
                            Text("7").tag(7)
                            Text("8").tag(8)
                        }
                        Picker("Parity", selection: $profile.serial.parity) {
                            ForEach(SerialParity.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        Picker("Stop bits", selection: $profile.serial.stopBits) {
                            Text("1").tag(1)
                            Text("2").tag(2)
                        }
                        Toggle("Hardware flow control (RTS/CTS)", isOn: $profile.serial.hardwareFlow)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(isUnlockingWithTouchID)
            Divider()
            HStack {
                if let message = error ?? validationHint {
                    Text(message).font(.caption).foregroundStyle(error == nil ? Color.secondary : .red)
                }
                Spacer()
                WorkspaceControlGroup {
                    HStack(spacing: 8) {
                        Button("Cancel") { dismiss() }
                            .workspaceButtonStyle()
                            .keyboardShortcut(.cancelAction)
                            .disabled(isUnlockingWithTouchID)
                        Button("Save", action: submit)
                        .workspaceButtonStyle(prominent: true)
                        .keyboardShortcut(.defaultAction)
                        .disabled(validation != nil || isUnlockingWithTouchID || store.isCredentialStorageBusy)
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 504, height: height)
        .interactiveDismissDisabled(isUnlockingWithTouchID)
        .sheet(isPresented: $showsVaultUnlock, onDismiss: {
            guard resumeSaveAfterUnlock else { return }
            resumeSaveAfterUnlock = false
            submit()
        }) {
            CredentialPasswordSheet(purpose: .unlock, notice: vaultUnlockNotice) { masterPassword in
                try await store.unlockCredentialVault(password: masterPassword)
                resumeSaveAfterUnlock = true
            }
        }
        .task(id: profile.kind == .ssh ? profile.sshClientMode : nil) {
            let client = profile.sshClientMode
            guard profile.kind == .ssh, algorithmsByClient[client] == nil else { return }
            let algorithms = await SSHClientCapabilities.shared.algorithms(for: client)
            if !Task.isCancelled { algorithmsByClient[client] = algorithms }
        }
        .sheet(isPresented: $showsKeyGenerator) {
            SSHKeyGenerator(client: profile.sshClientMode, types: availableKeyTypes) { url, signature in
                profile.identityPath = url.path
                guard !profile.forceLegacySSHAlgorithms else { return }
                var algorithms = profile.sshAlgorithms[.userSignature]
                if (signature == SSHKeyType.experimentalHybrid || !algorithms.isEmpty), !algorithms.contains(signature) {
                    algorithms.append(signature)
                    profile.sshAlgorithms[.userSignature] = algorithms
                }
            }
        }
        .task(id: profile.kind) {
            guard profile.kind == .serial else { return }
            while !Task.isCancelled {
                devices = SerialDevice.available().filter { $0.path != "/dev/cu.debug-console" }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
    }

    private var moshSettings: some View {
        Section {
            Picker("Local Echo Prediction", selection: $profile.mosh.prediction) {
                ForEach(MoshSettings.Prediction.allCases) { prediction in
                    Text(prediction.title).tag(prediction)
                }
            }
            TextField("Mosh UDP Host", text: $profile.mosh.udpHost, prompt: Text("Automatic"))
            TextField("Mosh UDP Port or Range", text: $profile.mosh.udpPorts, prompt: Text(verbatim: "60000:61000"))
        } header: {
            Text("Mosh")
        } footer: {
            Text("The remote host needs mosh-server and a reachable UDP port. Files, monitoring, and X11 use SSH.")
        }
    }

    private var availableAlgorithms: [SSHAlgorithmCategory: [String]]? { algorithmsByClient[profile.sshClientMode] }

    private var availableKeyTypes: [SSHKeyType] {
        let signatures = availableAlgorithms?[.userSignature] ?? []
        return SSHKeyType.allCases.filter { $0.isAvailable(in: signatures) }
    }

    private var sshAlgorithms: some View {
        Section {
            Picker("OpenSSH Invocation", selection: $profile.sshClientMode) {
                ForEach(SSHClientMode.allCases) { client in
                    Text(client.title).tag(client)
                }
            }
            ForEach(SSHAlgorithmCategory.allCases) { category in
                let available = availableAlgorithms?[category] ?? []
                let supported = Set(available)
                SSHAlgorithmPicker(category: category, available: available, usesLegacyPreset: profile.forceLegacySSHAlgorithms,
                                   selected: Binding(get: { profile.requestedSSHAlgorithms[category].filter(supported.contains) },
                                                     set: { profile.sshAlgorithms[category] = $0 }))
            }
            Toggle("Force Legacy Device Algorithms", isOn: Binding(
                get: { profile.forceLegacySSHAlgorithms },
                set: { enabled in
                    profile.forceLegacySSHAlgorithms = enabled
                    profile.sshAlgorithms = SSHAlgorithms()
                }
            ))
            .toggleStyle(.switch)
        } header: {
            Text("SSH Algorithms")
        } footer: {
            if availableAlgorithms == nil {
                Text("Reading supported SSH algorithms…")
            } else if availableAlgorithms?.values.allSatisfy(\.isEmpty) == true {
                Text("Could not read algorithms from the selected OpenSSH client.")
            } else if profile.forceLegacySSHAlgorithms {
                Text("Legacy algorithms offer weaker protection. Enable this only for devices that require them.")
            } else {
                Text("Defaults follow the selected OpenSSH configuration, including applicable settings in ~/.ssh/config. Selecting algorithms limits negotiation to those choices.")
            }
        }
    }

    private var x11Forwarding: some View {
        Section {
            Toggle("Enable X11 Forwarding", isOn: $forwardsX11)
            if forwardsX11 {
                Picker("X11 Cookie Mode", selection: $x11Mode) {
                    ForEach(SSHX11Mode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            }
        } header: {
            Text("X11 Forwarding")
        } footer: {
            if forwardsX11 {
                if x11Mode == .automatic {
                    Text("Automatic follows ForwardX11Trusted in your OpenSSH configuration. The default is untrusted.")
                } else if x11Mode == .trusted {
                    Text("Trusted mode gives remote X11 apps full access to this terminal’s private X11 display.")
                }
                Text("Start an X11 app in a new SSH terminal to open its window in MacTern. The server must allow X11 forwarding.")
            }
        }
    }

    private var jumpChain: some View {
        let servers = profiles.filter { $0.kind == .ssh && $0.id != profile.id }
        return Section {
            if !jumpRows.isEmpty {
                jumpRowList(servers: servers)
            }
            Button("Add Jump Host", systemImage: "plus") {
                jumpRows.append(JumpRow())
            }
            .buttonStyle(.bordered)
        } header: {
            Text("Jump Hosts")
        } footer: {
            Text("Arrange the servers in connection order. The first hop is connected first.")
        }
    }

    @ViewBuilder
    private func jumpRowList(servers: [HostProfile]) -> some View {
        let rows = ForEach(jumpRows) { row in
            if let index = jumpRows.firstIndex(where: { $0.id == row.id }) {
                VStack(spacing: 0) {
                    jumpRow(row, at: index, servers: servers)
                        .padding(.vertical, 6)
                    if index < jumpRows.count - 1 { Divider() }
                }
                .contentShape(Rectangle())
            }
        }
        if #available(macOS 27, *) {
            VStack(spacing: 0) {
                rows.reorderable()
            }
            .reorderContainer(for: JumpRow.self, isEnabled: jumpRows.count > 1) { difference in
                let sources = Set(difference.sources)
                let offsets = IndexSet(jumpRows.indices.filter { sources.contains(jumpRows[$0].id) })
                switch difference.destination.position {
                case .before(let id):
                    if let target = jumpRows.firstIndex(where: { $0.id == id }) {
                        jumpRows.move(fromOffsets: offsets, toOffset: target)
                    }
                case .end:
                    jumpRows.move(fromOffsets: offsets, toOffset: jumpRows.endIndex)
                }
            }
        } else {
            VStack(spacing: 0) { rows }
        }
    }

    @ViewBuilder
    private func jumpRow(_ row: JumpRow, at index: Int, servers: [HostProfile]) -> some View {
        let selection = Binding(
            get: { jumpRows.first(where: { $0.id == row.id })?.hop },
            set: { hop in
                if let index = jumpRows.firstIndex(where: { $0.id == row.id }) {
                    jumpRows[index].hop = hop
                }
            }
        )
        let content = LabeledContent {
            HStack {
                Picker("Hop \(index + 1)", selection: selection) {
                    switch row.hop {
                    case nil:
                        Text(servers.isEmpty ? LocalizedStringKey("No saved SSH connections") : "Select a server")
                            .tag(nil as SSHJumpHop?)
                    case .legacy(let address):
                        Text(address).tag(row.hop)
                    case .profile(let id) where !servers.contains(where: { $0.id == id }):
                        Text("Unavailable SSH connection").tag(row.hop)
                    case .profile:
                        EmptyView()
                    }
                    ForEach(servers) { server in
                        Text("\(server.name) · \(server.endpoint)").tag(Optional(SSHJumpHop.profile(server.id)))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(servers.isEmpty)

                Button("Remove hop \(index + 1)", systemImage: "trash", role: .destructive) {
                    jumpRows.removeAll { $0.id == row.id }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .help(Text("Remove hop \(index + 1)"))
            }
        } label: {
            HStack {
                if jumpRows.count > 1 { jumpDragHandle(for: row.id, at: index) }
                Text("Hop \(index + 1)")
            }
        }
        if #available(macOS 27, *) {
            content
        } else {
            content.dropDestination(for: String.self) { items, _ in
                guard let value = items.first, let id = UUID(uuidString: value),
                      let target = jumpRows.firstIndex(where: { $0.id == row.id }) else { return false }
                return moveJumpRow(id, to: target)
            }
        }
    }

    @ViewBuilder
    private func jumpDragHandle(for id: UUID, at index: Int) -> some View {
        let handle = Image(systemName: "line.3.horizontal")
            .foregroundStyle(.secondary)
            .help("Drag to reorder")
            .accessibilityLabel("Reorder hop \(index + 1)")
            .accessibilityAction(named: Text("Move up")) { moveJumpRow(id, to: index - 1) }
            .accessibilityAction(named: Text("Move down")) { moveJumpRow(id, to: index + 1) }
        if #available(macOS 27, *) {
            handle
        } else {
            handle.draggable(id.uuidString)
        }
    }

    @discardableResult
    private func moveJumpRow(_ id: UUID, to target: Int) -> Bool {
        guard jumpRows.indices.contains(target), let source = jumpRows.firstIndex(where: { $0.id == id }),
              source != target else { return false }
        withAnimation {
            jumpRows.move(fromOffsets: IndexSet(integer: source), toOffset: target + (source < target ? 1 : 0))
        }
        return true
    }

    private var sshAuthentication: some View {
        Section {
            TextField("User", text: $profile.user, prompt: Text(verbatim: "root"))
            Picker("Authentication Method", selection: $authentication.method) {
                ForEach(SSHAuthentication.Method.allCases) { method in
                    Text(method.title).tag(method)
                }
            }
            if authentication.method == .password {
                passwordRow(.login, password: $password, remove: $removeSavedPassword)
            }
            if authentication.method == .askEveryTime {
                Picker("Authentication Order", selection: $authentication.promptOrder) {
                    ForEach(SSHAuthentication.PromptOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                }
            }
            if authentication.method.usesIdentityFile {
                authenticationFile("Identity file", path: $profile.identityPath,
                                   message: String(localized: "Select an SSH private key file. OpenSSH handles authentication."))
            }
            if authentication.method == .privateKey {
                Button("Generate SSH Key…", systemImage: "key") { showsKeyGenerator = true }
                    .disabled(availableKeyTypes.isEmpty)
            }
            if authentication.method == .certificate {
                authenticationFile("User Certificate", path: $authentication.certificatePath,
                                   message: String(localized: "Choose an OpenSSH user certificate."))
            }
            passwordRow(.sudo, password: $sudoPassword, remove: $removeSavedSudoPassword)
        } header: {
            Text("Authentication")
        } footer: {
            switch authentication.method {
            case .password:
                Text("MacTern tries the saved login password first. If needed, enter the password in the SSH connection dialog.")
            case .keyboardInteractive, .askEveryTime:
                Text("Respond to the server’s prompts in the terminal.")
            case .privateKey:
                Text("Choose a private key or use a key from the SSH agent or configuration.")
            case .certificate:
                Text("Select a user certificate and its matching private key, or provide the key through the SSH agent.")
            }
            if needsVaultUnlock {
                Text("Unlock the credential vault to save password changes.")
            } else if passwordToSave != nil || sudoPasswordToSave != nil {
                Text(store.storageMode.passwordSaveNotice)
            }
        }
    }

    private func passwordRow(_ field: PasswordField, password: Binding<String>, remove: Binding<Bool>) -> some View {
        let title: LocalizedStringKey = field == .login ? "Login Password" : "Administrator (sudo) Password"
        let removeTitle: LocalizedStringKey = field == .login ? "Remove Saved Password" : "Remove Saved sudo Password"
        let previous = savedProfile
        let savedID = field == .login ? previous?.sshPasswordID : previous?.sudoPasswordID
        let hasSavedPassword = savedID != nil && previous.map { preparedProfile.hasSameSSHTarget(as: $0) } == true
        let showsRemoval = hasSavedPassword && remove.wrappedValue && password.wrappedValue.isEmpty
        let showsSavedMask = hasSavedPassword && !showsRemoval && password.wrappedValue.isEmpty && focusedPassword != field
        let prompt: Text = if focusedPassword == field && hasSavedPassword {
            Text("New Password")
        } else if showsRemoval {
            Text("Will Be Removed")
        } else if hasSavedPassword {
            Text(verbatim: "")
        } else {
            Text("Optional")
        }
        return LabeledContent(title) {
            SecureField(title, text: password, prompt: prompt)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .focused($focusedPassword, equals: field)
                .overlay(alignment: .trailing) {
                    if showsSavedMask {
                        Text(verbatim: "•••••")
                            .foregroundStyle(.primary)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHint(Text(hasSavedPassword && !showsRemoval ? store.storageMode.savedPasswordStatus : "Enter a new password"))
                .help(Text(hasSavedPassword && !showsRemoval ? store.storageMode.savedPasswordStatus : "Enter a new password"))
            if hasSavedPassword {
                let actionTitle = showsRemoval ? LocalizedStringKey("Keep Saved Password") : removeTitle
                Button(actionTitle, systemImage: showsRemoval ? "arrow.uturn.backward.circle" : "xmark.circle") {
                    remove.wrappedValue = !showsRemoval
                    password.wrappedValue = ""
                    focusedPassword = nil
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(Text(actionTitle))
            }
        }
    }

    private func authenticationFile(_ title: LocalizedStringKey, path: Binding<String>, message: String) -> some View {
        LabeledContent(title) {
            HStack {
                if !path.wrappedValue.isEmpty {
                    Text(URL(fileURLWithPath: path.wrappedValue).lastPathComponent)
                        .lineLimit(1)
                        .help(path.wrappedValue)
                    Button("Clear", systemImage: "xmark.circle") { path.wrappedValue = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                Button("Choose…") { selectAuthenticationFile(path, message: message) }
                    .workspaceButtonStyle()
            }
        }
    }

    private func selectAuthenticationFile(_ path: Binding<String>, message: String) {
        let panel = NSOpenPanel()
        panel.message = message
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if FileManager.default.fileExists(atPath: directory.path) { panel.directoryURL = directory }
        if panel.runModal() == .OK, let url = panel.url { path.wrappedValue = url.path }
    }
}
