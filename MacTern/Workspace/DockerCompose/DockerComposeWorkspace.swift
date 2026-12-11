import AppKit
import SwiftUI

struct DockerComposeWorkspace: View {
    private enum Direction: CaseIterable {
        case toCompose, toRun

        var title: LocalizedStringKey {
            switch self {
            case .toCompose: "docker run → Compose"
            case .toRun: "Compose → docker run"
            }
        }

        var inputTitle: LocalizedStringKey { self == .toCompose ? "Docker Commands" : "Compose YAML" }
        var outputTitle: LocalizedStringKey { self == .toCompose ? "Compose YAML" : "Docker Commands" }

        var example: String {
            switch self {
            case .toCompose:
                #"""
                docker run -d --name web \
                  -p 8080:80 \
                  -v ./html:/usr/share/nginx/html:ro \
                  --restart unless-stopped nginx:alpine
                """#
            case .toRun:
                """
                services:
                  web:
                    image: nginx:alpine
                    ports:
                      - "8080:80"
                    volumes:
                      - ./html:/usr/share/nginx/html:ro
                    restart: unless-stopped
                """
            }
        }
    }

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var direction = Direction.toCompose
    @State private var runDraft = ""
    @State private var composeDraft = ""
    @State private var existingCompose = ""
    @State private var indent = 2
    @State private var format = DockerRunFormat()
    @State private var result: DockerComposeResult?
    @State private var issue: String?
    @State private var copied = false
    @State private var showsOptions = false
    @State private var showsMerge = false

    private var input: Binding<String> { direction == .toCompose ? $runDraft : $composeDraft }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            HSplitView {
                sourcePane.frame(minWidth: 180, maxWidth: .infinity)
                outputPane.frame(minWidth: 180, maxWidth: .infinity)
            }
            if let issue {
                Divider()
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            } else if let result, !result.warnings.isEmpty {
                Divider()
                warnings(result.warnings)
            }
        }
        .onChange(of: direction) { clearResult() }
        .onChange(of: runDraft) { clearResult() }
        .onChange(of: composeDraft) { clearResult() }
        .onChange(of: existingCompose) { clearResult() }
        .onChange(of: indent) { clearResult() }
        .onChange(of: format) { clearResult() }
        .sheet(isPresented: $showsMerge) { mergeEditor }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack {
                Picker("Conversion Direction", selection: $direction) {
                    ForEach(Direction.allCases, id: \.self) { direction in
                        Text(direction.title).tag(direction)
                    }
                }
                .pickerStyle(.segmented)
                .appAccentTint()
                .labelsHidden()

                Button {
                    showsOptions.toggle()
                } label: {
                    Label("Conversion Options", systemImage: "slider.horizontal.3")
                        .labelStyle(.iconOnly)
                }
                .help("Conversion Options")
                .popover(isPresented: $showsOptions, arrowEdge: .bottom) { options }

                if direction == .toCompose {
                    Button {
                        showsMerge = true
                    } label: {
                        Label("Merge into Existing Compose", systemImage: existingCompose.isEmpty
                              ? "doc.badge.plus" : "doc.badge.checkmark")
                            .labelStyle(.iconOnly)
                    }
                    .help("Merge into Existing Compose")
                }
            }

            Button(action: convert) {
                Text("Convert").frame(minWidth: 104)
            }
            .buttonStyle(.borderedProminent)
            .appAccentTint()
            .keyboardShortcut(.defaultAction)
            .controlSize(.large)
            .disabled(input.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var sourcePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(direction.inputTitle).font(.headline)
                Spacer()
                Button("Use Example") { input.wrappedValue = direction.example }
                    .disabled(!input.wrappedValue.isEmpty)
                Button("Clear") { input.wrappedValue = "" }
                    .disabled(input.wrappedValue.isEmpty)
            }
            .padding(12)
            Divider()
            editor(input, label: direction.inputTitle)
        }
    }

    private var outputPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(direction.outputTitle).font(.headline)
                Spacer()
                Button(action: copyOutput) {
                    Text(copied ? LocalizedStringKey("Copied") : LocalizedStringKey("Copy"))
                }
                .disabled(result == nil)
            }
            .padding(12)
            Divider()

            if let result {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: result.text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(10)
                }
                .background(usesLiquidGlass ? Color.clear : Color(nsColor: .textBackgroundColor))
                .accessibilityLabel(direction.outputTitle)
            } else {
                ContentUnavailableView {
                    Label {
                        Text("Conversion Output")
                    } icon: {
                        Image(systemName: WorkspaceSection.dockerCompose.icon)
                            .foregroundStyle(.appAccent)
                    }
                } description: {
                    Text("Paste input and click Convert.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func editor(_ text: Binding<String>, label: LocalizedStringKey) -> some View {
        TextEditor(text: text)
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled()
            .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
            .accessibilityLabel(label)
            .padding(5)
    }

    private var options: some View {
        Form {
            if direction == .toCompose {
                Picker("YAML Indentation", selection: $indent) {
                    Text("2 Spaces").tag(2)
                    Text("4 Spaces").tag(4)
                }
            } else {
                Picker("Docker Command", selection: $format.command) {
                    ForEach(DockerRunFormat.Command.allCases, id: \.self) { command in
                        Text(verbatim: command.rawValue).tag(command)
                    }
                }
                Toggle("Multi-line Commands", isOn: $format.multiline)
                Toggle("Run in Background", isOn: $format.detached)
                    .disabled(format.command == .create)
                Toggle("Remove Containers on Exit", isOn: $format.removeOnExit)
                Toggle("Use Long Option Names", isOn: $format.longFlags)
                Toggle("Separate Option Values with =", isOn: $format.equalsSeparator)
            }
        }
        .formStyle(.columns)
        .padding(16)
    }

    private var mergeEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Merge into Existing Compose").font(.headline)
            Text("Paste a Compose file to add the generated services to it.")
                .foregroundStyle(.secondary)
            editor($existingCompose, label: "Compose YAML")
                .border(.quaternary)
            Button("Done") { showsMerge = false }
                .appAccentTint()
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 340)
    }

    private func warnings(_ warnings: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Conversion Warnings (\(warnings.count))", systemImage: "exclamationmark.triangle")
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                        Text(warning)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: min(CGFloat(warnings.count) * 24, 95))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func clearResult() {
        result = nil
        issue = nil
        copied = false
    }

    private func convert() {
        clearResult()
        do {
            switch direction {
            case .toCompose:
                result = try DockerComposeConversion.compose(from: runDraft, merging: existingCompose, indent: indent)
            case .toRun:
                result = try DockerComposeConversion.run(from: composeDraft, format: format)
            }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func copyOutput() {
        guard let result else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.text, forType: .string)
        copied = true
    }
}
