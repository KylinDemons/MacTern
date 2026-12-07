import Foundation

enum SSHAdministratorFailure: LocalizedError {
    case sudoMissing, sudoPasswordMissing, sudoPasswordRejected, sudoPasswordNotRequested, sudoUnavailable

    var errorDescription: String? {
        switch self {
        case .sudoMissing: String(localized: "sudo is not installed or is unavailable on the remote host.")
        case .sudoPasswordMissing: String(localized: "Set an administrator password in the connection editor.")
        case .sudoPasswordRejected: String(localized: "The remote host rejected the sudo password.")
        case .sudoPasswordNotRequested: String(localized: "The remote sudo policy did not request a password, so the saved password could not be verified.")
        case .sudoUnavailable: String(localized: "The remote sudo policy did not authorize administrator operations.")
        }
    }
}

struct SSHRemoteShell: Sendable {
    let host: HostProfile
    let ssh: OpenSSH
    var administratorPasswordID: UUID? = nil

    private static let sudoPrompt = "[MacTern sudo password]"

    func verifyAdministrator() async throws {
        let result = try await run("id -u", [], keepPrompt: true)
        guard result.status == 0, String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            throw SSHAdministratorFailure.sudoUnavailable
        }
        guard String(decoding: result.stderr, as: UTF8.self).contains(Self.sudoPrompt) else {
            throw SSHAdministratorFailure.sudoPasswordNotRequested
        }
    }

    func run(_ script: String, _ arguments: [String], timeout: TimeInterval = 20,
             outputLimit: Int = 1_048_576, input: CommandRunner.Input? = nil,
             outputFile: URL? = nil, outputOffset: UInt64 = 0, keepPrompt: Bool = false) async throws -> CommandOutput {
        let operands = arguments.map(Self.quote).joined(separator: " ")
        let command: String
        var commandInput = input
        if let administratorPasswordID {
            let password = try await Task.detached {
                try ssh.credentials.read(id: administratorPasswordID, allowInteraction: true)
            }.value
            guard var password else { throw SSHAdministratorFailure.sudoPasswordMissing }
            try Task.checkCancellation()
            password.append(10)
            commandInput = .data(password)
            let elevated = Self.quote("exec </dev/null\nexport LC_ALL=C\n" + script)
            command = """
                export LC_ALL=C
                command -v sudo >/dev/null 2>&1 || exit 90
                exec sudo -k -S -p \(Self.quote(Self.sudoPrompt)) -u root -- /bin/sh -c \(elevated) sh \(operands)
                """
        } else {
            command = "/bin/sh -c \(Self.quote("export LC_ALL=C\n" + script)) sh \(operands)"
        }
        let invocation = try ssh.commandInvocation(on: host, command: command)
        let result = try await CommandRunner.run(invocation.executable, arguments: invocation.arguments, timeout: timeout,
                                                 outputLimit: outputLimit, sshInvocation: invocation,
                                                 input: commandInput, outputFile: outputFile, outputOffset: outputOffset)
        guard administratorPasswordID != nil else { return result }
        if result.status == 90 { throw SSHAdministratorFailure.sudoMissing }
        let detail = String(decoding: result.stderr, as: UTF8.self)
        if result.status != 0 {
            if detail.contains("incorrect password") || detail.contains("Sorry, try again")
                || detail.contains("no password was provided") {
                throw SSHAdministratorFailure.sudoPasswordRejected
            }
            if detail.contains("sudoers") || detail.contains("not allowed to execute")
                || detail.contains("must have a tty") || detail.contains("a terminal is required") {
                throw SSHAdministratorFailure.sudoUnavailable
            }
        }
        if !keepPrompt, detail.contains(Self.sudoPrompt) {
            let clean = detail.replacingOccurrences(of: Self.sudoPrompt, with: "")
            return CommandOutput(stdout: result.stdout, stderr: Data(clean.utf8), status: result.status)
        }
        return result
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
