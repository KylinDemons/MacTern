import SwiftUI

struct ContainerRunSheet: View {
    private enum Page: CaseIterable {
        case general, network, storage, environment, advanced

        var title: LocalizedStringResource {
            switch self {
            case .general: "General"
            case .network: "Network"
            case .storage: "Storage"
            case .environment: "Environment"
            case .advanced: "Advanced"
            }
        }
    }

    let model: ContainerWorkspaceModel
    let target: ContainerTarget
    let run: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var configuration: ContainerRunConfiguration
    @State private var page = Page.general
    @State private var networks: [String] = []
    @State private var volumes: [String] = []
    @State private var showsValues = false
    @State private var showsPreview = false

    init(model: ContainerWorkspaceModel, target: ContainerTarget, image: String, run: @escaping ([String]) -> Void) {
        self.model = model
        self.target = target
        self.run = run
        _configuration = State(initialValue: ContainerRunConfiguration(image: image))
    }

    var body: some View {
        let validation = Result { try configuration.arguments(for: target.engine) }
        let arguments = try? validation.get()
        VStack(spacing: 0) {
            HStack {
                Text("New Container").font(.title2.weight(.semibold))
                Spacer()
                Text(target.engine.title).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            Picker("Container Configuration", selection: $page) {
                ForEach(Page.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .appAccentTint()
            .labelsHidden()
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            Divider()
            Form {
                switch page {
                case .general: general
                case .network: network
                case .storage: storage
                case .environment: environment
                case .advanced: advanced
                }
            }
            .formStyle(.grouped)
            .id(page)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if case .failure(let issue) = validation {
                    Label(issue.localizedDescription, systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Command Preview", systemImage: "text.page") { showsPreview.toggle() }
                        .workspaceButtonStyle()
                        .disabled(arguments == nil)
                        .popover(isPresented: $showsPreview, arrowEdge: .top) {
                            ContainerCommandPreview(command: arguments.map { target.command($0) })
                                .padding(15)
                                .frame(width: 550)
                        }
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Run") {
                        guard let arguments else { return }
                        dismiss()
                        run(arguments)
                    }
                    .keyboardShortcut(.defaultAction)
                    .workspaceButtonStyle(prominent: true)
                    .disabled(arguments == nil)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 13)
        }
        .frame(minWidth: 680, idealWidth: 740, minHeight: 480, idealHeight: 545)
        .task {
            let loadedNetworks = await model.namesForRunForm("network", target: target)
            guard !Task.isCancelled else { return }
            networks = loadedNetworks
        }
        .task {
            let loadedVolumes = await model.namesForRunForm("volume", target: target)
            guard !Task.isCancelled else { return }
            volumes = loadedVolumes
        }
    }

    @ViewBuilder private var general: some View {
        Section("Image") {
            LabeledContent("Image") {
                choiceField("Image", value: $configuration.image, example: "nginx:latest",
                            choices: model.images?.compactMap(\.reference).sorted() ?? [], menuLabel: "Choose an Image")
            }
            TextField("Name (Optional)", text: $configuration.name, prompt: Text(verbatim: "web"))
            Picker("Image Pull Policy", selection: $configuration.pullPolicy) {
                ForEach(ContainerRunConfiguration.PullPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        }
        Section("Lifecycle") {
            Picker("Restart Policy", selection: $configuration.restartPolicy) {
                ForEach(ContainerRunConfiguration.RestartPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(configuration.removeOnExit)
            Toggle("Remove Container on Exit", isOn: $configuration.removeOnExit)
                .disabled(configuration.restartPolicy != .no)
        }
    }

    private var network: some View {
        Group {
            Section("Network") {
                Picker("Network", selection: $configuration.network) {
                    Text("Default").tag("")
                    ForEach(networks, id: \.self) { name in
                        Text(verbatim: name).tag(name)
                    }
                }
                .pickerStyle(.menu)
                TextField("Hostname", text: $configuration.hostname, prompt: Text("Default"))
            }
            Section("Published Ports") {
                Toggle("Automatically Publish Exposed Ports", isOn: $configuration.publishAll)
                ForEach($configuration.ports) { $port in
                    HStack(spacing: 8) {
                        field("Bind Address", value: $port.hostAddress).frame(minWidth: 115)
                        field("Host Port", value: $port.hostPort).frame(width: 95)
                        field("Container Port", value: $port.containerPort).frame(width: 95)
                        Picker("Protocol", selection: $port.transport) {
                            ForEach(ContainerRunConfiguration.Port.Transport.allCases, id: \.self) {
                                Text($0.rawValue.uppercased()).tag($0)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        removeButton { configuration.ports.removeAll { $0.id == port.id } }
                    }
                }
                Button("Add Port Mapping", systemImage: "plus") { configuration.ports.append(.init()) }
                if !configuration.ports.isEmpty {
                    Text("A blank bind address uses all interfaces. A blank host port is assigned automatically.")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
            }
        }
    }

    private var storage: some View {
        Section("Mounts") {
            ForEach($configuration.mounts) { $mount in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("Mount Type", selection: $mount.kind) {
                            ForEach(ContainerRunConfiguration.Mount.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Spacer()
                        Toggle("Read Only", isOn: $mount.readOnly)
                        removeButton { configuration.mounts.removeAll { $0.id == mount.id } }
                    }
                    HStack(spacing: 8) {
                        if mount.kind == .volume {
                            choiceField("Volume Name", value: $mount.source, choices: volumes, menuLabel: "Choose a Volume")
                        } else {
                            field("Absolute Path on Host", value: $mount.source)
                        }
                        field("Container Path", value: $mount.destination)
                    }
                }
                .padding(.vertical, 3)
            }
            Button("Add Mount", systemImage: "plus") { configuration.mounts.append(.init()) }
        }
    }

    private var environment: some View {
        Group {
            Section("Environment Variables") {
                ForEach($configuration.environment) { $row in
                    HStack(spacing: 8) {
                        field("Name", value: $row.name)
                        if showsValues {
                            field("Value", value: $row.value)
                        } else {
                            SecureField("Value", text: $row.value)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                        removeButton { configuration.environment.removeAll { $0.id == row.id } }
                    }
                }
                Button("Add Environment Variable", systemImage: "plus") { configuration.environment.append(.init()) }
                if !configuration.environment.isEmpty {
                    Toggle("Show Values", isOn: $showsValues)
                }
            }
            Section("Labels") {
                ForEach($configuration.labels) { $row in
                    HStack(spacing: 8) {
                        field("Name", value: $row.name)
                        field("Value", value: $row.value)
                        removeButton { configuration.labels.removeAll { $0.id == row.id } }
                    }
                }
                Button("Add Label", systemImage: "plus") { configuration.labels.append(.init()) }
            }
        }
    }

    private var advanced: some View {
        Group {
            Section("Startup") {
                TextField("Entrypoint", text: $configuration.entrypoint, prompt: Text("Default"))
                TextField("Command and Arguments", text: $configuration.command, prompt: Text("Default"))
                TextField("Working Directory", text: $configuration.workingDirectory, prompt: Text("Default"))
                TextField("User", text: $configuration.user, prompt: Text("Default"))
                Toggle("Run an Init Process", isOn: $configuration.useInit)
                Toggle("Read-Only Root Filesystem", isOn: $configuration.readOnly)
            }
            Section("Resources") {
                TextField("CPU Limit (Cores)", text: $configuration.cpus, prompt: Text("Unlimited"))
                TextField("Memory Limit (MiB)", text: $configuration.memoryMiB, prompt: Text("Unlimited"))
                Toggle("Use All NVIDIA GPUs", isOn: $configuration.allGPUs)
                    .help("The host must have NVIDIA container support configured.")
            }
            Section {
                TextField("Run Options", text: $configuration.options, prompt: Text(verbatim: "--shm-size 256m"))
            }
        }
    }

    private func choiceField(_ label: LocalizedStringResource, value: Binding<String>, example: String? = nil,
                             choices: [String], menuLabel: LocalizedStringResource) -> some View {
        HStack(spacing: 4) {
            field(label, value: value, prompt: example.map { Text(verbatim: $0) })
            if !choices.isEmpty {
                Menu {
                    ForEach(choices, id: \.self) { choice in
                        Button(choice) { value.wrappedValue = choice }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down").accessibilityLabel(Text(menuLabel))
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .help(Text(menuLabel))
            }
        }
    }

    private func field(_ label: LocalizedStringResource, value: Binding<String>, prompt: Text? = nil) -> some View {
        TextField(String(localized: label), text: value, prompt: prompt)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
    }

    private func removeButton(action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Image(systemName: "minus.circle").accessibilityLabel("Remove Row")
        }
        .buttonStyle(.borderless)
        .help("Remove Row")
    }
}
