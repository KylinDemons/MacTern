import Darwin
import Foundation

struct SFTPOpenFailure: LocalizedError {
    let underlying: Error

    var errorDescription: String? { underlying.localizedDescription }
}

struct SFTPClient: RemoteFileClient {
    let host: HostProfile
    let ssh: OpenSSH
    var allowsShellFallback = true

    func rename(_ file: RemoteFile, to name: String, in directory: String) async throws {
        guard RemoteDirectory.acceptsName(name, in: directory),
              file.path.utf8.elementsEqual(RemoteDirectory.itemPath(file.name, in: directory).utf8) else {
            throw RemoteFileFailure.invalidName
        }
        let destination = RemoteDirectory.itemPath(name, in: directory)
        try await perform { try $0.rename(file.path, to: destination) }
    }

    func delete(_ files: [RemoteFile], in directory: String) async throws -> (removed: Set<String>, errors: [Error]) {
        try await perform { session in
            var removed: Set<String> = []
            var errors: [Error] = []
            for file in files {
                guard file.path.utf8.elementsEqual(RemoteDirectory.itemPath(file.name, in: directory).utf8) else {
                    throw RemoteFileFailure.invalidName
                }
                do {
                    try session.delete(file.path)
                    removed.insert(file.id)
                } catch let status as SFTPStatus where status.code == 3 {
                    errors.append(RemoteFileFailure.permissionDenied(status.localizedDescription))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    errors.append(error)
                }
            }
            return (removed, errors)
        }
    }

    func checkAvailability() async throws {
        // Negotiation is independent of access to any particular remote directory.
        try await perform { _ in () }
    }

    func list(_ path: String) async throws -> RemoteDirectory {
        try await perform(interruptPendingRequests: true, distinguishesOpenFailure: true) { try $0.list(path) }
    }

    func resolveLink(_ link: RemoteFile) async throws -> RemoteFile {
        try await perform { try $0.resolveLink(link.path) }
    }

    func linkTargetKinds(_ paths: [String]) async throws -> [String: RemoteFile.LinkTargetKind] {
        try await perform { try $0.linkTargetKinds(paths) }
    }

    func create(_ kind: RemoteCreationKind, named name: String, in directory: String) async throws {
        guard RemoteDirectory.acceptsName(name, in: directory) else { throw RemoteFileFailure.invalidName }
        let path = RemoteDirectory.itemPath(name, in: directory)
        try await perform { try $0.create(kind, at: path) }
    }

    func upload(_ local: URL, into directory: String) async throws {
        try await perform { try $0.upload(local, into: directory) }
    }

    func download(_ remote: RemoteFile, to local: URL) async throws {
        try await perform { try $0.download(remote.path, to: local) }
    }

