import Darwin
import Dispatch
import Foundation

@MainActor
final class TerminalPTY {
    private static let readLength = 64 * 1024

    private var size: TerminalGridSize
    private let receive: (ArraySlice<UInt8>) -> Void
    private let exited: (Int32?) -> Void

    private var channel: DispatchIO?
    private var descriptor: Int32 = -1
    private var pid: pid_t = 0
    private var outputEnded = false
    private var exitStatus: Int32?
    private var exitDrain: Task<Void, Never>?
    private var readBytes = 0
    private var pendingWrites: [DispatchData] = []
    private var isWriting = false

    init(size: TerminalGridSize, receive: @escaping (ArraySlice<UInt8>) -> Void, exited: @escaping (Int32?) -> Void) {
        self.size = size
        self.receive = receive
        self.exited = exited
    }

    var running: Bool { pid > 0 && exitStatus == nil }

    func start(executable: String, arguments: [String], environment: [String], directory: String?) {
        guard pid == 0, channel == nil else { return }
        var windowSize = size.windowSize
        guard let child = launch(executable: executable, arguments: arguments, environment: environment,
                                 directory: directory, size: &windowSize) else { return }
        pid = child.pid
        descriptor = child.fd
        _ = fcntl(child.fd, F_SETFD, FD_CLOEXEC)
        let io = DispatchIO(type: .stream, fileDescriptor: child.fd, queue: .main) { _ in
            Darwin.close(child.fd)
        }
        io.setLimit(lowWater: 1)
        io.setLimit(highWater: Self.readLength)
        channel = io

        let monitor = DispatchSource.makeProcessSource(identifier: child.pid, eventMask: .exit, queue: .main)
        // Keep the reaper alive independently of the session, including after reconnect or close.
        monitor.setEventHandler { [weak self] in
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(child.pid, &status, 0) } while result < 0 && errno == EINTR
            monitor.setEventHandler(handler: nil)
            monitor.cancel()
            MainActor.assumeIsolated {
                self?.childExited(result == child.pid ? status : 0, pid: child.pid)
            }
        }
        monitor.activate()
        read()
    }

    func stop() {
        if pid > 0, exitStatus == nil { _ = kill(pid, SIGTERM) }
        pid = 0
        exitDrain?.cancel()
        exitDrain = nil
        closeIO()
    }

    deinit {
        exitDrain?.cancel()
        channel?.close(flags: .stop)
    }

    func send(_ bytes: ArraySlice<UInt8>) {
        guard running, !outputEnded, !bytes.isEmpty else { return }
        pendingWrites.append(bytes.withUnsafeBytes { DispatchData(bytes: $0) })
        if !isWriting { writeNext() }
    }

    func resize(_ size: TerminalGridSize) {
        guard self.size != size else { return }
        self.size = size
        guard running, descriptor >= 0 else { return }
        var windowSize = size.windowSize
        _ = ioctl(descriptor, TIOCSWINSZ, &windowSize)
    }

    private func read() {
        guard let channel, !outputEnded else { return }
        // A new read is armed only after the current bounded read has been delivered to the view.
        readBytes = 0
        channel.read(offset: 0, length: Self.readLength, queue: .main) { [weak self] done, data, error in
            guard let self, self.channel != nil else { return }
            if let data, !data.isEmpty {
                self.readBytes += data.count
                self.receive(Array(data)[...])
            }
            guard done else { return }
            if error != 0 || self.readBytes < Self.readLength {
                self.outputEnded = true
                if let status = self.exitStatus { self.finish(status) }
            } else {
                self.read()
            }
        }
    }

    private func writeNext() {
        guard let channel, !pendingWrites.isEmpty else { isWriting = false; return }
        isWriting = true
        let data = pendingWrites.removeFirst()
        channel.write(offset: 0, data: data, queue: .main) { [weak self] done, _, error in
            guard done, let self, self.channel != nil else { return }
            if error == 0 {
                self.writeNext()
            } else {
                self.pendingWrites.removeAll()
                self.isWriting = false
            }
        }
    }

    private func childExited(_ status: Int32, pid: pid_t) {
        guard self.pid == pid else { return }
        exitStatus = status
        if outputEnded { finish(status); return }
        // A descendant may still hold the terminal open. Give queued output a chance to drain.
        exitDrain = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.finish(status)
        }
    }

    private func finish(_ status: Int32) {
        guard pid > 0 else { return }
        pid = 0
        exitDrain?.cancel()
        exitDrain = nil
        closeIO()
        let signal = status & 0x7f
        exited(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
    }

    private func closeIO() {
        channel?.close(flags: .stop)
        channel = nil
        descriptor = -1
        pendingWrites.removeAll()
        isWriting = false
    }

    private func launch(executable: String, arguments: [String], environment: [String], directory: String?,
                        size: inout winsize) -> (pid: pid_t, fd: Int32)? {
        // Prepare all C storage before forkpty; the child only calls async-signal-safe C routines.
        var argv = ([executable] + arguments).map { strdup($0) }
        var envp = environment.map { strdup($0) }
        let path = strdup(executable)
        let workingDirectory = directory.flatMap { strdup($0) }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
            free(path)
            free(workingDirectory)
        }
        guard let path, !argv.contains(nil), !envp.contains(nil), directory == nil || workingDirectory != nil else { return nil }
        argv.append(nil)
        envp.append(nil)

        return argv.withUnsafeMutableBufferPointer { argv in
            envp.withUnsafeMutableBufferPointer { envp in
                var fd: Int32 = -1
                let child = forkpty(&fd, nil, nil, &size)
                if child == 0 {
                    if let workingDirectory { _ = chdir(workingDirectory) }
                    execve(path, argv.baseAddress!, envp.baseAddress!)
                    _exit(127)
                }
                return child > 0 ? (child, fd) : nil
            }
        }
    }
}
