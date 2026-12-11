import CryptoKit
import Darwin
import Foundation

struct SSHInvocation: Sendable {
    let client: SSHClientMode
    let arguments: [String]
    fileprivate let passwordPrompt: SSHPasswordPrompt?
    fileprivate let hopPrompts: [SSHPasswordPrompt]
    fileprivate let proxyScripts: SSHProxyScripts?
    fileprivate let x11Display: X11DisplayConfiguration?
    fileprivate var diagnostic: SSHDiagnosticAttempt? = nil

    var executable: String { client.ssh }

    func environment(_ base: [String: String]) -> [String: String] {
        var environment = passwordPrompt?.environment(base) ?? base
        x11Display?.apply(to: &environment)
        if diagnostic != nil { environment["LC_ALL"] = "C" }
        environment.merge(client.helperEnvironment) { _, value in value }
        return environment
    }

    func startPasswordPrompts(for pid: pid_t) {
        passwordPrompt?.start(for: pid)
        for prompt in hopPrompts { prompt.start(for: pid) }
    }
}

final class OpenSSH: Sendable {
    static let clientEnvironmentKey = "MACTERN_SSH_CLIENT"
    private typealias Capabilities = [SSHClientMode: [SSHAlgorithmCategory: [String]]]

    private let configurationFile: URL?
    let credentials: ConnectionCredentialStore
    private let controlDirectory: URL?

