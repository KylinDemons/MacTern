import Foundation

protocol RemoteFileClient {
    func list(_ path: String) async throws -> RemoteDirectory
    func upload(_ local: URL, into directory: String) async throws
    func download(_ remote: RemoteFile, to local: URL) async throws
}

enum RemoteFileFailure: LocalizedError {
    case permissionDenied(String)
    case invalidName, invalidOwner, destinationExists, insideSource, symbolicLinkMode, notRegularFile
    case recursiveModeRequiresDirectory
    case sudoMissing, sudoPasswordMissing, sudoPasswordRejected, sudoPasswordNotRequested, sudoUnavailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let detail): detail
        case .invalidName: String(localized: "Enter a valid file name.")
        case .invalidOwner: String(localized: "Enter a valid remote user name or UID.")
        case .destinationExists: String(localized: "An item with that name already exists.")
        case .insideSource: String(localized: "A folder cannot be copied or moved into itself.")
        case .symbolicLinkMode: String(localized: "Open the target to change the permissions of a symbolic link.")
        case .recursiveModeRequiresDirectory: String(localized: "Recursive permission changes require a folder.")
        case .notRegularFile: String(localized: "The remote item is no longer a regular file.")
        case .sudoMissing: String(localized: "sudo is not installed or is unavailable on the remote host.")
        case .sudoPasswordMissing: String(localized: "Set an administrator password in the connection editor.")
        case .sudoPasswordRejected: String(localized: "The remote host rejected the sudo password.")
        case .sudoPasswordNotRequested: String(localized: "The remote sudo policy did not request a password, so the saved password could not be verified.")
        case .sudoUnavailable: String(localized: "The remote sudo policy did not authorize administrator file operations.")
        }
    }

    static func check(_ result: CommandOutput) throws {
        guard result.status != 0 else { return }
        do { _ = try result.checkedText() }
        catch where isPermissionDenied(error) { throw Self.permissionDenied(error.localizedDescription) }
    }

    static func isPermissionDenied(_ error: Error) -> Bool {
        if case .permissionDenied = error as? Self { return true }
        let message = error.localizedDescription.lowercased()
        return message.contains("permission denied") || message.contains("operation not permitted")
    }

    var disablesAdministratorMode: Bool {
        switch self {
        case .sudoMissing, .sudoPasswordMissing, .sudoPasswordRejected, .sudoPasswordNotRequested, .sudoUnavailable: true
        default: false
        }
    }
}

struct RemoteFile: Identifiable, Sendable {
    enum Kind: Sendable { case directory, file, other }

    let name: String
    let path: String
    let kind: Kind
    let size: UInt64?
    let modified: Date?
    let permissions: RemoteFilePermissions?
    let ownerID: UInt32?
    var ownerName: String?

    var id: String { path }
    var ownerLabel: String? { ownerName ?? ownerID.map(String.init) }
}

struct RemoteFilePermissions: Sendable {
    let bits: UInt32

    init(bits: UInt32) {
        self.bits = bits & 0o7777
    }

    init?(octal: String) {
        guard (3...4).contains(octal.utf8.count), octal.utf8.allSatisfy({ (48...55).contains($0) }),
              let bits = UInt32(octal, radix: 8) else { return nil }
        self.init(bits: bits)
    }

    private var accessCharacters: [Character] {
        var characters = Array("rwxrwxrwx")
        for index in characters.indices where bits & (1 << (8 - index)) == 0 {
            characters[index] = "-"
        }
        return characters
    }

    var symbolic: String {
        var characters = accessCharacters
        if bits & 0o4000 != 0 { characters[2] = characters[2] == "x" ? "s" : "S" }
        if bits & 0o2000 != 0 { characters[5] = characters[5] == "x" ? "s" : "S" }
        if bits & 0o1000 != 0 { characters[8] = characters[8] == "x" ? "t" : "T" }
        return String(characters)
    }

    var octal: String { String(format: "%04o", bits) }

    var chmodExpression: String {
        let access = accessCharacters
        let owner = String(access[0..<3].filter { $0 != "-" })
        let group = String(access[3..<6].filter { $0 != "-" })
        let others = String(access[6..<9].filter { $0 != "-" })
        // Explicitly clear set-ID bits even on systems that preserve them for numeric directory modes.
        let setuid = bits & 0o4000 != 0 ? "u+s" : "u-s"
        let setgid = bits & 0o2000 != 0 ? "g+s" : "g-s"
        let sticky = bits & 0o1000 != 0 ? "a+t" : "a-t"
        return "u=\(owner),g=\(group),o=\(others),\(setuid),\(setgid),\(sticky)"
    }
}

struct RemoteDirectory: Sendable {
    let path: String
    let files: [RemoteFile]

    init(path: String, files: [RemoteFile]) {
        self.path = path
        self.files = files.sorted {
            if ($0.kind == .directory) != ($1.kind == .directory) { return $0.kind == .directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func itemPath(_ name: String, in directory: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
}
