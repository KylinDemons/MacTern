import Foundation

enum SSHPlatform: Hashable, Sendable {
    case linux, macOS, windows, unknown

    init(kernel: String?) {
        switch kernel {
        case "Linux": self = .linux
        case "Darwin": self = .macOS
        case "Windows": self = .windows
        default: self = .unknown
        }
    }

    static func powerShell(_ script: String) -> String {
        // A single argument containing only base64 works through both cmd.exe and PowerShell.
        let setup = "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n$ProgressPreference = 'SilentlyContinue'\n"
        let payload = Data((setup + script).utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
        return "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand " + payload.base64EncodedString()
    }

    static let windowsMemory = #"""
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        $memory = New-Object Microsoft.VisualBasic.Devices.ComputerInfo -ErrorAction Stop
        """#

    static let windowsCounters = #"""
        Add-Type -Name SystemCounters -Namespace MacTern -MemberDefinition @'
        [System.Runtime.InteropServices.DllImport("kernel32.dll")]
        public static extern ulong GetTickCount64();
        [System.Runtime.InteropServices.DllImport("kernel32.dll")]
        public static extern bool GetSystemTimes(out ulong idle, out ulong kernel, out ulong user);
        '@ -ErrorAction Stop
        """#

    static func detectKernel(from host: HostProfile, ssh: OpenSSH) async throws -> String {
        let response = try? await ssh.run("uname -s", on: host, timeout: 5)
        let lines = response?.split(whereSeparator: \.isNewline)
        let kernel = lines?.last(where: { $0 == "Linux" || $0 == "Darwin" }) ?? lines?.last
        try Task.checkCancellation()
        if let kernel, kernel == "Linux" || kernel == "Darwin" { return String(kernel) }

        let windows = try? await ssh.run(
            powerShell("if ([Environment]::OSVersion.Platform -eq 'Win32NT') { 'Windows' }"), on: host, timeout: 10
        )
        try Task.checkCancellation()
        if windows?.split(whereSeparator: \.isNewline).contains("Windows") == true { return "Windows" }
        guard let kernel, !kernel.isEmpty, kernel.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else {
            throw MacTernError(message: String(localized: "The host did not return system information."))
        }
        return String(kernel)
    }

    static func readDetails(from host: HostProfile, ssh: OpenSSH, kernel: String) async throws -> HostDetails {
        let output = if kernel == "Windows" {
            try await ssh.run(powerShell(SSHPlatformOverview.windowsProbe), on: host, timeout: 20)
        } else {
            try await ssh.runShellScript(HostDetails.remoteScript, on: host, timeout: 30)
        }
        return try HostDetails.decode(output)
    }
}

struct SSHPlatformOverview: Codable {
    let model: String?
    let memory: UInt64?
    let memoryType: String?
    let startupDisk: String?
    let gpus: [String]
    let disks: [String]
    let interfaces: [String]
    let sipEnabled: Bool?
    let activationLockEnabled: Bool?
    let performanceCores: Int?
    let efficiencyCores: Int?
    let superCores: Int?

    init(fields: [String: String], records: [String: [String]]) {
        model = fields["hostModel"]
        memory = fields["physicalMemory"].flatMap(UInt64.init)
        memoryType = fields["physicalMemoryType"]
        startupDisk = fields["startupDisk"]
        gpus = Self.values("displayGPU", in: records)
        disks = Self.values("logicalDisk", in: records)
        interfaces = Self.values("networkAdapter", in: records)
        sipEnabled = fields["sip"].flatMap { ["enabled": true, "disabled": false][$0] }
        activationLockEnabled = fields["activationLock"].flatMap {
            ["activation_lock_enabled": true, "activation_lock_disabled": false][$0]
        }
        performanceCores = fields["PerformanceCores"].flatMap(Int.init)
        efficiencyCores = fields["EfficiencyCores"].flatMap(Int.init)
        superCores = fields["SuperCores"].flatMap(Int.init)
    }

    private static func values(_ key: String, in records: [String: [String]]) -> [String] {
        (records[key] ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static let macProbe = #"""
        printf 'distribution=macOS %s (%s)\n' "$(sw_vers -productVersion)" "$(sw_vers -buildVersion)"
        printf 'hostModel=%s\n' "$(sysctl -n hw.model 2>/dev/null)"
        printf 'processor=%s\n' "$(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
        printf 'physicalMemory=%s\n' "$(sysctl -n hw.memsize 2>/dev/null)"
        boot=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*sec = \([0-9][0-9]*\),.*/\1/p')
        if [ -n "$boot" ]; then printf 'uptime=%s\n' "$(($(date +%s) - boot))"; fi
        printf 'startupDisk=%s\n' "$(diskutil info -plist / 2>/dev/null | plutil -extract VolumeName raw -o - - 2>/dev/null)"
        csrutil status 2>/dev/null | sed -n 's/^System Integrity Protection status: enabled\.$/sip=enabled/p;s/^System Integrity Protection status: disabled\.$/sip=disabled/p'
        levels=$(sysctl -n hw.nperflevels 2>/dev/null)
        index=0
        while [ "$index" -lt "${levels:-0}" ] && [ "$index" -lt 16 ]; do
            tier=$(sysctl -n "hw.perflevel$index.name" 2>/dev/null)
            case "$tier" in
                Performance|Efficiency|Super)
                    printf '%sCores=%s\n' "$tier" "$(sysctl -n "hw.perflevel$index.logicalcpu" 2>/dev/null)"
                    ;;
            esac
            index=$((index + 1))
        done
        hardware=$(system_profiler -detailLevel basic -timeout 7 -json SPHardwareDataType SPMemoryDataType SPDisplaysDataType 2>/dev/null)
        printf 'activationLock=%s\n' "$(printf '%s' "$hardware" | plutil -extract SPHardwareDataType.0.activation_lock_status raw -o - - 2>/dev/null)"
        printf 'physicalMemoryType=%s\n' "$(printf '%s' "$hardware" | plutil -extract SPMemoryDataType.0.dimm_type raw -o - - 2>/dev/null)"
        index=0
        while [ "$index" -lt 16 ]; do
            path="SPDisplaysDataType.$index"
            gpu=$(printf '%s' "$hardware" | plutil -extract "$path.sppci_model" raw -o - - 2>/dev/null) ||
                gpu=$(printf '%s' "$hardware" | plutil -extract "$path._name" raw -o - - 2>/dev/null) || break
            printf 'displayGPU=%s\n' "$gpu"
            index=$((index + 1))
        done
        """#

    static let windowsProbe = #"""
        if ([Environment]::OSVersion.Platform -ne 'Win32NT') { exit 64 }
        'kernel=Windows'
        "name=$env:COMPUTERNAME"
        $arch = $env:PROCESSOR_ARCHITEW6432
        if (!$arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
        "architecture=$arch"
        "cores=$([Environment]::ProcessorCount)"
        $version = [Environment]::OSVersion.Version
        "system=Windows $version"
        $release = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        if ($release.ProductName) {
            $product = $release.ProductName
            if ([int]$release.CurrentBuildNumber -ge 22000) { $product = $product -replace '^Windows 10\b', 'Windows 11' }
            $build = $release.CurrentBuildNumber
            if ($null -ne $release.UBR) { $build += ".$($release.UBR)" }
            "distribution=$product $($release.DisplayVersion) ($build)"
        }
        $cpu = Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction SilentlyContinue
        "processor=$($cpu.ProcessorNameString)"
        $bios = Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction SilentlyContinue
        "hostModel=$(($bios.SystemManufacturer, $bios.SystemProductName -join ' ').Trim())"
        try {
            \#(SSHPlatform.windowsMemory)
            "physicalMemory=$($memory.TotalPhysicalMemory)"
        } catch {}
        try {
            \#(SSHPlatform.windowsCounters)
            "uptime=$([math]::Floor([MacTern.SystemCounters]::GetTickCount64() / 1000))"
        } catch {}
        "startupDisk=$env:SystemDrive"
        Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty DriverDesc -ErrorAction SilentlyContinue | Sort-Object -Unique |
            ForEach-Object { "displayGPU=$_" }
        foreach ($disk in [IO.DriveInfo]::GetDrives()) {
            if ($disk.DriveType -eq 'Fixed' -and $disk.IsReady) {
                try { "logicalDisk=$($disk.Name) $($disk.VolumeLabel) $($disk.DriveFormat)" } catch {}
            }
        }
        foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($adapter.OperationalStatus -eq 'Up' -and $adapter.NetworkInterfaceType -ne 'Loopback') {
                try {
                    $ips = $adapter.GetIPProperties().UnicastAddresses | ForEach-Object { $_.Address.IPAddressToString }
                    if ($ips) { "networkAdapter=$($adapter.Name) · $($ips -join ', ')" }
                } catch {}
            }
        }
        exit 0
        """#
}
