import Darwin
import Foundation

enum SSHForwardAddress {
    static let helperArgument = "--ssh-forward-address"

    static func runHelperIfRequested(_ arguments: ArraySlice<String>) {
        guard arguments.first == helperArgument else { return }
        let values = arguments.dropFirst()
        if values.count == 2, let family = values.first.flatMap(SSHAddressFamily.init(rawValue:)),
           let target = values.last, let destination = resolve(target, family: family) {
            print(destination)
            exit(EXIT_SUCCESS)
        }
        let message = String(localized: "Could not resolve an address for the selected IP protocol.")
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
        exit(EXIT_FAILURE)
    }

    private static func resolve(_ target: String, family: SSHAddressFamily) -> String? {
        guard family != .automatic, target.hasPrefix("["),
              let separator = target.range(of: "]:", options: .backwards) else { return nil }
        let address = String(target[target.index(after: target.startIndex)..<separator.lowerBound])
        guard !address.isEmpty, let port = UInt16(target[separator.upperBound...]), port > 0 else { return nil }
        var hints = addrinfo(ai_flags: AI_NUMERICSERV, ai_family: family == .ipv4 ? AF_INET : AF_INET6,
                             ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP, ai_addrlen: 0,
                             ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var addresses: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &addresses) == 0, let addresses else { return nil }
        defer { freeaddrinfo(addresses) }
        var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let first = addresses.pointee
        guard getnameinfo(first.ai_addr, first.ai_addrlen, &numeric, socklen_t(numeric.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return "[\(String(cString: numeric))]:\(port)"
    }
}