    func transfer(_ job: FileTransferRequest, id: UUID, manifest: URL,
                  progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws {
        try await perform { try $0.transfer(job, id: id, manifest: manifest, progress: progress) }
    }

    func discardTransfer(_ job: FileTransferRequest, id: UUID) async throws {
        if job.direction == .upload {
            try await perform { try $0.removeTransferTree(job.remoteStage(id)) }
        } else if try FileTransferDisk.metadata(job.localStage(id)) != nil {
            try FileManager.default.removeItem(at: job.localStage(id))
        }
    }

    func replaceContents(of remote: RemoteFile, from local: URL) async throws {
        if try await perform({ try $0.replaceContents(of: remote.path, from: local) }) { return }
        guard allowsShellFallback else {
            throw MacTernError(message: String(localized: "This SFTP server cannot safely replace the existing file."))
        }
        try await RemoteFileShell(host: host, ssh: ssh).replaceContents(of: remote, from: local)
    }

    private func perform<T: Sendable>(interruptPendingRequests: Bool = false,
                                      distinguishesOpenFailure: Bool = false,
                                      _ operation: @escaping @Sendable (SFTPSession) throws -> T) async throws -> T {
        if let message = host.validationMessage { throw MacTernError(message: message) }
        let cancellation = SFTPCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [host, ssh] in
                    do {
                        try cancellation.check()
                        let invocation = try ssh.sftpInvocation(for: host)
                        let session: SFTPSession
                        do {
                            session = try SFTPSession(invocation: invocation, cancellation: cancellation,
                                                      interruptPendingRequests: interruptPendingRequests)
                        } catch where distinguishesOpenFailure && !(error is CancellationError) {
                            throw SFTPOpenFailure(underlying: error)
                        }
                        defer { session.close() }
                        continuation.resume(returning: try operation(session))
                    } catch let status as SFTPStatus where status.code == 3 {
                        continuation.resume(throwing: RemoteFileFailure.permissionDenied(status.localizedDescription))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

private final class SFTPCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }

    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}

private final class SFTPSession {
    private enum Message: UInt8 {
        case initialize = 1, version, open, close, read, write, openDirectory = 11, readDirectory
        case lstat = 7, fstat = 8, setstat = 9, fsetstat = 10
        case remove = 13, makeDirectory = 14, removeDirectory = 15, realPath = 16, stat = 17, rename = 18
        case readLink = 19, symbolicLink = 20
        case status = 101, handle, data, names, attributes
        case extended = 200, extendedReply
    }

    private static let ownerLookupExtension = "users-groups-by-id@openssh.com"
    private static let replaceExtension = "posix-rename@openssh.com"
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let stderr = SFTPDiagnostic()
    private let cancellation: SFTPCancellation
    private let interruptPendingRequests: Bool
    private let invocation: SSHInvocation
    private var nextRequest: UInt32 = 0
    private var wireUsable = true
    private var supportsOwnerLookup = false
    private var supportsReplace = false

    init(invocation: SSHInvocation, cancellation: SFTPCancellation, interruptPendingRequests: Bool) throws {
        self.cancellation = cancellation
        self.invocation = invocation
        self.interruptPendingRequests = interruptPendingRequests
        try cancellation.check()
        child.executableURL = URL(fileURLWithPath: invocation.executable)
        child.arguments = invocation.arguments
        child.environment = invocation.environment(ProcessInfo.processInfo.environment)
        child.standardInput = input
        child.standardOutput = output
        child.standardError = errors
        try child.run()
        invocation.startPasswordPrompts(for: child.processIdentifier)

        let diagnostics = stderr
        let errorHandle = errors.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { diagnostics.drain(errorHandle) }

        let inputFD = input.fileHandleForWriting.fileDescriptor
        let outputFD = output.fileHandleForReading.fileDescriptor
        _ = fcntl(inputFD, F_SETNOSIGPIPE, 1)
        _ = fcntl(inputFD, F_SETFL, O_NONBLOCK)
        _ = fcntl(outputFD, F_SETFL, O_NONBLOCK)

        do {
            var hello = WireWriter()
            hello.add(UInt32(3))
            try send(.initialize, hello.data)
            var reply = try receive()
            guard try reply.byte() == Message.version.rawValue, try reply.integer() == 3 else {
                throw MacTernError(message: String(localized: "The server did not negotiate SFTP version 3."))
            }
            while let name = try? reply.string(), let version = try? reply.string() {
                if name == Self.ownerLookupExtension, version == "1" {
                    supportsOwnerLookup = true
                }
                if name == Self.replaceExtension, version == "1" {
                    supportsReplace = true
                }
            }
        } catch {
            close()
            if error is CancellationError { throw error }
            if let detail = stderr.message { throw MacTernError(message: detail) }
            throw error
        }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        if child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
    }

    func rename(_ source: String, to destination: String) throws {
        do {
            try request(.rename, payload: { $0.add(source); $0.add(destination) }, expecting: .status)
        } catch let status as SFTPStatus where status.code == 4 || status.code == 11 {
            if (try? transferEntry(destination)) != nil { throw RemoteFileFailure.destinationExists }
            throw status
        }
    }

    func delete(_ path: String) throws {
        guard let entry = try transferEntry(path) else { return }
        if entry.kind == .directory {
            try removeTransferDirectory(path)
        } else {
            try request(.remove, payload: { $0.add(path) }, expecting: .status)
        }
    }

    private func canonicalPath(_ path: String) throws -> String {
        var resolved = try request(.realPath, payload: { $0.add(path) }, expecting: .names)
        guard try resolved.integer() == 1 else { throw invalidPacket }
        return try resolved.string()
    }

    func resolveLink(_ link: String) throws -> RemoteFile {
        do {
            let path = try canonicalPath(link)
            guard !path.isEmpty, !path.utf8.contains(0) else { throw invalidPacket }
            var reply = try request(.lstat, payload: { $0.add(path) }, expecting: .attributes)
            let target = try reply.attributes()
            guard target.kind != .symbolicLink else { throw RemoteFileFailure.symbolicLinkTargetUnavailable }
            return RemoteFile(name: path.split(separator: "/").last.map(String.init) ?? path,
                              path: path, kind: target.kind, size: target.size, modified: target.modified,
                              permissions: target.permissions, ownerID: target.ownerID, groupID: target.groupID)
        } catch let status as SFTPStatus where status.code == 2 || status.code == 4 {
            throw RemoteFileFailure.symbolicLinkTargetUnavailable
        }
    }

    func linkTargetKinds(_ paths: [String]) throws -> [String: RemoteFile.LinkTargetKind] {
        var kinds: [String: RemoteFile.LinkTargetKind] = [:]
        let batchSize = 16
        for start in stride(from: 0, to: paths.count, by: batchSize) {
            try cancellation.check()
            var pending: [UInt32: String] = [:]
            // STAT follows the link. Keep a bounded set in flight and match replies by ID.
            for path in paths[start..<min(start + batchSize, paths.count)] {
                let id = try sendRequest(.stat, payload: { $0.add(path) }, checkCancellation: true)
                pending[id] = path
            }
            while !pending.isEmpty {
                let response = try receiveResponse(checkCancellation: true)
                guard let path = pending.removeValue(forKey: response.id) else { throw invalidPacket }
                do {
                    var reply = try checkedResponse(response, expecting: .attributes)
                    switch try reply.attributes().kind {
                    case .directory: kinds[path] = .directory
                    case .file: kinds[path] = .file
                    case .symbolicLink, .other: break
                    }
                } catch is SFTPStatus {
                    // Broken, cyclic, or inaccessible links still appear in the listing.
                }
            }
        }
        return kinds
    }

    func list(_ path: String, lookupOwners: Bool = true) throws -> RemoteDirectory {
        let directory = try canonicalPath(path)
        var entries = try withHandle(.openDirectory, payload: { $0.add(directory) }) { handle in
            var files: [RemoteFile] = []
            while true {
                do {
                    var reply = try request(.readDirectory, payload: { $0.add(handle) }, expecting: .names)
                    let count = try reply.integer()
                    guard (1...20_000).contains(count) else { throw invalidPacket }
                    for _ in 0..<count {
                        let bytes = try reply.blob()
                        _ = try reply.blob() // SFTP v3 longname is for human display.
                        let attributes = try reply.attributes()
                        guard let name = String(data: bytes, encoding: .utf8), !name.isEmpty,
                              name != ".", name != "..", !name.contains("/"), !name.contains("\u{0}") else { continue }
                        files.append(RemoteFile(name: name, path: RemoteDirectory.itemPath(name, in: directory),
                                                kind: attributes.kind, size: attributes.size, modified: attributes.modified,
                                                permissions: attributes.permissions, ownerID: attributes.ownerID,
                                                groupID: attributes.groupID))
                    }
                    if files.count > 50_000 {
                        throw MacTernError(message: String(localized: "This folder exceeds the 50,000-item limit."))
                    }
                } catch let status as SFTPStatus where status.code == 1 {
                    return files
                }
            }
        }
        if lookupOwners && supportsOwnerLookup {
            let names = try lookupOwnerNames(Set(entries.compactMap(\.ownerID)))
            for index in entries.indices {
                entries[index].ownerName = entries[index].ownerID.flatMap { names[$0] }
            }
        }
        return RemoteDirectory(path: directory, files: entries)
    }

    private func lookupOwnerNames(_ owners: Set<UInt32>) throws -> [UInt32: String] {
        let ids = owners.sorted()
        let batchSize = 256
        var names: [UInt32: String] = [:]
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            let batch = ids[start..<min(start + batchSize, ids.count)]
            var packedIDs = WireWriter()
            for id in batch { packedIDs.add(id) }
            do {
                var reply = try request(.extended, payload: {
                    $0.add(Self.ownerLookupExtension)
                    $0.add(packedIDs.data)
                    $0.add(Data()) // No group IDs are requested.
                }, expecting: .extendedReply)
                var usernames = WireReader(data: try reply.blob())
                for id in batch {
                    let bytes = try usernames.blob()
                    names[id] = bytes.isEmpty ? nil : String(data: bytes, encoding: .utf8)
                }
            } catch {
                // A server may deny this optional extension. Keep the numeric owners.
                break
            }
        }
        try cancellation.check()
        return names
    }

    func create(_ kind: RemoteCreationKind, at path: String) throws {
        do {
            switch kind {
            case .file:
                // SSH_FXF_WRITE | SSH_FXF_CREAT | SSH_FXF_EXCL.
                try withHandle(.open, payload: { $0.add(path); $0.add(UInt32(0x2A)); $0.add(UInt32(0)) }) { _ in }
            case .directory:
                try request(.makeDirectory, payload: { $0.add(path); $0.add(UInt32(0)) }, expecting: .status)
            }
        } catch let status as SFTPStatus where status.code == 4 || status.code == 11 {
            // SFTP v3 may report an existing destination as a generic failure.
            if status.code == 11 || (try? request(.lstat, payload: { $0.add(path) }, expecting: .attributes)) != nil {
                throw RemoteFileFailure.destinationExists
            }
            throw status
        }
    }

    func upload(_ local: URL, into directory: String) throws {
        let attributes = try local.resourceValues(forKeys: [.isRegularFileKey])
        guard attributes.isRegularFile == true else {
            throw MacTernError(message: String(localized: "Select a regular file to upload."))
        }
        let source = try FileHandle(forReadingFrom: local)
        defer { try? source.close() }
        let destination = RemoteDirectory.itemPath(local.lastPathComponent, in: directory)
        let temporary = RemoteDirectory.itemPath(".mactern-\(UUID().uuidString).part", in: directory)
        var created = false

        do {
            // SSH_FXF_WRITE | SSH_FXF_CREAT | SSH_FXF_EXCL, with no supplied attrs.
            try withHandle(.open, payload: { $0.add(temporary); $0.add(UInt32(0x2A)); $0.add(UInt32(0)) }) { handle in
                created = true
                try write(from: source, to: handle)
            }
            // SFTP v3 standard rename fails if the destination already exists.
            try request(.rename, payload: { $0.add(temporary); $0.add(destination) }, expecting: .status)
        } catch {
            if created, wireUsable {
                _ = try? request(.remove, payload: { $0.add(temporary) }, expecting: .status,
                                 checkCancellation: false)
            }
            throw error
        }
    }

    func replaceContents(of remote: String, from local: URL) throws -> Bool {
        guard supportsReplace else { return false }
        var attributes = try request(.lstat, payload: { $0.add(remote) }, expecting: .attributes)
        let original = try attributes.attributes()
        guard original.kind == .file else { throw RemoteFileFailure.notRegularFile }
        guard let owner = original.ownerID, let group = original.groupID, let mode = original.permissions else {
            return false
        }
        // Confirm write access without truncating the target or creating it.
        try withHandle(.open, payload: { $0.add(remote); $0.add(UInt32(2)); $0.add(UInt32(0)) }) { _ in }

        let directory = (remote as NSString).deletingLastPathComponent
        let temporary = RemoteDirectory.itemPath(".mactern-\(UUID().uuidString).part", in: directory)
        let source = try FileHandle(forReadingFrom: local)
        defer { try? source.close() }
        var created = false
        do {
            try withHandle(.open, payload: {
                $0.add(temporary); $0.add(UInt32(0x2A)); $0.add(UInt32(4)); $0.add(UInt32(0o600))
            }) { handle in
                created = true
                try write(from: source, to: handle)
            }
            var stagedReply = try request(.lstat, payload: { $0.add(temporary) }, expecting: .attributes)
            let staged = try stagedReply.attributes()
            if staged.ownerID != owner || staged.groupID != group {
                try request(.setstat, payload: {
                    $0.add(temporary); $0.add(UInt32(2)); $0.add(owner); $0.add(group)
                }, expecting: .status)
            }
            try request(.setstat, payload: {
                $0.add(temporary); $0.add(UInt32(4)); $0.add(mode.bits)
            }, expecting: .status)
            var current = try request(.lstat, payload: { $0.add(remote) }, expecting: .attributes)
            guard try current.attributes().kind == .file else { throw RemoteFileFailure.notRegularFile }
            try request(.extended, payload: {
                $0.add(Self.replaceExtension); $0.add(temporary); $0.add(remote)
            }, expecting: .status)
        } catch {
            if created, wireUsable {
                _ = try? request(.remove, payload: { $0.add(temporary) }, expecting: .status,
                                 checkCancellation: false)
            }
            throw error
        }
        return true
    }

    private func write(from source: FileHandle, to handle: Data) throws {
        var offset: UInt64 = 0
        while let chunk = try source.read(upToCount: 32_768), !chunk.isEmpty {
            try request(.write, payload: {
                $0.add(handle); $0.add(offset); $0.add(chunk)
            }, expecting: .status)
            offset += UInt64(chunk.count)
        }
    }

    func download(_ remote: String, to local: URL) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: local.path) else {
            throw MacTernError(message: String(localized: "A file already exists at that location. Choose a new name."))
        }
        let temporary = local.deletingLastPathComponent().appendingPathComponent(".mactern-\(UUID().uuidString).part")
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw MacTernError(message: String(localized: "Could not create a temporary file at the destination."))
        }
        defer { try? manager.removeItem(at: temporary) }

        let destination = try FileHandle(forWritingTo: temporary)
        defer { try? destination.close() }
        try withHandle(.open, payload: { $0.add(remote); $0.add(UInt32(1)); $0.add(UInt32(0)) }) { handle in
            var offset: UInt64 = 0
            while true {
                do {
                    var reply = try request(.read, payload: {
                        $0.add(handle); $0.add(offset); $0.add(UInt32(32_768))
                    }, expecting: .data)
                    let chunk = try reply.blob()
                    guard !chunk.isEmpty, chunk.count <= 32_768 else { throw invalidPacket }
                    try destination.write(contentsOf: chunk)
                    offset += UInt64(chunk.count)
                } catch let status as SFTPStatus where status.code == 1 {
                    break
                }
            }
        }
        try destination.close()
        try cancellation.check()
        try manager.moveItem(at: temporary, to: local)
    }

    private func withHandle<T>(_ message: Message, payload: (inout WireWriter) -> Void,
                               _ operation: (Data) throws -> T) throws -> T {
        var reply = try request(message, payload: payload, expecting: .handle)
        let handle = try reply.blob()
        let result = Result { try operation(handle) }
        let closing = Result {
            if wireUsable {
                try request(.close, payload: { $0.add(handle) }, expecting: .status, checkCancellation: false)
            }
        }
        let value = try result.get()
        _ = try closing.get()
        return value
    }

    @discardableResult
    private func request(_ message: Message, payload: (inout WireWriter) -> Void, expecting: Message,
                         checkCancellation: Bool = true) throws -> WireReader {
        if checkCancellation { try cancellation.check() }
        guard wireUsable else { throw transportError() }
        do {
            // Transfers and mutations must consume the reply before sending cleanup requests.
            // A standalone directory listing can discard the session as soon as it is cancelled.
            let id = try sendRequest(message, payload: payload, checkCancellation: interruptPendingRequests)
            let response = try receiveResponse(checkCancellation: interruptPendingRequests)
            guard response.id == id else { throw invalidPacket }
            return try checkedResponse(response, expecting: expecting)
        } catch let status as SFTPStatus {
            throw status
        } catch {
            wireUsable = false
            throw error
        }
    }

    private func sendRequest(_ message: Message, payload: (inout WireWriter) -> Void,
                             checkCancellation: Bool = false) throws -> UInt32 {
        nextRequest &+= 1
        var body = WireWriter()
        body.add(nextRequest)
        payload(&body)
        try send(message, body.data, checkCancellation: checkCancellation)
        return nextRequest
    }

    private struct Response {
        let type: UInt8
        let id: UInt32
        let body: WireReader
    }

    private func receiveResponse(checkCancellation: Bool) throws -> Response {
        var reply = try receive(checkCancellation: checkCancellation)
        return try Response(type: reply.byte(), id: reply.integer(), body: reply)
    }

    private func checkedResponse(_ response: Response, expecting: Message) throws -> WireReader {
        var reply = response.body
        if response.type == Message.status.rawValue {
            let code = try reply.integer()
            if code != 0 { throw SFTPStatus(code: code, detail: (try? reply.string()) ?? "") }
        }
        guard response.type == expecting.rawValue else { throw invalidPacket }
        return reply
    }

    private func send(_ message: Message, _ payload: Data, checkCancellation: Bool = true) throws {
        var packet = WireWriter()
        packet.add(UInt32(payload.count + 1))
        packet.data.append(message.rawValue)
        packet.data.append(payload)
        let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
        let fd = input.fileHandleForWriting.fileDescriptor
        try packet.data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw invalidPacket }
            var offset = 0
            while offset < bytes.count {
                try wait(for: POLLOUT, fd: fd, deadline: deadline, checkCancellation: checkCancellation)
                let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if count > 0 { offset += count }
                else if count == 0 || (errno != EINTR && errno != EAGAIN) { throw transportError() }
            }
        }
    }

    private func receive(checkCancellation: Bool = true) throws -> WireReader {
        let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
        var header = WireReader(data: try read(4, deadline: deadline, checkCancellation: checkCancellation))
        let count = try header.integer()
        guard (1...1_048_576).contains(count) else { throw invalidPacket }
        return WireReader(data: try read(Int(count), deadline: deadline, checkCancellation: checkCancellation))
    }

    private func read(_ count: Int, deadline: UInt64, checkCancellation: Bool) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { throw invalidPacket }
            var offset = 0
            while offset < count {
                try wait(for: POLLIN, fd: fd, deadline: deadline, checkCancellation: checkCancellation)
                let amount = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if amount > 0 { offset += amount }
                else if amount == 0 || (errno != EINTR && errno != EAGAIN) { throw transportError() }
            }
        }
        return result
    }

    private func wait(for event: Int32, fd: Int32, deadline: UInt64, checkCancellation: Bool) throws {
        var descriptor = pollfd(fd: fd, events: Int16(event), revents: 0)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if checkCancellation { try cancellation.check() }
            let result = poll(&descriptor, 1, 200)
            if result > 0 {
                if descriptor.revents & Int16(event) != 0 { return }
                throw transportError()
            }
            if result < 0, errno != EINTR { throw transportError() }
        }
        throw MacTernError(message: String(localized: "The SFTP server did not respond in time."))
    }

    private func transportError() -> MacTernError {
        MacTernError(message: stderr.message ?? String(localized: "The SSH file session closed. Open the SSH terminal first if the host requires interactive authentication."))
    }
}

