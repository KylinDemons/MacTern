import Foundation
import Network

enum SSHPortInventory {
    private static let unavailable = String(localized: "The remote host could not provide a port list.")
    private static let unreadable = String(localized: "The remote host returned an unreadable port list.")

    static func read(from host: HostProfile, ssh: OpenSSH, platform: SSHPlatform,
                     asAdministrator: Bool) async throws -> PortSnapshot {
        switch platform {
        case .linux, .macOS:
            var shell = SSHRemoteShell(host: host, ssh: ssh)
            if asAdministrator {
                shell.administrator = try await shell.verifyAdministrator()
                try Task.checkCancellation()
            }
            if platform == .macOS { return try await readMacPorts(using: shell) }
            let output = try await runProbe(linuxProbe, using: shell, unavailableMessage: unavailable)
            return PortSnapshot(ports: try linuxPorts(output), source: asAdministrator ? .administrator : .systemTable)
        case .windows:
            let output = try await ssh.run(SSHPlatform.powerShell(windowsProbe), on: host)
            return PortSnapshot(ports: try windowsPorts(output), source: .systemTable)
        case .unknown:
            throw MacTernError(message: unavailable)
        }
    }

    private static func runProbe(_ script: String, using shell: SSHRemoteShell,
                                 unavailableMessage: String? = nil) async throws -> String {
        guard shell.administrator != nil else {
            return try await shell.ssh.runShellScript(script, on: shell.host, unavailableMessage: unavailableMessage)
        }
        let result = try await shell.run(script, [])
        if result.status == 64, let unavailableMessage {
            throw MacTernError(message: unavailableMessage)
        }
        return try result.checkedText()
    }

