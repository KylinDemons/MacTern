import AppKit
import Darwin
import Foundation

struct X11DisplayConfiguration: Sendable {
    let display: String
    let authority: URL
    let xauth: URL

    func apply(to environment: inout [String: String]) {
        environment["DISPLAY"] = display
        environment["XAUTHORITY"] = authority.path
    }
}

@MainActor
final class X11Display {
    enum Input: UInt32 {
        case focus = 1, motion, button, key, resize, close, clearInput
    }

    private let server = Process()
    private let bridge = Process()
    private let directory: URL
    private let hostName: String
    private let preferences: AppPreferences
    private static var reservedDisplays: Set<Int> = []
    private var displayNumber: Int?
    private var writer: X11InputWriter?
    private var windows: [UInt32: X11Window] = [:]
    private var stopped = false
    private var isReady = false
    var onFailure: ((String) -> Void)?

    static var unavailable: MacTernError {
        MacTernError(message: String(localized: "The MacTern X11 display could not start."))
    }

    init(hostName: String, preferences: AppPreferences) throws {
        self.hostName = hostName
        self.preferences = preferences
        // OpenSSH places XAuthLocation in a shell command. Use an ASCII path under a private directory.
        directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("mtx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func start() async throws -> X11DisplayConfiguration {
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(8))
            self?.stop()
        }
        defer { timeout.cancel() }
        do {
            let configuration = try await startProcesses()
            isReady = true
            return configuration
        } catch {
            stop()
            throw error
        }
    }

    private func startProcesses() async throws -> X11DisplayConfiguration {
        let bundle = Bundle.main.bundleURL.appendingPathComponent("Contents")
        let helpers = bundle.appendingPathComponent("Helpers")
        let resources = bundle.appendingPathComponent("Resources/X11")
        let authority = directory.appendingPathComponent("authority")
        let cookie = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        let displayData = try await CommandRunner.run("/usr/bin/tar", arguments: ["-xzf",
            resources.appendingPathComponent("display-data.tar.gz").path, "-C", directory.path], timeout: 5)
        _ = try displayData.checkedText()
        try Task.checkCancellation()
        guard !stopped else { throw Self.unavailable }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("keys"),
                                                withIntermediateDirectories: false)
        try writeLauncher("xkbcomp", for: helpers.appendingPathComponent("xkbcomp"))
        try writeLauncher("xauth", for: helpers.appendingPathComponent("xauth"))

        let number = try reserveDisplayNumber()
        try Self.writeAuthority(at: authority, number: String(number), cookie: cookie)
        let readiness = Pipe()
        let diagnostics = directory.appendingPathComponent("stderr")
        _ = FileManager.default.createFile(atPath: diagnostics.path, contents: nil)
        let errors = try FileHandle(forWritingTo: diagnostics)
        server.executableURL = helpers.appendingPathComponent("Xvfb")
        server.currentDirectoryURL = directory
        server.arguments = [":\(number)", "-displayfd", "1", "-auth", "authority", "-nolisten", "tcp",
                            "-screen", "0", "2560x1600x24", "-dpi", "96", "-terminate", "-r",
                            "-xkbdir", ".", "-fp", "\(directory.path)/fonts,built-ins"]
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = readiness
        server.standardError = errors
        try server.run()

        let ready = readiness.fileHandleForReading
        let rawNumber = try await Task.detached {
            let bytes = try ready.read(upToCount: 16) ?? Data()
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
        try Task.checkCancellation()
        guard !stopped, Int(rawNumber) == number else { throw startupError(at: diagnostics) }

        let configuration = X11DisplayConfiguration(display: ":\(number)", authority: authority,
                                                     xauth: directory.appendingPathComponent("xauth"))
        let input = Pipe()
        let output = Pipe()
        var environment = ProcessInfo.processInfo.environment
        configuration.apply(to: &environment)
        bridge.executableURL = helpers.appendingPathComponent("MacTernX11")
        bridge.environment = environment
        bridge.standardInput = input
        bridge.standardOutput = output
        bridge.standardError = errors
        try bridge.run()
        writer = X11InputWriter(input.fileHandleForWriting)
        let reader = X11PacketReader(output.fileHandleForReading)
        guard try await Task.detached(operation: { try reader.next() }).value?.kind == 1,
              !stopped else { throw startupError(at: diagnostics) }
        try Task.checkCancellation()

        Task.detached { [weak self] in
            do {
                while let packet = try reader.next() {
                    await self?.receive(packet)
                }
            } catch {
                // A truncated frame means this display's bridge has exited.
            }
            await self?.bridgeExited()
        }
        return configuration
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        writer?.close()
        writer = nil
        for window in windows.values { window.closeFromDisplay() }
        windows.removeAll()
        let processes = [bridge, server].filter(\.isRunning)
        for process in processes { process.terminate() }
        let directory = self.directory
        let number = displayNumber
        displayNumber = nil
        DispatchQueue.global(qos: .utility).async {
            for process in processes { process.waitUntilExit() }
            try? FileManager.default.removeItem(at: directory)
            if let number {
                Task { @MainActor in Self.reservedDisplays.remove(number) }
            }
        }
    }

    private func reserveDisplayNumber() throws -> Int {
        // The Darwin transport can replace an existing socket in Xvfb's automatic mode.
        // Reserve locally while the server starts, then let Xvfb hold the system display lock.
        for number in 64..<576 where !Self.reservedDisplays.contains(number) {
            let paths = ["/tmp/.X11-unix/X\(number)", "/tmp/.X\(number)-lock", "/tmp/.tX\(number)-lock"]
            guard paths.allSatisfy({ path in
                var info = stat()
                return lstat(path, &info) == -1 && errno == ENOENT
            }) else { continue }
            Self.reservedDisplays.insert(number)
            displayNumber = number
            return number
        }
        throw Self.unavailable
    }

    func send(_ input: Input, to id: UInt32, x: Int = 0, y: Int = 0, detail: Int = 0, down: Bool = false) {
        writer?.enqueue([input.rawValue, id, UInt32(bitPattern: Int32(clamping: x)),
                         UInt32(bitPattern: Int32(clamping: y)), UInt32(clamping: detail), down ? 1 : 0])
    }

    private func receive(_ packet: X11Packet) {
        guard !stopped else { return }
        switch packet.kind {
        case 2:
            guard (1...4096).contains(packet.width), (1...4096).contains(packet.height) else { return }
            if let window = windows[packet.id] {
                window.update(packet, parent: windows[packet.parent])
            } else {
                let window = X11Window(info: packet, hostName: hostName, display: self, preferences: preferences)
                windows[packet.id] = window
                window.show(parent: windows[packet.parent])
            }
        case 3:
            windows.removeValue(forKey: packet.id)?.closeFromDisplay()
        case 4:
            windows[packet.id]?.present(packet)
        default:
            break
        }
    }

    private func bridgeExited() {
        guard isReady, !stopped else { return }
        stop()
        onFailure?(String(localized: "The MacTern X11 display closed unexpectedly."))
    }

    private func startupError(at log: URL) -> MacTernError {
        guard let diagnostics = try? String(contentsOf: log, encoding: .utf8) else { return Self.unavailable }
        let detail = diagnostics.split(whereSeparator: \.isNewline).suffix(3).joined(separator: " ")
        return detail.isEmpty ? Self.unavailable : MacTernError(message: String(detail.prefix(350)))
    }

    private func writeLauncher(_ name: String, for executable: URL) throws {
        let launcher = directory.appendingPathComponent(name)
        let escaped = executable.path.replacingOccurrences(of: "'", with: "'\\''")
        try Data("#!/bin/sh\nexec '\(escaped)' \"$@\"\n".utf8).write(to: launcher, options: .withoutOverwriting)
        guard chmod(launcher.path, 0o700) == 0 else { throw Self.unavailable }
    }

    private static func writeAuthority(at path: URL, number: String, cookie: Data) throws {
        // Xauthority's FamilyWild entry is private to this one display and its cookie.
        var record = Data([0xff, 0xff])
        for field in [Data(), Data(number.utf8), Data("MIT-MAGIC-COOKIE-1".utf8), cookie] {
            record.append(UInt8(field.count >> 8))
            record.append(UInt8(field.count & 0xff))
            record.append(field)
        }
        try record.write(to: path, options: .atomic)
        guard chmod(path.path, 0o600) == 0 else { throw unavailable }
    }
}