private let invalidPacket = MacTernError(message: String(localized: "The SFTP server returned an invalid packet."))

private extension SFTPSession {
    func transfer(_ job: FileTransferRequest, id: UUID, manifest: URL,
                  progress: @Sendable (FileTransferProgress) -> Void) throws {
        let uploads = job.direction == .upload
        let localStage = job.localStage(id)
        let remoteStage = job.remoteStage(id)
        let remoteItem = RemoteDirectory.itemPath("item", in: remoteStage)
        let localItem = localStage.appendingPathComponent("item")
        let receipt = manifest.appendingPathExtension("publication")

        // A reconnect can occur after rename succeeded but before its response reached the client.
        if FileManager.default.fileExists(atPath: receipt.path) {
            let expected = try JSONDecoder().decode([FileTransferEntry].self, from: Data(contentsOf: receipt))
            if uploads, try transferEntry(remoteItem) == nil, try transferEntry(job.remote) != nil,
               try transferInventory(job.remote) == expected {
                _ = try? request(.removeDirectory, payload: { $0.add(remoteStage) }, expecting: .status)
                return
            }
            if !uploads, try FileTransferDisk.metadata(localItem) == nil, try FileTransferDisk.metadata(job.local) != nil,
               try FileTransferDisk.inventory(job.local, checkCancellation: cancellation.check) == expected {
                try? FileManager.default.removeItem(at: localStage)
                return
            }
        }
        let source = try uploads ? FileTransferDisk.inventory(job.local, checkCancellation: cancellation.check)
                                 : transferInventory(job.remote)
        guard let root = source.first, root.kind == (job.isDirectory ? .directory : .file) else {
            throw FileTransferFailure.sourceChanged
        }
        if uploads {
            guard try transferEntry(job.remote) == nil else { throw RemoteFileFailure.destinationExists }
            try ensureTransferDirectory(remoteStage, privateDirectory: true)
        } else {
            guard try FileTransferDisk.metadata(job.local) == nil else { throw RemoteFileFailure.destinationExists }
            try FileTransferDisk.validateDestinationNames(source, in: job.local.deletingLastPathComponent())
            try FileTransferDisk.createDirectory(localStage, privateDirectory: true)
        }

        if FileManager.default.fileExists(atPath: manifest.path) {
            let saved = try JSONDecoder().decode([FileTransferEntry].self, from: Data(contentsOf: manifest))
            if saved != source {
                guard job.isDirectory else { throw FileTransferFailure.sourceChanged }
                let current = Dictionary(uniqueKeysWithValues: source.map { (Data($0.key.utf8), $0) })
                for item in saved.reversed() where current[Data(item.key.utf8)] != item {
                    try cancellation.check()
                    if uploads {
                        let path = item.remotePath(below: remoteItem)
                        if let staged = try transferEntry(path) {
                            try request(staged.kind == .directory ? .removeDirectory : .remove,
                                        payload: { $0.add(path) }, expecting: .status)
                        }
                    } else {
                        let path = item.localPath(below: localItem)
                        if try FileTransferDisk.metadata(path) != nil { try FileManager.default.removeItem(at: path) }
                    }
                }
                try JSONEncoder().encode(source).write(to: manifest, options: .atomic)
            }
        } else {
            try JSONEncoder().encode(source).write(to: manifest, options: .atomic)
        }

        let total = try source.reduce(UInt64(0)) {
            let (sum, overflow) = $0.addingReportingOverflow($1.byteCount)
            guard !overflow else { throw FileTransferFailure.unsupportedItem }
            return sum
        }
        var completed: UInt64 = 0
        var lastUpdate: UInt64 = 0
        for item in source {
            try cancellation.check()
            let local = item.localPath(below: uploads ? job.local : localItem)
            let remote = item.remotePath(below: uploads ? remoteItem : job.remote)
            switch item.kind {
            case .directory:
                if uploads { try ensureTransferDirectory(remote) }
                else { try FileTransferDisk.createDirectory(local) }
            case .symbolicLink:
                guard let link = item.link else { throw invalidPacket }
                if uploads { try transferLink(link, at: remote) }
                else { try FileTransferDisk.createLink(link, at: local) }
            case .file:
                guard let version = item.version else { throw invalidPacket }
                func update(_ bytes: UInt64) {
                    let now = DispatchTime.now().uptimeNanoseconds
                    if now - lastUpdate >= 250_000_000 {
                        lastUpdate = now
                        progress(.init(bytes: completed + bytes, total: total))
                    }
                }
                if uploads { try uploadTransferFile(local, to: remote, version: version, progress: update) }
                else { try downloadTransferFile(remote, to: local, version: version, progress: update) }
                completed += version.size
            }
        }

        let current = try uploads ? FileTransferDisk.inventory(job.local, checkCancellation: cancellation.check)
                                  : transferInventory(job.remote)
        guard current == source else { throw FileTransferFailure.sourceChanged }
        progress(.init(bytes: total, total: total))
        try cancellation.check()
        if uploads {
            guard try transferEntry(job.remote) == nil else { throw RemoteFileFailure.destinationExists }
            let staged = try transferInventory(remoteItem)
            guard staged.count == source.count else { throw RemoteFileFailure.destinationExists }
            try JSONEncoder().encode(staged).write(to: receipt, options: .atomic)
            try request(.rename, payload: { $0.add(remoteItem); $0.add(job.remote) }, expecting: .status)
            _ = try? request(.removeDirectory, payload: { $0.add(remoteStage) }, expecting: .status, checkCancellation: false)
        } else {
            let staged = try FileTransferDisk.inventory(localItem, checkCancellation: cancellation.check)
            try JSONEncoder().encode(staged).write(to: receipt, options: .atomic)
            try FileTransferDisk.publish(localItem, to: job.local)
            try? FileManager.default.removeItem(at: localStage)
        }
    }

