import Darwin
import Foundation

// A private, one-use password handoff to the askpass child of this SSH process.
final class SSHPasswordPrompt: @unchecked Sendable {
    static let socketVariable = "MACTERN_SSH_ASKPASS_SOCKET"
    private static let terminalVariable = "MACTERN_SSH_ASKPASS_TERMINAL"
    private static let diagnosticVariable = "MACTERN_SSH_ASKPASS_DIAGNOSTIC"
    private static let maximumRequestLength = 8192
    static let environmentKeys = ["SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "SSH_ASKPASS_PROMPT",
                                  socketVariable, terminalVariable, diagnosticVariable]
    private let path: String
    private let listener: Int32
    private let terminal: Bool
    private let proxyDepth: Int
    private let diagnostic: SSHDiagnosticAttempt?
    private var password: Data?
    private var submittedSavedPassword = false
    private var source: (any DispatchSourceRead)?

    init?(password: Data?, directory: URL, terminal: Bool, proxyDepth: Int = 0,
          diagnostic: SSHDiagnosticAttempt? = nil) {
        let path = directory.appendingPathComponent("p-\(UUID().uuidString.prefix(16))").path
        guard let fd = Self.socket() else { return nil }
        guard Self.withAddress(path, { bind(fd, $0, $1) }) == 0 else {
            close(fd)
            return nil
        }
        guard listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            close(fd)
            unlink(path)
            return nil
        }
        self.path = path
        self.listener = fd
        self.password = password
        self.terminal = terminal
        self.proxyDepth = proxyDepth
        self.diagnostic = diagnostic
    }

    deinit {
        if let source {
            source.cancel()
        } else {
            close(listener)
            unlink(path)
        }
    }

    func environment(_ base: [String: String]) -> [String: String] {
        var environment = base
        environment["SSH_ASKPASS"] = Bundle.main.executablePath
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["SSH_ASKPASS_PROMPT"] = nil
        environment[Self.socketVariable] = path
        environment[Self.terminalVariable] = terminal ? "1" : nil
        environment[Self.diagnosticVariable] = diagnostic != nil ? "1" : nil
        return environment
    }

    func start(for sshPID: pid_t) {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in self?.servePassword(toChildOf: sshPID) }
        source.setCancelHandler { [listener, path] in
            close(listener)
            unlink(path)
        }
        self.source = source
        source.activate()
    }

    private func servePassword(toChildOf sshPID: pid_t) {
        let peer = accept(listener, nil, nil)
        guard peer >= 0 else { return }
        let stream = FileHandle(fileDescriptor: peer, closeOnDealloc: true)
        let flags = fcntl(peer, F_GETFL)
        guard flags >= 0, fcntl(peer, F_SETFL, flags & ~O_NONBLOCK) != -1,
              fcntl(peer, F_SETFD, FD_CLOEXEC) != -1 else { return }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(peer, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return }
        // Each managed ProxyCommand execs its own ssh with a different askpass socket.
        for _ in 0...proxyDepth {
            var info = proc_bsdinfo()
            let count = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, count) == count,
                  info.pbi_uid == getuid() else { return }
            pid = pid_t(info.pbi_ppid)
        }
        guard pid == sshPID else { return }
        _ = fcntl(peer, F_SETNOSIGPIPE, 1)
        if let diagnostic {
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            guard setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  let request = try? Self.readRequest(from: stream), let visibility = request.first else { return }
            let prompt = String(decoding: request.dropFirst(), as: UTF8.self)
            if visibility == 0, Self.isLoginPasswordPrompt(prompt) {
                if let password {
                    if (try? stream.write(contentsOf: password)) != nil {
                        self.password = nil
                        submittedSavedPassword = true
                        diagnostic.log(String(localized: "Submitted the saved SSH login password to OpenSSH."))
                    }
                    return
                }
                if submittedSavedPassword {
                    submittedSavedPassword = false
                    diagnostic.log(String(localized: "The server requested the login password again. Enter the current password to continue."))
                }
            }
            diagnostic.credential(SSHCredentialRequest(prompt: prompt, visible: visibility == 1) { response in
                defer { try? stream.close() }
                if let response { try? stream.write(contentsOf: response.isEmpty ? Data([0]) : response) }
            })
        } else if let password {
            self.password = nil
            try? stream.write(contentsOf: password)
        }
    }

    private static func readRequest(from stream: FileHandle) throws -> Data? {
        // The helper closes its write side once the complete request has been sent.
        var request = Data()
        while request.count <= maximumRequestLength,
              let chunk = try stream.read(upToCount: maximumRequestLength + 1 - request.count), !chunk.isEmpty {
            request.append(chunk)
        }
        guard (2...maximumRequestLength).contains(request.count), request.first == 0 || request.first == 1 else { return nil }
        return request
    }

    private static func isLoginPasswordPrompt(_ prompt: String) -> Bool {
        prompt.contains("@") && prompt.hasSuffix("'s password: ")
    }

    // The same signed executable can act as ssh's askpass program without starting SwiftUI.
    static func runHelperIfRequested(_ arguments: ArraySlice<String>) {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment[socketVariable], let prompt = arguments.first, arguments.count == 1,
              environment["SSH_ASKPASS"] == Bundle.main.executablePath else { return }
        guard isChildOfOpenSSH else { exit(EXIT_FAILURE) }

        let hint = environment["SSH_ASKPASS_PROMPT"]
        if hint == "none" { exit(EXIT_SUCCESS) }
        if environment[diagnosticVariable] == "1" {
            guard hint != "confirm", !prompt.contains("Are you sure you want to continue connecting"),
                  prompt.utf8.count < maximumRequestLength else { exit(EXIT_FAILURE) }
            let response = receivePassword(path, prompt: Data([hint == "noecho" || hint == nil ? 0 : 1]) + Data(prompt.utf8))
            guard let response, !response.isEmpty else { exit(EXIT_FAILURE) }
            respond(response == Data([0]) ? Data() : response)
        }
        if hint == nil, isLoginPasswordPrompt(prompt),
           let password = receivePassword(path), !password.isEmpty {
            respond(password)
        }
        guard environment[terminalVariable] == "1" else { exit(EXIT_FAILURE) }
        let echo = hint == "confirm" || prompt.contains("Are you sure you want to continue connecting")
            || prompt.hasPrefix("Please type 'yes' or 'no'")
        var buffer = [CChar](repeating: 0, count: SSHPasswordKeychain.maximumLength + 2)
        let flags = RPP_REQUIRE_TTY | (echo ? RPP_ECHO_ON : RPP_ECHO_OFF)
        guard readpassphrase(prompt, &buffer, buffer.count, flags) != nil else { exit(EXIT_FAILURE) }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        respond(buffer.withUnsafeBytes { Data($0.prefix(length)) })
    }

    static var isChildOfOpenSSH: Bool {
        let selected = ProcessInfo.processInfo.environment[OpenSSH.clientEnvironmentKey] ?? SSHClientMode.system.ssh
        guard let executable = realpath(selected, nil) else { return false }
        defer { free(executable) }
        var parent = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(getppid(), &parent, UInt32(parent.count)) > 0
            && strcmp(parent, executable) == 0
    }

    private static func respond(_ response: Data) -> Never {
        do {
            try FileHandle.standardOutput.write(contentsOf: response)
            try FileHandle.standardOutput.write(contentsOf: Data([10]))
            exit(EXIT_SUCCESS)
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    private static func receivePassword(_ path: String, prompt: Data? = nil) -> Data? {
        guard let fd = socket() else { return nil }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? stream.close() }
        var timeout = timeval(tv_sec: prompt == nil ? 5 : 180, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard withAddress(path, { connect(fd, $0, $1) }) == 0 else { return nil }
        if let prompt {
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            guard (try? stream.write(contentsOf: prompt)) != nil else { return nil }
            shutdown(fd, SHUT_WR)
        }
        return try? stream.readToEnd()
    }

    private static func socket() -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func withAddress<T>(_ path: String, _ operation: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                operation($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