    init(configurationFile: URL? = nil,
         credentials: ConnectionCredentialStore = ConnectionCredentialStore()) {
        self.configurationFile = configurationFile
        self.credentials = credentials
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

    func terminalInvocation(for host: HostProfile, command: String? = nil) throws -> SSHInvocation {
        if let command {
            let args = try reuseArguments(for: host) + ["-F", "/dev/null", "-tt", "-x", "--", "localhost", command]
            return SSHInvocation(client: host.sshClientMode, arguments: args, passwordPrompt: nil, hopPrompts: [],
                                 proxyScripts: nil, x11Display: nil)
        }
        // Keep the profile's shell options, but never allow this channel to authenticate independently.
        var args = try reuseArguments(for: host) + ["-tt", "-o", "SessionType=default", "-o", "ForkAfterAuthentication=no"]
        args += connectionArguments(for: host.sshClientMode)
        args += host.sshX11Mode == nil ? ["-x"] : ["-X"]
        args += endpointArguments(for: host) + ["--", host.address]
        return SSHInvocation(client: host.sshClientMode, arguments: args, passwordPrompt: nil, hopPrompts: [],
                             proxyScripts: nil, x11Display: nil)
    }

    func sftpInvocation(for host: HostProfile) throws -> SSHInvocation {
        try commandInvocation(on: host, command: "sftp", subsystem: true)
    }

    func scpArguments(for host: HostProfile) throws -> [String] {
        try ["-O", "-B", "-S", host.sshClientMode.ssh] + fileChannelArguments(for: host)
    }

    func run(_ command: String, on host: HostProfile, timeout: TimeInterval = 20,
             unavailableMessage: String? = nil, input: CommandRunner.Input? = nil) async throws -> String {
        let output = try await runOutput(command, on: host, timeout: timeout, input: input)
        if output.status == 64, let unavailableMessage {
            throw MacTernError(message: unavailableMessage)
        }
        return try output.checkedText()
    }

    func runShellScript(_ script: String, on host: HostProfile, arguments: [String] = [], timeout: TimeInterval = 20,
                        unavailableMessage: String? = nil) async throws -> String {
        // Embedded SSH servers such as Dropbear can close the connection on a long exec command.
        let operands = arguments.isEmpty ? "" : " -- " + arguments.map(SSHRemoteShell.quote).joined(separator: " ")
        return try await run("sh -s" + operands, on: host, timeout: timeout, unavailableMessage: unavailableMessage,
                             input: .data(Data((script + "\n").utf8)))
    }

    func runOutput(_ command: String, on host: HostProfile, timeout: TimeInterval,
                   stdoutTailLimit: Int? = nil, input: CommandRunner.Input? = nil) async throws -> CommandOutput {
        if let message = host.validationMessage { throw MacTernError(message: message) }
        let invocation = try commandInvocation(on: host, command: command)
        return try await CommandRunner.run(invocation.executable, arguments: invocation.arguments, timeout: timeout,
                                           sshInvocation: invocation, input: input, stdoutTailLimit: stdoutTailLimit)
    }

    func isConnected(to host: HostProfile) async -> Bool {
        guard let path = try? sharedPath(for: host) else { return false }
        return await checkMaster(at: path, using: host.sshClientMode)
    }

    func connect(_ host: HostProfile, attempt: SSHDiagnosticAttempt, hopAttempts: [SSHDiagnosticAttempt],
                 x11Display: X11DisplayConfiguration?, progress: @escaping @Sendable (String) -> Void) async throws -> CommandOutput {
        if let message = host.validationMessage { throw MacTernError(message: message) }
        try credentials.requireTouchIDVaultUnlocked()
        guard let controlDirectory, let path = controlPath(for: host) else {
            throw MacTernError(message: String(localized: "Could not prepare the shared SSH connection."))
        }
        let client = host.sshClientMode
        try client.checkAvailability()
        if FileManager.default.fileExists(atPath: path) {
            let check = try await CommandRunner.run(client.ssh, arguments: controlArguments(path, operation: "check"),
                                                     timeout: 2)
            if check.status == 0 { return check }
            try Task.checkCancellation()
            try? FileManager.default.removeItem(atPath: path)
        }

        try Task.checkCancellation()
        try await validateAddressFamilyRoute(for: host)
        let configured = [host] + Array(host.jumpProfiles.values)
        let clients = Set(configured.filter { !$0.requestedSSHAlgorithms.options.isEmpty }.map(\.sshClientMode))
        var capabilities: Capabilities = [:]
        for client in clients {
            let available = await SSHClientCapabilities.shared.algorithms(for: client)
            if available.values.allSatisfy(\.isEmpty) {
                throw MacTernError(message: String(localized: "Could not read algorithms from the selected OpenSSH client."))
            }
            capabilities[client] = available
        }
        try Task.checkCancellation()
        try credentials.requireTouchIDVaultUnlocked()
        let invocation = try masterInvocation(for: host, path: path, directory: controlDirectory, attempt: attempt,
                                              hopAttempts: hopAttempts, x11Display: x11Display, capabilities: capabilities)
        let logFile = controlDirectory.appendingPathComponent("log-\(UUID().uuidString)")
        do {
            let output = try await CommandRunner.run(invocation.executable, arguments: invocation.arguments, timeout: 180,
                                                     sshInvocation: invocation, stderrLine: progress, stderrFile: logFile)
            try Task.checkCancellation()
            if output.status == 0 {
                guard await checkMaster(at: path, using: client) else {
                    throw Self.connectionRequired
                }
            }
            return output
        } catch {
            endMaster(at: path, using: client)
            throw error
        }
    }

    func disconnect(_ host: HostProfile) {
        if let path = controlPath(for: host) { endMaster(at: path, using: host.sshClientMode) }
    }

    func disconnectAndWait(_ host: HostProfile) async -> Bool {
        guard let path = controlPath(for: host), FileManager.default.fileExists(atPath: path) else { return true }
        let client = host.sshClientMode
        let output = try? await CommandRunner.run(client.ssh, arguments: controlArguments(path, operation: "exit"), timeout: 2)
        if output?.status == 0 { return true }
        return !(await checkMaster(at: path, using: client))
    }

    func disconnectAll(wait: Bool = false) {
        guard let controlDirectory else { return }
        let sockets = (try? FileManager.default.contentsOfDirectory(atPath: controlDirectory.path)) ?? []
        for client in SSHClientMode.allCases {
            for socket in sockets where socket.hasPrefix(client.controlPrefix) {
                endMaster(at: controlDirectory.appendingPathComponent(socket).path, using: client, wait: wait)
            }
        }
    }

    private func endMaster(at path: String, using client: SSHClientMode, wait: Bool = false) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: client.ssh)
        process.arguments = controlArguments(path, operation: "exit")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil, wait { process.waitUntilExit() }
    }

    private func checkMaster(at path: String, using client: SSHClientMode) async -> Bool {
        let output = try? await CommandRunner.run(client.ssh, arguments: controlArguments(path, operation: "check"),
                                                  timeout: 2)
        return output?.status == 0
    }

    private func controlArguments(_ path: String, operation: String) -> [String] {
        ["-F", "/dev/null", "-S", path, "-O", operation, "--", "localhost"]
    }

    func controlConnectionInfo(for host: HostProfile) async -> String? {
        guard let path = try? sharedPath(for: host),
              let output = try? await CommandRunner.run(host.sshClientMode.ssh, arguments: controlArguments(path, operation: "conninfo"),
                                                        timeout: 2), output.status == 0 else { return nil }
        return String(decoding: output.stdout + output.stderr, as: UTF8.self)
    }

    func shutdown() {
        guard let controlDirectory else { return }
        disconnectAll(wait: true)
        try? FileManager.default.removeItem(at: controlDirectory)
    }

    private func controlPath(for host: HostProfile) -> String? {
        guard let controlDirectory else { return nil }
        let path = controlDirectory.appendingPathComponent(host.sshClientMode.controlPrefix + Self.profileIdentity(host)).path
        // OpenSSH appends a temporary suffix while creating its control listener.
        return path.utf8.count + 17 < 104 ? path : nil
    }

    static func profileIdentity(_ host: HostProfile) -> String {
        let hops = host.jumpChain.flatMap { hop -> [String] in
            switch hop {
            case .legacy(let value): return ["legacy", value]
            case .profile(let id): return ["profile"] + (host.jumpProfiles[id].map(endpointIdentity) ?? [id.uuidString])
            }
        }
        let destination = endpointIdentity(host) + [host.sshX11Mode?.rawValue ?? ""]
        return SHA256Digest.shortHex(for: ([host.kind.rawValue] + destination + hops).joined(separator: "\u{0}"))
    }

    private static func endpointIdentity(_ host: HostProfile) -> [String] {
        let auth = host.authentication
        var identity = [host.id.uuidString, host.address, host.user, host.port.map(String.init) ?? "",
                        host.identityPath, auth.method.rawValue, auth.promptOrder.rawValue,
                        auth.certificatePath, host.sshPasswordID?.uuidString ?? "", auth.passwordRevision?.uuidString ?? ""]
        if let option = host.effectiveSSHAddressFamily.openSSHOption { identity.append(option) }
        identity.append("OpenSSH=\(host.sshClientMode.rawValue)")
        if host.forceLegacySSHAlgorithms { identity.append("forceLegacySSHAlgorithms") }
        identity += host.requestedSSHAlgorithms.options
        return identity
    }

    private func masterInvocation(for host: HostProfile, path: String, directory: URL, attempt: SSHDiagnosticAttempt,
                                  hopAttempts: [SSHDiagnosticAttempt], x11Display: X11DisplayConfiguration?,
                                  capabilities: Capabilities) throws -> SSHInvocation {
        let client = host.sshClientMode
        let prompt = try passwordPrompt(for: host, diagnostic: attempt)
        var args = try attempt.connectionArguments(in: directory, client: client) + connectionArguments(for: client)
        args += ["-f", "-N", "-T", "-o", "BatchMode=no", "-o", "ClearAllForwardings=yes", "-o", "RemoteCommand=none",
                 "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                 "-S", path, "-o", "ControlMaster=yes", "-o", "ControlPersist=yes"]
        if let x11Mode = host.sshX11Mode, let x11Display {
            args += ["-o", "ForwardX11=yes", "-o", "XAuthLocation=\(x11Display.xauth.path)"]
            switch x11Mode {
            case .automatic: break
            case .untrusted: args += ["-o", "ForwardX11Trusted=no"]
            case .trusted: args += ["-o", "ForwardX11Trusted=yes"]
            }
        } else {
            args.append("-x")
        }

        var proxyScripts: SSHProxyScripts?
        var hopPrompts: [SSHPasswordPrompt] = []
        if !host.jumpChain.isEmpty {
            let route = try proxyRoute(for: host, directory: directory, attempts: hopAttempts, capabilities: capabilities)
            proxyScripts = route.scripts
            hopPrompts = route.prompts
            args += ["-o", route.proxyCommand]
        }
        args += try negotiationArguments(for: host, capabilities: capabilities) + ["--", host.address]
        return SSHInvocation(client: client, arguments: args, passwordPrompt: prompt, hopPrompts: hopPrompts,
                             proxyScripts: proxyScripts, x11Display: x11Display, diagnostic: attempt)
    }

    private static var connectionRequired: MacTernError {
        MacTernError(message: String(localized: "Connect to the host to use its SSH tools."))
    }

    private func sharedPath(for host: HostProfile) throws -> String {
        guard let path = controlPath(for: host),
              FileManager.default.fileExists(atPath: path) else { throw Self.connectionRequired }
        return path
    }

    private func reuseArguments(for host: HostProfile) throws -> [String] {
        let path = try sharedPath(for: host)
        // A dead socket must never trigger a direct connection.
        return ["-o", "ControlPath=\(path)", "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false",
                "-o", "BatchMode=yes", "-o", "ForwardAgent=no"]
    }

    private func fileChannelArguments(for host: HostProfile) throws -> [String] {
        try reuseArguments(for: host) + ["-F", "/dev/null", "-o", "ClearAllForwardings=yes",
                                        "-o", "RequestTTY=no", "-o", "ForwardX11=no"]
    }

    func commandInvocation(on host: HostProfile, command: String, subsystem: Bool = false) throws -> SSHInvocation {
        var args = try fileChannelArguments(for: host)
        if subsystem { args.append("-s") }
        args += ["--", "localhost", command]
        return SSHInvocation(client: host.sshClientMode, arguments: args, passwordPrompt: nil, hopPrompts: [],
                             proxyScripts: nil, x11Display: nil)
    }

    private func proxyRoute(for host: HostProfile, directory: URL, attempts: [SSHDiagnosticAttempt], capabilities: Capabilities) throws
        -> (scripts: SSHProxyScripts, prompts: [SSHPasswordPrompt], proxyCommand: String) {
        guard attempts.count == host.jumpChain.count, !host.address.contains("'") else {
            throw MacTernError(message: String(localized: "Could not prepare the SSH jump host chain."))
        }
        let scripts = try SSHProxyScripts(in: directory)
        var prompts: [SSHPasswordPrompt] = []
        var proxyCommand = "ProxyCommand=none"
        let forwardedFamilies = host.jumpChain.dropFirst().map { hop -> SSHAddressFamily in
            guard case .profile(let id) = hop else { return .automatic }
            return host.jumpProfiles[id]?.effectiveSSHAddressFamily ?? .automatic
        } + [host.effectiveSSHAddressFamily]
        for (index, (hop, forwardedFamily)) in zip(host.jumpChain, forwardedFamilies).enumerated() {
            let diagnostic = attempts[index]
            let target: String
            let prompt: SSHPasswordPrompt?
            let client: SSHClientMode
            let options: [String]
            switch hop {
            case .profile(let id):
                guard let server = host.jumpProfiles[id] else {
                    throw MacTernError(message: String(localized: "Select an available SSH connection for hop \(index + 1)."))
                }
                prompt = try passwordPrompt(for: server, proxyDepth: host.jumpChain.count - index, diagnostic: diagnostic)
                client = server.sshClientMode
                options = try negotiationArguments(for: server, capabilities: capabilities)
                target = server.address
            case .legacy(let value):
                guard let destination = legacyDestination(value) else {
                    throw MacTernError(message: String(localized: "Enter a jump host alias or user@host without spaces."))
                }
                prompt = SSHPasswordPrompt(password: nil, directory: directory, terminal: false,
                                           proxyDepth: host.jumpChain.count - index, diagnostic: diagnostic)
                client = host.sshClientMode
                options = destination.options
                target = destination.address
            }
            // OpenSSH expands %h into a single-quoted shell argument in the preceding hop.
            guard index == 0 || !target.contains("'") else {
                throw MacTernError(message: String(localized: "Could not prepare the SSH jump host chain."))
            }
            if let prompt { prompts.append(prompt) }
            try client.checkAvailability()
            var args = try diagnostic.connectionArguments(in: directory, client: client)
                + connectionArguments(for: client) + options
            args += ["-o", prompt != nil ? "BatchMode=no" : "BatchMode=yes",
                     "-x", "-o", "ControlPath=none", "-o", "RemoteCommand=none", "-o", proxyCommand]
            proxyCommand = try scripts.addHop(client: client, arguments: args, target: target, prompt: prompt, index: index,
                                              forwardedFamily: forwardedFamily)
        }
        return (scripts, prompts, proxyCommand)
    }

    private func passwordPrompt(for host: HostProfile, proxyDepth: Int = 0,
                                diagnostic: SSHDiagnosticAttempt) throws -> SSHPasswordPrompt {
        guard let controlDirectory else { throw Self.connectionRequired }
        let password = try host.sshPasswordID.flatMap {
            try credentials.read(id: $0, allowInteraction: true)
        }
        guard let prompt = SSHPasswordPrompt(password: password, directory: controlDirectory, terminal: false,
                                             proxyDepth: proxyDepth, diagnostic: diagnostic) else {
            throw MacTernError(message: String(localized: "Could not prepare SSH authentication."))
        }
        return prompt
    }

    private func connectionArguments(for client: SSHClientMode) -> [String] {
        var arguments = (configurationFile.map { ["-F", $0.path] } ?? []) + ["-o", "ConnectTimeout=10", "-o", "ForwardAgent=no"]
        if client == .bundled {
            // Keep using ~/.ssh/config when the selected client lacks the Apple-only directives.
            arguments += ["-o", "IgnoreUnknown=UseKeychain,NoHostAuthenticationForProxyCommand"]
        }
        return arguments
    }

    private func validateAddressFamilyRoute(for host: HostProfile) async throws {
        let endpoint: HostProfile
        if let hop = host.jumpChain.first {
            guard case .profile(let id) = hop, let first = host.jumpProfiles[id] else { return }
            endpoint = first
        } else {
            endpoint = host
        }
        guard endpoint.effectiveSSHAddressFamily != .automatic else { return }
        let client = endpoint.sshClientMode
        try client.checkAvailability()
        let args = ["-G", "-T"] + connectionArguments(for: client) + endpointArguments(for: endpoint) + ["--", endpoint.address]
        let config = try await CommandRunner.run(client.ssh, arguments: args).checkedText()
        // An external proxy chooses its own endpoint family and does not inherit OpenSSH's AddressFamily.
        let hasExternalProxy = config.split(whereSeparator: \.isNewline).contains {
            ($0.hasPrefix("proxycommand ") && $0 != "proxycommand none")
                || ($0.hasPrefix("proxyjump ") && $0 != "proxyjump none")
        }
        if hasExternalProxy {
            throw MacTernError(message: String(localized: "Use Automatic or configure the jump host in MacTern to select an IP protocol for this SSH proxy."))
        }
    }

    private func endpointArguments(for host: HostProfile) -> [String] {
        var args = authenticationArguments(host.authentication)
        if let option = host.effectiveSSHAddressFamily.openSSHOption { args += ["-o", option] }
        if let port = host.port { args += ["-p", String(port)] }
        if !host.user.isEmpty { args += ["-l", host.user] }
        if host.authentication.method.usesIdentityFile, !host.identityPath.isEmpty {
            args += ["-i", (host.identityPath as NSString).expandingTildeInPath, "-o", "IdentitiesOnly=yes"]
        }
        return args
    }

    private func negotiationArguments(for host: HostProfile, capabilities: Capabilities) throws -> [String] {
        let algorithms = host.requestedSSHAlgorithms.keepingSupported(capabilities[host.sshClientMode] ?? [:])
        // An empty category would omit its option and let OpenSSH use the normal defaults.
        if host.forceLegacySSHAlgorithms && SSHAlgorithmCategory.allCases.contains(where: { algorithms[$0].isEmpty }) {
            throw MacTernError(message: String(localized: "The selected OpenSSH client cannot use the legacy algorithm preset for \(host.name)."))
        }
        return endpointArguments(for: host) + algorithms.options.flatMap { ["-o", $0] }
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

private extension SSHClientMode {
    var controlPrefix: String { self == .bundled ? "c-b-" : "c-s-" }

    var helperEnvironment: [String: String] {
        let securityKeyHelper = self == .bundled ? executable("ssh-sk-helper") :
            ProcessInfo.processInfo.environment["SSH_SK_HELPER"] ?? "/usr/libexec/ssh-sk-helper"
        return [OpenSSH.clientEnvironmentKey: ssh, "SSH_SK_HELPER": securityKeyHelper]
    }

    func checkAvailability() throws {
        guard FileManager.default.isExecutableFile(atPath: ssh) else {
            throw MacTernError(message: String(localized: "The selected OpenSSH client is unavailable."))
        }
    }
}

private extension SSHAddressFamily {
    var openSSHOption: String? {
        switch self {
        case .automatic: nil
        case .ipv4: "AddressFamily=inet"
        case .ipv6: "AddressFamily=inet6"
        }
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

    func addHop(client: SSHClientMode, arguments: [String], target: String, prompt: SSHPasswordPrompt?, index: Int,
                forwardedFamily: SSHAddressFamily) throws -> String {
        let script = directory.appendingPathComponent(String(index))
        let clearPrompt = "if [ -n \"${\(SSHPasswordPrompt.socketVariable)-}\" ]; then unset \(SSHPasswordPrompt.environmentKeys.joined(separator: " ")); fi"
        let base = client.helperEnvironment
        let environment = (prompt?.environment(base) ?? base).sorted { $0.key < $1.key }.map { quote("\($0.key)=\($0.value)") }
        let command = ["exec", "/usr/bin/env"] + environment + ([client.ssh] + arguments).map(quote)
        var content = clearPrompt + "\n"
        if forwardedFamily != .automatic {
            guard let executable = Bundle.main.executablePath else {
                throw MacTernError(message: String(localized: "Could not prepare the SSH jump host chain."))
            }
            // Pass a numeric address to -W so the preceding server cannot select the other family.
            content += "forward_target=$(\(quote(executable)) \(SSHForwardAddress.helperArgument) \(forwardedFamily.rawValue) \"$1\") || exit 1\n"
            content += "set -- \"$forward_target\"\n"
        }
        content += command.joined(separator: " ") + " -W \"$1\" -- " + quote(target) + "\n"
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
        try checkStatus()
        return String(decoding: stdout, as: UTF8.self)
    }

    func checkStatus() throws {
        guard status == 0 else {
            let detail = String(decoding: stderr.isEmpty ? stdout : stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                throw MacTernError(message: String(localized: "Command exited with status \(status)."))
            }
            throw MacTernError(message: String(detail.suffix(1500)))
        }
    }
}

enum CommandRunner {
    enum Input: Sendable {
        case data(Data)
        case file(URL, offset: UInt64 = 0)
    }

    static func run(_ executable: String, arguments: [String], timeout: TimeInterval? = 20,
                    outputLimit: Int? = 1_048_576, sshInvocation: SSHInvocation? = nil,
                    stderrLine: (@Sendable (String) -> Void)? = nil, stderrFile: URL? = nil,
                    input: Input? = nil, outputFile: URL? = nil, outputOffset: UInt64 = 0,
                    stdoutTailLimit: Int? = nil, stdoutLine: (@Sendable (String) -> Void)? = nil) async throws -> CommandOutput {
        let job = CommandJob()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try job.run(executable, arguments: arguments, timeout: timeout,
                                                                  outputLimit: outputLimit, sshInvocation: sshInvocation,
                                                                  stderrLine: stderrLine, stderrFile: stderrFile,
                                                                  input: input, outputFile: outputFile, outputOffset: outputOffset,
                                                                  stdoutTailLimit: stdoutTailLimit, stdoutLine: stdoutLine))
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

    func run(_ executable: String, arguments: [String], timeout: TimeInterval?, outputLimit: Int?,
             sshInvocation: SSHInvocation?, stderrLine: (@Sendable (String) -> Void)?, stderrFile: URL?,
             input: CommandRunner.Input?, outputFile: URL?, outputOffset: UInt64,
             stdoutTailLimit: Int?, stdoutLine: (@Sendable (String) -> Void)?) throws -> CommandOutput {
        let child = Process()
        let output = Pipe()
        let errors = Pipe()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        if let sshInvocation { child.environment = sshInvocation.environment(ProcessInfo.processInfo.environment) }
        let inputPipe = Pipe()
        var source: FileHandle?
        var destination: FileHandle?
        defer {
            try? source?.close()
            try? destination?.close()
        }
        switch input {
        case .data:
            child.standardInput = inputPipe
        case .file(let file, let offset):
            source = try FileHandle(forReadingFrom: file)
            try source?.seek(toOffset: offset)
            child.standardInput = source
        case nil:
            child.standardInput = FileHandle.nullDevice
        }
        if let outputFile {
            destination = try FileHandle(forWritingTo: outputFile)
            try destination?.seek(toOffset: outputOffset)
            child.standardOutput = destination
        } else {
            child.standardOutput = output
        }
        let errorReader: FileHandle
        let finished: DispatchSemaphore?
        defer { if let stderrFile { try? FileManager.default.removeItem(at: stderrFile) } }
        if let stderrFile {
            try Data().write(to: stderrFile, options: .withoutOverwriting)
            errorReader = try FileHandle(forReadingFrom: stderrFile)
            child.standardError = try FileHandle(forWritingTo: stderrFile)
            finished = DispatchSemaphore(value: 0)
        } else {
            errorReader = errors.fileHandleForReading
            child.standardError = errors
            finished = nil
        }
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try child.run()
            sshInvocation?.startPasswordPrompts(for: child.processIdentifier)
            process = child
        }
        defer { lock.withLock { process = nil } }

        let stdout = PipeCapture(output.fileHandleForReading, limit: stdoutTailLimit == nil ? outputLimit : nil,
                                 line: stdoutLine, tailLimit: stdoutTailLimit)
        let stderr = PipeCapture(errorReader, limit: outputLimit, line: stderrLine)
        let readers = DispatchGroup()
        if outputFile == nil {
            DispatchQueue.global(qos: .userInitiated).async(group: readers) { stdout.read() }
        }
        DispatchQueue.global(qos: .userInitiated).async(group: readers) { stderr.read(followUntil: finished) }
        if case .data(let bytes) = input {
            let writer = inputPipe.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .userInitiated).async(group: readers) {
                defer { try? writer.close() }
                try? writer.write(contentsOf: bytes)
            }
        }
        let timeoutTask = DispatchWorkItem { [weak self] in self?.stop() }
        if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutTask) }
        child.waitUntilExit()
        finished?.signal()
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
    private let tailLimit: Int?
    private let line: (@Sendable (String) -> Void)?
    private(set) var data = Data()

    init(_ handle: FileHandle, limit: Int?, line: (@Sendable (String) -> Void)? = nil, tailLimit: Int? = nil) {
        self.handle = handle
        self.limit = limit
        self.line = line
        self.tailLimit = tailLimit
    }

    func read(followUntil finished: DispatchSemaphore? = nil) {
        defer { try? handle.close() }
        var pending = Data()
        var received = 0
        var exited = false
        while let chunk = nextChunk() {
            if chunk.isEmpty {
                guard let finished, !exited else { break }
                exited = finished.wait(timeout: .now() + .milliseconds(50)) == .success
                continue
            }
            if let line {
                let remaining = (limit ?? Int.max) - received
                if remaining > 0 {
                    let bytes = chunk.prefix(remaining)
                    received += bytes.count
                    pending.append(bytes)
                    while let newline = pending.firstIndex(of: 10) {
                        line(String(decoding: pending[..<newline], as: UTF8.self))
                        pending.removeSubrange(...newline)
                    }
                }
            }
            if let tailLimit {
                data.append(chunk)
                // Drop older bytes in batches to avoid shifting the buffer for every pipe read.
                if data.count - tailLimit > tailLimit { data.removeFirst(data.count - tailLimit) }
            } else if let limit {
                let remaining = limit - data.count
                if remaining > 0 { data.append(chunk.prefix(remaining)) }
            } else {
                data.append(chunk)
            }
        }
        if let tailLimit, data.count > tailLimit { data.removeFirst(data.count - tailLimit) }
        if !pending.isEmpty { line?(String(decoding: pending, as: UTF8.self)) }
    }

    private func nextChunk() -> Data? {
        if line != nil { return handle.availableData }
        return try? handle.read(upToCount: 16_384)
    }
}
