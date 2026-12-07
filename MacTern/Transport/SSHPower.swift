import Foundation

enum SSHPowerAction: String, CaseIterable, Identifiable, Sendable {
    case suspend, poweroff, reboot

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .suspend: "Suspend"
        case .poweroff: "Shut Down"
        case .reboot: "Restart"
        }
    }

    func confirmationTitle(hostName: String) -> LocalizedStringResource {
        switch self {
        case .suspend: "Suspend \(hostName)?"
        case .poweroff: "Shut down \(hostName)?"
        case .reboot: "Restart \(hostName)?"
        }
    }

    var warning: LocalizedStringResource {
        switch self {
        case .suspend, .poweroff: "You will lose the SSH connection to this host. Please confirm."
        case .reboot: "This action will briefly disconnect the SSH connection. Please confirm."
        }
    }

    fileprivate var darwinOption: String {
        switch self {
        case .suspend: "-s"
        case .poweroff: "-h"
        case .reboot: "-r"
        }
    }
}

enum SSHPowerFailure: LocalizedError {
    case permissionDenied, missingAdministratorPassword, unsupportedHost, unconfirmed

    var errorDescription: String? {
        switch self {
        case .permissionDenied: String(localized: "Permission denied.")
        case .missingAdministratorPassword: String(localized: "Set an administrator password in the connection editor.")
        case .unsupportedHost: String(localized: "This power action requires a Linux host with systemd or a macOS host.")
        case .unconfirmed: String(localized: "The host did not confirm the power action. Check whether it completed the operation.")
        }
    }
}

extension OpenSSH {
    func performPowerAction(_ action: SSHPowerAction, on host: HostProfile, asAdministrator: Bool) async throws {
        let input: CommandRunner.Input?
        let prefix: String
        if asAdministrator {
            guard let id = host.sudoPasswordID else { throw SSHPowerFailure.missingAdministratorPassword }
            let savedPassword = try await Task.detached {
                try self.credentials.read(id: id, allowInteraction: true)
            }.value
            guard var password = savedPassword, !password.isEmpty else {
                throw SSHPowerFailure.missingAdministratorPassword
            }
            password.append(10)
            input = .data(password)
            prefix = "sudo -k -S -p '' -u root -- "
        } else {
            input = nil
            prefix = ""
        }

        let darwinPermissionCheck = asAdministrator ? "" : #"""
            uid=$(id -u) || exit 1
            [ "$uid" = 0 ] || exit 77
            """#
        let command = """
            export LC_ALL=C
            kernel=$(uname -s) || exit 1
            case "$kernel" in
                Linux)
                    command -v systemctl >/dev/null 2>&1 || exit 69
                    exec \(prefix)systemctl --no-ask-password \(action.rawValue)
                    ;;
                Darwin)
                    \(darwinPermissionCheck)
                    exec \(prefix)/sbin/shutdown \(action.darwinOption) now
                    ;;
                *) exit 69 ;;
            esac
            """
        try Task.checkCancellation()
        let invocation = try commandInvocation(on: host, command: command)
        let result: CommandOutput
        do {
            result = try await CommandRunner.run(invocation.executable, arguments: invocation.arguments,
                                                 outputLimit: 16_384, sshInvocation: invocation, input: input)
        } catch is MacTernError {
            // A timeout can happen after the host has already begun suspending.
            throw SSHPowerFailure.unconfirmed
        }
        switch result.status {
        case 0: return
        case 69: throw SSHPowerFailure.unsupportedHost
        case 255: throw SSHPowerFailure.unconfirmed
        default: break
        }
        if !asAdministrator, result.status == 77 || Self.powerPermissionDenied(result.stderr) {
            throw SSHPowerFailure.permissionDenied
        }
        _ = try result.checkedText()
    }

    private static func powerPermissionDenied(_ stderr: Data) -> Bool {
        let messages = [
            "interactive authentication required", "access denied", "permission denied",
            "operation not permitted", "not authorized"
        ]
        return String(decoding: stderr, as: UTF8.self).lowercased().split(separator: "\n").contains { line in
            !line.contains("ignoring:") && messages.contains { line.contains($0) }
        }
    }
}
