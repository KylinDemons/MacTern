import CryptoKit
import Darwin
import Foundation

final class OpenSSH {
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

    func terminalArguments(for host: HostProfile) -> [String] {
        arguments(for: host, interactive: true)
    }

    func commandArguments(for host: HostProfile, command: String) -> [String] {
        arguments(for: host, interactive: false) + [command]
    }

    func sftpArguments(for host: HostProfile) -> [String] {
        arguments(for: host, interactive: false, subsystem: true) + ["sftp"]
    }

    func run(_ command: String, on host: HostProfile, unavailableMessage: String? = nil) async throws -> String {
        if let message = host.validationMessage { throw MacTernError(message: message) }
        let invocation = commandArguments(for: host, command: command)
        let output = try await CommandRunner.run(Self.executable, arguments: invocation)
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
        let input = [host.id.uuidString, host.address, host.user, host.port.map(String.init) ?? "",
                     host.jump, host.identityPath].joined(separator: "\u{0}")
        let digest = SHA256Digest.shortHex(for: input)
        let path = controlDirectory.appendingPathComponent(digest).path
        // OpenSSH appends a temporary suffix while creating its control listener.
        return path.utf8.count + 17 < 104 ? path : nil
    }

    private func arguments(for host: HostProfile, interactive: Bool, subsystem: Bool = false) -> [String] {
        var args = configurationFile.map { ["-F", $0.path] } ?? []
        args += ["-o", "ConnectTimeout=10", "-o", "ForwardAgent=no"]
        if interactive {
            args += ["-tt", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
        } else {
            args += ["-T", "-o", "BatchMode=yes", "-o", "ClearAllForwardings=yes",
                     "-o", "RemoteCommand=none"]
        }
        if let path = controlPath(for: host) {
            args += ["-S", path, "-o", interactive ? "ControlMaster=auto" : "ControlMaster=no"]
            if interactive { args += ["-o", "ControlPersist=60"] }
        }
        if let port = host.port { args += ["-p", String(port)] }
        if !host.user.isEmpty { args += ["-l", host.user] }
        if !host.jump.isEmpty { args += ["-J", host.jump] }
        if !host.identityPath.isEmpty {
            args += ["-i", (host.identityPath as NSString).expandingTildeInPath]
        }
        if subsystem { args.append("-s") }
        args += ["--", host.address]
        return args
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
                    outputLimit: Int? = 1_048_576) async throws -> CommandOutput {
        let job = CommandJob()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try job.run(executable, arguments: arguments, timeout: timeout,
                                                                  outputLimit: outputLimit))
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

    func run(_ executable: String, arguments: [String], timeout: TimeInterval, outputLimit: Int?) throws -> CommandOutput {
        let child = Process()
        let output = Pipe()
        let errors = Pipe()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = errors
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try child.run()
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
