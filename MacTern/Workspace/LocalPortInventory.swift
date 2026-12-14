import Darwin
import Foundation
import Network

struct PortBinding: Identifiable, Hashable, Sendable {
    enum Transport: String, Decodable, Sendable {
        case tcp, udp
    }

    enum Family: String, Sendable {
        case ipv4 = "4", ipv6 = "6", dualStack = "46"

        var label: String {
            switch self {
            case .ipv4: "IPv4"
            case .ipv6: "IPv6"
            case .dualStack: "IPv4/6"
            }
        }
    }

    enum Scope: Sendable {
        case loopback, allInterfaces, specificAddress

        var title: String {
            switch self {
            case .loopback: String(localized: "Loopback Only")
            case .allInterfaces: String(localized: "All Interfaces")
            case .specificAddress: String(localized: "Specific Address")
            }
        }
    }

    let transport: Transport
    let family: Family
    let address: String
    let port: UInt16
    let process: String?
    let pid: pid_t?

    var id: Self { self }
    var protocolLabel: String { "\(transport.rawValue.uppercased()) · \(family.label)" }

    var ownerLabel: String {
        guard let pid else { return "—" }
        if let process { return "\(process) (\(pid))" }
        return "PID \(pid)"
    }

    var scope: Scope {
        if address == "*" || address == "0.0.0.0" { return .allInterfaces }
        let host = String(address.prefix { $0 != "%" })
        if let ipv6 = IPv6Address(host) {
            if ipv6.isAny { return .allInterfaces }
            if ipv6.isLoopback || ipv6.asIPv4?.rawValue.first == 127 { return .loopback }
        } else if IPv4Address(host)?.rawValue.first == 127 {
            return .loopback
        }
        return .specificAddress
    }
}

struct PortSnapshot: Sendable {
    enum Source: Sendable {
        case systemTable, visibleProcesses, administrator
    }

    let ports: [PortBinding]
    let source: Source

    var isSystemWide: Bool { source != .visibleProcesses }

    static func readLocal(asAdministrator: Bool) async throws -> Self {
        if asAdministrator {
            return Self(ports: try await LocalAdministratorPorts.read(), source: .administrator)
        }
        if let ports = try? await LocalPortInventory.readSystemTable() {
            return Self(ports: ports, source: .systemTable)
        }
        try Task.checkCancellation()
        return Self(ports: try await LocalProcessPorts.read(), source: .visibleProcesses)
    }
}

enum LocalPortInventory {
    static func readSystemTable() async throws -> [PortBinding]? {
        async let tcp = readSystemPorts(.tcp)
        async let udp = readSystemPorts(.udp)
        let (tcpPorts, udpPorts) = try await (tcp, udp)
        guard let tcpPorts, let udpPorts else { return nil }
        return tcpPorts + udpPorts
    }

    private static func readSystemPorts(_ transport: PortBinding.Transport) async throws -> [PortBinding]? {
        let result = try await CommandRunner.run(
            "/usr/sbin/netstat", arguments: ["-anvWl", "-p", transport.rawValue], timeout: 5, outputLimit: nil
        )
        let output = try result.checkedText()
        try Task.checkCancellation()
        // macOS can report a restricted socket table as empty output with a successful exit.
        guard result.stderr.isEmpty, output.contains("Proto Recv-Q") else { return nil }
        return parse(output, transport: transport, processName: LocalProcessPorts.name)
    }

    static func parse(_ output: String, transport: PortBinding.Transport,
                      processName: (pid_t) -> String? = { _ in nil }) -> [PortBinding] {
        var ownerColumn: OwnerColumn?
        var ports = Set<PortBinding>()
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.first == "Proto" {
                ownerColumn = OwnerColumn(header: fields, transport: transport)
                continue
            }
            guard fields.count >= 5, fields[0].hasPrefix(transport.rawValue),
                  let family = PortBinding.Family(rawValue: String(fields[0].dropFirst(transport.rawValue.count))),
                  let separator = fields[3].lastIndex(of: "."),
                  let port = UInt16(fields[3][fields[3].index(after: separator)...]), port > 0 else { continue }
            switch transport {
            case .tcp: guard fields.count > 5, fields[5] == "LISTEN" else { continue }
            case .udp: guard fields[4] == "*.*" else { continue }
            }
            let address = String(fields[3][..<separator])
            let owner = ownerColumn?.owner(in: fields, processName: processName)
            ports.insert(PortBinding(transport: transport, family: family, address: address, port: port,
                                   process: owner?.name, pid: owner?.pid))
        }
        return Array(ports)
    }

    private enum OwnerColumn {
        case processAndPID(start: Int, trailing: Int)
        case pid(Int)

        init?(header: [Substring], transport: PortBinding.Transport) {
            // Each address heading spans two words. UDP leaves the TCP state cell empty.
            let columns = header.filter { $0 != "Address" && ($0 != "(state)" || transport == .tcp) }
            if let index = columns.firstIndex(of: "process:pid") {
                self = .processAndPID(start: index, trailing: columns.count - index - 1)
            } else if let index = columns.firstIndex(of: "pid") {
                self = .pid(index)
            } else {
                return nil
            }
        }

        func owner(in fields: [Substring], processName: (pid_t) -> String?) -> (name: String?, pid: pid_t)? {
            switch self {
            case .processAndPID(let start, let trailing):
                let end = fields.count - trailing
                guard start < end else { return nil }
                let lastField = fields[end - 1]
                guard let separator = lastField.lastIndex(of: ":"),
                      let pid = pid_t(lastField[lastField.index(after: separator)...]), pid > 0 else { return nil }
                let name = (fields[start..<(end - 1)].map(String.init) + [String(lastField[..<separator])])
                    .joined(separator: " ").trimmingCharacters(in: .whitespaces)
                return (name.isEmpty ? nil : name, pid)
            case .pid(let index):
                guard fields.indices.contains(index), let pid = pid_t(fields[index]), pid > 0 else { return nil }
                return (processName(pid), pid)
            }
        }
    }
}

