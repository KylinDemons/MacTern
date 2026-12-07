import AppKit
import SwiftUI

struct ContainerRunSheet: View {
    let target: ContainerTarget
    let run: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var image: String
    @State private var name = ""
    @State private var options = ""
    @State private var command = ""

    init(target: ContainerTarget, image: String, run: @escaping ([String]) -> Void) {
        self.target = target
        self.run = run
        _image = State(initialValue: image)
    }

    private var arguments: [String]? {
        let image = image.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty, !image.contains(where: { $0.isWhitespace || $0 == "\u{0}" }),
              !name.contains(where: { $0.isWhitespace || $0 == "\u{0}" }),
              !options.contains("\u{0}"), !command.contains("\u{0}"),
              let options = try? DockerComposeShell.arguments(in: options),
              let command = try? DockerComposeShell.arguments(in: command),
              !options.contains("--") else { return nil }

        var arguments = ["run"] + options + ["--detach"]
        if !name.isEmpty { arguments += ["--name", name] }
        return arguments + ["--", image] + command
    }

    var body: some View {
        ContainerSheet("New Container") {
            Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 9) {
                field("Image", text: $image, example: "nginx:latest")
                field("Name (Optional)", text: $name)
                field("Run Options", text: $options, example: "-p 8080:80 --restart unless-stopped")
                field("Command and Arguments", text: $command, example: "/bin/sh -c 'echo ready'")
            }
            ContainerCommandPreview(command: arguments.map { target.command($0) })
        } actions: {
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

    private func field(_ label: LocalizedStringResource, text: Binding<String>, example: String = "") -> some View {
        GridRow {
            Text(label)
            TextField(String(localized: label), text: text, prompt: Text(verbatim: example))
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel(Text(label))
        }
    }
}

struct ContainerPullSheet: View {
    let target: ContainerTarget
    let pull: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reference: String

    init(target: ContainerTarget, reference: String, pull: @escaping ([String]) -> Void) {
        self.target = target
        self.pull = pull
        _reference = State(initialValue: reference)
    }

    private var arguments: [String]? {
        let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0 == "\u{0}" }) else { return nil }
        return ["pull", "--", value]
    }

    var body: some View {
        ContainerSheet("Pull Image") {
            TextField("Image", text: $reference, prompt: Text(verbatim: "registry.example.com/project/image:tag"))
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("Image")
            ContainerCommandPreview(command: arguments.map { target.command($0) })
        } actions: {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Pull") {
                guard let arguments else { return }
                dismiss()
                pull(arguments)
            }
            .keyboardShortcut(.defaultAction)
            .workspaceButtonStyle(prominent: true)
            .disabled(arguments == nil)
        }
    }
}

struct ContainerEndpointSheet: View {
    let target: ContainerTarget
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint: String

    init(target: ContainerTarget, save: @escaping (String) -> Void) {
        self.target = target
        self.save = save
        _endpoint = State(initialValue: target.endpoint)
    }

    var body: some View {
        ContainerSheet("Edit \(target.engine.hostVariable)") {
            Text("This endpoint is used by \(target.engine.title) on the SSH host. Leave it blank to use the engine’s default.")
                .foregroundStyle(.secondary)
            TextField("Engine Endpoint", text: $endpoint, prompt: Text(target.engine.endpointExample))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
        } actions: {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Save") {
                dismiss()
                save(endpoint)
            }
            .keyboardShortcut(.defaultAction)
            .workspaceButtonStyle(prominent: true)
            .disabled(endpoint.rangeOfCharacter(from: .controlCharacters) != nil)
        }
    }
}

struct ContainerCleanupSheet: View {
    private struct Request: Equatable {
        var includesMore = false
        var revision = UUID()
    }

    let model: ContainerWorkspaceModel
    let target: ContainerTarget
    let kind: ContainerCleanup
    @Environment(\.dismiss) private var dismiss
    @State private var request = Request()
    @State private var preview: ContainerCleanupPlan?
    @State private var issue: String?
    @State private var confirmation: ContainerCleanupPlan?

    private var reviewedPlan: ContainerCleanupPlan? {
        guard let preview, preview.includesMore == request.includesMore else { return nil }
        return preview
    }

    var body: some View {
        ContainerSheet(confirmation == nil ? kind.title : "Confirm Cleanup") {
            Text(verbatim: "\(model.host.name) · \(target.engine.title)")
                .font(.callout)
                .foregroundStyle(.secondary)
            Label("Cleanup is permanent.", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(kind.warning)
                .foregroundStyle(.secondary)
            if let scope = kind.expandedScope {
                Toggle(isOn: $request.includesMore) { Text(scope) }
                    .disabled(confirmation != nil)
            }
            if let plan = confirmation ?? reviewedPlan {
                cleanupList(plan)
            } else if let issue {
                Text(issue).textSelection(.enabled)
                Button("Retry") { request.revision = UUID() }
                    .workspaceButtonStyle()
            } else {
                ProgressView("Finding Items to Clean Up…").controlSize(.small)
            }
        } actions: {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            if let confirmation {
                Button("Back") { self.confirmation = nil }
                    .workspaceButtonStyle()
                Button("Prune", role: .destructive) {
                    dismiss()
                    model.cleanUp(confirmation, target: target)
                }
                .tint(.red)
                .workspaceButtonStyle()
                .disabled(!model.canOperate)
            } else {
                Button("Continue…") { confirmation = reviewedPlan }
                    .workspaceButtonStyle(prominent: true)
                    .disabled(reviewedPlan?.items.isEmpty != false || !model.canOperate)
            }
        }
        .task(id: request) {
            let current = request
            preview = nil
            issue = nil
            do {
                let plan = try await model.cleanupPreview(kind, target: target, includesMore: current.includesMore)
                guard !Task.isCancelled, current == request else { return }
                preview = plan
            } catch {
                guard !Task.isCancelled, current == request else { return }
                issue = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func cleanupList(_ plan: ContainerCleanupPlan) -> some View {
        if plan.items.isEmpty {
            Text("No items to clean up.").foregroundStyle(.secondary)
        } else {
            Text("Items to Clean Up (\(plan.items.count))")
                .font(.callout.weight(.medium))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(plan.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.callout.weight(.medium))
                            Text(item.detail)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .textSelection(.enabled)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        Divider()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: CGFloat(min(plan.items.count, 5)) * 47)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary).allowsHitTesting(false) }
        }
    }
}

struct ContainerRemovalSheet: View {
    let name: String
    let isImage: Bool
    let canForce: Bool
    let remove: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var force = false

