import Foundation

struct SSHHostCapabilities: Sendable {
    let platform: SSHPlatform
    let hasSFTP: Bool
    let features: Set<String>
    let containerEngines: Set<ContainerEngine>
    let reachableContainerEngines: Set<ContainerEngine>

    var supportsUnixFiles: Bool { features.contains("unix-files") }
    var supportsArchives: Bool { features.contains("archives") }
    var isRoot: Bool { features.contains("root") }
    var supportsSudo: Bool { features.contains("sudo") }
    var hasJournal: Bool { features.contains(SystemTool.journal.rawValue) }
    var hasKernelLog: Bool { features.contains("dmesg") }

    var administratorPermissionHint: String {
        supportsSudo
            ? String(localized: "Try enabling Administrator Permissions and retrying.")
            : SSHAdministratorFailure.sudoMissing.localizedDescription
    }

    func fileProtocol(preferred: SSHFileProtocol) -> SSHFileProtocol? {
        if preferred == .scp, features.contains("scp") { return .scp }
        if hasSFTP { return .sftp }
        return features.contains("scp") ? .scp : nil
    }

    func supports(_ section: WorkspaceSection, fileProtocol preferred: SSHFileProtocol) -> Bool {
        switch section {
        case .overview, .terminal: true
        case .files: fileProtocol(preferred: preferred) != nil
        case .monitor: features.contains("monitor")
        case .ports: platform != .unknown
        case .system(.containers): !reachableContainerEngines.isEmpty
        case .system(.firewall): platform == .linux
        case .system(.journal): hasJournal || hasKernelLog
        case .system(let tool): features.contains(tool.rawValue)
        default: false
        }
    }

    static func read(from host: HostProfile, ssh: OpenSSH, platform: SSHPlatform,
                     hasSFTP: Bool, containerEndpoints: [String: String]) async throws -> Self {
        async let system = readSystem(from: host, ssh: ssh, platform: platform)
        async let containers = readContainers(from: host, ssh: ssh, platform: platform, endpoints: containerEndpoints)
        let (features, engines) = await (system, containers)
        try Task.checkCancellation()
        return Self(platform: platform, hasSFTP: hasSFTP, features: features,
                    containerEngines: engines.installed, reachableContainerEngines: engines.reachable)
    }

    private static func readSystem(from host: HostProfile, ssh: OpenSSH, platform: SSHPlatform) async -> Set<String> {
        let output: String?
        if platform == .windows {
            output = try? await ssh.run(SSHPlatform.powerShell(windowsProbe), on: host, timeout: 10)
        } else {
            output = try? await ssh.runShellScript(unixProbe, on: host, timeout: 10)
        }
        return Set((output ?? "").split(whereSeparator: \.isNewline).compactMap { line in
            line.hasPrefix("mactern:") ? String(line.dropFirst("mactern:".count)) : nil
        })
    }

    private static func readContainers(from host: HostProfile, ssh: OpenSSH, platform: SSHPlatform,
                                       endpoints: [String: String]) async -> (installed: Set<ContainerEngine>,
                                                                            reachable: Set<ContainerEngine>) {
        guard platform != .unknown,
              let output = try? await ssh.run(ContainerEngine.detectionCommand(for: platform), on: host, timeout: 7) else {
            return ([], [])
        }
        let installed = Set(output.split(whereSeparator: \.isNewline).compactMap { ContainerEngine(rawValue: String($0)) })
        return await withTaskGroup(of: ContainerEngine?.self) { probes in
            for engine in installed {
                probes.addTask {
                    let target = ContainerTarget(engine: engine, endpoint: endpoints[engine.rawValue] ?? "", platform: platform)
                    guard let result = try? await ssh.run(target.containersCommand, on: host, timeout: 7),
                          (try? ContainerOutput.rows(result, columns: 8, map: ManagedContainer.init)) != nil else { return nil }
                    return engine
                }
            }
            var reachable: Set<ContainerEngine> = []
            for await engine in probes {
                if let engine { reachable.insert(engine) }
            }
            return (installed, reachable)
        }
    }

    private static let unixProbe = #"""
        export LC_ALL=C
        if [ "$(id -u 2>/dev/null)" = 0 ]; then printf 'mactern:root\n'; fi
        if command -v sudo >/dev/null; then printf 'mactern:sudo\n'; fi
        if command -v mv >/dev/null && command -v rm >/dev/null && command -v stat >/dev/null; then
            printf 'mactern:unix-files\n'
            if command -v tar >/dev/null; then printf 'mactern:archives\n'; fi
            if command -v scp >/dev/null; then printf 'mactern:scp\n'; fi
        fi
        if ps -A -o pid= >/dev/null 2>&1 || ps >/dev/null 2>&1; then printf 'mactern:processes\n'; fi
        case "$(uname -s)" in
            Linux)
                if [ -r /proc/stat ] && [ -r /proc/meminfo ] && command -v awk >/dev/null; then
                    printf 'mactern:monitor\n'
                fi
                if systemctl --no-pager --plain list-units --type=service --all >/dev/null 2>&1; then
                    printf 'mactern:services\n'
                fi
                if command -v journalctl >/dev/null 2>&1; then printf 'mactern:journal\n'; fi
                if command -v dmesg >/dev/null 2>&1; then printf 'mactern:dmesg\n'; fi
                ;;
            Darwin)
                if /usr/bin/vm_stat >/dev/null 2>&1; then printf 'mactern:monitor\n'; fi
                if /bin/launchctl list >/dev/null 2>&1; then printf 'mactern:services\n'; fi
                if /usr/bin/log show --last 1s --style compact >/dev/null 2>&1; then printf 'mactern:journal\n'; fi
                ;;
        esac
        exit 0
        """#

    private static let windowsProbe = #"""
        try {
            $disk = [IO.DriveInfo]::new($env:SystemDrive)
            if ($disk.TotalSize) { 'mactern:monitor' }
        } catch {
            try {
                \#(SSHPlatform.windowsMemory)
                if ($memory.TotalPhysicalMemory) { 'mactern:monitor' }
            } catch {}
        }
        try { $null = Get-Process -ErrorAction Stop; 'mactern:processes' } catch {}
        try { $null = Get-Service -ErrorAction Stop; 'mactern:services' } catch {}
        foreach ($channel in 'System','Application') {
            try {
                $null = Get-WinEvent -LogName $channel -MaxEvents 1 -ErrorAction Stop
                'mactern:journal'
                "mactern:journal-$($channel.ToLowerInvariant())"
            } catch {
                if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                    'mactern:journal'
                    "mactern:journal-$($channel.ToLowerInvariant())"
                }
            }
        }
        """#
}