enum LocalProcessPorts {
    static func read() async throws -> [PortBinding] {
        let pids = readList(of: pid_t(0)) { buffer, size in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, buffer, size)
        }
        guard !pids.isEmpty else {
            throw MacTernError(message: String(localized: "macOS did not provide a process list."))
        }

        var ports = Set<PortBinding>()
        for pid in pids where pid > 0 {
            try Task.checkCancellation()
            let sockets = readList(of: proc_fdinfo()) { buffer, size in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, size)
            }.filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }
            if sockets.isEmpty { continue }
            let process = name(for: pid)
            for socket in sockets {
                if let port = binding(pid: pid, fd: socket.proc_fd, process: process) {
                    ports.insert(port)
                }
            }
        }
        return Array(ports)
    }

    static func binding(pid: pid_t, fd: Int32, process: String?) -> PortBinding? {
        var descriptor = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &descriptor, size) == size else { return nil }
        return binding(descriptor.psi, pid: pid, process: process)
    }

    static func name(for pid: pid_t) -> String? {
        var name = [CChar](repeating: 0, count: 256)
        let count = proc_name(pid, &name, UInt32(name.count))
        return count > 0 ? String(validatingUTF8: name) : nil
    }

    private static func readList<Element>(of empty: Element, using read: (UnsafeMutableRawPointer?, Int32) -> Int32)
    -> ArraySlice<Element> {
        let stride = MemoryLayout<Element>.stride
        let estimate = Int(read(nil, 0))
        guard estimate > 0 else { return [] }
        var capacity = estimate / stride + 32
        while !Task.isCancelled {
            var entries = [Element](repeating: empty, count: capacity)
            let size = entries.withUnsafeMutableBytes { read($0.baseAddress, Int32(clamping: $0.count)) }
            guard size > 0 else { return [] }
            let count = Int(size) / stride
            if count < capacity { return entries.prefix(count) }
            capacity *= 2
        }
        return []
    }

    private static func binding(_ socket: socket_info, pid: pid_t, process: String?) -> PortBinding? {
        let transport: PortBinding.Transport
        let info: in_sockinfo
        switch Int(socket.soi_kind) {
        case SOCKINFO_TCP:
            let tcp = socket.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
            transport = .tcp
            info = tcp.tcpsi_ini
        case SOCKINFO_IN:
            guard socket.soi_protocol == IPPROTO_UDP, socket.soi_state & Int16(SOI_S_ISCONNECTED) == 0 else { return nil }
            transport = .udp
            info = socket.soi_proto.pri_in
            guard info.insi_fport == 0 else { return nil }
        default:
            return nil
        }
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: info.insi_lport))
        guard port > 0 else { return nil }
        let family: PortBinding.Family
        switch Int32(info.insi_vflag) & (INI_IPV4 | INI_IPV6) {
        case INI_IPV4: family = .ipv4
        case INI_IPV6: family = .ipv6
        case INI_IPV4 | INI_IPV6: family = .dualStack
        default: return nil
        }
        guard let address = address(info, family: family) else { return nil }
        return PortBinding(transport: transport, family: family, address: address, port: port, process: process, pid: pid)
    }

    private static func address(_ info: in_sockinfo, family: PortBinding.Family) -> String? {
        if family != .ipv6 {
            let bytes = withUnsafeBytes(of: info.insi_laddr.ina_46.i46a_addr4) { Data($0) }
            guard let address = IPv4Address(bytes) else { return nil }
            return address == .any ? "*" : address.debugDescription
        }

        var bytes = withUnsafeBytes(of: info.insi_laddr.ina_6) { Data($0) }
        guard let address = IPv6Address(bytes) else { return nil }
        if address.isAny { return "*" }
        guard address.isLinkLocal else { return address.debugDescription }

        // Darwin stores the zone in the second 16-bit word of a scoped link-local address.
        let index = UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        guard index != 0 else { return address.debugDescription }
        bytes[2] = 0
        bytes[3] = 0
        guard let unscoped = IPv6Address(bytes) else { return nil }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        let zone = if_indextoname(index, &name) == nil ? String(index) : String(cString: name)
        return "\(unscoped.debugDescription)%\(zone)"
    }
}
