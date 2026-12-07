import Darwin
import dnssd
import Foundation

enum LANBonjour {
    static func browse(interface: LANScanInterface, targets: Set<UInt32>) async -> [UInt32: LANDeviceInfo] {
        let discovery = Discovery(interface: interface)
        discovery.query("_services._dns-sd._udp.local.", purpose: .serviceTypes, multicast: true)
        for type in ["_workstation._tcp", "_http._tcp", "_https._tcp", "_smb._tcp", "_device-info._tcp",
                     "_airplay._tcp", "_companion-link._tcp", "_ipp._tcp"] {
            discovery.browse(type)
        }
        await discovery.collect(for: .seconds(2))
        var result: [UInt32: LANDeviceInfo] = [:]
        for (hostname, addresses) in discovery.addresses {
            guard let services = discovery.services[hostname] else { continue }
            for address in addresses.ipv4.intersection(targets) {
                result[address, default: LANDeviceInfo()].mdnsNames.insert(hostname)
                result[address, default: LANDeviceInfo()].ipv6.formUnion(addresses.ipv6)
                result[address, default: LANDeviceInfo()].bonjour.formUnion(services)
            }
        }
        return result
    }

    static func reverse(_ address: UInt32, on interface: LANScanInterface) async -> LANDeviceInfo {
        let discovery = Discovery(interface: interface)
        let reverseName = LANDNS.reverseName(address)
        discovery.query(reverseName, purpose: .localNames, multicast: true)
        discovery.query(reverseName, purpose: .dnsNames, multicast: false)
        await discovery.collect(for: .milliseconds(1250))
        var info = LANDeviceInfo()
        info.mdnsNames = discovery.localNames
        info.dnsName = discovery.dnsNames.sorted().first
        for name in discovery.localNames.union(discovery.dnsNames) {
            if let addresses = discovery.addresses[name], addresses.ipv4.contains(address) {
                info.ipv6.formUnion(addresses.ipv6)
            }
        }
        return info
    }

    private final class Discovery {
        enum Purpose {
            case serviceTypes, localNames, dnsNames
        }

        struct Instance: Hashable {
            let name: String
            let type: String
            let domain: String
        }

        struct Addresses {
            var ipv4: Set<UInt32> = []
            var ipv6: Set<String> = []
        }

        let interface: LANScanInterface
        var localNames: Set<String> = []
        var dnsNames: Set<String> = []
        var services: [String: Set<LANDeviceInfo.BonjourService>] = [:]
        var addresses: [String: Addresses] = [:]
        private var references: [DNSServiceRef] = []
        private var types: Set<String> = []
        private var instances: Set<Instance> = []
        private var lookups: Set<String> = []
        private var purposes: [DNSServiceRef: Purpose] = [:]
        private var resolving: [DNSServiceRef: Instance] = [:]

        init(interface: LANScanInterface) { self.interface = interface }

        deinit {
            for reference in references { DNSServiceRefDeallocate(reference) }
        }

        private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

        func query(_ name: String, purpose: Purpose, multicast: Bool) {
            var reference: DNSServiceRef?
            let flags = DNSServiceFlags(multicast ? kDNSServiceFlagsForceMulticast : 0)
            let status = DNSServiceQueryRecord(&reference, flags, interface.index, name, UInt16(kDNSServiceType_PTR),
                                               UInt16(kDNSServiceClass_IN), { ref, flags, _, error, _, _, _, length, data, _, context in
                guard error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                      let ref, let data, let context else { return }
                let owner = Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue()
                let bytes = Array(UnsafeRawBufferPointer(start: data, count: Int(length)))
                guard let name = LANDNS.decodedName(bytes)?.lowercased(), name != ".", let purpose = owner.purposes[ref] else { return }
                switch purpose {
                case .serviceTypes:
                    if name.hasSuffix(".local.") { owner.browse(String(name.dropLast(7))) }
                case .localNames:
                    owner.localNames.insert(name)
                    owner.lookup(name, multicast: true)
                case .dnsNames:
                    owner.dnsNames.insert(name)
                    owner.lookup(name, multicast: false)
                }
            }, context)
            guard status == kDNSServiceErr_NoError, let reference else { return }
            purposes[reference] = purpose
            references.append(reference)
        }

        func browse(_ type: String) {
            guard types.count < 48, types.insert(type).inserted else { return }
            var reference: DNSServiceRef?
            let status = DNSServiceBrowse(&reference, 0, interface.index, type, "local.", { _, flags, _, error, name, type, domain, context in
                guard error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                      let name, let type, let domain, let context else { return }
                let owner = Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue()
                owner.resolve(Instance(name: String(cString: name), type: String(cString: type), domain: String(cString: domain)))
            }, context)
            if status == kDNSServiceErr_NoError, let reference { references.append(reference) }
        }

        private func resolve(_ instance: Instance) {
            guard instances.count < 128, instances.insert(instance).inserted else { return }
            var reference: DNSServiceRef?
            let status = DNSServiceResolve(&reference, 0, interface.index, instance.name, instance.type, instance.domain, { ref, _, _, error, _, host, port, _, _, context in
                guard error == kDNSServiceErr_NoError, let ref, let host, let context else { return }
                let owner = Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue()
                guard let instance = owner.resolving[ref] else { return }
                let hostname = String(cString: host).lowercased()
                guard hostname.hasSuffix(".local.") else { return }
                let name = LANDeviceDiscovery.text(instance.name) ?? hostname
                owner.services[hostname, default: []].insert(.init(name: name, type: instance.type, port: UInt16(bigEndian: port)))
                owner.lookup(hostname, multicast: true)
            }, context)
            guard status == kDNSServiceErr_NoError, let reference else { return }
            resolving[reference] = instance
            references.append(reference)
        }

        private func lookup(_ name: String, multicast: Bool) {
            guard lookups.count < 128, lookups.insert(name).inserted else { return }
            var reference: DNSServiceRef?
            let flags = DNSServiceFlags(multicast ? kDNSServiceFlagsForceMulticast : 0)
            let protocols = DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6)
            let status = DNSServiceGetAddrInfo(&reference, flags, interface.index, protocols, name, { _, flags, _, error, host, address, _, context in
                guard error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                      let host, let address, let context else { return }
                let owner = Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue()
                let name = String(cString: host).lowercased()
                guard let numeric = LANDeviceDiscovery.numericAddress(address) else { return }
                if address.pointee.sa_family == AF_INET, let ipv4 = IPv4Subnet.parseAddress(numeric) {
                    owner.addresses[name, default: Addresses()].ipv4.insert(ipv4)
                } else if address.pointee.sa_family == AF_INET6 {
                    let ipv6 = numeric.hasPrefix("fe80:") && !numeric.contains("%") ? "\(numeric)%\(owner.interface.name)" : numeric
                    owner.addresses[name, default: Addresses()].ipv6.insert(ipv6)
                }
            }, context)
            if status == kDNSServiceErr_NoError, let reference { references.append(reference) }
        }

        func collect(for duration: Duration) async {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: duration)
            while !Task.isCancelled, clock.now < deadline, !references.isEmpty {
                for reference in references {
                    var fd = pollfd(fd: DNSServiceRefSockFD(reference), events: Int16(POLLIN), revents: 0)
                    if fd.fd >= 0, poll(&fd, 1, 0) == 1, fd.revents & Int16(POLLIN) != 0 {
                        _ = DNSServiceProcessResult(reference)
                    }
                }
                try? await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(20))))
            }
        }
    }
}
