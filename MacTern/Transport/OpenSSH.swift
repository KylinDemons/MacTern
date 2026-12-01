import CryptoKit
import Darwin
import Foundation

struct SSHInvocation: Sendable {
    let arguments: [String]
    fileprivate let passwordPrompt: SSHPasswordPrompt?
    fileprivate let hopPrompts: [SSHPasswordPrompt]
    fileprivate let proxyScripts: SSHProxyScripts?
    fileprivate let x11Display: X11DisplayConfiguration?

    func environment(_ base: [String: String]) -> [String: String] {
        var environment = passwordPrompt?.environment(base) ?? base
        x11Display?.apply(to: &environment)
        return environment
    }

    func startPasswordPrompts(for pid: pid_t) {
        passwordPrompt?.start(for: pid)
        for prompt in hopPrompts { prompt.start(for: pid) }
    }
}

final class OpenSSH: Sendable {
    static let executable = "/usr/bin/ssh"

    private let configurationFile: URL?
    private let controlDirectory: URL?

    init(configurationFile: URL? = nil) {
        self.configurationFile = configurationFile
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mt-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            controlDirectory = directory
        } catch {
            controlDirectory = nil
        }
    }

    func terminalInvocation(for host: HostProfile, x11Display: X11DisplayConfiguration? = nil) throws -> SSHInvocation {
        try invocation(for: host, interactive: true, x11Display: x11Display)
    }

    func sftpInvocation(for host: HostProfile) throws -> SSHInvocation {
        try invocation(for: host, interactive: false, subsystem: true, command: "sftp")
    }

    func run(_ command: String, on host: HostProfile, unavailableMessage: String? = nil) async throws -> String {
        if let message = host.validationMessage { throw MacTernError(message: message) }
        let invocation = try invocation(for: host, interactive: false, command: command)
        let output = try await CommandRunner.run(Self.executable, arguments: invocation.arguments,
                                                 sshInvocation: invocation)
        if output.status == 64, let unavailableMessage {
            throw MacTernError(message: unavailableMessage)
        }
        return try output.checkedText()
    }

    func shutdown(_ hosts: [HostProfile]) {
        guard let controlDirectory else { return }
        // Ask existing mux masters to exit before removing their private sockets.
        for host in hosts where host.kind == .ssh {
            guard let path = controlPath(for: host), FileManager.default.fileExists(atPath: path) else { continue }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Self.executable)
            process.arguments = ["-F", "/dev/null", "-S", path, "-O", "exit", "--", "localhost"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil { process.waitUntilExit() }
        }
        try? FileManager.default.removeItem(at: controlDirectory)
    }

    private func controlPath(for host: HostProfile) -> String? {
        guard let controlDirectory else { return nil }
        // A different endpoint/configuration must never pick up the old master.
        let hops = host.jumpChain.flatMap { hop -> [String] in
            switch hop {
            case .legacy(let value): return ["legacy", value]
            case .profile(let id): return ["profile"] + (host.jumpProfiles[id].map(endpointIdentity) ?? [id.uuidString])
            }
        }
        // A mux master owns the display and the trust level for all of its X11 channels.
        let destination = endpointIdentity(host) + [host.sshX11Mode?.rawValue ?? ""]
        let digest = SHA256Digest.shortHex(for: (destination + hops).joined(separator: "\u{0}"))
        let path = controlDirectory.appendingPathComponent(digest).path
        // OpenSSH appends a temporary suffix while creating its control listener.
        return path.utf8.count + 17 < 104 ? path : nil
    }

    private func endpointIdentity(_ host: HostProfile) -> [String] {
        let auth = host.authentication
        return [host.id.uuidString, host.address, host.user, host.port.map(String.init) ?? "",
                host.identityPath, auth.method.rawValue, auth.promptOrder.rawValue,
                auth.certificatePath, host.sshPasswordID?.uuidString ?? ""]
    }

    private func invocation(for host: HostProfile, interactive: Bool, subsystem: Bool = false,
                            command: String? = nil, x11Display: X11DisplayConfiguration? = nil) throws -> SSHInvocation {
        let x11Mode = interactive ? host.sshX11Mode : nil
        if x11Mode != nil, x11Display == nil {
            throw MacTernError(message: String(localized: "The MacTern X11 display could not start."))
        }
        let prompt = passwordPrompt(for: host, interactive: interactive)
        let authentication = host.authentication
        var args = connectionArguments(hasPassword: prompt != nil)
        if let x11Mode, let x11Display {
            args += ["-o", "ForwardX11=yes", "-o", "XAuthLocation=\(x11Display.xauth.path)"]
            switch x11Mode {
            case .automatic: break
            case .untrusted: args += ["-o", "ForwardX11Trusted=no"]
            case .trusted: args += ["-o", "ForwardX11Trusted=yes"]
            }
        } else {
            args.append("-x")
        }
        if interactive {
            args += ["-tt", "-o", "BatchMode=no", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
        } else {
            args += ["-T", "-o", prompt == nil ? "BatchMode=yes" : "BatchMode=no", "-o", "ClearAllForwardings=yes",
                     "-o", "RemoteCommand=none"]
            if prompt != nil { args += ["-o", "NumberOfPasswordPrompts=1"] }
        }
        if let path = controlPath(for: host) {
            // Forwarded displays belong to individual terminals. A master can still serve SFTP and probes.
            let needsOwnConnection = x11Mode != nil || authentication.method == .askEveryTime
            let master = interactive ? (needsOwnConnection ? "yes" : "auto") : "no"
            args += ["-S", path, "-o", "ControlMaster=\(master)"]
            if interactive { args += ["-o", x11Mode == nil ? "ControlPersist=60" : "ControlPersist=no"] }
        } else {
            args += ["-o", "ControlPath=none"]
        }
        let legacyHops = host.jumpChain.compactMap(\.legacyValue)
        var proxyScripts: SSHProxyScripts?
        var hopPrompts: [SSHPasswordPrompt] = []
        if legacyHops.count != host.jumpChain.count {
            let route = try proxyRoute(for: host, interactive: interactive)
            proxyScripts = route.scripts
            hopPrompts = route.prompts
            args += ["-o", route.proxyCommand]
        } else if !legacyHops.isEmpty {
            args += ["-J", legacyHops.joined(separator: ",")]
        }
        args += endpointArguments(for: host)
        if subsystem { args.append("-s") }
        args += ["--", host.address]
        if let command { args.append(command) }
        return SSHInvocation(arguments: args, passwordPrompt: prompt, hopPrompts: hopPrompts,
                             proxyScripts: proxyScripts, x11Display: x11Display)
    }

    private func proxyRoute(for host: HostProfile, interactive: Bool) throws
        -> (scripts: SSHProxyScripts, prompts: [SSHPasswordPrompt], proxyCommand: String) {
        guard let controlDirectory, !host.address.contains("'") else {
            throw MacTernError(message: String(localized: "Could not prepare the SSH jump host chain."))
        }
        let scripts = try SSHProxyScripts(in: controlDirectory)
        var prompts: [SSHPasswordPrompt] = []
        var proxyCommand = "ProxyCommand=none"
        for (index, hop) in host.jumpChain.enumerated() {
            var args: [String]
            let target: String
            let prompt: SSHPasswordPrompt?
            switch hop {
            case .profile(let id):
                guard let server = host.jumpProfiles[id] else {
                    throw MacTernError(message: String(localized: "Select an available SSH connection for hop \(index + 1)."))
                }
                prompt = passwordPrompt(for: server, interactive: interactive, proxyDepth: host.jumpChain.count - index)
                args = connectionArguments(hasPassword: prompt != nil) + endpointArguments(for: server)
                target = server.address
            case .legacy(let value):
                guard let destination = legacyDestination(value) else {
                    throw MacTernError(message: String(localized: "Enter a jump host alias or user@host without spaces."))
                }
                prompt = nil
                args = connectionArguments(hasPassword: false) + destination.options
                target = destination.address
            }
            // OpenSSH expands %h into a single-quoted shell argument in the preceding hop.
            guard index == 0 || !target.contains("'") else {
                throw MacTernError(message: String(localized: "Could not prepare the SSH jump host chain."))
            }
            if let prompt { prompts.append(prompt) }
            if !interactive, prompt != nil { args += ["-o", "NumberOfPasswordPrompts=1"] }
            args += ["-o", interactive || prompt != nil ? "BatchMode=no" : "BatchMode=yes",
                     "-x", "-o", "ControlPath=none", "-o", "RemoteCommand=none", "-o", proxyCommand]
            proxyCommand = try scripts.addHop(arguments: args, target: target, prompt: prompt, index: index)
        }
        return (scripts, prompts, proxyCommand)
    }

    private func passwordPrompt(for host: HostProfile, interactive: Bool, proxyDepth: Int = 0) -> SSHPasswordPrompt? {
        guard let id = host.sshPasswordID, let controlDirectory,
              let password = try? SSHPasswordKeychain.read(id: id, allowInteraction: interactive) else { return nil }
        return SSHPasswordPrompt(password: password, directory: controlDirectory, terminal: interactive, proxyDepth: proxyDepth)
    }

    private func connectionArguments(hasPassword: Bool) -> [String] {
        var args = configurationFile.map { ["-F", $0.path] } ?? []
        args += ["-o", "ConnectTimeout=10", "-o", "ForwardAgent=no"]
        if hasPassword {
            // OpenSSH must verify the host key before receiving a saved credential.
            args += ["-o", "StrictHostKeyChecking=ask", "-o", "NoHostAuthenticationForProxyCommand=no"]
        }
        return args
    }

    private func endpointArguments(for host: HostProfile) -> [String] {
        var args = authenticationArguments(host.authentication)
        if let port = host.port { args += ["-p", String(port)] }
        if !host.user.isEmpty { args += ["-l", host.user] }
        if host.authentication.method.usesIdentityFile, !host.identityPath.isEmpty {
            args += ["-i", (host.identityPath as NSString).expandingTildeInPath, "-o", "IdentitiesOnly=yes"]
        }
        return args
    }

    private func legacyDestination(_ value: String) -> (options: [String], address: String)? {
        let destination = value.hasPrefix("ssh://") ? String(value.dropFirst(6)) : value
        var address = destination[...]
        var options: [String] = []
        if let userEnd = address.lastIndex(of: "@") {
            options += ["-l", String(address[..<userEnd])]
            address = address[address.index(after: userEnd)...]
        }
        var port: Substring?
        if address.hasPrefix("["), let bracket = address.firstIndex(of: "]") {
            let suffix = address[address.index(after: bracket)...]
            guard suffix.isEmpty || suffix.hasPrefix(":") else { return nil }
            if !suffix.isEmpty { port = suffix.dropFirst() }
            address = address[address.index(after: address.startIndex)..<bracket]
        } else if let colon = address.firstIndex(of: ":"), colon == address.lastIndex(of: ":") {
            port = address[address.index(after: colon)...]
            address = address[..<colon]
        }
        if let port {
            guard let number = Int(port), (1...65535).contains(number) else { return nil }
            options += ["-p", String(number)]
        }
        guard !address.isEmpty, !address.hasPrefix("-") else { return nil }
        return (options, String(address))
    }

    private func authenticationArguments(_ authentication: SSHAuthentication) -> [String] {
        let options: [String]
        switch authentication.method {
        case .password:
            options = ["PreferredAuthentications=password", "PasswordAuthentication=yes"]
        case .privateKey:
            options = ["PreferredAuthentications=publickey", "PubkeyAuthentication=yes"]
        case .certificate:
            let path = (authentication.certificatePath as NSString).expandingTildeInPath
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            options = ["PreferredAuthentications=publickey", "PubkeyAuthentication=yes", "CertificateFile=\"\(path)\""]
        case .keyboardInteractive:
            options = ["PreferredAuthentications=keyboard-interactive", "KbdInteractiveAuthentication=yes"]
        case .askEveryTime:
            let order = authentication.promptOrder == .interactiveFirst
                ? "keyboard-interactive,password" : "password,keyboard-interactive"
            options = ["PreferredAuthentications=\(order)", "KbdInteractiveAuthentication=yes", "PasswordAuthentication=yes"]
        }
        return options.flatMap { ["-o", $0] }
    }
}

