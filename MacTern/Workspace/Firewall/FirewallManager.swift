import Foundation

struct FirewallManager: Sendable {
    let shell: SSHRemoteShell

    static var unreadableOutput: MacTernError {
        MacTernError(message: String(localized: "The firewall tool returned an incomplete or unrecognized response."))
    }

    private static var staleRule: MacTernError {
        MacTernError(message: String(localized: "The firewall rules changed on the host. Review the refreshed rules and try again."))
    }

    func detect() async throws -> FirewallDetection {
        let output = try await shell.run(Self.detectCommand, [], timeout: 15).checkedText()
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        let installed = FirewallBackend.allCases.filter { lines.contains("installed:\($0.rawValue)") }
        let active = FirewallBackend.allCases.first { lines.contains("preferred:\($0.rawValue)") }
        let port = lines.first { $0.hasPrefix("ssh-port:") }.flatMap { Int($0.dropFirst("ssh-port:".count)) }
        let preferred = active.flatMap { installed.contains($0) ? $0 : nil }
        return FirewallDetection(installed: installed, preferred: preferred ?? installed.first, sshPort: port)
    }

    func read(_ backend: FirewallBackend, scope: FirewalldScope, administrator: SSHAdministratorMode?) async throws -> FirewallInventory {
        var shell = shell
        shell.administrator = administrator
        let script: String
        let arguments: [String]
        switch backend {
        case .firewalld:
            (script, arguments) = (FirewalldInventory.readCommand, scope.arguments)
        case .ufw:
            (script, arguments) = (UFWInventory.readCommand, [])
        case .nftables:
            (script, arguments) = (NFTablesInventory.readCommand, [])
        }
        let limit = 4 * 1024 * 1024
        let result = try await shell.run(script, arguments, timeout: 25, outputLimit: limit + 1)
        if backend == .firewalld, administrator == nil, result.status == 253 {
            throw MacTernError(message: String(localized: "Use sudo to read and manage this firewall."))
        }
        try result.checkStatus()
        guard result.stdout.count <= limit else {
            throw MacTernError(message: String(localized: "The remote firewall ruleset is too large to display."))
        }
        let output = String(decoding: result.stdout, as: UTF8.self)
        switch backend {
        case .firewalld: return try FirewalldInventory.parse(output)
        case .ufw: return try UFWInventory.parse(output)
        case .nftables: return try NFTablesInventory.parse(output)
        }
    }

    func add(_ input: FirewallRuleInput, to target: FirewallGroup.ID, scope: FirewalldScope,
             sshPort: Int?, administrator: SSHAdministratorMode?) async throws {
        if case .port(let rule) = input { try rule.validateSSH(port: sshPort) }
        switch (target, input) {
        case (.zone(let zone), _):
            try await run("exec firewall-cmd \"$@\"",
                          scope.arguments + ["--zone=\(zone)"] + FirewalldInventory.addArguments(input), administrator)
        case (.ufw, .port(let rule)):
            try await run("exec ufw \"$@\"", UFWInventory.addArguments(rule), administrator)
        case (.chain(let chain), .port(let rule)):
            try await verifyNFTTarget(target, scope: scope, administrator: administrator)
            let command = try NFTablesInventory.addCommand(rule, chain: chain, createChain: false)
            try await run(NFTablesInventory.writeCommand, [command], administrator)
        case (.newInputChain, .port(let rule)):
            let command = try NFTablesInventory.addCommand(rule, chain: .newInput, createChain: true)
            try await run(NFTablesInventory.writeCommand, [command], administrator)
        default:
            throw Self.staleRule
        }
    }

    func remove(_ removal: FirewallRule.Removal, from target: FirewallGroup.ID, scope: FirewalldScope,
                administrator: SSHAdministratorMode?) async throws {
        switch (target, removal) {
        case (.zone(let zone), .firewalld(let option, let value)):
            try await run("exec firewall-cmd \"$@\"",
                          scope.arguments + ["--zone=\(zone)", "--remove-\(option)=\(value)"], administrator)
        case (.ufw, .ufw(let arguments)):
            let deletion = arguments.first == "route" ? ["route", "delete"] + arguments.dropFirst()
                : ["delete"] + arguments
            try await run("exec ufw --force \"$@\"", deletion, administrator)
        case (.chain(let chain), .nftables(let handle, let signature)):
            let group = try await verifyNFTTarget(target, scope: scope, administrator: administrator)
            let exists = group.rules.contains {
                if case .nftables(let currentHandle, let currentSignature) = $0.removal {
                    return currentHandle == handle && currentSignature == signature
                }
                return false
            }
            guard exists else { throw Self.staleRule }
            let command = try NFTablesInventory.deleteCommand(handle, chain: chain)
            try await run(NFTablesInventory.writeCommand, [command], administrator)
        default:
            throw Self.staleRule
        }
    }

    @discardableResult
    private func verifyNFTTarget(_ target: FirewallGroup.ID, scope: FirewalldScope,
                                 administrator: SSHAdministratorMode?) async throws -> FirewallGroup {
        let inventory = try await read(.nftables, scope: scope, administrator: administrator)
        if inventory.notice != nil { throw MacTernError(message: String(localized: NFTablesInventory.managedNotice)) }
        guard let group = inventory.groups.first(where: { $0.id == target && $0.acceptsRules }) else {
            throw Self.staleRule
        }
        return group
    }

    private func run(_ script: String, _ arguments: [String], _ administrator: SSHAdministratorMode?) async throws {
        var shell = shell
        shell.administrator = administrator
        let result = try await shell.run(script, arguments, timeout: 35)
        if result.status == 78, script == NFTablesInventory.writeCommand {
            throw MacTernError(message: String(localized: NFTablesInventory.managedNotice))
        }
        try result.checkStatus()
    }

    private static let detectCommand = #"""
        PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin
        export PATH
        if command -v firewall-cmd >/dev/null 2>&1; then
            printf 'installed:firewalld\n'
            if systemctl is-active --quiet firewalld 2>/dev/null || firewall-cmd --state >/dev/null 2>&1; then
                printf 'preferred:firewalld\n'
            fi
        fi
        if command -v ufw >/dev/null 2>&1; then
            printf 'installed:ufw\n'
            if grep -Eq '^[[:space:]]*ENABLED[[:space:]]*=[[:space:]]*yes[[:space:]]*$' /etc/ufw/ufw.conf 2>/dev/null; then
                printf 'preferred:ufw\n'
            fi
        fi
        if command -v nft >/dev/null 2>&1; then
            printf 'installed:nftables\n'
            if systemctl is-active --quiet nftables 2>/dev/null; then printf 'preferred:nftables\n'; fi
        fi
        set -f
        set -- ${SSH_CONNECTION:-}
        printf 'ssh-port:%s\n' "${4:-}"
        """#
}
