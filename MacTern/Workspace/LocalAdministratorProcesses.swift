import Darwin
import Foundation
import OSLog
import Security

private enum AdministratorProcessRequest: Codable, Sendable {
    case read
    case signal(LocalProcessSignal, LocalProcess.ID)
}

private enum AdministratorProcessReply: Codable {
    case processes([LocalProcess])
    case done
    case failure(Int32)
}

enum LocalAdministratorProcessHelper {
    static let argument = "--administrator-process-helper"

    static func run(_ arguments: ArraySlice<String>) -> Never {
        guard geteuid() == 0, arguments.count == 2, let path = arguments.first,
              let pid = arguments.last.flatMap(pid_t.init), pid > 1 else {
            fputs("Invalid administrator helper credentials or arguments.\n", stderr)
            exit(EXIT_FAILURE)
        }
        do {
            try serve(path: path, parent: pid)
            exit(EXIT_SUCCESS)
        } catch {
            fputs("Administrator process connection failed: \(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func serve(path: String, parent: pid_t) throws {
        let channel = try ProcessSocket()
        try channel.connect(path: path)
        guard channel.peerPID == parent else { throw POSIXError(.EACCES) }
        let inventory = LocalProcessInventory()
        while let request = try channel.receive(AdministratorProcessRequest.self) {
            let reply: AdministratorProcessReply
            do {
                switch request {
                case .read:
                    reply = .processes(try inventory.read())
                case .signal(let signal, let id):
                    try signal.send(to: id)
                    reply = .done
                }
            } catch {
                reply = .failure((error as? POSIXError)?.code.rawValue ?? EIO)
            }
            try channel.send(reply)
        }
    }
}

private final class AdministratorProcessConnection {
    private static let log = Logger(subsystem: "com.mactern.MacTern", category: "ProcessAuthorization")

    // The only elevated command copies the app executable and its signed Info.plist
    // into a root-only directory. The running app's CDHash pins the copy before execution.
    private static let launcher = #"""
    set -eu
    umask 077
    cd /
    directory=$(/usr/bin/mktemp -d /private/tmp/com.mactern.process-helper.XXXXXXXX)
    phase=staging
    trap 'status=$?; /bin/rm -rf "$directory"
          if [ "$status" -ne 0 ]; then printf "Failed during %s (status %s)\n" "$phase" "$status" >&2; fi' EXIT
    bundle="$directory/MacTern.app"
    /bin/mkdir -p "$bundle/Contents/MacOS"
    [ -f "$1" ] && [ -f "$2" ] || exit 1
    /bin/cp -X "$1" "$bundle/Contents/MacOS/MacTern"
    /bin/cp -X "$2" "$bundle/Contents/Info.plist"
    phase=signature-verification
    /usr/bin/codesign --verify --strict --ignore-resources --architecture "$4" -R="$3" "$bundle"
    phase=helper-execution
    /usr/bin/arch "-$4" "$bundle/Contents/MacOS/MacTern" "$5" "$6" "$7"
    """#

    private static let authorizationScript = #"""
    on run arguments
        set commandText to "/usr/bin/env -i /bin/sh -c"
        repeat with part in items 2 thru -1 of arguments
            set commandText to commandText & " " & quoted form of (contents of part)
        end repeat
        try
            return do shell script commandText with administrator privileges with prompt (item 1 of arguments)
        on error errorMessage number errorNumber
            if errorNumber is -128 then return "cancelled"
            error errorMessage number errorNumber
        end try
    end run
    """#

    private let channel: ProcessSocket
    private let authorization: Process

    static var unavailable: MacTernError {
        MacTernError(message: String(localized: "The administrator process session is unavailable."))
    }

    init() throws {
        guard let executable = Bundle.main.executableURL?.path else { throw Self.unavailable }
        let requirement = try Self.signingRequirement()
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist").path
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif

        // Only MacTern listens on this per-session socket. The helper checks the
        // listener's kernel-reported PID before accepting any requests.
        let directory = URL(fileURLWithPath: "/private/tmp/com.mactern.process.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("socket").path
        let listener = try ProcessSocket()
        try listener.listen(path: path)

        let prompt = String(localized: "MacTern will use administrator access to read and quit local processes.")
        let output = Pipe()
        let errors = Pipe()
        let authorization = Process()
        authorization.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        authorization.arguments = ["-e", Self.authorizationScript, prompt, Self.launcher, "mactern-processes",
                                   executable, plist, requirement, architecture, LocalAdministratorProcessHelper.argument,
                                   path, String(getpid())]
        authorization.standardInput = FileHandle.nullDevice
        authorization.standardOutput = output
        authorization.standardError = errors
        try authorization.run()

        do {
            channel = try Self.acceptHelper(on: listener, authorization: authorization, output: output, errors: errors)
        } catch {
            if authorization.isRunning { authorization.terminate() }
            throw error
        }
        self.authorization = authorization
    }

    private static func acceptHelper(on listener: ProcessSocket, authorization: Process,
                                     output: Pipe, errors: Pipe) throws -> ProcessSocket {
        let deadline = DispatchTime.now() + .seconds(300)
        while authorization.isRunning, DispatchTime.now() < deadline {
            var watched = pollfd(fd: listener.descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&watched, 1, 100)
            if ready < 0, errno == EINTR { continue }
            if ready < 0 { throw unavailable }
            if ready > 0 {
                let client = try listener.accept()
                if client.peerUser == 0 {
                    try client.setTimeout()
                    return client
                }
            }
        }
        if !authorization.isRunning {
            let result = output.fileHandleForReading.availableData
            if String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "cancelled" {
                throw CancellationError()
            }
            let detail = String(decoding: errors.fileHandleForReading.availableData.suffix(1500), as: UTF8.self)
            log.error("Administrator subprocess exited with status \(authorization.terminationStatus): \(detail, privacy: .public)")
        }
        throw unavailable
    }

    func send(_ request: AdministratorProcessRequest) throws -> AdministratorProcessReply {
        try channel.send(request)
        guard let reply = try channel.receive(AdministratorProcessReply.self) else { throw Self.unavailable }
        return reply
    }

    private static func signingRequirement() throws -> String {
        var runningCode: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &runningCode) == errSecSuccess, let runningCode,
              SecCodeCopyStaticCode(runningCode, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              hash.count == 20 else { throw unavailable }
        let cdhash = hash.map { String(format: "%02x", $0) }.joined()
        let requirement = "cdhash H\"\(cdhash)\""
        var codeRequirement: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &codeRequirement) == errSecSuccess,
              let codeRequirement, SecCodeCheckValidity(runningCode, [], codeRequirement) == errSecSuccess else {
            throw unavailable
        }
        return requirement
    }
}

private final class ProcessSocket {
    let descriptor: Int32
    private var pending = Data()

    init(descriptor: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
        guard descriptor >= 0 else { throw Self.error }
        var noSignal: Int32 = 1
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            let error = Self.error
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    var peerPID: pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return nil }
        return pid
    }

    var peerUser: uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0 else { return nil }
        return uid
    }

    func listen(path: String) throws {
        try Self.withAddress(path) { address, size in
            guard bind(descriptor, address, size) == 0, Darwin.listen(descriptor, 4) == 0 else { throw Self.error }
        }
    }

    func accept() throws -> ProcessSocket {
        try ProcessSocket(descriptor: Darwin.accept(descriptor, nil, nil))
    }

    func connect(path: String) throws {
        try Self.withAddress(path) { address, size in
            guard Darwin.connect(descriptor, address, size) == 0 else { throw Self.error }
        }
    }

    func setTimeout() throws {
        var timeout = timeval(tv_sec: 12, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 else { throw Self.error }
    }

    func send<T: Encodable>(_ value: T) throws {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw Self.error }
                offset += written
            }
        }
    }

    func receive<T: Decodable>(_ type: T.Type) throws -> T? {
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while pending.firstIndex(of: 0x0A) == nil, pending.count < 16_777_216 {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count == 0, pending.isEmpty { return nil }
            guard count > 0 else { throw Self.error }
            pending.append(contentsOf: buffer.prefix(count))
        }
        guard let end = pending.firstIndex(of: 0x0A) else { throw POSIXError(.EMSGSIZE) }
        defer { pending.removeSubrange(...end) }
        return try JSONDecoder().decode(type, from: pending.prefix(upTo: end))
    }

    private static var error: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func withAddress(_ path: String,
                                    _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Void) throws {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        address.sun_family = sa_family_t(AF_UNIX)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, size) }
        }
    }
}

final class LocalProcessClient: @unchecked Sendable {
    // The inventory and the administrator connection are confined to this queue.
    private let queue = DispatchQueue(label: "com.mactern.processes", qos: .userInitiated)
    private let inventory = LocalProcessInventory()
    private var connection: AdministratorProcessConnection?

    func read(administrator: Bool) async throws -> [LocalProcess] {
        try await perform {
            guard administrator else { return try self.inventory.read() }
            return try self.readAsAdministrator()
        }
    }

    func authorize() async throws -> [LocalProcess] {
        try await perform {
            if self.connection == nil { self.connection = try AdministratorProcessConnection() }
            return try self.readAsAdministrator()
        }
    }

    func signal(_ signal: LocalProcessSignal, to id: LocalProcess.ID, administrator: Bool) async throws {
        try await perform {
            guard administrator else { return try signal.send(to: id) }
            guard case .done = try self.send(.signal(signal, id)) else {
                self.connection = nil
                throw AdministratorProcessConnection.unavailable
            }
        }
    }

    private func readAsAdministrator() throws -> [LocalProcess] {
        guard case .processes(let processes) = try send(.read) else {
            connection = nil
            throw AdministratorProcessConnection.unavailable
        }
        return processes
    }

    private func send(_ request: AdministratorProcessRequest) throws -> AdministratorProcessReply {
        guard let connection else { throw AdministratorProcessConnection.unavailable }
        let reply: AdministratorProcessReply
        do {
            reply = try connection.send(request)
        } catch {
            self.connection = nil
            throw AdministratorProcessConnection.unavailable
        }
        if case .failure(let code) = reply {
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return reply
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }
}