// Keep each proxy command short, even when many hops are chained together.
private final class SSHProxyScripts: Sendable {
    private let directory: URL

    init(in parent: URL) throws {
        directory = parent.appendingPathComponent("r-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func addHop(arguments: [String], target: String, prompt: SSHPasswordPrompt?, index: Int) throws -> String {
        let script = directory.appendingPathComponent(String(index))
        let clearPrompt = "if [ -n \"${\(SSHPasswordPrompt.socketVariable)-}\" ]; then unset \(SSHPasswordPrompt.environmentKeys.joined(separator: " ")); fi"
        let environment = prompt?.environment([:]).sorted { $0.key < $1.key }.map { quote("\($0.key)=\($0.value)") } ?? []
        let command = ["exec", "/usr/bin/env"] + environment + [OpenSSH.executable] + arguments.map(quote)
        let content = clearPrompt + "\n" + command.joined(separator: " ") + " -W \"$1\" -- " + quote(target) + "\n"
        try Data(content.utf8).write(to: script, options: .withoutOverwriting)
        let path = quote(script.path.replacingOccurrences(of: "%", with: "%%"))
        return "ProxyCommand=/bin/sh \(path) '[%h]:%p'"
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private enum SHA256Digest {
    static func shortHex(for value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }
}

struct CommandOutput: Sendable {
    let stdout: Data
    let stderr: Data
    let status: Int32

    func checkedText() throws -> String {
        guard status == 0 else {
            let detail = String(decoding: stderr.isEmpty ? stdout : stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                throw MacTernError(message: String(localized: "Command exited with status \(status)."))
            }
            throw MacTernError(message: String(detail.suffix(1500)))
        }
        return String(decoding: stdout, as: UTF8.self)
    }
}

enum CommandRunner {
    static func run(_ executable: String, arguments: [String], timeout: TimeInterval = 20,
                    outputLimit: Int? = 1_048_576, sshInvocation: SSHInvocation? = nil) async throws -> CommandOutput {
        let job = CommandJob()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try job.run(executable, arguments: arguments, timeout: timeout,
                                                                  outputLimit: outputLimit, sshInvocation: sshInvocation))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            job.stop()
        }
    }
}

private final class CommandJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func stop() {
        lock.withLock {
            cancelled = true
            if let process, process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }

