import Foundation

protocol RemoteFileClient {
    func list(_ path: String) async throws -> RemoteDirectory
    func resolveLink(_ link: RemoteFile) async throws -> RemoteFile
    func create(_ kind: RemoteCreationKind, named name: String, in directory: String) async throws
    func upload(_ local: URL, into directory: String) async throws
    func download(_ remote: RemoteFile, to local: URL) async throws
    func replaceContents(of remote: RemoteFile, from local: URL) async throws
}

enum RemoteCreationKind: Sendable {
    case file, directory
}

enum RemoteFileFailure: LocalizedError {
    case permissionDenied(String)
    case invalidName, destinationExists, insideSource, symbolicLinkMode, notRegularFile
    case symbolicLinkTargetUnavailable, unsupportedSymbolicLinkTarget
    case recursiveModeRequiresDirectory
    case recursiveOwnershipRequiresDirectory, userNotFound, groupNotFound, invalidOwnershipID, numericOwnershipRequiresAdministrator
    case sudoMissing, sudoPasswordMissing, sudoPasswordRejected, sudoPasswordNotRequested, sudoUnavailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let detail): detail
        case .invalidName: String(localized: "Enter a valid file name.")
        case .destinationExists: String(localized: "An item with that name already exists.")
        case .insideSource: String(localized: "A folder cannot be copied or moved into itself.")
        case .symbolicLinkMode: String(localized: "Open the target to change the permissions of a symbolic link.")
        case .symbolicLinkTargetUnavailable: String(localized: "The symbolic link target could not be resolved.")
        case .unsupportedSymbolicLinkTarget: String(localized: "The symbolic link must point to a folder or a text file.")
        case .recursiveModeRequiresDirectory: String(localized: "Recursive permission changes require a folder.")
        case .recursiveOwnershipRequiresDirectory: String(localized: "Recursive ownership changes require a folder.")
        case .userNotFound: String(localized: "User does not exist.")
        case .groupNotFound: String(localized: "Group does not exist.")
        case .invalidOwnershipID: String(localized: "Enter a valid numeric UID or GID.")
        case .numericOwnershipRequiresAdministrator:
            String(localized: "Enable Administrator Permissions to change ownership by numeric UID / GID.")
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
            || message.contains("not a member of group")
    }

    var disablesAdministratorMode: Bool {
        switch self {
        case .sudoMissing, .sudoPasswordMissing, .sudoPasswordRejected, .sudoPasswordNotRequested, .sudoUnavailable: true
        default: false
        }
    }
}

struct RemoteFile: Identifiable, Sendable {
    enum Kind: Sendable { case directory, file, symbolicLink, other }
    enum LinkTargetKind: Sendable { case directory, file }

    let name: String
    let path: String
    let kind: Kind
    let size: UInt64?
    let modified: Date?
    let permissions: RemoteFilePermissions?
    let ownerID: UInt32?
    let groupID: UInt32?
    var ownerName: String?
    var linkTargetKind: LinkTargetKind?

    var id: String { path }
    var isHidden: Bool { name.hasPrefix(".") }
    var ownerLabel: String? { ownerName ?? ownerID.map(String.init) }
}

struct RemoteOwnershipNames: Equatable, Sendable {
    var owner = ""
    var group = ""

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && name.utf8.count <= 255
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && !name.utf8.contains(58) && !name.utf8.contains(47)
    }
}

enum RemoteOwnershipChange: Sendable {
    case names(RemoteOwnershipNames)
    case numeric(uid: UInt32?, gid: UInt32?)

    static func numericID(_ value: String) -> UInt32? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let id = UInt32(value), id != .max else { return nil }
        return id
    }
}

struct RemoteAccount: Identifiable, Sendable {
    let name: String
    let number: UInt32
    var id: String { name }
}

struct RemoteAccountDirectory: Sendable {
    var users: [RemoteAccount] = []
    var groups: [RemoteAccount] = []
}

struct RemoteOwnershipValidation: Sendable {
    var userExists: Bool
    var groupExists: Bool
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

struct RemoteFileSort: SortComparator {
    enum Column { case name, size, owner, modified }

    let column: Column
    var order: SortOrder = .forward

    func compare(_ lhs: RemoteFile, _ rhs: RemoteFile) -> ComparisonResult {
        switch column {
        case .name:
            let lhsIsDirectory = lhs.kind == .directory
            let rhsIsDirectory = rhs.kind == .directory
            if lhsIsDirectory != rhsIsDirectory {
                return lhsIsDirectory ? .orderedAscending : .orderedDescending
            }
            return order == .forward ? lhs.name.localizedStandardCompare(rhs.name)
                                     : rhs.name.localizedStandardCompare(lhs.name)
        case .size:
            return compareValues(lhs.size, rhs.size, using: numericComparison)
        case .owner:
            return compareValues(lhs.ownerLabel, rhs.ownerLabel) { first, second in
                let result = first.localizedCaseInsensitiveCompare(second)
                return result == .orderedSame ? first.compare(second, options: .literal) : result
            }
        case .modified:
            return compareValues(lhs.modified, rhs.modified, using: numericComparison)
        }
    }

    private func compareValues<Value>(_ lhs: Value?, _ rhs: Value?,
                                      using compare: (Value, Value) -> ComparisonResult) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (lhs?, rhs?): order == .forward ? compare(lhs, rhs) : compare(rhs, lhs)
        case (_?, nil): .orderedAscending
        case (nil, _?): .orderedDescending
        case (nil, nil): .orderedSame
        }
    }

    private func numericComparison<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }
}

struct RemoteDirectory: Sendable {
    let path: String
    let files: [RemoteFile]

    init(path: String, files: [RemoteFile]) {
        self.path = path
        self.files = files.sorted(using: RemoteFileSort(column: .name))
    }

    func files(sortedBy sort: RemoteFileSort, includingHidden: Bool = true) -> [RemoteFile] {
        let files = includingHidden ? self.files : self.files.filter { !$0.isHidden }
        if sort == RemoteFileSort(column: .name) { return files }
        if sort.column == .size {
            var regularFiles = files.filter { $0.kind == .file }.sorted(using: sort).makeIterator()
            return files.map { entry in
                entry.kind == .file ? regularFiles.next() ?? entry : entry
            }
        }
        return files.sorted(using: sort)
    }

    static func itemPath(_ name: String, in directory: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
}
