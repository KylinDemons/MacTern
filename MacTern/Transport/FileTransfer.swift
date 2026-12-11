import Darwin
import Foundation

struct FileTransferRequest: Codable, Equatable, Sendable {
    enum Direction: String, Codable, Sendable { case upload, download }

    let direction: Direction
    let local: URL
    let remote: String
    let isDirectory: Bool
    let usesSFTP: Bool
    private let administratorID: UUID?
    private let passwordlessSudo: Bool?
    var packing: Packing? = nil
    var keepsArchive = false

    init(direction: Direction, local: URL, remote: String, isDirectory: Bool, usesSFTP: Bool,
         administrator: SSHAdministratorMode?, packing: Packing? = nil, keepsArchive: Bool = false) {
        self.direction = direction
        self.local = local
        self.remote = remote
        self.isDirectory = isDirectory
        self.usesSFTP = usesSFTP
        if case .password(let id) = administrator {
            administratorID = id
        } else {
            administratorID = nil
        }
        passwordlessSudo = administrator == .passwordless ? true : nil
        self.packing = packing
        self.keepsArchive = keepsArchive
    }

    var administrator: SSHAdministratorMode? {
        if passwordlessSudo == true { return .passwordless }
        return administratorID.map(SSHAdministratorMode.password)
    }

    func canResume(using mode: SSHAdministratorMode?) -> Bool {
        switch (administrator, mode) {
        case (.password(let saved), .password(let current)): return saved == current
        default: return (administrator == nil) == (mode == nil)
        }
    }

    enum Packing: String, Codable, Sendable {
        case tar, gzip

        var suffix: String { self == .tar ? "tar" : "tar.gz" }
        var createFlag: String { self == .tar ? "-cf" : "-czf" }
        var extractFlag: String { self == .tar ? "-xf" : "-xzf" }
    }

    var name: String {
        direction == .upload ? local.lastPathComponent : (remote as NSString).lastPathComponent
    }

    var kind: RemoteFileTaskKind { direction == .upload ? .upload : .download }
    func localStage(_ id: UUID) -> URL {
        local.deletingLastPathComponent().appendingPathComponent(Self.stageName(id), isDirectory: true)
    }

    func remoteStage(_ id: UUID) -> String {
        RemoteDirectory.itemPath(Self.stageName(id), in: (remote as NSString).deletingLastPathComponent)
    }

    func uploadDataStage(_ id: UUID) -> String {
        administrator == nil ? remoteStage(id) : "/tmp/.mactern-transfer-data-\(id.uuidString.lowercased())"
    }

    private static func stageName(_ id: UUID) -> String {
        ".mactern-transfer-" + id.uuidString.lowercased()
    }
}

struct FileTransferProgress: Sendable {
    let bytes: UInt64
    let total: UInt64?
}

struct FileTransferVersion: Codable, Equatable, Sendable {
    let size: UInt64
    let modified: Date?
    var inode: UInt64? = nil
    var created: Date? = nil
}

struct FileTransferEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case file, directory, symbolicLink }

    let components: [String]
    let kind: Kind
    var version: FileTransferVersion? = nil
    var link: String? = nil

    var key: String { components.joined(separator: "/") }
    var byteCount: UInt64 { version?.size ?? 0 }

    func localPath(below root: URL) -> URL {
        components.reduce(root) { $0.appendingPathComponent($1) }
    }

    func remotePath(below root: String) -> String {
        components.reduce(root) { RemoteDirectory.itemPath($1, in: $0) }
    }
}

enum FileTransferFailure: LocalizedError, Equatable {
    case sourceChanged, unsupportedItem, changedPermissions

    var errorDescription: String? {
        switch self {
        case .sourceChanged: String(localized: "The transfer source changed. Start the transfer again.")
        case .unsupportedItem: String(localized: "This item cannot be transferred.")
        case .changedPermissions: String(localized: "Switch to the permission mode used to start this transfer.")
        }
    }
}

enum FileTransferDisk {
    static func verifyManifest<Value: Codable & Equatable>(_ value: Value, at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let saved = try JSONDecoder().decode(Value.self, from: Data(contentsOf: url))
            guard saved == value else { throw FileTransferFailure.sourceChanged }
        } else {
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
        }
    }

    static func metadata(_ url: URL, components: [String] = []) throws -> FileTransferEntry? {
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        switch attrs[.type] as? FileAttributeType {
        case .typeDirectory: return FileTransferEntry(components: components, kind: .directory)
        case .typeSymbolicLink:
            return FileTransferEntry(components: components, kind: .symbolicLink,
                                     link: try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
        case .typeRegular:
            guard let size = (attrs[.size] as? NSNumber)?.uint64Value else { throw FileTransferFailure.unsupportedItem }
            return FileTransferEntry(components: components, kind: .file, version: .init(
                size: size, modified: attrs[.modificationDate] as? Date,
                inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value, created: attrs[.creationDate] as? Date))
        default: throw FileTransferFailure.unsupportedItem
        }
    }

    static func createDirectory(_ url: URL, privateDirectory: Bool = false) throws {
        if let entry = try metadata(url) {
            guard entry.kind == .directory else { throw RemoteFileFailure.destinationExists }
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: privateDirectory ? [.posixPermissions: 0o700] : nil)
    }

    static func createPartialFile(_ url: URL) throws {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = close(descriptor)
    }

    static func publish(_ item: URL, to destination: URL) throws {
        let error = item.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target -> POSIXErrorCode? in
                guard let source, let target else { return .EINVAL }
                return renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 ? nil : POSIXErrorCode(rawValue: errno) ?? .EIO
            }
        }
        if error == .EEXIST { throw RemoteFileFailure.destinationExists }
        if let error { throw POSIXError(error) }
    }

    static func createLink(_ target: String, at url: URL) throws {
        if let entry = try metadata(url) {
            guard entry.kind == .symbolicLink, entry.link?.utf8.elementsEqual(target.utf8) == true else {
                throw RemoteFileFailure.destinationExists
            }
            return
        }
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    static func validateDestinationNames(_ entries: [FileTransferEntry], in parent: URL) throws {
        let caseSensitive = try parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == true
        var seen: Set<String> = []
        for item in entries {
            let key = caseSensitive ? item.key : item.key.folding(options: .caseInsensitive, locale: nil)
            guard seen.insert(key).inserted else { throw RemoteFileFailure.destinationExists }
        }
    }

    static func inventory(_ root: URL, checkCancellation: () throws -> Void) throws -> [FileTransferEntry] {
        var entries: [FileTransferEntry] = []
        var remaining: [[String]] = [[]]
        while let components = remaining.popLast() {
            try checkCancellation()
            let url = components.reduce(root) { $0.appendingPathComponent($1) }
            guard let item = try metadata(url, components: components) else { throw FileTransferFailure.sourceChanged }
            entries.append(item)
            if item.kind == .directory {
                let names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
                remaining.append(contentsOf: names.reversed().map { components + [$0] })
            }
        }
        return entries
    }
}