    private static let linuxProbe = #"""
        export LC_ALL=C
        if ipv4=$(ss -H -lntup -4 2>/dev/null) && ipv6=$(ss -H -lntup -6 2>/dev/null); then
            printf 'mactern:ss4\n%s\nmactern:ss6\n%s\n' "$ipv4" "$ipv6"
        elif sockets=$(netstat -lntuWp 2>/dev/null) || sockets=$(netstat -lntuW 2>/dev/null) ||
             sockets=$(netstat -lntup 2>/dev/null) || sockets=$(netstat -lntu 2>/dev/null); then
            printf 'mactern:netstat\n%s\n' "$sockets"
        else
            exit 64
        fi
        """#

    static func linuxPorts(_ output: String) throws -> [PortBinding] {
        let lines = output.split(whereSeparator: \.isNewline)
        if let ipv4 = lines.firstIndex(of: "mactern:ss4"), let ipv6 = lines.firstIndex(of: "mactern:ss6"), ipv4 < ipv6 {
            let v4 = ssPorts(lines[(ipv4 + 1)..<ipv6], family: .ipv4)
            let v6 = ssPorts(lines.suffix(from: ipv6 + 1), family: .ipv6)
            return Array(Set(v4 + v6))
        }
        if let netstat = lines.firstIndex(of: "mactern:netstat") {
            let table = lines.suffix(from: netstat + 1)
            guard table.contains(where: { $0.hasPrefix("Proto Recv-Q") }) else {
                throw MacTernError(message: unreadable)
            }
            return Array(Set(linuxNetstatPorts(table)))
        }
        throw MacTernError(message: unreadable)
    }

    private static func ssPorts(_ lines: ArraySlice<Substring>, family: PortBinding.Family) -> [PortBinding] {
        lines.flatMap { line -> [PortBinding] in
            let fields = line.split(maxSplits: 6, whereSeparator: \.isWhitespace)
            guard fields.count >= 6, let transport = PortBinding.Transport(rawValue: String(fields[0])),
                  fields[1] == (transport == .tcp ? "LISTEN" : "UNCONN"),
                  let endpoint = endpoint(fields[4]) else { return [] }
            let owners = fields.count == 7
                ? fields[6].matches(of: #/\("([^"]*)",pid=([0-9]+),fd=[0-9]+\)/#)
                : []
            let bindings = owners.compactMap { owner -> PortBinding? in
                guard let pid = pid_t(owner.2), pid > 0 else { return nil }
                return PortBinding(transport: transport, family: family, address: endpoint.address,
                                   port: endpoint.port, process: owner.1.isEmpty ? nil : String(owner.1), pid: pid)
            }
            return bindings.isEmpty
                ? [PortBinding(transport: transport, family: family, address: endpoint.address,
                               port: endpoint.port, process: nil, pid: nil)]
                : bindings
        }
    }

    private static func linuxNetstatPorts(_ lines: ArraySlice<Substring>) -> [PortBinding] {
        lines.compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 5,
                  let transport = PortBinding.Transport(rawValue: String(fields[0].prefix(3))),
                  let endpoint = endpoint(fields[3]) else { return nil }
            if transport == .tcp {
                guard fields.count >= 6, fields[5] == "LISTEN" else { return nil }
            } else {
                guard fields[4].hasSuffix(":*") || fields[4].hasSuffix(":0") else { return nil }
            }
            let owner = fields.dropFirst(transport == .tcp ? 6 : 5).joined(separator: " ")
                .firstMatch(of: #/(?:^|\s)([0-9]+)\/(.+)$/#)
            let family: PortBinding.Family = fields[0].hasSuffix("6") || endpoint.address.contains(":") ? .ipv6 : .ipv4
            return PortBinding(transport: transport, family: family, address: endpoint.address, port: endpoint.port,
                               process: owner.map { String($0.2) }, pid: owner.flatMap { pid_t($0.1) })
        }
    }

    private static func endpoint(_ value: Substring) -> (address: String, port: UInt16)? {
        guard let separator = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: separator)...]), port > 0 else { return nil }
        let localAddress = value[..<separator]
        let address: String
        if localAddress.first == "[", let bracket = localAddress.firstIndex(of: "]") {
            let ip = localAddress.dropFirst().prefix(upTo: bracket)
            address = String(ip) + localAddress.suffix(from: localAddress.index(after: bracket))
        } else {
            address = String(localAddress)
        }
        let host = String(address.prefix { $0 != "%" })
        guard host == "*" || IPv4Address(host) != nil || IPv6Address(host) != nil else { return nil }
        return (address, port)
    }

    private static let macNetstatProbe = #"""
        export LC_ALL=C
        for protocol in tcp udp; do
            sockets=$(/usr/sbin/netstat -anvWl -p "$protocol" 2>&1) || exit 0
            case "$sockets" in
                *'Proto Recv-Q'*)
                    printf 'mactern:%s\n' "$protocol"
                    printf '%s\n' "$sockets" | /usr/bin/awk -v protocol="$protocol" '
                        $1 == "Proto" ||
                        ($1 ~ /^tcp/ && protocol == "tcp" && $6 == "LISTEN") ||
                        ($1 ~ /^udp/ && protocol == "udp" && $5 == "*.*")
                    '
                    ;;
            esac
        done
        """#

    private static func readMacPorts(using shell: SSHRemoteShell) async throws -> PortSnapshot {
        let output = try await runProbe(macNetstatProbe, using: shell)
        let elevated = shell.administrator != nil
        if let tcp = output.range(of: "mactern:tcp\n"),
           let udp = output.range(of: "mactern:udp\n"), tcp.upperBound <= udp.lowerBound {
            let tcpPorts = LocalPortInventory.parse(String(output[tcp.upperBound..<udp.lowerBound]), transport: .tcp)
            let udpPorts = LocalPortInventory.parse(String(output[udp.upperBound...]), transport: .udp)
            return PortSnapshot(ports: tcpPorts + udpPorts, source: elevated ? .administrator : .systemTable)
        }

        // On macOS versions that restrict netstat, lsof can still list the processes visible to the SSH account.
        let command = "printf 'mactern:lsof\\n'; exec /usr/sbin/lsof -nP -w -iTCP -sTCP:LISTEN -iUDP -F0pcfPtnT"
        let result = if elevated {
            try await shell.run(command, [])
        } else {
            try await shell.ssh.runOutput(command, on: shell.host, timeout: 20)
        }
        let text = String(decoding: result.stdout, as: UTF8.self)
        guard let header = text.range(of: "mactern:lsof\n") else {
            try result.checkStatus()
            throw MacTernError(message: unreadable)
        }
        let records = text[header.upperBound...]
        if result.status != 1 || !records.isEmpty || !result.stderr.isEmpty {
            try result.checkStatus()
        }
        return PortSnapshot(ports: LocalAdministratorPorts.parse(Data(records.utf8)),
                            source: elevated ? .administrator : .visibleProcesses)
    }

    private static let windowsProbe = #"""
        $ErrorActionPreference = 'Stop'
        $names = @{}
        Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $names[[uint32]$_.Id] = $_.ProcessName }
        $ports = @(
            foreach ($protocol in 'tcp', 'udp') {
                try {
                    $rows = if ($protocol -eq 'tcp') {
                        Get-NetTCPConnection | Where-Object { $_.State -eq 'Listen' }
                    } else {
                        Get-NetUDPEndpoint
                    }
                    foreach ($row in $rows) {
                        $owner = [uint32]$row.OwningProcess
                        @{ transport = $protocol; address = $row.LocalAddress; port = $row.LocalPort
                           pid = $owner; process = $names[$owner] }
                    }
                } catch {
                    $ip = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
                    $endpoints = if ($protocol -eq 'tcp') { $ip.GetActiveTcpListeners() } else { $ip.GetActiveUdpListeners() }
                    foreach ($endpoint in $endpoints) {
                        @{ transport = $protocol; address = $endpoint.Address.ToString(); port = $endpoint.Port }
                    }
                }
            }
        )
        'mactern:ports:' + (ConvertTo-Json -InputObject $ports -Compress)
        """#

    private struct WindowsPort: Decodable {
        let transport: PortBinding.Transport
        let address: String
        let port: UInt16
        let process: String?
        let pid: UInt32?

        var binding: PortBinding? {
            guard port > 0 else { return nil }
            let family: PortBinding.Family = address.contains(":") ? .ipv6 : .ipv4
            let owner = pid.flatMap { $0 > 0 ? pid_t(exactly: $0) : nil }
            return PortBinding(transport: transport, family: family, address: address, port: port,
                               process: owner == nil ? nil : process, pid: owner)
        }
    }

    static func windowsPorts(_ output: String) throws -> [PortBinding] {
        let marker = "mactern:ports:"
        guard let line = output.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(marker) }),
              let rows = try? JSONDecoder().decode([WindowsPort].self, from: Data(line.dropFirst(marker.count).utf8)) else {
            throw MacTernError(message: unreadable)
        }
        return Array(Set(rows.compactMap(\.binding)))
    }
}