    func transferInventory(_ root: String) throws -> [FileTransferEntry] {
        guard let first = try transferEntry(root) else { throw FileTransferFailure.sourceChanged }
        var output: [FileTransferEntry] = []
        var pending = [first]
        while let item = pending.popLast() {
            try cancellation.check()
            output.append(item)
            guard item.kind == .directory else { continue }
            let folder = item.remotePath(below: root)
            let children = try list(folder, lookupOwners: false).files.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
            for child in children.reversed() {
                let components = item.components + [child.name]
                switch child.kind {
                case .directory: pending.append(.init(components: components, kind: .directory))
                case .file:
                    guard let size = child.size else { throw invalidPacket }
                    pending.append(.init(components: components, kind: .file, version: .init(size: size, modified: child.modified)))
                case .symbolicLink:
                    pending.append(.init(components: components, kind: .symbolicLink, link: try transferLinkTarget(child.path)))
                case .other: throw FileTransferFailure.unsupportedItem
                }
            }
        }
        return output
    }

    func transferEntry(_ path: String) throws -> FileTransferEntry? {
        do {
            var response = try request(.lstat, payload: { $0.add(path) }, expecting: .attributes)
            let attrs = try response.attributes()
            switch attrs.kind {
            case .directory: return .init(components: [], kind: .directory)
            case .file:
                guard let size = attrs.size else { throw invalidPacket }
                return .init(components: [], kind: .file, version: .init(size: size, modified: attrs.modified))
            case .symbolicLink: return .init(components: [], kind: .symbolicLink)
            case .other: throw FileTransferFailure.unsupportedItem
            }
        } catch let status as SFTPStatus where status.code == 2 {
            return nil
        }
    }

