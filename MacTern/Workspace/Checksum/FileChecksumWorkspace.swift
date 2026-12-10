import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileChecksumWorkspace: View {
    private struct Source: Equatable, Sendable {
        enum Kind: Sendable { case file, folder, other }

        let url: URL
        let kind: Kind
    }

    private struct FolderManifest {
        let url: URL
        let files: [ChecksumManifest.File]
    }

    private enum ImportedManifest: Sendable {
        case checksum(FileChecksum.Digest)
        case files([ChecksumManifest.File])
    }

    private enum ManifestError {
        case importing(String)
        case exporting(String)

        var title: LocalizedStringKey {
            switch self {
            case .importing: "Couldn’t Import Checksum File"
            case .exporting: "Couldn’t Export Checksum Manifest"
            }
        }

        var message: String {
            switch self {
            case .importing(let message), .exporting(let message): message
            }
        }
    }

    private struct Row: Identifiable, Sendable {
        let id = UUID()
        let path: String
        let digest: FileChecksum.Digest?
        let error: String?
        var verification: FileChecksum.Verification?
    }

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @State private var source: Source?
    @State private var algorithm: FileChecksum.Algorithm? = .sha256
    @State private var expectedChecksum = ""
    @State private var folderManifest: FolderManifest?
    @State private var manifestImport: Task<Void, Never>?
    @State private var isExporting = false
    @State private var manifestError: ManifestError?
    @State private var checksumTask: Task<Void, Never>?
    @State private var rows: [Row] = []
    @State private var selection: Row.ID?
    @State private var completedFiles = 0
    @State private var failures = 0
    @State private var hasStarted = false
    @State private var stopped = false

    private let section = WorkspaceSection.fileChecksum
    private var isCalculating: Bool { checksumTask != nil }
    private var isVerifyingFolder: Bool { folderManifest != nil }
    private var canExport: Bool {
        !isCalculating && !stopped && !isVerifyingFolder && manifestImport == nil && completedFiles > 0
    }

    private var matchedAlgorithms: [FileChecksum.Algorithm]? {
        guard source?.kind == .file, !isCalculating else { return nil }
        let expected = expectedChecksum.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty else { return nil }
        let digests = rows.compactMap(\.digest)
        guard !digests.isEmpty else { return nil }
        return digests
            .filter { $0.value.caseInsensitiveCompare(expected) == .orderedSame }
            .map(\.algorithm)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if hasStarted {
                if let matchedAlgorithms {
                    comparisonStatus(matchedAlgorithms)
                    Divider()
                }
                results
                Divider()
                status
            } else {
                introduction
            }
        }
        .onChange(of: source) {
            expectedChecksum = ""
            folderManifest = nil
            clearResults()
        }
        .onChange(of: algorithm) { clearResults() }
        .onDisappear {
            checksumTask?.cancel()
            manifestImport?.cancel()
        }
        .alert(manifestError?.title ?? "Checksum Manifest", isPresented: Binding(
            get: { manifestError != nil },
            set: { if !$0 { manifestError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(manifestError?.message ?? "")
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                LabeledContent("File or Folder") {
                    HStack {
                        Button("Choose…", action: chooseSource)
                        if let source {
                            Text(verbatim: source.url.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                                .help(source.url.path)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !isVerifyingFolder {
                    Picker("Algorithm", selection: $algorithm) {
                        ForEach(FileChecksum.Algorithm.allCases, id: \.self) { algorithm in
                            Text(verbatim: algorithm.rawValue).tag(Optional(algorithm))
                        }
                        Divider()
                        Text("All Algorithms").tag(nil as FileChecksum.Algorithm?)
                    }
                    .pickerStyle(.menu)
                }
                if source?.kind == .file {
                    LabeledContent("Expected Checksum (Optional)") {
                        HStack {
                            TextField(
                                "Expected Checksum (Optional)",
                                text: $expectedChecksum,
                                prompt: Text("Paste a checksum")
                            )
                                .labelsHidden()
                                .autocorrectionDisabled()
                            Button("Import…", action: chooseManifest)
                                .help("Import a Checksum File")
                        }
                    }
                } else if source?.kind == .folder {
                    LabeledContent("Checksum Manifest (Optional)") {
                        HStack {
                            Button("Import…", action: chooseManifest)
                            if let folderManifest {
                                Text(verbatim: folderManifest.url.lastPathComponent)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(folderManifest.url.path)
                                Button("Clear") {
                                    self.folderManifest = nil
                                    clearResults()
                                }
                            }
                            Spacer()
                        }
                    }
                }
            }
            .formStyle(.columns)
            .accessibilityElement(children: .contain)
            .onSubmit(startChecksum)
            .disabled(isCalculating || manifestImport != nil)

            Group {
                if isCalculating {
                    Button {
                        checksumTask?.cancel()
                    } label: {
                        Text("Stop").frame(minWidth: 104)
                    }
                    .keyboardShortcut(.cancelAction)
                } else if manifestImport != nil {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Importing Checksum File")
                } else {
                    Button(action: startChecksum) {
                        Group {
                            if isVerifyingFolder {
                                Text("Verify Files")
                            } else {
                                Text("Calculate Checksums")
                            }
                        }
                        .frame(minWidth: 104)
                    }
                    .buttonStyle(.borderedProminent)
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
                    .disabled(source == nil)
                }
            }
            .controlSize(.large)
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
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
            Text("Calculate checksums for a file or for every file in a folder and its subfolders to verify file integrity.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func comparisonStatus(_ matches: [FileChecksum.Algorithm]) -> some View {
        Label {
            if matches.isEmpty {
                Text("Checksum Does Not Match")
            } else if algorithm == nil {
                Text("Checksum Matches (\(matches.map(\.rawValue).joined(separator: ", ")))")
            } else {
                Text("Checksum Matches")
            }
        } icon: {
            Image(systemName: matches.isEmpty ? "xmark.circle.fill" : "checkmark.circle.fill")
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(matches.isEmpty ? Color.red : Color.green)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var results: some View {
        if isVerifyingFolder {
            resultTable {
                filePathColumn
                algorithmColumn
                verificationColumn
                checksumColumn
            }
        } else {
            resultTable {
                filePathColumn
                algorithmColumn
                checksumColumn
            }
        }
    }

    private func resultTable<Columns: TableColumnContent<Row, Never>>(
        @TableColumnBuilder<Row, Never> columns: () -> Columns
    ) -> some View {
        Table(rows, selection: $selection, columns: columns)
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(usesLiquidGlass ? .hidden : .automatic)
        .contextMenu(forSelectionType: Row.ID.self) { ids in
            if let id = ids.first, let digest = rows.first(where: { $0.id == id })?.digest {
                Button("Copy Checksum") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(digest.value, forType: .string)
                }
            }
        }
        .onCopyCommand {
            guard let selection, let digest = rows.first(where: { $0.id == selection })?.digest else { return [] }
            return [NSItemProvider(object: digest.value as NSString)]
        }
        .overlay {
            if !isCalculating, !stopped, rows.isEmpty {
                ContentUnavailableView("No Files Found", systemImage: section.icon)
            }
        }
    }

    private var filePathColumn: some TableColumnContent<Row, Never> {
        TableColumn("File Path") { (row: Row) in
            Text(verbatim: row.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)
        }
        .width(min: 115, ideal: isVerifyingFolder ? 210 : 185)
    }

    private var algorithmColumn: some TableColumnContent<Row, Never> {
        TableColumn("Algorithm") { (row: Row) in
            Text(verbatim: (row.digest ?? row.verification?.expected)?.algorithm.rawValue ?? "")
        }
        .width(min: 80, ideal: 88, max: 125)
    }

    private var verificationColumn: some TableColumnContent<Row, Never> {
        TableColumn("Status") { (row: Row) in
            if let verification = row.verification {
                verificationStatus(verification)
            }
        }
        .width(min: 115, ideal: 135)
    }

    private var checksumColumn: some TableColumnContent<Row, Never> {
        TableColumn("Checksum") { (row: Row) in
            if let digest = row.digest {
                Text(verbatim: digest.value)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(digest.value)
            } else if let error = row.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .help(error)
            }
        }
        .width(min: 160, ideal: isVerifyingFolder ? 400 : 535)
    }

    @ViewBuilder
    private func verificationStatus(_ result: FileChecksum.Verification) -> some View {
        switch result.outcome {
        case .calculated(let actual):
            let matches = result.expected.value.caseInsensitiveCompare(actual.value) == .orderedSame
            Group {
                if matches {
                    Label("Match", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Label("Mismatch", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                }
            }
            .help("Expected checksum \(result.expected.value)")
        case .missing:
            Label("File Missing", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
        case .unreadable(let error):
            Label("Could Not Read File", systemImage: "exclamationmark.circle")
                .foregroundStyle(.red)
                .lineLimit(1)
                .help(error)
        }
    }

    private var status: some View {
        HStack(spacing: 8) {
            if isCalculating {
                ProgressView().controlSize(.small).accessibilityLabel("Calculating Checksums")
                Text("Calculating Checksums")
            } else if stopped {
                Text("Calculation Stopped")
            } else if canExport {
                exportControl
                    .disabled(isExporting)
            }
            Spacer()
            Group {
                if isVerifyingFolder {
                    Text("Compared \(rows.count) entries")
                } else {
                    Text("Checksummed \(completedFiles) files")
                }
            }
            .monospacedDigit()
            if failures > 0 {
                Label("\(failures) errors", systemImage: "exclamationmark.circle")
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var exportControl: some View {
        if let algorithm {
            Button("Export Manifest…", systemImage: "square.and.arrow.up") {
                exportManifest(for: algorithm)
            }
        } else {
            Menu {
                ForEach(FileChecksum.Algorithm.allCases, id: \.self) { algorithm in
                    Button {
                        exportManifest(for: algorithm)
                    } label: {
                        Text(verbatim: "\(algorithm.rawValue) (.\(algorithm.manifestExtension))")
                    }
                }
            } label: {
                Label("Export Manifest", systemImage: "square.and.arrow.up")
            }
        }
    }

    private func exportManifest(for algorithm: FileChecksum.Algorithm) {
        guard let source, canExport, !isExporting else { return }
        let panel = NSSavePanel()
        let filename = source.url.lastPathComponent
        let base = filename.isEmpty || filename == "/" ? "checksums" : filename
        let filenameExtension = algorithm.manifestExtension
        panel.directoryURL = source.url.deletingLastPathComponent()
        panel.prompt = String(localized: "Export")
        panel.allowedContentTypes = [UTType(filenameExtension: filenameExtension, conformingTo: .plainText) ?? .plainText]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = base.lowercased().hasSuffix(".\(filenameExtension)") ? "\(base)-checksums" : base
        if failures > 0 {
            panel.message = String(localized: "The manifest includes only files with calculated checksums.")
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let results = rows
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    let records = results.compactMap { row -> (path: String, digest: FileChecksum.Digest)? in
                        guard let digest = row.digest, digest.algorithm == algorithm else { return nil }
                        return (row.path, digest)
                    }
                    try ChecksumManifest.write(records, from: source.url, to: destination)
                }.value
            } catch {
                manifestError = .exporting(error.localizedDescription)
            }
        }
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let resolved = url.resolvingSymlinksInPath()
        let properties = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
        let kind: Source.Kind = properties?.isDirectory == true ? .folder : properties?.isRegularFile == true ? .file : .other
        source = Source(url: url, kind: kind)
    }

    private func chooseManifest() {
        guard let source, manifestImport == nil, !isCalculating else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = source.kind == .folder ? source.url : source.url.deletingLastPathComponent()
        panel.prompt = String(localized: "Import")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let preferred = algorithm
        manifestImport = Task {
            defer { manifestImport = nil }
            let worker = Task.detached(priority: .userInitiated) {
                let manifest = try ChecksumManifest(contentsOf: url, preferredAlgorithm: preferred)
                if source.kind == .file {
                    return ImportedManifest.checksum(try manifest.expectedChecksum(for: source.url, preferredAlgorithm: preferred))
                }
                return ImportedManifest.files(try manifest.filesToVerify())
            }
            do {
                let imported = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                switch imported {
                case .checksum(let digest):
                    algorithm = digest.algorithm
                    expectedChecksum = digest.value
                case .files(let files):
                    clearResults()
                    folderManifest = FolderManifest(url: url, files: files)
                }
            } catch is CancellationError {
                return
            } catch {
                manifestError = .importing(error.localizedDescription)
            }
        }
    }

    private func clearResults() {
        rows = []
        selection = nil
        completedFiles = 0
        failures = 0
        hasStarted = false
        stopped = false
    }

    private func startChecksum() {
        guard let source, !isCalculating, manifestImport == nil else { return }
        clearResults()
        hasStarted = true
        if let folderManifest {
            checksumTask = Task {
                defer { checksumTask = nil }
                stopped = await FileChecksum.verify(folderManifest.files, in: source.url) { entries in
                    rows.append(contentsOf: entries.map { entry in
                        Row(path: entry.path, digest: entry.actual, error: nil, verification: entry)
                    })
                }
            }
            return
        }
        let algorithms = algorithm.map { [$0] } ?? FileChecksum.Algorithm.allCases
        checksumTask = Task {
            defer { checksumTask = nil }
            stopped = await FileChecksum.calculate(at: source.url, algorithms: algorithms) { entries in
                for entry in entries {
                    switch entry.outcome {
                    case .success(let digests):
                        completedFiles += 1
                        rows.append(contentsOf: digests.map { Row(path: entry.path, digest: $0, error: nil) })
                    case .failure(let error):
                        failures += 1
                        rows.append(Row(path: entry.path, digest: nil, error: error.localizedDescription))
                    }
                }
            }
        }
    }
}
