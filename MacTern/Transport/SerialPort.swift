import Darwin
import Foundation
import IOKit
import IOKit.serial

struct SerialDevice: Identifiable, Equatable {
    let path: String
    let name: String
    var id: String { path }

    static func available() -> [SerialDevice] {
        guard let matching = IOServiceMatching(kIOSerialBSDServiceValue) else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var devices: [SerialDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let path = property(kIOCalloutDeviceKey, on: service), path.hasPrefix("/dev/cu.") else {
                continue
            }
            let name = property(kIOTTYDeviceKey, on: service) ?? URL(fileURLWithPath: path).lastPathComponent
            devices.append(SerialDevice(path: path, name: name))
        }
        return devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func property(_ key: String, on service: io_service_t) -> String? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }
}

final class SerialPort: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.mactern.serial", qos: .userInitiated)
    private let fd: Int32
    private let source: DispatchSourceRead
    private let closing = DispatchGroup()
    private let received: @Sendable (Data) -> Void
    private let disconnected: @Sendable (String) -> Void

    init(settings: SerialSettings, received: @escaping @Sendable (Data) -> Void,
         disconnected: @escaping @Sendable (String) -> Void) throws {
        guard settings.hasValidLineSettings else {
            throw MacTernError(message: String(localized: "The serial settings are invalid."))
        }
        let fd = Darwin.open(settings.device, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Self.systemError("Could not open \(settings.device)") }
        do {
            try Self.configure(fd, settings: settings)
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.fd = fd
        self.received = received
        self.disconnected = disconnected
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        let closing = self.closing
        closing.enter()
        source.setCancelHandler {
            Darwin.close(fd)
            closing.leave()
        }
        source.resume()
    }

    deinit { source.cancel() }

    func close() {
        source.cancel()
        _ = closing.wait(timeout: .now() + 1)
    }

    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.source.isCancelled else { return }
            data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while offset < bytes.count, !self.source.isCancelled {
                    let count = Darwin.write(self.fd, base.advanced(by: offset), bytes.count - offset)
                    if count > 0 {
                        offset += count
                    } else if count == -1, errno == EINTR {
                        continue
                    } else if count == -1, errno == EAGAIN {
                        var descriptor = pollfd(fd: self.fd, events: Int16(POLLOUT), revents: 0)
                        let ready = poll(&descriptor, 1, 500)
                        if ready > 0, descriptor.revents & Int16(POLLOUT) != 0 { continue }
                        self.fail(String(localized: "The serial device stopped accepting data."))
                        break
                    } else {
                        self.fail(Self.systemError("Could not write to the serial device").message)
                        break
                    }
                }
            }
        }
    }

    private func readAvailable() {
        guard !source.isCancelled else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count > 0 {
            received(Data(buffer.prefix(count)))
        } else if count == 0 {
            fail(String(localized: "The serial device disconnected."))
        } else if errno != EAGAIN, errno != EINTR {
            fail(Self.systemError("The serial device disconnected").message)
        }
    }

    private func fail(_ message: String) {
        guard !source.isCancelled else { return }
        source.cancel()
        disconnected(message)
    }

    private static func configure(_ fd: Int32, settings: SerialSettings) throws {
        guard ioctl(fd, TIOCEXCL) == 0 else { throw systemError("Could not reserve the serial device") }
        var line = termios()
        guard tcgetattr(fd, &line) == 0 else { throw systemError("Could not read serial settings") }
        cfmakeraw(&line)
        line.c_cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CSTOPB | CRTS_IFLOW | CCTS_OFLOW)
        line.c_cflag |= tcflag_t(CLOCAL | CREAD | (settings.dataBits == 7 ? CS7 : CS8))
        if settings.parity != .none {
            line.c_cflag |= tcflag_t(PARENB)
            line.c_iflag |= tcflag_t(INPCK)
            if settings.parity == .odd { line.c_cflag |= tcflag_t(PARODD) }
        }
        if settings.stopBits == 2 { line.c_cflag |= tcflag_t(CSTOPB) }
        if settings.hardwareFlow { line.c_cflag |= tcflag_t(CRTS_IFLOW | CCTS_OFLOW) }
        withUnsafeMutableBytes(of: &line.c_cc) { controls in
            controls[Int(VMIN)] = 1
            controls[Int(VTIME)] = 0
        }
        guard cfsetspeed(&line, speed_t(settings.baud)) == 0,
              tcsetattr(fd, TCSANOW, &line) == 0 else {
            throw systemError("Could not apply the serial settings")
        }
    }

    private static func systemError(_ action: String.LocalizationValue) -> MacTernError {
        let detail = String(cString: strerror(errno))
        let description = String(localized: action)
        return MacTernError(message: String(localized: "\(description): \(detail)"))
    }
}
