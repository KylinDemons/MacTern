import SwiftUI

struct ContainerWorkspace: View {
    private enum Page: CaseIterable, Identifiable {
        case containers, images, networks, settings

        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .containers: "Containers"
            case .images: "Images"
            case .networks: "Network"
            case .settings: "Settings"
            }
        }
    }

    private enum Sheet: Identifiable {
        case run(ContainerTarget, String)
        case pull(ContainerTarget, updating: String?)
        case endpoint(ContainerTarget)
        case cleanup(ContainerTarget, ContainerCleanup)
        case removeContainer(ContainerTarget, ManagedContainer)
        case removeImage(ContainerTarget, ManagedImage)
        case createNetwork(ContainerTarget)
        case removeNetwork(ContainerTarget, ManagedContainerNetwork)
        case inspect(ContainerTarget, id: String, name: String, kind: ContainerInspectionKind)
        case details(ManagedContainer)
        case logs(ContainerTarget, ManagedContainer)
        case output(ContainerWorkspaceModel.OperationResult)

        var id: String {
            switch self {
            case .run: "run"
            case .pull: "pull"
            case .endpoint: "endpoint"
            case .cleanup(_, let kind): "cleanup-\(kind.rawValue)"
            case .removeContainer(_, let item): "remove-container-\(item.id)"
            case .removeImage(_, let item): "remove-image-\(item.id)"
            case .createNetwork: "create-network"
            case .removeNetwork(_, let item): "remove-network-\(item.id)"
            case .inspect(_, let id, _, let kind): "inspect-\(kind.rawValue)-\(id)"
            case .details(let item): "details-\(item.id)"
            case .logs(_, let item): "logs-\(item.id)"
            case .output(let result): result.id.uuidString
            }
        }
    }

    private struct PollRequest: Equatable {
        let target: ContainerTarget
        let refreshID: UUID
    }

    let model: ContainerWorkspaceModel
    let openTerminal: (String, String) -> Void
    @State private var page = Page.containers
    @State private var sheet: Sheet?

    private var target: ContainerTarget { model.target }
    private var pollRequest: PollRequest? {
        guard page == .containers, model.operation == nil, model.connectionIssue == nil,
              model.installedEngines?.contains(target.engine) == true else { return nil }
        return PollRequest(target: target, refreshID: model.refreshID)
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            header
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            operationStatus
            Group {
                switch page {
                case .containers: containerList
                case .images: imageList
                case .networks: networkList
                case .settings: settings
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: model.refreshID) { await model.refresh() }
        .task(id: pollRequest) {
            if let pollRequest { await model.pollContainers(pollRequest.target) }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .run(let target, let image):
                ContainerRunSheet(model: model, target: target, image: image) { arguments in
                    model.perform(arguments, title: String(localized: "Run Container"), target: target, timeout: 1_200)
                }
            case .pull(let target, let imageToUpdate):
                let title: LocalizedStringResource = imageToUpdate == nil ? "Pull Image" : "Update Image"
                ContainerPullSheet(target: target, reference: imageToUpdate ?? "", title: title,
                                   actionTitle: imageToUpdate == nil ? "Pull" : "Update") { arguments in
                    model.perform(arguments, title: String(localized: title), target: target, timeout: 1_200)
                }
            case .endpoint(let target):
                ContainerEndpointSheet(target: target) { model.setEndpoint($0, for: target.engine) }
            case .cleanup(let target, let kind):
                ContainerCleanupSheet(model: model, target: target, kind: kind)
            case .removeContainer(let target, let item):
                ContainerRemovalSheet(name: item.name, isImage: false, canForce: true) { force in
                    model.perform(["rm"] + (force ? ["--force"] : []) + ["--", item.id],
                                  title: String(localized: "Remove Container"), target: target)
                }
            case .removeImage(let target, let item):
                let reference = item.reference ?? item.imageID
                ContainerRemovalSheet(name: reference, isImage: true, canForce: false) { _ in
                    model.perform(["rmi", "--", reference], title: String(localized: "Remove Image"), target: target)
                }
            case .createNetwork(let target):
                ContainerNetworkCreateSheet(target: target) { arguments in
                    model.createNetwork(arguments, target: target)
                }
            case .removeNetwork(let target, let network):
                ContainerNetworkRemovalSheet(network: network) {
                    model.removeNetwork(network, target: target)
                }
            case .inspect(let target, let id, let name, let kind):
                ContainerInspectionSheet(model: model, target: target, id: id, name: name, kind: kind)
            case .details(let item):
                ContainerDetailsSheet(item: item)
            case .logs(let target, let item):
                ContainerLogsSheet(model: model, target: target, item: item, openTerminal: openTerminal)
            case .output(let result):
                ContainerOutputSheet(title: result.title, output: result.output)
            }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                pagePicker
                runtimeStatus.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                actionButtons
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    pagePicker
                    Spacer(minLength: 0)
                    actionButtons
                }
                runtimeStatus
            }
        }
        .padding(.horizontal, 21)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private var pagePicker: some View {
        Picker("Container View", selection: $page) {
            ForEach(Page.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .appAccentTint()
        .fixedSize()
    }

    private var runtimeStatus: some View {
        let summary = runtimeSummary
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(target.engine.title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
            if let version = model.version {
                Text(version)
            }
            if !summary.isEmpty {
                Text("·").accessibilityHidden(true)
                Text(summary).lineLimit(2)
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private var actionButtons: some View {
        WorkspaceControlGroup {
            HStack(spacing: 8) {
                toolbarActions
            }
        }
        .controlSize(.regular)
        .fixedSize()
    }

    private var runtimeSummary: String {
        var values: [String] = []
        if let containers = model.containers {
            let running = containers.count { $0.state == .running }
            values.append(String(localized: "\(running) running"))
            let stopped = containers.count { $0.state.canStart || $0.state == .dead }
            if stopped > 0 { values.append(String(localized: "\(stopped) stopped")) }
        }
        if let images = model.images {
            values.append(String(localized: "\(Set(images.map(\.imageID)).count) images"))
        }
        return values.joined(separator: " · ")
    }

    @ViewBuilder private var toolbarActions: some View {
        Button {
            model.requestRefresh()
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .workspaceButtonStyle()
        .disabled(model.isRefreshing || model.operation != nil)
        .help("Refresh")
        .accessibilityLabel("Refresh")

        switch page {
        case .containers:
            Button("New Container…", systemImage: "plus") { sheet = .run(target, "") }
                .workspaceButtonStyle(prominent: true)
                .disabled(!model.canOperate)
        case .images:
            Button("Pull Image…", systemImage: "arrow.down.to.line") { sheet = .pull(target, updating: nil) }
                .workspaceButtonStyle(prominent: true)
                .disabled(!model.canOperate)
        case .networks:
            Button("New Network…", systemImage: "plus") { sheet = .createNetwork(target) }
                .workspaceButtonStyle(prominent: true)
                .disabled(!model.canManageNetworks)
        case .settings:
            EmptyView()
        }
    }

    @ViewBuilder private var operationStatus: some View {
        if let operation = model.operation {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(operation)
                Spacer()
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 21)
            .padding(.vertical, 8)
            Divider()
        } else if let result = model.operationResult {
            HStack(spacing: 8) {
                Image(systemName: result.failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(result.failed ? Color.orange : Color.green)
                    .accessibilityHidden(true)
                Text(result.failed ? "\(result.title) failed" : "\(result.title) completed")
                    .lineLimit(1)
                Spacer()
                if !result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Show Output") { sheet = .output(result) }
                }
                Button {
                    model.operationResult = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
            }
            .font(.callout)
            .padding(.horizontal, 21)
            .padding(.vertical, 8)
            Divider()
        }
    }

    @ViewBuilder private var containerList: some View {
        if let issue = model.connectionIssue ?? model.containerIssue {
            unavailable(issue)
        } else if let containers = model.containers {
            if containers.isEmpty {
                ContentUnavailableView("No Containers", systemImage: "shippingbox")
            } else {
                List(containers) { item in
                    containerRow(item)
                        .contextMenu { containerActions(item) }
                }
                .listStyle(.inset)
                .accessibilityIdentifier("container-list")
            }
        } else {
            loading
        }
    }

    private func containerRow(_ item: ManagedContainer) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name)
                    .font(.headline)
                    .lineLimit(1)
                    .help(item.name)
                Text(item.image)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(item.image)
                if !item.ports.isEmpty, item.ports != "[]" {
                    Label(item.ports, systemImage: "network")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(item.ports)
                }
                if item.state == .running {
                    ContainerLiveMetrics(model: model, containerID: item.id)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(stateColor(item.state))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(item.state.title).font(.callout.weight(.medium))
                }
                if !item.status.isEmpty {
                    Text(item.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(item.status)
                }
            }
            .frame(maxWidth: 150, alignment: .trailing)
            Menu {
                containerActions(item)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Actions for \(item.name)")
            .help("Container Actions")
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder private func containerActions(_ item: ManagedContainer) -> some View {
        if item.state.canStart {
            Button("Start", systemImage: "play") { perform("start", "Start Container", item) }
                .disabled(!model.canOperate)
        }
        if item.state == .running || item.state == .restarting {
            Button("Stop", systemImage: "stop") { perform("stop", "Stop Container", item) }
                .disabled(!model.canOperate)
            Button("Restart", systemImage: "arrow.clockwise") { perform("restart", "Restart Container", item) }
                .disabled(!model.canOperate)
        }
        if item.state == .paused {
            Button("Resume", systemImage: "play") { perform("unpause", "Resume Container", item) }
                .disabled(!model.canOperate)
        }
        if item.state == .running {
            Button("Pause", systemImage: "pause") { perform("pause", "Pause Container", item) }
                .disabled(!model.canOperate)
        }
        Divider()
        Button("Details…", systemImage: "info.circle") { sheet = .details(item) }
        Button("Inspect Configuration…", systemImage: "doc.text.magnifyingglass") {
            sheet = .inspect(target, id: item.id, name: item.name, kind: .container)
        }
        Button("Logs…", systemImage: "doc.text") { sheet = .logs(target, item) }
        if item.state == .running {
            if target.platform == .windows {
                Menu("Open Terminal", systemImage: "terminal") {
                    Button("Windows Command Prompt") {
                        openTerminal(item.name, target.command(["exec", "-it", "--", item.id, "cmd.exe"]))
                    }
                    Button("Unix Shell") {
                        openTerminal(item.name, target.command(["exec", "-it", "--", item.id, "/bin/sh"]))
                    }
                }
            } else {
                Button("Open Terminal", systemImage: "terminal") {
                    openTerminal(item.name, target.command(["exec", "-it", "--", item.id, "/bin/sh"]))
                }
            }
        }
        Divider()
        Button("Remove Container…", systemImage: "trash", role: .destructive) {
            sheet = .removeContainer(target, item)
        }
        .disabled(!model.canOperate)
    }

    private func perform(_ verb: String, _ title: LocalizedStringResource, _ item: ManagedContainer) {
        model.perform([verb, "--", item.id], title: String(localized: title), target: target)
    }

    private func stateColor(_ state: ManagedContainer.State) -> Color {
        switch state {
        case .running: .green
        case .paused, .restarting, .stopping, .removing: .orange
        case .dead: .red
        default: .secondary
        }
    }

    @ViewBuilder private var imageList: some View {
        if let issue = model.connectionIssue ?? model.imageIssue {
            unavailable(issue)
        } else if let images = model.images {
            if images.isEmpty {
                ContentUnavailableView("No Images", systemImage: "square.stack.3d.up")
            } else {
                Table(images) {
                    TableColumn("Image") { image in
                        VStack(alignment: .leading, spacing: 3) {
                            if let reference = image.reference {
                                Text(reference).lineLimit(1).help(reference)
                            } else {
                                Text("Untagged Image")
                            }
                            Text(image.shortID)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .help(image.imageID)
                        }
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .contextMenu { imageActions(image) }
                    }
                    .width(min: 155, ideal: 320)
                    TableColumn("Size") { image in
                        Text(image.size).monospacedDigit()
                    }
                    .width(min: 60, ideal: 85)
                    TableColumn("Created") { image in
                        let created = ContainerCreationTime.display(image.created)
                        Text(created).monospacedDigit().lineLimit(1).help(created)
                    }
                    .width(min: 100, ideal: 190)
                    TableColumn("") { image in
                        Menu {
                            imageActions(image)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(!model.canOperate)
                        .accessibilityLabel("Actions for \(image.reference ?? image.shortID)")
                        .help("Image Actions")
                    }
                    .width(32)
                }
                .alternatingRowBackgrounds(.disabled)
                .accessibilityIdentifier("container-image-table")
            }
        } else {
            loading
        }
    }

    @ViewBuilder private func imageActions(_ image: ManagedImage) -> some View {
        if let reference = image.reference {
            Button("Update Image…", systemImage: "arrow.down.to.line") { sheet = .pull(target, updating: reference) }
                .disabled(!model.canOperate)
            Button("Run Container…", systemImage: "plus") { sheet = .run(target, reference) }
                .disabled(!model.canOperate)
        }
        Button("Inspect Configuration…", systemImage: "doc.text.magnifyingglass") {
            sheet = .inspect(target, id: image.imageID, name: image.reference ?? image.shortID, kind: .image)
        }
        Button("Remove Image…", systemImage: "trash", role: .destructive) {
            sheet = .removeImage(target, image)
        }
        .disabled(!model.canOperate)
    }

    @ViewBuilder private var networkList: some View {
        if let issue = model.connectionIssue {
            unavailable(issue)
        } else if model.installedEngines?.contains(target.engine) == true {
            let networkTarget = target
            ContainerNetworkList(model: model, target: networkTarget) { network in
                sheet = .inspect(networkTarget, id: network.id, name: network.name, kind: .network)
            } remove: { network in
                sheet = .removeNetwork(networkTarget, network)
            }
        } else {
            loading
        }
    }

    private var settings: some View {
        Form {
            Section("Container Engine") {
                Picker("Engine", selection: Binding(get: { model.preferredEngine }, set: model.selectEngine)) {
                    Text("Automatic").tag(Optional<ContainerEngine>.none)
                    ForEach(ContainerEngine.allCases) { engine in
                        Text(engine.title).tag(Optional(engine))
                    }
                }
                .disabled(model.operation != nil)
                LabeledContent(target.engine.hostVariable) {
                    HStack(spacing: 10) {
                        if target.endpoint.isEmpty {
                            Text("Default").foregroundStyle(.secondary)
                        } else {
                            Text(target.endpoint)
                                .foregroundStyle(.secondary)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(target.endpoint)
                        }
                        Button("Edit…") { sheet = .endpoint(target) }
                            .workspaceButtonStyle()
                            .disabled(model.operation != nil)
                    }
                }
                if let issue = model.connectionIssue ?? model.containerIssue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Section("Storage") {
                LabeledContent("Reclaimable Space") {
                    if let bytes = model.reclaimableBytes {
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                            .monospacedDigit()
                    } else {
                        Text("—").foregroundStyle(.secondary)
                    }
                }
                if target.platform != .windows {
                    WorkspaceControlGroup {
                        HStack(spacing: 8) {
                            ForEach(ContainerCleanup.allCases) { kind in
                                Button {
                                    sheet = .cleanup(target, kind)
                                } label: {
                                    Label { Text(kind.title) } icon: { Image(systemName: kind.icon) }
                                }
                                .workspaceButtonStyle()
                            }
                        }
                    }
                    .disabled(!model.canOperate)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var loading: some View {
        ProgressView("Loading Container Engine…").frame(maxHeight: .infinity)
    }

    private func unavailable(_ issue: String) -> some View {
        ContentUnavailableView {
            Label("Container Engine Unavailable", systemImage: "exclamationmark.circle")
        } description: {
            Text(issue).textSelection(.enabled)
        } actions: {
            Button("Container Settings") { page = .settings }
                .workspaceButtonStyle()
        }
    }
}

private struct ContainerLiveMetrics: View {
    let model: ContainerWorkspaceModel
    let containerID: String

    var body: some View {
        if let metrics = model.metrics[String(containerID.prefix(12))] {
            HStack(spacing: 10) {
                Text("CPU \(metrics.cpu)")
                Text("Memory \(metrics.memory)")
                if let received = metrics.received, let sent = metrics.sent {
                    Label(received, systemImage: "arrow.down")
                        .accessibilityLabel("Received \(received)")
                    Label(sent, systemImage: "arrow.up")
                        .accessibilityLabel("Sent \(sent)")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}