    func ensureTransferDirectory(_ path: String, privateDirectory: Bool = false) throws {
        if let entry = try transferEntry(path) {
            guard entry.kind == .directory else { throw RemoteFileFailure.destinationExists }
            return
        }
        try request(.makeDirectory, payload: {
            $0.add(path)
            $0.add(UInt32(privateDirectory ? 4 : 0))
            if privateDirectory { $0.add(UInt32(0o700)) }
        }, expecting: .status)
    }

    func transferLinkTarget(_ path: String) throws -> String {
        var response = try request(.readLink, payload: { $0.add(path) }, expecting: .names)
        guard try response.integer() == 1 else { throw invalidPacket }
        let link = try response.string()
        guard !link.isEmpty, !link.utf8.contains(0) else { throw invalidPacket }
        return link
    }

    func transferLink(_ link: String, at path: String) throws {
        if let entry = try transferEntry(path) {
            guard entry.kind == .symbolicLink, try transferLinkTarget(path).utf8.elementsEqual(link.utf8) else {
                throw RemoteFileFailure.destinationExists
            }
            return
        }
        // OpenSSH SFTP v3 takes the target before the name of the new link.
        try request(.symbolicLink, payload: { $0.add(link); $0.add(path) }, expecting: .status)
    }

    func removeTransferTree(_ path: String) throws {
        guard let entry = try transferEntry(path) else { return }
        guard entry.kind == .directory else { throw RemoteFileFailure.destinationExists }
        try removeTransferDirectory(path)
    }