    var body: some View {
        ContainerSheet(isImage ? "Remove Image" : "Remove Container") {
            Text(name).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            if isImage {
                Text("Remove this image reference from the selected engine.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Removing the container also removes its writable layer.")
                    .foregroundStyle(.secondary)
            }
            if canForce { Toggle("Force Removal", isOn: $force) }
        } actions: {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Remove", role: .destructive) {
                dismiss()
                remove(force)
            }
            .tint(.red)
            .workspaceButtonStyle()
        }
    }
}

struct ContainerLogsSheet: View {
    private struct Request: Hashable {
        var lines = ContainerLogLines.threeHundred
        var timestamps = false
        var revision = UUID()
    }

    let model: ContainerWorkspaceModel
    let target: ContainerTarget
    let item: ManagedContainer
    let openTerminal: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var request = Request()
    @State private var output: String?
    @State private var issue: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Container Logs").font(.title2.weight(.semibold))
                    Text(item.name).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Picker("Lines", selection: $request.lines) {
                    ForEach(ContainerLogLines.allCases, id: \.self) { lines in
                        if lines == .asManyAsPossible {
                            Text("As Many as Possible").tag(lines)
                        } else {
                            Text(lines.rawValue, format: .number).tag(lines)
                        }
                    }
                }
                .fixedSize()
                .help("As Many as Possible uses available memory on this Mac to load recent logs.")
                Toggle("Timestamps", isOn: $request.timestamps)
                Button {
                    request.revision = UUID()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .workspaceButtonStyle()
                .accessibilityLabel("Refresh")
                .help("Refresh")
            }
            Group {
                if let issue {
                    ContentUnavailableView {
                        Label("Logs Unavailable", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(issue).textSelection(.enabled)
                    }
                } else if let output, !output.isEmpty {
                    LogTextView(output: output)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
                } else if loading {
                    ProgressView("Loading Logs…")
                } else {
                    ContentUnavailableView("No Logs", systemImage: "doc.text")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Button("Follow in Terminal", systemImage: "terminal") {
                    let lines = request.lines.tailLines(byteLimit: request.lines.byteLimit)
                    dismiss()
                    openTerminal(String(localized: "\(item.name) Logs"), target.logsCommand(
                        item.id, lines: lines, timestamps: request.timestamps, follow: true
                    ))
                }
                .workspaceButtonStyle()
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .workspaceButtonStyle(prominent: true)
            }
        }
        .padding(20)
        .frame(minWidth: 610, idealWidth: 740, minHeight: 365, idealHeight: 475)
        .task(id: request) {
            let request = request
            loading = true
            issue = nil
            do {
                let text = try await model.readLogs(item.id, target: target, lines: request.lines, timestamps: request.timestamps)
                guard !Task.isCancelled else { return }
                output = text
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            loading = false
        }
    }
}

struct ContainerDetailsSheet: View {
    let item: ManagedContainer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ContainerSheet("Container Details") {
            Text(item.name).font(.headline)
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 9) {
                field("Container ID", item.id)
                field("Image", item.image)
                field("Command", item.command)
                field("Created", ContainerCreationTime.display(item.created))
                field("Status", item.status)
                if !item.ports.isEmpty { field("Ports", item.ports) }
            }
        } actions: {
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .workspaceButtonStyle(prominent: true)
        }
    }

    private func field(_ label: LocalizedStringResource, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(4)
                .textSelection(.enabled)
        }
    }
}

struct ContainerOutputSheet: View {
    let title: String
    let output: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.semibold))
            ContainerOutputView(output: output)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .workspaceButtonStyle(prominent: true)
            }
        }
        .padding(20)
        .frame(minWidth: 530, idealWidth: 670, minHeight: 275, idealHeight: 400)
    }
}

private struct ContainerOutputView: View {
    let output: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(output)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
    }
}

private struct ContainerCommandPreview: View {
    let command: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Command Preview").font(.callout.weight(.medium)).foregroundStyle(.secondary)
            ScrollView {
                Text(command ?? "—")
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
            }
            .frame(height: 65)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary).allowsHitTesting(false) }
        }
    }
}

private struct ContainerSheet<Content: View, Actions: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions

    init(_ title: LocalizedStringResource, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.title = title
        self.content = content
        self.actions = actions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.semibold))
            content()
            HStack(spacing: 8) {
                Spacer()
                actions()
            }
            .padding(.top, 4)
        }
        .padding(21)
        .frame(width: 525)
    }
}
