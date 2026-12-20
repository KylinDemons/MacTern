import Foundation

enum SSHAdministratorMode: Equatable, Sendable {
    case passwordless
    case password(UUID)
}

enum SSHAdministratorFailure: LocalizedError {
    case sudoMissing, sudoPasswordRequired, sudoPasswordMissing, sudoPasswordRejected
    case sudoNotAuthorized, sudoRequiresTerminal, sudoUnavailable

    var errorDescription: String? {
        switch self {
        case .sudoMissing: String(localized: "sudo is not installed or is unavailable on the remote host.")
        case .sudoPasswordRequired: String(localized: "The remote sudo policy requires a password for this operation.")
        case .sudoPasswordMissing: String(localized: "Set an administrator password in the connection editor.")
        case .sudoPasswordRejected: String(localized: "The remote host rejected the sudo password.")
        case .sudoNotAuthorized:
            String(localized: "The remote sudoers policy denies this account administrator permissions. Check the account’s sudoers rules and its sudo or wheel group membership.")
        case .sudoRequiresTerminal: String(localized: "The remote sudo policy requires an interactive terminal.")
        case .sudoUnavailable: String(localized: "The remote sudo policy did not authorize administrator operations.")
        }
    }
}

struct SSHRemoteShell: Sendable {
    let host: HostProfile
    let ssh: OpenSSH
    var administrator: SSHAdministratorMode? = nil

    private static let sudoPrompt = "[MacTern sudo password]"
    private static let sudoCheck = "command -v sudo >/dev/null 2>&1 || exit 90"

    func verifyAdministrator() async throws -> SSHAdministratorMode {
        var elevated = self
        elevated.administrator = .passwordless
        do {
            try await elevated.checkAdministrator()
            return .passwordless
        } catch SSHAdministratorFailure.sudoPasswordRequired {
            guard let id = host.sudoPasswordID else { throw SSHAdministratorFailure.sudoPasswordMissing }
            let mode = SSHAdministratorMode.password(id)
            elevated.administrator = mode
            try await elevated.checkAdministrator()
            return mode
        }
    }

    private func checkAdministrator() async throws {
        let output = try await run("id -u", []).checkedText()
        guard output.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            throw SSHAdministratorFailure.sudoUnavailable
        }
    }

    func run(_ script: String, _ arguments: [String], timeout: TimeInterval = 20,
             outputLimit: Int = 1_048_576, input: CommandRunner.Input? = nil,
             outputFile: URL? = nil, outputOffset: UInt64 = 0) async throws -> CommandOutput {
        let operands = arguments.map(Self.quote).joined(separator: " ")
        let command: String
        var commandInput = input
        if let administrator {
            let options: String
            switch administrator {
            case .passwordless:
                options = "-n"
            case .password(let id):
                let password = try await Task.detached {
                    try ssh.credentials.read(id: id, allowInteraction: true)
                }.value
                guard var password else { throw SSHAdministratorFailure.sudoPasswordMissing }
                try Task.checkCancellation()
                password.append(10)
                commandInput = .data(password)
                options = "-S -p \(Self.quote(Self.sudoPrompt))"
            }
            let elevated = Self.quote("exec </dev/null\nexport LC_ALL=C\n" + script)
            command = """
                export LC_ALL=C
                \(Self.sudoCheck)
                exec sudo -k \(options) -u root -- /bin/sh -c \(elevated) sh \(operands)
                """
        } else {
            command = "/bin/sh -c \(Self.quote("export LC_ALL=C\n" + script)) sh \(operands)"
        }
        let invocation = try ssh.commandInvocation(on: host, command: command)
        let result = try await CommandRunner.run(invocation.executable, arguments: invocation.arguments, timeout: timeout,
                                                 outputLimit: outputLimit, sshInvocation: invocation,
                                                 input: commandInput, outputFile: outputFile, outputOffset: outputOffset)
        guard let administrator else { return result }
        if let failure = Self.sudoFailure(for: result, administrator: administrator) { throw failure }
        let detail = String(decoding: result.stderr, as: UTF8.self)
        if detail.contains(Self.sudoPrompt) {
            let clean = detail.replacingOccurrences(of: Self.sudoPrompt, with: "")
            return CommandOutput(stdout: result.stdout, stderr: Data(clean.utf8), status: result.status)
        }
        return result
    }

    private static func sudoFailure(for result: CommandOutput, administrator: SSHAdministratorMode) -> SSHAdministratorFailure? {
        if result.status == 90 { return .sudoMissing }
        guard result.status != 0 else { return nil }
        let detail = String(decoding: result.stderr, as: UTF8.self).lowercased()
        if detail.contains("not in the sudoers") || detail.contains("not allowed to execute")
            || detail.contains("not allowed to run sudo") || detail.contains("may not run sudo")
            || (detail.contains("sudo:") && detail.contains("i'm afraid i can't do that")) {
            return .sudoNotAuthorized
        }
        if detail.contains("must have a tty") || detail.contains("a terminal is required") {
            return .sudoRequiresTerminal
        }
        if detail.contains("a password is required") || detail.contains("no password was provided") {
            return administrator == .passwordless ? .sudoPasswordRequired : .sudoPasswordRejected
        }
        if administrator == .passwordless, detail.contains("interactive authentication is required") {
            return .sudoPasswordRequired
        }
        if detail.contains("incorrect password") || detail.contains("sorry, try again") {
            return .sudoPasswordRejected
        }
        return nil
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