    func removeTransferDirectory(_ path: String) throws {
        let directory = try list(path, lookupOwners: false)
        guard directory.path.utf8.elementsEqual(path.utf8) else {
            throw RemoteFileFailure.invalidName
        }
        for child in directory.files {
            if child.kind == .directory { try removeTransferDirectory(child.path) }
            else { try request(.remove, payload: { $0.add(child.path) }, expecting: .status) }
        }
        try request(.removeDirectory, payload: { $0.add(path) }, expecting: .status)
    }

    func uploadTransferFile(_ local: URL, to remote: String, version: FileTransferVersion,
                            progress: (UInt64) -> Void) throws {
        guard try FileTransferDisk.metadata(local)?.version == version else { throw FileTransferFailure.sourceChanged }
        let existing = try transferEntry(remote)
        guard existing == nil || existing?.kind == .file else { throw RemoteFileFailure.destinationExists }
        let source = try FileHandle(forReadingFrom: local)
        defer { try? source.close() }
        try withHandle(.open, payload: {
            $0.add(remote); $0.add(UInt32(existing == nil ? 0x2B : 3)); $0.add(UInt32(0))
        }) { handle in
            var offset = existing?.byteCount ?? 0
            if try offset > version.size || !matchesTransferPrefix(source, handle: handle, size: offset) {
                try request(.fsetstat, payload: { $0.add(handle); $0.add(UInt32(1)); $0.add(UInt64(0)) }, expecting: .status)
                offset = 0
            }
            progress(offset)
            try source.seek(toOffset: offset)
            while offset < version.size {
                try cancellation.check()
                let length = Int(min(version.size - offset, 32_768))
                guard let chunk = try source.read(upToCount: length), !chunk.isEmpty else { throw FileTransferFailure.sourceChanged }
                try request(.write, payload: { $0.add(handle); $0.add(offset); $0.add(chunk) }, expecting: .status)
                offset += UInt64(chunk.count)
                progress(offset)
            }
            guard try FileTransferDisk.metadata(local)?.version == version else { throw FileTransferFailure.sourceChanged }
        }
    }

