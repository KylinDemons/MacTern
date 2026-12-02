import Darwin
import Foundation

struct SFTPClient: RemoteFileClient {
    let host: HostProfile
    let ssh: OpenSSH

    func list(_ path: String) async throws -> RemoteDirectory {
        try await perform { try $0.list(path) }
    }

    func upload(_ local: URL, into directory: String) async throws {
        try await perform { try $0.upload(local, into: directory) }
    }

    func download(_ remote: RemoteFile, to local: URL) async throws {
        try await perform { try $0.download(remote.path, to: local) }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable (SFTPSession) throws -> T) async throws -> T {
        if let message = host.validationMessage { throw MacTernError(message: message) }
        let cancellation = SFTPCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [host, ssh] in
                    do {
                        try cancellation.check()
                        let session = try SFTPSession(invocation: ssh.sftpInvocation(for: host), cancellation: cancellation)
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
        case remove, realPath = 16, rename = 18
        case status = 101, handle, data, names
        case extended = 200, extendedReply
    }

    private static let ownerLookupExtension = "users-groups-by-id@openssh.com"
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let stderr = SFTPDiagnostic()
    private let cancellation: SFTPCancellation
    private let invocation: SSHInvocation
    private var nextRequest: UInt32 = 0
    private var wireUsable = true
    private var supportsOwnerLookup = false

    init(invocation: SSHInvocation, cancellation: SFTPCancellation) throws {
        self.cancellation = cancellation
        self.invocation = invocation
        try cancellation.check()
        child.executableURL = URL(fileURLWithPath: OpenSSH.executable)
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
                    break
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

    func list(_ path: String) throws -> RemoteDirectory {
        var resolved = try request(.realPath, payload: { $0.add(path) }, expecting: .names)
        guard try resolved.integer() == 1 else { throw invalidPacket }
        let directory = try resolved.string()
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
                                                permissions: attributes.permissions, ownerID: attributes.ownerID))
                    }
                    if files.count > 50_000 {
                        throw MacTernError(message: String(localized: "This folder exceeds the 50,000-item limit."))
                    }
                } catch let status as SFTPStatus where status.code == 1 {
                    return files
                }
            }
        }
        if supportsOwnerLookup {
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
                var offset: UInt64 = 0
                while let chunk = try source.read(upToCount: 32_768), !chunk.isEmpty {
                    try request(.write, payload: {
                        $0.add(handle); $0.add(offset); $0.add(chunk)
                    }, expecting: .status)
                    offset += UInt64(chunk.count)
                }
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
        nextRequest &+= 1
        var body = WireWriter()
        body.add(nextRequest)
        payload(&body)
        do {
            // Once a request is sent, consume its reply before any close or cleanup request.
            try send(message, body.data, checkCancellation: false)
            var reply = try receive(checkCancellation: false)
            let type = try reply.byte()
            guard try reply.integer() == nextRequest else { throw invalidPacket }
            if type == Message.status.rawValue {
                let code = try reply.integer()
                if code != 0 { throw SFTPStatus(code: code, detail: (try? reply.string()) ?? "") }
            }
            guard type == expecting.rawValue else { throw invalidPacket }
            return reply
        } catch let status as SFTPStatus {
            throw status
        } catch {
            wireUsable = false
            throw error
        }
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
                                         permissions: RemoteFilePermissions?, ownerID: UInt32?) {
        let flags = try integer()
        let size = flags & 1 != 0 ? try number(UInt64.self) : nil
        let ownerID = flags & 2 != 0 ? try integer() : nil
        if ownerID != nil { _ = try integer() } // Group ID is not displayed.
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
        let type = (mode ?? 0) & 0o170000
        let kind: RemoteFile.Kind = type == 0o040000 ? .directory : (type == 0o100000 ? .file : .other)
        return (kind, size, modified, permissions, ownerID)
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
