import Foundation

struct KernelLogBoot: Identifiable, Sendable {
    let id: String
    let firstEntry: Date?
}

struct KernelLog: Sendable {
    private static let outputLimit = 8 * 1_024 * 1_024

    let shell: SSHRemoteShell

    func previousBoots() async throws -> [KernelLogBoot] {
        let script = #"""
            IFS= read -r boot_id < /proc/sys/kernel/random/boot_id || exit 1
            printf '%s\n' "$boot_id"
            export TZ=UTC SYSTEMD_COLORS=0
            exec journalctl --system --no-pager --list-boots
            """#
        let result = try await run(script, [])
        if Self.journalIsEmpty(result) { return [] }
        let listing = try Self.text(from: result, missingCommand: .historyUnavailable)
        return Self.parseBoots(listing)
    }

    func read(bootID: String?) async throws -> String {
        guard let bootID else {
            let result = try await run("export NO_COLOR=1\nexec dmesg", [])
            return try Self.text(from: result, missingCommand: .unavailable)
        }
        let script = #"""
            export SYSTEMD_COLORS=0 SYSTEMD_URLIFY=0
            exec journalctl --system --no-pager --quiet --output=short-monotonic "_BOOT_ID=$1" _TRANSPORT=kernel
            """#
        let result = try await run(script, [bootID])
        if Self.journalIsEmpty(result) { return "" }
        return try Self.text(from: result, missingCommand: .historyUnavailable)
    }

    private func run(_ script: String, _ arguments: [String]) async throws -> CommandOutput {
        try await shell.run(script, arguments, timeout: 30, outputLimit: Self.outputLimit + 1)
    }

    private static func parseBoots(_ listing: String) -> [KernelLogBoot] {
        let lines = listing.split(whereSeparator: \.isNewline)
        // The latest retained boot can differ from the host's actual current boot.
        let currentID = lines.first.map { $0.replacingOccurrences(of: "-", with: "") }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        let boots: [KernelLogBoot] = lines.dropFirst().compactMap { line in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 2, Int(columns[0]) != nil else { return nil }
            let id = String(columns[1])
            guard id != currentID, id.utf8.count == 32, id.allSatisfy(\.isHexDigit) else { return nil }
            let firstEntry = columns.count >= 5 ? formatter.date(from: "\(columns[3]) \(columns[4])") : nil
            return KernelLogBoot(id: id, firstEntry: firstEntry)
        }
        return Array(boots.reversed())
    }

    private static func journalIsEmpty(_ result: CommandOutput) -> Bool {
        guard result.status == 1 else { return false }
        let diagnostic = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return diagnostic == "No journal files were found." || diagnostic == "No boot found."
    }

    private static func text(from result: CommandOutput, missingCommand: KernelLogFailure) throws -> String {
        if result.status == 127 { throw missingCommand }
        if result.status != 0 {
            let diagnostic = String(decoding: result.stderr, as: UTF8.self).lowercased()
            if diagnostic.contains("operation not permitted") || diagnostic.contains("permission denied")
                || diagnostic.contains("insufficient permissions") {
                throw KernelLogFailure.permissionDenied
            }
        }
        try result.checkStatus()
        guard result.stdout.count <= outputLimit else { throw KernelLogFailure.outputTooLarge }
        return String(decoding: result.stdout, as: UTF8.self)
    }
}

enum KernelLogFailure: LocalizedError {
    case unavailable, historyUnavailable, permissionDenied, outputTooLarge

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "dmesg is unavailable on this host.")
        case .historyUnavailable: String(localized: "journalctl is unavailable on this host.")
        case .permissionDenied: String(localized: "The remote host denied access to the kernel log.")
        case .outputTooLarge: String(localized: "The kernel log is too large to display.")
        }
    }
}