    func downloadTransferFile(_ remote: String, to local: URL, version: FileTransferVersion,
                              progress: (UInt64) -> Void) throws {
        let existing = try FileTransferDisk.metadata(local)
        guard existing == nil || existing?.kind == .file else { throw RemoteFileFailure.destinationExists }
        if existing == nil {
            try FileTransferDisk.createPartialFile(local)
        }
        let target = try FileHandle(forUpdating: local)
        defer { try? target.close() }
        try withHandle(.open, payload: { $0.add(remote); $0.add(UInt32(1)); $0.add(UInt32(0)) }) { handle in
            try checkTransferSource(handle, version: version)
            var offset = existing?.byteCount ?? 0
            if try offset > version.size || !matchesTransferPrefix(target, handle: handle, size: offset) {
                try target.truncate(atOffset: 0)
                offset = 0
            }
            progress(offset)
            try target.seek(toOffset: offset)
            while offset < version.size {
                try cancellation.check()
                let data = try readTransferChunk(handle, at: offset, length: UInt32(min(32_768, version.size - offset)))
                try target.write(contentsOf: data)
                offset += UInt64(data.count)
                progress(offset)
            }
            try checkTransferSource(handle, version: version)
            try target.synchronize()
        }
    }

    func checkTransferSource(_ handle: Data, version: FileTransferVersion) throws {
        var response = try request(.fstat, payload: { $0.add(handle) }, expecting: .attributes)
        let current = try response.attributes()
        guard current.kind == .file, current.size == version.size, current.modified == version.modified else {
            throw FileTransferFailure.sourceChanged
        }
    }