    func run(_ executable: String, arguments: [String], timeout: TimeInterval, outputLimit: Int?,
             sshInvocation: SSHInvocation?) throws -> CommandOutput {
        let child = Process()
        let output = Pipe()
        let errors = Pipe()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        if let sshInvocation { child.environment = sshInvocation.environment(ProcessInfo.processInfo.environment) }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = errors
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try child.run()
            sshInvocation?.startPasswordPrompts(for: child.processIdentifier)
            process = child
        }
        defer { lock.withLock { process = nil } }

        let stdout = PipeCapture(output.fileHandleForReading, limit: outputLimit)
        let stderr = PipeCapture(errors.fileHandleForReading, limit: outputLimit)
        let readers = DispatchGroup()
        for capture in [stdout, stderr] {
            DispatchQueue.global(qos: .userInitiated).async(group: readers) { capture.read() }
        }
        let timeoutTask = DispatchWorkItem { [weak self] in self?.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutTask)
        child.waitUntilExit()
        timeoutTask.cancel()
        // The time limit also applies if a descendant still has an output pipe open.
        guard readers.wait(timeout: .now() + 1) == .success else {
            throw MacTernError(message: String(localized: "The command did not finish closing its output."))
        }
        if lock.withLock({ cancelled }) {
            throw MacTernError(message: String(localized: "The command was interrupted or timed out."))
        }
        return CommandOutput(stdout: stdout.data, stderr: stderr.data, status: child.terminationStatus)
    }
}

private final class PipeCapture: @unchecked Sendable {
    private let handle: FileHandle
    private let limit: Int?
    private(set) var data = Data()

    init(_ handle: FileHandle, limit: Int?) {
        self.handle = handle
        self.limit = limit
    }

    func read() {
        defer { try? handle.close() }
        while let chunk = try? handle.read(upToCount: 16_384), !chunk.isEmpty {
            if let limit {
                let remaining = limit - data.count
                if remaining > 0 { data.append(chunk.prefix(remaining)) }
            } else {
                data.append(chunk)
            }
        }
    }
}