struct X11Packet: Sendable {
    let kind, id, parent, flags: UInt32
    let x, y, width, height: Int
    let data: Data
}

private final class X11PacketReader: @unchecked Sendable {
    private let pipe: FileHandle

    init(_ pipe: FileHandle) { self.pipe = pipe }

    func next() throws -> X11Packet? {
        guard let header = try read(36) else { return nil }
        let fields = header.withUnsafeBytes { bytes in
            (0..<9).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
        let length = Int(fields[8])
        guard length <= 4096 * 4096 * 4 else { throw CocoaError(.fileReadCorruptFile) }
        let body = try read(length)
        guard let body else { throw CocoaError(.fileReadCorruptFile) }
        return X11Packet(kind: fields[0], id: fields[1], parent: fields[6], flags: fields[7],
                         x: Int(Int32(bitPattern: fields[2])), y: Int(Int32(bitPattern: fields[3])),
                         width: Int(Int32(bitPattern: fields[4])), height: Int(Int32(bitPattern: fields[5])),
                         data: body)
    }

    private func read(_ count: Int) throws -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let part = try pipe.read(upToCount: count - data.count), !part.isEmpty else { return nil }
            data.append(part)
        }
        return data
    }
}

private final class X11InputWriter: @unchecked Sendable {
    private let pipe: FileHandle
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "MacTern X11 input")
    private var pending: [[UInt32]] = []
    private var active = false
    private var closed = false

    init(_ pipe: FileHandle) {
        self.pipe = pipe
        _ = fcntl(pipe.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func enqueue(_ command: [UInt32]) {
        lock.withLock {
            guard !closed else { return }
            let coalesces = command[0] == X11Display.Input.motion.rawValue || command[0] == X11Display.Input.resize.rawValue
            if coalesces, let last = pending.last, last[0] == command[0], last[1] == command[1] {
                pending[pending.count - 1] = command
            } else {
                pending.append(command)
            }
            guard !active else { return }
            active = true
            queue.async { self.drain() }
        }
    }

    func close() {
        lock.withLock {
            closed = true
            pending.removeAll()
        }
        queue.async { try? self.pipe.close() }
    }

    private func drain() {
        while let batch = lock.withLock({ () -> [[UInt32]]? in
            guard !pending.isEmpty else {
                active = false
                return nil
            }
            let batch = pending
            pending.removeAll()
            return batch
        }) {
            for command in batch {
                do { try pipe.write(contentsOf: command.map(\.littleEndian).withUnsafeBytes { Data($0) }) }
                catch { return }
            }
        }
    }
}