    func readTransferChunk(_ handle: Data, at offset: UInt64, length: UInt32) throws -> Data {
        do {
            var response = try request(.read, payload: { $0.add(handle); $0.add(offset); $0.add(length) }, expecting: .data)
            let chunk = try response.blob()
            guard !chunk.isEmpty, chunk.count <= length else { throw invalidPacket }
            return chunk
        } catch let status as SFTPStatus where status.code == 1 {
            throw FileTransferFailure.sourceChanged
        }
    }

    func matchesTransferPrefix(_ local: FileHandle, handle: Data, size: UInt64) throws -> Bool {
        guard size > 0 else { return true }
        let length = min(size, 32_768)
        for start in size > length ? [0, size - length] : [0] {
            try local.seek(toOffset: start)
            var offset = start
            while offset < start + length {
                let bytes = try readTransferChunk(handle, at: offset, length: UInt32(start + length - offset))
                guard try local.read(upToCount: bytes.count) == bytes else { return false }
                offset += UInt64(bytes.count)
            }
        }
        return true
    }
}

private struct SFTPStatus: LocalizedError {
    let code: UInt32
    let detail: String

    var errorDescription: String? {
        let text = String(detail.prefix(300))
        return text.isEmpty
            ? String(localized: "SFTP returned status \(code).")
            : String(localized: "SFTP status \(code): \(text)")
    }
}

private struct WireWriter {
    var data = Data()

    mutating func add<T: FixedWidthInteger>(_ number: T) {
        var value = number.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    mutating func add(_ bytes: Data) {
        add(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func add(_ text: String) { add(Data(text.utf8)) }
}

private struct WireReader {
    let data: Data
    private(set) var offset = 0

    mutating func byte() throws -> UInt8 {
        guard offset < data.count else { throw invalidPacket }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func integer() throws -> UInt32 { try number(UInt32.self) }

    mutating func blob() throws -> Data {
        let length = Int(try integer())
        guard length <= data.count - offset else { throw invalidPacket }
        defer { offset += length }
        return data.subdata(in: offset..<(offset + length))
    }

    mutating func string() throws -> String {
        guard let value = String(data: try blob(), encoding: .utf8) else { throw invalidPacket }
        return value
    }

    mutating func attributes() throws -> (kind: RemoteFile.Kind, size: UInt64?, modified: Date?,
                                         permissions: RemoteFilePermissions?, ownerID: UInt32?, groupID: UInt32?) {
        let flags = try integer()
        let size = flags & 1 != 0 ? try number(UInt64.self) : nil
        let ownerID = flags & 2 != 0 ? try integer() : nil
        let groupID = flags & 2 != 0 ? try integer() : nil
        let mode = flags & 4 != 0 ? try integer() : nil
        let permissions = mode.map { RemoteFilePermissions(bits: $0 & 0o7777) }
        var modified: Date?
        if flags & 8 != 0 {
            _ = try integer()
            modified = Date(timeIntervalSince1970: TimeInterval(try integer()))
        }
        if flags & 0x80000000 != 0 {
            let count = try integer()
            guard count <= 1_024 else { throw invalidPacket }
            for _ in 0..<count { _ = try blob(); _ = try blob() }
        }
        let kind: RemoteFile.Kind
        switch (mode ?? 0) & 0o170000 {
        case 0o040000: kind = .directory
        case 0o100000: kind = .file
        case 0o120000: kind = .symbolicLink
        default: kind = .other
        }
        return (kind, size, modified, permissions, ownerID, groupID)
    }

    private mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let width = MemoryLayout<T>.size
        guard width <= data.count - offset else { throw invalidPacket }
        defer { offset += width }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self).bigEndian }
    }
}

private final class SFTPDiagnostic: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Data()

    var message: String? {
        lock.withLock {
            let text = String(decoding: last, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    func drain(_ handle: FileHandle) {
        defer { try? handle.close() }
        while let data = try? handle.read(upToCount: 2048), !data.isEmpty {
            lock.withLock { last.append(data); last = Data(last.suffix(2048)) }
        }
    }
}
