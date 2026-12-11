import SwiftUI

struct FileArchiveRequest: Identifiable {
    let selection: FileSelection
    let directory: String
    var isExtracting = false

    var id: [String] { selection.id }
}

enum FileArchiveAction {
    enum ExtractionFolder {
        case destination, archiveName, custom(String)

        func name(for archive: RemoteArchive) -> String? {
            switch self {
            case .destination: nil
            case .archiveName: archive.baseName
            case .custom(let name): name
            }
        }
    }

    case compress(encoding: RemoteArchiveEncoding, name: String, directory: String)
    case extract(directory: String, folder: ExtractionFolder, conflict: RemoteArchiveConflict, preservesDates: Bool)
}

struct FileArchiveEditor: View {
    private enum Format { case zip, tar }

    let request: FileArchiveRequest
    let apply: (FileArchiveAction) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var destination: String
    @State private var name: String
    @State private var format = Format.zip
    @State private var zipLevel = RemoteZIPLevel.normal
    @State private var tarCompression = RemoteTARCompression.none
    @State private var createsFolder: Bool
    @State private var conflict = RemoteArchiveConflict.keepBoth
    @State private var preservesDates = true

    init(request: FileArchiveRequest, apply: @escaping (FileArchiveAction) -> Void) {
        self.request = request
        self.apply = apply
        let file = request.selection.singleFile
        let archive = request.isExtracting ? file.flatMap { RemoteArchive(file: $0) } : nil
        _destination = State(initialValue: request.directory)
        _name = State(initialValue: archive?.baseName ?? file?.name ?? String(localized: "Archive"))
        _createsFolder = State(initialValue: archive?.contents.isSingleFile != true)
    }

    private var encoding: RemoteArchiveEncoding {
        switch format {
        case .zip: .zip(zipLevel)
        case .tar: .tar(tarCompression)
        }
    }

    private var title: LocalizedStringKey { request.isExtracting ? "Extract" : "Compress" }
    private var isBatch: Bool { request.selection.files.count > 1 }

    private var action: FileArchiveAction? {
        guard RemoteFileShell.isValidAbsoluteDirectory(destination) else { return nil }
        if request.isExtracting {
            let folder: FileArchiveAction.ExtractionFolder
            if !createsFolder {
                folder = .destination
            } else if isBatch {
                folder = .archiveName
            } else {
                guard RemoteFileShell.isValidName(name), name.utf8.count <= 255 else { return nil }
                folder = .custom(name)
            }
            return .extract(directory: destination, folder: folder, conflict: conflict, preservesDates: preservesDates)
        }
        guard RemoteFileShell.isValidName(name),
              (name + "." + encoding.fileExtension).utf8.count <= 255 else { return nil }
        return .compress(encoding: encoding, name: name, directory: destination)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(verbatim: request.selection.summary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(request.selection.summary)
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Destination Folder").gridColumnAlignment(.trailing)
                    TextField("Destination Folder", text: $destination)
                        .labelsHidden()
                        .help("Enter the absolute path of an existing folder on the remote host.")
                }
                if request.isExtracting {
                    extractionFields
                } else {
                    compressionFields
                }
            }
            .textFieldStyle(.roundedBorder)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .workspaceButtonStyle()
                    .keyboardShortcut(.cancelAction)
                Button(title) {
                    guard let action else { return }
                    apply(action)
                    dismiss()
                }
                .workspaceButtonStyle(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(action == nil)
            }
        }
        .padding(22)
        .frame(width: 500)
    }

    private var compressionFields: some View {
        Group {
            GridRow {
                Text("Format")
                Picker("Format", selection: $format) {
                    Text(verbatim: "ZIP").tag(Format.zip)
                    Text(verbatim: "TAR").tag(Format.tar)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .appAccentTint()
                .fixedSize()
            }
            if format == .zip {
                GridRow {
                    Text("Compression Level")
                    Picker("Compression Level", selection: $zipLevel) {
                        Text("Store Only").tag(RemoteZIPLevel.store)
                        Text("Fast Compression").tag(RemoteZIPLevel.fast)
                        Text("Standard Compression").tag(RemoteZIPLevel.normal)
                        Text("Maximum").tag(RemoteZIPLevel.maximum)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            } else {
                GridRow {
                    Text("Compression Method")
                    Picker("Compression Method", selection: $tarCompression) {
                        Text("Uncompressed").tag(RemoteTARCompression.none)
                        Text(verbatim: "gzip").tag(RemoteTARCompression.gzip)
                        Text(verbatim: "bzip2").tag(RemoteTARCompression.bzip2)
                        Text(verbatim: "xz").tag(RemoteTARCompression.xz)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            GridRow {
                Text("Archive Name")
                HStack(spacing: 6) {
                    TextField("Archive Name", text: $name)
                        .labelsHidden()
                    Text(verbatim: "." + encoding.fileExtension)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var extractionFields: some View {
        Group {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                Toggle(isBatch ? "Create a Folder for Each Archive" : "Extract into a New Folder", isOn: $createsFolder)
                    .toggleStyle(.checkbox)
            }
            if createsFolder, !isBatch {
                GridRow {
                    Text("Folder Name")
                    TextField("Folder Name", text: $name)
                        .labelsHidden()
                }
            }
            GridRow {
                Text("Name Conflicts")
                Picker("Name Conflicts", selection: $conflict) {
                    Text("Keep Both").tag(RemoteArchiveConflict.keepBoth)
                    Text("Stop Extraction").tag(RemoteArchiveConflict.stop)
                }
                .labelsHidden()
                .fixedSize()
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                Toggle("Preserve Modification Dates", isOn: $preservesDates)
                    .toggleStyle(.checkbox)
            }
        }
    }
}
