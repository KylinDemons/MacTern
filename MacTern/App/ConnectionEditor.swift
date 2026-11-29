import AppKit
import SwiftUI

struct ConnectionEditor: View {
    let draft: ConnectionDraft
    let save: (HostProfile) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var profile: HostProfile
    @State private var port: String
    @State private var devices: [SerialDevice] = []
    @State private var error: String?

    init(draft: ConnectionDraft, save: @escaping (HostProfile) throws -> Void) {
        self.draft = draft
        self.save = save
        _profile = State(initialValue: draft.profile)
        _port = State(initialValue: draft.profile.port.map(String.init) ?? "")
    }

    private var preparedProfile: HostProfile {
        var edited = profile
        edited.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.address = profile.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if edited.address.hasPrefix("["), edited.address.hasSuffix("]") {
            edited.address = String(edited.address.dropFirst().dropLast())
        }
        edited.user = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.jump = profile.jump.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.port = port.isEmpty ? nil : Int(port)
        return edited
    }

    private var validation: String? {
        if profile.kind == .ssh, !port.isEmpty, Int(port) == nil {
            return String(localized: "Enter a numeric SSH port.")
        }
        return preparedProfile.validationMessage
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
                            Text("Serial").tag(HostKind.serial)
                        }
                    }
                    TextField("Name", text: $profile.name,
                              prompt: profile.kind == .ssh ? Text("Production server") : Text("Switch console"))
                }

                if profile.kind == .ssh {
                    Section("SSH") {
                        TextField("Host", text: $profile.address, prompt: Text("Hostname, IP, or SSH config alias"))
                        TextField("User", text: $profile.user, prompt: Text("From SSH config"))
                        TextField("Port", text: $port, prompt: Text("From SSH config"))
                        TextField("Jump host", text: $profile.jump, prompt: Text("Optional"))
                        LabeledContent("Identity file") {
                            HStack {
                                if !profile.identityPath.isEmpty {
                                    Text(URL(fileURLWithPath: profile.identityPath).lastPathComponent)
                                        .lineLimit(1)
                                        .help(profile.identityPath)
                                    Button("Clear", systemImage: "xmark.circle") { profile.identityPath = "" }
                                        .labelStyle(.iconOnly)
                                        .buttonStyle(.borderless)
                                }
                                Button("Choose…", action: selectIdentity)
                                    .workspaceButtonStyle()
                            }
                        }
                    }
                } else {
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
            Divider()
            HStack {
                if let message = error ?? validation {
                    Text(message).font(.caption).foregroundStyle(error == nil ? Color.secondary : .red)
                }
                Spacer()
                WorkspaceControlGroup {
                    HStack(spacing: 8) {
                        Button("Cancel") { dismiss() }
                            .workspaceButtonStyle()
                            .keyboardShortcut(.cancelAction)
                        Button("Save") {
                            do { try save(preparedProfile) } catch { self.error = error.localizedDescription }
                        }
                        .workspaceButtonStyle(prominent: true)
                        .keyboardShortcut(.defaultAction)
                        .disabled(validation != nil)
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 504, height: profile.kind == .ssh ? 463 : 520)
        .task(id: profile.kind) {
            guard profile.kind == .serial else { return }
            while !Task.isCancelled {
                devices = SerialDevice.available().filter { $0.path != "/dev/cu.debug-console" }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
    }

    private func selectIdentity() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Select an SSH private key file. OpenSSH handles authentication.")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if FileManager.default.fileExists(atPath: directory.path) { panel.directoryURL = directory }
        if panel.runModal() == .OK, let url = panel.url { profile.identityPath = url.path }
    }
}
